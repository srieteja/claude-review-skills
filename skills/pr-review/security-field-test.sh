#!/usr/bin/env bash
# A finding's `security` flag, from the finder to merged.json: peer-review softens nothing it
# can't see is false, so the flag must be asked for and must survive every stage. Both models are
# an `agy` shim, over test-fixture.sh's local repo and gh stub.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
D="$(mktemp -d "${TMPDIR:-/tmp}/security-field-test.XXXXXX")"; trap 'rm -rf "$D"' EXIT INT TERM
export REVIEW_SKILLS_CONFIG=/nonexistent/review-skills-config REVIEW_SKILLS_MODELS=manual TMPDIR="$D" \
       PR_REVIEW_DIR="$D/reviews" REVIEW_SKILLS_LOCK_DIR="$D/locks" STUB_LOG="$D"
. "$HERE/test-fixture.sh"
fixture_doctrine "$D/SOUL.md"
fixture_repo "$D/fixture"
fail=0
check() { desc="$1"; shift; if "$@" >/dev/null 2>&1; then printf '  \033[32m✓\033[0m %s\n' "$desc"
          else printf '  \033[31m✗\033[0m %s\n' "$desc"; fail=1; fi; }

mkdir "$D/bin"
cat > "$D/bin/agy" <<'STUB'
#!/usr/bin/env bash
p=""
for a; do case "$a" in -p=*) p="${a#-p=}" ;; esac; done
case "$*" in
  *findings.schema.json*)
    printf '%s\n' "$p" > "$STUB_LOG/finder-prompt"
    echo '{"structured_output":{"read":["packages/widgets/lib/src/alpha.dart"],"checked":[],"findings":[
      {"id":"F1","file":"packages/widgets/lib/src/alpha.dart","line":3,"severity":"low","security":true,"claim":"one","mechanism":"m","repro":"r"},
      {"id":"F2","file":"packages/widgets/lib/src/alpha.dart","line":9,"severity":"low","security":false,"claim":"two","mechanism":"m","repro":"r"}]}}' ;;
  *) id="$(printf '%s\n' "$p" | sed -n 's/.*"id"[: ]*"\([^"]*\)".*/\1/p' | head -n 1)"
     printf '{"structured_output":{"id":"%s","verdict":"CONFIRMED","evidence":"a.dart:1","reason":"stub"}}\n' "$id" ;;
esac
STUB
chmod +x "$D/bin/agy"
run() {
  rc=0; ( cd "$FIXTURE_ROOT" && PATH="$D/bin:$D/fixture/gh:$PATH" PR_REVIEW_FINDERS=agy:gemini-4-hydrogen-high \
    PR_REVIEW_REFUTER=agy:gemini-4-hydrogen-high "$HERE/pr-review.sh" 7 --no-brief "$@" ) > "$D/log" 2>&1 || rc=$?
}
merged() { jq -e "$1" "$D/reviews/alice/widgets/7/merged.json"; }

echo "the finder is asked for it"
finding='.properties.findings.items'
check "the schema requires a boolean"              jq -e "$finding | .properties.security.type == \"boolean\" and (.required | index(\"security\"))" "$HERE/findings.schema.json"
run
check "the prompt shows it"                        grep -qF '"security":true|false' "$D/finder-prompt"
check "  and says when it's true"                  grep -q '^security: true' "$D/finder-prompt"

echo "what it answers reaches merged.json"
check "the review finished"                        [ "$rc" = 0 ]
check "true stays true"                            merged '[.[] | select(.claim == "one")] | length > 0 and all(.security == true)'
check "false stays false"                          merged '[.[] | select(.claim == "two")] | length > 0 and all(.security == false)'

echo "findings from before the field"
echo '{"findings":[{"id":"F1","file":"packages/widgets/lib/src/alpha.dart","line":3,"severity":"low","claim":"old","mechanism":"m","repro":"r"}]}' > "$D/old.json"
run --findings "$D/old.json"
check "still load"                                 [ "$rc" = 0 ]
check "  with the flag missing, not false"         merged 'length == 1 and .[0].claim == "old" and .[0].v.verdict == "CONFIRMED" and (.[0] | has("security") | not)'

[ "$fail" = 0 ] && echo "all passed" || { tail -n 5 "$D/log"; echo "FAILURES"; exit 1; }
