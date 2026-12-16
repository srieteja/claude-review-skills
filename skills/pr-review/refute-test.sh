#!/usr/bin/env bash
# refute -- the agy transport's per-model quota fallback. agy is stubbed and --root is a
# throwaway repo, so this needs no network, no gh and no checkout under review.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/refute-test.XXXXXX")"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/repo"
git -C "$SB/repo" init -q
echo x > "$SB/repo/a.dart"; git -C "$SB/repo" add -A
git -C "$SB/repo" -c user.email=t -c user.name=t commit -qm init

# A model in STUB_QUOTA_MODELS answers the way real agy does when that model's quota is
# spent: ERROR envelope on stdout, AGY_ERROR 429 on stderr. STUB_FAIL=1 is any other failure.
cat > "$SB/bin/agy" <<'STUB'
#!/usr/bin/env bash
m=""; p=""; prev=""
for a in "$@"; do
  [ "$prev" = --model ] && m="$a"
  case "$a" in -p=*) p="${a#-p=}" ;; esac
  prev="$a"
done
echo "$m" >> "$STUB_CALLS"
[ -z "${STUB_AGY_SLEEP:-}" ] || { sleep "$STUB_AGY_SLEEP"; echo 'AGY_ERROR: {"short_error":"DEADLINE_EXCEEDED","error_code":504}' >&2; exit 1; }
case " ${STUB_QUOTA_MODELS:-} " in *" $m "*)
  echo 'AGY_ERROR: {"short_error":"RESOURCE_EXHAUSTED (code 429): Individual quota reached.","status":"RESOURCE_EXHAUSTED","error_code":429}' >&2
  echo '{"status":"ERROR","response":"read a.dart"}'; exit 1 ;;
esac
if [ -n "${STUB_AGY_NOISE:-}" ]; then  # exits 0, no verdict, and a stderr line that merely mentions a limit
  echo 'AGY_ERROR: {"short_error":"model said RESOURCE_EXHAUSTED in prose","error_code":429}' >&2
  echo '{"status":"OK","response":"no verdict"}'; exit 0
fi
if [ "${STUB_FAIL:-0}" = 1 ]; then
  echo 'AGY_ERROR: {"short_error":"INTERNAL (code 500)","status":"INTERNAL","error_code":500}' >&2
  echo '{"status":"ERROR","response":"hit a 429 earlier"}'; exit 1
fi
id="$(printf '%s' "$p" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)"
v="${STUB_VERDICT:-REFUTED}"
ev="${STUB_EVIDENCE:-a.dart:1}"
lens=""; [ -z "${STUB_LENS:-}" ] || lens=",\"lens\":\"${STUB_LENS}\""
printf '{"structured_output":{"id":"%s","verdict":"%s","evidence":"%s"%s,"reason":"stub"}}\n' "$id" "$v" "$ev" "$lens"
STUB
chmod +x "$SB/bin/agy"

# claude stands in for the ollama transport. STUB_CLAUDE_STATUS=403 is what an unpaid ollama
# account returns: a result event with is_error and api_error_status, nothing on stderr.
cat > "$SB/bin/claude" <<'STUB'
#!/usr/bin/env bash
p=""; prev=""; cm=""; ce=""
for a in "$@"; do [ "$prev" = -p ] && p="$a"; [ "$prev" = --model ] && cm="$a"; [ "$prev" = --effort ] && ce="$a"; prev="$a"; done
echo "claude" >> "$STUB_CALLS"
echo "$cm${ce:+@$ce}" >> "$STUB_CALLS.models"
[ -z "${STUB_CLAUDE_SLEEP:-}" ] || sleep "$STUB_CLAUDE_SLEEP"
# STUB_CLAUDE_SLEEP_ONCE stalls only the first call; the retry answers.
[ -z "${STUB_CLAUDE_SLEEP_ONCE:-}" ] || [ "$(wc -l < "$STUB_CALLS")" -gt 1 ] || sleep "$STUB_CLAUDE_SLEEP_ONCE"
case " ${STUB_CLAUDE_QUOTA_MODELS:-} " in *" $cm "*) STUB_CLAUDE_STATUS=403 ;; esac
[ -z "${STUB_TOKEN_LOG:-}" ] || printf '%s' "${ANTHROPIC_AUTH_TOKEN:-}" > "$STUB_TOKEN_LOG"
[ -z "${STUB_ENV_LOG:-}" ] || printf 'base=%s simple=%s ollama=%s\n' \
  "${ANTHROPIC_BASE_URL:-}" "${CLAUDE_CODE_SIMPLE:-}" "${OLLAMA_API_KEY:+set}" > "$STUB_ENV_LOG"
[ -z "${STUB_FAST_LOG:-}" ] || printf '%s' "${ANTHROPIC_SMALL_FAST_MODEL:-}" > "$STUB_FAST_LOG"
if [ -n "${STUB_CLAUDE_STATUS:-}" ]; then
  printf '[{"type":"result","is_error":true,"api_error_status":%s,"result":"%s"}]\n' \
    "$STUB_CLAUDE_STATUS" "${STUB_CLAUDE_RESULT:-API Error}"; exit 0
fi
id="$(printf '%s' "$p" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)"
printf '[{"type":"result","is_error":false,"structured_output":{"id":"%s","verdict":"REFUTED","evidence":"a.dart:1","reason":"stub"}}]\n' "$id"
STUB
chmod +x "$SB/bin/claude"
export OLLAMA_API_KEY=stub
export PATH="$SB/bin:$PATH" REVIEW_SKILLS_CONFIG="$SB/no-config"
unset PR_REVIEW_STYLE PR_REVIEW_REFUTER_FALLBACK STUB_CLAUDE_QUOTA_MODELS STUB_QUOTA_MODELS STUB_FAIL STUB_CLAUDE_STATUS STUB_CLAUDE_RESULT STUB_VERDICT STUB_LENS STUB_EVIDENCE

# A fixture doctrine: every required section, with a distinct marker in each body. The
# refuter may inject only Evidence standard, Severity and Checks -- the markers make a
# leaked Delivery or Response protocol body unmistakable. REVIEW_SOUL keeps every run off
# the real ~/.reviews.
DOCTRINE="$SB/doctrine.md"
cat > "$DOCTRINE" <<'SOUL'
# Fixture doctrine -- distinct markers prove which sections reach the prompt.

## Purpose — immutable core

DOCTRINE-PURPOSE: keep the review cheap.

## Evidence standard — immutable core

DOCTRINE-EVIDENCE: a finding needs an anchor and an evidence class.
- **S-E1** Quote the source you opened. — evidence: 1 · 2026-11-22

## Severity

DOCTRINE-SEVERITY: Must / Should / Nit.
- **S-V1** Severity comes from harm. — evidence: 1 · 2026-11-22

## Checks — review in this order

DOCTRINE-CHECKS: docs drift, test bite, API, topology, scenario, title, scope.
- **S-C1** Docs drift is a finding. — evidence: 1 · 2026-11-22

## Delivery

DOCTRINE-DELIVERY: prefer a suggestion.
- **S-D1** Prefer a suggestion. — owner ruling 2026-11-22

## Review shape

DOCTRINE-SHAPE: one finding per row.
- **S-R1** Discrete rows.

## Response protocol

DOCTRINE-RESPONSE: reply point by point after the push.
- **S-P1** Reply after the push.

## Closure

DOCTRINE-CLOSURE: record the outcome.
- **S-X1** Record the outcome.

## Learning

DOCTRINE-LEARNING: ten observations before a change.
- **S-L1** Ten observations before a change.
SOUL
export REVIEW_SOUL="$DOCTRINE"

# claim text is per-id, so refute's duplicate-claim merge never fires unless a test asks for it.
claim() { # id file line text
  printf '{"id":"%s","file":"%s","line":%s,"claim":"%s","mechanism":"m","repro":"r"}' "$1" "$2" "$3" "$4"
}
claims() { # id...
  printf '{"findings":['
  sep=""; for id in "$@"; do printf '%s%s' "$sep" "$(claim "$id" a.dart 1 "c $id")"; sep=,; done
  printf ']}\n'
}
specs() { # "id file line text"...  -- explicit claims, for the duplicate-merge tests
  printf '{"findings":['
  sep=""; for s in "$@"; do
    set -- $s; printf '%s%s' "$sep" "$(claim "$1" "$2" "$3" "$4")"; sep=,
  done
  printf ']}\n'
}

fail=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=1; }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }

run() { # args...  (claims in $SB/f.json)
  W="$SB/w.$RANDOM"; : > "$SB/calls"; : > "$SB/calls.models"
  STUB_CALLS="$SB/calls" "$HERE/refute" --findings "$SB/f.json" --tree "$SB/repo" --root "$SB/repo" \
    --work "$W" --jobs 1 "$@" > "$SB/out" 2>&1
  RC=$?
}
calls()   { tr '\n' ' ' < "$SB/calls" | sed 's/ $//'; }
verdict() { jq -r ".$2" "$W/verdicts/$1.json"; }

echo "numeric settings are validated before any call"
claims a > "$SB/f.json"
for bad in 0 -1 abc 1.5; do
  for pair in "PR_REVIEW_JOBS:jobs" "PR_REVIEW_REFUTE_TIMEOUT:timeout"; do
    var="${pair%%:*}"; flag="--${pair##*:}"
    env "$var=$bad" STUB_CALLS="$SB/calls" "$HERE/refute" --findings "$SB/f.json" --tree "$SB/repo" --root "$SB/repo" \
      --work "$SB/wv" --model m1 >"$SB/out" 2>&1; rc=$?
    check "$var=$bad is refused, naming the variable" bash -c '[ "$1" -ne 0 ] && grep -q "^$2 must be" "$3/out"' _ "$rc" "$var" "$SB"
    : > "$SB/calls"
    STUB_CALLS="$SB/calls" "$HERE/refute" --findings "$SB/f.json" --tree "$SB/repo" --root "$SB/repo" --work "$SB/wf" --model m1 "$flag" "$bad" >"$SB/out" 2>&1; rc=$?
    check "$flag $bad is refused, naming the flag" bash -c '[ "$1" -ne 0 ] && grep -q "^$2 must be" "$3/out"' _ "$rc" "$flag" "$SB"
    check "  and no call was made" [ ! -s "$SB/calls" ]
  done
done
for ok in 90 30s 2h; do
  PR_REVIEW_REFUTE_TIMEOUT="$ok" run --model m1
  check "a timeout of $ok is accepted" [ "$RC" -eq 0 ]
done

echo "argument errors are reported before the doctrine is resolved"
MISSING_DOCTRINE="$SB/no-such-doctrine.md"
: > "$SB/empty.json"
claims F1 > "$SB/f.json"
arg_run() { # args...
  : > "$SB/calls"; : > "$SB/out"
  STUB_CALLS="$SB/calls" "$HERE/refute" "$@" > "$SB/out" 2>&1
  RC=$?
}
arg_run --findings "$SB/empty.json" --tree "$SB/repo" --root "$SB/repo" \
  --doctrine "$MISSING_DOCTRINE" --work "$SB/warg1" --model m1
check "an empty --findings is refused before a missing doctrine" [ "$RC" -ne 0 ]
check "  naming the findings argument"              grep -qi "findings" "$SB/out"
check "  not the doctrine"                          bash -c '! grep -qi doctrine "$1"' _ "$SB/out"
check "  and no validator ran"                      [ ! -s "$SB/calls" ]
arg_run --findings "$SB/no-such-findings.json" --tree "$SB/repo" --root "$SB/repo" \
  --doctrine "$MISSING_DOCTRINE" --work "$SB/warg2" --model m1
check "a missing --findings file is refused before a missing doctrine" [ "$RC" -ne 0 ]
check "  naming the findings argument"              grep -qi "findings" "$SB/out"
check "  not the doctrine"                          bash -c '! grep -qi doctrine "$1"' _ "$SB/out"
check "  and no validator ran"                      [ ! -s "$SB/calls" ]
arg_run --findings "$SB/f.json" --tree "$SB/not-a-dir" --root "$SB/repo" \
  --doctrine "$MISSING_DOCTRINE" --work "$SB/warg3" --model m1
check "a non-directory --tree is refused before a missing doctrine" [ "$RC" -ne 0 ]
check "  naming the tree argument"                  grep -q -- "--tree" "$SB/out"
check "  not the doctrine"                          bash -c '! grep -qi doctrine "$1"' _ "$SB/out"
check "  and no validator ran"                      [ ! -s "$SB/calls" ]
arg_run --findings "$SB/f.json" --tree "$SB/repo" --root "$SB/repo" \
  --doctrine "$MISSING_DOCTRINE" --work "$SB/warg4" --model m1
check "valid arguments, missing doctrine: still a doctrine error" [ "$RC" -ne 0 ]
check "  naming the doctrine"                       grep -qi "doctrine" "$SB/out"
check "  and no validator ran"                      [ ! -s "$SB/calls" ]

echo "finding ids are file names"
claims '../../x' > "$SB/f.json"
run --model m1
check "an id that climbs out of the work dir is refused" [ "$RC" -ne 0 ]
check "  with a message about the id"                   grep -qi "id" "$SB/out"
check "  and nothing was written above the work dir"    [ ! -e "$SB/x.json" ] && [ ! -e "$SB/../x.json" ]
check "  nor was the validator called"                  [ -z "$(calls)" ]
claims 'a/b' > "$SB/f.json"; run --model m1
check "a slash in an id is refused"                     [ "$RC" -ne 0 ]
claims '.hidden' > "$SB/f.json"; run --model m1
check "a leading dot is refused"                        [ "$RC" -ne 0 ]
claims 'anthropic.c01-F1' > "$SB/f.json"; run --model m1
check "a namespaced id is accepted"                     [ "$RC" -eq 0 ]

echo "agy per-model quota fallback"
claims F1 > "$SB/f.json"
export PR_REVIEW_REFUTER_FALLBACK="m2 m3"
STUB_QUOTA_MODELS=m1 run --model m1
check "first model out of quota: exits 0"           [ "$RC" = 0 ]
check "  falls back to the next model"              [ "$(calls)" = "m1 m2" ]
check "  verdict comes from it"                     [ "$(verdict F1 verdict)" = REFUTED ]
check "  verdict records the model that ran"        [ "$(verdict F1 model)" = m2 ]

STUB_QUOTA_MODELS="m1 m2 m3" run --model m1
check "every model out of quota: still exits 0"     [ "$RC" = 0 ]
check "  tries each once, no same-model retry"      [ "$(calls)" = "m1 m2 m3" ]
check "  claim comes back ERROR"                    [ "$(verdict F1 verdict)" = ERROR ]
check "  reason says quota"                         grep -q quota "$W/verdicts/F1.json"

STUB_FAIL=1 run --model m1
check "non-quota failure: one retry, same model"    [ "$(calls)" = "m1 m1" ]
check "  no fallback, claim is ERROR"               [ "$(verdict F1 verdict)" = ERROR ]

STUB_AGY_NOISE=1 run --model m1
check "agy exits 0 with quota wording on stderr: not out of quota, same model retried" [ "$(calls)" = "m1 m1" ]
check "  the link is not marked spent"              [ ! -e "$W/exhausted/agy:m1" ]

run --model m1
check "no failure: one call"                        [ "$(calls)" = m1 ]
check "  verdict records the model"                 [ "$(verdict F1 model)" = m1 ]

claims F1 F2 > "$SB/f.json"
STUB_QUOTA_MODELS=m1 run --model m1
check "a dead model is skipped by later claims"     [ "$(calls)" = "m1 m2 m2" ]

claims F1 > "$SB/f.json"
export PR_REVIEW_REFUTER_FALLBACK=m1
STUB_QUOTA_MODELS=m1 run --model m1
check "fallback list overlapping --model: no rerun" [ "$(calls)" = m1 ]

unset PR_REVIEW_REFUTER_FALLBACK
STUB_QUOTA_MODELS=m1 run --model m1
check "default fallback is claude-opus-4-6-thinking" [ "$(calls)" = "m1 claude-opus-4-6-thinking" ]

echo "a timeout is retried like any other failure"
OLL="--transport ollama --model glm-x"
claims F1 > "$SB/f.json"
STUB_CLAUDE_SLEEP_ONCE=3 run $OLL --timeout 1
check "claude call past the ceiling is retried"     [ "$(calls)" = "claude claude" ]
check "  the verdict on the retry is used"          [ "$(verdict F1 verdict)" = REFUTED ]
STUB_CLAUDE_SLEEP=3 run $OLL --timeout 1
check "a call that always times out: two tries"     [ "$(calls)" = "claude claude" ]
check "  claim is ERROR"                            [ "$(verdict F1 verdict)" = ERROR ]
export PR_REVIEW_REFUTER_FALLBACK="m2"
claims F1 > "$SB/f.json"
STUB_AGY_SLEEP=2 run --model m1 --timeout 1
check "agy that always outlives its ceiling: two tries, like any failure" [ "$(calls)" = "m1 m1" ]
check "  claim is ERROR"                            [ "$(verdict F1 verdict)" = ERROR ]
STUB_FAIL=1 run --model m1 --timeout 1
check "a fast non-timeout failure is retried too"   [ "$(calls)" = "m1 m1" ]
unset PR_REVIEW_REFUTER_FALLBACK

echo "PR_REVIEW_AGY_TIMEOUT is a deprecated alias of PR_REVIEW_REFUTE_TIMEOUT"
claims F1 > "$SB/f.json"
PR_REVIEW_AGY_TIMEOUT=1 STUB_CLAUDE_SLEEP=3 run $OLL
check "the old name still sets the ceiling: two timed-out tries" [ "$(calls)" = "claude claude" ]
check "  claim is ERROR"                            [ "$(verdict F1 verdict)" = ERROR ]
PR_REVIEW_REFUTE_TIMEOUT=10 PR_REVIEW_AGY_TIMEOUT=1 STUB_CLAUDE_SLEEP=2 run $OLL
check "the new name wins over the old one"          [ "$(verdict F1 verdict)" = REFUTED ]

echo "duplicate claims are checked once"
specs "F1 a.dart 1 same" "F2 a.dart 3 same" > "$SB/f.json"
run --model m1
check "same file, claim, lines within 3: one call"  [ "$(calls)" = m1 ]
check "  the first id has its verdict"              [ "$(verdict F1 verdict)" = REFUTED ]
check "  the duplicate has one too, under its id"   [ "$(verdict F2 id)" = F2 ]
check "  and the same verdict"                      [ "$(verdict F2 verdict)" = REFUTED ]
specs "F1 a.dart 1 same" "F2 a.dart 5 same" > "$SB/f.json"
run --model m1
check "lines more than 3 apart: both checked"      [ "$(calls)" = "m1 m1" ]
specs "F1 a.dart 1 same" "F2 b.dart 1 same" > "$SB/f.json"
run --model m1
check "different file: both checked"               [ "$(calls)" = "m1 m1" ]
specs "F1 a.dart 1 same" "F2 a.dart 1 other" > "$SB/f.json"
run --model m1
check "different claim: both checked"              [ "$(calls)" = "m1 m1" ]
specs "anthropic.c01-F1 a.dart 1 same" "agy.c01-F1 a.dart 1 same" > "$SB/f.json"
run --model m1
check "different finder family: both checked"      [ "$(calls)" = "m1 m1" ]
# A string "line" used to make the dedup's subtraction exit 5, killing refute after stage 1.
specs 'F1 a.dart 1 same' 'F2 a.dart "nope" same' > "$SB/f.json"
run --model m1
check "a non-numeric line does not abort refute"    [ "$RC" -eq 0 ]
check "  the numeric claim still gets a verdict"    [ "$(verdict F1 verdict)" = REFUTED ]
check "  and so does the one with the string line"  [ "$(verdict F2 verdict)" = REFUTED ]
specs "F1 a.dart 1 same" "F2 a.dart 3 same" "F3 a.dart 5 same" > "$SB/f.json"
run --model m1
check "compared to the representative, not a chain" [ "$(calls)" = "m1 m1" ]
check "  F3 has its own verdict"                    [ "$(verdict F3 id)" = F3 ]

echo "cross refutation when the primary is unavailable"
export PR_REVIEW_GEMINI_MODEL=gemini-x PR_REVIEW_REFUTER_FALLBACK="claude-opus-x"
OLL="--transport ollama --model glm-x"
claims anthropic.c01-F1 > "$SB/f.json"
run $OLL --cross
check "primary healthy: only it runs"               [ "$(calls)" = claude ]
check "  verdict records the primary"               [ "$(verdict anthropic.c01-F1 model)" = glm-x ]

STUB_CLAUDE_STATUS=403 run $OLL --cross
check "opus finding, glm 403: gemini refutes it"    [ "$(calls)" = "claude gemini-x" ]
check "  verdict records the cross model"           [ "$(verdict anthropic.c01-F1 model)" = gemini-x ]

claims anthropic.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=401 run $OLL --cross
check "glm signed out (401): moves to the next link, like a 403" [ "$(calls)" = "claude gemini-x" ]

claims anthropic.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=402 run $OLL --cross
check "glm unpaid (402): moves to the next link too" [ "$(calls)" = "claude gemini-x" ]

claims agy.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=403 run $OLL --cross
check "gemini finding, glm 403: opus refutes it"    [ "$(calls)" = "claude claude-opus-x" ]

claims anthropic.c01-F1 anthropic.c01-F2 > "$SB/f.json"
STUB_CLAUDE_STATUS=403 run $OLL --cross
check "a dead primary is skipped by later claims"   [ "$(calls)" = "claude gemini-x gemini-x" ]

claims anthropic.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=403 STUB_QUOTA_MODELS=gemini-x run $OLL --cross
check "cross model also dead: finding stays ERROR"  [ "$(verdict anthropic.c01-F1 verdict)" = ERROR ]
check "  never falls to its own family"             [ "$(calls)" = "claude gemini-x" ]

claims c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=403 run $OLL --cross
check "unprefixed id: every agy model is eligible"  [ "$(calls)" = "claude gemini-x" ]

claims anthropic.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=403 run $OLL
check "without --cross a dead primary is ERROR"     [ "$(verdict anthropic.c01-F1 verdict)" = ERROR ]
check "  one call, no retry, no agy call"           [ "$(calls)" = claude ]

STUB_CLAUDE_STATUS=500 run $OLL --cross
check "non-auth failure: retried, no cross"         [ "$(calls)" = "claude claude" ]
unset PR_REVIEW_REFUTER_FALLBACK
unset PR_REVIEW_GEMINI_MODEL PR_REVIEW_REFUTER_FALLBACK

echo "anthropic transport"
export PR_REVIEW_GEMINI_MODEL=gemini-x PR_REVIEW_REFUTER_FALLBACK=""
ANT="--transport anthropic --model claude-x"
claims agy.c01-F1 > "$SB/f.json"
STUB_ENV_LOG="$SB/env" run $ANT
check "a claude refuter runs on claude"             [ "$(calls)" = claude ]
check "  verdict records it"                        [ "$(verdict agy.c01-F1 model)" = claude-x ]
check "  a spec with no @effort runs at --effort medium" [ "$(cat "$SB/calls.models")" = claude-x@medium ]
check "  on the login: no endpoint, no SIMPLE, no ollama key" [ "$(cat "$SB/env")" = "base= simple= ollama=" ]

STUB_CLAUDE_STATUS=429 STUB_CLAUDE_RESULT="You've hit your session limit · resets 5pm" run $ANT
check "a session limit: claim is ERROR"             [ "$(verdict agy.c01-F1 verdict)" = ERROR ]
check "  after one call, no retry"                  [ "$(calls)" = claude ]
check "  reason says quota"                         grep -q quota "$W/verdicts/agy.c01-F1.json"

STUB_CLAUDE_STATUS=null STUB_CLAUDE_RESULT="You've hit your weekly limit · resets 5pm" run $ANT
check "the limit's wording with a reset time is enough" [ "$(calls)" = claude ]

claims anthropic.c01-F1 > "$SB/f.json"
run $ANT --cross
check "--cross never asks claude about a claude finding" [ "$(calls)" = gemini-x ]

claims agy.c01-F1 > "$SB/f.json"
STUB_CLAUDE_STATUS=429 run $ANT --cross
check "claude spent, agy finding: never gemini"     [ "$(calls)" = claude ]
unset PR_REVIEW_GEMINI_MODEL PR_REVIEW_REFUTER_FALLBACK

echo "config file"
claims anthropic.c01-F1 > "$SB/f.json"
printf 'OLLAMA_API_KEY=from-config\n' > "$SB/config.env"; chmod 600 "$SB/config.env"
( unset OLLAMA_API_KEY; REVIEW_SKILLS_CONFIG="$SB/config.env" STUB_TOKEN_LOG="$SB/token" run $OLL; exit "$RC" )
check "the ollama key can come from the config file" [ "$?" = 0 ]
check "  and reaches the transport"                 [ "$(cat "$SB/token" 2>/dev/null)" = from-config ]

echo "refuter chain: agy, then ollama, then claude"
unset PR_REVIEW_GEMINI_MODEL PR_REVIEW_REFUTER_FALLBACK
CH="agy:g1 ollama:glm-x anthropic:opus-x@medium"
claims F1 > "$SB/f.json"
run --chain "$CH"
check "healthy head: only agy runs"                 [ "$(calls)" = g1 ]
STUB_QUOTA_MODELS=g1 run --chain "$CH"
check "agy out of quota: ollama refutes next"       [ "$(calls)" = "g1 claude" ]
check "  through glm, not opus"                     [ "$(cat "$SB/calls.models")" = glm-x ]
check "  verdict records glm"                       [ "$(verdict F1 model)" = glm-x ]
STUB_QUOTA_MODELS=g1 STUB_CLAUDE_QUOTA_MODELS=glm-x run --chain "$CH"
check "agy and ollama out: claude opus at medium"   [ "$(cat "$SB/calls.models" | tr '\n' ' ')" = "glm-x opus-x@medium " ]
check "  verdict records opus"                      [ "$(verdict F1 model)" = opus-x ]
STUB_QUOTA_MODELS=g1 STUB_CLAUDE_QUOTA_MODELS="glm-x opus-x" run --chain "$CH"
check "every link out of quota: claim is ERROR"     [ "$(verdict F1 verdict)" = ERROR ]
claims F1 F2 > "$SB/f.json"
STUB_QUOTA_MODELS=g1 run --chain "$CH"
check "a spent link is skipped by later claims"     [ "$(calls)" = "g1 claude claude" ]
PR_REVIEW_REFUTER_CHAIN="$CH" STUB_QUOTA_MODELS=g1 run
check "PR_REVIEW_REFUTER_CHAIN is the same chain"   [ "$(cat "$SB/calls.models" | tr '\n' ' ')" = "glm-x glm-x " ]
# ollama_env copies $MODEL into the small/fast tiers. In chain mode the global MODEL is empty,
# so the entry's model must be handed to the wrapper or a gemini id would 404 nested calls.
rm -f "$SB/fast"
STUB_FAST_LOG="$SB/fast" run --chain "ollama:glm-5.3-flash"
check "an ollama chain entry pins its own model for nested calls" \
  [ "$(cat "$SB/fast" 2>/dev/null)" = glm-5.3-flash ]

( unset OLLAMA_API_KEY; claims F1 > "$SB/f.json"; STUB_QUOTA_MODELS=g1 run --chain "$CH"; exit "$RC" )
check "chain without an ollama key drops that link" [ "$?" = 0 ]
unset OLLAMA_API_KEY; STUB_QUOTA_MODELS=g1 run --chain "$CH"; export OLLAMA_API_KEY=stub
check "  and moves from agy straight to opus"       [ "$(cat "$SB/calls.models")" = opus-x@medium ]

echo "refuter chain: malformed input is refused before any call"
refused() { [ "$RC" -ne 0 ] && grep -q "$1" "$SB/out"; }
claims F1 > "$SB/f.json"
for flag in --findings --tree --root --work --jobs --transport --model --chain --burden --timeout; do
  : > "$SB/calls"
  STUB_CALLS="$SB/calls" "$HERE/refute" "$flag" > "$SB/out" 2>&1; RC=$?
  check "$flag with no value fails naming the flag" refused "refute: $flag needs a value"
done
for bad in "agy:" ":m" "agy" "bogus:m" "agy:g1 ollama:" "agy:g1 :m"; do
  run --chain "$bad"
  check "chain entry set '$bad' is refused before any call" refused "refuter chain entry"
  check "  and no call was made" [ -z "$(calls)" ]
done
# Scenario: The refuter is given only the doctrine it acts on
echo "The refuter is given only the doctrine it acts on"
claims F1 > "$SB/f.json"
run --doctrine "$DOCTRINE" --model m1
P="$W/claims/F1.prompt"
check "the prompt carries the Evidence standard section" grep -q "DOCTRINE-EVIDENCE" "$P"
check "  and the Severity section"                  grep -q "DOCTRINE-SEVERITY" "$P"
check "  and the Checks section"                    grep -q "DOCTRINE-CHECKS" "$P"
check "  not the Delivery section"                  bash -c '! grep -q DOCTRINE-DELIVERY "$1"' _ "$P"
check "  nor the Response protocol section"         bash -c '! grep -q DOCTRINE-RESPONSE "$1"' _ "$P"
check "  the doctrine block follows the claim"      awk '/^## The claim/{c=NR} /^## Doctrine/{d=NR} END{exit !(c && d && c < d)}' "$P"
check "  and the prompt asks for a lens"            grep -q 'Record the check that decided the verdict in `lens`' "$P"

# Scenario: The refuter fails closed without a doctrine
echo "The refuter fails closed without a doctrine"
claims F1 > "$SB/f.json"
run --doctrine "$SB/no-such-doctrine.md" --model m1
check "a missing doctrine exits non-zero"           [ "$RC" -ne 0 ]
check "  with a one-line remedy"                    grep -qi "doctrine" "$SB/out"
check "  and the validator was never called"        [ -z "$(calls)" ]

# Scenario: A verdict records the lens and the evidence
echo "A verdict records the lens and the evidence"
claims F1 > "$SB/f.json"
STUB_VERDICT=CONFIRMED STUB_LENS=test-bite \
  STUB_EVIDENCE="mutation: changed the arm to throw; suite still green" \
  run --doctrine "$DOCTRINE" --model m1
check "the stubbed verdict is CONFIRMED"            [ "$(verdict F1 verdict)" = CONFIRMED ]
check "  lens survives normalisation"               [ "$(verdict F1 lens)" = test-bite ]
check "  the mutation evidence survives"            grep -q "suite still green" "$W/verdicts/F1.json"
claims F1 > "$SB/f.json"
STUB_VERDICT=CONFIRMED STUB_LENS=docs \
  STUB_EVIDENCE="README.md:3 still describes the old flag" \
  run --doctrine "$DOCTRINE" --model m1
check "a docs-drift citation is CONFIRMED with lens docs" [ "$(verdict F1 lens)" = docs ]
check "  and its citation is kept"                  grep -q "README.md:3" "$W/verdicts/F1.json"
claims F1 > "$SB/f.json"
run --doctrine "$DOCTRINE" --model m1
check "a verdict without lens stays valid"          [ "$(verdict F1 lens)" = null ]
check "  and the schema does not require it"        bash -c '! jq -e ".required | index(\"lens\")" "$1" >/dev/null' _ "$HERE/verdict.schema.json"

echo "refute --lens: the engine's evidence classes"
claims F1 > "$SB/f.json"
unset PR_REVIEW_STYLE   # the golden is the unstyled prompt, whatever the caller's environment holds
run
if [ -n "${GOLDEN_CAPTURE:-}" ]; then cp "$W/refute.prompt" "$HERE/fixtures/golden-refute-template.prompt"; ok "R1: captured golden"; fi
check "R1: without --lens refute.prompt is byte-identical to the golden" \
  cmp -s "$W/refute.prompt" "$HERE/fixtures/golden-refute-template.prompt"
check "R1:   and holds no placeholder or class text" bash -c '! grep -qE "__LENS__|Evidence classes" "$0"' "$W/refute.prompt"
run --lens
check "R2: --lens succeeds" [ "$RC" = 0 ]
check "R2:   the class block appears once" bash -c '[ "$(grep -c "^## Evidence classes$" "$0")" = 1 ]' "$W/refute.prompt"
check "R2:   the placeholder is gone" bash -c '! grep -q "__LENS__" "$0"' "$W/refute.prompt"
check "R2:   everything else (the burden text included) is unchanged" bash -c \
  'sed "/^## Evidence classes\$/,/^\$/d" "$0" | cmp -s - "$1"' "$W/refute.prompt" "$HERE/fixtures/golden-refute-template.prompt"

echo "refute --style: a name, resolved only inside styles/"
for bad in '../README' 'a/b' 'Bad' '-x' "$(printf 'architect\n1d')" "$(printf 'architect\nw %s/style-sentinel' "$SB")"; do
  run --style "$bad"
  check "S1: --style '$(printf '%s' "$bad" | tr '\n' '~')' is refused" [ "$RC" = 1 ]
  check "S1:   with the name rule in the message" grep -q 'invalid style name' "$SB/out"
done
check "S1: the sed command in a name was never run" [ ! -e "$SB/style-sentinel" ]
run --style architect
check "S2: a real style still runs" [ "$RC" = 0 ]
check "S2:   and its checklist is in the prompt" grep -q 'No second public path' "$W/refute.prompt"
check "S2:   and a blank line separates it from the next paragraph" bash -c 'grep -B1 "^Record the check" "$1" | head -1 | grep -q "^$"' _ "$W/refute.prompt"

# S3: an empty value is no value, and never falls back to the environment's style
run --style ''
check "S3: --style '' is refused" [ "$RC" = 1 ]
check "S3:   saying the value is empty" grep -q 'not empty' "$SB/out"
PR_REVIEW_STYLE=architect run --style ''
check "S3: --style '' does not fall back to PR_REVIEW_STYLE" [ "$RC" = 1 ]

# A scratch copy of the engine (prompts, lenses, styles) that the next cases may break.
CP="$SB/cp"; mkdir -p "$CP/skills/pr-review"; ln -s "$HERE/../../lib" "$CP/lib"
for f in refute refute.prompt agy-quota.sh burden finding-id.jq lens styles verdict.schema.json; do cp -R "$HERE/$f" "$CP/skills/pr-review/$f"; done
crun() { # crun args... -- refute from the scratch copy
  W="$SB/w.$RANDOM"; : > "$SB/calls"; : > "$SB/calls.models"
  STUB_CALLS="$SB/calls" "$CP/skills/pr-review/refute" --findings "$SB/f.json" --tree "$SB/repo" --root "$SB/repo" \
    --work "$W" --jobs 1 "$@" > "$SB/out" 2>&1
  RC=$?; }
ln -s architect.md "$CP/skills/pr-review/styles/linked.md"
crun --style linked
check "S4: a style file that is a symlink is refused" [ "$RC" = 1 ]
check "S4:   saying it is not a regular file" grep -q 'regular file' "$SB/out"
mkdir -p "$CP/skills/pr-review/styles/dir.md"
crun --style dir
check "S4: a directory named like a style is refused" [ "$RC" = 1 ]
rm -f "$CP/skills/pr-review/lens/refuter.txt"
crun --lens
check "S5: --lens with an unreadable class file stops the run" [ "$RC" = 1 ]
check "S5:   saying which file" grep -q 'refuter.txt' "$SB/out"
check "S5:   and no validator was called" [ ! -s "$SB/calls" ]

[ "$fail" = 0 ] && echo "all passed" || { echo FAILURES; cat "$SB/out"; }
exit "$fail"
