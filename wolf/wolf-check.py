#!/usr/bin/env python3
"""Checks run by wolf-up.sh before every start (README.md here). Exit 1 with
the reasons if anything is off.

  wolf-check.py config CONFIG DATA
      Wolf's live config.toml (the seed is copied only once; Wolf then owns
      the file): every app's runner is exactly the confined one (an
      allowlist), and every game folder that exists is root's.
  wolf-check.py firewall NFT_JSON UPLINK
      The loaded firewall (`nft -j list table inet filter`): Wolf's ports are
      reachable from the tailnet only, and the games' bridge is confined to
      the internet through UPLINK (the default route's interface).

Why the game folders: Wolf mounts <DATA>/<client>/<app> as the game's
/home/retro and <that>/udev as its /run/udev. Were the game able to write
in /home/retro, it could rename udev and leave a symlink, which Docker
follows on the host when it mounts the next session's /run/udev (measured
2026-12-20). The config sets HOME=/home/retro/home, so the image's start
script gives the game that subfolder and leaves /home/retro as Wolf creates
it: root's, mode 0755. This checks every game folder that exists.
"""

import ipaddress
import json
import os
import stat
import sys
import tomllib

APP_IMAGE = "wolf-prismlauncher:java25"
RUNNER_TYPES = {"docker", "process"}
# Process runners run inside Wolf's own (privileged) container: only the test
# pattern's command is allowed.
PROCESS_COMMANDS = {"sh -c \"while :; do echo 'running...'; sleep 10; done\""}
ALLOWED_TOP = {"Labels", "HostConfig"}
REQUIRED_HOST = {
    "NetworkMode": "wolf-apps",
    "Runtime": "runc",
    "DeviceRequests": [],
    "Binds": ["nvidia-driver-vol:/usr/nvidia:ro"],
    "SecurityOpt": ["no-new-privileges:true"],
    "Privileged": False,
    "Init": True,
    "Tmpfs": {"/tmp": "size=2g", "/var/tmp": "size=1g"},
    "LogConfig": {"Type": "json-file", "Config": {"max-size": "10m", "max-file": "3"}},
    # All games together: wolfgames.slice (../host/wolfgames.slice) caps their
    # total memory, tasks and CPU, however many sessions run; the limits below
    # are per game.
    "CgroupParent": "wolfgames.slice",
    # Public resolvers, explicitly: Docker's resolver for the games' network
    # forwards to these, never to whatever the host's resolver is.
    "Dns": ["1.1.1.1", "8.8.8.8"],
}
CEILINGS = {
    "Memory": 16 << 30,
    "MemorySwap": 16 << 30,
    "PidsLimit": 4096,
    "NanoCpus": 8_000_000_000,
}
# A docker app's environment, exactly (config.seed.toml says why each).
REQUIRED_ENV = {
    "RUN_GAMESCOPE": "1",
    "HOME": "/home/retro/home",
    "GOW_REQUIRED_DEVICES": "/dev/input/event* /dev/dri/*",
    "UMASK": "022",
    "NVIDIA_VISIBLE_DEVICES": "void",
    "TINI_KILL_PROCESS_GROUP": "1",
}


def docker_apps(cfg):
    for profile in cfg.get("profiles", []):
        for app in profile.get("apps", []):
            runner = app.get("runner", {})
            if runner.get("type") == "docker":
                yield profile.get("id", "?"), app, runner


def config_problems(cfg):
    out = []
    for client in cfg.get("paired_clients", []):
        settings = client.get("settings", {})
        for key in ("run_uid", "run_gid"):
            value = settings.get(key, 1000)  # Wolf's default
            if type(value) is not int or value <= 0:
                out.append(
                    f"paired client {client.get('app_state_folder')!r}: {key} must be a non-root id, not {value!r}"
                )
    for profile in cfg.get("profiles", []):
        if not safe_part(str(profile.get("id", ""))):
            out.append(f"profile id {profile.get('id')!r} is not a safe folder name")
        for app in profile.get("apps", []):
            name = f"{profile.get('id')}/{app.get('title')}"
            if not safe_part(str(app.get("title", ""))):
                out.append(f"{name}: the title is not a safe folder name")
            if "app_state_folder" in app:
                out.append(f"{name}: app_state_folder is not supported here")
            runner = app.get("runner", {})
            kind = runner.get("type")
            if kind not in RUNNER_TYPES:
                out.append(
                    f"{name}: runner type {kind!r} is not one of {sorted(RUNNER_TYPES)}"
                )
            elif kind == "process" and runner.get("run_cmd") not in PROCESS_COMMANDS:
                out.append(
                    f"{name}: process runners run inside Wolf; only the test pattern's command is allowed"
                )
    for profile_id, app, runner in docker_apps(cfg):
        name = f"{profile_id}/{app.get('title')}"
        if runner.get("image") != APP_IMAGE:
            out.append(
                f"{name}: runner image must be {APP_IMAGE} (built here), not {runner.get('image')!r}"
            )
        try:
            base = json.loads(runner.get("base_create_json") or "{}")
        except json.JSONDecodeError as err:
            out.append(f"{name}: base_create_json is not JSON ({err})")
            continue
        if not isinstance(base, dict):
            out.append(f"{name}: base_create_json is not an object")
            continue
        for key in sorted(set(base) - ALLOWED_TOP):
            out.append(f"{name}: base_create_json has {key!r}, which is not allowed")
        if base.get("Labels") != {"wangcraft.wolf": "app"}:
            out.append(f"{name}: Labels must be exactly {{'wangcraft.wolf': 'app'}}")
        host = base.get("HostConfig")
        if not isinstance(host, dict):
            out.append(f"{name}: HostConfig is missing")
            continue
        for key in sorted(set(host) - set(REQUIRED_HOST) - set(CEILINGS)):
            out.append(f"{name}: HostConfig has {key!r}, which is not allowed")
        for key, want in REQUIRED_HOST.items():
            if host.get(key) != want:
                out.append(
                    f"{name}: HostConfig {key} must be {want!r}, not {host.get(key)!r}"
                )
        for key, ceiling in CEILINGS.items():
            value = host.get(key)
            if type(value) is not int or not 0 < value <= ceiling:
                out.append(
                    f"{name}: HostConfig {key} must be an integer in 1..{ceiling}, not {value!r}"
                )
        if host.get("MemorySwap") != host.get("Memory"):
            out.append(f"{name}: HostConfig MemorySwap must equal Memory (no swap)")
        for key in ("mounts", "devices", "ports"):
            if runner.get(key):
                out.append(f"{name}: runner {key} must be empty, not {runner[key]!r}")
        env = {}
        for entry in runner.get("env", []):
            key, sep, value = entry.partition("=")
            if not sep:
                out.append(f"{name}: env entry {entry!r} is not KEY=VALUE")
            elif key in env:
                out.append(f"{name}: env sets {key} twice")
            else:
                env[key] = value
        for key, want in REQUIRED_ENV.items():
            if env.get(key) != want:
                out.append(f"{name}: env must set {key}={want}, not {env.get(key)!r}")
        for key in sorted(set(env) - set(REQUIRED_ENV)):
            out.append(f"{name}: env sets {key}, which is not allowed")
    return out


def safe_part(part):
    return (
        bool(part) and part not in (".", "..") and "/" not in part and "\0" not in part
    )


def game_folders(cfg, data):
    """Each paired client's folder for each docker app, and each lobby's, as
    the chain of folders below DATA that leads to it."""
    titles = [app.get("title", "") for _, app, _ in docker_apps(cfg)]
    for client in cfg.get("paired_clients", []):
        state = client.get("app_state_folder", "")
        for title in titles:
            if not (safe_part(state) and safe_part(title)):
                raise ValueError(
                    f"unsafe folder name in the config: {state!r} / {title!r}"
                )
            yield [os.path.join(data, state), os.path.join(data, state, title)]
    lobbies = os.path.join(data, "profile_data")
    if os.path.lexists(lobbies):
        yield [lobbies]
        if os.path.isdir(lobbies) and not os.path.islink(lobbies):
            for lobby in sorted(os.listdir(lobbies)):
                path = os.path.join(lobbies, lobby)
                yield [path]
                if os.path.isdir(path) and not os.path.islink(path):
                    for app in sorted(os.listdir(path)):
                        yield [path, os.path.join(path, app)]


def owned_by_root(path):
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        return "is not a directory (or is a symlink)"
    if st.st_uid != 0:
        return "is not owned by root"
    if st.st_mode & 0o022:
        return "is writable by others than root"
    return None


def folder_problems(cfg, data):
    out = []
    for chain in game_folders(cfg, data):
        for path in chain + [os.path.join(chain[-1], "udev")]:
            try:
                why = owned_by_root(path)
            except FileNotFoundError:
                break  # Wolf creates it, root's, at the first launch
            if why:
                out.append(
                    f"{path} {why} (a game could swap its udev folder for a symlink: README.md)"
                )
                break
        else:
            # Wolf writes into udev/ (as root) when a controller is plugged in,
            # following symlinks: everything in it must be root's, every
            # folder unwritable by others (else the game could add a symlink
            # later), every other entry a regular file. Only Wolf's own
            # udev/control file is world-writable, which is harmless for a
            # file in a folder the game cannot write.
            udev = os.path.join(chain[-1], "udev")

            def walk_error(err):
                raise err

            for root, dirs, files in os.walk(
                udev, followlinks=False, onerror=walk_error
            ):
                for name in dirs + files:
                    path = os.path.join(root, name)
                    st = os.lstat(path)
                    bad = None
                    if st.st_uid != 0:
                        bad = "is not root's"
                    elif stat.S_ISDIR(st.st_mode):
                        bad = (
                            "is a folder others can write"
                            if st.st_mode & 0o022
                            else None
                        )
                    elif not stat.S_ISREG(st.st_mode):
                        bad = "is not a regular file (a symlink?)"
                    elif st.st_mode & 0o022 and path != os.path.join(udev, "control"):
                        bad = "is a file others can write"
                    if bad:
                        out.append(
                            f"{path} {bad} (stale udev state: delete {udev} as root)"
                        )
    return out


WOLF_TCP = {47984, 47989, 48010}
WOLF_UDP = {47999, 48100, 48200}
BRIDGE = "br-wolf-apps"
BRIDGE_DROPPED = {
    "0.0.0.0/8",
    "10.0.0.0/8",
    "100.64.0.0/10",
    "127.0.0.0/8",
    "169.254.0.0/16",
    "172.16.0.0/12",
    "192.0.0.0/24",
    "192.0.2.0/24",
    "192.168.0.0/16",
    "198.18.0.0/15",
    "198.51.100.0/24",
    "203.0.113.0/24",
    "224.0.0.0/3",
}


def as_set(right):
    """An nft JSON right-hand side as a set of plain values (prefixes as
    "addr/len"); None if it holds something else (a range, a map, a named
    set "@name", whose members this check does not read)."""
    items = right.get("set") if isinstance(right, dict) and "set" in right else right
    items = items if isinstance(items, list) else [items]
    out = set()
    for item in items:
        if isinstance(item, str) and item.startswith("@"):
            return None
        if isinstance(item, (str, int)):
            out.add(item)
        elif isinstance(item, dict) and "prefix" in item:
            out.add(f"{item['prefix']['addr']}/{item['prefix']['len']}")
        else:
            return None
    return out


VERDICTS = ("accept", "drop", "reject", "jump", "goto", "return", "queue")
FLOW = ("jump", "goto", "return", "queue")  # anything but a plain verdict
HARMLESS = {"limit", "log"}  # statements that never change where a packet goes


def rule_parts(rule):
    """(matches as (key, op, values), verdict, other) of one nft JSON rule;
    key is e.g. "meta iifname", "tcp dport", "ct state"; verdict None if
    none; other lists every expression that is neither a match, a counter nor
    a verdict (a limit, a log, a set statement, ...), so a rule that must be
    exact can be told apart from one that only looks like it."""
    matches, verdict, other = [], None, []
    for e in rule["expr"]:
        if "match" in e:
            m = e["match"]
            left = m["left"]
            if "meta" in left:
                key = "meta " + left["meta"]["key"]
            elif "payload" in left:
                key = f"{left['payload']['protocol']} {left['payload']['field']}"
            elif "ct" in left:
                key = "ct " + left["ct"]["key"]
            else:
                key = json.dumps(left)
            matches.append((key, m["op"], as_set(m["right"])))
        elif any(k in e for k in VERDICTS):
            verdict = next(k for k in VERDICTS if k in e)
        elif "counter" not in e:
            other.append(next(iter(e), "?"))
    return matches, verdict, other


def has(matches, key, op, values):
    return any(k == key and o == op and v == values for k, o, v in matches)


def accept_kind(matches):
    """Why an accept rule in the input chain cannot admit Wolf's ports from
    outside the tailnet, or None if it might."""
    for key, op, vals in matches:
        if key in ("meta iif", "meta iifname") and op == "==" and vals == {"lo"}:
            return "loopback"
        if (
            key == "ct state"
            and op in ("==", "in")
            and vals
            and vals <= {"established", "related"}
        ):
            return "replies"
    for key, op, vals in matches:
        if op == "==" and (
            (key == "ip protocol" and vals == {"icmp"})
            or (key == "ip6 nexthdr" and vals == {"ipv6-icmp"})
            or (key == "meta l4proto" and vals and vals <= {"icmp", "ipv6-icmp"})
        ):
            return "icmp"
        if key == "meta iifname" and op == "==" and vals == {"tailscale0"}:
            return "tailnet"
        if op == "==" and vals is not None and all(type(v) is int for v in vals):
            if key == "tcp dport" and not vals & WOLF_TCP:
                return "other tcp ports"
            if key == "udp dport" and not vals & WOLF_UDP:
                return "other udp ports"
            if key == "th dport" and not vals & (WOLF_TCP | WOLF_UDP):
                return "other ports"
    return None


def disjoint_from_wolf(matches):
    """True if a rule's matches prove it cannot match the traffic Wolf's
    tailnet accepts admit (IPv4 from tailscale0, 100.64.0.0/10, Wolf's
    ports), so a drop in it cannot shadow them."""
    tailnet = ipaddress.ip_network("100.64.0.0/10")
    for key, op, vals in matches:
        if vals is None:
            continue
        # Only plain interface names prove it: a wildcard ("tailscale*") may
        # match tailscale0, and an interface index cannot be compared with a
        # name.
        if (
            key in ("meta iifname", "meta iif")
            and op == "=="
            and "tailscale0" not in vals
            and all(isinstance(v, str) and "*" not in v for v in vals)
        ):
            return True
        if key == "ct state" and op in ("==", "in") and vals <= {"invalid"}:
            return True
        if key.startswith("ip6 ") or (
            key == "meta nfproto" and op == "==" and vals == {"ipv6"}
        ):
            return True
        if (
            key == "ip saddr"
            and op == "=="
            and all(
                not ipaddress.ip_network(str(v), strict=False).overlaps(tailnet)
                for v in vals
            )
        ):
            return True
        if (
            op == "=="
            and all(type(v) is int for v in vals)
            and (
                (key == "tcp dport" and not vals & WOLF_TCP)
                or (key == "udp dport" and not vals & WOLF_UDP)
                or (key == "th dport" and not vals & (WOLF_TCP | WOLF_UDP))
            )
        ):
            return True
    return False


def firewall_problems(doc, uplink):
    out = []
    items = doc.get("nftables", [])
    chains = {i["chain"]["name"]: i["chain"] for i in items if "chain" in i}
    rules = {}
    for i in items:
        if "rule" in i:
            rules.setdefault(i["rule"]["chain"], []).append(rule_parts(i["rule"]))
    inp, fwd = chains.get("input", {}), chains.get("forward", {})
    # Another base chain on the same hook would also judge every packet, and
    # this check does not follow it.
    for name, chain in chains.items():
        if chain.get("hook") in ("input", "forward") and name not in (
            "input",
            "forward",
        ):
            out.append(
                f"table inet filter has another {chain['hook']} base chain, {name!r}, which this check cannot follow"
            )
    if inp.get("hook") != "input" or inp.get("policy") != "drop":
        out.append("table inet filter has no input chain with policy drop")
    if fwd.get("hook") != "forward":
        out.append("table inet filter has no forward chain")
    bridge_drop_at = None
    tailnet_from = [
        ("meta iifname", "==", {"tailscale0"}),
        ("ip saddr", "==", {"100.64.0.0/10"}),
    ]
    wolf_accepts = [
        tailnet_from + [(f"{proto} dport", "==", ports)]
        for proto, ports in (("tcp", WOLF_TCP), ("udp", WOLF_UDP))
    ]
    seen_wolf_accepts = set()  # which of the two (tcp, udp) were accepted so far
    last = len(rules.get("input", [])) - 1
    for n, (matches, verdict, other) in enumerate(rules.get("input", [])):
        if (
            verdict == "drop"
            and matches == [("meta iifname", "==", {BRIDGE})]
            and not other
        ):
            bridge_drop_at = n if bridge_drop_at is None else bridge_drop_at
        if verdict in FLOW or set(other) - HARMLESS:
            what = verdict if verdict in FLOW else sorted(set(other) - HARMLESS)
            out.append(f"input rule {n + 1} has {what}, which this check cannot follow")
        if verdict == "accept" and not other and matches in wolf_accepts:
            seen_wolf_accepts.add(wolf_accepts.index(matches))
        elif (
            verdict in ("drop", "reject")
            and len(seen_wolf_accepts) < 2
            and n < last
            and not disjoint_from_wolf(matches)
        ):
            out.append(
                f"input rule {n + 1} ({verdict}) may drop Wolf's tailnet traffic before it is accepted"
            )
        if verdict != "accept":
            continue
        kind = accept_kind(matches)
        if kind is None:
            out.append(
                f"input rule {n + 1} accepts traffic that could reach Wolf's ports from outside the tailnet"
            )
        elif bridge_drop_at is None and kind not in ("loopback", "replies"):
            out.append(f"input rule {n + 1} ({kind}) accepts before the {BRIDGE} drop")
    if bridge_drop_at is None:
        out.append(f"input has no rule dropping everything from {BRIDGE}")
    for proto, ports in (("tcp", WOLF_TCP), ("udp", WOLF_UDP)):
        want = tailnet_from + [(f"{proto} dport", "==", ports)]
        if not any(
            v == "accept" and m == want and not o for m, v, o in rules.get("input", [])
        ):
            out.append(
                f"input has no rule accepting Wolf's {proto} ports from the tailnet"
            )
    found = {"uplink": False, "private": False, "ipv6": False}
    for n, (matches, verdict, other) in enumerate(rules.get("forward", [])):
        if set(other) - HARMLESS:
            out.append(
                f"forward rule {n + 1} has {sorted(set(other) - HARMLESS)}, which this check cannot follow"
            )
        if verdict in ("accept",) + FLOW and not all(found.values()):
            out.append(
                f"forward rule {n + 1} ({verdict}) comes before all of {BRIDGE}'s drops"
            )
        if (
            verdict != "drop"
            or other
            or not has(matches, "meta iifname", "==", {BRIDGE})
            or len(matches) != 2
        ):
            continue
        cond = [m for m in matches if m[0] != "meta iifname"][0]
        if cond == ("meta oifname", "!=", {uplink}):
            found["uplink"] = True
        elif cond == ("ip daddr", "==", BRIDGE_DROPPED):
            found["private"] = True
        elif cond == ("meta nfproto", "==", {"ipv6"}):
            found["ipv6"] = True
    for name, ok in found.items():
        if not ok:
            out.append(f"forward has no {BRIDGE} drop for {name} traffic")
    return out


def main(argv):
    if len(argv) == 4 and argv[1] == "firewall":
        with open(argv[2]) as f:
            problems = firewall_problems(json.load(f), argv[3])
        for problem in problems:
            print(f"wolf-check: firewall: {problem}", file=sys.stderr)
        return 1 if problems else 0
    if len(argv) != 4 or argv[1] != "config":
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[2], "rb") as f:
        cfg = tomllib.load(f)
    try:
        problems = config_problems(cfg) + folder_problems(cfg, argv[3])
    except (ValueError, OSError) as err:
        problems = [str(err)]
    for problem in problems:
        print(f"wolf-check: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
