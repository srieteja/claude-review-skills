#!/usr/bin/env bash
# peer-review.sh -- preflight refusals, the ollama probe and engine choice, the decision a
# review ends in, and what each decision's ship posts. gh, curl, both review engines and
# autofix.sh are stubbed, so it costs nothing and never touches GitHub; autofix.sh's own
# behaviour is pr-review/autofix-test.sh's job.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/peer-review-test.XXXXXX")"; trap 'rm -rf "$SB"' EXIT
fail=0; n=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=1; }
check() { desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

REV=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa      # the SHA every stub review reads
NEW=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb      # a head pushed after it
URL=https://github.com/acme/widgets/pull/7#pullrequestreview-1

mkdir -p "$SB/bin"
cat > "$SB/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/gh"
case "$1 $2" in
  "pr view")  echo "$STUB_PRVIEW" ;;
  "api user") echo "$STUB_ME" ;;
  "repo view") echo acme/widgets ;;
  "api repos/"*/files) [ "${STUB_FILES_RC:-0}" = 0 ] || exit "$STUB_FILES_RC"; echo "$STUB_FILES" ;;
  "api -X")   # a review post: keep the payload it read, answer with the review's URL
    while [ $# -gt 0 ]; do
      case "$1" in
        -F) case "$2" in body=@*) cp "${2#body=@}" "$STUB_LOG/posted-body" ;; esac ;;
        --input) cp "$2" "$STUB_LOG/posted-input"; jq -j .body "$2" > "$STUB_LOG/posted-body"
                 jq -r '"event=\(.event) commit_id=\(.commit_id)"' "$2" >> "$STUB_LOG/gh" ;;
      esac
      shift
    done
    [ -z "${STUB_POST_DO:-}" ] || eval "$STUB_POST_DO"
    [ "${STUB_POST_RC:-0}" = 0 ] || exit "$STUB_POST_RC"
    echo "$STUB_URL" ;;
  *) echo "gh stub: unhandled: $*" >&2; exit 64 ;;
esac
STUB
# The probe. Its config arrives on stdin (that's where the key must be); argv is logged.
cat > "$SB/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/curl"; cat >> "$STUB_LOG/curl-config"
[ "${STUB_CURL_RC:-0}" = 0 ] || exit "$STUB_CURL_RC"
printf '%s' "${STUB_CURL_CODE:-200}"
STUB
# Both engines, writing a store the way pr-review.sh does: keyed on the raw author login;
# merged.json and meta.json only when something was found; the report always.
cat > "$SB/bin/engine" <<'STUB'
#!/usr/bin/env bash
name="$(basename "$0")"
echo "$* REFUTER=${PR_REVIEW_REFUTER:-} FINDERS=${PR_REVIEW_FINDERS:-} PRESET=${PR_REVIEW_PRESET:-}" >> "$STUB_LOG/$name"
echo "${REVIEW_SKILLS_LOCK_HELD:-none}" >> "$STUB_LOG/lock"
[ -z "${STUB_ENGINE_OUT:-}" ] || printf '%s\n' "$STUB_ENGINE_OUT"
[ "${STUB_ENGINE_RC:-0}" = 0 ] || exit "$STUB_ENGINE_RC"
case "$name" in intense-review.sh) store="$PR_REVIEW_INTENSE_DIR" ;; *) store="$PR_REVIEW_DIR" ;; esac
d="$store/$STUB_AUTHOR/widgets/$1"; mkdir -p "$d"
case "$STUB_REVIEW" in
  clean)        printf '# PR #%s\n\nu · reviewed at head `%s`\n\n**No findings.** opus reviewed the diff.\n' "$1" "$STUB_SHA" ;;
  gaps)         printf '# PR #%s\n\nu · reviewed at head `%s`\n\n**No findings.** opus reviewed the diff.\n\n> Slices that produced nothing: c02. Those files went **unreviewed**.\n' "$1" "$STUB_SHA" ;;
  no-anthropic) printf '# PR #%s\n\nu · reviewed at head `%s`\n\n**No findings reported** by agy.\n\n> This is not a clean bill of health.\n' "$1" "$STUB_SHA" ;;
  *)            cp "$STUB_REVIEW" "$d/merged.json"
                printf '{"url":"https://github.com/acme/widgets/pull/%s","number":%s,"headRefOid":"%s","author":{"login":"%s"}}' \
                  "$1" "$1" "$STUB_SHA" "$STUB_AUTHOR" > "$d/meta.json"
                printf '# PR #%s\n\nu · reviewed at `%s`\n%s\n' "$1" "$STUB_SHA" "${STUB_REPORT_EXTRA:-}" ;;
esac > "$d/pr$1-review.md"
STUB
cp "$SB/bin/engine" "$SB/bin/intense-review.sh"; cp "$SB/bin/engine" "$SB/bin/pr-review.sh"
cat > "$SB/bin/autofix.sh" <<'STUB'
#!/usr/bin/env bash
echo "MODE=$AUTOFIX_MODE FROZEN=$AUTOFIX_FROZEN REVIEWER=${AUTOFIX_REVIEWER:-} ARGS=$* LANE=${AUTOFIX_LANE:-}" >> "$STUB_LOG/autofix"
# STUB_AUTOFIX_{OUT,RC}_<lane> answer for that lane alone.
eval "lo=\${STUB_AUTOFIX_OUT_${AUTOFIX_LANE:-x}:-} lr=\${STUB_AUTOFIX_RC_${AUTOFIX_LANE:-x}:-0}"
if [ -n "$lo" ]; then echo "$lo"; exit "$lr"; fi
if [ -n "${STUB_AUTOFIX_OUT:-}" ]; then echo "$STUB_AUTOFIX_OUT"; exit "${STUB_AUTOFIX_RC:-0}"; fi
[ -z "${STUB_AUTOFIX_ERR:-}" ] || printf '\033[31mautofix: %s\033[0m\n\n' "$STUB_AUTOFIX_ERR" >&2
[ "${STUB_AUTOFIX_RC:-0}" = 0 ] || exit "$STUB_AUTOFIX_RC"
case "$AUTOFIX_MODE" in
  prepare) mkdir -p "$AUTOFIX_FROZEN"; echo "$2" > "$AUTOFIX_FROZEN/sha"
           for f in fix.patch title body.md; do echo x > "$AUTOFIX_FROZEN/$f"; done
           echo IMPLEMENTER=claude-opus-5-5; echo STATUS=prepared ;;
  ship)    echo "STATUS=opened:https://github.com/acme/widgets/pull/99"
           echo "REVIEWER=requested:$AUTOFIX_REVIEWER" ;;
esac
STUB
chmod +x "$SB/bin/"*
export PATH="$SB/bin:$PATH" PEER_REVIEW_INTENSE="$SB/bin/intense-review.sh" \
       PEER_REVIEW_REGULAR="$SB/bin/pr-review.sh" PEER_REVIEW_AUTOFIX="$SB/bin/autofix.sh"
unset PEER_REVIEW_FIX_AUTHORS PR_REVIEW_INTENSE_REFUTER PR_REVIEW_FINDERS PR_REVIEW_PRESET \
      PR_REVIEW_LEARN PEER_REVIEW_SHIPPER
export REVIEW_SKILLS_CONFIG="$SB/no-config" PR_REVIEW_FIX_AUTHORS=carol REVIEW_SKILLS_LOCK_DIR="$SB/locks"
export REVIEW_SKILLS_MODELS=manual REVIEW_SKILLS_CACHE="$SB/models-cache"

finding() {  # finding <verdict> <claim> [file:line] -- id from the claim's letters and digits
  local at="${3:-lib/a.dart:3}"
  printf '{"id":"anthropic.c01-%s","claim":"%s","file":"%s","line":%s,"mechanism":"reset skips _@x_ and @override","repro":"call reset twice","v":{"verdict":"%s"}}' \
    "${2//[^A-Za-z0-9]/}" "$2" "${at%:*}" "${at##*:}" "$1"
}
rated() {  # rated <severity> <security> <claim> [file:line] -- a confirmed one with both fields
  finding CONFIRMED "$3" "${4:-lib/a.dart:3}" | jq -c --arg s "$1" --argjson x "$2" '.severity = $s | .security = $x'
}
pre() { finding "$@" | jq -c '.route = "pre-existing"'; }   # pre <finding args> -- already on the base
merged() { printf '[%s]' "$(IFS=,; echo "$*")" > "$C/merged.json"; echo "$C/merged.json"; }
prview() {  # prview <login> <is_bot> <state> <isCrossRepository> -- the live head is $STUB_LIVE
  printf '{"url":"https://github.com/acme/widgets/pull/7","author":{"login":"%s","is_bot":%s},"headRefOid":"%s","state":"%s","isCrossRepository":%s}' \
    "$1" "$2" "$STUB_LIVE" "$3" "$4"
}
author() { export STUB_AUTHOR="$1" STUB_PRVIEW="$(prview "$1" false OPEN false)"; at; }
at() { INT="$C/intense/$STUB_AUTHOR/widgets/7"; REG="$C/regular/$STUB_AUTHOR/widgets/7"; }
setup() {
  n=$((n + 1)); C="$SB/case$n"; mkdir -p "$C/log" "$C/intense" "$C/regular"
  git init -q "$C/repo"; ROOT="$(git -C "$C/repo" rev-parse --show-toplevel)"
  export STUB_LOG="$C/log" PR_REVIEW_INTENSE_DIR="$C/intense" PR_REVIEW_DIR="$C/regular" \
         OLLAMA_API_KEY=k-secret-123 STUB_SHA="$REV" STUB_LIVE="$REV" STUB_ME=me STUB_URL="$URL" \
         STUB_REVIEW=clean STUB_REPORT_EXTRA="" STUB_ENGINE_RC=0 STUB_ENGINE_OUT="" STUB_AUTOFIX_RC=0 STUB_AUTOFIX_OUT="" \
         STUB_CURL_RC=0 STUB_CURL_CODE=200 STUB_POST_RC=0 STUB_FILES_RC=0 STUB_AUTOFIX_ERR="" \
         STUB_FILES='[[{"filename":"lib/a.dart","patch":"@@ -1,2 +1,10 @@\n+x"}]]' \
         PR_REVIEW_LEARN_DIR="$C/learn" PEER_REVIEW_ENGINE=intense
  unset STUB_AUTOFIX_OUT_stacked STUB_AUTOFIX_RC_stacked STUB_AUTOFIX_OUT_trunk STUB_AUTOFIX_RC_trunk \
        STUB_AUTOFIX_OUT_lint STUB_AUTOFIX_RC_lint AUTOFIX_LINT

  author alice
}
run() { rc=0; ( cd "${CWD:-$C/repo}" && "$HERE/peer-review.sh" "$@" ) >"$C/stdout" 2>"$C/stderr" || rc=$?; }
rc_is()  { [ "$rc" = "$1" ]; }
said()   { grep -qxF -- "$1" "$C/stdout"; }
silent() { ! grep -q "^$1=" "$C/stdout"; }               # no line of that kind at all
logged() { [ -f "$C/log/$1" ] && grep -qF -- "$2" "$C/log/$1"; }
says()   { grep -qiE -- "$1" "$C/stderr"; }               # a refusal must name its reason
calls()  { if [ -f "$C/log/$1" ]; then wc -l < "$C/log/$1" | tr -d ' '; else echo 0; fi; }
posts()  { if [ -f "$C/log/gh" ]; then grep -c '^api -X POST' "$C/log/gh" || true; else echo 0; fi; }
not()    { ! "$@"; }
absent() { for p; do [ ! -e "$p" ] || return 1; done; }
decided() { [ "$(cat "$1/decision/decision")" = "$2" ]; }
why()     { [ "$(cat "$1/decision/why")" = "$2" ]; }
payload() { jq -e "$1" "$C/log/posted-input"; }            # payload <jq test> -- the review ship posted
event()   { jq -se "$1" "$C/learn/events.jsonl"; }         # event <jq test> -- over every learn event
lesson()  { jq -e "$1" "$INT/decision/lesson.json"; }
taught() {  # taught <severity> <for> [against] -- that many PRs where the owner approved over a request-changes, or didn't
  mkdir -p "$C/learn"
  jq -nc --arg s "$1" --argjson n "$(($2 + ${3:-0}))" 'range($n) | "https://github.com/acme/widgets/pull/\(100 + .)" as $u
    | {kind: "prepare", ts: "2026-12-01T00:00:00Z", key: "widgets#\(100 + .)", url: $u, sha: "aa", base: "request-changes", severity: $s}' \
    > "$C/learn/events.jsonl"
  jq -n --argjson f "$2" --argjson n "$(($2 + ${3:-0}))" '[range($n) | {key: "widgets#\(100 + .)", value: {state: "OPEN", reviews: [
    {state: (if . < $f then "APPROVED" else "CHANGES_REQUESTED" end), at: "2026-12-02T00:00:00Z", sha: "aa", url: "u"}]}}] | from_entries' \
    > "$C/learn/reviews.json"
}

echo "engine: regular by default; intense (asked for) probes ollama and fails if it is not ready"
setup; run 7 --no-cache
check "probe passes: exits 0"                      rc_is 0
check "  runs intense, options passed through"     logged intense-review.sh "7 --no-cache"
check "  never runs the regular review"            [ "$(calls pr-review.sh)" = 0 ]
check "  never asks the engine to skip a fix"     not logged intense-review.sh "--no-fix"
check "  says so"                                  said "ENGINE=intense"
check "  probes the refuter's model, not a default" logged curl '"model":"glm-5.3-flash"'
check "  the key goes on stdin"                    logged curl-config "Bearer k-secret-123"
check "  never on argv"                            not logged curl "k-secret-123"
check "  decides in the intense store"             decided "$INT" approve

setup; export PR_REVIEW_INTENSE_REFUTER=ollama:qwen-9; run 7; unset PR_REVIEW_INTENSE_REFUTER
check "a configured refuter is the one probed"     logged curl '"model":"qwen-9"'

setup; unset OLLAMA_API_KEY PEER_REVIEW_ENGINE; export PR_REVIEW_REFUTER=ollama:glm-5.3-flash PR_REVIEW_FINDERS="ollama:x"; run 7
unset PR_REVIEW_REFUTER PR_REVIEW_FINDERS
check "default engine, no key: exits 0"                            rc_is 0
check "  never calls curl"                         [ "$(calls curl)" = 0 ]
check "  runs the regular review"                  [ "$(calls pr-review.sh)" = 1 ]
check "  says so"                                  said "ENGINE=regular"
check "  with pr-review's own defaults, no ollama leaking in from env" \
      logged pr-review.sh "7 REFUTER= FINDERS="
check "  decides in the regular store"             decided "$REG" approve
check "  nothing in the intense store"             [ ! -e "$INT/decision" ]

setup; export STUB_CURL_CODE=401; run 7
check "intense, probe 401: fails, no fallback"     rc_is 1
check "  says it isn't ready"                      says "isn't ready"
check "  reviews nothing"                          [ "$(calls intense-review.sh)$(calls pr-review.sh)" = 00 ]
unset STUB_CURL_CODE

setup; export PR_REVIEW_INTENSE_FINDERS=anthropic:claude-opus-5-5@medium PR_REVIEW_INTENSE_REFUTER=agy:gemini-x; run 7
unset PR_REVIEW_INTENSE_FINDERS PR_REVIEW_INTENSE_REFUTER
check "an intense refuter not on ollama: intense, no probe" said "ENGINE=intense"
check "  never calls curl"                         [ "$(calls curl)" = 0 ]

setup; export PR_REVIEW_INTENSE_REFUTER=anthropic:claude-x; run 7; unset PR_REVIEW_INTENSE_REFUTER
check "an intense refuter of a finder's family: fails, no fallback" rc_is 1
check "  reviews nothing"                          [ "$(calls intense-review.sh)$(calls pr-review.sh)" = 00 ]
check "  never calls curl"                         [ "$(calls curl)" = 0 ]

setup; unset OLLAMA_API_KEY PEER_REVIEW_ENGINE; export PR_REVIEW_PRESET=intense; run 7; unset PR_REVIEW_PRESET
check "the regular engine never inherits a preset" logged pr-review.sh "PRESET="
check "  of any kind"                              not logged pr-review.sh "PRESET=intense"
check "  never runs intense"                       [ "$(calls intense-review.sh)" = 0 ]
setup; unset OLLAMA_API_KEY PEER_REVIEW_ENGINE; run 7 --no-cache --style architect
check "--style passes through to the regular engine" logged pr-review.sh "7 --no-cache --style architect"
setup; run 7 --ship --style architect
check "a decision step --ship takes no --style"    rc_is 1
check "  and reviews nothing"                      [ "$(calls pr-review.sh)" = 0 ]
setup; export STUB_CURL_RC=28 STUB_CURL_CODE=000; run 7
check "intense, probe times out: fails, no fallback" rc_is 1
check "  probe is capped"                          logged curl "--max-time"

echo "decision"
setup; run 7
check "clean: STATUS=prepared"                     said "STATUS=prepared"
check "  DECISION=approve"                         said "DECISION=approve"
check "  pinned to the SHA the report says it read" [ "$(cat "$INT/decision/sha")" = "$REV" ]
check "  never calls autofix"                      [ "$(calls autofix)" = 0 ]
check "  posts nothing yet"                        [ "$(posts)" = 0 ]
check "  says why, in one line"                    why "$INT" "approve: 0 confirmed of 0 findings, every slice reviewed"
check "  no inline review to post"                 [ ! -e "$INT/decision/review.json" ]

setup; export STUB_REVIEW="$(merged "$(finding REFUTED 'r1')" "$(finding UNVERIFIABLE 'u1')")"; run 7
check "only refuted/unverifiable: DECISION=approve" said "DECISION=approve"
check "  pinned to meta.json's SHA"                [ "$(cat "$INT/decision/sha")" = "$REV" ]
check "  the approval names no unchecked claim"    not grep -q u1 "$INT/decision/body.md"
check "  says why, counting what was found"        why "$INT" "approve: 0 confirmed of 2 findings, every slice reviewed"

setup; export STUB_REVIEW=gaps; run 7
check "slices went unreviewed: no approval"        rc_is 1
check "  says why"                                 says "unreviewed|incomplete"
check "  no decision"                              silent DECISION
check "  nothing to ship"                          [ ! -e "$INT/decision" ]
setup; export STUB_REVIEW=no-anthropic; run 7
check "no anthropic finder: no approval"           rc_is 1
check "  no decision"                              silent DECISION
setup; export STUB_REVIEW="$(merged "$(finding REFUTED r1)")" \
  STUB_REPORT_EXTRA="> ⚠️ **Incomplete.** These review slices produced nothing: c02."; run 7
check "findings but incomplete: no approval"       rc_is 1
check "  no decision"                              silent DECISION

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(finding ERROR e1)")"; run 7
check "an ERROR verdict: exits 1"                  rc_is 1
check "  says why"                                 says "ERROR|not checked"
check "  no decision"                              silent DECISION
check "  never calls autofix"                      [ "$(calls autofix)" = 0 ]
setup; export STUB_REVIEW="$(merged "$(finding MAYBE m1)")"; run 7
check "an unknown verdict counts as unchecked"     rc_is 1
check "  no decision"                              silent DECISION

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
check "carol, CONFIRMED: DECISION=fix"               said "DECISION=fix"
check "  prepares the fix from the reviewed SHA"   logged autofix "MODE=prepare FROZEN=$INT/autofix REVIEWER= ARGS=7 $REV $ROOT $INT"
check "  relays autofix's status"                  said "STATUS=prepared"
check "  records the decision"                     decided "$INT" fix
check "  relays which model wrote the fix"         said "IMPLEMENTER=claude-opus-5-5"
check "  says why"                                 why "$INT" "fix: 1 confirmed; carol is a fix author and autofix prepared a patch"

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED 'Old value leaks past @reset')" "$(finding UNVERIFIABLE 'SECRET-UNCHECKED')")"; run 7
check "anyone else, CONFIRMED: DECISION=request-changes" said "DECISION=request-changes"
check "  never calls autofix"                      [ "$(calls autofix)" = 0 ]
check "  body names the confirmed finding"         grep -qF "Old value leaks past" "$INT/decision/body.md"
check "  and only that one"                        not grep -q SECRET-UNCHECKED "$INT/decision/body.md"
check "  no live @ in it"                          not grep -qE '(^|[^A-Za-z0-9])@[A-Za-z0-9_]' "$INT/decision/body.md"
check "  says why"                                 why "$INT" "request-changes: 1 confirmed; alice is not a fix author"
J="$INT/decision/review.json"
check "  freezes the inline review"                jq -e '.event == "REQUEST_CHANGES" and .commit_id == "'"$REV"'"' "$J"
check "  its body is body.md"                      [ "$(jq -j .body "$J")" = "$(cat "$INT/decision/body.md")" ]
check "  the finding in the diff is a comment"     jq -e '[.comments[] | select(.path == "lib/a.dart" and .line == 3)] | length == 1' "$J"
check "  and a one-liner in the body, not in full" not grep -qF "call reset twice" "$INT/decision/body.md"
check "  no unchecked claim in a comment"          not grep -q SECRET-UNCHECKED "$J"
check "  no mechanism in a comment"                not grep -qF "reset skips" "$J"
check "  no live @ in a comment"                   not jq -e '[.comments[].body | test("(^|[^A-Za-z0-9`])@[A-Za-z0-9_]")] | any' "$J"

# A finding off the diff can't be a comment: it goes in the body in full, never nowhere.
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED 'In the diff')" "$(finding CONFIRMED 'Off the diff' lib/b.dart:9)")"; run 7
J="$INT/decision/review.json"
check "every CONFIRMED finding is a comment or a full body entry" \
      jq -e '[.comments[].marker] == ["`lib/a.dart:3`"] and (.body | contains("`lib/b.dart:9`") and contains("call reset twice"))' "$J"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_FILES_RC=1; run 7
check "the diff can't be read: still decided"      said "DECISION=request-changes"
check "  every finding in full in the body"        grep -qF "call reset twice" "$INT/decision/body.md"
check "  no inline review"                         [ ! -e "$INT/decision/review.json" ]
setup; export PR_REVIEW_FIX_AUTHORS="bob alice" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
export PR_REVIEW_FIX_AUTHORS=carol
check "the fix allowlist is configurable"          said "DECISION=fix"

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_RC=1; run 7
check "autofix refuses carol's patch: exits 0"       rc_is 0
check "  falls back to DECISION=request-changes"   said "DECISION=request-changes"
check "  leaves no half-made fix to --ship"        [ ! -e "$INT/autofix" ]
check "  says why, without a reason it wasn't given" why "$INT" "request-changes: 1 confirmed; autofix didn't prepare a fix (exit 1)"
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_RC=1 STUB_AUTOFIX_ERR="the patch failed the test gate"; run 7
check "  and with autofix's last word when it gave one" \
      why "$INT" "request-changes: 1 confirmed; autofix didn't prepare a fix (autofix: the patch failed the test gate)"
check "  which still reaches the terminal"         says "the patch failed the test gate"
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_OUT=STATUS=stale STUB_AUTOFIX_RC=1; run 7
check "carol pushed during the review: exits 1"      rc_is 1
check "  relays stale"                             said "STATUS=stale"
check "  no decision"                              silent DECISION
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_OUT=STATUS=exists:https://x/pull/5; run 7
check "a fix PR already exists: relayed"           said "STATUS=exists:https://x/pull/5"
check "  no decision"                              silent DECISION
# B140: a limited implementer must not turn into a verdict -- nothing frozen, nothing to ship.
DEFERRED=$'STATUS=deferred\nRESUME_AT=1793300000'
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_OUT="$DEFERRED" STUB_AUTOFIX_RC=75; run 7
check "autofix deferred on a rate limit: exits 75"   rc_is 75
check "  relays deferred"                           said "STATUS=deferred"
check "  and when to resume"                        said "RESUME_AT=1793300000"
check "  no decision"                               silent DECISION
check "  nothing frozen for --ship to post"         absent "$INT/decision" "$INT/autofix"
# Stage 1 of the review itself is limited: the engine's exit 75 and its RESUME_AT reach the watcher.
setup; export STUB_ENGINE_RC=75 STUB_ENGINE_OUT=$'STATUS=deferred\nRESUME_AT=1793300060'; run 7
check "the review's stage 1 deferred on a limit: exits 75" rc_is 75
check "  relays deferred"                           said "STATUS=deferred"
check "  and the engine's RESUME_AT"                said "RESUME_AT=1793300060"
check "  no decision"                               silent DECISION
setup; export STUB_REVIEW="$(merged "$(pre CONFIRMED p1)")" STUB_AUTOFIX_OUT_trunk="$DEFERRED" STUB_AUTOFIX_RC_trunk=75; run 7
check "the trunk lane deferred too: exits 75"        rc_is 75
check "  no verdict without its fix"                silent DECISION

setup; mkdir -p "$INT/decision" "$INT/autofix" "$REG/decision"; touch "$INT/autofix/left-over"
echo "$REV" > "$REG/decision/sha"; echo approve > "$REG/decision/decision"; export STUB_ENGINE_RC=3; run 7
check "review failed: non-zero"                    [ "$rc" != 0 ]
check "  no decision"                              silent DECISION
check "  leaves no earlier decision in either store" absent "$INT/decision" "$REG/decision"
check "  nor an earlier fix"                       [ ! -e "$INT/autofix" ]
setup; mkdir -p "$INT"; export STUB_ENGINE_RC=0
# an engine that exits 0 having written nothing must not let an older report approve --
# and that older report is a clean one at the live head, so only the set-aside stops it
printf 'u · reviewed at head `%s`\n\n**No findings.** opus reviewed the diff.\n' "$REV" > "$INT/pr7-review.md"
cat > "$C/quiet" <<'Q'
#!/usr/bin/env bash
exit 0
Q
chmod +x "$C/quiet"; PEER_REVIEW_INTENSE="$C/quiet" run 7
check "an engine that wrote no report: no decision" silent DECISION
check "  exits 1"                                  rc_is 1
check "  says why"                                 says "no report"
check "  the older report is set aside"            [ -f "$INT/pr7-review.md.prev" ]

setup; mkdir -p "$REG/decision"; echo "$REV" > "$REG/decision/sha"; echo approve > "$REG/decision/decision"; run 7
check "a review that succeeds in one store clears the other's earlier decision" absent "$REG/decision"

echo "refused before spending on a review"
setup; export STUB_ME=ALICE; run 7
check "your own PR"                                rc_is 1
check "  says why"                                 says "your own"
check "  no probe, no review"                      [ "$(calls curl)$(calls intense-review.sh)$(calls pr-review.sh)" = 000 ]
setup; export STUB_PRVIEW="$(prview app/dependabot true OPEN false)"; run 7
check "bot author"                                 rc_is 1
check "  says why"                                 says bot
check "  no review"                                [ "$(calls intense-review.sh)$(calls pr-review.sh)" = 00 ]
setup; export STUB_PRVIEW="$(prview alice false CLOSED false)"; run 7
check "PR closed unmerged"                         rc_is 1
check "  says why"                                 says "not open or merged"
check "  no review"                                [ "$(calls intense-review.sh)$(calls pr-review.sh)" = 00 ]
setup; author carol; export STUB_PRVIEW="$(prview carol false OPEN true)" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
check "fork PR by a fix author: nothing stacked"   said "DECISION=request-changes"
check "  says why"                                 why "$INT" "request-changes: 1 confirmed; #7 comes from a fork, so no fix can be stacked on it"
for opt in --post --inline --yes; do
  setup; run 7 $opt
  check "$opt (the decision is posted by --ship)"  rc_is 1
  check "  says why"                               says "$opt"
  check "  no review"                              [ "$(calls intense-review.sh)" = 0 ]
done
setup; run 7 --sha abc123
check "--sha (the decision is about the live head)" rc_is 1
check "  says why"                                 says "--sha"
setup; run 7 --persona /some/persona.md
check "--persona (a lens must never freeze a decision)" rc_is 1
check "  says why"                                 says "--persona is not supported here"
check "  the path is not taken for a PR"           not says "unexpected argument"
check "  no review"                                [ "$(calls intense-review.sh)" = 0 ]
setup; CWD="$C" run 7
check "outside a git repo"                         rc_is 1
check "  says why"                                 says "git repo"
setup; run
check "no PR number"                               rc_is 1
check "  prints usage"                             says usage

echo "ship"
setup; run 7 --ship
check "nothing prepared: refused"                  rc_is 1
check "  says why"                                 says "nothing prepared"
check "  posts nothing"                            [ "$(posts)$(calls autofix)" = 00 ]

setup; run 7; run 7 --ship
check "approve: exits 0"                           rc_is 0
check "  posts APPROVE"                            logged gh "event=APPROVE"
check "  pinned to the reviewed SHA"               logged gh "commit_id=$REV"
check "  posts the frozen body"                    cmp -s "$C/log/posted-body" "$INT/decision/body.md"
check "  relays it"                                said "STATUS=approved:$URL"
check "  never re-runs the review"                 [ "$(calls intense-review.sh)" = 1 ]
run 7 --ship
check "  a second ship posts nothing more"         [ "$(posts)" = 1 ]
check "  and says where the first went"            said "STATUS=exists:$URL"

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
printf '\nEDITED BEFORE SHIPPING\n' >> "$INT/decision/body.md"; run 7 --ship
check "request-changes: posts REQUEST_CHANGES"     logged gh "event=REQUEST_CHANGES"
check "  pinned to the reviewed SHA"               logged gh "commit_id=$REV"
check "  posts the body as edited"                 grep -q "EDITED BEFORE SHIPPING" "$C/log/posted-body"
check "  relays it"                                said "STATUS=changes-requested:$URL"
check "  with the frozen inline comment"           payload '.comments | length == 1'
check "  and nothing GitHub doesn't take"          payload '[.comments[] | has("marker")] | any | not'
check "  keeps what it posted"                     cmp -s "$C/log/posted-input" "$INT/decision/outgoing.json"

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED keep)" "$(finding CONFIRMED drop lib/a.dart:5)")"; run 7
grep -vF '`lib/a.dart:5`' "$INT/decision/body.md" > "$C/b"; cp "$C/b" "$INT/decision/body.md"; run 7 --ship
check "a finding's line deleted from body.md: its comment isn't posted" payload '[.comments[].line] == [3]'
check "  the other one is"                         payload '.comments[0].body | contains("keep")'
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_POST_RC=22; run 7 --ship
check "GitHub refuses the review (422): exits 1"   rc_is 1
check "  not marked as posted"                     [ ! -e "$INT/decision/posted" ]
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; rm -f "$INT/decision/review.json"; run 7 --ship
check "an older freeze with no review.json: body only" payload '.comments == [] and .event == "REQUEST_CHANGES"'
check "  as frozen"                                cmp -s "$C/log/posted-body" "$INT/decision/body.md"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
printf '  \n' > "$INT/decision/body.md"; run 7 --ship
check "request-changes with a blank body: refused" rc_is 1
check "  posts nothing"                            [ "$(posts)" = 0 ]

setup; run 7; export STUB_LIVE="$NEW"; author alice; run 7 --ship
check "head moved since the review: STATUS=stale"  said "STATUS=stale"
check "  exits 1"                                  rc_is 1
check "  posts nothing"                            [ "$(posts)" = 0 ]
check "  records the head it saw, for the dashboard" [ "$(cat "$INT/decision/stale")" = "$NEW" ]
setup; run 7; export STUB_PRVIEW="$(prview alice false MERGED false)"; run 7 --ship
check "merged since the review: refused"           rc_is 1
check "  posts nothing"                            [ "$(posts)" = 0 ]
setup; run 7; export STUB_POST_RC=1; run 7 --ship
check "the post fails: exits 1"                    rc_is 1
check "  not marked as posted"                     absent "$INT/decision/posted"
check "  gh can't say if it arrived: STATUS=unknown" said "STATUS=unknown"
run 7 --ship
check "  a re-run posts nothing"                   [ "$(posts)" = 1 ]
export STUB_POST_RC=0; run 7 --decide approve; run 7 --ship
check "  chosen again, it goes out"                said "STATUS=approved:$URL"
check "    marked as posted, and no longer unknown" eval '[ -s "$INT/decision/posted" ] && absent "$INT/decision/unknown"'
setup; run 7; STUB_POST_RC=1 run 7 --ship; echo "another body" > "$C/mine.md"; run 7 --decide approve --body-file "$C/mine.md"
check "chosen again with a body of its own: that one" cmp -s "$C/mine.md" "$INT/decision/body.md"
check "  and clears the mark"                      absent "$INT/decision/unknown"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; STUB_POST_RC=1 run 7 --ship; run 7 --decide approve
check "another decision after it is that decision" decided "$INT" approve
check "  and clears the mark"                      absent "$INT/decision/unknown"

setup; run 7; mkdir -p "$REG/decision"; cp "$INT/decision/"* "$REG/decision/"; run 7 --ship
check "a decision in both stores: refused"         rc_is 1
check "  says why"                                 says "both"
check "  posts nothing"                            [ "$(posts)" = 0 ]

setup; unset OLLAMA_API_KEY PEER_REVIEW_ENGINE; run 7; run 7 --ship
check "ships from the store the review used"       said "STATUS=approved:$URL"

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --ship
check "fix: ships the frozen patch, asking the author" \
      logged autofix "MODE=ship FROZEN=$INT/autofix REVIEWER=carol ARGS=7 $REV $ROOT $INT"
check "  relays the opened PR, as its lane"        said "LANE=stacked STATUS=opened:https://github.com/acme/widgets/pull/99"
check "  relays the reviewer request"              said "REVIEWER=requested:carol"
check "  posts no review of its own"               [ "$(posts)" = 0 ]
check "  records where the fix PR went"            [ "$(cat "$INT/decision/posted")" = https://github.com/acme/widgets/pull/99 ]
run 7 --ship
check "  a second ship opens nothing more"         [ "$(grep -c MODE=ship "$C/log/autofix")" = 1 ]
check "  and says where the first went"            said "LANE=stacked STATUS=exists:https://github.com/acme/widgets/pull/99"
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_AUTOFIX_RC=1; run 7 --ship
check "fix ship failed: exits 1"                   rc_is 1

echo "store layout, config file, PR references"
# home_run: a run with no store env, HOME in the sandbox -- the defaults and the config file.
home_run() { ( unset PR_REVIEW_DIR PR_REVIEW_INTENSE_DIR; HOME="$C/home"; export HOME; run "$@" ); }
setup; home_run 7
check "the intense store defaults to ~/.reviews/_intense/<author>/<repo>/<N>" decided "$C/home/.reviews/_intense/alice/widgets/7" approve
setup; export STUB_PRVIEW="$(prview alice false OPEN false)" STUB_CURL_CODE=401; PEER_REVIEW_ENGINE=regular home_run 7
check "the regular store defaults to ~/.reviews/<author>/<repo>/<N>" decided "$C/home/.reviews/alice/widgets/7" approve
setup; home_run 7; home_run 7 --ship
check "ship finds a decision in the default store"  said "STATUS=approved:$URL"
setup; author alice; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"
printf 'PR_REVIEW_FIX_AUTHORS=alice\n' > "$C/config.env"; chmod 600 "$C/config.env"
( unset PR_REVIEW_FIX_AUTHORS; REVIEW_SKILLS_CONFIG="$C/config.env" run 7 )
check "fix authors come from the config file"      said "DECISION=fix"
setup; author alice; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"
( unset PR_REVIEW_FIX_AUTHORS; run 7 )
check "no fix authors configured: request-changes" said "DECISION=request-changes"
setup; run acme/widgets#7
check "owner/repo#N is accepted"                   decided "$INT" approve
setup; run https://github.com/acme/widgets/pull/7
check "a PR URL is accepted"                       decided "$INT" approve
setup; run other/thing#7
check "a PR in another repo is refused"            rc_is 1
check "  naming both repos"                        says "other/thing.*acme/widgets"
check "  before any probe or review"               [ "$(calls curl)$(calls intense-review.sh)$(calls pr-review.sh)" = 000 ]
setup; run 7
check "the engine runs under this run's lock"      logged lock "$SB/locks/github.com_acme_widgets_pull_7"
check "  released when the run ends"               [ ! -L "$SB/locks/github.com_acme_widgets_pull_7" ]
setup; mkdir -p "$SB/locks"; ln -s $$ "$SB/locks/github.com_acme_widgets_pull_7"; run 7
check "a PR another live run holds is refused"     rc_is 1
check "  naming why"                               says "already being reviewed"
check "  before any probe or review"               [ "$(calls curl)$(calls intense-review.sh)$(calls pr-review.sh)" = 000 ]
check "  and the holder's lock is left alone"      [ "$(readlink "$SB/locks/github.com_acme_widgets_pull_7")" = "$$" ]
rm -f "$SB/locks/github.com_acme_widgets_pull_7"
setup; run 7x
check "junk is refused"                            rc_is 1


echo "lanes: what the PR introduced decides; what was on its base gets a trunk fix PR"
setup; export STUB_REVIEW="$(merged "$(pre CONFIRMED p1)")"; run 7
check "open, only pre-existing confirmed: approve" said "DECISION=approve"
check "  says why"                                 why "$INT" "approve: none of 1 finding introduced by #7 confirmed, every slice reviewed; 1 already on its base"
check "  plus the trunk lane, prepared"            said "LANE=trunk STATUS=prepared"
check "  frozen in its own dir"                    logged autofix "MODE=prepare FROZEN=$INT/autofix/trunk REVIEWER= ARGS=7 $REV $ROOT $INT LANE=trunk"
check "  whoever the author"                       [ "$(calls autofix)" = 1 ]
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(pre CONFIRMED p1)")"; run 7
check "one of each, a fix author: fix"             said "DECISION=fix"
check "  stacked frozen"                           [ -s "$INT/autofix/fix.patch" ]
check "  and trunk beside it"                      [ -s "$INT/autofix/trunk/fix.patch" ]
check "  each says its lane"                       said "LANE=stacked STATUS=prepared"
check "    trunk too"                              said "LANE=trunk STATUS=prepared"
check "  counts only what it introduced"           why "$INT" "fix: 1 confirmed; carol is a fix author and autofix prepared a patch"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED 'Introduced one')" "$(pre CONFIRMED 'Already there')")"; run 7
check "one of each, anyone else: request-changes"  said "DECISION=request-changes"
check "  the body names what it introduced"        grep -qF "Introduced one" "$INT/decision/body.md"
check "  and not what was already there"           not grep -qF "Already there" "$INT/decision/body.md"
check "  plus the trunk lane"                      [ -s "$INT/autofix/trunk/fix.patch" ]
setup; export STUB_REVIEW="$(merged "$(pre CONFIRMED p1)")" STUB_AUTOFIX_OUT_trunk=STATUS=dropped; run 7
check "trunk lane finds nothing on trunk: still decided" said "DECISION=approve"
check "  relays dropped"                           said "LANE=trunk STATUS=dropped"
check "  nothing frozen for it"                    [ ! -e "$INT/autofix/trunk" ]
setup; export STUB_REVIEW="$(merged "$(pre CONFIRMED p1)")" STUB_AUTOFIX_OUT_trunk=STATUS=x STUB_AUTOFIX_RC_trunk=1; run 7
check "trunk lane fails: the decision still stands" said "DECISION=approve"
check "  says so"                                  says "trunk lane"

setup; export STUB_PRVIEW="$(prview alice false MERGED false)" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
check "merged, confirmed: the trunk lane's fix"    said "DECISION=fix"
check "  one lane, whoever the author"             [ "$(calls autofix)" = 1 ]
check "  and it is trunk"                          logged autofix "LANE=trunk"
check "  nothing stacked"                          [ ! -e "$INT/autofix/fix.patch" ]
check "  says why"                                 why "$INT" "fix: 1 confirmed; #7 merged, so the trunk lane fixes them on its base"
# The lint lane runs before the freeze, so a deferral leaves nothing for --ship to post.
setup; export STUB_PRVIEW="$(prview alice false MERGED false)" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" \
  AUTOFIX_LINT=1 STUB_AUTOFIX_OUT_lint="$DEFERRED" STUB_AUTOFIX_RC_lint=75; run 7
check "merged, lint lane deferred: exits 75"        rc_is 75
check "  relays deferred"                           said "STATUS=deferred"
check "  and when to resume"                        said "RESUME_AT=1793300000"
check "  no decision left for --ship"               absent "$INT/decision"
setup; export STUB_PRVIEW="$(prview alice false MERGED false)"; run 7
check "merged, nothing confirmed: merged-clean"    said "STATUS=merged-clean"
check "  nothing decided"                          [ ! -e "$INT/decision/decision" ]
setup; export STUB_PRVIEW="$(prview alice false MERGED false)" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_OUT_trunk=STATUS=dropped; run 7
check "merged, the trunk lane drops it: exits 0"   rc_is 0
check "  settled as merged-clean"                  said "STATUS=merged-clean"
setup; export STUB_PRVIEW="$(prview alice false MERGED false)" STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")" STUB_AUTOFIX_OUT_trunk=STATUS=exists:https://x/pull/5; run 7
check "merged, trunk's fix PR already open: exists" said "STATUS=exists:https://x/pull/5"
check "  exits 0"                                  rc_is 0
check "  nothing decided"                          [ ! -e "$INT/decision/decision" ]
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_PRVIEW="$(prview alice false MERGED false)"; run 7 --decide approve
check "merged, --decide approve: refused"          rc_is 1
check "  says why"                                 says "only fix"
run 7 --decide fix
check "merged, --decide fix: the trunk lane"       said "LANE=trunk STATUS=prepared"
check "  decided fix"                              decided "$INT" fix

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(pre CONFIRMED p1)")"; run 7
export STUB_AUTOFIX_OUT_trunk=STATUS=failed STUB_AUTOFIX_RC_trunk=1; run 7 --ship
check "ship, two lanes, the second fails: exits 1" rc_is 1
check "  the first went out"                       said "LANE=stacked STATUS=opened:https://github.com/acme/widgets/pull/99"
check "  asked the author on the stacked one"     logged autofix "REVIEWER=carol ARGS=7 $REV $ROOT $INT LANE=stacked"
check "  and nobody on the trunk one"              logged autofix "MODE=ship FROZEN=$INT/autofix/trunk REVIEWER= ARGS"
check "  the second isn't marked"                  [ ! -e "$INT/decision/posted.trunk" ]
unset STUB_AUTOFIX_OUT_trunk STUB_AUTOFIX_RC_trunk; run 7 --ship
check "  a re-ship leaves the first alone"         [ "$(grep -c 'MODE=ship.*LANE=stacked' "$C/log/autofix")" = 1 ]
check "  and posts the second"                     said "LANE=trunk STATUS=opened:https://github.com/acme/widgets/pull/99"
check "  and marks it"                             [ -s "$INT/decision/posted.trunk" ]
check "  exits 0"                                  rc_is 0
setup; export STUB_REVIEW="$(merged "$(pre CONFIRMED p1)")"; run 7; run 7 --ship
check "ship an approve with a trunk lane: approved" said "STATUS=approved:$URL"
check "  and the trunk PR opened"                  said "LANE=trunk STATUS=opened:https://github.com/acme/widgets/pull/99"
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
export STUB_PRVIEW="$(prview carol false MERGED false)" STUB_AUTOFIX_OUT_stacked=STATUS=retarget STUB_AUTOFIX_RC_stacked=1; run 7 --ship
check "stacked lane, PR merged since: retarget"    said "LANE=stacked STATUS=retarget"
check "  exits 1"                                  rc_is 1
unset STUB_AUTOFIX_OUT_stacked STUB_AUTOFIX_RC_stacked
run 7 --decide fix
check "  --decide fix re-freezes it on trunk"      said "LANE=trunk STATUS=prepared"
check "  the stacked lane is gone"                 [ ! -e "$INT/autofix/fix.patch" ]
run 7 --ship
check "  the next ship opens trunk alone"          said "LANE=trunk STATUS=opened:https://github.com/acme/widgets/pull/99"
check "    and exits 0"                            rc_is 0
unset STUB_AUTOFIX_OUT_stacked STUB_AUTOFIX_RC_stacked
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_PRVIEW="$(prview alice false MERGED false)"; run 7 --ship
check "a review frozen open, merged since: exits 1" rc_is 1
check "  says merged"                              said "STATUS=merged"
check "  posts nothing"                            [ "$(posts)" = 0 ]

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_PRVIEW="$(prview alice false MERGED false)"; run 7 --decide fix; run 7 --ship
run 7 --decide fix
check "a merged fix shipped: --decide refused"     rc_is 1
check "  says where it went"                       says "already went out"

setup; export AUTOFIX_LINT=1; run 7
check "AUTOFIX_LINT=1: the lint lane beside it"    said "LANE=lint STATUS=prepared"
check "  frozen in its own dir"                    logged autofix "MODE=prepare FROZEN=$INT/autofix/lint REVIEWER= ARGS=7 $REV $ROOT $INT LANE=lint"
check "  the decision is the review's"             said "DECISION=approve"
run 7 --ship
check "  ship opens it"                            said "LANE=lint STATUS=opened:https://github.com/acme/widgets/pull/99"
check "  and marks it"                             [ -s "$INT/decision/posted.lint" ]
setup; export AUTOFIX_LINT=1 STUB_AUTOFIX_OUT_lint=STATUS=none; run 7
check "lint lane, nothing to lint: still decided"  said "DECISION=approve"
check "  nothing frozen for it"                    [ ! -e "$INT/autofix/lint" ]
setup; run 7
check "no AUTOFIX_LINT: no lint lane"              not logged autofix "LANE=lint"

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(pre CONFIRMED p1)")"; run 7
export STUB_PRVIEW="$(prview carol false MERGED false)" STUB_AUTOFIX_OUT_stacked=STATUS=retarget STUB_AUTOFIX_RC_stacked=1; run 7 --ship
unset STUB_AUTOFIX_OUT_stacked STUB_AUTOFIX_RC_stacked; run 7 --decide fix
check "retarget after trunk went out: refused"     rc_is 1
check "  says a follow-up is needed"               says "follow-up by hand"
check "  the shipped trunk lane untouched"         [ "$(grep -c 'MODE=prepare.*LANE=trunk' "$C/log/autofix")" = 1 ]
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(pre CONFIRMED p1)")"; run 7; run 7 --decide approve
check "--decide approve drops the stacked lane"    [ ! -e "$INT/autofix/fix.patch" ]
check "  and keeps the trunk one"                  [ -s "$INT/autofix/trunk/fix.patch" ]

echo "decide: re-freeze a different decision from the review already done"
setup; run 7 --decide approve
check "nothing reviewed: refused"                  rc_is 1
check "  says why"                                 says "nothing reviewed"

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --decide approve
check "approve over request-changes: exits 0"      rc_is 0
check "  says so"                                  said "DECISION=approve"
check "  records it"                               decided "$INT" approve
check "  keeps the reviewed SHA"                   [ "$(cat "$INT/decision/sha")" = "$REV" ]
check "  the body is an approval"                  grep -q "confirmed no findings" "$INT/decision/body.md"
check "  says it was set by hand"                  why "$INT" "approve: set by hand"
check "  drops the inline review it replaces"      [ ! -e "$INT/decision/review.json" ]
check "  never re-runs the review"                 [ "$(calls intense-review.sh)" = 1 ]
check "  posts nothing"                            [ "$(posts)" = 0 ]

setup; run 7; run 7 --decide request-changes
check "request-changes, nothing confirmed, no body: refused" rc_is 1
check "  says why"                                 says "body"
check "  the earlier decision stands"              decided "$INT" approve
setup; run 7; printf 'Please add a test.\n' > "$C/b.md"; run 7 --decide request-changes --body-file "$C/b.md"
check "request-changes with a body file: decided"  decided "$INT" request-changes
check "  the body is that file"                    cmp -s "$C/b.md" "$INT/decision/body.md"
check "  says so"                                  why "$INT" "request-changes: set by hand, with its own body"
check "  no inline review: the body is all of it"  [ ! -e "$INT/decision/review.json" ]
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --decide approve; run 7 --decide request-changes
check "request-changes by hand from the review: the inline review is back" \
      jq -e '.comments | length == 1' "$INT/decision/review.json"

setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --decide fix
check "fix for an author not on the list"          said "DECISION=fix"
check "  prepares from the reviewed SHA"           logged autofix "MODE=prepare FROZEN=$INT/autofix REVIEWER= ARGS=7 $REV $ROOT $INT"
check "  records it"                               decided "$INT" fix
check "  says it was set by hand"                  why "$INT" "fix: set by hand"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; export STUB_AUTOFIX_RC=1; run 7 --decide fix
check "autofix refuses the override: exits 1"      rc_is 1
check "  the earlier decision stands"              decided "$INT" request-changes
check "  leaves no half-made fix"                  [ ! -e "$INT/autofix" ]
setup; run 7; echo x > "$C/b.md"; run 7 --decide fix --body-file "$C/b.md"
check "fix takes no body file"                     rc_is 1

setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --decide approve
check "approve over fix: drops the frozen fix"     [ ! -e "$INT/autofix" ]
check "  records it"                               decided "$INT" approve

setup; run 7; run 7 --ship; echo x > "$C/b.md"; run 7 --decide request-changes --body-file "$C/b.md"
check "after shipping: refused"                    rc_is 1
check "  says why"                                 says "already"
setup; run 7; run 7 --decide maybe
check "an unknown decision: refused"               rc_is 1
setup; run 7; run 7 --decide approve --no-cache
check "--decide takes no review options"           rc_is 1
setup; run 7; run 7 --decide approve --ship
check "--decide and --ship together: refused"      rc_is 1
setup; run 7; run 7 --decide
check "--decide needs a value"                     rc_is 1

echo "a running review is visible, and stops being so when it ends"
setup
cat > "$C/peek" <<'P'
#!/usr/bin/env bash
cat "$PR_REVIEW_INTENSE_DIR/$STUB_AUTHOR/widgets/$1/running" > "$STUB_LOG/marker" 2>/dev/null || true
exec "$(dirname "$STUB_LOG")/../bin/intense-review.sh" "$@"
P
chmod +x "$C/peek"; PEER_REVIEW_INTENSE="$C/peek" run 7
check "the store dir holds a pid while it runs"    grep -qE '^[0-9]+$' "$C/log/marker"
check "  and not after"                            [ ! -e "$INT/running" ]
setup; export STUB_ENGINE_RC=3; run 7
check "a failed review leaves no marker"           [ ! -e "$INT/running" ]

echo "learning: a lesson turns request-changes into approve with notes"
setup; taught low 6 1; export STUB_REVIEW="$(merged "$(rated low false c1)" "$(rated low false c2 lib/z.dart:9)" "$(pre CONFIRMED c3)")"; run 7
check "a lesson that covers it: approve"           said "DECISION=approve"
check "  the body lists every introduced finding"  grep -qF '`lib/a.dart:3`' "$INT/decision/body.md"
check "    the one off the diff too"               grep -qF '`lib/z.dart:9`' "$INT/decision/body.md"
check "    as an approval"                         grep -q '^Approving at .*2 confirmed defects' "$INT/decision/body.md"
check "  the inline comment is kept"               jq -e '.event == "APPROVE" and (.comments | length == 1)' "$INT/decision/review.json"
check "  why names the lesson and its counts"      why "$INT" "approve with notes: 2 confirmed, none above low severity, which you don't block on (6 PRs for, 1 against)"
check "  lesson.json has the base decision"        lesson '. == {id: "low", base: "request-changes", support: 6, against: 1}'
check "  proposed is the final decision"           [ "$(cat "$INT/decision/proposed")" = approve ]
check "  the event has both"                       event '.[-1] | .kind == "prepare" and .base == "request-changes" and .final == "approve" and .lesson == "low" and .severity == "low"'
run 7 --ship
check "  ship approves"                            said "STATUS=approved:$URL"
check "    with the comment"                       payload '.event == "APPROVE" and (.comments | length == 1)'
check "    recorded with the lesson and the url"   event '.[-1] | .kind == "ship" and .lesson == "low" and .url == "'"$URL"'"'

setup; taught medium 5; export STUB_FILES_RC=1 STUB_REVIEW="$(merged "$(rated medium false c1)")"; run 7
check "the diff can't be read: still approve"      said "DECISION=approve"
check "  every finding in the body in full"        grep -qF '**Repro.** call reset twice' "$INT/decision/body.md"

setup; author carol; taught low 5; export STUB_AUTOFIX_RC=1 STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
check "no fix prepared for a fix author: approve"  said "DECISION=approve"
setup; author carol; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
check "a fix stays a fix"                          said "DECISION=fix"

still_blocks() {  # still_blocks <desc> <finding>...
  local d="$1"; shift; export STUB_REVIEW="$(merged "$@")"; run 7
  check "$d: request-changes"                      said "DECISION=request-changes"
  check "  and no lesson on record"                absent "$INT/decision/lesson.json"
}
setup; taught medium 9; still_blocks "one high among them" "$(rated low false c1)" "$(rated high false c2 lib/a.dart:5)"
setup; taught medium 9; still_blocks "one that may be security" "$(rated low false c1)" "$(rated low true c2 lib/a.dart:5)"
setup; taught medium 9; still_blocks "a second report of one defect that may be security" "$(rated low false c1)" "$(rated low true c2)"
setup; taught medium 9; still_blocks "one that doesn't say" "$(rated low false c1)" "$(rated low null c2 lib/a.dart:5)"
setup; taught medium 9; still_blocks "no security field, no severity" "$(finding CONFIRMED c1)"
setup; taught medium 9; export STUB_REPORT_EXTRA='**Incomplete.** c02'; still_blocks "a slice no one read" "$(rated low false c1)"
setup; taught low 9; still_blocks "low on, medium off: a medium one" "$(rated medium false c1)"
setup; taught low 4; still_blocks "four PRs" "$(rated low false c1)"

echo "learning: a lesson turned off between prepare and ship"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
echo '{"off": {"low": "2026-12-03T00:00:00Z"}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "ship posts nothing"                         [ "$(posts)" = 0 ]
check "  says so"                                  said "STATUS=lesson-off"
check "  exits 1"                                  rc_is 1
check "  and to choose again"                      says "choose again"
check "  and marks it"                             [ -s "$INT/decision/lesson-off" ]
echo '{"off": {}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "  on again: the refusal stands"             said "STATUS=lesson-off"
check "    and nothing is posted"                  [ "$(posts)" = 0 ]
run 7 --decide approve
check "approve chosen by hand clears the refusal"  absent "$INT/decision/lesson-off"
run 7 --ship
check "  and goes out"                             said "STATUS=approved:$URL"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7; echo '{' > "$C/learn/choices.json"; run 7 --ship
check "a learn dir that broke since: not called off" said "STATUS=lesson-unreadable"
check "  nothing is posted, and it says why"       says "choices.json"
check "  exits 1"                                  rc_is 1
check "  posts nothing"                            [ "$(posts)" = 0 ]
rm "$C/learn/choices.json"; run 7 --ship
check "  readable again, it goes out"              said "STATUS=approved:$URL"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)" "$(pre CONFIRMED c3)")"; run 7
echo '{"off": {"low": "x"}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "the trunk lane waits for the choice too"    [ "$(grep -c MODE=ship "$C/log/autofix")" = 0 ]
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7; run 7 --ship
echo '{"off": {"low": "x"}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "one already out is just reported"           said "STATUS=exists:$URL"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7; run 7 --decide request-changes; run 7 --ship
check "changes requested by hand over a lesson"    said "STATUS=changes-requested:$URL"
check "  the proposal's event stands"              event '.[-2:] | (.[0].base == "request-changes" and .[0].lesson == "low") and .[1].lesson == null'

# Turned off after the early check passed: python3 is the real one, and once lesson-on has said yes, off.
echo "learning: a lesson turned off just before the post"
real="$(command -v python3)"; mkdir -p "$SB/race"
cat > "$SB/race/python3" <<STUB
#!/usr/bin/env bash
rc=0; "$real" "\$@" || rc=\$?
[ "\${2:-}" != lesson-on ] || echo '{"off": {"low": "x"}, "reasons": {}}' > "\$PR_REVIEW_LEARN_DIR/choices.json"
exit "\$rc"
STUB
chmod +x "$SB/race/python3"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)" "$(pre CONFIRMED c3)")"; run 7
PATH="$SB/race:$PATH" run 7 --ship
check "nothing is posted"                          [ "$(posts)" = 0 ]
check "  says so"                                  said "STATUS=lesson-off"
check "  exits 1"                                  rc_is 1
check "  the trunk lane waits too"                 [ "$(grep -c MODE=ship "$C/log/autofix")" = 0 ]
check "  and nothing is marked as out"             absent "$INT/decision/posted" "$INT/decision/unknown"
echo '{"off": {}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "  on again: the refusal stands"             said "STATUS=lesson-off"
check "    for the trunk lane too"                 [ "$(grep -c MODE=ship "$C/log/autofix")" = 0 ]
run 7 --decide approve; run 7 --ship
check "  chosen by hand, it goes out"              said "STATUS=approved:$URL"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
echo '{"off": {"low": "x"}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
echo '{"off": {}, "reasons": {}}' > "$C/learn/choices.json"; run 7; run 7 --ship
check "a new prepare clears a refusal"             said "STATUS=approved:$URL"

# The same, but what the race leaves behind can't be read.
sed 's/echo .{"off.*}. >/echo "{" >/' "$SB/race/python3" > "$SB/race/broken"; mv "$SB/race/broken" "$SB/race/python3"; chmod +x "$SB/race/python3"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
PATH="$SB/race:$PATH" run 7 --ship
check "unreadable just before the post: says so"   said "STATUS=lesson-unreadable"
check "  nothing is posted or marked as out"       absent "$INT/decision/posted" "$INT/decision/unknown"
check "  no post was tried"                        [ "$(posts)" = 0 ]

echo "learning: the post of an approval a lesson made fails, or gets no answer in time"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7; STUB_POST_RC=3 run 7 --ship
check "gh fails: STATUS=unknown"                   said "STATUS=unknown"
check "  exits 1"                                  rc_is 1
run 7 --ship
check "  a re-run posts nothing"                   [ "$(posts)" = 1 ]
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
STUB_POST_DO='exec sleep 20' PEER_REVIEW_POST_TIMEOUT=1 run 7 --ship
check "no answer in time: STATUS=unknown"          said "STATUS=unknown"
check "  exits 1"                                  rc_is 1
check "  says to look at the PR"                   says "may or may not"
check "  and that it ran out of time"              says "limit 1s"
check "  nothing recorded as shipped"              event '[.[] | select(.kind == "ship")] == []'
echo '{"off": {"low": "x"}, "reasons": {}}' > "$C/learn/choices.json"; run 7 --ship
check "  a re-run posts nothing and says the same" said "STATUS=unknown"
check "    one post in all"                        [ "$(posts)" = 1 ]
run 7 --decide approve; run 7 --ship
check "  chosen again by hand, it goes out"        said "STATUS=approved:$URL"
setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
STUB_POST_DO='kill -TERM $PPID; exec sleep 20' PEER_REVIEW_POST_TIMEOUT=30 run 7 --ship
check "the post interrupted: STATUS=unknown"      said "STATUS=unknown"
check "  and it is marked"                        [ -s "$INT/decision/unknown" ]
# Ship itself killed while GitHub has the post: the next ship must not send a second one.
for by in lesson hand; do
  setup; taught low 5; export STUB_REVIEW="$(merged "$(rated low false c1)")"; run 7
  d=approve; [ "$by" = lesson ] || { d=request-changes; echo "my own words" > "$C/mine.md"; run 7 --decide "$d" --body-file "$C/mine.md"; }
  # The stub kills ship from inside the post, so there is no moment to wait for.
  ( cd "$C/repo" && STUB_POST_DO='kill -KILL "$(cat "$STUB_LOG/ship-pid")"' \
      sh -c 'echo $$ > "$STUB_LOG/ship-pid"; exec "$0" 7 --ship' "$HERE/peer-review.sh" ) >/dev/null 2>&1 || true
  check "ship killed during the post ($by): marked" [ -s "$INT/decision/unknown" ]
  run 7 --ship
  check "  a re-run posts nothing"                 [ "$(posts)" = 1 ]
  check "  and says STATUS=unknown"                said "STATUS=unknown"
  echo "edited since" >> "$INT/decision/body.md"; cp "$INT/decision/body.md" "$C/before.md"; run 7 --decide "$d"
  check "  the same decision again is taken"       said "DECISION=$d"
  check "    with the body as edited"              cmp -s "$C/before.md" "$INT/decision/body.md"
  check "    by hand, so no lesson is needed"      absent "$INT/decision/lesson.json"
  check "    and why says so"                      grep -q "set by hand" "$INT/decision/why"
  run 7 --ship
  check "    and it goes out"                      [ "$(posts)" = 2 ]
done
# The review's post failed while a side lane went out: only the review is still owed.
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)" "$(pre CONFIRMED p1)")"; run 7; STUB_POST_RC=3 run 7 --ship
check "the post fails beside a trunk lane: unknown" said "STATUS=unknown"
check "  the trunk lane is out"                    [ -s "$INT/decision/posted.trunk" ]
run 7 --decide approve
check "  another decision is refused"              says "already went out"
cp "$INT/decision/body.md" "$C/before.md"; run 7 --decide request-changes
check "  the same one again is taken"              said "DECISION=request-changes"
check "    with the same body"                     cmp -s "$C/before.md" "$INT/decision/body.md"
check "    and the lane still marked"              [ -s "$INT/decision/posted.trunk" ]
run 7 --ship
check "  the next ship sends the review"           said "STATUS=changes-requested:$URL"
check "    and only that"                          [ "$(posts) $(grep -c 'MODE=ship' "$C/log/autofix")" = "2 1" ]
run 7 --decide request-changes
check "  once it is out, the same one is refused"  says "already went out"
touch "$INT/decision/unknown"; run 7 --decide request-changes
check "    even with the mark left behind"         says "already went out"
setup; run 7; PEER_REVIEW_POST_TIMEOUT=0 run 7 --ship
check "a time limit that is no number is refused"  says "PEER_REVIEW_POST_TIMEOUT must be a positive integer"

echo "learning: capture, silent and never fatal"
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7
echo "my own words" > "$C/mine.md"; run 7 --decide approve --body-file "$C/mine.md"
check "--decide leaves the proposal alone"         [ "$(cat "$INT/decision/proposed")" = request-changes ]
run 7 --ship
check "ship records what went out, by a human"     event '.[-1] | .kind == "ship" and .human and .proposed == "request-changes" and .shipped == "approve"'
setup; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; PEER_REVIEW_SHIPPER=watch run 7 --ship
check "an unattended ship is recorded as no one's" event '.[-1].human == false'
setup; author carol; export STUB_REVIEW="$(merged "$(finding CONFIRMED c1)")"; run 7; run 7 --ship
check "a fix PR's ship is recorded"                event '.[-1] | .shipped == "fix" and .proposed == "fix"'

# Off, missing, broken, damaged: stdout, the decision and the exits must not tell them apart.
for mode in off missing broken garbage; do
  setup; export STUB_REVIEW="$(merged "$(rated low false c1)")"
  case "$mode" in
    off)     taught low 9; export PR_REVIEW_LEARN=off ;;
    broken)  : > "$C/learn" ;;
    garbage) taught low 9; echo 'not json' > "$C/learn/reviews.json"; printf 'x\n[1]\n{"kind":' >> "$C/learn/events.jsonl" ;;
  esac
  run 7; cp "$C/stdout" "$SB/out-$mode"; echo "exit $rc" >> "$SB/out-$mode"
  run 7 --ship; { cat "$C/stdout"; echo "exit $rc"; } >> "$SB/out-$mode"
  unset PR_REVIEW_LEARN
  check "learning $mode: the same stdout and exits" cmp -s "$SB/out-off" "$SB/out-$mode"
done
check "  which is a change request that went out"  grep -qxF "STATUS=changes-requested:$URL" "$SB/out-off"

echo "the report wording this script keys on still exists"
PRR="$HERE/../pr-review"
check "zero findings, anthropic finder ran"        grep -qF 'echo "**No findings.** ' "$PRR/pr-review.sh"
check "zero findings, the head it read"            grep -qF 'reviewed at head \`$SHA\`' "$PRR/pr-review.sh"
check "zero findings, slices lost"                 grep -qF 'Slices that produced nothing' "$PRR/pr-review.sh"
check "with findings, slices lost"                 grep -qF '**Incomplete.**' "$PRR/report.jq"
check "verdicts the refuter emits"                 grep -qF 'REFUTED needs quoted counter-evidence, else UNVERIFIABLE' "$PRR/refute"
check "a missing verdict is ERROR"                 grep -qF 'verdict:"ERROR"' "$PRR/pr-review.sh"

[ "$fail" = 0 ] && echo "all passed" || { echo "FAILURES"; exit 1; }
