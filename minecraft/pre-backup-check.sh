#!/bin/bash
# ~/minecraft/pre-backup-check.sh: minecraft/pre-backup-check.sh in the WangCraft repository.
# Runs inside the minecraft-backup container (itzg/mc-backup) as
# PRE_BACKUP_SCRIPT_FILE, right before every capture, in both of mc-backup's
# branches. Its paused branch (taken while /data/.paused exists: the server
# image's autopause, off here) skips backup-guard.sh's first run and
# mc-backup's own lock and writes an archive anyway; so a capture goes ahead
# only if the guard's first run passed in this same capture. That run leaves a
# token in /tmp naming mc-backup's loop process (its parent, and this
# script's), which this deletes. Exit 1 ends mc-backup's loop (set -e) before
# an archive is written; docker restarts the container.
# (A file, not mc-backup's PRE_BACKUP_SCRIPT: mc-backup writes that one to
# /tmp and runs it from there, and /tmp is a noexec tmpfs here.)
token_file=/tmp/backup-guard.pre-ran
token=$(cat "$token_file" 2>/dev/null) || token=
if ! rm -f "$token_file" || [ -e "$token_file" ]; then
    echo "pre-backup-check: could not delete the token $token_file; no backup" >&2
    exit 1
fi
if [ -z "$token" ] || [ "$token" != "$PPID" ]; then
    echo "pre-backup-check: backup-guard.sh's first run did not pass in this capture (paused server?); no backup" >&2
    exit 1
fi
