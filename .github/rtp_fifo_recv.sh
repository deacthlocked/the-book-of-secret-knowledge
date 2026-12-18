#!/usr/bin/env bash
set -euo pipefail

fifo="$(mktemp -u /tmp/rtp_audio.XXXXXX)"
mkfifo -- "$fifo"
trap 'rm -f -- "$fifo"' EXIT

# Start your producer in the background writing to "$fifo" (example: raw/framed stream):
# ffmpeg -hide_banner -loglevel error -f pulse -i default -c:a libopus -f rtp "file:${fifo}" &
# prod_pid=$!
# trap 'kill "${prod_pid:-}" 2>/dev/null || true; rm -f -- "$fifo"' EXIT

ffplay -nodisp -fflags nobuffer -flags low_delay \
  -probesize 32 -analyzeduration 0 \
  -protocol_whitelist file,udp,rtp \
  -i "$fifo"
