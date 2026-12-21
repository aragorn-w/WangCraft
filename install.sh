#!/usr/bin/env bash
# Deploy this checkout on its host (README.md): ~/minecraft and ~/wolf become
# links to the folders here, and the systemd user units in systemd/ are linked
# into ~/.config/systemd/user. Idempotent. It never replaces a real file or
# folder unless its content is identical to this checkout's; otherwise it
# stops and says so (README.md, "Moving in").
set -euo pipefail

REPO=$(dirname "$(readlink -f "$0")")
UNITS=$HOME/.config/systemd/user

say() { printf 'install: %s\n' "$*"; }
die() { printf 'install: %s\n' "$*" >&2; exit 1; }

# place LINK TARGET: make LINK a symbolic link to TARGET.
place() {
    local link=$1 target=$2
    if [ -L "$link" ]; then
        [ "$(readlink -f "$link")" = "$(readlink -f "$target")" ] && return 0
        ln -sfn "$target" "$link"
        say "repointed $link -> $target"
        return 0
    fi
    if [ -e "$link" ]; then
        if [ -f "$link" ] && [ -f "$target" ] && cmp -s "$link" "$target"; then
            ln -sfn "$target" "$link.wangcraft-new"
            mv -T "$link.wangcraft-new" "$link"
            say "replaced $link (same content) with a link"
            return 0
        fi
        die "$link exists and is not a link to this checkout: move it away first (README.md, Moving in)"
    fi
    mkdir -p "$(dirname "$link")"
    ln -s "$target" "$link"
    say "linked $link -> $target"
}

place "$HOME/minecraft" "$REPO/minecraft"
place "$HOME/wolf" "$REPO/wolf"
for unit in "$REPO"/systemd/*.service "$REPO"/systemd/*.timer; do
    place "$UNITS/${unit##*/}" "$unit"
done
systemctl --user daemon-reload

[ -f "$REPO/minecraft/.env" ] \
    || say "still to do: minecraft/.env (copy minecraft/env.example and fill it in)"
[ -f "$HOME/.config/wangcraft/wolf.env" ] \
    || say "still to do: ~/.config/wangcraft/wolf.env (copy wolf/wolf.env.example and fill it in)"
say "done; root-level host files are in host/ (host/README.md)"
