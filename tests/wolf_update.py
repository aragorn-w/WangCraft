#!/usr/bin/env python3
"""Tests for wolf/update.py and for wolf-check.py's container check. They touch
nothing real: Docker, systemd, nvidia-smi and GitHub are stand-ins, and HOME and
WOLF_DATA are temporary folders.
Run: tests/wolf_update.py (exit 0 = all passed)."""

import copy
import fcntl
import importlib.util
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
TEMP = tempfile.TemporaryDirectory()
os.environ["HOME"] = f"{TEMP.name}/home"
os.environ["WOLF_DATA"] = f"{TEMP.name}/data"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


update = load("update", ROOT / "wolf/update.py")
check = load("wolf_check", ROOT / "wolf/wolf-check.py")
RUN = Path(TEMP.name, "run")  # where the stand-in wolf-up.sh leaves its marks
REAL = {
    name: getattr(update, name)
    for name in ("run", "trial", "clean", "why_not_now", "say", "github")
}
DAY = 86400


def soon(days):
    """The date that many days from now, as the messages write it."""
    return time.strftime("%Y-%m-%d", time.localtime(time.time() + days * DAY))


CARD = "GPU-00000000-0000-0000-0000-000000000000"
CONFIG = f"""
hostname = "x"
uuid = "u"
paired_clients = []
[[profiles]]
id = "p"
[[profiles.apps]]
title = "Minecraft"
runner = {{ type = "docker", image = "{update.LIVE}" }}
"""


def iso(age):
    return datetime.fromtimestamp(time.time() - age, UTC).isoformat()


def digest(n):
    return f"sha256:{n:064x}"


def base(n):
    return f"{update.BASE_REPO}@{digest(n)}"


class World:
    """Docker's images, GitHub's releases and the rest, as update.py sees them."""

    def __init__(self):
        self.images = {}  # tag or digest -> Id
        self.info = {}  # Id -> what inspect says
        self.calls, self.built = [], []
        self.offered, self.updates = "11.1.1", 0
        self.kept = {"11.1.0", "11.1.1"}  # older ones that the repository still has
        self.prism_age, self.wolf_age = 30 * DAY, 30 * DAY
        self.base = 1
        self.wolf_commit, self.wolf_tag = "a" * 40, "v2026.12"
        self.wolf_label = None  # a wrong revision label in the new image
        self.build_gives = None  # a Prism version other than the one asked for
        self.build_fails = False
        self.offline_ok = self.host_ok = True
        self.offline_status = 0
        self.query_fails, self.broken_base = False, None
        self.trials, self.tried = {}, []  # Id of an image -> why its trial fails
        self.add("live", update.LIVE, age=DAY, prism="11.1.1")
        self.add("wolf0", update.wolf_image(), age=40 * DAY, commit="a" * 40)

    def add(self, name, *tags, age=0.0, prism="", commit="", digests=()):
        labels = {"wangcraft.dockerfile": update.dockerfile_sum()}
        if commit:
            labels = {"org.opencontainers.image.revision": commit}
        else:
            labels["wangcraft.base"] = base(1)
            labels["wangcraft.default-base"] = update.default_base()
        self.info[name] = {
            "Id": name,
            "Created": iso(age),
            "RepoDigests": list(digests),
            "Config": {"Labels": labels},
            "prism": prism,
        }
        for tag in tags:
            self.images[tag] = name

    def find(self, ref):
        return self.images.get(ref) or (ref if ref in self.info else None)

    def run(self, *argv, timeout=60, check=True, text=""):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        out, code = self.answer(argv)
        if check and code:
            raise update.Failed(f"{argv[0]} {argv[1]}: failed")
        return SimpleNamespace(
            stdout=out,
            stderr={0: "", 1: "No such image or object"}.get(code, "trouble"),
            returncode=code,
        )

    def answer(self, argv):
        match argv:
            case ["docker", "image", "inspect", ref]:
                found = self.find(ref)
                if not found:
                    return "", 1
                tags = [t for t, name in self.images.items() if name == found]
                return json.dumps([{**self.info[found], "RepoTags": tags}]), 0
            case ["docker", "image", "ls", *_]:
                return "\n".join(t for t in self.images if ":candidate-" in t), 0
            case ["docker", "tag", old, new]:
                self.images[new] = self.images.get(old) or self.find(old)
                return "", 0 if self.images[new] else 1
            case ["docker", "image", "rm", ref]:
                if (
                    ref in self.info
                ):  # by Id: Docker does it if there is one tag or none
                    tags = [t for t, name in self.images.items() if name == ref]
                    if len(tags) > 1:
                        return "", 1
                    for tag in tags:
                        del self.images[tag]
                    del self.info[ref]
                else:
                    self.images.pop(ref, None)
                return "", 0
            case ["docker", "buildx", "imagetools", "inspect", ref, *_]:
                labels = {update.REVISION: self.wolf_label or self.wolf_commit}
                info = {"digest": digest(9), "image": {"config": {"Labels": labels}}}
                if ref == f"{update.BASE_REPO}:fedora":
                    info = {"digest": digest(self.base), "image": {"config": {}}}
                return json.dumps(info), 0
            case ["docker", "build", *rest]:
                self.built.append(argv)
                asked = next(a for a in rest if a.startswith("PRISM=")).partition("=")[
                    2
                ]
                if self.build_fails:
                    return "", 1
                prism = self.build_gives or asked
                name = f"built{len(self.built) - 1}"
                self.add(name, update.CANDIDATE, prism=prism)
                labels = self.info[name]["Config"]["Labels"]
                labels |= dict(
                    a.split("=", 1) for a in rest if a.startswith("wangcraft.")
                )
                return "", 0
            case ["docker", "pull", "-q", ref] if ref.startswith(update.BASE_REPO):
                self.add(f"base{ref[-1]}", ref)
                return "", 0
            case ["docker", "pull", "-q", ref]:
                self.add("wolf1", ref, commit=self.wolf_commit)
                return "", 0
            case ["docker", "run", *rest] if "rpm" in rest:
                found = self.find(rest[rest.index("rpm") + 1])
                return (self.info[found]["prism"], 0) if found else ("", 1)
            case ["docker", "run", *rest] if "bash" in rest:
                ref = rest[rest.index("bash") + 1]
                prism = self.info[self.find(ref)]["prism"]
                ok = self.offline_ok if ref == update.CANDIDATE else self.host_ok
                w, h, r = update.SIZE
                text = (
                    f"gamescope -b -W {w} -H {h} -r {r} -- prismlauncher\n"
                    "app prismlauncher ended with 124\nLaunchMaximized=false\n"
                    f"MinecraftWinWidth={w if ok else 854}\nMinecraftWinHeight={h}\n"
                    f'PrismLauncher {prism}\nopenjdk version "25.0.5"\n'
                )
                return text, self.offline_status
            case ["docker", "run", *rest] if "sh" in rest:
                self.asked = rest[rest.index("sh") + 1]
                fails = self.query_fails or self.asked == self.broken_base
                versions = "\n".join({self.offered, *self.kept})
                return f"{versions}\n--\n{self.updates}\n", int(fails)
        return "", 0

    def github(self, path, accept=""):
        if path.startswith("PrismLauncher/"):
            return json.dumps({"published_at": iso(self.prism_age)})
        if path.endswith("releases/latest"):
            return json.dumps(
                {"tag_name": self.wolf_tag, "published_at": iso(self.wolf_age)}
            )
        return self.wolf_commit

    def trial(self, wolf, app):
        now = (self.find(wolf), self.find(app))
        self.tried.append(now)
        # Nothing new may be in use yet.
        assert self.info[self.images[update.LIVE]]["Id"] == self.in_use
        for name in now:
            why = self.trials.get(name)
            if isinstance(why, BaseException):
                raise why
            if why:
                raise update.Failed(why)

    @property
    def in_use(self):
        return self._in_use

    def start(self):
        self._in_use = self.images[update.LIVE]


class Case(unittest.TestCase):
    def setUp(self):
        folders = [f"{TEMP.name}/{name}" for name in ("home", "data", "run")]
        subprocess.run(["rm", "-rf", *folders], check=True)
        update.UPDATE.mkdir(parents=True)
        update.CONFIG.parent.mkdir(parents=True)
        update.CONFIG.write_text(CONFIG)
        RUN.mkdir(parents=True)
        for name, real in REAL.items():
            setattr(update, name, real)
        update.CARD_FREE = update.HOME / "wangcoin-status"  # never the host's
        update.CARD_SETTLES = 0
        self.world = World()
        self.said, self.sends = [], True
        update.run, update.github = self.run_, self.world.github
        update.trial, update.why_not_now = self.world.trial, lambda: self.busy
        self.busy = None
        update.clean, update.say = (
            lambda **_: None,
            lambda text: self.said.append(str(text)),
        )
        tool = update.HOME / ".local/bin/host-alert"
        tool.parent.mkdir(parents=True)
        tool.touch()
        self.sent = []

    def tearDown(self):
        for text in self.sent:  # the owner reads first what it is about
            self.assertTrue(text.startswith(f"{update.WHO}: "), text)

    def run_(self, *argv, **kw):
        if str(argv[0]).endswith("host-alert"):
            if not self.sends:
                raise update.Failed("no network")
            self.sent.append(argv[2])
            return SimpleNamespace(stdout="", stderr="", returncode=0)
        return self.world.run(*argv, **kw)

    def daily(self, force=False):
        self.world.start()
        return update.scheduled(force)

    def days_pass(self, days):
        """Every image was seen that much longer ago."""
        seen = {
            ref: t - days * DAY for ref, t in update.remembered(update.SEEN).items()
        }
        update.write(update.SEEN, json.dumps(seen))

    def later(self, days):
        """What was rejected was so that much longer ago."""
        bad = {
            name: [until - days * DAY, text]
            for name, (until, text) in update.remembered(update.BAD).items()
        }
        update.write(update.BAD, json.dumps(bad))

    def used_base(self):
        return update.app_bases(update.image(update.LIVE))[0]

    def live(self):
        return self.world.info[self.world.images[update.LIVE]]["prism"]


class App(Case):
    def test_nothing_new(self):
        self.world.updates = 40  # but the image is only a day old
        self.assertEqual(self.daily(), 0)
        self.assertEqual((self.world.built, self.world.tried, self.sent), ([], [], []))

    def test_new_prism(self):
        self.world.add("oldest", update.PREVIOUS, prism="10.0.0")
        self.world.offered = "12.0.0"
        self.assertEqual(self.daily(), 0)
        self.assertEqual(self.live(), "12.0.0")
        self.assertEqual(self.world.images[update.PREVIOUS], "live")
        self.assertNotIn("oldest", self.world.info)
        self.assertEqual(self.sent, [])
        self.assertIn("Prism 12.0.0", update.read(update.UPDATE / "history.log"))
        self.assertNotIn(update.CANDIDATE, self.world.images)

    def test_previous_is_the_same_image(self):
        self.world.images[update.PREVIOUS] = "live"  # a promotion was cut off
        self.world.offered = "12.0.0"
        self.daily()
        self.assertEqual(self.world.images[update.PREVIOUS], "live")
        self.assertIn("live", self.world.info)

    def test_version_order(self):
        self.world.offered, self.world.kept = "9.4", set()  # an older one is no update
        self.daily()
        self.assertEqual(self.world.built, [])

    def test_young_prism_is_held(self):
        self.world.offered, self.world.prism_age = "12.0.0", DAY
        self.daily()
        self.assertEqual(self.world.built, [])
        self.world.updates = 5
        self.daily(force=True)
        self.assertIn("PRISM=11.1.1", self.world.built[0])
        self.assertEqual(self.live(), "11.1.1")

    def test_new_base(self):
        self.world.base = 2
        self.daily()
        self.days_pass(2)
        self.daily()
        self.assertEqual(self.world.built, [])
        self.days_pass(2)
        self.daily()
        self.assertIn(f"BASE={base(2)}", self.world.built[0])
        self.assertIn(base(2), self.world.images)
        self.assertEqual(self.world.asked, base(2))  # for its packages, too
        self.assertEqual(self.used_base(), base(2))
        self.daily()  # and that is known the next day
        self.assertEqual(len(self.world.built), 1)

    def test_broken_new_base(self):
        self.world.base, self.world.broken_base = 2, base(2)
        self.daily()
        self.days_pass(4)
        self.world.offered = "12.0.0"
        self.daily()  # what is in use is updated without it
        self.assertEqual(self.live(), "12.0.0")
        self.assertEqual(self.used_base(), base(1))
        self.daily()
        pulls = [c for c in self.world.calls if c[:2] == ["docker", "pull"]]
        self.assertEqual((len(pulls), len(self.sent)), (1, 1))  # not every day
        self.assertIn(f"was left alone until {soon(7)}", self.sent[0])
        self.later(8)
        self.world.broken_base = None
        self.daily()
        self.assertEqual(self.used_base(), base(2))

    def test_an_untold_base_rejection_is_dropped_once_the_base_is_used(self):
        self.world.base, self.world.broken_base = 2, base(2)
        self.daily()
        self.days_pass(4)
        self.sends = False
        self.world.offered = "12.0.0"
        self.daily()
        self.later(8)
        self.world.broken_base = None
        self.daily()
        self.assertEqual(self.used_base(), base(2))
        self.sends = True
        self.daily()
        self.assertEqual((self.sent, update.remembered(update.BAD)), ([], {}))

    def test_a_failure_counts_though_the_other_step_waits(self):
        waits = mock.patch.object(
            update, "update_wolf", side_effect=update.Deferred("GitHub")
        )
        fails = mock.patch.object(
            update, "update_app", side_effect=update.Failed("no disk")
        )
        with waits, fails:
            self.assertEqual(self.daily(), 1)
        self.assertIn("no disk", self.sent[0])
        self.assertIn("not now: wolf: GitHub", " ".join(self.said))
        with waits:
            self.assertEqual(self.daily(), 0)

    def test_trouble_after_the_new_version_is_in_use_is_no_failure(self):
        self.world.offered = "12.0.0"
        self.daily()
        self.world.offered, self.done = "12.1.0", 0
        look, noted = update.image, update.note

        def image(ref):  # Docker fails once, right after the promotion
            if self.done == 1:
                self.done = 2
                raise update.Failed("docker image inspect: no answer")
            return look(ref)

        def note(text):
            self.done = 1
            noted(text)

        def run(*argv, **kw):  # and its removals do not finish from then on
            if self.done and [str(a) for a in argv[:3]] == ["docker", "image", "rm"]:
                self.slow.append(argv[3])
                raise update.Failed("docker image: did not finish in 60 s")
            return self.run_(*argv, **kw)

        self.slow = []
        with (
            mock.patch.object(update, "image", side_effect=image),
            mock.patch.object(update, "note", side_effect=note),
            mock.patch.object(update, "run", side_effect=run),
        ):
            self.assertEqual(self.daily(), 0)
        self.assertEqual((self.live(), self.sent, self.done), ("12.1.0", [], 2))
        self.assertIn(update.CANDIDATE, self.slow)
        # The image before the last could not be removed then; the next run does it.
        self.assertEqual(update.remembered(update.OBSOLETE), ["live"])
        self.assertIn("live", self.world.info)
        self.daily()
        self.assertEqual(update.remembered(update.OBSOLETE), [])
        self.assertNotIn("live", self.world.info)

    def test_first_run_on_an_older_host(self):
        # wolf-up.sh's image from before there were labels; and a new base fails.
        self.world.info["live"]["Config"]["Labels"] = {"wangcraft.dockerfile": "old"}
        self.world.base = 2
        self.daily()
        self.assertEqual(self.used_base(), update.default_base())
        self.days_pass(4)
        self.world.trials = {"built1": "crashed"}
        self.daily()
        self.world.updates = 3
        self.daily(force=True)
        self.assertIn(f"BASE={update.default_base()}", self.world.built[-1])
        self.assertEqual(len(self.world.built), 3)

    def test_first_run_with_a_base_that_has_waited(self):
        # An image without labels: the Dockerfile's base comes first, also if
        # somebody has just changed it.
        self.world.info["live"]["Config"]["Labels"] = {"wangcraft.dockerfile": "old"}
        self.world.base = 2
        update.write(update.SEEN, json.dumps({base(2): time.time() - 9 * DAY}))
        self.daily()
        self.assertIn(f"BASE={update.default_base()}", self.world.built[0])
        self.daily()
        self.assertEqual(self.used_base(), base(2))

    def test_new_base_and_trouble_with_the_host(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        self.world.trials = {"built0": "no GPU", "live": "no GPU"}
        self.assertEqual(self.daily(), 1)
        self.world.trials = {}
        self.daily()  # the base is not to blame
        self.assertEqual(self.used_base(), base(2))

    def test_rejected_new_base(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        self.world.trials = {"built0": "crashed"}
        self.assertEqual(self.daily(), 1)
        self.world.updates = 3  # the one in use still gets its packages
        self.assertEqual(self.daily(force=True), 0)
        self.assertEqual(self.world.images[update.LIVE], "built1")
        self.assertEqual(self.used_base(), base(1))
        self.assertEqual(len(self.sent), 1)

    def test_a_player_comes_before_the_new_base_is_pulled(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        look = update.remote

        def slow(ref):
            self.busy = "Wolf is running"
            return look(ref)

        update.remote = slow
        self.addCleanup(setattr, update, "remote", look)
        self.daily()
        self.busy, update.remote = None, look
        self.daily()  # the wait has not begun again
        self.assertEqual(self.used_base(), base(2))

    def test_base_changed_by_hand_comes_first(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)  # the newest one could be used, too
        labels = self.world.info["live"]["Config"]["Labels"]
        labels["wangcraft.default-base"] = base(7)  # the Dockerfile names another now
        labels["wangcraft.base"] = base(7)
        self.daily()
        self.assertIn(f"BASE={update.default_base()}", self.world.built[0])
        self.daily()
        self.assertEqual(self.used_base(), base(2))

    def test_base_in_use_put_into_the_dockerfile(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        self.daily()
        self.assertEqual(self.used_base(), base(2))
        with mock.patch.object(update, "default_base", lambda: base(2)):  # by hand
            self.world.base = 3
            self.daily()
            self.days_pass(4)
            self.daily()  # newer ones are still taken
            self.assertEqual(self.used_base(), base(3))
            self.assertEqual(update.app_bases(update.image(update.LIVE))[1], base(2))
        self.daily()  # and the Dockerfile's base again, by hand: that one, once
        self.assertEqual(self.used_base(), update.default_base())
        self.daily()
        self.assertEqual(self.used_base(), base(3))

    def test_base_changed_by_hand_but_broken(self):
        labels = self.world.info["live"]["Config"]["Labels"]
        labels["wangcraft.default-base"] = base(7)  # the Dockerfile names another now
        self.world.broken_base = update.default_base()
        self.world.offered = "12.0.0"
        self.daily()
        self.assertEqual(self.live(), "12.0.0")
        self.world.broken_base = None  # and it is still to come
        self.assertEqual(update.app_bases(update.image(update.LIVE))[1], base(7))

    def test_prism_unknown_to_github(self):
        self.world.offered, look = "12.0.0", update.github
        update.github = lambda path, accept="": (
            None if path.startswith("PrismLauncher/") else look(path, accept)
        )
        self.daily()
        self.days_pass(4)
        self.daily()
        self.assertEqual((self.live(), self.sent), ("11.1.1", []))
        self.days_pass(11)
        self.daily()
        self.daily()
        self.assertEqual((self.live(), len(self.sent)), ("11.1.1", 1))

    def test_bases_do_not_pile_up(self):
        def bases():
            return [
                ref[-1] for ref in self.world.images if ref.startswith(update.BASE_REPO)
            ]

        for n, fails, left in (
            (2, False, ["2"]),
            (3, True, ["2"]),  # not even asked for: nothing answers
            (4, False, ["2", "4"]),  # :previous was built from 2
            (5, False, ["4", "5"]),
        ):
            self.world.base, self.world.query_fails = n, fails
            self.daily()
            self.days_pass(4)
            self.daily()
            self.assertEqual(sorted(bases()), left, n)
        self.assertEqual(self.sent, [])

    def test_weekly_packages(self):
        self.world.updates = 5
        self.world.info["live"]["Created"] = iso(8 * DAY)
        self.daily()
        self.assertEqual(len(self.world.built), 1)

    def test_only_the_approved_prism(self):
        self.world.offered, self.world.build_gives = "12.0.0", "12.0.1"
        self.assertEqual(self.daily(), 1)
        self.assertIn("PRISM=12.0.0", self.world.built[0])
        self.assertEqual((self.live(), self.world.tried), ("11.1.1", []))
        self.assertIn("expected 'PrismLauncher 12.0.0'", self.sent[0])

    def test_prism_is_kept_with_an_older_base(self):
        self.world.info["live"]["prism"] = self.world.offered = "12.0.0"
        self.world.updates = 3
        self.daily(force=True)
        self.assertIn("PRISM=12.0.0", self.world.built[0])

    def test_offline_test_ends_badly(self):
        with self.assertRaisesRegex(update.Failed, "status 1"):
            self.world.offline_status = 1
            update.offline_test(update.LIVE, "11.1.1")

    def test_build_fails(self):
        self.world.offered, self.world.build_fails = "12.0.0", True
        self.assertEqual([self.daily() for _ in range(3)], [1, 0, 0])
        self.assertEqual((len(self.world.built), len(self.sent)), (1, 1))
        self.assertIn(f"on {soon(0)} a new game image could not be built", self.sent[0])
        self.assertIn(f"It is not tried again before {soon(2)}.", self.sent[0])
        told = {
            key: t - 8 * DAY for key, t in update.remembered(update.ALERTED).items()
        }
        update.write(update.ALERTED, json.dumps(told))
        self.daily()
        self.assertEqual(len(self.sent), 2)  # it goes on, so a reminder a week later
        self.later(3)
        self.world.build_fails = False
        self.daily()
        self.assertEqual(self.live(), "12.0.0")

    def test_new_base_answers_the_second_time(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        ask, refs = update.asked, []

        def once_not(ref):
            refs.append(ref)
            return None if len(refs) == 1 else ask(ref)

        with mock.patch.object(update, "asked", once_not):
            self.daily()
        self.assertEqual((self.used_base(), self.sent), (base(2), []))

    def test_new_base_and_a_short_outage(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        ask, refs = update.asked, []

        def back_after_two(ref):
            refs.append(ref)
            return None if len(refs) <= 2 else ask(ref)

        with mock.patch.object(update, "asked", back_after_two):
            self.daily()
        self.assertEqual((self.sent, update.remembered(update.BAD)), ([], {}))
        self.daily()
        self.assertEqual(self.used_base(), base(2))

    def test_no_way_to_send(self):
        (update.HOME / ".local/bin/host-alert").unlink()
        update.alert("k", "text")
        self.assertEqual(update.remembered(update.ALERTED), {})

    def test_a_player_comes_while_the_new_base_is_pulled(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        pull = update.pull

        def slow(ref):
            pull(ref)
            self.busy, self.world.asked = "Wolf is running", None

        with mock.patch.object(update, "pull", slow):
            self.daily()
        self.assertEqual((self.world.asked, update.remembered(update.BAD)), (None, {}))

    def test_a_query_that_hangs(self):
        with mock.patch.object(
            update, "run", side_effect=update.Failed("did not finish")
        ):
            self.assertIsNone(update.asked(update.LIVE))

    def test_no_network_when_a_new_base_is_due(self):
        self.world.base = 2
        self.daily()
        self.days_pass(4)
        self.world.query_fails = True
        self.assertEqual((self.daily(), self.sent), (0, []))
        self.world.query_fails = False
        self.daily()  # the base is not to blame
        self.assertEqual(self.used_base(), base(2))

    def test_repositories_unreachable(self):
        self.world.query_fails = True
        self.assertEqual(self.daily(), 0)
        self.assertEqual((self.world.built, self.sent), ([], []))
        self.assertIn("not now", self.said[-1])

    def test_offline_test_fails(self):
        self.world.offered, self.world.offline_ok = "12.0.0", False
        self.assertEqual(self.daily(), 1)
        self.assertEqual((self.live(), self.world.tried), ("11.1.1", []))
        self.assertIn("MinecraftWinWidth", self.sent[0])
        self.assertEqual(self.daily(), 0)  # not built again every day
        self.assertEqual((len(self.world.built), len(self.sent)), (1, 1))
        self.assertNotIn(update.CANDIDATE, self.world.images)

    def test_bad_version(self):
        self.world.offered, self.world.trials = (
            "12.0.0",
            {"built0": "gamescope crashed"},
        )
        self.sends = False  # the message does not get through the first time
        self.assertEqual(self.daily(), 1)
        self.assertEqual(self.live(), "11.1.1")
        self.assertEqual([t[1] for t in self.world.tried], ["built0", "live", "built0"])
        self.assertNotIn(update.PREVIOUS, self.world.images)
        self.sends = True
        for _ in range(3):
            self.assertEqual(self.daily(), 0)  # not tried again the next day
        self.assertEqual(len(self.world.built), 1)
        self.assertEqual(len(self.sent), 1)  # but said, once
        self.assertIn("gamescope crashed", self.sent[0])
        self.world.offered = "12.0.1"  # a newer one is tried
        self.world.trials["built1"] = "crashed, too"
        self.assertEqual(self.daily(), 1)
        self.world.offered = "12.0.0"  # that one withdrawn: the first is still bad
        self.assertEqual(self.daily(), 0)
        self.assertEqual((len(self.world.built), self.live()), (2, "11.1.1"))
        self.world.offered = "12.0.2"
        self.assertEqual(self.daily(), 0)
        self.assertEqual(self.live(), "12.0.2")

    def test_a_passing_trouble(self):
        self.world.offered, trial = "12.0.0", update.trial
        self.world.trials = {"built0": "no DNS"}

        def once(*images):
            try:
                trial(*images)
            finally:
                self.world.trials = {}

        update.trial = once
        self.assertEqual(self.daily(), 0)
        self.assertEqual((self.live(), self.sent), ("12.0.0", []))

    def test_a_player_comes_during_the_lookups(self):
        self.world.offered, look = "12.0.0", update.github

        def slow(path, accept=""):
            self.busy = "Wolf is running"
            return look(path, accept)

        update.github = slow
        self.world.wolf_commit = "b" * 40  # and a new Wolf is out
        self.assertEqual(self.daily(), 0)
        self.assertEqual((self.live(), self.world.built), ("11.1.1", []))
        asked = [
            c[4]
            for c in self.world.calls
            if c[:3] == ["docker", "buildx", "imagetools"]
        ]
        self.assertEqual(asked, [f"{update.BASE_REPO}:fedora"])  # nothing after that
        with self.assertRaises(update.Deferred):
            REAL["github"]("games-on-whales/wolf/releases/latest")  # before any request

    def test_a_rejection_is_told_even_if_the_version_is_gone(self):
        self.world.offered, self.world.trials = "12.0.0", {"built0": "crashed"}
        self.sends = False
        self.daily()
        self.world.offered, self.sends = "11.1.1", True
        self.daily()
        self.assertEqual(len(self.sent), 1)

    def test_a_rejection_that_was_never_told_is_dropped_once_it_passes(self):
        self.world.offered, self.world.trials = "12.0.0", {"built0": "crashed"}
        self.sends = False
        self.daily()
        self.later(8)
        self.world.trials = {}
        self.daily()
        self.assertEqual(self.live(), "12.0.0")
        self.sends = True
        self.daily()
        self.assertEqual((self.sent, update.remembered(update.BAD)), ([], {}))

    def test_the_prism_in_use_is_gone_from_the_repository(self):
        # 12.0.0 is in use, on a base that has 11.1.1; 12.1.0 is out, but too new.
        self.world.info["live"]["prism"] = "12.0.0"
        self.world.add("base1", base(1), prism="11.1.1")
        self.world.offered, self.world.prism_age = "12.1.0", DAY
        self.world.kept, self.world.updates = set(), 5
        self.assertEqual(self.daily(force=True), 0)
        self.assertEqual((self.world.built, self.sent), ([], []))  # not a failure
        os.utime(update.COMPLETE, (time.time() - 15 * DAY,) * 2)  # nor a full check
        self.daily(force=True)
        self.assertIn("14 days", self.sent[0])
        self.assertIn("Prism 12.0.0 is no longer on offer", self.sent[0])
        self.world.kept = {"12.0.0"}
        self.daily(force=True)
        self.assertIn("PRISM=12.0.0", self.world.built[0])

    def test_packages_without_the_bad_prism(self):
        self.world.offered, self.world.trials = "12.0.0", {"built0": "crashed"}
        self.daily()
        self.world.updates = 5
        self.assertEqual(self.daily(force=True), 0)
        self.assertEqual(
            (self.world.images[update.LIVE], self.live()), ("built1", "11.1.1")
        )
        self.assertEqual(len(self.sent), 1)
        for said in (
            "the game image with Prism Launcher 12.0.0 failed its test twice",
            f"nothing for you to do. It is not tried again before {soon(7)}. Reason: first",
        ):
            self.assertIn(said, self.sent[0])

    def test_bad_version_after_a_week(self):
        self.world.offered, self.world.trials = "12.0.0", {"built0": "crashed"}
        self.daily()
        self.later(8)
        self.daily()
        self.assertEqual(self.live(), "12.0.0")

    def test_something_else_is_wrong(self):
        self.world.offered = "12.0.0"
        for trouble in ("offline", "trial"):
            if trouble == "offline":
                self.world.offline_ok = self.world.host_ok = False
            else:
                self.world.offline_ok = self.world.host_ok = True
                names = [f"built{n}" for n in range(9)]
                self.world.trials = dict.fromkeys((*names, "live"), "no GPU")
                self.sent.clear()
                update.ALERTED.unlink()
            self.assertEqual([self.daily(), self.daily()], [1, 1])
            self.assertEqual(self.live(), "11.1.1")
            self.assertEqual(len(self.sent), 1)
            self.assertIn(
                "cannot tell whether the new version is at fault", self.sent[0]
            )
        self.world.trials = {}
        self.daily()  # the new version is not to blame
        self.assertEqual(self.live(), "12.0.0")

    def test_cut_off_or_not_now(self):
        for name, end in (
            ("stopped", SystemExit(143)),
            ("Wolf runs", update.Deferred("x")),
        ):
            with self.subTest(name):
                self.world.offered = "12.0.0"
                self.world.trials = {f"built{len(self.world.built)}": end}
                if name == "stopped":
                    self.assertRaises(SystemExit, self.daily)
                else:
                    self.assertEqual(self.daily(), 0)
                self.assertEqual((self.live(), self.sent), ("11.1.1", []))
                self.assertNotIn(update.CANDIDATE, self.world.images)

    def test_rollback_and_resume(self):
        self.world.offered = "12.0.0"
        self.daily()
        update.rollback("app")
        self.assertEqual(self.live(), "11.1.1")
        self.daily()
        self.assertEqual(self.live(), "11.1.1")
        (update.UPDATE / "hold-app").unlink()
        self.daily()
        self.assertEqual(self.live(), "12.0.0")

    def test_resume_after_a_rejection(self):
        self.world.offered, self.world.trials = "12.0.0", {"built0": "crashed"}
        self.daily()
        self.assertEqual(update.main(["update.py", "resume", "wolf"]), 0)
        self.daily()
        self.assertEqual(len(self.world.built), 1)  # that was for Wolf only
        self.world.trials = {"built1": "crashed otherwise"}
        self.assertEqual(update.main(["update.py", "resume", "app"]), 0)
        self.daily()
        self.assertEqual(len(self.sent), 2)
        self.assertIn("crashed otherwise", self.sent[1])
        self.assertEqual(update.main(["update.py", "resume", "app"]), 0)
        self.daily()
        self.assertEqual(self.live(), "12.0.0")

    def test_run(self):
        with self.assertRaisesRegex(update.Failed, "^/bin/false: "):
            REAL["run"]("/bin/false")
        with self.assertRaisesRegex(update.Failed, "^/nonexistent: No such file"):
            REAL["run"]("/nonexistent")
        with self.assertRaisesRegex(update.Failed, "^sleep 9 did not finish"):
            REAL["run"]("sleep", 9, timeout=0.1)

    def test_no_image_yet(self):
        del self.world.images[update.LIVE]
        self.world.wolf_commit = "b" * 40  # and a new Wolf
        self.assertEqual(update.scheduled(False), 0)
        self.assertEqual(
            (self.world.built, self.world.calls[-1][:3]),
            ([], ["docker", "image", "inspect"]),
        )


class Wolf(Case):
    NEW = f"{update.WOLF_REPO}@{digest(9)}"

    def release(self):
        self.world.wolf_commit, self.world.wolf_tag = "b" * 40, "v2027.01"
        self.assertEqual(self.daily(), 0)  # seen for the first time
        self.assertEqual(self.world.tried, [])
        self.days_pass(4)

    def test_new_release(self):
        old = update.wolf_image()
        self.release()
        self.assertEqual(self.daily(), 0)
        self.assertEqual(update.read(update.WOLF_IMAGE), self.NEW)
        self.assertEqual(update.read(update.WOLF_PREVIOUS), old)
        self.assertEqual(update.wolf_image(), self.NEW)
        self.assertIn("Wolf v2027.01", update.read(update.UPDATE / "history.log"))
        update.rollback("wolf")
        self.assertEqual(update.wolf_image(), old)

    def test_young_release(self):
        self.release()
        self.world.wolf_age = 2 * DAY
        self.daily()
        self.assertFalse(update.WOLF_IMAGE.exists())
        self.assertFalse(any(c[:2] == ["docker", "pull"] for c in self.world.calls))

    def test_image_of_another_commit(self):
        self.release()
        self.world.wolf_label = "c" * 40
        self.assertEqual(self.daily(), 1)
        self.assertFalse(update.WOLF_IMAGE.exists())
        self.assertEqual(self.world.tried, [])

    def test_bad_release(self):
        self.release()
        self.world.trials = {"wolf1": "Wolf encodes h264 with x264"}
        self.assertEqual(self.daily(), 1)
        self.assertFalse(update.WOLF_IMAGE.exists())
        self.assertEqual(self.daily(), 0)
        self.assertEqual([t[0] for t in self.world.tried], ["wolf1", "wolf0", "wolf1"])
        self.assertEqual(len(self.sent), 1)

    def test_bad_release_does_not_stay_on_disk(self):
        self.release()
        self.world.trials = {"wolf1": "crashed"}
        self.daily()
        self.assertNotIn(self.NEW, self.world.images)
        self.daily()
        self.assertEqual(sum(c[:2] == ["docker", "pull"] for c in self.world.calls), 1)

    def test_the_one_before_comes_back(self):
        update.write(update.WOLF_PREVIOUS, self.NEW.replace("@", ":stable@"))
        self.release()
        self.world.trials = {"wolf1": "crashed"}
        self.daily()
        self.assertIn(self.NEW, self.world.images)  # still there for a rollback

    def test_the_image_of_compose_yaml_stays(self):
        first = update.wolf_image()
        update.write(update.PULLED, json.dumps([first, self.NEW]))
        update.write(update.WOLF_IMAGE, f"{update.WOLF_REPO}@{digest(3)}")
        update.write(update.WOLF_PREVIOUS, f"{update.WOLF_REPO}@{digest(4)}")
        self.world.add("gone", self.NEW)
        update.retire()
        self.assertIn(first, self.world.images)  # for going back without a download
        self.assertNotIn(self.NEW, self.world.images)

    def test_pin_must_be_a_digest(self):
        for bad in ("evil.example/wolf@" + digest(1), f"{update.WOLF_REPO}:stable"):
            update.write(update.WOLF_IMAGE, bad)
            with self.assertRaises(update.Failed):
                update.wolf_image()


class When(Case):
    def setUp(self):
        super().setUp()
        update.why_not_now = REAL["why_not_now"]
        env = update.HOME / ".config/wangcraft/wolf.env"
        env.parent.mkdir(parents=True)
        env.write_text(f"WOLF_GPU_UUID={CARD}\n")
        update.DPKG = update.HOME / "dpkg"
        update.DPKG.mkdir()
        for name in ("lock", "lock-frontend"):
            (update.DPKG / name).touch()
        self.replies = {
            "nvidia-smi": ("", 0),
        }
        answer = self.world.answer
        self.world.answer = lambda argv: self.replies.get(argv[0]) or answer(argv)

    def test_free(self):
        self.assertIsNone(update.why_not_now())

    def test_containers_without_a_supervisor(self):
        self.replies["docker"] = ("minecraft\nWolfMinecraft_42\n", 0)
        self.assertEqual(update.why_not_now(), "Wolf is running")

    def test_locks(self):
        for name in (
            "wolf/supervisor.lock",
            "nightly-upgrade/run.lock",
            "nightly-upgrade/gpu-maintenance.lock",
            "gpu-owner.lock",
        ):
            path = update.HOME / ".local/state" / name
            path.parent.mkdir(exist_ok=True)
            with open(path, "w") as f:
                fcntl.flock(f, fcntl.LOCK_SH)
                self.assertIsNone(update.why_not_now(), name)
                fcntl.flock(f, fcntl.LOCK_EX)
                self.assertIsNotNone(update.why_not_now(), name)

    def test_card_in_use(self):
        self.replies["nvidia-smi"] = (f"  Process ID    : {os.getpid()}\n Type : G", 0)
        self.assertIn("uses the streaming card", update.why_not_now())

    def card_free_says(self, *statuses, stderr=""):
        """why_not_now() when the miner service answers so, the last time for
        good (None: not at all)."""
        update.CARD_FREE.touch()
        self.asked = []

        def run(*argv, **kw):
            if argv[0] != update.CARD_FREE:
                return self.run_(*argv, **kw)
            self.asked.append(([str(a) for a in argv[1:]], kw))
            status = statuses[min(len(self.asked), len(statuses)) - 1]
            if status is None:
                raise update.Failed("did not finish in 60 s")
            return SimpleNamespace(stdout="", stderr=stderr, returncode=status)

        with mock.patch.object(update, "run", side_effect=run):
            return update.why_not_now()

    def test_card_reserved(self):
        self.assertIsNone(self.card_free_says(0))
        self.assertEqual(self.asked, [(["--free", CARD], {"check": False})])
        self.assertIsNone(self.card_free_says(69, stderr="wangcoin is not installed\n"))
        self.assertEqual(
            self.card_free_says(1, stderr="card 3 (GPU-0): job in x.scope\n"),
            "the streaming card is not free (card 3 (GPU-0): job in x.scope)",
        )
        for status in (64, 2, -9):
            self.assertEqual(
                self.card_free_says(status),
                f"the streaming card is not free (status {status})",
            )
        self.assertIn("cannot tell whether", self.card_free_says(None))

    def test_card_was_ours_a_moment_ago(self):
        """The miner service's answer may be half a minute old."""
        update.CARD_SETTLES = 30
        self.assertIsNone(self.card_free_says(1, 1, 0))
        self.assertEqual(len(self.asked), 3)
        update.CARD_SETTLES = 1.5
        self.assertIn("is not free", self.card_free_says(1))
        self.assertIn(len(self.asked), (2, 3))
        update.CARD_SETTLES = 30  # what is no doubt ends the asking at once
        self.assertIn("cannot tell whether", self.card_free_says(None))
        self.assertEqual(len(self.asked), 1)
        self.assertIsNone(self.card_free_says(69))
        self.assertEqual(len(self.asked), 1)

    def test_no_miner_service(self):
        def run(*argv, **kw):
            self.assertNotEqual(argv[0], update.CARD_FREE)
            return self.run_(*argv, **kw)

        with mock.patch.object(update, "run", side_effect=run):
            self.assertIsNone(update.why_not_now())

    def left_at(self, at):
        """The versions prove() tested when the at-th test start leaves containers
        behind; the first fails in any case."""
        seen = []

        def test(name):
            seen.append(name)
            if len(seen) == at:
                raise update.Left("a test start left containers behind")
            if len(seen) == 1:
                raise update.Failed("no GPU")

        with self.assertRaises(update.Left):
            update.prove("wolf", "Wolf v9", "key", test, ("new",), ("old",))
        return seen

    def test_what_a_trial_left_is_no_verdict(self):
        """Left is about the host: no version is blamed, and the owner is told what
        to do instead of that nothing is to do."""
        self.assertEqual(self.left_at(1), ["new"])
        self.assertEqual(self.left_at(2), ["new", "old"])
        self.assertEqual(self.left_at(3), ["new", "old", "new"])
        self.assertEqual(update.remembered(update.BAD), {})
        with mock.patch.object(update, "update", side_effect=update.Left("it left x")):
            self.assertEqual(update.scheduled(False), 1)
        self.assertEqual(self.sent, [])  # settle(), which raises it, tells

    def test_a_wolf_that_fails_is_not_tried_again(self):
        def test(name):
            if name == "new":
                raise update.Failed("no GPU")

        with self.assertRaises(update.Rejected) as told:
            update.prove("wolf", "Wolf v9", "key", test, ("new",), ("old",))
        for said in (
            f"{update.WHO}: on {soon(0)} Wolf v9 failed its test twice",
            "This version is not tried again, a later one is",
            "`~/wolf/update.py resume wolf`). Reason: first no GPU; then no GPU",
        ):
            self.assertIn(said, str(told.exception))

    def test_config_cannot_be_read(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        with (
            mock.patch.object(update, "checked"),
            self.assertRaisesRegex(update.Failed, "cannot be read"),
        ):
            update.check_config(update.LIVE, CONFIG)

    def test_packages(self):
        for name in ("lock", "lock-frontend"):
            with open(update.DPKG / name, "w") as f:
                fcntl.lockf(f, fcntl.LOCK_EX)  # as dpkg does
                self.assertEqual(update.why_not_now(), "packages are being installed")
            self.assertIsNone(update.why_not_now())

    def test_docker_is_down_for_weeks(self):
        update.write(update.COMPLETE, "never")
        os.utime(update.COMPLETE, (time.time() - 15 * DAY,) * 2)
        with (
            mock.patch.object(update, "clean", side_effect=update.Failed("no Docker")),
            self.assertRaises(update.Failed),
        ):
            update.main(["update.py", "clean"])
        self.assertIn("14 days", self.sent[0])

    def test_always_cut_off(self):
        update.write(update.COMPLETE, "never")
        os.utime(update.COMPLETE, (time.time() - 15 * DAY,) * 2)
        self.assertEqual(update.main(["update.py", "clean"]), 0)
        self.assertIn("14 days", self.sent[0])

    def test_never_a_good_time(self):
        update.why_not_now = lambda: "packages are being installed"
        self.assertEqual((self.daily(), self.sent), (0, []))
        old = time.time() - 15 * DAY
        os.utime(update.COMPLETE, (old, old))
        self.daily()
        self.daily()
        self.assertEqual(len(self.sent), 1)
        self.assertIn("14 days", self.sent[0])


class Trial(Case):
    """trial() itself, with a stand-in for wolf-up.sh and the Wolf it starts."""

    FOLDER = "0f0e0d0c-0000-4000-8000-000000000001"
    WOLF = f"{update.WOLF_REPO}@{digest(5)}"

    def setUp(self):
        super().setUp()
        update.trial, update.clean, update.SETTLE = REAL["trial"], REAL["clean"], 0
        here = Path(TEMP.name, "here")
        here.mkdir(exist_ok=True)
        for name in ("compose.yaml", "wolf-check.py", "prismlauncher.Dockerfile"):
            if not (here / name).exists():
                (here / name).symlink_to(ROOT / "wolf" / name)
        update.HERE, self.here = here, update.HERE
        self.last = ":"  # what the stand-in wolf-up.sh does at the end
        self.ends = 0  # its exit status when it is stopped
        self.up("sleep 60 & wait $!")
        self.slow, self.served = 2, True  # looks until Docker has made the container
        update.serves = lambda: self.served
        env = update.HOME / ".config/wangcraft/wolf.env"
        env.parent.mkdir(parents=True)
        env.write_text(f"WOLF_GPU_UUID={CARD}\n")
        self.game, self.api, self.changed = False, [], None
        self.tools, self.listens = 0, 17984
        self.tools_then = None  # what keeps the host busy from that check on
        self.known = {}  # its labels
        self.scope_user = None  # gamescope's, if not that of Prism
        self.extra = False  # one more, with nothing of the trial's in it
        self.gone = 1  # 1: such a container has ended; 2: Docker does not answer
        self.stray = False  # a container that wolf-down.sh does not know
        self.names = None  # containers; None: what the stand-in wolf-up.sh runs
        self.encoder, self.device, self.confined = "nvcodec", "NVIDIA GeForce", 0
        self.user, self.inside, self.data = (
            "1000 1000 44,993,1000",
            "wolf",
            update.TRIAL,
        )
        answer = self.world.answer
        self.world.answer = lambda argv: self.wolf(argv) or answer(argv)

    def tearDown(self):
        update.HERE = self.here
        super().tearDown()

    def containers(self):
        if self.names is None:
            return ["wolf", "wolf-pulse"] if self.seen("up") == "running" else []
        return self.names

    def up(self, then):
        """A wolf-up.sh that notes its environment, says that Wolf runs, and goes on."""
        script = Path(TEMP.name, "here/wolf-up.sh")
        script.write_text(f"""#!/bin/bash
stop() {{
    {self.last}
    echo stopped >>{TEMP.name}/run/up
    exit {self.ends}
}}
trap stop TERM
env | grep -E '^WOLF_' | sort >{TEMP.name}/run/env
cat "$HOME/.local/state/gpu-claims/wolf-update" >{TEMP.name}/run/claim
echo {"ended" if "exit" in then else "running"} >{TEMP.name}/run/up
echo "/dev/nvidia3 /dev/dri/card3 /dev/dri/renderD131" >"$RUNTIME_DIRECTORY/devices"
{"" if "exit" in then else ': >"$RUNTIME_DIRECTORY/compose-started"'}
{then}
""")
        script.chmod(0o755)

    def wolf(self, argv):
        w, h, r = update.SIZE
        match argv:
            case ["docker", "logs", "id1"]:
                return (
                    f"Using h264 encoder: {self.encoder}\nUsing h265 encoder: nvcodec\n",
                    0,
                )
            case ["docker", "logs", _]:
                return f"selecting physical device '{self.device}'", 0
            case ["docker", "inspect", "wolf"] if self.slow:
                self.slow -= 1
                return "", 1
            case ["docker", "inspect", "wolf"] if "wolf" not in self.containers():
                return "", 1
            case ["docker", "inspect", "wolf"]:
                return json.dumps(
                    [{"Id": "id1", "Mounts": [{"Source": str(self.data)}]}]
                ), 0
            case ["docker", "inspect", update.GAME]:
                return (
                    (json.dumps([{"State": {"Running": True}}]), 0)
                    if self.game
                    else ("", 1)
                )
            case ["docker", "top", _, "-eo", columns] if "pid" not in columns.split(
                ","
            ):
                return "", 1  # as Docker: "Couldn't find PID field in ps output"
            case ["docker", "top", "id1", *_] if self.game:  # it may end with the game
                return f"PID COMMAND\n5 {self.inside}\n", 0
            case ["docker", "top", *_]:
                scope = f"{self.scope_user or self.user} 7 /usr/bin/gamescope -b -W {w} -H {h} -r {r} -- prismlauncher"
                return (
                    f"UID GID SUPGID PID COMMAND\n{scope}\n{self.user} 8 prismlauncher\n",
                    0,
                )
            case ["ss", *_]:
                port = self.listens if self.game else 17984  # it may listen only then
                return f"tcp LISTEN 0 128 0.0.0.0:{port} 0.0.0.0:*\n", 0
            case ["docker", "run", *rest] if "ldconfig" in rest[-1]:
                self.busy = self.tools_then
                return "", self.tools
            case ["docker", "ps", "-aq"]:
                extra = "id9\n" if self.extra and self.api else ""
                return "id6\nid7\nid8\n" + extra, 0
            case ["docker", "ps", "-a", "--format", form] if "compose.project" in form:
                extra = self.extra and self.api
                project = self.known.get("com.docker.compose.project", "")
                return (
                    f"id6 \nid7 minecraft\nid8 \n{f'id9 {project}' if extra else ''}\n",
                    0,
                )
            case ["docker", "inspect", "id6"]:  # the owner's, with a name much alike
                mounts = [{"Source": f"{update.TRIAL}-backup"}]
                return json.dumps([{"Id": "id6", "Name": "/w", "Mounts": mounts}]), 0
            case ["docker", "inspect", "id9"]:
                labels = self.known
                config = {"Labels": labels}
                return json.dumps(
                    [{"Id": "id9", "Name": "/z", "Mounts": [], "Config": config}]
                ), 0
            case ["docker", "inspect", "id7"]:
                other = {"Id": "id7", "Name": "/x", "Mounts": [{"Source": "/srv"}]}
                return json.dumps([other]), 0
            case ["docker", "inspect", "id8"] if self.stray:
                source = f"{update.TRIAL}/x"
                return json.dumps(
                    [{"Id": "id8", "Name": "/y", "Mounts": [{"Source": source}]}]
                ), 0
            case ["docker", "inspect", "id8"]:
                return "", self.gone
            case ["docker", "rm", "-f", "-v", "id8"]:
                self.stray = False
                return "", 0
            case ["docker", "ps", "-aq", *_]:
                return "", 0
            case ["docker", "ps", *_]:
                return "\n".join(["minecraft", *self.containers()]), 0
            case [script] if script.endswith("wolf-down.sh"):
                self.names = []
                return "", 0
            case ["docker", "exec", "id1", "curl", *_]:
                return self.call(argv[-1].rpartition("v1/")[2])
            case ["docker", "run", *rest] if "-delete" in rest:
                assert f"{update.TRIAL}:/trial" in rest
                subprocess.run(
                    ["find", update.TRIAL, "-mindepth", "1", "-delete"], check=True
                )
                return "", 0
            case [_, "-I", script, "container", *_] if script.endswith("wolf-check.py"):
                return "", self.confined
        return None

    def call(self, path):
        self.api.append(path)
        reply = {"success": True, "sessions": [], "lobbies": []}
        if path == "apps":
            reply["apps"] = [
                {"id": "5", "title": "Minecraft"},
                {"id": "6", "title": "Test ball"},
            ]
        elif path == "sessions/add":
            self.game, reply["session_id"] = True, update.SESSION
            (update.TRIAL / self.FOLDER).mkdir()
            if self.changed:
                (update.TRIAL / "cfg/config.toml").write_text(self.changed)
        elif path == "sessions/stop":
            self.game = False
        return json.dumps(reply), 0

    def seen(self, name):
        return update.read(RUN / name)

    def test_passes(self):
        update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual(self.seen("up"), "running\nstopped")
        self.assertEqual(self.api.count("sessions/add"), 1)
        env = dict(line.split("=", 1) for line in self.seen("env").splitlines())
        self.assertEqual(env["WOLF_IMAGE"], self.WOLF)
        self.assertEqual(env["WOLF_APP_IMAGE"], update.CANDIDATE)
        self.assertEqual(env["WOLF_DATA"], str(update.TRIAL))
        self.assertEqual(env["WOLF_TOOL_IMAGE"], update.wolf_image())
        # The GPUs were claimed while it ran, in the host's form, and are free again.
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        self.assertEqual(self.seen("claim"), f"{boot}\n~/wolf/update.py clean")
        self.assertFalse(update.CLAIM.exists())
        usual = {"47984", "47989", "47999", "48010", "48100", "48200"}
        ports = {v for k, v in env.items() if k.endswith("_PORT")}
        self.assertEqual((len(ports), ports & usual), (6, set()))
        # What players use is as it was, and nothing of the trial is left.
        self.assertEqual(update.CONFIG.read_text(), CONFIG)
        self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_failures(self):
        other = CONFIG.replace('hostname = "x"', 'hostname = "y"')
        for name, value, why in (
            ("encoder", "x264", "encodes h264 with x264"),
            ("device", "llvmpipe", "draws on llvmpipe"),
            ("confined", 1, "not confined"),
            ("user", "0 0 -", "user 0"),
            ("user", "1000 0 44", "group 0"),
            ("user", "1000 1000 0,44", "and 0,44"),
            ("scope_user", "0 0 0", "gamescope runs as user 0"),
            ("inside", "/usr/bin/pulseaudio -n", "separate PulseAudio"),
            ("changed", other, "changes hostname"),
            ("changed", CONFIG.replace('"Minecraft"', '"Other"'), "drops"),
            ("listens", 47984, "ignores WOLF_HTTPS_PORT"),
        ):
            with self.subTest(name):
                was = getattr(self, name)
                setattr(self, name, value)
                with self.assertRaisesRegex(update.Failed, why):
                    update.trial(self.WOLF, update.CANDIDATE)
                self.assertEqual(self.seen("up"), "running\nstopped")
                self.assertEqual(os.listdir(update.DATA), ["cfg"])
                setattr(self, name, was)
                self.game = False

    def test_whole_update(self):
        """Nothing in between is replaced here: build, both tests, and the change."""
        self.world.offered = "12.0.0"
        self.world.add("stale", f"{update.APP}:candidate-1", prism="11.9")
        self.assertEqual(update.scheduled(False), 0)
        self.assertEqual((self.live(), self.sent), ("12.0.0", []))
        self.assertEqual(
            self.world.info[self.world.images[update.PREVIOUS]]["prism"], "11.1.1"
        )
        self.assertEqual([t for t in self.world.images if "candidate" in t], [])
        env = dict(line.split("=", 1) for line in self.seen("env").splitlines())
        self.assertEqual(env["WOLF_APP_IMAGE"], update.CANDIDATE)
        self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_whole_update_fails(self):
        self.world.offered, self.device = "12.0.0", "llvmpipe"
        self.assertEqual(update.scheduled(False), 1)
        self.assertEqual(self.live(), "11.1.1")
        self.assertIn("cannot tell whether the new version is at fault", self.sent[0])
        self.assertIn("it could not update the game image", self.sent[0])
        self.assertIn(update.SAFE, self.sent[0])
        self.assertEqual([t for t in self.world.images if "candidate" in t], [])

    def test_trial_has_not_ended(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        with open(update.STATE / "supervisor.lock", "w") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            with self.assertRaises(update.Deferred):
                update.clean()
        self.assertTrue(update.TRIAL.exists())

    def test_clean_command_when_a_trial_has_not_ended(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        self.names = ["WolfMinecraft_42"]
        self.assertEqual(update.main(["update.py", "clean"]), 0)  # not a failed unit
        self.assertTrue(update.TRIAL.exists())

    def test_a_player_was_waiting(self):
        # Theirs has the lock as soon as the trial lets it go; the trial still counts.
        end = update.end
        with open(update.STATE / "supervisor.lock", "w") as lock:

            def then_they_start(up):
                code = end(up)
                fcntl.flock(lock, fcntl.LOCK_EX)
                return code

            with mock.patch.object(update, "end", then_they_start):
                update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_another_wolf(self):
        self.data = update.DATA  # a player's took its place
        with self.assertRaises(update.Deferred):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual(self.api, [])

    def test_wolf_image_lacks_a_tool(self):
        self.tools = 127
        with self.assertRaises(update.Failed):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual((self.seen("up"), self.api), ("", []))
        self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_a_game_by_another_name(self):
        self.stray = True
        with self.assertRaisesRegex(update.Failed, "leaves a container"):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertFalse(self.stray)
        removed = [c[-1] for c in self.world.calls if c[:2] == ["docker", "rm"]]
        self.assertEqual(removed, ["id8"])

    def test_another_container_stays(self):
        self.extra = True
        for _ in range(2):  # the next trial, or that of another day, sees it too
            with self.assertRaisesRegex(
                update.Left, r"somebody else's: z\. .*update.py disown"
            ):
                update.trial(self.WOLF, update.CANDIDATE)
            self.assertTrue(update.CLAIM.exists())  # it may hold the card
            self.assertEqual(len(self.sent), 1)  # told at once, not at every look
        self.assertIn("run `~/wolf/update.py disown`", self.sent[0])
        with self.assertRaisesRegex(
            update.Left, r"somebody else's: z\. .*update.py disown"
        ):
            update.main(["update.py", "clean"])
        self.assertIn("left", update.remembered(update.ALERTED))
        self.extra = False
        update.trial(self.WOLF, update.CANDIDATE)
        self.assertFalse(update.INVENTORY.exists() or update.CLAIM.exists())
        # Forgotten, so that the next time is news again.
        self.assertNotIn("left", update.remembered(update.ALERTED))

    def test_a_failed_trial_leaves_a_container(self):
        """The owner hears of the container at once, and no version is blamed
        while it is there: not even one that has failed twice."""
        self.extra, self.device = True, "llvmpipe"
        new, old = (self.WOLF, update.CANDIDATE), (self.WOLF, update.LIVE)
        with self.assertRaises(update.Left):
            update.prove("app", "the new one", "key", update.trial, new, old)
        self.assertTrue(update.CLAIM.exists())
        self.assertEqual(len(self.sent), 1)
        self.assertIn("run `~/wolf/update.py disown`", self.sent[0])
        self.assertIn("llvmpipe", " ".join(self.said))  # why it failed is not lost
        self.assertEqual(update.remembered(update.BAD), {})

    def test_disown(self):
        self.extra = True
        with self.assertRaises(update.Failed):
            update.trial(self.WOLF, update.CANDIDATE)
        for what in ("app", "wolf"):  # that is about versions, not about this
            self.assertEqual(update.main(["update.py", "resume", what]), 0)
        self.assertTrue(update.CLAIM.exists() and update.INVENTORY.exists())
        self.assertEqual(update.main(["update.py", "disown"]), 0)
        self.assertFalse(update.CLAIM.exists())
        update.trial(self.WOLF, update.CANDIDATE)

    def test_somebody_elses_container(self):
        self.extra = True
        for self.known in (
            {"com.docker.compose.project": "minecraft"},  # which was there before
            {"wangcraft.wolf": "helper"},  # a waiting player's wolf-up.sh
        ):
            self.api = []  # so that it comes during the trial
            update.trial(self.WOLF, update.CANDIDATE)
        self.known, self.api = {"com.docker.compose.project": "wolf-extras"}, []
        with self.assertRaisesRegex(update.Left, "somebody else.s: z"):  # a new Wolf's?
            update.trial(self.WOLF, update.CANDIDATE)

    def test_container_of_a_trial_that_was_cut_off(self):
        self.extra = True

        def cut_off(*_):
            self.api.append("the container has come by now")
            raise SystemExit(143)

        with mock.patch.object(update, "play", cut_off), self.assertRaises(SystemExit):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertTrue(update.CLAIM.exists())
        self.assertEqual(os.listdir(update.DATA), ["cfg"])
        with self.assertRaisesRegex(
            update.Left, r"somebody else's: z\. .*update.py disown"
        ):
            update.clean()

    def test_config_changed_at_the_end(self):
        config = f"{TEMP.name}/data/update-trial/cfg/config.toml"
        for change, why in (
            ('s/hostname = .*/hostname = \\"y\\"/', "changes hostname"),
            ("/profiles.apps/,$d", "drops"),
            ("s/^uuid.*/uuid = = =/", "otherwise than known"),
        ):
            with self.subTest(why):
                self.last = f"sed -i '{change}' {config}"
                self.up("sleep 60 & wait $!")
                with self.assertRaisesRegex(update.Failed, why):
                    update.trial(self.WOLF, update.CANDIDATE)
                self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_docker_does_not_answer_at_the_end(self):
        self.gone = 2
        with self.assertRaisesRegex(update.Failed, "docker inspect: trouble"):
            update.trial(self.WOLF, update.CANDIDATE)

    def test_wolf_answers_otherwise(self):
        call = self.call
        self.call = lambda path: (
            ('{"success": true}', 0) if path == "apps" else call(path)
        )
        with self.assertRaisesRegex(update.Failed, "otherwise than known"):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual(os.listdir(update.DATA), ["cfg"])

    def test_does_not_stop_cleanly(self):
        self.ends = 1
        self.up("sleep 60 & wait $!")
        with self.assertRaisesRegex(update.Failed, "did not stop cleanly"):
            update.trial(self.WOLF, update.CANDIDATE)
        # What it may have left was removed at once, and so was the claim.
        self.assertTrue(any(c[0].endswith("wolf-down.sh") for c in self.world.calls))
        self.assertFalse(update.TRIAL.exists() or update.CLAIM.exists())

    def test_updater_is_killed(self):
        code = f"""
import importlib.util, os, pathlib, signal, types
spec = importlib.util.spec_from_file_location("update", {str(ROOT / "wolf/update.py")!r})
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)
update.HERE = pathlib.Path({str(update.HERE)!r})
update.why_not_now = update.clean = lambda: None
update.run = lambda *_, **kw: types.SimpleNamespace(stdout="", stderr="", returncode=0)
update.inspect_wolf = lambda *_: os.kill(os.getpid(), signal.SIGKILL)
update.trial({self.WOLF!r}, update.CANDIDATE)
"""
        child = subprocess.run([sys.executable, "-c", code], check=False, timeout=30)
        self.assertEqual(child.returncode, -signal.SIGKILL)
        end = time.monotonic() + 10
        while self.seen("up") != "running\nstopped" and time.monotonic() < end:
            time.sleep(0.1)
        self.assertEqual(self.seen("up"), "running\nstopped")
        self.assertTrue(update.CLAIM.exists())  # until somebody has looked
        update.INVENTORY.unlink()  # the child's Docker was not this stand-in
        self.assertEqual(update.main(["update.py", "clean"]), 0)
        self.assertFalse(update.TRIAL.exists() or update.CLAIM.exists())

    def test_does_not_start(self):
        for code, kind in (
            (1, update.Failed),
            (75, update.Deferred),
            (76, update.Deferred),
        ):
            self.up(f"echo 'wolf-up: because {code}'; exit {code}")
            # As when a player has just started Wolf: theirs holds the lock.
            with open(update.STATE / "supervisor.lock", "w") as lock:
                if code == 75:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                with self.assertRaisesRegex(kind, f"because {code}"):
                    update.trial(self.WOLF, update.CANDIDATE)
                self.assertEqual((self.api, os.listdir(update.DATA)), ([], ["cfg"]))
                self.assertFalse(update.CLAIM.exists())  # nothing of it can be left

    def test_a_player_comes_while_the_trial_is_prepared(self):
        self.tools_then = "Wolf is running"
        with self.assertRaises(update.Deferred):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual((self.seen("up"), os.listdir(update.DATA)), ("", ["cfg"]))
        self.assertFalse(update.CLAIM.exists())

    def test_not_now(self):
        update.why_not_now = lambda: "Wolf is running"
        with self.assertRaises(update.Deferred):
            update.trial(self.WOLF, update.CANDIDATE)
        self.assertEqual(self.seen("up"), "")

    def test_after_a_kill_docker_does_not_say(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        self.names, self.slow = ["wolf", "wolf-pulse"], 9  # inspect fails
        with self.assertRaises(update.Failed):
            update.clean()
        self.assertFalse(any(c[0].endswith("wolf-down.sh") for c in self.world.calls))

    def test_after_a_kill_of_a_players_wolf(self):
        (update.TRIAL / "cfg").mkdir(parents=True)  # stale, from an earlier trial
        update.claim()
        self.slow = 0
        for names, data in (
            (["WolfMinecraft_42"], update.TRIAL),
            (["wolf"], update.DATA),
        ):
            self.names, self.data = names, data
            with self.assertRaises(update.Deferred):
                update.clean()
        self.assertFalse(any(c[0].endswith("wolf-down.sh") for c in self.world.calls))
        self.assertTrue(update.CLAIM.exists())

    def test_claim_alone(self):
        update.claim()  # the folder went, but then the run was cut off
        update.clean()
        self.assertFalse(update.CLAIM.exists())

    def test_clean_command_waits_for_the_end_of_a_trial(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        update.claim()
        lock = update.STATE / "supervisor.lock"
        lock.touch()
        with (
            subprocess.Popen(["flock", lock, "sleep", "1.5"]) as ending,
            mock.patch.object(update, "PATIENCE", 20),
        ):
            time.sleep(0.3)
            with self.assertRaises(update.Deferred):
                update.clean()
            self.assertEqual(update.main(["update.py", "clean"]), 0)
            self.assertEqual(ending.poll(), 0)
        self.assertFalse(update.TRIAL.exists() or update.CLAIM.exists())

    def test_after_a_kill(self):
        (update.TRIAL / "cfg").mkdir(parents=True)
        (update.TRIAL / "cfg/config.toml").touch()
        self.slow = 0
        for left in (["wolf", "wolf-pulse", update.GAME], ["wolf-pulse"], []):
            self.names = left  # it may have got no further than its GPU claim
            (update.TRIAL / "cfg").mkdir(parents=True, exist_ok=True)
            update.claim()
            self.world.calls.clear()
            update.clean()
            self.assertFalse(update.TRIAL.exists() or update.CLAIM.exists())
            self.assertTrue(
                any(c[0].endswith("wolf-down.sh") for c in self.world.calls)
            )
        self.assertTrue(any(c[0].endswith("wolf-down.sh") for c in self.world.calls))


IMAGE = "wolf-prismlauncher:candidate"


def confined():
    """docker inspect of a game, as Wolf v2026.12 made it (what is checked of it)."""
    game = "/data/0f0e0d0c-0000-4000-8000-000000000001/Minecraft"
    runtime = "/var/lib/docker/volumes/wolf_runtime/_data"
    host = {
        **check.REQUIRED_HOST,
        **check.CEILINGS,
        "IpcMode": "private",
        "CgroupnsMode": "private",
    }
    host |= {
        **{key: sorted(paths) for key, paths in check.PROTECTED.items()},
        "CapAdd": None,
    }
    host["DeviceCgroupRules"] = ["c 13:* rwm"]
    nodes = [
        "/dev/nvidia3",
        "/dev/dri/card3",
        "/dev/dri/renderD131",
        *check.SHARED_NODES,
    ]
    host["Devices"] = [{"PathOnHost": n} for n in nodes]
    mounts = {
        "/home/retro": game,
        "/run/udev": f"{game}/udev",
        "/usr/bin/fake-udev": "/data/fake-udev",
        "/run/user/wolf/pulse-socket": f"{runtime}/pulse-socket",
        "/run/user/wolf/wayland-1": f"{runtime}/wayland-1",
    }
    driver = {
        "Name": "nvidia-driver-vol",
        "Source": "/x",
        "Destination": "/usr/nvidia",
        "RW": False,
    }
    return {
        "Config": {
            "Image": IMAGE,
            "Labels": {"wangcraft.wolf": "app"},
            "Env": [f"{k}={v}" for k, v in check.REQUIRED_ENV.items()],
        },
        "HostConfig": host,
        "NetworkSettings": {"Networks": {"wolf-apps": {}}},
        "Mounts": [
            driver,
            *({"Destination": d, "Source": s, "RW": True} for d, s in mounts.items()),
        ],
    }


class Confined(unittest.TestCase):
    NODES = ("/dev/nvidia3", "/dev/dri/card3", "/dev/dri/renderD131")

    folder = ()

    def problems(self, change=lambda c: None):
        found = copy.deepcopy(confined())
        change(found)
        with (
            mock.patch.object(check.os.path, "isdir", return_value=True),
            mock.patch.object(check, "folder_problems", return_value=list(self.folder)),
        ):
            return check.container_problems(found, "/data", IMAGE, list(self.NODES))

    def test_trial_ports(self):
        self.assertEqual(set(update.PORTS.values()), check.TRIAL_TCP | check.TRIAL_UDP)
        for key, ports in (
            ("tcp dport", {22, 17989}),
            ("udp dport", {18100}),
            ("th dport", {17984}),
        ):
            # Somebody else's service there is nothing to a normal start.
            self.assertIsNotNone(check.accept_kind([(key, "==", ports)]))
            self.assertIsNone(check.accept_kind([(key, "==", ports)], trial=True))
        self.assertIsNotNone(check.accept_kind([("tcp dport", "==", {22})], trial=True))
        tailnet = ("meta iifname", "==", {"tailscale0"})
        for more, admits in (
            ([], True),  # the whole tailnet
            ([("tcp dport", "==", {22, 1399})], False),
            ([("tcp dport", "==", check.WOLF_TCP)], False),
            ([("udp dport", "==", {18100})], True),
            ([("ip saddr", "==", {"100.64.0.0/10"})], True),
            ([("ip protocol", "==", {"icmp"})], False),
            ([("meta l4proto", "==", {"icmp", "ipv6-icmp"})], False),
        ):
            self.assertEqual(check.admits_trial_ports([tailnet, *more]), admits, more)

    def test_as_it_is(self):
        self.assertEqual(self.problems(), [])
        self.folder = ("the game's folder is not root's",)
        self.assertEqual(self.problems(), list(self.folder))

    def test_departures(self):
        def host(**kw):
            return lambda c: c["HostConfig"].update(kw)

        def mount(place, source):
            return lambda c: c["Mounts"].append(
                {"Destination": place, "Source": source, "RW": True}
            )

        def device(path):
            return lambda c: c["HostConfig"]["Devices"].append({"PathOnHost": path})

        for name, change in {
            "privileged": host(Privileged=True),
            "a capability": host(CapAdd=["SYS_ADMIN"]),
            "the host's processes": host(PidMode="host"),
            "the host's IPC": host(IpcMode="host"),
            "new privileges": host(SecurityOpt=[]),
            "more memory": host(Memory=64 << 30),
            "swap": host(Memory=1 << 30),
            "no home": lambda c: c["Mounts"].pop(1),
            "outside the slice": host(CgroupParent=""),
            "the NVIDIA runtime": host(Runtime="nvidia"),
            "every GPU": host(DeviceRequests=[{"Count": -1}]),
            "bare /proc": host(MaskedPaths=["/proc/kcore"]),
            "a writable /proc/sys": host(ReadonlyPaths=["/proc/bus"]),
            "all block devices": host(DeviceCgroupRules=["b *:* rwm"]),
            "a restart by itself": host(RestartPolicy={"Name": "unless-stopped"}),
            "a port": host(PortBindings={"1/tcp": [{}]}),
            "the Docker socket": mount("/var/run/docker.sock", "/var/run/docker.sock"),
            "another folder as home": mount("/home/retro", "/data/cfg"),
            "a second game's folder": mount("/run/udev", "/data/b/c/udev"),
            "another card": device("/dev/nvidia1"),
            "a disk": device("/dev/sda"),
            "no card": host(Devices=[]),
            "the host's network": lambda c: c["NetworkSettings"].update(
                Networks={"host": {}}
            ),
            "a second network": lambda c: c["NetworkSettings"]["Networks"].update(
                bridge={}
            ),
            "a writable driver": lambda c: c["Mounts"][0].update(RW=True),
            "another image": lambda c: c["Config"].update(Image="evil"),
            "no label": lambda c: c["Config"].update(Labels={}),
        }.items():
            with self.subTest(name):
                self.assertTrue(self.problems(change))


if __name__ == "__main__":
    unittest.main()
