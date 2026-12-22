# Wolf: Minecraft streamed from a GPU server to Moonlight

Minecraft runs on the server, rendered by one RTX 3090, and streams to Moonlight on
the owner's MacBook, which sends mouse, keyboard and controller input back. Set up
2026-12-20 because shaders (Iris + Complementary Reimagined) ran at 20 to 30 fps
on the MacBook's M4. [Wolf](https://github.com/games-on-whales/wolf) (Games on
Whales, v2026.12) is the streaming host: it needs no monitor or desktop, gives
each stream its own virtual display, and runs the game in a container.

## Use it

    stream-start      # Wolf up; returns once Wolf answers, and prints the encoders it chose
    stream-stop       # ends any game (gracefully), then Wolf
    stream-status
    stream-logs

`stream-start` refuses while llama-server runs, and `llm-start` refuses while
Wolf runs or its GPU claim is left (below). The first start after a driver
update takes minutes (the driver volume is rebuilt, see below).

On the Mac, in Moonlight: add the host by its Tailscale address
(`tailscale ip -4` on the host; Moonlight cannot discover it over Tailscale), and pick
**Minecraft**. **Test ball** is Wolf's test pattern, for checking the stream
without a game.

Prefer a direct Tailscale path: `tailscale ping <host>` on the Mac should show
an `ip:port`, not `DERP(...)`. A relayed (DERP) path still carries the stream,
but its bandwidth and added latency usually make play poor. At home the direct
path is the LAN.

Moonlight settings that suit this setup: video codec HEVC or Automatic (an RTX
3090 cannot encode AV1), fullscreen, 1080p at 60 fps and 20 Mbps away from home,
native resolution at home; a USB mouse with macOS pointer acceleration off. If
macOS Game Mode causes audio crackle or mouse lag (a macOS 27.2 issue), turn it
off for Moonlight from the Game Overlay (Cmd-Esc).

### First time

1. **Pairing.** Moonlight shows a PIN. Wolf logs a link to its PIN page
   (`stream-logs`): open it with the host's Tailscale address in place of
   `localhost`, for example `http://<tailscale address>:47989/pin/#<secret>`, and
   enter the PIN. Wolf records the client in its config.
2. **Microsoft sign-in.** In Prism Launcher (the Minecraft app), add the
   Microsoft account; it shows a code to enter at microsoft.com/link. Prism keeps
   the account's tokens in the app's home folder (below).
3. **Minecraft.** Create an instance for the version the MacBook runs (26.4),
   with Fabric, then add Sodium and Iris from Prism's mod browser and the
   Complementary Reimagined shader pack. Join the friends' server at its
   tunnel address (`../minecraft/README.md`). Quit the Mac's own Minecraft first: one
   account in twice is kicked.

## How it fits the host

- **The unit.** `wolf.service` (systemd --user, not enabled) runs `wolf-up.sh`,
  the supervisor. It takes the GPU locks (next item), removes anything a killed
  run left behind, prepares the driver volume, the app image and the apps'
  network, seeds the config, and runs Wolf with `docker compose up`. Wolf
  starts each game in its own container through the Docker socket, so dockerd
  owns those containers and systemd cannot see them. On any exit (a stop, an
  error, Wolf dying) the supervisor therefore runs `wolf-down.sh` first: every
  process in each game container gets SIGTERM and up to 30 s (Docker's init
  passes a stop to the game's process group; the extra SIGTERM catches
  anything outside it), then Wolf and its PulseAudio are stopped, then anything left is removed by force, and only
  then does it exit and release the locks. The unit runs `wolf-down.sh` again
  after the supervisor exits, in case it was killed outright; because the locks
  die with the killed processes while the containers may live on, the
  supervisor also writes a GPU claim, `~/.local/state/gpu-claims/wolf`, which
  goes only once a cleanup has verified that no Wolf container is left, and
  `llm-start` refuses while any claim exists. Before Wolf starts, the
  supervisor checks the live config against an allowlist of container settings
  and every game folder's ownership (`wolf-check.py`), checks that the loaded
  firewall holds the apps' bridge rules exactly (`sudo -n nft list`, read-only:
  this needs passwordless sudo, which the host's user has) and that
  `wolfgames.slice` has its limits, and tests the firewall from the apps'
  network: the internet must answer, Tailscale's DNS must not, and the host
  itself must drop the packets. If Wolf or its PulseAudio exits on its own,
  compose stops the other, and the supervisor cleans up and fails the unit. `wolf-ready.sh` holds the unit in "activating" until Wolf answers and
  warns if Wolf fell back to software encoding.
- **One GPU, never with the LLM.** The supervisor holds
  `~/.local/state/gpu-owner.lock` shared, as each ComfyUI instance does
  (llama-server holds it exclusively; a conflict exits 76), and gpu-job's
  maintenance lock shared, so the nightly never installs driver packages under
  a stream. Wolf uses one card, named by UUID in the host's untracked
  `~/.config/wangcraft/wolf.env` (copy `wolf.env.example`; `nvidia-smi -L`
  lists the UUIDs): here a card neither ComfyUI instance uses. Its device nodes are found from the UUID at every start.
- **Miners step aside.** Only for a host that also runs
  [WangCoin](https://github.com/aragorn-w/WangCoin), which mines on idle cards;
  without it nothing here happens. Before Wolf starts, the supervisor has the
  host's `~/.local/bin/gpu-yield` stop the miners on the streaming card and on
  the card behind `/dev/nvidia<index>` (next item), and keeps both reserved. If
  a miner is not gone within 10 s, the start fails with the reason. Like the
  GPU claim, the reservation goes only once no Wolf container is left; if that
  release fails, `~/wolf/wolf-down.sh` repeats it.
- **Which devices.** The game's container gets only the streaming card's nodes
  (its `/dev/nvidia<minor>`, DRM card and render node, and the shared control
  nodes): measured, Vulkan there lists that RTX 3090 and llvmpipe only. Wolf's
  own container also gets `/dev/nvidia<index>`, because NVIDIA's encoder
  library opens the node named after the card's NVML index (nvidia-smi's
  index), not its device minor, and fails with NV_ENC_ERR_UNSUPPORTED_DEVICE
  without it. On this host those differ (the streaming card was index 1 and minor
  3 in 2026-12), so Wolf can open another card's node (`/dev/nvidia1` then
  belonged to one of ComfyUI's cards).
  Measured 2026-12-20: the encoder session and its memory stay on the
  streaming card. `CUDA_VISIBLE_DEVICES` pins Wolf's CUDA to the card, because
  its NVIDIA encoder otherwise takes the first card (wolf issue #298). If a
  driver update changes this, Wolf encodes on the CPU and `stream-start` warns.
- **NVIDIA driver files.** The host has the compute part of the NVIDIA driver only.
  Wolf and the game get the graphics, Vulkan and video encoder libraries from a
  Docker volume, `nvidia-driver-vol`, built from NVIDIA's own installer for
  exactly the loaded module's version (`nvidia-driver.Dockerfile`, from Games on
  Whales, base image pinned). The supervisor checks it at every start and
  rebuilds it when the loaded driver, the Dockerfile or the fill recipe
  changes (after a driver update, once the module is reloaded or the host
  rebooted), which downloads about 420 MB; it also creates the libraries'
  soname links, which the image's own `ldconfig` misses. A marker in the volume
  records what it was filled for. Both Wolf and the game mount it read-only.
- **The game.** `prismlauncher.Dockerfile`: Games on Whales' Prism Launcher image
  plus Java 25, which Minecraft 26.x needs (the image has Java 21). Built locally
  as `wolf-prismlauncher:java25`, rebuilt when the Dockerfile changes. It runs
  under gamescope, not Wolf's default sway: the image's sway 1.12 aborts at once
  under Wolf on NVIDIA (gow issue #366 reports the same for sway 1.10 and later).
  Two defaults in the image cover every Prism instance, new and modded ones
  included, so none needs setting up by hand:
  - **Mouse look.** Minecraft 26.4.1 brings SDL 3.4.14, whose relative mouse
    mode is broken under XWayland: menus work, but the camera twitches and snaps
    back. `SDL3_DYNAMIC_API` makes it use the image's SDL (3.4.20) instead. To
    check, look for `SDL revision` in the instance's `minecraft/logs/latest.log`.
    The game keeps its own copy only if the image's cannot load or lacks
    functions it needs, so a later Minecraft with a newer SDL may still get the
    image's older one: move to a newer base image then.
  - **Window size.** Prism opens the game at 854x480, which gamescope would
    enlarge. Before each start, a script sets Prism's default window size to the
    stream's resolution, so the game follows Moonlight's setting. An instance
    with its own (Settings, General, Game & Window) keeps that.
- **What the game can reach.** Far less than Wolf (the `base_create_json` in the
  config): its own Docker network `wolf-apps` (bridge `br-wolf-apps`,
  172.31.43.0/24), which `/etc/nftables.conf` confines to the public internet
  (Microsoft, Mojang, Modrinth, the friends' server through its tunnel), with
  nothing from it reaching the LAN, the tailnet or the host (checked from inside
  a container); Docker's default capabilities, no-new-privileges (so the game's
  user cannot become root through the image's setuid programs), private
  IPC, no GPU requests to the NVIDIA runtime, and 16 GiB, 4096 processes and 8
  CPUs at most per game, 32 GiB, 8192 tasks and 16 CPUs for all games together
  (`wolfgames.slice`, `../host/`), however many clients are paired. The game's user is not in group root (the image would add it
  for `/dev/nvidia*`, which need no group here). Docker's init is PID 1 and
  passes a stop to the game's whole process group, so a stream that ends quits
  the game instead of killing it 10 s later. Two paths from the game back into
  Wolf are closed:
  - **PulseAudio.** Every game is a PulseAudio client, and PulseAudio lets any
    client load modules (Wolf loads a null sink per session), such as a LADSPA
    plugin from a path the client names. So PulseAudio runs in its own
    container (`wolf-pulse`): root without capabilities, without a network,
    with a read-only filesystem and nothing mounted but the socket volume, and
    Wolf's API socket is on a tmpfs only Wolf sees. Measured: the session's
    sink works, a client's module load succeeds there, and a plugin from the
    game's home cannot load, as that container cannot see it. All sessions
    share this one PulseAudio server, so with two clients streaming at once a
    hostile mod in one game could hear or disturb the other's audio; with one
    client (as here) there is nothing else to hear.
  - **The udev folder.** Wolf mounts the game folder as `/home/retro` and its
    `udev` subfolder as `/run/udev`. Were `/home/retro` the game's, it could
    rename `udev` and leave a symlink, which Docker would follow on the host at
    the next launch (measured with Wolf's default setup). So the game's `HOME`
    is `/home/retro/home`: the image's start script makes only that subfolder
    the game's, and `/home/retro` stays as Wolf creates it, root's (measured:
    "Permission denied"). This holds for every session, a new client's first
    and Wolf's lobbies included; `wolf-check.py` refuses to start Wolf while
    any existing game folder is not root's.

  A malicious mod is therefore confined to the game's container, its home
  folder (and the Microsoft account it signs in with), and the internet.
- **Config.** `config.seed.toml` is copied once to
  `/mnt/fast/wolf/cfg/config.toml` (a fresh UUID and this host's short hostname filled in):
  HEVC on, AV1 off, the two apps, and Wolf's default encoder settings. Wolf
  writes paired clients into that file, so it is never overwritten; to change the
  apps, edit it there (keep `uuid` and `paired_clients`) and restart Wolf.
- **Data.** `/mnt/fast/wolf` (mode 0700, this user's), a fixed-size 64 GiB
  ext4 volume (`/mnt/fast/wolf.img`, `../host/fstab.wolf-volume`, mounted
  nodev and nosuid) so games can never fill the research disk, is Wolf's
  `/etc/wolf`:
  `cfg/` (config, TLS key and certificate) and `<client>/<app>/home/`, each
  paired client's home for each app (Prism's instances, worlds and Microsoft
  tokens; `<client>` is the client's `app_state_folder` in the config). The
  game runs as Wolf's default user id with umask 022 (the image
  default is 000, world-writable). Outside that volume a game writes to its
  `/tmp` and `/var/tmp` (2 GiB and 1 GiB, in memory) and its log (3 x 10 MB),
  all bounded, and to its container's writable layer on the host's root disk,
  which is NOT bounded: overlay2 on ext4 has no per-container quota, and the
  image's start script needs a writable root. Little lands there normally
  (what the start script writes), but a hostile mod could write a large file
  into a file the game's user owns there until the session ends, when Wolf
  removes the container. The root disk had 1.3 TB free on 2026-12-20.
- **Network.** Wolf uses the host's network. `/etc/nftables.conf` accepts its
  ports from the tailnet only (TCP 47984, 47989, 48010; UDP 47999, 48100,
  48200); nothing from the LAN or the internet reaches them. Moonlight pairing
  uses certificates; only paired clients can stream.
- **Privileges.** As Wolf's documented NVIDIA setup requires: the Docker socket
  (Wolf starts each app in a container) and `/dev` with udev, for the virtual
  input devices it creates. That is root on the host. The owner accepted this on
  2026-12-20 on the condition that it is reachable only over Tailscale.
- **udev rules.** Wolf's `85-wolf.rules` (v2026.12) is installed in
  `/etc/udev/rules.d/` (copy in `../host/`): it opens
  `/dev/uinput` and `/dev/uhid` to group `input` and parks Wolf's virtual
  controllers on the phantom `seat9` without the `uaccess` tag, so no local
  seat's user gets an ACL on them. Members of group `input` still can (it has
  none here). The rules match devices named `Wolf *virtual*`; that every
  device Wolf creates is named so is Wolf's claim in the file, not checked here.
- **Known Wolf issue.** #501: the zero-copy NVIDIA pipeline can crash on a
  second app launch, so `WOLF_USE_ZERO_COPY=FALSE`. If a stream crashes, check
  `stream-logs`, then `stream-stop` and `stream-start`.

## Updating

Images are pinned by digest in `compose.yaml` and the Dockerfiles. To move to a
newer Wolf release, pull `ghcr.io/games-on-whales/wolf:stable`, check its
`org.opencontainers.image.revision` label against the release tag, and pin the
new digest; read its release notes for config changes first. Recheck what the
game's container gets (`docker inspect` while a game runs): the read-only
driver mount relies on Wolf's runner as of v2026.12 (with
`NVIDIA_DRIVER_VOLUME_NAME` unset it would otherwise ask the NVIDIA runtime for
every GPU; the config's `DeviceRequests`, `Runtime` and
`NVIDIA_VISIBLE_DEVICES=void` prevent that), and so do the PulseAudio split
(the image's `startup.sh` must still skip its own PulseAudio when
`PULSE_SERVER` is set), the udev folder's place and the start script's use of
`HOME`. `../tests/wolf.sh` tests the supervisor and cleanup scripts and the
config check without touching Docker or Wolf's data.
