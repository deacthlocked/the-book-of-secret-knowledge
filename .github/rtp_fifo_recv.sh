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
mkdir -p -- "$HOME/bin"
cat << 'EOF' > "$HOME/bin/rtp_fifo_recv.sh"
#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

fifo="$(mktemp -u /tmp/rtp_audio.XXXXXX)"
mkfifo -- "$fifo"
prod_pid=""

cleanup() {
  local rc=$?
  if [[ -n "$prod_pid" ]] && kill -0 "$prod_pid" 2>/dev/null; then
    kill "$prod_pid" 2>/dev/null || true
    wait "$prod_pid" 2>/dev/null || true
  fi
  rm -f -- "$fifo"
  return "$rc"
}
trap cleanup EXIT INT TERM

# Uncomment and replace with your actual framed producer (e.g., Ogg/Opus or raw PCM):
# ffmpeg -hide_banner -loglevel error -f pulse -i default \
#   -ac 1 -ar 48000 -c:a libopus -application voip -f ogg "pipe:1" >"$fifo" &
# prod_pid=$!

ffplay -nodisp -fflags nobuffer -flags low_delay \
  -probesize 32 -analyzeduration 0 \
  -i "$fifo"
EOF
chmod 0700 -- "$HOME/bin/rtp_fifo_recv.sh"
