"""peer-review/review_learn.py -- counting, choices, the guard, sync. Every test runs against temp
stores and a temp learn dir, with a gh stub that answers one kind of query and nothing else."""
import contextlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import review_learn as rl  # noqa: E402

T0 = datetime(2026, 12, 1, 12, 0, 0, tzinfo=timezone.utc)
A, B = "a" * 40, "b" * 40
URL = "https://github.com/acme/widgets/pull/%d"


def at(minutes):
    return rl.fmt_ts(T0 + timedelta(minutes=minutes))


# gh: answers a reviews query from $STUB_PRS ({"<owner>/<repo>#<n>": pullRequest}), the newest $STUB_PAGE
# reviews a page, and logs the PRs of each call. From call $STUB_DOWN_FROM on, it fails. Anything that
# could write -- another endpoint, a method, a mutation -- is logged as WRITE.
GH = r'''#!/usr/bin/env python3
import json, os, sys
v = dict(a.split("=", 1) for a in sys.argv[1:] if "=" in a)
q = v.get("query", "")
log = open(os.environ["STUB_LOG"], "a")
if sys.argv[1:3] != ["api", "graphql"] or "mutation" in q or not q.startswith("query"):
    log.write("WRITE %s\n" % sys.argv[1:]); sys.exit(1)
if os.environ.get("STUB_HANG"): import time; time.sleep(30)
calls = len(open(os.environ["STUB_LOG"]).readlines())
if os.environ.get("STUB_DOWN") or calls >= int(os.environ.get("STUB_DOWN_FROM", 999)): log.write("down\n"); sys.exit("HTTP 502")
prs, data, asked = json.loads(os.environ["STUB_PRS"]), {"viewer": {"login": "me"}}, []
i = 0
while "r%d" % i in v:
    k = "%s/%s#%s" % (v["o%d" % i], v["r%d" % i], v["n%d" % i]); asked.append(k)
    data["p%d" % i] = None
    if k in prs:
        nodes = prs[k]["reviews"]["nodes"]
        end = int(v.get("c%d" % i, len(nodes))); start = max(0, end - int(os.environ.get("STUB_PAGE", 100)))
        data["p%d" % i] = {"pullRequest": {**prs[k], "reviews": {"nodes": nodes[start:end], "pageInfo": {
            "hasPreviousPage": start > 0, "startCursor": str(start)}}}}
    i += 1
log.write(" ".join(asked) + "\n")
print(json.dumps({"data": data})); sys.exit(1 if None in data.values() else 0)
'''


def finding(severity="low", security=False, verdict="CONFIRMED", **more):
    f = {"id": "c01-F1", "file": "lib/a.dart", "line": 1, "severity": severity, "claim": "a breaks",
         "v": {"verdict": verdict}, **more}
    if security is not None:
        f["security"] = security
    return f


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.learn, self.store = self.tmp / "learn", self.tmp / "reviews"
        self.log = self.tmp / "gh.log"
        (self.tmp / "bin").mkdir()
        (self.tmp / "bin/gh").write_text(GH)
        (self.tmp / "bin/gh").chmod(0o755)
        self.saved = dict(os.environ)
        for k in ("PEER_REVIEW_SHIPPER", "PR_REVIEW_LEARN", "PR_REVIEW_STATE", "STUB_DOWN", "STUB_HANG",
                  "STUB_DOWN_FROM", "STUB_PAGE", "PR_REVIEW_INTENSE_DIR"):
            os.environ.pop(k, None)
        # Never the developer's own: no config file, and a home of its own for every default path.
        os.environ.update(HOME=str(self.tmp / "home"), REVIEW_SKILLS_CONFIG=str(self.tmp / "config.env"),
                          PR_REVIEW_LEARN_DIR=str(self.learn), PR_REVIEW_DIR=str(self.store),
                          PATH="%s:%s" % (self.tmp / "bin", os.environ["PATH"]),
                          STUB_LOG=str(self.log), STUB_PRS="{}")
        rl._config.cache_clear()

    def config(self, *lines, mode=0o600):
        path = self.tmp / "config.env"
        path.write_text("".join(line + "\n" for line in lines))
        path.chmod(mode)
        rl._config.cache_clear()

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.saved)

    # what the tool proposed, and what GitHub says the owner did
    def proposed(self, pr, minute=0, severity="low", sha=A, base="request-changes", lesson=None):
        rl.append_event({"kind": "prepare", "ts": at(minute), "key": "acme/widgets#%d" % pr, "url": URL % pr,
                         "sha": sha, "base": base, "final": "approve" if lesson else base,
                         "lesson": lesson, "severity": severity})

    def reviewed(self, pr, *reviews):
        """reviews: (state, minute[, sha[, url]])"""
        path = self.learn / "reviews.json"
        prs = json.loads(path.read_text()) if path.exists() else {}
        prs["acme/widgets#%d" % pr] = {"state": "OPEN", "reviews": [
            {"state": r[0], "at": at(r[1]), "sha": r[2] if len(r) > 2 else A,
             "url": r[3] if len(r) > 3 else URL % pr + "#pullrequestreview-%d" % r[1]} for r in reviews]}
        self.learn.mkdir(exist_ok=True)
        path.write_text(json.dumps(prs))

    def supports(self, n, severity="low", first=100):
        for pr in range(first, first + n):
            self.proposed(pr, severity=severity)
            self.reviewed(pr, ("APPROVED", 5))

    def contradicts(self, pr, severity="low"):
        self.proposed(pr, severity=severity)
        self.reviewed(pr, ("CHANGES_REQUESTED", 5))

    def lesson(self, lid="low"):
        return next(x for x in rl.lessons() if x["id"] == lid)

    def count(self, lid="low"):
        x = self.lesson(lid)
        return len(x["support"]), len(x["against"]), x["on"]

    def cli(self, *args, stdin=""):
        p = subprocess.run([sys.executable, str(HERE / "review_learn.py")] + list(args), input=stdin,
                           capture_output=True, text=True)
        return p.returncode, p.stdout, p.stderr

    def soften(self, *findings):
        rc, out, _ = self.cli("soften", stdin=json.dumps(list(findings)))
        return json.loads(out) if rc == 0 and out else None

    def stored(self, pr, sha=A, decision="request-changes", findings=None, author="bob", **files):
        d = self.store / author / "widgets" / str(pr)
        (d / "decision").mkdir(parents=True, exist_ok=True)
        (d / "meta.json").write_text(json.dumps({"url": URL % pr, "headRefOid": sha}))
        (d / "merged.json").write_text(json.dumps([finding()] if findings is None else findings))
        for name, text in {"sha": sha, "decision": decision, **files}.items():
            (d / "decision" / name).write_text(text + "\n")
        return d


class Counting(Base):
    def test_on_at_five_net(self):
        self.supports(4)
        self.assertEqual(self.count(), (4, 0, False))
        self.supports(1, first=104)
        self.assertEqual(self.count(), (5, 0, True))
        self.contradicts(200)
        self.assertEqual(self.count(), (5, 1, False))
        self.supports(1, first=105)
        self.assertEqual(self.count(), (6, 1, True))

    def test_changes_requested_then_approved_is_one_contradiction(self):
        self.proposed(1)
        self.reviewed(1, ("CHANGES_REQUESTED", 5), ("APPROVED", 9))
        self.assertEqual(self.count()[:2], (0, 1))

    def test_approval_on_a_later_commit_counts(self):
        self.proposed(1)
        self.reviewed(1, ("APPROVED", 5, B))
        self.assertEqual(self.count()[:2], (1, 0))

    def test_a_review_older_than_the_proposal_does_not(self):
        self.proposed(1, minute=10)
        self.reviewed(1, ("APPROVED", 5))
        self.assertEqual(self.count()[:2], (0, 0))

    def test_a_review_keeps_its_proposal_after_a_re_review(self):
        self.proposed(1, severity="low")
        self.proposed(1, minute=10, severity="high", sha=B)
        self.reviewed(1, ("APPROVED", 5))
        self.assertEqual(self.count()[:2], (1, 0))

    def test_the_proposal_at_the_reviewed_commit_beats_a_later_one(self):
        self.proposed(1, severity="low")
        self.proposed(1, minute=3, base="approve", severity=None, sha=B)
        self.reviewed(1, ("APPROVED", 5, A))
        self.assertEqual(self.count()[:2], (1, 0))

    def test_medium_supports_count_for_low_and_low_contradictions_against_medium(self):
        self.supports(2, severity="medium")
        self.supports(1, severity="low", first=110)
        self.assertEqual((self.count("low")[:2], self.count("medium")[:2]), ((3, 0), (2, 0)))
        self.contradicts(200, severity="low")
        self.contradicts(201, severity="medium")
        self.assertEqual((self.count("low")[:2], self.count("medium")[:2]), ((3, 1), (2, 2)))

    def test_high_unrated_and_an_approving_tool_count_for_nothing(self):
        self.supports(1, severity="high")
        self.supports(1, severity=None, first=101)
        self.contradicts(102, severity="high")
        self.proposed(103, base="approve", severity=None)
        self.reviewed(103, ("CHANGES_REQUESTED", 5))
        self.assertEqual((self.count("low")[:2], self.count("medium")[:2]), ((0, 0), (0, 0)))

    def test_only_approvals_and_change_requests_are_votes(self):
        self.proposed(1)
        self.reviewed(1, ("COMMENTED", 5), ("DISMISSED", 6), ("PENDING", 7))
        self.assertEqual(self.count()[:2], (0, 0))

    def ship(self, human, minute=5, url=None, sha=A):
        rl.append_event({"kind": "ship", "key": "acme/widgets#1", "ts": at(minute), "human": human, "sha8": sha[:8],
                         "url": url})

    def test_an_unattended_ships_review_does_not_count_and_a_human_one_does(self):
        self.proposed(1)
        self.reviewed(1, ("CHANGES_REQUESTED", 5))
        self.ship(True)
        self.assertEqual(self.count()[:2], (0, 1))
        self.ship(False, minute=6)
        self.assertEqual(self.count()[:2], (0, 0))

    def test_unattended_matches_by_url_or_by_commit_and_time(self):
        self.proposed(1)
        self.reviewed(1, ("CHANGES_REQUESTED", 5, A, "https://x/1"))
        self.ship(False, minute=9)
        self.ship(False, minute=5, sha=B)
        self.assertEqual(self.count()[:2], (0, 1), "another time, another commit")
        self.ship(False, minute=60, url="https://x/1")
        self.assertEqual(self.count()[:2], (0, 0))

    def test_an_approval_after_an_unattended_change_request_counts_only_at_its_commit(self):
        """At another commit the author probably fixed what the tool had asked for."""
        self.proposed(1)
        self.reviewed(1, ("CHANGES_REQUESTED", 5), ("APPROVED", 60, B))
        self.ship(False)
        self.assertEqual(self.count()[:2], (0, 0))
        self.reviewed(1, ("CHANGES_REQUESTED", 5), ("APPROVED", 60, A))
        self.assertEqual(self.count()[:2], (1, 0))

    def test_an_unattended_change_request_on_an_older_proposal_does_not_matter(self):
        self.proposed(1)
        self.ship(False)
        self.proposed(1, minute=10, sha=B)
        self.reviewed(1, ("CHANGES_REQUESTED", 5), ("APPROVED", 60, B))
        self.assertEqual(self.count()[:2], (1, 0))

    def test_an_approval_before_the_unattended_change_request_still_counts(self):
        self.proposed(1)
        self.reviewed(1, ("APPROVED", 5, B))
        self.ship(False, minute=60)
        self.assertEqual(self.count()[:2], (1, 0))

    def test_a_pr_a_lesson_changed_can_only_contradict(self):
        self.proposed(1, lesson="low")
        self.reviewed(1, ("APPROVED", 5))
        self.assertEqual(self.count()[:2], (0, 0))
        self.reviewed(1, ("APPROVED", 5), ("CHANGES_REQUESTED", 9))
        self.assertEqual(self.count()[:2], (0, 1))

    def test_a_reason_takes_the_pr_out(self):
        self.supports(1)
        for reason, n in (("wrong-finding", 0), ("not-read", 0), ("not-blocking", 1)):
            rl.set_reason("acme/widgets#100", reason)
            self.assertEqual(self.count()[0], n, reason)

    def test_an_override_is_an_approval_over_request_changes(self):
        self.supports(1)
        self.contradicts(200)
        self.proposed(201, lesson="low")
        self.reviewed(201, ("APPROVED", 5))
        rl.set_reason("acme/widgets#100", "not-read")
        self.assertEqual([rl.override("acme/widgets#%d" % n) for n in (100, 200, 201, 999)],
                         [{"reason": "not-read"}, None, None, None])

    def test_a_lesson_lists_its_prs(self):
        self.supports(1)
        self.contradicts(200)
        x = self.lesson()
        self.assertEqual((x["support"], x["against"]), (
            [{"key": "acme/widgets#100", "url": URL % 100}], [{"key": "acme/widgets#200", "url": URL % 200}]))
        self.assertEqual((x["net"], x["needed"]), (0, 5))


class Owners(Base):
    """Two owners can have a repo of one name, and a PR of one number in it."""
    OTHER = "https://github.com/other/widgets/pull/1"

    def old_event(self, url=URL % 1, kind="prepare", **more):
        """As written before keys named the owner."""
        rl.append_event({"kind": kind, "ts": at(0), "key": "widgets#1", "url": url, "sha": A,
                         "base": "request-changes", "final": "request-changes", "lesson": None, "severity": "low", **more})

    def old_state(self, reasons=None):
        self.learn.mkdir(exist_ok=True)
        (self.learn / "reviews.json").write_text(json.dumps({"widgets#1": {"state": "MERGED", "reviews": [
            {"state": "APPROVED", "at": at(5), "sha": A, "url": URL % 1 + "#pullrequestreview-5"}]}}))
        (self.learn / "choices.json").write_text(json.dumps({"off": {}, "reasons": reasons or {}}))

    def on_disk(self, name):
        return json.loads((self.learn / name).read_text())

    def test_each_owners_pr_is_its_own_case(self):
        for url, author in ((URL % 1, "bob"), (self.OTHER, "eve")):
            d = self.stored(1, author=author)
            (d / "meta.json").write_text(json.dumps({"url": url}))
            with mock.patch.object(rl, "utcnow", lambda: T0):
                rl.record_prepare(d)
        os.environ["STUB_PRS"] = json.dumps({"%s/widgets#1" % owner: {"state": "OPEN", "reviews": {"nodes": [
            {"state": state, "submittedAt": at(5), "url": "https://x/" + owner, "author": {"login": "me"},
             "commit": {"oid": A}}]}} for owner, state in (("acme", "APPROVED"), ("other", "CHANGES_REQUESTED"))})
        rl.sync(now=T0)
        x = self.lesson()
        self.assertEqual((x["support"], x["against"]), (
            [{"key": "acme/widgets#1", "url": URL % 1}], [{"key": "other/widgets#1", "url": self.OTHER}]))
        rl.set_reason("other/widgets#1", "not-read")
        self.assertEqual(self.count()[:2], (1, 0))

    def test_state_with_short_keys_still_counts(self):
        self.old_event()
        self.old_state()
        self.assertEqual(self.lesson()["support"], [{"key": "acme/widgets#1", "url": URL % 1}])
        self.old_state({"widgets#1": "not-read"})
        self.assertEqual(self.count()[:2], (0, 0))
        self.assertEqual(rl.override("acme/widgets#1"), {"reason": "not-read"})

    def test_a_short_key_that_two_owners_match_counts_for_neither(self):
        self.old_event()
        self.old_event(self.OTHER)
        self.old_state({"widgets#1": "not-read"})
        self.assertEqual(self.count()[:2], (0, 0))
        self.assertIsNone(rl.override("widgets#1"))
        self.assertRaises(KeyError, rl.set_reason, "widgets#1", "not-read")
        # Asked for anew, each under its own key; the old reason takes neither out.
        nodes = [{"state": "APPROVED", "submittedAt": at(5), "url": "https://x/1", "author": {"login": "me"},
                  "commit": {"oid": A}}]
        os.environ["STUB_PRS"] = json.dumps({"%s/widgets#1" % owner: {"state": "OPEN", "reviews": {"nodes": nodes}}
                                             for owner in ("acme", "other")})
        rl.sync(now=T0)
        self.assertEqual(self.count()[:2], (2, 0))

    def test_a_short_key_is_taken_where_one_owner_matches_and_saved_in_full(self):
        self.old_event()
        self.old_state({"widgets#1": "not-read"})
        rl.set_reason("widgets#1", "not-blocking")
        self.assertEqual(self.on_disk("choices.json")["reasons"], {"acme/widgets#1": "not-blocking"})
        self.assertEqual(rl.override("widgets#1"), {"reason": "not-blocking"})

    def test_sync_saves_short_keys_in_full(self):
        self.old_event()
        self.old_state()
        self.old_event(URL % 2, key="widgets#2")
        os.environ["STUB_PRS"] = json.dumps({"acme/widgets#2": {"state": "OPEN", "reviews": {"nodes": []}}})
        rl.sync(now=T0)
        self.assertEqual(self.log.read_text(), "acme/widgets#2\n", "the merged one is final under either key")
        self.assertEqual(list(self.on_disk("reviews.json")), ["acme/widgets#1", "acme/widgets#2"])

    def test_an_old_ship_takes_its_owner_from_its_url_but_not_the_number(self):
        """A stacked fix's ship has the fix PR's url."""
        self.old_event()
        self.old_event(self.OTHER)
        self.old_event(URL % 99, kind="ship")
        self.assertEqual(rl.read_events()[-1]["key"], "acme/widgets#1")

    def test_an_old_event_is_not_recorded_again(self):
        self.old_event()
        self.old_event(URL % 1 + "#pullrequestreview-5", kind="ship", human=True)
        rl.record_ship(self.stored(1, posted=URL % 1 + "#pullrequestreview-5"))
        rl.backfill()
        self.assertEqual(len(rl.read_events()), 2)


class Choices(Base):
    def test_off_by_the_owner_stays_off_until_turned_on(self):
        self.supports(5)
        rl.set_lesson("low", False)
        self.supports(3, first=105)
        self.assertEqual((self.lesson()["on"], self.lesson()["off"]), (False, True))
        rl.set_lesson("low", True)
        self.assertEqual((self.lesson()["on"], self.lesson()["off"]), (True, False))

    def test_medium_is_never_on_while_low_is_off(self):
        self.supports(5, severity="medium")
        rl.set_lesson("low", False)
        self.assertEqual([x["on"] for x in rl.lessons()], [False, False])
        rl.set_lesson("medium", True)
        self.assertEqual([x["on"] for x in rl.lessons()], [True, True])
        rl.set_lesson("medium", False)
        self.assertEqual([x["on"] for x in rl.lessons()], [True, False])

    def test_unknown_names_are_refused(self):
        self.supports(1)
        for call in (lambda: rl.set_lesson("high", False), lambda: rl.set_reason("acme/widgets#999", "not-read")):
            self.assertRaises(KeyError, call)
        self.assertRaises(ValueError, rl.set_reason, "acme/widgets#100", "because")

    def test_writes_at_the_same_time_lose_nothing(self):
        """The page's two kinds of choice and the watcher's sync, all at once."""
        self.supports(20)
        os.environ["STUB_PRS"] = json.dumps({"acme/widgets#%d" % n: {"state": "OPEN", "reviews": {"nodes": []}}
                                             for n in range(100, 120)})
        jobs = [threading.Thread(target=rl.set_reason, args=("acme/widgets#%d" % n, "not-read")) for n in range(100, 120)]
        jobs += [threading.Thread(target=rl.set_lesson, args=("medium", False)), threading.Thread(target=rl.sync)]
        jobs += [threading.Thread(target=self.stored_prepare, args=(n,)) for n in range(300, 310)]
        for j in jobs:
            j.start()
        for j in jobs:
            j.join()
        got = json.loads((self.learn / "choices.json").read_text())
        self.assertEqual((len(got["reasons"]), list(got["off"])), (20, ["medium"]))
        self.assertLessEqual({"acme/widgets#%d" % n for n in range(100, 120)}, set(json.loads((self.learn / "reviews.json").read_text())))
        self.assertLessEqual({"acme/widgets#%d" % n for n in range(300, 310)}, {e["key"] for e in rl.read_events()})

    def stored_prepare(self, pr):
        rl.record_prepare(self.stored(pr))


class Guard(Base):
    def test_low_on_covers_low_only(self):
        self.supports(6)
        self.assertEqual(self.soften(finding("low"), finding("low")),
                         {"id": "low", "base": "request-changes", "support": 6, "against": 0})
        self.assertIsNone(self.soften(finding("low"), finding("medium")))

    def test_medium_on_never_covers_high_security_or_the_unknown(self):
        self.supports(5, severity="medium")
        self.assertEqual(self.soften(finding("medium"), finding("low"))["id"], "medium")
        self.assertEqual(self.soften(finding("low"))["id"], "low")
        for bad in (finding("high"), finding("low", security=True), finding("low", security=None),
                    finding("low", security="false"), finding(None), finding("critical")):
            self.assertIsNone(self.soften(finding("medium"), bad), bad)
        self.assertIsNone(self.soften())

    def test_a_broken_state_softens_nothing(self):
        self.supports(5)
        rl.set_lesson("low", False)
        for name in ("choices.json", "reviews.json"):
            good = (self.learn / name).read_text()
            for bad in ("{", "[]", '"x"', '{"off": 3}', '{"acme/widgets#100": 3}'):
                (self.learn / name).write_text(bad)
                self.assertIsNone(self.soften(finding()), (name, bad))
            (self.learn / name).write_text(good)
        rl.set_lesson("low", True)
        with open(self.learn / "events.jsonl", "a") as f:
            f.write('garbage\n[1]\n"x"\n{"kind": "prepare"}\n{"kind": "ship", "key": "acme/widgets#100"}\n')
        self.assertEqual(self.soften(finding())["support"], 5, "a damaged line is skipped")
        self.assertEqual(self.cli("soften", stdin="nonsense")[1], "")

    def test_lesson_on_and_the_off_switch(self):
        self.supports(5)
        self.assertEqual(self.cli("lesson-on", "low")[0], 0)
        self.assertEqual([self.cli("lesson-on", x)[0] for x in ("medium", "high", "")], [rl.LESSON_OFF, 2, 2])
        os.environ["PR_REVIEW_LEARN"] = "off"
        self.assertEqual(self.cli("lesson-on", "low")[0], rl.LESSON_OFF)
        self.assertIsNone(self.soften(finding()))
        self.assertEqual([x["on"] for x in json.loads(self.cli("lessons")[1])], [False, False])
        self.assertEqual((self.lesson()["on"], self.lesson()["off"], self.lesson()["net"]), (False, False, 5))

    def test_findings_that_cannot_be_ranked_soften_nothing_and_say_why(self):
        self.supports(5)
        self.assertEqual(self.cli("soften", stdin='["no finding"]')[:2], (1, ""))
        self.assertIn("be ranked: jq: error", (self.learn / "errors.log").read_text())

    def test_one_rated_and_one_unrated_is_no_lesson_and_no_error(self):
        self.supports(5, severity="medium")
        for pair in ([finding("low"), finding(None)], [finding(None), finding("medium")]):
            self.assertIsNone(rl.highest(pair))
            self.assertIsNone(rl.highest(pair, introduced=True))
            self.assertIsNone(rl.soften(pair))
            self.assertEqual(self.cli("soften", stdin=json.dumps(pair)), (0, "", ""))
        self.assertFalse((self.learn / "errors.log").exists())


class Shapes(Base):
    """The fields CONTRACT.md lists; it pins these strings."""

    def test_fields(self):
        self.supports(5)
        self.assertEqual(" ".join(self.lesson()), "id says support against net needed off on")
        self.assertEqual(" ".join(self.soften(finding())), "id base support against")
        d = self.stored(9)
        rl.record_prepare(d)
        (d / "decision/posted").write_text("https://github.com/acme/widgets/pull/9#pullrequestreview-1\n")
        rl.record_ship(d)
        prepare, ship = [" ".join(sorted(e)) for e in rl.read_events()[-2:]]
        self.assertEqual(prepare, "base final key kind lesson severity sha ts url")
        self.assertEqual(ship, "human key kind lesson proposed sha shipped ts url")


class Config(Base):
    """config.env, read by lib/common.sh: what it sets, the environment beats."""

    def test_off_in_the_file_stops_a_direct_run(self):
        self.supports(5)
        self.config("PR_REVIEW_LEARN=off")
        events = (self.learn / "events.jsonl").read_text()
        self.assertEqual(self.cli("sync"), (0, "", ""))
        self.assertEqual(self.cli("record", "prepare", str(self.stored(7)))[0], 0)
        self.assertFalse(self.log.exists(), "GitHub was asked")
        self.assertEqual((self.learn / "events.jsonl").read_text(), events)
        self.assertEqual(self.cli("lesson-on", "low")[0], rl.LESSON_OFF)
        self.assertFalse(self.lesson()["on"])

    def test_the_environment_beats_the_file_even_when_empty(self):
        self.supports(5)
        self.config("PR_REVIEW_LEARN=off")
        for value in ("on", ""):
            os.environ["PR_REVIEW_LEARN"] = value
            self.assertEqual(self.cli("lesson-on", "low")[0], 0, repr(value))
            self.assertTrue(self.lesson()["on"])

    def test_the_dirs_come_from_the_file_too(self):
        for k in ("PR_REVIEW_LEARN_DIR", "PR_REVIEW_DIR"):
            os.environ.pop(k)
        self.stored(1, proposed="request-changes")
        self.config("PR_REVIEW_STATE=~/state", 'PR_REVIEW_DIR="%s"' % self.store)
        self.assertEqual(self.cli("sync")[0], 0)
        self.assertIn("acme/widgets#1", (self.tmp / "home/state/learn/events.jsonl").read_text())
        self.config("PR_REVIEW_LEARN_DIR=~/mine", "PR_REVIEW_INTENSE_DIR=/i")
        self.assertEqual((rl.learn_dir(), rl.stores()[0]), (self.tmp / "home/mine", Path("/i")))

    def test_a_file_that_is_refused_stops_everything_and_still_exits_0(self):
        """It may say off, so nothing is assumed."""
        self.supports(5)
        self.config("PR_REVIEW_LEARN=off", mode=0o644)
        for keep_dir in (True, False):
            if not keep_dir:
                os.environ.pop("PR_REVIEW_LEARN_DIR")
            rc, out, err = self.cli("sync")
            self.assertEqual((rc, out), (0, ""))
            self.assertIn("readable by others", err)
            self.assertEqual(self.cli("record", "prepare", str(self.stored(7)))[:2], (0, ""))
            self.assertEqual(self.cli("lesson-on", "low")[0], rl.UNREADABLE)
        self.assertFalse(self.log.exists(), "GitHub was asked")
        self.assertFalse((self.tmp / "home").exists())


class WhileOn(Base):
    """with-lesson: a command that runs only while its lesson is on, and nothing can turn it off."""
    PY = [sys.executable, "-c"]

    def test_it_runs_the_command_and_passes_its_stdout_on(self):
        self.supports(5)
        self.assertEqual(self.cli("with-lesson", "low", "5", "--", *self.PY, "print('https://x/1')"), (0, "https://x/1\n", ""))

    def test_a_command_that_fails_is_1_whatever_it_returned(self):
        self.supports(5)
        for code in (1, rl.LESSON_OFF, rl.TIMED_OUT):
            self.assertEqual(self.cli("with-lesson", "low", "5", "--", *self.PY, "raise SystemExit(%d)" % code)[0], 1)
        self.assertEqual(self.cli("with-lesson", "low", "5", "--", str(self.tmp / "nope"))[0], 1)
        self.assertEqual(self.cli("with-lesson", "low", "5", "--", "sh", "-c", "kill -TERM $$")[0], rl.TIMED_OUT)

    def test_a_lesson_that_is_off_and_one_that_cannot_be_read_run_nothing_and_differ(self):
        self.supports(5)
        ran = self.tmp / "ran"
        attempt = ("with-lesson", "low", "5", "--", "touch", str(ran))
        rl.set_lesson("low", False)
        self.assertEqual(self.cli(*attempt)[:2], (rl.LESSON_OFF, ""))
        (self.learn / "choices.json").write_text("{")
        for args in (attempt, ("lesson-on", "low")):
            rc, out, err = self.cli(*args)
            self.assertEqual((rc, out), (rl.UNREADABLE, ""))
            self.assertIn("choices.json", err)
        os.environ["PR_REVIEW_LEARN_DIR"] = "/dev/null/x"
        self.assertEqual(self.cli(*attempt)[0], rl.UNREADABLE)
        self.assertFalse(ran.exists())

    def test_the_lesson_cannot_be_turned_off_while_it_runs(self):
        """The command finds the learn lock taken, and set_lesson writes only under that lock."""
        self.supports(5)
        attempt = ("import fcntl, sys\ntry: fcntl.flock(open(sys.argv[1], 'a'), fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
                   "except BlockingIOError: print('held')")
        self.assertEqual(self.cli("with-lesson", "low", "20", "--", *self.PY, attempt, str(self.learn / "learn.lock")),
                         (0, "held\n", ""))
        seen, write = [], rl.write_atomic

        @contextlib.contextmanager
        def locked():
            seen.append("lock")
            yield
            seen.append("unlock")
        with mock.patch.object(rl, "locked", locked), \
                mock.patch.object(rl, "write_atomic", lambda *a: (seen.append("write"), write(*a))):
            rl.set_lesson("low", False)
        self.assertEqual(seen, ["lock", "write", "unlock"])

    # In both, stdout ends only once everything holding it has: a grandchild left behind would keep
    # the caller's $(...) open, then say "late".
    def test_the_time_limit_ends_the_command_and_what_it_started(self):
        self.supports(5)
        rc, out, _ = self.cli("with-lesson", "low", "1", "--", "sh", "-c", "(sleep 5; echo late) & wait")
        self.assertEqual((rc, out), (rl.TIMED_OUT, ""))
        rl.set_lesson("low", False)   # the lock is free again

    def test_a_signal_that_ends_the_command_ends_what_it_started_too(self):
        self.supports(5)
        rc, out, _ = self.cli("with-lesson", "low", "20", "--", "sh", "-c", "(sleep 5; echo late) & kill -TERM $$")
        self.assertEqual((rc, out), (rl.TIMED_OUT, ""))

    def test_an_interrupt_ends_the_command_and_is_no_answer_either(self):
        self.supports(5)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(sig=sig), \
                    self.guarded("echo started; (sleep 5; echo late) & wait", signal.default_int_handler) as p:
                self.assertEqual(p.stdout.readline(), "started\n")
                p.send_signal(sig)
                self.assertEqual(p.stdout.read(), "")
                self.assertEqual(p.wait(), rl.TIMED_OUT)

    def test_a_hangup_the_caller_ignores_ends_nothing(self):
        """As under nohup."""
        self.supports(5)
        with self.guarded("echo started; sleep 1; echo done", signal.SIG_IGN) as p:
            self.assertEqual(p.stdout.readline(), "started\n")
            p.send_signal(signal.SIGHUP)
            self.assertEqual(p.stdout.read(), "done\n")
            self.assertEqual(p.wait(), 0)

    def guarded(self, script, hangup):
        """with-lesson on `script`, started with that answer to SIGHUP (a handler becomes the default)."""
        self.addCleanup(signal.signal, signal.SIGHUP, signal.signal(signal.SIGHUP, hangup))
        return subprocess.Popen([sys.executable, str(HERE / "review_learn.py"), "with-lesson", "low", "20", "--",
                                 "sh", "-c", script], stdout=subprocess.PIPE, text=True)

    def test_an_interrupt_while_the_command_starts_ends_it_too(self):
        self.supports(5)
        real, started = subprocess.Popen, []
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            # Not the default action: one that is not held must fail here, not end the test run.
            self.addCleanup(signal.signal, sig, signal.signal(sig, signal.default_int_handler))

            def popen(*a, **kw):
                started.append(real(*a, **kw))
                os.kill(os.getpid(), sig)
                return started[-1]
            with self.subTest(sig=sig), mock.patch.object(rl, "_config", dict), \
                    mock.patch.object(rl.subprocess, "Popen", popen):
                try:
                    self.assertEqual(rl.run_while_on("low", 20, ["sleep", "5"]), rl.TIMED_OUT)
                    self.assertEqual(started[-1].returncode, -signal.SIGKILL)
                finally:
                    started[-1].kill()
                    started[-1].wait()

    def test_a_fault_once_the_command_started_is_not_a_lesson_that_is_off(self):
        """Ship takes "off" for proof that nothing went out."""
        self.supports(5)
        for sig in (signal.SIGTERM, signal.SIGHUP):
            self.addCleanup(signal.signal, sig, signal.getsignal(sig))
        p = mock.Mock(pid=1, returncode=None)
        p.wait.side_effect = [RuntimeError("broke"), 0]
        with mock.patch.object(rl, "_config", dict), mock.patch.object(rl.os, "killpg"), \
                mock.patch.object(rl.subprocess, "Popen", return_value=p):
            self.assertEqual(rl.main(["with-lesson", "low", "5", "--", "true"]), rl.TIMED_OUT)

    def test_an_unknown_lesson_is_named_and_runs_nothing(self):
        self.supports(5)
        ran = self.tmp / "ran"
        for args in (("lesson-on", "lwo"), ("with-lesson", "lwo", "5", "--", "touch", str(ran))):
            rc, out, err = self.cli(*args)
            self.assertEqual((rc, out), (2, ""))
            self.assertIn("invalid choice: 'lwo'", err)
        self.assertFalse(ran.exists())

    def test_a_time_limit_that_is_no_positive_number_runs_nothing(self):
        self.supports(5)
        ran = self.tmp / "ran"
        for limit in ("0", "-1", "abc", ""):
            with self.subTest(limit=limit):
                rc, out, err = self.cli("with-lesson", "low", limit, "--", "touch", str(ran))
                self.assertEqual((rc, out), (2, ""))
                self.assertIn("usage:", err)
        self.assertFalse(ran.exists())

    def test_lessons_that_cannot_be_read_are_one_line_and_exit_1(self):
        def refused(*says):
            rc, out, err = self.cli("lessons")
            self.assertEqual((rc, out, err.count("\n")), (1, "", 1), err)
            for x in says:
                self.assertIn(x, err)
        self.learn.mkdir(parents=True, exist_ok=True)
        for text in ("{", '{"off": [], "reasons": {}}'):
            (self.learn / "choices.json").write_text(text)
            refused("choices.json", "must be")
        (self.learn / "choices.json").unlink()
        self.config("PR_REVIEW_LEARN=on", mode=0o644)
        refused("config.env", "readable by others")
        (self.tmp / "config.env").unlink()
        (self.tmp / "config.env").symlink_to(self.tmp / "gone")
        refused("config.env", "can't be read")


class Capture(Base):
    def test_prepare_records_the_proposal(self):
        d = self.stored(7, findings=[finding("low"), finding("medium"), finding("high", route="pre-existing"),
                                     finding("high", verdict="REFUTED")])
        rl.record_prepare(d)
        self.assertEqual((d / "decision/proposed").read_text(), "request-changes\n")
        e, = rl.read_events()
        e.pop("ts")
        self.assertEqual(e, {"kind": "prepare", "key": "acme/widgets#7", "url": URL % 7, "sha": A, "lesson": None,
                             "base": "request-changes", "final": "request-changes", "severity": "medium"})

    def test_a_softened_decision_keeps_its_base(self):
        d = self.stored(7, decision="approve", **{"lesson.json": '{"id": "low", "base": "request-changes"}'})
        rl.record_prepare(d)
        e, = rl.read_events()
        self.assertEqual((e["base"], e["final"], e["lesson"]), ("request-changes", "approve", "low"))
        self.assertEqual((d / "decision/proposed").read_text(), "approve\n")

    def test_changes_requested_by_hand_over_a_lesson_contradicts_it(self):
        """--decide drops lesson.json; the prepare event still knows what the tool had proposed."""
        d = self.stored(7, decision="approve", **{"lesson.json": '{"id": "low", "base": "request-changes"}'})
        with mock.patch.object(rl, "utcnow", lambda: T0):
            rl.record_prepare(d)
        (d / "decision/lesson.json").unlink()
        (d / "decision/decision").write_text("request-changes\n")
        (d / "decision/posted").write_text("https://x/1\n")
        with mock.patch.object(rl, "utcnow", lambda: T0):
            rl.record_ship(d)
        (self.learn / "reviews.json").write_text(json.dumps({"acme/widgets#7": {"state": "OPEN", "reviews": [
            {"state": "CHANGES_REQUESTED", "at": at(1), "sha": A, "url": "https://x/1"}]}}))
        self.assertEqual(self.count()[:2], (0, 1))

    def test_ship_records_who_what_and_where_once(self):
        d = self.stored(7, decision="approve", proposed="approve", posted="https://x/1", **{"lesson.json": '{"id": "low"}'})
        os.environ["PEER_REVIEW_SHIPPER"] = "watch"
        rl.record_ship(d)
        rl.record_ship(d)
        e, = rl.read_events()
        e.pop("ts")
        self.assertEqual(e, {"kind": "ship", "key": "acme/widgets#7", "sha": A, "human": False, "proposed": "approve",
                             "shipped": "approve", "lesson": "low", "url": "https://x/1"})

    def test_hooks_are_silent_and_never_fail(self):
        for args in (("record", "prepare", "/nope"), ("record", "ship", "/nope"), ("record",)):
            self.assertEqual(self.cli(*args)[:2], (0, ""), args)
        self.assertIn("/nope", (self.learn / "errors.log").read_text())
        os.environ["PR_REVIEW_LEARN_DIR"] = "/dev/null/x"
        self.assertEqual(self.cli("record", "prepare", str(self.stored(7)))[:2], (0, ""))
        self.assertEqual(self.cli("sync")[:2], (0, ""))


class Sync(Base):
    def gh(self, **prs):
        """pr=(state, *(review state, minute, login))"""
        os.environ["STUB_PRS"] = json.dumps({"acme/widgets#" + k[1:]: {"state": v[0], "reviews": {"nodes": [
            {"state": s, "submittedAt": at(m), "url": "https://x/%s-%d" % (k, m), "author": {"login": who},
             "commit": {"oid": A}} for s, m, who in v[1:]]}} for k, v in prs.items()})

    def sync(self, now=None):
        self.log.write_text("")
        said = rl.sync(now=now)
        self.asked = self.log.read_text().splitlines()
        return said

    def saved_reviews(self):
        return json.loads((self.learn / "reviews.json").read_text())

    def test_fifty_prs_a_query(self):
        for n in range(1, 52):
            self.proposed(n)
        self.sync()
        self.assertEqual([len(c.split()) for c in self.asked], [50, 1])

    def test_only_the_owners_reviews_are_kept(self):
        self.proposed(1)
        self.gh(p1=("OPEN", ("APPROVED", 5, "me"), ("CHANGES_REQUESTED", 6, "someone")))
        self.sync()
        self.assertEqual(self.saved_reviews()["acme/widgets#1"]["reviews"],
                         [{"state": "APPROVED", "at": at(5), "sha": A, "url": "https://x/p1-5"}])
        self.assertEqual(self.count()[:2], (1, 0))

    def test_approved_and_merged_between_two_ticks_is_captured_then_final(self):
        self.proposed(1)
        self.gh(p1=("OPEN",))
        self.sync()
        self.gh(p1=("MERGED", ("APPROVED", 5, "me")))
        self.sync()
        self.assertEqual(self.count()[:2], (1, 0))
        self.sync()
        self.assertEqual(self.asked, [])

    def test_a_closed_pr_is_asked_again_a_day_later(self):
        self.proposed(1)
        self.gh(p1=("CLOSED",))
        self.sync(now=T0)
        self.sync(now=T0 + timedelta(hours=23))
        self.assertEqual(self.asked, [])
        self.sync(now=T0 + timedelta(hours=25))
        self.assertEqual(self.asked, ["acme/widgets#1"])

    def test_the_first_run_backfills_from_the_stores_and_the_second_adds_nothing(self):
        d = self.stored(1, findings=[finding("medium", security=None)], proposed="request-changes")
        os.utime(d / "decision/proposed", (T0.timestamp(),) * 2)
        (d / "decision/decision").write_text("approve\n")     # by hand, later
        self.stored(2, why="approve: set by hand", decision="approve")
        self.gh(p1=("OPEN", ("APPROVED", 5, "me")))
        self.sync(now=T0)
        self.assertEqual(self.count("medium")[:2], (1, 0))
        self.assertEqual([(e["key"], e["ts"]) for e in rl.read_events()], [("acme/widgets#1", at(0))])
        before = [(self.learn / n).read_text() for n in ("events.jsonl", "reviews.json")]
        self.sync(now=T0)
        self.assertEqual(before, [(self.learn / n).read_text() for n in ("events.jsonl", "reviews.json")])

    def test_a_re_review_does_not_lose_the_backfilled_proposal(self):
        self.stored(1, proposed="request-changes")
        self.sync()
        rl.record_prepare(self.stored(1, sha=B, proposed="request-changes"))
        self.sync()
        self.assertEqual([e["sha"] for e in rl.read_events()], [A, B])

    def test_gh_down_keeps_the_file_and_exits_0(self):
        self.proposed(1)
        self.gh(p1=("OPEN", ("APPROVED", 5, "me")))
        self.sync()
        before = (self.learn / "reviews.json").read_text()
        os.environ["STUB_DOWN"] = "1"
        rc, out, err = self.cli("sync")
        self.assertEqual((rc, out), (0, ""))
        self.assertIn("GitHub did not answer", err)
        self.assertEqual((self.learn / "reviews.json").read_text(), before)

    def test_chunks_after_the_budget_are_not_asked_and_are_counted(self):
        for n in range(1, 4):
            self.proposed(n)
        clock, asked = [0], []

        def ask(urls, timeout):
            asked.append(timeout)
            clock[0] += 30
            return {}
        with mock.patch.object(rl, "CHUNK", 1), mock.patch.object(rl, "_ask", ask), \
                mock.patch.object(rl.time, "monotonic", lambda: clock[0]):
            said = rl.sync()
        self.assertEqual(asked, [40, 10])
        self.assertIn("did not answer 1 of 3 requests", said)

    def test_more_than_a_page_of_reviews_is_read_to_the_end(self):
        self.proposed(1)
        self.proposed(2)
        os.environ["STUB_PAGE"] = "2"
        others = [("APPROVED", m, "someone") for m in range(6, 10)]
        self.gh(p1=("OPEN", ("CHANGES_REQUESTED", 5, "me"), *others), p2=("OPEN", ("APPROVED", 5, "me")))
        self.assertIsNone(self.sync())
        self.assertEqual(self.count()[:2], (1, 1))
        self.assertEqual(self.asked, ["acme/widgets#1 acme/widgets#2", "acme/widgets#1", "acme/widgets#1"])

    def test_a_pr_whose_pages_did_not_all_arrive_keeps_its_last_reviews(self):
        self.proposed(1)
        self.proposed(2)
        self.gh(p1=("OPEN", ("CHANGES_REQUESTED", 5, "me")))
        self.sync()
        os.environ.update(STUB_PAGE="1", STUB_DOWN_FROM="1")
        self.gh(p1=("OPEN", ("APPROVED", 6, "me"), ("APPROVED", 7, "me")), p2=("OPEN", ("APPROVED", 5, "me")))
        said = self.sync()
        self.assertEqual(self.count()[:2], (1, 1), "the other one's are new")
        self.assertIn("did not send all the reviews of 1 PR", said or "")

    def test_the_least_recently_asked_go_first(self):
        """So a budget that never reaches the end still reaches every PR in time."""
        for n in range(1, 5):
            self.proposed(n)
        self.gh(**{"p%d" % n: ("OPEN",) for n in range(1, 5)})
        clock, real, seen = [0], rl._ask, []

        def ask(*a):
            clock[0] += 25
            return real(*a)
        with mock.patch.object(rl, "CHUNK", 1), mock.patch.object(rl, "_ask", ask), \
                mock.patch.object(rl.time, "monotonic", lambda: clock[0]):
            for day in range(3):
                self.sync(now=T0 + timedelta(days=day))
                seen.append([a[-1] for a in self.asked])
        self.assertEqual(seen, [["1", "2"], ["3", "4"], ["1", "2"]])

    def test_one_that_never_answers_does_not_hold_back_the_others(self):
        """Asked and silent is still asked: it goes behind the ones not reached yet."""
        for n in range(1, 4):
            self.proposed(n)
        self.gh(p2=("OPEN",), p3=("OPEN",))
        for silent in (None, {}):   # the whole request failed; GitHub has no such PR
            with self.subTest(silent=silent):
                clock, real, seen = [0], rl._ask, []
                (self.learn / "asked.json").unlink(missing_ok=True)

                def ask(pages, timeout):
                    seen.append(pages[0][0][-1])
                    clock[0] += 45
                    return silent if seen[-1] == "1" else real(pages, timeout)
                with mock.patch.object(rl, "CHUNK", 1), mock.patch.object(rl, "_ask", ask), \
                        mock.patch.object(rl.time, "monotonic", lambda: clock[0]):
                    for day in range(4):
                        self.sync(now=T0 + timedelta(days=day))
                self.assertEqual(seen, ["1", "2", "3", "1"])

    def test_a_damaged_order_is_started_again(self):
        self.proposed(1)
        self.proposed(2)
        self.gh(p1=("OPEN",), p2=("OPEN",))
        for bad in ("{", "[]", '{"acme/widgets#1": 3}'):
            (self.learn / "asked.json").write_text(bad)
            self.assertIsNone(self.sync(now=T0), bad)
            self.assertEqual(json.loads((self.learn / "asked.json").read_text()),
                             {"acme/widgets#1": at(0), "acme/widgets#2": at(0)})

    def test_a_gh_that_hangs_is_cut_off(self):
        self.proposed(1)
        os.environ["STUB_HANG"] = "1"
        with mock.patch.object(rl, "BUDGET", .5):   # left to finish, the stub would answer
            said = rl.sync()
        self.assertIn("did not answer 1 of 1 requests", said)

    def test_a_sync_that_breaks_says_so_and_exits_0(self):
        """The watcher takes a silent sync for one that worked, and leaves it for a day."""
        self.proposed(1)
        (self.learn / "reviews.json").write_text(json.dumps({"acme/widgets#1": {"state": "CLOSED", "asked": "garbage"}}))
        rc, out, err = self.cli("sync")
        self.assertEqual((rc, out), (0, ""))
        self.assertIn("the lessons sync broke: ", err)
        self.assertIn("sync: ", (self.learn / "errors.log").read_text())

    def test_a_repo_that_is_gone_does_not_hold_back_the_others(self):
        self.proposed(1)
        self.proposed(2)
        self.gh(p2=("OPEN", ("APPROVED", 5, "me")))
        self.sync()
        self.assertEqual(list(self.saved_reviews()), ["acme/widgets#2"])

    def test_no_command_writes_to_github(self):
        self.supports(5)
        d = str(self.stored(7, posted="https://x/1"))
        for args in (("record", "prepare", d), ("record", "ship", d), ("sync",), ("soften",), ("lesson-on", "low"),
                     ("with-lesson", "low", "5", "--", "true"), ("lessons",)):
            self.assertEqual(self.cli(*args, stdin=json.dumps([finding()]))[0], 0, args)
        rl.set_lesson("low", False)
        rl.set_reason("acme/widgets#100", "not-read")
        self.assertEqual([x for x in self.log.read_text().splitlines() if x.startswith("WRITE")], [])


if __name__ == "__main__":
    unittest.main()
