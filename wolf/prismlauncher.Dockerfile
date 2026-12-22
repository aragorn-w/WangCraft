# Wolf's Minecraft app: Games on Whales' Prism Launcher image (Fedora, Prism
# from its COPR, Java 21) plus Java 25, which Minecraft 26.x requires. Built by
# wolf-up.sh as wolf-prismlauncher:java25; Wolf uses a local image as it is.
# Only a change to this file triggers a rebuild, and the build context is
# empty, so the start script below is written inline.
FROM ghcr.io/games-on-whales/prismlauncher:fedora@sha256:c1167ab11bce08c877fc6beda67a9656c698b033488443e0fdbd681f28e399ad
RUN dnf --enablerepo=adoptium-temurin-java-repository install -y temurin-25-jdk \
    && dnf clean all

# Mouse look. Minecraft 26.3 and later bring their own SDL (3.4.14 up to
# 26.4.1), whose relative mouse mode is broken under XWayland (SDL issue #16163,
# fixed in 3.4.18): the camera twitches and snaps back. This variable makes any
# SDL 3 in the container hand over to the image's copy, so it covers every Prism
# instance that uses SDL. If that copy cannot load, or lacks functions the game's
# SDL has, the game keeps its own. Otherwise it wins even when it is the older
# one, so move to a newer base image when Minecraft brings a newer SDL.
RUN python3 -c "import ctypes; v = ctypes.CDLL('/usr/lib64/libSDL3.so.0').SDL_GetVersion(); assert v >= 3004018, v" \
    && grep -qF '/opt/gow/startup.d/*' /opt/gow/startup-app.sh
ENV SDL3_DYNAMIC_API=/usr/lib64/libSDL3.so.0

# Picture. Prism opens Minecraft at 854x480, which gamescope enlarges to the
# stream. startup-app.sh sources this before it starts Prism, so that the
# default window size is the size of the stream (which Wolf passes in).
COPY <<'EOF' /opt/gow/startup.d/10-prism-window-size.sh
python3 -I - "${XDG_DATA_HOME:-$HOME/.local/share}/PrismLauncher/prismlauncher.cfg" \
    "${GAMESCOPE_WIDTH:-1920}" "${GAMESCOPE_HEIGHT:-1080}" <<'PY' || gow_log "[prism] could not set the window size"
import os, sys, tempfile

path, width, height = os.path.realpath(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
want = {"LaunchMaximized": "false", "MinecraftWinWidth": width, "MinecraftWinHeight": height}
text = dict(encoding="utf-8", errors="surrogateescape", newline="")
try:
    with open(path, **text) as f:
        old = f.read().split("\n")
except FileNotFoundError:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    old = []
# An old settings file has no sections: all of it is General.
general, other, section = [], [], "[General]"
for line in old:
    if line.startswith("["):
        section = line.strip()
        if section == "[General]":
            continue
    if section != "[General]":
        other.append(line)
    elif line.split("=", 1)[0].strip() not in want:
        general.append(line)
lines = ["[General]", *(f"{key}={value}" for key, value in want.items()), *general, *other]
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".prismlauncher.cfg.")
try:
    with open(fd, "w", **text) as f:
        f.write("\n".join(lines).rstrip("\n") + "\n")
    if old:
        os.chmod(tmp, os.stat(path).st_mode & 0o777)
    os.replace(tmp, path)
except BaseException:
    os.unlink(tmp)
    raise
PY
EOF
