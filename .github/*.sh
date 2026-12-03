cat << 'EOF' | bash
set -u

HOSTAPD_IFACE="${HOSTAPD_IFACE:-wlan0}"
DNSMASQ_IFACE="${DNSMASQ_IFACE:-eth0}"
HOSTAPD_IFACE=IFACE="${DNSMASQ_IFACE:-tun0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"

mkdir -p /root/nh_configs

for cfg in hostapd-karma.conf hostapd-mana.conf dnsmasq-dhcpd.conf; do
  src="/etc/mana-toolkit/$cfg"
  dst="/root/nh_configs/$cfg"
  if [ ! -e "$src" ]; then
    echo "Warning: $src does not exist yet (creating symlink anyway)" >&2
  fi
  ln -sf "$src" "$dst"
done

echo "--- Config Syntax Validation ---"
for hcfg in /root/nh_configs/hostapd-karma.conf /root/nh_configs/hostapd-mana.conf; do
  if [ ! -e "$hcfg" ]; then
    echo "Skip $hcfg: target missing" >&2
  elif command -v hostapd >/dev/null 2>&1; then
    if hostapd -t "$hcfg" >/dev/null 2>&1; then
      echo "OK: $hcfg syntax valid"
    else
      echo "FAIL: $hcfg syntax check failed" >&2
      hostapd -t "$hcfg" 2>&1 | sed 's/^/  /' >&2
    fi
  else
    echo "Skip $hcfg: hostapd not found in PATH" >&2
  fi
done

dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
if [ ! -e "$dcfg" ]; then
  echo "Skip $dcfg: target missing" >&2
elif command -v dnsmasq >/dev/null 2>&1; then
  if dnsmasq --test -C "$dcfg" >/dev/null 2>&1; then
    echo "OK: $dcfg syntax valid"
  else
    echo "FAIL: $dcfg syntax check failed" >&2
    dnsmasq --test -C "$dcfg" 2>&1 | sed 's/^/  /' >&2
  fi
else
  echo "Skip $dcfg: dnsmasq not found in PATH" >&2
fi

echo "--- Interface & AP Capability Checks ---"
for iface in "$HOSTAPD_IFACE" "$DNSMASQ_IFACE"; do
  if [ -e "/sys/class/net/$iface" ]; then
    state="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || echo "unknown")"
    echo "Present: $iface (operstate=$state)"

    if [ "$AUTO_BRING_UP" = "1" ] && [ "$state" != "up" ]; then
      if command -v ip >/dev/null 2>&1; then
        if ip link set "$iface" up 2>/dev/null; then
          new_state="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || echo "unknown")"
          echo "Brought up: $iface (operstate=$new_state)"
        else
          echo "Warn: failed to bring up $iface via ip link set" >&2
        fi
      else
        echo "Warn: ip command not found; cannot bring up $iface" >&2
      fi
    fi

    if [ "$iface" = "$HOSTAPD_IFACE" ]; then
      if command -v iw >/dev/null 2>&1; then
        iw dev "$iface" info 2>/dev/null | sed 's/^/  /' || true
        phy_idx="$(cat "/sys/class/net/$iface/phy80211/index" 2>/dev/null || true)"
        if [ -n "$phy_idx" ]; then
          phy_info="$(iw "phy${phy_idx}" info 2>/dev/null || true)"
        else
          phy_info="$(iw list 2>/dev/null || true)"
        fi
        if printf '%s\n' "$phy_info" | awk '/Supported interface modes:/{flag=1; next} /^[[:space:]]*[^[:space:]]/{flag=0} flag' | grep -Eq '(^|[[:space:]])AP([[:space:]]|$)'; then
          echo "OK: phy for $iface supports AP mode"
        else
          echo "Warn: AP mode not confirmed in iw output for $iface" >&2
        fi
      else
        echo "Warn: iw not found; skipping AP capability check for $iface" >&2
      fi
    fi
  else
    echo "Missing interface: $iface" >&2
  fi
done

if [ -d /sdcard ] && mountpoint -q /sdcard 2>/dev/null; then
  mkdir -p /sdcard/nh_files/configs
  ln -sfn /root/nh_configs /sdcard/nh_files/configs/root_nh_configs
  alsactl -f /sdcard/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
else
  echo "/sdcard not mounted in current shell; saving ALSA backup to /root/alsa_state_backup.state" >&2
  alsactl -f /root/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
fi
EOF
