#!/usr/bin/env python3
"""Keep Wolf and its Minecraft app image up to date (README.md, "Updating").

  update.py              what wolf-update.timer runs every day
  update.py now          the same, without waiting for the weekly refresh
  update.py status       what runs, what is kept for going back, what is held
  update.py rollback C   back to the version before, and stay there
  update.py resume C     end that, and try again what has been rejected
                         C = app (Prism Launcher, Java, gamescope, ...) | wolf
  update.py clean        remove what a run that was killed left behind, its GPU
                         claim included
  update.py disown       the containers that a trial is said to have left are not
                         Wolf's: forget them, and release the claim

Wolf holds the Docker socket, which is root on this host, so nothing is taken
the day it appears: a Wolf release and a Prism release must be MIN_AGE old, and
an image from outside must have been seen here that long ago, by its digest (the
dates in an image are its maker's claims). The package updates of Fedora and
Adoptium (Java) come in once a week, without a wait.

Nothing new is used before it has passed, in this order:
  1. for the app image: the checks in its Dockerfile, and a start of the real
     start script and Prism without a GPU (offline_test);
  2. a real start (trial): wolf-up.sh, so with every lock and check of
     `stream-start`, but with the new images, a copy of Wolf's config in a data
     folder of its own, and ports the firewall lets nobody reach. Wolf runs the
     Minecraft app there for a session that no client asked for: the encoders
     must be the GPU's, the game's container must be the confined one
     (wolf-check.py container), and gamescope and Prism must run on the GPU.
     From before that start until every container of it is seen gone, the GPUs
     count as claimed (~/.local/state/gpu-claims/wolf-update; the host's
     gpu-unclaimed says what that means).
Only then does the name in use move to the new version, so there is nothing to
undo when a test fails or is cut off. After a failure the version in use is
tested the same way, and if it passes, the new one once more. If that fails again,
the new one is to blame and is not tried again (an app image after REFRESH); if
the old one fails too, something else is wrong. The owner gets one message about it
(~/.local/bin/host-alert, if the host has it). Success is silent:
~/.local/state/wolf/update/history.log.

It does nothing while Wolf runs, while its card is in use or reserved (a miner
is neither: Wolf's start takes the card from it), while the nightly upgrade or
a package install runs, or while the LLM holds the GPUs; the next day it tries
again. After STALE without one complete run it says so.

~/.local/state/wolf/wolf-image names, by digest, the Wolf image wolf-up.sh starts
instead of compose.yaml's. The app images are wolf-prismlauncher:java25 (in use)
and :previous.
"""

import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOME = Path.home()
STATE = HOME / ".local/state/wolf"
UPDATE = STATE / "update"
WOLF_IMAGE = STATE / "wolf-image"
WOLF_PREVIOUS = STATE / "wolf-image.previous"
BAD = UPDATE / "bad.json"
ALERTED = UPDATE / "alerted.json"
SEEN = UPDATE / "seen.json"
PULLED = UPDATE / "pulled.json"
OBSOLETE = UPDATE / "obsolete.json"
INVENTORY = UPDATE / "containers-before-trial.json"
COMPLETE = UPDATE / "complete"
DATA = Path(os.environ.get("WOLF_DATA", "/mnt/fast/wolf"))  # set by the tests only
CONFIG = DATA / "cfg/config.toml"
CONFIG_KEPT = DATA / "cfg/config.toml.before-update"
TRIAL = DATA / "update-trial"
CLAIM = HOME / ".local/state/gpu-claims/wolf-update"
PATIENCE = 300  # seconds that wolf-up.sh may take to stop everything
DPKG = Path("/var/lib/dpkg")
# The host's miner service, if installed (wolf-up.sh takes the cards from it):
# its answer to whether a card is free apart from its miners. That answer can be
# old news: while no miner runs the service looks at the cards every 30 s, so a
# start of ours that has just ended is still in its last look. CARD_SETTLES
# seconds are longer than that lasts.
CARD_FREE = Path("/usr/local/bin/wangcoin-status")
CARD_SETTLES = 45

APP = "wolf-prismlauncher"
LIVE, PREVIOUS = f"{APP}:java25", f"{APP}:previous"
# A name of this run's own: a build that a killed run left going cannot change it.
CANDIDATE = f"{APP}:candidate-{os.getpid()}"
WOLF_REPO = "ghcr.io/games-on-whales/wolf"
BASE_REPO = "ghcr.io/games-on-whales/prismlauncher"
BASE_TAG = "fedora"
# Not wolf-up.sh's label for its own helpers, which every start of Wolf removes.
HELPER = ("--label", "wangcraft.wolf=update")
REVISION = "org.opencontainers.image.revision"

DAY = 86400
MIN_AGE, REFRESH, STALE = 3 * DAY, 7 * DAY, 14 * DAY
MIN_FREE = 15 << 30  # bytes on Docker's disk: two images and a build

# Wolf's ports, moved for a trial to where the firewall accepts nothing
# (wolf-check.py knows them and checks that).
MOVED = 30000
PORTS = {
    "WOLF_HTTPS_PORT": 47984 - MOVED,
    "WOLF_HTTP_PORT": 47989 - MOVED,
    "WOLF_CONTROL_PORT": 47999 - MOVED,
    "WOLF_RTSP_SETUP_PORT": 48010 - MOVED,
    "WOLF_VIDEO_PING_PORT": 48100 - MOVED,
    "WOLF_AUDIO_PING_PORT": 48200 - MOVED,
}
# The session id Wolf gives every session without a client (std::hash of an
# empty certificate).
SESSION = "6142509188972423790"
GAME = f"WolfMinecraft_{SESSION}"
SIZE = (3024, 1890, 120)  # not a default anywhere, so a default shows
# Seconds until Prism has started; before that Wolf may not stop a session cleanly.
SETTLE = 15


class Failed(Exception):
    """Something is wrong; the owner should know."""


class Rejected(Failed):
    """This version is to blame; until: when it may be tried again, if ever."""

    def __init__(self, text, until):
        super().__init__(text)
        self.until = until


class Left(Failed):
    """A trial left containers that are not removed without a look; the GPUs stay
    claimed until then. settle(), which raises it, has told the owner what to do."""


class Deferred(Exception):
    """Not now; the next run tries again."""


# Every message to the owner says first what it is about and what it means for
# them; the reason in the tools' words comes last. SAFE holds whatever failed.
WHO = "Game streaming updater"
SAFE = (
    "Nothing untested was put in use: it changes what streaming uses only after a"
    " test has passed."
)
LOOK = "journalctl --user -u wolf-update"
THING = {"app": "the game image (Prism Launcher and its packages)", "wolf": "Wolf"}


def trouble(did, e):
    """The message about a failure."""
    return (
        f"{WHO}: {did} {SAFE} It tries again every day; if this message comes"
        f" again, have it looked at ({LOOK}). Reason: {e}"
    )


def day(when):
    return f"{datetime.fromtimestamp(when).astimezone():%Y-%m-%d}"


def say(text):
    print(f"wolf-update: {text}", flush=True)


def note(text):
    """A change, for history.log."""
    say(text)
    with open(UPDATE / "history.log", "a") as f:
        f.write(f"{datetime.now().astimezone():%Y-%m-%d %H:%M %Z} {text}\n")


def remembered(path):
    return json.loads(read(path) or "{}")


def alert(key, text, again=None):
    """Tell the owner, about each key once, or again after that many seconds."""
    say(text)
    told, tool = remembered(ALERTED), HOME / ".local/bin/host-alert"
    if key in told and not (again and time.time() - told[key] >= again):
        return
    if not tool.exists():
        return
    try:
        run(tool, "wolf", text, timeout=30)
    except Failed as e:
        say(f"not sent, the next run tries again: {e}")
        return
    recent = {k: t for k, t in told.items() if time.time() - t < 400 * DAY}
    write(ALERTED, json.dumps({**recent, key: time.time()}))


def run(*argv, timeout=60, check=True, text=""):
    """The finished process, its output as text. Failed if it fails."""
    name = " ".join(str(a) for a in argv[:2])
    try:
        done = subprocess.run(
            [str(a) for a in argv],
            timeout=timeout,
            check=False,
            input=text,
            text=True,
            errors="replace",
            capture_output=True,
        )
    except subprocess.TimeoutExpired:
        raise Failed(f"{name} did not finish in {timeout:.0f} s") from None
    except OSError as e:
        raise Failed(f"{name}: {e.strerror}") from None
    if check and done.returncode != 0:
        lines = (done.stderr or done.stdout).strip().splitlines() or ["no message"]
        raise Failed(f"{name}: {lines[-1][:300]}")
    return done


def write(path, text):
    """In one step and on disk, so that nobody ever reads half a file."""
    tmp = path.with_name(f".{path.name}.new")
    with open(tmp, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    folder = os.open(path.parent, os.O_RDONLY)
    os.fsync(folder)
    os.close(folder)


def read(path):
    try:
        return path.read_text().strip()
    except FileNotFoundError:
        return ""


def stamp(text):
    """Seconds since 1970 of an ISO time (Docker's has nine decimals)."""
    return datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text)).timestamp()


def version(text):
    return (
        tuple(map(int, text.split("."))) if re.fullmatch(r"\d+(\.\d+)*", text) else ()
    )


# --- images


def image(ref):
    """What Docker knows about a local image, or None."""
    done = run("docker", "image", "inspect", ref, check=False)
    if done.returncode == 0:
        return json.loads(done.stdout)[0]
    if "no such image" in done.stderr.lower():
        return None
    raise Failed(f"docker image inspect {ref}: {done.stderr.strip()[:300]}")


def label(info, name):
    return ((info or {}).get("Config", {}).get("Labels") or {}).get(name, "")


def pinned(text, repo):
    """text if it names an image of repo by digest."""
    if re.fullmatch(rf"{re.escape(repo)}(:[\w.-]+)?@sha256:[0-9a-f]{{64}}", text):
        return text
    raise Failed(f"not a pinned image of {repo}: {text[:120]!r}")


def compose_image():
    """The Wolf image compose.yaml names: what a host starts with, and goes back
    to when wolf-image is deleted."""
    found = re.search(r"\$\{WOLF_IMAGE:-(\S+?)\}", (HERE / "compose.yaml").read_text())
    return pinned(found[1] if found else "", WOLF_REPO)


def wolf_image():
    """The Wolf image wolf-up.sh starts."""
    if kept := read(WOLF_IMAGE):
        return pinned(kept, WOLF_REPO)
    return compose_image()


def default_base():
    """The base that the Dockerfile names."""
    text = (HERE / "prismlauncher.Dockerfile").read_text()
    found = re.search(r"^ARG BASE=(\S+)", text, re.MULTILINE)
    return pinned(found[1] if found else "", BASE_REPO)


def app_bases(live):
    """(the base of the app image in use, the Dockerfile's base when it was built).
    An image without these labels is wolf-up.sh's from before there were any."""
    names = ("wangcraft.base", "wangcraft.default-base")
    return [pinned(label(live, n) or default_base(), BASE_REPO) for n in names]


def same_image(one, other):
    """Whether two references name the same image by digest."""
    return one.partition("@")[2] == other.partition("@")[2]


def drop(*refs):
    """Take a tag or a pulled image away; one still in use stays. So does one that
    Docker does not remove now: clean() and retire() come again."""
    for ref in refs:
        try:
            done = run("docker", "image", "rm", ref, check=False)
        except Failed as e:
            say(f"{ref} stays for now: {e}")
            continue
        if done.returncode != 0 and "no such image" not in done.stderr.lower():
            say(f"{ref} stays: {done.stderr.strip()[:200]}")


def discard(*more):
    """Remove the app images that had their day, these and those of earlier runs,
    unless they have a name again. One that Docker does not remove now is kept in
    mind for the next run."""
    left = []
    for one in sorted({*remembered(OBSOLETE), *more}):
        try:
            found = image(one)
            if found and not found.get("RepoTags"):
                run("docker", "image", "rm", one)
        except Failed as e:
            say(f"an old app image stays for now: {e}")
            left.append(one)
    write(OBSOLETE, json.dumps(left))


def pull(ref):
    """Get an image from outside, and note it for retire()."""
    only_now()
    write(PULLED, json.dumps(sorted({*remembered(PULLED), ref})))
    run("docker", "pull", "-q", ref, timeout=1800)


def retire():
    """Remove the images from outside that nothing here uses any more."""
    kept = [wolf_image(), read(WOLF_PREVIOUS), compose_image()]
    kept += [label(image(ref), "wangcraft.base") for ref in (LIVE, PREVIOUS)]
    for ref in remembered(PULLED):
        if not any(same_image(ref, one) for one in kept):
            drop(ref)
    write(PULLED, json.dumps([r for r in remembered(PULLED) if image(r)]))
    discard()


# --- what is new


def github(path, accept="application/vnd.github+json"):
    only_now()
    request = urllib.request.Request(
        f"https://api.github.com/repos/{path}",
        headers={"Accept": accept, "User-Agent": "wolf-updater"},
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return reply.read().decode()
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise Deferred(f"GitHub answered {e.code} (403: its hourly limit)") from None
    except OSError as e:
        raise Deferred(f"cannot reach GitHub: {e}") from None


def remote(ref):
    """(image by digest, its labels) of a tag in its registry, without pulling it."""
    only_now()
    form = '{"digest": {{json .Manifest.Digest}}, "image": {{json .Image}}}'
    done = run(
        *("docker", "buildx", "imagetools", "inspect", ref, "--format", form),
        check=False,
    )
    repo = ref.rpartition(":")[0]
    try:
        found = json.loads(done.stdout)
        info = found["image"].get("linux/amd64", found["image"])
        labels = info["config"].get("Labels") or {}
        return pinned(f"{repo}@{found['digest']}", repo), labels
    except (ValueError, KeyError, AttributeError):
        why = (done.stderr.strip().splitlines() or ["no answer"])[-1]
        raise Deferred(f"cannot look up {ref}: {why[:200]}") from None


def seen_for(what, now):
    """Seconds since this (an image by digest, or a version) was first seen here."""
    seen = remembered(SEEN)
    if what not in seen:
        recent = {name: t for name, t in seen.items() if now - t < 400 * DAY}
        seen = {**recent, what: now}
        write(SEEN, json.dumps(seen))
    return now - seen[what]


def prism_in(ref):
    """The version of Prism Launcher in an image."""
    ask = ("--entrypoint", "rpm", ref, "-q", "--qf", "%{VERSION}", "prismlauncher")
    found = run("docker", "run", "--rm", "--network", "none", *HELPER, *ask).stdout
    if not version(found):
        raise Failed(f"{ref} has no Prism Launcher")
    return found


def asked(ref):
    """(newest Prism, number of package updates, all versions of Prism) that an
    image's repositories have, or None if they do not answer."""
    only_now()
    # The repository's own file lets dnf go on without it; here that is an error.
    script = r"""
        set -e
        # As in prismlauncher.Dockerfile.
        dnf() {
            command dnf -q --setopt='*.skip_if_unavailable=False' \
                --enablerepo=adoptium-temurin-java-repository "$@"
        }
        dnf --refresh repoquery --arch "$(uname -m)" --qf '%{version}\n' prismlauncher
        echo --
        rc=0; dnf check-update >/tmp/updates || rc=$?
        [ "$rc" = 0 ] || [ "$rc" = 100 ]  # 100: there are some
        grep -c . /tmp/updates || true
    """
    ask = ("--entrypoint", "sh", ref, "-c", script)
    try:
        done = run("docker", "run", "--rm", *HELPER, *ask, timeout=300)
    except Failed as e:
        say(f"no answer: {e}")
        return None
    versions, _, updates = done.stdout.partition("--\n")
    versions = {v for v in versions.split() if version(v)}
    if not versions or not updates.strip().isdigit():
        return None
    return max(versions, key=version), int(updates), versions


def has_prism(ref, release):
    only_now()
    try:
        return prism_in(ref) == release
    except Failed:
        return False


def prism_is_old_enough(release, now):
    seen = seen_for(f"Prism {release}", now)
    text = github(f"PrismLauncher/PrismLauncher/releases/tags/{release}")
    if text is None:
        if seen >= STALE:
            alert(
                f"Prism {release}",
                f"{WHO}: the package repository offers Prism Launcher {release}, but"
                " its makers list no such release on GitHub, so that release is not"
                " installed. There is nothing for you to do.",
            )
        return False
    return now - stamp(json.loads(text)["published_at"]) >= MIN_AGE


def dockerfile_sum():
    return hashlib.sha256((HERE / "prismlauncher.Dockerfile").read_bytes()).hexdigest()


def app_plan(now, force):
    """What to build the app image from and why, or None: (base, whether it is
    another one than now, the Dockerfile's base that this takes into account,
    Prism's version, the one in use, a key for this version, reason)."""
    if not (live := image(LIVE)):
        return None  # wolf-up.sh builds the first one
    used, noted = app_bases(live)
    base, reasons, hold = used, [], False
    # A base that somebody has put into the Dockerfile comes first, once, unless it
    # is the one in use anyway.
    by_hand = not any(same_image(default_base(), one) for one in (noted, used))
    # So does the Dockerfile's base for an image from before it was noted.
    by_hand = by_hand or not label(live, "wangcraft.base")
    if same_image(default_base(), used):
        noted = default_base()  # for the next build's label
    want = default_base() if by_hand else used
    newest, _ = remote(f"{BASE_REPO}:{BASE_TAG}")
    # From the first sight, in any case; that is now, after the registry's answer.
    waited = seen_for(newest, time.time()) >= MIN_AGE
    if not by_hand and not same_image(newest, want):
        if waited:
            want = newest
        else:
            say("a new base image is out, but not old enough yet")
    if label(live, "wangcraft.dockerfile") != dockerfile_sum():
        reasons.append("the Dockerfile has changed")
    only_now()
    installed = prism_in(LIVE)
    now_offered = None
    if not same_image(used, want) and not is_bad("app", f"base {want}"):
        pull(want)
        # It may be of a newer Fedora, whose repositories count then. Only if they do
        # not answer, those of the image in use do, and they again not: its fault.
        now_offered = asked(want)
        if not now_offered and asked(LIVE) and not (now_offered := asked(want)):
            text = (
                f"{WHO}: on {day(now)} a new base for the game image was left alone"
                f" until {day(now + REFRESH)}, because no usable list of packages"
                " could be got from its repositories. The game image stayed on the"
                " base it had; there is nothing for you to do."
            )
            shun(want, text, now + REFRESH)
            tell_rejected(f"app base {want}")
        if now_offered:
            base, noted = want, default_base()
            reasons.append("a new base image")
    now_offered = now_offered or asked(LIVE)
    if not now_offered:
        raise Deferred("cannot ask the package repositories what is new")
    offered, updates, versions = now_offered
    keys = {
        v: f"{base.partition('@')[2]} {v} {dockerfile_sum()}"
        for v in (installed, offered)
    }
    if version(offered) > version(installed):
        if not prism_is_old_enough(offered, now):
            hold = True
            say(f"Prism {offered} is out, but not old enough yet")
        elif is_bad("app", keys[offered]):
            hold = True  # the packages are updated without it
        else:
            reasons.append(f"Prism {offered} instead of {installed}")
    if updates and (force or now - stamp(live["Created"]) >= REFRESH):
        reasons.append(f"{updates} package updates")
    if not reasons:
        return None
    prism = installed if hold or version(offered) < version(installed) else offered
    # The build installs exactly this one on the base, which has an older one.
    if prism not in versions and not has_prism(base, prism):
        # No failure of anything here, but not a complete check either: should it
        # last, the owner hears that nothing is kept up to date (warn_if_stale).
        raise Deferred(
            f"nothing is rebuilt: Prism {prism} is no longer on offer, and no newer"
            " one may be used yet"
        )
    new_base = base != used
    why = ", ".join(reasons)
    return base, new_base, noted, prism, installed, keys[prism], why


def wolf_plan(now):
    """(image by digest, tag) of a newer Wolf release that is old enough, or None."""
    release = github("games-on-whales/wolf/releases/latest")
    if release is None:
        raise Deferred("GitHub names no Wolf release")
    release = json.loads(release)
    tag = release["tag_name"]
    if not re.fullmatch(r"v[0-9][\w.-]*", tag):
        raise Failed(f"cannot make sense of Wolf's newest release, {tag[:40]!r}")
    commit = github(f"games-on-whales/wolf/commits/{tag}", "application/vnd.github.sha")
    if not re.fullmatch(r"[0-9a-f]{40}", commit or ""):
        raise Deferred(f"GitHub does not name the commit of Wolf {tag}")
    current = wolf_image()
    if image(current) is None:
        pull(current)
    current = image(current)
    if label(current, REVISION) == commit:
        return None
    # There is no image tag per release, only one per commit; the label inside
    # must agree.
    ref = f"{WOLF_REPO}:sha-{commit[:7]}"
    new, labels = remote(ref)
    if labels.get(REVISION) != commit:
        raise Failed(f"{ref} was not built from Wolf {tag}")
    # Seen only now, after the registry's answer.
    seen = seen_for(new, time.time())
    if seen < MIN_AGE or now - stamp(release["published_at"]) < MIN_AGE:
        say(f"Wolf {tag} is out, but not old enough yet")
        return None
    if is_bad("wolf", new):
        return None
    pull(new)
    return new, tag


# --- whether now is a good time


def lock_is_free(path):
    """Whether nobody holds it exclusively. A file that is not there is free."""
    try:
        with open(path, "rb") as f:
            fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except FileNotFoundError:
        return True
    except BlockingIOError:
        return False
    return True


def card():
    """The streaming card's UUID, from the file wolf.service reads."""
    text = read(HOME / ".config/wangcraft/wolf.env")
    found = re.search(r'^WOLF_GPU_UUID="?(GPU-[0-9a-f-]{36})"?\s*$', text, re.MULTILINE)
    if not found:
        raise Failed("no WOLF_GPU_UUID in ~/.config/wangcraft/wolf.env")
    return found[1]


def card_users():
    """Processes on the streaming card, except miners: those leave when Wolf starts."""
    # Not --query-compute-apps, which leaves out what only draws.
    found = run("nvidia-smi", "-q", "-d", "PIDS", "-i", card()).stdout
    pids = re.findall(r"^\s*Process ID\s*:\s*(\d+)", found, re.MULTILINE)
    return [
        p for p in pids if "/wangcoin.slice/" not in read(Path(f"/proc/{p}/cgroup"))
    ]


def card_taken():
    """Why the streaming card is not free by the miner service's count, or None.

    It also counts a job that has reserved the card and is not on it yet. Its 0:
    nobody but a miner; 69: not installed, so card_users() has told. Anything else
    is a doubt, and if it still says so after CARD_SETTLES the card is left alone."""
    if not CARD_FREE.exists():
        return None
    uuid, end = card(), time.monotonic() + CARD_SETTLES
    while True:
        try:
            answer = run(CARD_FREE, "--free", uuid, check=False)
        except Failed as e:
            return f"cannot tell whether the streaming card is free ({e})"
        if answer.returncode in (0, 69):
            return None
        if time.monotonic() >= end:
            lines = answer.stderr.strip().splitlines()
            why = lines[-1][:200] if lines else f"status {answer.returncode}"
            return f"the streaming card is not free ({why})"
        time.sleep(1)


def packages_change():
    """Whether anything holds one of dpkg's locks; only root can open those files."""
    held = re.findall(
        r" ([0-9a-f]+):([0-9a-f]+):(\d+) ", Path("/proc/locks").read_text()
    )
    held = {
        (int(major, 16), int(minor, 16), int(inode)) for major, minor, inode in held
    }
    files = [os.stat(DPKG / name) for name in ("lock", "lock-frontend")]
    return any(
        (os.major(f.st_dev), os.minor(f.st_dev), f.st_ino) in held for f in files
    )


def wolfs():
    """The names of all containers of Wolf and its games, running or not."""
    names = run("docker", "ps", "-a", "--format", "{{.Names}}").stdout.split()
    return [n for n in names if re.match(r"wolf$|wolf-pulse$|WolfMinecraft_", n)]


def why_not_now():
    # Containers without a supervisor: a game may run on although that was killed.
    if not lock_is_free(STATE / "supervisor.lock") or wolfs():
        return "Wolf is running"
    locks = HOME / ".local/state"
    if not lock_is_free(locks / "nightly-upgrade/run.lock"):
        return "the nightly upgrade is running"
    if not lock_is_free(locks / "nightly-upgrade/gpu-maintenance.lock"):
        return "packages are being installed"
    if not lock_is_free(locks / "gpu-owner.lock"):
        return "the LLM holds the GPUs"
    if packages_change():
        return "packages are being installed"
    claims = HOME / ".local/bin/gpu-unclaimed"
    if claims.exists() and run(claims, check=False).returncode != 0:
        return "a GPU claim exists"
    if users := card_users():
        return f"process {users[0]} uses the streaming card"
    if taken := card_taken():
        return taken
    if not DATA.is_mount() and "WOLF_DATA" not in os.environ:
        return f"{DATA} is not mounted"
    root = run("docker", "info", "-f", "{{.DockerRootDir}}").stdout.strip()
    if shutil.disk_usage(root if os.path.isdir(root) else "/").free < MIN_FREE:
        raise Failed("less than 15 GiB free on Docker's disk")
    return None


def only_now():
    """Look again: a player may have come, or a job started, during a long step."""
    if why := why_not_now():
        raise Deferred(why)


# --- the tests of a new version

# Runs in the app image as an ordinary user: the image's own start script, with
# a gamescope that only says how it was called and runs Prism without a screen.
OFFLINE = r"""
set -euo pipefail
export HOME=/tmp/h XDG_RUNTIME_DIR=/tmp/run PATH=/tmp/bin:$PATH QT_QPA_PLATFORM=offscreen
export RUN_GAMESCOPE=1 GAMESCOPE_WIDTH=$1 GAMESCOPE_HEIGHT=$2 GAMESCOPE_REFRESH=$3
mkdir -p /tmp/bin /tmp/h; mkdir -m 700 /tmp/run
cat >/tmp/bin/gamescope <<'EOF'
#!/bin/bash
echo "gamescope $*"
while [ "$1" != "--" ]; do shift; done; shift
timeout 10 "$@" >/dev/null 2>&1; echo "app $* ended with $?"
EOF
chmod +x /tmp/bin/gamescope
bash /opt/gow/startup-app.sh 2>&1
grep -E '^(LaunchMaximized|MinecraftWin(Width|Height))=' /tmp/h/.local/share/PrismLauncher/prismlauncher.cfg
timeout 20 prismlauncher --version
/usr/lib/jvm/temurin-25-jdk/bin/java -version 2>&1
"""


def offline_test(ref, prism):
    """Failed unless the image starts this version of Prism as it should."""
    only_now()
    width, height, rate = SIZE
    done = run(
        *("docker", "run", "--rm", *HELPER),
        *("--network", "none", "--user", "1000:1000", "--tmpfs", "/tmp:exec,size=1g"),
        *("--entrypoint", "bash", ref, "-c", OFFLINE, "test", width, height, rate),
        timeout=180,
        check=False,
    )
    lines = done.stdout.splitlines()
    for want in (
        f"gamescope -b -W {width} -H {height} -r {rate} -- prismlauncher",
        "app prismlauncher ended with 124",  # still running when it was stopped
        "LaunchMaximized=false",
        f"MinecraftWinWidth={width}",
        f"MinecraftWinHeight={height}",
        f"PrismLauncher {prism}",
    ):
        if want not in lines:
            raise Failed(f"without a GPU: expected {want!r}")
    if not re.search(r'^openjdk version "25[."]', done.stdout, re.MULTILINE):
        raise Failed("without a GPU: Java 25 does not run")
    if done.returncode != 0:
        raise Failed(f"without a GPU: status {done.returncode}: {lines[-1][:200]}")


def wolf_api(wolf, path, body=None):
    """Ask Wolf's own API, which only its container (wolf: its id) can reach."""
    argv = ["docker", "exec", wolf, "curl", "-sS", "--max-time", "30"]
    argv += ["--unix-socket", "/run/wolf-api/wolf.sock"]
    if body is not None:
        argv += ["-H", "Content-Type: application/json", "-d", json.dumps(body)]
    done = run(*argv, f"http://localhost/api/v1/{path}")
    try:
        reply = json.loads(done.stdout)
    except ValueError:
        reply = {}
    if reply.get("success") is not True:
        raise Failed(f"Wolf's API refused {path}: {done.stdout.strip()[:200]}")
    return reply


def wait_for(condition, seconds, what):
    end = time.monotonic() + seconds
    while not (found := condition()):
        if time.monotonic() >= end:
            raise Failed(f"{what} did not happen within {seconds} s")
        time.sleep(1)
    return found


def game():
    """docker inspect of the trial's game, or None."""
    return container(GAME)


def checked(what, *args, text=""):
    """Run one of wolf-check.py's checks. Failed if it finds something."""
    argv = (sys.executable, "-I", HERE / "wolf-check.py", *args)
    done = run(*argv, check=False, text=text)
    if done.returncode != 0:
        raise Failed(f"{what}: {done.stderr.strip()[:400]}")


def look(wolf, app, nodes):
    """Check the game that runs for the trial. Failed if anything is off."""
    width, height, rate = SIZE
    wait_for(lambda: (game() or {}).get("State", {}).get("Running"), 60, "the game")
    time.sleep(SETTLE)
    found = game()
    if not found or not found["State"]["Running"]:
        raise Failed("the game ended by itself")
    args = ("container", "/dev/stdin", TRIAL, app, *nodes)
    checked("the game is not confined", *args, text=json.dumps(found))
    seen = run("docker", "top", GAME, "-eo", "uid,gid,supgid,pid,args").stdout
    seen = [line.split(None, 4) for line in seen.splitlines()[1:]]
    parts = {
        "gamescope": f"gamescope -b -W {width} -H {height} -r {rate} -- prismlauncher",
        "Prism": "prismlauncher",
    }
    for name, command in parts.items():
        lines = [x for x in seen if x[4].removeprefix("/usr/bin/") == command]
        if not lines:
            raise Failed(f"{name} is not running as it should: {command}")
        for user, group, groups, *_ in lines:
            if "0" in (user, group, *groups.split(",")):
                raise Failed(f"{name} runs as user {user}, group {group} and {groups}")
    log = run("docker", "logs", GAME)
    picked = re.search(r"selecting physical device '([^']*)'", log.stdout + log.stderr)
    if not picked or "NVIDIA" not in picked[1]:
        raise Failed(f"gamescope draws on {picked[1] if picked else 'nothing'}")
    stays_apart()
    # The game may reach only the confined PulseAudio (compose.yaml), so there
    # must be no other: neither inside Wolf nor in a container Wolf starts.
    names = run("docker", "ps", "-a", "--format", "{{.Names}}").stdout.split()
    # pid: without that column docker top cannot tell whose processes they are.
    inside = run("docker", "top", wolf, "-eo", "pid,args").stdout
    if "pulseaudio" in inside or "WolfPulseAudio" in names or "wolf-pulse" not in names:
        raise Failed("Wolf does not use the separate PulseAudio")


def play(wolf, app, nodes):
    """Have Wolf run the Minecraft app without a client, and look at it."""
    apps = [
        a["id"] for a in wolf_api(wolf, "apps")["apps"] if a["title"] == "Minecraft"
    ]
    if len(apps) != 1:
        raise Failed("Wolf does not list the Minecraft app once")
    width, height, rate = SIZE
    session = {
        "app_id": apps[0],
        "client_ip": "192.0.2.1",  # nobody's (RFC 5737), like the next one
        "rtsp_fake_ip": "192.0.2.1",
        "aes_key": "0" * 32,
        "aes_iv": "0",
        "video_width": width,
        "video_height": height,
        "video_refresh_rate": rate,
        "audio_channel_count": 2,
    }
    # Once only: Wolf cannot stop either of two sessions with the same id.
    given = wolf_api(wolf, "sessions/add", session)["session_id"]
    if given != SESSION:
        raise Failed(f"Wolf gave the test session the id {str(given)[:40]!r}")
    look(wolf, app, nodes)
    wolf_api(wolf, "sessions/stop", {"session_id": SESSION})
    wait_for(lambda: game() is None, 60, "the end of the game")


def own_wolf(up):
    """The id of the trial's Wolf container. Everything after goes by it: should
    it end and a player's Wolf take its name, that one is not asked anything."""

    def find():
        if up.poll() is not None:
            raise Failed("Wolf ended by itself")
        done = run("docker", "inspect", "wolf", check=False)
        return json.loads(done.stdout) if done.returncode == 0 else None

    [found] = wait_for(find, 120, "Wolf's container")
    if str(TRIAL) not in {m["Source"] for m in found["Mounts"]}:
        raise Deferred("another Wolf runs")
    return found["Id"]


def serves():
    """Whether Wolf answers Moonlight, as wolf-ready.sh asks it."""
    url = f"http://127.0.0.1:{PORTS['WOLF_HTTP_PORT']}/serverinfo"
    try:
        with urllib.request.urlopen(url, timeout=2) as reply:
            return reply.status == 200
    except OSError:
        return False


def stays_apart():
    """Failed if Wolf listens where players would reach it."""
    listening = run("ss", "-Hlntu").stdout
    for name, port in PORTS.items():
        if re.search(rf":{port + MOVED}\s", listening):
            raise Failed(f"Wolf ignores {name}: it can be reached during a trial")


def inspect_wolf(up, app, nodes):
    """Everything there is to check once Wolf runs."""
    wolf = own_wolf(up)
    wait_for(serves, 60, "Wolf's first answer")
    stays_apart()
    log = run("docker", "logs", wolf)
    for codec in ("h264", "h265"):
        used = re.findall(rf"Using {codec} encoder: (\w+)", log.stdout + log.stderr)
        if used[-1:] != ["nvcodec"]:
            raise Failed(f"Wolf encodes {codec} with {used[-1] if used else 'nothing'}")
    play(wolf, app, nodes)


def check_config(app, config):
    """Wolf may have rewritten its config (config: as it was) for a new version."""
    new = TRIAL / "cfg/config.toml"
    checked("Wolf's new config", "config", new, TRIAL, app)
    try:
        left = new.read_text()
    except OSError as e:  # Wolf is root in its container and may write it anew
        raise Failed(f"Wolf's new config cannot be read: {e}") from None
    before, after = (tomllib.loads(text) for text in (config, left))
    for key in ("hostname", "uuid", "paired_clients"):
        if before.get(key) != after.get(key):
            raise Failed(f"Wolf changes {key} in its config")
    listed = [
        {
            (p.get("id"), app.get("title"))
            for p in c.get("profiles", [])
            for app in p.get("apps", [])
        }
        for c in (before, after)
    ]
    if lost := listed[0] - listed[1]:
        raise Failed(f"Wolf drops {sorted(lost)} from its config")


def clean(patient=False):
    """Remove what a run leaves: its helpers and, if it was killed, a trial's
    containers, its data folder, in which Wolf's files are root's, and its GPU
    claim. patient: give a trial that was cut off the time to end."""
    helpers = run(
        "docker", "ps", "-aq", "--filter", f"label={HELPER[1]}"
    ).stdout.split()
    if helpers:
        run("docker", "rm", "-f", *helpers)
    form = ("--format", "{{.Repository}}:{{.Tag}}")
    left = run("docker", "image", "ls", *form, f"{APP}:candidate-*").stdout.split()
    drop(*(tag for tag in left if tag != CANDIDATE))  # this run's is still needed
    if TRIAL.exists():
        end = time.monotonic() + (PATIENCE if patient else 0)
        while not lock_is_free(STATE / "supervisor.lock"):
            if time.monotonic() >= end:
                raise Deferred("a trial has not ended yet")
            time.sleep(1)
        # A player's containers can be left, too, if their supervisor was killed.
        names = wolfs()
        if "wolf" in names:
            [found] = json.loads(run("docker", "inspect", "wolf").stdout)
            ours = str(TRIAL) in {m["Source"] for m in found["Mounts"]}
        else:
            ours = all(n in ("wolf-pulse", GAME) for n in names)
        if not ours:
            raise Deferred("Wolf's containers run without their supervisor")
        # Also without containers: this releases wolf-up.sh's claim and the miners'
        # cards.
        run(HERE / "wolf-down.sh", timeout=180)
        remove_folder()
    settle()


def claim():
    """Mark the GPUs as in use, in the host's way (~/.local/bin/gpu-unclaimed: the
    boot id, then how to release it): wolf-up.sh drops its own claim when it ends,
    and a container that a new Wolf names otherwise could then still hold the
    card. Kept until settle()."""
    CLAIM.parent.mkdir(parents=True, exist_ok=True)
    boot = read(Path("/proc/sys/kernel/random/boot_id"))
    write(CLAIM, f"{boot}\n~/wolf/update.py clean\n")


def settle():
    """Once no container is left that a trial may have started: forget which were
    there before it, and give the GPUs back."""
    if left := strangers():
        text = (
            "a test start left containers behind that it does not remove by itself,"
            f" because they may be somebody else's: {left}. Until then it starts no"
            " further test; and if that was since the host's last restart, the GPUs"
            " stay marked as in use for its other services until the cleanup below"
            " has succeeded. See `docker ps -a`:"
            " if they are not Wolf's, run `~/wolf/update.py disown`; if they are,"
            " remove them and run `~/wolf/update.py clean`."
        )
        # At once and from here, whoever asked: a trial that had failed anyway, the
        # unit's cleanup, the next day's run. Daily for as long as it lasts.
        alert("left", f"{WHO}: {text}", again=DAY)
        raise Left(text)
    INVENTORY.unlink(missing_ok=True)
    CLAIM.unlink(missing_ok=True)
    told = remembered(ALERTED)
    if told.pop("left", None):  # the next time is news again
        write(ALERTED, json.dumps(told))


def tidy(stopped):
    """After a trial that failed: remove what can be removed of it now. Returns the
    Left if containers stay that need a look."""
    try:
        if stopped:
            remove_folder()
            settle()
        else:
            clean()
    except Left as left:
        return left
    except (Failed, Deferred) as left:  # must not hide why the trial failed
        say(f"left for the next run to remove: {left}")
    return None


def container(one):
    """docker inspect of a container; None if it has ended and gone meanwhile."""
    done = run("docker", "inspect", one, check=False)
    if done.returncode == 0:
        return json.loads(done.stdout)[0]
    if "no such" in done.stderr.lower():
        return None
    raise Failed(f"docker inspect: {done.stderr.strip()[:300]}")


def remove_folder():
    """Whether a container still used it, which wolf-down.sh had not found."""
    strays = 0
    # wolf-down.sh knows games by name and label, which a new Wolf may change.
    for one in run("docker", "ps", "-aq").stdout.split():
        if not (found := container(one)):
            continue
        if any(Path(m["Source"]).is_relative_to(TRIAL) for m in found["Mounts"]):
            say(f"removing {found['Name']}, which the trial left")
            run("docker", "rm", "-f", "-v", found["Id"])
            strays += 1
    empty = (
        "--entrypoint",
        "find",
        wolf_image(),
        "/trial",
        "-mindepth",
        "1",
        "-delete",
    )
    run(
        *("docker", "run", "--rm", "--network", "none", *HELPER),
        *("-v", f"{TRIAL}:/trial", *empty),
    )
    TRIAL.rmdir()
    return strays > 0


# What an answer in another form than the known one raises; a failure of the trial
# like any other.
ODD = (LookupError, TypeError, AttributeError, ValueError)


def odd(e):
    return Failed(
        f"Wolf or Docker answers otherwise than known: {type(e).__name__} {e}"
    )


def trial(wolf, app):
    """A real start of these two images, apart from everything a player uses.
    Failed if anything is not right."""
    only_now()
    clean()
    # What wolf-up.sh and remove_folder() run in Wolf's image, but not in a trial.
    tools = ("--entrypoint", "sh", wolf, "-c", "ldconfig --version && find --version")
    run("docker", "run", "--rm", "--network", "none", *HELPER, *tools)
    config = CONFIG.read_text()
    if LIVE not in config:
        raise Failed(f"Wolf's config does not name {LIVE}")
    only_now()  # again: the steps above take a while, the ones below none
    # For settle(), also after this run has been cut off: what was there before.
    write(INVENTORY, json.dumps(listed()))
    shared = TRIAL / "run"  # what systemd's RuntimeDirectory is to wolf.service
    for folder in (TRIAL, TRIAL / "cfg", shared):
        folder.mkdir()
    write(TRIAL / "cfg/config.toml", config.replace(LIVE, app))
    with open(UPDATE / "trial.log", "w+") as log:
        env = {
            **os.environ,
            **{name: str(port) for name, port in PORTS.items()},
            "WOLF_GPU_UUID": card(),
            "WOLF_TRIAL": "1",
            "WOLF_DATA": str(TRIAL),
            "WOLF_IMAGE": wolf,
            "WOLF_APP_IMAGE": app,
            "WOLF_TOOL_IMAGE": wolf_image(),  # for what outlives the trial
            "RUNTIME_DIRECTORY": str(shared),
        }
        claim()  # after the last only_now(), which this would stop
        up = subprocess.Popen(
            # TERM if this program is killed: wolf-up.sh then stops everything.
            ["setpriv", "--pdeathsig", "TERM", HERE / "wolf-up.sh"],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=log,
        )
        try:
            wait_for_wolf(up, shared / "compose-started", log)
            inspect_wolf(up, app, read(shared / "devices").split())
            check_config(app, config)
        except BaseException as e:
            left = tidy(end(up) in (0, *NOT_STARTED))
            failed = odd(e) if isinstance(e, ODD) else e
            if left and isinstance(failed, Failed):
                # No verdict on a version while that lasts, of which the owner has
                # heard: its test cannot be compared with any other.
                say(f"the trial had failed: {failed}")
                raise left from None
            if failed is not e:
                raise failed from None
            raise
        if up.poll() is not None or end(up) != 0:
            if left := tidy(False):
                raise left
            raise Failed("Wolf ended by itself, or did not stop cleanly")
    problem = None
    try:
        check_config(app, config)  # Wolf may write it when it ends, too
    except ODD as e:
        problem = odd(e)
    except Failed as e:
        problem = e
    # Not clean(): wolf-up.sh has ended well, and a player may already have come.
    if remove_folder() and not problem:
        problem = Failed(
            "Wolf leaves a container behind that wolf-down.sh does not find"
        )
    # One without the trial's folder is not removed: it may be somebody else's. The
    # GPUs stay claimed then.
    settle()
    if problem:
        raise problem


def listed():
    """Every container, running or not: {id: its compose project, or ""}."""
    form = '{{.ID}} {{.Label "com.docker.compose.project"}}'
    lines = run("docker", "ps", "-a", "--format", form).stdout.splitlines()
    return {x.split()[0]: " ".join(x.split()[1:]) for x in lines if x.strip()}


def strangers():
    """Names of the containers that have come since INVENTORY and that nobody is
    known to have started: not a compose project that was there before, and not a
    player's Wolf (what those leave of a trial, wolf-down.sh removes)."""
    if not INVENTORY.exists():
        return ""
    before, names = remembered(INVENTORY), []
    projects = {*before.values()} - {"", "wolf"}
    for one, project in listed().items():
        if one in before or project in projects:
            continue
        if not (found := container(one)):
            continue
        name = found["Name"].removeprefix("/")
        labels = found["Config"].get("Labels") or {}
        helper = labels.get("wangcraft.wolf") == "helper"  # of a player's wolf-up.sh
        if name not in wolfs() and not helper:
            names.append(name)
    return ", ".join(sorted(names))


# wolf-up.sh's exit statuses for "another Wolf runs" and "the LLM holds the GPUs":
# it has started nothing then, and does not hold the supervisor lock.
NOT_STARTED = (75, 76)


def wait_for_wolf(up, started, log):
    end = time.monotonic() + 1800  # it may have to rebuild the driver volume
    while not started.exists() and up.poll() is None:
        if time.monotonic() >= end:
            raise Failed("Wolf did not start within 30 minutes")
        time.sleep(1)
    if up.poll() is not None:
        log.seek(0)
        said = [x for x in log.read().splitlines() if x.strip()] or ["no message"]
        why = f"Wolf did not start: {said[-1][:300]}"
        raise (Deferred if up.returncode in NOT_STARTED else Failed)(why)


def end(up):
    """Have wolf-up.sh stop Wolf and the game; its exit status is 0 if nothing
    is left of them."""
    up.terminate()
    try:
        return up.wait(300)
    except subprocess.TimeoutExpired:
        up.kill()
        return up.wait()


# --- the updates


def prove(what, name, key, test, new, old, again=None):
    """Test a new version; if it fails, find out whether that is its fault, by
    the same test of what is in use, and then of the new one again."""
    try:
        test(*new)
        return
    except Left:  # no verdict on any version
        raise
    except Failed as e:
        why = e
    try:
        test(*old)
    except Left:
        raise
    except Failed as e:
        raise Failed(
            f"its test fails for {name} and for the version in use alike, so it"
            " cannot tell whether the new version is at fault: the test or the host"
            f" may be (new: {why}; in use: {e})"
        ) from None
    except Deferred:
        raise Deferred(
            f"{name} failed its test ({why}); whether that is its fault is not"
            " known yet"
        ) from None
    try:
        test(*new)
    except Left:
        raise
    except Failed as e:
        text = (
            f"{name} failed its test twice, while the version then in use passed"
            " it, and was not put in use."
        )
        reject(what, key, text, f"first {why}; then {e}", again)
    say(f"{name} passed at the second try; at the first: {why}")


def reject(what, key, text, reason, again):
    """Not to be tried again, or only after that many seconds. text: what happened,
    for the owner."""
    until = time.time() + again if again else None
    retry = (
        f"It is not tried again before {day(until)}."
        if again
        else "This version is not tried again, a later one is (to try it anyway:"
        f" `~/wolf/update.py resume {what}`)."
    )
    # With the date: the message can come late, and again as a reminder.
    text = (
        f"{WHO}: on {day(time.time())} {text} There is nothing for you to do."
        f" {retry} Reason: {reason}"
    )
    write(BAD, json.dumps({**remembered(BAD), f"{what} {key}": [until, text]}))
    raise Rejected(text, until)


def forgive(name):
    """It has passed after all: what was to be told about its rejection is not."""
    for file in (BAD, ALERTED):
        kept = remembered(file)
        if kept.pop(name, None) is not None:
            write(file, json.dumps(kept))


def shun(base, text, until):
    """Leave a new base image alone for a while: the one in use is updated again."""
    write(BAD, json.dumps({**remembered(BAD), f"app base {base}": [until, text]}))


def is_bad(what, key):
    until, _ = remembered(BAD).get(f"{what} {key}", (0, ""))
    if until is not None and time.time() >= until:
        return False
    tell_rejected(f"{what} {key}")
    return True


def tell_rejected(name):
    """Once if the version is out for good, now and then if it is tried again."""
    until, text = remembered(BAD)[name]
    if text:
        alert(name, text, again=REFRESH if until else None)


def held(what):
    return (UPDATE / f"hold-{what}").exists()


def update_app(force):
    if not CONFIG.exists():
        return  # before the first start there is nothing to test it with
    now = time.time()
    if not (plan := app_plan(now, force)):
        return
    base, new_base, noted, prism, installed, key, reason = plan
    if is_bad("app", key):
        return
    only_now()
    say(f"building the app image: {reason}")
    context = STATE / "empty-context"
    context.mkdir(exist_ok=True)
    try:
        try:
            run(
                *("docker", "build", "-q", "-t", CANDIDATE),
                *("--build-arg", f"BASE={base}", "--build-arg", f"PRISM={prism}"),
                *("--build-arg", f"REFRESH={now:.0f}"),
                *("--label", f"wangcraft.dockerfile={dockerfile_sum()}"),
                *("--label", f"wangcraft.base={base}"),
                *("--label", f"wangcraft.default-base={noted}"),
                *("-f", HERE / "prismlauncher.Dockerfile", context),
                timeout=3600,
            )
        except Failed as e:  # the network, or one of the Dockerfile's checks
            text = "a new game image could not be built, so the one in use stayed."
            reject("app", key, text, e, 2 * DAY)
        # The packages behind the same key change, so a failure is worth a new
        # try after a while.
        name = f"the game image with Prism Launcher {prism}"
        new, old = (CANDIDATE, prism), (LIVE, installed)
        prove("app", name, key, offline_test, new, old, again=REFRESH)
        new, old = (wolf_image(), CANDIDATE), (wolf_image(), LIVE)
        prove("app", name, key, trial, new, old, again=REFRESH)
        oldest = image(PREVIOUS)
        run("docker", "tag", LIVE, PREVIOUS)
        run("docker", "tag", CANDIDATE, LIVE)
        note(f"app image: Prism {prism} ({reason})")
        for told in (f"app {key}", f"app base {base}"):
            forgive(told)
        if oldest:  # the update is done: a failure here is none of it
            discard(oldest["Id"])
    except Rejected as e:
        if new_base:
            shun(base, "", e.until)  # the owner hears of it already
        raise
    finally:
        drop(CANDIDATE)


def update_wolf():
    if not CONFIG.exists() or not image(LIVE):
        return  # before the first start there is nothing to test it with
    if not (plan := wolf_plan(time.time())):
        return
    new, tag = plan
    old = wolf_image()
    say(f"trying Wolf {tag}")
    prove("wolf", f"Wolf {tag}", new, trial, (new, LIVE), (old, LIVE))
    write(CONFIG_KEPT, CONFIG.read_text())  # the new Wolf may rewrite it
    write(WOLF_PREVIOUS, old + "\n")
    write(WOLF_IMAGE, new + "\n")
    note(f"Wolf {tag}")


# --- commands


def update(force):
    for name in remembered(BAD).keys() - remembered(ALERTED).keys():
        tell_rejected(name)  # what could not be sent then
    clean()
    only_now()
    later, wrong = [], []
    for what, step in (("app", lambda: update_app(force)), ("wolf", update_wolf)):
        if held(what):
            say(f"{what}: held (update.py resume {what})")
            continue
        try:
            step()
        except Deferred as e:
            later.append(f"{what}: {e}")
        except Left:
            wrong.append(what)  # settle() has told the owner
        except Failed as e:
            wrong.append(what)
            bad = [n for n, (_, text) in remembered(BAD).items() if text == str(e)]
            if bad:
                tell_rejected(bad[-1])
            else:
                did = f"it could not update {THING[what]} today."
                alert(what, trouble(did, e), again=REFRESH)
    retire()
    if later and not wrong:
        raise Deferred("; ".join(later))
    for text in later:  # the failure of the other one counts
        say(f"not now: {text}")
    return wrong


def status():
    for name, ref in (("used", LIVE), ("before", PREVIOUS)):
        if info := image(ref):
            print(f"app, {name}: Prism {prism_in(ref)}, built {info['Created'][:10]}")
    print(f"wolf, used: {wolf_image()}")
    print(f"wolf, before: {read(WOLF_PREVIOUS) or 'none'}")
    for what in ("app", "wolf"):
        if held(what):
            print(f"{what}: held until: update.py resume {what}")
    print(f"last complete run: {read(COMPLETE) or 'never'}")
    print("\n".join(read(UPDATE / "history.log").splitlines()[-5:]))


def rollback(what):
    """Swap the version in use with the one before. Used from the next launch
    (app) or the next start of Wolf (wolf)."""
    old = image(PREVIOUS) if what == "app" else read(WOLF_PREVIOUS)
    if not old:
        raise Failed(f"there is no version before this one of: {what}")
    write(UPDATE / f"hold-{what}", "")  # first, or the next run would undo it
    if what == "app":
        now = image(LIVE)
        run("docker", "tag", PREVIOUS, LIVE)
        run("docker", "tag", now["Id"], PREVIOUS)
    else:
        now = wolf_image()
        write(WOLF_IMAGE, pinned(old, WOLF_REPO) + "\n")
        write(WOLF_PREVIOUS, now + "\n")
        say(
            f"if it does not start with its config now, the one before is {CONFIG_KEPT}"
        )
    note(f"{what}: went back by hand; held until: update.py resume {what}")


def cut_off(number, _):
    raise SystemExit(128 + number)


def warn_if_stale(why):
    if COMPLETE.exists() and time.time() - COMPLETE.stat().st_mtime >= STALE:
        days = STALE // DAY
        text = (
            f"{WHO}: it has not completed a full check for {days} days, so it cannot"
            " say that everything streaming uses is up to date. Why not, the last"
            f" time: {why}. If that is nothing you expect, such as a game or a job on"
            f" the card at every run, have it looked at ({LOOK})."
        )
        alert("stale", text, again=STALE)


def scheduled(force):
    """The timer's run: 0 done or not now, 1 something is wrong."""
    today = f"{datetime.now().astimezone():%Y-%m-%d %H:%M %Z}"
    if not COMPLETE.exists():
        write(COMPLETE, "never")
    try:
        wrong = update(force)
    except Deferred as e:
        say(f"not now: {e}")
        warn_if_stale(e)
        return 0
    except Left:
        return 1  # settle() has told the owner
    except Failed as e:
        alert("run", trouble("it could not complete its run today.", e), again=REFRESH)
        return 1
    except Exception as e:
        text = (
            f"{WHO}: it stopped with an error it has no answer to"
            f" ({type(e).__name__}: {e}). {SAFE} Have it looked at ({LOOK})."
        )
        alert("broken", text, again=REFRESH)
        raise
    if wrong:
        return 1
    write(COMPLETE, today)
    return 0


def main(argv):
    os.umask(0o077)
    UPDATE.mkdir(parents=True, exist_ok=True)
    command, *rest = argv[1:] or ["daily"]
    known = {"daily": 0, "now": 0, "status": 0, "clean": 0, "disown": 0}
    known |= {"rollback": 1, "resume": 1}
    if known.get(command) != len(rest) or (rest and rest[0] not in ("app", "wolf")):
        print(__doc__, file=sys.stderr)
        return 64
    if command == "status":
        status()
        return 0
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, cut_off)
    with open(UPDATE / "lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            say("another update is running")
            return 75
        if command == "clean":
            try:
                clean(patient=True)
            except Deferred as e:
                say(f"left for the next run to remove: {e}")
            finally:
                warn_if_stale("see journalctl --user -u wolf-update")
        elif command == "rollback":
            rollback(rest[0])
        elif command == "resume":
            (UPDATE / f"hold-{rest[0]}").unlink(missing_ok=True)
            for file in (BAD, ALERTED):  # both, so that a new failure is told
                kept = remembered(file).items()
                kept = {k: v for k, v in kept if not k.startswith(rest[0])}
                write(file, json.dumps(kept))
        elif command == "disown":
            INVENTORY.unlink(missing_ok=True)
            clean()  # and with that the GPU claim
        else:
            return scheduled(command == "now")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (Failed, Deferred) as error:
        say(error)
        sys.exit(1)
