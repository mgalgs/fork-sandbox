#!/usr/bin/env bash
# skill-frontmatter-test.sh -- Check that every skills/*/SKILL.md opens with
# frontmatter a strict YAML parser accepts.
#
# Some harnesses (agy among them) parse SKILL.md frontmatter with a strict
# YAML parser and silently drop a skill that fails -- an unquoted
# argument-hint starting with `[`, or containing `: `, is the usual cause.
# Claude Code is lenient about the same text, so nothing else would notice.
# This parses each frontmatter block with PyYAML's safe_load (the repo's
# Python scripts already depend on PyYAML) and requires a mapping whose
# name matches the skill's directory and whose description and any
# argument-hint are strings.
#
# Usage: tests/skill-frontmatter-test.sh

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"

pass=0
fail=0
ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

# check_frontmatter <file> <dir name>: prints nothing when it passes, the
# reason when it does not.
check_frontmatter() {
    python3 -I - "$1" "$2" <<'PY'
import sys
import yaml

path, want_name = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    lines = f.read().split("\n")
if not lines or lines[0] != "---" or "---" not in lines[1:]:
    print("no --- delimited frontmatter at the top")
    sys.exit(0)
end = lines.index("---", 1)
try:
    data = yaml.safe_load("\n".join(lines[1:end]))
except yaml.YAMLError as e:
    print("not strict YAML: " + str(e).replace("\n", " "))
    sys.exit(0)
if not isinstance(data, dict):
    print("frontmatter is not a mapping")
elif data.get("name") != want_name:
    print("name is %r, not %r" % (data.get("name"), want_name))
elif not isinstance(data.get("description"), str):
    print("description is not a string")
elif "argument-hint" in data and not isinstance(data["argument-hint"], str):
    print("argument-hint is not a string: %r" % (data["argument-hint"],))
PY
}

printf '== SKILL.md frontmatter parses as strict YAML ==\n'

if ! python3 -I -c 'import yaml' 2>/dev/null; then
    no "PyYAML is importable" "install PyYAML (python3-yaml) to run this check"
else
    count=0
    for f in "$repo_dir"/skills/*/SKILL.md; do
        [[ -f "$f" ]] || continue
        count=$(( count + 1 ))
        dir="$(basename "$(dirname "$f")")"
        why="$(check_frontmatter "$f" "$dir" 2>&1)"
        if [[ -z "$why" ]]; then ok "skills/$dir/SKILL.md"; else no "skills/$dir/SKILL.md" "$why"; fi
    done
    (( count > 0 )) || no "there are SKILL.md files to check"
fi

# The checker itself must catch the two shapes that get a skill dropped.
bad_dir="$(mktemp -d)"
trap 'rm -rf -- "$bad_dir"' EXIT
printf -- '---\nname: x\ndescription: d\nargument-hint: [--a] [--b]\n---\n' > "$bad_dir/a.md"
printf -- '---\nname: x\ndescription: d\nargument-hint: <t> — see: here\n---\n' > "$bad_dir/b.md"
for f in a b; do
    if [[ -n "$(check_frontmatter "$bad_dir/$f.md" x 2>&1)" ]]; then
        ok "the check rejects an unquoted argument-hint ($f)"
    else
        no "the check rejects an unquoted argument-hint ($f)"
    fi
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
