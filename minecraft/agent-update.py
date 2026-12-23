#!/usr/bin/env python3
"""~/minecraft/agent-update.py: minecraft/agent-update.py in the WangCraft
repository. Run by ~/minecraft/update.sh after a good update of the server.

Keeps the playit agent, the tunnel that friends join through, on the newest
release that has passed a test here, and looks every week whether the server's
public address answers.

  agent-update.py            the weekly look
  agent-update.py settle     only step 1 of it (update.sh, at its start)
  agent-update.py status     which agent runs, the one before, what is rejected
  agent-update.py back       put the agent before back; the one that is left is
                             not tried again
  agent-update.py allow X.Y.Z    let a rejected version be tried again

The weekly look, in this order:
  1. The agent that ./.env names (MC_PLAYIT_IMAGE; without that line
     compose.yaml's) is the one that runs: `compose up -d --no-deps playit`.
  2. The public address (MC_ADDRESS in ./.env) must answer, asked from inside
     the server's container through the tunnel. If it does not although the
     server is healthy: an agent that was put in during the last four weeks is
     taken out again; otherwise the owner hears it.
  3. A newer release: tags vX.Y.Z of playit-cloud/playit-agent that are neither
     drafts nor pre-releases; the highest one above what runs that was not
     rejected here. It must be MIN_AGE old, and so must its image (a tag can be
     pushed again). A younger one means: nothing this week, never an older one
     in its place.
  4. A dry look at the new image: started with compose.yaml's entrypoint and
     --help, without network, secret, capabilities or a writable root, it must
     know every option compose.yaml passes.
  5. The trial: the new image by digest, named only in this one command's
     environment, so ./.env still names the agent that has passed. The address
     must answer, and still answer STAYS later from the same container without
     a restart. Only then does the line in ./.env change, and the owner gets
     one short message. If it does not pass, or the run is cut off, the agent
     of ./.env comes back; if the address answers with that one, the new
     version is rejected.

The address is asked first, and Docker's word on the server only when it does
not answer: a failure to answer is held against an agent only while the server
itself is healthy, and an answer counts in any case, because it came through
the tunnel.

Every change of ./.env is noted before it is made (agent.json, "pending") and
is either finished or undone: a run that is cut off leaves the note, and the
next `settle` or weekly look puts the line back as it was. What is decided
(an agent put in, a version rejected) is written in one step together with the
message about it, which is then sent; one that does not get out is sent by the
next weekly look, with its day.

Exit status of the weekly look: 0 done, or nothing to do, or not this week;
3 the server stopped answering as healthy (or the address could not be asked),
so nothing was judged; 4 something is wrong with the tunnel and the owner has
been told; 5 the same, and the message did not get out; 6 a change of ./.env
or of the agent was left unfinished and could not be undone (the next run
tries again); 75 another agent-update.py is at work. `settle` ends with 0, 1,
6 or 75.
State: ~/.local/state/minecraft/agent.json and agent.log.
"""

import contextlib
import fcntl
import http.client
import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.request
from datetime import datetime
from pathlib import Path

HOME = Path.home()
HERE = HOME / "minecraft"
COMPOSE = ("docker", "compose", "-p", "minecraft", "-f", HERE / "compose.yaml")
ENV = HERE / ".env"
STATE = Path(os.environ.get("XDG_STATE_HOME") or HOME / ".local/state") / "minecraft"
NOTED = STATE / "agent.json"
LOG = STATE / "agent.log"
ALERT = HOME / ".local/bin/host-alert"
RELEASES = (
    "https://api.github.com/repos/playit-cloud/playit-agent/releases?per_page=100"
)
IMAGE = "ghcr.io/playit-cloud/playit-agent"
AGENT = "minecraft-update/1"  # names the program, nothing of the host or its owner
KEY = "MC_PLAYIT_IMAGE"
SERVER, SERVICE, CONTAINER = "minecraft", "playit", "minecraft-playit"
DRY = "minecraft-playit-dry"  # the container of the dry look
SELF = "~/minecraft/agent-update.py"
DAY = 86400
MIN_AGE = 3 * DAY
RECENT = 28 * DAY  # an agent put in that lately is taken out if the address fails
SILENT = 28 * DAY  # without a complete look at the releases, until the owner hears
WAIT = 180  # seconds for the address to answer after the agent has started
STAYS = 180  # seconds it must go on answering
WHO = "Minecraft server's weekly update"
LOOK = "journalctl --user -u minecraft-update"


class NotNow(Exception):
    """Something outside gave no answer; the next run asks again."""


class ServerDown(Exception):
    """The server does not answer as healthy: nothing about the tunnel can be told."""


def say(text):
    print(f"agent-update: {text}", flush=True)


def log(text):
    say(text)
    STATE.mkdir(parents=True, exist_ok=True)
    with open(LOG, "a") as f:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M %Z')} {text}\n")


def run(*argv, timeout=60, env=None):
    """A finished process with its output as text, whatever its exit status."""
    try:
        return subprocess.run(
            [str(a) for a in argv],
            timeout=timeout,
            text=True,
            errors="replace",
            capture_output=True,
            check=False,
            env=env,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise NotNow(f"{argv[0]} {argv[1]}: {e}") from None


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": AGENT})
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return json.load(reply)
    except (OSError, ValueError, http.client.HTTPException) as e:
        raise NotNow(f"{url.split('?')[0]}: {e}") from None


def clock():
    return f"checked at {time.strftime('%-I:%M %p %Z')}"


def send(text):
    """Whether the message got out. On a host without host-alert the log is all
    there is, and that counts."""
    if not ALERT.exists():
        return True
    try:
        return run(ALERT, "minecraft", f"{WHO}: {text}", timeout=30).returncode == 0
    except NotNow:
        return False


def noted():
    try:
        found = json.loads(NOTED.read_text())
    except (OSError, ValueError):
        return {}
    return found if isinstance(found, dict) else {}


def note(found):
    STATE.mkdir(parents=True, exist_ok=True)
    fresh = NOTED.with_name(f".{NOTED.name}.new")
    fresh.write_text(json.dumps(found, indent=1) + "\n")
    os.replace(fresh, NOTED)


def flush(found):
    """Send the messages that are noted as not sent yet; whether all got out."""
    today, left = time.strftime("%Y-%m-%d"), []
    for message in found.get("unsent") or []:
        day, text = message.get("day"), message.get("text", "")
        if not send(text if day == today else f"on {day}: {text}"):
            left.append(message)
    if left != (found.get("unsent") or []):
        found["unsent"] = left
        note(found)
    return not left


def decide(found, text, wrong=False):
    """Write what was decided, the end of a pending change and the message about
    it in one step, then send the message. The exit status: 0, or for
    something wrong 4 if the owner has been told and 5 if not."""
    say(text)
    found.pop("pending", None)
    unsent = [
        *(found.get("unsent") or []),
        {"day": time.strftime("%Y-%m-%d"), "text": text},
    ]
    found["unsent"] = unsent
    note(found)
    told = flush(found)
    return (4 if told else 5) if wrong else 0


def begin(found):
    """Note that ./.env is about to change, with its line as it is."""
    found["pending"] = {"line": setting(KEY)}
    note(found)


def settle():
    """Undo what a run that was cut off left half done, make the agent that
    ./.env names run, and give the notes. An agent that does not run is
    started only after such a run, which may have left it stopped: one that
    was stopped on purpose stays stopped."""
    found = noted()
    unfinished = "pending" in found
    if unfinished:
        line = (found["pending"] or {}).get("line")
        if setting(KEY) != line:
            set_line(line)
    if unfinished or agent()["running"] == "true":
        up()
    if unfinished:
        stays()  # only an agent that stays up finishes it
        del found["pending"]
        note(found)
        log("the agent and ./.env are as before a change that was not finished")
    return found


def stays():
    """The agent that was just started stays up: Docker starts a container
    whose program ends at once, too, and then starts it again and again.
    NotNow otherwise."""
    first = agent()
    time.sleep(5)
    last = agent()
    same = (first["id"], first["restarts"]) == (last["id"], last["restarts"])
    if not same or first["running"] != "true" or last["running"] != "true":
        raise NotNow(
            f"the agent {last['image'][:80]} does not stay up (mc-stack logs {SERVICE})"
        )


# --- ./.env


def setting(key):
    """The value of KEY in ./.env, or None."""
    try:
        lines = ENV.read_text().splitlines()
    except OSError:
        return None
    for line in lines:
        if line.startswith(f"{key}="):
            return line.partition("=")[2].strip().strip("\"'") or None
    return None


def set_line(value):
    """Make ./.env say MC_PLAYIT_IMAGE=value (None: no such line). Every other
    byte stays; the file is replaced in one step."""
    text = ENV.read_text()
    lines = [x for x in text.splitlines(keepends=True) if not x.startswith(f"{KEY}=")]
    if value is not None:
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        lines.append(f"{KEY}={value}\n")
    # A name that .gitignore covers (*.env): the copy holds host-only values.
    fresh = ENV.with_name(".new.env")
    try:
        handle = os.open(fresh, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(handle, "w") as f:
            f.write("".join(lines))
            f.flush()
            os.fsync(f.fileno())
        os.chmod(fresh, ENV.stat().st_mode & 0o777)
        os.replace(fresh, ENV)
    finally:
        fresh.unlink(missing_ok=True)


# --- what runs


def server_ok():
    """Whether Docker calls the server running and healthy. No answer is a no:
    nothing is held against an agent then."""
    form = "{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}"
    try:
        done = run("docker", "inspect", "-f", form, SERVER, timeout=25)
    except NotNow:
        return False
    return done.returncode == 0 and done.stdout.strip() == "running healthy"


def agent():
    """The agent's container: its id, the image it was made from, its restarts,
    Docker's state of it, and whether it runs ("true" only for the state
    "running": one that Docker is restarting again and again does not run,
    though Docker's flag Running says so)."""
    form = "{{.Id}} {{.Config.Image}} {{.RestartCount}} {{.State.Status}}"
    done = run("docker", "inspect", "-f", form, CONTAINER, timeout=25)
    parts = done.stdout.split()
    if done.returncode != 0 or len(parts) != 4:
        raise NotNow(f"docker inspect {CONTAINER}: {done.stderr.strip()[-200:]}")
    return {
        "id": parts[0],
        "image": parts[1],
        "restarts": parts[2],
        "status": parts[3],
        "running": "true" if parts[3] == "running" else "false",
    }


def version_of(ref):
    """(2, 1, 0) for ...playit-agent:2.1.0@sha256:...; None if it has no such tag."""
    hit = re.search(r":(\d+)\.(\d+)\.(\d+)(?:@|$)", ref or "")
    return tuple(int(n) for n in hit.groups()) if hit else None


def dotted(version):
    return ".".join(str(n) for n in version)


def answers():
    """Whether the public address reaches the server, asked from inside the
    server's container (its only way out is the internet, so through the
    tunnel). None if the question could not be asked."""
    host, _, port = (setting("MC_ADDRESS") or "").partition(":")
    argv = ["docker", "exec", SERVER, "mc-monitor", "status", "--host", host]
    argv += ["--port", port] if port else []
    try:
        done = run(*argv, "--timeout", "10s", timeout=40)
    except NotNow:
        return None
    if done.returncode == 0:
        return True
    # mc-monitor's own "no" is status 1 ("failed to ping ..."). Anything else
    # (Docker could not run the question, the client was killed) is no answer.
    said = done.stdout + done.stderr
    if (
        done.returncode != 1
        or "Error response from daemon" in said
        or "OCI runtime" in said
    ):
        return None
    return False


def wait_for_answer(seconds):
    """Whether the address answers within that time. ServerDown, which means
    no verdict, if the server itself stops answering as healthy meanwhile, or
    if the question could not be asked a single time."""
    end = time.monotonic() + seconds
    asked = False
    while True:
        answer = answers()
        if answer:
            return True
        asked = asked or answer is not None
        if not server_ok():
            raise ServerDown("" if asked else "the public address could not be asked")
        if time.monotonic() >= end:
            if not asked:
                raise ServerDown("the public address could not be asked")
            return False
        time.sleep(10)


def runs(ref):
    """The agent that runs must be that one: an answer of the address counts
    for or against an agent only if it was that agent's. NotNow otherwise (a
    `mc-stack up -d` by hand at that moment can have started another)."""
    now = agent()
    if now["image"] != ref or now["running"] != "true":
        raise NotNow(f"another agent was started meanwhile: {now['image'][:80]}")


def up(ref=None):
    """Recreate the agent if it is not the one that ./.env names (or ref, for a
    trial). Never anything else: --no-deps."""
    env = {k: v for k, v in os.environ.items() if k != KEY}  # ./.env decides
    if ref:
        env[KEY] = ref
    done = run(*COMPOSE, "up", "-d", "--no-deps", SERVICE, timeout=300, env=env)
    if done.returncode != 0:
        raise NotNow(f"docker compose up {SERVICE}: {done.stderr.strip()[-300:]}")


# --- a newer release


def stamp(text):
    """Seconds since 1970 for 2026-12-16T00:01:30.123456789Z and the like."""
    hit = re.fullmatch(
        r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)",
        str(text).strip(),
    )
    if not hit:
        raise NotNow(f"not a time: {str(text)[:40]!r}")
    return datetime.fromisoformat(hit[1] + hit[2].replace("Z", "+00:00")).timestamp()


def newest(running, rejected, now):
    """The version to try (a tuple), or None. NotNow if the releases cannot be
    read completely: the list must contain the version that runs."""
    listed = fetch(RELEASES)
    if not isinstance(listed, list):
        raise NotNow("GitHub's list of releases has another form than known")
    found = {}
    for release in listed:
        if (
            not isinstance(release, dict)
            or release.get("draft")
            or release.get("prerelease")
        ):
            continue
        hit = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", str(release.get("tag_name")))
        if hit:
            found[tuple(int(n) for n in hit.groups())] = stamp(
                release.get("published_at")
            )
    if running not in found:
        raise NotNow(
            f"GitHub's list of releases does not have {dotted(running)}, which runs"
        )
    newer = sorted(
        (v for v in found if v > running and dotted(v) not in rejected), reverse=True
    )
    if not newer:
        return None
    if now - found[newer[0]] < MIN_AGE:
        say(f"{dotted(newer[0])} is out, but not old enough yet")
        return None
    return newer[0]


def image_for(version, now):
    """The version's image by digest, pulled. NotNow if it is not there yet or
    was built less than MIN_AGE ago."""
    tag = f"{IMAGE}:{dotted(version)}"
    done = run(
        "docker",
        "buildx",
        "imagetools",
        "inspect",
        tag,
        "--format",
        "{{json .Manifest}}",
    )
    try:
        digest = json.loads(done.stdout)["digest"] if done.returncode == 0 else ""
    except (ValueError, KeyError, TypeError):
        digest = ""
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", str(digest)):
        raise NotNow(f"no image {tag} yet")
    ref = f"{tag}@{digest}"
    if run("docker", "pull", "-q", ref, timeout=900).returncode != 0:
        raise NotNow(f"cannot pull {ref}")
    made = run("docker", "image", "inspect", "-f", "{{.Created}}", ref)
    if made.returncode != 0 or now - stamp(made.stdout) < MIN_AGE:
        raise NotNow(f"the image of {dotted(version)} is not old enough yet")
    return ref


def dry(ref):
    """What keeps the image from being started as compose.yaml starts the agent,
    in words for the owner, or None. NotNow if that could not be found out
    (Docker's own failure is no verdict on the image)."""
    done = run(*COMPOSE, "config", "--format", "json")
    try:
        service = json.loads(done.stdout)["services"][SERVICE]
        entry, command, user = (
            service["entrypoint"],
            service["command"],
            service["user"],
        )
        assert (
            done.returncode == 0
            and isinstance(entry, list)
            and isinstance(command, list)
        )
    except (ValueError, KeyError, TypeError, AssertionError):
        raise NotNow("compose.yaml does not say how the agent is started") from None
    options = [str(c).partition("=")[0] for c in command if str(c).startswith("--")]
    limits = ("--network", "none", "--read-only", "--cap-drop", "ALL")
    limits += (
        "--security-opt",
        "no-new-privileges",
        "--memory",
        "256m",
        "--pids-limit",
        "64",
    )
    run("docker", "rm", "-f", DRY)  # one that an earlier look left, if any
    try:
        shown = run(
            *("docker", "run", "--rm", "--name", DRY, *limits, "--user", user),
            *("--entrypoint", entry[0], ref, *entry[1:], "--help"),
            timeout=120,
        )
    except NotNow:
        with contextlib.suppress(NotNow):
            run("docker", "rm", "-f", DRY)
        raise
    if (
        shown.returncode == 125 or shown.returncode < 0
    ):  # Docker's failure, or its client killed
        raise NotNow(f"docker run: {shown.stderr.strip()[-200:]}")
    if shown.returncode != 0:
        return (
            "it does not start the way this setup starts it (asked for its options,"
            f" it ended with status {shown.returncode})"
        )
    text = shown.stdout + shown.stderr
    missing = [
        o for o in options if not re.search(rf"(?<![\w-]){re.escape(o)}(?![\w-])", text)
    ]
    if missing:
        return f"it does not know {', '.join(missing)}, which this setup starts it with"
    return None


def trial(ref):
    """None if the address answers with that image and goes on answering from
    the same container; else why not, in words for the owner."""
    try:
        up(ref)
    except NotNow as e:
        return f"it could not be started ({e})"
    first = agent()
    if first["image"] != ref:
        return "another agent was started in its place"
    if not wait_for_answer(WAIT):
        return f"the public address did not answer within {WAIT // 60} minutes"
    end = time.monotonic() + STAYS
    while time.monotonic() < end:
        time.sleep(10)
    if not wait_for_answer(30):
        return f"the public address stopped answering within {STAYS // 60} minutes"
    last = agent()
    same = (last["id"], last["image"]) == (first["id"], first["image"])
    if not same or last["restarts"] != "0" or last["running"] != "true":
        return "its container restarted or was replaced during the trial"
    return None


def reject(found, version, ref, why):
    found.setdefault("rejected", {})[dotted(version)] = {
        "image": ref,
        "day": time.strftime("%Y-%m-%d"),
        "why": why,
    }


# --- the commands


def unanswered(found, now, why):
    """No complete look at the releases this time: say so once that has gone on
    for SILENT, and again every SILENT."""
    say(f"not this week: {why}")
    since = found.setdefault("unanswered_since", now)
    if now - max(since, found.get("reminded") or 0) < SILENT:
        note(found)
        return 0
    found["reminded"] = now
    return decide(
        found,
        "for four weeks it has not been able to look for a newer playit agent (the"
        " tunnel your friends join through), so that one is not being kept up to"
        f" date. The tunnel itself is not affected. The last reason: {why}. It needs"
        f" a look when convenient: {LOOK}",
    )


def looked(found, now):
    """A complete look at the releases: the count towards the reminder ends."""
    found["looked"] = now
    found.pop("unanswered_since", None)
    found.pop("reminded", None)
    note(found)


def address_fails(found, now):
    """The address does not answer although the server is healthy."""
    adopted, before = found.get("adopted") or {}, found.get("previous")
    if before and now - adopted.get("time", 0) < RECENT:
        left = agent()["image"]
        begin(found)
        try:
            set_line(before)
            up()
            answered = wait_for_answer(WAIT)
            if answered:
                runs(before)
        except BaseException:
            with contextlib.suppress(NotNow):
                settle()
            raise
        if answered:
            version = version_of(left)
            if version:
                reject(found, version, left, "the address stopped answering")
            found["previous"], found["adopted"] = None, None
            log(f"back to {before}: the address did not answer with {left}")
            name = dotted(version) if version else "the newer one"
            return decide(
                found,
                "the public address stopped answering with the playit agent that was"
                f" put in on {adopted.get('day')} ({name}), so the one before is back,"
                f" and the address answers again ({clock()}). Nothing to do: that"
                " version is not tried again.",
                wrong=True,
            )
        found = settle()  # the agent that was put in, as before this look
        if wait_for_answer(WAIT):
            return decide(
                found,
                "the server's public address did not answer for some minutes, with the"
                " playit agent that runs and with the one before it, and answers again"
                f" now ({clock()}). Nothing to do unless friends say that they cannot"
                " join.",
                wrong=True,
            )
    return decide(
        found,
        f"the server's public address does not answer ({clock()}), although the server"
        " itself runs and is healthy, so friends probably cannot join. Try joining"
        " from your own game: if you get in, nothing is to do. Otherwise it is the"
        " tunnel (playit) and needs a look: mc-stack logs playit.",
        wrong=True,
    )


def weekly(now):
    if not setting("MC_ADDRESS"):
        say(
            "no MC_ADDRESS in ./.env: the tunnel is not checked and the agent not updated"
        )
        return 0
    try:
        found = settle()
        flush(found)
        # Stopped by somebody: left alone. One that Docker keeps restarting is
        # not that: the look at the address below deals with it.
        if agent()["status"] not in ("running", "restarting"):
            if found.get("stopped"):
                say("the playit agent is still stopped: left alone, nothing checked")
                return 0
            found["stopped"] = True
            return decide(
                found,
                "the playit agent, the tunnel your friends join through, is stopped,"
                " so friends cannot join. It was left alone, and nothing about it was"
                " checked or updated. If you stopped it yourself, nothing is to do; to"
                " start it: mc-stack up -d playit.",
            )
        if found.pop("stopped", None):
            note(found)
        if not wait_for_answer(WAIT):
            return address_fails(found, now)
        running = agent()["image"]
        version = version_of(running)
        if version is None:
            return unanswered(
                found, now, f"the agent's image, {running[:80]}, names no version"
            )
        try:
            new = newest(version, found.get("rejected") or {}, now)
        except NotNow as e:
            return unanswered(found, now, str(e))
        if new is None:
            looked(found, now)
            return 0
        try:
            ref = image_for(new, now)
            problem = dry(ref)
        except NotNow as e:
            return unanswered(found, now, str(e))
        looked(found, now)
        if problem:
            reject(found, new, ref, problem)
            log(f"{dotted(new)} is not tried: {problem}")
            return decide(
                found,
                f"a newer playit agent ({dotted(new)}; the tunnel your friends join"
                f" through) is out, but {problem}. It was not tried, and the one that"
                " runs stays. Friends are not affected. It needs a hand when"
                " convenient: ~/minecraft/README.md, Updates, The playit agent.",
            )
        return swap(found, now, running, version, new, ref)
    except ServerDown:
        return 3


def swap(found, now, running, version, new, ref):
    old, fresh = dotted(version), dotted(new)
    log(f"trying {ref}")
    begin(found)
    try:
        why = trial(ref)
        if why is None:
            set_line(ref)
            up()
            if not wait_for_answer(WAIT):
                why = "the public address did not answer once it was put in for good"
            elif (last := agent())["image"] != ref:
                # The answer was another agent's: a `mc-stack up -d` by hand
                # during the trial may have put the old one back since.
                why = "another agent was started in its place"
            elif last["running"] != "true":
                why = "it stopped once it was put in for good"
            else:
                found["previous"] = running
                found["adopted"] = {
                    "image": ref,
                    "time": now,
                    "day": time.strftime("%Y-%m-%d"),
                }
                log(f"the agent is {ref} now, before it {running}")
                return decide(
                    found,
                    "the playit agent, the tunnel your friends join through, was"
                    f" updated from {old} to {fresh}. The public address answers"
                    f" with it ({clock()}). If friends cannot join later,"
                    f" `{SELF} back` puts the old one back.",
                )
        found = settle()  # the agent of before, and ./.env as it was
    except BaseException:
        # Cut off, or the server went down: no verdict, and the agent that had
        # passed before comes back.
        with contextlib.suppress(NotNow):
            settle()
        raise
    if wait_for_answer(WAIT):
        runs(running)
        reject(found, new, ref, why)
        log(f"{fresh} did not pass ({why}); {running} is back")
        return decide(
            found,
            f"a newer playit agent ({fresh}; the tunnel your friends join through) was"
            f" tried and did not pass: {why}. So the old one ({old}) is back, and the"
            f" public address answers again ({clock()}). Nothing to do: {fresh} is"
            " not tried again, a later version is.",
            wrong=True,
        )
    log(
        f"{fresh} did not pass ({why}), and the address does not answer with {running} either"
    )
    return decide(
        found,
        f"a newer playit agent ({fresh}; the tunnel your friends join through) was tried"
        f" and did not pass: {why}. With the old one ({old}) back the public address"
        f" still does not answer ({clock()}), although the server itself is healthy."
        " Friends probably cannot join. Try joining from your own game: if you get in,"
        " nothing is to do. Otherwise it needs a look: mc-stack logs playit.",
        wrong=True,
    )


def back():
    """By hand: the agent before is back and the one that is left is rejected,
    whatever the address answers then."""
    found = settle()
    before = found.get("previous")
    if not before:
        say("there is no agent from before to go back to")
        return 1
    left = (found.get("adopted") or {}).get("image") or agent()["image"]
    begin(found)
    try:
        set_line(before)
        version = version_of(left) if left != before else None
        if version:
            reject(found, version, left, "taken out by hand")
        found["previous"], found["adopted"] = None, None
        # From here on the line is the one to finish with: a run that is cut
        # off before the agent runs leaves that to the next settle.
        found["pending"] = {"line": before}
        note(found)
    except BaseException:
        with contextlib.suppress(NotNow):
            settle()
        raise
    log(f"back to {before} by hand; {left} is not tried again")
    if version:
        say(f"to let {dotted(version)} be tried again: {SELF} allow {dotted(version)}")
    up()
    stays()  # else the note stays, and the next run tries to finish it
    del found["pending"]
    note(found)
    try:
        answered = wait_for_answer(WAIT)
    except ServerDown as e:
        if str(e):  # the question itself could not be asked
            say(
                "it is back; the public address could not be asked, so try joining from your own game"
            )
        else:
            say(
                "it is back; the public address does not answer yet, and the server itself"
                " does not answer as healthy right now (it may still be starting), so try"
                " joining from your own game in a moment"
            )
        return 0
    say(
        f"it is back; the public address {'answers' if answered else 'DOES NOT ANSWER'} with it"
    )
    return 0 if answered else 1


def allow(version):
    found = noted()
    if (found.get("rejected") or {}).pop(version, None) is None:
        say(f"{version} is not rejected")
        return 1
    note(found)
    log(f"{version} may be tried again")
    return 0


def status():
    found = noted()
    try:
        print(f"runs: {agent()['image']}")
    except NotNow as e:
        print(f"runs: unknown ({e})")
    print(f"./.env names: {setting(KEY) or 'nothing (compose.yaml decides)'}")
    print(f"before: {found.get('previous') or 'none'}")
    for version, why in sorted((found.get("rejected") or {}).items()):
        print(f"rejected: {version} on {why.get('day')}: {why.get('why')}")
    if "pending" in found:
        print("a change of ./.env was not finished; the next run undoes it")
    if found.get("unsent"):
        print(f"messages not sent yet: {len(found['unsent'])}")
    when = found.get("looked")
    day = time.strftime("%Y-%m-%d", time.localtime(when)) if when else "never"
    print(f"last complete look at the releases: {day}")


def cut_off(number, _):
    raise SystemExit(128 + number)


def main(argv):
    command = argv[1:2] or ["weekly"]
    if argv[1:] in ([], ["settle"], ["back"]) or argv[1:2] == ["allow"]:
        if command == ["allow"] and not (
            len(argv) == 3 and re.fullmatch(r"\d+\.\d+\.\d+", argv[2])
        ):
            print(__doc__, file=sys.stderr)
            return 64
    elif argv[1:] != ["status"]:
        print(__doc__, file=sys.stderr)
        return 64
    if command == ["status"]:
        status()
        return 0
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, cut_off)
    STATE.mkdir(parents=True, exist_ok=True)
    with open(STATE / "agent.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            say("another agent-update.py is at work")
            return 75
        try:
            if command == ["weekly"]:
                ended = weekly(time.time())
            elif command == ["settle"]:
                settle()
                ended = 0
            elif command == ["back"]:
                ended = back()
            else:
                ended = allow(argv[2])
        except (
            NotNow,
            ServerDown,
            OSError,
        ) as e:  # OSError: ./.env could not be written
            say(f"stopped: {str(e) or 'the server does not answer as healthy'}")
            ended = 1
        # A change that could neither be finished nor undone is said as that.
        return 6 if ended in (1, 3) and "pending" in noted() else ended


if __name__ == "__main__":
    sys.exit(main(sys.argv))
