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
# - Does not update when compose.yaml sets another Minecraft version than the
#   server runs: a move to a new Minecraft version cannot be undone for the
#   world, so it is done by hand (README, Updates).
# - Judges the result by the server itself: running, healthy, and no plugin
#   that fails to load according to its log and did not before. If it does not
#   pass within 10 minutes, the server goes back on what ran before
#   (./pins.py: its image, Paper build and plugin versions; ./held-back.env
#   holds them until the next week's run tries the newest again), and the
#   owner hears it.
# - A run that is cut off leaves a mark (update-pending in the state folder),
#   and the next run takes it up before anything else (README, Updates).
# - A message that does not get out is kept (update-unsent) and sent by the
#   next run, with its day.
# - Then ./agent-update.py moves the playit agent to a newer release once that
#   has passed a test, and checks the public address; ./version-notice.py tells
#   the owner, once, when a newer Minecraft version is stable. Both only after
#   a good run, and both say themselves what there is to say.
# - Checks first that the world has a checked backup from the last two days,
#   and says so if not (the run goes on).
# - A run that fails tells the owner (~/.local/bin/host-alert, if the host has
#   it): what happened, whether friends can still join, and what to do. A run
#   that skips says nothing; a good run says only what the owner should know
#   (no fresh backup, a plugin that fails already, a new playit agent, a new
#   Minecraft version).
set -euo pipefail

# The owner hears of a run that fails, in words that need no knowledge of this
# script: what happened, how the server was when that was written, what to do.
look="journalctl --user -u minecraft-update"
alert=$HOME/.local/bin/host-alert
told= delivered= text= unsent= kept= saved=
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
    if [ $# -gt 0 ]; then what=("$@") text= delivered= kept=; fi
    told=1
    if [ -x "$alert" ]; then
        [ -n "$text" ] || write "${what[@]}"
        [ -n "$kept" ] || keep "$text"
    fi
    # What waited for the message to be safe is done now: see $saved.
    if [ -n "$saved" ]; then
        "$saved"
        saved=
    fi
    [ -x "$alert" ] || return 0
    if "$alert" minecraft "$text"; then
        delivered=1
        unkeep
    else
        echo "update.sh: the message to the owner was not sent" >&2
    fi
}
# keep TEXT, unkeep: a message is kept in $unsent (a line: its day, a tab, the
# text) from before it is sent until it has got out, so that the next run
# sends what a run could not send, or was cut off while sending.
keep() {
    kept="$(date '+%Y-%m-%d')"$'\t'"$1"
    [ -z "$unsent" ] || printf '%s\n' "$kept" >>"$unsent" || true
}
unkeep() {
    [ -n "$unsent" ] && [ -e "$unsent" ] || return 0
    { grep -v -x -F -- "$kept" "$unsent" || true; } >"$unsent.new" && mv -f -- "$unsent.new" "$unsent"
    [ -s "$unsent" ] || rm -f -- "$unsent"
}
# $saved: a command for tell to run once the message it sends is kept (or
# there is nobody to tell). The mark of an unfinished run is cleared that way,
# not before: a run that is cut off between a verdict and its message must
# leave either the mark or the message.
unmark() { rm -f -- "$pending"; }
mark_told() { echo "${phase:-update}${again:+ again} told" >"$pending"; }
# fail STATUS LOG-TEXT WHAT IF-HEALTHY [IF-NOT]: a line in the log (if any), the
# message, and the run ends with STATUS.
fail() {
    [ -z "$2" ] || echo "update.sh: $2" >&2
    tell "${@:3}"
    exit "$1"
}
# warn TEXT: a message that does not end the run, sent once.
warn() {
    local was=$kept
    echo "update.sh: $1" >&2
    [ -x "$alert" ] || return 0
    keep "Minecraft server's weekly update: $1 Details: $look"
    if "$alert" minecraft "Minecraft server's weekly update: $1 Details: $look"; then
        unkeep
    else
        echo "update.sh: the message to the owner was not sent" >&2
    fi
    kept=$was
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
# Messages of earlier runs that did not get out then come first, each with
# its day (the newest ten, should nothing ever get out).
unsent=$state/update-unsent
if [ -s "$unsent" ] && [ -x "$alert" ]; then
    left=
    while IFS=$'\t' read -r day old; do
        [ -n "$old" ] || continue
        "$alert" minecraft "${old/#"Minecraft server's weekly update: "/"Minecraft server's weekly update: on $day (this did not get out then): "}" ||
            left+="$day"$'\t'"$old"$'\n'
    done < <(tail -n 10 -- "$unsent")
    if [ -n "$left" ]; then
        printf '%s' "$left" >"$unsent.new" && mv -f -- "$unsent.new" "$unsent"
        echo "update.sh: a message of an earlier run still cannot be sent" >&2
    else
        rm -f -- "$unsent"
    fi
fi

# running [FIRST]: 0 if the server runs, 1 if it is stopped. A state that
# cannot be read (Docker unreachable, no such container) ends the run with an
# error (after FIRST, if given) rather than passing for a deliberate stop.
running() {
    local r unknown
    r=$(docker inspect -f '{{.State.Running}}' minecraft) || r=
    case $r in
    true) return 0 ;;
    false) return 1 ;;
    esac
    [ -z "${1:-}" ] || "$1" || true
    unknown="it could not find out whether the server runs, so it did not update it.${names:-}"
    if [ -z "$r" ]; then
        fail 1 "cannot read the server's state; not updating" "$unknown" "$quiet"
    fi
    fail 1 "unexpected state '$r' for minecraft; not updating" "$unknown" "$quiet"
}

# Appends one complete record, or returns 1 and appends nothing. Complete
# (checked in python3): each container's image has a full sha256 digest from
# its expected repository; the Paper manifest has a positive integer build
# (not a boolean) and a list of jar names; the plugin manifest has a list of
# files, at least one for each plugin the server was started with (those
# marked optional with a ? aside). For people: what a step back needs is in
# ./pins.py's own record.
record() {
    local out c image d paper plugins env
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
    env=$(docker inspect -f '{{json .Config.Env}}' minecraft) || return 1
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
env = dict(item.split("=", 1) for item in json.loads(sys.argv[5]))
wanted = [e for e in re.split(r"[,\n]", env.get("MODRINTH_PROJECTS", "")) if e.strip()]
if len(files) < len([e for e in wanted if "?" not in e]):
    sys.exit("fewer plugin files than plugins")
' "${digests[0]}" "${digests[1]}" "$paper" "$plugins" "$env" || return 1
    out+="$paper"$'\n'"$plugins"$'\n'
    printf '%s' "$out" >>"$state/versions.log"
}

pins=$HOME/minecraft/pins.py
held=$HOME/minecraft/held-back.env
# What a step back goes back to: the record of what ran before the last update
# that restarted the server. A run notes what runs in $next first, which takes
# $before's place only when the run restarts the server: until then the way
# back by hand (README) is still the one of the last real update. $rec is the
# record of what runs at this moment.
before=$state/before.json
next=$state/next.json
rec=$before
# Lines of the server's log that said, before the update, that a plugin failed
# to load: those are not the update's doing.
known=$state/before.errors
# There from just before the new images are downloaded until the server has
# been judged or put back, and it says what was under way: "pull" (the image
# names may point at newer images, nothing else has changed), "update" or
# "back"; then "again" if the server was held back before that run already,
# and "told" once the owner has heard that the server does not run. A run
# that is cut off in between leaves it, and the next run takes it up from
# there before anything else.
pending=$state/update-pending
up=0 again= names=

# plugin_errors: sets $errors to the lines of the server's log since its start
# that say a plugin failed to load (Paper's own error lines; chat cannot pass
# for one, it is not logged as an error), without their time and with every
# version and number replaced, so that the same plugin failing in another
# version is the same line. Returns 1 if the log cannot be read.
errors=
plugin_errors() {
    local since out
    errors=
    since=$(timeout --kill-after=5 20 docker inspect -f '{{.State.StartedAt}}' minecraft) || return 1
    # sed reads the whole log, so docker logs is never cut off by a pipe.
    out=$({
        timeout --kill-after=5 60 docker logs --since "$since" minecraft 2>&1 |
            sed -n -E 's/^\[[0-9:]+ ERROR\]: (.*(Error occurred while enabling |Error occurred \(in the plugin loader\) while enabling |Ambiguous plugin name |Could not load '"'"'|Could not load plugin '"'"').*)$/\1/p' |
            sed -E 's/ v[0-9][^ ]*/ vN/g; s/[0-9]+([._-][0-9]+)*/N/g' | sort -u
        echo "status ${PIPESTATUS[0]}"
    })
    [[ $out == *"status 0" ]] || return 1
    errors=${out%status 0}
    errors=${errors%$'\n'}
}

# judge: 0 if the server runs, is healthy, no plugin fails to load that did
# not fail before the update (the health check only asks whether the game
# port answers), and the backup container is alive (running, or being
# restarted by Docker: its guard ends it on purpose when a backup would come
# too soon after the last). Else 1, with what was seen in $judged, and $final
# set if a later look cannot give another answer (a server that is starting,
# not healthy yet or restarting may still come up; Docker may answer next
# time).
judged= final=
judge() {
    local now
    final=
    judged="Docker gave no answer"
    now=$(timeout --kill-after=5 20 docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' minecraft) || return 1
    case $now in
    "running healthy") ;;
    "running starting" | "running unhealthy" | restarting\ *)
        judged="it did not answer as healthy (it is: $now)"
        return 1 ;;
    *)
        judged="it did not answer as healthy (it is: $now)"
        final=1
        return 1 ;;
    esac
    judged="its log could not be read"
    plugin_errors || return 1
    [ -e "$known" ] || : >"$known"
    judged="a plugin failed to load"
    if [ -n "$errors" ] && [ -n "$(printf '%s\n' "$errors" | grep -v -x -F -f "$known")" ]; then
        final=1
        return 1
    fi
    judged="its backup container could not be looked at"
    now=$(timeout --kill-after=5 20 docker inspect -f '{{.State.Status}}' minecraft-backup 2>/dev/null) || return 1
    case $now in
    running | restarting) ;;
    created)
        judged="its backup container has not started (it is: $now)"
        return 1 ;;
    *)
        judged="its backup container does not run (it is: $now), so the world would get no new backups"
        final=1
        return 1 ;;
    esac
    judged=
}
# await SECONDS: judge, and again every 5 s for that long while the answer
# may still change. This is the wait for a server that was just made anew
# (compose's own --wait is not used: the image calls a server unhealthy about
# three minutes after its start, which may end that wait): a slow first start
# (a new Paper build to patch, slow downloads) has the 10 minutes it is
# promised, and one look that Docker did not answer undoes no update.
# Bounded twice: by the looks, and by the clock (a look that Docker does not
# answer takes up to 25 s itself).
await() {
    local looks=$(($1 / 5)) end=$((SECONDS + $1)) i
    for ((i = 0; ; i++)); do
        ! judge || return 0
        if [ -n "$final" ] || [ "$i" -ge "$looks" ] || [ "$SECONDS" -ge "$end" ]; then return 1; fi
        sleep 5
    done
}

# recreate SERVICE...: the update's recreate. It returns once the containers
# are started, and $since counts from then (stopping the old server takes its
# own time): whether the start worked is judged by the server itself
# afterwards (await). It never downloads an image itself (--pull never): the
# update has done that before, and a step back must start what the image
# names were just pointed back at.
since=0
recreate() {
    local status=0
    "${compose[@]}" up -d --no-deps --pull never --force-recreate "$@" || status=$?
    since=$SECONDS
    return "$status"
}

# same_version DOING SAID FIRST: the run ends here (after FIRST, which gets
# pins.py's status), with SAID to the owner, unless compose.yaml still sets
# the Minecraft version of the record: neither the update nor a step back may
# move the world to another one.
same_version() {
    local status=0
    "$pins" same-version "$rec" || status=$?
    [ "$status" -eq 0 ] || "$3" "$status" || true
    case $status in
    0) return 0 ;;
    3) fail 1 "compose.yaml sets another Minecraft version than the record's; $1" \
        "$2 compose.yaml sets another Minecraft version than the one the server ran, and a move to another Minecraft version cannot be undone for the world: that is done by hand (~/minecraft/README.md, Updates).$names" "$quiet" ;;
    *) fail 1 "could not compare compose.yaml's Minecraft version with the record's; $1" \
        "$2 it could not make sure that compose.yaml still sets the Minecraft version the server ran.$names" "$quiet" ;;
    esac
}
# moved STATUS: the owner has set another Minecraft version (3), so this
# update's record is of no use any more: a cut-off run has nothing to take up,
# and a hold with the old version's Paper build and plugins must not be there
# for the next start. The move by hand decides from here.
moved() { [ "$1" -ne 3 ] || rm -f -- "$pending" "$held"; }
# unpull: the image names point at what runs again. A run that ends between
# its pull and its restart must not leave them on the newest: a restart by
# hand would then take those, also on a server that is held back. If that
# fails, the mark stays for the next run, and $names says it to the owner.
unpull() {
    if "$pins" restore-images "$rec"; then
        rm -f -- "$pending"
        return 0
    fi
    names=" The image names could not be pointed back at the versions that run, though: a restart of the server by hand may take newer ones until next week's run sets that right."
    echo "update.sh: could not point the image names back at what runs" >&2
    return 1
}

# step_back WHY: put the server back on what ran before this run's update
# (the record in $before), check it, tell the owner, and end the run: with
# the status of the update's own restart if that failed, else with 1.
step_back() {
    local why=$1 left back=0 code=1 what not ending loose check=0 passed try maybe=
    rec=$before
    [ "$up" -eq 0 ] || code=$up
    what="after its update the server did not pass its check ($why)"
    not="$what, but it was not put back on what ran before:"
    echo "update.sh: $why; putting the server back on what ran before" >&2
    echo "back${again:+ again}" >"$pending"
    same_version "not putting the server back" "$not" moved
    if ! "$pins" hold "$before" || ! "$pins" restore-images "$before"; then
        rm -f -- "$held" # no hold without a step back; the next run tries again
        fail "$code" "could not put the server back" \
            "$what, and it could not put the server back on what ran before." "It needs a look." ""
    fi
    # Once more right before each restart, as before the update's own.
    same_version "not putting the server back" "$not" moved
    recreate minecraft backup || back=$?
    passed=1
    await $((since + 600 - SECONDS)) || passed=
    # Jars that the failed start downloaded before it failed are in no
    # manifest: with them the server could load two versions of one plugin.
    # Asked once the server that was put back has had its start (it installs
    # its plugins and rewrites its manifest then), whatever that start's
    # result; a look that fails is tried again. What stays unseen here shows
    # in pins.py check below, which compares every jar.
    left=
    for try in 1 2 3; do
        if left=$("$pins" strays "$before" --remove 2>/dev/null); then break; fi
        # It may have removed one before it failed: the server is started
        # once more in any case.
        left= maybe=1
        sleep 5
    done
    if [ -n "$left" ] || [ -n "$maybe" ]; then
        echo "update.sh: removed plugin jars the failed start had left:" ${left:-"(not known: the look for them failed)"} >&2
        same_version "not restarting the server once more" \
            "$what, so it put the server back on what ran before the update, but left out its last restart:" moved
        recreate minecraft || back=$?
        passed=1
        await $((since + 600 - SECONDS)) || passed=
    fi
    if [ -z "$passed" ]; then
        # Said, and done with: the next run is an ordinary one, which does not
        # update a server that is not healthy.
        saved=unmark
        fail "$code" "minecraft does not pass after the step back either ($judged)" \
            "$what, and after it tried to put the server back on what ran before, the server does not pass either ($judged)." "It needs a look." ""
    fi
    record "after the step back" || echo "update.sh: could not note the step back in versions.log" >&2
    "$pins" check "$before" || check=$?
    saved=unmark # the step back is done once its message is safe
    case $check in
    0) ;;
    5) fail "$code" "" "$what, so it put the server back on what ran before the update, but not exactly: the details say what differs." \
        "It needs a look when convenient." ;;
    *) fail "$code" "" "$what, so it put the server back on what ran before the update. Whether everything is exactly as before could not be checked, though." \
        "It needs a look when convenient." ;;
    esac
    [ "$back" -eq 0 ] ||
        fail "$code" "" "$what, so it put the server back on what ran before the update; the restart for that ended with an error, though." "$backup"
    loose=$("$pins" unpinned "$before" | tr '\n' ' ') || loose=
    loose=${loose% }
    [ -z "$loose" ] || loose=" A restart of the server may take a newer version of what could not be held, though: $loose."
    ending="Nothing to do: it stays on these versions this week, and next Monday the update tries the newest again.$loose"
    [ -z "$again" ] || ending="It was held back before this run as well (~/minecraft/held-back.env), so it needs a look: the newest versions do not pass here.$loose"
    fail "$code" "" "$what, so it put the server back on what ran before the update." "$ending"
}

# The agent that ./.env names is the one that runs, also after a run that was
# cut off during a trial of a newer one: before anything that can end this
# run. An agent that was stopped on purpose stays stopped.
settle=0
"$HOME/minecraft/agent-update.py" settle || settle=$?
case $settle in
0) ;;
6) warn "a change of the playit agent (the tunnel friends join through) was left unfinished earlier, and it could not be finished now. If friends cannot join, it needs a look: mc-stack logs playit. The next weekly update tries that again." ;;
*) echo "update.sh: agent-update.py settle ended with $settle" >&2 ;;
esac

# A run that was cut off, before anything else, also before the look whether
# the server runs. During its download: the image names go back to what runs.
# Later: the server that run left is judged now, as it would have been, and a
# step back that was cut off is done again. A server that does not run is not
# started, because it may have been stopped on purpose since: the owner hears
# it once, and the server is judged in the first run that finds it running.
if [ -e "$pending" ]; then
    phase= rest= heard=
    read -r phase rest <"$pending" || true
    [[ " $rest " != *" told "* ]] || heard=1
    [[ " $rest " != *" again "* ]] || again=1
    echo "update.sh: the last run was cut off (during: ${phase:-update}); taking it up" >&2
    if [ "$phase" = pull ]; then
        [ ! -e "$next" ] || rec=$next
        # With the server running this run downloads again anyway; with it
        # stopped, names that stay on the newer images wait for a start by hand.
        if ! unpull && ! running; then
            fail 1 "" "a run of it was cut off while it downloaded new versions, and the server does not run now.$names" ""
        fi
    elif running; then
        [ "$phase" != back ] || step_back "a step back was cut off"
        since=$SECONDS
        await 600 || step_back "$judged, after a run that was cut off"
        rm -f -- "$pending"
        again= # that try has passed after all: what follows is a run of its own
    elif [ -n "$heard" ]; then
        echo "update.sh: minecraft is not running; skipping"
        exit 0
    else
        # Said once: the message is kept until it has got out (tell).
        saved=mark_told
        fail 1 "after a run that was cut off the server does not run; not starting it" \
            "a run of it was cut off in the middle of an update, and the server does not run now. It did not start it, because you may have stopped it yourself." \
            "" "To start it: mc-stack up -d. The next weekly update then checks first whether the versions it was left on work, and puts it back on the earlier ones if not."
    fi
fi

if ! running; then
    echo "update.sh: minecraft is not running; skipping"
    exit 0
fi
# The world's backups: the newest archive the guard has checked must be from
# the last two days. Says so if not; the update goes on either way.
newest=$(timeout --kill-after=5 30 docker exec minecraft-backup find /backups -maxdepth 1 -name '*.tar.zst.ok' -mmin -2880 2>/dev/null) || newest=
if [ -z "$newest" ]; then
    warn "the world has had no checked backup for two days or more (or the backups cannot be looked at), so a backup should be taken soon. It needs a look: mc-stack logs backup. This alone does not stop the update."
fi
held_note=
[ ! -e "$held" ] || held_note=" The server is held on earlier versions (~/minecraft/held-back.env)."
[[ "$(docker inspect -f '{{.State.Health.Status}}' minecraft)" == healthy ]] ||
    fail 1 "minecraft is not healthy; not updating" \
        "the server was running but did not answer as healthy, so it was not updated.$held_note" "$quiet"
record "before update" ||
    fail 1 "could not record the running versions completely; not updating" \
        "it could not note down which versions run now, so it did not update." "$backup"
plugin_errors ||
    fail 1 "cannot read the server's log; not updating" \
        "it could not read the server's log, which it needs to judge the update afterwards, so it did not update." "$quiet"
printf '%s\n' "$errors" >"$known"
if [ -n "$errors" ]; then
    warn "a plugin of the server fails to load already, before this update. It needs a look: mc-stack logs minecraft. This alone does not stop the update, and it is not held against the new versions."
fi
# What step_back goes back to, with the plugin versions from Modrinth.
rec=$next
if "$pins" record "$next"; then
    :
else
    case $? in
    3) fail 1 "the Minecraft version in compose.yaml is not the one that runs; not updating" \
        "compose.yaml sets another Minecraft version than the server runs, so it did not update: a move to a new Minecraft version cannot be undone for the world and is done by hand (~/minecraft/README.md, Updates)." \
        "Nothing breaks meanwhile: the server stays on the version it runs." ;;
    2) fail 1 "could not ask Docker or Modrinth; not updating" \
        "it could not look up the plugin versions that run now (Modrinth or Docker did not answer), so it did not update: without them it could not go back if the new versions failed." "$quiet" ;;
    *) fail 1 "could not note down what runs; not updating" \
        "it could not note down which versions run now, so it did not update." "$backup" ;;
    esac
fi
echo pull >"$pending"
pulled=0
"${compose[@]}" pull --quiet minecraft backup || pulled=$?
if [ "$pulled" -ne 0 ]; then
    unpull || true
    fail "$pulled" "" "the new versions could not be downloaded, so this update did not touch the server. It tries again next week.$names" "$quiet"
fi
# last_look: the run ends here unless the server still runs and compose.yaml
# still sets its Minecraft version: the weekly run restarts no server that was
# stopped meanwhile, and never moves one to another Minecraft version.
last_look() {
    if ! running unpull; then
        echo "update.sh: minecraft was stopped during the pull; not recreating"
        unpull ||
            fail 1 "" "the server was stopped while the update downloaded new versions, so nothing was restarted.$names" ""
        exit 0
    fi
    same_version "not restarting" "the new versions were downloaded, but it did not restart the server:" unpull
}
last_look
# What runs now is what a step back will go back to, so its images must keep
# a name once no container uses them any more. They get one of their own
# first (:wangcraft-next), which takes nothing from the images of $before: a
# run that ends before its restart leaves the way back by hand whole. Before
# that, :wangcraft-before is made sure of once more (a run may have failed to
# move it).
[ ! -e "$before" ] || "$pins" keep-images "$before" ||
    echo "update.sh: could not make sure of the names of the images of before.json" >&2
if ! "$pins" keep-images "$next" next; then
    unpull || true
    fail 1 "could not keep the images that run; not updating" \
        "the new versions were downloaded, but it could not keep a copy of what runs now, so it did not restart the server.$names" "$quiet"
fi
last_look # once more, right before the restart: nothing but two renames follow
# From here on the versions change, and the record of what ran until now
# takes $before's place.
mv -f -- "$next" "$before"
rec=$before
# A hold from an earlier step back ends here: this is its next try.
[ ! -e "$held" ] || again=1
echo "update${again:+ again}" >"$pending"
rm -f -- "$held"
recreate minecraft backup || up=$?
# Now :wangcraft-before can follow; until it has, :wangcraft-next keeps them.
"$pins" keep-images "$before" ||
    echo "update.sh: could not move the names :wangcraft-before; :wangcraft-next keeps the images" >&2
await $((since + 600 - SECONDS)) || step_back "$judged"
[ "$up" -eq 0 ] ||
    fail "$up" "" "the restart of the server and its backup container with their new versions ended with an error." \
        "$backup" "$back"
record "after update" ||
    fail 1 "updated, but could not record the new versions completely" \
        "the server was updated, but its new versions could not be noted down for a later step back." \
        "$backup" "$back"

# The playit agent; it says itself what there is to say. 3: it stopped
# because the server did not answer, 4: it has told the owner of a failure,
# 5: its message about one did not get out (it sends it again next week),
# 6: it left a change of ./.env or of the agent unfinished.
agent=0
"$HOME/minecraft/agent-update.py" || agent=$?
# Said here, by itself: a step back below would end the run without it. With
# tell, so that it is tried again at the end like every message that ends a
# run.
[ "$agent" -ne 6 ] ||
    tell "the server was updated and runs, but a change of the playit agent (the tunnel friends join through) was left unfinished and could not be undone." \
        "Whether friends can join is best tried from your own game; if they cannot, it needs a look: mc-stack logs playit. The next weekly update tries to finish it." \
        "The next weekly update tries to finish the agent's change."
await 30 || step_back "$judged, some minutes after the update"
rm -f -- "$pending"
case $agent in
0) "$HOME/minecraft/version-notice.py" || echo "update.sh: version-notice.py ended with $?" >&2 ;;
3) echo "update.sh: the agent's check stopped while the server did not answer; it answers again" >&2 ;;
4) told=1 delivered=1; exit 1 ;;
6)
    echo "update.sh: agent-update.py left a change of the agent unfinished" >&2
    exit 1 ;;
5) fail 1 "agent-update.py could not send its message" \
    "the server was updated and runs. The check of the playit agent (the tunnel friends join through) found something to tell you, and its own message did not get out; it comes with next week's run." \
    "Whether friends can join is best tried from your own game." ;;
*) fail 1 "agent-update.py ended with $agent" \
    "the server was updated and runs, but the check of the playit agent (the tunnel friends join through) stopped with an error." \
    "Whether friends can join is best tried from your own game." ;;
esac
