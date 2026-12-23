# WangCraft

Minecraft on a home Linux server, in two parts:

- **[`minecraft/`](minecraft/README.md): the Minecraft server.** Paper with
  ViaVersion and Chunky in Docker, reached through a playit.gg tunnel that makes
  only outbound connections (nothing is open on the host or the router), with a
  whitelist, daily guarded backups on a fixed-size volume, and a weekly update.
  Every container runs unprivileged, and its Docker bridge reaches the public
  internet only.
- **[`wolf/`](wolf/README.md): game streaming.** Minecraft with shaders,
  rendered on one of the server's RTX 3090s and played from a MacBook through
  Moonlight over Tailscale, with [Wolf](https://github.com/games-on-whales/wolf)
  (Games on Whales) as the streaming host. On demand: it shares the GPUs with
  research jobs and a local LLM through the host's GPU locks.

## Layout

| Path | What |
|---|---|
| `minecraft/` | The server's compose stack, its scripts and its runbook (README). Deployed as `~/minecraft`. |
| `wolf/` | Wolf's compose file, its supervisor scripts, the app image, the config seed and the README. Deployed as `~/wolf`. |
| `systemd/` | The systemd user units: `wolf.service` (on demand), `wolf-update.service`/`.timer` (daily) and `minecraft-update.service`/`.timer` (weekly). |
| `host/` | Copies of the root-level files both rely on (firewall rules, a Docker drop-in, the volume's fstab line, Wolf's udev rules). |
| `install.sh` | Links `~/minecraft`, `~/wolf` and the units to this checkout. |
| `tests/wolf.sh` | Tests of Wolf's supervisor and cleanup scripts and its config check, with stand-ins for Docker (touches nothing real). |
| `tests/backup-validators.sh` | Tests of the Minecraft backup guard's and restore's archive checks and of `pre-backup-check.sh`, on crafted archives. |
| `tests/minecraft-update.sh` | Tests of the Minecraft server's weekly update script, with stand-ins for Docker, its helpers and the host's alert tool (touches nothing real). |
| `tests/minecraft_pins.py`, `tests/minecraft_agent.py`, `tests/minecraft_notice.py` | Tests of the weekly update's helpers: the step back's record and pins, the playit agent's update, the notice of a newer Minecraft version (stand-ins for Docker, Modrinth, GitHub and Paper). |
| `THIRD_PARTY_NOTICES.md` | The MIT notices for the Games on Whales material some files contain. |

## Host-only files

Nothing here identifies the host's network or holds a secret. Each host keeps
its own:

- `minecraft/.env` (from `minecraft/env.example`): the container user and
  groups, the owner's Minecraft profile name, and the server's public address.
- `~/.config/wangcraft/wolf.env` (from `wolf/wolf.env.example`): the streaming
  card's UUID.
- `/mnt/fast/minecraft/` (world, backups, the playit agent's key, the RCON
  password) and `/mnt/fast/wolf/` (Wolf's TLS key, paired clients, each app's
  home with its Microsoft account tokens).

## Moving in

On a host where `~/minecraft` or `~/wolf` already exist as real folders (they
were deployed from a dotfiles repository until 2026-12-20), move each one's
host-only files into the checkout (`~/minecraft/.env` to `minecraft/.env`),
check that nothing else in it differs from the checkout, remove the folder,
and run `./install.sh`. It refuses to replace a folder, and replaces a unit file
only if it is identical to the one here.

History before 2026-12-20 is in the owner's private dotfiles repository.
