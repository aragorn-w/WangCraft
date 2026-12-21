#!/usr/bin/env bash
# wolf.service's ExecStartPost (README.md here). The unit becomes active, and
# `stream-start` returns, only once Wolf answers on its HTTP port; this fails,
# and so does the start, if the supervisor (wolf-up.sh, $MAINPID) exits first.
# TimeoutStartSec bounds the wait (a driver-volume rebuild takes minutes).
# Then it reports the video encoders Wolf chose and warns if it fell back to
# software encoding (NVENC unusable: see wolf-up.sh on /dev/nvidia<index>).
set -uo pipefail

say() { printf 'wolf-ready: %s\n' "$*"; }
main=${MAINPID:?not run as an ExecStartPost of wolf.service}
started=${RUNTIME_DIRECTORY:?no RUNTIME_DIRECTORY}/compose-started

# wolf-up.sh creates $started once it has removed any earlier Wolf and started
# this one, so a Wolf left over from before cannot answer for it.
until [ -e "$started" ] \
    && curl -fsS -o /dev/null --max-time 2 http://127.0.0.1:47989/serverinfo 2>/dev/null; do
    kill -0 "$main" 2>/dev/null || { say "the supervisor exited before Wolf was ready (stream-logs)" >&2; exit 1; }
    sleep 2
done

logs=$(docker logs wolf 2>&1) || { say "WARNING: cannot read Wolf's log to check its encoders" >&2; exit 0; }
encoder() { grep -oE "Using $1 encoder: [A-Za-z0-9_]+" <<<"$logs" | tail -n 1 | awk '{ print $4 }'; } # awk reads all of tail's output
h264=$(encoder h264)
h265=$(encoder h265)
say "Wolf is up; encoders: h264=${h264:-not reported} h265=${h265:-not reported}"
if [ "$h264" != nvcodec ] || [ "$h265" != nvcodec ]; then
    if [ -z "$h264" ] || [ -z "$h265" ]; then
        say "WARNING: Wolf did not report its encoders; check stream-logs" >&2
    else
        say "WARNING: Wolf is not encoding on the GPU (NVENC); streams will use the CPU. See ~/wolf/README.md" >&2
    fi
fi
exit 0
