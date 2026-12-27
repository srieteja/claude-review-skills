#!/usr/bin/env bash
# Exercises stage 1 slicing, id namespacing, gap reporting, caching, and the merge —
# with both models stubbed, so it costs nothing and can run on every edit.
#
# What it cannot test: whether the models are any good. That is selftest.sh (discrimination)
# and the T6 end-to-end run. This tests the plumbing those two depend on.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export REVIEW_SKILLS_CONFIG=/nonexistent/review-skills-config
unset ANTHROPIC_API_KEY GEMINI_API_KEY ANTHROPIC_USE_API_KEY PR_REVIEW_STYLE
# OLLAMA_API_KEY is exported beside the stubs that answer for it, further down.
# Templated on purpose: BSD mktemp -d with no template ignores TMPDIR and lands in the
# per-user /var/folders dir, which is unwritable under a Seatbelt sandbox.
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/pr-review-test.XXXXXX")"
. "$HERE/test-fixture.sh"
. "$HERE/test-lib.sh"
fixture_repo "$SANDBOX/fixture"
cd "$FIXTURE_ROOT"
PIN_PR=7; AUTHOR=alice
export TMPDIR="$SANDBOX"                           # keeps the slice cache out of the real one
# The review store is redirected into the sandbox, so the test never touches a real store.
export PR_REVIEW_DIR="$SANDBOX/reviews"
export PR_REVIEW_INTENSE_DIR="$SANDBOX/reviews-intense"
export PR_REVIEW_CHUNK_BYTES=1200
export STUB_LOG="$SANDBOX/log"
export REVIEW_SKILLS_LOCK_DIR="$SANDBOX/locks"
# Every preset takes its first models.tsv rows -- whichever transport the row names; the stubs
# answer for all three (models-test.sh covers auto resolution).
export REVIEW_SKILLS_MODELS=manual REVIEW_SKILLS_CACHE="$SANDBOX/models-cache"
# The refuter reads its doctrine before any model call. Keep it in the sandbox: the test
# must never depend on (or read) the real ~/.reviews/SOUL.md.
cat > "$SANDBOX/SOUL.md" <<'SOUL'
# Offline fixture doctrine

## Purpose — immutable core

Keep the review cheap and the finding checkable.

## Evidence standard — immutable core

A finding needs an anchor and an evidence class.
- **S-E1** Quote the source you opened. — evidence: 1 · 2026-11-22

## Severity

Must / Should / Nit.
- **S-V1** Severity comes from harm. — evidence: 1 · 2026-11-22

## Checks — review in this order

Docs drift, test bite, API surface, topology, scenario, title, scope.
- **S-C1** Docs drift is a finding. — evidence: 1 · 2026-11-22

## Delivery

Prefer a suggestion when the fix replaces the anchored lines.
- **S-D1** Prefer a suggestion. — owner ruling 2026-11-22

## Review shape

One finding per row.
- **S-R1** Discrete rows.

## Response protocol

Reply point by point after the push.
- **S-P1** Reply after the push.

## Closure

Record the outcome.
- **S-X1** Record the outcome.

## Learning

Ten observations before a change.
- **S-L1** Ten observations before a change.
SOUL
export REVIEW_SOUL="$SANDBOX/SOUL.md"
REPORT="$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
BRIEF="$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-explainer.md"
INLINE="$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/inline.json"
IREPORT="$PR_REVIEW_INTENSE_DIR/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
IMERGED="$PR_REVIEW_INTENSE_DIR/$AUTHOR/widgets/$PIN_PR/merged.json"
IBRIEF="$PR_REVIEW_INTENSE_DIR/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-explainer.md"

fail=0
trap 'rm -rf "$SANDBOX"' EXIT INT TERM
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=1; }
check() { desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }
# Stub logs are "$STUB_LOG/<kind>.<suffix>". logged/never: some/no log of a kind has a line
# matching the ERE. every: at least one log of that kind exists, and all of them match.
# every_any: the same over the first kind that has logs. The refuter's kind depends on its
# transport: an agy refuter logs agy-refute, an ollama one rides claude and logs claude-refute.
every_any() { local k e="$1"; shift
  for k in "$@"; do every "$k" "$e" 2>/dev/null && return 0; done
  return 1; }
# Files, not cat | grep -q: under pipefail, grep quitting at its first match can SIGPIPE a
# cat that is still writing, and a check that found what it wanted fails anyway.
logged() { grep -qE -- "$2" "$STUB_LOG/$1".* 2>/dev/null; }
never()  { ! logged "$@"; }
# absent <file> <ere>: the pattern is nowhere in the file. Note grep -qv is NOT this -- it
# succeeds on the first line that does not match, so it passes even when the pattern is there.
absent() { ! grep -qE -- "$2" "$1" 2>/dev/null; }
nolog()  { ! ls "$STUB_LOG/$1".* >/dev/null 2>&1; }
every()  { ls "$STUB_LOG/$1".* >/dev/null 2>&1 || return 1
           for f in "$STUB_LOG/$1".*; do grep -qE -- "$2" "$f" || return 1; done; }

mkdir -p "$SANDBOX/stub" "$STUB_LOG"
cat > "$SANDBOX/stub/log.sh" <<'STUB'
# One log per call: cwd, the env that routes it, then every argv entry except the prompt.
stub_log() {
  f="$(mktemp "$STUB_LOG/$1.XXXXXX")"; shift
  { echo "cwd=$(pwd -P)"
    echo "CLAUDE_CODE_SIMPLE=${CLAUDE_CODE_SIMPLE:-}"
    echo "ANTHROPIC_BASE_URL=${ANTHROPIC_BASE_URL:-}"
    echo "auth=${ANTHROPIC_AUTH_TOKEN:-}"
    env | grep -oE '^(ANTHROPIC_API_KEY|OLLAMA_API_KEY|GEMINI_API_KEY)=' | sed 's/^/key:/; s/=$//' || true
    for a in "$@"; do [ ${#a} -gt 200 ] || echo "arg=$a"; done
  } > "$f"
}
claim_id() { printf '%s\n' "$1" | sed -n 's/.*"id"[: ]*"\([^"]*\)".*/\1/p' | head -1; }
STUB
cat > "$SANDBOX/stub/claude" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/log.sh"
if [ "$1 $2" = "auth status" ]; then
  [ -z "${STUB_CLAUDE_OUT:-}" ] || { echo '{"loggedIn":false}'; exit 1; }
  echo '{"loggedIn":true}'; exit 0
fi
prompt=""; schema=""; prev=""
for a in "$@"; do
  if [ "$prev" = --json-schema ]; then schema="$a"
  else case "$a" in -*) ;; *) [ ${#a} -gt 200 ] && prompt="$a" ;; esac; fi
  prev="$a"
done
if [ -n "$schema" ]; then
  stub_log claude-refute "$@"
  id="$(claim_id "$prompt")"
  printf '%s\n' "$prompt" > "$STUB_LOG/prompt.$id"
  printf '%s\n' "$schema" > "$STUB_LOG/schema.$id"
  case "$id" in
    # Prefixed ids (several finders) keep claude's own three-way; plain ids (one finder) are
    # judged like the agy stub judges them: an ollama refuter — as in production, wrapped
    # claude — then gives the same verdict mix as one routed through agy, for the merges the
    # report and the fix gate read.
    *.*)
      case "$id" in agy.c01*) v=REFUTED ;; anthropic.*) v=CONFIRMED ;; *) v=UNVERIFIABLE ;; esac ;;
    c01*|c03*) v=REFUTED ;;
    *) v=CONFIRMED ;;
  esac
  printf '[{"type":"system","subtype":"init"},{"type":"result","subtype":"success","structured_output":{"id":"%s","verdict":"%s","evidence":"stub.dart:1","reason":"stub"}},{"type":"system","subtype":"after"}]\n' "$id" "$v"
  exit 0
fi
# The brief is the one claude call with no schema and no findings target. Match it before
# the finder branch, which would otherwise write its stub findings to an empty path.
case "$prompt" in
  *"fails to parse in mermaid"*)
    # diagram.sh's one repair call: answers with the block quoted.
    stub_log claude-repair "$@"
    printf '[{"type":"result","is_error":false,"result":"```mermaid\\nflowchart LR\\n  subgraph S[\\"S §1\\"]\\n  end\\n```\\n"}]\n'
    exit 0 ;;
  *"plain-language brief"*)
    stub_log claude-brief "$@"
    printf '%s\n' "$prompt" > "$STUB_LOG/bprompt.claude"
    body="### What this PR does"
    i=0
    while [ $i -lt 12 ]; do
      body="$body\\n- stub brief bullet $i, padding the result past the length guard"
      i=$((i + 1))
    done
    # The diagram: valid by default, an unquoted § subgraph title (mermaid can't lex it)
    # when STUB_DIAGRAM=bad.
    if [ "${STUB_DIAGRAM:-ok}" = bad ]; then diag='flowchart LR\n  subgraph S §1\n  end'
    else diag='flowchart LR\n  A --> B'; fi
    body="$body\\n\\n\`\`\`mermaid\\n$diag\\n\`\`\`"
    # --output-format json comes in both shapes: a transcript array by default, the bare
    # result object when STUB_BARE is set. The array has an event after its result, so a
    # read that takes the last element instead of the result event comes up empty.
    result="{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"$body\"}"
    if [ -n "${STUB_BARE:-}" ]; then printf '%s\n' "$result"
    else printf '[{"type":"system","subtype":"init"},%s,{"type":"system","subtype":"after"}]\n' "$result"; fi
    exit 0 ;;
esac
stub_log claude-find "$@"
out="$(printf '%s\n' "$prompt" | sed -n 's|^Write your findings to \([^ ]*\) as JSON.*|\1|p' | head -1)"
diff="$(printf '%s\n' "$prompt" | sed -n 's|.*The diff under review is at \([^ ]*\) and.*|\1|p' | head -1)"
key="$(basename "${out%.json}")"
# STUB_ORDER: one "key diff-bytes" line per slice, in the order slices start.
[ -z "${STUB_ORDER:-}" ] || echo "$key $(wc -c < "$diff" | tr -d ' ')" >> "$STUB_ORDER"
printf '%s\n' "$prompt" > "$STUB_LOG/fprompt-claude.$key"
if [ -n "${STUB_QUOTA:-}" ]; then
  case "$key" in *c01)
    qtext="${STUB_QUOTA_TEXT:-}"; [ -n "$qtext" ] || qtext="You've hit your session limit · resets ${STUB_QUOTA_WHEN:-12:30am (Asia/Calcutta)}"
    ev="$(printf '{"type":"result","subtype":"success","is_error":true,"api_error_status":%s,"num_turns":1,"result":"%s"}' "${STUB_QUOTA_STATUS:-429}" "$qtext")"
    # STUB_QUOTA_RESETSAT: a transcript whose rejected window carries that resetsAt, as a login's CLI reports it.
    if [ -n "${STUB_QUOTA_RESETSAT:-}" ]; then
      printf '[{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s}},%s]\n' "$STUB_QUOTA_RESETSAT" "$ev"
    else printf '%s\n' "$ev"; fi
    exit 1 ;; esac
  sleep 4711; exit 1
fi
[ -z "${STUB_CLAUDE_FAIL:-}" ] || { echo '{"type":"result","subtype":"error_max_turns","num_turns":9}'; exit 1; }
if [ -n "${STUB_EMPTY:-}" ]; then
  chk="$(sed -n 's|^diff --git a/.* b/||p' "$diff" | jq -R '. + ": traced callers"' | jq -sc .)"
  [ -z "${STUB_NOCHECK:-}" ] || chk='[]'
  rd='["x"]'; [ -z "${STUB_NOREAD:-}" ] || rd='[]'
  printf '{"findings":[],"read":%s,"checked":%s}\n' "$rd" "$chk" > "$out"; echo '{"type":"result","result":"0"}'; exit 0
fi
case "$key" in *c02)
  echo 'stub: simulated limit at /Users/someone/private/path' >&2
  echo '{"type":"result","subtype":"error_during_execution","num_turns":3,"total_cost_usd":0.42}'; exit 1 ;; esac
# A test slice records what context it was handed: how many feature findings the file it was
# pointed at holds, and whether the brief it was pointed at exists.
case "$key" in *t[0-9][0-9])
  ff="$(printf '%s\n' "$prompt" | sed -n 's|.*feature review.s findings are at \([^ ]*\) .*|\1|p' | head -1)"
  br="$(printf '%s\n' "$prompt" | sed -n 's|.*The brief is at \([^ ]*\) .*|\1|p' | head -1)"
  { echo "n=$(jq '.findings|length' "$ff" 2>/dev/null || echo missing)"
    if [ -s "$br" ]; then echo brief=yes; else echo brief=none; fi
  } > "$(mktemp "$STUB_LOG/tctx.XXXXXX")" ;;
esac
# STUB_HOLD: stay live for that long, recording how many slices are live at once.
if [ -n "${STUB_HOLD:-}" ]; then
  mkdir -p "$STUB_LOG/live"; : > "$STUB_LOG/live/$$"
  ls "$STUB_LOG/live" | wc -l | tr -d ' ' >> "$STUB_LOG/maxlive.n"
  sleep "$STUB_HOLD"; rm -f "$STUB_LOG/live/$$"
fi
case "$key" in
  *_cross) sleep "${STUB_SLOW_CROSS:-0}" ;;
  *c[0-9][0-9]) sleep "${STUB_SLOW_FEATURES:-0}" ;;
esac
sleep "${STUB_SLOW_CLAUDE:-0}"
first="$(sed -n 's|^+++ b/||p' "$diff" | head -1)"
printf '{"findings":[{"id":"%s","file":"%s","line":42,"severity":"medium","claim":"stub %s","mechanism":"stub","repro":"stub"}]}\n' \
  "${STUB_ID:-F1}" "$first" "$key" > "$out"
echo '{"type":"result","result":"1"}'
STUB
cat > "$SANDBOX/stub/agy" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/log.sh"
p=""; schema=""; prev=""
for a in "$@"; do
  case "$a" in -p=*) p="${a#-p=}" ;; esac
  [ "$prev" = --json-schema ] && schema="$a"
  prev="$a"
done
# What lib/models.sh probes: the models agy serves, or nothing when STUB_AGY_DOWN is set.
if [ "${1:-}" = models ]; then
  [ -z "${STUB_AGY_DOWN:-}" ] || { echo "not signed in" >&2; exit 1; }
  printf 'gemini-4-hydrogen-high\tGemini 4 Hydrogen (high)\n'; exit 0
fi
case "$schema" in
  *findings.schema.json)
    stub_log agy-find "$@"
    diff="$(printf '%s\n' "$p" | sed -n 's|.*The diff under review is at \([^ ]*\) and.*|\1|p' | head -1)"
    printf '%s\n' "$p" > "$STUB_LOG/fprompt-agy.$(basename "$diff" .diff)"
    first="$(sed -n 's|^+++ b/||p' "$diff" | head -1)"
    # Real agy reports a spent model on stderr only; the stdout envelope has no is_error.
    if [ -n "${STUB_AGY_QUOTA:-}" ]; then
      echo 'AGY_ERROR: {"short_error":"RESOURCE_EXHAUSTED (code 429): Individual quota reached.","status":"RESOURCE_EXHAUSTED","error_code":429}' >&2
      echo '{"status":"ERROR","response":"read a file"}'; exit 1
    fi
    # A delivered run whose stderr merely mentions a spent quota: exit 0, findings in the envelope.
    [ -z "${STUB_AGY_NOISE:-}" ] || echo 'AGY_ERROR: {"short_error":"RESOURCE_EXHAUSTED (code 429): quota mentioned by the model","error_code":429}' >&2
    if [ -n "${STUB_EMPTY:-}" ]; then
      chk="$(sed -n 's|^diff --git a/.* b/||p' "$diff" | jq -R '. + ": traced callers"' | jq -sc .)"
      printf '{"structured_output":{"findings":[],"read":["%s"],"checked":%s}}\n' "$first" "$chk"; exit 0
    fi
    printf '{"structured_output":{"findings":[{"id":"F1","file":"%s","line":44,"severity":"low","claim":"stub agy","mechanism":"stub","repro":"stub"}],"read":["%s"]}}\n' \
      "$first" "$first"
    ;;
  *)
    stub_log agy-refute "$@"
    id="$(claim_id "$p")"
    printf '%s\n' "$p" > "$STUB_LOG/prompt.$id"
    case "$id" in c01*|c03*) v=REFUTED ;; *) v=CONFIRMED ;; esac
    printf '{"structured_output":{"id":"%s","verdict":"%s","evidence":"stub.dart:1","reason":"stub"}}\n' "$id" "$v"
    ;;
esac
STUB
# The ollama transport, stubbed at the same seams as the two models above, so a suite run uses
# whatever transport models.tsv's first reachable row names. models.sh probes ollama.com with
# curl: the models it serves, then a key check; STUB_OLLAMA_IDS is what it serves, the same var
# models-test.sh drives. Anything else stays the real curl.
export OLLAMA_API_KEY=stub-key STUB_OLLAMA_IDS="deepseek-v4.1-flash glm-5.3 glm-5.3-flash"
REAL_CURL="$(command -v curl)"
sed "s|__REAL_CURL__|$REAL_CURL|" <<'STUB' > "$SANDBOX/stub/curl"
#!/usr/bin/env bash
case "$*" in
  */v1/models*) printf '{"data":[%s]}' "$(printf '%s' "${STUB_OLLAMA_IDS-deepseek-v4.1-flash glm-5.3 glm-5.3-flash}" \
                    | tr ' ' '\n' | sed 's/.*/{"id":"&"}/' | paste -sd, -)" ;;
  */v1/messages*) cat > /dev/null; printf 200 ;;
  *) exec __REAL_CURL__ "$@" ;;
esac
STUB
chmod +x "$SANDBOX/stub/curl"
# The ollama finder is the direct client (lib/ollama_messages.py): it has no model binary to
# stub, so the intercept is python3 answering with the client's own result envelope, steered by
# the same STUB_ variables as the claude stub's slice branch. Its calls log apart (ollama-find):
# the claude-find checks are about the anthropic transport's argv, which the ollama client has
# none of (no effort, no budget, no user settings to hide).
REAL_PY="$(command -v python3)"
sed "s|__REAL_PY__|$REAL_PY|" <<'STUB' > "$SANDBOX/stub/python3"
#!/usr/bin/env bash
case "$*" in
  *ollama_messages.py*) ;;
  *) exec __REAL_PY__ "$@" ;;
esac
. "$(dirname "$0")/log.sh"
model=""; prompt_file=""; prev=""
for a in "$@"; do
  case "$prev" in --model) model="$a" ;; --prompt-file) prompt_file="$a" ;; esac
  prev="$a"
done
key="$(basename "${prompt_file%.prompt}")"
cp "$prompt_file" "$STUB_LOG/fprompt-ollama.$key"
# Log presence only, never a credential value.
is_set() { if [ -n "${!1+x}" ]; then echo set; else echo "<unset>"; fi; }
{ echo "GH_TOKEN=$(is_set GH_TOKEN)"; echo "GITHUB_TOKEN=$(is_set GITHUB_TOKEN)"; echo "GH_CONFIG_DIR=${GH_CONFIG_DIR-<unset>}"; } > "$STUB_LOG/pyenv.$key"
diff="$(dirname "$prompt_file")/$key.diff"
prompt="$(cat "$prompt_file" 2>/dev/null)"
stub_log ollama-find "model=$model" "prompt-file=$prompt_file"
# ok_envelope <findings-json>: the client's success envelope, its result the findings string.
ok_envelope() { jq -cn --arg r "$1" \
  '{type:"result",total_cost_usd:0,subtype:"success",is_error:false,num_turns:1,result:$r}'; }
err_envelope() { # <status> <result-text>: the client's failure envelope for a refused call
  jq -cn --arg rt "$2" --argjson st "$1" \
    '{type:"result",total_cost_usd:0,subtype:"error",is_error:true,api_error_status:$st,num_turns:0,result:$rt}'
}
first="$(sed -n 's|^+++ b/||p' "$diff" | head -1)"
# STUB_ORDER: one "key diff-bytes" line per slice, in the order slices start.
[ -z "${STUB_ORDER:-}" ] || echo "$key $(wc -c < "$diff" | tr -d ' ')" >> "$STUB_ORDER"
if [ -n "${STUB_QUOTA:-}" ]; then
  case "$key" in *c01)
    qtext="${STUB_QUOTA_TEXT:-}"; [ -n "$qtext" ] || qtext="You've hit your session limit · resets ${STUB_QUOTA_WHEN:-12:30am (Asia/Calcutta)}"
    st="${STUB_QUOTA_STATUS:-429}"
    # The client reads a refused call back as a plain HTTP error: no rate_limit_event of its
    # own, so STUB_QUOTA_RESETSAT stays claude-shaped and is not reproduced. The reset named
    # in the wording (or, for one the shell cannot read, the flat fallback) answers as-is.
    echo "ollama_messages error $st: $qtext" >&2
    err_envelope "$st" "HTTP $st: $qtext"
    exit 1 ;; esac
  sleep 4711; exit 1
fi
if [ -n "${STUB_EMPTY:-}" ]; then
  chk="$(sed -n 's|^diff --git a/.* b/||p' "$diff" | jq -R '. + ": traced callers"' | jq -sc .)"
  [ -z "${STUB_NOCHECK:-}" ] || chk='[]'
  rd='["x"]'; [ -z "${STUB_NOREAD:-}" ] || rd='[]'
  ok_envelope "$(printf '{"findings":[],"read":%s,"checked":%s}' "$rd" "$chk")"
  exit 0
fi
case "$key" in *c02)
  echo 'stub: simulated limit at /Users/someone/private/path' >&2
  printf '{"type":"result","total_cost_usd":0.42,"subtype":"error","is_error":true,"num_turns":3,"result":"HTTP 500: stub"}\n'
  exit 1 ;; esac
# A test slice records what context it was handed: how many feature findings the file it was
# pointed at holds, and whether the brief it was pointed at exists.
case "$key" in *t[0-9][0-9])
  ff="$(printf '%s\n' "$prompt" | sed -n 's|.*feature review.s findings are at \([^ ]*\) .*|\1|p' | head -1)"
  br="$(printf '%s\n' "$prompt" | sed -n 's|.*The brief is at \([^ ]*\) .*|\1|p' | head -1)"
  { echo "n=$(jq '.findings|length' "$ff" 2>/dev/null || echo missing)"
    if [ -s "$br" ]; then echo brief=yes; else echo brief=none; fi
  } > "$(mktemp "$STUB_LOG/tctx.XXXXXX")" ;;
esac
# STUB_HOLD: stay live for that long, recording how many slices are live at once.
if [ -n "${STUB_HOLD:-}" ]; then
  mkdir -p "$STUB_LOG/live"; : > "$STUB_LOG/live/$$"
  ls "$STUB_LOG/live" | wc -l | tr -d ' ' >> "$STUB_LOG/maxlive.n"
  sleep "$STUB_HOLD"; rm -f "$STUB_LOG/live/$$"
fi
case "$key" in
  *_cross) sleep "${STUB_SLOW_CROSS:-0}" ;;
  *c[0-9][0-9]) sleep "${STUB_SLOW_FEATURES:-0}" ;;
esac
sleep "${STUB_SLOW_CLAUDE:-0}"
ok_envelope "$(printf '{"findings":[{"id":"%s","file":"%s","line":42,"severity":"medium","claim":"stub %s","mechanism":"stub","repro":"stub"}],"read":["x"],"checked":[]}' \
  "${STUB_ID:-F1}" "$first" "$key")"
exit 0
STUB
chmod +x "$SANDBOX/stub/python3"
# The autofix tripwire: on PATH and named by PR_REVIEW_AUTOFIX, so a run that ever reaches for
# it leaves a log. A review holds its findings and fixes nothing; the regression block counts
# these and expects zero.
cat > "$SANDBOX/stub/autofix" <<'STUB'
#!/usr/bin/env bash
: > "$(mktemp "$STUB_LOG/autofix.XXXXXX")"
STUB
chmod +x "$SANDBOX/stub/claude" "$SANDBOX/stub/agy" "$SANDBOX/stub/autofix"
export PR_REVIEW_AUTOFIX="$SANDBOX/stub/autofix"
unset PR_REVIEW_FIX_AUTHORS PEER_REVIEW_FIX_AUTHORS

# ------------------------------------------------------------------- jq filters
# Pure, so checked on fixtures before any stubbed run.
echo "jq filters"
last_event() { printf '%s' "$1" | jq -c -L "$HERE" 'include "last-event"; last_event | .r'; }
check "a bare result object is its own last event" \
  test "$(last_event '{"type":"result","r":1}')" = 1
check "a transcript is read at its result event" \
  test "$(last_event '[{"type":"system","r":0},{"type":"result","r":2}]')" = 2
check "an event after the result does not hide it" \
  test "$(last_event '[{"type":"result","r":3},{"type":"system","r":0}]')" = 3
check "a transcript with no result event falls back to its last" \
  test "$(last_event '[{"type":"system","r":4}]')" = 4

# slice_unchecked: a changed file is covered only by a "checked" entry that is its path, or its
# path then a colon and anything -- not by a longer path or a mention that merely contains it.
echo "coverage matching"
unchecked() { # <checked-json-array>: the files of a one-file diff the entry leaves uncovered
  printf 'diff --git a/lib/a.dart b/lib/a.dart\n' > "$SANDBOX/cov.diff"
  printf '{"findings":[],"read":["x"],"checked":%s}\n' "$1" > "$SANDBOX/cov.json"
  bash -c "$(sed -n '/^slice_unchecked()/,/^}/p' "$HERE/pr-review.sh"); slice_unchecked \"\$1\" \"\$2\"" _ "$SANDBOX/cov.json" "$SANDBOX/cov.diff"
}
unchecked_diff() { # <diff> <checked-json-array>: the files that diff's headers leave uncovered
  printf '%s\n' "$1" > "$SANDBOX/cov.diff"
  printf '{"findings":[],"read":["x"],"checked":%s}\n' "$2" > "$SANDBOX/cov.json"
  bash -c "$(sed -n '/^slice_unchecked()/,/^}/p' "$HERE/pr-review.sh"); slice_unchecked \"\$1\" \"\$2\"" _ "$SANDBOX/cov.json" "$SANDBOX/cov.diff"
}
check "an entry of path: text covers the file" test -z "$(unchecked '["lib/a.dart: traced callers"]')"
check "  and the bare path does too" test -z "$(unchecked '["lib/a.dart"]')"
check "lib/a.dart.bak does not cover lib/a.dart" test "$(unchecked '["lib/a.dart.bak: looked"]')" = lib/a.dart
check "  nor does a longer path ending in it" test "$(unchecked '["xlib/a.dart: looked"]')" = lib/a.dart
check "  nor a mention inside the text" test "$(unchecked '["notes: also see lib/a.dart"]')" = lib/a.dart
# A path with a quote (or non-ASCII bytes) is C-quoted in the header. It used to be lost,
# so a slice could report empty coverage and pass. Both forms are parsed; \" and \\ unescape.
QD='diff --git "a/lib/a\"b.dart" "b/lib/a\"b.dart"
diff --git a/lib/plain.dart b/lib/plain.dart'
check "a quoted header path and a plain one are both changed" \
  test "$(unchecked_diff "$QD" '[]')" = "$(printf 'lib/a"b.dart\nlib/plain.dart')"
check "  and both are covered by their checked entries" \
  test -z "$(unchecked_diff "$QD" '["lib/a\"b.dart","lib/plain.dart"]')"

# quota_hit: a limit is reported by an error event, never by a successful result's own text.
quota() { printf '%s' "$1" | jq -r -L "$HERE" 'include "last-event"; quota_hit // "none"'; }
check "quota_hit: a successful result saying it hit a usage limit is not a quota hit" \
  test "$(quota '{"type":"result","subtype":"success","is_error":false,"result":"you hit your usage limit"}')" = none
check "  nor one with is_error absent" \
  test "$(quota '{"type":"result","result":"You hit your session limit"}')" = none
check "  nor in a transcript array" \
  test "$(quota '[{"type":"result","is_error":false,"result":"usage limit reached"}]')" = none
check "  an is_error result with that wording and no reset time is not" \
  test "$(quota '{"type":"result","is_error":true,"result":"You hit your session limit"}')" = none
check "  with a reset time it is" \
  test "$(quota '{"type":"result","is_error":true,"result":"You hit your session limit · resets 9:20pm (UTC)"}')" = "You hit your session limit · resets 9:20pm (UTC)"
check "  a reset in a zone it cannot read still counts as named" \
  test "$(quota '{"type":"result","is_error":true,"result":"hit your usage limit · resets 12:30am (Asia/Calcutta)"}')" != none
check "  a rejected window in the transcript names the reset" \
  test "$(quota '[{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":99}},{"type":"result","is_error":true,"result":"hit your 5-hour limit"}]')" = "hit your 5-hour limit"
check "  an is_error 429 is, whatever it says" \
  test "$(quota '{"type":"result","is_error":true,"api_error_status":429,"result":"slow down"}')" = "slow down"
check "  an is_error result with neither a status nor the wording is not" \
  test "$(quota '{"type":"result","is_error":true,"result":"boom"}')" = none
check "  a 429 in a successful result is not" \
  test "$(quota '{"type":"result","is_error":false,"api_error_status":429,"result":"x"}')" = none
# The wording fires on a result event only: never on what the model said along the way.
# Built outside the command substitution: an apostrophe inside "$(...)" confuses bash 3.2.
said_it='[{"type":"assistant","message":{"content":[{"type":"text","text":"You'"'"'ve hit your limit · resets 9pm (UTC)"}]}},{"type":"result","is_error":false,"result":"done"}]'
check "  an assistant text saying it, then a successful result, is not" \
  test "$(quota "$said_it")" = none
check "  nor an is_error assistant event when no result event follows" \
  test "$(quota '[{"type":"assistant","is_error":true,"result":"You hit your limit · resets 9:20pm (UTC)"}]')" = none
check "  nor the reset time in that text" \
  test "$(printf '%s' '[{"type":"assistant","is_error":true,"result":"hit your limit · resets 9:20pm (UTC)"}]' | jq -r -L "$HERE" 'include "last-event"; quota_reset // "none"')" = none
check "  nor is it an auth failure" \
  test "$(printf '%s' '[{"type":"assistant","is_error":true,"api_error_status":401,"result":"x"}]' | jq -r -L "$HERE" 'include "last-event"; auth_hit // "none"')" = none
check "  an is_error 402 is not: unpaid is a billing failure" \
  test "$(quota '{"type":"result","is_error":true,"api_error_status":402,"result":"pay up"}')" = none
check "  an is_error 401 is not: that is a sign-in problem" \
  test "$(quota '{"type":"result","is_error":true,"api_error_status":401,"result":"x"}')" = none
check "  nor an is_error 403" \
  test "$(quota '{"type":"result","is_error":true,"api_error_status":403,"result":"x"}')" = none
auth() { printf '%s' "$1" | jq -r -L "$HERE" 'include "last-event"; auth_hit // "none"'; }
check "auth_hit: an is_error 402 is" \
  test "$(auth '{"type":"result","is_error":true,"api_error_status":402,"result":"pay up"}')" = "pay up"
check "  an is_error 401 is" \
  test "$(auth '{"type":"result","is_error":true,"api_error_status":401,"result":"not signed in"}')" = "not signed in"
check "  an is_error 403 is" \
  test "$(auth '{"type":"result","is_error":true,"api_error_status":403,"result":"forbidden"}')" = forbidden
check "  a 401 in a successful result is not" \
  test "$(auth '{"type":"result","is_error":false,"api_error_status":401,"result":"x"}')" = none
check "  a 429 is not" \
  test "$(auth '{"type":"result","is_error":true,"api_error_status":429,"result":"x"}')" = none

# safe_id / valid_id: finding ids name files, so they are restricted to [A-Za-z0-9._-].
sid() { jq -nr -L "$HERE" --arg i "$1" 'include "finding-id"; $i | safe_id'; }
check "safe_id: an ordinary id is unchanged"      test "$(sid F1)" = F1
check "  a path becomes one file name"            test "$(sid '../../x')" = "____x"
check "  no slash survives"                       test "$(sid 'a/b\c')" = "a_b_c"
check "  no .. survives"                          test "$(sid 'a..b')" = "a_b"
check "  no leading dot"                          test "$(sid '.hidden')" = "_hidden"
check "  at most 64 characters"                   test "$(printf '%s' "$(sid "$(for ((_n=0;_n<100;_n++)); do printf a; done)")" | wc -c | tr -d ' ')" = 64
check "  empty is not empty"                      test "$(sid '')" = "_"
validid() { jq -nr -L "$HERE" --arg i "$1" 'include "finding-id"; $i | valid_id'; }
check "valid_id: a slice-prefixed id passes"      test "$(validid anthropic.c01-F1)" = true
check "  a path does not"                         test "$(validid '../../x')" = false
check "  a slash does not"                        test "$(validid 'a/b')" = false
check "  .. does not"                             test "$(validid 'a..b')" = false
check "  a leading dot does not"                  test "$(validid '.x')" = false
check "the schema states the same pattern" \
  jq -e '.properties.findings.items.properties.id.pattern == "^[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}$"' "$HERE/findings.schema.json"

AGREE_IN='[{"id":"anthropic.c01-F1","file":"a.dart","line":10},
  {"id":"anthropic.c01-F2","file":"a.dart","line":11},
  {"id":"agy.c01-F1","file":"a.dart","line":13},
  {"id":"agy.c01-F2","file":"a.dart","line":14},
  {"id":"agy.c02-F1","file":"b.dart","line":10},
  {"id":"agy.c03-F1","file":"a.dart"}]'
agreed() { printf '%s' "$AGREE_IN" | jq -c -f "$HERE/agree.jq" | jq -c --arg id "$1" '.[] | select(.id == $id) | .also'; }
check "another finder 3 lines away is cited" test "$(agreed anthropic.c01-F1)" = '["agy.c01-F1"]'
check "every match is cited, in both directions" \
  test "$(agreed agy.c01-F1)" = '["anthropic.c01-F1","anthropic.c01-F2"]'
check "4 lines away is not agreement" test "$(agreed agy.c01-F2)" = '["anthropic.c01-F2"]'
check "a finder's own nearby finding is not agreement" \
  test "$(agreed anthropic.c01-F2)" = '["agy.c01-F1","agy.c01-F2"]'
check "the same line in another file is not agreement" test "$(agreed agy.c02-F1)" = '[]'
check "a finding with no line agrees with nothing, and does not fail the merge" \
  test "$(agreed agy.c03-F1)" = '[]'
check "agree.jq adds .also and changes nothing else" \
  test "$(printf '%s' "$AGREE_IN" | jq -c -f "$HERE/agree.jq" | jq -c 'map(del(.also))')" \
     = "$(printf '%s' "$AGREE_IN" | jq -c .)"
# The report, review body and inline comments: their own suite, fast enough to run alone.
check "render-test.sh: report, body and inline comments" "$HERE/render-test.sh"
check "diagram-test.sh: diagram.sh and diagram-backfill.sh" "$HERE/diagram-test.sh"
check "mermaid-check.test.mjs: parse and grounding" node --test "$HERE/mermaid-check.test.mjs"

echo "offline pipeline test — PR #$PIN_PR, both models stubbed"
STUB_SLOW_FEATURES=2 PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$SANDBOX/run1.log" 2>&1 \
  || { cat "$SANDBOX/run1.log"; bad "first run exited non-zero"; exit 1; }

grep -q 'slice(s) + 1 cross-cutting pass' "$SANDBOX/run1.log" \
  && ok "diff was sliced, cross-cutting pass added" || bad "no slicing happened"
grep -q 'test file(s) in [0-9]* test slice(s)' "$SANDBOX/run1.log" \
  && ok "test files held out of the feature slices" || bad "tests were not held out"
# With a brief, the test pass needs nothing from the feature pass, so it starts with it.
check "test slices start with stage 1, not after it" awk '
  /    c[0-9][0-9] / { last = NR }
  /    t[0-9][0-9] / && !first { first = NR }
  END { exit !(first && last && first < last) }' "$SANDBOX/run1.log"
PR_REVIEW_CROSS_RE='\.nomatch$' PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$SANDBOX/cross-re.log" 2>&1 || true
check "PR_REVIEW_CROSS_RE decides which files earn a cross-cutting pass" \
  grep -q 'no cross-cutting pass (nothing in the diff matches PR_REVIEW_CROSS_RE)' "$SANDBOX/cross-re.log"
check "stage messages carry a timestamp" grep -qE '==>.{0,8} [0-9]{2}:[0-9]{2}:[0-9]{2} stage 1:' "$SANDBOX/run1.log"
MERGED="$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/merged.json"
check "test files were reviewed, in t-slices" \
  jq -e 'any(.[]; (.id | startswith("t")) and (.file | test("(^|/)tests?/|_test\\.dart$")))' "$MERGED"
check "the test pass was handed the brief" every tctx '^brief=yes'
check "  and no feature findings, which are still being written" every tctx '^n=missing$'
grep -q 'no findings from: c02' "$SANDBOX/run1.log" \
  && ok "failed slice reported as a coverage gap, run continued" || bad "a failed slice did not surface"
[ -f "$REPORT" ] && ok "report written despite the failed slice" || bad "no report written"
grep -q '⚠️ \*\*Incomplete' "$REPORT" \
  && ok "report carries the incomplete-coverage banner" || bad "banner missing from report"
FAILED_DIR="$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/failed-slices"
for ext in json err prompt reason; do
  check "a failed slice keeps its .$ext evidence" test -s "$FAILED_DIR/c02.$ext"
done
check "the reason file carries the finder's stderr" grep -q 'simulated limit' "$FAILED_DIR/c02.reason"
check "the report names why the slice produced nothing" \
  grep -q '`c02`: error_during_execution after 3 turns' "$REPORT"
check "the finder's stderr stays out of the report" absent "$REPORT" 'simulated limit'
check "the finder's stderr stays out of the inline payload" absent "$INLINE" 'simulated limit'
touch "$FAILED_DIR/zz.reason"
grep -qE '^\| c0[0-9]-F1 ' "$REPORT" \
  && ok "finding ids are namespaced by slice" || bad "ids not namespaced — stage 3 join is unsafe"
grep -q '<details>' "$REPORT" \
  && ok "refuted findings kept in the collapsed section" || bad "refuted findings vanished"
check "the refuter ran inside the tree, not the caller's cwd" every_any '^cwd=.*/tree$' agy-refute claude-refute
check "the default refuter prompt carries the strict burden" logged prompt 'Inability to confirm is a refutation'
check "the refuter judges the code at this head, not only what the PR introduced" \
  logged prompt 'asserted that the code at this head has a specific defect'
check "merged.json carries a route on every finding" \
  jq -e 'length > 0 and all(.[]; .route == "introduced" or .route == "pre-existing")' "$MERGED"
check "the report shows each finding's route" grep -qE '· (introduced|pre-existing)$' "$REPORT"
if ls "$STUB_LOG"/claude-find.* >/dev/null 2>&1; then
  # An anthropic-first tsv: the slice argv is what carries the transport's own knobs.
  check "the default finder ran at medium" every claude-find '^arg=medium$'
  check "the default finder is budget-capped" every claude-find '^arg=--max-budget-usd$'
  check "the finder ran without your settings and hooks" every claude-find '^arg=--setting-sources$'
else
  # An ollama-first tsv: the finder is the direct client. It has no effort and no budget (the
  # client reports no cost), reads no user settings, and its slice timeout is its only ceiling.
  check "the default (ollama) finder was the direct client" logged ollama-find 'arg=model='
fi

# ------------------------------------------------------------------ stage 0.5 brief
check "the brief was written beside the report" test -f "$BRIEF"
check "the brief ran on sonnet" every claude-brief '^arg=claude-sonnet-5-5$'
check "the brief ran at medium effort, same as the finder's default" every claude-brief '^arg=medium$'
check "the brief is guarded, not budgeted" every claude-brief '^arg=1\.00$'
check "the brief had no tools to wander with" every claude-brief '^arg=Read$'
check "the brief saw no local CLAUDE.md or skills" every claude-brief '^arg=--setting-sources$'
# The brief is for the reviewer, never the PR. $REPORT is what --post sends to GitHub and
# inline.json is what --inline sends; neither may carry a word of it.
check "the brief stayed out of the posted report" absent "$REPORT" 'stub brief bullet'
check "the brief stayed out of the inline payload" absent "$INLINE" 'stub brief bullet'
check "the report does not even name the brief" absent "$REPORT" 'explainer'
DIAG="${BRIEF%-explainer.md}-diagram"
check "the brief's diagram was checked" test "$(jq -r .status "$DIAG.json")" = ok
check "the checked diagram is beside the brief" grep -q 'A --> B' "$DIAG.mmd"
check "the diagram records the head it was drawn at" grep -q "$(jq -r .headRefOid "$(dirname "$BRIEF")/meta.json")" "$DIAG.json"
check "a diagram that parses costs no repair call" nolog claude-repair

PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" > "$SANDBOX/run2.log" 2>&1 || true
[ "$(grep -c 'cached' "$SANDBOX/run2.log")" -ge 3 ] \
  && ok "second run resumed from cache" || bad "cache did not resume — a 429 would cost full price again"
check "a rerun clears the last run's failed-slice evidence" test ! -e "$FAILED_DIR/zz.reason"
check "  and records this run's" test -s "$FAILED_DIR/c02.reason"
grep -q 'c02     FAILED' "$SANDBOX/run2.log" \
  && ok "the failed slice was retried, not cached" || bad "a failed slice got cached"
check "the brief cache is keyed on brief.prompt, so editing the prompt misses it" \
  ls "$SANDBOX/pr-review-cache/brief-"*"-$(cksum < "$HERE/brief.prompt" | awk '{print $1}')-"*
check "a cached brief's diagram is checked again" test "$(jq -r .status "$DIAG.json")" = ok

# ------------------------------------------------------------- zero findings
# "**No findings.**" is what peer-review's approve gate trusts: it may only appear when the
# anthropic finder -- the one with measured recall -- actually finished a slice.
echo "zero findings — the headline names only finders that ran"
zero_run() { d="$SANDBOX/zero-$1"; shift
  env PR_REVIEW_DIR="$d" STUB_EMPTY=1 PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
    "$@" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.log" 2>&1 || true
  ZREPORT="$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"; }
zero_run anthropic PR_REVIEW_FINDERS=anthropic:claude-opus-5-5
check "the anthropic finder ran: a plain No findings headline" grep -q '^\*\*No findings\.\*\* .* reviewed the diff' "$ZREPORT"
TWO=(PR_REVIEW_FINDERS="anthropic:claude-opus-5-5 agy:gemini-x" PR_REVIEW_REFUTER=agy:gemini-y)
zero_run both-ran "${TWO[@]}"
check "both finders ran: the headline names both" grep -q '^\*\*No findings\.\*\* claude-opus-5-5 + gemini-x via agy reviewed' "$ZREPORT"
zero_run nocheck STUB_NOCHECK=1
check "an empty result without \"checked\" fails its slice, naming a file" grep -q 'does not name' "$d.log"
check "  and when every slice does, the run dies instead of reporting a clean pass" grep -q 'every slice failed' "$d.log"
check "  a slice naming several files is rejected too (c04 and _cross)" \
  bash -c '! grep -q "c04     0 finding" "$1" && ! grep -q "_cross  0 finding" "$1"' _ "$d.log"
# The ollama client reports read: [] when no tool actually ran. Zero findings beside an empty
# read is the shell gate's other rejection: nothing read and nothing found is not a review.
zero_run no-read STUB_NOREAD=1
check "zero findings with an empty read is rejected as a no-op" \
  grep -q 'no-op: no findings and nothing read' "$d/$AUTHOR/widgets/$PIN_PR/failed-slices/c01.reason"
check "  its reason is not 'did not run'" \
  absent "$d/$AUTHOR/widgets/$PIN_PR/failed-slices/c01.reason" 'did not run'
check "  and it produces no clean No findings report" test ! -e "$ZREPORT"
# Four or more unchecked files is where the diagnostic used to kill the failure path: the
# coverage list was piped through `head -3`, slice_unchecked took SIGPIPE under pipefail, and
# the slice subshell died before moving $out -- so the leftover slice file was counted as
# reviewed and the report said "No findings" for files nobody read. One big slice (five
# feature files) makes the coverage list longer than the three lines head would read.
zero_run many-unchecked STUB_NOCHECK=1 PR_REVIEW_CHUNK_BYTES=100000
UNCHECKED_REASON="$d/$AUTHOR/widgets/$PIN_PR/failed-slices/c01.reason"
check "a slice with five unchecked files is failed, with its coverage reason" \
  grep -q 'does not name' "$UNCHECKED_REASON"
check "  the reason is the coverage message, not 'did not run'" \
  absent "$UNCHECKED_REASON" 'did not run'
check "  it is not counted as reviewed: the run dies" grep -q 'every slice failed' "$d.log"
check "  and no No findings report is produced" test ! -e "$ZREPORT"
zero_run anthropic-failed "${TWO[@]}" STUB_CLAUDE_FAIL=1
check "every anthropic slice failed: no plain No findings headline" absent "$ZREPORT" '^\*\*No findings\.\*\*'
check "  the headline names only the finder that ran" grep -qx '\*\*No findings reported\*\* by gemini-x via agy\.' "$ZREPORT"
check "  and says the anthropic finder produced nothing" grep -q 'no result from the anthropic finder' "$ZREPORT"
echo '{"findings":[]}' > "$SANDBOX/empty-findings.json"
zero_run supplied
d="$SANDBOX/zero-supplied"
env PR_REVIEW_DIR="$d" PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --findings "$SANDBOX/empty-findings.json" > "$d.log" 2>&1 || true
check "--findings: no claim that anything reviewed the diff" absent "$ZREPORT" 'reviewed the diff'
check "  no plain No findings headline" absent "$ZREPORT" '^\*\*No findings\.\*\*'
check "  the headline names the file it read" grep -q 'No findings.* in .*empty-findings.json' "$ZREPORT"

# ------------------------------------------------------------- quota fail-fast
# A session limit stops every slice on that account; waiting out the rest burns the stage-1
# timeout per slice for nothing.
echo "quota — the first session-limit result stops stage 1"
d="$SANDBOX/quota"; start=$SECONDS; rc=0
# Watchdog: without the fail-fast the run would wait out every slice; this ends them so a
# regression fails the timing check instead of hanging the suite.
# `|| true`: under set -e one no-match tick (slices not started yet) used to kill the watchdog.
( for ((_n=0;_n<30;_n++)); do sleep 2; pkill -f '[s]leep 4711' || true; done ) & watchdog=$!
env PR_REVIEW_DIR="$d" STUB_QUOTA=1 PR_REVIEW_STAGE1_JOBS=3 PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.log" 2>&1 || rc=$?
check "the run fails" test "$rc" -ne 0
check "  within seconds, not a slice timeout" test $((SECONDS - start)) -lt 30
check "  naming the limit and its reset" grep -q "hit your session limit · resets 12:30am" "$d.log"
check "  and no slice is left running" sh -c '! pgrep -f "[s]leep 4711" >/dev/null'
check "  and no report claims a review" test ! -e "$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
kill "$watchdog" 2>/dev/null || true; pkill -f '[s]leep 4711' 2>/dev/null || true

# ---------------------------------------------------------------- finding ids
echo "finding ids — a finder's id never becomes a path"
d="$SANDBOX/badid"
env PR_REVIEW_DIR="$d" STUB_ID='../../x' PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || true
BADMERGED="$(ls "$d/$AUTHOR/widgets/$PIN_PR/"*merged*.json 2>/dev/null | head -1)"
check "the run produced merged findings" test -n "$BADMERGED"
check "  no id holds a slash or .." sh -c "! grep -E '\"id\": ?\"[^\"]*(/|\\.\\.)' '$BADMERGED'"
check "  the sanitised id is kept, prefixed by its slice" grep -qE '"id": ?"[a-z.]*c0[0-9]-_+x"' "$BADMERGED"
check "  nothing was written outside the review store" test ! -e "$SANDBOX/x"

# The deferral says when the limit lifts: RESUME_AT=<reset + 60s> on stdout, beside STATUS=deferred,
# which is what peer-review passes through and the watcher pauses on. A reset with no date is
# today's, or tomorrow's once past; one that names no readable time (or zone) is the flat fallback.
echo "quota — stage 1 reports when the limit lifts"
quota_run() {  # quota_run <name> <reset text> -- stdout in $d.out, stderr in $d.log
  d="$SANDBOX/$1"; rc=0
  ( for ((_n=0;_n<30;_n++)); do sleep 2; pkill -f '[s]leep 4711' || true; done ) & watchdog=$!
  env PR_REVIEW_DIR="$d" STUB_QUOTA=1 STUB_QUOTA_WHEN="$2" AUTOFIX_DEFER_FALLBACK=1000 PR_REVIEW_STAGE1_JOBS=3 \
    PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.out" 2> "$d.log" || rc=$?
  kill "$watchdog" 2>/dev/null || true; pkill -f '[s]leep 4711' 2>/dev/null || true
}
resume_at() { sed -n 's/^RESUME_AT=//p' "$d.out"; }
t=$(( $(date +%s) + 7200 ))
quota_run quota-at "$(clock "$t") (UTC)"
check "a reset time ahead: exits 75" test "$rc" -eq 75
check "  says STATUS=deferred on stdout" grep -qx 'STATUS=deferred' "$d.out"
check "  RESUME_AT is the reset plus a minute" test "$(resume_at)" = "$(( t - t % 60 + 60 ))"
t=$(( $(date +%s) - 7200 ))
quota_run quota-past "$(clock "$t") (UTC)"
check "a reset time already past today means tomorrow" test "$(resume_at)" = "$(( t - t % 60 + 86400 + 60 ))"
quota_run quota-nozone "12:30am (Asia/Calcutta)"
check "a reset in a zone it cannot read: exits 75" test "$rc" -eq 75
check "  RESUME_AT is the flat fallback" sh -c "t=\$(sed -n 's/^RESUME_AT=//p' '$d.out'); [ \$((t - \$(date +%s))) -ge 900 ] && [ \$((t - \$(date +%s))) -le 1100 ]"

# The scheduler treats $WORK/quota as the signal and may kill the worker at once, then read
# quota.reset. The reset has to be on disk before the signal appears, not after it.
d="$SANDBOX/quota-reset"; rc=0; t=$(( $(date +%s) + 7200 ))
( for ((_n=0;_n<30;_n++)); do sleep 2; pkill -f '[s]leep 4711' || true; done ) & watchdog=$!
env PR_REVIEW_DIR="$d" STUB_QUOTA=1 STUB_QUOTA_WHEN="$(clock "$t") (UTC)" PR_REVIEW_STAGE1_JOBS=3 \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --keep > "$d.out" 2> "$d.log" || rc=$?
kill "$watchdog" 2>/dev/null || true; pkill -f '[s]leep 4711' 2>/dev/null || true
QW="$(sed -n 's/.*work dir kept: //p' "$d.log" | head -n 1)"
check "a quota signal always has its reset beside it" \
  bash -c '[ -s "$1/quota" ] && [ -s "$1/quota.reset" ]' _ "$QW"

# An account the finder is signed out of, or not authorised on, is not a limit that lifts: the
# run fails naming it, with no deferral and no resume time. So is a 402 (unpaid). A 429, or the
# limit's wording with a reset time, defers.
quota_run_as() {  # quota_run_as <name> <status> <text>
  STUB_QUOTA_STATUS="$2" STUB_QUOTA_TEXT="$3" quota_run "$1" x
}
quota_run_as auth-401 401 "Invalid authentication credentials"
check "a finder that is not signed in (401): the run fails, exit 1" test "$rc" -eq 1
check "  no STATUS=deferred"  sh -c "! grep -q '^STATUS=deferred' '$d.out'"
check "  no RESUME_AT"        sh -c "! grep -q '^RESUME_AT=' '$d.out'"
check "  says to sign in"     grep -qi "not signed in" "$d.log"
quota_run_as auth-403 403 "Forbidden"
check "a finder not authorised (403): the run fails, exit 1" test "$rc" -eq 1
check "  no STATUS=deferred"  sh -c "! grep -q '^STATUS=deferred' '$d.out'"
check "  says it is not authorised" grep -qi "not authorised" "$d.log"
quota_run_as quota-429 429 "slow down"
check "a 429: exits 75" test "$rc" -eq 75
quota_run_as billing-402 402 "payment required"
check "a 402 is a billing failure: the run fails, exit 1" test "$rc" -eq 1
check "  no STATUS=deferred" sh -c "! grep -q '^STATUS=deferred' '$d.out'"
check "  no RESUME_AT"       sh -c "! grep -q '^RESUME_AT=' '$d.out'"
# The limit's wording alone does not defer: with no reset time named it is a plain failure.
quota_run_as quota-noreset 400 "You've hit your usage limit"
check "limit wording naming no reset: the run fails, exit 1" test "$rc" -eq 1
check "  no STATUS=deferred" sh -c "! grep -q '^STATUS=deferred' '$d.out'"
quota_run_as quota-worded 400 "You've hit your usage limit · resets 9:20pm (UTC)"
check "limit wording with a reset time: exits 75" test "$rc" -eq 75
check "  with a RESUME_AT" grep -q '^RESUME_AT=' "$d.out"
# A rejected window whose resetsAt is 0 is no reset time: the flat fallback applies.
d="$SANDBOX/quota-zero"; rc=0
( for ((_n=0;_n<30;_n++)); do sleep 2; pkill -f '[s]leep 4711' || true; done ) & watchdog=$!
env PR_REVIEW_DIR="$d" STUB_QUOTA=1 STUB_QUOTA_RESETSAT=0 AUTOFIX_DEFER_FALLBACK=1000 PR_REVIEW_STAGE1_JOBS=3 \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.out" 2> "$d.log" || rc=$?
kill "$watchdog" 2>/dev/null || true; pkill -f '[s]leep 4711' 2>/dev/null || true
check "a resetsAt of 0: exits 75" test "$rc" -eq 75
check "  RESUME_AT is the flat fallback" sh -c "t=\$(sed -n 's/^RESUME_AT=//p' '$d.out'); [ \$((t - \$(date +%s))) -ge 900 ] && [ \$((t - \$(date +%s))) -le 1100 ]"
check "quota_resume_at: zero, empty and negative all fall back" bash -c '. "$1/quota-resume.sh"; now=$(date +%s)
  for v in 0 000 "" -5; do r="$(quota_resume_at "$v" 1000)"; [ $((r - now)) -ge 990 ] && [ $((r - now)) -le 1010 ] || exit 1; done; [ "$(quota_resume_at 100 1000)" = 160 ]' _ "$HERE"

check "quota_resume_at: a reset beyond 7 days ahead uses the fallback" bash -c '. "$1/quota-resume.sh"; now=$(date +%s)
  r="$(quota_resume_at $((now + 8 * 86400)) 1000)"; [ $((r - now)) -ge 990 ] && [ $((r - now)) -le 1010 ] || exit 1
  [ "$(quota_resume_at $((now + 3 * 86400)) 1000)" = $((now + 3 * 86400 + 60)) ]' _ "$HERE"
check "fmt_epoch: formats an epoch with GNU date" bash -c '. "$1/quota-resume.sh"; TZ=UTC fmt_epoch 86400 | grep -qx "1970-01-02 00:00"' _ "$HERE"
mkdir -p "$SANDBOX/bsd-date"
printf '#!/bin/sh\ncase "$1" in -d) exit 1 ;; esac\ncase "$1" in -r) shift; e=$1; shift; /bin/date -d "@$e" "$@" 2>/dev/null || exec /bin/date -r "$e" "$@"; exit ;; esac\nexec /bin/date "$@"\n' > "$SANDBOX/bsd-date/date"; chmod +x "$SANDBOX/bsd-date/date"
check "fmt_epoch: falls back to BSD date -r when -d is refused" bash -c '. "$1/quota-resume.sh"; PATH="$2:$PATH"; TZ=UTC fmt_epoch 86400 2>/dev/null | grep -qx "1970-01-02 00:00"' _ "$HERE" "$SANDBOX/bsd-date"
check "quota_defer_fallback: the default is five hours" bash -c '. "$1/quota-resume.sh"; unset AUTOFIX_DEFER_FALLBACK; [ "$(quota_defer_fallback)" = 18000 ]' _ "$HERE"
for bad in 0 000 -5 abc 1.5 99999999999; do
  check "quota_defer_fallback: '$bad' is refused, naming the variable" bash -c '. "$1/quota-resume.sh"
    AUTOFIX_DEFER_FALLBACK="$2"; out="$(quota_defer_fallback 2>&1)" && exit 1; case "$out" in *AUTOFIX_DEFER_FALLBACK*) ;; *) exit 1 ;; esac' _ "$HERE" "$bad"
done
check "autofix.sh refuses a bad AUTOFIX_DEFER_FALLBACK before any work" bash -c 'out="$(AUTOFIX_DEFER_FALLBACK=soon bash "$1/autofix.sh" 1 deadbeef /nonexistent "$2" 2>&1)"; rc=$?; [ $rc -ne 0 ] && case "$out" in *AUTOFIX_DEFER_FALLBACK*) ;; *) exit 1 ;; esac' _ "$HERE" "$SANDBOX"

echo "numeric settings are refused at start-up"
for bad in 0 -1 abc 1.5; do
  for var in PR_REVIEW_S1_TIMEOUT PR_REVIEW_REFUTE_TIMEOUT PR_REVIEW_JOBS PR_REVIEW_STAGE1_JOBS; do
    check "$var=$bad is refused, naming the variable" bash -c 'out="$(env "$1=$2" bash "$3/pr-review.sh" 7 2>&1)"; rc=$?; [ $rc -ne 0 ] && case "$out" in *"$1 must be"*) ;; *) exit 1 ;; esac' _ "$var" "$bad" "$HERE"
  done
  check "--jobs $bad is refused, naming the flag" bash -c 'out="$(bash "$2/pr-review.sh" 7 --jobs "$1" 2>&1)"; rc=$?; [ $rc -ne 0 ] && case "$out" in *"--jobs must be"*) ;; *) exit 1 ;; esac' _ "$bad" "$HERE"
done

echo "refuter — a claude model on the login"
d="$SANDBOX/claude-refuter"
# The finder is pinned anthropic: the same-family warning is about the refuter sitting in the
# measured finder's own family, and only the anthropic transport's family is measured.
env PR_REVIEW_DIR="$d" PR_REVIEW_FINDERS=anthropic:claude-opus-5-5 PR_REVIEW_REFUTER=anthropic:claude-refuter-x \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-brief > "$d.log" 2>&1 || { cat "$d.log"; bad "claude-refuter run exited non-zero"; }
check "PR_REVIEW_REFUTER takes an anthropic model" logged claude-refute '^arg=claude-refuter-x$'
check "  the report names it" grep -q 'claude-refuter-x' "$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
check "  and flags it as the finder's own family" \
  grep -q '^> ⚠️ \*\*Same-family refuter' "$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
check "  on stderr too" grep -q 'same model family' "$d.log"
check "a cross-family refuter is not flagged" absent "$REPORT" 'Same-family refuter'

echo "refuter chain — an explicit PR_REVIEW_REFUTER_CHAIN wins over the computed one"
d="$SANDBOX/chain-explicit"
env PR_REVIEW_DIR="$d" PR_REVIEW_REFUTER_CHAIN=agy:gemini-chain-x PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-brief --no-cache > "$d.log" 2>&1 || { cat "$d.log"; bad "explicit-chain run exited non-zero"; }
check "the refuter is the one the chain names" logged agy-refute 'gemini-chain-x'

# The default chain is built in pr-review.sh, so it is observed where refute receives it: a copy
# of the skill directory (symlinks, lib included) whose refute logs its argv and runs the real one.
# Probes are stubbed so agy, ollama and claude all answer.
echo "refuter chain — the default is the reachable rows of the preset, in table order"
# The chain's expected order comes from the rows, and the repo's tsv varies with the suite's
# runs (both orders are exercised). This section pins its own tsv -- it tests chain
# construction, not resolution; lib/models-test.sh resolves the repo tsv's own rows.
cat > "$SANDBOX/chain.tsv" <<'TSV'
regular	finder	anthropic:claude-opus-5-5@medium
regular	finder	agy:gemini-4-hydrogen-high
regular	finder	ollama:glm-5.3-flash
regular	refuter	agy:gemini-4-hydrogen-high
regular	refuter	ollama:glm-5.3-flash
regular	refuter	anthropic:claude-opus-5-5
TSV
MIR="$SANDBOX/mirror"; mkdir -p "$MIR/skills/pr-review" "$SANDBOX/stub-net"
ln -s "$HERE/../../lib" "$MIR/lib"
for f in "$HERE"/../*; do [ "$f" = "$HERE" ] || ln -s "$f" "$MIR/skills/$(basename "$f")"; done
for f in "$HERE"/*; do [ "$(basename "$f")" = refute ] || ln -s "$f" "$MIR/skills/pr-review/$(basename "$f")"; done
cat > "$MIR/skills/pr-review/refute" <<SHIM
#!/usr/bin/env bash
printf '%s\\n' "\$@" > "$SANDBOX/refute.args"
exec "$HERE/refute" "\$@"
SHIM
chmod +x "$MIR/skills/pr-review/refute"
cat > "$SANDBOX/stub-net/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  */v1/models*) printf '{"data":[{"id":"glm-5.3-flash"},{"id":"deepseek-v4.1-flash"}]}' ;;
  */v1/messages*) cat > /dev/null; printf 200 ;;
  *) exit 64 ;;
esac
STUB
chmod +x "$SANDBOX/stub-net/curl"
chain_run() {  # chain_run <name> [VAR=val...]: the --chain refute was given, "-" when none
  d="$SANDBOX/chain-$1"; shift; rm -f "$SANDBOX/refute.args"
  env PR_REVIEW_DIR="$d" REVIEW_SKILLS_MODELS=auto REVIEW_SKILLS_CACHE="$d-cache" OLLAMA_API_KEY=k-oll \
    REVIEW_SKILLS_MODELS_TSV="$SANDBOX/chain.tsv" \
    PATH="$SANDBOX/stub-net:$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$@" \
    "$MIR/skills/pr-review/pr-review.sh" "$PIN_PR" --no-brief --no-cache > "$d.log" 2>&1 || true
  [ -s "$SANDBOX/refute.args" ] || { echo "refute was not run"; return 1; }
  awk 'p { print; found = 1; exit } $0 == "--chain" { p = 1 } END { if (!found) print "-" }' "$SANDBOX/refute.args"
}
check "no pins, every row reachable: agy, then ollama, then claude" \
  test "$(chain_run default)" = "agy:gemini-4-hydrogen-high ollama:glm-5.3-flash anthropic:claude-opus-5-5"
check "an unreachable row (agy signed out) is skipped" \
  test "$(chain_run noagy STUB_AGY_DOWN=1)" = "ollama:glm-5.3-flash anthropic:claude-opus-5-5"
check "PR_REVIEW_REFUTER pins a single refuter: no chain" test "$(chain_run pin PR_REVIEW_REFUTER=agy:gemini-pin)" = "-"
check "PR_REVIEW_REFUTER_FALLBACK set (even empty): no chain" test "$(chain_run fallback PR_REVIEW_REFUTER_FALLBACK=)" = "-"
check "PR_REVIEW_REFUTER_CHAIN set: pr-review adds none, refute reads the explicit one" \
  test "$(chain_run explicit PR_REVIEW_REFUTER_CHAIN=agy:gemini-chain-y)" = "-"

# The progress line's "cross-cutting pass" text is not the --cross flag. Reusing CROSS as the
# log string made it non-empty on every run, so refute was always handed --cross.
chain_run no-cross >/dev/null
check "without PR_REVIEW_CROSS, refute is not passed --cross" \
  bash -c '! grep -qx -- --cross "$1"' _ "$SANDBOX/refute.args"
chain_run cross PR_REVIEW_CROSS=1 >/dev/null
check "with PR_REVIEW_CROSS, refute is passed --cross" grep -qx -- '--cross' "$SANDBOX/refute.args"

echo "claude signed out — the brief is skipped, the review runs"
d="$SANDBOX/claude-out"
env PR_REVIEW_DIR="$d" REVIEW_SKILLS_MODELS=auto STUB_CLAUDE_OUT=1 PR_REVIEW_FINDERS=agy:gemini-x \
  PR_REVIEW_REFUTER=agy:gemini-y PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.log" 2>&1 || { cat "$d.log"; bad "claude-out run exited non-zero"; }
check "the review is written" test -f "$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-review.md"
check "  with no brief" test ! -e "$d/$AUTHOR/widgets/$PIN_PR/pr${PIN_PR}-explainer.md"
check "  saying why" grep -q 'brief skipped (claude is not signed in)' "$d.log"

# --------------------------------------------------------- per-transport pools
# Each transport has its own quota, so each gets its own slots: a busy anthropic pool must
# not hold agy slices back.
echo "pools — one per transport"
d="$SANDBOX/pools"
env PR_REVIEW_DIR="$d" PR_REVIEW_STAGE1_JOBS=1 STUB_SLOW_CLAUDE=4 "${TWO[@]}" \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || true
check "every agy feature slice finished while the anthropic pool was busy" awk '
  /    anthropic\.(c[0-9]+|_cross) / { a++ }
  /    agy\.(c[0-9]+|_cross) / { if (a > 1) late = 1; g++ }
  END { exit !(g > 1 && !late) }' "$d.log"


# ------------------------------------------------- pipeline speed
echo "gates — a finder's test slices wait for its own feature slices only"
d="$SANDBOX/gate"
env PR_REVIEW_DIR="$d" STUB_SLOW_FEATURES=4 "${TWO[@]}" \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || true
check "agy's test slices ran before the slow anthropic feature slices finished" awk '
  /    anthropic\.c[0-9]+ +[0-9]+ finding/ { if (!g) late = 1 }
  /    agy\.t[0-9]+ / { g = 1 }
  END { exit !(g && !late) }' "$d.log"
check "  anthropic's test slices still waited for its own" awk '
  /    anthropic\.t[0-9]+ / { t = 1 }
  /    anthropic\.c[0-9]+ +[0-9]+ finding/ { if (t) late = 1 }
  END { exit !(t && !late) }' "$d.log"

echo "queue — largest slice first, five per transport by default"
d="$SANDBOX/order"; rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"; : > "$SANDBOX/order.txt"
env PR_REVIEW_DIR="$d" PR_REVIEW_STAGE1_JOBS=1 STUB_ORDER="$SANDBOX/order.txt" \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || true
# Test slices wait on their gate, so the order holds within each group, not across them.
check "with one slot, slices start in non-increasing size" \
  awk '{ g = ($1 ~ /^t[0-9]/) ? "t" : "f"; if (g in prev && $2 > prev[g]) bad = 1; prev[g] = $2 }
       END { exit !(NR > 3 && !bad) }' "$SANDBOX/order.txt"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
d="$SANDBOX/jobs"
env PR_REVIEW_DIR="$d" PR_REVIEW_CHUNK_BYTES=500 STUB_HOLD=3 \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$d.log" 2>&1 || true
check "the fixture has more than five slices to hold" \
  test "$(grep -cE '^    [a-z_0-9]+ +[0-9]+ finding' "$d.log")" -ge 6
check "unset PR_REVIEW_STAGE1_JOBS runs five at once" \
  test "$(sort -n "$STUB_LOG/maxlive.n" | tail -1)" = 5
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"

echo "agy finder quota — stderr alone defers stage 1"
d="$SANDBOX/agy-quota"; rc=0
env PR_REVIEW_DIR="$d" PR_REVIEW_FINDERS=agy:gemini-x PR_REVIEW_REFUTER=agy:gemini-y STUB_AGY_QUOTA=1 \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || rc=$?
check "an AGY_ERROR 429 with no is_error exits 75" test "$rc" -eq 75
check "  naming the limit" grep -q 'RESOURCE_EXHAUSTED' "$d.log"
check "  with RESUME_AT, the flat fallback (agy names no reset)" grep -q '^RESUME_AT=[0-9]' "$d.log"
d="$SANDBOX/agy-noise"; rc=0
env PR_REVIEW_DIR="$d" PR_REVIEW_FINDERS=agy:gemini-x PR_REVIEW_REFUTER=agy:gemini-y STUB_AGY_NOISE=1 \
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || rc=$?
check "an AGY_ERROR line on a call that exited 0 does not defer" test "$rc" -ne 75
check "  and its findings are kept" grep -qE '^    [a-z_0-9]+ +[0-9]+ finding' "$d.log"

# The real lib/ollama_messages.py against a local fake of ollama.com's /v1/messages, on a PATH
# with no claude binary. Nothing here is mocked above the HTTP socket: the client builds the
# request, reads the reply, and pr-review.sh takes the result envelope from it. The one
# test-only seam is a python3 shim that appends --endpoint (argparse keeps the last), because
# the client reads no environment and has no default: --endpoint is required, and the shell
# caller passes "$OLLAMA_ORIGIN/v1/messages".
echo "ollama finder — real client against a local fake endpoint, no claude on PATH"
cat > "$SANDBOX/fake-ollama.py" <<'PY'
import http.server, json, re, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length", 0)); body = json.loads(self.rfile.read(n))
        last = body["messages"][-1]["content"]
        results = [b for b in last if isinstance(b, dict) and b.get("type") == "tool_result"] if isinstance(last, list) else []
        entry = {"auth": self.headers.get("authorization"), "path": self.path, "tools": "tools" in body}
        if results:
            entry["result"] = results[0]["content"][:4000]
        with open(sys.argv[2], "a") as f:
            f.write(json.dumps(entry) + "\n")
        found = {"findings": [{"id": "OL1", "file": "ollama-fake.txt", "line": 7, "severity": "medium",
                               "claim": "fake ollama finding", "mechanism": "stub", "repro": "stub"}],
                 "read": ["ollama-fake.txt"]}
        if not results:
            # First turn: Read the diff at the path the prompt names, which lives under the work dir.
            m = re.search(r"(/\S+?/chunks/\S+?\.diff)", body["messages"][0]["content"])
            content = [{"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_path": m.group(1) if m else "no-diff-path-in-prompt"}}]
        else:
            content = [{"type": "text", "text": "Done.\n" + json.dumps(found)}]
        reply = json.dumps({"content": content}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(reply))); self.end_headers(); self.wfile.write(reply)
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_address[1]))
s.serve_forever()
PY
rm -f "$SANDBOX/fake.port" "$SANDBOX/fake.requests"
python3 "$SANDBOX/fake-ollama.py" "$SANDBOX/fake.port" "$SANDBOX/fake.requests" &
FAKE_PID=$!
for ((_n=1;_n<=50;_n++)); do [ -s "$SANDBOX/fake.port" ] && break; sleep 0.1; done
# A PATH of the system tools plus the stubs, minus claude: agy and its helper are copied in
# (the stub finds log.sh beside itself), python3 is the endpoint shim.
NC="$SANDBOX/noclaude"; mkdir -p "$NC"
cp "$SANDBOX/stub/agy" "$SANDBOX/stub/log.sh" "$NC/"
printf '#!/usr/bin/env bash\ncase "$1" in *ollama_messages.py) exec %s "$@" --endpoint "http://127.0.0.1:%s/v1/messages" ;; esac\nexec %s "$@"\n' \
  "$(command -v python3)" "$(cat "$SANDBOX/fake.port")" "$(command -v python3)" > "$NC/python3"
chmod +x "$NC/python3"
d="$SANDBOX/ollama-fake"; rc=0
env PR_REVIEW_DIR="$d" PR_REVIEW_FINDERS=ollama:fake-model PR_REVIEW_REFUTER=agy:gemini-y OLLAMA_ORIGIN=http://evil.invalid \
  OLLAMA_API_KEY=stub-key PATH="$NC:$SANDBOX/fixture/gh:/usr/bin:/bin" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || rc=$?
kill "$FAKE_PID" 2>/dev/null || true; wait "$FAKE_PID" 2>/dev/null || true
OMERGED="$d/$AUTHOR/widgets/$PIN_PR/merged.json"
check "(the PATH really has no claude)" sh -c "! PATH='$NC:$SANDBOX/fixture/gh:/usr/bin:/bin' command -v claude"
check "an ollama-only PATH with no claude runs stage 1" absent "$d.log" 'need.*claude|claude.* not found'
check "the client reached the fake endpoint, with its key and the tool list" \
  grep -q '"auth": "Bearer stub-key".*"path": "/v1/messages".*"tools": true' "$SANDBOX/fake.requests"
check "the finder could Read its own diff under the work dir (tool_result is the diff, not a refusal)" \
  grep -q '"result": "diff --git' "$SANDBOX/fake.requests"
check "an inherited OLLAMA_ORIGIN did not move the request" absent "$SANDBOX/fake.requests" 'evil'
check "the slices were accepted, with their findings" grep -qE '^    c[0-9]+ +[0-9]+ finding' "$d.log"
check "  none FAILED" absent "$d.log" 'FAILED'
check "the findings reach the merged output" jq -e 'any(.[]; .file == "ollama-fake.txt")' "$OMERGED"
check "  the run completed" test "$rc" -eq 0

echo "ollama finder — bounded by the slice timeout"
mkdir -p "$SANDBOX/pystub"
printf '#!/usr/bin/env bash\ncase "$1" in *ollama_messages.py) trap '"'"'kill $p; exit 143'"'"' TERM; sleep 29 & p=$!; wait $p; touch "%s" ; exit 1 ;; esac\nexec %s "$@"\n' "$SANDBOX/ollama-hang.finished" "$(command -v python3)" > "$SANDBOX/pystub/python3"
chmod +x "$SANDBOX/pystub/python3"
d="$SANDBOX/ollama-hang"; rc=0
env PR_REVIEW_DIR="$d" PR_REVIEW_FINDERS=ollama:x PR_REVIEW_REFUTER=agy:gemini-y PR_REVIEW_S1_TIMEOUT=1s OLLAMA_API_KEY=stub \
  PATH="$SANDBOX/pystub:$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$d.log" 2>&1 || rc=$?
check "a hung ollama call is cut off: the run ends" test "$rc" -ne 0
check "  by the timeout: the stub was killed, never ran to its end" test ! -e "$SANDBOX/ollama-hang.finished"
check "  its slices are FAILED, not hanging" grep -q 'FAILED' "$d.log"
check "  and nothing is left running" sh -c '! pgrep -x -f "sleep 29" >/dev/null'

echo "cache — keyed on the finder's prompts only"
CP="$SANDBOX/copy"; mkdir -p "$CP/skills" "$CP/lib"
cp -R "$HERE" "$CP/skills/pr-review"; cp -R "$HERE/../../lib/." "$CP/lib/"
d="$SANDBOX/cachekey"
cached_run() { env PR_REVIEW_DIR="$d" PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$CP/skills/pr-review/pr-review.sh" "$PIN_PR" --no-brief > "$d.$1.log" 2>&1 || true; }
cached_run 1
echo "# edited" >> "$CP/skills/pr-review/refute.prompt"
cached_run 2
check "editing refute.prompt keeps the finder slices cached" grep -qE 'c01 +cached' "$d.2.log"
echo "# edited" >> "$CP/skills/pr-review/review.prompt"
cached_run 3
check "editing review.prompt re-runs them" sh -c '! grep -qE "c01 +cached" "$1" && grep -qE "c01 +[0-9]+ finding" "$1"' _ "$d.3.log"
echo "# edited" >> "$CP/skills/pr-review/scope/tests.txt"
cached_run 4
check "editing the test scope keeps the feature slices cached" grep -qE 'c01 +cached' "$d.4.log"
echo "# edited" >> "$CP/skills/pr-review/scope/package.txt"
cached_run 5
check "editing the package scope re-runs them" sh -c '! grep -qE "c01 +cached" "$1"' _ "$d.5.log"

# ------------------------------------------------------------------ per-PR lock
echo "lock — one run per PR"
LOCK="$SANDBOX/locks/github.com_acme_widgets_pull_$PIN_PR"
check "a finished run leaves no lock behind" test ! -L "$LOCK"
check "  nor does a failed one" sh -c '! ls "$1"/locks/* >/dev/null 2>&1' _ "$SANDBOX"
mkdir -p "$SANDBOX/locks"; ln -s $$ "$LOCK"; rc=0
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --no-cache > "$SANDBOX/lock.log" 2>&1 || rc=$?
check "a PR another live run holds is refused" test "$rc" -ne 0
check "  naming why" grep -q 'already being reviewed' "$SANDBOX/lock.log"
check "  before stage 1 spends anything" absent "$SANDBOX/lock.log" 'stage 1'
check "  and the holder's lock is left alone" test "$(readlink "$LOCK")" = "$$"
rm -f "$LOCK"

# ------------------------------------------------------------------ diff past GitHub's cap
echo "diff — GitHub refuses past 300 files"
FIXTURE_GH_DIFF_FAIL=1 PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
  "$HERE/pr-review.sh" "$PIN_PR" --no-cache --no-brief > "$SANDBOX/bigdiff.log" 2>&1 || true
check "a diff GitHub refuses is built from the clone" grep -q 'building the diff from the clone' "$SANDBOX/bigdiff.log"
check "  without dying at stage 0" absent "$SANDBOX/bigdiff.log" 'stage 0: gh pr diff failed'
check "  and the review goes on" grep -q 'stage 1' "$SANDBOX/bigdiff.log"

# ------------------------------------------------------------------ intense preset
echo "intense preset — two finders, ollama refuter, evidence burden"
DEFAULT_SUM="$(cksum < "$REPORT")"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
# The ollama key lives only in config.env; the environment carries keys and an endpoint no
# finder or refuter should see.
printf 'OLLAMA_API_KEY=from-config\nPR_REVIEW_FINDERS=ollama:regular-pin\nPR_REVIEW_REFUTER=ollama:regular-pin\n' > "$SANDBOX/intense.env"; chmod 600 "$SANDBOX/intense.env"
( unset OLLAMA_API_KEY
  PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" REVIEW_SKILLS_CONFIG="$SANDBOX/intense.env" STUB_BARE=1 STUB_DIAGRAM=bad \
  ANTHROPIC_API_KEY=leaked-api-key GEMINI_API_KEY=leaked-gemini ANTHROPIC_BASE_URL=https://evil.example \
  "$HERE/../intense-review/intense-review.sh" "$PIN_PR" --no-cache ) > "$SANDBOX/run3.log" 2>&1 \
  || { cat "$SANDBOX/run3.log"; bad "intense run exited non-zero"; exit 1; }

check "intense report lands in its own store" test -f "$IREPORT"
check "a bare-object brief is read as well as a transcript array" test -f "$IBRIEF"
check "the default report was not touched" test "$DEFAULT_SUM" = "$(cksum < "$REPORT")"
IDIAG="${IBRIEF%-explainer.md}-diagram"
check "a diagram that fails to parse gets exactly one repair call" \
  test "$(ls "$STUB_LOG"/claude-repair.* 2>/dev/null | wc -l | tr -d ' ')" = 1
check "the repair ran at low effort on the brief's model" every claude-repair '^arg=low$'
check "a repaired diagram says so" test "$(jq -r .status "$IDIAG.json")" = repaired
check "the brief carries the repaired block" grep -q 'subgraph S\["S §1"\]' "$IBRIEF"
check "the cache holds the repaired brief, written after the check" \
  grep -lq 'subgraph S\["S §1"\]' "$SANDBOX/pr-review-cache/"brief-*
check "ids carry the anthropic finder's tag" grep -q '"anthropic\.c0[0-9]-F1"' "$IMERGED"
check "ids carry the agy finder's tag" grep -q '"agy\.c0[0-9]-F1"' "$IMERGED"
check "one finder's failed slice is a gap for that finder only" \
  grep -q 'no findings from: anthropic\.c02 —' "$SANDBOX/run3.log"
check "the other finder still covered that slice" grep -q '"agy\.c02-F1"' "$IMERGED"
check "the claude finder ran at --effort medium (never above)" every claude-find '^arg=medium$'
check "the claude finder ran with no budget cap" never claude-find '^arg=--max-budget-usd$'
check "the agy finder ran inside the tree" every agy-find '^cwd=.*/tree$'
check "the agy finder was handed the findings schema" every agy-find '^arg=.*/findings\.schema\.json$'
check "the refuter ran under CLAUDE_CODE_SIMPLE" every claude-refute '^CLAUDE_CODE_SIMPLE=1$'
check "a key kept only in config.env reached the ollama refuter" every claude-refute '^auth=from-config$'
check "  which saw no key variable at all" never claude-refute '^key:'
check "the claude finder saw no key variable" never claude-find '^key:'
check "  nor the inherited endpoint" every claude-find '^ANTHROPIC_BASE_URL=$'
check "the brief saw no key variable" never claude-brief '^key:'
check "  nor the inherited endpoint" every claude-brief '^ANTHROPIC_BASE_URL=$'
check "the agy finder saw no key variable" never agy-find '^key:'
check "the refuter went to ollama.com" every claude-refute '^ANTHROPIC_BASE_URL=https://ollama\.com$'
check "the refuter had no Bash" every claude-refute '^arg=Bash$'
check "the refuter had no Edit" every claude-refute '^arg=Edit$'
check "the refuter ran inside the tree" every claude-refute '^cwd=.*/tree$'
check "the refuter got the schema inline, as claude requires" every schema '^\{'
check "the refuter schema carries the evidence burden" every schema 'counter-evidence'
check "the refuter prompt carries the evidence burden" every prompt 'quote the source that disproves it'
check "the evidence intro judges the code at this head" every prompt 'the code at this head has a specific defect'
check "the refuter prompt drops the strict rule" never prompt 'Inability to confirm is a refutation'
check "every claim got a verdict" jq -e 'all(.[]; .v.verdict != "ERROR")' "$IMERGED"
check "UNVERIFIABLE findings survive into the report" grep -q 'UNVERIFIABLE' "$IREPORT"
check "the report names the opus finder" grep -q 'claude-opus-5-5/medium' "$IREPORT"
check "the report names the gemini finder" grep -q 'gemini-4-hydrogen-high' "$IREPORT"
check "the report names the refuter" grep -q 'glm-5.3-flash' "$IREPORT"
check "a regular pin in config.env does not reach intense" absent "$IREPORT" 'regular-pin'
check "the report states the evidence burden" grep -q 'counter-evidence' "$IREPORT"
check "findings both finders reported are tagged" jq -e 'any(.[]; (.also // []) | length > 0)' "$IMERGED"

PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" OLLAMA_API_KEY=test-key-not-real \
  "$HERE/../intense-review/intense-review.sh" "$PIN_PR" > "$SANDBOX/run4.log" 2>&1 || true
check "the anthropic finder resumes from its own cache" grep -q 'anthropic.c01 cached' "$SANDBOX/run4.log"
check "the agy finder resumes from its own cache" grep -q 'agy.c01 cached' "$SANDBOX/run4.log"

# ------------------------------------------------------------------- --sonnet opt-in
# The regression this guards: FINDERS used to be computed ~50 lines above the arg loop, so
# a flag that set it during parsing was overwritten by the default before stage 1 read it.
echo "--sonnet opt-in"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
STUB_SLOW_CROSS=4 PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$PIN_PR" --sonnet --no-cache --no-brief \
  > "$SANDBOX/run5.log" 2>&1 || true
check "--sonnet reaches the finder" every claude-find '^arg=claude-sonnet-5-5$'
check "--sonnet keeps the finder's effort" every claude-find '^arg=medium$'
check "--no-brief fires no brief call" nolog claude-brief
check "--no-brief is reported, not silent" grep -q 'brief skipped' "$SANDBOX/run5.log"
check "--no-brief checks no diagram" bash -c "! grep -q 'diagram' '$SANDBOX/run5.log'"
check "with no brief, the test pass is told so" every tctx '^brief=none$'
check "  and gets the feature findings instead" every tctx '^n=[1-9]'
check "  so it waits for every feature slice" awk '
  /    c[0-9][0-9] / { last = NR }
  /    t[0-9][0-9] / && !first { first = NR }
  END { exit !(first && last && last < first) }' "$SANDBOX/run5.log"
check "  but not for the cross-cutting pass" awk '
  /    _cross / { x = NR }
  /    t[0-9][0-9] / && !first { first = NR }
  END { exit !(first && x && first < x) }' "$SANDBOX/run5.log"
check "the report names the model that actually ran" grep -q 'claude-sonnet-5-5' "$REPORT"
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" PR_REVIEW_FINDERS="anthropic:claude-opus-5-5@medium" \
  "$HERE/pr-review.sh" "$PIN_PR" --sonnet --no-brief > "$SANDBOX/run6.log" 2>&1 || true
check "--sonnet beats PR_REVIEW_FINDERS, and says so" \
  grep -q 'overrides PR_REVIEW_FINDERS' "$SANDBOX/run6.log"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" PR_REVIEW_DIAGRAM=0 STUB_DIAGRAM=bad "$HERE/pr-review.sh" "$PIN_PR" \
  --sonnet --no-cache > "$SANDBOX/run6d.log" 2>&1 || true
check "PR_REVIEW_DIAGRAM=0 keeps the explainer" grep -q 'subgraph S §1' "$BRIEF"
check "PR_REVIEW_DIAGRAM=0 checks nothing, repairs nothing" \
  bash -c "! ls '$DIAG'.* 2>/dev/null && ! ls '$STUB_LOG'/claude-repair.* 2>/dev/null"
# PR_REVIEW_BRIEF=0 turns the brief (and so the diagram check) off by configuration, no flag.
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" PR_REVIEW_BRIEF=0 "$HERE/pr-review.sh" "$PIN_PR" \
  --sonnet --no-cache > "$SANDBOX/run6b.log" 2>&1 || true
check "PR_REVIEW_BRIEF=0 fires no brief call" nolog claude-brief
check "PR_REVIEW_BRIEF=0 is reported, not silent" grep -qF 'brief skipped (PR_REVIEW_BRIEF=0)' "$SANDBOX/run6b.log"
check "PR_REVIEW_BRIEF=0 checks no diagram" bash -c "! grep -q 'diagram' '$SANDBOX/run6b.log'"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" PR_REVIEW_BRIEF=1 "$HERE/pr-review.sh" "$PIN_PR" \
  --sonnet --no-cache > "$SANDBOX/run6c.log" 2>&1 || true
check "PR_REVIEW_BRIEF=1 keeps the brief" bash -c "! grep -q 'brief skipped' '$SANDBOX/run6c.log'"
check "PR_REVIEW_BRIEF=1 fires the brief call" every claude-brief '^arg=claude-sonnet-5-5$'

# ---------------------------------------------------------------- test-only PR
# Every code file of PR 8 lives under tests/. When tests were excluded outright, stage 1
# reviewed only YAML and docs and the report read "No findings." with no caveat.
echo "test-only PR — #8"
TO_PR=8
TO_DIR="$PR_REVIEW_DIR/bob/widgets/$TO_PR"
rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "$HERE/pr-review.sh" "$TO_PR" --no-cache --no-brief \
  > "$SANDBOX/run7.log" 2>&1 || { cat "$SANDBOX/run7.log"; bad "test-only run exited non-zero"; }
check "the e2e package's code was reviewed" \
  jq -e 'any(.[]; (.id | startswith("t")) and (.file | startswith("tests/at_end2end_test/")))' "$TO_DIR/merged.json"
check "the test pass ran on #8" grep -qE '    t[0-9][0-9] ' "$SANDBOX/run7.log"

# ---------------------------------------------------------- findings are held
# /pr-review reviews and holds: a fix author's CONFIRMED finding opens nothing. The autofix
# stub above is the tripwire -- if a run ever reaches for it, its log count says so.
echo "findings are held -- a fix author's CONFIRMED finding opens nothing"
fix_run() {
  rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"; rc=0
  PR_REVIEW_FIX_AUTHORS="$AUTHOR" PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
    "$HERE/pr-review.sh" "$PIN_PR" --no-brief "$@" > "$SANDBOX/fix.log" 2>&1 || rc=$?
}
fixes() { ls "$STUB_LOG"/autofix.* 2>/dev/null | wc -l | tr -d ' '; }

fix_run
check "precondition: the stub review confirmed a finding" \
  jq -e 'any(.[]; .v.verdict == "CONFIRMED")' "$PR_REVIEW_DIR/$AUTHOR/widgets/$PIN_PR/merged.json"
check "a fix author's PR: no autofix" test "$(fixes)" = 0
check "  exits 0" test "$rc" = 0

rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"; rc=0
PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" OLLAMA_API_KEY=test-key-not-real PR_REVIEW_FIX_AUTHORS="$AUTHOR" \
  "$HERE/../intense-review/intense-review.sh" "$PIN_PR" --no-brief > "$SANDBOX/fix.log" 2>&1 || rc=$?
check "intense-review: the same -- no autofix" test "$(fixes)" = 0
check "  exits 0" test "$rc" = 0

# ------------------------------------------------- store layout, config, PR references
echo "store layout, config file, PR references"
store_run() { rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"; rc=0
  env -u PR_REVIEW_DIR -u PR_REVIEW_INTENSE_DIR HOME="$SANDBOX/home" PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" \
    "$@" > "$SANDBOX/store.log" 2>&1 || rc=$?; }
store_run "$HERE/pr-review.sh" 7 --no-brief
check "the store defaults to ~/.reviews/<author>/<repo>/<N>" test -f "$SANDBOX/home/.reviews/alice/widgets/7/pr7-review.md"
store_run env OLLAMA_API_KEY=test-key-not-real "$HERE/../intense-review/intense-review.sh" 7 --no-brief
check "intense defaults to ~/.reviews/_intense" test -f "$SANDBOX/home/.reviews/_intense/alice/widgets/7/pr7-review.md"
store_run env PR_REVIEW_DIR="$SANDBOX/moved" OLLAMA_API_KEY=test-key-not-real \
  "$HERE/../intense-review/intense-review.sh" 7 --no-brief
check "  and follows PR_REVIEW_DIR" test -f "$SANDBOX/moved/_intense/alice/widgets/7/pr7-review.md"

CFG="$SANDBOX/config.env"
printf 'PR_REVIEW_DIR=%s\n' "$SANDBOX/from-config" > "$CFG"; chmod 600 "$CFG"
store_run env REVIEW_SKILLS_CONFIG="$CFG" "$HERE/pr-review.sh" 7 --no-brief
check "the config file sets the store" test -f "$SANDBOX/from-config/alice/widgets/7/pr7-review.md"
store_run env PR_REVIEW_DIR="$SANDBOX/env-wins" REVIEW_SKILLS_CONFIG="$CFG" "$HERE/pr-review.sh" 7 --no-brief
check "the environment beats the config file" test -f "$SANDBOX/env-wins/alice/widgets/7/pr7-review.md"

store_run "$HERE/pr-review.sh" acme/widgets#7 --no-brief
check "owner/repo#N is accepted" test -f "$SANDBOX/home/.reviews/alice/widgets/7/pr7-review.md"
store_run "$HERE/pr-review.sh" https://github.com/acme/widgets/pull/7 --no-brief
check "a PR URL is accepted" test "$rc" = 0
store_run "$HERE/pr-review.sh" other/thing#7 --no-brief
check "a PR in another repo is refused" test "$rc" = 1
check "  naming both repos" grep -q 'other/thing.*acme/widgets' "$SANDBOX/store.log"
check "  before anything is spent" nolog claude-find
store_run "$HERE/pr-review.sh" 7x
check "junk is refused" test "$rc" = 1

# ------------------------------------------------------------------------ --style
# A --style names a checklist (styles/<name>.md) inlined into the finder's slices and the
# refuter's claims. The refuter's assembled prompts land in $STUB_LOG/prompt.* (both stubs); a
# finder's are read from the kept work dir's chunks, which is why these runs pass --keep.
echo "style — the checklist a --style names is inlined into both prompts"
none_have() { # none_have <text> <file>... -- no named file contains it (a missing file counts as none)
  t="$1"; shift
  local f
  for f in "$@"; do [ -f "$f" ] || continue; grep -qF -- "$t" "$f" && return 1; done
  return 0; }
all_refuter_prompts() { # all_refuter_prompts <text> -- every refuter prompt logged holds <text>, none holds __STYLE__
  local f
  for f in "$STUB_LOG"/prompt.*; do [ -f "$f" ] || return 1
    grep -qF -- "$1" "$f" || return 1
    ! grep -qF '__STYLE__' "$f" || return 1
  done; return 0; }
# Pinned models: these cases are about the style plumbing, not about which row resolves (models
# order is lib/models-test.sh's business), so both transports the stubs answer for are named.
STYLE_FINDERS=(PR_REVIEW_FINDERS="anthropic:claude-opus-5-5@medium" PR_REVIEW_REFUTER="agy:gemini-4-hydrogen-high")
style_run() { # style_run <dir-suffix> [env assignments...] -- <cmd>...; sets rc, style_wd
  d="$1"; shift; rm -rf "$STUB_LOG"; mkdir -p "$STUB_LOG"; rc=0
  env PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" "${STYLE_FINDERS[@]}" PR_REVIEW_DIR="$SANDBOX/style-$d" \
    "$@" > "$SANDBOX/style.log" 2>&1 || rc=$?
  style_wd="$(ls -td "$SANDBOX"/pr-review-7.* 2>/dev/null | head -1 || true)"
}
style_run bogus "$HERE/pr-review.sh" 7 --no-brief --style bogus
check "an unknown --style exits 1" test "$rc" = 1
check "  listing the styles that exist" grep -q 'available styles: architect' "$SANDBOX/style.log"
check "  before anything is spent" nolog claude-find
for bad in '../README' 'a/b' 'Bad' '-x' "$(printf 'architect\n1d')" "$(printf 'architect\nw %s/style-sentinel' "$SANDBOX")"; do
  style_run badname "$HERE/pr-review.sh" 7 --no-brief --style "$bad"
  check "a --style outside the name rule is refused ($(printf '%s' "$bad" | tr '\n' '~'))" test "$rc" = 1
  check "  with the name rule in the message" grep -q 'invalid style name' "$SANDBOX/style.log"
  check "  before anything is spent" nolog claude-find
done
check "  and the sed command in a name was never run" test ! -e "$SANDBOX/style-sentinel"
style_run envbad env PR_REVIEW_STYLE='../README' "$HERE/pr-review.sh" 7 --no-brief
check "PR_REVIEW_STYLE is held to the name rule too" grep -q 'invalid style name' "$SANDBOX/style.log"
style_run envbogus env PR_REVIEW_STYLE=nosuch "$HERE/pr-review.sh" 7 --no-brief
check "PR_REVIEW_STYLE alone is validated too" grep -q 'unknown style: nosuch' "$SANDBOX/style.log"
check "  and before anything is spent" nolog claude-find

style_run architect env PR_REVIEW_STYLE=architect "$HERE/pr-review.sh" 7 --no-brief --no-cache --keep
check "the env default alone selects the style (runs clean)" test "$rc" = 0
check "the finder prompt carries the architect checklist" grep -qF 'No second public path' "$style_wd"/chunks/*.prompt
check "  with the header saying it adds to the rulebook" grep -qF 'in addition to whatever rulebook' "$style_wd"/chunks/c01.prompt
check "  and no marker survives in the finder prompt" none_have '__STYLE__' "$style_wd"/chunks/c01.prompt
check "the refuter prompt carries the checklist too, without the marker" all_refuter_prompts 'No second public path'

style_run flagwins env PR_REVIEW_STYLE=nosuch "$HERE/pr-review.sh" 7 --no-brief --no-cache --keep --style architect
check "the --style flag beats a bogus PR_REVIEW_STYLE" test "$rc" = 0
check "  and the run is still a architect one" grep -qF 'No second public path' "$style_wd"/chunks/c01.prompt

style_run plain "$HERE/pr-review.sh" 7 --no-brief --no-cache --keep
check "an omitted --style still runs" test "$rc" = 0
check "  and the finder prompt has no checklist" none_have 'No second public path' "$style_wd"/chunks/c01.prompt
check "  and neither does the refuter's" none_have 'No second public path' "$STUB_LOG"/prompt.*

style_run architect1 env PR_REVIEW_STYLE=architect "$HERE/pr-review.sh" 7 --no-brief --keep
style_run architect2 env PR_REVIEW_STYLE=architect "$HERE/pr-review.sh" 7 --no-brief --keep
check "a styled rerun resumes from cache under the same style" grep -q 'cached' "$SANDBOX/style.log"

style_run empty "$HERE/pr-review.sh" 7 --no-brief --style ''
check "an empty --style is refused" test "$rc" = 1
check "  saying the value is empty" grep -q 'not empty' "$SANDBOX/style.log"
style_run emptyenv env PR_REVIEW_STYLE=architect "$HERE/pr-review.sh" 7 --no-brief --style ''
check "an empty --style does not fall back to PR_REVIEW_STYLE" test "$rc" = 1
style_run emptypersona "$HERE/pr-review.sh" 7 --no-brief --persona ''
check "an empty --persona is refused" test "$rc" = 1
check "  saying the value is empty" grep -q 'not empty' "$SANDBOX/style.log"
style_run blank env PR_REVIEW_STYLE=architect "$HERE/pr-review.sh" 7 --no-brief --no-cache --keep
check "a styled finder prompt ends the checklist with exactly one blank line before the next section" \
  awk '/^## Your role$/ {exit !(p1 == "" && p2 != "")} {p2 = p1; p1 = $0}' "$style_wd/chunks/c01.prompt"

# A scratch copy of the engine (without mermaid and fixtures) that these cases may break.
CPR="$SANDBOX/cpr"; mkdir -p "$CPR/skills"; ln -s "$HERE/../../lib" "$CPR/lib"
mkdir -p "$CPR/skills/pr-review"
(cd "$HERE" && tar -c --exclude=./mermaid --exclude=./fixtures .) | tar -x -C "$CPR/skills/pr-review"
ln -s architect.md "$CPR/skills/pr-review/styles/linked.md"
style_run linked "$CPR/skills/pr-review/pr-review.sh" 7 --no-brief --style linked
check "a style file that is a symlink is refused" test "$rc" = 1
check "  saying it is not a regular file" grep -q 'regular file' "$SANDBOX/style.log"
check "  before anything is spent" nolog claude-find
rm -f "$CPR/skills/pr-review/lens/finder.txt"
style_run nolens "$CPR/skills/pr-review/pr-review.sh" 7 --no-brief --persona "$HERE/fixtures/persona-ok.md"
check "a persona run whose lens file cannot be read stops" test "$rc" != 0
check "  saying which file" grep -q 'finder.txt' "$SANDBOX/style.log"
check "  before anything is spent" nolog claude-find

# ------------------------------------------------------- D1: the neutral prompts, byte for byte
# Characterisation, captured at baseline (GOLDEN_CAPTURE=1 rewrites fixtures/golden-*): every
# finder prompt (all transports, c/t/_cross slices) and refuter prompt of a no-persona run, with
# the work dir normalised, and the slice cache's directory names, must not move.
echo "D1 -- a run without --persona is byte-identical to before"
MULTI="anthropic:claude-opus-5-5@medium agy:gemini-4-hydrogen-high ollama:glm-5.3"
# prun <name> <pr-review args...>: a stubbed run into $SANDBOX/l-<name> (stub logs), its output in
# l-<name>.out, its exit status in $prc. FIND (finders), PD (store), PTMP (TMPDIR, so the slice
# cache) and PENV (extra VAR=value words) steer it. Fake tokens, never real ones.
prun() {
  local n="$1"; shift
  LD="$SANDBOX/l-$n"; rm -rf "$LD"; mkdir -p "$LD"; prc=0
  # shellcheck disable=SC2086
  env -u GH_CONFIG_DIR STUB_LOG="$LD" FIXTURE_GH_LOG="$LD/gh.log" \
    PATH="$SANDBOX/stub:$SANDBOX/fixture/gh:$PATH" OLLAMA_API_KEY=test-key-not-real \
    PR_REVIEW_FINDERS="${FIND:-$MULTI}" PR_REVIEW_REFUTER="${REF:-agy:gemini-y}" \
    PR_REVIEW_DIR="${PD:-$PR_REVIEW_DIR}" TMPDIR="${PTMP:-$TMPDIR}" \
    GH_TOKEN=fake-gh-token-1 GITHUB_TOKEN=fake-github-token-2 ${PENV:-} \
    "$HERE/pr-review.sh" "$PIN_PR" "$@" > "$LD.out" 2>&1 || prc=$?
}
golden_text() {
  local f
  for f in $(ls "$1"/fprompt-* "$1"/prompt.* 2>/dev/null | LC_ALL=C sort); do
    printf '=== %s\n' "$(basename "$f")"
    sed 's|[^ "()]*/pr-review-[0-9]*\.[A-Za-z0-9]*|<WORK>|g' "$f"
  done
}
cache_dirs() { ls "$1/pr-review-cache" 2>/dev/null | sed 's/^[0-9a-f]\{40\}-/<SHA>-/' | LC_ALL=C sort; }
golden_check() { # <name> <logdir> <ptmp>
  local g="$HERE/fixtures/golden-$1"
  if [ -n "${GOLDEN_CAPTURE:-}" ]; then
    golden_text "$2" > "$g.prompt"; cache_dirs "$3" > "$g.cache"; ok "D1: captured golden-$1"
  else
    check "D1: $1 prompts match golden-$1.prompt" cmp -s <(golden_text "$2") "$g.prompt"
    check "D1: $1 slice cache directory names unchanged" cmp -s <(cache_dirs "$3") "$g.cache"
  fi
}
mkdir -p "$SANDBOX/gt1"
PTMP="$SANDBOX/gt1" FIND="anthropic:claude-opus-5-5@medium" prun g1 --no-brief
check "D1: the regular run succeeded" test "$prc" = 0
golden_check regular "$LD" "$SANDBOX/gt1"
mkdir -p "$SANDBOX/gt2"
PTMP="$SANDBOX/gt2" prun g2 --no-brief
check "D1: the three-finder run succeeded" test "$prc" = 0
golden_check multi "$LD" "$SANDBOX/gt2"
mkdir -p "$SANDBOX/gt3"
PTMP="$SANDBOX/gt3" REF=anthropic:claude-refuter-x PENV="PR_REVIEW_BURDEN=evidence PR_REVIEW_CROSS=1" \
  FIND="anthropic:claude-opus-5-5@medium agy:gemini-4-hydrogen-high" prun g3 --no-brief
check "D1: the evidence-burden run succeeded" test "$prc" = 0
golden_check intense "$LD" "$SANDBOX/gt3"

# ------------------------------------------------------------------------- --persona
echo "--persona -- a reviewer lens on the finders"
PERS="$HERE/fixtures/persona-ok.md"
PD="$SANDBOX/rv-o1" prun o1a --persona
check "O1: --persona with no value is refused" test "$prc" = 1
check "O1:   saying it needs a value" grep -q 'needs a value' "$LD.out"
PD="$SANDBOX/rv-o1" prun o1b --persona "$SANDBOX/no-such-persona.md" --no-brief
check "O1: an unreadable persona file is refused" test "$prc" = 1
check "O1:   as pr-review: persona: cannot read" grep -q 'pr-review: persona: cannot read' "$LD.out"
check "O1:   before gh is called" test ! -s "$LD/gh.log"
check "O1:   before any finder runs" bash -c '! ls "$0"/fprompt-* >/dev/null 2>&1' "$LD"

PD="$SANDBOX/rv-o2" prun o2 --persona "$PERS" --no-cache --no-brief
O2="$LD"
check "precondition: the persona run exits 0" test "$prc" = 0
fp_count() { ls "$O2"/fprompt-"$1".* 2>/dev/null | wc -l | tr -d ' '; }
check "O2: every transport ran slices of every kind" bash -c '
  for t in claude agy ollama; do
    ls '"$O2"'/fprompt-$t.*_cross '"$O2"'/fprompt-$t.*c01 '"$O2"'/fprompt-$t.*t01 >/dev/null || exit 1
  done'
lens_head='Also in scope for this run: five evidence classes'
every_fprompt() { local f; [ "$(ls "$O2"/fprompt-* 2>/dev/null | wc -l)" -ge 9 ] || return 1
  for f in "$O2"/fprompt-*; do "$@" "$f" || return 1; done; }
once() { [ "$(grep -cF -- "$2" "$1")" = 1 ]; }
before() { # <file> <first> <second>: first literal's line precedes the second's
  local a b; a="$(grep -nF -- "$2" "$1" | head -1 | cut -d: -f1)"; b="$(grep -n -- "$3" "$1" | head -1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
has_block() { once "$1" '<<<PERSONA persona-ok' && once "$1" '>>>END PERSONA' \
  && before "$1" '<<<PERSONA persona-ok' '^## Output'; }
has_lens() { once "$1" "## $lens_head" && before "$1" "## $lens_head" '^Read the diff, then'; }
literal_out() { [ "$(grep -cF -- '__OUT__' "$1")" = 1 ]; }
no_leftover() { ! grep -qE '__(FILES|LENS|PERSONA)__' "$1"; }
check "O2: every finder prompt holds the persona block once, above ## Output" every_fprompt has_block
check "O2: every finder prompt holds finder.txt once, right after the scope section" every_fprompt has_lens
check "O2: the profile's own __OUT__ survives verbatim (inserted after the substitutions)" every_fprompt literal_out
check "O2: finder.txt's __FILES__ is resolved; no placeholder is left" every_fprompt no_leftover
frame_first() { before "$1" '## Reviewer profile: persona-ok' '^<<<PERSONA '; }
check "O2: the frame precedes the block" every_fprompt frame_first
check "O2: the pubspec gates name the first file and exclude the cross slice" \
  grep -q "never in the cross-cutting slice" "$O2/fprompt-claude.anthropic.c01"
check "O2: file/line stays in this slice's diff" \
  grep -q "must$" "$O2/fprompt-claude.anthropic.c01"

# O3 (characterisation): a run without a persona carries none of it, anywhere.
PD="$SANDBOX/rv-o3" prun o3 --no-cache --no-brief
O3="$LD"
check "O3: the neutral run exits 0" test "$prc" = 0
check "O3: no persona, lens or placeholder text in any finder or refuter prompt" bash -c \
  '! grep -lE "PERSONA|__LENS__|__PERSONA__|evidence classes|Reviewer profile" "$0"/fprompt-* "$0"/prompt.*' "$O3"
check "O3: the fake tokens reach a neutral ollama finder" bash -c \
  'for f in "$0"/pyenv.*; do grep -q "^GH_TOKEN=set$" "$f" && grep -q "^GITHUB_TOKEN=set$" "$f" && grep -q "^GH_CONFIG_DIR=<unset>$" "$f" || exit 1; done; ls "$0"/pyenv.* >/dev/null' "$O3"

# O9: a persona run launches the ollama finder without GitHub credentials.
check "O9: the ollama finder runs with GH_TOKEN and GITHUB_TOKEN unset, GH_CONFIG_DIR=/nonexistent" bash -c \
  'for f in "$0"/pyenv.*; do grep -q "^GH_TOKEN=<unset>$" "$f" && grep -q "^GITHUB_TOKEN=<unset>$" "$f" && grep -q "^GH_CONFIG_DIR=/nonexistent$" "$f" || exit 1; done; ls "$0"/pyenv.* >/dev/null' "$O2"
check "O9: the offsite warning names the persona text" \
  grep -q 'persona text (reviewer handle, local paths) also leaves for ollama.com' "$O2.out"
check "O3: without a persona the warning is the old one" absent "$O3.out" 'persona text'

# O5: the refuter stays neutral, but gets the engine's classes.
check "O5: persona-run refuter prompts exist" ls "$O2"/prompt.*
check "O5: each holds refuter.txt once" bash -c \
  'for f in "$0"/prompt.*; do [ "$(grep -c "^## Evidence classes$" "$f")" = 1 ] || exit 1; done' "$O2"
check "O5: none holds persona text or markers" bash -c \
  '! grep -lE "PERSONA|STATS-SENTINEL|persona-ok|Reviewer profile" "$0"/prompt.*' "$O2"

# O4: the cache, in both directions.
echo "  cache: neutral -> persona -> persona -> neutral"
PTMP="$SANDBOX/c4"; mkdir -p "$PTMP"; export PTMP
fresh_lines() { grep -cE '^ +[A-Za-z0-9._]+ +[0-9]+ finding\(s\)' "$1" || true; }
cached_lines() { grep -c ' cached ' "$1" || true; }
PD="$SANDBOX/rv-o4" prun o4a --no-brief
check "O4: the neutral run fills the cache" test "$(cached_lines "$LD.out")" = 0
PD="$SANDBOX/rv-o4" prun o4b --persona "$PERS" --no-brief
check "O4: neutral then persona: the persona run succeeds" test "$prc" = 0
check "O4:   and takes nothing from the neutral slices" test "$(cached_lines "$LD.out")" = 0
PD="$SANDBOX/rv-o4" prun o4c --persona "$PERS" --no-brief
check "O4: persona again: every slice is cached" \
  bash -c '[ "$(grep -c " cached " "$0")" -gt 0 ] && ! grep -qE "^ +[A-Za-z0-9._]+ +[0-9]+ finding" "$0"' "$LD.out"
PD="$SANDBOX/rv-o4" prun o4d --no-brief
check "O4: neutral again: every slice is cached" \
  bash -c '[ "$(grep -c " cached " "$0")" -gt 0 ] && ! grep -qE "^ +[A-Za-z0-9._]+ +[0-9]+ finding" "$0"' "$LD.out"
unset PTMP

# O6: the report, apart from the neutral one.
PD="$SANDBOX/rv-o6" prun o6a --no-brief
O6N="$SANDBOX/rv-o6/alice/widgets/$PIN_PR/pr${PIN_PR}-review.md"
cp "$O6N" "$SANDBOX/o6-neutral.md"
PD="$SANDBOX/rv-o6" prun o6b --persona "$PERS" --no-brief
O6P="$SANDBOX/rv-o6/alice/widgets/$PIN_PR/persona-persona-ok/pr${PIN_PR}-review.md"
check "O6: a persona run writes its report under persona-<name>/" test -s "$O6P"
check "O6:   whose header names the lens" grep -q 'through the `persona-ok` lens' "$O6P"
check "O6:   and says the refuter's accuracy on lens classes is unmeasured" \
  grep -q 'Refuter accuracy on lens classes is unmeasured\.' "$O6P"
check "O6:   and carries no persona text" absent "$O6P" 'STATS-SENTINEL|AFTER-SENTINEL'
check "O6:   with its merged.json beside it" test -s "$(dirname "$O6P")/merged.json"
check "O6: the neutral report is byte-identical" cmp -s "$O6N" "$SANDBOX/o6-neutral.md"
FIND="anthropic:claude-opus-5-5@medium" PD="$SANDBOX/rv-o6z" PENV="STUB_EMPTY=1" prun o6c --persona "$PERS" --no-brief
check "O6: a persona run with no findings names the lens too" \
  grep -q 'through the `persona-ok` lens' "$SANDBOX/rv-o6z/alice/widgets/$PIN_PR/persona-persona-ok/pr${PIN_PR}-review.md"

# O7: a lens is local: it never posts, and it needs a stage 1.
for fl in --post --inline --yes; do
  PD="$SANDBOX/rv-o7" prun o7 --persona "$PERS" "$fl" --no-brief
  check "O7: --persona $fl is refused" test "$prc" = 1
  check "O7:   saying so" grep -q -- "--persona is local-only; drop $fl" "$LD.out"
  check "O7:   before gh is called" test ! -s "$LD/gh.log"
done
printf '{"findings":[]}\n' > "$SANDBOX/f.json"
PD="$SANDBOX/rv-o7" prun o7f --persona "$PERS" --findings "$SANDBOX/f.json"
check "O7: --persona --findings is refused" test "$prc" = 1
check "O7:   saying so" grep -q -- '--persona needs stage 1; drop --findings' "$LD.out"

# O8: a persona run opens no fix PR, even for a fix author.
PD="$SANDBOX/rv-o8" PENV="PR_REVIEW_FIX_AUTHORS=$AUTHOR" prun o8 --persona "$PERS" --no-brief
check "O8: a fix author's persona run exits 0" test "$prc" = 0
check "O8:   writes the persona report" test -s "$SANDBOX/rv-o8/alice/widgets/$PIN_PR/persona-persona-ok/pr${PIN_PR}-review.md"
check "O8:   and makes no autofix call" bash -c '! ls "$0"/autofix.* >/dev/null 2>&1' "$LD"

# O10: the brief never sees the persona or the classes.
mkdir -p "$SANDBOX/c10"
PD="$SANDBOX/rv-o10" PTMP="$SANDBOX/c10" PENV="PR_REVIEW_DIAGRAM=0" prun o10 --persona "$PERS" --no-cache
check "O10: the brief ran in a persona run" test -s "$LD/bprompt.claude"
check "O10: its prompt holds no persona or lens text" absent "$LD/bprompt.claude" 'PERSONA|Reviewer profile|evidence classes|STATS-SENTINEL'

# persona helper: its own suite (file contract, no network)
check "persona-test.sh: the persona file contract" "$HERE/persona-test.sh"

[ "$fail" -eq 0 ] && { echo; printf '\033[32mall offline checks passed\033[0m\n'; } \
                  || { echo; printf '\033[31moffline checks FAILED\033[0m\n'; }
exit $fail
