#!/bin/bash
# Tests the archive checks of minecraft/backup-guard.sh and minecraft/restore.sh,
# and minecraft/pre-backup-check.sh: the listing awk programs and pipelines
# are taken from the scripts themselves and run on crafted archives (made
# with the same tar options), and the check runs on a copy with its token
# path changed. Needs GNU tar, zstd, awk, sed and python3; no Docker, no root.
set -u
export LC_ALL=C
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d) || exit 1
trap 'rm -rf -- "$tmp"' EXIT
pass=0 fail=0

python3 -I - "$here/minecraft/backup-guard.sh" "$here/minecraft/restore.sh" "$tmp" <<'EOF' || exit 1
import sys
guard, restore = (open(p).read() for p in sys.argv[1:3])
out = sys.argv[3]
open(out + "/guard.awk", "w").write(guard.split("res=$(awk '", 1)[1].split("' <<<", 1)[0])
open(out + "/restore.awk", "w").write(restore.split("summary=$(awk '", 1)[1].split("' <<<", 1)[0])
opts = [l for l in guard.splitlines() if l.startswith("list_opts=(")]
ropts = [l for l in restore.splitlines() if l.startswith("list_opts=(")]
assert opts and opts == ropts, "the two scripts' list_opts differ"
EOF
eval "$(grep '^list_opts=(' "$here/minecraft/backup-guard.sh")"

# Archives: name -> members, built with Python's tarfile (GNU format).
python3 -I - "$tmp" <<'EOF' || exit 1
import io, sys, tarfile
out = sys.argv[1]
def reg(name, data, uname="", uid=1000):
    ti = tarfile.TarInfo(name); ti.size = len(data); ti.mode = 0o644; ti.uid = ti.gid = uid; ti.uname = uname
    return ti, io.BytesIO(data)
def special(name, typ, link="", size=0):
    ti = tarfile.TarInfo(name); ti.type = typ; ti.linkname = link; ti.size = size; ti.mode = 0o644
    return ti, io.BytesIO(b"x" * size) if size else None
def d(name):
    ti = tarfile.TarInfo(name); ti.type = tarfile.DIRTYPE; ti.mode = 0o755
    return ti, None
def level(): return reg("./world/level.dat", b"data\n")
cases = {
    "good": [d("./"), d("./world"), level(), reg("./world/region", b"abc"),
             special("./world/link", tarfile.SYMTYPE, "region"),
             special("./world/hard", tarfile.LNKTYPE, "./world/region")],
    "good-arrow-name": [level(), special("./world/level.dat -> notes", tarfile.SYMTYPE, "notes")],
    "good-owner-space": [level(), reg("./world/other", b"abcde", uname="one two")],
    "dup-symlink": [level(), special("./world/level.dat", tarfile.SYMTYPE, ".")],
    "dup-slashes": [level(), reg("./world//level.dat", b"other")],
    "dup-owner-space": [level(), reg("./world/level.dat", b"", uname="one two")],
    "dup-unknown-type": [level(), special("./world/level.dat", b"Z", size=3)],
    "dup-double-slash-start": [level(), reg(".//world/level.dat", b"other")],
    "dup-trailing-dot": [level(), reg("./world/level.dat/.", b"other")],
    "below-a-file": [level(), reg("./world/level.dat/child", b"child")],
    "world-is-a-file": [reg("./world", b"x"), level()],
    "dot-dot": [level(), reg("./world/../world/region", b"abc")],
    "no-dot-slash": [level(), reg("world/region/r.0.0.mca", b"abc")],
    "double-slash-prefix": [level(), reg(".//world/region/r.0.0.mca", b"abc")],
    "dot-dot-slash-prefix": [level(), reg("././world/region/r.0.0.mca", b"abc")],
    "dangling-hard-link": [level(), special("./world/hard", tarfile.LNKTYPE, "./world/not-present")],
    "hard-link-chain": [level(), reg("./world/a", b"abc"), special("./world/b", tarfile.LNKTYPE, "./world/a"),
                        special("./world/c", tarfile.LNKTYPE, "./world/b")],
    "hard-link-out-of-world": [reg("./other", b"abc"), level(), special("./world/x", tarfile.LNKTYPE, "./other")],
    "root-hard-link": [special("./", tarfile.LNKTYPE, "./missing"), level()],
    "root-twice": [d("./"), d("./"), level()],
    "root-as-file": [reg(".", b"x"), level()],
    "root-with-data": [reg("./", b"payload"), level()],
    "folder-with-data": [level(), reg("./world/region/", b"payload")],
    "symlink-inside-world": [level(), reg("./world/a", b"abc"), special("./world/b", tarfile.SYMTYPE, "a")],
    "symlink-out-of-world": [level(), special("./world/region", tarfile.SYMTYPE, "../region-storage"),
                             d("./region-storage"), reg("./region-storage/r.0.0.mca", b"abc")],
    "symlink-absolute": [level(), special("./world/region", tarfile.SYMTYPE, "/etc")],
    "symlink-empty-target": [level(), special("./world/x", tarfile.SYMTYPE, "")],
    "arrow-name-escaping-symlink": [level(), special("./world/link ->", tarfile.SYMTYPE, "../ops.json")],
    "arrow-name-symlink-inside": [level(), reg("./world/a", b"abc"), special("./world/link ->", tarfile.SYMTYPE, "a")],
    "arrow-name-dup-symlink": [level(), reg("./world/a ->", b"x"), special("./world/a ->", tarfile.SYMTYPE, "b")],
    "arrow-name-dup-hard-link": [level(), reg("./world/a ->", b"x"), special("./world/a ->", tarfile.LNKTYPE, "./world/level.dat")],
    "link-to-name-hard-link": [level(), special("./world/x link to", tarfile.LNKTYPE, "./world/level.dat")],
    "backslash-name": [level(), reg("./world/a\\ -> b", b"x")],
    "leading-space": [reg(" ./world/level.dat", b"data\n")],
    "empty-level": [reg("./world/level.dat", b"")],
    "no-level": [reg("./world/region", b"abc")],
}
for name, members in cases.items():
    with tarfile.open(f"{out}/{name}.tar", "w", format=tarfile.GNU_FORMAT) as t:
        for ti, f in members:
            t.addfile(ti, f)
EOF

check() { # check CASE EXPECTED-GUARD EXPECTED-RESTORE
    local list=$tmp/$1.list got_g got_r
    if ! tar "${list_opts[@]}" -tvRf "$tmp/$1.tar" >"$list" 2>"$tmp/$1.err"; then
        echo "FAIL $1: tar could not list it ($(head -n 1 "$tmp/$1.err"))"; ((fail++)); return
    fi
    got_g=$(awk -f "$tmp/guard.awk" "$list")
    got_r=$(awk -f "$tmp/restore.awk" "$list" 2>/dev/null) || got_r=refused
    if [[ $got_g == "$2" && $got_r == "$3" ]]; then
        echo "ok   $1: guard '$got_g', restore '$got_r'"; ((pass++))
    else
        echo "FAIL $1: guard '$got_g' (want '$2'), restore '$got_r' (want '$3')"; ((fail++))
    fi
}
# Guard: "ok N" (N = end-of-archive block) or "bad". Restore: "N world-bytes"
# or refused.
check good "ok 8" "8 8"
check good-arrow-name "ok 3" "3 5"
check good-owner-space "ok 4" "4 10"
check dup-symlink bad refused
check dup-slashes bad refused
check dup-owner-space bad refused
check dup-unknown-type bad refused
check dup-double-slash-start bad refused
check dup-trailing-dot bad refused
check below-a-file bad refused
check world-is-a-file bad refused
check dot-dot bad refused
check no-dot-slash bad refused
check double-slash-prefix bad refused
check dot-dot-slash-prefix bad refused
check dangling-hard-link bad refused
check hard-link-chain bad refused
check hard-link-out-of-world "ok 5" refused
check root-hard-link bad refused
check root-twice bad refused
check root-as-file bad refused
check root-with-data bad refused
check folder-with-data bad refused
check symlink-inside-world "ok 5" "5 8"
check symlink-out-of-world "ok 6" refused
check symlink-absolute "ok 3" refused
check symlink-empty-target bad refused
check arrow-name-escaping-symlink "ok 3" refused
check arrow-name-symlink-inside "ok 5" "5 8"
check arrow-name-dup-symlink bad refused
check arrow-name-dup-hard-link bad refused
check link-to-name-hard-link "ok 3" "3 5"
check backslash-name "ok 4" "4 6"
check leading-space bad refused
check empty-level bad refused
check no-level bad refused

# The listing pipelines themselves (the guard's zstd | tar, restore's
# tar -I zstd), as the scripts write them, on a compressed archive with 4 MiB
# of zeros after the end-of-archive marker (tar stops reading there), with
# SIGPIPE ignored: the decompressor must not fail on a closed pipe, and both
# must list the archive.
python3 -I - "$tmp/padded.tar" <<'EOF' || exit 1
import io, sys, tarfile
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as t:
    ti = tarfile.TarInfo("./world/level.dat"); ti.size = 5; t.addfile(ti, io.BytesIO(b"data\n"))
open(sys.argv[1], "wb").write(buf.getvalue()[:1024] + bytes(4 * 1024 * 1024))
EOF
zstd -q -f "$tmp/padded.tar" -o "$tmp/padded.tar.zst" || exit 1
guard_line=$(grep -m 1 -E '^ *listing=\$\(zstd -dc' "$here/minecraft/backup-guard.sh")
restore_line=$(grep -m 1 -E '^listing=\$\(mc tar -I zstd' "$here/minecraft/restore.sh")
restore_line=${restore_line% ||}
if [[ -z $guard_line || -z $restore_line ]]; then
    echo "FAIL pipelines: could not find the listing lines in the scripts"; ((fail++))
else
    got=$(
        trap '' PIPE
        a=$tmp/padded.tar.zst archive=$tmp/padded.tar.zst
        mc() { "$@"; }
        eval "$guard_line"
        read -r zrc trc <<<"${listing##*$'\n'}"
        g_listed=$(grep -c '\./world/level\.dat' <<<"${listing%$'\n'*}")
        eval "$restore_line"; rrc=$?
        r_listed=$(grep -c '\./world/level\.dat' <<<"$listing")
        echo "$zrc $trc $g_listed $rrc $r_listed"
    )
    if [[ $got == "0 0 1 0 1" ]]; then
        echo "ok   pipelines: guard zstd|tar and restore tar -I zstd list a padded archive with SIGPIPE ignored"; ((pass++))
    else
        echo "FAIL pipelines: zstd tar listed / restore-rc listed = '$got' (want '0 0 1 0 1')"; ((fail++))
    fi
fi

# pre-backup-check.sh, with its token in a scratch file: a token written by
# its parent passes; none, or another process's, stops the capture.
sed "s|/tmp/backup-guard.pre-ran|$tmp/token|" "$here/minecraft/pre-backup-check.sh" >"$tmp/pre-backup-check" || exit 1
chmod +x "$tmp/pre-backup-check"
got=$(bash -c '
    t=$1/token check=$1/pre-backup-check
    printf "%s\n" $$ >"$t"; "$check" 2>/dev/null; a=$?
    "$check" 2>/dev/null; b=$?
    echo 1 >"$t"; "$check" 2>/dev/null; c=$?
    [ -e "$t" ] && d=left || d=gone
    echo "$a $b $c $d"' _ "$tmp")
if [[ $got == "0 1 1 gone" ]]; then
    echo "ok   pre-backup-check: own token passes, none or a foreign one stops, the token is deleted"; ((pass++))
else
    echo "FAIL pre-backup-check: got '$got' (want '0 1 1 gone')"; ((fail++))
fi

# The guard's first run waits for a save that is due soon. Time is a stand-in:
# "date +%s" gives the number in a file, and each sleep adds its seconds to it;
# the sleep numbered SAVE_AT also puts a new level.dat in place, as the
# server's save does; with SAVE_AT "back" the first sleep sets the clock back an
# hour. (Any other call of date is the real one.)
mkdir "$tmp/clock" || exit 1
cat >"$tmp/clock/date" <<EOF || exit 1
#!/bin/bash
if [[ "\$*" == +%s ]]; then cat "\$RUN/now"; else exec "$(command -v date)" "\$@"; fi
EOF
cat >"$tmp/clock/sleep" <<'EOF' || exit 1
#!/bin/bash
echo "$*" >>"$RUN/slept"
[[ $SAVE_AT != fails ]] || exit 1
now=$(($(cat "$RUN/now") + $1))
[[ $SAVE_AT != back || $(wc -l <"$RUN/slept") != 1 ]] || now=$((now - 3600))
echo "$now" >"$RUN/now"
if [[ $(wc -l <"$RUN/slept") == "$SAVE_AT" ]]; then
    echo new >"$RUN/level.new" && touch -d "@$now" "$RUN/level.new" && mv "$RUN/level.new" "$RUN/data/world/level.dat"
fi
EOF
chmod +x "$tmp/clock/date" "$tmp/clock/sleep" || exit 1
sed "s|/tmp/backup-guard.pre-ran|$tmp/pre-ran|" "$here/minecraft/backup-guard.sh" >"$tmp/guard" || exit 1
# wait_case NAME AGE SAVE_AT SLEEPS [ARCHIVE-AGE [refused]]: level.dat was written AGE
# seconds ago ("none": there is none). The first run must pass, record its
# state and sleep SLEEPS times, one second each, saying so once if it sleeps
# and nothing at all if not. With ARCHIVE-AGE there is an archive stamped that
# many seconds ago: the first run refuses one of less than two hours, by the
# time after the wait; "refused" expects that, with the archive still there and
# neither a state nor a token left.
wait_case() {
    run_wait "$@" || { echo "FAIL wait $1: could not be set up"; ((fail++)); }
}
run_wait() {
    local run=$tmp/wait-$1 now=1800000000 rc want got stamp
    mkdir -p "$run/data/world" "$run/backups" && echo "$now" >"$run/now" && : >"$run/slept" || return 1
    if [[ $2 != none ]]; then
        echo old >"$run/data/world/level.dat" && touch -d "@$((now - $2))" "$run/data/world/level.dat" || return 1
    fi
    if [[ -n ${5:-} ]]; then
        stamp=$(TZ=UTC date -d "@$((now - $5))" +%Y%m%d-%H%M%S) &&
            tar -I zstd -cf "$run/backups/world-$stamp.tar.zst" -C "$run/data" . || return 1
    fi
    rm -f "$tmp/pre-ran"
    env TZ=UTC DEST_DIR="$run/backups" SRC_DIR="$run/data" GUARD_HEADROOM_GIB=0 PATH="$tmp/clock:$PATH" \
        RUN="$run" SAVE_AT="$3" timeout 60 bash "$tmp/guard" >"$run/log" 2>&1
    rc=$?
    want="0 $4 $4 $(($4 > 0)) $(($4 > 0)) state token"
    [[ ${6:-} != refused ]] || want="1 $4 $4 $((($4 > 0) + 1)) $(($4 > 0)) archive refusal"
    got="$rc $(wc -l <"$run/slept") $(grep -cx 1 "$run/slept") $(wc -l <"$run/log") $(grep -c 'waiting up to' "$run/log")"
    [[ -e $run/backups/.capture-state ]] && got+=" state"
    [[ -e $tmp/pre-ran ]] && got+=" token"
    if [[ ${6:-} == refused ]]; then
        [[ -f $run/backups/world-$stamp.tar.zst ]] && got+=" archive"
        grep -q 'is stamped later than two hours ago' "$run/log" && got+=" refusal"
    fi
    if [[ $got == "$want" ]]; then
        echo "ok   wait $1: slept $4 times"; ((pass++))
    else
        echo "FAIL wait $1: '$got' (want '$want': status, sleeps, of one second, lines, saying it waits, what is there)"; ((fail++))
        tail -n 3 "$run/log" | sed 's/^/       /'
    fi
    return 0
}
wait_case just-saved 5 0 0
wait_case first-half-ends 149 0 0
wait_case second-half-starts 150 20 20
wait_case longest-wait 150 0 160
wait_case clock-set-back 150 back 160
wait_case save-overdue 305 3 3
wait_case no-save-comes 200 0 110
wait_case last-second 309 0 1
wait_case server-does-not-save 310 0 0
wait_case from-the-future -500 0 0
wait_case no-level none 0 0
wait_case sleep-fails 200 fails 1
wait_case name-check-after-the-wait 200 60 60 7150
wait_case name-check-refuses 5 0 0 7150 refused
wait_case name-check-refuses-clock-set-back 150 back 160 7210 refused

echo "$pass passed, $fail failed"
((fail == 0))
