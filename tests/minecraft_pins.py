#!/usr/bin/env python3
"""Tests for minecraft/pins.py that touch nothing real: Docker and Modrinth are
stand-ins, and HOME is a temporary folder. Run: tests/minecraft_pins.py (exit
0 = all passed)."""

import contextlib
import importlib.util
import io
import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path

TEMP = tempfile.TemporaryDirectory()
os.environ["HOME"] = TEMP.name
ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("pins", ROOT / "minecraft/pins.py")
pins = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pins)


def sha(letter):
    return letter * 128


def version(ident, files, loaders=("paper", "folia"), games=("26.2", "26.3")):
    return {
        "id": ident,
        "loaders": list(loaders),
        "game_versions": list(games),
        "files": [{"filename": name, "hashes": {"sha512": h}} for name, h in files],
    }


class Case(unittest.TestCase):
    def setUp(self):
        here = Path(tempfile.mkdtemp(dir=TEMP.name))
        pins.HELD = here / "held-back.env"
        self.started_with = "viaversion\nchunky\n"  # as compose.yaml once had it
        self.file = here / "before.json"
        self.configured = "26.3"
        self.paper = {
            "build": 277,
            "minecraftVersion": "26.3",
            "files": ["paper-26.3-277.jar"],
        }
        self.jars = {
            "ViaVersion-5.13.2.jar": sha("a"),
            "Chunky-Paper-1.5.123.jar": sha("c"),
        }
        self.named = [
            "plugins/Chunky-Paper-1.5.123.jar",
            "plugins/ViaVersion-5.13.2.jar",
        ]
        self.modrinth = {
            "viaversion": [
                version("NEWERaaa", [("ViaVersion-5.13.3.jar", sha("9"))]),
                version("kKCCUxhD", [("ViaVersion-5.13.2.jar", sha("a"))]),
            ],
            "chunky": [version("OHR5NWjD", [("Chunky-Paper-1.5.123.jar", sha("c"))])],
        }
        self.down = set()  # what gives no answer: "docker", "modrinth"
        self.images = {"itzg/minecraft-server:java25": "sha256:" + "1" * 64}
        self.runs = {
            "minecraft": "sha256:" + "1" * 64,
            "minecraft-backup": "sha256:" + "2" * 64,
        }
        self.stuck = set()  # names that docker tag does not move
        self.fails = set()  # names that docker tag cannot give to another image
        self.calls, self.asked = [], []
        pins.run, pins.fetch = self.run_, self.fetch

    def run_(self, *argv, timeout=60):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        if "docker" in self.down:
            raise pins.NotNow("docker: no answer")
        match argv:
            case ["docker", "exec", "minecraft", "cat", "/data/.papermc-manifest.json"]:
                return json.dumps(self.paper)
            case [
                "docker",
                "exec",
                "minecraft",
                "cat",
                "/data/.modrinth-manifest.json",
            ]:
                return json.dumps(
                    {"files": self.named, "projects": ["viaversion", "chunky"]}
                )
            case ["docker", "exec", "minecraft", "sh", "-c", script]:
                self.assertIn("cd /data/plugins || exit 3", script)
                return "".join(f"{h}  {name}\n" for name, h in self.jars.items())
            case ["docker", "exec", "minecraft", "rm", "-f", "--", path]:
                del self.jars[path.removeprefix("/data/plugins/")]
                return ""
            case ["docker", "inspect", "-f", "{{json .Config.Env}}", "minecraft"]:
                env = ["TYPE=PAPER", f"MODRINTH_PROJECTS={self.started_with}", "X=a=b"]
                return json.dumps(env)
            case ["docker", "inspect", "-f", _, "minecraft"]:
                return f"itzg/minecraft-server:java25 {self.runs['minecraft']}\n"
            case ["docker", "inspect", "-f", _, "minecraft-backup"]:
                return f"itzg/mc-backup:latest {self.runs['minecraft-backup']}\n"
            case ["docker", "compose", *_, "config", "--format", "json"]:
                env = {"VERSION": self.configured}
                return json.dumps({"services": {"minecraft": {"environment": env}}})
            case ["docker", "tag", ident, name]:
                if name in self.fails and ident != self.images.get(name):
                    raise pins.NotNow(f"docker tag {name}: no answer")
                if name not in self.stuck:
                    self.images[name] = ident
                return ""
            case ["docker", "image", "inspect", "-f", "{{.Id}}", name]:
                if name not in self.images:
                    raise pins.NotNow(f"docker image inspect {name}: No such image")
                return self.images[name] + "\n"
        self.fail(f"unexpected call: {argv}")

    def fetch(self, url):
        self.asked.append(url)
        if "modrinth" in self.down:
            raise pins.NotNow("modrinth: no answer")
        project = url.split("/project/")[1].split("/")[0]
        return self.modrinth[project]

    def do(self, *argv):
        """(exit status, standard output, standard error) of pins.py ARGV FILE."""
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = pins.main(["pins.py", argv[0], str(self.file), *argv[1:]])
        return status, out.getvalue(), err.getvalue()

    def noted(self):
        return json.loads(self.file.read_text())

    def named_jars(self):
        return [f.removeprefix("plugins/") for f in self.named]

    def test_record(self):
        status, out, _ = self.do("record")
        self.assertEqual(status, 0)
        noted = self.noted()
        self.assertEqual(noted["plugins"], ["viaversion:kKCCUxhD", "chunky:OHR5NWjD"])
        self.assertEqual((noted["unpinned"], noted["paper_build"]), ([], 277))
        self.assertEqual(noted["jars"], self.jars)
        self.assertEqual(json.loads(out)["plugins"], noted["plugins"])
        self.assertEqual(len(self.asked), 2)  # one question per plugin
        for said in ("loaders=%5B%22paper%22", "game_versions=%5B%2226.3%22%5D"):
            self.assertIn(said, self.asked[0])

    def test_the_jar_decides_not_the_number_or_the_order(self):
        # Chunky publishes one number for every loader; only one is this jar.
        self.modrinth["chunky"] = [
            version("SPONGE00", [("Chunky-Sponge-1.5.123.jar", sha("5"))], ("sponge",)),
            version("FABRIC00", [("Chunky-Fabric-1.5.123.jar", sha("f"))], ("fabric",)),
            version("OHR5NWjD", [("Chunky-Paper-1.5.123.jar", sha("c"))]),
        ]
        self.do("record")
        self.assertEqual(self.noted()["plugins"][1], "chunky:OHR5NWjD")

    def test_an_answer_that_ignored_the_filters_is_not_trusted(self):
        # The same bytes under a version for another loader, or another game.
        self.modrinth["viaversion"] = [
            version("FABRIC00", [("ViaVersion-5.13.2.jar", sha("a"))], ("fabric",)),
            version("OLDGAME0", [("ViaVersion-5.13.2.jar", sha("a"))], games=("26.1",)),
        ]
        status, _, _ = self.do("record")
        noted = self.noted()
        self.assertEqual((status, noted["unpinned"]), (0, ["viaversion"]))
        self.assertEqual(noted["plugins"], ["viaversion", "chunky:OHR5NWjD"])
        self.assertEqual(sorted(noted["pinned_jars"]), ["Chunky-Paper-1.5.123.jar"])

    def test_entries_keep_their_form(self):
        self.started_with = "paper:viaversion?, chunky:HANDpin1"
        self.do("record")
        noted = self.noted()
        self.assertEqual(
            noted["plugins"], ["paper:viaversion?:kKCCUxhD", "chunky:HANDpin1"]
        )
        self.assertEqual(len(self.asked), 1)  # what is pinned by hand is not looked up

    def test_an_entry_a_hold_could_not_carry_is_said_at_once(self):
        self.started_with = "viaversion,chunky:1.5.123+paper"  # a version number
        self.assertEqual(self.do("record")[0], 0)
        self.assertEqual(self.do("hold")[0], 0)
        self.assertIn("chunky:1.5.123+paper", pins.HELD.read_text())
        self.started_with = "viaversion,chunky:$(x)"
        status, _, err = self.do("record")
        self.assertEqual(status, 1)
        self.assertIn("the plugin entry 'chunky:$(x)' has a sign", err)

    def test_what_the_manifest_names_outside_plugins_is_not_looked_for(self):
        self.named.append("world/datapacks/some-pack.zip")
        self.assertEqual(self.do("record")[0], 0)
        self.named.append("plugins/Gone-1.0.jar")
        self.assertEqual(self.do("record")[0], 1)

    def test_only_a_jar_the_manifest_names_is_a_plugin_s_jar(self):
        # The owner's own copy of a listed version, under another name.
        self.jars = {"my-copy.jar": sha("a"), **self.jars}
        self.do("record")
        self.assertEqual(sorted(self.noted()["pinned_jars"]), sorted(self.named_jars()))

    def test_one_jar_is_one_plugin_s(self):
        # Two projects that list the same file: the second gets no pin from it.
        self.modrinth["chunky"] = self.modrinth["viaversion"]
        self.do("record")
        self.assertEqual(self.noted()["plugins"], ["viaversion:kKCCUxhD", "chunky"])
        self.assertEqual(self.noted()["unpinned"], ["chunky"])

    def test_a_listed_version_that_is_not_the_jar_is_no_pin(self):
        self.jars["ViaVersion-5.13.2.jar"] = sha("e")
        self.do("record")
        self.assertEqual(self.noted()["plugins"], ["viaversion", "chunky:OHR5NWjD"])

    def test_compose_reads_the_hold_after_the_plugin_list(self):
        text = (ROOT / "minecraft/compose.yaml").read_text()
        service = text.split("\n  minecraft:\n")[1].split("\n  backup:\n")[0]
        files = [
            x.split("path:")[1].strip() for x in service.splitlines() if "- path:" in x
        ]
        self.assertEqual(files, ["./plugins.conf", "./held-back.env"])
        self.assertIn(
            "      - path: ./held-back.env\n        required: false\n", service
        )
        settings = service.split("    environment:\n")[1].split("    env_file:\n")[0]
        for line in settings.splitlines():
            if not line.lstrip().startswith("#"):
                self.assertNotRegex(line, "MODRINTH_PROJECTS|PAPER_BUILD")
        self.assertIn(
            "MODRINTH_PROJECTS=", (ROOT / "minecraft/plugins.conf").read_text()
        )

    def test_the_first_backup_does_not_fall_on_the_server_s_own_save(self):
        # The server writes level.dat every 300 s from the moment it is ready,
        # some 15 s after its start, and both containers start together: the
        # delay decides where the first capture falls between two writes.
        text = (ROOT / "minecraft/compose.yaml").read_text()
        (delay,) = re.findall(r"^      INITIAL_DELAY: (\d+)s$", text, re.MULTILINE)
        self.assertTrue(90 <= int(delay) % 300 <= 210, delay)

    def test_a_move_to_another_minecraft_version_is_not_recorded(self):
        self.configured = "26.4.1"
        status, _, err = self.do("record")
        self.assertEqual((status, self.file.exists()), (3, False))
        self.assertIn("compose.yaml sets Minecraft 26.4.1, the server runs 26.3", err)

    def test_no_answer_is_not_now(self):
        for silent in ("docker", "modrinth"):
            self.down = {silent}
            self.assertEqual(
                (self.do("record")[0], self.file.exists()), (2, False), silent
            )

    def test_what_cannot_be_used(self):
        cases = {
            "a manifest that names a jar that is not there": lambda: self.named.append(
                "plugins/Gone-1.jar"
            ),
            "no build": lambda: self.paper.pop("build"),
            "a build that is no number": lambda: self.paper.update(build=True),
            "no plugin list": lambda: setattr(self, "started_with", " \n"),
            "a listing that is none": lambda: self.jars.update(
                {"two words.jar": sha("0")}
            ),
        }
        for name, change in cases.items():
            self.setUp()
            change()
            self.assertEqual(
                (self.do("record")[0], self.file.exists()), (1, False), name
            )

    def test_hold(self):
        self.do("record")
        # It needs neither the Docker daemon nor Modrinth: only compose.yaml's own word.
        self.calls.clear()
        pins.fetch = lambda *a, **k: self.fail("hold asked Modrinth")
        self.assertEqual(self.do("hold")[0], 0)
        self.assertEqual([c[-3:] for c in self.calls], [["config", "--format", "json"]])
        lines = pins.HELD.read_text().splitlines()
        self.assertEqual(
            [x for x in lines if not x.startswith("#")],
            [
                "PAPER_BUILD=277",
                "MODRINTH_PROJECTS=viaversion:kKCCUxhD,chunky:OHR5NWjD",
            ],
        )
        self.assertIn("Minecraft 26.3, Paper build 277", " ".join(lines))
        self.assertEqual(
            sorted(p.name for p in pins.HELD.parent.iterdir() if "new" in p.name), []
        )

    def test_no_hold_for_another_minecraft_version(self):
        # A move by hand since the record: its Paper build and plugins are not for that.
        self.do("record")
        self.configured = "26.4"
        status, _, err = self.do("hold")
        self.assertEqual((status, pins.HELD.exists()), (3, False))
        self.assertIn("compose.yaml sets Minecraft 26.4, the record is of 26.3", err)

    def test_the_hold_says_how_it_is_lifted(self):
        self.do("record")
        self.do("hold")
        text = pins.HELD.read_text()
        self.assertIn(
            "delete this file, then\n# `mc-stack up -d --no-deps minecraft`", text
        )
        self.assertNotIn("update.sh on", text)  # it may have been written by hand

    def test_hold_never_writes_an_empty_plugin_list(self):
        # An empty MODRINTH_PROJECTS would make the server delete every plugin.
        self.do("record")
        for broken in (
            {"plugins": []},
            {"plugins": ["a b"]},
            {"plugins": ["a\nB=1"]},
            {"paper_build": "x"},
        ):
            self.file.write_text(json.dumps({**self.noted(), **broken}))
            self.assertEqual(
                (self.do("hold")[0], pins.HELD.exists()), (1, False), broken
            )
            self.do("record")

    def test_strays(self):
        self.do("record")
        # A start that failed half-way: one new jar is down, in no manifest.
        self.jars["ViaVersion-5.13.3.jar"] = sha("9")
        self.assertEqual(self.do("strays")[1:], ("ViaVersion-5.13.3.jar\n", ""))
        self.assertIn("ViaVersion-5.13.3.jar", self.jars)  # only named, not removed
        self.assertEqual(self.do("strays", "--remove")[1], "ViaVersion-5.13.3.jar\n")
        self.assertEqual(
            sorted(self.jars), ["Chunky-Paper-1.5.123.jar", "ViaVersion-5.13.2.jar"]
        )
        self.assertEqual(self.do("strays", "--remove")[1], "")

    def test_strays_on_a_server_that_was_held_back_already(self):
        # After a step back every plugin is pinned, and none is looked up.
        self.started_with = "viaversion:kKCCUxhD,chunky:OHR5NWjD"
        self.do("record")
        self.assertEqual((self.asked, self.noted()["pinned_jars"]), ([], {}))
        self.jars["ViaVersion-5.13.3.jar"] = sha("9")
        self.jars["Dynmap-3.7.jar"] = sha("d")  # the owner's, put there meanwhile
        self.assertEqual(self.do("strays", "--remove")[1], "ViaVersion-5.13.3.jar\n")
        self.assertIn("Dynmap-3.7.jar", self.jars)

    def test_what_a_manifest_names_or_was_there_before_is_no_stray(self):
        self.jars["ByHand-1.jar"] = sha("b")  # put there by the owner, before
        self.do("record")
        # A start that went through: the new jars are the manifest's.
        self.jars = {
            "ByHand-1.jar": sha("b"),
            "ViaVersion-5.13.3.jar": sha("9"),
            "Chunky-Paper-1.5.124.jar": sha("d"),
        }
        self.named = [
            "plugins/ViaVersion-5.13.3.jar",
            "plugins/Chunky-Paper-1.5.124.jar",
        ]
        self.assertEqual(self.do("strays", "--remove")[1], "")
        self.assertEqual(len(self.jars), 3)

    def test_a_jar_the_owner_put_there_meanwhile_is_no_stray(self):
        self.do("record")
        self.jars["LuckPerms-Bukkit-5.4.150.jar"] = sha("b")  # by hand, during the run
        self.jars["Chunky-Paper-1.5.124.jar"] = sha("d")  # the failed start's download
        self.assertEqual(self.do("strays", "--remove")[1], "Chunky-Paper-1.5.124.jar\n")
        self.assertIn("LuckPerms-Bukkit-5.4.150.jar", self.jars)

    def test_without_a_manifest_nothing_is_a_stray(self):
        self.do("record")
        self.jars["ViaVersion-5.13.3.jar"] = sha("9")
        self.named = None
        self.assertEqual(self.do("strays", "--remove")[:2], (1, ""))
        self.assertIn("ViaVersion-5.13.3.jar", self.jars)

    def test_a_folder_that_cannot_be_read_removes_nothing(self):
        self.do("record")
        self.down = {"docker"}
        self.assertEqual(self.do("strays", "--remove")[0], 2)

    def test_check(self):
        self.do("record")
        self.assertEqual(self.do("check")[0], 0)
        self.paper["build"] = 278
        self.assertIn("Paper build 278, not 277", self.do("check")[2])
        self.paper["build"] = 277
        self.jars["ViaVersion-5.13.2.jar"] = sha("e")
        self.assertIn("ViaVersion-5.13.2.jar is not as before", self.do("check")[2])
        self.jars["ViaVersion-5.13.2.jar"] = sha("a")
        self.jars["ViaVersion-5.13.3.jar"] = sha("9")
        status, _, err = self.do("check")
        self.assertEqual(
            (status, err), (5, "pins: ViaVersion-5.13.3.jar was not there before\n")
        )

    def test_a_check_that_cannot_look_is_no_difference(self):
        self.do("record")
        self.down = {"docker"}
        self.assertEqual(self.do("check")[0], 2)
        self.down = set()
        self.file.write_text("{}")
        self.assertEqual(self.do("check")[0], 1)

    def test_unpinned(self):
        self.do("record")
        self.assertEqual(self.do("unpinned")[:2], (0, "\n"))
        self.assertEqual(self.do("hold")[2], "")
        self.jars["ViaVersion-5.13.2.jar"] = sha("e")  # no version Modrinth knows
        self.do("record")
        self.assertEqual(self.do("unpinned")[:2], (0, "viaversion\n"))
        status, _, err = self.do("hold")  # by hand: said, because nothing else says it
        self.assertEqual(status, 0)
        self.assertIn(
            "pins: not held, because Modrinth lists no version that is the jar that ran: viaversion.",
            err,
        )

    def test_check_looks_at_everything(self):
        self.do("record")
        self.runs["minecraft-backup"] = "sha256:" + "8" * 64
        self.assertIn("minecraft-backup runs image sha256:8888", self.do("check")[2])
        self.runs["minecraft-backup"] = "sha256:" + "2" * 64
        self.paper["minecraftVersion"] = "26.4"
        self.assertIn("Minecraft 26.4, not 26.3", self.do("check")[2])
        self.paper["minecraftVersion"] = "26.3"
        del self.jars["Chunky-Paper-1.5.123.jar"]
        self.named.remove("plugins/Chunky-Paper-1.5.123.jar")
        self.assertEqual(
            self.do("check")[1:], ("", "pins: Chunky-Paper-1.5.123.jar is gone\n")
        )

    def test_the_same_minecraft_version_still(self):
        self.do("record")
        self.assertEqual(self.do("same-version")[0], 0)
        self.configured = "26.4.1"
        status, _, err = self.do("same-version")
        self.assertEqual(status, 3)
        self.assertIn("compose.yaml sets Minecraft 26.4.1, the record is of 26.3", err)

    def test_the_record_is_of_what_the_server_was_started_with(self):
        # Pinned since the last start: the pin is what runs, whatever a file says now.
        self.started_with = "viaversion:kKCCUxhD,chunky"
        self.do("record")
        self.assertEqual(
            self.noted()["plugins"], ["viaversion:kKCCUxhD", "chunky:OHR5NWjD"]
        )
        self.assertEqual(len(self.asked), 1)

    def test_images_are_kept_and_put_back(self):
        self.do("record")
        self.assertEqual(self.do("keep-images")[0], 0)
        self.assertEqual(
            self.images["itzg/minecraft-server:wangcraft-before"], "sha256:" + "1" * 64
        )
        self.assertEqual(
            self.images["itzg/mc-backup:wangcraft-before"], "sha256:" + "2" * 64
        )
        self.images["itzg/minecraft-server:java25"] = "sha256:" + "9" * 64  # the pull
        self.images["itzg/mc-backup:latest"] = "sha256:" + "8" * 64
        self.assertEqual(self.do("restore-images")[0], 0)
        self.assertEqual(
            self.images["itzg/minecraft-server:java25"], "sha256:" + "1" * 64
        )
        self.assertEqual(self.images["itzg/mc-backup:latest"], "sha256:" + "2" * 64)

    def test_a_name_of_their_own_takes_nothing_from_the_images_of_before(self):
        self.do("record")
        before = "itzg/minecraft-server:wangcraft-before"
        self.images[before] = "sha256:" + "7" * 64
        self.assertEqual(self.do("keep-images", "next")[0], 0)
        self.assertEqual(self.images[before], "sha256:" + "7" * 64)
        self.assertEqual(
            self.images["itzg/minecraft-server:wangcraft-next"], self.runs["minecraft"]
        )
        self.assertEqual(
            self.images["itzg/mc-backup:wangcraft-next"], self.runs["minecraft-backup"]
        )
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(
                pins.main(["pins.py", "keep-images", str(self.file), "other"]), 64
            )

    def test_both_images_are_kept_or_neither(self):
        self.do("record")
        first, second = (
            "itzg/minecraft-server:wangcraft-before",
            "itzg/mc-backup:wangcraft-before",
        )
        self.images[first], self.images[second] = (
            "sha256:" + "7" * 64,
            "sha256:" + "8" * 64,
        )
        self.fails = {second}
        self.assertEqual(self.do("keep-images")[0], 2)
        # The names still keep the images of the record that is the way back.
        self.assertEqual(
            (self.images[first], self.images[second]),
            ("sha256:" + "7" * 64, "sha256:" + "8" * 64),
        )
        self.fails = set()
        self.assertEqual(self.do("keep-images")[0], 0)
        self.assertEqual(
            (self.images[first], self.images[second]),
            (self.runs["minecraft"], self.runs["minecraft-backup"]),
        )

    def test_a_name_that_does_not_point_back_is_an_error(self):
        self.do("record")
        self.images["itzg/mc-backup:latest"] = "sha256:" + "8" * 64
        self.stuck = {"itzg/mc-backup:latest"}
        status, _, err = self.do("restore-images")
        self.assertEqual(status, 1)
        self.assertIn("itzg/mc-backup:latest is sha256:8888", err)

    def test_an_image_named_by_digest_is_left_alone(self):
        self.do("record")
        noted = self.noted()
        noted["backup_image"]["name"] = "itzg/mc-backup@sha256:" + "2" * 64
        self.file.write_text(json.dumps(noted))
        self.calls.clear()
        self.assertEqual(self.do("restore-images")[0], 0)
        self.assertEqual(
            [c[3] for c in self.calls if c[:2] == ["docker", "tag"]],
            ["itzg/minecraft-server:java25"],
        )
        self.assertEqual(self.do("keep-images")[0], 0)
        self.assertIn("itzg/mc-backup:wangcraft-before", self.images)

    def test_usage(self):
        for argv in (
            ["pins.py"],
            ["pins.py", "what", "x"],
            ["pins.py", "hold", "x", "--remove"],
        ):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(pins.main(argv), 64)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=1)
