#!/usr/bin/env bash
# Wolf's supervisor (README.md here): the main process of wolf.service
# (`stream-start`). In order, it
#   1. takes the host's GPU locks, and holds them until it exits:
#      ~/.local/state/gpu-owner.lock SHARED (llama-server holds it exclusively,
#      so the two never overlap; a conflict exits 76) and gpu-job's
#      maintenance lock SHARED (the nightly installs driver packages only under
#      its exclusive half, so it waits while Wolf runs, and Wolf waits for an
#      install in progress),
#   2. removes whatever a previous run left behind (wolf-down.sh),
#   3. finds the streaming card's device nodes from its UUID and, on a host with
#      the miner service (CARD_LOCKS below), takes the cards behind them from it,
#   4. makes sure the NVIDIA driver volume matches the loaded kernel module and
#      the driver Dockerfile, rebuilding it otherwise,
#   5. builds the Minecraft app image if there is none (update.py keeps it
#      current),
#   6. makes sure the apps' confined network exists, seeds Wolf's config if
#      there is none, and keeps Wolf's data private,
#   7. runs Wolf (docker compose up) until Wolf exits or the unit is stopped,
#   8. on any exit, runs wolf-down.sh: Wolf's apps are stopped gracefully, then
#      Wolf, and it exits only once no Wolf container is left.
# Wolf starts each app's container through the Docker socket, so dockerd owns
# it and it lives outside this unit's cgroup: systemd cannot see it. Step 8 is
# why the locks cover every container's lifetime. The unit uses
# KillMode=mixed, so a stop sends SIGTERM to this script alone, and its
# ExecStopPost runs wolf-down.sh again in case this script was killed
# outright. For that case the GPU claim ~/.local/state/gpu-claims/wolf is
# written once the locks are held and deleted only after a cleanup verified
# that no Wolf container is left: llama-server's guards refuse to start while
# it exists, because the locks die with the processes and the containers may
# not.
# update.py (README.md, "Updating") runs this script too, to try a new version
# before it is used: with WOLF_TRIAL=1, the images in WOLF_IMAGE and
# WOLF_APP_IMAGE, a data folder of its own in WOLF_DATA, and other ports.
set -euo pipefail
umask 077

HERE=$(dirname "$(readlink -f "$0")")
COMPOSE=$HERE/compose.yaml
TRIAL=${WOLF_TRIAL:-}
# WOLF_DATA is set only by update.py's trials and by ../tests; compose.yaml mounts
# the same path.
DATA=${WOLF_DATA:-/mnt/fast/wolf}
export WOLF_DATA=$DATA
VOLUME=nvidia-driver-vol
FILL=wolf-nvidia-fill
FILL_RECIPE=fill2
APP_IMAGE=wolf-prismlauncher:java25
[ -z "$TRIAL" ] || APP_IMAGE=${WOLF_APP_IMAGE:?}
WOLF_REPO=ghcr.io/games-on-whales/wolf
APP_NET=wolf-apps
APP_BRIDGE=br-wolf-apps
APP_SUBNET=172.31.43.0/24
STATE=$HOME/.local/state/wolf
# The Wolf image update.py chose, by digest, instead of compose.yaml's.
WOLF_PIN=$STATE/wolf-image
CLAIM=$HOME/.local/state/gpu-claims/wolf
# Both Dockerfiles use nothing from a build context: an empty one.
CONTEXT=$STATE/empty-context
OWNER_LOCK=$HOME/.local/state/gpu-owner.lock
# The same file gpu-job uses.
MAINT_LOCK=$HOME/.local/state/nightly-upgrade/gpu-maintenance.lock
# The host's miner service, if installed: one lock file per card (named by its
# device minor), and the host's helper that stops a miner and waits until it is
# gone. Without those files nothing below about it happens.
CARD_LOCKS=/var/lib/wangcoin/cards
GPU_YIELD=$HOME/.local/bin/gpu-yield
unset "${!GPU_YIELD_@}" # its test-only overrides
# The streaming card, by UUID (bus numbers and device minors can change; the
# UUID does not). From the host's untracked ~/.config/wangcraft/wolf.env
# (wolf.env.example here), which wolf.service reads.
[[ ${WOLF_GPU_UUID:-} =~ ^GPU-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] \
    || { echo "wolf-up: set WOLF_GPU_UUID=GPU-... in ~/.config/wangcraft/wolf.env (nvidia-smi -L)" >&2; exit 1; }
export WOLF_GPU_UUID

log() { printf 'wolf-up: %s\n' "$*"; }
# dt SECONDS ARGS...: docker with a time limit, so a daemon that hangs cannot
# hold a start (or the stop that interrupts it) for long. The two image builds
# and `compose up` run without one: they are long and cancellable (bg).
dt() { local t=$1; shift; timeout --kill-after=5 "$t" docker "$@"; }
die() { printf 'wolf-up: %s\n' "$*" >&2; exit 1; }

# A stop (SIGTERM from systemd) only sets a flag; the script then leaves
# through its EXIT trap. Bash runs a trap only between commands, so long
# steps run in the background while the script polls the flag (a foreground
# `docker build` would hold a stop back for minutes, and a bare `wait` misses
# a signal that lands just before it starts). Everything runs inside main(),
# called on the last line, so the trap exists, and locks are taken, only once
# bash has parsed the whole file. A SIGTERM that lands while bash is still
# reading the file can make bash itself fail with a parse error ("trap: line
# 2: unexpected EOF while looking for matching `)'", status 2; seen in a real
# start and in ../tests/wolf.sh); nothing is locked or started by then, and
# wolf.service's ExecStopPost cleans up anyway.
stop_requested=0

# stop_point: leave now if a stop was requested.
stop_point() {
    [ "$stop_requested" = 0 ] && return 0
    log "stop requested; leaving" >&2
    exit 0
}

# watch PID: return once PID has exited or a stop was requested. The sleep
# gets no lock descriptors: one left over from an interrupted wait would
# otherwise hold the locks for up to half a second after this script exits.
watch() {
    while [ "$stop_requested" = 0 ] && kill -0 "$1" 2>/dev/null; do
        sleep 0.5 5>&- 6>&- 7>&- 8>&- 9>&- &
        wait $! 2>/dev/null || true
    done
}

# bg CMD...: run CMD and return its status. On a stop request, CMD gets
# SIGTERM and the script exits (cleanup runs in the EXIT trap). CMD's stdin
# is /dev/null (bash's rule for background commands).
bg() {
    local pid rc=0
    "$@" &
    pid=$!
    watch "$pid"
    if [ "$stop_requested" = 1 ]; then
        # SIGTERM, then SIGKILL after 10 s: a stop must not wait on it.
        kill -TERM "$pid" 2>/dev/null || true
        for _ in $(seq 20); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.5 5>&- 6>&- 7>&- 8>&- 9>&-
        done
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        stop_point
    fi
    wait "$pid" || rc=$?
    return "$rc"
}

# reserve_cards N M: no miner on the cards behind /dev/nvidia<N> and <M>.
# This shell opens their lock files (fds 5 and 6) and so holds them until it
# exits; gpu-yield stops the miners, waits (10 s at most), locks the files and
# leaves a registration named wolf that outlives this script, as the claim
# does: it is removed only after a cleanup verified that no container is left.
# A card without a lock file is not one the miners use. If the files cannot be
# listed for any reason but a missing folder (no miner service here), or one
# cannot be opened, Wolf does not start.
reserve_cards() {
    local names fds=
    if ! names=$(LC_ALL=C ls -A --quoting-style=literal -- "$CARD_LOCKS" 2>&1); then
        [[ $names != *": No such file or directory" ]] || return 0
        die "cannot tell whether miners use the cards: $names"
    fi
    names=$'\n'$names$'\n'
    if [[ $names == *$'\n'"$1"$'\n'* ]]; then exec 5<"$CARD_LOCKS/$1"; fds=5; fi
    if [[ $names == *$'\n'"$2"$'\n'* ]]; then exec 6<"$CARD_LOCKS/$2"; fds=${fds:+$fds,}6; fi
    [ -n "$fds" ] || return 0
    log "taking the cards from the miners, if any run there"
    bg "$GPU_YIELD" --fds "$fds" --sticky wolf || die "the cards could not be taken from the miners (above)"
}

# The EXIT trap, set once the locks are held: the cleanup runs on every exit
# while this process still holds them, and the GPU claim goes only when it
# verified that nothing is left.
compose_pid=
on_exit() {
    local rc=$? down_rc=0
    trap '' TERM INT HUP
    "$HERE/wolf-down.sh" --supervisor || down_rc=$?
    if [ -n "$compose_pid" ]; then
        # compose may still be creating containers, or may have created some
        # after the sweep above and exited: end it (SIGKILL after 15 s), then
        # sweep again.
        kill -TERM "$compose_pid" 2>/dev/null || true
        for _ in $(seq 30); do kill -0 "$compose_pid" 2>/dev/null || break; sleep 0.5 5>&- 6>&- 7>&- 8>&- 9>&-; done
        kill -KILL "$compose_pid" 2>/dev/null || true
        wait "$compose_pid" 2>/dev/null || true
        down_rc=0
        "$HERE/wolf-down.sh" --supervisor || down_rc=$?
    fi
    if [ "$down_rc" -eq 0 ]; then
        if ! rm -f -- "$CLAIM"; then
            echo "wolf-up: cannot delete $CLAIM: llm-start stays blocked until it is gone" >&2
            [ "$rc" -ne 0 ] || rc=1
        fi
        # Only now may a miner use the cards again. Also after a start that
        # reserved nothing: a killed run may have left its reservation.
        # (Only a gpu-yield that surely does not exist is skipped.)
        if [[ $(LC_ALL=C stat -- "$GPU_YIELD" 2>&1) != *": No such file or directory" ]] \
            && ! "$GPU_YIELD" --release wolf; then
            echo "wolf-up: Wolf's cards may still be reserved against mining: run ~/wolf/wolf-down.sh" >&2
            [ "$rc" -ne 0 ] || rc=1
        fi
    else
        echo "wolf-up: cleanup left Wolf containers behind (see above); the GPU locks are released, but $CLAIM stays until ~/wolf/wolf-down.sh succeeds" >&2
        [ "$rc" -ne 0 ] || rc=1
    fi
    exit "$rc"
}

main() {
    # 1. Locks. The supervisor lock keeps a second copy of this script (run by
    #    hand) from cleaning up under a running Wolf.
    trap 'stop_requested=1' TERM INT HUP

    mkdir -p "$STATE" "$CONTEXT" "$(dirname "$OWNER_LOCK")" "$(dirname "$MAINT_LOCK")"
    exec 7>>"$STATE/supervisor.lock"
    if ! flock -n 7; then
        # An update's trial takes a minute or two, or some more if it rebuilds the
        # driver volume, and then ends by itself; its data folder exists only that
        # long.
        if [ -z "$TRIAL" ] && [ -d "$DATA/update-trial" ]; then
            log "an update is being tested; waiting for that to finish"
            bg flock -w 1200 7 || { echo "wolf-up: the test of an update did not finish" >&2; exit 75; }
        else
            echo "wolf-up: another Wolf supervisor is running" >&2
            exit 75
        fi
    fi
    exec 8>>"$OWNER_LOCK"
    flock -n -s 8 || { echo "wolf-up: llama-server holds the GPUs (gpu-owner.lock): llm-stop first" >&2; exit 76; }
    exec 9>>"$MAINT_LOCK"
    if ! flock -n -s 9; then
        log "waiting for the nightly upgrade's package install to finish (maintenance lock)"
        # flock(2) locks belong to the open file, which this shell shares with
        # the child, so the lock stays held after the child exits.
        bg flock -s 9
    fi

    # From here on every exit, whether an error, a stop or Wolf ending, runs
    # the cleanup (on_exit) while this process still holds the locks.
    trap on_exit EXIT
    # The claim's format is shared with the host's checker (~/.local/bin/gpu-unclaimed):
    # line 1 the boot id (a claim from an earlier boot is ignored: no container
    # survives a reboot), line 2 how to release it; written to a dot-file (the
    # checker ignores those) and renamed into place.
    mkdir -p "$(dirname "$CLAIM")"
    claim_tmp=$(mktemp "$(dirname "$CLAIM")/.wolf.XXXXXX")
    { cat /proc/sys/kernel/random/boot_id; echo "~/wolf/wolf-down.sh"; } >"$claim_tmp"
    mv -f -- "$claim_tmp" "$CLAIM"

    dt 30 info >/dev/null || die "the Docker daemon is not reachable"
    [ -d /mnt/fast ] && mountpoint -q /mnt/fast || die "/mnt/fast is not mounted"
    # Wolf's data lives on its own fixed-size volume (../host/fstab.wolf-volume),
    # so a game's files can never fill /mnt/fast; never write to the bare folder.
    volume=$DATA
    [ -z "$TRIAL" ] || volume=$(dirname "$DATA")
    mountpoint -q "$volume" || die "$volume is not mounted (its volume: sudo systemctl start mnt-fast-wolf.mount)"

    stop_point

    # 2. Leftovers from a run that was killed outright.
    "$HERE/wolf-down.sh" --supervisor || die "could not remove a previous run's containers"

    stop_point

    # 3. The card: nvidia-smi gives its PCI address with an 8-digit domain;
    #    sysfs and /proc use 4.
    bus=$(nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader -i "$WOLF_GPU_UUID") \
        || die "no GPU $WOLF_GPU_UUID"
    bus=${bus,,}
    pci=${bus: -12}
    [[ $pci =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || die "unexpected PCI address '$bus'"
    minor=$(awk -F: '/^Device Minor/ { gsub(/[ \t]/, "", $2); print $2 }' \
        "/proc/driver/nvidia/gpus/$pci/information")
    [[ $minor =~ ^[0-9]+$ ]] || die "no device minor for $pci"
    cards=(/sys/bus/pci/devices/"$pci"/drm/card*)
    renders=(/sys/bus/pci/devices/"$pci"/drm/renderD*)
    [ ${#cards[@]} -eq 1 ] && [ -e "${cards[0]}" ] || die "no single DRM card for $pci"
    [ ${#renders[@]} -eq 1 ] && [ -e "${renders[0]}" ] || die "no single render node for $pci"
    # NVENC (libnvidia-encode 595.112.07) also opens /dev/nvidia<N>, where N is
    # the card's index as NVML reports it (nvidia-smi's index), not its device
    # minor. On this host these differ (the streaming card was index 1 and minor 3
    # in 2026-12), and /dev/nvidia1 is then the device node of ANOTHER card
    # (one of ComfyUI's). Without that node Wolf's encoder session fails with
    # NV_ENC_ERR_UNSUPPORTED_DEVICE and Wolf encodes in software. Measured
    # 2026-12-20 with it: the encoder session and its memory are on this card
    # only. Only Wolf's own container gets it; Wolf gives its apps the card's
    # minor node alone. wolf-ready.sh warns when Wolf falls back to software.
    index=$(nvidia-smi --query-gpu=index --format=csv,noheader -i "$WOLF_GPU_UUID")
    [[ $index =~ ^[0-9]+$ ]] || die "no index for $WOLF_GPU_UUID"
    export WOLF_NVIDIA_DEVICE=/dev/nvidia$minor
    export WOLF_NVENC_DEVICE=/dev/nvidia$index
    export WOLF_CARD=/dev/dri/${cards[0]##*/}
    export WOLF_RENDER_NODE=/dev/dri/${renders[0]##*/}
    for node in "$WOLF_NVIDIA_DEVICE" "$WOLF_NVENC_DEVICE" "$WOLF_CARD" "$WOLF_RENDER_NODE"; do
        [ -c "$node" ] || die "$node is not a character device"
    done
    # For update.py, which checks that a game gets these and no others.
    [ -z "${RUNTIME_DIRECTORY:-}" ] \
        || echo "$WOLF_NVIDIA_DEVICE $WOLF_CARD $WOLF_RENDER_NODE" >"$RUNTIME_DIRECTORY/devices"
    log "GPU $WOLF_GPU_UUID at $pci: $WOLF_NVIDIA_DEVICE (NVENC also $WOLF_NVENC_DEVICE) $WOLF_CARD $WOLF_RENDER_NODE"

    reserve_cards "$minor" "$index"

    if [ -z "$TRIAL" ]; then
        WOLF_IMAGE=
        [ ! -e "$WOLF_PIN" ] || WOLF_IMAGE=$(<"$WOLF_PIN")
    fi
    [ -z "$WOLF_IMAGE" ] || [[ $WOLF_IMAGE =~ ^"$WOLF_REPO"(:[A-Za-z0-9_.-]+)?@sha256:[0-9a-f]{64}$ ]] \
        || die "$WOLF_PIN does not name an image of $WOLF_REPO by digest (delete it to go back to compose.yaml's)"
    export WOLF_IMAGE
    # All of compose's output is read before it is cut: with a reader that
    # stops early (head), docker compose exits 255 when its next write meets
    # the closed pipe, and under pipefail that ended the start with no word
    # (seen 2026-12-20). Nowhere here does a pipe end in such a reader.
    images=$(dt 30 compose -p wolf -f "$COMPOSE" config --images) || die "cannot read the images in $COMPOSE"
    WOLF_IMAGE=${images%%$'\n'*}
    [ -n "$WOLF_IMAGE" ] || die "no Wolf image in $COMPOSE"
    # What finishes the driver volume below: in a trial the image in use, since the
    # volume stays.
    tools=$WOLF_IMAGE
    [ -z "$TRIAL" ] || tools=${WOLF_TOOL_IMAGE:?}

    stop_point

    # 4. The driver volume holds the user-space files of exactly the loaded
    #    module's version, built by exactly this Dockerfile and filled by
    #    exactly this recipe (FILL_RECIPE: bump it when the fill changes). A
    #    marker written after the volume was filled and checked records all
    #    three; anything else (no volume, another driver, Dockerfile or
    #    recipe, an interrupted fill) is rebuilt from NVIDIA's installer.
    version=$(cat /sys/module/nvidia/version)
    [[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "unexpected driver version '$version'"
    want_marker="$version $(sha256sum "$HERE/nvidia-driver.Dockerfile" | cut -d' ' -f1) $FILL_RECIPE"
    have_marker=
    vols=$(dt 30 volume ls -q --filter "name=^${VOLUME}\$") || die "cannot list Docker volumes"
    if [ -n "$vols" ]; then
        # Errors here are Docker's (the cat cannot fail), so they stop the start
        # instead of passing for a missing marker.
        # Helper containers are named and labelled (wangcraft.wolf=helper), so
        # wolf-down.sh removes any that an interruption left behind (one would
        # pin the volume).
        have_marker=$(dt 120 run --rm --name wolf-marker-read --label wangcraft.wolf=helper \
            --network none --entrypoint sh -v "$VOLUME:/usr/nvidia:ro" "$WOLF_IMAGE" \
            -c 'cat /usr/nvidia/.wangcraft-complete 2>/dev/null; true') \
            || die "cannot read the driver volume's marker"
    fi
    if [ "$have_marker" != "$want_marker" ]; then
        log "building the driver volume for $version (downloads NVIDIA's installer unless cached)"
        bg docker build -q -t "gow/nvidia-driver:$version" --build-arg "NV_VERSION=$version" \
            -f "$HERE/nvidia-driver.Dockerfile" "$CONTEXT" >/dev/null
        # An interrupted fill can leave a helper container pinning the volume.
        stale=$(dt 30 ps -aq --filter label=wangcraft.wolf=helper) || die "cannot list containers"
        [ -z "$stale" ] || dt 60 rm -f -v $stale >/dev/null
        if [ -n "$vols" ]; then
            dt 60 volume rm "$VOLUME" >/dev/null \
                || die "cannot remove the old driver volume (is a container still using it? docker ps -a --filter volume=$VOLUME)"
        fi
        dt 30 volume create --label wangcraft.wolf=driver "$VOLUME" >/dev/null
        # Docker copies the image's /usr/nvidia into an empty named volume when
        # a container that mounts it is created (Wolf's documented method).
        dt 60 create --name "$FILL" --label wangcraft.wolf=helper \
            --mount "source=$VOLUME,destination=/usr/nvidia" \
            "gow/nvidia-driver:$version" sh >/dev/null
        dt 60 rm "$FILL" >/dev/null
        # The image's own ldconfig never processed /usr/nvidia/lib (its
        # Dockerfile writes the ld.so.conf entry with `echo -e`, which dash
        # prints literally), so the libraries' soname links are missing, among
        # them libnvidia-egl-wayland.so.1 and libnvidia-egl-gbm.so.1, which
        # NVIDIA's EGL platform files name. Wolf and the apps mount the volume
        # read-only and cannot add them, so they are made here (-n: links only).
        # timeout directly, not through dt: a cancelled bg must signal the
        # process that owns the command (timeout passes it to its child).
        bg timeout --kill-after=5 300 docker run --rm --name wolf-nvidia-mark --label wangcraft.wolf=helper \
            --network none --entrypoint sh -v "$VOLUME:/usr/nvidia" "$tools" \
            -c "ldconfig -n /usr/nvidia/lib /usr/nvidia/lib32 \
                && test -e /usr/nvidia/lib/libnvidia-encode.so.$version \
                && test -e /usr/nvidia/lib/libnvidia-egl-wayland.so.1 \
                && test -e /usr/nvidia/lib/libnvidia-egl-gbm.so.1 \
                && test -e /usr/nvidia/share/vulkan/icd.d/nvidia_icd.json \
                && echo '$want_marker' >/usr/nvidia/.wangcraft-complete" \
            || die "the driver volume for $version is incomplete"
        log "driver volume ready"
    fi

    stop_point

    # 5. The Minecraft app image. Later ones come from update.py, which tests
    #    them before a game can get them, also when the Dockerfile has changed.
    want=$(sha256sum "$HERE/prismlauncher.Dockerfile" | cut -d' ' -f1)
    found=$(dt 30 image ls -q "$APP_IMAGE") || die "cannot list Docker images"
    if [ -n "$found" ]; then
        have=$(dt 30 image inspect -f '{{index .Config.Labels "wangcraft.dockerfile"}}' "$APP_IMAGE")
        [ "$have" = "$want" ] \
            || log "prismlauncher.Dockerfile has changed since $APP_IMAGE was built: ~/wolf/update.py now builds and tests a new one"
    elif [ -n "$TRIAL" ]; then
        die "there is no image $APP_IMAGE"
    else
        # With the base's Prism Launcher and today's Fedora packages.
        log "building $APP_IMAGE"
        base=$(sed -n 's/^ARG BASE=//p' "$HERE/prismlauncher.Dockerfile")
        bg docker build -q -t "$APP_IMAGE" --label "wangcraft.dockerfile=$want" \
            --label "wangcraft.base=$base" --label "wangcraft.default-base=$base" \
            -f "$HERE/prismlauncher.Dockerfile" "$CONTEXT" >/dev/null
    fi

    stop_point

    # 6. The apps' network: its own bridge, which /etc/nftables.conf confines to
    #    the public internet (the game needs Microsoft, Mojang, Modrinth and the
    #    Minecraft server through its tunnel, never the LAN, the tailnet or
    #    the host). Wolf's config attaches each app container to it by name.
    nets=$(dt 30 network ls -q --filter "name=^${APP_NET}\$") || die "cannot list Docker networks"
    if [ -z "$nets" ]; then
        dt 60 network create --driver bridge --subnet "$APP_SUBNET" \
            --opt "com.docker.network.bridge.name=$APP_BRIDGE" \
            --opt com.docker.network.bridge.enable_icc=false \
            --label wangcraft.wolf=network "$APP_NET" >/dev/null
        log "created network $APP_NET"
    fi
    got=$(dt 30 network inspect -f \
        '{{.Driver}} {{index .Options "com.docker.network.bridge.name"}} {{range .IPAM.Config}}{{.Subnet}}{{end}} ipv6={{.EnableIPv6}} icc={{index .Options "com.docker.network.bridge.enable_icc"}}' \
        "$APP_NET")
    want_net="bridge $APP_BRIDGE $APP_SUBNET ipv6=false icc=false"
    [ "$got" = "$want_net" ] \
        || die "network $APP_NET is '$got', not '$want_net' (the firewall matches that bridge; docker network rm $APP_NET to recreate it)"

    # The loaded firewall, read (root only: `sudo -n nft -j list`, read-only)
    # and checked by wolf-check.py: Wolf's ports reachable from the tailnet
    # only, and the apps' bridge confined, rules in an order that works.
    fw=$(timeout 10 sudo -n nft -j list table inet filter) \
        || die "cannot read the loaded firewall (sudo -n nft -j list table inet filter)"
    routes=$(ip -4 route show default) || die "cannot read the default route"
    uplink=$(awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }' <<<"$routes")
    [ -n "$uplink" ] || die "no default route: cannot tell the uplink the apps' bridge may use"
    python3 -I "$HERE/wolf-check.py" firewall /dev/stdin "$uplink" ${TRIAL:+trial} <<<"$fw" \
        || die "the loaded firewall does not confine Wolf (above): sudo nft -f /etc/nftables.conf"

    # All games together run in wolfgames.slice (config.toml's CgroupParent):
    # Docker must place containers through systemd (cgroup v2), and the
    # slice must have exactly ../host/wolfgames.slice's limits, or systemd
    # would make an unlimited one.
    got=$(dt 30 info -f '{{.CgroupDriver}} {{.CgroupVersion}}')
    [ "$got" = "systemd 2" ] || die "Docker's cgroup driver is '$got', not 'systemd 2' (CgroupParent needs it)"
    for want in MemoryMax=34359738368 MemorySwapMax=0 TasksMax=8192 CPUQuotaPerSecUSec=16s; do
        value=$(systemctl show wolfgames.slice -p "${want%%=*}" --value)
        [ "${want%%=*}=$value" = "$want" ] \
            || die "wolfgames.slice has ${want%%=*}=$value, not ${want#*=}: install ../host/wolfgames.slice"
    done

    # And the firewall's effect, tested: one probe container on the apps'
    # network, three TCP tries.
    #   internet  1.1.1.1:443 must connect: the probe itself works.
    #   tailnet   Tailscale's DNS, 100.100.100.100:53, which answered from this
    #             network before its rules existed, must not connect.
    #   host      Wolf's HTTP port on the bridge's gateway (the host itself) must
    #             time out: dropped, not refused (a refusal means packets from
    #             the bridge reach the host, which the input rule forbids).
    # If the host cannot reach Tailscale's DNS, the tailnet test proves nothing,
    # and nobody could stream without the tailnet anyway. (DNS for the game
    # goes through Docker's resolver to the host's public upstream servers; it
    # reaches no LAN or tailnet host.)
    timeout 3 bash -c 'exec 3<>/dev/tcp/100.100.100.100/53' 2>/dev/null \
        || die "cannot test the firewall: 100.100.100.100:53 does not answer from the host (is Tailscale up?)"
    gateway=$(dt 30 network inspect -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' "$APP_NET")
    [[ $gateway =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "network $APP_NET has no gateway address ('$gateway')"
    probe=$(dt 60 run --rm --name wolf-fw-probe --label wangcraft.wolf=helper --network "$APP_NET" \
        --entrypoint bash "$WOLF_IMAGE" -c '
            try() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; echo $?; }
            echo "internet=$(try 1.1.1.1 443) tailnet=$(try 100.100.100.100 53) host=$(try "$0" 47989)"' \
        "$gateway") || die "the firewall probe container failed"
    case $probe in
    "internet=0 tailnet="[1-9]*" host=124") ;;
    "internet=0 tailnet=0 "*) die "the apps' network reaches the tailnet ($probe): the $APP_BRIDGE rules are not loaded (sudo nft -f /etc/nftables.conf)" ;;
    "internet=0 "*) die "the apps' network reaches the host ($probe): the $APP_BRIDGE input rule is not loaded (sudo nft -f /etc/nftables.conf)" ;;
    *) die "cannot test the firewall: the probe cannot reach the internet ($probe)" ;;
    esac

    # Wolf's data: its key, paired clients and each app's home (Prism's
    # Microsoft tokens) are for this user only. Wolf runs as root and is not
    # affected.
    mkdir -p "$DATA/cfg"
    chmod 700 "$DATA" "$DATA/cfg"
    if [ ! -e "$DATA/cfg/config.toml" ]; then
        uuid=$(python3 -c 'import uuid; print(uuid.uuid4())')
        host=$(hostname -s)
        [[ $host =~ ^[A-Za-z0-9-]+$ ]] || die "unexpected hostname '$host'"
        sed -e "s/@UUID@/$uuid/" -e "s/@HOSTNAME@/$host/" "$HERE/config.seed.toml" >"$DATA/cfg/config.toml.new"
        mv "$DATA/cfg/config.toml.new" "$DATA/cfg/config.toml"
        log "seeded $DATA/cfg/config.toml"
    fi
    # The live config decides what each game's container gets, and it outlives
    # the seed: every docker app must have exactly the confined settings, and
    # every paired client's app folder a protected udev folder.
    python3 -I "$HERE/wolf-check.py" config "$DATA/cfg/config.toml" "$DATA" "$APP_IMAGE" \
        || die "Wolf's config or a game folder is not the confined one (above; README.md)"

    # 7. Wolf. compose runs in the background so a stop interrupts the wait.
    #    --exit-code-from wolf implies --abort-on-container-exit: if Wolf or
    #    its PulseAudio exits, compose stops the other and exits with Wolf's
    #    status, and this script cleans up.
    stop_point
    docker compose -p wolf -f "$COMPOSE" up --no-log-prefix --exit-code-from wolf &
    compose_pid=$!
    # wolf-ready.sh (ExecStartPost) waits for this before it probes Wolf's port.
    [ -z "${RUNTIME_DIRECTORY:-}" ] || : >"$RUNTIME_DIRECTORY/compose-started"
    watch "$compose_pid"
    if [ "$stop_requested" = 1 ]; then
        log "stopping"
        exit 0
    fi
    rc=0
    wait "$compose_pid" || rc=$?
    compose_pid=
    # Nothing but a stop should end Wolf: whatever the statuses (compose stops
    # Wolf cleanly when PulseAudio dies, so they can all read 0), this is a
    # failure of the unit.
    code=$(dt 10 inspect -f '{{.State.ExitCode}}' wolf 2>/dev/null) || code=unknown
    pulse=$(dt 10 inspect -f '{{.State.ExitCode}}' wolf-pulse 2>/dev/null) || pulse=unknown
    log "Wolf exited on its own (Wolf status $code, PulseAudio status $pulse, compose status $rc)" >&2
    exit 1
}

main "$@"
