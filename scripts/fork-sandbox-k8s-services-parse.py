#!/usr/bin/env python3
"""Parse and validate one .agents/sandbox-services/services.yaml, for
fork-sandbox-k8s.sh.

Usage: fork-sandbox-k8s-services-parse.py <file> <out-dir> <max-services>
                                           <max-cpu> <max-memory> <max-startup>
       fork-sandbox-k8s-services-parse.py <file>    (validate only)

The validate-only form (reached as `fork-sandbox validate-services <file>`)
checks the spec and exits 0/1 without writing anything. It applies the same
limits the cluster path would -- K8S_SERVICES_MAX / K8S_SERVICE_MAX_CPU /
K8S_SERVICE_MAX_MEMORY / K8S_SERVICE_MAX_STARTUP_SECONDS from the site's
k8s.env when available, otherwise the same built-in defaults -- and prints
which limits it applied, so a passing result is never mistaken for a
guarantee under a different site's configuration.

The cluster path takes declarative data, never an executable hook: the repo
commits this file, and the harness (not the repo) synthesizes the Job's
sidecars from it, so it can guarantee the security context instead of
hoping the repo emitted one. Every field here is treated as hostile -- it
comes from a checkout the agent itself can edit -- so parsing is strict:
unknown keys are errors, not ignored, and there is no field for anything
that would let a service escape the harness's own security context (no
securityContext, hostPath, privileged, capabilities, hostNetwork or service
account -- not rejected, just not expressible).

<max-services>, <max-cpu>, <max-memory> and <max-startup> are the per-run
caps from K8S_SERVICES_MAX / K8S_SERVICE_MAX_CPU / K8S_SERVICE_MAX_MEMORY /
K8S_SERVICE_MAX_STARTUP_SECONDS in k8s.env (fork-sandbox-k8s.sh resolves
their defaults before calling this).

Every services[].image is also resolved against two more k8s.env keys,
read directly from the site's config by both call forms (never passed as
an argument, so validate-only applies the identical rule): a leading
"./" is registry-relative, resolving against K8S_SERVICE_REGISTRY (and
refused when that key is unset); anything else is unchanged unless
K8S_SERVICE_REGISTRIES (an allowlist of registry hosts, the
K8S_SERVICE_REGISTRY host always implicitly included) is set, in which
case a fully qualified ref's host must be listed and an unqualified ref
is refused outright (there is no implied default registry under an
allowlist). With neither key set, every ref resolves exactly as before
either existed. See registry_host/resolve_registry_rules/resolve_image
below, and "Per-run services" in docs/kubernetes-runs.md.

On success, writes into <out-dir> the already-rendered YAML/text fragments
fork-sandbox-k8s.sh splices into the Job it builds, so no further parsing
of this script's output is needed on the bash side:

    containers.yaml       initContainers entries, one per service (native
                           sidecars: restartPolicy: Always), or absent.
                           Carries no startupProbe -- see ready-checks
                           below for why the check moved out of this
                           container entirely.
    volumes.yaml           one emptyDir volume per writableDirs entry, or
                           absent
    sandbox-env            KEY=VALUE lines from `sandboxEnv`, or absent if
                           `sandboxEnv` was not given
    prompt-services.txt    "<name> 127.0.0.1:<port>" lines, or absent
    ready-checks           "<name> <tcpPort> <startupSeconds>" lines, one
                           per service with a `readyWhen`, or absent. A
                           kubelet tcpSocket/httpGet startupProbe dials the
                           POD IP from the node, so it can never see a
                           service bound to 127.0.0.1 only (the recommended
                           bind for a per-run database sharing the agent's
                           network namespace -- see docs/sandbox-services.md).
                           fork-sandbox-k8s.sh instead renders a dedicated
                           "service-ready" initContainer, built from the
                           AGENT's own image (never the service's, which
                           may be distroless and shell-less), that connects
                           to 127.0.0.1:<tcpPort> from inside the pod's
                           shared network namespace and blocks the agent
                           container from starting until every service
                           answers or its own <startupSeconds> runs out.
                           Because no probe is attached to the service
                           container itself, a slow service is never
                           killed and restarted for failing one.
    grace                  present (containing "10") iff at least one
                           service is defined

Absent output files mean "nothing to splice there" -- fork-sandbox-k8s.sh
tests for existence, not content, to decide whether to add a block.

Structural errors go to stderr, addressed by path (`services[0].port`), and
exit 1.

Requires PyYAML, this feature's one dependency beyond the stock python3 the
repo already uses; a machine without it gets a plain error naming the
package, not a traceback.
"""

import os
import re
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write(
        "Error: .agents/sandbox-services/services.yaml is YAML, and parsing\n"
        "it needs the PyYAML python module, which this machine does not\n"
        "have. Install it (commonly packaged as python-yaml or\n"
        "python3-yaml).\n"
    )
    sys.exit(1)

SPEC_PATH = ".agents/sandbox-services/services.yaml"
SUPPORTED_VERSIONS = (1,)
NAME_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$")
# A readyWhen with no startupSeconds gets this many seconds by default
# (clamped down if K8S_SERVICE_MAX_STARTUP_SECONDS is tighter) -- "a few
# minutes" of margin for a realistic seeded service on a shared node, per
# docs/sandbox-services.md. Restarting a sidecar that is still starting is
# never useful, so this must comfortably clear a slow-but-normal startup,
# well past Kubernetes' own ~30s probe default.
DEFAULT_STARTUP_SECONDS = 180
# A services[].image spelled "./name:tag" resolves against
# K8S_SERVICE_REGISTRY -- see resolve_image's own header for why this sigil
# and not a boolean field. REGISTRY_PREFIX_RE is K8S_SERVICE_REGISTRY's own
# shape (a ref prefix, no space); REGISTRY_HOST_RE is one
# K8S_SERVICE_REGISTRIES entry (a bare registry host, optionally
# host:port -- no '/', which would make it a path prefix instead of a
# host).
RELATIVE_PREFIX = "./"
REGISTRY_PREFIX_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]*$")
REGISTRY_HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?$")
# Set by main()/validate_only() from resolve_registry_rules() before
# parse_doc() runs -- read there as module globals, the same convention
# MAX_CPU/MAX_MEMORY/MAX_SERVICES already use.
PREFIX = None
ALLOWED_REGISTRIES = None
# Two deliberately different patterns for two different call sites -- one
# pattern serving both was exactly the defect this split removes:
#
# SERVICE_ENV_KEY_RE matches Kubernetes' own IsEnvVarName: dots and dashes
# included, and '.' and '..' refused (checked separately, below). These
# names are rendered into the Job manifest and validated by Kubernetes
# itself; no shell is in the path.
#
# SANDBOX_ENV_KEY_RE is the shell-safe form. Those names land in
# <clone>/.env.sandbox, the same file the local hook path writes and repo
# tooling commonly reads by sourcing -- 'discovery.type=single-node' in a
# sourced file is a bash syntax error.
SERVICE_ENV_KEY_RE = re.compile(r"^[-._a-zA-Z][-._a-zA-Z0-9]*$")
SANDBOX_ENV_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
RESERVED_NAMES = ("egress-gate", "agent", "service-ready")

# 8/10/12/14-space indents matching the Job's existing initContainers /
# volumes blocks in fork-sandbox-k8s.sh -- see its own initContainers and
# volumes YAML for the shape these must slot into unchanged.
I2, I3, I4, I5 = "        ", "          ", "            ", "              "


class DupKeyLoader(yaml.SafeLoader):
    """SafeLoader that refuses duplicate mapping keys instead of silently
    keeping the last one -- a duplicated service would otherwise merge
    into one definition with no sign anything was lost."""


def _no_dup_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            fail(f"duplicate key '{key}' (line {key_node.start_mark.line + 1})")
        seen.add(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


DupKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _no_dup_mapping
)


def fail(msg, spec_path=None):
    if spec_path is None:
        spec_path = SPEC_PATH
    sys.stderr.write(f"Error: {spec_path}: {msg}\n")
    sys.exit(1)


def text_field(value, path, yaml_safe=True, spec_path=None):
    """A string-ish scalar. Every value the harness later embeds in the
    rendered Job's YAML is double-quoted, so yaml_safe values additionally
    refuse the characters that would let one break out of that quoting or
    corrupt a KEY=VALUE line in .env.sandbox."""
    if isinstance(value, bool) or not isinstance(value, (str, int, float)):
        fail(f"{path}: expected a string, got {type(value).__name__}",
             spec_path=spec_path)
    value = str(value)
    if not value:
        fail(f"{path}: empty value", spec_path=spec_path)
    if "\t" in value or "\n" in value:
        fail(f"{path}: value may not contain tabs or newlines",
             spec_path=spec_path)
    if yaml_safe and ("'" in value or '"' in value or "\\" in value):
        fail(f"{path}: value may not contain a quote or a backslash",
             spec_path=spec_path)
    return value


def positive_int(value, path, lo=None, hi=None):
    if isinstance(value, bool) or not isinstance(value, int):
        fail(f"{path}: expected an integer, got {type(value).__name__}")
    if lo is not None and value < lo or hi is not None and value > hi:
        if hi is None:
            fail(f"{path}: must be at least {lo}, got {value}")
        fail(f"{path}: must be between {lo} and {hi}, got {value}")
    return value


def parse_cpu(value, path, spec_path=None):
    value = text_field(value, path, spec_path=spec_path)
    if re.fullmatch(r"[0-9]+m", value):
        return int(value[:-1])
    if re.fullmatch(r"[0-9]+(\.[0-9]+)?", value):
        return int(float(value) * 1000)
    fail(f"{path}: not a valid CPU quantity, e.g. '500m' or '1'",
         spec_path=spec_path)


MEMORY_RE = re.compile(r"^([0-9]+)(Ki|Mi|Gi|Ti|K|M|G|T)?$")
MEMORY_MULT = {
    None: 1,
    "K": 1000, "M": 1000**2, "G": 1000**3, "T": 1000**4,
    "Ki": 1024, "Mi": 1024**2, "Gi": 1024**3, "Ti": 1024**4,
}


def parse_memory(value, path, spec_path=None):
    value = text_field(value, path, spec_path=spec_path)
    m = MEMORY_RE.fullmatch(value)
    if not m:
        fail(f"{path}: not a valid memory quantity, e.g. '512Mi' or '1Gi'",
             spec_path=spec_path)
    return int(m.group(1)) * MEMORY_MULT[m.group(2)]


def parse_seconds(value, path, spec_path=None):
    value = text_field(value, path, spec_path=spec_path)
    if not re.fullmatch(r"[1-9][0-9]*", value):
        fail(f"{path}: must be a positive whole number of seconds, got "
             f"{value!r}", spec_path=spec_path)
    return int(value)


def parse_doc(doc):
    # Validate configured defaults even when a service omits one or both
    # resource members. Otherwise a malformed cap would be copied into the
    # rendered Job and only rejected later by Kubernetes.
    max_cpu_milli = parse_cpu(MAX_CPU, "K8S_SERVICE_MAX_CPU")
    max_memory_bytes = parse_memory(MAX_MEMORY, "K8S_SERVICE_MAX_MEMORY")
    max_startup_seconds = parse_seconds(MAX_STARTUP_SECONDS,
                                         "K8S_SERVICE_MAX_STARTUP_SECONDS")
    if not isinstance(doc, dict):
        fail("the document must be a mapping with 'version' and 'services'")
    for key in doc:
        if key not in ("version", "services", "sandboxEnv"):
            fail(f"unknown top-level key '{key}'; this schema has 'version', "
                 f"'services' and 'sandboxEnv'")

    version = doc.get("version")
    if version not in SUPPORTED_VERSIONS:
        supported = ", ".join(str(v) for v in SUPPORTED_VERSIONS)
        fail(f"version: must be one of [{supported}], got {version!r}")

    services_doc = doc.get("services", [])
    if not isinstance(services_doc, list):
        fail("'services' must be a list of service mappings")

    if len(services_doc) > MAX_SERVICES:
        fail(f"services: {len(services_doc)} services given, more than the "
             f"{MAX_SERVICES} allowed (K8S_SERVICES_MAX in k8s.env)")

    services = []
    seen_names = set()
    seen_ports = {}
    for i, item in enumerate(services_doc):
        path = f"services[{i}]"
        if not isinstance(item, dict):
            fail(f"{path}: expected a service mapping")
        for key in item:
            if key not in ("name", "image", "port", "env", "writableDirs",
                           "readyWhen", "resources"):
                fail(f"{path}: unknown key '{key}'; a service takes 'name', "
                     f"'image', 'port', 'env', 'writableDirs', 'readyWhen' "
                     f"and 'resources'")

        if "name" not in item:
            fail(f"{path}: needs a 'name'")
        name = text_field(item["name"], f"{path}.name")
        if len(name) > 40:
            fail(f"{path}.name: must be at most 40 characters, got {len(name)}")
        if not NAME_RE.fullmatch(name):
            fail(f"{path}.name: '{name}' must match "
                 f"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$")
        if name in RESERVED_NAMES:
            fail(f"{path}.name: '{name}' is reserved by the harness's own "
                 f"pod containers")
        if name in seen_names:
            fail(f"{path}.name: '{name}' is used by more than one service; "
                 f"names must be unique")
        seen_names.add(name)
        path = f"services[{i}] ('{name}')"

        if "image" not in item:
            fail(f"{path}.image: needs an image")
        # Embedded unquoted in the rendered container spec, the same as
        # $K8S_IMAGE already is -- a newline there could inject extra YAML
        # keys, so this refuses exactly what fs_reject_unsafe_chars refuses
        # for --branch and --model, plus the stronger yaml_safe check this
        # script applies everywhere it double-quotes a value instead.
        image = text_field(item["image"], f"{path}.image")
        image = resolve_image(image, f"{path}.image", PREFIX, ALLOWED_REGISTRIES)

        if "port" not in item:
            fail(f"{path}.port: needs a port")
        port = positive_int(item["port"], f"{path}.port", 1025, 65535)
        if port in seen_ports:
            fail(f"{path}.port: {port} is also used by service "
                 f"'{seen_ports[port]}'; ports must be unique")
        seen_ports[port] = name

        env = {}
        if "env" in item:
            env_doc = item["env"]
            if not isinstance(env_doc, dict):
                fail(f"{path}.env: must be a mapping of env var name to value")
            for key, value in env_doc.items():
                key = text_field(key, f"{path}.env", yaml_safe=False)
                # '.' and '..' match the character class, but Kubernetes'
                # own validation refuses them (its CIdentifier check), so
                # refuse them here rather than pushing the failure to
                # apply time.
                if key in (".", ".."):
                    fail(f"{path}.env.{key}: '{key}' is not a valid env "
                         f"var name -- Kubernetes itself refuses '.' "
                         f"and '..'")
                if not SERVICE_ENV_KEY_RE.fullmatch(key):
                    fail(f"{path}.env.{key}: env var names match "
                         f"[-._a-zA-Z][-._a-zA-Z0-9]* -- Kubernetes' "
                         f"IsEnvVarName set, dots and dashes allowed, "
                         f"except the names '.' and '..'")
                env[key] = text_field(value, f"{path}.env.{key}")

        writable_dirs = []
        if "writableDirs" in item:
            wd_doc = item["writableDirs"]
            if not isinstance(wd_doc, list):
                fail(f"{path}.writableDirs: must be a list of absolute paths")
            seen_dirs = set()
            for j, entry in enumerate(wd_doc):
                wpath = f"{path}.writableDirs[{j}]"
                entry = text_field(entry, wpath)
                if not entry.startswith("/"):
                    fail(f"{wpath}: '{entry}' must be an absolute path")
                if entry == "/":
                    fail(f"{wpath}: must not be '/'")
                if ".." in entry.split("/"):
                    fail(f"{wpath}: '{entry}' must not contain '..'")
                if entry in seen_dirs:
                    fail(f"{wpath}: '{entry}' is already listed for this "
                         f"service")
                seen_dirs.add(entry)
                writable_dirs.append(entry)

        ready_tcp_port = None
        ready_startup_seconds = None
        if "readyWhen" in item:
            rw_doc = item["readyWhen"]
            if not isinstance(rw_doc, dict):
                fail(f"{path}.readyWhen: must be a mapping")
            for key in rw_doc:
                if key not in ("tcpPort", "startupSeconds"):
                    fail(f"{path}.readyWhen: unknown key '{key}'; only "
                         f"'tcpPort' and 'startupSeconds' are supported -- "
                         f"there is no 'exec' form, since a command here "
                         f"would be repo-controlled execution")
            if "tcpPort" not in rw_doc:
                fail(f"{path}.readyWhen: needs 'tcpPort'")
            ready_tcp_port = positive_int(
                rw_doc["tcpPort"], f"{path}.readyWhen.tcpPort", 1, 65535)
            # Restarting a sidecar that is still starting is never useful
            # (docs/sandbox-services.md), so the default window is "a few
            # minutes", not Kubernetes' own ~30s probe default -- clamped
            # down if the operator's own cap is tighter than that default.
            ready_startup_seconds = min(DEFAULT_STARTUP_SECONDS,
                                         max_startup_seconds)
            if "startupSeconds" in rw_doc:
                ready_startup_seconds = positive_int(
                    rw_doc["startupSeconds"],
                    f"{path}.readyWhen.startupSeconds", 1, None)
                if ready_startup_seconds > max_startup_seconds:
                    fail(f"{path}.readyWhen.startupSeconds: "
                         f"{ready_startup_seconds} exceeds the per-service "
                         f"cap {MAX_STARTUP_SECONDS} "
                         f"(K8S_SERVICE_MAX_STARTUP_SECONDS in k8s.env)")

        cpu, memory = MAX_CPU, MAX_MEMORY
        if "resources" in item:
            res_doc = item["resources"]
            if not isinstance(res_doc, dict):
                fail(f"{path}.resources: must be a mapping")
            for key in res_doc:
                if key not in ("cpu", "memory"):
                    fail(f"{path}.resources: unknown key '{key}'; only "
                         f"'cpu' and 'memory' are supported")
            if "cpu" in res_doc:
                cpu = text_field(res_doc["cpu"], f"{path}.resources.cpu")
                if parse_cpu(cpu, f"{path}.resources.cpu") > max_cpu_milli:
                    fail(f"{path}.resources.cpu: '{cpu}' exceeds the "
                         f"per-service cap {MAX_CPU} (K8S_SERVICE_MAX_CPU "
                         f"in k8s.env)")
            if "memory" in res_doc:
                memory = text_field(res_doc["memory"], f"{path}.resources.memory")
                if parse_memory(memory, f"{path}.resources.memory") > max_memory_bytes:
                    fail(f"{path}.resources.memory: '{memory}' exceeds the "
                         f"per-service cap {MAX_MEMORY} "
                         f"(K8S_SERVICE_MAX_MEMORY in k8s.env)")

        services.append({
            "name": name, "image": image, "port": port, "env": env,
            "writableDirs": writable_dirs, "readyTcpPort": ready_tcp_port,
            "readyStartupSeconds": ready_startup_seconds,
            "cpu": cpu, "memory": memory,
        })

    sandbox_env = {}
    if "sandboxEnv" in doc:
        se_doc = doc["sandboxEnv"]
        if not isinstance(se_doc, dict):
            fail("'sandboxEnv' must be a mapping of env var name to value")
        for key, value in se_doc.items():
            key = text_field(key, "sandboxEnv", yaml_safe=False)
            if not SANDBOX_ENV_KEY_RE.fullmatch(key):
                fail(f"sandboxEnv.{key}: env var names match "
                     f"^[A-Za-z_][A-Za-z0-9_]*$ here -- deliberately "
                     f"stricter than the services[].env rule above, "
                     f"because this map lands in <clone>/.env.sandbox, "
                     f"a shell-sourced env file, and a name like "
                     f"'discovery.type' would break any repo that "
                     f"sources it")
            sandbox_env[key] = text_field(value, f"sandboxEnv.{key}")

    return services, sandbox_env


def render_container(svc):
    lines = [f'{I2}- name: {svc["name"]}',
             f'{I3}image: "{svc["image"]}"',
             f'{I3}restartPolicy: Always']
    if svc["env"]:
        lines.append(f"{I3}env:")
        for key, value in svc["env"].items():
            lines.append(f"{I4}- name: {key}")
            lines.append(f'{I5}value: "{value}"')
    lines += [f"{I3}securityContext:",
              f"{I4}allowPrivilegeEscalation: false",
              f"{I4}readOnlyRootFilesystem: true",
              f"{I4}capabilities:",
              f'{I5}drop: ["ALL"]']
    if svc["writableDirs"]:
        lines.append(f"{I3}volumeMounts:")
        for j, wdir in enumerate(svc["writableDirs"]):
            lines.append(f'{I4}- name: {svc["name"]}-wd{j}')
            lines.append(f'{I5}mountPath: "{wdir}"')
    # No startupProbe here: a kubelet tcpSocket/httpGet probe dials the POD
    # IP from the node, so it can never see a service bound to 127.0.0.1
    # only -- the recommended bind for a per-run database sharing the
    # agent's network namespace. fork-sandbox-k8s.sh renders a separate
    # "service-ready" initContainer instead, built from the agent's own
    # image, that checks readyWhen.tcpPort over the pod's shared loopback
    # -- see this script's own module docstring ("ready-checks") and
    # fork-sandbox-k8s-service-ready.sh. One upshot: with no probe on this
    # container, a slow service is never killed and restarted for failing
    # one.
    lines.append(f"{I3}resources:")
    for block in ("requests", "limits"):
        lines.append(f"{I4}{block}:")
        lines.append(f'{I5}cpu: "{svc["cpu"]}"')
        lines.append(f'{I5}memory: "{svc["memory"]}"')
    return "\n".join(lines)


def render_volumes(svc):
    lines = []
    for j in range(len(svc["writableDirs"])):
        lines.append(f'{I2}- name: {svc["name"]}-wd{j}')
        lines.append(f"{I3}emptyDir: {{}}")
    return "\n".join(lines)


def write_if(path, content):
    if content:
        with open(path, "w", encoding="utf-8") as f:
            f.write(content)
            if not content.endswith("\n"):
                f.write("\n")


def main():
    doc = load_doc(FILE)

    global PREFIX, ALLOWED_REGISTRIES
    PREFIX, ALLOWED_REGISTRIES, _ = resolve_registry_rules()

    services, sandbox_env = parse_doc(doc)

    os.makedirs(OUT_DIR, exist_ok=True)
    write_if(os.path.join(OUT_DIR, "containers.yaml"),
              "\n".join(render_container(s) for s in services))
    write_if(os.path.join(OUT_DIR, "volumes.yaml"),
              "\n".join(render_volumes(s) for s in services if s["writableDirs"]))
    write_if(os.path.join(OUT_DIR, "sandbox-env"),
              "".join(f"{k}={v}\n" for k, v in sandbox_env.items()))
    write_if(os.path.join(OUT_DIR, "prompt-services.txt"),
              "".join(f'{s["name"]} 127.0.0.1:{s["port"]}\n' for s in services))
    write_if(os.path.join(OUT_DIR, "ready-checks"),
              "".join(f'{s["name"]} {s["readyTcpPort"]} {s["readyStartupSeconds"]}\n'
                       for s in services if s["readyTcpPort"] is not None))
    write_if(os.path.join(OUT_DIR, "grace"), "10\n" if services else "")


def load_doc(path):
    try:
        with open(path, encoding="utf-8") as f:
            return yaml.load(f, Loader=DupKeyLoader)
    except OSError as e:
        fail(f"unreadable: {e}", spec_path=path)
    except yaml.YAMLError as e:
        fail(f"not valid YAML: {e}", spec_path=path)


def read_env_key(file, key):
    """One NAME=VALUE line from an env file, first match wins, None when
    the file or key is absent. Mirrors fork-sandbox-k8s.sh's read_env_value:
    the file is parsed line by line, never source'd."""
    try:
        # newline="\n": no universal-newlines translation. The bash side's
        # read -r keeps a trailing \r in the value on a CRLF file, so this
        # side must too -- a cap it rejects there is a k8s.env error here,
        # not a silently cleaned-up value validate-only would pass under.
        with open(file, encoding="utf-8", newline="\n") as f:
            lines = f.readlines()
    except OSError:
        return None
    for line in lines:
        line = line.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        if line.startswith(key + "="):
            return line.split("=", 1)[1]
    return None


CLUSTER_NAME_RE = re.compile(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?$")


def k8s_env_path():
    """The site's k8s.env, resolved the same way fork-sandbox-k8s.sh finds
    it: $FORK_SANDBOX_CONFIG_DIR or ~/.config/fork-sandbox, then k8s.env --
    or k8s-NAME.env when FORK_SANDBOX_K8S_CLUSTER names a cluster (the k8s
    script exports it for --cluster, so a run's parse reads that run's
    cluster file). The name becomes part of a path, so it is held to the
    same DNS-label shape the k8s script enforces."""
    config_dir = (os.environ.get("FORK_SANDBOX_CONFIG_DIR") or
                  os.path.join(os.path.expanduser("~"),
                               ".config", "fork-sandbox"))
    cluster = os.environ.get("FORK_SANDBOX_K8S_CLUSTER", "")
    if not cluster:
        return os.path.join(config_dir, "k8s.env")
    if len(cluster) > 63 or not CLUSTER_NAME_RE.match(cluster):
        sys.stderr.write(
            f"Error: cluster name '{cluster}' (FORK_SANDBOX_K8S_CLUSTER) is "
            "not valid: at most 63 lowercase letters, digits and '-', "
            "starting and ending with a letter or digit.\n")
        sys.exit(1)
    return os.path.join(config_dir, f"k8s-{cluster}.env")


def looks_like_registry_host(segment):
    """Docker's own qualification rule, applied to one path segment: a
    '.' or a ':' in it, or exactly 'localhost'."""
    return "." in segment or ":" in segment or segment == "localhost"


def registry_host(ref):
    """The registry host a fully qualified IMAGE REF names, by Docker's
    own rule: the part before the first '/' looks like a host (see
    looks_like_registry_host). A ref with no '/' at all is unqualified --
    'redis:7' has a ':' but no '/', so it is not mistaken for a ref on a
    registry named 'redis'. (K8S_SERVICE_REGISTRY itself is checked by a
    sibling rule in resolve_registry_rules, since a bare prefix with no
    '/' at all, e.g. 'registry.example', is legitimately a host alone.)
    Returns None for an unqualified ref."""
    if "/" not in ref:
        return None
    first = ref.split("/", 1)[0]
    return first if looks_like_registry_host(first) else None


def resolve_registry_rules():
    """Reads K8S_SERVICE_REGISTRY and K8S_SERVICE_REGISTRIES from the
    site's k8s.env -- called by both main() (the cluster path) and
    validate_only(), so acceptance 8's "validate-services applies the same
    resolution" holds from one function rather than two copies of the
    rule. Returns (prefix, allowed, rule_line):
      prefix  -- the registry a './' relative ref resolves against, or
                 None when K8S_SERVICE_REGISTRY is unset (a './' ref is
                 then refused, not resolved against a runtime default).
      allowed -- the set of registry hosts a fully qualified ref may name,
                 always including the prefix's own host when one is set,
                 or None when K8S_SERVICE_REGISTRIES is unset (no
                 restriction -- today's behavior).
      rule_line -- describes what was applied, for validate_only's output.
    Shape errors here name k8s.env, not the spec: a bad key is a config
    mistake, not something the spec's own author can fix.
    """
    k8s_env = k8s_env_path()
    prefix = read_env_key(k8s_env, "K8S_SERVICE_REGISTRY")
    if prefix:
        if not REGISTRY_PREFIX_RE.fullmatch(prefix):
            fail(f"K8S_SERVICE_REGISTRY: '{prefix}' is not a valid image "
                 f"ref prefix", spec_path=k8s_env)
        prefix = prefix.rstrip("/")
        if not looks_like_registry_host(prefix.split("/", 1)[0]):
            fail(f"K8S_SERVICE_REGISTRY: '{prefix}' must itself be fully "
                 f"qualified -- it needs a registry host (a '.' or ':' in "
                 f"its first path segment, or 'localhost') for a relative "
                 f"ref to resolve against", spec_path=k8s_env)
        prefix_line = f"K8S_SERVICE_REGISTRY={prefix} (from {k8s_env})"
    else:
        prefix = None
        prefix_line = "K8S_SERVICE_REGISTRY unset (no relative refs)"

    registries_raw = read_env_key(k8s_env, "K8S_SERVICE_REGISTRIES")
    allowed = None
    if registries_raw:
        allowed = set()
        for entry in registries_raw.split(","):
            entry = entry.strip()
            if not entry or not REGISTRY_HOST_RE.fullmatch(entry):
                fail(f"K8S_SERVICE_REGISTRIES: '{entry}' is not a valid "
                     f"registry host", spec_path=k8s_env)
            allowed.add(entry)
        if prefix is not None:
            allowed.add(prefix.split("/", 1)[0])
        registries_line = (f"K8S_SERVICE_REGISTRIES="
                            f"{','.join(sorted(allowed))} (from {k8s_env})")
    else:
        registries_line = ("K8S_SERVICE_REGISTRIES unset (fully qualified "
                            "refs unrestricted)")

    return prefix, allowed, f"{prefix_line}, {registries_line}"


def resolve_image(raw, path, prefix, allowed):
    """Resolves one services[].image value against the registry rules
    resolve_registry_rules() returned. A './name:tag' ref resolves to
    '<prefix>/name:tag'; anything else is unchanged unless an allowlist is
    active and refuses it. With neither key configured (prefix and allowed
    both None/None), every ref -- Docker Hub short name, fully qualified,
    digest -- returns unchanged: this is the identity resolution that
    keeps an unconfigured install's render byte-identical."""
    if raw.startswith(RELATIVE_PREFIX):
        rest = raw[len(RELATIVE_PREFIX):]
        if not rest:
            fail(f"{path}: '{raw}' has nothing after './'")
        if prefix is None:
            fail(f"{path}: '{raw}' is registry-relative but "
                 f"K8S_SERVICE_REGISTRY is not set in {k8s_env_path()}")
        return f"{prefix}/{rest}"

    if allowed is None:
        return raw

    host = registry_host(raw)
    if host is None:
        if "/" in raw:
            suggested = f"docker.io/{raw}"
        else:
            suggested = f"docker.io/library/{raw}"
        fail(f"{path}: '{raw}' is not fully qualified and "
             f"K8S_SERVICE_REGISTRIES is set in {k8s_env_path()}; write "
             f"{suggested} (and list docker.io in K8S_SERVICE_REGISTRIES), "
             f"or a ./ relative ref")
    if host not in allowed:
        fail(f"{path}: registry '{host}' is not in K8S_SERVICE_REGISTRIES "
             f"({', '.join(sorted(allowed))})")
    return raw


def resolve_limits():
    """The per-run caps, resolved the same way the cluster path resolves
    them (fork-sandbox-k8s.sh): K8S_SERVICES_MAX / K8S_SERVICE_MAX_CPU /
    K8S_SERVICE_MAX_MEMORY / K8S_SERVICE_MAX_STARTUP_SECONDS from the
    config's k8s.env when available, otherwise the same built-in defaults.
    Returns the four values, a flag per value saying whether it came from
    the config's k8s.env (so a malformed one can be blamed on the config
    file, not the spec), plus a line naming which limits came from where,
    so a passing result is never mistaken for a guarantee under a
    different site's configuration."""
    k8s_env = k8s_env_path()
    values, from_cfg, where = [], [], []
    for key, default in (("K8S_SERVICES_MAX", "8"),
                         ("K8S_SERVICE_MAX_CPU", "1000m"),
                         ("K8S_SERVICE_MAX_MEMORY", "1Gi"),
                         ("K8S_SERVICE_MAX_STARTUP_SECONDS", "600")):
        cfg = read_env_key(k8s_env, key)
        if cfg:  # empty value == unset, the way ${VAR:-default} treats it
            values.append(cfg)
            from_cfg.append(True)
            where.append(f"{key}={cfg} (from {k8s_env})")
        else:
            values.append(default)
            from_cfg.append(False)
            where.append(f"{key}={default} (built-in default)")
    return values[0], values[1], values[2], values[3], from_cfg, ", ".join(where)


def validate_only():
    """Validate-only mode (fork-sandbox validate-services <file>): checks
    the spec under exactly the limits the cluster path would apply, and
    prints which limits it applied. Writes nothing."""
    global SPEC_PATH
    # Failure messages should name the file the user actually gave, not
    # the in-repo path the cluster path reads.
    SPEC_PATH = FILE
    global MAX_SERVICES, MAX_CPU, MAX_MEMORY, MAX_STARTUP_SECONDS
    MAX_SERVICES, MAX_CPU, MAX_MEMORY, MAX_STARTUP_SECONDS, from_cfg, limits_line = \
        resolve_limits()
    # The cluster path (fork-sandbox-k8s.sh) validates this key against
    # ^[0-9]+$ at config load, so a shape it rejects there is a k8s.env
    # error, not a spec error: check the string with the same pattern
    # (not int(), which also accepts '+5' and ' 8 ') and name the config
    # file in the message, since the spec is not what is wrong.
    if not re.fullmatch(r"[0-9]+", MAX_SERVICES):
        fail(f"K8S_SERVICES_MAX must be a positive integer, got "
             f"'{MAX_SERVICES}'", spec_path=k8s_env_path())
    MAX_SERVICES = int(MAX_SERVICES)
    # The other caps are checked inside parse_doc, which names the spec
    # file. When one came from k8s.env, the config file is what is wrong,
    # not the spec: pre-check it here with the config file named, the same
    # attribution the K8S_SERVICES_MAX check above does.
    if from_cfg[1]:
        parse_cpu(MAX_CPU, "K8S_SERVICE_MAX_CPU", spec_path=k8s_env_path())
    if from_cfg[2]:
        parse_memory(MAX_MEMORY, "K8S_SERVICE_MAX_MEMORY",
                     spec_path=k8s_env_path())
    if from_cfg[3]:
        parse_seconds(MAX_STARTUP_SECONDS, "K8S_SERVICE_MAX_STARTUP_SECONDS",
                      spec_path=k8s_env_path())
    doc = load_doc(FILE)
    global PREFIX, ALLOWED_REGISTRIES
    PREFIX, ALLOWED_REGISTRIES, registry_line = resolve_registry_rules()
    parse_doc(doc)
    sys.stdout.write(f"{FILE}: valid services spec\n")
    sys.stdout.write(f"limits applied: {limits_line}\n")
    sys.stdout.write(f"image refs: {registry_line}\n")


if __name__ == "__main__":
    usage = (
        "Usage: fork-sandbox-k8s-services-parse.py <file> <out-dir> "
        "<max-services> <max-cpu> <max-memory> <max-startup>\n"
        "       or: fork-sandbox-k8s-services-parse.py <file>  "
        "(validate only: checks the spec, writes nothing)\n")
    if len(sys.argv) == 2:
        if sys.argv[1] in ("-h", "--help"):  # the dispatcher forwards it
            # The dispatcher passes a post-verb -h/--help straight to the
            # target, like every other verb answers it: usage and exit 0,
            # not a file-not-found on the flag itself.
            sys.stdout.write(usage)
            sys.exit(0)
        # Validate-only mode: no out-dir, no rendering.
        FILE = sys.argv[1]
        validate_only()
    elif len(sys.argv) == 7:
        FILE, OUT_DIR = sys.argv[1], sys.argv[2]
        MAX_SERVICES = int(sys.argv[3])
        MAX_CPU, MAX_MEMORY, MAX_STARTUP_SECONDS = sys.argv[4], sys.argv[5], sys.argv[6]
        main()
    else:
        sys.stderr.write(usage)
        sys.exit(1)
