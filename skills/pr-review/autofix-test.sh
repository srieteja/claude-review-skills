#!/usr/bin/env bash
# autofix.sh -- guards, the test gate, the prepare/ship split, resuming a half-finished ship,
# the reviewer request, and the unattended unset-env path. gh, claude and dart are
# stubbed; origin is a local bare repo, so the real `git push` runs and nothing leaves this
# machine.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$(mktemp -d "${TMPDIR:-/tmp}/autofix-test.XXXXXX")"
SB="$(cd "$SB" && pwd -P)"             # macOS TMPDIR ends in '/'; paths compared below are normalized
trap '[ -n "${KEEP:-}" ] || rm -rf "$SB"' EXIT
export TMPDIR="$SB"                    # autofix.sh's mktemp work dirs land in the sandbox
fail=0; n=0
. "$HERE/test-lib.sh"
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=1; }
check() { desc="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }

mkdir -p "$SB/bin"
cat > "$SB/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG/gh"
case "$1 $2" in
  "repo view") echo "$STUB_REPO" ;;
  "pr view")   echo "$STUB_PRVIEW" ;;
  "pr list")   [ -z "${STUB_EXISTING:-}" ] || echo "$STUB_EXISTING" ;;
  "pr create")
    [ "${STUB_CREATE_RC:-0}" = 0 ] || exit "$STUB_CREATE_RC"
    pwd >> "$STUB_LOG/gh.cwd"
    while [ $# -gt 0 ]; do
      case "$1" in
        --title) printf '%s' "$2" > "$STUB_LOG/title"; shift ;;
        --body-file) cp "$2" "$STUB_LOG/body"; shift ;;
      esac; shift
    done
    echo "https://github.com/$STUB_REPO/pull/99" ;;
  "pr edit")   exit "${STUB_EDIT_RC:-0}" ;;
  "api user")  echo "$STUB_ME" ;;
  "api repos/"*) echo "$STUB_BLAME" ;;   # a commit's GitHub author: who last touched a line
  *) echo "gh stub: unhandled: $*" >&2; exit 64 ;;
esac
STUB
cat > "$SB/bin/claude" <<'STUB'
#!/usr/bin/env bash
# One line per call; the flags, the prompt and where it ran are kept for the checks.
echo call >> "$STUB_LOG/claude"
printf 'api_key=%s\nauth=%s\nbase=%s\ncfg=%s\n' \
  "${ANTHROPIC_API_KEY:-}" "${ANTHROPIC_AUTH_TOKEN:-}" "${ANTHROPIC_BASE_URL:-}" "${CLAUDE_CONFIG_DIR:-}" \
  > "$STUB_LOG/claude.env"
[ -z "${ANTHROPIC_BASE_URL:-}" ] || { echo "$ANTHROPIC_BASE_URL $ANTHROPIC_AUTH_TOKEN $*" >> "$STUB_LOG/ollama"; }
printf '%s\n' "$@" > "$STUB_LOG/claude.args"
pwd > "$STUB_LOG/claude.cwd"; git rev-parse HEAD > "$STUB_LOG/claude.head"
git remote > "$STUB_LOG/claude.remotes"
while [ $# -gt 0 ]; do case "$1" in -p) printf '%s\n' "$2" > "$STUB_LOG/task.md"; shift ;; esac; shift; done
[ "${STUB_CLAUDE_RC:-0}" = 0 ] || exit "$STUB_CLAUDE_RC"
[ -n "${STUB_NOOP:-}" ] || git apply "$STUB_PATCH"
[ -z "${STUB_CLAUDE_SH:-}" ] || sh -c "$STUB_CLAUDE_SH"
if [ -n "${STUB_COMMIT:-}" ]; then
  git add -A; git -c user.name=x -c user.email=x@example.com commit -qm wip
  git branch -f fix/pr7-review-findings   # refs in its tree must never reach your clone
fi
# What its own `dart pub get` leaves: neither is part of the fix.
: > pkg/pubspec.lock; mkdir -p pkg/.dart_tool; echo x > pkg/.dart_tool/cache
out="${STUB_CLAUDE_OUT:-}"; [ -z "${ANTHROPIC_BASE_URL:-}" ] || out="${STUB_OLLAMA_OUT:-}"
[ -z "$out" ] || { printf '%s\n' "$out"; exit 0; }
printf '{"type":"result","subtype":"%s","is_error":%s,"result":"done"}\n' \
  "${STUB_SUBTYPE:-success}" "${STUB_IS_ERROR:-false}"
STUB
# flutter: `pub get` leaves what dart's does; `test` is logged apart from dart's, so a case can
# tell which runner gated a package. STUB_DART_RC fails either runner.
cat > "$SB/bin/flutter" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG/flutter"
if [ "$1 $2" = "pub get" ]; then : > pubspec.lock; mkdir -p .dart_tool; fi
if [ "$1" = test ]; then pwd >> "$STUB_LOG/flutter.cwd"; exit "${STUB_DART_RC:-0}"; fi
exit 0
STUB
chmod +x "$SB/bin/flutter"
cat > "$SB/bin/dart" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG/dart"
# pub get leaves what the real one does: a lockfile and .dart_tool/, neither part of the fix.
if [ "$1 $2" = "pub get" ]; then : > pubspec.lock; mkdir -p .dart_tool; fi
# fix --apply --code=<c>...: clears the marker lines for the codes named that start fix_
if [ "$1 $2" = "fix --apply" ]; then
  echo "$PWD $(git rev-parse HEAD)" >> "$STUB_LOG/fix.cwd"
  for a in "$@"; do
    case "$a" in --code=fix_*) for f in lib/*.dart; do grep -vxE "(lint|info):${a#--code=}" "$f" > "$f.t" || true; mv "$f.t" "$f"; done ;; esac
  done
  exit 0
fi
if [ "$1" = test ]; then pwd >> "$STUB_LOG/dart.cwd"; [ -z "${STUB_DART_STDIN:-}" ] || cat >/dev/null; exit "${STUB_DART_RC:-0}"; fi
# analyze: --format=machine lines, paths absolute like the real one. STUB_ANALYZE_OLD is in
# every tree; STUB_ANALYZE_NEW only in the gate's patched one (.../tree/...).
# Each lint:<code> line in lib/*.dart is a warning, each info:<code> an info.
if [ "$1" = analyze ]; then
  echo "$PWD $(git rev-parse HEAD)" >> "$STUB_LOG/analyze.cwd"
  issues="${STUB_ANALYZE_OLD:-}"; case "$PWD" in */tree/*) issues="$issues ${STUB_ANALYZE_NEW:-}" ;; esac
  for i in $issues; do
    echo "INFO|HINT|deprecated_member_use|$PWD/test/$i.dart|$RANDOM|3|4|'$i' is deprecated."
  done
  for f in lib/*.dart; do
    [ -f "$f" ] || continue
    sed -n 's/^lint:\(.*\)/WARNING|LINT|\1/p; s/^info:\(.*\)/INFO|LINT|\1/p' "$f" \
      | while IFS='|' read -r sev type code; do echo "$sev|$type|$code|$PWD/$f|1|1|1|$code here."; done
  done
  exit "${STUB_ANALYZE_RC:-0}"
fi
STUB
chmod +x "$SB/bin/"*
# pr_gate.py, stubbed for ship: logs the call, passes unless STUB_GATE_RC says otherwise. Nothing
# here reads a real stamp; the point is that ship consults it, on the gate tree and its commit.
cat > "$SB/bin/pr_gate.py" <<'STUB'
#!/usr/bin/env python3
import os, sys
log = os.environ.get("STUB_LOG")
if log:
    with open(os.path.join(log, "pr_gate"), "a") as f:
        f.write(" ".join(sys.argv[1:]) + "\n")
# The real tool prints rows and summaries to stdout; autofix must keep them off its STATUS protocol.
step = sys.argv[1]
if step == "lint":
    print("SE-1: pass  `f.py:1` looked")
    print("lint: pass")
if step == "review":
    print("PR gate review of repo @ deadbeef\n  se: pass\n  sec: pass")
if step == "check":
    print("PR gate: ok")
if os.environ.get("STUB_REVIEW_RC") == "1" and step == "review":
    sys.stderr.write("se-gate: fail (SE-2) in review\n")
    sys.exit(1)
if os.environ.get("STUB_CHECK_RC") == "1" and step == "check":
    sys.stderr.write("se-gate: fail (SE-2) on the check\n")
    sys.exit(1)
if os.environ.get("STUB_GATE_RC", "0") != "0":
    sys.stderr.write("se-gate: fail (SE-2)\n")
    sys.exit(int(os.environ["STUB_GATE_RC"]))
sys.exit(0)
STUB
chmod +x "$SB/bin/pr_gate.py"
export PATH="$SB/bin:$PATH" REVIEW_SKILLS_CONFIG="$SB/no-config"

prlist() {  # prlist <number>:<state>... -- gh pr list --json url,state, in that order
  local out="" p
  for p in "$@"; do out="$out${out:+,}{\"url\":\"https://github.com/acme/widgets/pull/${p%%:*}\",\"state\":\"${p#*:}\"}"; done
  echo "[$out]"
}
prview() {  # prview <isCrossRepository> <headRefOid> [state] [file] -- alice's PR from feature-x into main, changing <file>
  printf '{"headRefName":"feature-x","baseRefName":"main","author":{"login":"alice"},"headRefOid":"%s","state":"%s","isCrossRepository":%s,"files":[{"path":"%s"}]}' \
    "$2" "${3:-OPEN}" "$1" "${4:-pkg/lib/a.dart}"
}

# A fresh case: a one-package Dart repo at $SHA, its bare origin at remotes/acme/widgets.git,
# a review store with one CONFIRMED and one UNVERIFIABLE finding, and every stub knob reset.
# Flags add to it: `workspace` a root pubspec.yaml, as a pub workspace has; `twopkg` a second
# package, pkg2; `ci` a workflow under .github/; `live` tests/live, a pack that needs a live rig.
setup() {
  n=$((n + 1)); C="$SB/case$n"
  mkdir -p "$C/remotes/acme" "$C/out" "$C/log" "$C/repo/pkg/lib"
  git init -q -b main "$C/repo"
  git -C "$C/repo" config user.name tester; git -C "$C/repo" config user.email tester@example.com
  printf 'name: pkg\n' > "$C/repo/pkg/pubspec.yaml"
  mkdir -p "$C/repo/pkg/test"; printf 'void main() {}\n' > "$C/repo/pkg/test/a_test.dart"
  case " $* " in *" workspace "*) printf 'name: root\nworkspace: [pkg]\n' > "$C/repo/pubspec.yaml" ;; esac
  case " $* " in *" twopkg "*) mkdir -p "$C/repo/pkg2/test"; printf 'name: pkg2\n' > "$C/repo/pkg2/pubspec.yaml"
                               printf 'void main() {}\n' > "$C/repo/pkg2/test/a_test.dart" ;; esac
  case " $* " in *" live "*) mkdir -p "$C/repo/tests/live/test"; printf 'name: live\n' > "$C/repo/tests/live/pubspec.yaml"
                             printf 'void main() {}\n' > "$C/repo/tests/live/test/a_test.dart" ;; esac
  case " $* " in *" flutterpkg "*) mkdir -p "$C/repo/fpkg/lib" "$C/repo/fpkg/test"
                             printf 'name: fpkg\ndependencies:\n  flutter:\n    sdk: flutter\ndev_dependencies:\n  flutter_test:\n    sdk: flutter\n' > "$C/repo/fpkg/pubspec.yaml"
                             printf 'void main() {}\n' > "$C/repo/fpkg/test/a_test.dart"; printf 'old\n' > "$C/repo/fpkg/lib/a.dart" ;; esac
  case " $* " in *" ci "*) mkdir -p "$C/repo/.github/workflows"; printf 'on: push\n' > "$C/repo/.github/workflows/ci.yaml" ;; esac
  printf 'old\n' > "$C/repo/pkg/lib/a.dart"
  git -C "$C/repo" add -A; git -C "$C/repo" commit -qm init
  git clone -q --bare "$C/repo" "$C/remotes/acme/widgets.git"
  git -C "$C/repo" remote add origin "$C/remotes/acme/widgets.git"
  SHA="$(git -C "$C/repo" rev-parse HEAD)"; FB="fix/pr7-review-findings-${SHA:0:12}"
  GT="$C/work/.gate-tree/7-${SHA:0:12}"; mkdir -p "$C/work"
  printf 'new\n' > "$C/repo/pkg/lib/a.dart"
  git -C "$C/repo" diff > "$C/fix.patch"; git -C "$C/repo" checkout -q -- .
  cat > "$C/out/merged.json" <<'JSON'
[{"id":"anthropic.c01-F1","file":"pkg/lib/a.dart","line":1,"claim":"Old value leaks past the reset. A second reset() returns it.",
  "mechanism":"reset() returns before clearing the cache","repro":"call reset twice","v":{"verdict":"CONFIRMED"}},
 {"id":"agy.c01-F1","file":"pkg/lib/a.dart","line":1,"claim":"Possibly racy under isolates",
  "mechanism":"unclear","repro":"none","v":{"verdict":"UNVERIFIABLE"}}]
JSON
  printf '{"url":"https://github.com/acme/widgets/pull/7","headRefOid":"%s"}' "$SHA" > "$C/out/meta.json"
  FROZEN="$C/out/autofix"
  export STUB_LOG="$C/log" STUB_PATCH="$C/fix.patch" STUB_REPO=acme/widgets STUB_EXISTING="" \
         STUB_ME=me STUB_BLAME=bob STUB_EDIT_RC=0 STUB_DART_RC=0 STUB_ANALYZE_RC=0 STUB_ANALYZE_OLD="" STUB_ANALYZE_NEW="" STUB_CLAUDE_RC=0 STUB_CREATE_RC=0 STUB_DART_STDIN="" STUB_GATE_RC=0 STUB_CHECK_RC=0 STUB_REVIEW_RC=0 \
         STUB_PRVIEW="$(prview false "$SHA")" STUB_NOOP="" STUB_COMMIT="" STUB_IS_ERROR=false STUB_SUBTYPE=success STUB_CLAUDE_SH="" STUB_CLAUDE_OUT="" STUB_OLLAMA_OUT="" \
         PR_GATE_PY="$SB/bin/pr_gate.py" PR_GATE_ROOT="$C/work" AUTOFIX_GATE_TREE_DIR="$C/work/.gate-tree"
  unset OLLAMA_API_KEY AUTOFIX_IMPLEMENTERS AUTOFIX_OLLAMA_MODEL AUTOFIX_DEFER_FALLBACK AUTOFIX_LINT_LEVEL AUTOFIX_MODE AUTOFIX_FROZEN AUTOFIX_REVIEWER AUTOFIX_LANE AUTOFIX_TRUNK_REVIEWER AUTOFIX_DRY_RUN AUTOFIX_MODEL AUTOFIX_EFFORT AUTOFIX_BUDGET AUTOFIX_CLAUDE AUTOFIX_ANALYZE_ONLY
  # Hermetic: the standards the implementer is told about are fixtures, not the host's ~/work.
  mkdir -p "$C/std"; printf 'SE-1 one concern\n' > "$C/std/SE.md"; printf 'SEC-1 identity\n' > "$C/std/SECURITY.md"
  export AUTOFIX_STANDARDS="$C/std/SE.md $C/std/SECURITY.md"
  REFS_BEFORE="$(refs)"
}
# patch [--no-fix] <file>... -- the implementer's patch adds each <file>, alongside the a.dart
# fix unless --no-fix
patch() {
  local fix=1; [ "$1" != --no-fix ] || { fix=0; shift; }
  [ "$fix" = 0 ] || printf 'new\n' > "$C/repo/pkg/lib/a.dart"
  for f in "$@"; do mkdir -p "$(dirname "$C/repo/$f")"; echo added > "$C/repo/$f"; git -C "$C/repo" add -N "$f"; done
  git -C "$C/repo" diff > "$C/fix.patch"
  git -C "$C/repo" reset -q; git -C "$C/repo" checkout -q -- .; git -C "$C/repo" clean -qfd
}
# patch_mv <from> <to> -- the implementer's patch is a plain move, which git writes as a rename
patch_mv() {
  mkdir -p "$(dirname "$C/repo/$2")"; git -C "$C/repo" mv "$1" "$2"
  git -C "$C/repo" diff --cached > "$C/fix.patch"; git -C "$C/repo" reset -q --hard
}
# occupy_fix_branch [content]... -- someone else's commits on top of $SHA, one per content
# of pkg/lib/a.dart (default: one, "theirs"), already on origin's fix branch
occupy_fix_branch() {
  git -C "$C/repo" checkout -q -b other
  for c in "${@:-theirs}"; do echo "$c" > "$C/repo/pkg/lib/a.dart"; git -C "$C/repo" commit -qam "$c"; done
  git -C "$C/repo" push -q origin other:refs/heads/$FB
  git -C "$C/repo" checkout -q main; git -C "$C/repo" branch -qD other
}
# trunk_commit <line>... -- origin's main moves on by a commit, from wherever it is, that sets
# pkg/lib/b.dart -- a file the fix leaves alone -- to the lines; $TRUNK is its tip. Local main
# stays at the reviewed head.
trunk_commit() {
  git -C "$C/repo" fetch -q origin main; git -C "$C/repo" checkout -q --detach FETCH_HEAD
  printf '%s\n' "$@" > "$C/repo/pkg/lib/b.dart"; git -C "$C/repo" add -A
  git -C "$C/repo" commit -q --allow-empty -m trunk; git -C "$C/repo" push -q origin HEAD:main
  TRUNK="$(git -C "$C/repo" rev-parse HEAD)"; git -C "$C/repo" checkout -q main; REFS_BEFORE="$(refs)"
}
# trunk_ahead -- trunk_commit, and $FB becomes the trunk lane's branch
trunk_ahead() { trunk_commit more; FB="fix/pr7-preexisting-${SHA:0:12}"; }
# trunk_lint <line>... -- trunk_commit (lint:<code> a warning, info:<code> an info; dart fix
# clears fix_* ones), and $FB becomes the lint lane's branch
trunk_lint() { trunk_commit "$@"; FB="fix/pr7-lint-${SHA:0:12}"; }
# route <label> -- every finding routed <label>, as pr-review.sh's route step writes it
route() { jq --arg r "$1" 'map(.route = $r)' "$C/out/merged.json" > "$C/m" && mv "$C/m" "$C/out/merged.json"; }
run_pr() {  # run_pr <pr> [sha] -- autofix.sh with an explicit PR; sets rc, captures stdout/stderr
  rc=0
  ( cd "$C/repo" && "$HERE/autofix.sh" "$1" "${2:-$SHA}" "$C/repo" "$C/out" ) >"$C/stdout" 2>"$C/stderr" || rc=$?
}
run() { run_pr 7 "${1:-$SHA}"; }  # run [sha] -- autofix.sh for PR #7 against this case
# rerun [sha] -- run, committing at another time. Two runs in the same second build
# byte-identical commits, so a "resumed" push would be a no-op and pass without the resume.
rerun() { GIT_AUTHOR_DATE=2001-01-01T00:00:00Z GIT_COMMITTER_DATE=2001-01-01T00:00:00Z run "$@"; }
rc_is()   { [ "$rc" = "$1" ]; }
said()    { grep -qxF -- "$1" "$C/stdout"; }                 # an exact STATUS=/REVIEWER= line
stdout_protocol() { [ -z "$(grep -Ev '^[A-Z]+=|^$' "$C/stdout")" ]; }   # only STATUS/REVIEWER/IMPLEMENTER lines
stdout_lacks() { ! grep -qF -- "$1" "$C/stdout"; }
logged()  { [ -f "$C/log/$1" ] && grep -qF -- "$2" "$C/log/$1"; }
gate_logged() { [ -f "$C/log/pr_gate" ] && grep -qF -- "check $(cat "$FROZEN/gatetree") $(cat "$FROZEN/gatesha")" "$C/log/pr_gate"; }
gate_notes() { sed -n 's/.*--notes \([^ ]*\).*/\1/p' "$C/log/pr_gate" | tail -n 1; }   # the NOTES the last gate call used
notes_have() { [ -s "$(gate_notes)" ] && grep -qF -- "$1" "$(gate_notes)"; }
never()   { ! logged "$@"; }
absent()  { ! grep -qE -- "$2" "$1" 2>/dev/null; }
calls()   { if [ -f "$C/log/$1" ]; then wc -l < "$C/log/$1" | tr -d ' '; else echo 0; fi; }
pushed()  { git --git-dir="$C/remotes/acme/widgets.git" rev-parse -q --verify refs/heads/$FB; }
unpushed() { ! pushed; }
no_headings() { ! grep -q '^#' "$C/log/body"; }
body_leads_with() { [ "$(head -n 1 "$C/log/body")" = "$1" ]; }
pushed_file_is() { [ "$(git --git-dir="$C/remotes/acme/widgets.git" show $FB:pkg/lib/a.dart)" = "$1" ]; }
pushed_has()   { git --git-dir="$C/remotes/acme/widgets.git" cat-file -e "$FB:$1"; }
remote_tip()   { git --git-dir="$C/remotes/acme/widgets.git" rev-parse $FB; }
commit_msg()   { git --git-dir="$C/remotes/acme/widgets.git" log -1 --format=%B $FB; }
subject_is()   { [ "$(commit_msg | head -n 1)" = "$1" ]; }
commit_lacks() { ! commit_msg | grep -qiF -- "$1"; }
no_local_branch() { ! git -C "$C/repo" rev-parse -q --verify refs/heads/$FB; }
# arg <flag> -- the value claude was given for <flag>
arg()     { grep -A1 -xF -- "$1" "$C/log/claude.args" | sed -n 2p; }
has_arg() { grep -qxF -- "$1" "$C/log/claude.args"; }
refs()    { git -C "$C/repo" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags refs/stash; }   # local refs, not origin's mirror
refs_untouched() { [ "$(refs)" = "$REFS_BEFORE" ]; }
impl_gone() { [ ! -e "$(cat "$C/log/claude.cwd")" ]; }
ran_in_own_tree() { case "$(cat "$C/log/claude.cwd")" in "$C/repo"|"$C/repo"/*) return 1 ;; esac; }
only_tested_in() { [ -s "$C/log/dart.cwd" ] && ! grep -qv -- "$1\$" "$C/log/dart.cwd"; }
pushed_lacks() { ! git --git-dir="$C/remotes/acme/widgets.git" cat-file -e "$FB:$1"; }
URL=https://github.com/acme/widgets/pull/99

echo "default path (what an unattended caller runs)"
setup; run
check "exits 0"                                rc_is 0
check "reports the opened PR"                  said "STATUS=opened:$URL"
check "self-gates: lint, review, then check"   [ "$(awk '{print $1}' "$C/log/pr_gate" | paste -sd, -)" = "lint,review,check" ]
check "  on the gate tree, at its commit"      grep -qF -- "check $GT $(git -C "$GT" rev-parse HEAD)" "$C/log/pr_gate"
check "writes gate notes naming the PR"        notes_have "#7"
check "  the reviewed SHA"                     notes_have "$SHA"
check "  the implementer"                      notes_have "claude-opus-5-5"
check "  the findings fixed"                   notes_have "anthropic.c01-F1 (pkg/lib/a.dart:1)"
check "  the tested package and mode"          notes_have '`pkg`: tests'
check "  and no pre-decided verdict"           notes_have "No gate verdict is pre-decided"
check "pushes the gated commit"                [ "$(remote_tip)" = "$(git -C "$GT" rev-parse HEAD)" ]
check "opens the PR from the gate tree"        grep -qx "$GT" "$C/log/gh.cwd"
check "stdout is only the STATUS protocol"     stdout_protocol
check "  no SE rows"                           stdout_lacks "SE-"
check "  no lint summary"                      stdout_lacks "lint:"
check "  no review summary"                    stdout_lacks "PR gate review of"
check "implements via claude once"                [ "$(calls claude)" = 1 ]
check "pushes the fix branch"                  pushed
check "pushed tree carries the fix"            pushed_file_is new
check "opens against the reviewed head branch" logged gh "--base feature-x --head $FB"
check "no reviewer request without AUTOFIX_REVIEWER" never gh "pr edit"
check "freezes nothing"                        [ ! -e "$FROZEN" ]
check "task carries the CONFIRMED finding"     logged task.md "Old value leaks past the reset"
check "task omits the UNVERIFIABLE finding"    never task.md "Possibly racy"
check "task carries the standards, inlined"       logged task.md "=== SE.md ==="
check "  and SECURITY.md"                          logged task.md "=== SECURITY.md ==="
check "body is one bullet per finding"          logged body "- \`pkg/lib/a.dart:1\` — Old value leaks past the reset."
check "  carrying only the claim's first sentence" never body "A second reset()"
check "  and leaving the mechanism to the review"  never body "reset() returns before clearing the cache"
check "body omits the UNVERIFIABLE finding"    never body "Possibly racy"
check "body leads with what the fix does"       body_leads_with "Follow-ups from review:"
check "  not what review prompted it"           never body "what review of"
check "body has no headings"                   no_headings
check "body has no Claude Code footer"         never body "Generated with"
check "commit subject is neutral"                 subject_is "fix: review findings from #7"
check "  and names no finding"                   never title "Old value"
check "commit carries no finding detail"        commit_lacks "A second reset()"
check "  nor the mechanism"                     commit_lacks "reset() returns before clearing the cache"
check "commit has no AI co-author"             commit_lacks co-authored
check "commits only the patch, not pub get's lockfile" pushed_lacks pkg/pubspec.lock
check "  nor .dart_tool/"                       pushed_lacks pkg/.dart_tool/cache
check "leaves no fix branch in your clone"     no_local_branch
check "relays the implementer"                 said "IMPLEMENTER=claude-opus-5-5"
check "implements in a tree of its own"        ran_in_own_tree
check "  at the reviewed SHA"                  [ "$(cat "$C/log/claude.head")" = "$SHA" ]
check "  and removes it"                       impl_gone
check "defaults to claude-opus-5-5"            [ "$(arg --model)" = claude-opus-5-5 ]
check "  at medium effort"                     [ "$(arg --effort)" = medium ]
check "  under the \$8 runaway guard"           [ "$(arg --max-budget-usd)" = 8.00 ]
check "accepts edits, unattended"              [ "$(arg --permission-mode)" = acceptEdits ]
check "  keeps your settings and MCP out"      has_arg --strict-mcp-config
check "  may run dart test"                    has_arg "Bash(dart test:*)"
check "  and pub get"                          has_arg "Bash(dart pub get:*)"
check "  flutter test, for a Flutter package"  has_arg "Bash(flutter test:*)"
check "  and flutter pub get"                  has_arg "Bash(flutter pub get:*)"
check "  but not all of dart"                  sh -c "! grep -qxF 'Bash(dart:*)' '$C/log/claude.args'"
check "  in a clone with no remote to push to" [ ! -s "$C/log/claude.remotes" ]
check "  but no other shell"                   sh -c "! grep -qxE 'Bash|Bash\\((git|\\*).*' '$C/log/claude.args'"
check "prompt says it runs unattended"         logged task.md "unattended"

echo "one-shot self-gate"
setup; export STUB_GATE_RC=1; run
check "lint fails: exits 1"                    rc_is 1
check "  prints the gate's reason"             grep -qF "SE-2" "$C/stderr"
check "  stops before review and check"        [ "$(wc -l < "$C/log/pr_gate" | tr -d ' ')" = 1 ]
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export STUB_REVIEW_RC=1; run
check "review fails: exits 1"                  rc_is 1
check "  the reason reaches stderr"            grep -qF "SE-2" "$C/stderr"
check "  stdout is only the STATUS protocol"   stdout_protocol
check "  no SE rows"                           stdout_lacks "SE-"
check "  no review summary"                    stdout_lacks "PR gate review of"
check "  ran lint first"                       [ "$(awk '{print $1}' "$C/log/pr_gate" | paste -sd, -)" = "lint,review" ]
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export STUB_CHECK_RC=1; run
check "check fails: exits 1"                   rc_is 1
check "  prints the gate's reason"             grep -qF "SE-2" "$C/stderr"
check "  ran lint and review first"            [ "$(awk '{print $1}' "$C/log/pr_gate" | paste -sd, -)" = "lint,review,check" ]
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; jq '. + [.[0] | .id = "anthropic.c02-F1" | .claim = "Stale cache on boot."]' \
  "$C/out/merged.json" > "$C/m" && mv "$C/m" "$C/out/merged.json"; run
check "several findings: the title is the same neutral one"  subject_is "fix: review findings from #7"
check "  and the body lists the second"          logged body "Stale cache on boot."

setup; export AUTOFIX_MODEL=claude-sonnet-5-5 AUTOFIX_EFFORT=medium AUTOFIX_BUDGET=4; run
check "AUTOFIX_MODEL picks the model"          [ "$(arg --model)" = claude-sonnet-5-5 ]
check "  and is what it relays"                said "IMPLEMENTER=claude-sonnet-5-5"
check "AUTOFIX_EFFORT picks the effort"        [ "$(arg --effort)" = medium ]
check "AUTOFIX_BUDGET caps the spend"          [ "$(arg --max-budget-usd)" = 4 ]
setup; printf 'AUTOFIX_MODEL=claude-haiku-5-5\n' > "$SB/config.env"; chmod 600 "$SB/config.env"; REVIEW_SKILLS_CONFIG="$SB/config.env" run
check "AUTOFIX_MODEL can come from the config file"              [ "$(arg --model)" = claude-haiku-5-5 ]

setup; export AUTOFIX_BUDGET=none; run
check "AUTOFIX_BUDGET=none uncaps it"          sh -c "! grep -qxF -- --max-budget-usd '$C/log/claude.args'"

setup; mkdir -p "$SB/alt"; cp "$SB/bin/claude" "$SB/alt/my-claude"; export AUTOFIX_CLAUDE="$SB/alt/my-claude"; run
check "AUTOFIX_CLAUDE swaps the implementer"   said "STATUS=opened:$URL"

# The claude implementer can run Bash, so it gets the same mirror contract as every other
# anthropic call: exported routing/keys are stripped, and REVIEW_CLAUDE_CONFIG_DIR arrives
# as CLAUDE_CONFIG_DIR. Without anthropic_env all three reach the child.
echo "implementer environment — the claude child gets the mirror contract"
setup; mkdir -p "$SB/cfgdir"
export ANTHROPIC_API_KEY=sk-test-secret ANTHROPIC_AUTH_TOKEN=token-test-secret \
       ANTHROPIC_BASE_URL=https://evil.example REVIEW_CLAUDE_CONFIG_DIR="$SB/cfgdir"; run
check "the implementer still runs on the login"  rc_is 0
check "  no exported ANTHROPIC_API_KEY reaches it"  absent "$C/log/claude.env" '^api_key=.'
check "  nor ANTHROPIC_AUTH_TOKEN"                  absent "$C/log/claude.env" '^auth=.'
check "  nor ANTHROPIC_BASE_URL"                    absent "$C/log/claude.env" '^base=.'
check "  REVIEW_CLAUDE_CONFIG_DIR arrives as CLAUDE_CONFIG_DIR" \
  grep -qx "cfg=$SB/cfgdir" "$C/log/claude.env"
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL REVIEW_CLAUDE_CONFIG_DIR

echo "implementer"
setup; export STUB_CLAUDE_RC=1; run
check "claude fails: exits 1"                  rc_is 1
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export STUB_IS_ERROR=true STUB_SUBTYPE=error_max_budget_usd; run
check "claude exits 0 but reports an error: exits 1" rc_is 1
check "  even with a patch on disk"            unpushed
check "  says why"                             grep -qF error_max_budget_usd "$C/stderr"

# B140: an account's rate limit is the account's, not the PR's -- defer, never fail. The transcript
# is the shape the CLI writes: a rejected rate_limit_event, then a 429 result.
RESET=$(( $(date +%s) + 7200 ))
LIMIT_RESULT='{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"result":"hit your session limit"}'
setup; export STUB_CLAUDE_OUT="[{\"type\":\"rate_limit_event\",\"rate_limit_info\":{\"status\":\"rejected\",\"rateLimitType\":\"seven_day\",\"resetsAt\":$((RESET + 9999)),\"unifiedWindows\":{\"five_hour\":{\"status\":\"allowed\",\"resetsAt\":$((RESET - 1))},\"seven_day\":{\"status\":\"rejected\",\"resetsAt\":$RESET}}}},$LIMIT_RESULT]"; run
check "claude hits its rate limit: exits 75"   rc_is 75
check "  says it deferred"                     said "STATUS=deferred"
check "  resumes at the rejected window's reset, plus a minute" said "RESUME_AT=$((RESET + 60))"
check "  names the limit, not 'exit 1'"        grep -qi "rate limit" "$C/stderr"
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export STUB_CLAUDE_OUT="[$LIMIT_RESULT]" AUTOFIX_DEFER_FALLBACK=1000; run
check "a limit with no reset time: exits 75"   rc_is 75
check "  resumes after the flat fallback"      sh -c "t=\$(sed -n 's/^RESUME_AT=//p' '$C/stdout'); [ \$((t - \$(date +%s))) -ge 900 ] && [ \$((t - \$(date +%s))) -le 1100 ]"

# A CLI build that names the reset only in words: "resets 9:20pm (UTC)", no date, so a time
# already past today is tomorrow's.
T=$(( $(date +%s) + 7200 ))
WORDS="{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"api_error_status\":429,\"result\":\"You've hit your 5-hour limit · resets $(clock "$T") (UTC)\"}"
setup; export STUB_CLAUDE_OUT="$WORDS" AUTOFIX_DEFER_FALLBACK=1000; run
check "a limit that names its reset in words: exits 75" rc_is 75
check "  resumes at that time, plus a minute"  said "RESUME_AT=$(( T - T % 60 + 60 ))"
T=$(( $(date +%s) - 7200 ))
WORDS="${WORDS//resets *(UTC)/resets $(clock "$T") (UTC)}"
setup; export STUB_CLAUDE_OUT="$WORDS" AUTOFIX_DEFER_FALLBACK=1000; run
check "  a time already past today is tomorrow's" said "RESUME_AT=$(( T - T % 60 + 86400 + 60 ))"

# Fallback: a limited claude hands the same task to the next implementer.
setup; export STUB_CLAUDE_OUT="[$LIMIT_RESULT]" OLLAMA_API_KEY=k-oll; run
check "claude limited, ollama key set: ollama implements, exits 0" rc_is 0
check "  claude ran first, then ollama"          sh -c "[ \$(wc -l < '$C/log/claude') = 2 ] && [ -s '$C/log/ollama' ]"
check "  ollama is reached over ollama.com with its own key" grep -q '^https://ollama.com k-oll ' "$C/log/ollama"
check "  with the default ollama model"          grep -qx "glm-5.3" "$C/log/claude.args"
check "  IMPLEMENTER names ollama and its model"    grep -q "IMPLEMENTER=ollama:glm-5.3" "$C/stdout"
check "  and the PR opened"                      grep -q "^STATUS=opened:" "$C/stdout"
check "  no deferral"                            sh -c "! grep -q '^STATUS=deferred' '$C/stdout'"

setup; export STUB_CLAUDE_OUT="[$LIMIT_RESULT]" STUB_OLLAMA_OUT="[$LIMIT_RESULT]" OLLAMA_API_KEY=k-oll; run
check "every implementer limited: exits 75"    rc_is 75
check "  both were tried"                       sh -c "[ \$(wc -l < '$C/log/claude') = 2 ]"
check "  says it deferred"                      said "STATUS=deferred"
check "  never pushes"                          unpushed

setup; export STUB_CLAUDE_OUT="[$LIMIT_RESULT]" OLLAMA_API_KEY=k-oll AUTOFIX_IMPLEMENTERS="claude agy"; run
check "an implementer it cannot drive (agy) is skipped: exits 75" rc_is 75
check "  and says so"                           grep -q "agy skipped" "$C/stderr"

setup; export STUB_CLAUDE_OUT='[{"type":"result","subtype":"success","is_error":true,"result":"boom"}]' OLLAMA_API_KEY=k-oll; run
check "a non-limit error does not fall through to ollama" sh -c "[ ! -e '$C/log/ollama' ]"

setup; export STUB_CLAUDE_OUT='[{"type":"result","subtype":"success","is_error":true,"result":"boom"}]'; run
check "an error that is not a limit still exits 1" rc_is 1
check "  and does not defer"                   sh -c "! grep -q '^STATUS=deferred' '$C/stdout'"

# A signed-out or unauthorised implementer is not a limit: it never defers the run.
AUTH401='{"type":"result","subtype":"success","is_error":true,"api_error_status":401,"result":"Invalid API key"}'
AUTH403='{"type":"result","subtype":"success","is_error":true,"api_error_status":403,"result":"Forbidden"}'
setup; export STUB_CLAUDE_OUT="[$AUTH401]"; run
check "the only implementer is not signed in (401): exits 1, not 75" rc_is 1
check "  does not defer"                       sh -c "! grep -q '^STATUS=deferred' '$C/stdout' && ! grep -q '^RESUME_AT=' '$C/stdout'"
check "  says it is not signed in"             grep -qi "not signed in" "$C/stderr"
setup; export STUB_CLAUDE_OUT="[$AUTH403]"; run
check "  a 403 fails the same way"             rc_is 1
AUTH402='{"type":"result","subtype":"success","is_error":true,"api_error_status":402,"result":"Payment required"}'
setup; export STUB_CLAUDE_OUT="[$AUTH402]"; run
check "  a 402 (unpaid) fails the same way, never 75" rc_is 1
setup; export STUB_CLAUDE_OUT="[$AUTH401]" OLLAMA_API_KEY=k-oll; run
check "claude signed out, ollama key set: ollama implements, exits 0" rc_is 0
check "  claude ran first, then ollama"        sh -c "[ \$(wc -l < '$C/log/claude') = 2 ] && [ -s '$C/log/ollama' ]"
setup; export STUB_CLAUDE_OUT="[$AUTH401]" STUB_OLLAMA_OUT="[$AUTH403]" OLLAMA_API_KEY=k-oll; run
check "every implementer refused as unauthorised: exits 1, never 75" rc_is 1
check "  no deferral"                          sh -c "! grep -q '^STATUS=deferred' '$C/stdout'"
setup; export STUB_CLAUDE_OUT="[$AUTH401]" STUB_OLLAMA_OUT="[$LIMIT_RESULT]" OLLAMA_API_KEY=k-oll; run
check "one signed out, one limited: defers for the limited one" rc_is 75

setup; export STUB_NOOP=1; run
check "claude changes nothing: exits 1"        rc_is 1
check "  says it made no change"               grep -qi "no change" "$C/stderr"
check "  before the gate"                      [ "$(calls dart)" = 0 ]

setup; export STUB_COMMIT=1; run
check "claude commits its work: still the patch" said "STATUS=opened:$URL"
check "  carrying the fix"                     pushed_file_is new
check "  and its refs never reach your clone"  refs_untouched

setup; SAVED_PATH="$PATH"; mkdir -p "$SB/noclaude"; for b in gh dart flutter; do ln -sf "$SB/bin/$b" "$SB/noclaude/$b"; done
PATH="$SB/noclaude:/usr/bin:/bin"; run; PATH="$SAVED_PATH"
check "no claude on PATH: refused"             rc_is 1
check "  says why"                             grep -qi claude "$C/stderr"
check "  before any work"                      [ ! -e "$C/log/dart" ]

setup; export STUB_PRVIEW="$(prview false deadbeef)"; run
check "head moved since the review: reports stale" said "STATUS=stale"
check "  exits 1"                              rc_is 1
check "  before claude"                           [ "$(calls claude)" = 0 ]
check "  never pushes"                         unpushed

echo "nothing to do"
setup; rm "$C/out/merged.json" "$C/out/meta.json"; run
check "no review record (the review found nothing): exits 0" rc_is 0
check "  reports none"                         said "STATUS=none"
check "  never calls claude"                      [ "$(calls claude)" = 0 ]

setup; printf '{"headRefOid":"0ld0000000000000000000000000000000000000"}' > "$C/out/meta.json"; run
check "record is an earlier review's, of another head: exits 0" rc_is 0
check "  reports none"                         said "STATUS=none"
check "  never re-files its findings"          [ "$(calls claude)" = 0 ]
check "  never pushes"                         unpushed

setup; printf '[{"id":"x","file":"f","line":1,"claim":"c","mechanism":"m","repro":"r","v":{"verdict":"REFUTED"}}]' > "$C/out/merged.json"; run
check "no CONFIRMED finding: exits 0"          rc_is 0
check "  reports none"                         said "STATUS=none"
check "  never calls claude"                      [ "$(calls claude)" = 0 ]

setup; export STUB_EXISTING="$(prlist 50:OPEN)"; run
check "fix PR open: exits 0"                   rc_is 0
check "  reports its URL"                      said "STATUS=exists:https://github.com/acme/widgets/pull/50"
check "  never calls claude"                      [ "$(calls claude)" = 0 ]
check "  never pushes"                         unpushed

setup; export STUB_EXISTING="$(prlist 50:CLOSED)"; run
check "fix PR closed unmerged: exists, a human said no" said "STATUS=exists:https://github.com/acme/widgets/pull/50"
check "  never calls claude"                   [ "$(calls claude)" = 0 ]

setup; export STUB_EXISTING="$(prlist 50:MERGED)"; run
check "fix PR for this head merged: exists"    said "STATUS=exists:https://github.com/acme/widgets/pull/50"

echo "fix PRs for earlier heads"
setup; run
check "looks only at this head's fix branch"   logged gh "--head fix/pr7-review-findings-${SHA:0:12} "

setup; git -C "$C/repo" push -q origin "$SHA:refs/heads/fix/pr7-review-findings-0123456789ab"; run
check "an earlier head's fix branch on origin: opens another" said "STATUS=opened:$URL"
check "  on this head's branch"                pushed_file_is new
check "  leaving the earlier one alone"        [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse fix/pr7-review-findings-0123456789ab)" = "$SHA" ]

echo "guards"
setup; export STUB_PRVIEW="$(prview true "$SHA")"; run
check "fork PR: refused"                       rc_is 1
check "  says why"                             grep -qi fork "$C/stderr"
check "  before claude"                           [ "$(calls claude)" = 0 ]
check "  never pushes"                         unpushed

setup; export STUB_REPO=acme/other; run
check "origin is not the PR's repo: refused"   rc_is 1
check "  says why"                             grep -qi origin "$C/stderr"
check "  before claude"                           [ "$(calls claude)" = 0 ]

setup; export STUB_PRVIEW="$(prview false "$SHA" MERGED)"; run
check "merged PR, stacked lane: refused"       rc_is 1
check "  says why"                             grep -qF MERGED "$C/stderr"
check "  and where to go"                      grep -qF "trunk lane" "$C/stderr"
check "  before claude"                           [ "$(calls claude)" = 0 ]

setup; git clone -q --bare "$C/repo" "$C/remotes/acme/elsewhere.git"
git -C "$C/repo" remote set-url --push origin "$C/remotes/acme/elsewhere.git"; run
check "origin pushes to another repo: refused" rc_is 1
check "  before claude"                           [ "$(calls claude)" = 0 ]
check "  nothing pushed there"                 sh -c "! git --git-dir='$C/remotes/acme/elsewhere.git' rev-parse -q --verify $FB"

setup; mkdir -p "$SB/nodart"; for b in gh claude; do ln -sf "$SB/bin/$b" "$SB/nodart/$b"; done
SAVED_PATH="$PATH"; PATH="$SB/nodart:/usr/bin:/bin"; run; PATH="$SAVED_PATH"
check "no dart on PATH: refused"               rc_is 1
check "  says why"                             grep -qi dart "$C/stderr"
check "  before claude"                           [ "$(calls claude)" = 0 ]

echo "test gate"
setup; export STUB_DART_RC=1; run
check "red tests: exits 1"                     rc_is 1
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; patch --no-fix pkg/lib/b.dart; run
check "patch only adds a file: still gated"    logged dart test
check "  and opened"                           said "STATUS=opened:$URL"
check "  with the new file"                    pushed_has pkg/lib/b.dart

setup; patch aa.txt; run
check "a file outside any package (first): refused" rc_is 1
check "  names it"                             grep -qF aa.txt "$C/stderr"
check "  never pushes"                         unpushed

setup; patch zz.txt; run
check "a file outside any package (last): refused" rc_is 1
check "  names it"                             grep -qF zz.txt "$C/stderr"

setup workspace; patch .github/workflows/ci.yaml; run
check "CI config, even under a root pubspec: refused" rc_is 1
check "  names it"                             grep -qF .github/workflows/ci.yaml "$C/stderr"
check "  never pushes"                         unpushed

setup workspace; patch docs/x.md features/y.feature; run
check "docs beside a fix in a workspace: opened" said "STATUS=opened:$URL"
check "  gates only the package with tests"     only_tested_in /pkg
check "  never runs dart test at the root"      [ "$(grep -c . "$C/log/dart.cwd")" = 1 ]

setup workspace; patch --no-fix docs/x.md; run
check "a docs-only patch: opened"              said "STATUS=opened:$URL"
check "  runs no tests"                        never dart test
check "  says nothing was tested"              grep -qF "no Dart package touched" "$C/stderr"

setup workspace; mkdir -p "$C/repo/test"; echo x > "$C/repo/test/local"; patch docs/x.md; run
check "a root test/ only in your clone: root not gated" only_tested_in /pkg

setup workspace; patch tool/x.dart; run
check "Dart outside any tested package: refused" rc_is 1
check "  names it"                             grep -qF tool/x.dart "$C/stderr"
check "  never pushes"                         unpushed

setup workspace; patch analysis_options.yaml; run
check "workspace-wide config: refused"         rc_is 1
check "  names it"                             grep -qF analysis_options.yaml "$C/stderr"

setup workspace; patch pubspec.yaml; run
check "the workspace pubspec: refused"         rc_is 1

setup twopkg; patch_mv pkg/lib/a.dart pkg2/lib/a.dart; run
check "a file moved between packages: both gated" [ "$(grep -c '^test' "$C/log/dart")" = 2 ]

setup workspace ci; patch_mv .github/workflows/ci.yaml tool/ci.yaml; run
check "CI config moved out by a rename: refused" rc_is 1
check "  names the source"                     grep -qF .github/workflows/ci.yaml "$C/stderr"
check "  never pushes"                         unpushed

setup twopkg; patch pkg2/lib/b.dart; export STUB_DART_STDIN=1; run
check "a test that reads stdin: every package still gated" [ "$(grep -c '^test' "$C/log/dart")" = 2 ]

echo "Flutter packages"
setup flutterpkg; patch fpkg/lib/b.dart; run
check "a Flutter package: opened"              said "STATUS=opened:$URL"
check "  gated with flutter test"              logged flutter "test --concurrency=1"
check "  never with dart test"                 sh -c "! grep -q 'fpkg\$' '$C/log/dart.cwd'"
check "  in the Flutter package"               grep -q 'fpkg$' "$C/log/flutter.cwd"
setup flutterpkg; patch fpkg/lib/b.dart; export STUB_DART_RC=1; run
check "a failing flutter test: no PR"          never gh "pr create"
check "  refused"                              rc_is 1
unset STUB_DART_RC
setup; run
check "a plain Dart package: still dart test"  logged dart test
check "  never flutter test"                   never flutter test

echo "live-rig packs"
setup live; patch --no-fix tests/live/test/b_test.dart; run
check "a patch in tests/: opened"              said "STATUS=opened:$URL"
check "  analyzed there"                       grep -qF /tests/live "$C/log/analyze.cwd"
check "  at --fatal-infos"                     logged dart "analyze --fatal-infos --format=machine"
check "  against the pack at the reviewed SHA"  grep -qF "/base/tests/live $SHA" "$C/log/analyze.cwd"
check "  never tested there"                   never dart test
check "  the body names it"                    logged body '`tests/live`'

setup live; patch tests/live/test/b_test.dart; run
check "a fix beside a tests/ change: package tested" only_tested_in /pkg
check "  the pack analyzed"                    [ "$(grep -c /tree/ "$C/log/analyze.cwd")" = 1 ]

setup live; patch --no-fix tests/live/test/b_test.dart; export STUB_ANALYZE_RC=1 STUB_ANALYZE_OLD="old1 old2"; run
check "issues the pack already had: opened"   said "STATUS=opened:$URL"

setup live; patch --no-fix tests/live/test/b_test.dart
export STUB_ANALYZE_RC=1 STUB_ANALYZE_OLD="old1" STUB_ANALYZE_NEW="new1"; run
check "an issue the patch adds: exits 1"       rc_is 1
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"
check "  the log names only the new issue"     sh -c 'grep -q new1 "$1"/gate.*.log && ! grep -q old1 "$1"/gate.*.log' _ "$(sed -n 's/.*(see \(.*\)\/gate\..*/\1/p' "$C/stderr")"

setup live; patch --no-fix tests/live/test/b_test.dart; export STUB_ANALYZE_RC=64; run
check "the analyzer itself fails: exits 1"     rc_is 1
check "  never opens a PR"                     never gh "pr create"

setup live; patch --no-fix tests/live/test/b_test.dart; export AUTOFIX_ANALYZE_ONLY=""; run
check "AUTOFIX_ANALYZE_ONLY empty: tests/ is tested" only_tested_in /tests/live
check "  never only analyzed"                  [ ! -e "$C/log/analyze.cwd" ]
check "  body claims no analyze-only gate"     never body "analyze"

setup live twopkg; patch --no-fix pkg2/lib/b.dart; export AUTOFIX_ANALYZE_ONLY="pkg2 nomatch/*"; run
check "AUTOFIX_ANALYZE_ONLY names its own packages" grep -qF /pkg2 "$C/log/analyze.cwd"
check "  never tested there"                   never dart test

setup; run
check "prompt names the analyze-only packages" logged task.md "tests/*"
setup; export AUTOFIX_ANALYZE_ONLY=""; run
check "  and none when it's empty"             never task.md "dart analyze"

echo "prepare"
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
check "exits 0"                                rc_is 0
check "reports prepared"                       said "STATUS=prepared"
check "freezes the patch"                      cmp -s "$FROZEN/fix.patch" "$C/fix.patch"
check "freezes the reviewed SHA"               [ "$(cat "$FROZEN/sha")" = "$SHA" ]
check "freezes the title"                      [ -s "$FROZEN/title" ]
check "freezes the body"                       grep -qF "Old value leaks past the reset." "$FROZEN/body.md"
check "freezes the gate tree's path"           [ -s "$FROZEN/gatetree" ]
check "  which is a checkout under the gate root" [ -d "$(cat "$FROZEN/gatetree")" ]
check "freezes a full gate sha"                grep -qE '^[0-9a-f]{40}$' "$FROZEN/gatesha"
check "  which is the gate tree's HEAD"        [ "$(git -C "$(cat "$FROZEN/gatetree")" rev-parse HEAD)" = "$(cat "$FROZEN/gatesha")" ]
check "  the gate tree carries the fix"        [ "$(git -C "$(cat "$FROZEN/gatetree")" show HEAD:pkg/lib/a.dart)" = new ]
check "prints the GATE brief"                  grep -q '^GATE repo=' "$C/stderr"
check "  with the gate head"                   [ "$(sed -n 's/^GATE head=//p' "$C/stderr")" = "$(cat "$FROZEN/gatesha")" ]
check "  BODY and NOTES paths"                 sh -c "grep -q '^GATE BODY=' '$C/stderr' && grep -q '^GATE NOTES=' '$C/stderr'"
check "  the base branch"                      grep -qx "GATE base=feature-x" "$C/stderr"
check "  and the two next commands"            [ "$(grep -c '^GATE next: .*pr_gate.py .*' "$C/stderr")" = 2 ]
check "never runs the gate itself"             [ ! -e "$C/log/pr_gate" ]
check "runs the test gate"                     logged dart test
check "  one test file at a time, as CI does"  logged dart "test --concurrency=1"
check "never pushes"                           unpushed
check "never opens a PR"                       never gh "pr create"

echo "gate tree guard"
# The gate tree is deleted and rebuilt; a bad dir or name must be refused before the rm touches anything.
setup; mkdir -p "$C/work/.gate-tree"; : > "$C/work/.gate-tree/sentinel"
export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_GATE_TREE_DIR=""; run
check "an empty gate tree dir: refused"        rc_is 1
check "  says why"                             grep -qF "AUTOFIX_GATE_TREE_DIR is empty" "$C/stderr"
check "  nothing deleted"                      [ -e "$C/work/.gate-tree/sentinel" ]

setup; mkdir -p "$C/work/.gate-tree"; : > "$C/work/.gate-tree/sentinel"
export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_GATE_TREE_DIR="/"; run
check "gate tree dir /: refused"               rc_is 1
check "  nothing deleted"                      [ -e "$C/work/.gate-tree/sentinel" ]

setup; mkdir -p "$C/outside"; : > "$C/outside/sentinel"
export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_GATE_TREE_DIR="$C/outside"; run
check "outside the gate root: refused"         rc_is 1
check "  says why"                             grep -qF "outside the gate root" "$C/stderr"
check "  nothing deleted"                      [ -e "$C/outside/sentinel" ]

setup; mkdir -p "$C/work/.gate-tree"; : > "$C/work/.gate-tree/sentinel"
export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run_pr 7x "$SHA"
check "a non-numeric PR: refused"              rc_is 1
check "  says why"                             grep -qF "PR number" "$C/stderr"
check "  nothing deleted"                      [ -e "$C/work/.gate-tree/sentinel" ]

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" STUB_PRVIEW="$(prview false deadbeef)"; run
check "head moved since the review: refused"   rc_is 1
check "  reports stale"                        said "STATUS=stale"
check "  before claude"                           [ "$(calls claude)" = 0 ]

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_MODEL=claude-sonnet-5-5; run
check "relays the implementer"                 said "IMPLEMENTER=claude-sonnet-5-5"
check "  freezes it for ship"                  [ "$(cat "$FROZEN/model")" = claude-sonnet-5-5 ]

echo "ship"
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_MODEL=claude-sonnet-5-5; run
{ printf '\nEDITED BEFORE SHIPPING\n' >> "$FROZEN/body.md"; } 2>/dev/null || true   # what you approve is what posts
export AUTOFIX_MODE=ship AUTOFIX_MODEL=claude-opus-5-5 STUB_CLAUDE_RC=99; run
check "exits 0"                                rc_is 0
check "reports the opened PR"                  said "STATUS=opened:$URL"
check "never re-runs claude"                   [ "$(calls claude)" = 1 ]
check "relays the frozen implementer, not the env's" said "IMPLEMENTER=claude-sonnet-5-5"
check "frozen patch matches prepare's fingerprint: gate skipped" [ "$(grep -c '^test' "$C/log/dart")" = 1 ]
check "  the stacked body still leads with the fix" body_leads_with "Follow-ups from review:"
check "  and names the PR it stands on, last"  [ "$(tail -n 1 "$C/log/body")" = "Stacked on #7 -- merge into its branch \`feature-x\`, not the default branch." ]
check "pushes the frozen patch"                pushed_file_is new
check "posts the frozen title"                 cmp -s "$C/log/title" "$FROZEN/title"
check "posts the frozen body as edited"        logged body "EDITED BEFORE SHIPPING"
check "the PR gate passed on the gate tree before the push" gate_logged
check "ship stdout is only the STATUS protocol" stdout_protocol

check "commit subject is the frozen title"     subject_is "$(cat "$FROZEN/title")"

# The gate is the only thing between the frozen commit and a public PR: a failing check, a vanished gate
# tree, or a frozen patch that no longer makes the gate tree's tree must stop ship before the push.
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship STUB_GATE_RC=1; run
check "the PR gate fails: exits 1"             rc_is 1
check "  says the gate refused"                grep -qF "PR gate check did not pass" "$C/stderr"
check "  and repeats its reason"               grep -qF "SE-2" "$C/stderr"
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
rm -rf "$(cat "$FROZEN/gatetree")"; export AUTOFIX_MODE=ship; run
check "the gate tree is gone: refused"         rc_is 1
check "  says to re-prepare"                   grep -qF "re-prepare" "$C/stderr"
check "  never pushes"                         unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
sed 's/^+new$/+newer/' "$FROZEN/fix.patch" > "$FROZEN/p" && mv "$FROZEN/p" "$FROZEN/fix.patch"
export AUTOFIX_MODE=ship; run
check "a frozen patch edited after prepare: refused" rc_is 1
check "  before the push"                      unpushed
check "  and names the tree mismatch"          grep -qF "not the gate tree" "$C/stderr"
check "  never opens a PR"                     never gh "pr create"

# No record, or a record for other bytes: ship re-runs the test gate.
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_MODEL=claude-sonnet-5-5; run
rm -f "$FROZEN/gated"; export AUTOFIX_MODE=ship; run
check "no gate record: ship re-runs the test gate" [ "$(grep -c '^test' "$C/log/dart")" = 2 ]
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" AUTOFIX_MODEL=claude-sonnet-5-5; run
echo "v1 0000 other base lane" > "$FROZEN/gated"; export AUTOFIX_MODE=ship; run
check "fingerprint of other bytes: ship re-runs the test gate" [ "$(grep -c '^test' "$C/log/dart")" = 2 ]
check "  and still ships"                      said "STATUS=opened:$URL"

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
printf 'fix: tidy the reset path' > "$FROZEN/title"; rm "$C/out/merged.json" "$C/out/meta.json"
export AUTOFIX_MODE=ship; run
check "review record gone since prepare: ships the frozen files" said "STATUS=opened:$URL"
check "  the pushed commit is the one prepare made" subject_is "fix: review findings from #7"
check "  an edited title still posts as the PR title" [ "$(cat "$C/log/title")" = "fix: tidy the reset path" ]
check "  commit carries no finding text"       commit_lacks "Old value leaks"

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship STUB_PRVIEW="$(prview false deadbeef)"; run
check "head moved since prepare: refused"      rc_is 1
check "  reports stale"                        said "STATUS=stale"
check "  never pushes"                         unpushed

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship STUB_EXISTING="$(prlist 51:OPEN)"; run
check "fix PR appeared since prepare: not opened again" said "STATUS=exists:https://github.com/acme/widgets/pull/51"
check "  never pushes"                         unpushed

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship; run 0000000000000000000000000000000000000000
check "SHA argument differs from the frozen one: refused" rc_is 1
check "  never pushes"                         unpushed

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
printf ' \n' > "$FROZEN/title"; export AUTOFIX_MODE=ship; run
check "a blank frozen title: refused"          rc_is 1
check "  before anything is pushed"            unpushed
check "  never opens a PR"                     never gh "pr create"

setup; export AUTOFIX_MODE=ship AUTOFIX_FROZEN="$FROZEN"; run
check "nothing prepared: refused"              rc_is 1
check "  never pushes"                         unpushed

setup; export AUTOFIX_MODE=ship; run
check "a mode without AUTOFIX_FROZEN: refused" rc_is 1

echo "resuming and refusing"
setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship STUB_CREATE_RC=1; run
check "pr create fails after the push: exits 1" rc_is 1
check "  the branch is on origin"              pushed
check "  no PR reported"                       sh -c "! grep -q '^STATUS=opened' '$C/stdout'"
check "  says to ship again"                   grep -qF "ship again" "$C/stderr"
TIP="$(remote_tip)"; export STUB_CREATE_RC=0; rerun
check "ship again: opens the PR"               said "STATUS=opened:$URL"
check "  on the branch already pushed"         [ "$(remote_tip)" = "$TIP" ]
check "  still one commit on the reviewed head" [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse $FB~1)" = "$SHA" ]

setup; git clone -q --bare "$C/repo" "$C/mirror.git"
git -C "$C/repo" remote set-url origin "$C/mirror.git"
git -C "$C/repo" remote set-url --push origin "$C/remotes/acme/widgets.git"
export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
export AUTOFIX_MODE=ship STUB_CREATE_RC=1; run; TIP="$(remote_tip)"
export STUB_CREATE_RC=0; rerun
check "origin fetches from a mirror: ship again still resumes" said "STATUS=opened:$URL"
check "  on the branch already pushed"         [ "$(remote_tip)" = "$TIP" ]

setup; export STUB_CREATE_RC=1; run
check "pr create fails on the default path: exits 1" rc_is 1
check "  says how to clear the branch, since a re-run re-implements" grep -qF -- "--delete $FB" "$C/stderr"

setup; occupy_fix_branch; TIP="$(remote_tip)"; run
check "fix branch on origin holds other work: refused" rc_is 1
check "  says how to clear it"                 grep -qF -- "--delete $FB" "$C/stderr"
check "  never overwrites it"                  [ "$(remote_tip)" = "$TIP" ]
check "  never opens a PR"                     never gh "pr create"

setup; occupy_fix_branch half new; run
check "fix branch holds this fix's tree on another parent: refused" rc_is 1
check "  never opens a PR"                     never gh "pr create"

setup; git -C "$C/repo" config push.followTags true; git -C "$C/repo" tag -a v9-internal -m internal "$SHA"; run
check "push.followTags on: still opens"        said "STATUS=opened:$URL"
check "  pushes no local tag"                  [ -z "$(git --git-dir="$C/remotes/acme/widgets.git" tag)" ]

echo "public text"
setup; jq '.[0].claim = "Missing @override on reset, cc @alice, _@dave_ and a@b.com" | .[0].mechanism = "see @acme/core"' \
  "$C/out/merged.json" > "$C/m" && mv "$C/m" "$C/out/merged.json"; run
check "an @-word in a claim pings no one"      never body "@override"
check "  nor a handle"                         never body "@alice"
check "  nor one in underscore emphasis"       never body "@dave"
check "  nor a team in the mechanism"          never body "@acme/core"
check "  the words survive"                    logged body "override on reset"
check "  an email address is left alone"       logged body "a@b.com"

echo "trunk lane"
setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk; run
check "OPEN, pre-existing: opens a fix PR"     said "STATUS=opened:$URL"
check "  implemented at trunk's tip"           [ "$(cat "$C/log/claude.head")" = "$TRUNK" ]
check "  told the tree is trunk, not the PR"   logged task.md 'This tree is `main`'
check "  on its own branch"                    pushed
check "  committed on trunk's tip"             [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse "$FB~1")" = "$TRUNK" ]
check "  carries trunk's own changes"          pushed_has pkg/lib/b.dart
check "  opened against trunk"                 logged gh "--base main --head $FB"
check "  asks the PR's author"                 said "REVIEWER=requested:alice"
check "  says it predates the PR"              logged body 'they predate it'
check "  title is neutral"             subject_is "fix: review findings on main from #7"
check "  and names no finding"                 never title "Old value"
check "  leads with what the fix does"         body_leads_with 'Follow-ups on `main` from the review of #7 (they predate it):'
check "  names who last touched the line"      logged body '`pkg/lib/a.dart:1` by `bob`'
check "  without paging them"                  never body "@bob"
check "  never touches the stacked branch"     sh -c "! git --git-dir='$C/remotes/acme/widgets.git' rev-parse -q --verify fix/pr7-review-findings-${SHA:0:12}"

setup; trunk_ahead; export AUTOFIX_LANE=trunk; run
check "OPEN, introduced only: nothing for trunk" said "STATUS=none"
check "  before claude"                        [ "$(calls claude)" = 0 ]

setup; route pre-existing; run
check "stacked lane, pre-existing only: nothing" said "STATUS=none"
check "  before claude"                        [ "$(calls claude)" = 0 ]

setup; jq '. + [.[0] | .id = "anthropic.c02-F1" | .claim = "Stale cache on boot." | .route = "pre-existing"]' \
  "$C/out/merged.json" > "$C/m" && mv "$C/m" "$C/out/merged.json"; run
check "stacked lane, mixed: opens"             said "STATUS=opened:$URL"
check "  the task leaves the pre-existing one out" never task.md "Stale cache"
check "  so does the body"                     never body "Stale cache"

setup; trunk_ahead; export AUTOFIX_LANE=trunk STUB_PRVIEW="$(prview false "$SHA" MERGED)"; run
check "MERGED: every finding goes to trunk"    said "STATUS=opened:$URL"
check "  says the PR merged"                   logged body "which has merged"
check "  leads with what the fix does"         body_leads_with 'Follow-ups on `main` from the review of #7, which has merged:'
check "  the finding is in the body"           logged body "Old value leaks past the reset."

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN" STUB_NOOP=1; run
check "not on trunk: dropped"                  said "STATUS=dropped"
check "  exits 0"                              rc_is 0
check "  freezes nothing"                      [ ! -e "$FROZEN" ]

setup live; trunk_ahead; route pre-existing; patch --no-fix tests/live/test/b_test.dart; export AUTOFIX_LANE=trunk; run
check "trunk lane, live-rig pack: opened"      said "STATUS=opened:$URL"
check "  analyzed against trunk's tip"         grep -qF "/base/tests/live $TRUNK" "$C/log/analyze.cwd"

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk STUB_PRVIEW="$(prview true "$SHA")"; run
check "trunk lane, PR from a fork: opened"     said "STATUS=opened:$URL"

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk STUB_PRVIEW="$(prview false "$SHA" CLOSED)"; run
check "closed unmerged, trunk lane: refused"   rc_is 1
check "  before claude"                        [ "$(calls claude)" = 0 ]

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk STUB_PRVIEW="$(prview false deadbeef)"; run
check "trunk lane, PR head moved: still opens" said "STATUS=opened:$URL"

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk AUTOFIX_TRUNK_REVIEWER=blame; run
check "AUTOFIX_TRUNK_REVIEWER=blame: asks who last touched it" said "REVIEWER=requested:bob"

setup; trunk_ahead; route pre-existing; export AUTOFIX_LANE=trunk AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
check "trunk prepare: freezes its base"        [ "$(cat "$FROZEN/base")" = "main $TRUNK" ]
OLD_TRUNK="$TRUNK"; trunk_ahead; export AUTOFIX_MODE=ship; run
check "  ship opens"                           said "STATUS=opened:$URL"
check "  on the frozen base, not the new tip"  [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse "$FB~1")" = "$OLD_TRUNK" ]

setup; export AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
check "stacked prepare: freezes its base"      [ "$(cat "$FROZEN/base")" = "feature-x $SHA" ]
export AUTOFIX_MODE=ship STUB_PRVIEW="$(prview false "$SHA" MERGED)"; run
check "  merged before ship: retarget"         said "STATUS=retarget"
check "  never pushes"                         unpushed

echo "lint lane"
setup; run
check "off by default: no dart fix"            never dart "fix --apply"

# trunk_lint <line>... -- main moves past the reviewed head with pkg/lib/b.dart holding each
# analyzer marker line (lint:<code> a warning, info:<code> an info; fix_* ones dart fix clears)
setup; trunk_lint lint:fix_unused info:fix_deprecated; export AUTOFIX_LANE=lint STUB_NOOP=1; run
check "AUTOFIX_LANE=lint: opens a fix PR"       said "STATUS=opened:$URL"
check "  dart fix at trunk's tip"              grep -qF " $TRUNK" "$C/log/fix.cwd"
check "  in the package the PR touches"        grep -q '/pkg ' "$C/log/fix.cwd"
check "  dart fix cleared it: claude not run"  [ "$(calls claude)" = 0 ]
check "  IMPLEMENTER says so"                  said "IMPLEMENTER=dart fix"
check "  on its own branch"                    pushed
check "  committed on trunk's tip"             [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse "$FB~1")" = "$TRUNK" ]
check "  the warning is gone"                  sh -c "! git --git-dir='$C/remotes/acme/widgets.git' show $FB:pkg/lib/b.dart | grep -q fix_unused"
check "  the info is left alone by default"    sh -c "git --git-dir='$C/remotes/acme/widgets.git' show $FB:pkg/lib/b.dart | grep -q fix_deprecated"
check "  opened against trunk"                 logged gh "--base main --head $FB"
check "  asks the PR's author"                 said "REVIEWER=requested:alice"
check "  the body names the issue"             logged body 'fix_unused'
check "  title says what it does"              subject_is "chore: clear dart analyze issues on main"
check "  not which PR prompted it"             never title "#7"
check "  and no findings"                      never body "Old value leaks"
check "  gated by the package's tests"         logged dart test

setup; trunk_lint info:fix_deprecated; export AUTOFIX_LANE=lint STUB_NOOP=1; run
check "infos only: nothing to lint"            said "STATUS=none"
check "  exits 0"                              rc_is 0
check "  no dart fix, no claude"               [ "$(calls claude)" = 0 ] && never dart "fix --apply"

setup; trunk_lint info:fix_deprecated; export AUTOFIX_LANE=lint AUTOFIX_LINT_LEVEL=info STUB_NOOP=1; run
check "AUTOFIX_LINT_LEVEL=info: infos too"     said "STATUS=opened:$URL"

setup; trunk_lint lint:fix_unused lint:hard_one; export AUTOFIX_LANE=lint STUB_NOOP=1 \
  STUB_CLAUDE_SH='grep -v hard_one pkg/lib/b.dart > t; mv t pkg/lib/b.dart'; run
check "what dart fix can't: claude clears it"  said "STATUS=opened:$URL"
check "  its task names only what's left"      logged task.md hard_one
check "  not what dart fix cleared"            never task.md fix_unused
check "  IMPLEMENTER is the model"             said "IMPLEMENTER=claude-opus-5-5"

setup; trunk_lint lint:fix_unused lint:hard_one; export AUTOFIX_LANE=lint STUB_NOOP=1; run
check "an issue left standing: no PR"          rc_is 1
check "  never pushes"                         unpushed

setup; trunk_lint lint:hard_one; export AUTOFIX_LANE=lint STUB_NOOP=1 \
  STUB_CLAUDE_SH='printf "" > pkg/lib/b.dart; echo lint:new_one > pkg/lib/c.dart'; run
check "the fix adds an issue: no PR"           rc_is 1
check "  says which"                           grep -qF new_one "$C/stderr"
check "  never pushes"                         unpushed

setup twopkg; trunk_lint lint:fix_unused; export AUTOFIX_LANE=lint STUB_NOOP=1 STUB_PRVIEW="$(prview false "$SHA" OPEN pkg2/lib/x.dart)"; run
check "a package the PR doesn't touch: left alone" said "STATUS=none"

setup; trunk_lint lint:fix_unused; rm "$C/out/merged.json" "$C/out/meta.json"; export AUTOFIX_LANE=lint STUB_NOOP=1; run
check "a clean review (no findings): still lints" said "STATUS=opened:$URL"

setup; trunk_lint lint:fix_unused; export AUTOFIX_LANE=lint STUB_NOOP=1 STUB_PRVIEW="$(prview false "$SHA" MERGED)"; run
check "MERGED: lints trunk"                    said "STATUS=opened:$URL"

setup; trunk_lint lint:fix_unused; export AUTOFIX_LANE=lint STUB_NOOP=1 AUTOFIX_MODE=prepare AUTOFIX_FROZEN="$FROZEN"; run
check "lint prepare: freezes its base"         [ "$(cat "$FROZEN/base")" = "main $TRUNK" ]
OLD_TRUNK="$TRUNK"; trunk_lint lint:fix_unused more; export AUTOFIX_MODE=ship; run
check "  ship opens"                           said "STATUS=opened:$URL"
check "  on the frozen base"                   [ "$(git --git-dir="$C/remotes/acme/widgets.git" rev-parse "$FB~1")" = "$OLD_TRUNK" ]

echo "reviewer request"
setup; export AUTOFIX_REVIEWER=alice; run
check "requests the author on the new PR"      logged gh "pr edit $URL --add-reviewer alice"
check "  reports it"                           said "REVIEWER=requested:alice"

setup; export AUTOFIX_REVIEWER=alice STUB_EDIT_RC=1; run
check "request fails: still exits 0"           rc_is 0
check "  the PR is still reported"             said "STATUS=opened:$URL"
check "  the failure is reported"              said "REVIEWER=failed:alice"

setup; export AUTOFIX_REVIEWER=me STUB_ME=Me; run
check "author is you (any case): skipped"      never gh "pr edit"
check "  reports it"                           said "REVIEWER=skipped:me"

setup; export AUTOFIX_REVIEWER=app/dependabot; run
check "author is a bot: skipped"               never gh "pr edit"
check "  reports it"                           said "REVIEWER=skipped:app/dependabot"

setup; export AUTOFIX_REVIEWER=alice STUB_EXISTING="$(prlist 50:OPEN)"; run
check "no PR opened: no request"               never gh "pr edit"

[ "$fail" = 0 ] && echo "all passed" || { echo "FAILURES"; exit 1; }
