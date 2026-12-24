---
name: intense-review
description: Adversarial GitHub PR review with no dollar cap — Opus 5.5 and Gemini 4 Hydrogen find in parallel, glm-5.3-flash over ollama tries to refute every finding under an evidence burden. Use when the user says "/intense-review <number>" or asks for the deepest or most thorough review of a PR.
---

# Intense PR review

A preset over `~/.claude/skills/pr-review/pr-review.sh`: same stages, cache, report format and posting
rules. Read `~/.claude/skills/pr-review/SKILL.md` for everything not covered here.

## What it runs

| | intense | default `/pr-review` |
|---|---|---|
| finders (stage 1) | `claude-opus-5-5` **@medium** and `gemini-4-hydrogen-high` (via agy), run in parallel | `claude-opus-5-5` @medium |
| refuter (stage 2) | `glm-5.3-flash` via ollama.com | `gemini-4-hydrogen-high` via agy |
| burden | **evidence**: REFUTED needs quoted counter-evidence; an unresolved claim stays in as UNVERIFIABLE | **strict**: an unconfirmed claim counts as refuted |
| dollar cap | **none** | $8.00 per slice |
| per-slice ceiling | `PR_REVIEW_S1_TIMEOUT`, default **60m** | 25m |
| stage-1 parallelism | 4 slices per transport | 5 slices per transport |
| report store | `~/.reviews/_intense/<author>/<repo>/<N>/` | `~/.reviews/<author>/<repo>/<N>/` |

The two stores are separate, so an intense run never overwrites a default review of the same PR.

## Run it

```bash
~/.claude/skills/intense-review/intense-review.sh <PR-NUMBER> --keep
```

- **Launch in the background** (Claude Code: `run_in_background: true`), then poll the log; a run can take most of an hour.
- **Run from inside the repo under review.**
- **Wants `OLLAMA_API_KEY`** for its glm refuter: put it in `~/.config/review-skills/config.env` (mode 600), which every entry point reads. Without it a refuter of another reachable family is used.
- **Any `pr-review.sh` option passes through:** `--no-cache`, `--sha`, `--findings`, `--post`, `--inline`.
- **`--persona <file>`** (local-only reviewer lens) passes through too; see pr-review's "Reviewing through a persona".
- **The findings are held:** reported, never fixed (see pr-review's fix-pipeline section).

## Before you run it, tell the user

- **Cost is uncapped.** The only ceiling is the timeout, per slice per finder; a large PR means many slices × 2 finders.
- **Egress.** Every claim, plus every source file the refuter opens, is sent to ollama.com.
  - The refuter is limited to `Read`, but `Read` can still open absolute paths outside the review tree.
  - So a PR that injects instructions into it could make it read local files, such as `config.env` or SSH keys.
  - Don't point this at a PR you have reason to distrust.

## Reading the report

- **Finding ids carry the finder**, e.g. `anthropic.c01-F1` or `agy.c03-F2`.
  - When both finders flagged the same spot, the finding lists the other finder's id under **Also reported as**.
  - That is the strongest signal in the report.
- **UNVERIFIABLE lands in the disputed bucket and stays in the report:** real bugs the refuter couldn't trace and claims nobody could check. Read its reason for what it could not establish.
- **Treat Gemini findings against their cited line with suspicion.**
  - agy sometimes resolves paths against the live working tree instead of the PR head (`~/.claude/skills/pr-review/FINDING-agy-ignores-tree.md`).
  - The glm refuter checks each claim against the pinned tree.
- **ERROR verdicts, gap banners and refuted findings** get the same handling as in `/pr-review`.

## Overrides

| env | default |
|---|---|
| `PR_REVIEW_INTENSE_FINDERS` | the best reachable per transport, at most two, from `lib/models.tsv` — `anthropic:claude-opus-5-5@medium agy:gemini-4-hydrogen-high` with every backend reachable |
| `PR_REVIEW_INTENSE_REFUTER` | the best reachable of a family no finder is from — `ollama:glm-5.3-flash` with every backend reachable |
| `PR_REVIEW_INTENSE_DIR` | `~/.reviews/_intense` |
| `PR_REVIEW_S1_TIMEOUT` | `60m` |
| `PR_REVIEW_STAGE1_JOBS` | `4` |

The burden and the missing budget cap are fixed. Without them the preset is just a two-finder `/pr-review`.

## Before trusting a change to the refuter

```bash
PR_REVIEW_REFUTER=ollama:glm-5.3-flash PR_REVIEW_BURDEN=evidence ~/.claude/skills/pr-review/selftest.sh
```

- **Both fakes must come back REFUTED.** Under the evidence burden, the true claim may come back UNVERIFIABLE.
- **A fake that comes back UNVERIFIABLE means the burden has stopped discriminating.** Don't trust intense reports until it passes again.

## Posting

As `/pr-review`: never unprompted, ask every time. The report is at
`~/.reviews/_intense/<author>/<repo>/<N>/pr<N>-review.md`.
