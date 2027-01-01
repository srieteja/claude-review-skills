---
name: pr-review
description: Adversarial multi-model review of a GitHub PR — finders (default Opus 5.5) find defects, a refuter (default Gemini 4 Hydrogen) tries to refute each against the PR-head source, and only survivors are reported, plus a plain-language brief for the reviewer only. Use when the user asks to review a PR, validate review findings, explain what a PR is doing, or says "/pr-review <number>"; pass --sonnet when they ask for a cheaper run. For the uncapped two-finder preset, see /intense-review.
---

# Adversarial PR review

`~/.claude/skills/pr-review/pr-review.sh` does the work: launch it, read the result, handle posting.
**Run it from inside the repo under review** — `ROOT` and the output path come from your cwd.

## Run it

```bash
~/.claude/skills/pr-review/pr-review.sh <PR-NUMBER> --keep
```

- **Launch in the background** (Claude Code: `run_in_background: true`) and poll the log; it runs past the foreground Bash cap. `--keep` preserves the work dir for diagnosis.
- Slices are cached against the head SHA, so a rate-limited run resumes on re-run. `--no-cache` forces a clean review.
- Before trusting a change to the toolkit itself, run `offline-test.sh` (stubs every model, free).

Output: `~/.reviews/<pr-author>/<repo>/<N>/` — `pr<N>-review.md`, `merged.json` (findings joined with verdicts) and `meta.json` (head SHA the line numbers resolve against). `PR_REVIEW_DIR` moves the store. Read the report before saying anything about it.

### Models

- Picked from what the machine reaches (claude signed in, agy signed in, an `OLLAMA_API_KEY` ollama.com accepts), ranked in `lib/models.tsv`, preferring a refuter of another family than the finder's. `REVIEW_SKILLS_MODELS=manual` skips the probes; `PR_REVIEW_FINDERS` / `PR_REVIEW_REFUTER` pin either role.
- A same-family refuter is flagged in the report; a run never fails for want of a second family. Without claude, the brief is skipped.
- Stage 1 default: `claude-opus-5-5` at `--effort medium` (`PR_REVIEW_S1_MODEL`, `PR_REVIEW_S1_EFFORT`; effort applies on the anthropic transport only).
- `--sonnet` (user says "with sonnet" or "cheaper", or balks at a run's cost): finder `claude-sonnet-5-5` (`PR_REVIEW_SONNET_MODEL`), half Opus's per-token price; overrides `PR_REVIEW_FINDERS` with a warning. No measured recall: a zero-finding `--sonnet` run is suggestive, not a clean bill of health.

### When Opus is unavailable

`PR_REVIEW_TRANSPORT=ollama` routes **stage 1 only** to ollama.com; stage 2 is unchanged.

```bash
PR_REVIEW_TRANSPORT=ollama PR_REVIEW_S1_MODEL=glm-5.3-flash \
  ~/.claude/skills/pr-review/pr-review.sh <PR-NUMBER> --keep
```

- Needs `OLLAMA_API_KEY`. **The diff and every source file the model opens leave this machine** for a third party; say so before pointing it at anything sensitive.
- Lower tier of evidence: measured recall **1 of 6** (~17%). An empty result means almost nothing (a zero-finding run prints a warning, not "No findings"). **Re-run on the default transport before treating a PR as reviewed.**
- No dollar cap (`--max-budget-usd` does not apply): `PR_REVIEW_S1_TIMEOUT` (default 25m; positive `N`, `Ns`, `Nm`, `Nh`) is the ceiling.

### Finders, refuter, burden

| env | default | shape |
|---|---|---|
| `PR_REVIEW_FINDERS` | the single default finder above | space-separated `transport:model[@effort]`, one per transport (`anthropic`, `ollama`, `agy`); `agy` takes no `@effort` |
| `PR_REVIEW_REFUTER` | best reachable of another family, `agy:gemini-4-hydrogen-high` first | `agy:<model>`, `anthropic:<model>` or `ollama:<model>`. An `anthropic` or `ollama` refuter, also as a link of the default chain, needs `timeout` or `gtimeout` |
| `PR_REVIEW_REFUTER_FALLBACK` | unset. With no `PR_REVIEW_REFUTER` / `PR_REVIEW_GEMINI_MODEL` pin: a chain of the picked refuter, then the other reachable `regular` refuters in `lib/models.tsv` (can reach ollama.com). Pinned agy refuter, standalone `refute` or `/intense-review`: `claude-opus-4-6-thinking` | when set: agy models tried in order on quota (429), and no chain; `""` pins the refuter. `anthropic` and `ollama` chain links also move on at 401/402/403. `PR_REVIEW_REFUTER_CHAIN` (`transport:model[@effort]` list) overrides both. Each verdict records its `.model` |
| `PR_REVIEW_JOBS` / `PR_REVIEW_STAGE1_JOBS` | `8` validators / `5` slices per transport | positive integers, anything else refused at start-up |
| `PR_REVIEW_REFUTE_TIMEOUT` | `8m` | one validator call; positive `N`, `Ns`, `Nm`, `Nh` (`0` refused). A timed-out call is retried like any failure |
| `PR_REVIEW_AGY_TIMEOUT` | unset | deprecated name of `PR_REVIEW_REFUTE_TIMEOUT`, used when that is unset |
| `PR_REVIEW_BURDEN` | `strict` | `strict`: an unverifiable claim counts as REFUTED. `evidence`: refuting needs quoted counter-evidence, an unresolved claim stays in as UNVERIFIABLE (`burden/`) |
| `PR_REVIEW_BUDGET_USD` | `8.00` per anthropic slice (runaway guard) | `none` removes the cap; `PR_REVIEW_S1_TIMEOUT` is then the only ceiling |

- After the feature slices, a **test pass** reviews files matching `PR_REVIEW_TEST_RE` (default `(^|/)tests?/|_test\.dart$`) in `t01`… slices (finding ids `t`-prefixed): do the tests test what the PR claims.
- With several finders, ids are prefixed by transport (`anthropic.c01-F1`), coverage gaps are per finder, and findings on the same file within 3 lines cite each other as **Also reported as**. `/intense-review` is the two-finder preset.

## Styles

`--style <name>` (or `PR_REVIEW_STYLE`) inlines the checklist `styles/<name>.md` into every finder and refuter prompt; the first is `architect` (`styles/architect.md`). The name must match `[a-z0-9][a-z0-9_-]*` and resolves only inside `styles/`; invalid or unknown exits 1 before any spend and lists the styles. A style is what must hold; a persona is how a reviewer reads. The two compose.

## Reviewing through a persona

```bash
PR_REVIEW_FINDERS=ollama:<model> PR_REVIEW_REFUTER=ollama:<model> \
  ~/.claude/skills/pr-review/pr-review.sh <PR-NUMBER> --no-brief --persona <profile>.md --keep
```

The profile's `## Reviewer prompt` section is added to each finder prompt, with extra classes in scope (tests, docs, version, shape, convention). The brief and refuter never see the profile. Personas: `~/work/personas/<name>-reviewer.md`, built from a reviewer's history and rebuilt daily by an out-of-repo job.

- **Local only.** `--post`, `--inline`, `--yes`, `--findings` are refused; no fix PR.
- **Output:** `<store>/<author>/<repo>/<N>/persona-<name>/` (`<name>` = basename minus `.md`), cached apart.
- **Limits:** file ≤ 256 KiB, section ≤ 16 KiB; no `<<<PERSONA` / `>>>END PERSONA` markers (any case), NUL, or control characters other than tab and newline (CRLF is refused).
- **Ollama:** the persona text leaves for ollama.com with the diff; the finder runs without GitHub credentials.
- Refuter accuracy on the lens classes is unmeasured.

## The brief

`pr<N>-explainer.md`, beside the report: what the PR does, with a Mermaid diagram, written from the diff and author's description alone. Lead with it when reporting back, if this run wrote or reused one.

- **It is never posted** (neither `--post` nor `--inline` sends it).
- It has read no source: nothing in it is a finding, and where it and the review disagree, trust the review.
- `--no-brief` skips it; `PR_REVIEW_BRIEF=0` (config file or environment) skips it for every run, and with it the diagram check. A failed brief never fails the review. Cached per head SHA, prompt and model.
- `PR_REVIEW_BRIEF_MODEL` (default `claude-sonnet-5-5`), `PR_REVIEW_BRIEF_EFFORT` (`medium`), `PR_REVIEW_BRIEF_BUDGET_USD` (`1.00`, runaway guard). `PR_REVIEW_CHUNK_BYTES` (slice size) is the real cost control.

## Refuting on its own

Stage 2 alone, for findings that already exist (hand-written, someone else's report, a re-check after the branch moved). Writes `<work>/verdicts/<id>.json`.

```bash
~/.claude/skills/pr-review/refute --findings f.json --tree <dir> --root <repo> --work <dir> \
  [--transport agy|anthropic|ollama] [--model <id>] [--burden strict|evidence]
```

- `--root` is required: the repo it guards. agy does not reliably stay inside the tree (`FINDING-agy-ignores-tree.md`).
- Exit 3: every claim has a verdict (still good), but scratch was quarantined into `<work>/escaped`.
- **The quarantine moves any new untracked file in `--root`, whoever wrote it, and `<work>` is deleted at the end of the run** — don't run stage 2 while another session is writing into the repo (DESIGN.md, Open issues).
- `--transport anthropic --model <id>`: `claude -p` on your Claude login, read-only, at most `medium` effort. `anthropic` and `ollama` refuters need `timeout` or `gtimeout`.
- Exit 1: refused (bad input, missing prerequisite), or a tracked file in `--root` changed during the run, whoever changed it; then nothing is moved or reverted. `pr-review.sh` stops at stage 2.
- Never fewer verdicts than claims: a validator that failed twice yields `ERROR`, an unchecked claim, not a passing one.

## Report back

In this order:

1. **The brief**, condensed, with its diagram. Leave both out when the brief was skipped (`--no-brief`, `PR_REVIEW_BRIEF=0`) or failed, and the diagram when the brief has none. Any explainer there is then an earlier run's: never use it.
2. **Bucket counts** — confirmed / disputed / refuted / error.
3. **Confirmed findings** as a table.
4. **The exact payload** that would be posted, if the user is deciding whether to post: `inline.json`'s anchors (file, line, bucket), not a paraphrase.

Look at these, don't just relay them:

- **ERROR verdicts:** the claim was never checked. Say so; not a soft pass.
- **Refuted findings** (collapsed section): skim them and flag any refutation that looks wrong — the one failure the pipeline cannot detect.
- **Incomplete-coverage banner:** slices failed and those files were never reviewed. Lead with it, and re-run to fill the gap.

## Findings are held, and the fix pipeline

`/pr-review` and `/intense-review` never fix, push or open anything. The record is the report, `merged.json`, `meta.json` and `inline.json` in the store. A fix belongs to `/peer-review` (see `peer-review/SKILL.md`) or hand work. A CONFIRMED finding is a claim to verify, not a patch to land.

`/peer-review` runs `autofix.sh` in prepare mode, so a human reads the fix before `--ship` opens it; `PR_REVIEW_FIX_AUTHORS` (alias `PEER_REVIEW_FIX_AUTHORS`, default none) decides whether it prepares one at all.

`autofix.sh <pr-number> <sha> <repo-dir> <outdir>` (see its header; rationale in `peer-review/DESIGN.md`):

1. No record pinned to the full `<sha>` in `meta.json`, or no CONFIRMED finding -> `STATUS=none`.
2. Refuses (exit 1, no STATUS, before any spend) when `origin`'s push URL isn't the PR's repo, the PR is from a fork, or it is no longer open. The trunk and lint lanes differ (below).
3. Branch `fix/pr<N>-review-findings-<sha12>` already has a PR (any state) -> `STATUS=exists:<url>`. A fix PR for an earlier head never blocks.
4. PR head moved since the review -> `STATUS=stale`, exit 1. Then `dart` or `flutter` missing from `PATH` -> exit 1.
5. `claude -p` implements all confirmed findings unattended in a throwaway clone at the SHA with no `origin` (only a patch comes back): tools `Read Edit Write Glob Grep` plus `flutter`/`dart` `test` and `pub get` and `dart analyze`; your settings, hooks and MCP stay out. It fails closed: a non-zero exit, an `is_error` result (budget or turn cap) or no change means no PR.
   - `AUTOFIX_MODEL` (default `claude-opus-5-5`), `AUTOFIX_EFFORT` (default `medium`; never above it), `AUTOFIX_BUDGET` (USD, default `8.00`, `none` uncaps), `AUTOFIX_CLAUDE` (binary). The model prints as `IMPLEMENTER=`.
   - `AUTOFIX_STANDARDS` files are inlined into its task (default `SE.md` and `SECURITY.md` under `$HOME/work`; a missing one is skipped with a warning).
   - `AUTOFIX_IMPLEMENTERS` (default `claude ollama`) is tried in order. **A `claude` that is rate-limited (429, usage limit) or refused (401/402/403) hands the task (standards files included) and code to ollama.com** if `OLLAMA_API_KEY` is set (`AUTOFIX_OLLAMA_MODEL`, default `glm-5.3`; shows as `IMPLEMENTER=ollama:<model>`). To prevent it, set `AUTOFIX_IMPLEMENTERS=claude` in the environment (the config file can supply the key but not this).
6. **Gate** on a fresh worktree at the SHA. Any failure, or an unclean apply, means no PR.
   - Refused: anything under `.github/`; a file outside every `pubspec.yaml` package; Dart code, `pubspec*.yaml` or `analysis_options.yaml` in a package without `test/` (its docs pass ungated; a docs-only patch gates nothing and says so).
   - A rename counts as both paths: the package a file leaves is gated too, and a workflow can't leave `.github/` by renaming.
   - Each touched package with `test/`: `flutter pub get`, then `flutter test --concurrency=1` (`dart test --concurrency=1` without `sdk: flutter`).
   - `AUTOFIX_ANALYZE_ONLY` (space-separated dir globs, default `tests/*`, empty tests all): `flutter pub get && dart analyze --fatal-infos` instead (live-rig packages); the PR body names them.
7. Commits exactly the staged patch, pushes the fix branch to `origin`'s push URL (never forced, no tags) and opens a PR against the reviewed PR's head branch.
   - The title is fixed per lane and never names a finding or defect. The body is one bullet per finding (`file:line` + the claim's first sentence), with word-initial `@`s defused; no headings, footer or mechanism.
8. A fix branch already on origin with no PR is reused only if it is one commit on `<sha>` with this exact tree; otherwise exit 1, naming the `git push origin --delete` to run after you have looked. A one-shot re-run usually differs: open the PR by hand or delete the branch. A ship re-run resumes.

stdout is the protocol; progress goes to stderr:

| line | meaning | exit |
|---|---|---|
| `STATUS=none` | no record for `<sha>`, or no confirmed findings in this lane; lint: nothing at `AUTOFIX_LINT_LEVEL` in the touched packages | 0 |
| `STATUS=exists:<url>` | a fix PR is already there | 0 |
| `STATUS=prepared` | frozen, nothing pushed (prepare mode) | 0 |
| `STATUS=opened:<url>` | fix PR is open | 0 |
| `STATUS=dropped` | trunk lane: nothing to fix on trunk, the defect is the PR's own | 0 |
| `STATUS=stale` | stacked lane: head moved since the review (a watcher marks that head seen, so it reviews the new one) | 1 |
| `STATUS=retarget` | stacked lane, ship: the PR merged after prepare; re-run for the trunk lane | 1 |
| `STATUS=deferred` + `RESUME_AT=<epoch>` | every implementer tried was rate-limited, refused (401/402/403) or skipped, at least one rate-limited (any other failure exits 1); re-run from then | 75 |
| `REVIEWER=requested\|skipped\|failed:<login>` | after `opened`, when `AUTOFIX_REVIEWER` is set | 0 even if `failed` |
| `IMPLEMENTER=<model>\|dart fix\|unknown` | before `prepared`/`opened`: who wrote the patch (ship: the one frozen at prepare, `unknown` if not recorded) | — |

Every other failure (guard, implementer, test gate, push, `pr create`, mismatched fix branch) prints no STATUS and exits 1.

| env | effect |
|---|---|
| *(unset)* | `AUTOFIX_MODE` unset, one shot: implement, test, self-gate (`pr_gate.py lint` -> `review` -> `check`) on the gate tree, push and open. Run by hand; no review engine calls it. |
| `AUTOFIX_MODE=prepare AUTOFIX_FROZEN=<dir>` | implement and gate, freeze `fix.patch`, `title`, `body.md`, `sha`, `gatetree`, `gatesha` into `<dir>`, print a **GATE brief** to stderr (repo, head, `BODY=`, `NOTES=`, base, the `pr_gate.py lint` / `review` commands). You write `NOTES`; autofix never invents gate notes. Nothing is pushed. |
| `AUTOFIX_MODE=ship AUTOFIX_FROZEN=<dir>` | re-apply the frozen patch (no model re-run), re-gate unless unchanged since prepare's passing gate (lint always re-gates), require the gate tree to match and `pr_gate.py check` to pass on its commit, push that exact commit, open with the frozen title and body (edits to `body.md` are posted). Blank `title`, vanished gate tree or failed check is refused before any push. |
| `AUTOFIX_GATE_TREE_DIR` | default `$HOME/work/.gate-tree` (stable, since stamps bind to the path); must resolve under `PR_GATE_ROOT` (default `$HOME/work`). Empty, `/` or out-of-root is refused before anything is deleted. |
| `PR_GATE_PY` | the checker ship runs (default `$HOME/work/skills/pr-gate/pr_gate.py`). |
| `AUTOFIX_REVIEWER=<login>` | request their review once open; skipped for yourself and bots. |
| `AUTOFIX_LANE=stacked\|trunk` | `stacked` (default): findings `route` labels introduced, on the PR's head branch. `trunk`: the `pre-existing` ones (all once merged), on the tip of `baseRefName`, branch `fix/pr<N>-preexisting-<sha12>`; skips the stale and fork guards, asks the PR's author to review, names who last touched each line (no `@`); freezes `base` = `<branch> <sha>`. A closed, unmerged PR is refused in both. |
| `AUTOFIX_TRUNK_REVIEWER=blame` | trunk lane: request whoever last touched the first cited line (the author if blame finds no one). |
| `AUTOFIX_LANE=lint` | no findings needed: on the trunk base, `dart fix --apply --code=…` for analyzer codes at `AUTOFIX_LINT_LEVEL` in each touched package, model only for the rest (`IMPLEMENTER=dart fix` if never run). Gate adds: every targeted issue gone, none added. Branch `fix/pr<N>-lint-<sha12>`, PR's author asked. |
| `AUTOFIX_LINT_LEVEL=warning\|info` | lint lane: lowest severity cleared (default `warning`). |

- **Stacked lane, every mode:** `STATUS=stale` if the head moved since the review (for ship, since prepare).
- **Ship reads only the frozen files:** re-running the review in between can't change what posts.

`AUTOFIX_DRY_RUN=1` runs through the test gate and stops (no push, no PR):

```bash
AUTOFIX_DRY_RUN=1 ~/.claude/skills/pr-review/autofix.sh <N> <sha> <repo-dir> ~/.reviews/<author>/<repo>/<N>
```

Free stubbed suites: `autofix-test.sh` (the paths above), `refute-test.sh` (the refuter's quota fallback).

## Posting

### What touches GitHub

| Stage | Call | Writes? |
|---|---|---|
| 0 | `gh pr view`, `gh pr diff` | no |
| report | `gh repo view`; `inline.py` runs `gh api repos/…/pulls/N/files` every run | no |
| 4 | `gh api …/reviews` (`--inline`) or `gh pr comment` | **only with `--post`**, and it asks first unless `--yes` |

### Posting a report

**Never post unprompted.** This is a public comment on an upstream repo: ask every time; a yes on one PR never carries to the next.

```bash
~/.claude/skills/pr-review/pr-review.sh <PR-NUMBER> --post
```

`--post` re-runs the pipeline. To post a report that already exists, confirm with the user, then:

```bash
gh pr comment <PR-NUMBER> --body-file ~/.reviews/<author>/<repo>/<N>/pr<N>-review.md
```

### Inline

`--inline` posts one review with each finding anchored to its line. Every run writes the payload to `<OUTDIR>/inline.json`, so what you show the user is what gets sent:

```bash
gh api repos/<owner>/<repo>/pulls/<N>/reviews --input ~/.reviews/<author>/<repo>/<N>/inline.json
```

| Bucket | When | Where it lands |
|---|---|---|
| inline | line inside a right-side hunk | anchored there |
| nearest | file in the diff, line not, hunk within 20 lines | nearest in-hunk line, **true location stated in the body** |
| body | file not in the diff, no hunk within 20 lines, or verdict `ERROR` | the review's top-level body |

Never move a line number silently, and `ERROR` never goes inline. The event is `COMMENT`, not `REQUEST_CHANGES`; `commit_id` is pinned to the reviewed SHA.

## When it goes wrong

| Symptom | Cause and action |
|---|---|
| `STATUS=deferred`, `RESUME_AT=<epoch>`, exit 75 | a stage-1 finder hit an account limit; no report. Re-run from `RESUME_AT` (finished slices are cached): the reset plus 60s, else now + `AUTOFIX_DEFER_FALLBACK` seconds (default 18000) |
| `stage 1: every slice failed` | usually a rate limit (look for 429 in `$WORK/chunks/*.json`); re-run later, cached slices are not re-paid |
| One slice `FAILED` | its files went unreviewed; re-run to retry it |
| `stage 1: no findings.json was written` | the model answered in prose; re-run, and if it repeats `review.prompt` needs tightening |
| Everything CONFIRMED | the refuter has stopped discriminating: run `selftest.sh` (`fixtures/fake-mechanism.json` must be REFUTED) before trusting any output |
| Everything REFUTED | usually a tree mismatch; check the report's head SHA matches the PR |
| `ERROR` verdicts | read `$WORK/claims/<id>.err.<attempt>`. Timeout: raise `PR_REVIEW_REFUTE_TIMEOUT`, or `agy:gemini-4-hydrogen-medium` is the faster tier (changing the configured refuter is the owner's call) |
| `one finder per transport` | `PR_REVIEW_FINDERS` names a transport twice |
| Many `UNVERIFIABLE` | evidence burden only: unchecked claims, not confirmed ones; read each reason |

## Design notes

Every model reads a clone at the PR head SHA, never the local working tree; one validator call per claim; the validator is told to refute, not validate. Why: `DESIGN.md`.
