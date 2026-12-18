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
mkdir -p "${HOME}/.config"
[ -f "${HOME}/.config/rf_link_mcp.env" ] || cat << 'EOF' > "${HOME}/.config/rf_link_mcp.env"
RF_LOG_DIR="${HOME}/.local/state/rf_link_mcp"
MCP_SERVER_NAME="rf-link-mcp"
EOF

if ! grep -qF 'rf_link_mcp.env' "${HOME}/.bashrc" 2>/dev/null; then
    cat << 'EOF' >> "${HOME}/.bashrc"

# rf-link-mcp environment
if [ -f "${HOME}/.config/rf_link_mcp.env" ]; then
    set -a
    . "${HOME}/.config/rf_link_mcp.env"
    set +a
fi
EOF
fi

cat << 'EOF' > "${HOME}/check_rf_mcp.sh"
#!/usr/bin/env bash
set -euo pipefail

env_file="${HOME}/.config/rf_link_mcp.env"
if [ -f "$env_file" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
fi

grep -nF 'rf_link_mcp.env' "${HOME}/.bashrc" || true
printf '%s\n' "RF_LOG_DIR=${RF_LOG_DIR:-<unset>}" "MCP_SERVER_NAME=${MCP_SERVER_NAME:-<unset>}"
if [ -n "${RF_LOG_DIR:-}" ]; then
    if [ -d "$RF_LOG_DIR" ]; then
        ls -la "$RF_LOG_DIR"
    else
        printf 'RF_LOG_DIR does not exist yet: %s\n' "$RF_LOG_DIR"
    fi
fi
EOF

chmod +x "${HOME}/check_rf_mcp.sh"
bash "${HOME}/check_rf_mcp.sh"
