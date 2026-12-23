#!/usr/bin/env bash
# Tests for minecraft/update.sh that touch nothing real: docker and the host's
# host-alert are stand-ins, and HOME is a temporary folder.
# Run: tests/minecraft-update.sh (exit 0 = all passed).
set -uo pipefail

REPO=$(dirname "$(readlink -f "$0")")/..
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
pass=0 fail=0
zone=UTC
WHO="Minecraft server's weekly update: "
HEX=$(printf 'a%.0s' {1..64})

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }

# A fresh fake HOME with update.sh in it, and the stand-ins. The fake docker
# logs every call to $T/calls. What it answers comes from FAKE_* variables:
#   FAKE_DEAD        every call fails
#   FAKE_RUNNING     the server's State.Running (default true)
#   FAKE_HEALTH      its health before the recreate (default healthy)
#   FAKE_HEALTH_UP   its health after it (default healthy)
#   FAKE_PAPER       its Paper manifest (default: a complete one)
#   FAKE_PULL, FAKE_UP   exit status of compose pull and compose up
#   FAKE_UP_SECONDS  compose up takes that long
#   FAKE_STOP_AT_PULL    the server is stopped once the pull has run
#   FAKE_EXEC_UP     exit status of docker exec after the recreate
#   FAKE_NO_BACKUP   there is no backup container (after the recreate: _UP)
#   FAKE_LOOK_SECONDS    the first look at the server for a message takes that long
# Once one of these asked-for failures has happened:
#   FAKE_HEALTH_LATER    the server's health from then on
#   FAKE_STATUS_LATER    its State.Status from then on (default running)
#   FAKE_DEAD_LATER      every call fails from then on
# The fake host-alert appends "SOURCE|TEXT" to $T/tried at every call and to
# $T/sent when it delivers. FAKE_ALERT is its exit status; FAKE_ALERT_FIRST
# that of its first call only, which takes FAKE_ALERT_SECONDS.
setup() {
    rm -rf "${T:?}/home" "${T:?}/bin"
    rm -f "${T:?}/calls" "${T:?}/sent" "${T:?}/tried" "${T:?}/upped" "${T:?}/pulled" "${T:?}/failed" "${T:?}/looked"
    mkdir -p "$T/home/.local/bin" "$T/home/minecraft" "$T/bin"
    : >"$T/calls"
    : >"$T/sent"
    : >"$T/tried"
    cp "$REPO/minecraft/update.sh" "$T/home/minecraft/update.sh"
    cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE/calls"
[ -z "${FAKE_DEAD:-}" ] || exit 1
[ ! -e "$FAKE/failed" ] || [ -z "${FAKE_DEAD_LATER:-}" ] || exit 1
paper=${FAKE_PAPER:-'{"build":277,"files":["paper-26.3-277.jar"]}'}
asked() { [ "$1" = 0 ] || : >"$FAKE/failed"; exit "$1"; }
health() {
    if [ -e "$FAKE/failed" ] && [ -n "${FAKE_HEALTH_LATER:-}" ]; then
        echo "$FAKE_HEALTH_LATER"
    elif [ -e "$FAKE/upped" ]; then
        echo "${FAKE_HEALTH_UP:-healthy}"
    else
        echo "${FAKE_HEALTH:-healthy}"
    fi
}
case "$1 ${2:-} ${3:-}" in
"inspect -f {{.State.Running}}")
    if [ -n "${FAKE_STOP_AT_PULL:-}" ] && [ -e "$FAKE/pulled" ]; then echo false; else echo "${FAKE_RUNNING:-true}"; fi ;;
"inspect -f {{.State.Health.Status}}") health ;;
"inspect -f {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}")
    if [ -n "${FAKE_LOOK_SECONDS:-}" ] && [ ! -e "$FAKE/looked" ]; then
        : >"$FAKE/looked"
        sleep "$FAKE_LOOK_SECONDS"
    fi
    if [ -e "$FAKE/failed" ]; then
        echo "${FAKE_STATUS_LATER:-running} $(health)"
    else
        echo "running $(health)"
    fi ;;
"inspect -f {{.Image}}")
    if [ "$4" = minecraft-backup ]; then
        [ -z "${FAKE_NO_BACKUP:-}" ] || exit 1
        [ ! -e "$FAKE/upped" ] || [ -z "${FAKE_NO_BACKUP_UP:-}" ] || exit 1
    fi
    echo "sha256:image-of-$4" ;;
"image inspect -f")
    case "$5" in
    *minecraft-backup) echo "[\"itzg/mc-backup@sha256:$HEX\"]" ;;
    *) echo "[\"itzg/minecraft-server@sha256:$HEX\"]" ;;
    esac ;;
"exec minecraft cat")
    [ ! -e "$FAKE/upped" ] || [ -z "${FAKE_EXEC_UP:-}" ] || asked "$FAKE_EXEC_UP"
    case "$4" in
    *papermc*) echo "$paper" ;;
    *) echo '{"files":["plugins/Chunky-Paper-1.5.123.jar","plugins/ViaVersion-5.13.2.jar"]}' ;;
    esac ;;
compose\ *)
    case " $* " in
    *" pull "*) : >"$FAKE/pulled"; asked "${FAKE_PULL:-0}" ;;
    *" up "*)
        : >"$FAKE/upped"
        [ -z "${FAKE_UP_SECONDS:-}" ] || sleep "$FAKE_UP_SECONDS"
        asked "${FAKE_UP:-0}" ;;
    esac ;;
*) echo "fake docker: unexpected call: $*" >&2; exit 97 ;;
esac
exit 0
EOF
    cat >"$T/home/.local/bin/host-alert" <<'EOF'
#!/usr/bin/env bash
first=
[ -s "$FAKE/tried" ] || first=1
printf '%s|%s\n' "$1" "$2" >>"$FAKE/tried"
status=${FAKE_ALERT:-0}
if [ -n "$first" ]; then
    [ -z "${FAKE_ALERT_SECONDS:-}" ] || sleep "$FAKE_ALERT_SECONDS"
    status=${FAKE_ALERT_FIRST:-$status}
fi
[ "$status" != 0 ] || printf '%s|%s\n' "$1" "$2" >>"$FAKE/sent"
exit "$status"
EOF
    chmod +x "$T/bin/docker" "$T/home/.local/bin/host-alert"
}

# run_update [VAR=value ...]: one run in the fake world; its status in $status,
# its output in $T/out.
run_update() {
    env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" "$@" \
        bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1
    status=$?
}
sent() { wc -l <"$T/sent"; }
# twice NAME: two tries, and both with the same source and text.
twice() {
    if [ "$(wc -l <"$T/tried")" = 2 ] && [ "$(sort -u "$T/tried" | wc -l)" = 1 ]; then
        ok "$1"
    else
        bad "$1" "$(cat "$T/tried")"
    fi
}
called() { grep -c -- "$1" "$T/calls"; }
records() {
    local log=$T/home/.local/state/minecraft/versions.log
    if [ -e "$log" ]; then grep -c '^== ' "$log" || true; else echo 0; fi
}

# expect NAME STATUS MESSAGES [TEXT...]: the last run ended so, sent that many
# messages, and the one it sent says each TEXT. Every message starts by saying
# what it is about and ends with where the details are.
expect() {
    local name=$1 want=$2 messages=$3 why="" text
    shift 3
    [ "$status" = "$want" ] || why="status $status, expected $want"
    [ "$(sent)" = "$messages" ] || why="$why; $(sent) messages, expected $messages"
    if [ "$(sent)" != 0 ] && grep -Eqv "^minecraft\\|$WHO.* Checked at [0-9]{1,2}:[0-9]{2} [AP]M [A-Z]+: .* Details: journalctl --user -u minecraft-update\$" "$T/sent"; then
        why="$why; a message does not start or end as every message must, or lacks the time of its look"
    fi
    for text; do
        # "M ?M" at a text's start stands for the end of that time.
        text=${text/#"M ?M"/"M $(TZ=$zone date +%Z)"}
        grep -qF -- "$text" "$T/sent" || why="$why; no message says: $text"
    done
    if [ -z "$why" ]; then ok "$name"; else bad "$name" "$why: $(tail -n 3 "$T/out" | tr '\n' ' ') $(cat "$T/sent")"; fi
}
# logged NAME TEXT: the run's own line in the log, for whoever reads the
# journal when no message came.
logged() {
    if grep -qF -- "update.sh: $2" "$T/out"; then ok "$1"; else bad "$1" "no such line in the log: $(cat "$T/out")"; fi
}
# never NAME TEXT: no message says that.
never() {
    if grep -qF -- "$2" "$T/sent"; then bad "$1" "a message says: $2: $(cat "$T/sent")"; else ok "$1"; fi
}
HEALTHY="M ?M: the server runs and answers as healthy."
DOWN="M ?M: the server runs but does not answer as healthy"
UNKNOWN="M ?M: whether the server runs is not known from here"
BACK="How to go back to last week's versions: ~/minecraft/README.md, Updates."

# 1. A good run: these steps in this order, two records, and not a word.
setup
run_update
expect "a good run says nothing" 0 0
c="docker compose -p minecraft -f $T/home/minecraft/compose.yaml"
look=$(printf '%s\n' \
    "docker inspect -f {{.Image}} minecraft" \
    "docker image inspect -f {{json .RepoDigests}} sha256:image-of-minecraft" \
    "docker inspect -f {{.Image}} minecraft-backup" \
    "docker image inspect -f {{json .RepoDigests}} sha256:image-of-minecraft-backup" \
    "docker exec minecraft cat /data/.papermc-manifest.json" \
    "docker exec minecraft cat /data/.modrinth-manifest.json")
printf '%s\n' \
    "docker inspect -f {{.State.Running}} minecraft" \
    "docker inspect -f {{.State.Health.Status}} minecraft" \
    "$look" \
    "$c pull --quiet minecraft backup" \
    "docker inspect -f {{.State.Running}} minecraft" \
    "$c up -d --no-deps --force-recreate --wait --wait-timeout 600 minecraft backup" \
    "$look" >"$T/want"
if cmp -s "$T/want" "$T/calls" && [ "$(records)" = 2 ]; then
    ok "a good run: exactly the known steps, in order, and a record before and after"
else
    bad "a good run: exactly the known steps, in order, and a record before and after" "$(records) records; $(diff "$T/want" "$T/calls" | head -6 | tr '\n' ' ')"
fi

# 2. A deliberate stop stays stopped, silently.
setup
run_update FAKE_RUNNING=false
expect "a stopped server is left alone, without a message" 0 0
logged "a stopped server: the log says why nothing was done" "minecraft is not running; skipping"
[ "$(called compose)" = 0 ] && ok "a stopped server: nothing is pulled or started" \
    || bad "a stopped server: nothing is pulled or started" "$(cat "$T/calls")"

# 3. A restore holds the lock: skipped, silently.
setup
mkdir -p "$T/home/.local/state/minecraft"
(
    flock 8
    run_update
    echo "$status" >"$T/status"
) 8>>"$T/home/.local/state/minecraft/maintenance.lock"
status=$(cat "$T/status")
expect "a restore's lock: the run is skipped, without a message" 0 0
logged "a restore's lock: the log says why nothing was done" "a restore holds the maintenance lock; skipping this run"
[ "$(called docker)" = 0 ] && ok "a restore's lock: Docker is not touched" \
    || bad "a restore's lock: Docker is not touched" "$(cat "$T/calls")"

# 4. Docker does not answer: nothing is known, and the message says so.
setup
run_update FAKE_DEAD=1
expect "Docker does not answer: said, with what is not known" 1 1 \
    "it could not find out whether the server runs, so it did not update it." "$UNKNOWN"
[ "$(called compose)" = 0 ] && ok "Docker does not answer: no pull, no recreate" \
    || bad "Docker does not answer: no pull, no recreate" "$(cat "$T/calls")"
logged "Docker does not answer: the log has its line" "cannot read the server's state; not updating"

# 5. A state Docker should never report.
setup
run_update FAKE_RUNNING=maybe
expect "an unknown state: said, and nothing is changed" 1 1 "it could not find out whether the server runs" "$HEALTHY"
logged "an unknown state: the log has its line" "unexpected state 'maybe' for minecraft; not updating"

# 6. The server runs, but is not healthy.
setup
run_update FAKE_HEALTH=unhealthy
expect "an unhealthy server is not updated, and the owner hears how it is now" 1 1 \
    "the server was running but did not answer as healthy, so it was not updated." \
    "$DOWN (it is: unhealthy), so friends may be unable to join. It needs a look"
[ "$(called compose)" = 0 ] && ok "an unhealthy server: no pull, no recreate" \
    || bad "an unhealthy server: no pull, no recreate" "$(cat "$T/calls")"
never "an unhealthy server: nobody is told that nothing is to do" "Nothing to do"
logged "an unhealthy server: the log has its line" "minecraft is not healthy; not updating"

# 7. What runs cannot be noted down.
setup
run_update FAKE_PAPER='{"build":true,"files":["paper.jar"]}'
expect "an incomplete record: no update, and nothing to do while the server is healthy" 1 1 \
    "it could not note down which versions run now, so it did not update." \
    "$HEALTHY Check that the backup container runs, though"
never "an incomplete record: nobody is told that nothing is to do" "Nothing to do"
[ "$(called compose)" = 0 ] && [ "$(records)" = 0 ] && ok "an incomplete record: nothing pulled, nothing recorded" \
    || bad "an incomplete record: nothing pulled, nothing recorded" "$(records) records; $(cat "$T/calls")"
logged "an incomplete record: the log has its line" "could not record the running versions completely; not updating"

# 8. The pull fails: Docker's own status ends the run, as it did.
setup
run_update FAKE_PULL=137
expect "a failed download: the server is not touched, and the run ends with Docker's status" 137 1 \
    "the new versions could not be downloaded, so this update did not touch the server. It tries again next week." \
    "$HEALTHY Nothing to do unless this comes again next week."
[ "$(called ' up ')" = 0 ] && ok "a failed download: nothing is recreated" \
    || bad "a failed download: nothing is recreated" "$(cat "$T/calls")"

# 9. The pull fails, and the server has gone down meanwhile: not "nothing to do".
setup
run_update FAKE_PULL=1 FAKE_HEALTH_LATER=unhealthy
expect "a failed download with the server down by then: the message is about now" 1 1 \
    "$DOWN (it is: unhealthy), so friends may be unable to join."
never "a failed download with the server down by then: nobody is told that nothing is to do" "Nothing to do"

# 9b. The same with a server that has stopped: Docker still calls a stopped
#     container healthy if that was its last word.
setup
run_update FAKE_PULL=1 FAKE_STATUS_LATER=exited
expect "a failed download with the server stopped by then: said as stopped" 1 1 \
    "the server is not running (it is: exited), so friends cannot join."
never "a failed download with the server stopped by then: not called healthy" "answers as healthy"

# 10. Somebody stops the server during the pull: left stopped, silently.
setup
run_update FAKE_STOP_AT_PULL=1
expect "stopped during the pull: left alone, without a message" 0 0
logged "stopped during the pull: the log says why nothing was done" "minecraft was stopped during the pull; not recreating"
[ "$(called ' up ')" = 0 ] && ok "stopped during the pull: nothing is recreated" \
    || bad "stopped during the pull: nothing is recreated" "$(cat "$T/calls")"

# 11. The server does not come back.
setup
run_update FAKE_UP=3 FAKE_HEALTH_UP=starting
expect "the server does not come back: said, with how to go back, and Docker's status" 3 1 \
    "the restart of the server and its backup container with their new versions ended with an error." \
    "$DOWN (it is: starting), so friends may be unable to join. It needs a look: mc-stack ps and mc-stack logs minecraft. $BACK"

# 12. The restart ends with an error and Docker answers nothing after it.
setup
run_update FAKE_UP=1 FAKE_DEAD_LATER=1
expect "a failed restart and a silent Docker: the message says what is not known" 1 1 "$UNKNOWN"
never "a failed restart and a silent Docker: the server is not called down" "does not answer as healthy"

# 13. The restart reports an error, but the server is healthy (the backup
#     container, for one).
setup
run_update FAKE_UP=1
expect "an error with a healthy server: said so, with the backup container to look at" 1 1 \
    "$HEALTHY Check that the backup container runs, though (mc-stack ps): without it the world gets no new backups."
never "an error with a healthy server: no promise that friends get through" "friends"

# 14. Updated, but the new versions cannot be noted down.
setup
run_update FAKE_EXEC_UP=1
expect "updated but not recorded: said, with nothing to do while the server is healthy" 1 1 \
    "the server was updated, but its new versions could not be noted down for a later step back." \
    "$HEALTHY Check that the backup container runs, though"
never "updated but not recorded: nobody is told that nothing is to do" "Nothing to do"
[ "$(records)" = 1 ] && ok "updated but not recorded: the record from before stays" \
    || bad "updated but not recorded: the record from before stays" "$(records) records"
logged "updated but not recorded: the log has its line" "updated, but could not record the new versions completely"

# 15. The same, because the server has gone down right after its restart.
setup
run_update FAKE_EXEC_UP=1 FAKE_HEALTH_LATER=unhealthy
expect "updated and down again: the message is about now, with how to go back" 1 1 "$DOWN (it is: unhealthy)" "$BACK"
never "updated and down again: nobody is told that nothing is to do" "Nothing to do"

# 15b. There is no backup container, before or after: the server may be fine,
#      but the owner must not be told that nothing is to do.
setup
run_update FAKE_NO_BACKUP=1
expect "no backup container: no update, and the owner is pointed to it" 1 1 "$HEALTHY Check that the backup container runs"
[ "$(called compose)" = 0 ] && ok "no backup container: nothing is pulled or recreated" \
    || bad "no backup container: nothing is pulled or recreated" "$(cat "$T/calls")"
setup
run_update FAKE_NO_BACKUP_UP=1
expect "the backup container is gone after the update: the owner is pointed to it" 1 1 \
    "the server was updated" "$HEALTHY Check that the backup container runs"
never "the backup container is gone after the update: nobody is told that nothing is to do" "Nothing to do"

# 16. An error nobody foresaw: the state folder cannot be made.
setup
run_update XDG_STATE_HOME=/proc/nowhere
if [ "$status" != 0 ]; then
    expect "an unforeseen error: the owner hears that the run stopped" "$status" 1 "it stopped before it was done (status $status)."
else
    bad "an unforeseen error: the owner hears that the run stopped" "the run ended with 0"
fi

# 17. Stopped by a signal in the middle of the restart (a stop of the unit, its
#     time limit): said as well, and the status is the signal's.
setup
env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" FAKE_UP_SECONDS=30 \
    setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -e "$T/upped" ] && break; sleep 0.1; done
kill -TERM -- "-$pid" 2>/dev/null
wait "$pid"
status=$?
expect "stopped by a signal: the owner hears that the run stopped, and to check the backups" 143 1 \
    "it stopped before it was done (status 143)." \
    "$HEALTHY How far it got is in the details. Check that the backup container runs"

# 18. A host without host-alert: the run fails as before, and nothing else.
setup
rm "$T/home/.local/bin/host-alert"
run_update FAKE_HEALTH=unhealthy
[ "$status" = 1 ] && grep -q "minecraft is not healthy; not updating" "$T/out" \
    && ok "without host-alert the run fails with its line in the log" \
    || bad "without host-alert the run fails with its line in the log" "status $status: $(cat "$T/out")"
[ "$(called 'State.Status')" = 0 ] && ok "without host-alert nothing is looked up for a message" \
    || bad "without host-alert nothing is looked up for a message" "$(cat "$T/calls")"

# 19. host-alert cannot send: tried once more at the end, logged, and the
#     run's status stays the failure's.
setup
run_update FAKE_PULL=5 FAKE_ALERT=1
[ "$status" = 5 ] && [ "$(sent)" = 0 ] && grep -q "the message to the owner was not sent" "$T/out" \
    && ok "a message that cannot be sent: logged, the status unchanged" \
    || bad "a message that cannot be sent: logged, the status unchanged" "status $status: $(cat "$T/out")"
twice "a message that cannot be sent: two tries with the same text"

# 20. The first try fails, the second gets through: one message, the same text.
setup
run_update FAKE_PULL=5 FAKE_ALERT_FIRST=1
expect "a message that gets through at the second try is sent once" 5 1 "the new versions could not be downloaded"
twice "a message that gets through at the second try: two tries with the same text"

# 21. The unit's time limit ends the run while the message is on its way: the
#     try that was cut off is repeated, and the message arrives.
setup
env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" FAKE_PULL=5 FAKE_ALERT_SECONDS=30 \
    setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -s "$T/tried" ] && break; sleep 0.1; done
kill -TERM -- "-$pid" 2>/dev/null
wait "$pid"
status=$?
expect "cut off while the message is on its way: it is sent again and arrives" 143 1 "the new versions could not be downloaded"
twice "cut off while the message is on its way: two tries with the same text"
[ "$(called 'State.Status')" = 1 ] && ok "cut off while the message is on its way: not a new look" \
    || bad "cut off while the message is on its way: not a new look" "$(called 'State.Status') looks"

# 22. Stopped by a signal, and the first try to say so fails: tried again.
setup
env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" FAKE_UP_SECONDS=30 FAKE_ALERT_FIRST=1 \
    setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -e "$T/upped" ] && break; sleep 0.1; done
kill -TERM -- "-$pid" 2>/dev/null
wait "$pid"
status=$?
expect "stopped by a signal with a first try that fails: the message arrives" 143 1 "it stopped before it was done (status 143)."
twice "stopped by a signal with a first try that fails: two tries with the same text"

# 23. The time limit ends the run during the look at the server for the
#     message: nothing half-written goes out; the message is written again.
setup
env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" FAKE_PULL=5 FAKE_LOOK_SECONDS=30 \
    setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -e "$T/looked" ] && break; sleep 0.1; done
kill -TERM -- "-$pid" 2>/dev/null
wait "$pid"
status=$?
expect "cut off during the look for the message: a whole message arrives" 143 1 \
    "the new versions could not be downloaded" "$HEALTHY"
[ "$(wc -l <"$T/tried")" = 1 ] && ok "cut off during the look for the message: nothing half-written was sent" \
    || bad "cut off during the look for the message: nothing half-written was sent" "$(cat "$T/tried")"

# 24. An unforeseen error, and the unit is stopped while its message is on the
#     way: the sending is not cut off any more, and the status is the error's.
setup
env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" XDG_STATE_HOME=/proc/nowhere FAKE_ALERT_SECONDS=2 \
    setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
pid=$!
for _ in $(seq 100); do [ -s "$T/tried" ] && break; sleep 0.1; done
kill -TERM -- "-$pid" 2>/dev/null
wait "$pid"
status=$?
if [ "$status" != 0 ] && [ "$status" != 143 ]; then
    expect "a signal during the last message: it still arrives" "$status" 1 "it stopped before it was done (status $status)."
else
    bad "a signal during the last message: it still arrives" "status $status"
fi

# 25. Docker hangs when asked how the server is, and no signal comes: the look
#     is bounded, the message says that it is not known, the status stays. The
#     stand-in for timeout notes the limit it was given and runs the same
#     command with a limit of one second.
setup
cat >"$T/bin/timeout" <<'EOF'
#!/usr/bin/env bash
echo "$1 $2" >>"$FAKE/limits"
exec /usr/bin/timeout --kill-after=1 1 "${@:3}"
EOF
chmod +x "$T/bin/timeout"
: >"$T/limits"
SECONDS=0
run_update FAKE_PULL=5 FAKE_LOOK_SECONDS=30
expect "Docker hangs at the look for the message: said as not known, the status unchanged" 5 1 \
    "the new versions could not be downloaded" "$UNKNOWN"
[ "$(cat "$T/limits")" = "--kill-after=5 20" ] && [ "$SECONDS" -lt 15 ] \
    && ok "Docker hangs at the look for the message: the look had its limit of 20 s" \
    || bad "Docker hangs at the look for the message: the look had its limit of 20 s" "limits: $(cat "$T/limits"); $SECONDS s"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
