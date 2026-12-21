#!/bin/bash
# ~/minecraft/update.sh: minecraft/update.sh in the WangCraft repository.
# Run weekly by ~/.config/systemd/user/minecraft-update.service.
# Pulls the moving images (itzg/minecraft-server:java25 for Java security
# fixes, itzg/mc-backup:latest) and recreates the server and backup containers;
# the server downloads the newest Paper build for its VERSION and the newest
# ViaVersion and Chunky at every start, so this picks those up too. Players
# online are disconnected for about a minute.
# - Does nothing when the server is not running (a deliberate stop stays
#   stopped), checked again right before the recreate; for planned downtime
#   stop the timer first and let a running update finish (README).
# - Shares ~/.local/state/minecraft/maintenance.lock with restore.sh; skips if
#   a restore holds it.
# - Before pulling, requires a healthy server and a complete record of what
#   runs (both image digests, the Paper build, the plugin files) appended to
#   ~/.local/state/minecraft/versions.log, for rollback (README); records
#   again afterwards.
# - Fails (non-zero) if the server is not healthy within 10 minutes.
set -euo pipefail

# -p: the project compose.yaml names, whatever COMPOSE_PROJECT_NAME says.
compose=(docker compose -p minecraft -f "$HOME/minecraft/compose.yaml")
state=${XDG_STATE_HOME:-$HOME/.local/state}/minecraft
mkdir -p -- "$state"
exec 9>>"$state/maintenance.lock"
if ! flock -n 9; then
    echo "update.sh: a restore holds the maintenance lock; skipping this run"
    exit 0
fi

# running: 0 if the server runs, 1 if it is stopped. A state that cannot be
# read (Docker unreachable, no such container) ends the run with an error
# rather than passing for a deliberate stop.
running() {
    local r
    r=$(docker inspect -f '{{.State.Running}}' minecraft) ||
        { echo "update.sh: cannot read the server's state; not updating" >&2; exit 1; }
    case $r in
    true) return 0 ;;
    false) return 1 ;;
    *) echo "update.sh: unexpected state '$r' for minecraft; not updating" >&2; exit 1 ;;
    esac
}

# Appends one complete record, or returns 1 and appends nothing. Complete
# (checked in python3): each container's image has a full sha256 digest from
# its expected repository; the Paper manifest has a positive integer build
# (not a boolean) and a list of jar names; the plugin manifest's file list
# holds a ViaVersion and a Chunky jar.
record() {
    local out c image d paper plugins
    local -a digests=()
    out="== $(date -Is) $1"$'\n'
    for c in minecraft minecraft-backup; do
        image=$(docker inspect -f '{{.Image}}' "$c") || return 1
        d=$(docker image inspect -f '{{json .RepoDigests}}' "$image") || return 1
        digests+=("$d")
        out+="$c $d"$'\n'
    done
    paper=$(docker exec minecraft cat /data/.papermc-manifest.json) || return 1
    plugins=$(docker exec minecraft cat /data/.modrinth-manifest.json) || return 1
    python3 -I -c '
import json, re, sys
mc_digests, backup_digests = json.loads(sys.argv[1]), json.loads(sys.argv[2])
paper, plugins = json.loads(sys.argv[3]), json.loads(sys.argv[4])
for repo, digests in (("itzg/minecraft-server", mc_digests), ("itzg/mc-backup", backup_digests)):
    if not (isinstance(digests, list) and any(isinstance(d, str) and re.fullmatch(re.escape(repo) + r"@sha256:[0-9a-f]{64}", d) for d in digests)):
        sys.exit("no full digest for " + repo)
build = paper.get("build")
if type(build) is not int or build <= 0:
    sys.exit("bad Paper build")
files = paper.get("files")
if not (isinstance(files, list) and files and all(isinstance(f, str) and f.endswith(".jar") for f in files)):
    sys.exit("bad Paper file list")
files = plugins.get("files")
if not (isinstance(files, list) and all(isinstance(f, str) for f in files)):
    sys.exit("bad plugin file list")
for name in ("ViaVersion", "Chunky"):
    if not any(re.fullmatch(r"plugins/" + name + r"-[^/]+\.jar", f) for f in files):
        sys.exit("no " + name + " jar")
' "${digests[0]}" "${digests[1]}" "$paper" "$plugins" || return 1
    out+="$paper"$'\n'"$plugins"$'\n'
    printf '%s' "$out" >>"$state/versions.log"
}

if ! running; then
    echo "update.sh: minecraft is not running; skipping"
    exit 0
fi
[[ "$(docker inspect -f '{{.State.Health.Status}}' minecraft)" == healthy ]] || {
    echo "update.sh: minecraft is not healthy; not updating" >&2
    exit 1
}
record "before update" || {
    echo "update.sh: could not record the running versions completely; not updating" >&2
    exit 1
}
"${compose[@]}" pull --quiet minecraft backup
if ! running; then
    echo "update.sh: minecraft was stopped during the pull; not recreating"
    exit 0
fi
"${compose[@]}" up -d --no-deps --force-recreate --wait --wait-timeout 600 minecraft backup
record "after update" || {
    echo "update.sh: updated, but could not record the new versions completely" >&2
    exit 1
}
