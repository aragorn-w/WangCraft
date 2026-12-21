#!/bin/bash
# ~/minecraft/restore.sh: minecraft/restore.sh in the WangCraft repository.
# Usage: ~/minecraft/restore.sh <archive>   (a file name in
# /mnt/fast/minecraft/vol/backups, or its full path)
#
# Restores world/ (all three dimensions live under world/dimensions/) from a
# backup archive. Everything else stays as it is, so the current whitelist,
# ops and configs are kept and a restore cannot re-admit someone who was
# removed. Order of operations:
#   1. refuse to run without the live world (it never starts a server that
#      would generate a fresh world), while update.sh holds the shared
#      maintenance lock (~/.local/state/minecraft/maintenance.lock), or if the
#      running state of the server or the backup container cannot be read;
#   2. stop the backup container (the only writer of the backup directory);
#   3. record the archive's signature (inode, size, mtime, ctime),
#      check the archive as backup-guard.sh does (`zstd -t` over the whole
#      stream; a full `tar -tvR` listing without error or "lone zero block"
#      warning, ending "block N: ** Block of NULs **" (a stream cut at a member
#      boundary ends "** End of File **"), with ./world/level.dat as a
#      non-empty regular file; and only zeros, 1 KiB to 1 MiB, from block N on),
#      and require the same signature afterwards;
#   4. stop the server and require free space for the extracted world plus
#      2 GiB;
#   5. extract ./world into a fresh staging directory (removed again if any of
#      this fails), then require the same archive signature as in 3 (so what
#      was extracted is what was checked), give the owner (minecraft) read and
#      write on everything extracted, require a usable staged world
#      (world_ok) and still 2 GiB free;
#   6. swap the live and the staged world in one atomic rename (renameat2
#      RENAME_EXCHANGE): there is no moment without a world/, so an
#      interruption leaves either the old or the restored world in place;
#   7. keep the previous world as vol/world.before-restore-<time>/world and
#      start again those of the server and the backup container that were
#      running before (`docker start` by container name: nothing else is
#      started, and an image that the weekly update pulled but did not deploy
#      is not deployed here), and wait for each to be ready; during planned
#      downtime, nothing is started.
# Any failure after step 2 does the same restart if a world is in place at
# data/world (and never otherwise), and leaves the other world where it is.
# Note: every start re-resolves the newest Paper build and plugins (README).
# File work runs as the minecraft user (sudo).
set -euo pipefail
# Every check below reads tar's and zstd's English messages: no translations.
export LC_ALL=C

die() { echo "restore.sh: $*" >&2; exit 1; }
[[ $# -eq 1 ]] || die "usage: restore.sh <archive name or path in /mnt/fast/minecraft/vol/backups>"

vol=/mnt/fast/minecraft/vol
backups=$vol/backups
data=$vol/data
archive=$1
[[ $archive == */* ]] || archive=$backups/$archive
case $archive in
"$backups"/*.tar.zst) ;;
*) die "not an archive in $backups: $archive" ;;
esac
# Directly in $backups: no subfolder, no "..", no hidden name.
name=${archive#"$backups"/}
[[ $name != */* && $name != .* ]] || die "not an archive directly in $backups: $archive"

# -p: the project compose.yaml names, whatever COMPOSE_PROJECT_NAME says.
compose=(docker compose -p minecraft -f "$HOME/minecraft/compose.yaml")
# confirm_stopped NAME: fail unless the container is really stopped now.
confirm_stopped() {
    local state
    state=$(docker inspect -f '{{.State.Running}}' "$1") || die "cannot read the state of $1"
    [[ $state == false ]] || die "$1 is still running after the stop; nothing changed"
}
state=${XDG_STATE_HOME:-$HOME/.local/state}/minecraft
mkdir -p -- "$state"
exec 9>>"$state/maintenance.lock"
flock -n 9 || die "an update (update.sh) is running; try again when it has finished"

# (sudo may reset the locale: set it again on the other side.)
mc() { sudo -u minecraft -- env LC_ALL=C "$@"; }
signature() { mc stat -c '%i %s %.9Y %.9Z' -- "$1"; }  # backup-guard.sh's format
# A usable world: a real folder (not a symlink) the minecraft user can list,
# enter and write, holding a non-empty regular level.dat (not a symlink) it
# can read (tar as minecraft makes minecraft the owner, so a mode that let it
# read the file as "other" in the archive can lock it out once extracted).
world_ok() {
    mc test -d "$1" && ! mc test -L "$1" && mc test -r "$1" && mc test -x "$1" && mc test -w "$1" &&
        mc test -f "$1/level.dat" && ! mc test -L "$1/level.dat" && mc test -s "$1/level.dat" &&
        mc test -r "$1/level.dat"
}
# backup-guard.sh's validator generation (its "validator="): an <archive>.ok
# from another generation was not checked by the current rules.
validator=check11
# As backup-guard.sh's list_opts: numeric owners, spaces in names escaped.
list_opts=(--numeric-owner --quoting-style=escape "--quote-chars= ")
# One of the guard's own files: absent, or a regular single-link file.
plain_or_absent() {
    if mc test -e "$1" || mc test -L "$1"; then
        mc test -f "$1" && ! mc test -L "$1" && [[ "$(mc stat -c %h -- "$1")" == 1 ]]
    fi
}

world_ok "$data/world" ||
    die "$data/world/level.dat is missing. Do not start the server (it would generate a new world): put a world back at $data/world first (a vol/world.before-restore-*/world or vol/restore-*/world from an interrupted restore), then run this again."
mc test -f "$archive" || die "no such archive: $archive"
# A symlink would make signature() describe the link, not what tar reads.
! mc test -L "$archive" || die "$archive is a symbolic link: give the archive itself"

# Which of the two run now, read explicitly before anything is stopped.
was_running=()
for pair in minecraft:minecraft backup:minecraft-backup; do
    running=$(docker inspect -f '{{.State.Running}}' "${pair#*:}") ||
        die "cannot read the state of ${pair#*:}; nothing changed (bring the stack up with mc-stack up -d first)"
    case $running in
    true) was_running+=("${pair#*:}") ;;
    false) ;;
    *) die "unexpected state '$running' for ${pair#*:}; nothing changed" ;;
    esac
done
# start_again: start exactly the containers that ran before (by name: `compose
# start` would also start their dependencies), and wait, 600 s in all, for
# each to be running (not restarting) and, if it has a health check, healthy.
start_again() {
    ((${#was_running[@]} > 0)) || { echo "restore.sh: nothing was running before; not starting anything"; return 0; }
    timeout --kill-after=5 120 docker start "${was_running[@]}" >/dev/null || return 1
    local c state ready left deadline=$((SECONDS + 600))
    # Every pass re-reads every container, so one that was ready and then
    # failed is not counted as ready; each docker call is bounded.
    while :; do
        ready=1
        for c in "${was_running[@]}"; do
            left=$((deadline - SECONDS))
            ((left > 30)) && left=30
            ((left > 0)) || left=1
            state=$(timeout --kill-after=5 "$left" docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c") || return 1
            case $state in
            "running healthy" | "running none") ;;
            "running starting" | "running unhealthy" | "restarting "*) ready=0 ;;
            *) echo "restore.sh: $c is not running ($state)" >&2; return 1 ;;
            esac
        done
        ((ready)) && return 0
        ((SECONDS < deadline)) || { echo "restore.sh: not every container was ready after 600 s" >&2; return 1; }
        sleep 5
    done
}

# remove_staging: delete $staging. Owner rights first (chmod -R does not
# follow symlinks met inside), as a folder extracted with its archived mode
# can shut out its new owner.
remove_staging() {
    mc chmod -R u+rwX -- "$staging" 2>/dev/null
    mc rm -rf -- "$staging"
}

tmp=$(mktemp -d)
stopped=0
recover() {
    local rc=$?
    # Under set -e a failing command here would end recover() before the
    # restart below: every one is handled.
    rm -rf -- "$tmp" || echo "restore.sh: could not remove $tmp" >&2
    # Interrupted while extracting: the staging copy is partial and only
    # takes space on the fixed-size volume. (Once extracted it is kept: a
    # complete world there is a way back.)
    if [[ ${phase:-} == extracting ]]; then
        remove_staging || echo "restore.sh: could not remove the partial $staging" >&2
    fi
    ((stopped == 1 && rc != 0)) || return 0
    if world_ok "$data/world"; then
        echo "restore.sh: restarting what was running, with the world now at $data/world" >&2
        start_again || true
    else
        echo "restore.sh: $data/world/level.dat is missing; NOT starting the server. Put a world back there first." >&2
    fi
}
trap recover EXIT
# A signal must reach recover() as a failure: without these, bash can run the
# EXIT trap after SIGTERM with $? still 0, and the containers would stay down.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Stopping the backup container ..."
stopped=1
"${compose[@]}" stop backup
confirm_stopped minecraft-backup

# Only an archive the backup guard has confirmed and validated (README.md,
# backups): no capture left unconfirmed (.capture-state: the guard has yet to
# quarantine what that capture wrote), no hold (.retention-hold: archives
# await a person's check), and <archive>.ok holding the archive's current
# signature. The backup container is stopped, so no capture can race this.
# (A symlink counts as present, and the .ok must be a regular single-link
# file: anything else could hang the read or point elsewhere.)
! mc test -e "$backups/.retention-hold" && ! mc test -L "$backups/.retention-hold" ||
    die "$backups/.retention-hold exists: backups are on hold until a person has checked the archives (README.md); nothing changed"
! mc test -e "$backups/.capture-state" && ! mc test -L "$backups/.capture-state" ||
    die "a capture was never confirmed ($backups/.capture-state): let the backup container run (mc-stack up -d backup) so its guard settles it, then try again; nothing changed"
plain_or_absent "$archive.ok" ||
    die "$archive.ok is not a regular single-link file; nothing changed"
ok_sig=$(mc cat -- "$archive.ok" 2>/dev/null) ||
    die "the backup guard has not validated $archive (no $archive.ok); nothing changed"

echo "Checking $archive ..."
checked_sig=$(signature "$archive") || die "stat failed on $archive; nothing changed"
# The very signature everything below is checked against must be the one the
# guard validated (one stat, so nothing can be swapped in between).
[[ $ok_sig == "$validator $checked_sig" ]] ||
    die "$archive has changed since the backup guard validated it, or the guard has not yet checked it by its current rules (start the backup container and wait for its next run); nothing changed"
mc zstd -q -t -- "$archive" || die "the archive failed zstd -t; nothing changed"
listing=$(mc tar -I zstd "${list_opts[@]}" -tvRf "$archive" 2>"$tmp/tar.err") ||
    die "the archive cannot be listed in full: $(head -n 1 "$tmp/tar.err"); nothing changed"
rc=0
grep -qi 'lone zero block' "$tmp/tar.err" || rc=$?
case $rc in
0) die "the archive has a lone zero block (truncated); nothing changed" ;;
1) ;;
*) die "grep failed on tar's messages ($rc); nothing changed" ;;
esac
# Prints "N total": N from the final "block N: ** Block of NULs **" line and
# the size of world/'s regular files; fails on everything backup-guard.sh's
# listing check fails on (the same member rules, kept identical; the tests in
# tests/backup-validators.sh run both), and on a hard link in world/ to a file
# outside it or a symlink in world/ that could lead out of it (only ./world is
# extracted).
summary=$(awk '
    # Where the first unescaped space is (0 if none): with list_opts a backslash
    # escapes the next character.
    function plainspace(s,    i, c) {
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c == "\\") { i++; continue }
            if (c == " ") return i
        }
        return 0
    }
    # A path without empty or "." components; a ".." component is refused.
    function normpath(s,    k, i, p, out) {
        k = split(s, p, "/"); out = ""
        for (i = 1; i <= k; i++) {
            if (p[i] == "" || p[i] == ".") continue
            if (p[i] == "..") bad = 1
            out = (out == "") ? p[i] : (out "/" p[i])
        }
        return out
    }
    NF == 0 { next }
    { last = $0; line = $0; sub(/^block [0-9]+: /, "", line) }
    line ~ /^\*\* / { next }
    # Only regular files, folders, symlinks and hard links: tar describes any
    # other member type in words after the name, which would hide it.
    line !~ /^[-dlh]/ { bad = 1 }
    {
        name = line
        for (i = 0; i < 5; i++) sub(/^[^ ]+ +/, "", name)
        # With list_opts every space in a name is escaped, so the first unescaped
        # space ends the name; after it comes "-> TARGET" for a symlink, "link to
        # TARGET" for a hard link, and nothing for any other member.
        target = ""; ltarget = ""; rest = ""
        if (at = plainspace(name)) { rest = substr(name, at + 1); name = substr(name, 1, at - 1) }
        if (line ~ /^l/) { if (substr(rest, 1, 3) == "-> ") ltarget = substr(rest, 4); else bad = 1 }
        else if (line ~ /^h/) { if (substr(rest, 1, 8) == "link to ") target = substr(rest, 9); else bad = 1 }
        else if (rest != "") bad = 1
        # A symlink needs a target (an empty one cannot be created).
        if (line ~ /^l/ && ltarget == "") bad = 1
        split(line, f, / +/)
        # A folder carries no data (tar lists a regular member named "x/" as a
        # folder, and extracting it would drop that data).
        if (line ~ /^d/ && f[3] != "0") bad = 1
        if (line ~ /^-/ && name == "./world/level.dat" && f[3] + 0 > 0) ok = 1
        norm = normpath(name)
        # The root of the archive: once at most, a folder written "./".
        if (norm == "") { if (line !~ /^d/ || name != "./" || root++) bad = 1; next }
        # Every name as mc-backup writes it ("./" and the path, a folder with a
        # trailing "/"): tar selects ./world by that literal prefix, and would
        # leave out a member written otherwise.
        if (name != "./" norm && !(line ~ /^d/ && name == "./" norm "/")) bad = 1
        # A hard link must name an earlier regular member, written the same way.
        if (line ~ /^h/) {
            t = normpath(target)
            if (target != "./" t || !(t in regular)) bad = 1
        }
        # tar extracts a later member of a name over an earlier one.
        if (norm in seen) bad = 1
        seen[norm] = 1
        if (line ~ /^-/) regular[norm] = 1
        if (line !~ /^d/) nondir[norm] = 1
        names[++count] = norm
        if (norm == "world/level.dat") levels++
        if (line ~ /^-/ && norm ~ /^world\//) total += f[3]
        # (Restore extracts ./world only: a link there to a file outside it fails.)
        if (line ~ /^h/ && norm ~ /^world\// && t !~ /^world\//) bad = 1
        # A symlink in world/ must stay inside it: no absolute target and no
        # ".." (each such link only descends, so none can lead out of world/).
        if (line ~ /^l/ && norm ~ /^world\//) {
            if (ltarget ~ /^\// || ltarget == ".." || ltarget ~ /^\.\.\// || ltarget ~ /\/\.\.$/ || ltarget ~ /\/\.\.\//) bad = 1
        }
    }
    END {
        # A member below a member that is not a folder cannot be extracted.
        for (j = 1; j <= count; j++) {
            k = split(names[j], part, "/"); prefix = ""
            for (i = 1; i < k; i++) {
                prefix = (prefix == "") ? part[i] : (prefix "/" part[i])
                if (prefix in nondir) bad = 1
            }
        }
        if (!(ok && levels == 1 && !bad && last ~ /^block [0-9]+: \*\* Block of NULs \*\*$/)) exit 1
        split(last, b, /[ :]+/)
        printf "%s %.0f\n", b[2], total
    }' <<<"$listing") ||
    die "the archive has no end-of-archive marker or no non-empty ./world/level.dat; nothing changed"
read -r end_block world_bytes <<<"$summary"
# As backup-guard.sh: only zeros from the end-of-archive position on, at
# least 1 KiB and at most 1 MiB (cat drains what head leaves, so the pipeline
# status is real).
mc zstd -dc -- "$archive" | tail -c +$((end_block * 512 + 1)) | { head -c 1048577 >"$tmp/end" && cat >/dev/null; } || # cat drains what head leaves
    die "decompressing the archive failed; nothing changed"
end_len=$(wc -c <"$tmp/end") || die "cannot measure the archive's end blocks; nothing changed"
end_nonzero=$(tr -d '\000' <"$tmp/end" | wc -c) || die "cannot count the nonzero bytes in the archive's end blocks; nothing changed"
((end_len >= 1024 && end_len <= 1048576 && end_nonzero == 0)) ||
    die "the archive does not end in zeros alone from its end-of-archive position (truncated, or data after the end); nothing changed"
[[ "$(signature "$archive")" == "$checked_sig" ]] || die "the archive changed while it was being checked; nothing changed"
need=$((world_bytes + 2 * 1024 * 1024 * 1024))

echo "Stopping the server ..."
"${compose[@]}" stop minecraft
confirm_stopped minecraft

free=$(df --output=avail -B1 -- "$vol" | tail -n 1 | tr -d ' ') || die "df failed on $vol"
[[ $free =~ ^[0-9]+$ ]] || die "df gave no free-space figure for $vol"
((free >= need)) || die "not enough free space on $vol ($free bytes free, need $need); nothing changed"

ts=$(date +%Y%m%d-%H%M%S)
staging=$vol/restore-$ts
previous=$vol/world.before-restore-$ts
mc mkdir -m 0700 -- "$staging" || die "could not create $staging; nothing changed"
phase=extracting
echo "Extracting world/ to $staging ..."
# tar as minecraft keeps each member's archived mode for its new owner, so a
# file the server could use through its group or "other" bits in the
# archive may be shut to it once extracted: give the owner read and write
# on everything, and enter on every folder, before checking.
if ! mc tar -I zstd -xf "$archive" -C "$staging" ./world ||
    [[ "$(signature "$archive")" != "$checked_sig" ]] ||
    ! mc chmod -R u+rwX -- "$staging/world" ||
    ! world_ok "$staging/world"; then
    remove_staging || true
    die "extraction failed, or the archive changed after it was checked; the live world is untouched"
fi
# The space check above counts file sizes, not the blocks they take: make
# sure the 2 GiB reserve is still there.
free=$(df --output=avail -B1 -- "$vol" | tail -n 1 | tr -d ' ') || free=
if ! [[ $free =~ ^[0-9]+$ ]] || ((free < 2 * 1024 * 1024 * 1024)); then
    remove_staging || true
    die "after extraction less than 2 GiB would be free on $vol (${free:-unknown} bytes); removed the extracted world, the live world is untouched"
fi
phase=extracted

echo "Swapping the worlds ..."
mc python3 -I -c '
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
AT_FDCWD, RENAME_EXCHANGE = -100, 2
if libc.renameat2(AT_FDCWD, sys.argv[1].encode(), AT_FDCWD, sys.argv[2].encode(), RENAME_EXCHANGE) != 0:
    sys.exit("renameat2: " + os.strerror(ctypes.get_errno()))
' "$data/world" "$staging/world" ||
    die "could not swap the worlds; the live world is untouched (the extracted one is in $staging)"
mc mv -T -- "$staging" "$previous" ||
    die "the world was restored, but the previous one is still at $staging/world (could not rename it)"

echo "Starting ..."
start_again
stopped=0
echo "Restored $archive."
echo "The previous world is in $previous/world; delete it once the restored world checks out: sudo rm -r $previous"
