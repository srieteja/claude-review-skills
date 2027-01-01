#!/usr/bin/env bash
# Adversarial PR review.
#   stage 1  one or more finders review the PR at its head commit, in parallel slices
#   stage 2  `refute` dispatches each finding to a validator, one call per claim
#   stage 3  merge on claim id       -> ~/.reviews/<author>/<repo>/<N>/pr<N>-review.md
#   stage 4  optional `gh pr comment`, confirmed every run
#
# The findings are held: a review reports and never fixes. The report, merged.json and
# inline.json are the record; a fix is /peer-review's decision or hand work.
#
# Targets bash 3.2 (macOS system bash): no mapfile, no `wait -n`, no assoc arrays.
set -euo pipefail

# Assets resolve from this script's own directory, so the toolkit can live anywhere. -P
# resolves a symlinked install back to the checkout, where lib/ sits beside skills/.
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../../lib/common.sh"
load_config
anthropic_key_check || exit 1

# Stage 1's finders and stage 2's refuter are resolved after the arg loop (lib/models.sh), for
# this preset: regular, or intense when intense-review.sh runs this script.
PRESET="${PR_REVIEW_PRESET:-regular}"
S1_EFFORT="$(clamp_effort "${PR_REVIEW_S1_EFFORT:-medium}")"
# The cheaper finder --sonnet opts into.
SONNET_MODEL="${PR_REVIEW_SONNET_MODEL:-claude-sonnet-5-5}"
S1_TIMEOUT="${PR_REVIEW_S1_TIMEOUT:-25m}"
BURDEN="${PR_REVIEW_BURDEN:-strict}"
# One claim is one bounded call: 8m is past the slowest healthy verdict. A call that hits it fails
# like any other and is retried once on the same model, then the chain moves on; only a claim whose
# every attempt failed is reported unchecked.
# PR_REVIEW_AGY_TIMEOUT is the deprecated name of PR_REVIEW_REFUTE_TIMEOUT.
refute_defaults; JOBS="$REFUTE_JOBS"
S1_JOBS="${PR_REVIEW_STAGE1_JOBS:-5}"
# A timeout of 0 means no ceiling to timeout(1), and a job count below 1 never starts a job: refuse both now.
require_duration PR_REVIEW_S1_TIMEOUT "$S1_TIMEOUT" || exit 1
require_duration PR_REVIEW_REFUTE_TIMEOUT "$REFUTE_TIMEOUT" || exit 1
require_posint PR_REVIEW_JOBS "$JOBS" || exit 1
require_posint PR_REVIEW_STAGE1_JOBS "$S1_JOBS" || exit 1
CHUNK_BYTES="${PR_REVIEW_CHUNK_BYTES:-80000}"
# USD per anthropic slice; `none` removes the cap and S1_TIMEOUT bounds the slice instead.
# A runaway guard, not a budget: an 80KB opus slice measured $3.00-3.24, and a capped slice
# discards what it already paid for. CHUNK_BYTES is what bounds cost.
BUDGET="${PR_REVIEW_BUDGET_USD:-8.00}"
CACHE_ROOT="${TMPDIR:-/tmp}/pr-review-cache"

# --------------------------------------------------------------- stage 0.5 brief
BRIEF_MODEL="${PR_REVIEW_BRIEF_MODEL:-claude-sonnet-5-5}"
# Summarising a diff, not reasoning over a codebase. xhigh here buys thinking tokens billed
# at output rates for no gain; the finder's effort is a separate knob for a separate job.
BRIEF_EFFORT="$(clamp_effort "${PR_REVIEW_BRIEF_EFFORT:-medium}")"
# A runaway guard, not a budget. The real cost control is CHUNK_BYTES, which bounds the
# input deterministically; at the 80000 default this call prices out around $0.10. A tight
# cap could only make things worse: --max-budget-usd is checked between turns, and a
# single-turn call has no second turn to stop at -- so the cap cannot prevent the spend,
# only discard what it paid for. That is exactly how slices c03/c04 burned $5.21 for nothing.
BRIEF_BUDGET="${PR_REVIEW_BRIEF_BUDGET_USD:-1.00}"
# Tests are 40%+ of a typical diff here. They are held out of the feature slices and get a
# pass of their own once those finish, judged against the feature findings and the brief.
# PR_REVIEW_SKIP_RE is the variable's old name, still honoured.
TEST_RE="${PR_REVIEW_TEST_RE:-${PR_REVIEW_SKIP_RE:-(^|/)tests?/|_test\.dart$}}"
CROSS_RE="${PR_REVIEW_CROSS_RE:-(pubspec\.yaml|/lib/[^/]+\.dart)\$}"
# Every jq read of model output starts with this, under jq -L "$HERE". The filter lives in
# last-event.jq because refute reads model output too, and is also run on its own.
LAST_EVENT='include "last-event"; last_event'
POST=0
INLINE=0; ASSUME_YES=0; KEEP=0; FINDINGS_IN=""; NO_CACHE=0; SONNET=0; NO_BRIEF=0; NO_BRIEF_WHY=--no-brief; PERSONA_FILE=""; PERSONA_TEXT=""; PERSONA_NAME=""; PERSONA_ID=""
PIN="${PR_REVIEW_SHA:-}"
# A --style names a checklist (styles/<name>.md) inlined into the finder and refuter prompts.
# PR_REVIEW_STYLE is the env default; the flag wins.
STYLE="${PR_REVIEW_STYLE:-}"

die() { printf '\033[31mpr-review: %s\033[0m\n' "$*" >&2; exit 1; }
[ -f "$HERE/agy-quota.sh" ] || die "missing $HERE/agy-quota.sh"
. "$HERE/agy-quota.sh"
[ -f "$HERE/quota-resume.sh" ] || die "missing $HERE/quota-resume.sh"
. "$HERE/quota-resume.sh"
DEFER_FALLBACK="$(quota_defer_fallback)" || exit 1
say() { printf '\033[36m==>\033[0m %s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
warn() { printf '\033[33m!!\033[0m %s\n' "$*" >&2; }

usage() {
  cat >&2 <<USAGE
usage: pr-review.sh <pr> [options]     <pr>: N, owner/repo#N or a PR URL, run from a clone of its repo

  --post              offer to post the result as a PR comment (asks first)
  --inline            with --post, post a review with each finding anchored to its line
  --yes               with --post, skip the prompt (for CI; posts unattended)
  --sonnet            find with $SONNET_MODEL instead of the opus default (cheaper)
  --no-brief          skip stage 0.5, the plain-language brief of the PR
  --style <name>      inline styles/<name>.md (the house checks, e.g. architect) into the finder and
                      refuter prompts; PR_REVIEW_STYLE is the default, the flag wins
  --findings <file>   skip stage 1, validate an existing findings.json
  --jobs <n>          parallel validators (default $JOBS)
  --no-cache          ignore cached stage-1 slices for this head SHA
  --sha <commit>      review an ancestor of the PR head instead of the head
  --persona <file>    review through a reviewer-profile lens; local only (no --post, --inline,
                      --yes, --findings), no fix PR, report under persona-<name>/
  --keep              keep the work directory for inspection
  -h, --help          this

models: picked from what this machine can reach (claude, agy, OLLAMA_API_KEY), best first
     per models.tsv; REVIEW_SKILLS_MODELS=manual takes the first rows unprobed. Pins:
     PR_REVIEW_FINDERS ("transport:model[@effort] ...", transports anthropic|ollama|agy)
     PR_REVIEW_S1_MODEL (alias PR_REVIEW_OPUS_MODEL) PR_REVIEW_S1_EFFORT PR_REVIEW_TRANSPORT
       -- a single finder, used when PR_REVIEW_FINDERS is unset
     PR_REVIEW_REFUTER ("agy|anthropic|ollama:model"), PR_REVIEW_GEMINI_MODEL (an agy refuter)
     PR_REVIEW_BURDEN (strict|evidence)
     PR_REVIEW_CROSS (1: refuter unavailable -> the other finder family refutes)
     PR_REVIEW_REFUTE_TIMEOUT PR_REVIEW_S1_TIMEOUT
     PR_REVIEW_AGY_TIMEOUT (deprecated: the old name of PR_REVIEW_REFUTE_TIMEOUT)
     PR_REVIEW_JOBS PR_REVIEW_STAGE1_JOBS PR_REVIEW_CHUNK_BYTES PR_REVIEW_BUDGET_USD (or none)
     PR_REVIEW_TEST_RE PR_REVIEW_CROSS_RE PR_REVIEW_SHA PR_REVIEW_DIR (review store, default ~/.reviews)
     PR_REVIEW_SONNET_MODEL (what --sonnet selects)
     PR_REVIEW_STYLE (what --style selects; styles/<name>.md is inlined into both prompts)
     PR_REVIEW_BRIEF_MODEL PR_REVIEW_BRIEF_EFFORT PR_REVIEW_BRIEF_BUDGET_USD -- stage 0.5
     PR_REVIEW_BRIEF=0 (skip the brief and its diagram check, like --no-brief)

  ollama anywhere: needs OLLAMA_API_KEY. The diff, claims and source it reads leave this
  machine for ollama.com. Measured finder recall is far below the anthropic path -- see SKILL.md.

  Any of these can be set in $(config_file); the environment wins.
USAGE
  exit 1
}

PR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --post) POST=1 ;;
    --inline) INLINE=1 ;;
    --yes) ASSUME_YES=1 ;;
    --keep) KEEP=1 ;;
    --no-cache) NO_CACHE=1 ;;
    --sonnet) SONNET=1 ;;
    --no-brief) NO_BRIEF=1 ;;
    --sha) PIN="$2"; shift ;;
    --style) [ $# -ge 2 ] && [ -n "$2" ] || die "--style needs a value that is not empty"; STYLE="$2"; shift ;;
    --findings) FINDINGS_IN="$2"; shift ;;
    --persona) [ $# -ge 2 ] && [ -n "$2" ] || die "--persona needs a value that is not empty"; PERSONA_FILE="$2"; shift ;;
    --jobs) require_posint --jobs "${2:-}" || exit 1; JOBS="$2"; shift ;;
    -h|--help) usage ;;
    -*) die "unknown option: $1" ;;
    *) [ -n "$PR" ] && die "unexpected argument: $1"; PR="$1" ;;
  esac
  shift
done
[ -n "$PR" ] || usage
# A persona is a local lens: refused before anything is fetched or spent. The helper validates
# the file and prints the frame and the delimited block; the id keys the slice cache.
if [ -n "$PERSONA_FILE" ]; then
  [ "$POST" -eq 0 ] || die "--persona is local-only; drop --post"
  [ "$INLINE" -eq 0 ] || die "--persona is local-only; drop --inline"
  [ "$ASSUME_YES" -eq 0 ] || die "--persona is local-only; drop --yes"
  [ -z "$FINDINGS_IN" ] || die "--persona needs stage 1; drop --findings"
  PERSONA_NAME="$("$HERE/persona" --name "$PERSONA_FILE")" || exit 1
  PERSONA_TEXT="$("$HERE/persona" --file "$PERSONA_FILE")" || exit 1
  # The trailing x keeps the lens file's final newlines through the substitution.
  PERSONA_LENS="$(cat "$HERE/lens/finder.txt" && printf x)" || die "cannot read $HERE/lens/finder.txt"
  PERSONA_ID="$(printf '%s%s' "${PERSONA_LENS%x}" "$PERSONA_TEXT" | cksum | awk '{print $1}')"
fi
REF="$PR"; parse_pr_ref "$REF" || die "PR must be N, owner/repo#N or a PR URL, got: $REF"

# A --style worth its name before anything is spent. Unknown is refused with the list of what
# styles/ holds, so a typo does not turn into a review that silently missed its checks.
if [ -n "$STYLE" ]; then
  valid_name "$STYLE" || die "invalid style name: --style takes a name matching [a-z0-9][a-z0-9_-]*, resolved inside styles/"
fi
# A style is a regular file: a symlink would make the copy read whatever it points at.
if [ -n "$STYLE" ] && { [ -L "$HERE/styles/$STYLE.md" ] || { [ -e "$HERE/styles/$STYLE.md" ] && [ ! -f "$HERE/styles/$STYLE.md" ]; }; }; then
  die "style $STYLE is not a regular file in $HERE/styles/ (a symlink or directory is refused)"
fi
if [ -n "$STYLE" ] && [ ! -r "$HERE/styles/$STYLE.md" ]; then
  avail=""
  if [ -d "$HERE/styles" ]; then
    for f in "$HERE/styles"/*.md; do
      { [ -f "$f" ] && [ ! -L "$f" ]; } || continue
      n="${f##*/}"; n="${n%.md}"
      avail="$avail $n"
    done
  fi
  avail="${avail:- (none)}"
  die "unknown style: $STYLE
available styles:$avail"
fi

# Stage 1's finders: space-separated transport:model[@effort], one per transport. Resolved
# after the arg loop so --sonnet, parsed above, beats the resolved finders.
resolve_models "$PRESET" || exit 1
REFUTER="$RESOLVED_REFUTER"
# An unpinned refuter is a chain, not one model: the resolved row first, then every other
# reachable row of the preset in table order (agy, then ollama, then claude). refute moves down
# it when a model is out of quota mid-run. A pin, an empty PR_REVIEW_REFUTER_FALLBACK, or the
# intense preset's --cross (which has its own fallback) keeps the single refuter. An explicit
# PR_REVIEW_REFUTER_CHAIN is not touched here: refute reads it from the environment and it wins.
REFUTER_CHAIN=""
if [ -z "${PR_REVIEW_REFUTER:-}${PR_REVIEW_GEMINI_MODEL:-}${PR_REVIEW_CROSS:-}${PR_REVIEW_REFUTER_CHAIN:-}" ] && [ -z "${PR_REVIEW_REFUTER_FALLBACK+x}" ]; then
  REFUTER_CHAIN="$REFUTER"
  for spec in $(_rows "$PRESET" refuter); do
    _spec_reachable "$spec" || continue
    case " $REFUTER_CHAIN " in *" $spec "*) continue ;; esac
    REFUTER_CHAIN="$REFUTER_CHAIN $spec"
  done
fi
if [ "$SONNET" -eq 1 ]; then
  [ -z "${PR_REVIEW_FINDERS:-}" ] || warn "--sonnet overrides PR_REVIEW_FINDERS"
  FINDERS="anthropic:$SONNET_MODEL${S1_EFFORT:+@$S1_EFFORT}"
else
  FINDERS="$RESOLVED_FINDERS"
fi
[ "$CLAUDE_OK" = 1 ] || { NO_BRIEF=1; NO_BRIEF_WHY="claude is not signed in"; }
[ "${PR_REVIEW_BRIEF:-1}" != 0 ] || { NO_BRIEF=1; NO_BRIEF_WHY="PR_REVIEW_BRIEF=0"; }

# ROOT is the repo being reviewed, from cwd.
ROOT="$(git rev-parse --show-toplevel)" || die "not inside a git repository"
# OUT is resolved in stage 0: the layout is keyed on the PR author and repo, known only
# once the metadata is fetched.
REVIEW_ROOT="$(review_store)"
[ -x "$HERE/refute" ] || die "refute is missing or not executable: $HERE/refute"

# ------------------------------------------------------------ finders and refuter
NFINDERS=0; SEEN=" "
for f in $FINDERS; do
  t="${f%%:*}"
  case "$SEEN" in *" $t "*) die "PR_REVIEW_FINDERS: one finder per transport, $t appears twice" ;; esac
  SEEN="$SEEN$t "; NFINDERS=$((NFINDERS + 1))
done
[ "$NFINDERS" -gt 0 ] || die "PR_REVIEW_FINDERS is empty"

# EMIT is how a finder hands back findings, and it is dictated by the transport, not a
# preference: the ollama finder is the direct client (lib/ollama_messages.py), which has Read,
# Glob and Grep and no Write, so the model returns its findings in its reply. See emit/README.md.
#
# load_finder <transport:model[@effort]> sets F_TRANSPORT F_MODEL F_EFFORT F_EMIT F_SCHEMA
# F_LABEL F_NAME F_TAG F_CACHE_TAG. F_TAG prefixes slice keys and finding ids when
# there is more than one finder.
load_finder() {
  case "$1" in *:?*) ;; *) die "finder must be transport:model[@effort], got: $1" ;; esac
  F_TRANSPORT="${1%%:*}"; spec="${1#*:}"
  F_MODEL="${spec%%@*}"; F_EFFORT=""
  case "$spec" in *@*) F_EFFORT="${spec#*@}" ;; esac
  F_SCHEMA=""
  case "$F_TRANSPORT" in
    anthropic) F_EMIT=file ;;
    ollama) F_EMIT=stdout; F_EFFORT="" ;;
    agy)
      F_EMIT=schema; F_SCHEMA="$HERE/findings.schema.json"
      [ -z "$F_EFFORT" ] || die "agy takes no @effort, the tier is part of the model id: $1" ;;
    *) die "unknown finder transport in $1 (anthropic|ollama|agy)" ;;
  esac
  F_LABEL="$F_MODEL${F_EFFORT:+/$F_EFFORT}"
  [ "$F_TRANSPORT" = anthropic ] && F_NAME="$F_LABEL" || F_NAME="$F_LABEL via $F_TRANSPORT"
  if [ "$NFINDERS" -gt 1 ]; then F_TAG="$F_TRANSPORT."; else F_TAG=""; fi
  # The model is part of the key. It was not, and that was a live bug even before a second
  # transport existed: a cheaper model's slices were served back to a later run at the same
  # SHA, under a report that stamped the expensive model's name on them.
  F_CACHE_TAG="$(printf '%s-%s' "$F_TRANSPORT" "$F_LABEL" | tr -c 'A-Za-z0-9._-' '_')"
}

NEED="gh git jq awk"
LABELS=""; HAS_ANTHROPIC=0; HAS_OLLAMA_FINDER=0; HAS_AGY_FINDER=0
for f in $FINDERS; do
  load_finder "$f"
  case "$F_TRANSPORT" in
    anthropic) HAS_ANTHROPIC=1; F_NEED=claude ;;
    ollama) HAS_OLLAMA_FINDER=1; F_NEED=python3 ;;
    agy) HAS_AGY_FINDER=1; F_NEED=agy ;;
  esac
  [ -n "$FINDINGS_IN" ] || NEED="$NEED $F_NEED"
  LABELS="${LABELS:+$LABELS + }$F_NAME"
done

case "$REFUTER" in *:?*) ;; *) die "PR_REVIEW_REFUTER must be transport:model, got: $REFUTER" ;; esac
R_TRANSPORT="${REFUTER%%:*}"; R_MODEL="${REFUTER#*:}"
case "$R_TRANSPORT" in
  agy) NEED="$NEED agy"; R_LABEL="$R_MODEL" ;;
  anthropic) NEED="$NEED claude"; R_LABEL="$R_MODEL" ;;
  ollama) NEED="$NEED claude"; R_LABEL="$R_MODEL via ollama" ;;
  *) die "unknown refuter transport in $REFUTER (agy|anthropic|ollama)" ;;
esac
same_family "$REFUTER" $FINDERS
[ "$SAME_FAMILY" = 0 ] || warn "$R_LABEL is of the same model family as a finder ($LABELS): its refutations are not independent$(refuter_why)"
# Set by the intense preset: an unavailable refuter falls through to the other finder's model.
CROSS="${PR_REVIEW_CROSS:+1}"
if [ -n "$CROSS" ]; then
  if command -v agy >/dev/null 2>&1; then NEED="$NEED agy"
  else warn "agy not found: an unavailable refuter has no fallback"; CROSS=""; fi
fi
[ -d "$HERE/burden/$BURDEN" ] || die "unknown PR_REVIEW_BURDEN: $BURDEN (strict|evidence)"

# The refuter's binary is checked here too: better to die before stage 1 spends than after.
for bin in $NEED; do
  command -v "$bin" >/dev/null 2>&1 || die "$bin not found on PATH"
done
check_pr_repo

TIMEOUT_BIN=""
for b in timeout gtimeout; do command -v "$b" >/dev/null 2>&1 && { TIMEOUT_BIN="$b"; break; }; done
[ "$R_TRANSPORT" != anthropic ] || [ -n "$TIMEOUT_BIN" ] \
  || die "an anthropic refuter needs timeout or gtimeout on PATH"
# The anthropic finder's ceiling: --max-budget-usd, or with BUDGET=none, S1_TIMEOUT.
BUDGET_CAP=""; ANTHROPIC_TIMEOUT_BIN=""
if [ "$BUDGET" = none ]; then
  if [ "$HAS_ANTHROPIC" -eq 1 ]; then
    [ -n "$TIMEOUT_BIN" ] || die "PR_REVIEW_BUDGET_USD=none needs timeout or gtimeout on PATH"
    ANTHROPIC_TIMEOUT_BIN="$TIMEOUT_BIN"
  fi
else
  BUDGET_CAP="$BUDGET"
fi

if [ "$HAS_OLLAMA_FINDER" -eq 1 ] || [ "$R_TRANSPORT" = ollama ]; then
  [ -n "${OLLAMA_API_KEY:-}" ] || die "an ollama finder or refuter needs OLLAMA_API_KEY"
  # The only ceiling on an ollama finder: the direct client reports no cost, so there is no
  # --max-budget-usd to give it.
  [ "$HAS_OLLAMA_FINDER" -eq 0 ] || [ -n "$TIMEOUT_BIN" ] \
    || warn "no timeout/gtimeout on PATH -- ollama slices run uncapped"
  warn "ollama: the diff, claims and source it reads leave this machine for ollama.com${PERSONA_FILE:+; persona text (reviewer handle, local paths) also leaves for ollama.com}"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pr-review-${PR}.XXXXXX")"
TREE="$WORK/tree"
if [ -n "$PERSONA_TEXT" ]; then
  # Blank-line-terminated, so the sed r that inserts them leaves the prompt's spacing intact.
  { cat "$HERE/lens/finder.txt" && echo; } > "$WORK/persona.lens" || die "cannot read $HERE/lens/finder.txt"
  { printf '%s\n' "$PERSONA_TEXT"; echo; } > "$WORK/persona.block"
fi
# The style's checklist is read from a copy in the work dir, so no part of the --style value
# is ever part of a sed script.
# Blank-line-terminated like the persona block: the checklist sits between two paragraphs, and
# an omitted style leaves no blank line behind.
[ -z "$STYLE" ] || { cat "$HERE/styles/$STYLE.md" && echo; } > "$WORK/style.block" \
  || die "cannot read $HERE/styles/$STYLE.md"
TAB="$(printf '\t')"

cleanup() {
  rc=$?
  if [ "$KEEP" -eq 1 ]; then say "work dir kept: $WORK"; else rm -rf "$WORK"; fi
  pr_unlock
  exit $rc
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------- stage 0: fetch
say "stage 0: fetching PR #$PR"
gh pr view "$PR" --json number,title,url,author,headRefOid,baseRefName,state,changedFiles,additions,deletions,body \
  > "$WORK/meta.json" || die "stage 0: gh pr view failed (is #$PR a PR in this repo?)"
SHA="$(jq -r '.headRefOid' "$WORK/meta.json")"
TITLE="$(jq -r '.title' "$WORK/meta.json")"
URL="$(jq -r '.url' "$WORK/meta.json")"
pr_lock "$URL"
# One directory per (author, repo, PR): the report, the raw findings and every verdict live
# together, so a review is a self-contained record rather than a lone markdown file.
AUTHOR="$(jq -r '.author.login // "unknown"' "$WORK/meta.json")"
case "$AUTHOR" in ""|null) AUTHOR="unknown" ;; esac
AUTHOR="${AUTHOR#app/}"
OUTDIR="$(review_dir "$REVIEW_ROOT" "$AUTHOR" "$(repo_of_url "$URL")" "$PR")"
[ -z "$PERSONA_NAME" ] || OUTDIR="$OUTDIR/persona-$PERSONA_NAME"
OUT="$OUTDIR/pr${PR}-review.md"
# The brief is a sibling of the report, never part of it: $OUT is what --post sends to
# GitHub, and a summary of the author's own PR is noise on their PR. See SKILL.md.
BRIEF="$OUTDIR/pr${PR}-explainer.md"
mkdir -p "$OUTDIR"
[ -n "$SHA" ] && [ "$SHA" != "null" ] || die "stage 0: could not resolve head SHA"

BASEREF="$(jq -r '.baseRefName' "$WORK/meta.json")"
DIFF_ERR=""; DIFF_ERR="$(gh pr diff "$PR" 2>&1 > "$WORK/pr.diff")" || : > "$WORK/pr.diff"

# A merged PR's head object may be absent locally; the pull ref always has it. Fetching the
# pull ref also brings the branch's ancestors, which is what --sha needs.
git -C "$ROOT" cat-file -e "$SHA" 2>/dev/null || \
  git -C "$ROOT" fetch --quiet origin "pull/$PR/head" || die "stage 0: cannot fetch pull/$PR/head"

# GitHub's diff endpoint refuses past 300 files (HTTP 406); the clone computes the same diff.
if [ ! -s "$WORK/pr.diff" ]; then
  warn "gh pr diff failed (${DIFF_ERR:-no output}) -- building the diff from the clone"
  git -C "$ROOT" fetch --quiet origin "$BASEREF" || die "stage 0: cannot fetch $BASEREF"
  # Once merged, the head is an ancestor of the base and the range above is empty: use the
  # merge commit's first parent (the base as it was) instead.
  MC="$(gh pr view "$PR" --json mergeCommit -q '.mergeCommit.oid // empty' 2>/dev/null)"
  if [ -n "$MC" ] && git -C "$ROOT" cat-file -e "$MC^2" 2>/dev/null; then
    MB="$(git -C "$ROOT" rev-parse "$MC^1")"
  else
    MB="$(git -C "$ROOT" merge-base "origin/$BASEREF" "$SHA")" || die "stage 0: no merge-base for #$PR"
  fi
  git -C "$ROOT" diff "$MB...$SHA" > "$WORK/pr.diff" || die "stage 0: gh pr diff failed, and so did the local diff"
fi
[ -s "$WORK/pr.diff" ] || die "stage 0: empty diff"

# --sha reviews an ancestor of the head (a commit before a fix landed, for regression
# fixtures). The diff must move with the tree: a head diff against a pinned worktree makes
# stage 1 cite lines stage 2 then validates in a different tree -- the same silent-corruption
# class the worktree pin exists to prevent. meta.json feeds the prompt and the report header,
# so its counts move too.
if [ -n "$PIN" ]; then
  git -C "$ROOT" cat-file -e "$PIN^{commit}" 2>/dev/null || die "stage 0: --sha $PIN not reachable"
  SHA="$(git -C "$ROOT" rev-parse "$PIN^{commit}")"
  MB="$(git -C "$ROOT" merge-base "origin/$BASEREF" "$SHA")" || die "stage 0: no merge-base for $PIN"
  git -C "$ROOT" diff "$MB...$SHA" > "$WORK/pr.diff" || die "stage 0: --sha diff failed"
  [ -s "$WORK/pr.diff" ] || die "stage 0: --sha produced an empty diff"
  STAT="$(git -C "$ROOT" diff --numstat "$MB...$SHA" | awk '{f++; a+=$1; d+=$2} END{print f+0, a+0, d+0}')"
  jq --arg sha "$SHA" \
     --argjson f "${STAT%% *}" \
     --argjson a "$(echo "$STAT" | awk '{print $2}')" \
     --argjson d "$(echo "$STAT" | awk '{print $3}')" \
     '.headRefOid=$sha | .changedFiles=$f | .additions=$a | .deletions=$d' \
     "$WORK/meta.json" > "$WORK/meta.pinned" && mv "$WORK/meta.pinned" "$WORK/meta.json"
  warn "--sha: reviewing $SHA, not PR head. Diff and counts are ${MB:0:9}...${SHA:0:9}."
fi

# A clone, not a worktree. A worktree's .git is a *file* pointing at $ROOT/.git/worktrees/...,
# and agy follows that pointer to decide where its workspace is: probed, a relative write made
# from inside a worktree landed in $ROOT, ignoring cwd entirely. A clone puts a real .git
# directory at the tree root, so root resolution stops here. --shared keeps it cheap (objects
# come from $ROOT via alternates); the trade is that the clone must not outlive a gc in $ROOT,
# which it never does -- cleanup removes it with $WORK.
git clone --quiet --shared --no-checkout "$ROOT" "$TREE" || die "stage 0: clone failed"
# If $ROOT is shallow, git silently drops the --shared alternates optimization and falls
# back to a transport clone scoped to refs/heads/* -- a PR head that only ever reached
# $ROOT via FETCH_HEAD (never a branch ref) is excluded from $TREE even though it exists
# in $ROOT. Pull it in directly by SHA; harmless no-op when $TREE already has it.
git -C "$TREE" cat-file -e "$SHA" 2>/dev/null || git -C "$TREE" fetch --quiet "$ROOT" "$SHA" 2>/dev/null
git -C "$TREE" checkout --quiet --detach "$SHA" || die "stage 0: checkout failed at $SHA"
say "    $TITLE"
say "    tree $SHA"

# ---------------------------------------------------------------- stage 0.5: brief
# A plain-language summary of the PR for the human about to read the review. It runs before
# stage 1 on purpose: a brief written after the finders would be lost to a stage-1 death,
# and the COUNT==0 path below exits without ever reaching report.jq. Non-fatal throughout --
# stage 1 is the review, and a PR whose brief failed is still reviewable.
BRIEF_OK=0
# The brief's "How it fits together" diagram: parsed by mermaid itself and grounded against the
# diff (diagram.sh), into pr<N>-diagram.{mmd,json} for the Reviews page. Never fatal.
# PR_REVIEW_DIAGRAM=0 skips the check and keeps the explainer as written.
diagram() {
  if [ "${PR_REVIEW_DIAGRAM:-1}" = 0 ]; then say "stage 0.5: diagram check skipped (PR_REVIEW_DIAGRAM=0)"; return; fi
  "$HERE/diagram.sh" --sha "$SHA" --model "$BRIEF_MODEL" "$@" "$BRIEF" "$WORK/pr.diff" \
    || warn "stage 0.5: diagram not checked -- node or $HERE/mermaid missing (selftest.sh installs it)"
}
if [ "$NO_BRIEF" -eq 1 ]; then
  say "stage 0.5: brief skipped ($NO_BRIEF_WHY)"
else
  rm -f "$OUTDIR/pr${PR}-diagram.mmd" "$OUTDIR/pr${PR}-diagram.json"   # the last brief's
  BRIEF_PROMPT_ID="$(cksum < "$HERE/brief.prompt" | awk '{print $1}')"
  BRIEF_CACHE="$CACHE_ROOT/brief-$SHA-$BRIEF_PROMPT_ID-$(printf '%s' "$BRIEF_MODEL" | tr -c 'A-Za-z0-9._-' '_').md"
  if [ "$NO_CACHE" -eq 0 ] && [ -s "$BRIEF_CACHE" ]; then
    cp "$BRIEF_CACHE" "$BRIEF"; BRIEF_OK=1; say "stage 0.5: brief cached"
    diagram   # no repair: this one's diagram was settled before it was cached
  else
    say "stage 0.5: brief ($BRIEF_MODEL/$BRIEF_EFFORT)"
    head -c "$CHUNK_BYTES" "$WORK/pr.diff" > "$WORK/brief.diff"
    {
      cat "$HERE/brief.prompt"
      printf '\n## PR #%s — %s\n\n' "$PR" "$TITLE"
      jq -r '"\(.changedFiles) files changed, +\(.additions)/-\(.deletions), onto \(.baseRefName)"' \
        "$WORK/meta.json"
      printf '\n## The author'"'"'s description\n\n%s\n' "$(jq -r '.body // "" | if . == "" then "(none)" else . end' "$WORK/meta.json")"
      printf '\n## The diff\n\n'
      # The brief is capped at one slice of diff. Say so in the prompt rather than letting
      # the model infer completeness from a cut that looks like a clean end of file.
      if [ "$(wc -c < "$WORK/pr.diff")" -gt "$CHUNK_BYTES" ]; then
        printf 'TRUNCATED at %s bytes of %s. Files changed, in full:\n\n' \
          "$CHUNK_BYTES" "$(wc -c < "$WORK/pr.diff" | tr -d ' ')"
        sed -n 's|^+++ b/||p' "$WORK/pr.diff" | sed 's/^/  - /'
        printf '\n'
      fi
      printf '```diff\n'; cat "$WORK/brief.diff"; printf '\n```\n'
    } > "$WORK/brief.in"
    # No tools at all: the brief reasons from the diff it was handed, so there is nothing
    # for it to read and no way for it to wander into the tree. --setting-sources "" keeps
    # CLAUDE.md and local skills out of a prompt that gains nothing from them.
    if ( cd "$TREE" && anthropic_env claude -p "$(cat "$WORK/brief.in")" \
           --model "$BRIEF_MODEL" --effort "$BRIEF_EFFORT" --output-format json \
           --strict-mcp-config --setting-sources "" \
           ${BRIEF_BUDGET:+--max-budget-usd "$BRIEF_BUDGET"} \
           --disallowedTools Bash Read Grep Glob Write Edit NotebookEdit Task WebSearch WebFetch \
       ) > "$WORK/brief.json" 2>"$WORK/brief.err" \
       && jq -L "$HERE" -e "$LAST_EVENT"' | select(.is_error != true) | .result | select(type == "string" and length > 200)' \
            "$WORK/brief.json" >/dev/null 2>&1
    then
      {
        printf '# PR #%s — %s\n\n%s · `%s`\n\nBrief by %s. Written from the diff and the PR\n' \
          "$PR" "$TITLE" "$URL" "$SHA" "$BRIEF_MODEL"
        printf 'description alone — no source was read, and nothing here is a review finding.\n\n'
        jq -L "$HERE" -r "$LAST_EVENT"' | .result' "$WORK/brief.json"
      } > "$BRIEF"
      # At most one repair call, and it rewrites the block in $BRIEF. Cached only after, so a
      # rerun at this sha is served the checked brief, never one with a broken diagram.
      diagram --repair
      mkdir -p "$CACHE_ROOT" && cp "$BRIEF" "$BRIEF_CACHE"
      BRIEF_OK=1
      say "wrote $BRIEF"
    else
      warn "stage 0.5: brief failed; continuing without it (--keep to inspect brief.err)"
    fi
  fi
fi

# --------------------------------------------------------------- stage 1: review
mkdir -p "$WORK/claims" "$WORK/verdicts" "$WORK/parts" "$WORK/chunks" "$WORK/slices"
GAPS=""; GAP_NOTES=""; FAILED="$OUTDIR/failed-slices"; RAN_LABELS=""; ANTHROPIC_RAN=0
repo_state() { git -C "$ROOT" status --porcelain | LC_ALL=C sort; }

# A slice passes when it reported findings, or when it can name the source files it read.
# The second arm is the no-op guard: a well-formed "findings":[] from a finder that opened
# nothing used to pass the shape check below and cache as a clean pass.
# slice_ok <slice.json> [<slice.diff>]: whether a slice counts as reviewed. It needs findings,
# or a read list. With the diff given, an EMPTY result must also carry a "checked" entry naming
# every changed file in that diff: "I looked and found nothing" is accepted only with the record
# of what was looked at. A slice cached before "checked" existed fails this and runs again.
slice_ok() {
  jq -e '(.findings|type=="array") and ((.findings|length)>0 or (.read|type=="array" and length>0))' \
    "$1" >/dev/null 2>&1 || return 1
  [ -n "${2:-}" ] || return 0
  [ "$(jq '.findings|length' "$1")" -eq 0 ] || return 0
  # Captured, not piped into grep -q: with pipefail, grep exiting at the first line SIGPIPEs the
  # producer and the pipeline reads as "nothing unchecked" for any slice naming several files.
  [ -z "$(slice_unchecked "$1" "$2")" ]
}
# slice_unchecked <slice.json> <slice.diff>: the changed files "checked" does not name, one per line.
# An entry names a file when it is the path, or the path then ":" and a note (never a longer path).
slice_unchecked() {
  local f line
  # Two header forms. Unquoted, git prints `diff --git a/<path> b/<path>`; a path with a
  # quote or non-ASCII byte is C-quoted on both sides (`diff --git "a/..." "b/..."`). The
  # quoted form's b-side token is unescaped (\", \\) before it is compared with "checked".
  # Spaces are not quoted, so the plain form stays the greedy read up to the last " b/".
  while IFS= read -r line; do
    case "$line" in
      'diff --git "'*)
        f="${line##*\" \"}"; f="${f%\"}"
        case "$f" in b/*) f="${f#b/}" ;; *) f="" ;; esac
        f="${f//\\\\/\\}"
        f="${f//\\\"/\"}"
        ;;
      'diff --git '*)
        f="${line##* b/}"
        ;;
      *) continue ;;
    esac
    [ -n "$f" ] || continue
    jq -e --arg f "$f" '(.checked // []) | any(.[]; type == "string" and (. == $f or startswith($f + ":")))' "$1" >/dev/null 2>&1 \
      || printf '%s\n' "$f"
  done < "$2"
}

# fail_slice <key> <why>: the whole failure path, in one place. Called once the slice has been
# judged, and again from an EXIT trap while that judgement is being made: a diagnostic (the
# coverage list, the transcript summary) must never be able to abort the subshell before the
# slice file is moved. A leftover $WORK/slices/<key>.json is counted as a reviewed slice by
# the accounting loop, which would report "No findings" for files nobody read.
fail_slice() {
  local key="$1" why="$2" ext
  for ext in json err prompt; do cp "$WORK/chunks/$key.$ext" "$FAILED/" 2>/dev/null || true; done
  [ ! -f "$WORK/slices/$key.json" ] || mv "$WORK/slices/$key.json" "$FAILED/$key.out.json" 2>/dev/null || true
  { printf '%s\n' "$why"; tail -n 20 "$WORK/chunks/$key.err" 2>/dev/null; } \
    > "$FAILED/$key.reason" 2>/dev/null || true
  printf '\033[33m    %-7s FAILED — %s\033[0m\n' "$key" "$why" >&2
  : > "$WORK/done/$key" 2>/dev/null || true
}

# Turns an ollama result envelope into $out, or leaves $out absent. Absent is the right
# outcome for a reply we could not parse: slice_ok then fails the slice loudly and its
# files are reported as unreviewed. A guessed or half-written object would instead cache
# as a clean pass -- the one stage-1 failure this pipeline cannot detect in itself.
#
# Only the ollama transport needs this: with no Write tool the model cannot produce $out
# itself. lib/ollama_messages.py already picked the findings object out of the reply (the
# last one carrying a findings list), so a result that is that object, as JSON, is taken
# as it stands; anything else is no result.
extract_findings() {
  jq -L "$HERE" -e "$LAST_EVENT"' | .result | strings | fromjson?
      | select(type == "object" and (.findings | type == "array") and (.read | type == "array"))' \
    "$1" > "$2" 2>/dev/null || rm -f "$2"
}

# Runs one slice for the finder last passed to load_finder. Never fatal: a slice that fails
# leaves a gap we report, rather than discarding the slices that succeeded. That is the
# whole point of slicing. <key> is the finder-tagged slice key; any <ctx> files are context
# the prompt points at, so they key the cache alongside the diff.
review_slice() {
  key="$1"; scope="$2"; diff="$3"; shift 3
  out="$WORK/slices/$key.json"
  # The key covers the prompts this slice is built from, and only those: editing one must
  # invalidate old slices, and editing refute.prompt or another scope's file must not.
  # A style's checklist belongs to that key: a run with a different --style must not hit
  # slices cached without it (or with another style), so the file is in the pid when named.
  # The lens and persona placeholder lines are filtered out, so a run without a persona keeps
  # the id it had before they existed; a persona run keys on its own id. One -e per marker: a
  # `\|` alternation after `$` is not an anchor to BSD grep, which left two markers in the key.
  pid="$({ grep -v -e '^__LENS__$' -e '^__PERSONA__$' -e '^__STYLE__$' "$HERE/review.prompt"; cat "$HERE/scope/$scope.txt" \
             "$HERE/emit/$F_EMIT.head.txt" "$HERE/emit/$F_EMIT.tail.txt" ${F_SCHEMA:+"$F_SCHEMA"} \
             ${STYLE:+"$WORK/style.block"}; } \
           | cksum | awk '{print $1}')"
  [ -z "$PERSONA_ID" ] || pid="$pid-p$PERSONA_ID"
  cache="$CACHE_ROOT/${SHA}-${pid}-${F_CACHE_TAG}"
  # A test slice's feature findings are its own transport's: that is all its gate waited for.
  if [ "$BRIEF_OK" -eq 1 ]; then findings_ref="(none: the feature review runs alongside this one)"
  else findings_ref="$WORK/feature-findings.$F_TRANSPORT.json"; fi
  mkdir -p "$cache"
  # Keyed on the slice's own bytes, not just its index: retuning CHUNK_BYTES or moving the
  # pin reshuffles which files land in c01, and an index-only key would serve those stale
  # findings for a different file set.
  hit="$cache/$key-$scope-$(cat "$diff" "$@" | cksum | awk '{print $1}').json"
  if [ "$NO_CACHE" -eq 0 ] && slice_ok "$hit" "$diff"; then
    cp "$hit" "$out"
    printf '    %-7s cached  %s finding(s)\n' "$key" "$(jq '.findings|length' "$out")" >&2
    : > "$WORK/done/$key"
    return 0
  fi
  # Insertions run before the placeholder substitutions: emit/file.head.txt carries
  # __OUT__ of its own and has to be in the text before __OUT__ is resolved.
  # A named style's checklist is inserted at __STYLE__; the marker is dropped either way, so
  # an omitted --style leaves the assembled prompt byte-identical.
  style_sed=(-e "/__STYLE__/d")
  [ -z "$STYLE" ] || style_sed=(-e "/__STYLE__/r $WORK/style.block" -e "/__STYLE__/d")
  # The lens goes in with the scope and the persona block last, after every __X__ is resolved,
  # so the profile's own text is never rewritten. Without a persona both lines are dropped.
  if [ -n "$PERSONA_TEXT" ]; then lens_f="$WORK/persona.lens"; block_f="$WORK/persona.block"
  else lens_f=/dev/null; block_f=/dev/null; fi
  sed -e "/__SCOPE__/r $HERE/scope/$scope.txt" -e "/__SCOPE__/d" \
      -e "/^__LENS__$/r $lens_f" -e "/^__LENS__$/d" "$HERE/review.prompt" \
    | sed "${style_sed[@]}" \
    | sed -e "/__EMIT_TARGET__/r $HERE/emit/$F_EMIT.head.txt" -e "/__EMIT_TARGET__/d" \
    | sed -e "/__EMIT_CLOSE__/r $HERE/emit/$F_EMIT.tail.txt"  -e "/__EMIT_CLOSE__/d" \
    | sed -e "s|__DIFF__|$diff|g" -e "s|__META__|$WORK/meta.json|g" \
          -e "s|__FILES__|$WORK/files.txt|g" -e "s|__OUT__|$out|g" \
          -e "s|__FINDINGS__|$findings_ref|g" -e "s|__BRIEF__|$BRIEF_REF|g" \
    | sed -e "/^__PERSONA__$/r $block_f" -e "/^__PERSONA__$/d" \
    > "$WORK/chunks/$key.prompt"
  case "$F_TRANSPORT" in
    anthropic)
      # --setting-sources "": no user settings, hooks or CLAUDE.md in the finder session.
      ( cd "$TREE" && anthropic_env ${ANTHROPIC_TIMEOUT_BIN:+"$ANTHROPIC_TIMEOUT_BIN" "$S1_TIMEOUT"} \
          claude -p "$(cat "$WORK/chunks/$key.prompt")" \
          --model "$F_MODEL" --effort "$(clamp_effort "${F_EFFORT:-medium}")" --output-format json --add-dir "$WORK" \
          --strict-mcp-config --setting-sources "" ${BUDGET_CAP:+--max-budget-usd "$BUDGET_CAP"} \
          --allowedTools Read Grep Glob Write "Bash(git diff:*)" "Bash(git log:*)" \
          --disallowedTools Edit NotebookEdit Task WebSearch WebFetch \
      ) > "$WORK/chunks/$key.json" 2>"$WORK/chunks/$key.err" || true
      ;;
    ollama)
      # Direct call to ollama.com messages API via ollama_messages.py (zero dependency on claude binary / Anthropic quota).
      # The prompt points at files under $WORK (diff, file list, meta, brief): --allow-read makes
      # that one directory readable, beside the clone and read-only.
      # The client has Read, Glob and Grep only, no shell; a persona run still strips the GitHub credentials.
      ( ollama_api_env ${PERSONA_TEXT:+env -u GH_TOKEN -u GITHUB_TOKEN GH_CONFIG_DIR=/nonexistent} \
          ${TIMEOUT_BIN:+"$TIMEOUT_BIN" "$S1_TIMEOUT"} python3 "$HERE/../../lib/ollama_messages.py" \
          --endpoint "$OLLAMA_ORIGIN/v1/messages" --model "$F_MODEL" \
          --prompt-file "$WORK/chunks/$key.prompt" --cwd "$TREE" --allow-read "$WORK" \
      ) > "$WORK/chunks/$key.json" 2>"$WORK/chunks/$key.err" || true
      extract_findings "$WORK/chunks/$key.json" "$out"
      ;;
    agy)
      agy_rc=0
      ( cd "$TREE" && agy_env agy --sandbox --add-dir "$TREE" --model "$F_MODEL" --output-format json \
          --print-timeout "$S1_TIMEOUT" --json-schema "$F_SCHEMA" \
          -p="$(cat "$WORK/chunks/$key.prompt")" \
      ) > "$WORK/chunks/$key.json" 2>"$WORK/chunks/$key.err" || agy_rc=$?
      jq -L "$HERE" -e "$LAST_EVENT"' | .structured_output
             | select((.findings|type=="array") and (.read|type=="array"))' \
        "$WORK/chunks/$key.json" > "$out" 2>/dev/null || rm -f "$out"
      ;;
  esac
  jq -L "$HERE" -r 'include "last-event"; quota_hit' \
    "$WORK/chunks/$key.json" > "$WORK/chunks/$key.quota" 2>/dev/null || true
  if [ -s "$WORK/chunks/$key.quota" ]; then
    # The scheduler reads $WORK/quota as the signal, and may kill this worker as soon as it
    # appears. Write the reset first: when the limit lifts, if it says (one line per limited
    # slice, the earliest is used). Publishing last means a visible signal always has its
    # reset beside it, instead of leaving a reader to fall back to five hours.
    jq -L "$HERE" -r 'include "last-event"; quota_reset // empty' "$WORK/chunks/$key.json" \
      >> "$WORK/quota.reset" 2>/dev/null || true
    mv "$WORK/chunks/$key.quota" "$WORK/quota"
  fi
  # A signed-out, unpaid or unauthorised account is a failure to fix, not a limit that lifts.
  jq -L "$HERE" -r 'include "last-event"; auth_hit' "$WORK/chunks/$key.json" > "$WORK/chunks/$key.auth" 2>/dev/null || true
  if [ -s "$WORK/chunks/$key.auth" ]; then mv "$WORK/chunks/$key.auth" "$WORK/auth"; fi
  # agy reports a spent model on stderr only, with no is_error in the envelope. Its own
  # AGY_ERROR line counts only when the call also failed: a run that exited 0 delivered, and
  # a stderr line that merely mentions a limit is not a spent account.
  if [ "$F_TRANSPORT" = agy ] && [ ! -s "$WORK/quota" ] && agy_quota_hit "$WORK/chunks/$key.err" "${agy_rc:-0}"; then
    # agy names no reset, so the flat fallback applies; still publish the signal last, as above.
    echo "agy $F_MODEL: RESOURCE_EXHAUSTED, $(grep -m1 '^AGY_ERROR:' "$WORK/chunks/$key.err" \
      | sed 's/^AGY_ERROR: *//' | jq -r '.short_error // empty' 2>/dev/null)" \
      > "$WORK/chunks/$key.quota"
    mv "$WORK/chunks/$key.quota" "$WORK/quota"
  fi
  if slice_ok "$out" "$diff"; then
    cp "$out" "$hit"
    printf '    %-7s %s finding(s)\n' "$key" "$(jq '.findings|length' "$out")" >&2
  else
    # Belt and braces: even if a diagnostic below aborts the subshell, fail_slice still moves
    # $out and records the reason before the accounting loop runs.
    why=''
    trap 'fail_slice "$key" "${why:-slice failed}"' EXIT
    if [ -s "$out" ] && jq -e '(.findings|type=="array") and (.findings|length==0) and (.read|type=="array" and length>0)' "$out" >/dev/null 2>&1; then
      # sed -n '1,3p' reads all of its input, so the producer can never take SIGPIPE; the
      # substitution is || true'd so a broken diff degrades to an empty list, never an abort.
      unchecked="$(slice_unchecked "$out" "$diff" 2>/dev/null | sed -n '1,3p' | paste -sd, - 2>/dev/null || true)"
      why="empty result without full coverage: \"checked\" does not name $unchecked"
    elif jq -e '(.findings|type=="array") and (.findings|length==0) and
              ((.read|type!="array") or (.read|length==0))' "$out" >/dev/null 2>&1; then
      why='no-op: no findings and nothing read'
    elif [ -s "$WORK/chunks/$key.json" ]; then
      why="$(jq -L "$HERE" -r "$LAST_EVENT"'
                    | "\(.subtype // .error // "no findings produced") after \(.num_turns // 0) turns, $\(.total_cost_usd // 0 | .*100 | floor / 100)"' \
            "$WORK/chunks/$key.json" 2>/dev/null || echo 'unparseable output')" || why='unparseable output'
    else
      why='no output (empty transcript)'
    fi
    fail_slice "$key" "$why"
    trap - EXIT
  fi
  : > "$WORK/done/$key"
}

if [ -n "$FINDINGS_IN" ]; then
  cp "$FINDINGS_IN" "$WORK/findings.json" || die "cannot read --findings $FINDINGS_IN"
  say "stage 1: skipped, using $FINDINGS_IN"
else
  rm -rf "$FAILED" "$WORK/done"; mkdir -p "$FAILED" "$WORK/done"
  awk -v outdir="$WORK/parts" -f "$HERE/split-diff.awk" "$WORK/pr.diff"
  [ -s "$WORK/parts/index.tsv" ] || die "stage 1: could not split the diff into files"
  sort -t"$TAB" -k3,3 "$WORK/parts/index.tsv" > "$WORK/parts/sorted.tsv"
  # Feature slices c01.. hold everything but tests; test slices t01.. hold only tests.
  awk -v cap="$CHUNK_BYTES" -v excl="$TEST_RE" -f "$HERE/bin-chunks.awk" "$WORK/parts/sorted.tsv" \
    | awk -F"$TAB" '$1 != "_skip"' > "$WORK/bins.tsv"
  awk -F"$TAB" -v re="$TEST_RE" 're != "" && $3 ~ re' "$WORK/parts/sorted.tsv" \
    | awk -v cap="$CHUNK_BYTES" -v pfx=t -f "$HERE/bin-chunks.awk" >> "$WORK/bins.tsv"

  # Every changed file, with its diff size — the map of what each slice cannot see.
  awk -F"$TAB" '{printf "%-72s %6d bytes of diff\n", $3, $2}' "$WORK/parts/sorted.tsv" > "$WORK/files.txt"

  KEYS="$(awk -F"$TAB" '$1 ~ /^c/ {print $1}' "$WORK/bins.tsv" | sort -u)"
  TKEYS="$(awk -F"$TAB" '$1 ~ /^t/ {print $1}' "$WORK/bins.tsv" | sort -u)"
  for k in $KEYS $TKEYS; do
    awk -F"$TAB" -v k="$k" '$1==k {print $2}' "$WORK/bins.tsv" | sort \
      | while read -r id; do cat "$WORK/parts/$id.diff"; done > "$WORK/chunks/$k.diff"
  done
  # sorted.tsv is id/bytes/path; bins.tsv is chunk/id/path. The id column differs.
  awk -F"$TAB" -v re="$CROSS_RE" '$3 ~ re {print $1}' "$WORK/parts/sorted.tsv" | sort \
    | while read -r id; do cat "$WORK/parts/$id.diff"; done > "$WORK/chunks/_cross.diff"

  count() { echo $#; }
  NTEST=$(awk -F"$TAB" '$1 ~ /^t/' "$WORK/bins.tsv" | wc -l | tr -d ' ')
  if [ -s "$WORK/chunks/_cross.diff" ]; then
    ALL="$KEYS _cross"; CROSS_SAY='+ 1 cross-cutting pass'
  else
    ALL="$KEYS"; CROSS_SAY='and no cross-cutting pass (nothing in the diff matches PR_REVIEW_CROSS_RE)'
  fi
  say "stage 1: $LABELS, $(count $KEYS) feature slice(s) $CROSS_SAY, $S1_JOBS at a time per transport"
  if [ "$BRIEF_OK" -eq 1 ]; then
    say "         $NTEST test file(s) in $(count $TKEYS) test slice(s), alongside the feature slices with the brief as context"
  else
    say "         $NTEST test file(s) in $(count $TKEYS) test slice(s), after the feature slices with their findings as context"
  fi

  # Every finder-tagged key for the given slices; with a leading -t <transport>, only that
  # transport's finders.
  slice_keys() {
    local only=""; [ "$1" != -t ] || { only="$2"; shift 2; }
    for k; do for f in $FINDERS; do
      load_finder "$f"; [ -z "$only" ] || [ "$F_TRANSPORT" = "$only" ] || continue
      echo "$F_TAG$k"
    done; done
  }
  # all_done <tagged-key...>: every one has finished, with or without findings.
  all_done() { for k; do [ -f "$WORK/done/$k" ] || return 1; done; }
  # Runs every finder|slice item, largest diff first, up to S1_JOBS at a time per transport.
  # Test slices take the brief as context; with no brief a finder's test slices wait for that
  # transport's own feature slices (a slow transport does not hold another's tests back) and
  # take their findings instead. A session-limit result from any slice
  # (a signed-out one fails the run instead) stops stage 1: nothing more is launched, every running slice is killed with its children,
  # and the run dies naming the limit.
  run_stage1() {
    local resume FINDER_TRANSPORTS="" queue="" running="" open="" rest item f k s live still ctx t tr
    for f in $FINDERS; do
      load_finder "$f"; case " $FINDER_TRANSPORTS " in *" $F_TRANSPORT "*) ;; *) FINDER_TRANSPORTS="$FINDER_TRANSPORTS $F_TRANSPORT" ;; esac
    done
    for k in $(for k in $TKEYS $(printf '%s\n' $ALL | grep -x _cross) $KEYS; do
                 echo "$(wc -c < "$WORK/chunks/$k.diff" | tr -d ' ') $k"; done \
               | sort -s -rn -k1,1 | awk '{print $2}'); do
      for f in $FINDERS; do queue="$queue $f|$k"; done
    done
    while [ -n "$queue$running" ]; do
      live=" $(jobs -pr | tr '\n' ' ')"
      still=""; for t in $running; do case "$live" in *" ${t#*:} "*) still="$still $t" ;; esac; done; running="$still"
      if [ -f "$WORK/auth" ]; then
        for t in $running; do kill_tree "${t#*:}"; done
        wait 2>/dev/null
        die "stage 1: $(head -n 1 "$WORK/auth") -- the finder's account is not signed in / not authorised / unpaid; fix the account and rerun (finished slices are cached)"
      fi
      if [ -f "$WORK/quota" ]; then
        for t in $running; do kill_tree "${t#*:}"; done
        wait 2>/dev/null
        resume="$(quota_resume_at "$(grep -E '^[0-9]+$' "$WORK/quota.reset" 2>/dev/null | sort -n | head -n 1)" "$DEFER_FALLBACK")"
        warn "stage 1: $(head -n 1 "$WORK/quota") -- deferred until $(fmt_epoch "$resume"); finished slices are cached"
        # The wrapper's protocol (peer-review passes it through to the watcher): nothing was
        # decided, and the pause lasts until the limit lifts, not a flat guess.
        echo "STATUS=deferred"; echo "RESUME_AT=$resume"
        exit 75
      fi
      if [ "$BRIEF_OK" -eq 1 ]; then open="$FINDER_TRANSPORTS"; else
        for tr in $FINDER_TRANSPORTS; do
          case " $open " in *" $tr "*) continue ;; esac
          all_done $(slice_keys -t "$tr" $KEYS) || continue
          open="$open $tr"
          merge_slices $(slice_keys -t "$tr" $KEYS) > "$WORK/feature-findings.$tr.json"
          [ -z "$TKEYS" ] || say "stage 1: $tr test slices, $(jq '.findings|length' "$WORK/feature-findings.$tr.json") feature finding(s) as context"
        done
      fi
      rest=""
      for item in $queue; do
        f="${item%|*}"; k="${item##*|}"
        load_finder "$f"
        case "$k" in t[0-9]*) s=tests
                              case " $open " in *" $F_TRANSPORT "*) ;; *) rest="$rest $item"; continue ;; esac
                              if [ "$BRIEF_OK" -eq 1 ]; then ctx="$BRIEF_REF"; else ctx="$WORK/feature-findings.$F_TRANSPORT.json"; fi ;;
                     _cross)  s=cross; ctx="" ;;
                     *)       s=package; ctx="" ;; esac
        if [ "$(printf '%s\n' $running | grep -c "^$F_TRANSPORT:")" -ge "$S1_JOBS" ]; then
          rest="$rest $item"; continue
        fi
        review_slice "$F_TAG$k" "$s" "$WORK/chunks/$k.diff" $ctx &
        running="$running $F_TRANSPORT:$!"
      done
      queue="$(printf '%s\n' $rest)"
      [ -z "$queue$running" ] || sleep 0.5
    done
    wait
  }
  kill_tree() { local c; for c in $(pgrep -P "$1"); do kill_tree "$c"; done; kill "$1" 2>/dev/null || true; }
  # Namespaces ids by slice so stage 2's per-claim files and stage 3's join stay unique.
  # Slices that produced nothing are left out.
  merge_slices() {
    set -- $(for k; do
      [ -f "$WORK/slices/$k.json" ] || continue
      jq -c --arg s "$k" '. + {slice:$s}' "$WORK/slices/$k.json" > "$WORK/slices/$k.tagged"
      echo "$WORK/slices/$k.tagged"
    done)
    [ $# -gt 0 ] || { echo '{"findings":[]}'; return; }
    jq -L "$HERE" -s 'include "finding-id"; {findings: (map(.slice as $s | .findings[] | .id = ($s + "-" + (.id | safe_id))))}' "$@"
  }

  # Snapshot for the report-only check below: changes in $ROOT during an agy finder run.
  [ "$HAS_AGY_FINDER" -eq 0 ] || repo_state > "$WORK/repo.stage1.pre"

  # Copied beside the diff, so a finder that can read its diff can read the brief.
  if [ "$BRIEF_OK" -eq 1 ]; then
    cp "$BRIEF" "$WORK/brief.md"; BRIEF_REF="$WORK/brief.md"
  else
    BRIEF_REF="(none: no brief was written for this run)"
  fi
  run_stage1

  if [ "$HAS_AGY_FINDER" -eq 1 ]; then
    repo_state > "$WORK/repo.stage1.post"
    CHANGED="$(comm -13 "$WORK/repo.stage1.pre" "$WORK/repo.stage1.post")"
    [ -z "$CHANGED" ] || warn "stage 1: $ROOT changed while the agy finder ran, left in place:
$(printf '%s\n' "$CHANGED" | sed 's/^/      /')"
  fi

  DONE=""
  for k in $(slice_keys $ALL $TKEYS); do
    if [ -f "$WORK/slices/$k.json" ]; then DONE="$DONE $k"; continue; fi
    GAPS="$GAPS $k"
    why='did not run'; [ ! -s "$FAILED/$k.reason" ] || why="$(head -n 1 "$FAILED/$k.reason")"
    GAP_NOTES="$GAP_NOTES
> - \`$k\`: $why"
  done
  [ -n "$DONE" ] || die "stage 1: every slice failed; rerun with --keep and read \$WORK/chunks/*.err"
  if [ -n "$GAPS" ]; then
    [ "$NFINDERS" -gt 1 ] && lost="those files went unreviewed by that finder" || lost="those files went unreviewed"
    warn "stage 1: no findings from:$GAPS — $lost"
  fi
  # A finder counts as having reviewed the diff only once it finished a slice.
  for f in $FINDERS; do
    load_finder "$f"
    case " $DONE" in *" $F_TAG"*)
      RAN_LABELS="${RAN_LABELS:+$RAN_LABELS + }$F_NAME"
      [ "$F_TRANSPORT" != anthropic ] || ANTHROPIC_RAN=1 ;;
    esac
  done
  merge_slices $DONE > "$WORK/findings.json"
fi

[ -f "$WORK/findings.json" ] || die "stage 1: no findings.json was written"
jq -e '.findings | type == "array"' "$WORK/findings.json" >/dev/null 2>&1 \
  || die "stage 1: findings.json is malformed; rerun with --keep and inspect it"
COUNT="$(jq '.findings | length' "$WORK/findings.json")"
say "stage 1: $COUNT finding(s)"

if [ "$COUNT" -eq 0 ]; then
  {
    echo "# PR #$PR — $TITLE"
    echo
    echo "$URL · reviewed at head \`$SHA\`"
    echo
    [ -z "$PERSONA_NAME" ] || { echo "Reviewed through the \`$PERSONA_NAME\` lens. Refuter accuracy on lens classes is unmeasured."; echo; }
    if [ -n "$FINDINGS_IN" ]; then
      echo "**No findings** in $(basename "$FINDINGS_IN"); stage 1 was skipped."
    elif [ "$ANTHROPIC_RAN" -eq 1 ]; then
      echo "**No findings.** $RAN_LABELS reviewed the diff and reported nothing worth validating."
    else
      echo "**No findings reported** by $RAN_LABELS."
      echo
      echo "> This is not a clean bill of health. Stage 1 had no result from the anthropic finder,"
      echo "> the only one whose recall has been measured as adequate. Re-run with it before"
      echo "> treating this PR as reviewed."
    fi
    [ -n "$GAPS" ] && { echo; echo "> Slices that produced nothing:$GAPS. Those files went **unreviewed**."; echo ">$GAP_NOTES"; }
  } > "$OUT"
  say "wrote $OUT"
  exit 0
fi

# -------------------------------------------------------------- stage 2: refute
# The refutation is its own command, and it carries the escape guard with it -- so anyone
# invoking it directly gets the same protection $ROOT gets here. Exit 3 means every claim
# has a verdict but scratch was quarantined into $WORK; force --keep, or cleanup deletes
# the evidence.
rc=0
"$HERE/refute" --findings "$WORK/findings.json" --tree "$TREE" --root "$ROOT" \
  --work "$WORK" --jobs "$JOBS" --transport "$R_TRANSPORT" --model "$R_MODEL" \
  --burden "$BURDEN" --timeout "$REFUTE_TIMEOUT" ${CROSS:+--cross} ${PERSONA_TEXT:+--lens} \
  ${STYLE:+--style "$STYLE"} \
  ${REFUTER_CHAIN:+--chain "$REFUTER_CHAIN"} || rc=$?
case "$rc" in
  0) ;;
  3) KEEP=1 ;;
  *) die "stage 2: refute exited $rc" ;;
esac

# --------------------------------------------------------------- stage 3: merge
say "stage 3: merging"
jq -s '{verdicts: .}' "$WORK"/verdicts/*.json > "$WORK/verdicts.json"
jq -n --slurpfile f "$WORK/findings.json" --slurpfile v "$WORK/verdicts.json" '
  ($v[0].verdicts | INDEX(.id)) as $by
  | $f[0].findings
  | map(. + {v: ($by[.id] // {verdict:"ERROR", evidence:"",
                             reason:"no verdict produced; this claim was NOT checked"})})
' > "$WORK/merged.json"
# Sets .also on findings another finder also reported. Needs this run's finder-tagged ids.
if [ "$NFINDERS" -gt 1 ] && [ -z "$FINDINGS_IN" ]; then
  jq -f "$HERE/agree.jq" "$WORK/merged.json" > "$WORK/merged.agreed" || die "stage 3: agree.jq failed"
  mv "$WORK/merged.agreed" "$WORK/merged.json"
fi
# Sets .route: introduced (a line the PR adds) or pre-existing -- which fix lane a finding takes.
"$HERE/route" --diff "$WORK/pr.diff" "$WORK/merged.json" > "$WORK/merged.routed" \
  || die "stage 3: route failed"
mv "$WORK/merged.routed" "$WORK/merged.json"

jq -r -L "$HERE" -f "$HERE/report.jq" \
  --arg pr "$PR" --arg title "$TITLE" --arg url "$URL" --arg sha "$SHA" \
  --arg om "$LABELS" --arg gm "$R_LABEL" --arg same "$SAME_FAMILY" --arg burden "$BURDEN" --arg gaps "$GAPS" --arg gap_notes "$GAP_NOTES" \
  --arg persona "$PERSONA_NAME" \
  "$WORK/merged.json" > "$OUT" || die "stage 3: report generation failed"
# The record, not just the prose: merged.json is what anchors inline comments to
# file:line, and meta.json pins the head SHA those lines were resolved against.
cp "$WORK/merged.json" "$OUTDIR/merged.json"
cp "$WORK/meta.json"   "$OUTDIR/meta.json"
say "wrote $OUT"

# The inline payload: one review, one comment per finding, each anchored to a line
# GitHub will actually accept. Built every run so it can be read before it is posted.
REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo "")"
if [ -n "$REPO" ]; then
  python3 "$HERE/inline.py" --merged "$OUTDIR/merged.json" --meta "$OUTDIR/meta.json" \
    --repo "$REPO" --out "$OUTDIR/inline.json" || say "inline payload generation failed"
fi

# ---------------------------------------------------------------- stage 4: post
post() {
  [ "$POST" -eq 1 ] || { say "not posting (pass --post to offer it)"; return 0; }
  if [ "$ASSUME_YES" -ne 1 ]; then
    [ -t 0 ] || die "stage 4: --post needs a terminal to confirm, or pass --yes"
    printf '\033[33mPost this to %s as a public comment? [y/N] \033[0m' "$URL" >&2
    read -r reply
    case "$reply" in [yY]|[yY][eE][sS]) ;; *) say "not posted; $OUT kept"; return 0 ;; esac
  fi
  if [ "$INLINE" -eq 1 ]; then
    [ -s "$OUTDIR/inline.json" ] || die "stage 4: --inline needs $OUTDIR/inline.json"
    # "marker" is inline.py's, not GitHub's.
    jq 'del(.comments[].marker)' "$OUTDIR/inline.json" > "$WORK/inline.post.json"
    gh api "repos/$REPO/pulls/$PR/reviews" --input "$WORK/inline.post.json" >/dev/null \
      || die "stage 4: gh api reviews failed"
  else
    gh pr comment "$PR" --body-file "$OUT" || die "stage 4: gh pr comment failed"
  fi
  say "posted to $URL"
}
post
