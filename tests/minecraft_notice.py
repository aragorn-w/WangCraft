#!/usr/bin/env python3
"""Tests for minecraft/version-notice.py that touch nothing real: Paper's API,
docker compose and the host's host-alert are stand-ins, and HOME is a temporary
folder. Run: tests/minecraft_notice.py (exit 0 = all passed)."""

import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

TEMP = tempfile.TemporaryDirectory()
os.environ["HOME"] = TEMP.name
os.environ.pop("XDG_STATE_HOME", None)
ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location(
    "notice", ROOT / "minecraft/version-notice.py"
)
notice = importlib.util.module_from_spec(spec)
spec.loader.exec_module(notice)

WEEK = 7 * 86400
NOW = 1_800_000_000
FAMILIES = {
    "26.4": ["26.4.1", "26.4", "26.4-rc-2", "26.4-rc-1"],
    "26.3": ["26.3", "26.3-rc-3"],
    "26.2": ["26.2", "26.2-rc-2"],
    "1.21": ["1.21.11", "1.21.11-rc2", "1.21"],
}


def build(number, channel, day="2026-12-22"):
    return {"id": number, "time": f"{day}T13:22:05Z", "channel": channel}


class Case(unittest.TestCase):
    def setUp(self):
        notice.STATE = Path(tempfile.mkdtemp(dir=TEMP.name)) / "minecraft"
        notice.NOTED = notice.STATE / "notice.json"
        notice.ALERT = Path(tempfile.mkdtemp(dir=TEMP.name)) / "host-alert"
        notice.ALERT.touch()
        self.version = "26.3"
        self.runs = None  # what the server runs, if not what compose.yaml sets
        self.families = json.loads(json.dumps(FAMILIES))
        self.builds = {
            "26.4.1": [build(83, "ALPHA"), build(80, "ALPHA")],
            "26.4": [build(40, "ALPHA")],
        }
        self.down = False  # Paper does not answer
        self.asked, self.sent, self.sends = [], [], True
        notice.fetch, notice.run, notice.say = self.fetch, self.run_, lambda text: None

    def fetch(self, url):
        self.asked.append(url)
        if self.down:
            raise notice.NotNow(f"{url}: no route")
        if url == notice.PAPER:
            return {"project": {"id": "paper"}, "versions": self.families}
        version = url.removeprefix(f"{notice.PAPER}/versions/").removesuffix("/builds")
        return self.builds[version]

    def run_(self, *argv, timeout=60):
        if argv[0] == notice.ALERT:
            self.assertEqual(argv[1], "minecraft")
            if self.sends:
                self.sent.append(argv[2])
            return SimpleNamespace(
                returncode=0 if self.sends else 1, stdout="", stderr=""
            )
        if argv[:2] == ("docker", "exec"):
            manifest = {"minecraftVersion": self.runs or self.version, "build": 277}
            return SimpleNamespace(returncode=0, stdout=json.dumps(manifest), stderr="")
        self.assertEqual([str(a) for a in argv[-3:]], ["config", "--format", "json"])
        config = {"services": {"minecraft": {"environment": {"VERSION": self.version}}}}
        return SimpleNamespace(returncode=0, stdout=json.dumps(config), stderr="")

    def told(self):
        return json.loads(notice.NOTED.read_text()).get("told")

    def test_nothing_newer_is_stable(self):
        self.builds["26.4.1"] = [
            *self.builds["26.4.1"],
            build(91, "BETA", "2026-12-01"),
        ]
        notice.look(NOW)
        self.assertEqual((self.sent, self.told()), ([], []))
        # Every newer release was asked about, not only the newest.
        asked = [
            url.split("/versions/")[1] for url in self.asked if "/versions/" in url
        ]
        self.assertEqual(asked, ["26.4.1/builds", "26.4/builds"])

    def test_a_newer_version_becomes_stable(self):
        self.builds["26.4.1"] = [
            build(90, "STABLE", "2027-01-20"),
            build(88, "STABLE", "2027-01-18"),
            build(83, "ALPHA"),
        ]
        notice.look(NOW)
        self.assertEqual(len(self.sent), 1)
        for said in (
            "Paper, the server software, has had a stable version for Minecraft 26.4.1",
            "for Minecraft 26.4.1 since 2027-01-18.",
            "your server stays on 26.3, and this notice changes nothing about who can join.",
            "everybody needs Minecraft 26.4.1 or newer afterwards",
            "the world cannot be moved back, so take a backup first",
            "~/minecraft/README.md under Updates",
        ):
            self.assertIn(said, self.sent[0])
        notice.look(NOW + WEEK)  # once per version
        self.assertEqual((len(self.sent), self.told()), (1, ["26.4.1"]))

    def test_recommended_counts_as_stable(self):
        self.builds["26.4"] = [
            build(41, "RECOMMENDED", "2027-01-02"),
            build(40, "ALPHA"),
        ]
        notice.look(NOW)
        self.assertIn(
            "for Minecraft 26.4 since 2027-01-02",
            self.sent[0],
        )

    def test_the_newest_stable_one_is_named_and_a_later_one_again(self):
        self.builds["26.4"] = [build(41, "STABLE", "2027-01-02")]
        notice.look(NOW)
        self.builds["26.4.1"] = [build(90, "STABLE", "2027-01-20")]
        notice.look(NOW + WEEK)
        self.assertEqual(self.told(), ["26.4", "26.4.1"])
        self.assertIn("for Minecraft 26.4.1 since", self.sent[1])

    def test_no_word_about_what_is_not_a_release(self):
        self.families["26.5"] = ["26.5-rc-1", "26.5-pre-2", "26.5-SNAPSHOT"]
        self.builds = {**self.builds, "26.5-rc-1": [build(1, "STABLE")]}
        notice.look(NOW)
        self.assertEqual(self.sent, [])
        self.assertFalse([url for url in self.asked if "26.5" in url])

    def test_versions_are_compared_as_numbers(self):
        self.version = "26.9"
        self.families["26.9"] = ["26.9"]
        self.families["26.10"] = ["26.10"]
        self.builds = {"26.10": [build(5, "STABLE", "2027-06-01")]}
        notice.look(NOW)
        self.assertIn("for Minecraft 26.10 since", self.sent[0])

    def test_nothing_is_said_while_a_move_by_hand_is_under_way(self):
        # compose.yaml already says 26.4, the server still runs 26.3.
        self.builds["26.4.1"] = [build(90, "STABLE", "2027-01-20")]
        self.version, self.runs = "26.4", "26.3"
        notice.look(NOW)
        self.assertEqual(
            (self.sent, [u for u in self.asked if "/versions/" in u]), ([], [])
        )

    def test_already_on_the_newest(self):
        self.version = "26.4.1"
        notice.look(NOW)
        self.assertEqual(
            (self.sent, [u for u in self.asked if "/versions/" in u]), ([], [])
        )

    def test_a_message_that_was_not_delivered_comes_again(self):
        self.builds["26.4"] = [build(41, "STABLE", "2027-01-02")]
        self.sends = False
        notice.look(NOW)
        self.assertEqual(self.told(), [])
        self.sends = True
        notice.look(NOW + WEEK)
        self.assertEqual((len(self.sent), self.told()), (1, ["26.4"]))

    def test_a_host_without_host_alert_has_it_in_its_log_every_week(self):
        notice.ALERT.unlink()
        self.builds["26.4"] = [build(41, "STABLE", "2027-01-02")]
        said = []
        notice.say = said.append
        notice.look(NOW)
        notice.look(NOW + WEEK)
        self.assertEqual(self.told(), [])  # not told: it comes once host-alert is there
        self.assertEqual(
            len([s for s in said if "a stable version for Minecraft 26.4 since" in s]),
            2,
        )
        notice.ALERT.touch()
        notice.look(NOW + 2 * WEEK)
        self.assertEqual((len(self.sent), self.told()), (1, ["26.4"]))

    def test_paper_does_not_answer_for_weeks(self):
        self.down = True
        for week in range(4):
            notice.look(NOW + week * WEEK)
        self.assertEqual(self.sent, [])
        self.sends = False
        notice.look(NOW + 4 * WEEK)  # the message does not get out: not counted as said
        self.sends = True
        self.assertEqual(self.sent, [])
        notice.look(NOW + 4 * WEEK + 1)
        notice.look(NOW + 5 * WEEK)
        self.assertEqual(len(self.sent), 1)  # said once
        self.assertIn("for four weeks it has not been able to ask Paper", self.sent[0])
        self.assertIn("The server itself is not affected.", self.sent[0])
        self.down = False
        notice.look(NOW + 6 * WEEK)
        self.down = True
        notice.look(NOW + 7 * WEEK)  # the count starts again
        self.assertEqual(len(self.sent), 1)

    def test_answers_in_another_form_are_no_answer(self):
        for broken in (
            lambda: self.families.clear(),  # the server's own version is not listed
            lambda: self.builds.update({"26.4.1": {"error": "x"}}),
            lambda: self.builds.update({"26.4.1": [{"id": 1, "channel": "STABLE"}]}),
            lambda: setattr(self, "version", "latest"),
        ):
            self.setUp()
            broken()
            notice.look(NOW)
            self.assertEqual(self.sent, [])
            self.assertEqual(
                json.loads(notice.NOTED.read_text())["unanswered_since"], NOW
            )

    def test_check_tells_nobody_and_remembers_nothing(self):
        self.builds["26.4"] = [build(41, "STABLE", "2027-01-02")]
        self.assertEqual(notice.main(["version-notice.py", "check"]), 0)
        self.assertEqual((self.sent, notice.NOTED.exists()), ([], False))
        self.down = True
        self.assertEqual(notice.main(["version-notice.py", "check"]), 1)
        self.assertEqual(notice.main(["version-notice.py", "what"]), 64)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=1)
