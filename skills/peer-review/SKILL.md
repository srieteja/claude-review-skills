---
name: peer-review
description: Adversarial review of a teammate's GitHub PR that ends in exactly one of three decisions — approve, a companion fix PR stacked on theirs (only for authors on PR_REVIEW_FIX_AUTHORS, none by default), or request changes. Regular pr-review by default; intense-review only when asked (`--intense`), and then it fails rather than falling back if its third-family refuter isn't ready. Two steps with a human check in between — prepare (review, decide, freeze) and ship (post exactly what was frozen). Use when the user says "/peer-review <number>" or asks to review, approve, or fix a PR for its author.
---

# Peer review

A review, then one decision, frozen for a human to read before anything goes public. Read
`~/.claude/skills/intense-review/SKILL.md` and `~/.claude/skills/pr-review/SKILL.md` for the engines,
and the fix-pipeline section of the latter for `autofix.sh`. This file covers only what
the wrapper adds.

```mermaid
flowchart LR
  A[preflight] -->|open, human, not yours, same repo| P{--intense asked?}
  P -->|yes, refuter ready| I[intense-review]
  P -->|yes, not ready| X2[exit 1, nothing reviewed]
  P -->|no, the default| R[pr-review, own models]
  I --> V{every finding checked?<br/>every slice read?}
  R --> V
  V -->|no| X[exit 1, nothing decided]
  V -->|0 CONFIRMED| AP[approve]
  V -->|CONFIRMED, fix author| F[autofix prepare]
  V -->|CONFIRMED, anyone else| RC[request-changes]
  F -->|prepared| FX[fix]
  F -->|refused for any other reason| RC
  AP & FX & RC --> H{{user reads decision/}}
  H -->|--ship| S[post review pinned to SHA / open fix PR]
```

## Run it

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> [--no-cache|--keep|--findings f|--jobs n|--style name]
```

- `--style <name>` picks a review style from `styles/` (see `pr-review`). `--persona` is refused here: a frozen decision comes from the neutral review.
- **Launch in the background.** In Claude Code use `run_in_background: true`. An intense review runs slices of up to 60m per finder.
- **Run from inside the PR's repository**, outside the Claude Code sandbox (`gh` reads its token from the keychain), with `dart` and `flutter` on `PATH` (a fix's test gate needs both). A fix needs `origin`, including any push URL, to be the PR's repo.
- **Env:**

| var | effect |
|---|---|
| `PEER_REVIEW_ENGINE` | `regular` (default) or `intense`; `--intense` on the command line is the same as `intense` and wins over `regular` |
| `OLLAMA_API_KEY` | absent, with the intense refuter on ollama and intense asked for: the run fails (regular never probes) |
| `PR_REVIEW_FIX_AUTHORS` (alias `PEER_REVIEW_FIX_AUTHORS`) | who gets a fix PR instead of a change request. Default none; space- or comma-separated, case-insensitive; empty for none. The engine never fixes: it reviews and holds the findings, and the fix PR opens only from prepare/`--ship` |
| `AUTOFIX_LINT=1` | adds the lint lane: `LANE=lint`, frozen in `autofix/lint/`, a fix PR clearing `dart analyze` issues on the PR's base in the packages it touches (`AUTOFIX_LINT_LEVEL`, see pr-review's `autofix.sh` section). Off by default |
| `PR_REVIEW_INTENSE_REFUTER` | the intense refuter (default: resolved, as `/intense-review` does). Probed only when intense is asked for. On ollama it is probed; of a finder's own family, or unanswered, an asked-for intense run fails |
| `PR_REVIEW_INTENSE_DIR`, `PR_REVIEW_DIR` | the two stores (default `~/.reviews/_intense`, `~/.reviews`) |

- **Refused before any spend:** a bot author, your own PR, a PR closed unmerged, `--post`/`--inline`/`--yes` (ship posts), `--sha` (the decision is about the live head).

## Before you run it, tell the user

- **The engine is picked before any spend**, printed as `ENGINE=intense|regular`: regular by default; intense only when asked (`--intense`), and then only if its resolved refuter is of a family no finder is from and, on ollama, answers a 1-token call -- otherwise the run exits 1 with nothing reviewed. On intense, intense-review's warning applies: cost is uncapped, and the diff and claims may go to ollama.com. The regular review resolves its own models; `PR_REVIEW_FINDERS` / `PR_REVIEW_REFUTER` pins are not passed to it.
- **For a fix author, a CONFIRMED finding means an implementer (`claude -p`, or ollama when claude is limited) writes code** from LLM findings about someone else's PR, and prepare runs it (accept-edits, with `dart`/`flutter` `test`, `pub get` and `dart analyze` as its only shell, in a throwaway clone, then `flutter pub get && flutter test`, or `dart test` for a package that does not use Flutter, or `dart analyze` for a live-rig pack under `tests/`) before anyone reads it. `AUTOFIX_MODEL` picks the model (default `claude-opus-5-5`), and prepare prints it as `IMPLEMENTER=`. The gate is Dart-only: a patch touching `.github/` or a file outside every package is refused, and the decision falls back to request-changes.

**Implementers.** `AUTOFIX_IMPLEMENTERS` (default `claude ollama`) is tried in order: one whose account is rate-limited hands the task to the next, and `ollama` needs `OLLAMA_API_KEY` and runs `AUTOFIX_OLLAMA_MODEL`. Only when every one is limited does prepare defer (exit 75). `RESUME_AT` is the rejected window's reset plus 60s, or `AUTOFIX_DEFER_FALLBACK` seconds (default 18000) from now when the limit names none.

## What prepare ends in

| stdout | meaning |
|---|---|
| `STATUS=prepared` + `DECISION=approve` | nothing CONFIRMED, every finding checked, every slice reviewed. UNVERIFIABLE findings don't block it — say so when relaying. |
| `STATUS=prepared` + `DECISION=fix` | a frozen fix in `autofix/`; on a merged PR, the trunk lane's in `autofix/trunk/` |
| `STATUS=prepared` + `DECISION=request-changes` | CONFIRMED findings, frozen into `decision/body.md` |
| `STATUS=stale` / `STATUS=exists:<url>` | from autofix: the head moved, or a fix PR for this head already exists (one for an earlier head doesn't count). Nothing decided. |
| `LANE=<lane> STATUS=…` | one line per fix lane beside the decision: `stacked` (the fix above), `trunk` (confirmed findings already on the PR's base, frozen in `autofix/trunk/`, a fix PR against trunk), `lint` (with `AUTOFIX_LINT=1`). A side lane that fails or drops is reported, never the decision's outcome. |
| `STATUS=deferred` + `RESUME_AT=<epoch>` (exit 75) | every implementer is rate-limited (429, quota). Nothing decided or frozen, and never a request-changes: re-run after `RESUME_AT` (the review is cached; only the fix lane reruns). |
| `STATUS=merged-clean` | the PR merged with nothing confirmed, or the trunk lane found nothing left on its base. Nothing decided. (A trunk fix PR already open: `STATUS=exists:<url>`.) |
| exit 1 | refused, failed, a finding left unchecked (`ERROR` or no verdict), or a clean review that skipped slices. Nothing decided — re-run. |

- **Lanes:** only findings the PR introduced decide approve/fix/request-changes; pre-existing ones (`route: pre-existing`) go to the trunk lane, whoever the author. A merged PR has only the trunk lane, decided `fix`. A fork PR gets request-changes instead of a stacked fix.

Re-running prepare discards any earlier decision and fix in both stores, whatever the new run ends in.

## Between prepare and ship (don't skip this)

Show the user, from `<store>/<author>/<N>/` (the store `ENGINE=` named):

| decision | files |
|---|---|
| any | `pr<N>-review.md`: the findings |
| approve, request-changes | `decision/body.md`: the exact review text. Offer to edit it. |
| any, with a trunk lane | `autofix/trunk/{fix.patch,title,body.md}` |
| fix | `autofix/fix.patch` (read it for anything beyond the findings: network calls, CI or config edits, deleted tests), `autofix/title`, `autofix/body.md` |

For a fix, prepare also prints a **GATE brief** to stderr: the gate tree, its head SHA, `BODY=`, `NOTES=`, the base branch and the exact `pr_gate.py lint` / `review` commands. Write `NOTES` (autofix never invents gate notes), run the two commands on the gate tree, and fix any finding before ship. Ship runs `pr_gate.py check` and refuses to push unless both gates passed on that exact commit.

Check the public text: an `@` that starts a word in finding text already carries a word joiner, so it pings no one, but any `@` you add will. Each `#N` cross-references; don't add closing keywords.

**Ship only on an explicit yes.** It posts a public review or opens a public PR and pings the author.

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> --ship
```

- **approve / request-changes** post one review via `gh api …/pulls/<N>/reviews` with `commit_id` pinned to the reviewed SHA, then write `decision/posted`.
  - `STATUS=approved:<url>` / `STATUS=changes-requested:<url>`: give the link.
  - `STATUS=exists:<url>`: already posted; nothing sent.
  - `STATUS=stale`, exit 1: the author pushed since the review. Re-run prepare.
  - A blank `body.md` on request-changes is refused.
- **fix** runs autofix's ship (see pr-review's SKILL.md and `autofix.sh`'s header) per lane, stacked then trunk: `LANE=<lane> STATUS=opened:<url>`, then `REVIEWER=requested|skipped|failed:<login>`. `failed` usually means the author lacks repo access — say so, don't retry.
- **A decision in both stores** is refused ("both"). Re-run prepare.
- **Each lane ships on its own:** the stacked lane asks the PR's author; trunk asks no one unless autofix's blame finds a reviewer. A lane that fails exits 1 and the rest still go; a re-ship sends only what didn't.
- **`decision/posted`** holds the review or stacked fix-PR URL; `decision/posted.<lane>` each other lane's. A second ship prints `STATUS=exists:<url>` (`LANE=<lane> STATUS=exists:<url>` for a lane).
- **A review frozen while open, merged since:** `STATUS=merged`, exit 1, nothing posted. Re-run prepare.

## Overriding the decision (`--decide`)

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> --decide approve|request-changes|fix [--body-file f]
```

This re-freezes a different decision from the review already on disk. It never re-reviews and never posts. Ship it afterwards as usual.

| case | behavior |
|---|---|
| `fix` | runs autofix prepare **regardless of `PR_REVIEW_FIX_AUTHORS`**: a human chose this. It needs at least one CONFIRMED finding in its lane (stacked while open, trunk once merged); a fork PR has no stacked lane. After a `LANE=stacked STATUS=retarget`, when no other lane has gone out, `--decide fix` re-freezes it on trunk and drops the stacked lane; once one has, it's refused and the stacked findings need a follow-up by hand. If autofix refuses, the earlier decision stands (exit 1). |
| `request-changes` | the body comes from the CONFIRMED findings, or from `--body-file`. With neither, it is refused. |
| `approve` | the stacked fix is dropped; trunk and lint lanes stay, independent of the decision |
| refused | anything but `fix` on a merged PR, after ship (`posted` exists), when the PR is already decided that way with no new body, `--body-file` with `fix`, or alongside `--ship` or review options |

While prepare or `--decide` runs, `<store>/<author>/<repo>/<N>/running` holds its pid. A dashboard reads it to tell a live run from a crashed one.

## Daily learn distill

`review_learn.py daily --since <ts>` distills the human ship events since `<ts>` into rule changes for the body writer and writes `learn/daily/<date>.md` under the learn store: the rules applied and rejected, the `errors.log` tail, and any model substitution. It picks its model from the `verify` rows of the model table.
