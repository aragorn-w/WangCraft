#!/usr/bin/env bash
# Tests for minecraft/update.sh that touch nothing real: docker, the host's
# host-alert and the three helpers update.sh runs (pins.py, agent-update.py,
# version-notice.py, which have tests of their own) are stand-ins, and HOME is
# a temporary folder. Run: tests/minecraft-update.sh (exit 0 = all passed).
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

# A fresh fake HOME with update.sh in it, and the stand-ins. Every stand-in
# logs its call to $T/calls. What the fake docker answers comes from FAKE_*:
#   FAKE_DEAD        every call fails
#   FAKE_RUNNING     the server's State.Running (default true)
#   FAKE_HEALTH      its health before the update (default healthy); _UP after
#                    the update's recreate; _BACK after the step back's
#   FAKE_LOG         lines in its log since its start, before the update; _UP
#                    and _BACK likewise (default: none that name a plugin)
#   FAKE_LOG_DEAD    its log cannot be read before the update; _UP after the
#                    update's recreate
#   FAKE_STARTED_WITH    the MODRINTH_PROJECTS it was started with
#   FAKE_PAPER       its Paper manifest (default: a complete one)
#   FAKE_PULL        exit status of compose pull; FAKE_PULL_SECONDS: it takes
#                    that long
#   FAKE_UP          exit status of the update's compose up; _BACK of the
#                    step back's
#   FAKE_UP_SECONDS  the update's compose up takes that long
#   FAKE_STOP_AT_PULL    the server is stopped once the pull has run
#   FAKE_EXEC_UP     exit status of docker exec minecraft after the recreate
#   FAKE_NO_BACKUP   there is no backup container (after the recreate: _UP)
#   FAKE_BACKUP_UP   the backup container's State.Status after the update's
#                    recreate (default running); _BACK after the step back's
#   FAKE_BACKUPS     what the look for a checked archive of the last two days
#                    prints (default: one name; "none": nothing; "dead": fails)
#   FAKE_LOOK_SECONDS    the first look at the server for a message takes that long
#   FAKE_SLOW_UP     that many looks at the server after the update's recreate
#                    find it still starting; FAKE_DEAF_UP: that many get no
#                    answer from Docker; FAKE_STATUS_UP: its State.Status then
#                    (default running); _BACK likewise after the step back's
# Once one of the asked-for failures above has happened:
#   FAKE_HEALTH_LATER    the server's health from then on
#   FAKE_STATUS_LATER    its State.Status from then on (default running)
#   FAKE_DEAD_LATER      every call fails from then on
# The stand-in pins.py: FAKE_PINS_RECORD, _KEEP, _HOLD, _RESTORE, _CHECK are
# the exit statuses of those commands; FAKE_UNPINNED makes the record name a
# plugin it could not pin; FAKE_PINS_SAME lists the exit statuses of the calls
# of same-version in a run, in their order ("0 3": the second says 3);
# FAKE_STRAYS is what `strays --remove` prints the first time it works, and
# its first FAKE_STRAYS_FAIL calls fail. agent-update.py
# ends with FAKE_AGENT (and with FAKE_AGENT_BREAKS the server is unhealthy
# from then on), `agent-update.py settle` with FAKE_SETTLE, version-notice.py
# with FAKE_NOTICE.
# The fake host-alert appends "SOURCE|TEXT" to $T/tried at every call and to
# $T/sent when it delivers. FAKE_ALERT is its exit status; FAKE_ALERT_FIRST
# that of its first call only, which takes FAKE_ALERT_SECONDS.
setup() {
    rm -rf "${T:?}/home" "${T:?}/bin"
    rm -f "${T:?}/calls" "${T:?}/sent" "${T:?}/tried" "${T:?}/ups" "${T:?}/pulled" "${T:?}/failed" "${T:?}/looked" "${T:?}/broken" "${T:?}/strays" "${T:?}/limits" "${T:?}/same" "${T:?}/looks" "${T:?}/slept" "${T:?}/straytries" "${T:?}/hung"
    mkdir -p "$T/home/.local/bin" "$T/home/minecraft" "$T/bin"
    : >"$T/calls"
    : >"$T/sent"
    : >"$T/tried"
    : >"$T/ups"
    cp "$REPO/minecraft/update.sh" "$T/home/minecraft/update.sh"
    cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE/calls"
[ -z "${FAKE_DEAD:-}" ] || exit 1
[ ! -e "$FAKE/failed" ] || [ -z "${FAKE_DEAD_LATER:-}" ] || exit 1
paper=${FAKE_PAPER:-'{"build":277,"files":["paper-26.3-277.jar"]}'}
asked() { [ "$1" = 0 ] || : >"$FAKE/failed"; exit "$1"; }
ups=$(wc -l <"$FAKE/ups")
# stage: what the server has been through: "", _UP or _BACK.
case $ups in 0) stage= ;; 1) stage=_UP ;; *) stage=_BACK ;; esac
health() {
    local name=FAKE_HEALTH$stage
    # FAKE_HEALTH_LAST: after a third recreate (the one that follows the removal of leftover jars).
    [ "$ups" -lt 3 ] || [ -z "${FAKE_HEALTH_LAST:-}" ] || name=FAKE_HEALTH_LAST
    if [ -e "$FAKE/broken" ]; then
        echo unhealthy
    elif [ -e "$FAKE/failed" ] && [ -n "${FAKE_HEALTH_LATER:-}" ]; then
        echo "$FAKE_HEALTH_LATER"
    else
        echo "${!name:-healthy}"
    fi
}
case "$1 ${2:-} ${3:-}" in
"inspect -f {{.State.Running}}")
    # FAKE_DEAD_AFTER_PULL: the look right after the download gets no answer.
    if [ -n "${FAKE_DEAD_AFTER_PULL:-}" ] && [ -e "$FAKE/pulled" ] && [ "$ups" = 0 ]; then exit 1; fi
    if [ -n "${FAKE_STOP_AT_PULL:-}" ] && [ -e "$FAKE/pulled" ]; then echo false; else echo "${FAKE_RUNNING:-true}"; fi ;;
"inspect -f {{.State.Health.Status}}") health ;;
"inspect -f {{.State.StartedAt}}") echo "2026-12-23T02:46:38.244949685Z" ;;
"inspect -f {{json .Config.Env}}")
    echo "[\"TYPE=PAPER\",\"MODRINTH_PROJECTS=${FAKE_STARTED_WITH:-viaversion,chunky}\",\"X=a=b\"]" ;;
"inspect -f {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}")
    if [ -n "${FAKE_LOOK_SECONDS:-}" ] && [ -e "$FAKE/failed" ] && [ ! -e "$FAKE/looked" ]; then
        : >"$FAKE/looked"
        /usr/bin/sleep "$FAKE_LOOK_SECONDS"
    fi
    # The looks since the server was last made: the first FAKE_DEAF$stage of
    # them get no answer, the first FAKE_SLOW$stage find it still starting.
    echo look >>"$FAKE/looks"
    looks=$(wc -l <"$FAKE/looks")
    # FAKE_HANG_AT_LOOK: that look after the step back's recreate does not come back.
    if [ "$ups" -ge 2 ] && [ "${FAKE_HANG_AT_LOOK:-0}" = "$looks" ]; then
        echo hung >"$FAKE/hung"
        /usr/bin/sleep 3
    fi
    deaf=FAKE_DEAF$stage slow=FAKE_SLOW$stage state=FAKE_STATUS$stage
    [ "$looks" -gt "${!deaf:-0}" ] || exit 1
    if [ "$looks" -le "${!slow:-0}" ]; then
        echo "running starting"
    elif [ -e "$FAKE/failed" ] && [ -n "${FAKE_STATUS_LATER:-}" ]; then
        echo "$FAKE_STATUS_LATER $(health)"
    elif [ "${FAKE_RUNNING:-true}" = false ]; then
        echo "exited $(health)" # Docker keeps the last health of a stopped one
    else
        echo "${!state:-running} $(health)"
    fi ;;
"inspect -f {{.State.Status}}")
    [ "$4" = minecraft-backup ] || { echo "fake docker: unexpected call: $*" >&2; exit 97; }
    [ -z "${FAKE_NO_BACKUP:-}" ] || exit 1
    [ "$ups" = 0 ] || [ -z "${FAKE_NO_BACKUP_UP:-}" ] || exit 1
    name=FAKE_BACKUP$stage
    echo "${!name:-running}" ;;
"inspect -f {{.Image}}")
    if [ "$4" = minecraft-backup ]; then
        [ -z "${FAKE_NO_BACKUP:-}" ] || exit 1
        [ "$ups" = 0 ] || [ -z "${FAKE_NO_BACKUP_UP:-}" ] || exit 1
    fi
    echo "sha256:image-of-$4" ;;
"image inspect -f")
    case "$5" in
    *minecraft-backup) echo "[\"itzg/mc-backup@sha256:$HEX\"]" ;;
    *) echo "[\"itzg/minecraft-server@sha256:$HEX\"]" ;;
    esac ;;
"logs --since 2026-12-23T02:46:38.244949685Z")
    [ "$ups" != 0 ] || [ -z "${FAKE_LOG_DEAD:-}" ] || exit 1
    [ "$ups" != 1 ] || [ -z "${FAKE_LOG_DEAD_UP:-}" ] || exit 1
    name=FAKE_LOG$stage
    echo "[05:15:02 INFO]: [ViaVersion] Enabling ViaVersion v5.13.2"
    [ -z "${!name:-}" ] || echo "${!name}"
    echo '[05:15:04 INFO]: Done (4.8s)! For help, type "help"' ;;
"exec minecraft-backup find")
    case ${FAKE_BACKUPS:-one} in
    dead) exit 1 ;;
    none) ;;
    *) echo "/backups/world-20261223-021045.tar.zst.ok" ;;
    esac ;;
"exec minecraft cat")
    [ "$ups" = 0 ] || [ -z "${FAKE_EXEC_UP:-}" ] || asked "$FAKE_EXEC_UP"
    case "$4" in
    *papermc*) echo "$paper" ;;
    *) echo '{"files":["plugins/Chunky-Paper-1.5.123.jar","plugins/ViaVersion-5.13.2.jar"]}' ;;
    esac ;;
compose\ *)
    case " $* " in
    *" pull "*)
        echo pulling >"$FAKE/pulled"
        [ -z "${FAKE_PULL_SECONDS:-}" ] || /usr/bin/sleep "$FAKE_PULL_SECONDS"
        asked "${FAKE_PULL:-0}" ;;
    *" up "*)
        # Notes whether the hold was there when the server was made.
        if [ -e "$HOME/minecraft/held-back.env" ]; then echo "up held" >>"$FAKE/ups"; else echo "up free" >>"$FAKE/ups"; fi
        rm -f "${FAKE:?}/broken" "${FAKE:?}/looks" # a server made anew answers again
        if [ "$ups" = 0 ]; then
            [ -z "${FAKE_UP_SECONDS:-}" ] || /usr/bin/sleep "$FAKE_UP_SECONDS"
            asked "${FAKE_UP:-0}"
        fi
        exit "${FAKE_UP_BACK:-0}" ;;
    esac ;;
*) echo "fake docker: unexpected call: $*" >&2; exit 97 ;;
esac
exit 0
EOF
    cat >"$T/home/minecraft/pins.py" <<'EOF'
#!/usr/bin/env bash
echo "pins $*" >>"$FAKE/calls"
case $1 in
record)
    [ "${FAKE_PINS_RECORD:-0}" = 0 ] || exit "$FAKE_PINS_RECORD"
    if [ -n "${FAKE_UNPINNED:-}" ]; then echo '{"unpinned": ["viaversion"]}' >"$2"; else echo '{"unpinned": []}' >"$2"; fi ;;
keep-images) exit "${FAKE_PINS_KEEP:-0}" ;;
hold)
    [ "${FAKE_PINS_HOLD:-0}" = 0 ] || exit "$FAKE_PINS_HOLD"
    echo "PAPER_BUILD=277" >"$HOME/minecraft/held-back.env" ;;
restore-images) exit "${FAKE_PINS_RESTORE:-0}" ;;
same-version)
    echo call >>"$FAKE/same"
    read -r -a statuses <<<"${FAKE_PINS_SAME:-}"
    exit "${statuses[$(($(wc -l <"$FAKE/same") - 1))]:-0}" ;;
unpinned) [ -z "${FAKE_UNPINNED:-}" ] || echo viaversion ;;
strays)
    [ "${3:-}" = --remove ] || exit 0
    echo try >>"$FAKE/straytries"
    [ "$(wc -l <"$FAKE/straytries")" -gt "${FAKE_STRAYS_FAIL:-0}" ] || exit 2
    [ -e "$FAKE/strays" ] || [ -z "${FAKE_STRAYS:-}" ] || echo "$FAKE_STRAYS"
    : >"$FAKE/strays" ;;
check)
    case ${FAKE_PINS_CHECK:-0} in
    0) ;;
    5) echo "pins: Paper build 278, not 277" >&2; exit 5 ;;
    *) echo "pins: not now: docker: no answer" >&2; exit "$FAKE_PINS_CHECK" ;;
    esac ;;
esac
exit 0
EOF
    cat >"$T/home/minecraft/agent-update.py" <<'EOF'
#!/usr/bin/env bash
echo "agent-update${1:+ $1}" >>"$FAKE/calls"
[ "${1:-}" != settle ] || exit "${FAKE_SETTLE:-0}"
[ -z "${FAKE_AGENT_BREAKS:-}" ] || : >"$FAKE/broken"
exit "${FAKE_AGENT:-0}"
EOF
    cat >"$T/home/minecraft/version-notice.py" <<'EOF'
#!/usr/bin/env bash
echo "version-notice" >>"$FAKE/calls"
exit "${FAKE_NOTICE:-0}"
EOF
    cat >"$T/home/.local/bin/host-alert" <<'EOF'
#!/usr/bin/env bash
first=
[ -s "$FAKE/tried" ] || first=1
printf '%s|%s\n' "$1" "$2" >>"$FAKE/tried"
status=${FAKE_ALERT:-0}
if [ -n "$first" ]; then
    [ -z "${FAKE_ALERT_SECONDS:-}" ] || /usr/bin/sleep "$FAKE_ALERT_SECONDS"
    status=${FAKE_ALERT_FIRST:-$status}
fi
[ "$status" != 0 ] || printf '%s|%s\n' "$1" "$2" >>"$FAKE/sent"
exit "$status"
EOF
    # update.sh's own waits take no time here, and are counted.
    printf '%s\n' '#!/usr/bin/env bash' 'echo "sleep $*" >>"$FAKE/slept"' >"$T/bin/sleep"
    : >"$T/slept"
    chmod +x "$T/bin/sleep"
    chmod +x "$T/bin/docker" "$T/home/.local/bin/host-alert" "$T/home/minecraft/pins.py" \
        "$T/home/minecraft/agent-update.py" "$T/home/minecraft/version-notice.py"
}

# run_update [VAR=value ...]: one run in the fake world; its status in $status,
# its output in $T/out.
run_update() {
    env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" "$@" \
        bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1
    status=$?
}
# run_signalled WAIT-FOR [VAR=value ...]: the same in a process group of its
# own, which gets TERM once the file WAIT-FOR is there and has something in it.
run_signalled() {
    local file=$1 pid
    shift
    env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" "$@" \
        setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do [ -s "$file" ] && break; sleep 0.1; done
    kill -TERM -- "-$pid" 2>/dev/null
    wait "$pid"
    status=$?
}
# run_killed WAIT-FOR [VAR=value ...]: the same, but killed outright (as by a
# reboot): nothing of the run's own gets to clean up.
run_killed() {
    local file=$1 pid
    shift
    env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" HEX="$HEX" TZ="$zone" "$@" \
        setsid bash "$T/home/minecraft/update.sh" >"$T/out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do [ -s "$file" ] && break; sleep 0.1; done
    kill -KILL -- "-$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    status=$?
}
sent() { wc -l <"$T/sent"; }
called() { grep -c -- "$1" "$T/calls"; }
ups() { wc -l <"$T/ups"; }
held() { [ -e "$T/home/minecraft/held-back.env" ]; }
mark=$T/home/.local/state/minecraft/update-pending
pending() { [ -e "$mark" ]; }
settled() { ! pending; }
# marked TEXT: the mark of an unfinished run says that.
marked() { [ "$(cat "$mark" 2>/dev/null)" = "$1" ]; }
# cut_off PHASE: as a run leaves things that was cut off during that.
cut_off() {
    mkdir -p "${mark%/*}"
    echo "$1" >"$mark"
}
records() {
    local log=$T/home/.local/state/minecraft/versions.log
    if [ -e "$log" ]; then grep -c '^== ' "$log" || true; else echo 0; fi
}
# twice NAME: two tries, and both with the same source and text.
twice() {
    if [ "$(wc -l <"$T/tried")" = 2 ] && [ "$(sort -u "$T/tried" | wc -l)" = 1 ]; then
        ok "$1"
    else
        bad "$1" "$(cat "$T/tried")"
    fi
}

# expect NAME STATUS MESSAGES [TEXT...]: the last run ended so, sent that many
# messages, and one of them says each TEXT. Every message starts by saying what
# it is about and ends with where the details are; "M ?M" at a text's start
# stands for the end of the time of the look at the server.
expect() {
    local name=$1 want=$2 messages=$3 why="" text
    shift 3
    [ "$status" = "$want" ] || why="status $status, expected $want"
    [ "$(sent)" = "$messages" ] || why="$why; $(sent) messages, expected $messages"
    if [ "$(sent)" != 0 ] && grep -Eqv "^minecraft\\|$WHO.* Details: journalctl --user -u minecraft-update\$" "$T/sent"; then
        why="$why; a message does not start or end as every message must"
    fi
    for text; do
        text=${text/#"M ?M"/"M $(TZ=$zone date +%Z)"}
        grep -qF -- "$text" "$T/sent" || why="$why; no message says: $text"
    done
    # Never a compose up that could make the shared network container anew,
    # or download an image by itself.
    if grep ' up ' "$T/calls" | grep -qv ' up -d --no-deps --pull never --force-recreate minecraft'; then
        why="$why; a compose up without --no-deps or without --pull never"
    fi
    if [ -z "$why" ]; then ok "$name"; else bad "$name" "$why: $(tail -n 3 "$T/out" | tr '\n' ' ') $(cat "$T/sent")"; fi
}
# timed NAME: every message carries the time of its look at the server.
timed() {
    if grep -Eqv ' Checked at [0-9]{1,2}:[0-9]{2} [AP]M [A-Z]+: ' "$T/sent"; then
        bad "$1" "$(cat "$T/sent")"
    else
        ok "$1"
    fi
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
# check NAME COMMAND...: a plain condition about the last run.
check() {
    local name=$1
    shift
    if "$@"; then ok "$name"; else bad "$name" "$(tr '\n' ';' <"$T/calls" | cut -c1-700)"; fi
}
none() { [ "$(called "$1")" = 0 ]; }
count() { [ "$(called "$1")" = "$2" ]; }
recreated() { [ "$(ups)" = "$1" ]; }
# made N HOW: the Nth recreate found the hold there ("held") or not ("free").
made() { [ "$(sed -n "${1}p" "$T/ups")" = "up $2" ]; }
slept() { wc -l <"$T/slept"; }
free() { ! held; }
HEALTHY="M ?M: the server runs and answers as healthy."
DOWN="M ?M: the server runs but does not answer as healthy"
UNKNOWN="M ?M: whether the server runs is not known from here"
BACK="How to go back to last week's versions: ~/minecraft/README.md, Updates."
PUTBACK="so it put the server back on what ran before the update."
UNHEALTHY="after its update the server did not pass its check (it did not answer as healthy (it is: running unhealthy))"
ERRLINE="[05:15:03 ERROR]: Error occurred while enabling ViaVersion v5.13.3 (Is it up to date?)"

# --- a good run, and the runs that do nothing

# 1. A good run: these steps in this order, two records, and not a word.
setup
run_update
expect "a good run says nothing" 0 0
c="docker compose -p minecraft -f $T/home/minecraft/compose.yaml"
note=$(printf '%s\n' \
    "docker inspect -f {{.Image}} minecraft" \
    "docker image inspect -f {{json .RepoDigests}} sha256:image-of-minecraft" \
    "docker inspect -f {{.Image}} minecraft-backup" \
    "docker image inspect -f {{json .RepoDigests}} sha256:image-of-minecraft-backup" \
    "docker exec minecraft cat /data/.papermc-manifest.json" \
    "docker exec minecraft cat /data/.modrinth-manifest.json" \
    "docker inspect -f {{json .Config.Env}} minecraft")
log=$(printf '%s\n' \
    "docker inspect -f {{.State.StartedAt}} minecraft" \
    "docker logs --since 2026-12-23T02:46:38.244949685Z minecraft")
judge=$(printf '%s\n' \
    "docker inspect -f {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} minecraft" \
    "$log" \
    "docker inspect -f {{.State.Status}} minecraft-backup")
before=$T/home/.local/state/minecraft/before.json
next=$T/home/.local/state/minecraft/next.json
printf '%s\n' \
    "agent-update settle" \
    "docker inspect -f {{.State.Running}} minecraft" \
    "docker exec minecraft-backup find /backups -maxdepth 1 -name *.tar.zst.ok -mmin -2880" \
    "docker inspect -f {{.State.Health.Status}} minecraft" \
    "$note" \
    "$log" \
    "pins record $next" \
    "$c pull --quiet minecraft backup" \
    "docker inspect -f {{.State.Running}} minecraft" \
    "pins same-version $next" \
    "pins keep-images $next next" \
    "docker inspect -f {{.State.Running}} minecraft" \
    "pins same-version $next" \
    "$c up -d --no-deps --pull never --force-recreate minecraft backup" \
    "pins keep-images $before" \
    "$judge" \
    "$note" \
    "agent-update" \
    "$judge" \
    "version-notice" >"$T/want"
if cmp -s "$T/want" "$T/calls" && [ "$(records)" = 2 ]; then
    ok "a good run: exactly the known steps, in order, and a record before and after"
else
    bad "a good run: exactly the known steps, in order, and a record before and after" "$(records) records; $(diff "$T/want" "$T/calls" | head -8 | tr '\n' ' ')"
fi
check "a good run leaves the server on the newest, not held back" free
check "a good run leaves no mark of an unfinished update" settled

# 2. A deliberate stop stays stopped, silently.
setup
run_update FAKE_RUNNING=false FAKE_BACKUPS=none
expect "a stopped server is left alone, without a message (none about backups either)" 0 0
check "a stopped server: nothing is pulled or started" none compose
check "a stopped server: no weekly look at the agent" count '^agent-update$' 0
logged "a stopped server: the log says why nothing was done" "minecraft is not running; skipping"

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
check "a restore's lock: Docker is not touched" none docker
logged "a restore's lock: the log says why nothing was done" "a restore holds the maintenance lock; skipping this run"

# 4. Docker does not answer: nothing is known, and the message says so.
setup
run_update FAKE_DEAD=1
expect "Docker does not answer: said, with what is not known" 1 1 \
    "it could not find out whether the server runs, so it did not update it." "$UNKNOWN"
check "Docker does not answer: no pull, no recreate" none compose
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
check "an unhealthy server: no pull, no recreate" none compose
never "an unhealthy server: nobody is told that nothing is to do" "Nothing to do"
logged "an unhealthy server: the log has its line" "minecraft is not healthy; not updating"
timed "an unhealthy server: the message has the time of its look"

# 7. The same while the server is held back: the message says that it is.
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update FAKE_HEALTH=unhealthy
expect "an unhealthy, held-back server: the message names the hold" 1 1 \
    "The server is held on earlier versions (~/minecraft/held-back.env)."
check "an unhealthy, held-back server: the hold stays" held

# 8. What runs cannot be noted down.
setup
run_update FAKE_PAPER='{"build":true,"files":["paper.jar"]}'
expect "an incomplete record: no update, and the backup container to look at" 1 1 \
    "it could not note down which versions run now, so it did not update." \
    "$HEALTHY Check that the backup container runs, though"
never "an incomplete record: nobody is told that nothing is to do" "Nothing to do"
check "an incomplete record: nothing pulled" none compose
check "an incomplete record: nothing recorded" [ "$(records)" = 0 ]
logged "an incomplete record: the log has its line" "could not record the running versions completely; not updating"
setup
run_update FAKE_NO_BACKUP=1
expect "no backup container: no update, and the owner is pointed to it" 1 1 "$HEALTHY Check that the backup container runs"
setup
run_update FAKE_STARTED_WITH="viaversion,chunky,another"
expect "fewer plugin files than the plugins it was started with: no update" 1 1 \
    "it could not note down which versions run now, so it did not update."
setup
run_update FAKE_STARTED_WITH="viaversion,chunky,maybe?"
expect "a plugin marked optional may be missing" 0 0

# 9. The server is on another Minecraft version than compose.yaml sets: the
#    weekly run never makes that move.
setup
run_update FAKE_PINS_RECORD=3
expect "a Minecraft version that was changed by hand: no update, and why" 1 1 \
    "compose.yaml sets another Minecraft version than the server runs, so it did not update" \
    "cannot be undone for the world and is done by hand" \
    "$HEALTHY Nothing breaks meanwhile: the server stays on the version it runs."
check "a Minecraft version that was changed by hand: nothing pulled" none compose

# 10. Modrinth does not answer: without the plugin versions there is no going
#     back, so no update.
setup
run_update FAKE_PINS_RECORD=2
expect "plugin versions that cannot be looked up: no update" 1 1 \
    "it could not look up the plugin versions that run now" \
    "without them it could not go back if the new versions failed." "$HEALTHY Nothing to do unless this comes again next week."
check "plugin versions that cannot be looked up: nothing pulled" none compose

# 11. The server's files say something unexpected, or what runs cannot be kept.
setup
run_update FAKE_PINS_RECORD=1
expect "a record that cannot be made: no update" 1 1 "it could not note down which versions run now, so it did not update."
check "a record that cannot be made: nothing pulled" none compose
setup
run_update FAKE_PINS_KEEP=2
expect "images that cannot be kept: no restart" 1 1 \
    "the new versions were downloaded, but it could not keep a copy of what runs now, so it did not restart the server."
check "images that cannot be kept: nothing is recreated" none ' up '
check "images that cannot be kept: the image names point back at what runs" count 'pins restore-images' 1
check "images that cannot be kept: no mark of an unfinished update" settled

# 11a. The way back by hand stays the one of the last update that restarted
#      the server, until a run restarts it again.
setup
mkdir -p "${before%/*}"
echo "the record of the last real update" >"$before"
run_update FAKE_PULL=1
check "a run that ends before its restart: the record to go back to is untouched" [ "$(cat "$before")" = "the record of the last real update" ]
check "a run that ends before its restart: the names of the kept images are untouched" none 'pins keep-images'
run_update FAKE_PINS_SAME="0 3" # ended at the last look, after the images that run got names of their own
check "a run that ends at its last look: the record to go back to is untouched" [ "$(cat "$before")" = "the record of the last real update" ]
check "a run that ends at its last look: the names of before.json's images were made sure of, not moved" \
    [ "$(grep -c "^pins keep-images $before\$" "$T/calls") $(grep -c "^pins keep-images $next next\$" "$T/calls")" = "1 1" ]
run_update
check "a run that restarts the server: its record takes the place" [ "$(cat "$before")" = '{"unpinned": []}' ]
check "a run that restarts the server: nothing is left of the note for it" [ ! -e "$next" ]

# 11b. compose.yaml is set to another Minecraft version while the pull runs.
setup
run_update FAKE_PINS_SAME=3
expect "a Minecraft version changed during the run: no restart" 1 1 \
    "the new versions were downloaded, but it did not restart the server: compose.yaml sets another Minecraft version than the one the server ran, and a move to another Minecraft version cannot be undone for the world: that is done by hand"
check "a Minecraft version changed during the run: nothing is recreated" none ' up '
check "a Minecraft version changed during the run: the image names point back at what runs" count 'pins restore-images' 1
check "a Minecraft version changed during the run: no mark of an unfinished update" settled
# ... and a comparison that fails is not passed off as a change by the owner.
setup
run_update FAKE_PINS_SAME=1
expect "a version that cannot be compared: no restart, and said as that" 1 1 \
    "the new versions were downloaded, but it did not restart the server: it could not make sure that compose.yaml still sets the Minecraft version the server ran."
never "a version that cannot be compared: nobody is told of a move by hand" "done by hand"
check "a version that cannot be compared: nothing is recreated" none ' up '
check "a version that cannot be compared: the image names point back at what runs" count 'pins restore-images' 1

# 11b1. ... or in the moment the images are given their names: looked at once
#       more right before the restart.
setup
run_update FAKE_PINS_SAME="0 3"
expect "a Minecraft version changed right before the restart: no restart" 1 1 \
    "the new versions were downloaded, but it did not restart the server: compose.yaml sets another Minecraft version"
check "a Minecraft version changed right before the restart: nothing is recreated" none ' up '
check "a Minecraft version changed right before the restart: no mark" settled

# 11b2. compose.yaml is set to another Minecraft version after the restart,
#       and the server does not pass: it is not put back, because that would
#       start the old Paper build and plugins on the other version.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_SAME="0 0 3"
expect "a Minecraft version changed after the restart: no step back into it" 1 1 \
    "$UNHEALTHY, but it was not put back on what ran before: compose.yaml sets another Minecraft version than the one the server ran"
check "a Minecraft version changed after the restart: no hold" free
check "a Minecraft version changed after the restart: no second recreate" recreated 1
check "a Minecraft version changed after the restart: the move by hand decides from here" settled
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_SAME="0 0 1"
expect "a version that cannot be compared after the restart: no step back, and said as that" 1 1 \
    "but it was not put back on what ran before: it could not make sure that compose.yaml still sets the Minecraft version the server ran."
check "a version that cannot be compared after the restart: the next run takes the step back up" marked back

# 11c. The server's log cannot be read before the update: afterwards there
#      would be nothing to judge the plugins by.
setup
run_update FAKE_LOG_DEAD=1
expect "a log that cannot be read before the update: no update" 1 1 \
    "it could not read the server's log, which it needs to judge the update afterwards, so it did not update."
check "a log that cannot be read before the update: nothing pulled" none compose
setup
run_update FAKE_SETTLE=1
expect "an agent that cannot be settled at the start: the update goes on" 0 0
logged "an agent that cannot be settled at the start: a line in the log" "agent-update.py settle ended with 1"

# 12. The pull fails: Docker's own status ends the run, as it did.
setup
run_update FAKE_PULL=137
expect "a failed download: the server is not touched, and the run ends with Docker's status" 137 1 \
    "the new versions could not be downloaded, so this update did not touch the server. It tries again next week." \
    "$HEALTHY Nothing to do unless this comes again next week."
check "a failed download: nothing is recreated" none ' up '

# 13. The pull fails, and the server has gone down meanwhile: not "nothing to do".
setup
run_update FAKE_PULL=1 FAKE_HEALTH_LATER=unhealthy
expect "a failed download with the server down by then: the message is about now" 1 1 \
    "$DOWN (it is: unhealthy), so friends may be unable to join."
never "a failed download with the server down by then: nobody is told that nothing is to do" "Nothing to do"
setup
run_update FAKE_PULL=1 FAKE_STATUS_LATER=exited
expect "a failed download with the server stopped by then: said as stopped" 1 1 \
    "the server is not running (it is: exited), so friends cannot join."
never "a failed download with the server stopped by then: not called healthy" "answers as healthy"

# 14. Somebody stops the server during the pull: left stopped, silently.
setup
run_update FAKE_STOP_AT_PULL=1
expect "stopped during the pull: left alone, without a message" 0 0
check "stopped during the pull: nothing is recreated" none ' up '
logged "stopped during the pull: the log says why nothing was done" "minecraft was stopped during the pull; not recreating"

# --- the step back

# 15. The newest versions do not come up healthy: the server goes back on what
#     ran before, and the owner hears that it did and that nothing is to do.
setup
run_update FAKE_HEALTH_UP=unhealthy
expect "an update that does not come up: put back, said, with nothing to do" 1 1 \
    "$UNHEALTHY, $PUTBACK" \
    "$HEALTHY Nothing to do: it stays on these versions this week, and next Monday the update tries the newest again."
check "an update that does not come up: the hold is written" held
check "an update that does not come up: no mark of an unfinished update is left" settled
check "an update that does not come up: the images are pointed back" count 'pins restore-images' 1
check "an update that does not come up: one more recreate" recreated 2
check "an update that does not come up: of server and backup" count '--force-recreate minecraft backup$' 2
check "an update that does not come up: the agent waits" count '^agent-update$' 0
check "an update that does not come up: the notice waits" none version-notice
[ "$(records)" = 2 ] && grep -q "after the step back" "$T/home/.local/state/minecraft/versions.log" \
    && ok "an update that does not come up: the step back is in versions.log" \
    || bad "an update that does not come up: the step back is in versions.log" "$(records) records"
timed "an update that does not come up: the message has the time of its look"
# In that order: the hold and the images first, then the recreate.
order=$(grep -E "^pins hold|^pins restore-images| up " "$T/calls" | sed -E 's/^pins ([a-z-]+).*/\1/; s/.* up .*/up/' | tr '\n' ' ')
[ "$order" = "up hold restore-images up " ] && ok "an update that does not come up: hold, images, then the recreate" \
    || bad "an update that does not come up: hold, images, then the recreate" "$order"

# 16. A plugin fails to load on the newest versions although the server
#     answers: that is no good update either.
setup
run_update FAKE_LOG_UP="$ERRLINE"
expect "a plugin that fails to load after the update: put back" 1 1 \
    "after its update the server did not pass its check (a plugin failed to load), $PUTBACK"
check "a plugin that fails to load after the update: the hold is written" held
for line in \
    "[05:15:03 ERROR]: Could not load 'plugins/Chunky-Paper-1.5.124.jar' in 'plugins'" \
    "[05:15:03 ERROR]: Could not load plugin 'Chunky-Paper-1.5.124.jar' in folder 'plugins'" \
    "[05:15:03 ERROR]: [ModernPluginLoadingStrategy] Ambiguous plugin name 'ViaVersion' for files 'plugins/a.jar' and 'plugins/b.jar' in 'plugins'" \
    "[05:15:03 ERROR]: Error occurred (in the plugin loader) while enabling Chunky v1.5.124 (Is it up to date?)"; do
    setup
    run_update FAKE_LOG_UP="$line"
    check "put back as well for: ${line:18:46}" held
done

# 17. A chat line with the same words is no error line, and neither is a
#     warning: no step back.
setup
run_update FAKE_LOG_UP="[05:15:09 INFO]: <someone> Error occurred while enabling ViaVersion lol
[05:15:10 INFO]: [Not Secure] <someone> [05:15:03 ERROR]: Could not load 'x' in 'plugins'
[05:15:11 WARN]: Error occurred while enabling a mood"
expect "words in the chat are no plugin error" 0 0
check "words in the chat are no plugin error: no hold" free

# 18. A plugin that failed to load already before the update is not the
#     update's doing, in whatever version it fails afterwards: said once. But
#     another plugin that fails on top of it is.
setup
run_update FAKE_LOG="$ERRLINE" FAKE_LOG_UP="[05:15:03 ERROR]: Error occurred while enabling ViaVersion v5.14.0-SNAPSHOT_2 (Is it up to date?)"
expect "a plugin that failed before the update: said, and the update goes on" 0 1 \
    "a plugin of the server fails to load already, before this update." \
    "This alone does not stop the update, and it is not held against the new versions."
check "a plugin that failed before the update: no step back" free
check "a plugin that failed before the update: one recreate" recreated 1
setup
run_update FAKE_LOG="$ERRLINE" FAKE_LOG_UP="$ERRLINE
[05:15:03 ERROR]: Error occurred while enabling Chunky v1.5.124 (Is it up to date?)"
expect "a second plugin that fails after the update: put back" 1 2 \
    "after its update the server did not pass its check (a plugin failed to load), $PUTBACK"
check "a second plugin that fails after the update: the hold is written" held

# 19. The server's log cannot be read after the update: not a pass.
setup
run_update FAKE_LOG_DEAD_UP=1
expect "a log that cannot be read after the update: put back" 1 1 \
    "after its update the server did not pass its check (its log could not be read), $PUTBACK"

# 20. Going back does not help: the owner hears that it needs a look, and
#     nobody is told that nothing is to do.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_HEALTH_BACK=unhealthy
expect "going back does not help: said, as something to look at" 1 1 \
    "$UNHEALTHY, and after it tried to put the server back on what ran before, the server does not pass either (it did not answer as healthy (it is: running unhealthy))." \
    "$DOWN (it is: unhealthy), so friends may be unable to join. It needs a look"
never "going back does not help: nobody is told that nothing is to do" "Nothing to do"
never "going back does not help: no advice to go back once more" "$BACK"
check "going back does not help: the hold stays, for the next start" held
check "going back does not help: said and done with, the next run is an ordinary one" settled

# 21. The hold or the images cannot be put back.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_HOLD=1
expect "a hold that cannot be written: said" 1 1 "and it could not put the server back on what ran before." "$DOWN"
check "a hold that cannot be written: no second recreate" recreated 1
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_RESTORE=1
expect "images that cannot be pointed back: said" 1 1 "and it could not put the server back on what ran before."
check "images that cannot be pointed back: no second recreate" recreated 1

# 22. The failed start had left plugin jars that no manifest names: they are
#     removed once the server that was put back runs, and the server alone is
#     started once more.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_STRAYS=ViaVersion-5.13.3.jar
expect "leftover jars: put back" 1 1 "$PUTBACK"
check "leftover jars: the server is started once more" recreated 3
check "leftover jars: the server alone" count '--force-recreate minecraft$' 1
logged "leftover jars: named in the log" "removed plugin jars the failed start had left: ViaVersion-5.13.3.jar"
order=$(grep -E "^pins strays| up " "$T/calls" | sed -E 's/^pins strays.*/strays/; s/.* up .*/up/' | tr '\n' ' ')
[ "$order" = "up up strays up " ] && ok "leftover jars: asked for once the server that was put back runs" \
    || bad "leftover jars: asked for once the server that was put back runs" "$order"

# 23. Back, but not exactly: the owner hears that, not "nothing to do".
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_CHECK=5
expect "back but not as before: said so" 1 1 \
    "so it put the server back on what ran before the update, but not exactly: the details say what differs." \
    "$HEALTHY It needs a look when convenient."
never "back but not as before: nobody is told that nothing is to do" "Nothing to do"
grep -q "pins: Paper build 278, not 277" "$T/out" && ok "back but not as before: the difference is in the log" \
    || bad "back but not as before: the difference is in the log" "$(cat "$T/out")"
# ... and what decides that is what runs afterwards, not what could be pinned.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_UNPINNED=1
expect "a plugin that could not be pinned, and all as before: nothing to do" 1 1 "$PUTBACK" "Nothing to do"
never "a plugin that could not be pinned, and all as before: no difference is claimed" "not exactly"
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_UP_BACK=1
expect "back, but the restart for it reported an error: the backup container to look at" 1 1 \
    "so it put the server back on what ran before the update; the restart for that ended with an error, though." \
    "$HEALTHY Check that the backup container runs, though"
never "back, but the restart for it reported an error: nobody is told that nothing is to do" "Nothing to do"

# 23b. The update's own restart had failed with a status of its own: the run
#      ends with that, as it always did, also after the step back.
setup
run_update FAKE_UP=3 FAKE_HEALTH_UP=unhealthy
expect "a failed restart and a server that does not pass: put back, with Docker's status" 3 1 "$PUTBACK"

# 24. The second week in a row: no more "nothing to do".
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update FAKE_HEALTH_UP=unhealthy
expect "put back two weeks in a row: it needs a look" 1 1 "$PUTBACK" \
    "$HEALTHY It was held back before this run as well (~/minecraft/held-back.env), so it needs a look: the newest versions do not pass here."
never "put back two weeks in a row: nobody is told that nothing is to do" "Nothing to do"

# 25. A hold from last week ends with this week's try: removed before the
#     recreate, and a good run leaves none. A run that does not get that far
#     leaves it.
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update
expect "last week's hold and a good update: silent" 0 0
check "last week's hold and a good update: the hold is gone" free
check "last week's hold and a good update: gone before the server was made anew" made 1 free
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update FAKE_PULL=1
check "last week's hold and a failed download: the hold stays" held
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update FAKE_STOP_AT_PULL=1
check "last week's hold and a server stopped meanwhile: the hold stays" held

# 26. The restart reports an error, but the server passes (the backup
#     container, for one): no step back, and the backup container to look at.
setup
run_update FAKE_UP=3
expect "an error with a server that passes: said so, with the backup container to look at" 3 1 \
    "the restart of the server and its backup container with their new versions ended with an error." \
    "$HEALTHY Check that the backup container runs, though (mc-stack ps): without it the world gets no new backups."
never "an error with a server that passes: no promise that friends get through" "friends"
check "an error with a server that passes: the server is not put back" free
check "an error with a server that passes: one recreate" recreated 1

# 27. The restart ends with an error and Docker answers nothing after it.
setup
run_update FAKE_UP=1 FAKE_DEAD_LATER=1
expect "a failed restart and a silent Docker: the message says what is not known" 1 1 "$UNKNOWN"
never "a failed restart and a silent Docker: the server is not called down" "does not answer as healthy"

# 28. Updated, but the new versions cannot be noted down.
setup
run_update FAKE_EXEC_UP=1
expect "updated but not recorded: said, with the backup container to look at" 1 1 \
    "the server was updated, but its new versions could not be noted down for a later step back." \
    "$HEALTHY Check that the backup container runs, though"
check "updated but not recorded: the record from before stays" [ "$(records)" = 1 ]
logged "updated but not recorded: the log has its line" "updated, but could not record the new versions completely"
setup
run_update FAKE_NO_BACKUP_UP=1
expect "the backup container is gone after the update, and after the step back: said, to look at" 1 1 \
    "after its update the server did not pass its check (its backup container could not be looked at), and after it tried to put the server back on what ran before, the server does not pass either (its backup container could not be looked at)." \
    "$HEALTHY It needs a look."
# ... one that has stopped on the new image is a reason to go back, at once.
setup
run_update FAKE_BACKUP_UP=exited
expect "the backup container does not run after the update: put back" 1 1 \
    "after its update the server did not pass its check (its backup container does not run (it is: exited), so the world would get no new backups), $PUTBACK"
check "the backup container does not run after the update: not waited for" [ "$(slept)" = 0 ]
check "the backup container does not run after the update: both made anew" count 'force-recreate minecraft backup$' 2
# ... one that Docker is restarting is alive: its guard ends it on purpose.
setup
run_update FAKE_BACKUP_UP=restarting
expect "a backup container that is being restarted: a good run" 0 0
setup
run_update FAKE_BACKUP_UP=created
expect "a backup container that never starts: put back after the wait" 1 1 "(its backup container has not started (it is: created)), $PUTBACK"
check "a backup container that never starts: waited for" [ "$(slept)" = 120 ]

# --- the backups, the agent and the notice

# 29. No checked backup of the last two days: said, and the update goes on.
setup
run_update FAKE_BACKUPS=none
expect "no checked backup for two days: said, and the update goes on" 0 1 \
    "the world has had no checked backup for two days or more" "This alone does not stop the update."
check "no checked backup for two days: the update ran" recreated 1
setup
run_update FAKE_BACKUPS=dead
expect "backups that cannot be looked at: said, and the update goes on" 0 1 "or the backups cannot be looked at"

# 30. The agent's own verdicts.
setup
run_update FAKE_AGENT=4
expect "the agent has told the owner of a failure: the run fails, without a second message" 1 0
check "the agent has told the owner of a failure: no notice in that run" none version-notice
setup
run_update FAKE_AGENT=5
expect "the agent could not tell the owner: this run does" 1 1 \
    "the server was updated and runs. The check of the playit agent (the tunnel friends join through) found something to tell you, and its own message did not get out; it comes with next week's run." \
    "$HEALTHY Whether friends can join is best tried from your own game."
check "the agent could not tell the owner: no notice in that run" none version-notice
setup
run_update FAKE_AGENT=6
expect "the agent left a change unfinished: said, with what to do, and the run fails" 1 1 \
    "the server was updated and runs, but a change of the playit agent (the tunnel friends join through) was left unfinished and could not be undone." \
    "$HEALTHY Whether friends can join is best tried from your own game; if they cannot, it needs a look: mc-stack logs playit. The next weekly update tries to finish it."
setup
run_update FAKE_AGENT=6 FAKE_ALERT_FIRST=1
expect "the agent left a change unfinished and the message fails once: tried again at the end" 1 1 \
    "a change of the playit agent (the tunnel friends join through) was left unfinished"
twice "the agent left a change unfinished and the message fails once: two tries with the same text"
# ... also when the server has to be put back right after: both are said.
setup
run_update FAKE_AGENT=6 FAKE_AGENT_BREAKS=1
expect "the agent left a change unfinished and the server is put back: both said" 1 2 \
    "a change of the playit agent (the tunnel friends join through) was left unfinished" \
    "some minutes after the update), $PUTBACK"
setup
run_update FAKE_AGENT=1
expect "the agent's check breaks: this run says so" 1 1 \
    "the server was updated and runs, but the check of the playit agent (the tunnel friends join through) stopped with an error."
check "the agent's check breaks: no notice in that run" none version-notice
setup
run_update FAKE_AGENT=3
expect "the agent stopped for the server, which answers again: silent" 0 0
check "the agent stopped for the server: no notice in that run" none version-notice

# 31. The server stops answering during the agent's step: that is still this
#     update's doing, and it goes back.
setup
run_update FAKE_AGENT=3 FAKE_AGENT_BREAKS=1
expect "the server stops answering soon after the update: put back" 1 1 \
    "after its update the server did not pass its check (it did not answer as healthy (it is: running unhealthy), some minutes after the update), $PUTBACK" \
    "$HEALTHY Nothing to do: it stays on these versions this week"
check "the server stops answering soon after the update: the hold is written" held
check "the server stops answering soon after the update: no notice in that run" none version-notice
setup
run_update FAKE_AGENT_BREAKS=1
expect "the same when the agent's step saw nothing of it: put back" 1 1 "$PUTBACK"

# 32. The notice changes nothing about the run.
setup
run_update FAKE_NOTICE=1
expect "a notice that fails: the run is good all the same" 0 0
logged "a notice that fails: a line in the log" "version-notice.py ended with 1"

# --- what nobody foresaw, signals, and messages that do not get out

# 33. An error nobody foresaw: the state folder cannot be made.
setup
run_update XDG_STATE_HOME=/proc/nowhere
if [ "$status" != 0 ]; then
    expect "an unforeseen error: the owner hears that the run stopped" "$status" 1 "it stopped before it was done (status $status)."
else
    bad "an unforeseen error: the owner hears that the run stopped" "the run ended with 0"
fi

# 34. Stopped by a signal in the middle of the restart (a stop of the unit, its
#     time limit): said as well, and the status is the signal's.
setup
run_signalled "$T/ups" FAKE_UP_SECONDS=30
expect "stopped by a signal: the owner hears that the run stopped, and to check the backups" 143 1 \
    "it stopped before it was done (status 143)." \
    "$HEALTHY How far it got is in the details. Check that the backup container runs"
check "stopped by a signal during the restart: the mark of an unfinished update stays" marked update

# 34b. The run after one that was cut off during its update judges the server
#      it left, before anything else: put back if it does not pass (also when
#      it is not healthy, which would otherwise end the run), and an ordinary
#      run if it does.
setup
cut_off update
run_update FAKE_HEALTH=unhealthy
expect "after a run that was cut off, a server that does not pass: put back" 1 1 \
    "after its update the server did not pass its check (it did not answer as healthy (it is: running unhealthy), after a run that was cut off), $PUTBACK"
check "after a run that was cut off, a server that does not pass: the hold is written" held
check "after a run that was cut off, a server that does not pass: nothing is pulled" none ' pull '
check "after a run that was cut off, a server that does not pass: the mark is gone" settled
setup
cut_off update
run_update
expect "after a run that was cut off, a server that passes: an ordinary run" 0 0
check "after a run that was cut off, a server that passes: updated" recreated 1
check "after a run that was cut off, a server that passes: the mark is gone" settled

# 34b2. ... and it is remembered across the cut that the server was held back
#       before that run already.
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_signalled "$T/ups" FAKE_UP_SECONDS=30
check "a held server's next try, cut off: the mark says that it was held before" marked "update again"
: >"$T/sent"
run_update FAKE_HEALTH_UP=unhealthy # the server that run left does not pass
expect "a held server's next try, cut off, and it does not pass: said as held back before as well" 1 1 \
    "It was held back before this run as well (~/minecraft/held-back.env), so it needs a look: the newest versions do not pass here."
setup
cut_off "back again"
run_update
expect "a step back of a held server's next try, cut off: said as held back before as well" 1 1 \
    "(a step back was cut off), $PUTBACK" "It was held back before this run as well"
setup
cut_off "update again"
run_update FAKE_RUNNING=false
check "a held server's next try, cut off, and the server stopped: told, and still known as held before" marked "update again told"

setup
cut_off "update again"
run_update FAKE_HEALTH_UP=unhealthy # the try that was cut off has passed; this run's own update does not
expect "a held server's next try passed after all, and this run's update fails: an ordinary step back" 1 1 "$PUTBACK Checked at" "Nothing to do"
never "a held server's next try passed after all, and this run's update fails: not called held back before" "held back before this run as well"

# 34c. Cut off during its own step back: the server may pass on the new
#      versions by now, and is put back all the same, because the hold may be
#      written and the image names not yet pointed back.
setup
cut_off back
run_update
expect "after a step back that was cut off: it is done again" 1 1 \
    "after its update the server did not pass its check (a step back was cut off), $PUTBACK"
check "after a step back that was cut off: the hold is written" held
check "after a step back that was cut off: the image names point back" count 'pins restore-images' 1
check "after a step back that was cut off: recreated once, nothing pulled" [ "$(ups) $(called ' pull ')" = "1 0" ]
check "after a step back that was cut off: the mark is gone" settled

# 34d. Cut off during the download: nothing ran on new versions, but the image
#      names may point at them. They go back, and the run is an ordinary one.
setup
run_signalled "$T/pulled" FAKE_PULL_SECONDS=30
expect "stopped by a signal during the download: said" 143 1 "it stopped before it was done (status 143)."
check "stopped by a signal during the download: the mark says so" marked pull
setup
cut_off pull
run_update
expect "after a download that was cut off: an ordinary run" 0 0
first=$(grep -n -m1 -E "pins restore-images|State.Running" "$T/calls" | cut -d: -f2-)
[ "$first" = "pins restore-images $before" ] && ok "after a download that was cut off: the image names go back first" \
    || bad "after a download that was cut off: the image names go back first" "$first"
check "after a download that was cut off: updated, and the mark is gone" [ "$(ups)$(pending && echo " mark")" = 1 ]
setup
cut_off pull
echo '{"unpinned": []}' >"$next" # what that run had noted of what runs
run_update FAKE_RUNNING=false
check "after a download that was cut off: by that run's own note of what runs" count "pins restore-images $next" 1
# ... also when the server has been stopped since: the names go back, no word.
setup
cut_off pull
run_update FAKE_RUNNING=false
expect "after a download that was cut off, a stopped server: nothing said" 0 0
check "after a download that was cut off, a stopped server: the image names go back" count 'pins restore-images' 1
check "after a download that was cut off, a stopped server: the mark is gone" settled

# 34e. After a cut-off update the server does not run: it is not started (it
#      may have been stopped on purpose), the owner hears it once, and the
#      first run that finds it running judges it.
setup
cut_off update
run_update FAKE_RUNNING=false
expect "after a run that was cut off, a server that does not run: said, with how to start it" 1 1 \
    "a run of it was cut off in the middle of an update, and the server does not run now. It did not start it, because you may have stopped it yourself." \
    "M ?M: the server is not running (it is: exited), so friends cannot join." \
    "To start it: mc-stack up -d. The next weekly update then checks first whether the versions it was left on work"
check "after a run that was cut off, a server that does not run: nothing is started" none ' up '
check "after a run that was cut off, a server that does not run: the mark stays, and says that it was told" marked "update told"
: >"$T/sent"
run_update FAKE_RUNNING=false
expect "after a run that was cut off, a server that still does not run: not said again" 0 0
check "after a run that was cut off, a server that still does not run: the mark stays" marked "update told"
run_update FAKE_HEALTH=unhealthy
expect "after a run that was cut off, a server that runs again and does not pass: put back" 1 1 "after a run that was cut off), $PUTBACK"
check "after a run that was cut off, a server that runs again and does not pass: the mark is gone" settled

# 34f. The download fails, or the server is stopped during it: the image
#      names that the part of the download that worked has moved go back.
setup
run_update FAKE_PULL=1
expect "a download that fails: said" 1 1 "the new versions could not be downloaded, so this update did not touch the server."
check "a download that fails: the image names point back at what runs" count 'pins restore-images' 1
check "a download that fails: no mark of an unfinished update" settled
setup
run_update FAKE_STOP_AT_PULL=1
expect "a server stopped during the download: nothing said" 0 0
check "a server stopped during the download: the image names point back at what runs" count 'pins restore-images' 1
check "a server stopped during the download: no mark of an unfinished update" settled
setup
run_update FAKE_PULL=1 FAKE_PINS_RESTORE=1
expect "a download that fails, and names that cannot be pointed back: said as the download" 1 1 "the new versions could not be downloaded"
logged "a download that fails, and names that cannot be pointed back: in the log" "could not point the image names back at what runs"
check "a download that fails, and names that cannot be pointed back: the next run tries that again" marked pull

# 34g. The update's wait. A server that is slow to start has its 10 minutes:
#      looked at again every 5 s, no step back.
setup
run_update FAKE_SLOW_UP=7
expect "a slow start: waited for, and a good run" 0 0
check "a slow start: looked at again until it answered" [ "$(slept)" = 7 ]
check "a slow start: not put back" recreated 1
# ... one that never comes up is put back after those 10 minutes, not before.
setup
run_update FAKE_HEALTH_UP=unhealthy
expect "a start that never comes up: put back" 1 1 "$UNHEALTHY, $PUTBACK"
check "a start that never comes up: after its 10 minutes" [ "$(slept)" = 120 ]
check "a start that never comes up: the step back was made with the hold there" made 2 held
check "a start that never comes up: the update itself without one" made 1 free
# ... a look that Docker does not answer undoes no update.
setup
run_update FAKE_DEAF_UP=2
expect "Docker gives no answer for a moment after the update: no step back" 0 0
check "Docker gives no answer for a moment after the update: looked again" [ "$(slept)" = 2 ]
# ... a server that has stopped is not waited for.
setup
run_update FAKE_STATUS_UP=exited
expect "a server that has stopped after the update: put back" 1 1 \
    "after its update the server did not pass its check (it did not answer as healthy (it is: exited healthy)), $PUTBACK"
check "a server that has stopped after the update: at once" [ "$(slept)" = 0 ]
# ... and neither is a plugin that failed to load on a healthy server.
setup
run_update FAKE_LOG_UP="$ERRLINE"
check "a plugin that fails after the update: put back at once" [ "$(slept) $(ups)" = "0 2" ]
# ... an error line that names no plugin failure is none.
setup
run_update FAKE_LOG_UP="[05:15:03 ERROR]: Something else went wrong while saving chunks"
expect "an error line that is no plugin failure: a good run" 0 0
# ... a plugin that fails on the old versions too: said, as something to look at.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_LOG_BACK="$ERRLINE"
expect "a plugin fails after the step back: said, as something to look at" 1 1 \
    "and after it tried to put the server back on what ran before, the server does not pass either (a plugin failed to load)." \
    "$HEALTHY It needs a look."
never "a plugin fails after the step back: nobody is told that nothing is to do" "Nothing to do"

# ... the 10 minutes count from the moment the containers are started, not
# from the start of the restart (stopping the old server takes its own time).
setup
run_update FAKE_UP_SECONDS=3 FAKE_HEALTH_UP=unhealthy
check "a restart that takes its time: the wait is still the whole 10 minutes" [ "$(slept)" = 120 ]

# 34g2. Leftover jars are asked for only once the server that was put back
#       has had its start, and a look that fails is tried again.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_SLOW_BACK=4 FAKE_STRAYS=ViaVersion-5.13.3.jar
expect "leftover jars with a slow start of the old versions: put back" 1 1 "$PUTBACK"
between=$(sed -n '/ up .*minecraft backup$/h;/ up .*minecraft backup$/!H;${x;p}' "$T/calls" | sed '/^pins strays/q' | grep -c 'State.Status}} {{if')
[ "$between" -ge 5 ] && ok "leftover jars with a slow start: asked for after the start, not during it" \
    || bad "leftover jars with a slow start: asked for after the start, not during it" "$between looks before strays"
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_STRAYS=ViaVersion-5.13.3.jar FAKE_STRAYS_FAIL=2
expect "leftover jars, and the look for them fails twice: found at the third" 1 1 "$PUTBACK"
check "leftover jars, and the look for them fails twice: the server is started once more" recreated 3
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_STRAYS_FAIL=9
expect "the look for leftover jars keeps failing: the step back still ends" 1 1 "$PUTBACK"
check "the look for leftover jars keeps failing: three tries" [ "$(wc -l <"$T/straytries")" = 3 ]
check "the look for leftover jars keeps failing: one may have been removed, so one more start" recreated 3
setup
run_update FAKE_HEALTH_UP=unhealthy
check "no leftover jars: no extra start" recreated 2
# ... the start that follows the removal is the one that counts.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_STRAYS=ViaVersion-5.13.3.jar FAKE_HEALTH_LAST=unhealthy
expect "leftover jars removed, and the server does not come up after that: said, to look at" 1 1 \
    "and after it tried to put the server back on what ran before, the server does not pass either (it did not answer as healthy (it is: running unhealthy))."
never "leftover jars removed, and the server does not come up after that: nobody is told that nothing is to do" "Nothing to do"

# 34h. The Minecraft version is looked at right before every restart of a
#      step back, not only at its start.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_SAME="0 0 0 3"
expect "a Minecraft version changed while the step back was prepared: no restart into it" 1 1 \
    "$UNHEALTHY, but it was not put back on what ran before: compose.yaml sets another Minecraft version than the one the server ran"
check "a Minecraft version changed while the step back was prepared: no second recreate" recreated 1
check "a Minecraft version changed while the step back was prepared: the hold just written is gone" free
check "a Minecraft version changed while the step back was prepared: no mark" settled
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_STRAYS=ViaVersion-5.13.3.jar FAKE_PINS_SAME="0 0 0 0 3"
expect "a Minecraft version changed before the step back's last restart: that one is left out" 1 1 \
    "$UNHEALTHY, so it put the server back on what ran before the update, but left out its last restart: compose.yaml sets another Minecraft version"
check "a Minecraft version changed before the step back's last restart: two recreates, not three" recreated 2

# 34i. What the step back says about its result.
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_CHECK=2
expect "back, but whether exactly could not be looked at: said as that" 1 1 \
    "$PUTBACK Whether everything is exactly as before could not be checked, though." \
    "$HEALTHY It needs a look when convenient."
never "back, but whether exactly could not be looked at: no difference is claimed" "not exactly"
check "back, but whether exactly could not be looked at: no mark" settled
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_UNPINNED=1
expect "back, with a plugin that could not be held: named" 1 1 \
    "Nothing to do: it stays on these versions this week, and next Monday the update tries the newest again. A restart of the server may take a newer version of what could not be held, though: viaversion."
setup
echo "PAPER_BUILD=277" >"$T/home/minecraft/held-back.env"
run_update FAKE_HEALTH_UP=unhealthy FAKE_UNPINNED=1
expect "held back before as well, with a plugin that could not be held: both said" 1 1 \
    "It was held back before this run as well (~/minecraft/held-back.env), so it needs a look: the newest versions do not pass here. A restart of the server may take a newer version of what could not be held, though: viaversion."
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_RESTORE=1
check "images that cannot be pointed back: no hold is left without a step back" free
check "images that cannot be pointed back: the next run takes the step back up" marked back
setup
run_update FAKE_HEALTH_UP=unhealthy FAKE_PINS_HOLD=1
check "a hold that cannot be written: none is left" free

# 34j. A server stopped during the download, and the image names cannot be
#      pointed back: said, because a start by hand may take the newer images.
setup
run_update FAKE_STOP_AT_PULL=1 FAKE_PINS_RESTORE=1
expect "stopped during the download, names not pointed back: said" 1 1 \
    "the server was stopped while the update downloaded new versions, so nothing was restarted. The image names could not be pointed back at the versions that run, though: a restart of the server by hand may take newer ones until next week's run sets that right."
check "stopped during the download, names not pointed back: the next run tries again" marked pull
check "stopped during the download, names not pointed back: nothing is recreated" none ' up '
setup
run_update FAKE_PULL=1 FAKE_PINS_RESTORE=1
expect "a download that fails, names not pointed back: both said in one message" 1 1 \
    "the new versions could not be downloaded, so this update did not touch the server. It tries again next week. The image names could not be pointed back"

# 34j2. Cut off during the download, the names cannot be pointed back now,
#       and the server has been stopped since: said, not skipped.
setup
cut_off pull
run_update FAKE_RUNNING=false FAKE_PINS_RESTORE=1
expect "after a cut-off download, a stopped server, names not pointed back: said" 1 1 \
    "a run of it was cut off while it downloaded new versions, and the server does not run now. The image names could not be pointed back"
check "after a cut-off download, a stopped server, names not pointed back: the mark stays" marked pull
setup
cut_off pull
run_update FAKE_PINS_RESTORE=1 FAKE_PULL=1
expect "after a cut-off download, a running server, names not pointed back: the run goes on" 1 1 "the new versions could not be downloaded"

# 34k. After a cut-off run, a stopped server: said once, and a state that
#      cannot be read is no stop.
setup
cut_off update
run_update FAKE_DEAD=1
expect "after a cut-off run, a state that cannot be read: said as that" 1 1 "it could not find out whether the server runs"
never "after a cut-off run, a state that cannot be read: nobody is told that it does not run" "does not run now"
check "after a cut-off run, a state that cannot be read: the mark stays" marked update

# 34k2. A message that does not get out is kept, and the next run sends it
#       first, with its day. Each is kept by itself.
unsent=$T/home/.local/state/minecraft/update-unsent
setup
cut_off update
run_update FAKE_RUNNING=false FAKE_ALERT=1
expect "a message that does not get out: nothing arrives" 1 0
check "a message that does not get out: kept once, with its day" [ "$(cut -f1 "$unsent")" = "$(TZ=$zone date '+%Y-%m-%d')" ]
check "a message that does not get out: the stopped server counts as said" marked "update told"
run_update FAKE_RUNNING=false
expect "a kept message: sent by the next run, which has nothing more to say" 0 1 \
    "weekly update: on $(TZ=$zone date '+%Y-%m-%d') (this did not get out then): a run of it was cut off in the middle of an update, and the server does not run now."
check "a kept message: gone once it is out" [ ! -e "$unsent" ]
setup
run_update FAKE_PULL=1
check "a message that got out: nothing is kept" [ ! -e "$unsent" ]
setup
mkdir -p "${unsent%/*}"
printf '%s\t%s\n' 2026-12-21 "Minecraft server's weekly update: an old word. Details: journalctl --user -u minecraft-update" >"$unsent"
run_update FAKE_ALERT=1
expect "a kept message that still cannot be sent: a good run otherwise" 0 0
check "a kept message that still cannot be sent: it stays" [ "$(wc -l <"$unsent")" = 1 ]
logged "a kept message that still cannot be sent: in the log" "a message of an earlier run still cannot be sent"
run_update FAKE_ALERT=1 FAKE_PULL=1
check "a second message that cannot be sent: both are kept" [ "$(wc -l <"$unsent")" = 2 ]
run_update
expect "two kept messages: both arrive, each with its day" 0 2 \
    "weekly update: on 2026-12-21 (this did not get out then): an old word." \
    "weekly update: on $(TZ=$zone date '+%Y-%m-%d') (this did not get out then): the new versions could not be downloaded"
check "two kept messages: none is left" [ ! -e "$unsent" ]

# 34k2b. Docker gives no answer right after the download: the image names are
#        pointed back before the run ends.
setup
run_update FAKE_DEAD_AFTER_PULL=1
expect "Docker is silent after the download: said" 1 1 "it could not find out whether the server runs, so it did not update it."
check "Docker is silent after the download: the image names point back at what runs" count 'pins restore-images' 1
check "Docker is silent after the download: nothing is recreated" none ' up '

# 34k3. The mark of an unfinished run is cleared only once the message about
#       its end is kept: a run that is cut off while it looks at the server
#       for that message leaves the mark, and the next run says it again.
setup
run_killed "$T/hung" FAKE_STATUS_UP=exited FAKE_STATUS_BACK=exited FAKE_HANG_AT_LOOK=2
check "killed between the verdict of a step back and its message: the mark is still there" marked back
check "killed between the verdict of a step back and its message: no message yet" [ "$(sent)" = 0 ]
sleep 4 # the look that hung is in a process group of its own (timeout) and still holds the lock that long
run_update FAKE_HEALTH=unhealthy
expect "killed between the verdict of a step back and its message: the next run does it again and says it" 1 1 "(a step back was cut off), $PUTBACK"
check "killed between the verdict of a step back and its message: then the mark is gone" settled

# ... the same for a step back that went well.
setup
run_killed "$T/hung" FAKE_STATUS_UP=exited FAKE_HANG_AT_LOOK=2
check "killed between a good step back and its message: the mark is still there" marked back
check "killed between a good step back and its message: no message yet" [ "$(sent)" = 0 ]
sleep 4

# 34k4. A message that does not end the run is kept as well when it does not
#       get out.
setup
run_update FAKE_BACKUPS=none FAKE_ALERT=1
expect "a side message that does not get out: a good run otherwise" 0 0
check "a side message that does not get out: kept" [ "$(grep -c "no checked backup" "$unsent")" = 1 ]
run_update
expect "a kept side message: sent by the next run, with its day" 0 1 \
    "weekly update: on $(TZ=$zone date '+%Y-%m-%d') (this did not get out then): the world has had no checked backup for two days or more"
check "a kept side message: none is left" [ ! -e "$unsent" ]

# 34l. The agent of a trial that was cut off cannot be put back: said, and the
#      run goes on. It is asked before anything that can end the run.
setup
run_update FAKE_SETTLE=6
expect "an agent that cannot be put back after a cut-off trial: said, and a good run otherwise" 0 1 \
    "a change of the playit agent (the tunnel friends join through) was left unfinished earlier, and it could not be finished now. If friends cannot join, it needs a look: mc-stack logs playit."
setup
run_update FAKE_SETTLE=1
expect "a settle that ends with another error: in the log only" 0 0
logged "a settle that ends with another error: in the log only (the line)" "agent-update.py settle ended with 1"
setup
cut_off update
run_update FAKE_HEALTH=unhealthy
first=$(head -n 1 "$T/calls")
[ "$first" = "agent-update settle" ] && ok "after a cut-off run: the agent is settled before the server is put back" \
    || bad "after a cut-off run: the agent is settled before the server is put back" "$first"

# 35. A host without host-alert: the run fails as before, and nothing else.
setup
rm "$T/home/.local/bin/host-alert"
run_update FAKE_HEALTH=unhealthy
[ "$status" = 1 ] && grep -q "minecraft is not healthy; not updating" "$T/out" \
    && ok "without host-alert the run fails with its line in the log" \
    || bad "without host-alert the run fails with its line in the log" "status $status: $(cat "$T/out")"
check "without host-alert nothing is looked up for a message" none 'State.Status'

# 36. host-alert cannot send: tried once more at the end, logged, and the
#     run's status stays the failure's.
setup
run_update FAKE_PULL=5 FAKE_ALERT=1
[ "$status" = 5 ] && [ "$(sent)" = 0 ] && grep -q "the message to the owner was not sent" "$T/out" \
    && ok "a message that cannot be sent: logged, the status unchanged" \
    || bad "a message that cannot be sent: logged, the status unchanged" "status $status: $(cat "$T/out")"
twice "a message that cannot be sent: two tries with the same text"

# 37. The first try fails, the second gets through: one message, the same text.
setup
run_update FAKE_PULL=5 FAKE_ALERT_FIRST=1
expect "a message that gets through at the second try is sent once" 5 1 "the new versions could not be downloaded"
twice "a message that gets through at the second try: two tries with the same text"

# 38. The unit's time limit ends the run while the message is on its way: the
#     try that was cut off is repeated, and the message arrives.
setup
run_signalled "$T/tried" FAKE_PULL=5 FAKE_ALERT_SECONDS=30
expect "cut off while the message is on its way: it is sent again and arrives" 143 1 "the new versions could not be downloaded"
twice "cut off while the message is on its way: two tries with the same text"
check "cut off while the message is on its way: not a new look" count 'State.Status' 1

# 39. Stopped by a signal, and the first try to say so fails: tried again.
setup
run_signalled "$T/ups" FAKE_UP_SECONDS=30 FAKE_ALERT_FIRST=1
expect "stopped by a signal with a first try that fails: the message arrives" 143 1 "it stopped before it was done (status 143)."
twice "stopped by a signal with a first try that fails: two tries with the same text"

# 40. The time limit ends the run during the look at the server for the
#     message: nothing half-written goes out; the message is written again.
setup
run_signalled "$T/looked" FAKE_PULL=5 FAKE_LOOK_SECONDS=30
expect "cut off during the look for the message: a whole message arrives" 143 1 \
    "the new versions could not be downloaded" "$HEALTHY"
check "cut off during the look for the message: nothing half-written was sent" [ "$(wc -l <"$T/tried")" = 1 ]

# 41. An unforeseen error, and the unit is stopped while its message is on the
#     way: the sending is not cut off any more, and the status is the error's.
setup
run_signalled "$T/tried" XDG_STATE_HOME=/proc/nowhere FAKE_ALERT_SECONDS=2
if [ "$status" != 0 ] && [ "$status" != 143 ]; then
    expect "a signal during the last message: it still arrives" "$status" 1 "it stopped before it was done (status $status)."
else
    bad "a signal during the last message: it still arrives" "status $status"
fi

# 42. Docker hangs when asked how the server is, and no signal comes: the look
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
SECONDS=0
run_update FAKE_PULL=5 FAKE_LOOK_SECONDS=30
expect "Docker hangs at the look for the message: said as not known, the status unchanged" 5 1 \
    "the new versions could not be downloaded" "$UNKNOWN"
[ "$(tail -n 1 "$T/limits")" = "--kill-after=5 20" ] && [ "$SECONDS" -lt 25 ] \
    && ok "Docker hangs at the look for the message: the look had its limit of 20 s" \
    || bad "Docker hangs at the look for the message: the look had its limit of 20 s" "limits: $(cat "$T/limits"); $SECONDS s"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
