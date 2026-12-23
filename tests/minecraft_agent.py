#!/usr/bin/env python3
"""Tests for minecraft/agent-update.py that touch nothing real: Docker, GitHub,
the tunnel and the host's host-alert are stand-ins, the clock is the tests'
own, and HOME is a temporary folder. Run: tests/minecraft_agent.py (exit 0 =
all passed)."""

import contextlib
import fcntl
import importlib.util
import io
import json
import os
import stat
import sys
import tempfile
import time
import unittest
from datetime import UTC, datetime
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

TEMP = tempfile.TemporaryDirectory()
os.environ["HOME"] = TEMP.name
os.environ.pop("XDG_STATE_HOME", None)
ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location(
    "agent", ROOT / "minecraft/agent-update.py"
)
agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent)

DAY = 86400
NOW = time.time()
REAL_SET_LINE = agent.set_line
OLD = f"{agent.IMAGE}:2.1.0@sha256:" + "a" * 64
DIGEST = "sha256:" + "b" * 64
NEW = f"{agent.IMAGE}:2.1.1@{DIGEST}"
ENV = "MC_UID=996\nMC_GID=996\nMC_OWNER=someone\nMC_ADDRESS=play.example.net\n"
HELP = (
    "Usage: playitd [OPTIONS]\n  --secret-path <PATH>\n  --platform-docker\n"
    "  --socket-path <PATH>\n  --cert-dir <DIR>\n  --ipc <IPC>\n"
)
COMMAND = ["--secret-path=/run/secrets/playit", "--platform-docker"]
COMMAND += ["--socket-path=/tmp/playitd.sock", "--cert-dir=/tmp/certs"]
NO_ANSWER = "the public address did not answer within 3 minutes"


def iso(when, form="%Y-%m-%dT%H:%M:%SZ"):
    return datetime.fromtimestamp(when, UTC).strftime(form)


def release(tag, days, **more):
    published = iso(NOW - days * DAY)
    return {
        "tag_name": tag,
        "draft": False,
        "prerelease": False,
        "published_at": published,
        **more,
    }


class Case(unittest.TestCase):
    def setUp(self):
        home = Path(tempfile.mkdtemp(dir=TEMP.name))
        agent.HERE = home / "minecraft"
        agent.HERE.mkdir()
        agent.ENV = agent.HERE / ".env"
        agent.ENV.write_text(ENV)
        agent.ENV.chmod(0o600)
        agent.COMPOSE = (
            "docker",
            "compose",
            "-p",
            "minecraft",
            "-f",
            agent.HERE / "compose.yaml",
        )
        agent.STATE = home / "state"
        agent.NOTED = agent.STATE / "agent.json"
        agent.LOG, agent.ALERT = agent.STATE / "agent.log", home / "host-alert"
        agent.ALERT.touch()
        self.server = "running healthy"  # Docker's word on the server
        self.serves = True  # whether the game itself answers
        self.container = {"n": 1, "image": OLD, "restarts": "0", "running": "true"}
        self.connects = {OLD: True, NEW: True}  # whether the tunnel works with it
        self.cannot_start = set()
        self.crashes = set()  # images whose container does not stay up
        # From its Nth `up` on, somebody starts the old agent over the candidate.
        self.hijacked = 0
        self.releases = [
            release("v2.1.1", 10),
            release("v2.1.0", 30),
            release("v2.0.3", 60),
        ]
        self.digests = {"2.1.1": DIGEST}
        self.built = NOW - 10 * DAY
        self.help, self.help_status = HELP, 0
        self.hangs = set()  # calls that give no answer in time: "probe", "dry"
        self.github = True
        self.sent, self.sends, self.said = [], True, []
        self.calls, self.ups, self.asked = [], [], 0
        self.clock, self.at_sleep = 0.0, []
        agent.run, agent.fetch, agent.say = self.run_, self.fetch, self.said.append
        agent.time = SimpleNamespace(
            monotonic=lambda: self.clock,
            sleep=self.sleep,
            strftime=time.strftime,
            localtime=time.localtime,
            time=lambda: NOW,
        )

    def sleep(self, seconds):
        self.clock += seconds
        for hook in list(self.at_sleep):
            hook()

    def fetch(self, url):
        self.asked += 1
        self.assertEqual(url, agent.RELEASES)
        if not self.github:
            raise agent.NotNow("api.github.com: HTTP Error 403: rate limit exceeded")
        return self.releases

    def run_(self, *argv, timeout=60, env=None):
        argv = [str(a) for a in argv]
        self.calls.append(argv)

        def done(code=0, out="", err=""):
            return SimpleNamespace(returncode=code, stdout=out, stderr=err)

        if argv[0] == str(agent.ALERT):
            self.assertEqual(argv[1], "minecraft")
            self.assertTrue(
                argv[2].startswith("Minecraft server's weekly update: "), argv[2]
            )
            if self.sends:
                self.sent.append(argv[2])
            return done(0 if self.sends else 1)
        c = self.container
        match argv:
            case ["docker", "inspect", "-f", _, "minecraft"]:
                return done(out=self.server + "\n")
            case ["docker", "inspect", "-f", form, "minecraft-playit"]:
                # Docker's state, not its flag Running, which is also set while
                # it restarts a container again and again.
                self.assertIn("{{.State.Status}}", form)
                self.assertNotIn(".State.Running", form)
                if (
                    c["image"] in self.crashes
                ):  # its program ends at once, again and again
                    c["restarts"] = str(int(c["restarts"]) + 1)
                    return done(
                        out=f"c{c['n']} {c['image']} {c['restarts']} restarting\n"
                    )
                state = "running" if c["running"] == "true" else "exited"
                return done(out=f"c{c['n']} {c['image']} {c['restarts']} {state}\n")
            case [
                "docker",
                "exec",
                "minecraft",
                "mc-monitor",
                "status",
                "--host",
                host,
                *_,
            ]:
                self.assertEqual(host, "play.example.net")
                if "probe" in self.hangs:
                    raise agent.NotNow("docker exec: no answer within 40 s")
                if "exec" in self.hangs:  # Docker cannot run the question at all
                    return done(
                        1, err="Error response from daemon: container is restarting"
                    )
                through = (
                    self.serves
                    and c["running"] == "true"
                    and c["image"] not in self.crashes
                    and self.connects.get(c["image"])
                )
                if "killed" in self.hangs:  # the docker client itself was killed
                    return done(-9)
                no = "failed to ping play.example.net:25565 : could not connect to Minecraft server"
                return done(0) if through else done(1, err=no)
            case ["docker", "compose", *_, "up", "-d", "--no-deps", "playit"]:
                # Only a trial names an image in the command's environment.
                want = (env or {}).get(agent.KEY) or agent.setting(agent.KEY) or OLD
                self.ups.append(want)
                if want in self.cannot_start:
                    return done(1, err="Error response from daemon: cannot start")
                if want == NEW and self.hijacked and len(self.ups) >= self.hijacked:
                    want = OLD
                if want != c["image"] or c["running"] != "true":
                    self.container = {
                        "n": c["n"] + 1,
                        "image": want,
                        "restarts": "0",
                        "running": "true",
                    }
                return done()
            case ["docker", "compose", *_, "config", "--format", "json"]:
                service = {
                    "entrypoint": ["/usr/local/bin/playitd"],
                    "command": COMMAND,
                    "user": "996:996",
                }
                return done(out=json.dumps({"services": {"playit": service}}))
            case ["docker", "buildx", "imagetools", "inspect", tag, *_]:
                version = tag.rsplit(":", 1)[1]
                if version not in self.digests:
                    return done(1, err=f"ERROR: {tag}: not found")
                return done(out=json.dumps({"digest": self.digests[version]}))
            case ["docker", "pull", "-q", _]:
                return done()
            case ["docker", "image", "inspect", "-f", "{{.Created}}", _]:
                return done(out=iso(self.built, "%Y-%m-%dT%H:%M:%S.123456789Z") + "\n")
            case ["docker", "rm", "-f", "minecraft-playit-dry"]:
                return done()
            case ["docker", "run", "--rm", "--name", "minecraft-playit-dry", *rest]:
                for needed in (
                    "none",
                    "--read-only",
                    "--cap-drop",
                    "no-new-privileges",
                    "996:996",
                ):
                    self.assertIn(needed, rest)
                self.assertEqual(
                    rest[rest.index("--entrypoint") + 1], "/usr/local/bin/playitd"
                )
                self.assertEqual((rest[-2], rest[-1]), (NEW, "--help"))
                if "dry" in self.hangs:
                    raise agent.NotNow("docker run: no answer within 120 s")
                return done(
                    self.help_status, out=self.help, err="docker: no such runtime"
                )
        self.fail(f"unexpected call: {argv}")

    def weekly(self, days=0):
        return agent.weekly(NOW + days * DAY)

    def state(self):
        return json.loads(agent.NOTED.read_text()) if agent.NOTED.exists() else {}

    def notes(self):
        """The state without the time of the last complete look."""
        return {k: v for k, v in self.state().items() if k != "looked"}

    def tried(self):
        return [c for c in self.calls if c[:2] == ["docker", "run"]]

    def as_before(self):
        """The old agent runs, ./.env is untouched, and no change is left open."""
        self.assertEqual((self.container["image"], agent.ENV.read_text()), (OLD, ENV))
        self.assertNotIn("pending", self.state())

    # --- nothing to do

    def test_nothing_newer(self):
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.sent, self.ups, agent.ENV.read_text()), ([], [OLD], ENV))
        self.assertEqual(self.state()["looked"], NOW)

    def test_an_image_named_in_the_environment_of_the_run_does_not_count(self):
        self.releases = self.releases[1:]
        with mock.patch.dict(os.environ, {agent.KEY: NEW}):
            self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.ups, self.container["image"]), ([OLD], OLD))

    def test_the_newest_is_too_young_and_no_older_one_takes_its_place(self):
        self.releases = [release("v2.1.2", 1), *self.releases]
        self.digests["2.1.2"] = "sha256:" + "c" * 64
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(
            (self.sent, self.tried(), self.container["image"]), ([], [], OLD)
        )

    def test_what_is_no_release_does_not_count(self):
        self.releases = [
            release("aur-rpm-test-1", 5),
            release("v9.9.9", 5, draft=True),
            release("v3.0.0-r1", 5, prerelease=True),
            release("v3.0.0", 5, prerelease=True),
            release("2.9.0", 5),
            *self.releases[1:],
        ]
        # Each of them has an image: counted, it would be tried.
        self.digests = {v: DIGEST for v in ("9.9.9", "3.0.0", "2.9.0")}
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.sent, self.tried(), self.ups), ([], [], [OLD]))

    def test_the_image_is_not_there_yet_or_too_new(self):
        del self.digests["2.1.1"]
        self.assertEqual(self.weekly(), 0)
        self.digests["2.1.1"] = DIGEST
        self.built = NOW - DAY  # the tag was pushed again
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(
            (self.sent, self.tried(), self.state().get("rejected")), ([], [], None)
        )

    def test_an_image_that_never_comes_is_said_after_four_weeks(self):
        del self.digests["2.1.1"]
        for week in range(4):
            self.assertEqual(self.weekly(7 * week), 0)
        self.assertEqual((self.sent, "looked" in self.state()), ([], False))
        self.assertEqual(self.weekly(28), 0)
        self.assertIn(
            "for four weeks it has not been able to look for a newer playit agent",
            self.sent[0],
        )
        self.assertEqual(self.weekly(35), 0)
        self.assertEqual(len(self.sent), 1)

    def test_no_address_no_look(self):
        agent.ENV.write_text(ENV.replace("MC_ADDRESS=play.example.net\n", ""))
        self.assertEqual((self.weekly(), self.calls), (0, []))

    # --- an update

    def test_a_newer_agent_that_passes(self):
        seen = []
        self.at_sleep.append(lambda: seen.append(agent.setting(agent.KEY)))
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(self.container["image"], NEW)
        # The line comes only after the trial: until then ./.env names what passed.
        self.assertEqual(set(seen), {None})
        self.assertEqual(self.ups, [OLD, NEW, NEW])
        self.assertEqual(agent.ENV.read_text(), ENV + f"MC_PLAYIT_IMAGE={NEW}\n")
        self.assertEqual(stat.S_IMODE(agent.ENV.stat().st_mode), 0o600)
        self.assertGreaterEqual(self.clock, agent.STAYS)
        self.assertEqual(len(self.sent), 1)
        for said in (
            "the playit agent, the tunnel your friends join through, was updated from 2.1.0 to 2.1.1.",
            "The public address answers with it (checked at ",
            "`~/minecraft/agent-update.py back` puts the old one back.",
        ):
            self.assertIn(said, self.sent[0])
        state = self.state()
        self.assertEqual((state["previous"], state["adopted"]["image"]), (OLD, NEW))
        self.assertEqual((state["unsent"], "pending" in state), ([], False))
        self.calls.clear()
        self.assertEqual(self.weekly(7), 0)  # and nothing more the week after
        self.assertEqual((len(self.sent), self.tried()), (1, []))

    def test_a_newer_agent_that_does_not_connect(self):
        self.connects[NEW] = False
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn("2.1.1", self.state()["rejected"])
        for said in (
            f"a newer playit agent (2.1.1; the tunnel your friends join through) was tried and did not pass: {NO_ANSWER}.",
            "So the old one (2.1.0) is back, and the public address answers again (checked at ",
            "Nothing to do: 2.1.1 is not tried again, a later version is.",
        ):
            self.assertIn(said, self.sent[0])
        self.connects[NEW] = True
        self.assertEqual(self.weekly(7), 0)  # not tried again
        self.assertEqual((len(self.sent), self.container["image"]), (1, OLD))

    def test_a_newer_agent_that_connects_and_then_restarts(self):
        def restarts():
            if self.container["image"] == NEW and self.clock > agent.STAYS / 2:
                self.container["restarts"] = "1"

        self.at_sleep.append(restarts)
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn("2.1.1", self.state()["rejected"])
        self.assertIn(
            "did not pass: its container restarted or was replaced during the trial.",
            self.sent[0],
        )

    def test_a_newer_agent_that_stops_answering_during_the_trial(self):
        def stops():
            if self.container["image"] == NEW and self.clock > agent.STAYS / 2:
                self.connects[NEW] = False

        self.at_sleep.append(stops)
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn(
            "did not pass: the public address stopped answering within 3 minutes.",
            self.sent[0],
        )

    def test_a_trial_that_ends_with_another_container_is_no_pass(self):
        def replaced():
            c = self.container
            if c["image"] == NEW and self.clock > agent.STAYS / 2 and c["n"] == 2:
                self.container = {**c, "n": 3}

        self.at_sleep.append(replaced)
        self.assertEqual(self.weekly(), 4)
        self.as_before()

    def test_another_agent_started_over_the_candidate_is_not_its_trial(self):
        self.hijacked = 1  # the owner's `mc-stack up -d`, right then
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn(
            "did not pass: another agent was started in its place.", self.sent[0]
        )
        self.assertLess(self.clock, agent.STAYS)  # no trial of the old one in its name

    def test_an_answer_of_another_agent_does_not_put_the_candidate_in(self):
        self.hijacked = 3  # after the trial has passed: settle, trial, then this one
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertEqual(self.state().get("adopted"), None)
        self.assertIn(
            "did not pass: another agent was started in its place.", self.sent[0]
        )
        self.assertNotIn("was updated from", " ".join(self.sent))

    def test_the_old_agent_s_answer_must_be_the_old_agent_s(self):
        # The candidate does not connect; somebody starts it again right after
        # the old one was put back, and by then it connects.
        self.connects[NEW] = False
        real = agent.settle

        calls = []

        def settle():
            found = real()
            calls.append(1)
            if len(calls) == 2:  # the one that puts the old agent back after the trial
                self.container = {**self.container, "n": 9, "image": NEW}
                self.connects[NEW] = True
            return found

        with mock.patch.object(agent, "settle", settle):
            self.assertEqual(agent.main(["agent-update.py"]), 1)
        self.assertEqual((self.state().get("rejected"), self.sent), (None, []))

    def test_a_newer_agent_that_cannot_even_start(self):
        self.cannot_start = {NEW}
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn("2.1.1", self.state()["rejected"])
        self.assertIn("did not pass: it could not be started (", self.sent[0])

    def test_an_agent_that_passes_and_then_fails_once_it_is_put_in(self):
        def set_line(value):
            REAL_SET_LINE(value)
            if value == NEW:
                self.connects[NEW] = False

        with mock.patch.object(agent, "set_line", set_line):
            self.assertEqual(self.weekly(), 4)
        self.as_before()
        state = self.state()
        self.assertEqual((state.get("previous"), state.get("adopted")), (None, None))
        self.assertIn(
            "the public address did not answer once it was put in for good.",
            self.sent[0],
        )

    def test_neither_agent_connects_afterwards(self):
        self.connects[NEW] = False

        def tunnel_goes_away():
            if self.container["image"] == NEW:
                self.connects[OLD] = False

        self.at_sleep.append(tunnel_goes_away)
        self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertEqual(
            self.state().get("rejected"), None
        )  # the new one is not blamed
        for said in (
            f"did not pass: {NO_ANSWER}. With the old one (2.1.0) back the public address still does not answer",
            "although the server itself is healthy",
            "Try joining from your own game: if you get in, nothing is to do.",
        ):
            self.assertIn(said, self.sent[0])

    def test_an_image_that_does_not_know_the_options_is_not_tried(self):
        self.help = HELP.replace("  --cert-dir <DIR>\n", "").replace(
            "--socket-path", "--socket-paths"
        )
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.ups, self.container["image"]), ([OLD], OLD))
        self.assertIn(
            "is out, but it does not know --socket-path, --cert-dir, which this setup starts it with. It was not tried",
            self.sent[0],
        )
        self.assertIn("Friends are not affected.", self.sent[0])
        self.assertEqual(self.weekly(7), 0)
        self.assertEqual((len(self.sent), len(self.tried())), (1, 1))

    def test_an_image_that_does_not_start_that_way_is_not_tried(self):
        self.help_status = 127
        self.assertEqual(self.weekly(), 0)
        self.assertIn(
            "is out, but it does not start the way this setup starts it (asked for its options, it ended with status 127). It was not tried",
            self.sent[0],
        )
        self.assertIn("2.1.1", self.state()["rejected"])

    def test_docker_s_own_failure_at_the_dry_look_is_no_verdict(self):
        for broken in ("status", "killed", "hangs"):
            self.setUp()
            if broken == "hangs":
                self.hangs = {"dry"}
            else:
                self.help_status = 125 if broken == "status" else -9
            self.assertEqual(self.weekly(), 0)
            state = self.state()
            self.assertEqual(
                (self.sent, state.get("rejected"), "looked" in state),
                ([], None, False),
                broken,
            )
            self.assertEqual(self.container["image"], OLD)
            # Its container is removed before the look, and again if the look hangs.
            removed = self.calls.count(["docker", "rm", "-f", "minecraft-playit-dry"])
            self.assertEqual(removed, 2 if broken == "hangs" else 1, broken)

    # --- runs that are cut off

    def test_a_run_that_is_cut_off_during_the_trial(self):
        def cut():
            if self.container["image"] == NEW and self.clock > agent.STAYS / 2:
                raise SystemExit(143)

        self.at_sleep.append(cut)
        with self.assertRaises(SystemExit):
            self.weekly()
        self.as_before()
        self.assertEqual((self.notes(), self.sent), ({}, []))

    def test_a_run_that_is_cut_off_while_the_agent_is_put_in_for_good(self):
        def cut(found, text, wrong=False):
            raise SystemExit(143)

        with mock.patch.object(agent, "decide", cut), self.assertRaises(SystemExit):
            self.weekly()
        self.as_before()
        self.assertEqual(self.notes(), {})

    def test_a_trial_killed_outright_leaves_a_note_that_the_next_look_undoes(self):
        real, dead = agent.settle, []

        def killed():
            if self.container["image"] == NEW:
                dead.append(True)
                raise KeyboardInterrupt  # stands for a kill: no cleanup runs

        def settle():
            if dead:
                raise agent.NotNow("killed")
            return real()

        self.at_sleep.append(killed)
        with (
            mock.patch.object(agent, "settle", settle),
            self.assertRaises(KeyboardInterrupt),
        ):
            self.weekly()
        self.at_sleep.clear()
        self.assertEqual(
            (self.container["image"], self.notes()), (NEW, {"pending": {"line": None}})
        )
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(7), 0)
        self.as_before()

    def test_what_a_killed_run_left_is_undone_by_settle(self):
        for line in (None, OLD):  # ./.env as it was before the change
            self.setUp()
            agent.STATE.mkdir(parents=True, exist_ok=True)
            agent.NOTED.write_text(
                json.dumps({"pending": {"line": line}, "rejected": {}})
            )
            agent.set_line(NEW)  # the candidate was named, and runs
            self.container["image"] = NEW
            self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
            self.assertEqual(
                (agent.setting(agent.KEY), self.container["image"]), (line, OLD)
            )
            self.assertEqual(self.state(), {"rejected": {}})

    def test_settle_says_when_it_could_not_undo(self):
        agent.STATE.mkdir(parents=True, exist_ok=True)
        agent.NOTED.write_text(json.dumps({"pending": {"line": None}}))
        self.cannot_start = {OLD}
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 6)
        self.assertIn("pending", self.state())  # and the next run tries again
        agent.NOTED.write_text("{}")
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 1)

    def test_an_agent_that_was_stopped_on_purpose_stays_stopped(self):
        self.container["running"] = "false"
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.assertEqual(self.ups, [])
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.ups, self.asked, len(self.sent)), ([], 0, 1))
        self.assertIn(
            "the playit agent, the tunnel your friends join through, is stopped",
            self.sent[0],
        )
        self.assertIn(
            "If you stopped it yourself, nothing is to do; to start it: mc-stack up -d playit.",
            self.sent[0],
        )
        self.assertEqual(self.weekly(7), 0)  # said once
        self.assertEqual((self.ups, len(self.sent)), ([], 1))
        self.container["running"] = "true"
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(14), 0)
        self.assertNotIn("stopped", self.state())

    def test_an_agent_that_a_cut_off_run_left_stopped_is_started(self):
        agent.STATE.mkdir(parents=True, exist_ok=True)
        agent.NOTED.write_text(json.dumps({"pending": {"line": None}}))
        self.container["running"] = "false"
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.assertEqual(
            (self.ups, self.container["running"], self.state()), ([OLD], "true", {})
        )

    def test_an_agent_that_does_not_stay_up_finishes_nothing(self):
        agent.STATE.mkdir(parents=True, exist_ok=True)
        agent.NOTED.write_text(json.dumps({"pending": {"line": None}}))
        self.container["image"] = NEW
        self.crashes = {OLD}
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 6)
        self.assertIn("pending", self.state())
        self.assertIn("does not stay up", " ".join(self.said))
        self.crashes = set()
        self.container["restarts"] = "0"
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.assertEqual(self.state(), {})

    def test_back_to_an_agent_that_does_not_stay_up_is_not_called_back(self):
        self.assertEqual(self.weekly(), 0)
        self.crashes = {OLD}  # the old agent no longer knows an option of compose.yaml
        self.said.clear()
        self.assertEqual(agent.main(["agent-update.py", "back"]), 6)
        self.assertEqual(self.state()["pending"], {"line": OLD})
        said = " ".join(self.said)
        self.assertIn("does not stay up", said)
        self.assertNotIn("it is back", said)

    def test_settle_only_makes_the_named_agent_run(self):
        self.container["image"] = NEW
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.assertEqual(
            (self.ups, self.container["image"], self.asked), ([OLD], OLD, 0)
        )
        self.assertEqual([c for c in self.calls if "mc-monitor" in c], [])

    # --- the address

    def test_the_address_does_not_answer(self):
        self.connects[OLD] = False
        self.assertEqual(self.weekly(), 4)
        self.assertEqual(
            (self.asked, self.tried(), agent.ENV.read_text()), (0, [], ENV)
        )
        for said in (
            "the server's public address does not answer (checked at ",
            "although the server itself runs and is healthy, so friends probably cannot join.",
            "Try joining from your own game: if you get in, nothing is to do.",
        ):
            self.assertIn(said, self.sent[0])
        self.assertGreaterEqual(self.clock, agent.WAIT)  # it was given its time

    def test_the_address_stops_answering_with_an_agent_put_in_lately(self):
        self.assertEqual(self.weekly(), 0)
        self.connects[NEW] = False
        self.assertEqual(self.weekly(7), 4)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (OLD, OLD)
        )
        state = self.state()
        self.assertIn("2.1.1", state["rejected"])
        self.assertEqual(
            (state["previous"], state["adopted"], "pending" in state),
            (None, None, False),
        )
        self.assertIn(
            "stopped answering with the playit agent that was put in on", self.sent[1]
        )
        self.assertIn(
            "so the one before is back, and the address answers again", self.sent[1]
        )
        self.assertEqual(self.weekly(14), 0)
        self.assertEqual((len(self.sent), self.container["image"]), (2, OLD))

    def test_the_take_out_counts_only_an_answer_of_the_agent_of_before(self):
        self.assertEqual(self.weekly(), 0)  # 2.1.1 is put in
        self.connects[NEW] = False
        real = agent.up

        def up(ref=None):
            real(ref)
            if agent.setting(agent.KEY) == OLD:  # somebody starts the newer one over it
                self.container = {**self.container, "n": 9, "image": NEW}
                self.connects[NEW] = True

        with mock.patch.object(agent, "up", up):
            self.assertEqual(agent.main(["agent-update.py"]), 1)
        state = self.state()
        self.assertEqual(
            (state.get("rejected"), state["adopted"]["image"]), (None, NEW)
        )
        self.assertEqual(
            (agent.setting(agent.KEY), len(self.sent), "pending" in state),
            (NEW, 1, False),
        )

    def test_an_agent_put_in_lately_that_keeps_restarting_is_taken_out(self):
        self.assertEqual(self.weekly(), 0)  # 2.1.1 is put in
        self.crashes = {
            NEW
        }  # some days later its program ends at once, again and again
        self.assertEqual(self.weekly(7), 4)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (OLD, OLD)
        )
        state = self.state()
        self.assertIn("2.1.1", state["rejected"])
        self.assertNotIn("stopped", state)
        self.assertIn(
            "so the one before is back, and the address answers again", self.sent[1]
        )

    def test_an_agent_put_in_long_ago_is_not_taken_out(self):
        self.assertEqual(self.weekly(), 0)
        self.connects[NEW] = False
        self.assertEqual(self.weekly(35), 4)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (NEW, NEW)
        )
        self.assertIn("the server's public address does not answer", self.sent[1])

    def test_the_address_comes_back_while_it_is_looked_into(self):
        self.assertEqual(self.weekly(), 0)  # 2.1.1 is put in
        self.connects[NEW] = self.connects[OLD] = False

        def back_again():
            if self.container["image"] == NEW and self.container["n"] > 3:
                self.connects[NEW] = True

        self.at_sleep.append(back_again)
        self.assertEqual(self.weekly(7), 4)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (NEW, NEW)
        )
        self.assertIn("did not answer for some minutes", self.sent[1])
        self.assertIn("answers again now (checked at ", self.sent[1])
        state = self.state()
        self.assertEqual(
            (state.get("rejected"), state["adopted"]["image"]), (None, NEW)
        )
        self.assertNotIn("pending", state)

    def test_the_server_goes_down_while_the_agent_of_before_is_tried(self):
        self.assertEqual(self.weekly(), 0)
        self.connects[NEW] = self.connects[OLD] = False

        def dies():
            if self.container["image"] == OLD:
                self.server, self.serves = "exited healthy", False

        self.at_sleep.append(dies)
        self.assertEqual(self.weekly(7), 3)
        # No verdict: the agent that was put in is still the one, in every note.
        state = self.state()
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (NEW, NEW)
        )
        self.assertEqual(
            (state["adopted"]["image"], state.get("rejected"), "pending" in state),
            (NEW, None, False),
        )

    # --- messages

    def test_a_message_that_does_not_get_out_is_kept_for_the_next_run(self):
        self.connects[OLD], self.sends = False, False
        self.assertEqual(self.weekly(), 5)
        state = self.state()
        self.assertEqual(len(state["unsent"]), 1)
        state["unsent"][0]["day"] = "2026-12-21"  # that was last week
        agent.NOTED.write_text(json.dumps(state))
        self.connects[OLD], self.sends = True, True
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(7), 0)
        self.assertEqual(len(self.sent), 1)
        self.assertIn(
            "weekly update: on 2026-12-21: the server's public address does not answer",
            self.sent[0],
        )
        self.assertEqual(self.state()["unsent"], [])

    def test_a_rejection_and_the_word_about_it_are_noted_together(self):
        self.connects[NEW], self.sends = False, False
        self.assertEqual(self.weekly(), 5)
        state = self.state()
        self.assertIn("2.1.1", state["rejected"])
        self.assertIn("was tried and did not pass", state["unsent"][0]["text"])
        self.assertNotIn("pending", state)

    def test_news_of_an_update_that_does_not_get_out_comes_later(self):
        self.sends = False
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(
            (self.container["image"], len(self.state()["unsent"])), (NEW, 1)
        )
        self.sends = True
        self.assertEqual(self.weekly(7), 0)
        self.assertIn("was updated from 2.1.0 to 2.1.1", self.sent[0])

    # --- the server

    def test_a_server_that_does_not_answer_and_is_not_healthy_is_no_tunnel_matter(self):
        self.server, self.serves = "running unhealthy", False
        self.assertEqual((self.weekly(), self.sent, self.tried()), (3, [], []))
        self.assertEqual(self.state().get("rejected"), None)

    def test_an_answer_through_the_tunnel_counts_whatever_docker_says(self):
        self.server = "running starting"
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(self.container["image"], NEW)  # the look and the trial went on

    def test_a_question_that_cannot_be_asked_is_no_verdict_on_the_agent(self):
        # docker exec hangs with the candidate, while the server itself goes down.
        def hangs():
            if self.container["image"] == NEW:
                self.hangs, self.server = {"probe"}, "running unhealthy"

        self.at_sleep.append(hangs)
        self.assertEqual(self.weekly(), 3)
        self.as_before()
        self.assertEqual((self.sent, self.state().get("rejected")), ([], None))

    def test_a_question_that_cannot_be_asked_while_the_server_is_healthy_is_no_verdict_either(
        self,
    ):
        # docker exec gives no answer with the candidate and works again later.
        def hangs():
            self.hangs = {"probe"} if self.container["image"] == NEW else set()

        self.at_sleep.append(hangs)
        agent.STAYS, real = 0, agent.STAYS  # the candidate's first answer is its last
        try:
            self.connects[NEW] = False
            self.hangs = set()
            # The candidate never answers because the question cannot be asked.
            real_up = agent.up

            def up(ref=None):
                real_up(ref)
                hangs()

            with mock.patch.object(agent, "up", up):
                self.assertEqual(self.weekly(), 3)
        finally:
            agent.STAYS = real
        self.as_before()
        self.assertEqual((self.sent, self.state().get("rejected")), ([], None))

    def test_the_server_goes_down_and_the_old_agent_cannot_be_put_back(self):
        def dies():
            if self.container["image"] == NEW:
                self.server, self.serves = "running unhealthy", False
                self.cannot_start = {OLD}

        self.at_sleep.append(dies)
        self.assertEqual(agent.main(["agent-update.py"]), 6)  # not 3: something is left
        self.assertEqual(
            (self.container["image"], "pending" in self.state()), (NEW, True)
        )
        self.cannot_start, self.server, self.serves = set(), "running healthy", True
        self.at_sleep.clear()
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.as_before()

    def test_docker_that_cannot_run_the_question_is_no_verdict(self):
        for how in ("exec", "killed"):
            self.setUp()
            self.cannot_ask(how)

    def cannot_ask(self, how):
        def breaks():
            self.hangs = {how} if self.container["image"] == NEW else set()

        real = agent.up

        def up(ref=None):
            real(ref)
            breaks()

        with mock.patch.object(agent, "up", up):
            self.assertEqual(self.weekly(), 3)
        self.as_before()
        self.assertEqual((self.sent, self.state().get("rejected")), ([], None))

    def test_a_candidate_that_stops_once_it_is_put_in_is_not_adopted(self):
        real = agent.wait_for_answer
        calls = []

        def wait(seconds):
            answer = real(seconds)
            calls.append(seconds)
            if agent.setting(agent.KEY) == NEW:  # the look after it was put in for good
                self.container["running"] = "false"
            return answer

        with mock.patch.object(agent, "wait_for_answer", wait):
            self.assertEqual(self.weekly(), 4)
        self.as_before()
        self.assertIn(
            "did not pass: it stopped once it was put in for good.", self.sent[0]
        )

    def test_the_server_goes_down_during_the_trial(self):
        def dies():
            if self.container["image"] == NEW:
                self.server, self.serves = "exited healthy", False

        self.at_sleep.append(dies)
        self.assertEqual(self.weekly(), 3)
        self.as_before()
        self.assertEqual((self.sent, self.notes()), ([], {}))

    def test_the_agent_of_the_env_file_is_the_one_that_runs(self):
        # A run was cut off during a trial: the candidate still runs.
        self.container["image"] = NEW
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.ups[0], self.container["image"]), (OLD, OLD))

    # --- GitHub

    def test_github_gives_no_answer(self):
        self.github = False
        for week in range(4):
            self.assertEqual(self.weekly(7 * week), 0)
        self.assertEqual(self.sent, [])
        self.assertEqual(self.weekly(28), 0)
        self.assertEqual(self.weekly(29), 0)
        self.assertEqual(len(self.sent), 1)  # once, then again four weeks later
        self.assertIn(
            "for four weeks it has not been able to look for a newer playit agent",
            self.sent[0],
        )
        self.assertIn("The tunnel itself is not affected.", self.sent[0])
        self.assertEqual(self.weekly(57), 0)
        self.assertEqual(len(self.sent), 2)

    def test_one_failed_look_after_a_long_pause_is_no_four_weeks(self):
        self.releases = self.releases[1:]
        self.assertEqual(self.weekly(), 0)
        self.github = False
        self.assertEqual(self.weekly(40), 0)  # no run for weeks, then one bad answer
        self.assertEqual(self.sent, [])
        self.github = True
        self.assertEqual(self.weekly(47), 0)
        self.assertNotIn("unanswered_since", self.state())

    def test_a_list_without_the_version_that_runs_is_no_answer(self):
        self.releases = [release("v2.1.1", 10)]
        self.assertEqual(self.weekly(), 0)
        self.assertEqual((self.tried(), self.container["image"]), ([], OLD))
        self.assertIn("does not have 2.1.0, which runs", " ".join(self.said))

    # --- by hand

    def test_back_and_allow(self):
        self.assertEqual(self.weekly(), 0)
        self.assertEqual(agent.main(["agent-update.py", "back"]), 0)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (OLD, OLD)
        )
        self.assertIn("2.1.1", self.state()["rejected"])
        self.assertNotIn("pending", self.state())
        self.assertIn("~/minecraft/agent-update.py allow 2.1.1", " ".join(self.said))
        self.assertEqual(
            agent.main(["agent-update.py", "back"]), 1
        )  # nothing before that
        self.assertEqual(self.weekly(7), 0)
        self.assertEqual(self.container["image"], OLD)  # and it is not put in again
        self.assertEqual(agent.main(["agent-update.py", "allow", "2.1.1"]), 0)
        self.assertEqual(agent.main(["agent-update.py", "allow", "2.1.1"]), 1)
        self.assertEqual(self.weekly(14), 0)
        self.assertEqual(self.container["image"], NEW)

    def test_back_holds_whatever_the_address_or_the_server_does(self):
        for trouble in ("server", "address"):
            self.setUp()
            self.assertEqual(self.weekly(), 0)
            if (
                trouble == "server"
            ):  # friends cannot join; the owner has just restarted it
                self.server, self.serves = "running starting", False
            else:
                self.connects[OLD] = False
            self.said.clear()
            self.assertEqual(
                agent.main(["agent-update.py", "back"]), trouble == "address"
            )
            state = self.state()
            self.assertEqual(
                (self.container["image"], agent.setting(agent.KEY)), (OLD, OLD), trouble
            )
            self.assertIn("2.1.1", state["rejected"])
            self.assertEqual(
                (state["previous"], state["adopted"], "pending" in state),
                (None, None, False),
            )
            said = " ".join(self.said)
            self.assertIn("it is back; ", said)
            self.assertIn(
                "does not answer as healthy right now"
                if trouble == "server"
                else "DOES NOT ANSWER",
                said,
            )
            self.server, self.serves, self.connects[OLD] = "running healthy", True, True
            self.assertEqual(self.weekly(7), 0)
            self.assertEqual(self.container["image"], OLD, trouble)  # not put in again

    def test_back_that_is_cut_off_before_the_agent_runs_is_finished_later(self):
        self.assertEqual(self.weekly(), 0)

        real = agent.up

        def cut(ref=None):
            if agent.setting(agent.KEY) != OLD:
                return real(ref)
            self.container["running"] = "false"  # compose had stopped the one it leaves
            raise SystemExit(143)

        with mock.patch.object(agent, "up", cut), self.assertRaises(SystemExit):
            agent.main(["agent-update.py", "back"])
        state = self.state()
        self.assertEqual(
            (agent.setting(agent.KEY), state["pending"]), (OLD, {"line": OLD})
        )
        self.assertIn("2.1.1", state["rejected"])
        self.assertEqual(agent.main(["agent-update.py", "settle"]), 0)
        self.assertEqual(
            (self.container["image"], self.container["running"]), (OLD, "true")
        )
        self.assertNotIn("pending", self.state())

    def test_settle_that_cannot_write_the_env_file_says_so(self):
        agent.STATE.mkdir(parents=True, exist_ok=True)
        agent.NOTED.write_text(json.dumps({"pending": {"line": None}}))
        REAL_SET_LINE(NEW)
        with mock.patch.object(
            agent, "set_line", side_effect=OSError(28, "No space left on device")
        ):
            self.assertEqual(agent.main(["agent-update.py", "settle"]), 6)
        self.assertIn("pending", self.state())

    def test_back_says_when_the_address_could_not_be_asked(self):
        self.assertEqual(self.weekly(), 0)
        self.hangs = {"exec"}  # Docker cannot run the question; the server is healthy
        self.said.clear()
        self.assertEqual(agent.main(["agent-update.py", "back"]), 0)
        said = " ".join(self.said)
        self.assertIn(
            "it is back; the public address could not be asked, so try joining", said
        )
        self.assertNotIn("not healthy", said)
        self.assertEqual(
            (self.container["image"], agent.setting(agent.KEY)), (OLD, OLD)
        )

    def test_back_while_the_server_restarts_does_not_say_that_the_address_did_not_answer(
        self,
    ):
        self.assertEqual(self.weekly(), 0)
        # Docker cannot run the question, and does not call the server healthy.
        self.hangs, self.server, self.serves = {"exec"}, "restarting none", False
        self.said.clear()
        self.assertEqual(agent.main(["agent-update.py", "back"]), 0)
        said = " ".join(self.said)
        self.assertIn("it is back; the public address could not be asked", said)
        self.assertNotIn("does not answer yet", said)

    def test_a_stop_without_a_reason_says_why(self):
        with mock.patch.object(agent, "back", side_effect=agent.ServerDown):
            self.assertEqual(agent.main(["agent-update.py", "back"]), 1)
        self.assertIn("stopped: the server does not answer as healthy", self.said)

    def test_one_at_a_time(self):
        agent.STATE.mkdir(parents=True, exist_ok=True)
        with open(agent.STATE / "agent.lock", "a") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            for argv in ([], ["settle"], ["back"], ["allow", "2.1.1"]):
                self.assertEqual(agent.main(["agent-update.py", *argv]), 75, argv)
        self.assertEqual(self.calls, [])

    def test_the_line_in_the_env_file(self):
        for text in ("A=1\nB=2", "A=1\nMC_PLAYIT_IMAGE=old\nB=2\n", "", "A=1\n\n# c\n"):
            agent.ENV.write_text(text)
            agent.set_line("x:1@sha256:abc")
            rest = [
                x for x in text.splitlines() if not x.startswith("MC_PLAYIT_IMAGE=")
            ]
            self.assertEqual(
                agent.ENV.read_text().splitlines(),
                [*rest, "MC_PLAYIT_IMAGE=x:1@sha256:abc"],
            )
            self.assertEqual(agent.setting(agent.KEY), "x:1@sha256:abc")
            agent.set_line(None)
            self.assertEqual(agent.ENV.read_text().splitlines(), rest)
            self.assertEqual([p.name for p in agent.HERE.iterdir()], [".env"])

    def test_a_line_that_cannot_be_written_leaves_no_copy_of_the_env_file(self):
        with (
            mock.patch.object(
                agent.os, "replace", side_effect=OSError(28, "No space left")
            ),
            self.assertRaises(OSError),
        ):
            agent.set_line("x:1@sha256:abc")
        self.assertEqual(
            ([p.name for p in agent.HERE.iterdir()], agent.ENV.read_text()),
            ([".env"], ENV),
        )

    def test_status_and_usage(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(agent.main(["agent-update.py", "status"]), 0)
        self.assertIn(f"runs: {OLD}", out.getvalue())
        self.assertIn("last complete look at the releases: never", out.getvalue())
        with contextlib.redirect_stderr(io.StringIO()):
            for argv in (
                ["allow", "x"],
                ["allow"],
                ["what"],
                ["settle", "x"],
                ["status", "x"],
            ):
                self.assertEqual(agent.main(["agent-update.py", *argv]), 64, argv)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=1)
