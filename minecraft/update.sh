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
# - A run that fails tells the owner (~/.local/bin/host-alert, if the host has
#   it): what happened, whether friends can still join, and what to do. A run
#   that skips or succeeds says nothing.
set -euo pipefail

# The owner hears of a run that fails, in words that need no knowledge of this
# script: what happened, how the server was when that was written, what to do.
look="journalctl --user -u minecraft-update"
alert=$HOME/.local/bin/host-alert
told= delivered= text=
what=()
# write WHAT IF-HEALTHY [IF-NOT]: sets $text, in one assignment at its end, so
# that a signal leaves either the whole text or none. How the server is comes
# from a look at this moment (within 25 s), not from what the run remembers,
# and carries its time: the text may be sent a second time. State and health
# together: Docker keeps the last health of a container that has stopped.
# Healthy is the server's own word; whether friends get through to it is more
# than this script can see.
write() {
    local now at body help="It needs a look: mc-stack ps and mc-stack logs minecraft."
    now=$(timeout --kill-after=5 20 docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' minecraft 2>/dev/null) || now=
    at="Checked at $(date '+%-I:%M %p %Z'):"
    case $now in
    "running healthy") body="$at the server runs and answers as healthy. $2" ;;
    running\ *) body="$at the server runs but does not answer as healthy (it is: ${now#running }), so friends may be unable to join. $help${3:+ $3}" ;;
    ?*) body="$at the server is not running (it is: ${now%% *}), so friends cannot join. $help${3:+ $3}" ;;
    *) body="$at whether the server runs is not known from here (Docker gave no answer); see mc-stack ps." ;;
    esac
    text="Minecraft server's weekly update: $1 $body Details: $look"
}
# tell [WHAT IF-HEALTHY [IF-NOT]]: one message to the owner. Its text is written
# once; a later call (without arguments) sends the same text again, or writes
# it if a signal ended the first writing. Never changes how the run ends, and
# does nothing on a host without host-alert.
tell() {
    [ $# -eq 0 ] || what=("$@")
    told=1
    [ -x "$alert" ] || return 0
    [ -n "$text" ] || write "${what[@]}"
    if "$alert" minecraft "$text"; then
        delivered=1
    else
        echo "update.sh: the message to the owner was not sent" >&2
    fi
}
# fail STATUS LOG-TEXT WHAT IF-HEALTHY [IF-NOT]: a line in the log (if any), the
# message, and the run ends with STATUS.
fail() {
    [ -z "$2" ] || echo "update.sh: $2" >&2
    tell "${@:3}"
    exit "$1"
}
quiet="Nothing to do unless this comes again next week."
backup="Check that the backup container runs, though (mc-stack ps): without it the world gets no new backups."
back="How to go back to last week's versions: ~/minecraft/README.md, Updates."
# What ends the run without a message of its own, a signal included. And once
# more a message that did not get out: the unit's time limit may have ended the
# first try, and what is started here still has the time of the unit's stop.
# From here on a signal ends neither this nor the sending: both are short.
on_exit() {
    local status=$?
    trap '' HUP INT TERM
    [ "$status" -ne 0 ] || return 0
    [ -n "$told" ] ||
        tell "it stopped before it was done (status $status)." "How far it got is in the details. $backup" "$back"
    [ -n "$delivered" ] || tell
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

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
    local r unknown
    unknown="it could not find out whether the server runs, so it did not update it."
    r=$(docker inspect -f '{{.State.Running}}' minecraft) ||
        fail 1 "cannot read the server's state; not updating" "$unknown" "$quiet"
    case $r in
    true) return 0 ;;
    false) return 1 ;;
    *) fail 1 "unexpected state '$r' for minecraft; not updating" "$unknown" "$quiet" ;;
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
[[ "$(docker inspect -f '{{.State.Health.Status}}' minecraft)" == healthy ]] ||
    fail 1 "minecraft is not healthy; not updating" \
        "the server was running but did not answer as healthy, so it was not updated." "$quiet"
record "before update" ||
    fail 1 "could not record the running versions completely; not updating" \
        "it could not note down which versions run now, so it did not update." "$backup"
"${compose[@]}" pull --quiet minecraft backup ||
    fail $? "" "the new versions could not be downloaded, so this update did not touch the server. It tries again next week." "$quiet"
if ! running; then
    echo "update.sh: minecraft was stopped during the pull; not recreating"
    exit 0
fi
"${compose[@]}" up -d --no-deps --force-recreate --wait --wait-timeout 600 minecraft backup ||
    fail $? "" "the restart of the server and its backup container with their new versions ended with an error." \
        "$backup" "$back"
record "after update" ||
    fail 1 "updated, but could not record the new versions completely" \
        "the server was updated, but its new versions could not be noted down for a later step back." \
        "$backup" "$back"
