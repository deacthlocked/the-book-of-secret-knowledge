cat << 'EOF' | bash
set -u

HOSTAPD_IFACE="${HOSTAPD_IFACE:-wlan0}"
DNSMASQ_IFACE="${DNSMASQ_IFACE:-eth0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
AUTO_ASSIGN_IPV4="${AUTO_ASSIGN_IPV4:-0}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"
FALLBACK_IPV4_CIDR="${FALLBACK_IPV4_CIDR:-192.168.50.1/24}"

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

echo "--- DNSMASQ Interface IPv4 & Subnet Check ---"
dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
if [ ! -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
  echo "Warn: $DNSMASQ_IFACE does not exist; cannot verify IPv4 assignment" >&2
elif command -v ip >/dev/null 2>&1; then
  ipv4_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  if [ -z "$ipv4_cidrs" ]; then
    if [ "$AUTO_ASSIGN_IPV4" = "1" ]; then
      assign_cidr="${EXPECTED_IPV4_CIDR:-$FALLBACK_IPV4_CIDR}"
      if ip addr add "$assign_cidr" dev "$DNSMASQ_IFACE" 2>/dev/null; then
        echo "Assigned IPv4 $assign_cidr on $DNSMASQ_IFACE"
        ipv4_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
      else
        echo "Warn: failed to assign $assign_cidr on $DNSMASQ_IFACE via ip addr add" >&2
      fi
    else
      echo "Warn: no IPv4 address assigned on $DNSMASQ_IFACE (set AUTO_ASSIGN_IPV4=1 to auto-assign)" >&2
    fi
  fi

  if [ -n "$ipv4_cidrs" ]; then
    echo "OK: IPv4 assigned on $DNSMASQ_IFACE -> $(printf '%s ' $ipv4_cidrs)"
    if [ -n "$EXPECTED_IPV4_CIDR" ]; then
      if printf '%s\n' "$ipv4_cidrs" | grep -Fxq "$EXPECTED_IPV4_CIDR"; then
        echo "OK: matches EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)"
      else
        echo "Warn: $DNSMASQ_IFACE IPv4 ($ipv4_cidrs) does not match EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)" >&2
      fi
    fi
    if [ -r "$dcfg" ] && command -v awk >/dev/null 2>&1; then
      first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
      awk -v cidr="$first_cidr" -v iface="$DNSMASQ_IFACE" '
        function ip2int(ip,   a, n) {
          n = split(ip, a, ".")
          if (n != 4) return -1
          return ((a[1] * 16777216) + (a[2] * 65536) + (a[3] * 256) + a[4])
        }
        function mask2int(prefix,   m) {
          if (prefix < 0 || prefix > 32) return -1
          if (prefix == 0) return 0
          m = 4294967296 - (2 ^ (32 - prefix))
          return m
        }
        BEGIN {
          split(cidr, parts, "/")
          ip_int = ip2int(parts[1])
          prefix = parts[2] + 0
          mask_int = mask2int(prefix)
          if (ip_int < 0 || mask_int < 0) exit 0
          net_int = int(ip_int / (2 ^ (32 - prefix))) * (2 ^ (32 - prefix))
          bcast_int = net_int + (2 ^ (32 - prefix)) - 1
        }
        /^[[:space:]]*dhcp-range=/ {
          line = $0
          sub(/^[[:space:]]*dhcp-range=/, "", line)
          split(line, f, ",")
          s_int = ip2int(f[1])
          e_int = ip2int(f[2])
          if (s_int >= 0 && e_int >= 0) {
            if (s_int < net_int || e_int > bcast_int) {
              printf "Warn: dhcp-range %s-%s outside %s subnet (%s)\n", f[1], f[2], iface, cidr > "/dev/stderr"
            } else {
              printf "OK: dhcp-range %s-%s fits inside %s subnet (%s)\n", f[1], f[2], iface, cidr
            }
          }
        }
      ' "$dcfg"
    fi
  fi
else
  echo "Warn: ip command not found; skipping IPv4 check on $DNSMASQ_IFACE" >&2
fi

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

if [ -d /sdcard ] && mountpoint -q /sdcard 2>/dev/null; then
  mkdir -p /sdcard/nh_files/configs
  ln -sfn /root/nh_configs /sdcard/nh_files/configs/root_nh_configs
  alsactl -f /sdcard/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
else
  echo "/sdcard not mounted in current shell; saving ALSA backup to /root/alsa_state_backup.state" >&2
  alsactl -f /sdcard/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
fi
EOF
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
cat << 'EOF' | bash
set -u

HOSTAPD_IFACE="${HOSTAPD_IFACE:-wlan0}"
DNSMASQ_IFACE="${DNSMASQ_IFACE:-eth0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"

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

echo "--- DNSMASQ Interface IPv4 & Subnet Check ---"
dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
if [ ! -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
  echo "Warn: $DNSMASQ_IFACE does not exist; cannot verify IPv4 assignment" >&2
elif command -v ip >/dev/null 2>&1; then
  ipv4_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  if [ -z "$ipv4_cidrs" ]; then
    echo "Warn: no IPv4 address assigned on $DNSMASQ_IFACE" >&2
  else
    echo "OK: IPv4 assigned on $DNSMASQ_IFACE -> $(printf '\%s '$ipv4_cidrs)"
    if [ -n "$EXPECTED_IPV4_CIDR" ]; then
      if printf '%s\n' "$ipv4_cidrs" \vert{} grep -Fxq "$EXPECTED_IPV4_CIDR"; then
        echo "OK: matches EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)"
      else
        echo "Warn: $DNSMASQ_IFACE IPv4 ($ipv4_cidrs) does not match EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)" >&2
      fi
    fi
    if [ -r "$dcfg" ] && command -v awk >/dev/null 2>&1; then
      first_cidr="$(printf '\%s\n' "$ipv4_cidrs" | head -n1)"
      awk -v cidr="$first_cidr" -v iface="$DNSMASQ_IFACE" '
        function ip2int(ip,   a, n) {
          n = split(ip, a, ".")
          if (n != 4) return -1
          return ((a[1] * 16777216) + (a[2] * 65536) + (a[3] *
cat << 'EOF' | bash
set -u

HOSTAPD_IFACE="${HOSTAPD_IFACE:-wlan0}"
DNSMASQ_IFACE="${DNSMASQ_IFACE:-eth0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"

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

echo "--- DNSMASQ Interface IPv4 & Subnet Check ---"
dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
if [ ! -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
  echo "Warn: $DNSMASQ_IFACE does not exist; cannot verify IPv4 assignment" >&2
elif command -v ip >/dev/null 2>&1; then
  ipv4_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  if [ -z "$ipv4_cidrs" ]; then
    echo "Warn: no IPv4 address assigned on $DNSMASQ_IFACE" >&2
  else
    echo "OK: IPv4 assigned on $DNSMASQ_IFACE -> $(printf '%s ' $ipv4_cidrs)"
    if [ -n "$EXPECTED_IPV4_CIDR" ]; then
      if printf '%s\n' "$ipv4_cidrs" | grep -Fxq "$EXPECTED_IPV4_CIDR"; then
        echo "OK: matches EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)"
      else
        echo "Warn: $DNSMASQ_IFACE IPv4 ($ipv4_cidrs) does not match EXPECTED_IPV4_CIDR ($EXPECTED_IPV4_CIDR)" >&2
      fi
    fi
    if [ -r "$dcfg" ] && command -v awk >/dev/null 2>&1; then
      first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
      awk -v cidr="$first_cidr" -v iface="$DNSMASQ_IFACE" '
        function ip2int(ip,   a, n) {
          n = split(ip, a, ".")
          if (n != 4) return -1
          return ((a[1] * 16777216) + (a[2] * 65536) + (a[3] * 256) + a[4])
        }
        function mask2int(prefix,   m) {
          if (prefix < 0 || prefix > 32) return -1
          if (prefix == 0) return 0
          m = 4294967296 - (2 ^ (32 - prefix))
          return m
        }
        BEGIN {
          split(cidr, parts, "/")
          ip_int = ip2int(parts[1])
          prefix = parts[2] + 0
          mask_int = mask2int(prefix)
          if (ip_int < 0 || mask_int < 0) exit 0
          net_int = int(ip_int / (2 ^ (32 - prefix))) * (2 ^ (32 - prefix))
          bcast_int = net_int + (2 ^ (32 - prefix)) - 1
        }
        /^[[:space:]]*dhcp-range=/ {
          line = $0
          sub(/^[[:space:]]*dhcp-range=/, "", line)
          split(line, f, ",")
          s_int = ip2int(f[1])
          e_int = ip2int(f[2])
          if (s_int >= 0 && e_int >= 0) {
            if (s_int < net_int || e_int > bcast_int) {
              printf "Warn: dhcp-range %s-%s outside %s subnet (%s)\n", f[1], f[2], iface, cidr > "/dev/stderr"
            } else {
              printf "OK: dhcp-range %s-%s fits inside %s subnet (%s)\n", f[1], f[2], iface, cidr
            }
          }
        }
      ' "$dcfg"
    fi
  fi
else
  echo "Warn: ip command not found; skipping IPv4 check on $DNSMASQ_IFACE" >&2
fi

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

if [ -d /sdcard ] && mountpoint -q /sdcard 2>/dev/null; then
  mkdir -p /sdcard/nh_files/configs
  ln -sfn /root/nh_configs /sdcard/nh_files/configs/root_nh_configs
  alsactl -f /sdcard/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
else
  echo "/sdcard not mounted in current shell; saving ALSA backup to /root/alsa_state_backup.state" >&2
  alsactl -f /sdcard/alsa_state_backup.state store 0 || echo "alsactl failed (card 0 unavailable)" >&2
fi
EOF

