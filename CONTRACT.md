# Integration contract

This is what a program built on top of these skills can rely on: a scheduler that reviews and ships unattended, a dashboard that reads the stores, or anything else that wraps the engine instead of forking it. Anything not listed here is internal and can change without notice.

`bin/review-skills test` runs `skills/peer-review/contract-test.sh`, which reads the block below and checks every item. Changing an item is a breaking change: it needs a line in the commit message saying what wrappers must do.

## Entry points

| Command | Run from | Does |
|---|---|---|
| `peer-review.sh <N>` | a clone of the PR's repo | Prepare: review, decide, freeze. Nothing is posted. |
| `peer-review.sh <N> --ship` | the same clone | Post exactly what was frozen, after re-checking the PR head. |
| `peer-review.sh <N> --decide <approve\|request-changes\|fix> [--body-file <f>]` | the same clone | Re-freeze a different decision without a new review. After `STATUS=unknown`, or for an approval a lesson made, the same decision without `--body-file` keeps what was frozen and counts as chosen by hand; `decision/why` then says so if a lesson had made it. Once anything has gone out it is refused, with one exception: after `STATUS=unknown`, while the review itself isn't recorded as out, the same decision is taken even with a fix lane's PR out, and the next ship sends what is still owed. |
| `pr-review.sh <N> [flags]` | the same clone | The regular review on its own (see its `SKILL.md`). |
| `review_learn.py sync` | anywhere | Fetch the owner's GitHub reviews of the PRs this engine decided on. Reads GitHub, never writes to it; always exits 0, and prints nothing unless some of it did not arrive, then one line on stderr. A PR's saved reviews are replaced only when all of them arrived. The PRs asked least recently go first, whether GitHub answered for them or not; `asked.json` in the learning state keeps when. |
| `review_learn.py lessons` | anywhere | What those reviews taught, as JSON on stdout. Exit 1, with one line on stderr naming the file, when `choices.json` is damaged or `config.env` can't be read. |
| `review_learn.py with-lesson <id> <seconds> -- <command>` | anywhere | Run a command only if that lesson is on, and keep it on until the command ends. Its stdout passes through. Exit 0: it worked; 1: it failed; 2: bad arguments, such as an unknown lesson, and nothing ran; 3: the lesson is off and nothing ran; 4: whether it is on can't be read and nothing ran; 124: ended by the time limit, an interrupt or another signal, or lost after it started, so it may or may not have done its work. Ship posts a lesson's approval through it. |

## Output

`peer-review.sh` prints `KEY=value` lines on stdout, and everything else goes to stderr. A wrapper should match the lines below and treat any other `STATUS` as a failure to retry.

- Prepare prints `ENGINE=`, then `STATUS=prepared` and `DECISION=`, plus a `LANE= STATUS=` line for each fix lane it prepared.
- Ship prints one bare `STATUS=` line for an approve or request-changes, or one `LANE= STATUS=` line per lane for a fix.
- `STATUS=lesson-off` at ship (exit 1): a lesson made this decision an approval and has been turned off since. Nothing was posted. `decision/lesson-off` marks it, and a retry says the same, even with the lesson on again, until someone picks a decision with `--decide` or a new review replaces it.
- `STATUS=lesson-unreadable` at ship (exit 1): whether that lesson is still on can't be read, for example because `choices.json` is damaged. Nothing was posted. The reason is on stderr and in the learning state's `errors.log`. A retry posts once it can be read and the lesson is on; `--decide` works too.
- `STATUS=unknown` at ship (exit 1): the post failed or was interrupted, or, for an approval a lesson made, got no answer within `PEER_REVIEW_POST_TIMEOUT` seconds (default 60), so it may or may not be on the PR. `decision/unknown` marks it, and a retry posts nothing and says the same. Look at the PR; if the review isn't there, `--decide` (or a new review) clears the mark and a new ship posts.
- Exit 0 means it settled. Exit 1 means it was refused (`stale`) or failed.
- Exit 75 (EX_TEMPFAIL) means a model account is rate-limited -- every fix implementer, or the stage-1 finders (pr-review.sh prints the same two lines, which peer-review passes through): prepare prints `STATUS=deferred` and `RESUME_AT=<epoch>` (when the limit lifts), with no `DECISION=` and nothing frozen. It is neither a failure nor a settled review: a wrapper posts nothing, records no failure, and retries after `RESUME_AT`.

## Store

Each review lives in `<store>/<author>/<repo>/<N>/`. The store is `$PR_REVIEW_INTENSE_DIR` for the intense engine and `$PR_REVIEW_DIR` for the regular one; `ENGINE=` says which. The stacked lane freezes into `autofix/` itself, and every other lane into `autofix/<lane>/`. `decision/posted` is the decision's public URL, and `decision/posted.<lane>` is each lane's fix PR. `decision/lesson.json` (`{id, base, support, against}`) is there only when a lesson turned a request-changes into this approval; `support` and `against` are counts. `decision/lesson-off` and `decision/unknown` are there while a ship was refused or unanswered that way (see Output). `decision/proposed` is what the prepare decided, whatever `--decide` chose since; it is not written with learning off. `decision/introduced.json` is the confirmed findings the PR introduced, and `decision/outgoing.json` the review as it was sent.

## Learning state

It lives in `learn_dir()`: `PR_REVIEW_LEARN_DIR`, else `$PR_REVIEW_STATE/learn`, else `~/.local/state/pr-review/learn`. `review_learn` takes these, `PR_REVIEW_LEARN` and the store directories from the environment, else from `config.env`, which it reads once per process.

- `lessons()` returns one object per lesson, `low` then `medium`: `id`, `says`, `support` and `against` (lists of `{key, url}`, one per PR), `net`, `needed`, `off` (turned off by the owner) and `on`. With `PR_REVIEW_LEARN=off` every `on` is false.
- `events.jsonl` has one object per line. A `prepare` event carries `kind`, `ts`, `key` (`<owner>/<repo>#<N>`), `url`, `sha`, `base` (the decision without a lesson), `final`, `lesson` (its id, or null) and `severity` (the highest introduced one, or null). A `ship` event carries `kind`, `ts`, `key`, `sha`, `url`, `human`, `proposed`, `shipped` and `lesson`.
- Keys are `<owner>/<repo>#<N>` everywhere: in `lessons()`, events, `reviews.json` and the reasons in `choices.json`. State saved under the older `<repo>#<N>` still counts: an event takes its owner from its `url`, and anything else is matched to the one owner that has that PR. Where several do, the entry is left as it is and counts for none of them: `sync` fetches the reviews again, and a reason has to be given again. `override(key)` and `set_reason(key, reason)` take either form; a short key that several owners match gives `None` and `KeyError`.

## Items

`<N>` stands for the PR number. Kinds:

- `out` is a stdout line, as an extended regex anchored at both ends.
- `file` is a path in the review directory.
- `pinned` is a literal that the named suite checks against the real code.
- `env` is a variable the engine reads.
- `api` is a `review_learn` function and the parameters wrappers pass to it.
- `cli` is a `review_learn.py` subcommand.

```contract
out     ENGINE=(intense|regular)
out     STATUS=prepared
out     DECISION=(approve|request-changes|fix)
out     STATUS=(approved|changes-requested|exists):https://[^ ]+
out     STATUS=stale
out     STATUS=deferred
out     RESUME_AT=[0-9]+
out     LANE=stacked STATUS=(opened|exists):https://[^ ]+
out     LANE=stacked STATUS=stale

file    meta.json
file    decision/decision
file    decision/sha
file    decision/why
file    decision/body.md
file    decision/review.json
file    decision/introduced.json
file    decision/outgoing.json
file    decision/posted
file    decision/posted.stacked
file    decision/stale
file    autofix/fix.patch
file    autofix/title
file    autofix/body.md
file    autofix/base

pinned  skills/peer-review/offline-test.sh  LANE=trunk STATUS=prepared
pinned  skills/peer-review/offline-test.sh  autofix/trunk/fix.patch
pinned  skills/peer-review/offline-test.sh  /running"
pinned  skills/peer-review/offline-test.sh  STATUS=deferred
pinned  skills/peer-review/offline-test.sh  RESUME_AT=1793300000
pinned  skills/peer-review/offline-test.sh  autofix deferred on a rate limit: exits 75
pinned  skills/peer-review/offline-test.sh  STATUS=lesson-off
pinned  skills/peer-review/offline-test.sh  STATUS=lesson-unreadable
pinned  skills/peer-review/offline-test.sh  STATUS=unknown
pinned  skills/peer-review/offline-test.sh  decision/unknown
pinned  skills/peer-review/offline-test.sh  decision/lesson-off
pinned  skills/peer-review/offline-test.sh  decision/lesson.json
pinned  skills/peer-review/offline-test.sh  decision/proposed
pinned  skills/peer-review/test_review_learn.py  id says support against net needed off on
pinned  skills/peer-review/test_review_learn.py  id base support against
pinned  skills/peer-review/test_review_learn.py  base final key kind lesson severity sha ts url
pinned  skills/peer-review/test_review_learn.py  human key kind lesson proposed sha shipped ts url
pinned  skills/pr-review/render-test.sh     survived refutation
pinned  skills/pr-review/offline-test.sh    -explainer.md
pinned  skills/pr-review/diagram-test.sh    -diagram.mmd
pinned  skills/pr-review/diagram-test.sh    -diagram.json

env     PR_REVIEW_DIR
env     PR_REVIEW_INTENSE_DIR
env     PR_REVIEW_FIX_AUTHORS
env     PEER_REVIEW_SHIPPER
env     PEER_REVIEW_POST_TIMEOUT
env     PR_REVIEW_LEARN
env     PR_REVIEW_LEARN_DIR
env     PR_REVIEW_STATE
env     AUTOFIX_IMPLEMENTERS
env     AUTOFIX_OLLAMA_MODEL
env     AUTOFIX_DEFER_FALLBACK

api     learn_dir()
api     lessons()
api     set_lesson(lid, on)
api     override(key)
api     set_reason(key, reason)

cli     lessons
cli     sync
cli     with-lesson
```

`PEER_REVIEW_SHIPPER=watch` marks a ship as unattended, so the review it posts is not counted as yours.
