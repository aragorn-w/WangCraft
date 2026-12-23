#!/usr/bin/env python3
"""~/minecraft/pins.py: minecraft/pins.py in the WangCraft repository. Used by
~/minecraft/update.sh to put the server back on what ran before a failed
update (README.md, "Updates").

  pins.py record FILE   note in FILE (JSON) what the server runs: its image,
                        the backup container's image, the Paper build, every
                        plugin jar with its sha512, and for each plugin the
                        server was started with (its MODRINTH_PROJECTS, which
                        ./plugins.conf may no longer say) the Modrinth version
                        that is that jar.
                        Exit 0: noted (plugins that are no Modrinth version
                        are listed as "unpinned"); 1: the server's files say
                        something unexpected; 2: Docker or Modrinth gave no
                        answer, so not now; 3: compose.yaml sets another
                        Minecraft version than the server runs (a move that
                        the weekly update must not make).
  pins.py hold FILE     write ./held-back.env from that record: the Paper
                        build and each plugin's version, so that every start
                        of the server installs those until the file is gone.
                        Needs no network. Exit 3, and no file: compose.yaml
                        sets another Minecraft version than the record's.
  pins.py strays FILE   print the plugin jars that were not there when FILE
                        was noted, that no manifest names, and whose name
                        begins like a jar the server's manifest named then
                        (ViaVersion-...): downloads of a start that failed
                        half-way. --remove deletes them.
  pins.py check FILE    exit 0 if the server runs what FILE notes (both
                        images, the Minecraft version, the Paper build, and
                        every plugin jar, no more and no less); 5 if not, with
                        the differences on standard error; anything else: it
                        could not be looked at.
  pins.py unpinned FILE print the plugins of FILE that could not be pinned:
                        a hold does not keep those on the version that runs.
  pins.py same-version FILE     exit 0 if compose.yaml still sets the Minecraft
                        version of FILE, else 3.
  pins.py keep-images FILE [next]   tag the two images FILE notes as
                        <repository>:wangcraft-before (with "next":
                        :wangcraft-next), so that a pull cannot leave them
                        without a name. Both names move, or neither.
  pins.py restore-images FILE   point the names the two containers were made
                        from (itzg/minecraft-server:java25, ...) back at those
                        images, so that the next recreate uses them.

Modrinth is asked for a project's versions for the server's Minecraft version
and the loaders a Paper server takes plugins from, and a version counts only if
one of its files has the jar's sha512: a version NUMBER can belong to several
versions of one project (one per loader), and the lookup by hash alone can
name a twin made for another loader.
"""

import contextlib
import http.client
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path

HOME = Path.home()
HERE = HOME / "minecraft"
COMPOSE = ("docker", "compose", "-p", "minecraft", "-f", HERE / "compose.yaml")
HELD = HERE / "held-back.env"
SERVER, BACKUP = "minecraft", "minecraft-backup"
MODRINTH = "https://api.modrinth.com/v2"
AGENT = "minecraft-update/1"  # names the program, nothing of the host or its owner
LOADERS = ("paper", "spigot", "bukkit")  # what the image accepts for TYPE=PAPER
# The loader names the image knows as a prefix of an entry (mc-image-helper).
# An entry of MODRINTH_PROJECTS as a hold can carry it: [loader:]project[?][:version].
ENTRY = r"[A-Za-z0-9:_.?+-]+"
PREFIXES = {
    "fabric", "quilt", "forge", "neoforge", "bukkit", "spigot", "paper", "folia",
    "pufferfish", "leaf", "purpur", "bungeecord", "velocity", "datapack",
}  # fmt: skip


class Unexpected(Exception):
    """The server's files or an answer say something that cannot be used."""


class NotNow(Exception):
    """Docker or Modrinth gave no answer."""


class Moved(Exception):
    """compose.yaml sets another Minecraft version than the server runs."""


def run(*argv, timeout=60):
    """The output of a command that must succeed."""
    try:
        done = subprocess.run(
            [str(a) for a in argv],
            timeout=timeout,
            text=True,
            errors="replace",
            capture_output=True,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise NotNow(f"{argv[0]} {argv[1]}: {e}") from None
    if done.returncode != 0:
        why = (done.stderr or done.stdout).strip().splitlines() or ["no message"]
        raise NotNow(f"{' '.join(str(a) for a in argv[:3])}: {why[-1][:200]}")
    return done.stdout


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": AGENT})
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return json.load(reply)
    except (OSError, ValueError, http.client.HTTPException) as e:
        raise NotNow(f"{url.split('?')[0]}: {e}") from None


def in_server(*argv):
    return run("docker", "exec", SERVER, *argv, timeout=120)


def manifest(name):
    try:
        found = json.loads(in_server("cat", f"/data/{name}"))
    except ValueError:
        raise Unexpected(f"/data/{name} is not JSON") from None
    if not isinstance(found, dict):
        raise Unexpected(f"/data/{name} has another form than known")
    return found


def jars():
    """{file name: sha512} of every jar directly in /data/plugins."""
    # A folder that cannot be read must not pass for one without jars: what is
    # not in this list may be removed later as a leftover (strays).
    listing = in_server(
        "sh",
        "-c",
        'cd /data/plugins || exit 3; for f in *.jar; do [ -f "$f" ] || continue;'
        ' sha512sum -- "$f" || exit 4; done',
    )
    found = {}
    for line in listing.splitlines():
        hit = re.fullmatch(r"([0-9a-f]{128})  ([^/\s]+\.jar)", line)
        if not hit:
            raise Unexpected(f"cannot read the plugin listing: {line[:80]!r}")
        found[hit[2]] = hit[1]
    return found


def image(container):
    """(the image's name as the container was made from it, its ID)."""
    out = run("docker", "inspect", "-f", "{{.Config.Image}} {{.Image}}", container)
    name, _, ident = out.strip().partition(" ")
    if not name or not re.fullmatch(r"sha256:[0-9a-f]{64}", ident):
        raise Unexpected(f"docker inspect {container}: {out.strip()[:120]!r}")
    return {"name": name, "id": ident}


def configured_version():
    out = run(*COMPOSE, "config", "--format", "json")
    try:
        version = json.loads(out)["services"]["minecraft"]["environment"]["VERSION"]
    except (ValueError, KeyError, TypeError):
        raise Unexpected("compose.yaml names no VERSION for the server") from None
    return str(version)


def started_with():
    """The entries of MODRINTH_PROJECTS the running server was started with."""
    out = run("docker", "inspect", "-f", "{{json .Config.Env}}", SERVER)
    try:
        env = dict(item.split("=", 1) for item in json.loads(out))
    except (ValueError, TypeError):
        raise Unexpected(f"docker inspect {SERVER}: no environment") from None
    entries = [e.strip() for e in re.split(r"[,\n]", env.get("MODRINTH_PROJECTS", ""))]
    entries = [e for e in entries if e]
    if not entries:
        raise Unexpected("the server was started without MODRINTH_PROJECTS")
    for entry in entries:
        if not re.fullmatch(ENTRY, entry):  # a hold could not carry it
            raise Unexpected(
                f"the plugin entry {entry[:60]!r} has a sign that is not known here"
            )
    return entries


def slug_of(entry):
    """(loader prefix, project, '?' or '', version) of an entry, as the image
    reads it: [loader:]project[?][:version]."""
    parts = entry.split(":", 2)
    loader = ""
    if len(parts) > 1 and parts[0].lower() in PREFIXES:
        loader, parts = parts[0], parts[1:]
    project = parts[0]
    optional = "?" if project.endswith("?") else ""
    return loader, project.removesuffix("?"), optional, ":".join(parts[1:])


def modrinth_versions(project, version):
    """{sha512 of a file: the id of the project's version that has it}."""
    query = urllib.parse.urlencode(
        {
            "loaders": json.dumps(list(LOADERS)),
            "game_versions": json.dumps([version]),
            "include_changelog": "false",
        }
    )
    listed = fetch(
        f"{MODRINTH}/project/{urllib.parse.quote(project, safe='')}/version?{query}"
    )
    if not isinstance(listed, list):
        raise Unexpected(
            f"Modrinth's versions of {project} have another form than known"
        )
    found = {}
    for v in listed:
        if not isinstance(v, dict) or not isinstance(v.get("files"), list):
            continue
        # The filters are checked again: Modrinth ignores one it cannot read.
        if not set(LOADERS) & set(v.get("loaders") or []):
            continue
        if version not in (v.get("game_versions") or []):
            continue
        ident = v.get("id")
        if not isinstance(ident, str) or not re.fullmatch(r"[A-Za-z0-9]{8}", ident):
            continue
        for f in v["files"]:
            sha512 = (
                (f.get("hashes") or {}).get("sha512") if isinstance(f, dict) else None
            )
            if isinstance(sha512, str):
                found.setdefault(sha512, ident)
    return found


def record(path):
    paper = manifest(".papermc-manifest.json")
    plugins = manifest(".modrinth-manifest.json")
    build, version = paper.get("build"), paper.get("minecraftVersion")
    if type(build) is not int or build <= 0 or not isinstance(version, str):
        raise Unexpected("the Paper manifest names no build or Minecraft version")
    if (configured := configured_version()) != version:
        raise Moved(
            f"compose.yaml sets Minecraft {configured}, the server runs {version}"
        )
    found = jars()
    named = plugins.get("files")
    if not isinstance(named, list) or not all(isinstance(f, str) for f in named):
        raise Unexpected("the Modrinth manifest has no list of files")
    # What the manifest names elsewhere (a datapack) is not this script's.
    here = [f for f in named if f.startswith("plugins/")]
    if missing := [f for f in here if f.removeprefix("plugins/") not in found]:
        raise Unexpected(
            f"the Modrinth manifest names {missing[0]}, which is not there"
        )
    pins, unpinned, pinned_jars = [], [], {}
    for entry in started_with():
        loader, project, optional, pinned = slug_of(entry)
        if pinned:  # pinned by hand in plugins.conf: it stays as it is
            pins.append(entry)
            continue
        known, ident = modrinth_versions(project, version), None
        for name, sha512 in found.items():
            if (
                name not in pinned_jars
                and f"plugins/{name}" in named
                and sha512 in known
            ):
                ident, pinned_jars[name] = known[sha512], sha512
                break
        if ident:
            pins.append(f"{loader + ':' if loader else ''}{project}{optional}:{ident}")
        else:
            pins.append(entry)
            unpinned.append(project)
    noted = {
        "time": time.time(),
        "version": version,
        "paper_build": build,
        "paper_files": paper.get("files"),
        "server_image": image(SERVER),
        "backup_image": image(BACKUP),
        "jars": found,
        "pinned_jars": pinned_jars,
        "manifest_files": named,
        "plugins": pins,
        "unpinned": unpinned,
    }
    fresh = Path(path).with_name(f".{Path(path).name}.new")
    fresh.write_text(json.dumps(noted, indent=1) + "\n")
    os.replace(fresh, path)
    print(json.dumps({"paper_build": build, "plugins": pins, "unpinned": unpinned}))


def load(path):
    try:
        noted = json.loads(Path(path).read_text())
        assert isinstance(noted["paper_build"], int) and noted["plugins"]
        assert isinstance(noted["jars"], dict) and isinstance(
            noted["pinned_jars"], dict
        )
        assert isinstance(noted["version"], str)
        assert isinstance(noted["manifest_files"], list)
        assert all(isinstance(f, str) for f in noted["manifest_files"])
        assert all(
            isinstance(p, str) and re.fullmatch(ENTRY, p) for p in noted["plugins"]
        )
        return noted
    except (OSError, ValueError, KeyError, TypeError, AssertionError):
        raise Unexpected(f"{path} is not a record of pins.py") from None


def hold(path):
    noted = load(path)
    if (configured := configured_version()) != noted["version"]:
        raise Moved(
            f"compose.yaml sets Minecraft {configured}, the record is of {noted['version']}:"
            " its Paper build and plugins are not for that version"
        )
    when = time.strftime("%Y-%m-%d %H:%M %Z")
    jars_list = ", ".join(sorted(noted["jars"])) or "none"
    text = (
        f"# Written by ~/minecraft/pins.py hold on {when} (by the weekly update when\n"
        "# the newest versions did not pass, or by hand): from the next\n"
        "# `mc-stack up -d` on, every start of the server installs the versions below,\n"
        "# which ran before the last update. The next weekly update removes this file\n"
        "# and tries the newest again. To lift it yourself: delete this file, then\n"
        "# `mc-stack up -d --no-deps minecraft` (README.md, Updates).\n"
        f"# Minecraft {noted['version']}, Paper build {noted['paper_build']}; plugins: {jars_list}\n"
        f"PAPER_BUILD={noted['paper_build']}\n"
        f"MODRINTH_PROJECTS={','.join(noted['plugins'])}\n"
    )
    if noted.get("unpinned"):
        print(
            f"pins: not held, because Modrinth lists no version that is the jar that ran: "
            f"{', '.join(map(str, noted['unpinned']))}. The server takes the newest of it.",
            file=sys.stderr,
        )
    fresh = HELD.with_name(".held-back.new.env")  # a name .gitignore covers
    fresh.write_text(text)
    os.replace(fresh, HELD)


def stem(name):
    """ViaVersion- for ViaVersion-5.13.2.jar: a jar's name up to its version."""
    return re.split(r"\d", name, maxsplit=1)[0]


def strays(path, remove):
    noted = load(path)
    named = manifest(".modrinth-manifest.json").get("files")
    if not isinstance(named, list) or not all(isinstance(f, str) for f in named):
        raise Unexpected("the Modrinth manifest has no list of files")
    named = {f.removeprefix("plugins/") for f in named}
    ours = {stem(f.removeprefix("plugins/")) for f in noted["manifest_files"]} - {""}
    left = sorted(
        name for name in set(jars()) - set(noted["jars"]) - named if stem(name) in ours
    )
    for name in left:
        print(name)
        if remove:
            in_server("rm", "-f", "--", f"/data/plugins/{name}")


def check(path):
    noted = load(path)
    images(noted)
    paper = manifest(".papermc-manifest.json")
    problems = []
    for what, container in (("server_image", SERVER), ("backup_image", BACKUP)):
        if (now := image(container)["id"]) != noted[what]["id"]:
            problems.append(
                f"{container} runs image {now[:19]}, not {noted[what]['id'][:19]}"
            )
    if paper.get("minecraftVersion") != noted["version"]:
        problems.append(
            f"Minecraft {paper.get('minecraftVersion')}, not {noted['version']}"
        )
    if paper.get("build") != noted["paper_build"]:
        problems.append(f"Paper build {paper.get('build')}, not {noted['paper_build']}")
    now = jars()
    for name, sha512 in sorted(noted["jars"].items()):
        if name not in now:
            problems.append(f"{name} is gone")
        elif now[name] != sha512:
            problems.append(f"{name} is not as before")
    for name in sorted(set(now) - set(noted["jars"])):
        problems.append(f"{name} was not there before")
    for problem in problems:
        print(f"pins: {problem}", file=sys.stderr)
    return 5 if problems else 0


def same_version(path):
    noted = load(path)
    if (configured := configured_version()) != noted["version"]:
        raise Moved(
            f"compose.yaml sets Minecraft {configured}, the record is of {noted['version']}"
        )


def repository(name):
    """itzg/minecraft-server for itzg/minecraft-server:java25 (and @sha256:...)."""
    base = name.split("@", 1)[0]
    colon = base.rfind(":")
    return base[:colon] if colon > base.rfind("/") else base


def images(noted):
    found = [noted.get("server_image"), noted.get("backup_image")]
    for one in found:
        if not (
            isinstance(one, dict)
            and isinstance(one.get("name"), str)
            and re.fullmatch(r"[a-z0-9][a-z0-9._/:@-]*", one["name"])
            and re.fullmatch(r"sha256:[0-9a-f]{64}", str(one.get("id")))
        ):
            raise Unexpected("the record names no image")
    return found


def keep_images(path, tag="before"):
    """Both names move, or neither: with one moved, the record that is still
    the way back would have lost the name that keeps one of its images."""
    moved = []
    try:
        for one in images(load(path)):
            name = f"{repository(one['name'])}:wangcraft-{tag}"
            try:
                was = run("docker", "image", "inspect", "-f", "{{.Id}}", name).strip()
            except NotNow:
                was = None  # no such name yet
            run("docker", "tag", one["id"], name)
            moved.append((was, name))
    except (NotNow, Unexpected):
        for was, name in moved:
            if was:
                with contextlib.suppress(NotNow):
                    run("docker", "tag", was, name)
        raise


def restore_images(path):
    for one in images(load(path)):
        if "@" in one["name"]:
            continue  # made from a digest: that name cannot point elsewhere
        run("docker", "tag", one["id"], one["name"])
        now = run("docker", "image", "inspect", "-f", "{{.Id}}", one["name"]).strip()
        if now != one["id"]:
            raise Unexpected(f"{one['name']} is {now[:19]}, not {one['id'][:19]}")


def main(argv):
    commands = {"record": 0, "hold": 0, "strays": 0, "check": 0, "unpinned": 0}
    commands |= {"keep-images": 0, "restore-images": 0, "same-version": 0}
    extra = {"strays": ["--remove"], "keep-images": ["next"]}
    if (
        len(argv) < 3
        or argv[1] not in commands
        or argv[3:] not in ([], extra.get(argv[1]))
    ):
        print(__doc__, file=sys.stderr)
        return 64
    try:
        if argv[1] == "record":
            record(argv[2])
        elif argv[1] == "hold":
            hold(argv[2])
        elif argv[1] == "strays":
            strays(argv[2], bool(argv[3:]))
        elif argv[1] == "keep-images":
            keep_images(argv[2], "next" if argv[3:] else "before")
        elif argv[1] == "restore-images":
            restore_images(argv[2])
        elif argv[1] == "same-version":
            same_version(argv[2])
        elif argv[1] == "unpinned":
            print("\n".join(str(name) for name in load(argv[2]).get("unpinned") or []))
        else:
            return check(argv[2])
    except Unexpected as e:
        print(f"pins: {e}", file=sys.stderr)
        return 1
    except NotNow as e:
        print(f"pins: not now: {e}", file=sys.stderr)
        return 2
    except Moved as e:
        print(f"pins: {e}", file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
