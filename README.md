# review-skills

[![ci](https://github.com/srieteja/claude-review-skills/actions/workflows/ci.yml/badge.svg)](https://github.com/srieteja/claude-review-skills/actions/workflows/ci.yml)

Claude Code skills for reviewing GitHub PRs with more than one model family. Finders look for defects. A refuter from a different model family then tries to disprove each one against the PR-head source. Only findings that survive the refuter are reported.

| Skill | Say | What you get |
|---|---|---|
| `pr-review` | `/pr-review 123` | A report of the findings that survived, plus a plain-language brief of the PR for you |
| `intense-review` | `/intense-review 123` | The same with two finders, a third-family refuter under an evidence burden, and no dollar cap |
| `peer-review` | `/peer-review 123` | A decision: **approve**, **request changes**, or a **fix PR** stacked on the author's. It posts only after you check it |

```mermaid
flowchart LR
  PR[PR diff] --> S[slices]
  S --> F1[finder A]
  S --> F2[finder B]
  F1 --> R{refuter<br/>other family}
  F2 --> R
  R -->|survives| REP[report / decision]
  R -->|refuted| X[dropped, listed]
```

## Install

```bash
git clone https://github.com/srieteja/claude-review-skills ~/src/review-skills
~/src/review-skills/bin/review-skills install   # links skills into ~/.claude/skills, seeds the config
~/src/review-skills/bin/review-skills doctor    # what is missing, and which models will run
```

- **Needs:** bash 3.2+, git, `gh` (signed in), jq, curl, python3, awk.
- **Fix PRs also need:** both `dart` and `flutter` on PATH (autofix checks them before any model is paid for): the test gate runs `flutter pub get`, then `flutter test` (`dart test` for a package that does not depend on Flutter) or `dart analyze`.
- **Recommended:** `timeout`, or `gtimeout` on macOS (`brew install coreutils`). An anthropic or ollama refuter can't run without it.
- **Updating:** run `git pull`. The skills are symlinks, so there is nothing to reinstall.
- **Installing elsewhere:** set `CLAUDE_SKILLS_DIR` to put the links somewhere other than `~/.claude/skills`.
- **Conflicts:** `install` never overwrites anything. If something is already in the way, it names it and exits non-zero.

## Backends: claude alone is enough

With only `claude` signed in, Opus finds and Opus refutes a regular review (Sonnet refutes an intense one). That works, and the report flags the refuter as being from the finder's own family. Add agy or ollama to get a refuter from a different family, which refutes more independently. Neither is required.

| Backend | How to enable | Model family | Needed? |
|---|---|---|---|
| anthropic | `claude auth login` (subscription), or `ANTHROPIC_USE_API_KEY=1` + `ANTHROPIC_API_KEY` | Claude | the usual start; `REVIEW_CLAUDE_CONFIG_DIR=<dir>` in config.env runs it under a separate login (`CLAUDE_CONFIG_DIR=<dir> claude auth login` first) |
| agy | sign in to antigravity; it takes no key | Gemini | optional: a different-family refuter |
| ollama | `OLLAMA_API_KEY` | glm, kimi, … | optional: a different-family refuter |

- **Keys:** put them in `~/.config/review-skills/config.env`. Override the path with `REVIEW_SKILLS_CONFIG`. A file that is there but can't be read, or that others can read, stops the run.
- **Precedence:** a variable set in the environment beats the file.
- **File permissions:** keep the file at mode 600. `doctor` fails if others can read it.
- **Allowlist:** only known keys are read from the file. Everything else in it is ignored.
- **Template:** [`config.example.env`](config.example.env) lists the keys you would set, with their defaults; each skill's `SKILL.md` has the full table, including aliases and internal knobs the scripts set for each other. Per-run switches (`AUTOFIX_MODE`, `AUTOFIX_DRY_RUN` and the like) are set in the environment, not here.

## Models: auto or pinned

`REVIEW_SKILLS_MODELS=auto` is the default. It works like this:

1. **Probe.** It finds which backends answer on this machine. A backend that doesn't answer is asked once more. Model lists are cached for a day.
2. **Pick.** It takes the best reachable rows from [`lib/models.tsv`](lib/models.tsv): one finder for a regular review, one per transport for intense.
3. **Refuter.** It prefers a refuter outside every finder's family. It drops a second finder if keeping it would leave no such refuter.
4. **Report.** `review-skills models` prints the result and flags a same-family refuter as weaker refutation. If agy or ollama is set up but didn't answer, the flag names it. A run never fails for want of a second family.

To choose models yourself:

- **`manual`:** skips the probes and takes the first rows.
- **Pins:** set `PR_REVIEW_FINDERS`, `PR_REVIEW_REFUTER`, `PR_REVIEW_INTENSE_FINDERS` or `PR_REVIEW_INTENSE_REFUTER`. A pin is used as written.
- **Your own table:** `REVIEW_SKILLS_MODELS_TSV=<file>` reads another file in the format of `lib/models.tsv`, for every preset. It is taken from the environment only, not from `config.env`, and a file that can't be read fails the run.
- **Refuter order:** the default chain is the preset's *reachable* refuter rows in table order (agy, then ollama, then claude opus), tried within one run. It is built only when none of `PR_REVIEW_REFUTER`, `PR_REVIEW_GEMINI_MODEL`, `PR_REVIEW_CROSS` (intense `--cross`) or `PR_REVIEW_REFUTER_CHAIN` is set and `PR_REVIEW_REFUTER_FALLBACK` is unset. An explicit `PR_REVIEW_REFUTER_CHAIN` (space-separated `transport:model` specs) wins.

The table also holds a `gate` preset, for programs built on this one; no review here uses it. Its transports are `ollama`, `ollama-b` (ollama.com with a second key of the caller's), `anthropic` and `gemini-api`. The caller reads the rows best first and supplies those keys itself.

```text
$ review-skills models          # claude only
  regular  anthropic:claude-opus-5-5@medium -> refuted by anthropic:claude-opus-5-5  (same family as a finder: weaker refutation)
  intense  anthropic:claude-opus-5-5@medium -> refuted by anthropic:claude-sonnet-5-5  (same family as a finder: weaker refutation)

$ review-skills models          # claude, agy and ollama
  regular  anthropic:claude-opus-5-5@medium -> refuted by agy:gemini-4-hydrogen-high
  intense  anthropic:claude-opus-5-5@medium agy:gemini-4-hydrogen-high -> refuted by ollama:glm-5.3-flash
```

## Run from a checkout

Installing is optional. From inside a clone of the repo under review, run the script directly:

```bash
cd ~/src/the-repo-under-review
~/src/review-skills/skills/pr-review/pr-review.sh 123 --keep
```

It reads PR 123 of that clone's GitHub remote and writes the report to the store (see below). Nothing is posted without `--post`.

If you build on top of these skills, for example a scheduler or a dashboard, wrap them rather than forking them. [CONTRACT.md](CONTRACT.md) lists the commands, output lines, store files and Python API you can rely on, and CI tests each item.

## Where files go

| What | Default | Moved by |
|---|---|---|
| reports (the store) | `~/.reviews` | `PR_REVIEW_DIR` |
| work dir and PR-head checkout, one per run | `$TMPDIR/pr-review-<N>.XXXXXX`, removed unless `--keep` | `TMPDIR` |
| finder and brief cache, keyed by head SHA | `$TMPDIR/pr-review-cache` | `TMPDIR` |
| model lists, a day old at most | `~/.cache/review-skills` | `REVIEW_SKILLS_CACHE`, `XDG_CACHE_HOME` |
| one-run-per-PR locks | `~/.local/state/review-skills/locks` | `REVIEW_SKILLS_LOCK_DIR`, `XDG_STATE_HOME` |
| config | `~/.config/review-skills/config.env` | `REVIEW_SKILLS_CONFIG`, `XDG_CONFIG_HOME` |

## Cost and data

| | Regular | Intense |
|---|---|---|
| Anthropic cap | `PR_REVIEW_BUDGET_USD` per slice, $8 by default; measured slices cost about $3 | **none**: the per-slice timeout is the only ceiling |
| Brief | `PR_REVIEW_BRIEF_BUDGET_USD`, $1 by default | same |
| Biggest lever | `PR_REVIEW_CHUNK_BYTES`: fewer, larger slices | same |

- **Subscriptions.** With `claude` signed in to a subscription, runs use your session limit, not dollars. When a finder's limit is hit, stage 1 stops at once and the run exits 75 with `STATUS=deferred` and a `RESUME_AT` epoch (the limit's reset time plus a minute). Finished slices are cached, so a rerun resumes where it stopped. A signed-out or unauthorised finder is not a limit: the run fails with a sign-in message instead.
- **Data egress to ollama.com.** When ollama is in the mix, the diff, the claims and every source file the model opens are sent to ollama.com. Leave `OLLAMA_API_KEY` unset for code that must not leave the vendors you already use.
- **Local store.** Reviews are kept under `PR_REVIEW_DIR`, `~/.reviews` by default:
  - regular: `<store>/<author>/<repo>/<N>/`
  - intense: `<store>/_intense/<author>/<repo>/<N>/`

## peer-review decisions

- **Two steps.**
  - `prepare` reviews the PR, decides, and freezes the exact text it will post.
  - `--ship` posts that frozen text, pinned to the reviewed commit. Nothing reaches GitHub before you check it.
- **Approve gate.** Approval, other than one a lesson makes (below), requires all of these:
  - zero CONFIRMED findings;
  - every finding checked;
  - every slice reviewed;
  - output from the anthropic finder.

  A run in which the anthropic finder produced nothing can request changes, but it cannot approve.
- **Lessons.** Your own GitHub reviews can teach it that low or medium findings don't block a merge: after 5 more PRs for than against, it proposes approve with notes instead of a request for changes. Every finding must be checked and every slice reviewed, but such an approval does not require the anthropic finder to have been part of the run. High, unrated and possibly-security findings are never let through. `PR_REVIEW_LEARN=off` turns it off.
- **Fix PRs.** The review run (`pr-review`) never opens one. `peer-review` prepares a fix PR, and `--ship` opens it, only for authors listed in `PR_REVIEW_FIX_AUTHORS` (empty by default) or when you choose `fix`. For everyone else, confirmed findings become a request for changes.
- **Engine.** peer-review runs the regular `pr-review` by default. It runs `intense-review` only when asked (`--intense` or `PEER_REVIEW_ENGINE=intense`), and then fails rather than fall back if its third-family refuter isn't ready.

## Repo knobs

The defaults suit Dart repos. For other languages, set these in `config.env`:

| Knob | Default | Decides |
|---|---|---|
| `PR_REVIEW_TEST_RE` | `(^\|/)tests?/\|_test\.dart$` | which diff files are tests, reviewed in their own pass |
| `PR_REVIEW_CROSS_RE` | `(pubspec\.yaml\|/lib/[^/]+\.dart)$` | which files earn a cross-cutting pass |

Each skill's `SKILL.md` lists its own knobs. Each `DESIGN.md` explains why the pipeline is built the way it is.

## CLI

| Command | Does |
|---|---|
| `review-skills install` | links the skills; creates `config.env` from the template if there is none; installs mermaid with npm for the diagram check |
| `review-skills doctor` | checks tools, `gh` login, config permissions, which keys are set (never their values), backends, and resolved models |
| `review-skills models [regular\|intense] [--refresh]` | shows the models a review would run; `--refresh` asks every backend again |
| `review-skills test [--list]` | runs every offline suite, with stubbed models: nothing is spent and GitHub is never touched |

## Development

- **Tests.** `bin/review-skills test` runs the offline suites on macOS and Linux. CI runs them plus `shellcheck -S error`.
- **Selftests.** `skills/pr-review/selftest.sh` calls real models and costs money. It is not part of `test`.
- **Portability.** Scripts target bash 3.2 (the macOS system bash), BSD and GNU userlands, and mawk.
- **Contributing and security.** See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). The skills feed untrusted PR content to agents, so read the threat model before you widen any agent's tools.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
