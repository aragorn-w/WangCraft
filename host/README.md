# Root-level host files

What the Minecraft server and Wolf need outside the user's home, as installed on
the host. They are copies: the live files are root-owned and are not deployed from
here. After changing one here, install it by hand (commands below) and keep the
two identical.

| File here | Installed as | What it does |
|---|---|---|
| `nftables.wangcraft.conf` | part of `/etc/nftables.conf` | An excerpt, not a complete firewall: the rules that confine the two Docker bridges (`br-minecraft` for the server, `br-wolf-apps` for Wolf's streamed apps) to the public internet, drop anything from them to the host, and accept Wolf's streaming ports from the tailnet only. The host's full file (input policy drop, SSH, ICMP) belongs to the host's own configuration. Reload with `sudo nft -f /etc/nftables.conf` (it replaces only table `inet filter`). |
| `docker.service.minecraft-volume.conf` | `/etc/systemd/system/docker.service.d/20-minecraft-volume.conf` | Docker starts after the Minecraft volume's mount has been attempted, so the containers find their data at boot; a failed mount does not keep Docker down (the binds fail closed). `sudo install -D -m 0644`, then `sudo systemctl daemon-reload`. |
| `fstab.minecraft-volume` | the Minecraft lines of `/etc/fstab` | The fixed-size 80 GiB ext4 image `/mnt/fast/minecraft/volume.img` mounted at `/mnt/fast/minecraft/vol`: the hard cap on what the server and its backups can take of `/mnt/fast` (`../minecraft/README.md`). Appended by hand. |
| `fstab.wolf-volume` | the Wolf lines of `/etc/fstab` | The fixed-size 64 GiB ext4 image `/mnt/fast/wolf.img` mounted at `/mnt/fast/wolf` (unit `mnt-fast-wolf.mount`): Wolf's data, each game's home included, can never take more of `/mnt/fast`; Wolf refuses to start when it is not mounted (`../wolf/README.md`). Appended by hand, then `sudo systemctl daemon-reload && sudo systemctl start mnt-fast-wolf.mount`. |
| `wolfgames.slice` | `/etc/systemd/system/wolfgames.slice` | The systemd slice every Wolf game container runs in (config.toml's `CgroupParent`): 32 GiB (no swap), 8192 tasks and 16 CPUs for all games together, however many clients are paired; Wolf refuses to start without its limits. `sudo install -m 0644`, then `sudo systemctl daemon-reload`. |
| `85-wolf.rules` | `/etc/udev/rules.d/85-wolf.rules` | Wolf v2026.12's udev rules, unchanged: `/dev/uinput` and `/dev/uhid` to group `input`, and Wolf's virtual controllers parked on the phantom `seat9` without the `uaccess` tag (`../wolf/README.md`). `sudo install -m 0644`, then `sudo udevadm control --reload`. |

Also required, and kept with the host's own configuration: a docker.service
drop-in with `Requires=`/`After=nftables.service`, so Docker never runs without
the firewall rules above; and public DNS servers in `/etc/docker/daemon.json`
(`"dns": [...]`), which the Minecraft containers' resolver forwards to (Wolf's
games name theirs in config.toml), so DNS from either bridge never goes
through the host's own resolver. Docker reads that file only when it starts:
`sudo systemctl restart docker` after changing it.
