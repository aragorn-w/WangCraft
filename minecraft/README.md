# Minecraft server

A Minecraft Java Edition server for the owner (their Java profile is
`MC_OWNER` in `~/minecraft/.env`) and up to about 14 friends. Set up
2026-12-11. Kept in the WangCraft repository (`minecraft/`: this README,
`compose.yaml`, `plugins.conf`, `backup-guard.sh`, `pre-backup-check.sh`,
`update.sh` with its helpers `pins.py`, `agent-update.py` and
`version-notice.py`, `restore.sh`;
`~/minecraft` links to it); everything stateful lives in
`/mnt/fast/minecraft/`, and host-only values in `~/minecraft/.env`
(`env.example`). `~/minecraft/held-back.env` exists only while an update is
held back ("Updates"); it is not in the repository either.

## How players join

Address: the playit tunnel's, `MC_ADDRESS` in `~/minecraft/.env` (no port
needed: playit publishes an SRV record pointing at the tunnel's port;
`<address>:<port>` also works). Minecraft Java Edition 26.3 or 26.4 (ViaVersion translates 26.4).
Only whitelisted accounts can join. Do not use the raw IP: the tunnel checks
the hostname (`hostname_verify_level: NoRawIp`).

A player whose ping is poor can open <http://ping.gl.ply.gg> in a browser:
`tunnel_name` shows which playit datacenter the free Global Anycast route sends
them to. If friends land far away, the fix is a playit Premium regional tunnel
(North America). A tunnel's region cannot be changed, so that means a new
tunnel and a new address.

## Admin

```sh
mc-cmd whitelist add NAME     # Java profile name, not the Xbox gamertag
mc-cmd list
mc-cmd op NAME
mc-stack ps                   # docker compose -f ~/minecraft/compose.yaml ...
mc-stack logs -f minecraft
mc-stack restart minecraft    # about a minute down; the world is saved first
```

Removing someone: `mc-cmd whitelist remove NAME`, and `mc-cmd deop NAME` if they
are an operator (operators are not checked against the whitelist). If the name
is also in `WHITELIST` or `OPS` in `compose.yaml` (there: the owner,
`MC_OWNER`), change it there too: those lists are merged back into
`whitelist.json` and `ops.json` at every start.

If `minecraft-netns` was ever restarted or recreated on its own, the other
three lose their network. Recover with `mc-stack down && mc-stack up -d`, and
apply any change to the `netns` service with a whole-project `mc-stack up -d`.

Planned downtime: stop the weekly timer, then stop the stack while holding the
maintenance lock that `update.sh` and `restore.sh` take. `flock` waits for a
running update to finish (an update that has already passed its last check
would otherwise recreate the server), and an update that starts later finds
the server stopped and skips:

```sh
systemctl --user stop minecraft-update.timer
mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/minecraft"
flock "${XDG_STATE_HOME:-$HOME/.local/state}/minecraft/maintenance.lock" docker compose -p minecraft -f ~/minecraft/compose.yaml stop
# ... and afterwards: mc-stack start; systemctl --user start minecraft-update.timer
```

Every start of the server (a restart, a restore, a reboot, the weekly update)
downloads the newest Paper build for `VERSION` and the newest ViaVersion and
Chunky, unless `./held-back.env` exists: then every start installs the
versions that file names ("Updates", the step back). To pin a plugin yourself,
give its entry in `./plugins.conf` a version (`project:version-id`).

## Layout

| Container | Image | Role |
|---|---|---|
| `minecraft-netns` | `registry.k8s.io/pause:3.10` (digest pinned) | Owns the shared network namespace on bridge `br-minecraft` (172.31.42.0/24). |
| `minecraft` | `itzg/minecraft-server:java25` | Paper 26.3 (newest stable Paper), 8 GiB heap, plugins ViaVersion and Chunky from Modrinth (`plugins.conf`). `SERVER_IP=127.0.0.1`: the game port (25565) and RCON (25575) listen on the namespace's loopback only, not on the bridge; nothing is published on any host interface. |
| `minecraft-playit` | `ghcr.io/playit-cloud/playit-agent` by digest: 2.1.0, or the newer release `agent-update.py` has put into `.env` | The playit.gg agent (self-managed). Outbound connections only. Runs `playitd` directly with `--secret-path` (the image's entrypoint would put the key on the command line). |
| `minecraft-backup` | `itzg/mc-backup:latest` | `world-YYYYMMDD-HHMMSS.tar.zst` of `/data` every 24 h, newest 7 kept, guarded by `backup-guard.sh`. |

All four run as the system user `minecraft` (its uid and gid from `~/minecraft/.env`,
which is not in the repository and also holds `HOST_GID`, the admin user's group), with no capabilities,
`no-new-privileges` and a read-only root filesystem. The backup container also
gets the admin user's group so it can read `backup-guard.sh` and
`pre-backup-check.sh` (owned by the checkout's user);
its other mounts belong to `minecraft`, so that grants nothing else. The game
server is limited to 8 CPUs and 12 GiB; it uses no GPU, so it runs alongside
the LLM, ComfyUI and research jobs.

Files in `/mnt/fast/minecraft/` (owner: the admin user, 0711 so `minecraft` can reach `vol/`):
- `volume.img`: a fixed-size 80 GiB ext4 image (owner root, 0600), mounted at
  `vol/` from `/etc/fstab` (mirror: `../host/fstab.minecraft-volume`;
  unit `mnt-fast-minecraft-vol.mount`; options
  `loop,nofail,noatime,nodev,nosuid,X-fstrim.notrim`). It is fully allocated
  (`sudo du -B1 volume.img` is at least its 85899345920-byte size: 85899374592
  on 2026-12-11), so the server and its backups can never use more of `/mnt/fast`
  than this, and never need more of it later either. Two things would punch
  holes back into it and are prevented: `mkfs.ext4` discards by default (so a
  new image needs `-E nodiscard`, or `fallocate` again afterwards, which
  allocates the holes without touching data), and the daily fstrim, which skips
  fstab entries marked `X-fstrim.notrim`.
  Not `noexec`: JNA (used by Paper's crash reporter) loads a native library
  from `/data/.cache`.
  - `vol/data/`: the server directory (world, configs, plugins, logs), owner minecraft, 0700.
  - `vol/backups/`: owner minecraft, 0700. The archives hold most of `/data`
    (upstream excludes `*.jar`, `cache`, `logs`, `*.tmp`), including
    `whitelist.json`, `ops.json` and the image's `.rcon-cli.env`/`.rcon-cli.yaml`,
    which contain the RCON password: treat them as secrets. They do NOT contain
    the plugin or server jars (see "Updates" for rolling those back).
- `secrets/` (owner: the admin user, 0700):
  - `playit.secret`: the agent's key (owner minecraft, 0400). Anyone holding it
    can create and delete tunnels for this agent.
  - `rcon.password`: random RCON password shared by the server and the backup
    container (owner minecraft, 0400).

All binds use `create_host_path: false`: if the volume is not mounted, its
subdirectories do not exist and the containers fail to start rather than run
on an empty directory. Docker waits for the mount at boot
(`/etc/systemd/system/docker.service.d/20-minecraft-volume.conf`, mirror
`../host/docker.service.minecraft-volume.conf`: `Wants=`/`After=`, so a
failed mount does not keep Docker or the other containers down).

`backup-guard.sh` and `pre-backup-check.sh` are bind-mounted as single
files, which pins the file that existed when the container started if a
change replaces it (a new inode); a change written in place reaches the
running container at once, so never edit either while a backup runs
(`docker logs --tail 3 minecraft-backup` says "waiting" or "sleeping").
After a change, and after any change to `compose.yaml`, `mc-stack up -d
--force-recreate --no-deps backup` (the weekly update does this anyway);
`mc-stack start` or `restart` would reuse the container's old settings.

## Why it is built this way

- **No inbound port.** The apartment's router is not ours to change, so a relay is
  required. playit.gg was chosen on 2026-12-11 after a comparison of about 30 tunnel
  services and self-run VPS relays: it is free, needs nothing installed by the
  friends, and has a datacenter in the host's own metro (1.5 ms; playit places the
  agent there), whereas a single rented relay would add 25 to 47 ms for
  everyone. Known risks: one-developer operation, no SLA, free features have been
  narrowed before, open agent bugs.
- **The agent is not on the host network.** A tunnel's origin (`127.0.0.1:25565`)
  is set on playit's side. On the host network, anyone controlling the playit
  account or backend could point the tunnel at the host's loopback services (Open
  WebUI, llama-server, ComfyUI). Here, loopback holds only the game port and
  RCON (random password).
- **Egress is the public internet only.** `/etc/nftables.conf` (its rules for
  this: `../host/nftables.wangcraft.conf`): the input chain drops everything from
  `br-minecraft` (the host itself is unreachable, ICMP included); the forward chain
  drops bridge traffic that does not leave through the uplink and traffic
  to private, tailnet (100.64.0.0/10), loopback, link-local, documentation,
  benchmark and multicast ranges. Docker starts only after that file has loaded:
  `/etc/systemd/system/docker.service.d/10-nftables.conf`
  (kept with the host's own configuration) adds
  `Requires=`/`After=nftables.service`. Since `nftables.service`'s stop flushes
  the whole ruleset, Docker's tables included, a stop or restart of it stops or
  restarts Docker too; `sudo nft -f /etc/nftables.conf` (or `systemctl reload
  nftables`) replaces only `table inet filter` and is the way to apply edits.
  Verified 2026-12-11 from inside the namespace: the LAN gateway, two other LAN
  hosts and the host itself over the LAN, the tailnet, the bridge gateway and the public
  IP (TCP and ping) were all unreachable; 1.1.1.1, Mojang and DNS worked.
- **Disk use is capped twice.** The 80 GiB volume is the hard cap for the
  research disk. Inside it, world borders set 2026-12-11 (stored in the world)
  bound the world: overworld and End 20000 blocks wide, Nether 2500, centred on
  0,0 (`mc-cmd worldborder get`; for another dimension
  `mc-cmd execute in minecraft:the_nether run worldborder get`). Fully explored
  that is on the order of 20 to 35 GB. `backup-guard.sh` keeps the backups from
  crowding out the world (below). Change a border with `mc-cmd worldborder set N`
  (per dimension, as above).
- **No PROXY protocol.** Every player therefore appears as 127.0.0.1, so their IPs
  are not known or logged here (`log-ips=false` for good measure). Paper exempts
  loopback addresses from its join throttle (its handshake patch checks
  `isLoopbackAddress()`), so friends joining together are not throttled.
  `data/bukkit.yml` also carries `connection-throttle: -1`, seeded at setup;
  it is redundant. Turning PROXY v2 on in the tunnel and in Paper would restore
  real IPs but break the image's healthcheck and the backup's RCON/status
  checks, which connect locally without it.
- **`SKIP_DOWNLOAD_DEFAULTS`.** Otherwise the image fetches missing Paper/Spigot
  configs from a third-party GitHub repo before the first start.
- **Chat lands in `data/logs/`**; about a week of rolled files is kept
  (`ROLLING_LOG_MAX_FILES=7`). The `minecraft` container's docker log is capped
  at 2 x 5 MB.

## Backups

Every 24 h whether or not anyone played, starting 7.5 minutes after the backup
container starts; mc-backup prunes by count (newest 7 `*.tar.zst`), never by
age. (7.5 minutes, not 5 or 10: the server writes `world/level.dat` every 5
minutes from the moment it is ready, also while saving is paused, and if tar
reads across that write and exits with 1 for it, the archive ends up as
`*.damaged`, below, with the next try a day later. The two containers start together after a reboot and
after the weekly update, so the first capture has to fall between two of those
writes. Before every capture the guard also looks at when `level.dat` was last
written: if that was 150 to 309 s ago, it first waits for the next write, for
about 160 s at most. If one is set aside for that reason all the same,
`mc-stack up -d --force-recreate --no-deps backup` brings a new capture 7.5
minutes later, or up to about 160 s after that if it waits for a save; while the newest `*.tar.zst` is less than two hours old, the
container restarts every 7.5 minutes or so instead and captures once it is.) `backup-guard.sh` runs in the container before each backup
(`PRE_SAVE_ALL_SCRIPT_FILE`) and again after it, before the prune
(`POST_BACKUP_SCRIPT_FILE`); its header has the details. In short:
- It never deletes an archive it could have misjudged. A suspect archive is
  only moved to `<archive>.damaged` (or `.damaged.2`, `.3`, ... : a new name is
  created with a hard link, which fails rather than overwrite an earlier
  quarantined copy), which takes it out of the count, so it can never push out
  a good one, and it stays until a person looks at it. Anything
  that looks like an I/O or tool problem rather than a bad archive stops the
  guard there: it renames or deletes nothing more in that run (what it did
  before, such as quarantining an earlier archive, stays done).
- Captures: the pre run writes `/backups/.capture-state` (signature and name of
  every archive); after the backup, if the archiver exited non-zero (mc-backup
  keeps an archive when tar exits 1, "file changed as we read it"), whatever is
  new or changed since is quarantined, and the archiver's first output lines
  are logged. This happened once on 2026-12-11 (22:00) and not in the next
  seven captures, two of them during heavy chunk generation; each such
  quarantine costs one archive's worth of space until a person deletes it. If the job died between the two runs,
  the next pre run applies the same rule. A post run that finds no state (it
  cannot tell the new archive apart) creates `/backups/.retention-hold` and
  stops mc-backup before it prunes; while that file exists backups pause
  entirely (no new capture, nothing deleted, no pruning; the backup container
  restarts every 7.5 minutes saying so). To resume: read why
  (`sudo cat /mnt/fast/minecraft/vol/backups/.retention-hold`), check the
  newest archives (`sudo ls -la --time-style=full-iso /mnt/fast/minecraft/vol/backups/`;
  quarantine a doubtful one by hand with
  `sudo ln -T -- <archive> <archive>.damaged.manual && sudo rm -- <archive>`:
  `ln -T` never replaces an existing name or puts the link inside a folder of
  that name, so pick another suffix if that name is taken),
  then remove the hold:
  `sudo rm /mnt/fast/minecraft/vol/backups/.retention-hold`. If the hold
  says the capture state is not in the format this guard writes (one left by
  an older guard), check that every archive named in `.capture-state` is
  still there unchanged (no capture finished after it), then remove
  `.capture-state` too, or the next run makes the same hold. mc-backup's own lock (`.mc-backup-lock`) covers
  the capture, both runs included, but not the `save-on` mc-backup sends
  before taking it, nor its count prune after releasing it. So never start a
  second mc-backup run (`docker exec minecraft-backup backup now`, or a
  one-shot container) beside the container's loop: it could turn saving back
  on in the middle of a capture, or count an unfinished archive when pruning.
  For a backup now, recreate the container instead
  (`mc-stack up -d --force-recreate --no-deps backup`): it backs up on
  startup, after `INITIAL_DELAY`.
  Two more cases the guard refuses, because mc-backup would go around it: an
  archive whose name starts with a dot (mc-backup's prune counts it, the
  guard's globs do not), and a capture that skipped the guard's first run (mc-backup does that, and
  skips its lock, while `/data/.paused` exists: the server image's autopause,
  off here), which `pre-backup-check.sh` stops (mc-backup's
  `PRE_BACKUP_SCRIPT_FILE`; a file, because mc-backup would run an inline
  `PRE_BACKUP_SCRIPT` from `/tmp`, which is noexec here): it lets a capture go
  ahead only if the guard's first run passed in that same capture.
  Also refused: names holding a newline; anything in `backups/` that is not
  a regular file (or a second hard link on one of the guard's own files); and
  a capture while any archive is stamped less than two hours before now
  (mc-backup overwrites an archive of the same name, so a clock that goes
  back could otherwise make a capture replace one; a backup container
  restarted within two hours of its last capture skips that startup backup).
  For this the backup container runs in UTC (`TZ: UTC`), so archive names are
  UTC times (those from before 2026-12-21 are Pacific time) and stay in time
  order when daylight saving time ends; the guard refuses to run in any
  other zone.
- Validation: each archive not yet validated must read in full, pass `zstd -t`,
  list in full with `zstd -dc | tar -tvRf -` (with numeric owners and spaces
  in names escaped, so names parse unambiguously) without error or "lone zero
  block" warning (a failing decompressor, after `zstd -t` passed, counts as an
  operational problem, not a bad archive; likewise a `zstd -t` failure counts
  only with one of zstd's corruption messages, "unsupported format",
  "premature end", "doesn't match checksum" or "Corrupted block", and never
  with an allocation or memory error), end with `block N: ** Block of NULs **` (a stream cut at a member
  boundary ends `** End of File **` instead), hold a non-empty
  `./world/level.dat`, only regular files, folders, symlinks and hard links,
  every name written `./path` as mc-backup writes it (tar's `./world`
  selection would skip another spelling), no `..` in a name, no two members
  with one path, no hard link to anything but an earlier regular member, no
  member below one that is not a folder, no folder member carrying data, no
  symlink without a target, and
  exactly one member that is `world/level.dat` once
  its name is normalized (tar extracts a later member of the same name over an
  earlier one), and have only zeros from block N on (at least the two
  512-byte blocks, at most 1 MiB: tar stops at the marker, so data after it
  would be left out of a restore unseen). It is
  quarantined only after failing twice for the same reason. A pass writes the
  validator's generation (`check11`) and the archive's inode, size, mtime
  and ctime (nanoseconds; not the device number, which a reboot can change
  for a loop-mounted volume) to `<archive>.ok`, so any later change, and any
  stricter validator, has it validated again.
- Copying a backup off the volume: hold mc-backup's lock while reading, so a
  backup (and its space step) cannot run meanwhile:
  `sudo -u minecraft flock /mnt/fast/minecraft/vol/backups/.mc-backup-lock cp /mnt/fast/minecraft/vol/backups/<archive> <somewhere minecraft can write>`.
  The space step also stops after any deletion that did not release about the
  archive's size (an archive held open frees nothing until it is closed).
- Space: a backup needs room for an archive as large as `/data` plus
  `GUARD_HEADROOM_GIB` (8) for the world to keep growing. Old archives are
  deleted only after a newer one has validated: the post run deletes the
  oldest validated single-link archives beyond the newest `GUARD_KEEP_MIN` (2)
  until the next backup will fit, and only if that can succeed. The pre run
  never deletes to make room for its own capture; if the room is not there it
  skips the backup (fail closed: mc-backup runs under `set -e`, so the
  container exits before pausing saves, docker restarts it, and it retries
  after `INITIAL_DELAY`). Its only deletions restore the world's own 8 GiB
  headroom if that is gone (the live world comes before old backups). A
  deletion that does not release about the archive's size (an archive held
  open frees nothing until closed) stops further deletions. A backup container
  that keeps restarting has a reason in its log: `mc-stack logs backup`. The
  guard's last line says which: a retention hold, an archive count above
  `PRUNE_BACKUPS_COUNT` after it stopped deleting, a tool or I/O problem, or
  too little space. Only for the last: inspect and delete any `*.damaged`
  files by hand
  (`sudo ls -la /mnt/fast/minecraft/vol/backups/`). If there are none, free
  room by moving an older validated archive (and its `.ok`) off the volume
  under the backup lock, for example
  `sudo flock /mnt/fast/minecraft/vol/backups/.mc-backup-lock mv /mnt/fast/minecraft/vol/backups/world-<old>.tar.zst /mnt/fast/minecraft-archive/`
  (a directory on `/mnt/fast` outside the volume), or delete it if it is no
  longer wanted; or enlarge the volume. When the guard stops deleting
  (an unusable capture, or an archive held open) while more archives exist
  than `PRUNE_BACKUPS_COUNT`, it also exits non-zero so mc-backup's count
  prune does not delete one either.

Tested 2026-12-11 in the live container: a valid zstd stream that is not a tar,
a truncated archive, a tar cut cleanly right after `level.dat`, the same cut
followed by one zero block, and a compressed stream truncated after a complete
tar were all quarantined; so were a new archive whose capture exited 1, an
archive rewritten under an existing name during a failed capture, and the
output of a capture whose post run never happened; with an impossible headroom
the guard deleted only validated archives down to the newest two, left the
`.damaged` files alone and exited 1; when deleting could not make room it
deleted nothing, and when it could it deleted just the oldest one; a zstd
allocation error and a killed decompressor stopped it with nothing renamed; a
directory squatting on `.damaged` sent the quarantine to `.damaged.2`; and a
post run without state created the hold, which then kept every later post run
from pruning; with `zstd` off the PATH it exited 1 and
changed nothing; and a full mc-backup run wrote a new archive that the post run
validated before the prune.

`sudo ls -la /mnt/fast/minecraft/vol/backups/`. Archive members are relative to
`/data` (`./world/...`, `./plugins/...`).

### Restore

```sh
~/minecraft/restore.sh world-YYYYMMDD-HHMMSS.tar.zst
```

Only `./world` comes back (all three dimensions live under `world/dimensions/`);
the current whitelist, ops and configs stay as they are, so a restore cannot
re-admit someone who was removed. The script (its header lists every step)
refuses to run without a live world, during an update (shared maintenance
lock) or if it cannot read which containers are running; stops the backup
container; refuses an archive the guard has not validated (no `<archive>.ok`
holding the current validator generation and the archive's signature), and
any archive while a capture is
unconfirmed (`.capture-state`) or backups are on hold (`.retention-hold`);
checks the whole archive exactly as `backup-guard.sh` does and
records its signature; stops the server; checks the free space; extracts as
`minecraft` into a fresh `vol/restore-<time>/`, gives `minecraft` read and
write on everything extracted (tar keeps each file's archived mode for its
new owner, which could shut the server out of a file it used through group or
other bits), and removes it again if that fails, if the archive's signature
changed since the check, if the result is not a real `world/` folder the
`minecraft` user can use with a regular, non-empty `level.dat` it can read,
or if less than 2 GiB is left free (the earlier space check counts file
sizes, not blocks); the check before
already refuses an archive in which a world file is a hard link to a file
outside `world/`, or a symlink in `world/` with an absolute target or a `..`
in it, neither of which the server makes: extract such one by hand);
and swaps the live and
restored worlds in one atomic rename (`renameat2` `RENAME_EXCHANGE`), so an
interruption leaves one complete world in place. It then starts again those of
the server and backup container that were running before, by container name
with `docker start` (nothing else, and an image that an update pulled but did
not deploy is not deployed), and waits until each runs and, if it has a health
check, is healthy;
during planned downtime it starts nothing. Any failure after the first stop
restarts what was running if a world is in place at `data/world`, and never
otherwise. The previous world stays in `vol/world.before-restore-<time>/world`;
delete it once the restored world checks out (the script prints the command).
Tested 2026-12-11 with real archives (about 18 s each) and with damaged ones
(refused, nothing changed).

## Updates

`~/.config/systemd/user/minecraft-update.timer` (Mondays 05:15 Pacific, user
lingering is on) runs `minecraft-update.service`, which runs
`~/minecraft/update.sh`. Players online are kicked for about a minute. A run
that skips (the server is stopped, a restore is running) says nothing. A run
that goes well says only what the owner should know: that the world has no
fresh backup, that a plugin fails to load already, that the playit agent was
updated, that a newer Minecraft version is stable. Every run that fails tells
the owner what happened, how the server is at that moment, and what to do. All
of it goes through `~/.local/bin/host-alert`, if the host has it.

**What a run does.** With the server running and healthy and no restore holding
the lock:

1. It looks whether the world has a checked backup from the last two days, and
   says so if not (the update goes on).
2. It notes what runs: for people in `~/.local/state/minecraft/versions.log`
   (both images, the Paper build, the plugin files), and for a step back in
   `next.json` beside it (`./pins.py`: the two images, the Paper build, every
   plugin jar with its sha512, and for each plugin the server was started with
   the Modrinth version that is that jar). Without that record there is no
   update. It becomes `before.json` at the moment the run restarts the server,
   so `before.json` is always what ran before the last update that was really
   made. It also refuses when `compose.yaml` sets another Minecraft version
   than the server runs: that move is made by hand (below).
3. It pulls `itzg/minecraft-server:java25` and `itzg/mc-backup:latest`, gives
   the two images that still run a name of their own
   (`<repository>:wangcraft-next`, so that nothing prunes them), and recreates
   the two containers; then `<repository>:wangcraft-before` follows, the name
   of the images `before.json` goes back to. The server downloads the newest
   Paper build for its `VERSION` and the newest release of each plugin at
   every start, so this picks those up too.
4. It judges the result by the server itself: running, healthy within 10
   minutes (it looks every 5 seconds; compose's own `--wait` is not used,
   because the image calls a slow start unhealthy after about three minutes),
   no plugin that fails to load according to its log and did not fail before
   the update (one that failed already before is said once), and the backup
   container alive.
5. After a good update it runs `./agent-update.py` and `./version-notice.py`
   (below), and looks at the server once more.

A message that does not get out is kept (`update-unsent` in the state folder)
and sent first by the next run, with its day.

A run that is cut off (the unit's time limit, a reboot) leaves a mark
(`~/.local/state/minecraft/update-pending`), and the next run takes it up
before anything else. Cut off during the download: the image names are pointed
back at what runs. During the update: the server it left is judged, and put
back if it does not pass. During a step back: the step back is done again. If
the server does not run by then, the run does not start it (it may have been
stopped on purpose): the owner hears it once, and the first run that finds the
server running judges it. A run that ends between its download and its restart
(the download failed, the server was stopped meanwhile) also points the image
names back, so that a restart by hand does not take newer images than the
ones that run.

**The step back.** If the server does not pass, the run puts it back on what
ran before: it writes `./held-back.env` (the Paper build and the plugin
versions of the record; `compose.yaml` reads it after `./plugins.conf`, so it
wins), points the two image names back at the kept images, and recreates the
containers. Plugin jars that the failed start had downloaded and that no
manifest names are removed (only ones named like a plugin that was pinned,
such as a newer `ViaVersion-...jar`). The owner gets one message: put back and
healthy (nothing to do; a plugin whose version could not be held is named),
put back but not exactly as before, or not healthy on the old versions either.
There is no step back while `compose.yaml` sets
another Minecraft version than the record's (a move by hand has begun): the
old Paper build and plugins must not start on another version, and the owner
hears that instead. `./held-back.env` stays for the week, so every start
of the server (a reboot, `mc-stack up -d`) installs the same versions; the
next Monday's run removes it and tries the newest again, and says that it
needs a look if the server was held back before that run already. Going back
needs the network (Paper and Modrinth serve the older files) and changes no
world data.

Between Mondays nothing is pinned otherwise: a restart of the server still
takes the newest Paper build and plugins, as it always did.

**By hand.**
- **Back to what ran before the last update** (a problem that shows only in the
  game): `~/minecraft/pins.py hold ~/.local/state/minecraft/before.json`, then
  `~/minecraft/pins.py restore-images ~/.local/state/minecraft/before.json`,
  then `mc-stack up -d --no-deps --pull never --force-recreate minecraft
  backup`, and once
  the server is healthy `~/minecraft/pins.py check
  ~/.local/state/minecraft/before.json` (it prints what differs; `hold` says
  which plugin it could not hold, if any). Only
  while the server is still on the Minecraft version of that record: after a
  move to a new version its Paper build and plugins do not fit, and `hold`
  refuses. The next Monday's run lifts it again; to stay longer, switch the
  timer off (`systemctl --user disable --now minecraft-update.timer`; a plain
  `stop` ends with the next reboot) and on again when a fixed version is out
  (`systemctl --user enable --now minecraft-update.timer`). To lift it
  yourself: delete `./held-back.env` and `mc-stack up -d --no-deps minecraft`.
- **Plugins:** the list is `MODRINTH_PROJECTS` in `./plugins.conf` (slugs,
  comma-separated; `project:version-id` pins one), then
  `mc-stack up -d --no-deps minecraft`.
- **New Minecraft version:** `./version-notice.py` tells the owner once when
  Paper has a stable build for a newer version
  (<https://fill.papermc.io/v3/projects/paper>); nothing moves by itself. To
  move: make sure `./held-back.env` does not exist (delete it: its pins are for
  the old version), make sure the newest backup is fresh (Backups), set
  `VERSION` in `compose.yaml` (in the checkout), `mc-stack up -d --no-deps
  minecraft`, and commit. Worlds cannot be moved back to an older version, and
  after the move everybody needs that version or newer: ViaVersion lets newer
  games onto an older server, not older games onto a newer one.

**The playit agent.** `./agent-update.py` (its header has the details) runs
after every good update. It first makes sure the agent that `./.env` names runs
(`MC_PLAYIT_IMAGE`; without that line the one in `compose.yaml`), then asks the
public address (`MC_ADDRESS`) from inside the server's container, through the
tunnel; if that does not answer although the server is healthy, the owner
hears it (an answer counts whatever Docker says of the server's health; no
answer from a server that is not healthy is no verdict on the agent). A newer
release (tags `vX.Y.Z`, no drafts or pre-releases) is tried
once it and its image are three days old: a dry look whether the image knows
the options `compose.yaml` starts it with, then a trial with the image named
only in that one command's environment, in which the address must answer and
still answer three minutes later from the same container without a restart.
Only then is `MC_PLAYIT_IMAGE` in `./.env` changed, and the owner gets one
short message. A version that does not pass is rejected and the old agent
comes back. Every change of `./.env` is noted beforehand
(`~/.local/state/minecraft/agent.json`), so a run that is cut off in the
middle is undone by the next one, and `update.sh` makes sure of that at its
start (`agent-update.py settle`). What is decided and the message about it are
written together; a message that does not get out is sent by the next run,
with its day. An agent that somebody stopped stays stopped (said once).
`~/minecraft/agent-update.py status` shows what runs and what was rejected,
`~/minecraft/agent-update.py back` puts the agent before back by hand and
rejects the one it leaves, whatever the address answers at that moment, and
`~/minecraft/agent-update.py allow X.Y.Z` lets a rejected version be tried
again. When a message says that a newer agent "needs a hand" (it does not
know an option, or does not start the way this setup starts it): compare the
`playit` service's `entrypoint` and `command` in `compose.yaml` with the new
release's notes, change them, `mc-stack up -d --no-deps playit`, and then
`allow` that version. Restarting the agent disconnects players for some seconds; the run does
it right after the server's own restart. 1.0.10 broke IPv4-only hosts
(playit-agent #194; the host has an IPv6 address but no IPv6 route, and 2.1.0
logs one IPv6 "Network unreachable" error at start, then connects over IPv4),
which is what the trial is for.

## Agent key

Until 2026-12-11 8:11 PM Pacific the agent ran through the image's entrypoint,
which passed the key as `--secret=<key>`, so it was readable in the host's process
list for about 20 minutes (local processes only). Rotating it is optional: generate a new
claim (`playit-cli claim generate`, `claim url <code>`, have the owner approve
the URL, `claim exchange <code>`), write the raw key to
`secrets/playit.secret` (owner minecraft, 0400), delete the old agent in the
playit dashboard, `mc-stack up -d --force-recreate playit`, and recreate the
tunnel for the new agent (step 7 below); the address changes.

## Pre-generated world

The overworld was pre-generated to a 3000-block radius around spawn with
Chunky on 2026-12-11 (142,129 chunks in 3 min 55 s, 1.4 GB), and the Nether to
its whole border (radius 1250, about 25,000 chunks, during a backup test), so
exploring nearby does not generate chunks live. Extend with `mc-cmd chunky radius N`
then `mc-cmd chunky start`.

## Recreating from scratch

1. The `minecraft` system user. **Reusing an existing `volume.img`** (after a
   host rebuild): its files keep their numeric owner (the minecraft user's uid and gid),
   so create the user with those numbers: mount the image first (step 2's
   fstab lines and `systemctl start`, without creating or formatting
   anything), read them with `sudo stat -c '%u %g' /mnt/fast/minecraft/vol/data`,
   then `sudo groupadd --system --gid <g> minecraft` and
   `sudo useradd --system --uid <u> --gid <g> --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin minecraft`.
   If those numbers are taken, create the user with new ones and, with the
   image mounted and the stack stopped,
   `sudo chown minecraft:minecraft /mnt/fast/minecraft/vol` (the volume root,
   mode 0700, which restore.sh must traverse as `minecraft`),
   `sudo chown -R minecraft:minecraft /mnt/fast/minecraft/vol/data /mnt/fast/minecraft/vol/backups`
   and the two secrets. **New setup:**
   `sudo useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin minecraft`.
   Either way note `id -u minecraft` and `id -g minecraft`.
2. As the admin user: `install -d -m 0711 /mnt/fast/minecraft` and
   `install -d -m 0700 /mnt/fast/minecraft/secrets`. Then the volume. **If
   `/mnt/fast/minecraft/volume.img` already exists, do not create or format it
   again (that erases the world and every backup): skip to the fstab lines and
   the mount.** Only for a new one:
   `test ! -e /mnt/fast/minecraft/volume.img && sudo fallocate -l 80G /mnt/fast/minecraft/volume.img`,
   `sudo chmod 0600 /mnt/fast/minecraft/volume.img`,
   `sudo mkfs.ext4 -L mcvol -m 0 -E nodiscard,root_owner=<uid>:<gid> /mnt/fast/minecraft/volume.img`
   (without `-F`, mkfs asks before overwriting an existing filesystem),
   check `sudo du -B1 /mnt/fast/minecraft/volume.img` shows the full size,
   `sudo install -d -m 0755 /mnt/fast/minecraft/vol`, the fstab lines from
   `../host/fstab.minecraft-volume`, `sudo systemctl daemon-reload`,
   `sudo systemctl start mnt-fast-minecraft-vol.mount`, and **stop here unless
   `findmnt -no SOURCE,SIZE /mnt/fast/minecraft/vol` shows a loop device of
   about 80 GiB** (otherwise the next steps would create the data directories
   on `/mnt/fast` itself, outside the cap); then
   `sudo chmod 0700 /mnt/fast/minecraft/vol`, and
   `sudo install -d -o minecraft -g minecraft -m 0700 /mnt/fast/minecraft/vol/data /mnt/fast/minecraft/vol/backups`.
3. Secrets, each owner minecraft, 0400: a random `secrets/rcon.password`, and
   `secrets/playit.secret` holding only the raw key from `playit-cli claim
   generate` / `claim url` / `claim exchange` (the owner approves the claim URL
   in a browser).
4. `~/minecraft/.env` (mode 0600, from `env.example`): `MC_UID=<uid>`,
   `MC_GID=<gid>` from step 1, `HOST_GID=$(id -g)`, the owner's Java
   profile `MC_OWNER` and, after step 7, the tunnel's `MC_ADDRESS`.
5. `/etc/nftables.conf`, both docker drop-ins and public DNS servers in
   `/etc/docker/daemon.json` (`../host/README.md`), then
   `sudo systemctl daemon-reload`, `sudo nft -f /etc/nftables.conf` and
   `sudo systemctl restart docker` (Docker reads `daemon.json`'s DNS only
   when it starts).
6. `mc-stack up -d`.
7. A new agent key needs a tunnel: POST `https://api.playit.gg/tunnels/create`
   with `Authorization: Agent-Key <key>`, body
   `{"name":"minecraft","tunnel_type":"minecraft-java","port_type":"tcp","port_count":1,"origin":{"type":"agent","data":{"agent_id":"<id>","local_ip":"127.0.0.1","local_port":25565}},"enabled":true,"alloc":null,"firewall_id":null,"proxy_protocol":null}`
   (agent id from `POST /agents/rundata`). The agent must have connected once
   first, or the API answers `AgentVersionTooOld`.
8. World borders (see "Why"), `sudo loginctl enable-linger "$USER"` (so the
   user's timers run while nobody is logged in), and
   `systemctl --user enable --now minecraft-update.timer`.
