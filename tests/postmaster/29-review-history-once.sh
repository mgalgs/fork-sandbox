#!/usr/bin/env bash
# shellcheck extended-analysis=false  # see shellcheck-memory-budget-test.sh
# tests/postmaster/29-review-history-once.sh — fork-sandbox-postmaster.sh:
# a thread's prior-review-head refs (pm_review_history_refs, PRIOR HEADS in
# the script's header) are computed once per thread per pass and reused by
# every seat the pass wakes there, never stale.
#
# Usage: tests/postmaster/29-review-history-once.sh  (or all files at once:
# tests/fork-sandbox-postmaster-test.sh)
#
# Most checks source the postmaster and call the function directly, with
# FLEET pointed at a wrapper around the real fleet script that logs every
# `resolve`, so "computed once" is counted, not inferred. A frozen copy of
# the per-seat implementation this replaced is the reference the new list
# must equal, ref for ref, on a thread with review-target versions and
# upstream-head messages from both fleet and non-fleet senders. The last
# check drives a real deliver pass that wakes two k8s seats on one thread.

# shellcheck disable=SC2016  # rh_run's scripts are expanded by the inner bash
set -uo pipefail

# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

# ---- fixtures ----

# rh_commit <repo> <label>: a new commit in <repo> (commit-tree, so HEAD is
# undisturbed) reachable from refs/heads/rh/<label>; prints its sha.
rh_commit() {
    local repo="$1" label="$2" tree parent sha
    tree="$(git -C "$repo" rev-parse 'HEAD^{tree}')"
    parent="$(git -C "$repo" rev-parse HEAD)"
    sha="$(git -C "$repo" -c user.email=test@example.com -c user.name=test \
        commit-tree "$tree" -p "$parent" -m "rh $label")"
    git -C "$repo" update-ref "refs/heads/rh/$label" "$sha"
    printf '%s' "$sha"
}

new_root RH_PROJ
git -C "$RH_PROJ" init -q
git -C "$RH_PROJ" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m base
sha_v1="$(rh_commit "$RH_PROJ" v1)"
sha_v2="$(rh_commit "$RH_PROJ" v2)"
sha_v3="$(rh_commit "$RH_PROJ" v3)"
sha_v4="$(rh_commit "$RH_PROJ" v4)"
sha_ha="$(rh_commit "$RH_PROJ" ha)"
sha_hb="$(rh_commit "$RH_PROJ" hb)"
sha_hk="$(rh_commit "$RH_PROJ" hk)"
sha_new="$(rh_commit "$RH_PROJ" new)"
# A commit the project does not hold yet: made in a side repo, fetched in
# later to show a once-missing sha is picked up without waiting a pass.
new_root RH_SIDE
git -C "$RH_SIDE" init -q
git -C "$RH_SIDE" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m side
sha_late="$(git -C "$RH_SIDE" rev-parse HEAD)"
sha_gone="$(printf 'c%.0s' {1..40})"

# rh_store <root> <tid> <filler>: thread <tid> under mail root <root>, in
# the mail writer's file shape. Review versions 1-3 are stamped (version 1
# twice, at different shas: the first one wins); upstream heads come from
# @ken (a fleet agent: ignored), @ci-demo and @ci-other (not fleet), one of
# them at a sha nobody holds and one malformed; <filler> plain messages sit
# between them, as on a long thread. The review-target file says VERSION=3.
rh_store() {
    python3 - "$@" "$sha_v1" "$sha_v2" "$sha_v3" "$sha_ha" "$sha_hb" "$sha_hk" "$sha_gone" "$sha_late" <<'PY'
import os, sys
root, tid, filler = sys.argv[1], sys.argv[2], int(sys.argv[3])
v1, v2, v3, ha, hb, hk, gone, late = sys.argv[4:12]
d = os.path.join(root, "threads", tid)
os.makedirs(d, exist_ok=True)
special = [
    ("@carol", {"X-Review-Target-Set": "rh-branch " + v1, "X-Version": "1"}),
    ("@ci-demo", {"X-Upstream-Head": "feature/a " + ha}),
    ("@ken", {"X-Review-Target-Set": "rh-branch " + v2, "X-Version": "2"}),
    ("@ken", {"X-Upstream-Head": "feature/k " + hk}),
    ("@ci-other", {"X-Upstream-Head": "feature/b " + hb}),
    ("@carol", {"X-Review-Target-Set": "rh-branch " + hb, "X-Version": "1"}),
    ("@ci-demo", {"X-Upstream-Head": "feature/gone " + gone}),
    ("@ci-demo", {"X-Upstream-Head": "not well formed"}),
    ("@ken", {"X-Review-Target-Set": "rh-branch " + v3, "X-Version": "3"}),
    ("@ci-other", {"X-Upstream-Head": "feature/late " + late}),
]
n = 0
def write(frm, extra):
    global n
    n += 1
    mid = tid if n == 1 else "%08x-%04x-4000-8000-%012x" % (0xdddd0000 + n, n, n)
    with open(os.path.join(d, "%03d-%s.msg" % (n, mid)), "w") as f:
        f.write("Message-ID: %s\nThread-ID: %s\nFrom: %s\nTo: @karen\n" % (mid, tid, frm))
        for k, v in extra.items():
            f.write("%s: %s\n" % (k, v))
        f.write("Subject: rh\nX-Hops: 8\n\nbody\n")
step = max(1, filler // (len(special) + 1))
for i, (frm, extra) in enumerate(special):
    for _ in range(step if i else 0):
        write("@alice", {})
    write(frm, extra)
while n < len(special) + filler:
    write("@alice", {})
rt = os.path.join(root, ".postmaster", "review-target")
os.makedirs(rt, exist_ok=True)
with open(os.path.join(rt, tid + ".env"), "w") as f:
    f.write("BRANCH=rh-branch\nSHA=%s\nVERSION=3\nSET_BY=@ken\nSET_AT=0\n" % v3)
PY
}

# The per-seat implementation this round replaced, frozen verbatim but for
# the names (old_*), as the reference the cached list must equal.
cat > "$work/old-refs.sh" <<'OLD'
old_pm_review_history_refs() {
    local project="$1" tid="$2"
    local -n out_ref="$3"
    out_ref=()
    local rt_file="$MAIL_ROOT/.postmaster/review-target/$tid.env" current=""
    [[ -f "$rt_file" ]] && current="$(fs_pm_env_get "$rt_file" VERSION)"
    [[ "$current" =~ ^[0-9]+$ ]] || current=""
    [[ -z "$current" ]] \
        || pm_review_history_pin "$project" "$tid" "review-v$current" "$(fs_pm_env_get "$rt_file" SHA)"
    local -A seen=()
    local f set_value version value from sha name branch pinned
    for f in "$MAIL_ROOT/threads/$tid"/*.msg; do
        [[ -e "$f" ]] || continue
        if [[ -n "$current" ]]; then
            set_value="$(pm_header "$f" X-Review-Target-Set)"
            version="$(pm_header "$f" X-Version)"
            sha="${set_value#* }"
            if [[ -n "$set_value" && "$version" =~ ^[1-9][0-9]*$ ]] \
                && [[ "$sha" =~ ^[0-9a-f]{40}$ && "$set_value" == "${set_value%% *} $sha" ]] \
                && (( version < current )); then
                name="review-v$version"
                pinned="$(git -C "$project" rev-parse --verify --quiet \
                    "refs/fork-sandbox/review/$tid/$name^{commit}" 2>/dev/null)" || pinned=""
                old_pm_review_history_add "$project" "$tid" "$name" "${pinned:-$sha}" seen "$3"
            fi
        fi
    done
    for f in "$MAIL_ROOT/threads/$tid"/*.msg; do
        [[ -e "$f" ]] || continue
        value="$(pm_header "$f" X-Upstream-Head)"
        [[ -n "$value" ]] || continue
        from="$(pm_header "$f" From)"
        "$FLEET" resolve "${from#@}" >/dev/null 2>&1 && continue
        branch="${value%% *}"
        sha="${value#* }"
        [[ "$value" == "$branch $sha" && -n "$branch" && "$sha" =~ ^[0-9a-f]{40}$ ]] || continue
        git check-ref-format --branch "$branch" >/dev/null 2>&1 || continue
        name="$(pm_header "$f" Message-ID)"
        name="head-$(printf '%s' "${name//-/}" | cut -c1-12)"
        old_pm_review_history_add "$project" "$tid" "$name" "$sha" seen "$3"
    done
}
old_pm_review_history_add() {
    local project="$1" tid="$2" name="$3" sha="$4"
    local -n seen_ref="$5"
    local -n list_ref="$6"
    [[ "$name" =~ ^[a-z][a-z0-9-]{0,30}$ ]] || return 0
    [[ -z "${seen_ref["$name"]:-}" ]] || return 0
    seen_ref["$name"]=1
    if ! git -C "$project" cat-file -e "$sha^{commit}" 2>/dev/null; then
        pm_event "review-history-missing thread=${tid:0:8} ref=$name"
        return 0
    fi
    pm_review_history_pin "$project" "$tid" "$name" "$sha"
    list_ref+=("$name=$sha")
}
OLD

# The real fleet script behind a wrapper that logs each resolve's name.
RH_RESOLVE_LOG="$work/resolve.log"
cat > "$work/fleet-wrap" <<EOF2
#!/usr/bin/env bash
[[ "\${1-}" != resolve ]] || printf '%s\n' "\${2-}" >> "$RH_RESOLVE_LOG"
exec "$FLEET" "\$@"
EOF2
chmod +x "$work/fleet-wrap"

# rh_run <mail-root> <script>: runs bash <script> with the postmaster and
# the reference sourced, FLEET wrapped, events on; prints its stdout.
rh_run() {
    local root="$1" script="$2"
    : > "$RH_RESOLVE_LOG"
    FORK_SANDBOX_MAIL_ROOT="$root" bash -c '
        source "$1"; source "$2"
        FLEET="$3"; PM_EVENTS_ENABLED=1
        eval "$4"' _ "$postmaster" "$work/old-refs.sh" "$work/fleet-wrap" "$script"
}

rh_tid="eeee0000-0000-4000-8000-000000000001"
rh_short="${rh_tid:0:8}"
new_scratch_root RH_ROOT
rh_store "$RH_ROOT" "$rh_tid" 40
new_root RH_PROJ_OLD
git clone -q --mirror "$RH_PROJ" "$RH_PROJ_OLD"
new_root RH_PROJ_NEW
git clone -q --mirror "$RH_PROJ" "$RH_PROJ_NEW"

# ============================================================
printf '\n== review history: the same list as the per-seat code ==\n'
# ============================================================

rh_out="$(rh_run "$RH_ROOT" '
    old_pm_review_history_refs "'"$RH_PROJ_OLD"'" "'"$rh_tid"'" o
    printf "OLD %s\n" "${o[@]}"
    pm_review_history_refs "'"$RH_PROJ_NEW"'" "'"$rh_tid"'" n
    printf "NEW %s\n" "${n[@]}"')"
rh_old="$(sed -n 's/^OLD //p' <<< "$rh_out")"
rh_new="$(sed -n 's/^NEW //p' <<< "$rh_out")"
check "equal: the cached code's list is the per-seat code's, in order" "$rh_old" "$rh_new"
rh_ha_id="$(sed -n 's/^\(head-[0-9a-f]*\)='"$sha_ha"'$/\1/p' <<< "$rh_new")"
check "equal: and it is review-v1 (first stamp), review-v2, then the two non-fleet heads" \
    "review-v1=$sha_v1 review-v2=$sha_v2 $rh_ha_id=$sha_ha" \
    "$(head -n3 <<< "$rh_new" | tr '\n' ' ' | sed 's/ $//')"
check "equal: four refs in all (no fleet head, no malformed or missing one)" 4 "$(grep -c . <<< "$rh_new")"
not_contains "equal: the fleet sender's head is not handed out" "$rh_new" "$sha_hk"
check "equal: the same pins are left behind" \
    "$(git -C "$RH_PROJ_OLD" for-each-ref --format='%(refname) %(objectname)' refs/fork-sandbox)" \
    "$(git -C "$RH_PROJ_NEW" for-each-ref --format='%(refname) %(objectname)' refs/fork-sandbox)"
check "equal: the current version is pinned from the state file" "$sha_v3" \
    "$(git -C "$RH_PROJ_NEW" rev-parse "refs/fork-sandbox/review/$rh_tid/review-v3")"

# ============================================================
printf '\n== review history: eight seats in one pass compute it once ==\n'
# ============================================================

new_root RH_PROJ8
git clone -q --mirror "$RH_PROJ" "$RH_PROJ8"
rh_out="$(rh_run "$RH_ROOT" '
    for s in 1 2 3 4 5 6 7 8; do
        pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l
        printf "SEAT%s %s\n" "$s" "${l[*]}"
    done')"
check "once: eight seats resolve each distinct upstream-head sender once" \
    "ci-demo ci-other ken" "$(sort "$RH_RESOLVE_LOG" | tr '\n' ' ' | sed 's/ $//')"
check "once: every seat gets the same list" 1 \
    "$(sed -n 's/^SEAT[0-9] //p' <<< "$rh_out" | sort -u | wc -l)"
check "once: the same list as the reference" "$(tr '\n' ' ' <<< "$rh_old" | sed 's/ $//')" \
    "$(sed -n 's/^SEAT1 //p' <<< "$rh_out")"
check "once: the two missing heads are reported once each, not once per seat" 2 \
    "$(grep -c "^pm review-history-missing thread=$rh_short ref=head-" <<< "$rh_out")"
check "once: as two distinct refs" 2 \
    "$(grep "^pm review-history-missing" <<< "$rh_out" | sort -u | wc -l)"
# The reference, for contrast: a resolve per upstream-head message per seat.
rh_run "$RH_ROOT" '
    for s in 1 2 3 4 5 6 7 8; do old_pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l; done' >/dev/null
check "once: (the per-seat code resolved 6 heads x 8 seats)" 48 "$(wc -l < "$RH_RESOLVE_LOG")"

rh_out="$(rh_run "$RH_ROOT" '
    pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l
    pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l
    pm_review_history_reset
    pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l
    pm_review_history_refs "'"$RH_PROJ8"'" "'"$rh_tid"'" l')"
check "once: a new pass reports the missing heads again, once each" 4 \
    "$(grep -c "^pm review-history-missing thread=$rh_short ref=head-" <<< "$rh_out")"
check "once: and resolves afresh, once per sender" 6 "$(wc -l < "$RH_RESOLVE_LOG")"

# ============================================================
printf '\n== review history: what invalidates the cached list ==\n'
# ============================================================

# Each step changes one input between two calls in the same pass and prints
# the list after it; the reference is run fresh on the same state.
new_scratch_root RH_ROOT2
rh_store "$RH_ROOT2" "$rh_tid" 10
new_root RH_PROJ_INV
git clone -q --mirror "$RH_PROJ" "$RH_PROJ_INV"
rh_thread="$RH_ROOT2/threads/$rh_tid"
rh_new_msg="$rh_thread/900-ffff0000-0000-4000-8000-000000000900.msg"
rh_rt="$RH_ROOT2/.postmaster/review-target/$rh_tid.env"
rh_out="$(rh_run "$RH_ROOT2" '
    p="'"$RH_PROJ_INV"'" t="'"$rh_tid"'"
    show() { pm_review_history_refs "$p" "$t" l; printf "%s %s\n" "$1" "${l[*]}"; }
    show A
    printf "Message-ID: ffff0000-0000-4000-8000-000000000900\nFrom: @ci-demo\nX-Upstream-Head: feature/n '"$sha_new"'\n\nb\n" > "'"$rh_new_msg"'"
    show B
    sed -i "s/^VERSION=3$/VERSION=4/; s/^SHA=.*/SHA='"$sha_v4"'/" "'"$rh_rt"'"
    show C
    rm -- "'"$rh_new_msg"'"
    show D
    git -C "$p" fetch -q "'"$RH_SIDE"'" "'"$sha_late"'" 2>/dev/null
    show E
    old_pm_review_history_refs "$p" "$t" o
    printf "REF %s\n" "${o[*]}"')"
rh_A="$(sed -n 's/^A //p' <<< "$rh_out")"
rh_B="$(sed -n 's/^B //p' <<< "$rh_out")"
rh_C="$(sed -n 's/^C //p' <<< "$rh_out")"
rh_D="$(sed -n 's/^D //p' <<< "$rh_out")"
rh_E="$(sed -n 's/^E //p' <<< "$rh_out")"
check "invalidate: a message added to the thread adds its head" \
    "$rh_A head-ffff00000000=$sha_new" "$rh_B"
check "invalidate: a review-target version bump hands out the old current version" \
    "review-v1=$sha_v1 review-v2=$sha_v2 review-v3=$sha_v3" "$(cut -d' ' -f1-3 <<< "$rh_C")"
check "invalidate: and pins the new current one" "$sha_v4" \
    "$(git -C "$RH_PROJ_INV" rev-parse "refs/fork-sandbox/review/$rh_tid/review-v4")"
not_contains "invalidate: a message removed from the thread drops its head" "$rh_D" "$sha_new"
contains "invalidate: a once-missing sha the repo now holds is handed out at once" "$rh_E" "=$sha_late"
check "invalidate: the final list is the reference's on the same state" \
    "$(sed -n 's/^REF //p' <<< "$rh_out")" "$rh_E"

# ============================================================
printf '\n== review history: a ~300-message thread, eight seats (timing) ==\n'
# ============================================================

# Not a check: the before/after cost of eight seats' history refs on a long
# thread, printed for the record (and for the report of the change).
new_scratch_root RH_ROOT3
rh_store "$RH_ROOT3" "$rh_tid" 295
new_root RH_PROJ_T
git clone -q --mirror "$RH_PROJ" "$RH_PROJ_T"
rh_out="$(rh_run "$RH_ROOT3" '
    p="'"$RH_PROJ_T"'" t="'"$rh_tid"'"
    t0=$EPOCHREALTIME
    for s in 1 2 3 4 5 6 7 8; do old_pm_review_history_refs "$p" "$t" l; done
    t1=$EPOCHREALTIME
    for s in 1 2 3 4 5 6 7 8; do pm_review_history_refs "$p" "$t" l; done
    t2=$EPOCHREALTIME
    printf "TIME before=%.2fs after=%.2fs\n" "$(bc <<< "$t1 - $t0")" "$(bc <<< "$t2 - $t1")"' 2>/dev/null)"
ok "timing: 305 messages, 8 seats: $(sed -n 's/^TIME //p' <<< "$rh_out")"

# ============================================================
printf '\n== review history: two k8s seats woken by one message, one pass ==\n'
# ============================================================

new_scratch_root FORK_SANDBOX_MAIL_ROOT
export FORK_SANDBOX_MAIL_ROOT
rh_head_sha="$(uh_commit feature/rh-int)"
rh_int_mid="$(send_msg '@carol' '@karen,@kit' 'rh topic' 'kick off')"
rh_int_tid="$(thread_of "$rh_int_mid")"
reply_msg '@ci-demo' "$rh_int_mid" 'pushed' --to '@karen,@kit' --upstream-head "feature/rh-int:$rh_head_sha" >/dev/null
reply_msg '@ci-demo' "$rh_int_mid" 'pushed a lost one' --to '@karen,@kit' --upstream-head "feature/rh-lost:$sha_gone" >/dev/null
: > "$STUB_ARGV_LOG"
once
check "deliver: both seats were spawned" 2 "$(grep -c -- '^--k8s$' "$STUB_ARGV_LOG")"
rh_int_refs="$(extra_refs | grep '^head-')"
check "deliver: each seat got the same one head ref" 2 "$(grep -c "=$rh_head_sha\$" <<< "$rh_int_refs")"
check "deliver: the lost head is reported once in the pass, not once per seat" 1 \
    "$(grep -c "^pm review-history-missing thread=${rh_int_tid:0:8} ref=head-" "$work/once.out")"

finish_suite
