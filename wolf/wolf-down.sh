#!/usr/bin/env bash
# Stop Wolf and everything it started (README.md here). Idempotent. Run by
#   - wolf-up.sh with --supervisor: before Wolf starts and whenever it exits,
#     while wolf-up.sh holds the GPU locks (wolf-up.sh then deletes the GPU
#     claim itself);
#   - wolf.service's ExecStopPost, once wolf-up.sh has exited, in case it was
#     killed before it could clean up. Without --supervisor it first takes the
#     supervisor lock, so it never runs under a live wolf-up.sh, and deletes
#     the GPU claim ~/.local/state/gpu-claims/wolf once nothing is left, and
#     after it the reservation against miners.
# In order: every process in each game's container gets SIGTERM and up to
# 30 s to quit while Wolf, whose compositor the game draws on, is still up;
# then Wolf and its PulseAudio are stopped and removed with their runtime
# volume (the external driver volume is never removed); then anything still
# there, such as a game Wolf started meanwhile, is removed by force, and the
# runtime volume with it. It exits 0 only once no Wolf container (and no
# runtime volume) is left.
set -uo pipefail

HERE=$(dirname "$(readlink -f "$0")")
COMPOSE=$HERE/compose.yaml
STATE=$HOME/.local/state/wolf
CLAIM=$HOME/.local/state/gpu-claims/wolf
GPU_YIELD=$HOME/.local/bin/gpu-yield
unset "${!GPU_YIELD_@}" # its test-only overrides

say() { printf 'wolf-down: %s\n' "$*" >&2; }

supervisor=0
if [ "${1:-}" = --supervisor ]; then
    supervisor=1
else
    mkdir -p "$STATE"
    exec 7>>"$STATE/supervisor.lock"
    flock -w 15 7 || { say "a Wolf supervisor is running; leaving its containers alone"; exit 1; }
fi

# compose needs the ${WOLF_*} values only to parse the file, not to stop it.
# (WOLF_DATA must parse as an absolute path, as a bind source.)
export WOLF_RENDER_NODE=- WOLF_GPU_UUID=- WOLF_CARD=- WOLF_NVIDIA_DEVICE=- WOLF_NVENC_DEVICE=- WOLF_DATA=/nonexistent

# One time budget for the whole cleanup (wolf.service's TimeoutStopSec covers
# two of them, as wolf-up.sh may run it twice, plus compose's end), and a time
# limit on every Docker call within it: a daemon that hangs instead of failing
# must not hold the cleanup past the unit's stop timeout. A call that times out
# counts as a failure, so verification fails and the claim stays.
# WOLF_DOWN_BUDGET and WOLF_DOCKER_TIMEOUT exist for ../tests/wolf.sh only.
end=$((SECONDS + ${WOLF_DOWN_BUDGET:-100}))
# within CAP CMD...: run CMD for at most CAP seconds and never past the budget
# (1 s is kept for timeout's SIGKILL grace); fail at once (124) when nothing
# is left of it.
within() {
    local n=$((end - SECONDS - 1))
    ((n > $1)) && n=$1
    shift
    ((n > 0)) || return 124
    timeout --kill-after=1 "$n" "$@"
}
dk() { within "${WOLF_DOCKER_TIMEOUT:-20}" docker "$@"; }

# IDs of Wolf's containers, one per line, or a failure if Docker cannot be
# asked. Games carry the label Wolf's config gives them (base_create_json;
# wolf-check.py requires it) and are named "<runner name>_<session id>":
# "WolfMinecraft_" here. "WolfPulseAudio" is Wolf's fallback PulseAudio
# container (compose.yaml makes sure it is never started). wolf-up.sh's
# helpers carry wangcraft.wolf=helper. Wolf itself and its PulseAudio are compose
# project "wolf".
apps() {
    dk ps -q "$@" --filter label=wangcraft.wolf=app \
        && dk ps -q "$@" --filter 'name=^WolfMinecraft_'
}
everything() {
    apps -a \
        && dk ps -aq --filter 'name=^WolfPulseAudio$' \
        && dk ps -aq --filter label=wangcraft.wolf=helper \
        && dk ps -aq --filter label=com.docker.compose.project=wolf
}
# No `|| true` anywhere here: under pipefail a failing docker ps or sort must
# fail the listing, never pass for "nothing left".
uniq_ids() { sort -u; }

running=$(apps | uniq_ids) || { say "cannot list containers"; running=; }
if [ -n "$running" ]; then
    say "stopping Wolf's games: $(dk inspect -f '{{.Name}}' $running 2>/dev/null | tr '\n' ' ')"
    # Docker's stop signal reaches the container's init, which passes it to
    # the game's process group (config.toml's Init and TINI_KILL_PROCESS_GROUP);
    # SIGTERM to every other process in the container as well catches
    # anything outside that group (and games started before that setting).
    for c in $running; do
        dk exec -u 0 "$c" sh -c 'kill -TERM -1' >/dev/null 2>&1 &
    done
    wait
    within 45 docker stop -t 30 $running >/dev/null \
        || say "docker stop failed; they are removed by force below"
fi

# -p wolf: the same project as wolf-up.sh's, whatever COMPOSE_PROJECT_NAME says.
within 40 docker compose -p wolf -f "$COMPOSE" down -v --timeout 20 >/dev/null 2>&1 \
    || say "docker compose down failed; Wolf is removed by force below"

# Then the runtime volume (PulseAudio's and Wolf's sockets), which
# compose down -v removes but a forced removal does not.
while :; do
    # List what is left; done when nothing is. Past the budget, fail (the
    # claim stays). Otherwise remove it and look again.
    if left=$(everything | uniq_ids); then
        if [ -z "$left" ]; then
            vols=$(dk volume ls -q --filter 'name=^wolf_runtime$') || vols="(Docker did not answer)"
            [ -n "$vols" ] || break
            left="volume $vols"
        fi
    else
        left="(Docker did not answer)"
    fi
    if [ "$SECONDS" -ge "$end" ]; then
        say "Wolf containers are still there: $left"
        exit 1
    fi
    case $left in
    "volume wolf_runtime") dk volume rm wolf_runtime >/dev/null 2>&1 || true ;;
    "("* | "volume "*) ;;
    *) dk rm -f -v $left >/dev/null 2>&1 || true ;;
    esac
    # Without wolf-up.sh's lock descriptors (see its watch).
    sleep 1 5>&- 6>&- 7>&- 8>&- 9>&-
done

[ "$supervisor" = 0 ] || exit 0
rc=0
if ! rm -f -- "$CLAIM"; then
    say "cannot delete $CLAIM: llm-start stays blocked until it is gone"
    rc=1
fi
# The same for the reservation against miners (wolf-up.sh). Only a
# gpu-yield that surely does not exist (no miner service here) is skipped.
if [[ $(LC_ALL=C stat -- "$GPU_YIELD" 2>&1) != *": No such file or directory" ]] \
    && ! "$GPU_YIELD" --release wolf; then
    say "Wolf's cards may still be reserved against mining: run ~/wolf/wolf-down.sh"
    rc=1
fi
exit "$rc"
