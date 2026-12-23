#!/usr/bin/env python3
"""~/minecraft/version-notice.py: minecraft/version-notice.py in the WangCraft
repository. Run at the end of ~/minecraft/update.sh, every week.

Tells the owner, once per version, when a Minecraft version newer than the
server's has a stable Paper build. It changes nothing: moving a world to a
newer version cannot be undone, so that stays a person's decision (README.md,
"Updates"). update.sh goes on whatever this ends with.

  version-notice.py          look, and tell the owner if there is news
  version-notice.py check    look and print what it finds; tells nobody and
                             remembers nothing

What it asks: the Minecraft version the server runs (which must be the VERSION
compose.yaml sets), Paper's list of versions, and for every release newer than
that its builds. A version
counts as stable when one of its builds is in the channel STABLE or
RECOMMENDED; Paper's first stable build has come three to six weeks after a
Minecraft release. Pre-releases and release candidates are left out.

If Paper cannot be asked for four weeks in a row, the owner hears that once:
no notice would come any more. State: ~/.local/state/minecraft/notice.json.
"""

import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HOME = Path.home()
STATE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local/state") / "minecraft"
NOTED = STATE / "notice.json"
COMPOSE = (
    "docker",
    "compose",
    "-p",
    "minecraft",
    "-f",
    HOME / "minecraft/compose.yaml",
)
ALERT = HOME / ".local/bin/host-alert"
PAPER = "https://fill.papermc.io/v3/projects/paper"
# Paper asks clients to name themselves; this names the program and nothing of
# the host or its owner.
AGENT = "minecraft-version-notice/1"
STABLE = ("STABLE", "RECOMMENDED")
WEEK = 7 * 86400
SILENT = 4 * WEEK  # without an answer from Paper, until the owner hears of it
LOOK = "journalctl --user -u minecraft-update"


class NotNow(Exception):
    """The question cannot be answered this time; the next run asks again."""


def say(text):
    print(f"version-notice: {text}", flush=True)


def fetch(url):
    """The JSON a URL answers with. NotNow if it does not."""
    request = urllib.request.Request(url, headers={"User-Agent": AGENT})
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return json.load(reply)
    except (
        OSError,
        ValueError,
        http.client.HTTPException,
    ) as e:  # URLError is an OSError
        raise NotNow(f"{url}: {e}") from None


def run(*argv, timeout=60):
    """A finished process with its output as text, whatever its exit status."""
    try:
        return subprocess.run(
            [str(a) for a in argv],
            timeout=timeout,
            text=True,
            errors="replace",
            capture_output=True,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise NotNow(f"{argv[0]}: {e}") from None


def release(name):
    """(26, 4, 1) for "26.4.1"; None for anything that is not a plain release."""
    if not isinstance(name, str) or not re.fullmatch(r"\d+(\.\d+){1,2}", name):
        return None
    return tuple(int(part) for part in name.split("."))


def running_version():
    """The Minecraft version the server runs, which must be the one compose.yaml
    sets: while the two differ, a move by hand is under way, and this has
    nothing to say."""
    done = run(*COMPOSE, "config", "--format", "json")
    if done.returncode != 0:
        raise NotNow(f"docker compose config: {done.stderr.strip()[-200:]}")
    try:
        version = json.loads(done.stdout)["services"]["minecraft"]["environment"][
            "VERSION"
        ]
    except (ValueError, KeyError, TypeError):
        raise NotNow("compose.yaml names no VERSION for the server") from None
    if release(version) is None:
        raise NotNow(f"the server's VERSION, {str(version)[:40]!r}, is not a release")
    shown = run("docker", "exec", "minecraft", "cat", "/data/.papermc-manifest.json")
    try:
        runs = (
            json.loads(shown.stdout)["minecraftVersion"]
            if shown.returncode == 0
            else None
        )
    except (ValueError, KeyError, TypeError):
        runs = None
    if runs != version:
        raise NotNow(f"compose.yaml sets Minecraft {version}, the server runs {runs}")
    return version


def newer_releases(than):
    """Paper's releases above that version, newest first."""
    listed = fetch(PAPER)
    try:
        names = [name for family in listed["versions"].values() for name in family]
    except (KeyError, TypeError, AttributeError):
        raise NotNow("Paper's list of versions has another form than known") from None
    mine = release(than)
    if mine is None or than not in names:
        # A sign that the list is not what it was: better no answer than a wrong one.
        raise NotNow(f"Paper's list does not have the server's version {than}")
    found = {}
    for name in names:
        parts = release(name)
        if parts is not None and parts > mine:
            found[name] = parts
    return sorted(found, key=lambda name: found[name], reverse=True)


def stable_since(version):
    """The day of that version's first stable build ("2026-12-01"), or None."""
    builds = fetch(f"{PAPER}/versions/{version}/builds")
    if not isinstance(builds, list) or not all(isinstance(b, dict) for b in builds):
        raise NotNow(f"Paper's builds of {version} have another form than known")
    # The channel is read from every build: the API ignores a filter it does not
    # know and answers with all of them.
    days = [str(b.get("time", ""))[:10] for b in builds if b.get("channel") in STABLE]
    if not days:
        return None
    if not all(re.fullmatch(r"\d{4}-\d\d-\d\d", day) for day in days):
        raise NotNow(f"Paper's builds of {version} carry no time")
    return min(days)


def news(version):
    """(newest newer version that is stable, the day it became so), or None."""
    for newer in newer_releases(version):
        if day := stable_since(newer):
            return newer, day
    return None


def noted():
    try:
        found = json.loads(NOTED.read_text())
    except (OSError, ValueError):
        return {}
    return found if isinstance(found, dict) else {}


def note(found):
    STATE.mkdir(parents=True, exist_ok=True)
    fresh = NOTED.with_name(f".{NOTED.name}.new")
    fresh.write_text(json.dumps(found) + "\n")
    os.replace(fresh, NOTED)


def tell(text):
    """One message to the owner. Whether it was delivered; on a host without
    host-alert it is in the log every week, and never counts as told."""
    say(text)
    if not ALERT.exists():
        return False
    try:
        return run(ALERT, "minecraft", text, timeout=30).returncode == 0
    except NotNow:
        return False


def look(now):
    found = noted()
    try:
        version = running_version()
        new = news(version)
    except NotNow as e:
        say(f"not now: {e}")
        since = found.setdefault("unanswered_since", now)
        if now - since >= SILENT and not found.get("told_unanswered"):
            found["told_unanswered"] = tell(
                "Minecraft server: for four weeks it has not been able to ask Paper"
                " which Minecraft versions are stable, so the notice about a new"
                " version would not come. The server itself is not affected."
                f" It needs a look when convenient: {LOOK}"
            )
        note(found)
        return
    found.pop("unanswered_since", None)
    found.pop("told_unanswered", None)
    told = found.get("told") if isinstance(found.get("told"), list) else []
    if new is None:
        say(f"no version newer than {version} is stable yet")
    elif new[0] not in told:
        newer, day = new
        if tell(
            "Minecraft server: Paper, the server software, has had a stable version"
            f" for Minecraft {newer} since {day}. Nothing changes by itself: your"
            f" server stays on {version}, and this notice changes nothing about who"
            f" can join. If you move it, everybody needs Minecraft {newer} or newer"
            " afterwards"
            " (your own modded game too, so check first that its mods exist for"
            " it), and the world cannot be moved back, so take a backup first."
            " The steps are in ~/minecraft/README.md under Updates."
        ):
            told = [*told, newer]
    found["told"] = told
    note(found)


def main(argv):
    if argv[1:] == ["check"]:
        try:
            version = running_version()
            new = news(version)
        except NotNow as e:
            say(f"not now: {e}")
            return 1
        say(f"the server is set to {version}")
        if new:
            say(
                f"{new[0]} is stable since {new[1]}; told already: {noted().get('told')}"
            )
        else:
            say("no newer version is stable yet")
        return 0
    if argv[1:]:
        print(__doc__, file=sys.stderr)
        return 64
    look(time.time())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
