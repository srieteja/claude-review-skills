#!/usr/bin/env python3
"""Learning from outcomes: your GitHub reviews teach peer-review which severities block a merge.

Two lessons, counted by code: findings up to `low`, and up to `medium`, don't block. Each PR is one
case. You approved it although the tool proposed request-changes: for. You asked for changes too:
against, whatever followed. At NEEDED more for than against, a lesson turns itself on, and
peer-review.sh proposes approve with notes where it would have requested changes. High and
possibly-security findings are never covered, and nothing here posts: Ship stays the only way out.

State (PR_REVIEW_LEARN_DIR, else $PR_REVIEW_STATE/learn, else ~/.local/state/pr-review/learn):
  events.jsonl  what was proposed (prepare) and posted (ship); append-only
  reviews.json  your reviews of those PRs, written by sync alone
  asked.json    when sync last asked GitHub for each of them, answered or not
  choices.json  lessons you turned off, and why you overrode a PR; written by the page
  errors.log

  record prepare|ship <dir>   peer-review.sh's hooks
  sync                        fetch your reviews from GitHub; run it on a schedule
  soften                      introduced confirmed findings on stdin -> the lesson that covers them all
  lesson-on <id>              exit 0 while that lesson is on, 3 when it's off, 4 when that can't be read
  with-lesson <id> <seconds> -- <command>
                              run a command only if that lesson is on, and keep it on until the command
                              ends. Exit 0: it worked; 1: it failed; 2: bad arguments, nothing ran;
                              3: the lesson is off, 4: whether it's on can't be read, nothing ran;
                              124: ended by the time limit, an interrupt or another signal, or lost
                              after it started, so it may or may not have done its work
  lessons                     both, with their PRs, as JSON; exit 1 when they can't be read

record and sync always exit 0, print nothing on stdout and log to errors.log. With
PR_REVIEW_LEARN=off they do nothing, and no lesson is on. Settings come from the environment, else
config.env; when that can't be read they do nothing either, since it may say off.
Stdlib only: peer-review.sh runs it on whatever python3 is first on PATH.
"""
import argparse
import contextlib
import fcntl
import functools
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

HOME = Path.home()
LESSONS = {"low": "Low-severity findings don't block a merge.",
           "medium": "Findings up to medium severity don't block a merge."}   # narrowest first
WIDTH = {lid: i for i, lid in enumerate(LESSONS)}
NEEDED = 5
REASONS = ("not-blocking", "wrong-finding", "not-read")
UNCOUNTED = ("wrong-finding", "not-read")
SAME_POST = timedelta(minutes=2)   # between a ship event and GitHub's time for the review it posted
CHUNK = 50       # PRs a request
BUDGET = 40      # seconds for all of them: a tick waits on this
CLOSED_AGAIN = timedelta(days=1)
LESSON_OFF, UNREADABLE, TIMED_OUT = 3, 4, 124   # with-lesson's exits; the first two are lesson-on's too
COMMON = Path(__file__).resolve().parents[2] / "lib/common.sh"
ENGINE = Path(__file__).resolve().parents[1] / "pr-review"   # lanes.jq, confirmed.jq
SETTINGS = ("PR_REVIEW_LEARN", "PR_REVIEW_LEARN_DIR", "PR_REVIEW_STATE", "PR_REVIEW_DIR", "PR_REVIEW_INTENSE_DIR",
            "PEER_REVIEW_SHIPPER")
_PR_URL = re.compile(r"https://github\.com/([^/\s]+)/([^/\s]+)/pull/(\d+)")
TS_FMT = "%Y-%m-%dT%H:%M:%SZ"


# ---- settings ---------------------------------------------------------------------------------

@functools.lru_cache(maxsize=None)
def _config():
    """What config.env sets of SETTINGS, read by lib/common.sh, the one owner of its format. Once a
    process: a program that imports this sees an edit when it restarts. OSError when it can't be read."""
    show = """. "$1" && load_config || exit 1
shift; for k; do [ -z "${!k+set}" ] || printf '%s=%s\\0' "$k" "${!k}"; done"""
    try:
        got = subprocess.run(["bash", "-c", show, "_", str(COMMON), *SETTINGS], timeout=10, capture_output=True,
                             env={k: v for k, v in os.environ.items() if k not in SETTINGS}, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as exc:
        raise OSError("config.env took too long to read") from exc
    if got.returncode:
        raise OSError(os.fsdecode(got.stderr).strip() or "config.env can't be read")
    return dict(line.split("=", 1) for line in os.fsdecode(got.stdout).split("\0") if line)


def setting(name):
    """The environment beats config.env, an empty value included."""
    return os.environ[name] if name in os.environ else _config().get(name)


def learning_off():
    return setting("PR_REVIEW_LEARN") == "off"


# ---- paths and small helpers ------------------------------------------------------------------

def learn_dir():
    return Path(setting("PR_REVIEW_LEARN_DIR")
                or Path(setting("PR_REVIEW_STATE") or HOME / ".local/state/pr-review") / "learn")


def stores():
    """lib/common.sh's intense_store and review_store."""
    regular = Path(setting("PR_REVIEW_DIR") or HOME / ".reviews")
    return Path(setting("PR_REVIEW_INTENSE_DIR") or regular / "_intense"), regular


def utcnow():
    return datetime.now(timezone.utc)


def fmt_ts(dt):
    return dt.astimezone(timezone.utc).strftime(TS_FMT)


def parse_ts(s):
    return datetime.strptime(s, TS_FMT).replace(tzinfo=timezone.utc)


def read(path):
    """A small text file's content, or None when it isn't there."""
    try:
        return Path(path).read_text()
    except (FileNotFoundError, NotADirectoryError):
        return None


def read_word(path):
    return (read(path) or "").strip() or None


def read_json(path, default=None):
    t = read(path)
    return json.loads(t) if t else default


def write_atomic(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix="." + path.name)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def log_error(msg):
    line = "%s %s\n" % (fmt_ts(utcnow()), msg)
    try:
        learn_dir().mkdir(parents=True, exist_ok=True)
        with open(learn_dir() / "errors.log", "a") as f:
            f.write(line)
    except OSError:
        sys.stderr.write("review_learn: " + line)


@contextlib.contextmanager
def locked():
    """One writer at a time, across processes. Held for file work, and by run_while_on for the one
    command a lesson stands behind, no longer than its time limit; never for sync's requests."""
    learn_dir().mkdir(parents=True, exist_ok=True)
    with open(learn_dir() / "learn.lock", "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


# ---- a review dir: <store>/<author>/<repo>/<N> ---------------------------------------------------

def pr_url(d):
    """From meta.json, else the posted url, else the report (a review with no findings writes no
    meta.json)."""
    d = Path(d)
    for text in ((read_json(d / "meta.json", {}) or {}).get("url"), read(d / "decision/posted"),
                 (read(d / ("pr%s-review.md" % d.name)) or "")[:2000]):
        m = _PR_URL.search(text or "")
        if m and m.group(3) == d.name:
            return m.group(0)
    raise ValueError("no PR url in %s" % d)


def key_of(url):
    return "%s/%s#%s" % _PR_URL.fullmatch(url).groups()


def _resolver(keys):
    """Keys were once `<repo>#<N>`. Returns key -> the one of keys it stands for, or itself when none
    or several owners match: which one it meant is never guessed."""
    owners = {}
    for k in keys:
        owner, slash, short = k.partition("/")
        if slash:
            owners.setdefault(short, set()).add(k)

    def resolve(key):
        found = owners.get(key, ())
        return next(iter(found)) if len(found) == 1 else key
    return resolve


def _under_full_keys(entries):
    """Saved reviews or reasons, by full key where one is known. An entry saved under it wins."""
    resolve = _resolver(e["key"] for e in read_events())
    return {**{resolve(k): v for k, v in entries.items()}, **{k: v for k, v in entries.items() if "/" in k}}


def highest(findings, introduced=False):
    """The highest severity, or None when there is none or one is unrated; of the confirmed findings
    the PR introduced alone, if asked. lanes.jq picks those, and confirmed.jq ranks."""
    show = """include "lanes"; include "confirmed"; if $introduced then lane_findings("stacked"; "OPEN") else . end
| if length == 0 or any(sev == "unrated") then null else min_by(rank) | sev end"""
    got = subprocess.run(["jq", "-L", str(ENGINE), "--argjson", "introduced", json.dumps(introduced), show],
                         input=json.dumps(findings), capture_output=True, text=True, timeout=10)
    if got.returncode:
        raise ValueError("the findings can't be ranked: %s" % got.stderr.strip())
    return json.loads(got.stdout)


# ---- events -----------------------------------------------------------------------------------

def read_events():
    """Every readable event, under its full key; a damaged line is skipped."""
    out = []
    for line in (read(learn_dir() / "events.jsonl") or "").splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if isinstance(e, dict) and isinstance(e.get("key"), str):
            # An old key's owner is in the url. The number may not be: a fix's ship has the fix PR's url.
            m = _PR_URL.match(str(e.get("url")))
            if m and e["key"].startswith(m.group(2) + "#"):
                e["key"] = "%s/%s" % (m.group(1), e["key"])
            out.append(e)
    resolve = _resolver(e["key"] for e in out)
    for e in out:
        e["key"] = resolve(e["key"])
    return out


def append_event(event):
    learn_dir().mkdir(parents=True, exist_ok=True)
    with open(learn_dir() / "events.jsonl", "a") as f:
        f.write(json.dumps(event, sort_keys=True) + "\n")


def sha_of(e):
    return e.get("sha") or e.get("sha8") or ""   # sha8: ship events from before the full sha


def same_sha(a, b):
    return bool(a and b) and (a.startswith(b) or b.startswith(a))


def _prepare_event(d, ts):
    d = Path(d)
    dec = d / "decision"
    final = read_word(dec / "proposed") or read_word(dec / "decision")
    lesson = read_json(dec / "lesson.json", {})
    url = pr_url(d)
    return {"kind": "prepare", "ts": fmt_ts(ts), "key": key_of(url), "url": url, "sha": read_word(dec / "sha"),
            "base": lesson.get("base", final), "final": final, "lesson": lesson.get("id"),
            "severity": highest(read_json(d / "merged.json", []), introduced=True)}


def record_prepare(d):
    """At the end of a prepare: what the tool proposed. decision/proposed is written once, so a later
    --decide never overwrites it; the event outlives the store dir, which a re-review clears."""
    dec = Path(d) / "decision"
    decision = read_word(dec / "decision")
    if decision is None:
        raise FileNotFoundError("no decision in %s" % dec)
    if not (dec / "proposed").exists():
        write_atomic(dec / "proposed", decision + "\n")
    with locked():
        append_event(_prepare_event(d, utcnow()))


def record_ship(d):
    """After --ship wrote decision/posted. Once per PR at a head."""
    dec = Path(d) / "decision"
    key, sha, posted = key_of(pr_url(d)), read_word(dec / "sha"), read_word(dec / "posted")
    if not posted:
        raise FileNotFoundError("nothing posted in %s" % dec)
    with locked():
        if any(e.get("kind") == "ship" and e["key"] == key and same_sha(sha_of(e), sha) for e in read_events()):
            return
        append_event({"kind": "ship", "ts": fmt_ts(utcnow()), "key": key, "sha": sha, "url": posted,
                      # An unattended shipper sets PEER_REVIEW_SHIPPER=watch: its ship is no opinion of yours.
                      "human": setting("PEER_REVIEW_SHIPPER") != "watch",
                      "proposed": read_word(dec / "proposed"), "shipped": read_word(dec / "decision"),
                      "lesson": read_json(dec / "lesson.json", {}).get("id")})


def backfill():
    """A prepare event for each decision in the stores that has none: those from before the event."""
    with locked():
        known = [e for e in read_events() if e.get("kind") == "prepare"]
        for store in stores():
            for f in sorted(store.glob("*/*/*/decision/decision")):
                dec = f.parent
                proposed = dec / "proposed"
                if not proposed.exists() and "set by hand" in (read(dec / "why") or ""):
                    continue   # the tool's own proposal is gone
                try:
                    at = (proposed if proposed.exists() else f).stat().st_mtime
                    e = _prepare_event(dec.parent, datetime.fromtimestamp(at, timezone.utc))
                except (OSError, ValueError) as exc:
                    log_error("backfill %s: %r" % (dec.parent, exc))
                    continue
                if not any(k["key"] == e["key"] and same_sha(sha_of(k), e["sha"]) for k in known):
                    append_event(e)


# ---- counting -----------------------------------------------------------------------------------

def _choices():
    """Raises on a damaged file: a lesson you turned off must not come back on by accident."""
    try:
        c = read_json(learn_dir() / "choices.json", {"off": {}, "reasons": {}})
        if isinstance(c["off"], dict) and isinstance(c["reasons"], dict):
            return {**c, "reasons": _under_full_keys(c["reasons"])}
    except (ValueError, KeyError, TypeError):
        pass
    raise ValueError('%s: must be {"off": {...}, "reasons": {...}}' % (learn_dir() / "choices.json"))


def _posted_unattended(review, ships):
    return any(s.get("human") is False and (
        s.get("url") == review["url"] or same_sha(sha_of(s), review["sha"])
        and abs(parse_ts(s["ts"]) - parse_ts(review["at"])) <= SAME_POST) for s in ships)


def _went_out_unattended(proposal, review, ships):
    return any(s.get("human") is False and same_sha(sha_of(s), proposal["sha"]) and s["ts"] <= review["at"]
               for s in ships)


def _case(proposals, reviews, ships):
    """(side, severity) of one PR, or None. proposals: its prepare events, oldest first."""
    votes = []
    for r in sorted(reviews, key=lambda r: r["at"]):
        if r["state"] not in ("APPROVED", "CHANGES_REQUESTED") or _posted_unattended(r, ships):
            continue
        # What the tool said when you wrote it: at that commit, else at the latest one before.
        before = [p for p in proposals if p["ts"] <= r["at"]]
        at_commit = [p for p in before if same_sha(p["sha"], r["sha"])]
        p = (at_commit or before or [None])[-1]
        if p and r["state"] == "APPROVED" and not same_sha(p["sha"], r["sha"]) and _went_out_unattended(p, r, ships):
            continue   # the author had the tool's request, and probably fixed it
        if p and p["base"] == "request-changes":
            votes.append((r["state"], p["severity"]))
    asked = [s for state, s in votes if state == "CHANGES_REQUESTED"]
    if asked:
        return "against", min(asked, key=lambda s: WIDTH.get(s, len(WIDTH)))
    if votes and not any(p["lesson"] for p in proposals):   # a lesson must not confirm itself
        return "for", votes[-1][1]
    return None


def _cases():
    """{key: (side, severity, url)} for every PR you voted on."""
    events, saved = read_events(), _under_full_keys(read_json(learn_dir() / "reviews.json", {}))
    proposals, ships = {}, {}
    for e in sorted(events, key=lambda e: e.get("ts") or ""):
        if e.get("kind") == "prepare" and all(e.get(f) for f in ("ts", "sha", "url", "base")):
            proposals.setdefault(e["key"], []).append({"severity": None, "lesson": None, **e})
        elif e.get("kind") == "ship" and e.get("ts"):
            ships.setdefault(e["key"], []).append(e)
    out = {}
    for key, ps in proposals.items():
        case = _case(ps, saved.get(key, {}).get("reviews", []), ships.get(key, []))
        if case:
            out[key] = case + (ps[-1]["url"],)
    return out


def lessons():
    """Each lesson with the PRs for and against it. The wider one, `medium`, counts fewer
    cases for and more against, so it never turns on before `low` does. `off` is your choice; with
    learning off none is on, whatever you chose."""
    choices, learning = _choices(), not learning_off()
    cases = {k: c for k, c in sorted(_cases().items()) if choices["reasons"].get(k) not in UNCOUNTED}
    out = []
    for lid, says in LESSONS.items():
        prs = {side: [{"key": k, "url": url} for k, (s, severity, url) in cases.items()
                      if s == side and severity in LESSONS and covers(WIDTH[severity], WIDTH[lid])]
               for side, covers in (("for", int.__ge__), ("against", int.__le__))}
        net = len(prs["for"]) - len(prs["against"])
        off = lid in choices["off"]
        out.append({"id": lid, "says": says, "support": prs["for"], "against": prs["against"], "net": net,
                    "needed": NEEDED, "off": off, "on": learning and net >= NEEDED and not off})
    return out


def soften(findings):
    """The lesson under which these introduced confirmed findings don't block, or None. Every one
    must be rated and say `security: false`; anything unknown blocks."""
    severity = highest(findings)
    if severity not in LESSONS or not all(f.get("security") is False for f in findings):
        return None
    x = next(x for x in lessons() if x["id"] == severity)
    return {"id": x["id"], "base": "request-changes", "support": len(x["support"]),
            "against": len(x["against"])} if x["on"] else None


def is_on(lid):
    return any(x["id"] == lid and x["on"] for x in lessons())


def _on_interrupt(handler):
    """Sets it for Ctrl-C, a stop and a closed terminal; returns the handlers it replaced. A signal the
    caller ignores, as nohup does, stays ignored."""
    return {s: signal.signal(s, handler) for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
            if signal.getsignal(s) != signal.SIG_IGN}


def run_while_on(lid, limit, command):
    """with-lesson. Holds the lock set_lesson takes, so the lesson stays on until the command ends. The
    command gets a session of its own: unless it exits by itself, whatever it started ends with it."""
    with locked():
        if not is_on(lid):
            return LESSON_OFF
        p, early, exited = None, [], False
        try:
            # An interrupt waits until the command has started: raised inside Popen, it would lose the pid.
            held = _on_interrupt(lambda *_: early.append(True))
            try:
                p = subprocess.Popen(command, stdin=subprocess.DEVNULL, start_new_session=True)
            finally:
                for s, handler in held.items():
                    signal.signal(s, handler)
            if early:
                raise KeyboardInterrupt
            rc = p.wait(limit)
            exited = rc >= 0   # below 0: a signal ended it
            return TIMED_OUT if not exited else 1 if rc else 0
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            return TIMED_OUT
        except Exception as exc:   # once it started, it may have done its work
            print("review_learn.py: %s" % exc, file=sys.stderr)
            return TIMED_OUT if p else 1
        finally:
            if p and not exited:
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    os.killpg(p.pid, signal.SIGKILL)
                p.wait()


def override(key):
    """{"reason"} when you approved a PR the tool had wanted changes on, else None. Like set_reason, it
    takes `<owner>/<repo>#<N>`, or `<repo>#<N>` where only one owner has that PR."""
    key = _resolver(e["key"] for e in read_events())(key)
    side = _cases().get(key, (None,))[0]
    return {"reason": _choices()["reasons"].get(key)} if side == "for" else None


# ---- your choices --------------------------------------------------------------------------------

def set_lesson(lid, on):
    """Turning one off turns the wider ones off with it, and on, the narrower ones on."""
    ids = list(LESSONS)
    if lid not in ids:
        raise KeyError(lid)
    with locked():
        c = _choices()
        for i in ids[:ids.index(lid) + 1] if on else ids[ids.index(lid):]:
            if on:
                c["off"].pop(i, None)
            else:
                c["off"].setdefault(i, fmt_ts(utcnow()))
        write_atomic(learn_dir() / "choices.json", json.dumps(c, indent=1, sort_keys=True))


def set_reason(key, reason):
    if reason not in REASONS:
        raise ValueError("a reason is one of %s" % ", ".join(REASONS))
    with locked():
        events = read_events()
        key = _resolver(e["key"] for e in events)(key)
        if not any(e.get("kind") == "prepare" and e["key"] == key for e in events):
            raise KeyError(key)
        c = _choices()
        c["reasons"][key] = reason
        write_atomic(learn_dir() / "choices.json", json.dumps(c, indent=1, sort_keys=True))


# ---- sync --------------------------------------------------------------------------------------------

def _ask(pages, timeout):
    """One request. pages: (url, cursor) for each PR, newest reviews first, None for the first page.
    {key: (entry, cursor of the next page or None)} for the PRs GitHub answered, or None when it
    answered nothing usable. Names, numbers and cursors travel as variables, never in the query."""
    names, parts, args = [], [], []
    for i, (url, cursor) in enumerate(pages):
        owner, repo, number = _PR_URL.fullmatch(url).groups()
        names.append("$o%d: String!, $r%d: String!, $n%d: Int!, $c%d: String" % (i, i, i, i))
        parts.append("p%d: repository(owner: $o%d, name: $r%d) { pullRequest(number: $n%d) { state"
                     " reviews(last: 100, before: $c%d, states: [APPROVED, CHANGES_REQUESTED]) {"
                     " pageInfo { hasPreviousPage startCursor }"
                     " nodes { state submittedAt url author { login } commit { oid } } } } }" % (i, i, i, i, i))
        args += ["-f", "o%d=%s" % (i, owner), "-f", "r%d=%s" % (i, repo), "-F", "n%d=%s" % (i, number)]
        args += ["-f", "c%d=%s" % (i, cursor)] if cursor else []
    # The watcher's PATH may lack gh.
    path = os.pathsep.join([os.environ.get("PATH", ""), str(HOME / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin"])
    query = "query(%s) { viewer { login } %s }" % (", ".join(names), " ".join(parts))
    try:
        # A repo that is gone is a null among the answers and a non-zero exit: read them anyway.
        data = json.loads(subprocess.run(["gh", "api", "graphql", "-f", "query=" + query] + args, timeout=timeout,
                                         capture_output=True, env={**os.environ, "PATH": path},
                                         stdin=subprocess.DEVNULL).stdout)["data"]
        me, out = data["viewer"]["login"], {}
        for i, (url, _) in enumerate(pages):
            pr = (data.get("p%d" % i) or {}).get("pullRequest")
            if pr:
                page = pr["reviews"]["pageInfo"]
                out[key_of(url)] = ({"state": pr["state"], "reviews": [
                    {"state": r["state"], "at": r["submittedAt"], "url": r["url"], "sha": (r["commit"] or {}).get("oid")}
                    for r in pr["reviews"]["nodes"] if (r["author"] or {}).get("login") == me]},
                    page["startCursor"] if page["hasPreviousPage"] else None)
        return out
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError):
        return None


def _ask_all(urls, until):
    """({key: entry}, how many were cut short) for the PRs GitHub answered, or None when it answered
    nothing. Only a PR whose every page arrived by `until` has an entry."""
    def ask(pages):
        left = until - time.monotonic()
        return _ask(pages, left) if left > 0 else None
    answer, cut = ask([(url, None) for url in urls]), 0
    if answer is None:
        return None
    got = {key: entry for key, (entry, _) in answer.items()}   # the state stays the first page's
    while True:
        more = {key: cursor for key, (_, cursor) in answer.items() if cursor}
        if not more:
            return got, cut
        answer = ask([(url, more[key_of(url)]) for url in urls if key_of(url) in more]) or {}
        for key in more:
            if key in answer:
                got[key]["reviews"] += answer[key][0]["reviews"]
            else:
                del got[key]
                cut += 1


def _saved_reviews():
    """For sync, which can fetch it all again: a damaged file is an empty one."""
    try:
        got = read_json(learn_dir() / "reviews.json", {})
        return _under_full_keys({k: e for k, e in got.items() if isinstance(e, dict)})
    except (ValueError, AttributeError):
        return {}


def _asked():
    """{key: when sync last asked for it}. It only orders the next sync: a damaged file is an empty one."""
    try:
        return {k: ts for k, ts in read_json(learn_dir() / "asked.json", {}).items() if isinstance(ts, str)}
    except (ValueError, AttributeError):
        return {}


def sync(now=None):
    """Your reviews of every PR the tool proposed something on. One fetched after it merged is final;
    a closed one can reopen, so it is asked again after a day. Returns what went wrong, or None."""
    now = now or utcnow()
    backfill()
    saved = _saved_reviews()
    urls = {e["key"]: e["url"] for e in read_events() if e.get("kind") == "prepare" and e.get("url")}

    def due(e):
        return e.get("state") != "MERGED" and not (
            e.get("state") == "CLOSED" and now - parse_ts(e["asked"]) < CLOSED_AGAIN)
    # Least recently asked first, so a budget that ends early leaves out different ones each time, and
    # one GitHub never answers for can't hold the others back.
    asked = _asked()
    todo = [urls[key] for key in sorted(urls, key=lambda k: (asked.get(k, ""), k)) if due(saved.get(key, {}))]
    until, silent, cut, chunks = time.monotonic() + BUDGET, 0, 0, [todo[i:i + CHUNK] for i in range(0, len(todo), CHUNK)]
    for chunk in chunks:
        if time.monotonic() < until:
            asked.update((key_of(url), fmt_ts(now)) for url in chunk)
            with locked():
                write_atomic(learn_dir() / "asked.json", json.dumps(asked, indent=1, sort_keys=True))
        answer = _ask_all(chunk, until)
        if answer is None:
            silent += 1
            continue
        got, short = answer
        cut += short
        for e in got.values():
            if e["state"] == "CLOSED":
                e["asked"] = fmt_ts(now)
        with locked():
            write_atomic(learn_dir() / "reviews.json", json.dumps({**_saved_reviews(), **got}, indent=1, sort_keys=True))
    wrong = (["did not answer %d of %d requests" % (silent, len(chunks))] if silent else []) + (
        ["did not send all the reviews of %d PR%s" % (cut, "s" * (cut > 1))] if cut else [])
    return "GitHub %s; the last known reviews stand" % " and ".join(wrong) if wrong else None


# ---- CLI --------------------------------------------------------------------------------------

def _seconds(s):
    if int(s) < 1:
        raise ValueError(s)
    return int(s)


def _parser():
    ap = argparse.ArgumentParser(prog="review_learn.py", description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    rec = sub.add_parser("record")
    rec.add_argument("what", choices=["prepare", "ship"])
    rec.add_argument("dir")
    sub.add_parser("sync")
    sub.add_parser("soften")
    sub.add_parser("lesson-on").add_argument("id", choices=list(LESSONS))
    run = sub.add_parser("with-lesson")
    run.add_argument("id", choices=list(LESSONS))
    run.add_argument("seconds", type=_seconds)
    run.add_argument("command", nargs="+")
    sub.add_parser("lessons")
    return ap


def _hook(a):
    if a.cmd == "sync":
        said = sync()
        if said:
            print("review_learn.py: " + said, file=sys.stderr)
    else:
        {"prepare": record_prepare, "ship": record_ship}[a.what](a.dir)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] in (["record"], ["sync"]) and "--help" not in argv:
        try:
            if not learning_off():
                _hook(_parser().parse_args(argv))
        except BaseException as exc:  # SystemExit from argparse included
            log_error("%s: %r" % (" ".join(argv), exc))
            if argv[0] == "sync":  # the watcher takes silence for success
                sys.stderr.write("the lessons sync broke: %r\n" % exc)
        return 0
    a = _parser().parse_args(argv)
    try:
        if a.cmd == "lessons":
            print(json.dumps(lessons(), indent=2))
            return 0
        if a.cmd == "lesson-on":
            return 0 if is_on(a.id) else LESSON_OFF
        if a.cmd == "with-lesson":
            _on_interrupt(signal.default_int_handler)   # so the command ends with it
            return run_while_on(a.id, a.seconds, a.command)
        lesson = soften(json.load(sys.stdin))
    except Exception as exc:
        if a.cmd != "lessons":
            log_error("%s: %r" % (a.cmd, exc))
        if a.cmd != "soften":
            print("review_learn.py: %s" % exc, file=sys.stderr)
        return UNREADABLE if a.cmd in ("lesson-on", "with-lesson") else 1
    if lesson:
        print(json.dumps(lesson))
    return 0


if __name__ == "__main__":
    sys.exit(main())
