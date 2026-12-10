#!/usr/bin/env bash
# fork-sandbox-mail-test.sh — Exercise fork-sandbox-mail.sh: send, reply,
# show, tree, list, inbox, seen, against a throwaway mail root.
#
# Usage: tests/fork-sandbox-mail-test.sh
#
# Runs entirely offline against a temp FORK_SANDBOX_MAIL_ROOT -- never the
# real default path.

set -uo pipefail

repo_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
mail="$repo_dir/scripts/fork-sandbox-mail.sh"

pass=0
fail=0
tmpdirs=()

cleanup() {
    local d
    for d in "${tmpdirs[@]-}"; do
        [[ -n "$d" && -d "$d" ]] && rm -rf -- "$d"
    done
}
trap cleanup EXIT

ok() { printf '  ok    %s\n' "$1"; pass=$(( pass + 1 )); }
no() { printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; fail=$(( fail + 1 )); }

check() {
    local label="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        ok "$label"
    else
        no "$label" "expected '$expected', got '$actual'"
    fi
}

contains() {
    local label="$1" haystack="$2" needle="$3"
    case "$haystack" in
        *"$needle"*) ok "$label" ;;
        *) no "$label" "'$needle' not found in: $haystack" ;;
    esac
}

refuses() {
    local label="$1"; shift
    local out rc
    out="$("$@" 2>&1)"; rc=$?
    if (( rc == 0 )); then
        no "$label" "it succeeded; output: $out"
    else
        ok "$label"
    fi
}

# Sets $1 to a fresh temp dir and registers it for cleanup. A nameref
# out-param, not a printf-and-capture return: "$(new_root)" would run the
# body in a command-substitution subshell, where "tmpdirs+=" only updates
# the subshell's copy and the dir would never actually get tracked.
new_root() {
    local -n out_ref="$1"
    out_ref="$(mktemp -d)"
    tmpdirs+=("$out_ref")
}

work="$(mktemp -d)"
tmpdirs+=("$work")
cd "$work" || exit 1

printf '== send ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT

id1="$("$mail" send --from @alice --to @bob --subject "Hello" --body - <<< "hi there" 2>diag.txt)"
rc=$?
check "send exits 0" "0" "$rc"

thread_dir="$FORK_SANDBOX_MAIL_ROOT/threads/$id1"
check "thread dir exists, named after the root id" "1" "$([[ -d "$thread_dir" ]] && echo 1 || echo 0)"
check "one message file, 001- prefixed" "1" "$(find "$thread_dir" -maxdepth 1 -name "001-*.msg" | wc -l)"

raw1="$("$mail" show "$id1")"
contains "header: Message-ID" "$raw1" "Message-ID: $id1"
contains "header: Thread-ID equals Message-ID on a root" "$raw1" "Thread-ID: $id1"
contains "header: From" "$raw1" "From: @alice"
contains "header: To" "$raw1" "To: @bob"
contains "header: Subject" "$raw1" "Subject: Hello"
contains "header: X-Hops defaults to 8" "$raw1" "X-Hops: 8"
contains "body carries through" "$raw1" "hi there"
case "$raw1" in
    *"In-Reply-To:"*) no "a new thread has no In-Reply-To" ;;
    *) ok "a new thread has no In-Reply-To" ;;
esac

printf '\n== send: Cc, --hops, body from a file ==\n'

echo "file body" > body.txt
id_cc="$("$mail" send --from @alice --to @bob --cc @carol --subject "Cc'd" --body body.txt --hops 3 2>diag.txt)"
raw_cc="$("$mail" show "$id_cc")"
contains "Cc header present" "$raw_cc" "Cc: @carol"
contains "--hops override" "$raw_cc" "X-Hops: 3"
contains "body from a file matches body from stdin behavior" "$raw_cc" "file body"

printf '\n== reply threading ==\n'

id2="$("$mail" reply --from @bob --reply-to "$id1" --body - <<< "hi back" 2>diag.txt)"
rc=$?
check "reply exits 0" "0" "$rc"
check "reply lands in the same thread dir" "1" "$([[ -d "$thread_dir" ]] && find "$thread_dir" -maxdepth 1 -name "002-*.msg" | wc -l)"

raw2="$("$mail" show "$id2")"
contains "reply: Thread-ID equals the root" "$raw2" "Thread-ID: $id1"
contains "reply: In-Reply-To names the parent" "$raw2" "In-Reply-To: $id1"
contains "reply: References carries the parent" "$raw2" "References: $id1"
contains "reply: default subject prefixes Re: once" "$raw2" "Subject: Re: Hello"
contains "reply: reply-all default To is the sender minus itself" "$raw2" "To: @alice"

id3="$("$mail" reply --from @alice --reply-to "$id2" --body - <<< "again" 2>diag.txt)"
raw3="$("$mail" show "$id3")"
contains "grandchild: In-Reply-To names its direct parent" "$raw3" "In-Reply-To: $id2"
contains "grandchild: References has both ancestors" "$raw3" "References: $id1 $id2"
contains "grandchild: Re: is not doubled" "$raw3" "Subject: Re: Hello"
case "$raw3" in
    *"Re: Re:"*) no "grandchild subject has no doubled Re:" ;;
    *) ok "grandchild subject has no doubled Re:" ;;
esac
check "grandchild lands as 003" "1" "$(find "$thread_dir" -maxdepth 1 -name "003-*.msg" | wc -l)"

printf '\n== lookup by id ==\n'

# The lookup opens only files named for the id, so a store of thousands of
# messages answers in one glob instead of a header read per file.
fid_id="$("$mail" send --from @alice --to @bob --subject "Find" --body - <<< "x" 2>diag.txt)"
fid_dir="$FORK_SANDBOX_MAIL_ROOT/threads/$fid_id"
fid_stray="$(cat /proc/sys/kernel/random/uuid)"
sed "s/^Message-ID: .*/Message-ID: $fid_stray/" "$fid_dir/001-$fid_id.msg" > "$fid_dir/099-misnamed.msg"
refuses "a message whose file is not named for its id is not found" "$mail" show "$fid_stray"
rm -f -- "$fid_dir/099-misnamed.msg"
refuses "an id matching only the tail of a file name is not found" "$mail" show "${fid_id: -12}"
refuses "a glob-shaped id is not found" "$mail" show '*'
refuses "a path-shaped id is not found" "$mail" show "../$fid_id"
refuses "reply to a glob-shaped id is refused" "$mail" reply --from @bob --reply-to '*' --body - <<< "x"
contains "the id itself is still found" "$("$mail" show "$fid_id")" "Message-ID: $fid_id"

printf '\n== reply-all and explicit --to ==\n'

id_multi="$("$mail" send --from @alice --to @bob,@dave --cc @carol --subject "Group" --body - <<< "hi all" 2>diag.txt)"
id_reply_all="$("$mail" reply --from @bob --reply-to "$id_multi" --body - <<< "reply all" 2>diag.txt)"
raw_ra="$("$mail" show "$id_reply_all")"
contains "reply-all includes original From" "$raw_ra" "@alice"
contains "reply-all includes other To addresses" "$raw_ra" "@dave"
contains "reply-all includes Cc addresses" "$raw_ra" "@carol"
case "$raw_ra" in
    *"To: "*"@bob"*) no "reply-all excludes the replying sender" "$raw_ra" ;;
    *) ok "reply-all excludes the replying sender" ;;
esac

id_explicit="$("$mail" reply --from @bob --reply-to "$id_multi" --to @dave --body - <<< "just dave" 2>diag.txt)"
raw_explicit="$("$mail" show "$id_explicit")"
check "explicit --to overrides reply-all" "To: @dave" "$(grep '^To:' <<< "$raw_explicit")"

id_rep_send="$("$mail" send --from @alice --to @bob --to @dave,@erin --cc @carol --cc @frank --subject "Repeat" --body - <<< "x" 2>diag.txt)"
raw_rep_send="$("$mail" show "$id_rep_send")"
check "send: repeated --to accumulates" "To: @bob, @dave, @erin" "$(grep '^To:' <<< "$raw_rep_send")"
check "send: repeated --cc accumulates" "Cc: @carol, @frank" "$(grep '^Cc:' <<< "$raw_rep_send")"
id_rep_reply="$("$mail" reply --from @bob --reply-to "$id_multi" --to @alice --to @dave --cc @carol --cc @erin --body - <<< "y" 2>diag.txt)"
raw_rep_reply="$("$mail" show "$id_rep_reply")"
check "reply: repeated --to accumulates" "To: @alice, @dave" "$(grep '^To:' <<< "$raw_rep_reply")"
check "reply: repeated --cc accumulates" "Cc: @carol, @erin" "$(grep '^Cc:' <<< "$raw_rep_reply")"

printf '\n== X-Hops copy on reply ==\n'

id_hops="$("$mail" send --from @alice --to @bob --subject "Hops" --body - --hops 2 <<< "x" 2>diag.txt)"
id_hops_reply="$("$mail" reply --from @bob --reply-to "$id_hops" --body - <<< "y" 2>diag.txt)"
raw_hops_reply="$("$mail" show "$id_hops_reply")"
contains "reply copies parent's X-Hops verbatim" "$raw_hops_reply" "X-Hops: 2"

printf '\n== one-way mail: send without --from is From: @noreply ==\n'

ow_id="$("$mail" send --to @bob --cc @carol --subject "One way" --body - <<< "no reply expected" 2>diag.txt)"
rc=$?
check "send without --from exits 0" "0" "$rc"
ow_raw="$("$mail" show "$ow_id")"
check "send without --from stamps From: @noreply" "From: @noreply" "$(grep '^From:' <<< "$ow_raw")"
check "send without --from: To as given" "To: @bob" "$(grep '^To:' <<< "$ow_raw")"
check "send without --from: Cc as given" "Cc: @carol" "$(grep '^Cc:' <<< "$ow_raw")"
check "send without --from: Subject as given" "Subject: One way" "$(grep '^Subject:' <<< "$ow_raw")"
check "send without --from: body as given" "no reply expected" "$(sed '1,/^$/d' <<< "$ow_raw")"
check "send without --from adds no other marker header" "" "$(grep -i '^X-One-Way' <<< "$ow_raw")"
check "a one-way message is in its recipient's inbox" "$ow_id" "$("$mail" inbox bob | cut -f1 | grep -x "$ow_id")"
ow_out="$(FORK_SANDBOX_MAIL_REQUIRE_FROM=1 "$mail" send --to @bob --subject x --body /etc/hostname 2>&1)"; rc=$?
check "FORK_SANDBOX_MAIL_REQUIRE_FROM=1 keeps a missing --from refused" "1" "$rc"
contains "that refusal names --from" "$ow_out" "--from is required"
ow_explicit="$("$mail" send --from @noreply --to @bob --subject "Explicit" --body - <<< "x" 2>diag.txt)"
check "explicit --from @noreply means the same" "From: @noreply" "$("$mail" show "$ow_explicit" | grep '^From:')"

ow_reply="$("$mail" reply --from @bob --reply-to "$ow_id" --body - <<< "answer" 2>diag.txt)"
rc=$?
check "reply to a one-way message with other participants exits 0" "0" "$rc"
check "reply-all drops @noreply, keeps the others" "To: @carol" "$("$mail" show "$ow_reply" | grep '^To:')"

ow_solo="$("$mail" send --to @bob --subject "Solo" --body - <<< "x" 2>diag.txt)"
ow_count() { find "$FORK_SANDBOX_MAIL_ROOT/threads" -name '*.msg' | wc -l | tr -d ' '; }
ow_before="$(ow_count)"
ow_out="$("$mail" reply --from @bob --reply-to "$ow_solo" --body - <<< "answer" 2>&1)"; rc=$?
check "reply to a one-way message with nobody left exits 1" "1" "$rc"
contains "the refusal says the message is one-way" "$ow_out" "one-way"
contains "the refusal says there is no return address" "$ow_out" "no return address"
check "the refusal is one line" "1" "$(printf '%s\n' "$ow_out" | wc -l | tr -d ' ')"
check "the refused reply stores nothing" "$ow_before" "$(ow_count)"
ow_to="$("$mail" reply --from @bob --reply-to "$ow_solo" --to @dave --body - <<< "fwd" 2>diag.txt)"
check "an explicit --to still replies to a one-way message" "To: @dave" "$("$mail" show "$ow_to" | grep '^To:')"

for ow_bad in @noreply @noreply:alpha; do
    refuses "send refuses $ow_bad in --to" "$mail" send --from @alice --to "@bob,$ow_bad" --subject x --body /etc/hostname
    refuses "send refuses $ow_bad in --cc" "$mail" send --from @alice --to @bob --cc "$ow_bad" --subject x --body /etc/hostname
    refuses "reply refuses $ow_bad in --to" "$mail" reply --from @alice --reply-to "$id1" --to "$ow_bad" --body /etc/hostname
    refuses "reply refuses $ow_bad in --cc" "$mail" reply --from @alice --reply-to "$id1" --to @bob --cc "$ow_bad" --body /etc/hostname
done
ow_out="$("$mail" send --from @alice --to @noreply --subject x --body /etc/hostname 2>&1)"
check "the recipient refusal is one line" "1" "$(printf '%s\n' "$ow_out" | wc -l | tr -d ' ')"
check "refused @noreply recipients stored nothing" "$(( ow_before + 1 ))" "$(ow_count)"

printf '\n== address validation ==\n'

refuses "rejects a bare name with no @" "$mail" send --from alice --to @bob --subject x --body -
refuses "rejects an uppercase address" "$mail" send --from @Alice --to @bob --subject x --body -
refuses "rejects a leading hyphen" "$mail" send --from @-alice --to @bob --subject x --body -
refuses "rejects an empty address" "$mail" send --from @ --to @bob --subject x --body -
refuses "rejects an address with embedded spaces" "$mail" send --from "@al ice" --to @bob --subject x --body -
refuses "rejects a malformed --to" "$mail" send --from @alice --to bob --subject x --body -

printf '\n== address list trimming ==\n'

id_trim_comma="$("$mail" send --from @alice --to "@bob, @carol" --subject x --body - <<< "y" 2>diag.txt)"
rc=$?
check "', '-separated --to is accepted" "0" "$rc"
raw_trim_comma="$("$mail" show "$id_trim_comma")"
check "', '-separated --to is stored normalized" "To: @bob, @carol" "$(grep '^To:' <<< "$raw_trim_comma")"

id_trim_tab="$("$mail" send --from @alice --to $'@bob,\t@carol' --cc $'@dave, \t@erin' --subject x --body - <<< "y" 2>diag.txt)"
rc=$?
check "tab-padded --to/--cc are accepted" "0" "$rc"
raw_trim_tab="$("$mail" show "$id_trim_tab")"
check "tab-padded --to is stored normalized" "To: @bob, @carol" "$(grep '^To:' <<< "$raw_trim_tab")"
check "tab-padded --cc is stored normalized" "Cc: @dave, @erin" "$(grep '^Cc:' <<< "$raw_trim_tab")"

refuses "an empty element between commas is still rejected" "$mail" send --from @alice --to "@bob,,@carol" --subject x --body -
refuses "a whitespace-only element between commas is still rejected" "$mail" send --from @alice --to "@bob, ,@carol" --subject x --body -

id_trim_reply="$("$mail" reply --from @bob --reply-to "$id1" --to "@alice, @carol" --body - <<< "z" 2>diag.txt)"
rc=$?
check "', '-separated reply --to is accepted" "0" "$rc"
raw_trim_reply="$("$mail" show "$id_trim_reply")"
check "', '-separated reply --to is stored normalized" "To: @alice, @carol" "$(grep '^To:' <<< "$raw_trim_reply")"

printf '\n== inbox and seen ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
i1="$("$mail" send --from @alice --to @bob --subject "To bob" --body - <<< "m1" 2>diag.txt)"
i2="$("$mail" send --from @alice --to @carol --cc @bob --subject "Cc bob" --body - <<< "m2" 2>diag.txt)"
i3="$("$mail" send --from @alice --to @dave --subject "Not for bob" --body - <<< "m3" 2>diag.txt)"

inbox_bob="$("$mail" inbox bob)"
contains "inbox: message addressed via To shows To" "$inbox_bob" "$(printf '%s\t%s\tTo' "$i1" "$i1")"
contains "inbox: message addressed via Cc shows Cc" "$inbox_bob" "$(printf '%s\t%s\tCc' "$i2" "$i2")"
case "$inbox_bob" in
    *"$i3"*) no "inbox: unaddressed message is excluded" "$inbox_bob" ;;
    *) ok "inbox: unaddressed message is excluded" ;;
esac

check "inbox for an unknown agent is empty, not an error" "" "$("$mail" inbox nobody)"

"$mail" seen bob "$i1"
inbox_bob2="$("$mail" inbox bob)"
case "$inbox_bob2" in
    *"$i1"*) no "seen: a seen message is filtered from inbox" "$inbox_bob2" ;;
    *) ok "seen: a seen message is filtered from inbox" ;;
esac
contains "inbox --all still shows seen messages" "$("$mail" inbox bob --all)" "$i1"

"$mail" seen bob "$i1" "$i2"
seen_file="$FORK_SANDBOX_MAIL_ROOT/agents/bob/seen"
check "seen: creates the agent's seen path" "1" "$([[ -f "$seen_file" ]] && echo 1 || echo 0)"
check "seen: dedups repeated ids" "1" "$(grep -c "^$i1\$" "$seen_file")"
check "seen: records multiple ids" "2" "$(wc -l < "$seen_file")"

printf '\n== attachments ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
echo "a screenshot, pretend" > shot.png
att_id="$("$mail" send --from @alice --to @bob --subject "With attachment" --body - --attach shot.png <<< "see attached" 2>diag.txt)"
rc=$?
check "send --attach exits 0" "0" "$rc"
check "attachment is copied into the thread's attachments dir" "1" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$att_id/attachments" -name 'shot.png' | wc -l)"
raw_att="$("$mail" show "$att_id")"
contains "X-Attachment header names the file" "$raw_att" "X-Attachment: attachments/shot.png"

tree_att="$("$mail" tree "$att_id")"
contains "tree marks the attachment with 📎" "$tree_att" "📎"

big="$work/big-attachment.bin"
dd if=/dev/zero of="$big" bs=1M count=5 >/dev/null 2>&1
out="$("$mail" send --from @alice --to @bob --subject "Too big" --body - --attach "$big" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then ok "refuses an attachment over the 4 MiB cap"; else no "refuses an attachment over the 4 MiB cap" "it succeeded"; fi
contains "the cap refusal names the byte cap" "$out" "4194304"

"$mail" reply --from @bob --reply-to "$att_id" --body - --attach shot.png <<< "same content" >/dev/null 2>diag.txt
rc=$?
check "same-basename-same-content attachment is accepted" "0" "$rc"

echo "different content" > shot2.png
mv shot2.png shot.png
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - --attach shot.png <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "refuses a same-basename attachment with different content"
else
    no "refuses a same-basename attachment with different content" "it succeeded"
fi
contains "the collision refusal names the colliding path" "$out" "attachments/shot.png"

printf '\n== attachments: a later refusal stages nothing, not even an earlier clean attachment ==\n'

# All of send/reply's attachment refusals are checked before any `cp` runs
# (fork-sandbox-mail.sh's mail_stage_attachments), so a reply with a clean
# attachment followed by one that gets refused must stage *neither* -- if
# the hoist ever regresses to a per-attachment check-then-cp loop, the
# first, clean attachment would already be copied by the time the second
# one's check fails. A single-attachment refusal can't witness that
# regression (its own check already ran before its own cp, hoisted or
# not), so each case here pairs a fresh clean attachment with the failing
# one. Reusing $att_id (an existing thread) makes the leak permanent and
# visible, unlike testing against a brand-new thread with nothing staged.
attach_files_before="$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

echo "clean, not-found case" > "$work/clean-notfound.txt"
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - \
    --attach "$work/clean-notfound.txt" --attach "$work/does-not-exist.bin" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "reply refuses an attachment that does not exist"
else
    no "reply refuses an attachment that does not exist" "it succeeded"
fi
check "the not-found refusal staged no attachment, including the earlier clean one" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

echo "clean, over-cap case" > "$work/clean-overcap.txt"
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - \
    --attach "$work/clean-overcap.txt" --attach "$big" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "reply refuses an attachment over the 4 MiB cap"
else
    no "reply refuses an attachment over the 4 MiB cap" "it succeeded"
fi
check "the over-cap refusal staged no attachment, including the earlier clean one" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

# shot.png (in $work) holds "different content" from earlier in this file --
# still a cross-message collision against attachments/shot.png.
echo "clean, collision case" > "$work/clean-collision.txt"
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - \
    --attach "$work/clean-collision.txt" --attach shot.png <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "reply refuses a cross-message basename collision"
else
    no "reply refuses a cross-message basename collision" "it succeeded"
fi
check "the cross-message collision refusal staged no attachment, including the earlier clean one" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

printf '\n== attachments: two --attach args in one command sharing a basename are refused ==\n'

mkdir -p "$work/dup-a" "$work/dup-b"
echo "dup content a" > "$work/dup-a/dup.txt"
echo "dup content b" > "$work/dup-b/dup.txt"
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - \
    --attach "$work/dup-a/dup.txt" --attach "$work/dup-b/dup.txt" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "refuses two --attach args in one command sharing a basename with different content"
else
    no "refuses two --attach args in one command sharing a basename with different content" "it succeeded"
fi
contains "the same-invocation collision refusal names the shared basename" "$out" "attachments/dup.txt"
check "the same-invocation collision refusal staged no attachment" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

printf '\n== attachments: two --attach args in one command sharing a basename with IDENTICAL content is allowed and de-duplicated ==\n'

mkdir -p "$work/samedup-a" "$work/samedup-b"
echo "same bytes" > "$work/samedup-a/samedup.txt"
echo "same bytes" > "$work/samedup-b/samedup.txt"
samedup_id="$("$mail" reply --from @bob --reply-to "$att_id" --body - \
    --attach "$work/samedup-a/samedup.txt" --attach "$work/samedup-b/samedup.txt" <<< "x" 2>diag.txt)"
rc=$?
check "identical-content duplicate --attach exits 0" "0" "$rc"
raw_samedup="$("$mail" show "$samedup_id")"
check "identical-content duplicate --attach yields exactly one X-Attachment header" "1" \
    "$(grep -c '^X-Attachment:' <<< "$raw_samedup")"
contains "the X-Attachment header names the shared basename" "$raw_samedup" "X-Attachment: attachments/samedup.txt"
check "exactly one file is staged for the shared basename" "1" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/samedup.txt' -type f | wc -l)"

printf '\n== attachments: multiple clean attachments ==\n'

echo "file a" > "attach,a.txt"
echo "file b" > "attach b.txt"
multi_id="$("$mail" send --from @alice --to @bob --subject "Two attachments" --body - \
    --attach "attach,a.txt" --attach "attach b.txt" <<< "see both" 2>diag.txt)"
rc=$?
check "send with two --attach exits 0" "0" "$rc"
raw_multi="$("$mail" show "$multi_id")"
check "one X-Attachment header per file" "2" \
    "$(grep -c '^X-Attachment:' <<< "$raw_multi")"
contains "X-Attachment header names the first file (basename has a comma)" "$raw_multi" "X-Attachment: attachments/attach,a.txt"
contains "X-Attachment header names the second file (basename has a space)" "$raw_multi" "X-Attachment: attachments/attach b.txt"

printf '\n== attachments: a newline in the basename is refused ==\n'

# `read -ra` (used to split the '/'-joined staged-basename list back apart)
# stops at the first newline, so a newline inside a basename would
# silently truncate that list and drop a later attachment's header.
nl_file="$work/$(printf 'evil\nname.txt')"
printf 'content\n' > "$nl_file"

msgs_before="$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"
attach_files_before="$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

out="$("$mail" send --from @alice --to @bob --subject "NL attach" --body - --attach "$nl_file" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "send refuses an attachment with a newline in its basename"
else
    no "send refuses an attachment with a newline in its basename" "it succeeded"
fi
check "the refused send wrote no new message" "$msgs_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"
check "the refused send staged no attachment" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

reply_msgs_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$att_id" -maxdepth 1 -name '*.msg' | wc -l)"
out="$("$mail" reply --from @bob --reply-to "$att_id" --body - --attach "$nl_file" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "reply refuses an attachment with a newline in its basename"
else
    no "reply refuses an attachment with a newline in its basename" "it succeeded"
fi
check "the refused reply wrote no new message in the thread" "$reply_msgs_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads/$att_id" -maxdepth 1 -name '*.msg' | wc -l)"
check "the refused reply staged no attachment" "$attach_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -path '*/attachments/*' -type f | wc -l)"

printf '\n== show on a missing id ==\n'

refuses "show fails on an id that matches nothing" "$mail" show "not-a-real-id"

printf '\n== body from stdin vs from a file ==\n'

echo "same body" > samebody.txt
id_file="$("$mail" send --from @alice --to @bob --subject "Via file" --body samebody.txt 2>diag.txt)"
id_stdin="$("$mail" send --from @alice --to @bob --subject "Via stdin" --body - <<< "same body" 2>diag.txt)"
body_file="$("$mail" show "$id_file" | tail -n1)"
body_stdin="$("$mail" show "$id_stdin" | tail -n1)"
check "stdin and file bodies produce identical content" "$body_file" "$body_stdin"

printf '\n== sequential replies get distinct, increasing seq numbers ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
root_id="$("$mail" send --from @alice --to @bob --subject "Seq" --body - <<< "root" 2>diag.txt)"
for _ in 1 2 3 4; do
    "$mail" reply --from @bob --reply-to "$root_id" --body - <<< "reply" >/dev/null 2>diag.txt
done
mapfile -t seqs < <(find "$FORK_SANDBOX_MAIL_ROOT/threads/$root_id" -maxdepth 1 -name '*.msg' -printf '%f\n' | sort | sed -n 's/^\([0-9]\{3\}\)-.*/\1/p')
check "five messages produced five distinct seq prefixes" "5" "${#seqs[@]}"
expected=("001" "002" "003" "004" "005")
if [[ "${seqs[*]}" == "${expected[*]}" ]]; then
    ok "seq numbers are strictly increasing and gap-free"
else
    no "seq numbers are strictly increasing and gap-free" "got: ${seqs[*]}"
fi

printf '\n== concurrent replies still get distinct, gap-free seq numbers ==\n'

seq_root="$FORK_SANDBOX_MAIL_ROOT"
new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
conc_root="$("$mail" send --from @alice --to @bob --subject "Concurrent" --body - <<< "root" 2>diag.txt)"
conc_n=12
for _ in $(seq 1 "$conc_n"); do
    "$mail" reply --from @bob --reply-to "$conc_root" --body - <<< "reply" >/dev/null 2>diag.txt &
done
wait
mapfile -t conc_seqs < <(find "$FORK_SANDBOX_MAIL_ROOT/threads/$conc_root" -maxdepth 1 -name '*.msg' -printf '%f\n' | sort | sed -n 's/^\([0-9]\{3\}\)-.*/\1/p')
conc_expected=()
for i in $(seq 1 "$(( conc_n + 1 ))"); do
    conc_expected+=("$(printf '%03d' "$i")")
done
check "concurrent replies produce as many distinct seq prefixes as messages" "$(( conc_n + 1 ))" "${#conc_seqs[@]}"
if [[ "${conc_seqs[*]}" == "${conc_expected[*]}" ]]; then
    ok "concurrent seq numbers are exactly 001..00N, no dupes or gaps"
else
    no "concurrent seq numbers are exactly 001..00N, no dupes or gaps" "got: ${conc_seqs[*]}"
fi
export FORK_SANDBOX_MAIL_ROOT="$seq_root"

printf '\n== list ==\n'

list_out="$("$mail" list)"
contains "list shows the thread id" "$list_out" "$root_id"
contains "list shows the message count" "$list_out" "$(printf '%s\t5\t' "$root_id")"

printf '\n== dispatcher wiring ==\n'

dispatcher="$repo_dir/scripts/fork-sandbox"
if [[ -x "$dispatcher" ]]; then
    disp_list_out="$("$dispatcher" mail list 2>diag.txt)"
    check "fork-sandbox mail list routes to the mail script" "$list_out" "$disp_list_out"
    disp_help="$("$dispatcher" mail --help 2>&1)"
    contains "fork-sandbox mail --help reaches the mail script's header" "$disp_help" "fork-sandbox-mail.sh"
else
    no "dispatcher wiring" "scripts/fork-sandbox is not executable"
fi

printf '\n== --header: repeatable custom X- headers on send ==\n'

hdr_id="$("$mail" send --from @alice --to @bob --subject "With headers" --body - \
    --header 'X-AI-Persona: reviewer' --header 'X-AI-Model: test-model' <<< "see headers" 2>diag.txt)"
rc=$?
check "send with two --header exits 0" "0" "$rc"
raw_hdr="$("$mail" show "$hdr_id")"
contains "stored message carries the first --header" "$raw_hdr" "X-AI-Persona: reviewer"
contains "stored message carries the second --header" "$raw_hdr" "X-AI-Model: test-model"

printf '\n== --header: a newline in the value is refused ==\n'

msgs_before="$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"
out="$("$mail" send --from @alice --to @bob --subject "NL header" --body - \
    --header "$(printf 'X-AI-Persona: bad\nvalue')" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "send refuses a --header value containing a newline"
else
    no "send refuses a --header value containing a newline" "it succeeded"
fi
check "the refused send wrote no new message" "$msgs_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"

printf '\n== --header: a non-X header name is refused ==\n'

refuses "send refuses --header naming a core header (Subject)" \
    "$mail" send --from @alice --to @bob --subject "Bad header" --body - --header 'Subject: hijack' <<< "x"

printf '\n== --header: reserved header names are refused ==\n'

refuses "send refuses --header X-Hops (store-owned)" \
    "$mail" send --from @alice --to @bob --subject "Reserved" --body - --header 'X-Hops: 99' <<< "x"
refuses "send refuses --header X-Attachment (store-owned)" \
    "$mail" send --from @alice --to @bob --subject "Reserved" --body - --header 'X-Attachment: attachments/x' <<< "x"

printf '\n== --header: same validation applies on reply ==\n'

reply_hdr_id="$("$mail" reply --from @bob --reply-to "$hdr_id" --body - \
    --header 'X-AI-Persona: reviewer' <<< "reply with header" 2>diag.txt)"
rc=$?
check "reply with --header exits 0" "0" "$rc"
contains "reply's stored message carries --header" "$("$mail" show "$reply_hdr_id")" "X-AI-Persona: reviewer"

refuses "reply refuses --header naming a core header (Subject)" \
    "$mail" reply --from @bob --reply-to "$hdr_id" --body - --header 'Subject: hijack' <<< "x"
refuses "reply refuses --header X-Hops (store-owned)" \
    "$mail" reply --from @bob --reply-to "$hdr_id" --body - --header 'X-Hops: 99' <<< "x"
refuses "reply refuses a --header value containing a newline" \
    "$mail" reply --from @bob --reply-to "$hdr_id" --body - --header "$(printf 'X-AI-Persona: bad\nvalue')" <<< "x"

printf '\n== a bare carriage return is refused like a newline ==\n'
# The renderer splits on a bare CR, so one would show the rest of the value
# as a forged header line in the agent view.
msgs_before="$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"
refuses "send refuses a --header value containing a carriage return" \
    "$mail" send --from @alice --to @bob --subject "CR header" --body - --header $'X-Note: a\rX-Version: 9' <<< "x"
refuses "send refuses a --subject containing a carriage return" \
    "$mail" send --from @alice --to @bob --subject $'s\rX-Note: forged' --body - <<< "x"
refuses "reply refuses a --header value containing a carriage return" \
    "$mail" reply --from @bob --reply-to "$hdr_id" --body - --header $'X-Note: a\rX-Version: 9' <<< "x"
refuses "reply refuses a --subject containing a carriage return" \
    "$mail" reply --from @bob --reply-to "$hdr_id" --subject $'Re: s\rX-Note: forged' --body - <<< "x"
check "the refused CR sends and replies wrote no new message" "$msgs_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT" -name '*.msg' | wc -l)"

printf '\n== grant: per-thread k8s grants (real check-grant, no stub) ==\n'
# These use the REAL fork-sandbox-k8s.sh check-grant, with an empty temp
# config dir, so no k8s.env leaks in from a real ~/.config/fork-sandbox --
# this is what proves the "one grant parser" property, not a stub.

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
new_root FORK_SANDBOX_CONFIG_DIR; export FORK_SANDBOX_CONFIG_DIR
k8s_sh="$repo_dir/scripts/fork-sandbox-k8s.sh"

grant_tid="$("$mail" send --from @alice --to @bob --subject "Grant thread" --body - <<< "hi" 2>diag.txt)"

cg_ctx_dir_grant="/var/tmp/claude-scratch/forks/mail-grant-test.$$"
mkdir -p "$cg_ctx_dir_grant"; tmpdirs+=("$cg_ctx_dir_grant")

expected_grant="$("$k8s_sh" check-grant --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80)"
"$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80
rc=$?
check "grant happy path exits 0" "0" "$rc"
grant_file="$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$grant_tid.env"
check "grant file exists" "1" "$([[ -f "$grant_file" ]] && echo 1 || echo 0)"
check "grant file content matches check-grant's own output exactly" "$expected_grant" "$(cat -- "$grant_file")"

mtime1="$(stat -c %Y -- "$grant_file")"
sleep 1
"$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80
mtime2="$(stat -c %Y -- "$grant_file")"
check "writing the same grant values again leaves mtime unchanged" "$mtime1" "$mtime2"

"$mail" grant "$grant_tid" --allow-namespace preview-pr-7:80 --reach-probe svc.preview-pr-7:80
rc=$?
check "writing different grant values exits 0" "0" "$rc"
contains "different grant values replace the file's content" "$(cat -- "$grant_file")" "ALLOW_NAMESPACE=preview-pr-7:80"

"$mail" grant "$grant_tid" --clear
rc=$?
check "--clear exits 0" "0" "$rc"
check "--clear removes the grant file" "0" "$([[ -f "$grant_file" ]] && echo 1 || echo 0)"
"$mail" grant "$grant_tid" --clear
rc=$?
check "--clear exits 0 a second time with nothing to clear" "0" "$rc"

check "--show with no grant prints nothing" "" "$("$mail" grant "$grant_tid" --show)"
show_json_empty="$("$mail" grant "$grant_tid" --show --json)"
check "--show --json with no grant prints null" "null" "$show_json_empty"

"$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 --context-ro "$cg_ctx_dir_grant"
expected_grant_ctx="$("$k8s_sh" check-grant --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 --context-ro "$cg_ctx_dir_grant")"
check "--show with a grant prints the grant file content" "$expected_grant_ctx" "$("$mail" grant "$grant_tid" --show)"

show_json="$("$mail" grant "$grant_tid" --show --json)"
contains "--show --json names the thread" "$show_json" "\"thread\": \"$grant_tid\""
contains "--show --json carries the namespace value" "$show_json" "preview-pr-7"
contains "--show --json carries the probe value" "$show_json" "svc.preview-pr-7:80"
"$mail" grant "$grant_tid" --clear

refuses "grant on an unknown thread exits 1" "$mail" grant "not-a-real-thread-id" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80

# A thread id is only ever mail_new_uuid output, never caller-supplied --
# but a hand-placed (not `send`-generated) root message could carry any
# byte string as its Message-ID/Thread-ID, so a caller passing that string
# to `grant` must not have it built straight into a path. Craft such a
# root directly (bypassing `send`, the only path that would normally
# create one) and confirm the traversal id is refused by shape before any
# path outside the grants dir is touched.
traversal_thread_dir="$FORK_SANDBOX_MAIL_ROOT/threads/traversal-root"
mkdir -p "$traversal_thread_dir"
cat > "$traversal_thread_dir/001-traversal.msg" <<'EOF'
Message-ID: ../../evil
Thread-ID: ../../evil
Date: Mon, 01 Jan 2024 00:00:00 +0000
From: @alice
To: @bob
Subject: traversal

hi
EOF
victim_file="$FORK_SANDBOX_MAIL_ROOT/evil.env"
: > "$victim_file"
out="$("$mail" grant '../../evil' --clear 2>&1)"
rc=$?
check "grant with a path-traversal-shaped thread id exits 1" "1" "$rc"
check "the path-traversal id is refused before deleting anything outside the grants dir" "1" \
    "$([[ -f "$victim_file" ]] && echo 1 || echo 0)"
rm -f -- "$victim_file"
rm -rf -- "$traversal_thread_dir"

grant_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
out="$("$mail" grant "$grant_tid" --reach-probe svc.preview-pr-7:80 2>&1)"
rc=$?
check "a refused grant value (probe without ns) exits 2" "2" "$rc"
check "a refused grant value writes no file" "$grant_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

printf '\n== send: grant flags ==\n'

send_out="$("$mail" send --from @alice --to @bob --subject "Send with grant" --body - \
    --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 <<< "hi" 2>diag.txt)"
rc=$?
check "send with valid grant flags exits 0" "0" "$rc"
send_grant_file="$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$send_out.env"
check "send with valid grant flags writes a grant file for the printed uuid" "1" \
    "$([[ -f "$send_grant_file" ]] && echo 1 || echo 0)"
check "the grant file's content is right" "$expected_grant" "$(cat -- "$send_grant_file")"

threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
out="$("$mail" send --from @alice --to @bob --subject "Send with bad grant" --body - \
    --reach-probe svc.preview-pr-7:80 <<< "hi" 2>&1)"
rc=$?
check "send with a refused grant value exits 2" "2" "$rc"
check "send with a refused grant value creates no new thread dir" "$threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "send with a refused grant value writes no grant file" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
out="$("$mail" send --from @alice --to @bob --subject "Send with big attach" --body - \
    --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 \
    --attach "$big" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "send with a valid grant but a failing attachment fails"
else
    no "send with a valid grant but a failing attachment fails" "it succeeded"
fi
check "no orphaned grant file is left behind" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

printf '\n== reply: grant flags are refused ==\n'

out="$("$mail" reply --from @bob --reply-to "$grant_tid" --body - \
    --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 <<< "x" 2>&1)"
rc=$?
check "reply with a grant flag exits 1" "1" "$rc"
contains "reply's refusal names send as the way to set a grant" "$out" "grant flags apply to a new thread only"

printf '\n== send: --services-env ==\n'

se_cfg="$(mktemp -d)"
se_dir="$FORK_SANDBOX_MAIL_ROOT/.postmaster/services-env"
se_count() { find "$se_dir" -name '*.env' 2>/dev/null | wc -l; }
se_send() {
    FORK_SANDBOX_CONFIG_DIR="$se_cfg" "$mail" send --from @alice --to @bob \
        --subject "services env" --body - "$@" <<< "hi"
}

threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
out="$(se_send --services-env SE_TOKEN=a 2>&1)"; rc=$?
check "send --services-env with no allowlist exits 1" "1" "$rc"
contains "the refusal names the allowlist key" "$out" "SERVICES_ENV_ALLOW"
check "a refused --services-env creates no thread dir" "$threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "a refused --services-env writes no file" "0" "$(se_count)"

printf 'SERVICES_ENV_ALLOW=SE_TOKEN SE_TIER BASH_ENV\n' > "$se_cfg/services.env"
out="$(se_send --services-env BASH_ENV=/tmp/x 2>&1)"; rc=$?
check "an allowlisted but refused name exits 1" "1" "$rc"
contains "BASH_ENV is refused even when allowlisted" "$out" "is refused"

se_tid="$(se_send --services-env 'SE_TOKEN=a b=c' --services-env SE_TIER=medium 2>/dev/null)"; rc=$?
check "send with allowlisted --services-env exits 0" "0" "$rc"
check "the services-env file holds the values in order" $'SE_TOKEN=a b=c\nSE_TIER=medium' \
    "$(cat -- "$se_dir/$se_tid.env" 2>/dev/null)"

se_before="$(se_count)"
out="$(se_send --services-env SE_TOKEN=a --attach "$big" 2>&1)"; rc=$?
if (( rc != 0 )); then ok "send with --services-env but a failing attachment fails"
else no "send with --services-env but a failing attachment fails" "it succeeded"; fi
check "no orphaned services-env file is left behind" "$se_before" "$(se_count)"

out="$("$mail" reply --from @bob --reply-to "$se_tid" --body - \
    --services-env SE_TOKEN=b <<< "x" 2>&1)"; rc=$?
check "reply with --services-env exits 1" "1" "$rc"
contains "reply's refusal says --services-env is send only" "$out" \
    "--services-env applies to a new thread only"

out="$(se_send --emit --services-env SE_TOKEN=a 2>&1)"; rc=$?
check "--emit with --services-env exits 1" "1" "$rc"
contains "--emit's refusal names --services-env" "$out" "--services-env"
rm -rf -- "$se_cfg"

printf '\n== grant / send: --host-alias ==\n'

"$mail" grant "$grant_tid" --host-alias 192.0.2.10=pr-7.example.com,pr-7-mcp.example.com \
    --host-alias 192.0.2.11=other.example.com
check "grant with --host-alias exits 0" "0" "$?"
check "grant file holds one HOST_ALIAS= line per flag, in flag order" \
    "$(printf 'HOST_ALIAS=192.0.2.10=pr-7.example.com,pr-7-mcp.example.com\nHOST_ALIAS=192.0.2.11=other.example.com')" \
    "$(cat -- "$grant_file")"
contains "--show --json carries host_alias" "$("$mail" grant "$grant_tid" --show --json)" \
    '"host_alias": ["192.0.2.10=pr-7.example.com,pr-7-mcp.example.com", "192.0.2.11=other.example.com"]'
"$mail" grant "$grant_tid" --clear
contains "--show --json with no alias carries host_alias []" \
    "$("$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 \
        && "$mail" grant "$grant_tid" --show --json)" '"host_alias": []'
"$mail" grant "$grant_tid" --clear

grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
"$mail" grant "$grant_tid" --host-alias 192.0.2.300=pr-7.example.com >/dev/null 2>&1
check "grant with a non-IP --host-alias exits 2" "2" "$?"
"$mail" grant "$grant_tid" --host-alias 192.0.2.10=Bad_Host >/dev/null 2>&1
check "grant with a non-DNS --host-alias host exits 2" "2" "$?"
check "a refused --host-alias writes no grant file" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

send_out="$("$mail" send --from @alice --to @bob --subject "Send with alias" --body - \
    --host-alias 192.0.2.10=pr-7.example.com <<< "hi" 2>diag.txt)"
check "send with --host-alias exits 0" "0" "$?"
check "send with --host-alias writes the HOST_ALIAS= grant line" "HOST_ALIAS=192.0.2.10=pr-7.example.com" \
    "$(cat -- "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$send_out.env")"

out="$("$mail" reply --from @bob --reply-to "$grant_tid" --body - \
    --host-alias 192.0.2.10=pr-7.example.com <<< "x" 2>&1)"
check "reply with --host-alias exits 1" "1" "$?"
contains "reply's --host-alias refusal names send" "$out" "grant flags apply to a new thread only"

printf '\n== grant / send: --seat-resources ==\n'

"$mail" grant "$grant_tid" --host-alias 192.0.2.10=pr-7.example.com \
    --seat-resources core=cpu=2,memory=4Gi --seat-resources review=memory=6Gi
check "grant with --seat-resources exits 0" "0" "$?"
check "grant file holds SEAT_RESOURCES= lines after HOST_ALIAS=, in flag order" \
    "$(printf 'HOST_ALIAS=192.0.2.10=pr-7.example.com\nSEAT_RESOURCES=core=cpu=2,memory=4Gi\nSEAT_RESOURCES=review=memory=6Gi')" \
    "$(cat -- "$grant_file")"
contains "--show --json carries seat_resources" "$("$mail" grant "$grant_tid" --show --json)" \
    '"seat_resources": ["core=cpu=2,memory=4Gi", "review=memory=6Gi"]'
"$mail" grant "$grant_tid" --clear
contains "--show --json with no seat resources carries seat_resources []" \
    "$("$mail" grant "$grant_tid" --host-alias 192.0.2.10=pr-7.example.com \
        && "$mail" grant "$grant_tid" --show --json)" '"seat_resources": []'
"$mail" grant "$grant_tid" --clear

grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
out="$("$mail" grant "$grant_tid" --seat-resources core=cpu=8 2>&1)"
check "grant with a --seat-resources cpu above the LimitRange max exits 2" "2" "$?"
contains "the over-max refusal is an Error: naming the max" "$out" "Error: --seat-resources 'core=cpu=8': cpu 8 is above the namespace LimitRange max"
"$mail" grant "$grant_tid" --seat-resources core=memory=lots >/dev/null 2>&1
check "grant with a non-quantity --seat-resources memory exits 2" "2" "$?"
"$mail" grant "$grant_tid" --seat-resources core=cpu=1 --seat-resources core=memory=2Gi >/dev/null 2>&1
check "grant naming one seat in two --seat-resources exits 2" "2" "$?"
check "a refused --seat-resources writes no grant file" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

send_out="$("$mail" send --from @alice --to @bob --subject "Send with seat resources" --body - \
    --seat-resources core=cpu=2,memory=4Gi <<< "hi" 2>diag.txt)"
check "send with --seat-resources exits 0" "0" "$?"
check "send with --seat-resources writes the SEAT_RESOURCES= grant line" "SEAT_RESOURCES=core=cpu=2,memory=4Gi" \
    "$(cat -- "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$send_out.env")"
sr_threads="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
out="$("$mail" send --from @alice --to @bob --subject "Send over max" --body - \
    --seat-resources core=memory=9Gi <<< "hi" 2>&1)"
check "send with a --seat-resources memory above the max exits 2" "2" "$?"
contains "send's over-max refusal is check-grant's Error:" "$out" "above the namespace LimitRange max"
check "a refused send --seat-resources creates no thread" "$sr_threads" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"

out="$("$mail" reply --from @bob --reply-to "$grant_tid" --body - \
    --seat-resources core=cpu=1 <<< "x" 2>&1)"
check "reply with --seat-resources exits 1" "1" "$?"
contains "reply's --seat-resources refusal names send" "$out" "grant flags apply to a new thread only"

printf '\n== grant / send: --context-secret ==\n'

"$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 --context-secret preview-ctx
rc=$?
check "grant with --context-secret exits 0" "0" "$rc"
expected_grant_secret="$("$k8s_sh" check-grant --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80 --context-secret preview-ctx)"
check "grant file matches check-grant's own output, CONTEXT_SECRET= last" "$expected_grant_secret" "$(cat -- "$grant_file")"
check "the last grant line is CONTEXT_SECRET=preview-ctx" "CONTEXT_SECRET=preview-ctx" "$(tail -n 1 -- "$grant_file")"

secret_json="$("$mail" grant "$grant_tid" --show --json)"
contains "--show --json carries context_secret" "$secret_json" '"context_secret": "preview-ctx"'
contains "--show --json still carries context_ro as null" "$secret_json" '"context_ro": null'
"$mail" grant "$grant_tid" --clear

"$mail" grant "$grant_tid" --allow-namespace preview-pr-7 --reach-probe svc.preview-pr-7:80
contains "--show --json with no secret carries context_secret null" \
    "$("$mail" grant "$grant_tid" --show --json)" '"context_secret": null'
"$mail" grant "$grant_tid" --clear

grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
"$mail" grant "$grant_tid" --context-secret fork-sandbox-upstream-key >/dev/null 2>&1
check "grant with a reserved Secret name exits 2" "2" "$?"
"$mail" grant "$grant_tid" --context-secret sbx-foo-claude-token >/dev/null 2>&1
check "grant with a -claude-token Secret name exits 2" "2" "$?"
"$mail" grant "$grant_tid" --context-secret preview-ctx --context-ro "$cg_ctx_dir_grant" >/dev/null 2>&1
check "grant with --context-secret and --context-ro exits 2" "2" "$?"
check "refused Secret grants write no file" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

cs_send_out="$("$mail" send --from @alice --to @bob --subject "Send with secret" --body - \
    --context-secret preview-ctx <<< "hi" 2>diag.txt)"
rc=$?
check "send with --context-secret exits 0" "0" "$rc"
check "send with --context-secret writes CONTEXT_SECRET=preview-ctx" "CONTEXT_SECRET=preview-ctx" \
    "$(cat -- "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$cs_send_out.env")"

threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
grants_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
"$mail" send --from @alice --to @bob --subject "Send with reserved secret" --body - \
    --context-secret fork-sandbox-mail-api-tokens <<< "hi" >/dev/null 2>&1
check "send with a reserved Secret name exits 2" "2" "$?"
check "send with a reserved Secret name creates no new thread dir" "$threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "send with a reserved Secret name writes no grant file" "$grants_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

out="$("$mail" reply --from @bob --reply-to "$grant_tid" --body - \
    --context-secret preview-ctx <<< "x" 2>&1)"
rc=$?
check "reply with --context-secret exits 1" "1" "$rc"
contains "reply's refusal names the grant flags rule" "$out" "grant flags apply to a new thread only"

printf '\n== send: --review-target ==\n'

rt_sha1="0123456789abcdef0123456789abcdef01234567"
rt_sha_upper="0123456789ABCDEF0123456789abcdef01234567"
rt_sha_short="0123456789abcdef"

rt_out="$("$mail" send --from @alice --to @bob --subject "Review thread" --body - \
    --review-target "review/p2r3:$rt_sha1" <<< "hi" 2>diag.txt)"
rc=$?
check "send with a valid review-target exits 0" "0" "$rc"
rt_state_file="$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target/$rt_out.env"
check "review-target state file exists" "1" "$([[ -f "$rt_state_file" ]] && echo 1 || echo 0)"
rt_state_content="$(cat -- "$rt_state_file")"
contains "state file has BRANCH" "$rt_state_content" "BRANCH=review/p2r3"
contains "state file has SHA" "$rt_state_content" "SHA=$rt_sha1"
contains "state file has VERSION=1" "$rt_state_content" "VERSION=1"
contains "state file has SET_BY" "$rt_state_content" "SET_BY=@alice"
contains "state file has SET_AT" "$rt_state_content" "SET_AT="
check "state file has exactly five keys" "5" "$(grep -c '=' -- "$rt_state_file")"

rt_raw="$("$mail" show "$rt_out")"
contains "X-Review-Target-Set header" "$rt_raw" "X-Review-Target-Set: review/p2r3 $rt_sha1"
contains "X-Review-Target header (the setter carries the ordinary header too)" "$rt_raw" "X-Review-Target: review/p2r3 $rt_sha1"
contains "X-Version header" "$rt_raw" "X-Version: 1"

rt_threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
rt_files_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

out="$("$mail" send --from @alice --to @bob --subject "Bad branch" --body - \
    --review-target "bad branch:$rt_sha1" <<< "hi" 2>&1)"
rc=$?
check "send with a bad branch name exits nonzero" "1" "$rc"
check "bad branch creates no new thread dir" "$rt_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "bad branch writes no state file" "$rt_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

out="$("$mail" send --from @alice --to @bob --subject "Short sha" --body - \
    --review-target "review/p2r3:$rt_sha_short" <<< "hi" 2>&1)"
rc=$?
check "send with a short sha exits nonzero" "1" "$rc"
check "short sha creates no new thread dir" "$rt_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "short sha writes no state file" "$rt_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

out="$("$mail" send --from @alice --to @bob --subject "Uppercase sha" --body - \
    --review-target "review/p2r3:$rt_sha_upper" <<< "hi" 2>&1)"
rc=$?
check "send with an uppercase sha exits nonzero" "1" "$rc"
check "uppercase sha creates no new thread dir" "$rt_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "uppercase sha writes no state file" "$rt_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

out="$("$mail" send --from @alice --to @bob --subject "No colon" --body - \
    --review-target "review/p2r3-$rt_sha1" <<< "hi" 2>&1)"
rc=$?
check "send with no ':' in the value exits nonzero" "1" "$rc"
check "no-colon value creates no new thread dir" "$rt_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "no-colon value writes no state file" "$rt_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

rt_files_before="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"
out="$("$mail" send --from @alice --to @bob --subject "Send review-target big attach" --body - \
    --review-target "review/p2r3:$rt_sha1" --attach "$big" <<< "x" 2>&1)"
rc=$?
if (( rc != 0 )); then
    ok "send with a valid review-target but a failing attachment fails"
else
    no "send with a valid review-target but a failing attachment fails" "it succeeded"
fi
check "no orphaned review-target state file is left behind" "$rt_files_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/review-target" -name '*.env' 2>/dev/null | wc -l)"

printf '\n== reply: --review-target is refused ==\n'

out="$("$mail" reply --from @bob --reply-to "$rt_out" --body - \
    --review-target "review/p2r3:$rt_sha1" <<< "x" 2>&1)"
rc=$?
check "reply with --review-target exits 1" "1" "$rc"
contains "reply's refusal names send as the way to set a review target" "$out" "applies to a new thread only"

printf '\n== send: --budget ==\n'

bd_id="$("$mail" send --from @alice --to @bob --subject "Budgeted" --body - --budget 5 <<< "x" 2>/dev/null)"
bd_raw="$("$mail" show "$bd_id")"
check "send --budget stamps X-Thread-Budget once" "1" "$(grep -c '^X-Thread-Budget: 5$' <<< "$bd_raw")"
check "X-Thread-Budget follows X-Hops" "X-Hops: 8:X-Thread-Budget: 5" \
    "$(grep -A1 '^X-Hops:' <<< "$bd_raw" | paste -sd: -)"
contains "--help names --budget" "$("$mail" --help 2>&1)" "--budget"
bd_plain="$("$mail" send --from @alice --to @bob --subject "Plain" --body - <<< "x" 2>/dev/null)"
check "a send without --budget carries no X-Thread-Budget" "0" \
    "$("$mail" show "$bd_plain" | grep -c '^X-Thread-Budget:')"

bd_threads="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
bd_bad() {
    local label="$1" value="$2" rc=0
    "$mail" send --from @alice --to @bob --subject "Bad budget" --body - --budget "$value" \
        <<< "x" >/dev/null 2>&1 || rc=$?
    check "--budget $label exits 1" "1" "$rc"
    check "--budget $label creates no thread" "$bd_threads" \
        "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
}
bd_bad "0" 0
bd_bad "007" 007
bd_bad "-1" -1
bd_bad "abc" abc
bd_bad "1.5" 1.5
bd_bad "with a newline" $'5\nX-Hops: 99'

bd_out="$("$mail" reply --from @bob --reply-to "$bd_id" --body - --budget 3 <<< "x" 2>&1)"; rc=$?
check "reply --budget exits 1" "1" "$rc"
contains "reply's refusal names send" "$bd_out" "mail send"
for bd_name in X-Thread-Budget x-thread-budget X-THREAD-BUDGET; do
    bd_out="$("$mail" send --from @alice --to @bob --subject "Raw" --body - \
        --header "$bd_name: 3" <<< "x" 2>&1)"; rc=$?
    check "send --header $bd_name exits 1" "1" "$rc"
    [[ "$bd_name" == x-* ]] || contains "send --header $bd_name says reserved" "$bd_out" "reserved header"
    bd_out="$("$mail" reply --from @bob --reply-to "$bd_id" --body - \
        --header "$bd_name: 3" <<< "x" 2>&1)"; rc=$?
    check "reply --header $bd_name exits 1" "1" "$rc"
    [[ "$bd_name" == x-* ]] || contains "reply --header $bd_name says reserved" "$bd_out" "reserved header"
done

printf '\n== send: --no-grant ==\n'

ng_id="$("$mail" send --from @alice --to @bob --subject "No env" --body - --no-grant <<< "x" 2>/dev/null)"
ng_raw="$("$mail" show "$ng_id")"
check "send --no-grant stamps X-Grant: none once" "1" "$(grep -c '^X-Grant: none$' <<< "$ng_raw")"
contains "--help names --no-grant" "$("$mail" --help 2>&1)" "--no-grant"
check "a plain send carries no X-Grant" "0" "$("$mail" show "$bd_plain" | grep -c '^X-Grant:')"

ng_threads="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
ng_grants="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
for ng_flag in "--allow-namespace ns-x" "--reach-probe svc.ns-x:80" "--host-alias 192.0.2.1=a.example.com" \
        "--seat-resources core=cpu=1" "--context-ro /tmp" "--context-secret ctx"; do
    # shellcheck disable=SC2086  # the flag and its value are two words
    ng_out="$("$mail" send --from @alice --to @bob --subject "Conflict" --body - --no-grant $ng_flag <<< "x" 2>&1)"; rc=$?
    check "--no-grant with ${ng_flag%% *} exits 1" "1" "$rc"
    contains "--no-grant with ${ng_flag%% *} names the conflict" "$ng_out" "--no-grant"
done
check "the conflicts create no thread" "$ng_threads" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "the conflicts write no grant file" "$ng_grants" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"

ng_out="$("$mail" reply --from @bob --reply-to "$ng_id" --body - --no-grant <<< "x" 2>&1)"; rc=$?
check "reply --no-grant exits 1" "1" "$rc"
contains "reply's refusal names send" "$ng_out" "mail send"
for ng_name in X-Grant x-grant X-GRANT; do
    ng_out="$("$mail" send --from @alice --to @bob --subject "Raw" --body - \
        --header "$ng_name: none" <<< "x" 2>&1)"; rc=$?
    check "send --header $ng_name exits 1" "1" "$rc"
    ng_out="$("$mail" reply --from @bob --reply-to "$ng_id" --body - \
        --header "$ng_name: none" <<< "x" 2>&1)"; rc=$?
    check "reply --header $ng_name exits 1" "1" "$rc"
    [[ "$ng_name" == x-* ]] || contains "reply --header $ng_name says reserved" "$ng_out" "reserved header"
done

ng_out="$("$mail" grant "$ng_id" --allow-namespace ns-x --reach-probe svc.ns-x:80 2>&1)"; rc=$?
check "grant on a no-grant thread exits 2" "2" "$rc"
contains "the refusal says the thread was opened with --no-grant" "$ng_out" "opened with --no-grant"
check "the refused grant writes no file" "0" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name "$ng_id.env" | wc -l)"
"$mail" grant "$ng_id" --show >/dev/null 2>&1; check "grant --show still works on it" "0" "$?"
"$mail" grant "$ng_id" --show --json >/dev/null 2>&1; check "grant --show --json still works on it" "0" "$?"
"$mail" grant "$ng_id" --clear >/dev/null 2>&1; check "grant --clear still works on it" "0" "$?"
"$mail" grant "$bd_plain" --allow-namespace ns-x --reach-probe svc.ns-x:80 >/dev/null 2>&1
check "grant on a thread without the header still works" "0" "$?"

printf '\n== send: --grant-pending ==\n'

gp_id="$("$mail" send --from @alice --to @bob --subject "Env later" --body - --grant-pending <<< "x" 2>/dev/null)"
gp_raw="$("$mail" show "$gp_id")"
check "send --grant-pending stamps X-Grant: pending once" "1" "$(grep -c '^X-Grant: pending$' <<< "$gp_raw")"
check "... and nothing else in X-Grant" "1" "$(grep -c '^X-Grant:' <<< "$gp_raw")"
contains "--help names --grant-pending" "$("$mail" --help 2>&1)" "--grant-pending"
gp_threads="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
gp_grants="$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
gp_out="$("$mail" send --from @alice --to @bob --subject "Both" --body - --grant-pending --no-grant <<< "x" 2>&1)"; rc=$?
check "--grant-pending with --no-grant exits 1" "1" "$rc"
contains "... and names both flags" "$gp_out" "--grant-pending (a grant is coming) and --no-grant"
for gp_flag in "--allow-namespace ns-x" "--reach-probe svc.ns-x:80" "--host-alias 192.0.2.1=a.example.com" \
        "--seat-resources core=cpu=1" "--context-ro /tmp" "--context-secret ctx"; do
    # shellcheck disable=SC2086  # the flag and its value are two words
    gp_out="$("$mail" send --from @alice --to @bob --subject "Conflict" --body - --grant-pending $gp_flag <<< "x" 2>&1)"; rc=$?
    check "--grant-pending with ${gp_flag%% *} exits 1" "1" "$rc"
    contains "--grant-pending with ${gp_flag%% *} names the conflict" "$gp_out" "--grant-pending"
done
check "the --grant-pending conflicts create no thread" "$gp_threads" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
check "the --grant-pending conflicts write no grant file" "$gp_grants" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name '*.env' 2>/dev/null | wc -l)"
gp_out="$("$mail" reply --from @bob --reply-to "$gp_id" --body - --grant-pending <<< "x" 2>&1)"; rc=$?
check "reply --grant-pending exits 1" "1" "$rc"
contains "reply's --grant-pending refusal names send" "$gp_out" "mail send"
gp_out="$("$mail" send --from @alice --to @bob --subject "Raw" --body - --header "X-Grant: pending" <<< "x" 2>&1)"; rc=$?
check "send --header 'X-Grant: pending' exits 1" "1" "$rc"
"$mail" grant "$gp_id" --allow-namespace ns-x --reach-probe svc.ns-x:80 >/dev/null 2>&1
check "grant on a pending thread works" "0" "$?"
check "... and writes the grant file" "1" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants" -name "$gp_id.env" | wc -l)"

printf '\n== reply: --upstream-head ==\n'

uh_sha="fedcba9876543210fedcba9876543210fedcba98"
uh_thread_dir="$FORK_SANDBOX_MAIL_ROOT/threads/$rt_out"

uh_id="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --upstream-head "feature/x:$uh_sha" --body - <<< "pushed" 2>diag.txt)"
rc=$?
check "reply --upstream-head exits 0" "0" "$rc"
uh_raw="$("$mail" show "$uh_id")"
contains "reply --upstream-head stamps X-Upstream-Head, space-separated" "$uh_raw" \
    "X-Upstream-Head: feature/x $uh_sha"
check "the header appears exactly once" "1" "$(grep -c '^X-Upstream-Head:' <<< "$uh_raw")"

uh_plain="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --body - <<< "plain" 2>/dev/null)"
check "a reply without the flag carries no X-Upstream-Head" "0" \
    "$("$mail" show "$uh_plain" | grep -c '^X-Upstream-Head:')"

uh_threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
out="$("$mail" send --from @ci-demo --to @pr-author --subject "No thread to move" --body - \
    --upstream-head "feature/x:$uh_sha" <<< "x" 2>&1)"
rc=$?
check "send --upstream-head exits 1" "1" "$rc"
contains "send's refusal says it applies to a reply only" "$out" "applies to a reply only"
check "send --upstream-head creates no thread" "$uh_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"

uh_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
uh_bad() {
    local label="$1" value="$2" out rc
    out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
        --upstream-head "$value" --body - <<< "x" 2>&1)"
    rc=$?
    check "reply --upstream-head $label exits 1" "1" "$rc"
    contains "reply --upstream-head $label names the flag" "$out" "--upstream-head"
}
uh_bad "with no ':'" "feature/x-$uh_sha"
uh_bad "with a bad branch name" "bad branch:$uh_sha"
uh_bad "with an empty branch" ":$uh_sha"
uh_bad "with a short sha" "feature/x:0123456789abcdef"
uh_bad "with an uppercase sha" "feature/x:FEDCBA9876543210fedcba9876543210fedcba98"
uh_bad "with a 64-hex sha" "feature/x:${uh_sha}${uh_sha:0:24}"
uh_bad "with a newline in the value" $'feature/x:'"$uh_sha"$'\nX-Hops: 99'
check "the refused replies wrote no message" "$uh_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --header "X-Upstream-Head: feature/x $uh_sha" --body - <<< "x" 2>&1)"
rc=$?
check "reply with a raw --header X-Upstream-Head exits 1" "1" "$rc"
contains "the raw header refusal names the reserved header" "$out" "reserved header 'X-Upstream-Head'"
out="$("$mail" send --from @ci-demo --to @pr-author --subject "Raw" --body - \
    --header "X-Upstream-Head: feature/x $uh_sha" <<< "x" 2>&1)"
rc=$?
check "send with a raw --header X-Upstream-Head exits 1" "1" "$rc"
out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --upstream-head "feature/x:$uh_sha" --header "x-upstream-head: feature/y $uh_sha" \
    --body - <<< "x" 2>&1)"
check "a raw header alongside the flag is still refused" "1" "$?"
check "the refused replies still wrote no message" "$uh_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

contains "usage header documents reply --upstream-head" "$("$mail" --help 2>&1 || true)" "--upstream-head <branch>:<sha>"

printf '\n== reply: --upstream-state ==\n'

us_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
for us_val in closed open; do
    us_id="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
        --upstream-state "$us_val" --body - <<< "state" 2>diag.txt)"
    check "reply --upstream-state $us_val exits 0" "0" "$?"
    us_raw="$("$mail" show "$us_id")"
    contains "reply --upstream-state $us_val stamps X-Upstream-State" "$us_raw" "X-Upstream-State: $us_val"
    check "the state header appears exactly once" "1" "$(grep -c '^X-Upstream-State:' <<< "$us_raw")"
done

us_both="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --upstream-head "feature/x:$uh_sha" --upstream-state closed --body - <<< "both" 2>/dev/null)"
check "--upstream-state and --upstream-head together: exits 0" "0" "$?"
us_raw="$("$mail" show "$us_both")"
contains "... both headers are stamped (head)" "$us_raw" "X-Upstream-Head: feature/x $uh_sha"
contains "... both headers are stamped (state)" "$us_raw" "X-Upstream-State: closed"

us_plain="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author --body - <<< "plain" 2>/dev/null)"
check "a reply without the flag carries no X-Upstream-State" "0" \
    "$("$mail" show "$us_plain" | grep -c '^X-Upstream-State:')"

us_threads_before="$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"
out="$("$mail" send --from @ci-demo --to @pr-author --subject "No thread to close" --body - \
    --upstream-state closed <<< "x" 2>&1)"
check "send --upstream-state exits 1" "1" "$?"
contains "send's refusal says it applies to a reply only" "$out" "applies to a reply only"
check "send --upstream-state creates no thread" "$us_threads_before" \
    "$(find "$FORK_SANDBOX_MAIL_ROOT/threads" -maxdepth 1 -type d | wc -l)"

us_msgs_before="$(find "$uh_thread_dir" -name '*.msg' | wc -l)"
for us_bad in merged Closed "" $'closed\nX-Hops: 99' "closed open"; do
    out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
        --upstream-state "$us_bad" --body - <<< "x" 2>&1)"
    check "reply --upstream-state '${us_bad//$'\n'/ }' exits 1" "1" "$?"
done
check "the refused replies wrote no message" "$us_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

for us_hdr in "X-Upstream-State: closed" "X-UPSTREAM-STATE: closed" "X-Upstream-state: open"; do
    out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
        --header "$us_hdr" --body - <<< "x" 2>&1)"
    check "reply with a raw --header '$us_hdr' exits 1" "1" "$?"
    contains "... naming a reserved header" "$out" "reserved header"
done
out="$("$mail" send --from @ci-demo --to @pr-author --subject "Raw" --body - \
    --header "X-Upstream-State: closed" <<< "x" 2>&1)"
check "send with a raw --header X-Upstream-State exits 1" "1" "$?"
"$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --upstream-state closed --header "X-UPSTREAM-STATE: open" --body - <<< "x" >/dev/null 2>&1
check "a raw header alongside the flag is still refused" "1" "$?"
out="$("$mail" reply --from @ci-demo --reply-to "$rt_out" --to @pr-author \
    --header "X-UPSTREAM-HEAD: feature/x $uh_sha" --body - <<< "x" 2>&1)"
check "the reserved names are refused in any letter case (X-UPSTREAM-HEAD)" "1" "$?"
check "the refused replies still wrote no message" "$us_msgs_before" \
    "$(find "$uh_thread_dir" -name '*.msg' | wc -l)"

contains "usage header documents reply --upstream-state" "$("$mail" --help 2>&1 || true)" "--upstream-state closed|open"

printf '\n== export --json ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
printf 'attach-bytes-1234' > patch.diff
ex_root="$("$mail" send --from @a --to @b --subject "Export me" --header 'X-Custom: one' \
    --header 'X-Custom: two' --body - <<< $'line one\n\nline three  ' 2>/dev/null)"
ex_r1="$("$mail" reply --from @b --reply-to "$ex_root" --cc @c --attach patch.diff \
    --body - <<< "first reply" 2>/dev/null)"
ex_r2="$("$mail" reply --from @a --reply-to "$ex_r1" --to @b --body - <<< "second reply" 2>/dev/null)"

export_out="$("$mail" export "$ex_root" --json 2>diag.txt)"
rc=$?
check "export --json exits 0" "0" "$rc"
schema_check="$(python3 - "$export_out" "$ex_root" "$ex_r1" "$ex_r2" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
root, r1, r2 = sys.argv[2:5]
bad = []
def want(label, got, exp):
    if got != exp:
        bad.append(f"{label}: expected {exp!r}, got {got!r}")
want("top keys", sorted(doc), ["addressed", "messages", "senders", "thread"])
want("thread", doc["thread"], root)
m = doc["messages"]
want("message count", len(m), 3)
want("seq", [x["seq"] for x in m], [1, 2, 3])
want("ids", [x["id"] for x in m], [root, r1, r2])
want("message keys", sorted(m[0]), ["attachments", "body", "cc", "date", "from", "headers",
                                    "id", "in_reply_to", "seq", "subject", "to"])
want("from", [x["from"] for x in m], ["@a", "@b", "@a"])
want("to", [x["to"] for x in m], [["@b"], ["@a"], ["@b"]])
want("cc", [x["cc"] for x in m], [[], ["@c"], []])
want("subject", [x["subject"] for x in m], ["Export me", "Re: Export me", "Re: Export me"])
want("in_reply_to", [x["in_reply_to"] for x in m], [None, root, r1])
want("root body verbatim", m[0]["body"], "line one\n\nline three  \n")
want("attachments root", m[0]["attachments"], [])
want("attachments reply", m[1]["attachments"], [{"name": "patch.diff", "bytes": 17}])
want("date is text", all(isinstance(x["date"], str) and x["date"] for x in m), True)
h = m[0]["headers"]
want("header pairs are lists", all(isinstance(p, list) and len(p) == 2 for p in h), True)
want("header order", [p[0] for p in h][:4], ["Message-ID", "Thread-ID", "Date", "From"])
want("repeated X- header survives", [p[1] for p in h if p[0] == "X-Custom"], ["one", "two"])
want("X-Hops kept", ["X-Hops", "8"] in h, True)
want("attachment header kept", ["X-Attachment", "attachments/patch.diff"] in m[1]["headers"], True)
want("senders", doc["senders"], {"@a": 2, "@b": 1})
want("addressed", doc["addressed"], ["@a", "@b", "@c"])
print("\n".join(bad) if bad else "ALL-OK")
PY
)"
check "export --json: every schema field" "ALL-OK" "$schema_check"

out="$("$mail" export "$ex_root" 2>&1)"; rc=$?
check "export without --json is refused" "1" "$rc"
contains "export without --json says --json is required" "$out" "--json is required"
contains "usage header mentions export --json" "$("$mail" --help)" "export <thread-id> --json"
out="$("$mail" export "../etc" --json 2>&1)"; rc=$?
check "export with a bad thread-id shape is refused" "1" "$rc"
contains "export bad thread-id names the shape problem" "$out" "not a valid thread id"
out="$("$mail" export "00000000-0000-4000-8000-000000000000" --json 2>&1)"; rc=$?
check "export of an unknown thread exits 1" "1" "$rc"
contains "export of an unknown thread says so" "$out" "no thread"

ex_bad_dir="$FORK_SANDBOX_MAIL_ROOT/threads/$ex_root"
printf 'Subject: no blank line\n' > "$ex_bad_dir/004-broken.msg"
export_bad="$("$mail" export "$ex_root" --json 2>/dev/null)"; rc=$?
check "export with a malformed message still exits 0" "0" "$rc"
bad_check="$(python3 - "$export_bad" <<'PY'
import json, sys
m = json.loads(sys.argv[1])["messages"]
print(len(m), m[3])
PY
)"
check "a malformed message appears in place" \
    "4 {'seq': 4, 'error': '004-broken.msg: no blank line separating headers from body', 'file': '004-broken.msg'}" \
    "$bad_check"

printf 'Message-ID: %s\nFrom: @a\nTo: @b\nSubject: bytes\n\nbad \xff\xfe byte\r\nnext\n' \
    "11111111-1111-4111-8111-111111111111" > "$ex_bad_dir/005-bytes.msg"
export_bytes="$("$mail" export "$ex_root" --json 2>/dev/null)"
bytes_check="$(python3 - "$export_bytes" <<'PY'
import json, sys
m = json.loads(sys.argv[1])["messages"]
print(ascii(m[4]["body"]))
PY
)"
check "non-UTF-8 body bytes are replaced; CRLF is kept" "'bad \\ufffd\\ufffd byte\\r\\nnext\\n'" "$bytes_check"

printf 'Message-ID: %s\nFrom: @a\nTo: @b\nSubject: gone\nX-Attachment: attachments/missing.bin\n\nx\n' \
    "22222222-2222-4222-8222-222222222222" > "$ex_bad_dir/006-missing.msg"
export_missing="$("$mail" export "$ex_root" --json 2>/dev/null)"
missing_check="$(python3 - "$export_missing" <<'PY'
import json, sys
print(json.loads(sys.argv[1])["messages"][5]["attachments"])
PY
)"
check "a missing attachment file has bytes null" "[{'name': 'missing.bin', 'bytes': None}]" "$missing_check"

printf '\n== list: --json and --header ==\n'

saved_mail_root="$FORK_SANDBOX_MAIL_ROOT"
ls_root=""; new_root ls_root; export FORK_SANDBOX_MAIL_ROOT="$ls_root"
ls_sha="0123456789abcdef0123456789abcdef01234567"

ls_empty_json="$("$mail" list --json 2>/dev/null)"
check "list --json on an empty store prints []" "[]" "$ls_empty_json"

ls_a="$("$mail" send --from @ci-demo --to @bob --subject "Review A" --body - \
    --header 'X-Demo-PR: 42' --header 'X-Demo-Kind: review' \
    --review-target "feature:$ls_sha" <<< "a" 2>/dev/null)"
ls_b="$("$mail" send --from @ci-demo --to @bob --subject "Review B" --body - \
    --header 'X-Demo-PR: 43' <<< "b" 2>/dev/null)"
ls_c="$("$mail" send --from @ci-demo --to @bob --subject "Review C" --body - <<< "c" 2>/dev/null)"
"$mail" reply --from @bob --reply-to "$ls_a" --body - <<< "ack" >/dev/null 2>&1
"$mail" reply --from @bob --reply-to "$ls_c" --body - --header 'X-Demo-PR: 42' <<< "reply" >/dev/null 2>&1

ls_ids() {
    python3 -c 'import json,sys; print(" ".join(t["thread"] for t in json.load(sys.stdin)))'
}

ls_out="$("$mail" list --bogus 2>ls_err.txt)"; rc=$?
check "list --bogus exits 1" "1" "$rc"
check "list --bogus prints nothing on stdout" "" "$ls_out"
contains "list --bogus names the option on stderr" "$(cat ls_err.txt)" "unknown option '--bogus'"
for ls_help in --help -h; do
    ls_out="$("$mail" list "$ls_help" 2>ls_err.txt)"; rc=$?
    check "list $ls_help exits 1" "1" "$rc"
    check "list $ls_help prints nothing on stdout" "" "$ls_out"
    contains "list $ls_help is a one-line unknown-option error" "$(cat ls_err.txt)" "Error: list: unknown option '$ls_help'"
    check "list $ls_help error is one line" "1" "$(wc -l < ls_err.txt)"
done
ls_out="$("$mail" list extra-positional 2>ls_err.txt)"; rc=$?
check "list with a positional exits 1" "1" "$rc"
check "list with a positional prints nothing on stdout" "" "$ls_out"
ls_out="$("$mail" list --json --header 2>ls_err.txt)"; rc=$?
check "list --header without a value exits 1" "1" "$rc"

ls_bare="$("$mail" list)"
ls_expect_lines=()
for d in "$ls_root"/threads/*/; do
    ls_tid="$(basename -- "$d")"
    ls_first="$(find "$d" -maxdepth 1 -name '*.msg' | sort | head -n1)"
    ls_last="$(find "$d" -maxdepth 1 -name '*.msg' | sort | tail -n1)"
    ls_expect_lines+=("$(printf '%s\t%s\t%s\t%s' "$ls_tid" \
        "$(find "$d" -maxdepth 1 -name '*.msg' | wc -l)" \
        "$(sed -n 's/^Subject: //p' "$ls_first" | head -n1)" \
        "$(sed -n 's/^Date: //p' "$ls_last" | head -n1)")")
done
ls_expect="$(printf '%s\n' "${ls_expect_lines[@]}")"
check "bare list output is the unchanged four-column TSV" "$ls_expect" "$ls_bare"

check "list --json with no filter lists every thread" \
    "$(printf '%s\n' "$ls_a" "$ls_b" "$ls_c" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" \
    "$("$mail" list --json | ls_ids)"

check "root-only match: only the thread whose ROOT carries the header (a reply's header does not count)" \
    "$ls_a" "$("$mail" list --json --header 'X-Demo-PR: 42' | ls_ids)"
check "header name matches case-insensitively" \
    "$ls_a" "$("$mail" list --json --header 'x-demo-pr: 42' | ls_ids)"
check "header value matches exactly (a prefix does not match)" \
    "[]" "$("$mail" list --json --header 'X-Demo-PR: 4')"
check "two filters are ANDed (mismatch)" "[]" \
    "$("$mail" list --json --header 'X-Demo-PR: 42' --header 'X-Demo-Kind: other')"
check "two filters are ANDed (match)" "$ls_a" \
    "$("$mail" list --json --header 'X-Demo-PR: 42' --header 'X-Demo-Kind: review' | ls_ids)"
check "a core header can be filtered on" \
    "$(printf '%s\n' "$ls_a" "$ls_b" "$ls_c" | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" \
    "$("$mail" list --json --header 'From: @ci-demo' | ls_ids)"
check "X-Review-Target-Set is filterable" "$ls_a" \
    "$("$mail" list --json --header "X-Review-Target-Set: feature $ls_sha" | ls_ids)"

ls_shape="$("$mail" list --json | python3 -c '
import json, sys
d = {t["thread"]: t for t in json.load(sys.stdin)}
keys = sorted(d[sys.argv[1]])
print(" ".join(keys))
print(json.dumps(d[sys.argv[1]]["review_target"], sort_keys=True))
print(d[sys.argv[2]]["review_target"])
print(d[sys.argv[3]]["messages"], d[sys.argv[3]]["subject"], d[sys.argv[3]]["from"])
print(["X-Demo-PR", "42"] in d[sys.argv[1]]["root_headers"])
' "$ls_a" "$ls_b" "$ls_c")"
check "list --json objects carry exactly the documented keys and review_target" \
    "date from last_date messages review_target root_headers subject thread
{\"branch\": \"feature\", \"sha\": \"$ls_sha\", \"version\": \"1\"}
None
2 Review C @ci-demo
True" "$ls_shape"

check "list --header (no --json) prints that thread's TSV line only" \
    "$(grep -F "$ls_a" <<< "$ls_bare")" "$("$mail" list --header 'X-Demo-PR: 42')"

for ls_bad in 'NoColon' ': v' '1Bad: v'; do
    ls_out="$("$mail" list --json --header "$ls_bad" 2>ls_err.txt)"; rc=$?
    check "malformed filter '$ls_bad' exits 1" "1" "$rc"
    check "malformed filter '$ls_bad' prints nothing on stdout" "" "$ls_out"
    contains "malformed filter '$ls_bad' gives an Error: list: line" "$(cat ls_err.txt)" "Error: list: "
done

ls_bad_dir="$ls_root/threads/00000000-0000-4000-8000-000000000000"
mkdir -p "$ls_bad_dir"
printf 'no blank line here\n' > "$ls_bad_dir/001-broken.msg"
check "an unparsable root appears with an error and no other keys when unfiltered" \
    "['error', 'messages', 'thread']" \
    "$("$mail" list --json | python3 -c '
import json, sys
d = {t["thread"]: t for t in json.load(sys.stdin)}
print(sorted(d["00000000-0000-4000-8000-000000000000"]))')"
check "an unparsable root never matches a filter" "$ls_a" \
    "$("$mail" list --json --header 'X-Demo-PR: 42' | ls_ids)"

ls_msg() {
    printf 'Message-ID: <%s@ls.example>\nFrom: @ci-demo\nSubject: %s\nDate: %s\n\nbody\n' "$2" "$3" "$4" > "$1"
}

ls_wide="$ls_root/threads/00000000-0000-4000-8000-000000000001"
mkdir -p "$ls_wide"
ls_msg "$ls_wide/001-a.msg" wide-1 Wide "date-001"
ls_msg "$ls_wide/999-a.msg" wide-999 "Re: Wide" "date-999"
ls_msg "$ls_wide/1000-a.msg" wide-1000 "Re: Wide" "date-1000"
ls_wide_tsv="$("$mail" list --header 'Subject: Wide' | cut -f1,2,4)"
check "past 999 messages, the last date follows filename order like bare list" \
    "$("$mail" list | grep -F 00000000-0000-4000-8000-000000000001 | cut -f1,2,4)" \
    "$ls_wide_tsv"
check "past 999 messages, JSON last_date is the filename-order last" "date-999" \
    "$("$mail" list --json --header 'Subject: Wide' | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["last_date"])')"

ls_odd="$ls_root/threads/00000000-0000-4000-8000-000000000002"
mkdir -p "$ls_odd"
ls_msg "$ls_odd/001-a.msg" odd-1 Odd "date-ok"
printf 'From: @ci-demo\nDate: malformed-date\n\nno message id\n' > "$ls_odd/002-a.msg"
check "an unparsable last message still reports its Date, as bare list does" \
    "$("$mail" list | grep -F 00000000-0000-4000-8000-000000000002 | cut -f4)" \
    "$("$mail" list --header 'Subject: Odd' | cut -f4)"
check "an unparsable last message still reports its Date in JSON" "malformed-date" \
    "$("$mail" list --json --header 'Subject: Odd' | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["last_date"])')"

ls_err="$("$mail" list --header $'Bad\nName: v' 2>&1 >/dev/null)"; rc=$?
check "a control character in a header name still gives a one-line error" "1 1" \
    "$rc $(printf '%s\n' "$ls_err" | wc -l)"
ls_err="$("$mail" list --header $'No\nColon' 2>&1 >/dev/null)"
check "a control character in a colon-less filter still gives a one-line error" "1" \
    "$(printf '%s\n' "$ls_err" | wc -l)"

export FORK_SANDBOX_MAIL_ROOT="$saved_mail_root"


echo "== host addresses: @lane:host, own-host normalisation, --emit, ingest =="

hx_root_a="$(mktemp -d)"; hx_root_b="$(mktemp -d)"
hx_cfg_a="$(mktemp -d)"; hx_cfg_b="$(mktemp -d)"
tmpdirs+=("$hx_root_a" "$hx_root_b" "$hx_cfg_a" "$hx_cfg_b")
printf 'LANE_MAIL_PEER_NAME=alpha\n' > "$hx_cfg_a/lane-mail.env"
printf 'LANE_MAIL_PEER_NAME=beta\n' > "$hx_cfg_b/lane-mail.env"
# ma/mb: this store as host alpha / host beta.
ma() { FORK_SANDBOX_MAIL_ROOT="$hx_root_a" FORK_SANDBOX_CONFIG_DIR="$hx_cfg_a" "$mail" "$@"; }
mb() { FORK_SANDBOX_MAIL_ROOT="$hx_root_b" FORK_SANDBOX_CONFIG_DIR="$hx_cfg_b" "$mail" "$@"; }

hx_id="$(printf 'body\n' | ma send --from @fe:alpha --to @x:alpha,@y:beta --cc @z:gamma.example --subject hosts --body - 2>/dev/null)"
hx_msg="$(ma show "$hx_id")"
contains "a From naming this host is stored bare" "$hx_msg" $'\nFrom: @fe\n'
contains "a To naming this host is stored bare; another host stays qualified" "$hx_msg" $'\nTo: @x, @y:beta\n'
contains "a host with a dot is a valid host part" "$hx_msg" $'\nCc: @z:gamma.example\n'
check "inbox sees the normalised bare address" "$hx_id" "$(ma inbox x | cut -f1)"
check "a lane addressed on another host is not in this host's inbox" "" "$(ma inbox y)"
refuses "inbox refuses a lane:host name" ma inbox y:beta
refuses "seen refuses a lane:host name" ma seen y:beta "$hx_id"
hx_send_to() { printf 'b\n' | ma send --from @fe --to "$1" --subject s --body -; }
for bad in @x:Beta @x: @x:-b @x:b:c @x:b_c @:beta; do
    refuses "address '$bad' is refused" hx_send_to "$bad"
done

hx_ow_emit="$(printf 'body\n' | ma send --emit --to @ow:beta --subject oneway --body - 2>/dev/null)"
contains "--emit qualifies the no---from sentinel with this host" "$hx_ow_emit" $'\nFrom: @noreply:alpha\n'
printf '%s\n' "$hx_ow_emit" | mb ingest --peer alpha >/dev/null 2>diag.txt; rc=$?
check "ingest --peer accepts a qualified @noreply From" "0" "$rc"
hx_ow_id="$(sed -n 's/^Message-ID: //p' <<< "$hx_ow_emit")"
check "ingest keeps @noreply qualified with the sending host" "From: @noreply:alpha" "$(mb show "$hx_ow_id" | grep '^From:')"
hx_ow_out="$(printf 'r\n' | mb reply --from @ow --reply-to "$hx_ow_id" --body - 2>&1)"; rc=$?
check "reply refuses a one-way message whose qualified sentinel is all that is left" "1" "$rc"
contains "that refusal says one-way" "$hx_ow_out" "one-way"

hx_emit="$(printf 'body\n' | ma send --emit --from @fe --to @x:beta,@y --cc @w --subject portable --body - 2>/dev/null)"
contains "--emit qualifies a bare From with this host" "$hx_emit" $'\nFrom: @fe:alpha\n'
contains "--emit qualifies bare To addresses, keeps others" "$hx_emit" $'\nTo: @x:beta, @y:alpha\n'
contains "--emit qualifies Cc" "$hx_emit" $'\nCc: @w:alpha\n'
check "--emit stores nothing" "1" "$(find "$hx_root_a/threads" -name '*.msg' | wc -l | tr -d ' ')"
hx_emit_bundle="$(printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --attach /etc/hostname 2>diag.txt)"; rc=$?
check "--emit with an attachment now succeeds" "0" "$rc"
check "--emit with an attachment prints a bundle" "LANE-MAIL-BUNDLE 1" "$(head -n1 <<<"$hx_emit_bundle")"
check "--emit with no attachment still prints a plain message, not a bundle" "1" \
    "$([[ "$(head -n1 <<<"$hx_emit")" == Message-ID:* ]] && echo 1 || echo 0)"
check "--emit with an attachment stores nothing" "1" "$(find "$hx_root_a/threads" -name '*.msg' | wc -l | tr -d ' ')"
hx_emit_budget() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --budget 4; }
refuses "--emit refuses --budget" hx_emit_budget
hx_emit_no_grant() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --no-grant; }
refuses "--emit refuses --no-grant" hx_emit_no_grant
hx_emit_grant_pending() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --grant-pending; }
refuses "--emit refuses --grant-pending" hx_emit_grant_pending
hx_emit_host_alias() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --host-alias 192.0.2.1=a.example.com; }
refuses "--emit refuses --host-alias" hx_emit_host_alias
hx_emit_seat_resources() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --seat-resources core=cpu=1; }
refuses "--emit refuses --seat-resources" hx_emit_seat_resources
contains "--emit's --seat-resources refusal says it carries no grants" \
    "$(hx_emit_seat_resources 2>&1)" "--emit does not carry grants"
contains "--emit's --host-alias refusal says it carries no grants" \
    "$(hx_emit_host_alias 2>&1)" "--emit does not carry grants"
printf 'LANE_MAIL_PEER_NAME=Bad_Name\n' > "$hx_cfg_a/lane-mail.env"
hx_err="$(printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - 2>&1)"; rc=$?
check "--emit with no valid peer name fails" "1" "$rc"
contains "--emit names the config key to set" "$hx_err" LANE_MAIL_PEER_NAME
hx_id2="$(printf 'b\n' | ma send --from @fe --to @x:alpha --subject s --body - 2>/dev/null)"
contains "with no valid peer name nothing is normalised" "$(ma show "$hx_id2")" $'\nTo: @x:alpha\n'
printf 'LANE_MAIL_PEER_NAME=alpha\n' > "$hx_cfg_a/lane-mail.env"
rm -f "$hx_cfg_a/lane-mail.env"
hx_id3="$(printf 'b\n' | HOSTNAME=Gamma.example.test FORK_SANDBOX_MAIL_ROOT="$hx_root_a" \
    FORK_SANDBOX_CONFIG_DIR="$hx_cfg_a" "$mail" send --from @fe --to @x:gamma --subject s --body - 2>/dev/null)"
contains "the default peer name is the lowercased short hostname" \
    "$(ma show "$hx_id3")" $'\nTo: @x\n'
printf 'LANE_MAIL_PEER_NAME=alpha\n' > "$hx_cfg_a/lane-mail.env"

# A reply's reply-all keeps host spellings coherent: the sender, written
# with this host's name, is dropped from the recipient list.
hx_rid="$(printf 'r\n' | ma reply --from @x:alpha --reply-to "$hx_id" --body - 2>/dev/null)"
contains "reply-all drops the sender whichever way it is spelled" \
    "$(ma show "$hx_rid")" $'\nTo: @fe, @y:beta, @z:gamma.example\n'

# ---- ingest ----
hx_portable="$(printf 'ship it\n' | ma send --emit --from @fe --to @x:beta --subject 'to beta' --body - 2>/dev/null)"
hx_pid="$(sed -n 's/^Message-ID: //p' <<<"$hx_portable")"
hx_got="$(printf '%s\n' "$hx_portable" | mb ingest --peer alpha 2>/dev/null)"; rc=$?
check "ingest succeeds and prints the message id" "0 $hx_pid" "$rc $hx_got"
hx_stored="$(mb show "$hx_pid")"
contains "ingest keeps the Thread-ID" "$hx_stored" "Thread-ID: $hx_pid"
contains "ingest keeps the sender's host" "$hx_stored" $'\nFrom: @fe:alpha\n'
contains "ingest normalises this host's own name in To" "$hx_stored" $'\nTo: @x\n'
check "the ingested message is in the lane's inbox" "$hx_pid" "$(mb inbox x | cut -f1)"
check "a message ingested with no --peer stays as given (local copy)" \
    "$hx_pid" "$(printf '%s\n' "$hx_portable" | ma ingest 2>/dev/null)"
contains "a local ingest normalises own host to bare From" "$(ma show "$hx_pid")" $'\nFrom: @fe\n'
hx_ingest_b() { printf '%s\n' "$hx_portable" | mb ingest --peer alpha; }
refuses "ingest refuses a Message-ID already in the store" hx_ingest_b

hx_try() {
    # hx_try <label> <peer> <sed-expr> -- ingests the portable message after
    # editing it, and expects a refusal that leaves the store unchanged.
    local label="$1" peer="$2" expr="$3" before after out rc fresh
    fresh="$(cat /proc/sys/kernel/random/uuid)"
    before="$(find "$hx_root_b" -name '*.msg' | wc -l)"
    out="$(sed "s/^Message-ID: .*/Message-ID: $fresh/;s/^Thread-ID: .*/Thread-ID: $fresh/;$expr" <<<"$hx_portable" \
        | mb ingest ${peer:+--peer "$peer"} 2>&1)"; rc=$?
    after="$(find "$hx_root_b" -name '*.msg' | wc -l)"
    [[ -z "${HX_SHOW_REASONS:-}" ]] || printf '        %s: %s\n' "$label" "$out"
    if (( rc != 0 )) && [[ "$before" == "$after" ]]; then
        ok "$label"
    else
        no "$label" "rc=$rc before=$before after=$after out=$out"
    fi
}
hx_try "ingest refuses a From host that differs from --peer" alpha 's/^From: .*/From: @fe:gamma/'
hx_try "ingest --peer refuses a From naming this host" alpha 's/^From: .*/From: @fe:beta/'
hx_try "ingest refuses an invalid address" alpha 's/^To: .*/To: @X:beta/'
hx_try "ingest refuses a missing core header" alpha '/^Subject: /d'
hx_try "ingest refuses a duplicated core header" alpha 's/^Subject: .*/&\nSubject: again/'
hx_try "ingest refuses a core header in the wrong case" alpha 's/^Subject: /subject: /'
hx_try "ingest refuses a path-shaped Thread-ID" alpha 's/^Thread-ID: .*/Thread-ID: ..\/..\/evil/'
hx_try "ingest refuses a Thread-ID in a store-shaped id that is another message's thread with no In-Reply-To" alpha \
    's/^Thread-ID: .*/Thread-ID: 00000000-0000-4000-8000-000000000099/'
hx_try "ingest refuses X-Attachment" alpha 's/^X-Hops: .*/&\nX-Attachment: attachments\/..\/..\/etc\/passwd/'
hx_try "ingest refuses X-Thread-Budget" alpha 's/^X-Hops: .*/&\nX-Thread-Budget: 5/'
hx_try "ingest refuses X-Grant" alpha 's/^X-Hops: .*/&\nX-Grant: none/'
hx_try "ingest refuses X-Review-Target" alpha 's/^X-Hops: .*/&\nX-Review-Target: main aaaaaaaa/'
hx_try "ingest refuses a non-numeric X-Hops" alpha 's/^X-Hops: .*/X-Hops: lots/'
hx_try "ingest refuses a malformed header line" alpha 's/^X-Hops: .*/&\nno colon here/'
hx_try "ingest refuses a CR in a header" alpha 's/^Subject: .*/&\r/'
hx_try "ingest refuses an empty body" alpha '/^ship it$/d'
hx_try "ingest --peer refuses a To naming another host only" alpha 's/^To: .*/To: @x:gamma/'
hx_try "ingest --peer refuses a To naming the sender's own host only" alpha 's/^To: .*/To: @x:alpha/'
hx_try "ingest --peer refuses a To that is a different name for this host" alpha 's/^To: .*/To: @x:host-b/'
hx_err="$(printf '%s\n' "$hx_portable" | sed 's/^To: .*/To: @x:gamma/;s/^Message-ID: .*/Message-ID: 22222222-2222-4222-8222-222222222222/;s/^Thread-ID: .*/Thread-ID: 22222222-2222-4222-8222-222222222222/' | mb ingest --peer alpha 2>&1)"
contains "the no-local-recipient refusal names this host's peer name" "$hx_err" "peer name is 'beta'"
printf '%s\n' "$hx_portable" | sed 's/^To: .*/To: @x:gamma/;s/^Message-ID: .*/Message-ID: 33333333-3333-4333-8333-333333333333/;s/^Thread-ID: .*/Thread-ID: 33333333-3333-4333-8333-333333333333/;s/^To: .*/&\nCc: @y:beta/' | mb ingest --peer alpha >/dev/null 2>&1; rc=$?
check "ingest --peer accepts a message whose only local recipient is on Cc" "0" "$rc"
check "ingest without --peer does not need a local recipient" "0" \
    "$(printf '%s\n' "$hx_portable" | sed 's/^To: .*/To: @x:gamma/;s/^Message-ID: .*/Message-ID: 44444444-4444-4444-8444-444444444444/;s/^Thread-ID: .*/Thread-ID: 44444444-4444-4444-8444-444444444444/' | mb ingest >/dev/null 2>&1; echo $?)"
check "ingest refuses a bad --peer name" "1" \
    "$(printf '%s\n' "$hx_portable" | mb ingest --peer 'Bad Peer' >/dev/null 2>&1; echo $?)"
printf 'no headers here\n' | mb ingest --peer alpha >/dev/null 2>&1; rc=$?
check "ingest refuses input with no header block" "1" "$rc"
hx_big="$( { printf '%s\n' "$hx_portable"; head -c 1100000 /dev/zero | tr '\0' x; printf '\n'; } | mb ingest --peer alpha 2>&1)"; rc=$?
check "ingest refuses a message over the size cap" "1" "$rc"
contains "the oversize refusal says why" "$hx_big" "byte cap"
check "refusals wrote nothing outside the thread tree" "" \
    "$(find "$hx_root_b" -mindepth 1 -maxdepth 1 ! -name threads ! -name agents | head -3)"

# A bare From and bare To/Cc on the wire are the sending peer's own.
sed 's/^From: .*/From: @fe/;s/^To: .*/To: @x:beta, @q/;s/^Message-ID: .*/Message-ID: 11111111-1111-4111-8111-111111111111/;s/^Thread-ID: .*/Thread-ID: 11111111-1111-4111-8111-111111111111/' <<<"$hx_portable" | mb ingest --peer alpha >/dev/null 2>&1
hx_bare_msg="$(mb show 11111111-1111-4111-8111-111111111111)"
contains "ingest --peer qualifies a bare From with the peer" "$hx_bare_msg" $'\nFrom: @fe:alpha\n'
contains "ingest --peer qualifies a bare To with the peer" "$hx_bare_msg" $'\nTo: @x, @q:alpha\n'

echo "== cross-host bundles: --emit with --attach, and ingest =="

bx_att="$work/bx-att.txt"
printf 'bundle attachment content\n' > "$bx_att"
bx_att_sha="$(sha256sum "$bx_att" | cut -d' ' -f1)"
bx_att_size="$(wc -c < "$bx_att" | tr -d ' ')"

bx_good="$work/bx-good.bundle"
printf 'bundled body\n' | ma send --emit --from @fe --to @x:beta --subject 'with attach' --body - --attach "$bx_att" > "$bx_good" 2>diag.txt
check "building the fixture bundle succeeds" "0" "$?"
bx_id="$(sed -n 's/^Message-ID: //p' "$bx_good" | head -1)"
check "the fixture bundle starts with the marker line" "LANE-MAIL-BUNDLE 1" "$(head -1 "$bx_good")"
check "the fixture bundle ends with 'end'" "end" "$(tail -1 "$bx_good")"
contains "the fixture bundle carries the attachment frame" "$(cat "$bx_good")" "attachment bx-att.txt $bx_att_size $bx_att_sha"

bx_got="$(mb ingest --peer alpha < "$bx_good" 2>diag.txt)"; rc=$?
check "ingest accepts a bundle and prints the message id" "0 $bx_id" "$rc $bx_got"
bx_stored="$(mb show "$bx_id")"
contains "the stored message keeps X-Attachment" "$bx_stored" "X-Attachment: attachments/bx-att.txt"
check "the attachment is staged under the thread" "1" \
    "$(find "$hx_root_b/threads/$bx_id/attachments" -name bx-att.txt 2>/dev/null | wc -l)"
check "the staged attachment is byte-identical" "0" \
    "$(cmp -s "$bx_att" "$hx_root_b/threads/$bx_id/attachments/bx-att.txt"; echo $?)"
contains "tree marks the bundled attachment with the paperclip" "$(mb tree "$bx_id")" "📎"

ma_got="$(ma ingest < "$bx_good" 2>diag.txt)"; rc=$?
check "a local ingest of the same bundle (the sender's own copy) succeeds" "0 $bx_id" "$rc $ma_got"
check "the sender's own store also has the attachment" "1" \
    "$(find "$hx_root_a/threads/$bx_id/attachments" -name bx-att.txt 2>/dev/null | wc -l)"
contains "tree marks the bundled attachment on the sender's side too" "$(ma tree "$bx_id")" "📎"

echo "== cross-host bundles: sending side =="

bx_dash="$work/-dash.txt"
printf 'x\n' > "$bx_dash"
bx_emit_dash() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - --attach "$bx_dash"; }
refuses "--emit refuses an attachment basename starting with '-'" bx_emit_dash
contains "it says so" "$(bx_emit_dash 2>&1)" "must not start with '-'"

bx_many_dir="$work/bx-many"; mkdir -p "$bx_many_dir"
bx_many_args=()
for i in 1 2 3 4 5 6 7 8 9; do
    printf 'f%s\n' "$i" > "$bx_many_dir/f$i.txt"
    bx_many_args+=(--attach "$bx_many_dir/f$i.txt")
done
bx_emit_many() { printf 'b\n' | ma send --emit --from @fe --to @x --subject s --body - "${bx_many_args[@]}"; }
refuses "--emit refuses more than 8 attachments" bx_emit_many
contains "it names the cap" "$(bx_emit_many 2>&1)" "at most 8 attachments"

echo "== cross-host bundles: ingest refusals leave the store unchanged =="

# extract_msg_part <bundle-file> <out-file>: pulls the embedded plain
# message out of a bundle, so adversarial frames can be built around a
# genuine, correctly-headed message part (produced by the real --emit).
extract_msg_part() {
    local bundle="$1" out="$2" n prefix_bytes
    n="$(sed -n '2p' "$bundle" | sed 's/^message //')"
    prefix_bytes="$(head -n2 "$bundle" | wc -c)"
    tail -c "+$(( prefix_bytes + 1 ))" "$bundle" | head -c "$n" > "$out"
}
# make_bundle <out-file> <msg-part-file> <basename:content-file[:size][:sha]>...
# Builds a LANE-MAIL-BUNDLE 1 stream by hand, independent of
# mail_emit_bundle, so ingest's own frame parsing can be exercised with
# deliberately wrong sizes, hashes, counts or basenames -- what an
# adversarial or buggy peer might send.
make_bundle() {
    local out="$1" msgfile="$2"; shift 2
    local msg_n; msg_n="$(wc -c < "$msgfile" | tr -d ' ')"
    { printf 'LANE-MAIL-BUNDLE 1\n'; printf 'message %s\n' "$msg_n"; cat "$msgfile"; printf '\n'; } > "$out"
    local spec base content size sha
    for spec in "$@"; do
        IFS=':' read -r base content size sha <<< "$spec"
        [[ -n "$size" ]] || size="$(wc -c < "$content" | tr -d ' ')"
        [[ -n "$sha" ]] || sha="$(sha256sum "$content" | cut -d' ' -f1)"
        { printf 'attachment %s %s %s\n' "$base" "$size" "$sha"; cat "$content"; printf '\n'; } >> "$out"
    done
    printf 'end\n' >> "$out"
}

bx_msgpart="$work/bx-msgpart.msg"
extract_msg_part "$bx_good" "$bx_msgpart"
bx_fresh_id() { cat /proc/sys/kernel/random/uuid; }

# bx_try <label> <msgpart-file> <attach-spec...> -- stamps a fresh
# Message-ID/Thread-ID into a copy of <msgpart-file> (same length, so the
# bundle's own declared message size stays correct), builds a bundle
# around it with make_bundle, and feeds it to ingest. A case passes only
# if ingest refuses AND the store gained no message and no attachment
# file.
bx_try() {
    local label="$1" msgpart_src="$2"; shift 2
    local fresh msgpart out before_m before_a after_m after_a rc
    fresh="$(bx_fresh_id)"
    msgpart="$work/bx-try-msg.tmp"
    sed "s/^Message-ID: .*/Message-ID: $fresh/;s/^Thread-ID: .*/Thread-ID: $fresh/" "$msgpart_src" > "$msgpart"
    out="$work/bx-try.bundle"
    make_bundle "$out" "$msgpart" "$@"
    before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
    before_a="$(find "$hx_root_b" -path '*/attachments/*' -type f | wc -l)"
    mb ingest --peer alpha < "$out" >/dev/null 2>"$work/bx-try.err"; rc=$?
    after_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
    after_a="$(find "$hx_root_b" -path '*/attachments/*' -type f | wc -l)"
    rm -f -- "$msgpart"
    if (( rc != 0 )) && [[ "$before_m" == "$after_m" && "$before_a" == "$after_a" ]]; then
        ok "$label"
    else
        no "$label" "rc=$rc before=$before_m/$before_a after=$after_m/$after_a $(cat "$work/bx-try.err")"
    fi
}

# bx_msgpart_named <out-file> <basename> -- a copy of the fixture message
# part whose lone X-Attachment header names <basename> instead of
# bx-att.txt. Without this, a frame built with a different (bad) basename
# would be refused by the header/frame mismatch check regardless of
# whether the basename-shape or size-cap guard under test even ran --
# giving the same "ingest refuses" outcome for the wrong reason. Matching
# the header to the frame's name isolates the guard under test.
bx_msgpart_named() {
    local out="$1" base="$2"
    sed "s#^X-Attachment: attachments/bx-att.txt#X-Attachment: attachments/$base#" "$bx_msgpart" > "$out"
}

bx_named_dash="$work/bx-named-dash.msg"; bx_msgpart_named "$bx_named_dash" "-dash.txt"
bx_try "ingest refuses an attachment frame basename starting with '-'" "$bx_named_dash" "-dash.txt:$bx_att"
contains "the refusal is the basename-shape guard" "$(cat "$work/bx-try.err")" "must not start with '-'"

bx_named_dot="$work/bx-named-dot.msg"; bx_msgpart_named "$bx_named_dot" "."
bx_try "ingest refuses an attachment frame basename of '.'" "$bx_named_dot" ".:$bx_att"
contains "the refusal is the basename-shape guard" "$(cat "$work/bx-try.err")" "must not be '.' or '..'"

bx_named_dotdot="$work/bx-named-dotdot.msg"; bx_msgpart_named "$bx_named_dotdot" ".."
bx_try "ingest refuses an attachment frame basename of '..'" "$bx_named_dotdot" "..:$bx_att"
contains "the refusal is the basename-shape guard" "$(cat "$work/bx-try.err")" "must not be '.' or '..'"

bx_named_slash="$work/bx-named-slash.msg"; bx_msgpart_named "$bx_named_slash" "a/b"
bx_try "ingest refuses an attachment frame basename containing '/'" "$bx_named_slash" "a/b:$bx_att"
contains "the refusal is the basename-shape guard" "$(cat "$work/bx-try.err")" "must not contain '/'"

bx_long_base="$(printf 'a%.0s' $(seq 1 300))"
bx_named_long="$work/bx-named-long.msg"; bx_msgpart_named "$bx_named_long" "$bx_long_base"
bx_try "ingest refuses an attachment frame basename over 255 bytes" "$bx_named_long" "$bx_long_base:$bx_att"
contains "the refusal is the basename-shape guard" "$(cat "$work/bx-try.err")" "is over 255 bytes"

# 200 of a two-byte UTF-8 character: 255 characters but 400 bytes. In a
# UTF-8 locale (the one an ssh session typically hands down), bash's
# ${#base} counts characters, not bytes -- if the basename guard measured
# length that way, this would slip past it and reach `mv`, which fails on
# the over-length path component but (see mail_ingest_message) runs
# inside a call chain whose caller tests its exit status in an `||`,
# suspending `set -e` for the whole chain, so the failure would go
# unnoticed and the message would be stored missing its attachment.
bx_mb_base="$(printf 'é%.0s' $(seq 1 200))"
bx_named_mb="$work/bx-named-mb.msg"; bx_msgpart_named "$bx_named_mb" "$bx_mb_base"
LC_ALL=en_US.UTF-8 bx_try "ingest refuses a multibyte attachment frame basename over 255 bytes" \
    "$bx_named_mb" "$bx_mb_base:$bx_att"
contains "the refusal is measured in bytes, not characters" "$(cat "$work/bx-try.err")" "is over 255 bytes"

# A real 4 MiB+1 payload (matching its own declared size and sha256
# exactly), so the only guard that can refuse it is the explicit size-cap
# check -- which runs before the payload is read at all -- and not the
# short/long-read check that a mismatched declared size would trigger
# instead.
bx_toobig="$work/bx-toobig.bin"
head -c $(( 4 * 1024 * 1024 + 1 )) /dev/zero > "$bx_toobig"
bx_try "ingest refuses an attachment frame declaring over the 4 MiB cap" "$bx_msgpart" "bx-att.txt:$bx_toobig"
contains "the cap refusal is specific, not a short/long read" "$(cat "$work/bx-try.err")" "byte (4 MiB) cap"

# The bundle-message-frame cap (separate from the plain-message cap it
# shares a limit with): a message part padded past MAIL_INGEST_MAX_BYTES.
bx_oversize_msgpart="$work/bx-oversize-msg.msg"
{ cat "$bx_msgpart"; head -c 1100000 /dev/zero | tr '\0' x; } > "$bx_oversize_msgpart"
bx_try "ingest refuses a bundle message frame over the size cap" "$bx_oversize_msgpart" "bx-att.txt:$bx_att"
contains "the oversize message-frame refusal names the frame" "$(cat "$work/bx-try.err")" "bundle message frame is over"

bx9_dir="$work/bx-nine"; mkdir -p "$bx9_dir"
bx9_specs=()
for i in 1 2 3 4 5 6 7 8 9; do
    printf 'f%s\n' "$i" > "$bx9_dir/f$i.txt"
    bx9_specs+=("f$i.txt:$bx9_dir/f$i.txt")
done
bx_try "ingest refuses a bundle with more than 8 attachment frames" "$bx_msgpart" "${bx9_specs[@]}"

bx_try "ingest refuses an attachment frame whose declared size the stream falls short of" "$bx_msgpart" \
    "bx-att.txt:$bx_att:$(( bx_att_size + 50 ))"
bx_try "ingest refuses an attachment frame whose declared size the stream overruns" "$bx_msgpart" \
    "bx-att.txt:$bx_att:$(( bx_att_size - 2 ))"
bx_bad_sha="$(printf '0%.0s' $(seq 1 64))"
bx_try "ingest refuses an attachment frame whose sha256 does not match" "$bx_msgpart" \
    "bx-att.txt:$bx_att:$bx_att_size:$bx_bad_sha"

bx_extra="$work/bx-extra.txt"; printf 'extra\n' > "$bx_extra"
bx_try "ingest refuses more attachment frames than X-Attachment headers" "$bx_msgpart" \
    "bx-att.txt:$bx_att" "extra.txt:$bx_extra"

bx_good2="$work/bx-good2.bundle"
printf 'two\n' | ma send --emit --from @fe --to @x:beta --subject 'two attach' --body - \
    --attach "$bx_att" --attach "$bx_extra" > "$bx_good2" 2>diag.txt
bx_msgpart2="$work/bx-msgpart2.msg"
extract_msg_part "$bx_good2" "$bx_msgpart2"
bx_try "ingest refuses fewer attachment frames than X-Attachment headers" "$bx_msgpart2" "bx-att.txt:$bx_att"

bx_zero_msgpart="$work/bx-zero-msg.msg"
sed '/^X-Attachment:/d' "$bx_msgpart" > "$bx_zero_msgpart"
bx_try "ingest refuses a bundle with no attachment frames at all" "$bx_zero_msgpart"

bx_trailing_fresh="$(bx_fresh_id)"
bx_trailing_msgpart="$work/bx-trailing-msg.msg"
sed "s/^Message-ID: .*/Message-ID: $bx_trailing_fresh/;s/^Thread-ID: .*/Thread-ID: $bx_trailing_fresh/" "$bx_msgpart" > "$bx_trailing_msgpart"
bx_trailing="$work/bx-trailing.bundle"
make_bundle "$bx_trailing" "$bx_trailing_msgpart" "bx-att.txt:$bx_att"
printf 'garbage\n' >> "$bx_trailing"
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_trailing" >/dev/null 2>"$work/bx-trailing.err"; rc=$?
check "ingest refuses trailing bytes after 'end'" "1 $before_m" "$rc $(find "$hx_root_b" -name '*.msg' | wc -l)"

# Only a stream that opens with the bundle marker gets the bundle cap; a
# plain message over 1 MiB keeps today's refusal, even when it would fit
# under the bundle cap.
bx_cap=$(( 1024 * 1024 + 8 * 4 * 1024 * 1024 + 8192 ))
{ printf 'LANE-MAIL-BUNDLE 1\n'; head -c $(( bx_cap + 1 )) /dev/zero; } \
    | mb ingest --peer alpha >/dev/null 2>"$work/bx-overcap.err"; rc=$?
check "ingest refuses a bundle stream over the whole-bundle cap" \
    "1 yes" "$rc $(grep -q "bundle is over the $bx_cap byte cap" "$work/bx-overcap.err" && echo yes || echo no)"
{ printf 'Message-ID: x\n'; head -c $(( 2 * 1024 * 1024 )) /dev/zero | tr '\0' x; } \
    | mb ingest --peer alpha >/dev/null 2>"$work/bx-plaincap.err"; rc=$?
check "a plain message over 1 MiB keeps the plain-message cap refusal" \
    "1 yes" "$rc $(grep -q 'message is over the 1048576 byte cap' "$work/bx-plaincap.err" && echo yes || echo no)"

echo "== cross-host bundles: collisions, reuse and symlinks =="

bx_diff_dir="$work/bx-diff-dir"; mkdir -p "$bx_diff_dir"
printf 'different content\n' > "$bx_diff_dir/bx-att.txt"
bx_reply_diff="$work/bx-reply-diff.bundle"
printf 'reply body\n' | ma reply --emit --from @fe --reply-to "$bx_id" --body - --attach "$bx_diff_dir/bx-att.txt" > "$bx_reply_diff" 2>diag.txt
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_reply_diff" >/dev/null 2>"$work/bx-diff.err"; rc=$?
check "ingest refuses a same-basename attachment with different content" "1 $before_m" "$rc $(find "$hx_root_b" -name '*.msg' | wc -l)"
check "the already-staged attachment keeps its original content" "0" \
    "$(cmp -s "$bx_att" "$hx_root_b/threads/$bx_id/attachments/bx-att.txt"; echo $?)"

bx_same_dir="$work/bx-same-dir"; mkdir -p "$bx_same_dir"
cp "$bx_att" "$bx_same_dir/bx-att.txt"
bx_reply_same="$work/bx-reply-same.bundle"
printf 'reply body 2\n' | ma reply --emit --from @fe --reply-to "$bx_id" --body - --attach "$bx_same_dir/bx-att.txt" > "$bx_reply_same" 2>diag.txt
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_reply_same" >diag.txt 2>&1; rc=$?
check "identical-content reuse across messages in a thread is accepted" "0" "$rc"
check "it is stored as a new message in the thread" "$(( before_m + 1 ))" "$(find "$hx_root_b" -name '*.msg' | wc -l)"
check "the attachment file itself is untouched by the reuse" "0" \
    "$(cmp -s "$bx_att" "$hx_root_b/threads/$bx_id/attachments/bx-att.txt"; echo $?)"
check "the thread's tree shows both messages, both marked with the paperclip" "2" \
    "$(mb tree "$bx_id" 2>/dev/null | grep -c '📎')"

# The sender's own copy is ingested only after every remote host took the
# bundle, so a reply --emit must refuse a collision in the sender's own
# thread up front, before anything is sent.
bx_own_dir="$work/bx-own"; mkdir -p "$bx_own_dir/v1" "$bx_own_dir/v2"
printf 'own v1\n' > "$bx_own_dir/v1/own.txt"
printf 'own v2\n' > "$bx_own_dir/v2/own.txt"
bx_own_id="$(printf 'own\n' | ma send --from @fe --to @x --subject own --body - --attach "$bx_own_dir/v1/own.txt" 2>diag.txt)"
bx_own_out="$(printf 'r\n' | ma reply --emit --from @fe --reply-to "$bx_own_id" --body - \
    --attach "$bx_own_dir/v2/own.txt" 2>"$work/bx-own.err")"; rc=$?
check "reply --emit refuses an attachment that collides in the sender's own thread" \
    "1 0 yes" "$rc ${#bx_own_out} $(grep -q 'would overwrite attachments/own.txt' "$work/bx-own.err" && echo yes || echo no)"
cp "$bx_own_dir/v1/own.txt" "$bx_own_dir/v2/own.txt"
printf 'r\n' | ma reply --emit --from @fe --reply-to "$bx_own_id" --body - \
    --attach "$bx_own_dir/v2/own.txt" >/dev/null 2>diag.txt; rc=$?
check "reply --emit accepts identical content already in the sender's thread" "0" "$rc"

# A thread that has never had an attachment has no attachments/ dir yet.
# Two frames in one bundle sharing a basename with different content are
# refused before anything is moved into place (mail_ingest_message), but
# the refusal must not leave an empty attachments/ dir behind for this
# thread -- it had none before, and the bundle gained nothing.
bx_leak_tid="33333333-3333-4333-8333-333333333333"
bx_leak_mid="$(bx_fresh_id)"
bx_leak_tmp="$work/bx-leak-tmp.msg"
bx_leak_msgpart="$work/bx-leak-msg.msg"
sed "s/^Message-ID: .*/Message-ID: $bx_leak_mid/;s/^Thread-ID: .*/Thread-ID: $bx_leak_tid/;s/^Subject: .*/&\nIn-Reply-To: $bx_leak_tid/" \
    "$bx_msgpart" > "$bx_leak_tmp"
sed "s#^X-Attachment: attachments/bx-att.txt#X-Attachment: attachments/dup.txt\nX-Attachment: attachments/dup.txt#" \
    "$bx_leak_tmp" > "$bx_leak_msgpart"
bx_dup_a="$work/bx-dup-a.txt"; printf 'dup A\n' > "$bx_dup_a"
bx_dup_b="$work/bx-dup-b.txt"; printf 'dup B\n' > "$bx_dup_b"
bx_leak_bundle="$work/bx-leak.bundle"
make_bundle "$bx_leak_bundle" "$bx_leak_msgpart" "dup.txt:$bx_dup_a" "dup.txt:$bx_dup_b"
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_leak_bundle" >/dev/null 2>"$work/bx-leak.err"; rc=$?
check "ingest refuses two bundle frames sharing a basename with different content" "1 $before_m" \
    "$rc $(find "$hx_root_b" -name '*.msg' | wc -l)"
check "the refusal leaves no attachments dir behind in a thread that had none" "0" \
    "$([[ -e "$hx_root_b/threads/$bx_leak_tid/attachments" ]] && echo 1 || echo 0)"

bx_sym_att="$work/bx-sym-att.txt"; printf 'sym\n' > "$bx_sym_att"
bx_sym_bundle="$work/bx-sym.bundle"
printf 'sym body\n' | ma send --emit --from @fe --to @x:beta --subject 'sym test' --body - --attach "$bx_sym_att" > "$bx_sym_bundle" 2>diag.txt
bx_sym_id="$(sed -n 's/^Message-ID: //p' "$bx_sym_bundle" | head -1)"
mb ingest --peer alpha < "$bx_sym_bundle" >/dev/null 2>diag.txt
bx_sym_target="$work/elsewhere.txt"; printf 'elsewhere\n' > "$bx_sym_target"
rm -f "$hx_root_b/threads/$bx_sym_id/attachments/bx-sym-att.txt"
ln -s "$bx_sym_target" "$hx_root_b/threads/$bx_sym_id/attachments/bx-sym-att.txt"
bx_sym_dir2="$work/bx-sym-dir2"; mkdir -p "$bx_sym_dir2"
cp "$bx_sym_att" "$bx_sym_dir2/bx-sym-att.txt"
bx_sym_reply="$work/bx-sym-reply.bundle"
printf 'reply\n' | ma reply --emit --from @fe --reply-to "$bx_sym_id" --body - --attach "$bx_sym_dir2/bx-sym-att.txt" > "$bx_sym_reply" 2>diag.txt
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_sym_reply" >/dev/null 2>"$work/bx-sym.err"; rc=$?
check "ingest refuses a symlinked attachment entry" "1 $before_m" "$rc $(find "$hx_root_b" -name '*.msg' | wc -l)"
check "the symlinked entry is left exactly as it was" "1" \
    "$([[ -L "$hx_root_b/threads/$bx_sym_id/attachments/bx-sym-att.txt" ]] && echo 1 || echo 0)"

bx_symdir_att="$work/bx-symdir-att.txt"; printf 'symdir\n' > "$bx_symdir_att"
bx_symdir_bundle="$work/bx-symdir.bundle"
printf 'symdir body\n' | ma send --emit --from @fe --to @x:beta --subject 'symdir test' --body - --attach "$bx_symdir_att" > "$bx_symdir_bundle" 2>diag.txt
bx_symdir_id="$(sed -n 's/^Message-ID: //p' "$bx_symdir_bundle" | head -1)"
mb ingest --peer alpha < "$bx_symdir_bundle" >/dev/null 2>diag.txt
mv "$hx_root_b/threads/$bx_symdir_id/attachments" "$work/elsewhere-dir"
ln -s "$work/elsewhere-dir" "$hx_root_b/threads/$bx_symdir_id/attachments"
bx_symdir_dir2="$work/bx-symdir-dir2"; mkdir -p "$bx_symdir_dir2"
cp "$bx_symdir_att" "$bx_symdir_dir2/bx-symdir-att.txt"
bx_symdir_reply="$work/bx-symdir-reply.bundle"
printf 'reply\n' | ma reply --emit --from @fe --reply-to "$bx_symdir_id" --body - --attach "$bx_symdir_dir2/bx-symdir-att.txt" > "$bx_symdir_reply" 2>diag.txt
before_m="$(find "$hx_root_b" -name '*.msg' | wc -l)"
mb ingest --peer alpha < "$bx_symdir_reply" >/dev/null 2>"$work/bx-symdir.err"; rc=$?
check "ingest refuses a symlinked attachments directory" "1 $before_m" "$rc $(find "$hx_root_b" -name '*.msg' | wc -l)"
check "the symlinked attachments directory is left exactly as it was" "1" \
    "$([[ -L "$hx_root_b/threads/$bx_symdir_id/attachments" ]] && echo 1 || echo 0)"

printf '\n== context-upload ==\n'

new_root FORK_SANDBOX_MAIL_ROOT; export FORK_SANDBOX_MAIL_ROOT
cu_ctx="$FORK_SANDBOX_MAIL_ROOT/.postmaster/context"
cu_a="$("$mail" send --from @alice --to @bob --subject "bundle a" --body - <<< "a" 2>/dev/null)"
cu_b="$("$mail" send --from @alice --to @bob --subject "bundle b" --body - <<< "b" 2>/dev/null)"
mkdir -p "$work/cu-src/wheels"
printf 'wheel one\n' > "$work/cu-src/wheels/one.whl"
printf 'notes\n' > "$work/cu-src/README"
tar cf "$work/cu-1.tar" -C "$work/cu-src" .
"$mail" context-upload "$cu_a" --tar "$work/cu-1.tar" 2>diag.txt
check "context-upload --tar exits 0" "0" "$?"
check "the bundle is extracted under .postmaster/context/<tid>" "wheel one" \
    "$(cat "$cu_ctx/$cu_a/wheels/one.whl" 2>/dev/null)"

rm -rf "$work/cu-src"; mkdir -p "$work/cu-src"
printf 'second\n' > "$work/cu-src/two.whl"
tar cf "$work/cu-2.tar" -C "$work/cu-src" .
"$mail" context-upload "$cu_a" --tar "$work/cu-2.tar" 2>diag.txt
check "a re-upload exits 0" "0" "$?"
check "a re-upload replaces the bundle (new file)" "second" "$(cat "$cu_ctx/$cu_a/two.whl" 2>/dev/null)"
check "a re-upload replaces the bundle (old file gone)" "0" \
    "$([[ -e "$cu_ctx/$cu_a/README" ]] && echo 1 || echo 0)"

cu_snapshot() { (cd "$cu_ctx" && find . | LC_ALL=C sort && cat "$cu_a"/* 2>/dev/null); }
cu_before="$(cu_snapshot)"
mkdir -p "$work/cu-bad"; printf 'x\n' > "$work/cu-bad/f"; ln -sf /etc/passwd "$work/cu-bad/link"
tar cf "$work/cu-link.tar" -C "$work/cu-bad" .
python3 - "$work" <<'PY'
import io, sys, tarfile
w = sys.argv[1]
for name, member in (("abs", "/tmp/cu-abs"), ("dotdot", "./sub/../../cu-up")):
    with tarfile.open("%s/cu-%s.tar" % (w, name), "w", format=tarfile.GNU_FORMAT) as t:
        ti = tarfile.TarInfo(member); data = b"x\n"; ti.size = len(data)
        t.addfile(ti, io.BytesIO(data))
PY
for cu_bad in link abs dotdot; do
    out="$("$mail" context-upload "$cu_a" --tar "$work/cu-$cu_bad.tar" 2>&1)"
    check "context-upload refuses a tar with a $cu_bad entry" "1" "$?"
    check "a refused $cu_bad tar leaves the bundle and store as they were" "$cu_before" "$(cu_snapshot)"
done
contains "the link refusal comes from the extract guard" \
    "$("$mail" context-upload "$cu_a" --tar "$work/cu-link.tar" 2>&1)" "context-upload: contains a link entry"

head -c 3000 /dev/zero > "$work/cu-src/pad"
tar cf "$work/cu-3.tar" -C "$work/cu-src" .
out="$(FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES=2048 "$mail" context-upload "$cu_a" --tar "$work/cu-3.tar" 2>&1)"
check "an upload over the per-upload cap exits 1" "1" "$?"
contains "the per-upload refusal names the key" "$out" "FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES"
contains "the per-upload refusal names the cap" "$out" "cap of 2048 bytes"
check "an over-cap upload changes nothing" "$cu_before" "$(cu_snapshot)"
out="$(FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES=268435457 "$mail" context-upload "$cu_a" --tar "$work/cu-3.tar" 2>&1)"
check "a per-upload cap above the push cap is refused" "1" "$?"
contains "that refusal names the key" "$out" "FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES is 268435457"
out="$(FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES=lots "$mail" context-upload "$cu_a" --tar "$work/cu-3.tar" 2>&1)"
check "a malformed total cap is refused" "1" "$?"
contains "that refusal names the key" "$out" "FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES"

# A gzip of a 3 MB zero file is tiny, under the per-upload cap, but the
# bundle re-tars over it: refused, since the push would be.
rm -rf "$work/cu-gz"; mkdir -p "$work/cu-gz"; head -c 3000000 /dev/zero > "$work/cu-gz/big"
tar czf "$work/cu-gz.tar" -C "$work/cu-gz" .
out="$(FORK_SANDBOX_CONTEXT_UPLOAD_MAX_BYTES=3000000 "$mail" context-upload "$cu_a" --tar "$work/cu-gz.tar" 2>&1)"
check "a compressed tar whose bundle re-tars over the cap is refused" "1" "$?"
contains "that refusal says it re-tars over the cap" "$out" "re-tars to"
check "and it changes nothing" "$cu_before" "$(cu_snapshot)"

# The total cap: thread a holds ~200 kB; the cap fits one bundle, not two.
rm -rf "$work/cu-src"; mkdir -p "$work/cu-src"; head -c 200000 /dev/urandom > "$work/cu-src/blob"
tar cf "$work/cu-big.tar" -C "$work/cu-src" .
export FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES=300000
"$mail" context-upload "$cu_a" --tar "$work/cu-big.tar" 2>diag.txt
check "an upload under the total cap exits 0" "0" "$?"
"$mail" context-upload "$cu_a" --tar "$work/cu-big.tar" 2>diag.txt
check "re-uploading the same thread counts its old bundle as freed" "0" "$?"
out="$("$mail" context-upload "$cu_b" --tar "$work/cu-big.tar" 2>&1)"
check "a second thread's upload over the total cap exits 1" "1" "$?"
contains "the total refusal names the key" "$out" "FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES"
check "the over-total upload writes no bundle" "0" "$([[ -e "$cu_ctx/$cu_b" ]] && echo 1 || echo 0)"
"$mail" context-upload "$cu_a" --clear
check "--clear exits 0" "0" "$?"
check "--clear removes the bundle" "0" "$([[ -e "$cu_ctx/$cu_a" ]] && echo 1 || echo 0)"
"$mail" context-upload "$cu_a" --clear
check "--clear with no bundle exits 0" "0" "$?"
"$mail" context-upload "$cu_b" --tar "$work/cu-big.tar" 2>diag.txt
check "after --clear the freed bytes take another thread's bundle" "0" "$?"
unset FORK_SANDBOX_CONTEXT_TOTAL_MAX_BYTES
check "no temp or set-aside directory is left behind" "" \
    "$(find "$cu_ctx" -mindepth 1 -maxdepth 1 -name '.*' ! -name .lock)"

# A member's own mode cannot leave the bundle unreadable or unremovable:
# a mode-000 file and a 0500 directory are accepted with owner access.
python3 - "$work" <<'PY'
import io, sys, tarfile
w = sys.argv[1]
with tarfile.open("%s/cu-modes.tar" % w, "w", format=tarfile.GNU_FORMAT) as t:
    d = tarfile.TarInfo("./sub"); d.type = tarfile.DIRTYPE; d.mode = 0o500
    t.addfile(d)
    for name, mode in (("./sub/a.whl", 0o644), ("./secret.whl", 0o000), ("./wo.whl", 0o200)):
        ti = tarfile.TarInfo(name); data = b"m\n"; ti.size = len(data); ti.mode = mode
        t.addfile(ti, io.BytesIO(data))
PY
"$mail" context-upload "$cu_a" --tar "$work/cu-modes.tar" 2>diag.txt
check "a tar with mode-000/0500 members is accepted" "0" "$?"
check "its mode-000 file is readable in the bundle" "m" "$(cat "$cu_ctx/$cu_a/secret.whl" 2>/dev/null)"
check "its 0500 directory is owner-writable in the bundle" "1" \
    "$([[ -w "$cu_ctx/$cu_a/sub" && -x "$cu_ctx/$cu_a/sub" ]] && echo 1 || echo 0)"
"$mail" context-upload "$cu_a" --tar "$work/cu-modes.tar" 2>diag.txt
check "re-uploading over such a bundle exits 0" "0" "$?"
"$mail" context-upload "$cu_a" --clear 2>diag.txt
check "--clear removes such a bundle" "0 0" "$? $([[ -e "$cu_ctx/$cu_a" ]] && echo 1 || echo 0)"
check "and no temp or set-aside directory is left behind" "" \
    "$(find "$cu_ctx" -mindepth 1 -maxdepth 1 -name '.*' ! -name .lock)"

# A closed thread spawns no seat: its upload is refused; --clear still works.
mkdir -p "$FORK_SANDBOX_MAIL_ROOT/.postmaster/upstream-state"
printf 'STATE=closed\nMSGID=x\n' > "$FORK_SANDBOX_MAIL_ROOT/.postmaster/upstream-state/$cu_a.env"
out="$("$mail" context-upload "$cu_a" --tar "$work/cu-2.tar" 2>&1)"
check "context-upload on a closed thread exits 1" "1" "$?"
contains "that refusal says the thread is closed" "$out" "is closed"
check "and writes no bundle" "0" "$([[ -e "$cu_ctx/$cu_a" ]] && echo 1 || echo 0)"
"$mail" context-upload "$cu_a" --clear
check "--clear on a closed thread exits 0" "0" "$?"
printf 'STATE=open\nMSGID=y\n' > "$FORK_SANDBOX_MAIL_ROOT/.postmaster/upstream-state/$cu_a.env"
"$mail" context-upload "$cu_a" --tar "$work/cu-2.tar" 2>diag.txt
check "a reopened thread takes an upload again" "0" "$?"
"$mail" context-upload "$cu_a" --clear

refuses "context-upload on an unknown thread is refused" \
    "$mail" context-upload 0123456789abcdef --tar "$work/cu-2.tar"
refuses "context-upload with a malformed thread id is refused" \
    "$mail" context-upload ../x --tar "$work/cu-2.tar"
refuses "context-upload with neither --tar nor --clear is refused" "$mail" context-upload "$cu_a"
refuses "context-upload with both --tar and --clear is refused" \
    "$mail" context-upload "$cu_a" --tar "$work/cu-2.tar" --clear
refuses "context-upload with a missing tar file is refused" \
    "$mail" context-upload "$cu_a" --tar "$work/no-such.tar"

# A bundle is a --context-ro: a --context-secret grant refuses it, both ways.
"$mail" grant "$cu_b" --context-secret preview-ctx >/dev/null 2>&1
check "grant --context-secret on a thread holding a bundle exits 2" "2" "$?"
contains "that refusal names the bundle" "$("$mail" grant "$cu_b" --context-secret preview-ctx 2>&1)" "context bundle"
check "and writes no grant file" "0" "$([[ -e "$FORK_SANDBOX_MAIL_ROOT/.postmaster/grants/$cu_b.env" ]] && echo 1 || echo 0)"
"$mail" grant "$cu_a" --context-secret preview-ctx >/dev/null 2>&1
out="$("$mail" context-upload "$cu_a" --tar "$work/cu-2.tar" 2>&1)"
check "context-upload on a thread whose grant names --context-secret exits 2" "2" "$?"
contains "that refusal names --context-secret" "$out" "--context-secret"
check "and writes no bundle" "0" "$([[ -e "$cu_ctx/$cu_a" ]] && echo 1 || echo 0)"
contains "usage lists context-upload" "$("$mail" --help)" "context-upload <thread-id> --tar FILE"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
(( fail == 0 )) || exit 1
