---
name: peer-review
description: Adversarial review of a teammate's GitHub PR that ends in exactly one of three decisions — approve, a companion fix PR stacked on theirs (only for authors on PR_REVIEW_FIX_AUTHORS, none by default), or request changes. Regular pr-review by default; intense-review only when asked (`--intense`), failing rather than falling back. Prepare, human check, then ship exactly what was frozen. Use when the user says "/peer-review <number>" or asks to review, approve, or fix a PR for its author.
---

# Peer review

A review, then one decision, frozen for a human to read before anything goes public. Engines:
`~/.claude/skills/intense-review/SKILL.md` and `~/.claude/skills/pr-review/SKILL.md`; `autofix.sh`: the latter's
fix-pipeline section. This file covers only what the wrapper adds.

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
  RC -->|a lesson covers every finding| AP
  AP & FX & RC --> H{{user reads decision/}}
  H -->|--ship| S[post review pinned to SHA / open fix PR]
```

## Run it

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> [--no-cache|--keep|--findings f|--jobs n|--style name]
```

- `--style <name>`: see pr-review's Styles. `--persona` is refused: a frozen decision comes from the neutral review.
- **Launch in the background** (Claude Code: `run_in_background: true`).
- **Run from inside the PR's repository**, outside the Claude Code sandbox (`gh` reads its token from the keychain), with `dart` and `flutter` on `PATH` (a fix's test gate). A fix needs `origin`, including any push URL, to be the PR's repo.
- **Env:**

| var | effect |
|---|---|
| `PEER_REVIEW_ENGINE` | `regular` (default) or `intense`; `--intense` on the command line is the same as `intense` and wins over `regular` |
| `OLLAMA_API_KEY` | absent, with the intense refuter on ollama and intense asked for: the run fails (regular never probes) |
| `PR_REVIEW_FIX_AUTHORS` (alias `PEER_REVIEW_FIX_AUTHORS`) | who gets a fix PR instead of a change request. Default none; space- or comma-separated, case-insensitive; empty for none. The fix PR opens only from prepare/`--ship` |
| `AUTOFIX_LINT=1` | adds the lint lane: `LANE=lint`, frozen in `autofix/lint/`, a fix PR clearing `dart analyze` issues on the PR's base in the packages it touches (`AUTOFIX_LINT_LEVEL`, see pr-review's `autofix.sh` section). Off by default |
| `PR_REVIEW_INTENSE_REFUTER` | the intense refuter (default: resolved as `/intense-review` does). Probed only when intense is asked for |
| `PR_REVIEW_INTENSE_DIR`, `PR_REVIEW_DIR` | the two stores (default `~/.reviews/_intense`, `~/.reviews`) |

- **Refused before any spend:** a bot author, your own PR, a PR closed unmerged, `--post`/`--inline`/`--yes` (ship posts), `--sha` (the decision is about the live head).

## Before you run it, tell the user

- **The engine is picked before any spend**, printed as `ENGINE=intense|regular`. Intense only when asked, and only if its resolved refuter is of a family no finder is from and, on ollama, answers a 1-token call; otherwise exit 1, nothing reviewed. On intense, intense-review's warnings apply: cost is uncapped, and the diff and claims may go to ollama.com. The regular review resolves its own models; `PR_REVIEW_FINDERS` / `PR_REVIEW_REFUTER` pins are not passed to it.
- **For a fix author, a CONFIRMED finding means an implementer (`claude -p`, or ollama when claude is limited) writes code** from LLM findings about someone else's PR, and prepare runs it (accept-edits, its only shell `dart`/`flutter` `test`, `pub get` and `dart analyze`, in a throwaway clone, then the Dart test gate in pr-review) before anyone reads it. `AUTOFIX_MODEL` picks the model (default `claude-opus-5-5`), printed as `IMPLEMENTER=`. The gate is Dart-only: a patch touching `.github/` or a file outside every package is refused, and the decision falls back to request-changes.

**Implementers.** `AUTOFIX_IMPLEMENTERS` (default `claude ollama`) is tried in order: one whose account is rate-limited or refused (401/402/403) hands the task to the next, and `ollama` needs `OLLAMA_API_KEY`, runs `AUTOFIX_OLLAMA_MODEL` and sends the task and code to ollama.com (prevent with `AUTOFIX_IMPLEMENTERS=claude` in the environment). Prepare defers (exit 75) when every one tried was rate-limited, refused or skipped and at least one was rate-limited; any other failure exits 1. `RESUME_AT` is the rejected window's reset plus 60s, or `AUTOFIX_DEFER_FALLBACK` seconds (default 18000) from now when the limit names none.

## What prepare ends in

| stdout | meaning |
|---|---|
| `STATUS=prepared` + `DECISION=approve` | nothing CONFIRMED, every finding checked, every slice reviewed. UNVERIFIABLE findings don't block it — say so when relaying. Or CONFIRMED findings a lesson covers: an approve with notes (see Lessons). |
| `STATUS=prepared` + `DECISION=fix` | a frozen fix in `autofix/`; on a merged PR, the trunk lane's in `autofix/trunk/` |
| `STATUS=prepared` + `DECISION=request-changes` | CONFIRMED findings, frozen into `decision/body.md` |
| `STATUS=stale` / `STATUS=exists:<url>` | from autofix: the head moved, or a fix PR for this head already exists (one for an earlier head doesn't count). Nothing decided. |
| `LANE=<lane> STATUS=…` | one line per fix lane beside the decision: `stacked` (the fix above), `trunk` (confirmed findings already on the PR's base, frozen in `autofix/trunk/`, a fix PR against trunk), `lint` (with `AUTOFIX_LINT=1`). A side lane that fails or drops is reported, never the decision's outcome. |
| `STATUS=deferred` + `RESUME_AT=<epoch>` (exit 75) | every implementer tried was rate-limited (429, quota), refused (401/402/403) or skipped, at least one rate-limited. Nothing decided or frozen, and never a request-changes: re-run after `RESUME_AT` (the review is cached; only the fix lane reruns). |
| `STATUS=merged-clean` | the PR merged with nothing confirmed, or the trunk lane found nothing left on its base. Nothing decided. (A trunk fix PR already open: `STATUS=exists:<url>`.) |
| exit 1 | refused, failed, a finding left unchecked (`ERROR` or no verdict), or a clean review that skipped slices. Nothing decided — re-run. |

- **Lanes:** only findings the PR introduced decide approve/fix/request-changes; pre-existing ones (`route: pre-existing`) go to the trunk lane, whoever the author. A merged PR has only the trunk lane, decided `fix`. A fork PR gets request-changes instead of a stacked fix.

Re-running prepare discards any earlier decision and fix in both stores, whatever the new run ends in.

## Between prepare and ship (don't skip this)

Show the user, from `<store>/<author>/<repo>/<N>/` (the store `ENGINE=` named):

| decision | files |
|---|---|
| any | `pr<N>-review.md`: the findings |
| approve, request-changes | `decision/body.md`: the exact review text. Offer to edit it. |
| any, with a trunk lane | `autofix/trunk/{fix.patch,title,body.md}` |
| fix | `autofix/fix.patch` (read it for anything beyond the findings: network calls, CI or config edits, deleted tests), `autofix/title`, `autofix/body.md` |

For a fix, prepare also prints a **GATE brief** to stderr (gate tree, head SHA, `BODY=`, `NOTES=`, base, the `pr_gate.py lint` / `review` commands). Write `NOTES`, run both on the gate tree and fix any finding. Ship refuses to push unless `pr_gate.py check` passes on that exact commit.

Check the public text: an `@` that starts a word in finding text already carries a word joiner, so it pings no one, but any `@` you add will. Each `#N` cross-references; don't add closing keywords.

**Ship only on an explicit yes.** It posts a public review or opens a public PR and pings the author.

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> --ship
```

- **approve / request-changes** post one review via `gh api …/pulls/<N>/reviews` with `commit_id` pinned to the reviewed SHA, then write `decision/posted`.
  - `STATUS=approved:<url>` / `STATUS=changes-requested:<url>`: give the link.
  - `STATUS=exists:<url>`: already posted; nothing sent.
  - `STATUS=stale`, exit 1: the author pushed since the review. Re-run prepare.
  - `STATUS=lesson-off`, exit 1: the lesson behind this approval was turned off since. Nothing posted, and it stays refused even if the lesson comes back on; choose with `--decide`.
  - `STATUS=lesson-unreadable`, exit 1: whether that lesson is still on can't be read; stderr says why. Nothing posted. Repair the file it names and ship again, or choose with `--decide`.
  - `STATUS=unknown`, exit 1: the post failed or was interrupted, or, for an approval a lesson made, got no answer within `PEER_REVIEW_POST_TIMEOUT` seconds (default 60), so it may or may not be on the PR. Look there. If it isn't, `--decide` the same again and ship again; until then a re-ship posts nothing. That works with a fix lane already out too, and sends only the review.
  - A blank `body.md` on request-changes is refused.
- **fix** runs autofix's ship per lane, stacked then trunk: `LANE=<lane> STATUS=opened:<url>`, then `REVIEWER=requested|skipped|failed:<login>`. `failed` usually means the author lacks repo access — say so, don't retry.
- **A decision in both stores** is refused ("both"). Re-run prepare.
- **Each lane ships on its own:** the stacked lane asks the PR's author; trunk asks no one unless autofix's blame finds a reviewer. A lane that fails exits 1 and the rest still go; a re-ship sends only what didn't.
- **`decision/posted`** holds the review or stacked fix-PR URL; `decision/posted.<lane>` each other lane's. A second ship prints `STATUS=exists:<url>` (`LANE=<lane> STATUS=exists:<url>` for a lane).
- **A review frozen while open, merged since:** `STATUS=merged`, exit 1, nothing posted. Re-run prepare.

## Overriding the decision (`--decide`)

```bash
~/.claude/skills/peer-review/peer-review.sh <PR-NUMBER> --decide approve|request-changes|fix [--body-file f]
```

Re-freezes a different decision from the review on disk; never re-reviews, never posts. Ship as usual.

| case | behavior |
|---|---|
| `fix` | runs autofix prepare **regardless of `PR_REVIEW_FIX_AUTHORS`**: a human chose this. It needs at least one CONFIRMED finding in its lane (stacked while open, trunk once merged); a fork PR has no stacked lane. After a `LANE=stacked STATUS=retarget`, when no other lane has gone out, `--decide fix` re-freezes it on trunk and drops the stacked lane; once one has, it's refused and the stacked findings need a follow-up by hand. If autofix refuses, the earlier decision stands (exit 1). |
| `request-changes` | the body comes from the CONFIRMED findings, or from `--body-file`. With neither, it is refused. |
| `approve` | the stacked fix is dropped; an approval a lesson made keeps its notes and no longer needs the lesson; trunk and lint lanes stay, independent of the decision |
| refused | anything but `fix` on a merged PR, once anything went out (`posted` or `posted.<lane>` exists; the same decision after `STATUS=unknown` is taken while `posted` doesn't), when the PR is already decided that way with no new body (unless its post failed or got no answer, or a lesson made it: then what was frozen stands, edits included), `--body-file` with `fix`, or alongside `--ship` or review options |

While prepare or `--decide` runs, `<store>/<author>/<repo>/<N>/running` holds its pid. A dashboard reads it to tell a live run from a crashed one.

## Lessons from your own reviews

Your GitHub reviews of the PRs it decided on teach peer-review which severities you block a merge for. Two lessons, counted by code, no model: findings up to `low`, and up to `medium`, don't block.

- **Counting:** each PR is one case. You approved where it proposed request-changes: for. You requested changes too: against. Approving a PR that a lesson itself made an approval counts for nothing, since a lesson must not confirm itself. At 5 more for than against, a lesson turns itself on.
- **Effect:** a request-changes whose introduced findings are all covered becomes an approve with notes: the same findings, inline and in the body, on an approval. `decision/why` gives the counts, `decision/lesson.json` the lesson. Say so when relaying.
- **Never softened:** a high, unrated or possibly-security finding (`security` in the finder's output), or an incomplete review.
- **Nothing posts by itself:** `--ship` is still the only way out. `STATUS=lesson-off` there means the lesson was turned off since, `STATUS=lesson-unreadable` that this can't be read.
- **`review_learn.py sync`** fetches your reviews (reads GitHub only), the PRs asked least recently first; run it on a schedule. **`review_learn.py lessons`** prints both lessons and their PRs as JSON. A sync that could not read everything says so in one line on stderr, and keeps the last known reviews of what it missed.
- `PR_REVIEW_LEARN=off`, in the environment or `config.env`, records nothing, syncs nothing and applies no lesson. State: `PR_REVIEW_LEARN_DIR` (default `~/.local/state/pr-review/learn`).
