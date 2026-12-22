#!/usr/bin/env bash
# Tests for wolf/wolf-up.sh, wolf/wolf-down.sh and wolf/wolf-check.py that
# touch nothing real: docker and nvidia-smi are stand-ins, and HOME and
# WOLF_DATA are temporary folders, never the host's.
# Run: tests/wolf.sh (exit 0 = all passed).
set -uo pipefail

REPO=$(dirname "$(readlink -f "$0")")/..
WOLF=$REPO/wolf
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
case $(readlink -f "$T") in /mnt/fast/wolf | /mnt/fast/wolf/*) echo "refusing: temp dir in Wolf's data" >&2; exit 1 ;; esac
pass=0 fail=0

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; [ -z "${2:-}" ] || printf '     %s\n' "$2"; }
key() { printf '%s' "$*" | tr -c 'A-Za-z0-9' '_'; }
CLAIM_REL=.local/state/gpu-claims/wolf

# A fresh fake HOME, data folder and stand-in commands. The fake docker logs
# every call to $T/calls, answers `ps` from $T/ps-<filter> files (one ID per
# line; emptied by `rm` unless FAKE_STICKY), `volume ls` from $T/vols (emptied
# by `volume rm`), and fails everything when FAKE_DEAD is set.
setup() {
    rm -rf "$T/home" "$T/data" "$T/bin" "$T/calls" "$T"/ps-* "$T/vols"
    mkdir -p "$T/home/.local/state/nightly-upgrade" "$T/data" "$T/bin"
    : >"$T/calls"
    cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE/calls"
[ -z "${FAKE_DEAD:-}" ] || exit 1
[ -z "${FAKE_HANG:-}" ] || exec sleep 1000
key() { printf '%s' "$*" | tr -c 'A-Za-z0-9' '_'; }
case "$1" in
info) [ -z "${FAKE_DOCKER_DOWN:-}" ] || exit 1 ;;
ps)
    f=""
    while [ $# -gt 0 ]; do [ "$1" = --filter ] && f=$2; shift; done
    cat "$FAKE/ps-$(key "$f")" 2>/dev/null
    ;;
rm) [ -n "${FAKE_STICKY:-}" ] || rm -f "$FAKE"/ps-* ;;
volume)
    case "$2" in
    ls) cat "$FAKE/vols" 2>/dev/null ;;
    rm) rm -f "$FAKE/vols" ;;
    esac ;;
compose)
    case " $* " in
    *" up "*) [ -n "${FAKE_UP_SECONDS:-}" ] && exec sleep "$FAKE_UP_SECONDS" ;;
    esac ;;
inspect) echo "/WolfMinecraft_1" ;;
esac
exit 0
EOF
    printf '#!/bin/sh\nexit 0\n' >"$T/bin/nvidia-smi"
    chmod +x "$T/bin/docker" "$T/bin/nvidia-smi"
}
fake_env() { echo PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" FAKE="$T" WOLF_DATA="$T/data"; }
# exec, so that a background run_up's PID is the supervisor itself.
run_up() { # wolf-up.sh with the fakes; extra env as arguments
    exec env -i $(fake_env) WOLF_GPU_UUID=GPU-00000000-0000-0000-0000-000000000000 "$@" \
        bash "$WOLF/wolf-up.sh"
}
run_down() { exec env -i $(fake_env) "$@" bash "$WOLF/wolf-down.sh" --supervisor; }
run_stoppost() { exec env -i $(fake_env) "$@" bash "$WOLF/wolf-down.sh"; }
hold_claim() { mkdir -p "$T/home/.local/state/gpu-claims"; echo claimed >"$T/home/$CLAIM_REL"; }

# 1. llama-server holds gpu-owner.lock exclusively: exit 76, no Docker call.
setup
( flock -x 3; sleep 3 ) 3>>"$T/home/.local/state/gpu-owner.lock" &
holder=$!
sleep 0.3
out=$(run_up 2>&1); rc=$?
wait "$holder"
if [ "$rc" = 76 ] && [[ $out == *"llm-stop first"* ]] && [ ! -s "$T/calls" ]; then
    ok "gpu-owner.lock held exclusively: exit 76, no Docker call"
else bad "gpu-owner.lock conflict" "rc=$rc out=$out calls=$(tr '\n' ';' <"$T/calls")"; fi

# 2. Another supervisor running: exit 75, no Docker call.
setup
mkdir -p "$T/home/.local/state/wolf"
( flock 3; sleep 3 ) 3>>"$T/home/.local/state/wolf/supervisor.lock" &
holder=$!
sleep 0.3
out=$(run_up 2>&1); rc=$?
wait "$holder"
if [ "$rc" = 75 ] && [ ! -s "$T/calls" ]; then ok "second supervisor: exit 75, no Docker call"
else bad "second supervisor" "rc=$rc out=$out"; fi

# 3. A malformed WOLF_GPU_UUID stops the start before any lock.
setup
out=$(run_up WOLF_GPU_UUID=deadbeef 2>&1); rc=$?
if [ "$rc" = 1 ] && [[ $out == *"set WOLF_GPU_UUID"* ]] && [ ! -e "$T/home/.local/state/wolf/supervisor.lock" ]; then
    ok "malformed WOLF_GPU_UUID rejected"
else bad "malformed WOLF_GPU_UUID" "rc=$rc out=$out"; fi

# 4. Docker down: the start fails, the cleanup still runs (exit trap) and,
#    having verified nothing is left, deletes the claim.
setup
out=$(run_up FAKE_DOCKER_DOWN=1 2>&1); rc=$?
if [ "$rc" = 1 ] && [[ $out == *"not reachable"* ]] && grep -q 'compose .* down' "$T/calls" \
    && [ ! -e "$T/home/$CLAIM_REL" ]; then
    ok "Docker unreachable: exit 1, cleanup ran, GPU claim deleted"
else bad "Docker unreachable" "rc=$rc out=$out"; fi

# 5. SIGTERM at many points early in a start: it ends with status 0, 1 or 143;
#    or, if it lands while bash is still reading the file, with bash's own
#    parse error (status 2, see wolf-up.sh), which is acceptable only if
#    nothing was locked or started by then (no Docker call, no claim).
setup
errs=0
for d in 0.001 0.005 0.01 0.02 0.05 0.1 0.2; do
    run_up >"$T/out" 2>&1 &
    p=$!
    sleep "$d"
    kill -TERM "$p" 2>/dev/null
    wait "$p"; rc=$?
    case $rc in
    0 | 1 | 143) ;;
    2) [ ! -s "$T/calls" ] && [ ! -e "$T/home/$CLAIM_REL" ] && grep -q 'unexpected EOF' "$T/out" \
        || { errs=$((errs + 1)); echo "     d=$d rc=2 after starting: $(tr '\n' ' ' <"$T/out")"; } ;;
    *) errs=$((errs + 1)); echo "     d=$d rc=$rc: $(tr '\n' ' ' <"$T/out")" ;;
    esac
    : >"$T/calls"
done
[ "$errs" = 0 ] && ok "early SIGTERM: clean exit, or bash's parse error before anything started (7 delays)" || bad "early SIGTERM" "$errs bad runs"

# 6. The cleanup's order: SIGTERM to every process in each game, docker stop,
#    compose down -v, then verified removal of what is left.
setup
echo app1 >"$T/ps-$(key label=wangcraft.wolf=app)"
echo wolf1 >"$T/ps-$(key label=com.docker.compose.project=wolf)"
out=$(run_down 2>&1); rc=$?
order=$(grep -n -E 'exec -u 0 app1 sh -c kill -TERM -1|stop -t 30 app1|compose .* down -v|rm -f -v' "$T/calls" | cut -d: -f1 | tr '\n' ' ')
read -r e s c r <<<"$order"
if [ "$rc" = 0 ] && [ -n "${r:-}" ] && [ "$e" -lt "$s" ] && [ "$s" -lt "$c" ] && [ "$c" -lt "$r" ]; then
    ok "cleanup order: kill -TERM -1, docker stop, compose down -v, rm"
else bad "cleanup order" "rc=$rc order=[$order] calls=$(tr '\n' ';' <"$T/calls")"; fi

# 7. As ExecStopPost, the cleanup refuses to run under a live supervisor.
setup
mkdir -p "$T/home/.local/state/wolf"
( flock 3; sleep 20 ) 3>>"$T/home/.local/state/wolf/supervisor.lock" &
holder=$!
sleep 0.3
out=$(run_stoppost 2>&1); rc=$?
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
if [ "$rc" = 1 ] && [[ $out == *"supervisor is running"* ]] && [ ! -s "$T/calls" ]; then
    ok "ExecStopPost cleanup leaves a live supervisor alone"
else bad "cleanup under a live supervisor" "rc=$rc out=$out"; fi

# 8. A container that will not go: the cleanup fails and the claim stays.
setup
hold_claim
echo stuck1 >"$T/ps-$(key label=wangcraft.wolf=app)"
out=$(run_stoppost FAKE_STICKY=1 WOLF_DOWN_BUDGET=3 2>&1); rc=$?
if [ "$rc" = 1 ] && [[ $out == *"still there"* ]] && [ -e "$T/home/$CLAIM_REL" ]; then
    ok "stuck container: cleanup fails, GPU claim kept"
else bad "stuck container" "rc=$rc out=$out"; fi

# 9. A start whose cleanup cannot verify keeps the claim, in the format
#    the host's gpu-unclaimed reads: this boot's id, then how to release it.
setup
echo stuck1 >"$T/ps-$(key label=wangcraft.wolf=app)"
out=$(run_up FAKE_STICKY=1 WOLF_DOWN_BUDGET=2 2>&1); rc=$?
line1=$(sed -n 1p "$T/home/$CLAIM_REL" 2>/dev/null); line2=$(sed -n 2p "$T/home/$CLAIM_REL" 2>/dev/null)
if [ "$rc" != 0 ] && [ "$line1" = "$(cat /proc/sys/kernel/random/boot_id)" ] && [ "$line2" = "~/wolf/wolf-down.sh" ] \
    && [ -z "$(find "$T/home/.local/state/gpu-claims" -name '.*' -type f)" ]; then
    ok "failed cleanup at start: claim kept (boot id, release line), no temp file left"
else bad "claim after a failed start" "rc=$rc line1=$line1 line2=$line2 out=$(echo "$out" | tail -3)"; fi

# 10. A listing that fails (sort killed with 137) is not "nothing left".
setup
hold_claim
echo app1 >"$T/ps-$(key label=wangcraft.wolf=app)"
printf '#!/bin/sh\ncat >/dev/null\nexit 137\n' >"$T/bin/sort"; chmod +x "$T/bin/sort"
out=$(run_stoppost WOLF_DOWN_BUDGET=2 2>&1); rc=$?
rm -f "$T/bin/sort"
if [ "$rc" = 1 ] && [ -e "$T/home/$CLAIM_REL" ]; then ok "failing listing (sort 137): cleanup fails, claim kept"
else bad "failing listing" "rc=$rc out=$out"; fi

# 11. Docker not answering at all: the cleanup fails and the claim stays.
setup
hold_claim
out=$(run_stoppost FAKE_DEAD=1 WOLF_DOWN_BUDGET=2 2>&1); rc=$?
if [ "$rc" = 1 ] && [[ $out == *"did not answer"* ]] && [ -e "$T/home/$CLAIM_REL" ]; then
    ok "Docker dead: cleanup fails, claim kept"
else bad "Docker dead" "rc=$rc out=$out"; fi

# 11b. Docker hanging instead of failing: every call times out, the whole
#      cleanup stays within its budget, fails, and keeps the claim.
setup
hold_claim
echo app1 >"$T/ps-$(key label=wangcraft.wolf=app)"
start=$SECONDS
out=$(run_stoppost FAKE_HANG=1 WOLF_DOCKER_TIMEOUT=1 WOLF_DOWN_BUDGET=6 2>&1); rc=$?
took=$((SECONDS - start))
if [ "$rc" = 1 ] && [ -e "$T/home/$CLAIM_REL" ] && [ "$took" -le 9 ]; then
    ok "Docker hanging: cleanup bounded (${took} s), fails, claim kept"
else bad "Docker hanging" "rc=$rc took=${took}s out=$out"; fi

# 12. --supervisor keeps the claim (wolf-up.sh deletes it); ExecStopPost
#     deletes it once nothing is left; a claim it cannot delete fails it.
setup
hold_claim
out=$(run_down 2>&1); rc1=$?
[ -e "$T/home/$CLAIM_REL" ]; kept=$?
out=$(run_stoppost 2>&1); rc2=$?
hold_claim
chmod a-w "$T/home/.local/state/gpu-claims"
out3=$(run_stoppost 2>&1); rc3=$?
chmod u+w "$T/home/.local/state/gpu-claims"
if [ "$rc1" = 0 ] && [ "$kept" = 0 ] && [ "$rc2" = 0 ] && [ "$rc3" = 1 ] && [[ $out3 == *"cannot delete"* ]]; then
    ok "GPU claim: kept by --supervisor, deleted by ExecStopPost, undeletable claim fails it"
else bad "GPU claim handling" "rc1=$rc1 kept=$kept rc2=$rc2 rc3=$rc3 out3=$out3"; fi

# 13. A runtime volume left by a forced removal is removed and verified gone.
setup
echo wolf_runtime >"$T/vols"
out=$(run_down 2>&1); rc=$?
if [ "$rc" = 0 ] && grep -q 'volume rm wolf_runtime' "$T/calls" && [ ! -e "$T/vols" ]; then
    ok "leftover runtime volume removed"
else bad "leftover runtime volume" "rc=$rc out=$out"; fi

# 14. wolf-check.py: the seed passes; each kind of departure fails.
seed() { sed 's/@UUID@/00000000-0000-0000-0000-000000000000/' "$WOLF/config.seed.toml"; }
check() { python3 -I "$WOLF/wolf-check.py" config "$1" "$T/data" >"$T/out" 2>&1; }
setup
seed >"$T/ok.toml"
check "$T/ok.toml" && ok "wolf-check: seed config passes" || bad "wolf-check: seed config" "$(cat "$T/out")"
variant() { # name, sed program
    seed | sed "$2" >"$T/$1.toml"
    if cmp -s "$T/ok.toml" "$T/$1.toml"; then bad "wolf-check: $1 (variant unchanged)"; return; fi
    if check "$T/$1.toml"; then bad "wolf-check: $1 accepted"
    else ok "wolf-check: $1 rejected ($(head -1 "$T/out" | cut -c13-80))"; fi
}
variant capadd 's/"Privileged": false,/"Privileged": false, "CapAdd": ["SYS_ADMIN"],/'
variant no-pids '/"PidsLimit": 4096,/d'
variant over-ceiling 's/"Memory": 17179869184,/"Memory": 34359738368,/'
variant nvidia-group 's|"GOW_REQUIRED_DEVICES=/dev/input/event\* /dev/dri/\*"|"GOW_REQUIRED_DEVICES=/dev/dri/* /dev/nvidia*"|'
variant no-home '/"HOME=\/home\/retro\/home",/d'
variant twice-home 's|"HOME=/home/retro/home",|"HOME=/home/retro/home", "HOME=/home/retro",|'
variant no-tmpfs 's|"Tmpfs": { "/tmp": "size=2g", "/var/tmp": "size=1g" },||'
variant app-folder 's|^title = "Minecraft"$|title = "Minecraft"\napp_state_folder = "x"|'
variant no-slice 's|"CgroupParent": "wolfgames.slice",||'
variant other-image 's|^image = "wolf-prismlauncher:java25"$|image = "ghcr.io/example/other:latest"|'
variant other-runner 's|^run_cmd = |type2 = "x"\nrun_cmd = |; s|^type = "process"$|type = "lutris"|'
variant extra-env 's|"TINI_KILL_PROCESS_GROUP=1",|"TINI_KILL_PROCESS_GROUP=1", "LD_PRELOAD=/home/retro/x.so",|'
variant other-process 's|^run_cmd = .*$|run_cmd = "sh -c id"|'
variant unsafe-title 's|^title = "Test ball"$|title = "../x"|'
variant no-umask '/"UMASK=022",/d'
variant root-client 's/^paired_clients = \[\]$/paired_clients = [{client_cert = "a", app_state_folder = "c1", settings = {run_uid = 0, run_gid = 0}}]/'

# 15. Game folders: none yet passes (Wolf creates them, root's); one the game
#     owns (a user's, as these tests run) fails, also for a lobby.
seed | sed 's/^paired_clients = \[\]$/paired_clients = [{client_cert = "a", app_state_folder = "c1"}]/' >"$T/paired.toml"
check "$T/paired.toml" && ok "wolf-check: a paired client whose folder does not exist yet passes" \
    || bad "wolf-check: missing client folder" "$(cat "$T/out")"
mkdir -p "$T/data/c1/Minecraft/udev"
if ! check "$T/paired.toml" && grep -q 'data/c1 is not owned by root' "$T/out"; then
    ok "wolf-check: a client folder chain the game could write is rejected"
else bad "wolf-check: user-owned client folder" "$(cat "$T/out")"; fi
rm -rf "$T/data/c1"
mkdir -p "$T/data/profile_data/lobby/Minecraft"
if ! check "$T/ok.toml" && grep -q 'data/profile_data is not owned by root' "$T/out"; then
    ok "wolf-check: a lobby folder chain the game could write is rejected"
else bad "wolf-check: user-owned lobby folder" "$(cat "$T/out")"; fi
rm -rf "$T/data/profile_data"
mkdir -p "$T/data/elsewhere"
ln -s "$T/data/elsewhere" "$T/data/profile_data"
if ! check "$T/ok.toml" && grep -q 'profile_data is not a directory (or is a symlink)' "$T/out"; then
    ok "wolf-check: a symlinked lobby folder is rejected"
else bad "wolf-check: symlinked lobby folder" "$(cat "$T/out")"; fi

# 16. The cleanup's placeholders still parse (a bind source must be a path).
if (cd "$WOLF" && env WOLF_RENDER_NODE=- WOLF_GPU_UUID=- WOLF_CARD=- WOLF_NVIDIA_DEVICE=- WOLF_NVENC_DEVICE=- \
        WOLF_DATA="$(sed -n 's/.*WOLF_DATA=\(\/[^ ]*\)$/\1/p' wolf-down.sh)" \
        docker compose -f compose.yaml config --quiet) >"$T/out" 2>&1; then
    ok "compose.yaml parses with wolf-down.sh's placeholders"
else bad "compose placeholders" "$(cat "$T/out")"; fi

# 17. wolf-check.py firewall on a made-up ruleset shaped like `nft -j list
#     table inet filter` (placeholder addresses: no host's real rules here).
python3 -I - "$T" <<'PYEOF2'
import json, os, sys
t = sys.argv[1]
def m(left, right, op="=="): return {"match": {"op": op, "left": left, "right": right}}
meta = lambda k: {"meta": {"key": k}}
pay = lambda p, f: {"payload": {"protocol": p, "field": f}}
pre = lambda a, n: {"prefix": {"addr": a, "len": n}}
A, D, C = {"accept": None}, {"drop": None}, {"counter": {"packets": 0, "bytes": 0}}
private = [pre(*x.split("/")[:1], int(x.split("/")[1])) for x in ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/3"]]
inp = [
    [m(meta("iif"), "lo"), A],
    [m({"ct": {"key": "state"}}, ["established", "related"], "in"), A],
    [m(meta("iifname"), "br-wolf-apps"), C, D],
    [m(pay("ip", "protocol"), "icmp"), A],
    [m(meta("iifname"), "lan0"), m(pay("ip", "saddr"), pre("192.0.2.0", 24)), m(pay("tcp", "dport"), 22), A],
    [m(meta("iifname"), "tailscale0"), m(pay("ip", "saddr"), pre("100.64.0.0", 10)), m(pay("tcp", "dport"), {"set": [47984, 47989, 48010]}), A],
    [m(meta("iifname"), "tailscale0"), m(pay("ip", "saddr"), pre("100.64.0.0", 10)), m(pay("udp", "dport"), {"set": [47999, 48100, 48200]}), A],
    [C, D],
]
fwd = [
    [m(meta("iifname"), "br-wolf-apps"), m(meta("oifname"), "wan0", "!="), C, D],
    [m(meta("iifname"), "br-wolf-apps"), m(pay("ip", "daddr"), {"set": private}), C, D],
    [m(meta("iifname"), "br-wolf-apps"), m(meta("nfproto"), "ipv6"), C, D],
]
def doc(inp, fwd, policy="drop"):
    items = [{"chain": {"name": "input", "hook": "input", "policy": policy}}, {"chain": {"name": "forward", "hook": "forward", "policy": "accept"}}]
    items += [{"rule": {"chain": "input", "expr": r}} for r in inp] + [{"rule": {"chain": "forward", "expr": r}} for r in fwd]
    return {"nftables": items}
cases = {
    "good": doc(inp, fwd),
    "lan-wolf-port": doc(inp[:4] + [[m(meta("iifname"), "lan0"), m(pay("tcp", "dport"), 47989), A]] + inp[4:], fwd),
    "accept-all-tcp": doc(inp[:4] + [[m(pay("ip", "protocol"), "tcp"), A]] + inp[4:], fwd),
    "policy-accept": doc(inp, fwd, policy="accept"),
    "icmp-before-bridge": doc([inp[0], inp[1], inp[3], inp[2]] + inp[4:], fwd),
    "no-bridge-drop": doc(inp[:2] + inp[3:], fwd),
    "no-ipv6-drop": doc(inp, fwd[:2]),
    "accept-before-forward": doc(inp, [[m(meta("iifname"), "br-wolf-apps"), A]] + fwd),
    "return-before-forward": doc(inp, [[m(meta("iifname"), "br-wolf-apps"), {"return": None}]] + fwd),
    "limited-bridge-drop": doc(inp[:2] + [[m(meta("iifname"), "br-wolf-apps"), {"limit": {"rate": 1, "per": "second"}}, D]] + inp[3:], fwd),
    "limited-forward-drop": doc(inp, [fwd[0], fwd[1], [m(meta("iifname"), "br-wolf-apps"), m(meta("nfproto"), "ipv6"), {"limit": {"rate": 1, "per": "second"}}, D]]),
    "vmap-in-input": doc(inp[:3] + [[{"vmap": {"key": meta("iifname"), "data": {"set": [["lan0", {"accept": None}]]}}}]] + inp[3:], fwd),
    "drop-all-before-wolf": doc(inp[:5] + [[C, D]] + inp[5:], fwd),
    "tailnet-drop-before-wolf": doc(inp[:5] + [[m(meta("iifname"), "tailscale0"), D]] + inp[5:], fwd),
    "port-drop-before-wolf": doc(inp[:5] + [[m(pay("tcp", "dport"), 47989), D]] + inp[5:], fwd),
    "tcp-twice-then-drop": doc(inp[:5] + [inp[5], inp[5], [C, D], inp[6]] + inp[7:], fwd),
    "wildcard-tailnet-drop": doc(inp[:5] + [[m(meta("iifname"), "tailscale*"), D]] + inp[5:], fwd),
    "iif-index-drop": doc(inp[:5] + [[m(meta("iif"), 7), D]] + inp[5:], fwd),
    "extra-input-chain": {"nftables": doc(inp, fwd)["nftables"] + [{"chain": {"name": "input2", "hook": "input", "policy": "drop"}}]},
    "named-set-drop": doc(inp[:5] + [[m(meta("iifname"), "@blocked"), D]] + inp[5:], fwd),
    "good-harmless-drop-first": doc([[m(pay("ip", "saddr"), pre("127.0.0.0", 8)), D], [m(pay("ip6", "saddr"), "::1"), D], [m({"ct": {"key": "state"}}, "invalid", "in"), D]] + inp, fwd),
}
for name, d in cases.items():
    json.dump(d, open(os.path.join(t, f"fw-{name}.json"), "w"))
PYEOF2
for f in "$T"/fw-*.json; do
    name=${f##*/fw-}; name=${name%.json}
    python3 -I "$WOLF/wolf-check.py" firewall "$f" wan0 >"$T/out" 2>&1; rc=$?
    if [ "${name#good}" != "$name" ]; then
        [ "$rc" = 0 ] && ok "wolf-check firewall: a confining ruleset passes" || bad "wolf-check firewall: good ruleset" "$(cat "$T/out")"
    elif [ "$rc" = 1 ]; then ok "wolf-check firewall: $name rejected ($(head -1 "$T/out" | cut -c29-95))"
    else bad "wolf-check firewall: $name accepted" "$(cat "$T/out")"; fi
done

if ! python3 -I "$WOLF/wolf-check.py" firewall "$T/fw-good.json" eth9 >"$T/out" 2>&1 && grep -q 'uplink' "$T/out"; then
    ok "wolf-check firewall: a drop that names another uplink is rejected"
else bad "wolf-check firewall: wrong uplink" "$(cat "$T/out")"; fi

# 18. The game image's start script (inline in prismlauncher.Dockerfile) sets
#     Prism's default window size to the stream's, and never stops the launch.
sed -n "/^COPY <<'EOF' .*10-prism-window-size.sh$/,/^EOF$/p" "$WOLF/prismlauncher.Dockerfile" | sed '1d;$d' >"$T/window.sh"
window() { # width height: runs the script as startup-app.sh does, sourced under bash -e
    env -u XDG_DATA_HOME HOME="$T/prism" GAMESCOPE_WIDTH="$1" GAMESCOPE_HEIGHT="$2" \
        bash -ec 'gow_log() { echo "$*"; }; source "$0"; echo launched' "$T/window.sh" 2>/dev/null
}
CFG=$T/prism/.local/share/PrismLauncher/prismlauncher.cfg
rm -rf "$T/prism"; mkdir -p "$T/prism"
out=$(window 2560 1440)
if [ "$out" = launched ] && [ "$(cat "$CFG")" = "$(printf '%s\n' '[General]' LaunchMaximized=false MinecraftWinWidth=2560 MinecraftWinHeight=1440)" ]; then
    ok "window size: set on Prism's first start"
else bad "window size: first start" "out=$out $(cat "$CFG" 2>&1)"; fi
printf '%s\n' '[General]' ConfigVersion=1.3 MinecraftWinWidth=854 LaunchMaximized=true 'JvmArgs="-Da=b"' $'Dir=caf\xe9' '' '[UI]' MinecraftWinWidth=7 >"$CFG"
printf '%s\n' '[General]' LaunchMaximized=false MinecraftWinWidth=3024 MinecraftWinHeight=1964 ConfigVersion=1.3 'JvmArgs="-Da=b"' $'Dir=caf\xe9' '' '[UI]' MinecraftWinWidth=7 >"$T/want.cfg"
chmod 600 "$CFG"
ln -s prismlauncher.cfg "$CFG.new" # a fixed temporary name would write through this
out=$(window 2560 1440; window 3024 1964)
rm -f "$CFG.new"
if [ "$out" = "$(printf 'launched\nlaunched')" ] && [ "$(stat -c %a "$CFG")" = 600 ] \
    && cmp -s "$CFG" "$T/want.cfg"; then
    ok "window size: follows each stream's resolution, other settings kept"
else bad "window size: existing settings" "out=$out $(cat "$CFG" 2>&1)"; fi
printf '%s\n' MinecraftWinWidth=854 Language=en MinecraftWinHeight=480 >"$CFG"
out=$(window 2560 1440)
if [ "$out" = launched ] && [ "$(cat "$CFG")" = "$(printf '%s\n' '[General]' LaunchMaximized=false MinecraftWinWidth=2560 MinecraftWinHeight=1440 Language=en)" ]; then
    ok "window size: replaced in an old settings file without sections"
else bad "window size: old settings file" "out=$out $(cat "$CFG" 2>&1)"; fi
cp "$CFG" "$T/before.cfg"
for why in "a bad size" "a folder it cannot write"; do
    width=wide
    [ "$why" = "a bad size" ] || { width=1920; chmod 500 "${CFG%/*}"; }
    out=$(window "$width" 1080)
    chmod 700 "${CFG%/*}"
    if [ "$out" = "$(printf '[prism] could not set the window size\nlaunched')" ] && cmp -s "$CFG" "$T/before.cfg" \
        && [ "$(ls -A "${CFG%/*}")" = prismlauncher.cfg ]; then
        ok "window size: $why leaves the settings alone and the game still starts"
    else bad "window size: $why" "out=$out"; fi
done

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
