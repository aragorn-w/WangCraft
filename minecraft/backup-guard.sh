#!/bin/bash
# ~/minecraft/backup-guard.sh: minecraft/backup-guard.sh in the WangCraft repository.
# Runs inside the minecraft-backup container (itzg/mc-backup) twice per backup:
#   PRE_SAVE_ALL_SCRIPT_FILE  (no arguments): before saving is paused;
#   POST_BACKUP_SCRIPT_FILE   (status, log):  after the archive is written and
#                                             before mc-backup prunes by count.
# Principle: the guard never deletes an archive it could have misjudged. A
# quarantined archive is only moved to a new, never-reused name
# "<archive>.damaged" (or "<archive>.damaged.N" if that exists; created with a
# hard link, which fails rather than overwrite), which takes it out of
# mc-backup's count-based pruning (that matches *.tar.zst only); it is never
# deleted automatically; the only archives the guard deletes, for space,
# are validated ones beyond the newest GUARD_KEEP_MIN. Anything that looks
# like an I/O or tool problem rather than a bad archive stops the guard
# (exit 1) there: nothing more is renamed or deleted in that run (what it
# already did, such as quarantining an earlier archive, stays done).
#
# 1. Captures. The pre run writes /backups/.capture-state: one line per archive
#    (inode, size, mtime, ctime, name), after a first line naming the
#    format (a state in another format makes a hold, never a quarantine).
#    The post run removes it after
#    quarantining every archive that is new or changed since then if the
#    archiver exited non-zero (mc-backup keeps an archive when tar exits 1,
#    "file changed as we read it"). If a pre run finds the file still there,
#    the previous capture was never confirmed (the job died in between), and
#    the same quarantine applies to what that capture left. A post run that
#    finds no state cannot tell the new archive apart: it creates
#    /backups/.retention-hold and exits 1. While that file exists, every pre
#    run exits 1 before anything else (no new capture, nothing deleted) and
#    every post run exits 1 (so mc-backup never reaches its count prune):
#    backups pause until a person has checked the archives and removed the
#    file. (mc-backup
#    holds a lock on /backups/.mc-backup-lock for the whole capture, both runs
#    included, so two captures never share the state. The lock does not cover
#    the save-on it sends before taking it, nor its count prune after: only the
#    container's own loop may run mc-backup, never a second run beside it;
#    README.md, backups.)
#    To keep tar clear of the server's own save, which comes every 5 minutes,
#    also while saving is paused, the pre run waits for the next one if
#    level.dat was last written 150 to 309 s ago (for about 160 s at most). It
#    is a better moment, not a guarantee: the rules above judge the capture.
# 2. Validation. Every archive not yet validated must read in full, pass
#    `zstd -t` (the whole compressed stream, checksum included), list in full
#    with `zstd -dc | tar -tvRf -` (numeric owners, every space in a name
#    escaped, so the fields and the name split unambiguously) without error
#    or "lone zero block" warning
#    (the two exit statuses are kept apart: zstd -t has passed, so a failing
#    decompressor is an operational problem, not a bad archive), end
#    with tar's end-of-archive marker "block N: ** Block of NULs **" (a stream
#    cut at a member boundary ends "** End of File **"), hold ./world/level.dat
#    as a non-empty regular file, and have only zeros (1 KiB to 1 MiB) from
#    block N on. A `zstd -t` failure counts against the archive only with one of
#    zstd's corruption messages ("unsupported format", "premature end",
#    "doesn't match checksum", "Corrupted block"); any other zstd failure,
#    and anything mentioning an allocation or memory error (zstd reports
#    those as "Decoding error (36) : Allocation error ..." too), stops the
#    guard. An archive is quarantined only if it fails twice
#    in a row for the same reason; a pass records the validator's generation
#    and the archive's signature (as in 1) in "<archive>.ok", so any later
#    change, and any stricter validator, has it validated again.
# 3. Space. /data and /backups share one fixed-size volume. A backup needs
#    room for an archive as large as /data plus GUARD_HEADROOM_GIB for the
#    world to keep growing. Old archives are deleted only after a newer one
#    has validated: the post run deletes the oldest validated single-link
#    archives beyond the newest GUARD_KEEP_MIN (deleting a name of a multiply
#    linked file frees nothing) until the next backup will fit, and only if
#    that can succeed and this capture succeeded (archiver status 0 and a new
#    archive that passed validation, never itself a candidate). The pre run never deletes to make room for its own
#    capture; it skips the backup instead (exit 1: backup-loop.sh runs under
#    `set -e`, so no backup is written and saving is never paused; docker
#    restarts the container and it retries after INITIAL_DELAY). Its only
#    deletions restore the world's own headroom if that is gone (the live
#    world comes before old backups). Any deletion that releases less than
#    half of the archive's size (an archive held open, for example being
#    copied off the volume, frees nothing until closed) stops further
#    deletions. *.damaged files are left for a person.
set -euo pipefail
# Every check below reads tar's and zstd's English messages: no translations.
export LC_ALL=C

dest=${DEST_DIR:-/backups}
src=${SRC_DIR:-/data}
headroom_gib=${GUARD_HEADROOM_GIB:-8}
keep_min=${GUARD_KEEP_MIN:-2}
state=$dest/.capture-state
hold=$dest/.retention-hold
mode=pre
(($# > 0)) && mode=post

log() { printf '%s backup-guard(%s): %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$mode" "$*"; }
die() { log "$*"; exit 1; }

for tool in tar zstd df du stat sort awk cat grep head tail tr wc mktemp; do
    command -v "$tool" >/dev/null || die "required tool missing: $tool"
done
[[ -d $dest && -d $src ]] || die "$dest or $src is not a directory"

tmp=$(mktemp -d) || die "mktemp failed"
trap 'rm -rf -- "$tmp"' EXIT

shopt -s nullglob

# mc-backup's count prune (find -name '*.tar.zst') also counts names that
# start with a dot, which the globs below do not see, and the state file and
# sorting below are line-based: refuse such archives and any name holding a
# newline.
shopt -s dotglob
entries=("$dest"/*)
shopt -u dotglob
for entry in "${entries[@]}"; do
    name=${entry##*/}
    [[ $name != *$'\n'* ]] ||
        die "a name in $dest holds a newline ($(printf '%q' "$name")); move it out of $dest"
    [[ $name != .* || $name != *.tar.zst ]] ||
        die "$entry is an archive whose name starts with a dot: mc-backup would count it when pruning, this guard would not; move it out of $dest"
    # Only regular files belong here: a FIFO would hang the reads below, and a
    # symlink, or a second hard link on one of the guard's own files, would
    # let a write meant for that file land in an archive.
    [[ -f $entry && ! -L $entry ]] || die "$entry is not a regular file; move it out of $dest"
    # (*.ok first: a marker named like a quarantined file must still be
    # single-link, as the guard writes into it.)
    case $name in
    *.ok) [[ "$(stat -c %h -- "$entry")" == 1 ]] || die "$entry has more than one hard link; move it out of $dest" ;;
    *.tar.zst | *.tar.zst.damaged*) ;;
    *) [[ "$(stat -c %h -- "$entry")" == 1 ]] || die "$entry has more than one hard link; move it out of $dest" ;;
    esac
done

# Archive names must be in time order for the capture check below, which
# local time breaks when daylight saving time ends: compose.yaml sets TZ=UTC
# here, and mc-backup names archives by the same clock and zone. Checked
# first, before either run changes anything.
[[ ${TZ:-} == UTC && "$(date +%z)" == "+0000" ]] ||
    die "this container's time zone is not UTC (TZ=${TZ:-unset}, $(date +%z)): archive names would not be in time order; set TZ=UTC for the backup container"

# grep -q with its own failure kept apart from "no match": 0 a match, 1 none,
# anything else stops the guard.
matches() {
    local rc=0
    grep -q "$@" || rc=$?
    ((rc < 2)) || die "grep failed ($rc); leaving every archive alone"
    return "$rc"
}

# Not the device number: a loop device can be numbered differently after a
# reboot, which would make every archive look changed.
signature() { stat -c '%i %s %.9Y %.9Z' -- "$1" || die "stat failed on $1"; }
# What an <archive>.ok holds: this validator's generation, then the archive's
# signature. Raise the generation whenever check_archive() gets stricter, so
# every archive is checked again by the new rules (restore.sh expects the
# same generation).
validator=check11
ok_text() { printf '%s %s' "$validator" "$1"; }
# marker_ok ARCHIVE SIGNATURE: its .ok exists and holds ok_text SIGNATURE; a
# marker that cannot be read stops the guard.
marker_ok() {
    local got
    [[ -f "$1.ok" ]] || return 1
    got=$(cat -- "$1.ok") || die "cannot read $1.ok; leaving every archive alone"
    [[ $got == "$(ok_text "$2")" ]]
}
# tar's listing with numeric owners (an owner name can hold a space) and every
# space in a member name escaped as "\ ", so the five fields before a name,
# the name and a link's " -> " are split by unescaped spaces only.
list_opts=(--numeric-owner --quoting-style=escape "--quote-chars= ")

avail_bytes() {
    local out
    out=$(df --output=avail -B1 -- "$dest") || die "df failed on $dest"
    out=${out##*$'\n'}
    out=${out// /}
    [[ $out =~ ^[0-9]+$ ]] || die "df gave no free-space figure for $dest"
    printf '%s' "$out"
}

quarantine() {
    local q=$1.damaged n=1
    until ln -T -- "$1" "$q" 2>/dev/null; do
        [[ -e $q || -L $q ]] || die "could not quarantine $1 (link to $q failed)"
        n=$((n + 1))
        q=$1.damaged.$n
    done
    rm -f -- "$1" "$1.ok"
    log "quarantined $1 as $q: $2"
}

# 0 if the archive (by its "signature name" line) was there, unchanged, when
# the capture started (state text in $before), 1 if it is new or changed.
in_state() {
    local line rc=0
    line=$(signature "$1") || die "stat failed on $1; leaving every archive alone"
    grep -qxF -- "$line $1" <<<"$before" || rc=$?
    case $rc in
    0 | 1) return "$rc" ;;
    *) die "grep failed while comparing with $state; leaving every archive alone" ;;
    esac
}

# read_state: the capture state into $before. A state in another format
# (an older guard's) cannot be compared: it makes a hold, never a quarantine.
STATE_FORMAT="# capture-state 2: inode size mtime ctime name"
read_state() {
    before=$(cat -- "$state") || die "cannot read $state; leaving every archive alone"
    if [[ ${before%%$'\n'*} != "$STATE_FORMAT" ]]; then
        printf '%s %s is not in the format this guard writes; check the newest archives, then delete it and this file\n' \
            "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$state" >>"$hold"
        die "$state is not in this guard's format, so no archive can be judged by it; created $hold"
    fi
}

# Quarantines every archive that is new or changed since the capture started.
quarantine_since_state() {
    local archive
    for archive in "$dest"/*.tar.zst; do
        in_state "$archive" || quarantine "$archive" "$1"
    done
}

# Returns 0 for a complete world archive. Returns 1 and sets $reason for one
# that reads fine but is not; dies on anything that looks operational.
check_archive() {
    local a=$1 err rc listing n end_total end_nonzero
    reason=
    cat -- "$a" >/dev/null || die "cannot read $a (I/O error?); leaving every archive alone"
    if err=$(zstd -q -t -- "$a" 2>&1); then rc=0; else rc=$?; fi
    ((rc < 126)) || die "zstd -t exited $rc on $a; leaving every archive alone"
    if ((rc != 0)); then
        if matches -iE 'alloc|memory' <<<"$err" ||
            ! matches -E "unsupported format|premature end|doesn't match checksum|Corrupted block" <<<"$err"; then
            die "zstd -t failed on $a without a recognised corruption message (${err%%$'\n'*}); leaving every archive alone"
        fi
        reason="zstd -t: ${err%%$'\n'*}"
        return 1
    fi
    # Separate statuses. tar stops reading at the end-of-archive marker, so
    # cat drains the rest of the stream after it (zstd must never meet a
    # closed pipe: with SIGPIPE ignored it fails rather than dies); the group
    # keeps tar's status, or 200 if the drain fails. Any zstd failure here is
    # operational (zstd -t passed above); only tar's own complaints count
    # against the archive.
    local zrc trc
    listing=$(zstd -dc -- "$a" | { t=0; tar "${list_opts[@]}" -tvRf - 2>"$tmp/tar.err" || t=$?; cat >/dev/null || t=200; exit "$t"; }; printf '\n%s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}") # cat drains what tar leaves
    read -r zrc trc <<<"${listing##*$'\n'}"
    listing=${listing%$'\n'*}
    [[ $zrc =~ ^[0-9]+$ && $trc =~ ^[0-9]+$ ]] || die "could not read the exit statuses for $a"
    [[ $zrc == 0 ]] || die "zstd -dc exited $zrc on $a after zstd -t passed; leaving every archive alone"
    ((trc != 200)) || die "reading the rest of $a after tar failed; leaving every archive alone"
    ((trc < 126)) || die "tar exited $trc on $a; leaving every archive alone"
    if ((trc != 0)); then
        # Only tar's format diagnostics count against the archive; anything
        # else (memory exhausted, a read error, ...) is operational.
        if matches -iE 'memory|alloc|read error|input/output|cannot' "$tmp/tar.err" ||
            ! matches -E 'does not look like a tar archive|Skipping to next header|Unexpected EOF in archive|Malformed|Damaged' "$tmp/tar.err"; then
            die "tar -t exited $trc on $a without a recognised format error ($(head -n 1 -- "$tmp/tar.err")); leaving every archive alone"
        fi
        reason="tar -t exited $trc: $(head -n 1 -- "$tmp/tar.err")"
        return 1
    fi
    rc=0
    grep -qi 'lone zero block' "$tmp/tar.err" || rc=$?
    case $rc in
    0)
        reason="tar: lone zero block"
        return 1
        ;;
    1) ;;
    *) die "grep failed on tar's messages for $a; leaving every archive alone" ;;
    esac
    # Prints "ok N" (N from the final "block N: ** Block of NULs **" line) or
    # "bad" if that line is missing, ./world/level.dat is not a non-empty
    # regular file, or the members could not all be extracted as listed: a
    # type other than file, folder, symlink or hard link; a ".." component;
    # a name not written as "./path" (tar would leave it out of ./world); two
    # members with one path; a hard link to no earlier regular member; a
    # member below one that is not a folder. Any other
    # outcome (awk failing) is operational. With list_opts the fields before
    # a name hold no spaces, so the name is what remains after removing five.
    local res
    res=$(awk '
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
            if (ok && levels == 1 && !bad && last ~ /^block [0-9]+: \*\* Block of NULs \*\*$/) {
                split(last, b, /[ :]+/)
                print "ok", b[2]
            } else print "bad"
        }' <<<"$listing") || die "awk failed on the listing of $a; leaving every archive alone"
    case $res in
    bad)
        reason="no end-of-archive marker, or no non-empty ./world/level.dat"
        return 1
        ;;
    "ok "[0-9]*) n=${res#ok } ;;
    *) die "unexpected listing summary for $a ($res); leaving every archive alone" ;;
    esac
    [[ $n =~ ^[0-9]+$ ]] || die "unexpected block number for $a ($n); leaving every archive alone"
    # Everything from the end-of-archive position on must be zeros, at least
    # the two blocks (1 KiB) and at most 1 MiB (tar pads to its 10 KiB
    # record): tar stops reading at the marker, so anything after it would be
    # left out of a restore unseen. head keeps up to 1 MiB + 1 byte; cat
    # drains the rest (only if head succeeded), so the pipeline status is
    # real: zstd -t passed above, so a failure here is operational.
    zstd -dc -- "$a" | tail -c +$((n * 512 + 1)) | { head -c 1048577 >"$tmp/end" && cat >/dev/null; } || # cat drains what head leaves
        die "decompressing $a failed after zstd -t passed; leaving every archive alone"
    end_total=$(wc -c <"$tmp/end") || die "wc failed for $a; leaving every archive alone"
    end_nonzero=$(tr -d '\000' <"$tmp/end" | wc -c) || die "tr or wc failed for $a; leaving every archive alone"
    [[ $end_total =~ ^[0-9]+$ && $end_nonzero =~ ^[0-9]+$ ]] || die "unexpected byte counts for $a; leaving every archive alone"
    if ((end_total < 1024 || end_total > 1048576 || end_nonzero != 0)); then
        reason="not only zeros (at least two blocks, at most 1 MiB) from the end-of-archive position (block $n) on"
        return 1
    fi
}

# A hold stops both runs before they touch anything (the post run then also
# keeps mc-backup from pruning).
if [[ -e $hold || -L $hold ]]; then
    die "$hold exists: backups are paused until a person checks the archives and removes it ($(head -n 1 -- "$hold"))"
fi

# 1. captures
status=${1:-0}
if [[ $mode == pre && -e $state ]]; then
    read_state
    quarantine_since_state "an earlier capture was never confirmed (the job stopped between writing and checking it)"
    rm -f -- "$state" || die "could not remove $state"
elif [[ $mode == post ]]; then
    if [[ ! -e $state ]]; then
        printf '%s post run found no capture state (archiver status %s); check the newest archives, then delete this file\n' \
            "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$status" >>"$hold"
        die "no capture state from the pre run, so this capture's archive cannot be told apart; created $hold and stopping before mc-backup prunes"
    fi
    # The state stays until the retention decision below.
    read_state
    if [[ $status != 0 ]]; then
        # mc-backup passes the archiver's output log as the second argument;
        # keep its first lines (e.g. which file "changed as we read it").
        if [[ -n ${2:-} && -r $2 ]]; then
            while IFS= read -r line; do log "archiver: $line"; done < <(grep -v '^$' -- "$2" | sed -n '1,5p') # sed reads all of grep's output
        fi
        quarantine_since_state "the archiver exited with status $status"
    fi
fi

# 2. validation
for archive in "$dest"/*.tar.zst; do
    sig=$(signature "$archive")
    marker_ok "$archive" "$sig" && continue
    if check_archive "$archive"; then
        ok_text "$sig" >"$archive.ok"
        continue
    fi
    first=$reason
    if check_archive "$archive"; then
        die "$archive failed validation once ($first) and then passed; leaving it unmarked and everything alone"
    fi
    [[ $reason == "$first" ]] ||
        die "$archive failed validation twice for different reasons ($first / $reason); leaving everything alone"
    quarantine "$archive" "$reason"
done
for marker in "$dest"/*.tar.zst.ok; do
    [[ -e "${marker%.ok}" ]] || rm -f -- "$marker"
done

if [[ $mode == post ]]; then
    [[ ! -e $hold ]] || die "$hold exists, so automatic retention is suspended; stopping before mc-backup prunes"
    # This capture's output: archives new or changed since the pre run that
    # passed validation (their .ok holds their current signature).
    new_ok=()
    for archive in "$dest"/*.tar.zst; do
        in_state "$archive" && continue
        sig=$(signature "$archive")
        marker_ok "$archive" "$sig" && new_ok+=("$archive")
    done
    # Everything the state was needed for is decided; clear it now, so a later
    # failure (du, df, ...) cannot leave it behind for the next pre run to
    # mistake this capture for an unconfirmed one.
    rm -f -- "$state" || die "could not remove $state"
fi

# Pre run: the server saves every 6000 ticks (5 minutes, or longer when it
# lags) from the moment it is ready, also while saving is paused for a backup:
# it replaces world/level.dat and rewrites some small files of saved data. tar,
# reading across that, can exit 1, which costs the capture (the header, 1). So
# try to start in the first half of those 5 minutes, which leaves 150 s;
# later than that, wait until level.dat is a new one, or until the save is 10 s
# overdue. This only picks a better moment: the capture is judged as always,
# and goes ahead without a wait if the times cannot be read.
# (A save by hand shortly before hides when the next one is due.) It comes
# before the space step, so that step sees what the save wrote.
if [[ $mode == pre ]] && level=$(stat -c '%i %Y' -- "$src/world/level.dat" 2>/dev/null) && now_s=$(date +%s); then
    left=$((310 - (now_s - ${level#* })))
    if ((left > 0 && left <= 160)); then
        log "the server's next save is due soon; waiting up to $left s for it to pass before the capture" || :
        while ((left > 0)) && [[ "$(stat -c '%i %Y' -- "$src/world/level.dat" 2>/dev/null)" == "$level" ]]; do
            sleep 1 || break
            left=$((left - 1))
        done
    fi
fi

# 3. space
data_bytes=$(du -sb -- "$src") || die "du failed on $src"
data_bytes=${data_bytes%%[[:space:]]*}
[[ $data_bytes =~ ^[0-9]+$ ]] || die "du gave no size for $src"
headroom=$((headroom_gib * 1024 * 1024 * 1024))
need=$((data_bytes + headroom))

is_new_ok() {
    local x
    for x in "${new_ok[@]}"; do
        [[ $x == "$1" ]] && return 0
    done
    return 1
}

# Deletion candidates: validated single-link archives beyond the newest
# GUARD_KEEP_MIN, oldest first, with the space each would free. The image's
# find is BusyBox (no -printf); its stat and sort are GNU.
stamps=()
for archive in "$dest"/*.tar.zst; do
    stamp=$(stat -c '%Y' -- "$archive") || die "stat failed on $archive"
    stamps+=("$stamp $archive")
done
good=()
if ((${#stamps[@]} > 0)); then
    sorted=$(printf '%s\n' "${stamps[@]}" | sort -n) || die "sort failed"
    while read -r _ path; do
        good+=("$path")
    done <<<"$sorted"
fi
candidates=()
sizes=()
reclaimable=0
for ((i = 0; i < ${#good[@]} - keep_min; i++)); do
    if [[ $mode == post ]] && is_new_ok "${good[i]}"; then
        continue
    fi
    meta=$(stat -c '%h %b %B' -- "${good[i]}") || die "stat failed on ${good[i]}"
    read -r links blocks blocksize <<<"$meta"
    [[ $links =~ ^[0-9]+$ && $blocks =~ ^[0-9]+$ && $blocksize =~ ^[0-9]+$ ]] || die "stat gave no sizes for ${good[i]}"
    if ((links != 1)); then
        log "not counting ${good[i]} for space: it has $links links, so deleting this name would free nothing"
        continue
    fi
    candidates+=("${good[i]}")
    sizes+=($((blocks * blocksize)))
    reclaimable=$((reclaimable + blocks * blocksize))
done

# Deletes the oldest candidates until the free space reaches the target, and
# stops early (returning 1) after a deletion that released less than half of
# the archive's size: an archive held open, for example being copied off the
# volume, frees nothing until it is closed, so deleting more would not help.
delete_until() {
    local k=0 before
    while ((free < $1)) && ((k < ${#candidates[@]})); do
        log "deleting oldest archive ${candidates[k]} to make room"
        before=$free
        rm -f -- "${candidates[k]}" "${candidates[k]}.ok" || die "could not delete ${candidates[k]}"
        [[ ! -e ${candidates[k]} ]] || die "${candidates[k]} still exists after rm"
        free=$(avail_bytes) || die "df failed after deleting ${candidates[k]}"
        if ((free - before < sizes[k] / 2)); then
            log "deleting ${candidates[k]} freed only $((free - before)) of ${sizes[k]} bytes (is it open somewhere, being copied?); deleting nothing more"
            return 1
        fi
        k=$((k + 1))
    done
}

# Plain assignments, so a failing df (die in the substitution) stops the script.
free=$(avail_bytes)
damaged=("$dest"/*.tar.zst.damaged*)
if [[ $mode == post ]]; then
    # Make room for the next backup now, while the newest GUARD_KEEP_MIN
    # validated archives stay, only if this capture succeeded (archiver status
    # 0 and a new archive that passed validation, which is never a candidate)
    # and only if deleting can make enough room.
    # mc-backup prunes by count right after this run when it exits 0. Where
    # this run decided to delete nothing more (an unusable capture, or an
    # archive held open), it must not let that prune delete an archive either.
    stop_count_prune() {
        local now=("$dest"/*.tar.zst)
        if [[ -n ${PRUNE_BACKUPS_COUNT:-} ]] && ((${#now[@]} > PRUNE_BACKUPS_COUNT)); then
            die "$1; ${#now[@]} archives exceed PRUNE_BACKUPS_COUNT=$PRUNE_BACKUPS_COUNT, so exiting before mc-backup's count prune deletes one"
        fi
    }
    if [[ $status != 0 || ${#new_ok[@]} -eq 0 ]]; then
        ((free >= need)) || log "this capture left no newly validated archive (archiver status $status); deleting nothing for space"
        stop_count_prune "this capture left no newly validated archive"
    elif ((free < need)); then
        if ((free + reclaimable >= need)); then
            delete_until "$need" || stop_count_prune "a deletion released too little space"
        else
            log "only $free bytes free on $dest, need $need for the next backup, and deleting every archive beyond the newest $keep_min would free only $reclaimable; deleting nothing (${#damaged[@]} *.damaged file(s) waiting for a person); the next backup will be skipped unless space is freed"
        fi
    fi
    exit 0
fi

# Pre run: never delete to make room for this capture (old archives stay until
# a newer one has validated, which the post run handles); only restore the
# world's own headroom if it is gone (the live world comes before old backups).
if ((free < headroom)); then
    delete_until "$headroom" || true
fi
((free >= need)) ||
    die "only $free bytes free on $dest, need $need (size of $src plus ${headroom_gib} GiB); skipping this backup (${#damaged[@]} *.damaged file(s) waiting for a person to inspect or delete)"

# mc-backup names an archive after the local time, to the second, and
# overwrites a file of that name: refuse while any archive is stamped later
# than two hours before now. The capture starts seconds after this check, so
# even if the clock then goes back by up to two hours (the repeated hour when
# daylight saving time ends, or a clock correction), its name is later than
# every existing one. Backups resume once the newest archive is two hours old.
# (Names are UTC: checked at the start.)
now_s=$(date +%s) || die "date failed"
limit=$(date -d "@$((now_s - 7200))" +%Y%m%d-%H%M%S) || die "date failed"
for archive in "$dest"/*.tar.zst; do
    if [[ ${archive##*/} =~ -([0-9]{8}-[0-9]{6})\.tar\.zst$ ]] && ! [[ ${BASH_REMATCH[1]} < $limit ]]; then
        die "$archive is stamped later than two hours ago ($limit): a capture now could reuse its name if the clock went back (daylight saving time ending, a clock correction); skipping this backup until it is two hours old"
    fi
done

# Record what exists now, so the post run (or the next pre run) can tell this
# capture's output apart.
printf '%s\n' "$STATE_FORMAT" >"$state.tmp"
for archive in "$dest"/*.tar.zst; do
    sig=$(signature "$archive")
    printf '%s %s\n' "$sig" "$archive" >>"$state.tmp"
done
mv -f -- "$state.tmp" "$state"
# Tells pre-backup-check.sh (PRE_BACKUP_SCRIPT_FILE in compose.yaml), which
# mc-backup runs next in this same capture, that this run passed. /tmp is the
# container's own tmpfs, empty at every start; pre-backup-check.sh deletes the
# token, so a capture that skipped this run (mc-backup's paused branch) finds
# none.
printf '%s\n' "$PPID" >/tmp/backup-guard.pre-ran
