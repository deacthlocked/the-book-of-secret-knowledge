cat << 'EOF' | bash
set -u

HOSTAPD_IFACE="${HOSTAPD_IFACE:-wlan0}"
DNSMASQ_IFACE="${DNSMASQ_IFACE:-eth0}"
UPLINK_IFACE="${UPLINK_IFACE:-}"
AUTO_UNBLOCK_RFKILL="${AUTO_UNBLOCK_RFKILL:-0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
AUTO_ASSIGN_IPV4="${AUTO_ASSIGN_IPV4:-0}"
AUTO_ENABLE_IP_FORWARD="${AUTO_ENABLE_IP_FORWARD:-0}"
AUTO_ENABLE_NAT="${AUTO_ENABLE_NAT:-0}"
CLEANUP="${CLEANUP:-0}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"
FALLBACK_IPV4_CIDR="${FALLBACK_IPV4_CIDR:-192.168.50.1/24}"
RESTORE_IP_FORWARD="${RESTORE_IP_FORWARD:-}"

initial_ip_fwd="unknown"
if [ -r /proc/sys/net/ipv4/ip_forward ]; then
  initial_ip_fwd="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "unknown")"
elif command -v sysctl >/dev/null 2>&1; then
  initial_ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "unknown")"
fi

resolved_uplink="$UPLINK_IFACE"
if [ -z "$resolved_uplink" ] && command -v ip >/dev/null 2>&1; then
  resolved_uplink="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -n "$resolved_uplink" ] || resolved_uplink="$DNSMASQ_IFACE"

if [ "$CLEANUP" = "1" ]; then
  echo "--- CLEANUP Mode ---"

  target_cidrs=""
  if [ -n "$EXPECTED_IPV4_CIDR" ]; then
    target_cidrs="$EXPECTED_IPV4_CIDR"
  elif command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    target_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  fi

  src_subnet=""
  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1; then
    first_cidr="$(printf '%s\n' "$target_cidrs" | head -n1)"
    src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
    [ -n "$src_subnet" ] || src_subnet="$first_cidr"
  fi

  if command -v iptables >/dev/null 2>&1; then
    if [ -n "$src_subnet" ]; then
      del_args=(-t nat -D POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
    else
      del_args=(-t nat -D POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-o $resolved_uplink -j MASQUERADE"
    fi
    if iptables "${del_args[@]}" >/dev/null 2>&1; then
      echo "Removed iptables NAT rule ($nat_desc)"
    else
      echo "Skip: iptables NAT rule not present ($nat_desc)"
    fi
  else
    echo "Warn: iptables not found; skipping NAT cleanup" >&2
  fi

  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    for cidr in $target_cidrs; do
      if ip addr del "$cidr" dev "$DNSMASQ_IFACE" 2>/dev/null; then
        echo "Removed IPv4 $cidr from $DNSMASQ_IFACE"
      else
        echo "Skip: IPv4 $cidr not present or failed to remove on $DNSMASQ_IFACE"
      fi
    done
  fi

  restore_val="${RESTORE_IP_FORWARD:-$initial_ip_fwd}"
  if [ "$restore_val" = "0" ] || [ "$restore_val" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w "net.ipv4.ip_forward=$restore_val" >/dev/null 2>&1; then
      echo "Restored net.ipv4.ip_forward=$restore_val via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '%s\n' "$restore_val" > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Restored net.ipv4.ip_forward=$restore_val via /proc/sys"
    else
      echo "Warn: failed to restore net.ipv4.ip_forward=$restore_val" >&2
    fi
  else
    echo "Skip: no valid net.ipv4.ip_forward restore value (initial=$initial_ip_fwd)"
  fi

  exit 0
fi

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

echo "--- rfkill Check for $HOSTAPD_IFACE ---"
phy_name="$(cat "/sys/class/net/$HOSTAPD_IFACE/phy80211/name" 2>/dev/null || true)"
rfkill_checked=0

if command -v rfkill >/dev/null 2>&1; then
  rfkill_out="$(rfkill list 2>/dev/null || true)"
  if [ -n "$rfkill_out" ]; then
    rfkill_checked=1
    matched_block="$(printf '%s\n' "$rfkill_out" | awk -v phy="$phy_name" '
      /^[0-9]+:/ {
        if (cur != "" && match_found) print cur
        cur = $0
        match_found = (phy != "" && index($0, phy) > 0) || ($0 ~ /Wireless LAN|phy[0-9]+/)
        next
      }
      cur != "" {
        cur = cur "\n" $0
      }
      END {
        if (cur != "" && match_found) print cur
      }
    ')"
    [ -n "$matched_block" ] || matched_block="$rfkill_out"

    soft_blocked="$(printf '%s\n' "$matched_block" | awk -F': ' '/Soft blocked:/{print $2}' | grep -c 'yes' || true)"
    hard_blocked="$(printf '%s\n' "$matched_block" | awk -F': ' '/Hard blocked:/{print $2}' | grep -c 'yes' || true)"

    if [ "$hard_blocked" -gt 0 ]; then
      echo "Warn: rfkill HARD block active for $HOSTAPD_IFACE (hardware switch/key; cannot unblock in software)" >&2
    fi
    if [ "$soft_blocked" -gt 0 ]; then
      echo "Warn: rfkill SOFT block active for $HOSTAPD_IFACE" >&2
      if [ "$AUTO_UNBLOCK_RFKILL" = "1" ]; then
        rfkill_ids="$(printf '%s\n' "$matched_block" | awk -F: '/^[0-9]+:/{print $1}')"
        unblocked_any=0
        for rid in $rfkill_ids; do
          if rfkill unblock "$rid" 2>/dev/null; then
            echo "Unblocked rfkill id $rid for $HOSTAPD_IFACE"
            unblocked_any=1
          fi
        done
        if [ "$unblocked_any" -eq 0 ] && rfkill unblock wifi 2>/dev/null; then
          echo "Unblocked rfkill wifi for $HOSTAPD_IFACE"
        fi
      else
        echo "Info: set AUTO_UNBLOCK_RFKILL=1 to unblock soft-blocked rfkill devices"
      fi
    elif [ "$hard_blocked" -eq 0 ]; then
      echo "OK: rfkill unblocked for $HOSTAPD_IFACE"
    fi
  fi
fi

if [ "$rfkill_checked" -eq 0 ]; then
  sys_soft=0
  sys_hard=0
  sys_ids=""
  for rdir in /sys/class/rfkill/rfkill*; do
    [ -d "$rdir" ] || continue
    rtype="$(cat "$rdir/type" 2>/dev/null || true)"
    [ "$rtype" = "wlan" ] || continue
    rfkill_checked=1
    rid="${rdir##*/rfkill}"
    sval="$(cat "$rdir/soft" 2>/dev/null || echo "0")"
    hval="$(cat "$rdir/hard" 2>/dev/null || echo "0")"
    [ "$sval" = "1" ] && sys_soft=$((sys_soft + 1)) && sys_ids="$sys_ids $rid"
    [ "$hval" = "1" ] && sys_hard=$((sys_hard + 1))
  done

  if [ "$rfkill_checked" -eq 0 ]; then
    echo "Skip: no rfkill utility or /sys/class/rfkill wlan entries found"
  else
    [ "$sys_hard" -gt 0 ] && echo "Warn: /sys/class/rfkill HARD block active for wlan ($HOSTAPD_IFACE)" >&2
    if [ "$sys_soft" -gt 0 ]; then
      echo "Warn: /sys/class/rfkill SOFT block active for wlan ($HOSTAPD_IFACE)" >&2
      if [ "$AUTO_UNBLOCK_RFKILL" = "1" ]; then
        for rid in $sys_ids; do
          if [ -w "/sys/class/rfkill/rfkill${rid}/soft" ] && printf '0\n' > "/sys/class/rfkill/rfkill${rid}/soft" 2>/dev/null; then
            echo "Unblocked /sys/class/rfkill/rfkill${rid} for $HOSTAPD_IFACE"
          else
            echo "Warn: unable to write /sys/class/rfkill/rfkill${rid}/soft" >&2
          fi
        done
      else
        echo "Info: set AUTO_UNBLOCK_RFKILL=1 to unblock soft-blocked rfkill devices"
      fi
    elif [ "$sys_hard" -eq 0 ]; then
      echo "OK: /sys/class/rfkill shows wlan unblocked for $HOSTAPD_IFACE"
    fi
  fi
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

        echo "--- Wireless Channel & Frequency Support ---"
        cfg_chan=""
        for hcfg in /root/nh_configs/hostapd-karma.conf /root/nh_configs/hostapd-mana.conf; do
          if [ -r "$hcfg" ]; then
            cfg_chan="$(awk -F= '/^[[:space:]]*channel=/ {print $2; exit}' "$hcfg" | tr -d ' \t\r')"
            [ -n "$cfg_chan" ] && break
          fi
        done
        [ -n "$cfg_chan" ] || cfg_chan="1"

        chan_status="$(printf '%s\n' "$phy_info" | awk -v target_chan="$cfg_chan" '
          /Frequencies:/ { freq_block=1; next }
          /^[[:space:]]*Band/ { freq_block=0 }
          freq_block && /\* [0-9]+ MHz \[/ {
            line = $0
            match(line, /\[[0-9]+\]/, a)
            chan = substr(a[0], 2, length(a[0])-2)
            if (chan == target_chan) {
              if (line ~ /disabled/) {
                print "DISABLED"
              } else if (line ~ /no IR|radar|DFS/) {
                print "NO_IR"
              } else {
                print "ALLOWED"
              }
              exit
            }
          }
        ')"

        if [ "$chan_status" = "ALLOWED" ]; then
          echo "OK: channel $cfg_chan is supported and allowed on $iface"
        elif [ "$chan_status" = "NO_IR" ]; then
          echo "Warn: channel $cfg_chan is marked No-IR/DFS on $iface (may require radar detection or passive scan)" >&2
        elif [ "$chan_status" = "DISABLED" ]; then
          echo "FAIL: channel $cfg_chan is DISABLED on $iface" >&2
        else
          echo "Warn: channel $cfg_chan not found in physical frequency table for $iface" >&2
        fi

        echo "--- Valid Interface Combinations (AP+STA Concurrency) ---"
        comb_info="$(printf '%s\n' "$phy_info" | awk '/valid interface combinations:/{flag=1; next} /^[[:space:]]*[^[:space:]]/{flag=0} flag')"
        if [ -n "$comb_info" ]; then
          echo "$comb_info" | sed 's/^/  /'
          if echo "$comb_info" | grep -Eq 'AP' && echo "$comb_info" | grep -Eq 'managed'; then
            echo "OK: phy supports concurrent AP + Managed (STA) interface combination"
          else
            echo "Warn: phy combinations do not explicitly list concurrent AP + Managed (STA) support" >&2
          fi
        else
          echo "Info: no explicit valid interface combinations section reported by driver/iw"
        fi
      else
        echo "Warn: iw not found; skipping AP capability, channel, and combination checks for $iface" >&2
      fi
    fi
  else
    echo "Missing interface: $iface" >&2
  fi
done

echo "--- DNSMASQ Interface IPv4 & Subnet Check ---"
dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
ipv4_cidrs=""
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

echo "--- IPv4 Forwarding & NAT MASQUERADE Checks ---"
ip_fwd="$initial_ip_fwd"

if [ "$ip_fwd" = "1" ]; then
  echo "OK: net.ipv4.ip_forward is enabled (1)"
elif [ "$ip_fwd" = "0" ]; then
  if [ "$AUTO_ENABLE_IP_FORWARD" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
      echo "Enabled net.ipv4.ip_forward=1 via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '1\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Enabled net.ipv4.ip_forward=1 via /proc/sys"
    else
      echo "Warn: failed to enable net.ipv4.ip_forward" >&2
    fi
  else
    echo "Warn: net.ipv4.ip_forward is disabled (0; set AUTO_ENABLE_IP_FORWARD=1 to enable)" >&2
  fi
else
  echo "Warn: unable to read net.ipv4.ip_forward" >&2
fi

src_subnet=""
if [ -n "$ipv4_cidrs" ] && command -v ip >/dev/null 2>&1; then
  first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
  src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
  if [ -z "$src_subnet" ]; then
    src_subnet="$first_cidr"
  fi
fi

if command -v iptables >/dev/null 2>&1; then
  if [ -n "$src_subnet" ]; then
    nat_args=(-t nat -C POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
  else
    nat_args=(-t nat -C POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-o $resolved_uplink -j MASQUERADE"
  fi

  if iptables "${nat_args[@]}" >/dev/null 2>&1; then
    echo "OK: iptables NAT rule present ($nat_desc)"
  else
    if [ "$AUTO_ENABLE_NAT" = "1" ]; then
      if iptables "${add_args[@]}" >/dev/null 2>&1; then
        echo "Added iptables NAT rule ($nat_desc)"
      else
        echo "Warn: failed to add iptables NAT rule ($nat_desc)" >&2
      fi
    else
      echo "Warn: iptables NAT rule missing ($nat_desc; set AUTO_ENABLE_NAT=1 to add)" >&2
    fi
  fi
else
  echo "Warn: iptables not found; skipping NAT MASQUERADE check" >&2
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
UPLINK_IFACE="${UPLINK_IFACE:-}"
AUTO_UNBLOCK_RFKILL="${AUTO_UNBLOCK_RFKILL:-0}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
AUTO_ASSIGN_IPV4="${AUTO_ASSIGN_IPV4:-0}"
AUTO_ENABLE_IP_FORWARD="${AUTO_ENABLE_IP_FORWARD:-0}"
AUTO_ENABLE_NAT="${AUTO_ENABLE_NAT:-0}"
CLEANUP="${CLEANUP:-0}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"
FALLBACK_IPV4_CIDR="${FALLBACK_IPV4_CIDR:-192.168.50.1/24}"
RESTORE_IP_FORWARD="${RESTORE_IP_FORWARD:-}"

initial_ip_fwd="unknown"
if [ -r /proc/sys/net/ipv4/ip_forward ]; then
  initial_ip_fwd="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "unknown")"
elif command -v sysctl >/dev/null 2>&1; then
  initial_ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "unknown")"
fi

resolved_uplink="$UPLINK_IFACE"
if [ -z "$resolved_uplink" ] && command -v ip >/dev/null 2>&1; then
  resolved_uplink="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -n "$resolved_uplink" ] || resolved_uplink="$DNSMASQ_IFACE"

if [ "$CLEANUP" = "1" ]; then
  echo "--- CLEANUP Mode ---"

  target_cidrs=""
  if [ -n "$EXPECTED_IPV4_CIDR" ]; then
    target_cidrs="$EXPECTED_IPV4_CIDR"
  elif command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    target_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  fi

  src_subnet=""
  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1; then
    first_cidr="$(printf '%s\n' "$target_cidrs" | head -n1)"
    src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
    [ -n "$src_subnet" ] || src_subnet="$first_cidr"
  fi

  if command -v iptables >/dev/null 2>&1; then
    if [ -n "$src_subnet" ]; then
      del_args=(-t nat -D POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
    else
      del_args=(-t nat -D POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-o $resolved_uplink -j MASQUERADE"
    fi
    if iptables "${del_args[@]}" >/dev/null 2>&1; then
      echo "Removed iptables NAT rule ($nat_desc)"
    else
      echo "Skip: iptables NAT rule not present ($nat_desc)"
    fi
  else
    echo "Warn: iptables not found; skipping NAT cleanup" >&2
  fi

  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    for cidr in $target_cidrs; do
      if ip addr del "$cidr" dev "$DNSMASQ_IFACE" 2>/dev/null; then
        echo "Removed IPv4 $cidr from $DNSMASQ_IFACE"
      else
        echo "Skip: IPv4 $cidr not present or failed to remove on $DNSMASQ_IFACE"
      fi
    done
  fi

  restore_val="${RESTORE_IP_FORWARD:-$initial_ip_fwd}"
  if [ "$restore_val" = "0" ] || [ "$restore_val" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w "net.ipv4.ip_forward=$restore_val" >/dev/null 2>&1; then
      echo "Restored net.ipv4.ip_forward=$restore_val via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '%s\n' "$restore_val" > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Restored net.ipv4.ip_forward=$restore_val via /proc/sys"
    else
      echo "Warn: failed to restore net.ipv4.ip_forward=$restore_val" >&2
    fi
  else
    echo "Skip: no valid net.ipv4.ip_forward restore value (initial=$initial_ip_fwd)"
  fi

  exit 0
fi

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

echo "--- rfkill Check for $HOSTAPD_IFACE ---"
phy_name="$(cat "/sys/class/net/$HOSTAPD_IFACE/phy80211/name" 2>/dev/null || true)"
rfkill_checked=0

if command -v rfkill >/dev/null 2>&1; then
  rfkill_out="$(rfkill list 2>/dev/null || true)"
  if [ -n "$rfkill_out" ]; then
    rfkill_checked=1
    matched_block="$(printf '%s\n' "$rfkill_out" | awk -v phy="$phy_name" '
      /^[0-9]+:/ {
        if (cur != "" && match_found) print cur
        cur = $0
        match_found = (phy != "" && index($0, phy) > 0) || ($0 ~ /Wireless LAN|phy[0-9]+/)
        next
      }
      cur != "" {
        cur = cur "\n" $0
      }
      END {
        if (cur != "" && match_found) print cur
      }
    ')"
    [ -n "$matched_block" ] || matched_block="$rfkill_out"

    soft_blocked="$(printf '%s\n' "$matched_block" | awk -F': ' '/Soft blocked:/{print $2}' | grep -c 'yes' || true)"
    hard_blocked="$(printf '%s\n' "$matched_block" | awk -F': ' '/Hard blocked:/{print $2}' | grep -c 'yes' || true)"

    if [ "$hard_blocked" -gt 0 ]; then
      echo "Warn: rfkill HARD block active for $HOSTAPD_IFACE (hardware switch/key; cannot unblock in software)" >&2
    fi
    if [ "$soft_blocked" -gt 0 ]; then
      echo "Warn: rfkill SOFT block active for $HOSTAPD_IFACE" >&2
      if [ "$AUTO_UNBLOCK_RFKILL" = "1" ]; then
        rfkill_ids="$(printf '%s\n' "$matched_block" | awk -F: '/^[0-9]+:/{print $1}')"
        unblocked_any=0
        for rid in $rfkill_ids; do
          if rfkill unblock "$rid" 2>/dev/null; then
            echo "Unblocked rfkill id $rid for $HOSTAPD_IFACE"
            unblocked_any=1
          fi
        done
        if [ "$unblocked_any" -eq 0 ] && rfkill unblock wifi 2>/dev/null; then
          echo "Unblocked rfkill wifi for $HOSTAPD_IFACE"
        fi
      else
        echo "Info: set AUTO_UNBLOCK_RFKILL=1 to unblock soft-blocked rfkill devices"
      fi
    elif [ "$hard_blocked" -eq 0 ]; then
      echo "OK: rfkill unblocked for $HOSTAPD_IFACE"
    fi
  fi
fi

if [ "$rfkill_checked" -eq 0 ]; then
  sys_soft=0
  sys_hard=0
  sys_ids=""
  for rdir in /sys/class/rfkill/rfkill*; do
    [ -d "$rdir" ] || continue
    rtype="$(cat "$rdir/type" 2>/dev/null || true)"
    [ "$rtype" = "wlan" ] || continue
    rfkill_checked=1
    rid="${rdir##*/rfkill}"
    sval="$(cat "$rdir/soft" 2>/dev/null || echo "0")"
    hval="$(cat "$rdir/hard" 2>/dev/null || echo "0")"
    [ "$sval" = "1" ] && sys_soft=$((sys_soft + 1)) && sys_ids="$sys_ids $rid"
    [ "$hval" = "1" ] && sys_hard=$((sys_hard + 1))
  done

  if [ "$rfkill_checked" -eq 0 ]; then
    echo "Skip: no rfkill utility or /sys/class/rfkill wlan entries found"
  else
    [ "$sys_hard" -gt 0 ] && echo "Warn: /sys/class/rfkill HARD block active for wlan ($HOSTAPD_IFACE)" >&2
    if [ "$sys_soft" -gt 0 ]; then
      echo "Warn: /sys/class/rfkill SOFT block active for wlan ($HOSTAPD_IFACE)" >&2
      if [ "$AUTO_UNBLOCK_RFKILL" = "1" ]; then
        for rid in $sys_ids; do
          if [ -w "/sys/class/rfkill/rfkill${rid}/soft" ] && printf '0\n' > "/sys/class/rfkill/rfkill${rid}/soft" 2>/dev/null; then
            echo "Unblocked /sys/class/rfkill/rfkill${rid} for $HOSTAPD_IFACE"
          else
            echo "Warn: unable to write /sys/class/rfkill/rfkill${rid}/soft" >&2
          fi
        done
      else
        echo "Info: set AUTO_UNBLOCK_RFKILL=1 to unblock soft-blocked rfkill devices"
      fi
    elif [ "$sys_hard" -eq 0 ]; then
      echo "OK: /sys/class/rfkill shows wlan unblocked for $HOSTAPD_IFACE"
    fi
  fi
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

echo "--- DNSMASQ Interface IPv4 & Subnet Check ---"
dcfg="/root/nh_configs/dnsmasq-dhcpd.conf"
ipv4_cidrs=""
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

echo "--- IPv4 Forwarding & NAT MASQUERADE Checks ---"
ip_fwd="$initial_ip_fwd"

if [ "$ip_fwd" = "1" ]; then
  echo "OK: net.ipv4.ip_forward is enabled (1)"
elif [ "$ip_fwd" = "0" ]; then
  if [ "$AUTO_ENABLE_IP_FORWARD" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
      echo "Enabled net.ipv4.ip_forward=1 via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '1\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Enabled net.ipv4.ip_forward=1 via /proc/sys"
    else
      echo "Warn: failed to enable net.ipv4.ip_forward" >&2
    fi
  else
    echo "Warn: net.ipv4.ip_forward is disabled (0; set AUTO_ENABLE_IP_FORWARD=1 to enable)" >&2
  fi
else
  echo "Warn: unable to read net.ipv4.ip_forward" >&2
fi

src_subnet=""
if [ -n "$ipv4_cidrs" ] && command -v ip >/dev/null 2>&1; then
  first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
  src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
  if [ -z "$src_subnet" ]; then
    src_subnet="$first_cidr"
  fi
fi

if command -v iptables >/dev/null 2>&1; then
  if [ -n "$src_subnet" ]; then
    nat_args=(-t nat -C POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
  else
    nat_args=(-t nat -C POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-o $resolved_uplink -j MASQUERADE"
  fi

  if iptables "${nat_args[@]}" >/dev/null 2>&1; then
    echo "OK: iptables NAT rule present ($nat_desc)"
  else
    if [ "$AUTO_ENABLE_NAT" = "1" ]; then
      if iptables "${add_args[@]}" >/dev/null 2>&1; then
        echo "Added iptables NAT rule ($nat_desc)"
      else
        echo "Warn: failed to add iptables NAT rule ($nat_desc)" >&2
      fi
    else
      echo "Warn: iptables NAT rule missing ($nat_desc; set AUTO_ENABLE_NAT=1 to add)" >&2
    fi
  fi
else
  echo "Warn: iptables not found; skipping NAT MASQUERADE check" >&2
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
UPLINK_IFACE="${UPLINK_IFACE:-}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
AUTO_ASSIGN_IPV4="${AUTO_ASSIGN_IPV4:-0}"
AUTO_ENABLE_IP_FORWARD="${AUTO_ENABLE_IP_FORWARD:-0}"
AUTO_ENABLE_NAT="${AUTO_ENABLE_NAT:-0}"
CLEANUP="${CLEANUP:-0}"
EXPECTED_IPV4_CIDR="${EXPECTED_IPV4_CIDR:-}"
FALLBACK_IPV4_CIDR="${FALLBACK_IPV4_CIDR:-192.168.50.1/24}"
RESTORE_IP_FORWARD="${RESTORE_IP_FORWARD:-}"

initial_ip_fwd="unknown"
if [ -r /proc/sys/net/ipv4/ip_forward ]; then
  initial_ip_fwd="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "unknown")"
elif command -v sysctl >/dev/null 2>&1; then
  initial_ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "unknown")"
fi

resolved_uplink="$UPLINK_IFACE"
if [ -z "$resolved_uplink" ] && command -v ip >/dev/null 2>&1; then
  resolved_uplink="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -n "$resolved_uplink" ] || resolved_uplink="$DNSMASQ_IFACE"

if [ "$CLEANUP" = "1" ]; then
  echo "--- CLEANUP Mode ---"

  target_cidrs=""
  if [ -n "$EXPECTED_IPV4_CIDR" ]; then
    target_cidrs="$EXPECTED_IPV4_CIDR"
  elif command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    target_cidrs="$(ip -4 -o addr show dev "$DNSMASQ_IFACE" 2>/dev/null | awk '{print $4}')"
  fi

  src_subnet=""
  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1; then
    first_cidr="$(printf '%s\n' "$target_cidrs" | head -n1)"
    src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
    [ -n "$src_subnet" ] || src_subnet="$first_cidr"
  fi

  if command -v iptables >/dev/null 2>&1; then
    if [ -n "$src_subnet" ]; then
      del_args=(-t nat -D POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
    else
      del_args=(-t nat -D POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
      nat_desc="-o $resolved_uplink -j MASQUERADE"
    fi
    if iptables "${del_args[@]}" >/dev/null 2>&1; then
      echo "Removed iptables NAT rule ($nat_desc)"
    else
      echo "Skip: iptables NAT rule not present ($nat_desc)"
    fi
  else
    echo "Warn: iptables not found; skipping NAT cleanup" >&2
  fi

  if [ -n "$target_cidrs" ] && command -v ip >/dev/null 2>&1 && [ -e "/sys/class/net/$DNSMASQ_IFACE" ]; then
    for cidr in $target_cidrs; do
      if ip addr del "$cidr" dev "$DNSMASQ_IFACE" 2>/dev/null; then
        echo "Removed IPv4 $cidr from $DNSMASQ_IFACE"
      else
        echo "Skip: IPv4 $cidr not present or failed to remove on $DNSMASQ_IFACE"
      fi
    done
  fi

  restore_val="${RESTORE_IP_FORWARD:-$initial_ip_fwd}"
  if [ "$restore_val" = "0" ] || [ "$restore_val" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w "net.ipv4.ip_forward=$restore_val" >/dev/null 2>&1; then
      echo "Restored net.ipv4.ip_forward=$restore_val via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '%s\n' "$restore_val" > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Restored net.ipv4.ip_forward=$restore_val via /proc/sys"
    else
      echo "Warn: failed to restore net.ipv4.ip_forward=$restore_val" >&2
    fi
  else
    echo "Skip: no valid net.ipv4.ip_forward restore value (initial=$initial_ip_fwd)"
  fi

  exit 0
fi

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
ipv4_cidrs=""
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

echo "--- IPv4 Forwarding & NAT MASQUERADE Checks ---"
ip_fwd="$initial_ip_fwd"

if [ "$ip_fwd" = "1" ]; then
  echo "OK: net.ipv4.ip_forward is enabled (1)"
elif [ "$ip_fwd" = "0" ]; then
  if [ "$AUTO_ENABLE_IP_FORWARD" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
      echo "Enabled net.ipv4.ip_forward=1 via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '1\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Enabled net.ipv4.ip_forward=1 via /proc/sys"
    else
      echo "Warn: failed to enable net.ipv4.ip_forward" >&2
    fi
  else
    echo "Warn: net.ipv4.ip_forward is disabled (0; set AUTO_ENABLE_IP_FORWARD=1 to enable)" >&2
  fi
else
  echo "Warn: unable to read net.ipv4.ip_forward" >&2
fi

src_subnet=""
if [ -n "$ipv4_cidrs" ] && command -v ip >/dev/null 2>&1; then
  first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
  src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
  if [ -z "$src_subnet" ]; then
    src_subnet="$first_cidr"
  fi
fi

if command -v iptables >/dev/null 2>&1; then
  if [ -n "$src_subnet" ]; then
    nat_args=(-t nat -C POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
  else
    nat_args=(-t nat -C POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-o $resolved_uplink -j MASQUERADE"
  fi

  if iptables "${nat_args[@]}" >/dev/null 2>&1; then
    echo "OK: iptables NAT rule present ($nat_desc)"
  else
    if [ "$AUTO_ENABLE_NAT" = "1" ]; then
      if iptables "${add_args[@]}" >/dev/null 2>&1; then
        echo "Added iptables NAT rule ($nat_desc)"
      else
        echo "Warn: failed to add iptables NAT rule ($nat_desc)" >&2
      fi
    else
      echo "Warn: iptables NAT rule missing ($nat_desc; set AUTO_ENABLE_NAT=1 to add)" >&2
    fi
  fi
else
  echo "Warn: iptables not found; skipping NAT MASQUERADE check" >&2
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
UPLINK_IFACE="${UPLINK_IFACE:-}"
AUTO_BRING_UP="${AUTO_BRING_UP:-1}"
AUTO_ASSIGN_IPV4="${AUTO_ASSIGN_IPV4:-0}"
AUTO_ENABLE_IP_FORWARD="${AUTO_ENABLE_IP_FORWARD:-0}"
AUTO_ENABLE_NAT="${AUTO_ENABLE_NAT:-0}"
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
ipv4_cidrs=""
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

echo "--- IPv4 Forwarding & NAT MASQUERADE Checks ---"
ip_fwd="unknown"
if [ -r /proc/sys/net/ipv4/ip_forward ]; then
  ip_fwd="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "unknown")"
elif command -v sysctl >/dev/null 2>&1; then
  ip_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "unknown")"
fi

if [ "$ip_fwd" = "1" ]; then
  echo "OK: net.ipv4.ip_forward is enabled (1)"
elif [ "$ip_fwd" = "0" ]; then
  if [ "$AUTO_ENABLE_IP_FORWARD" = "1" ]; then
    if command -v sysctl >/dev/null 2>&1 && sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1; then
      echo "Enabled net.ipv4.ip_forward=1 via sysctl"
    elif [ -w /proc/sys/net/ipv4/ip_forward ] && printf '1\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null; then
      echo "Enabled net.ipv4.ip_forward=1 via /proc/sys"
    else
      echo "Warn: failed to enable net.ipv4.ip_forward" >&2
    fi
  else
    echo "Warn: net.ipv4.ip_forward is disabled (0; set AUTO_ENABLE_IP_FORWARD=1 to enable)" >&2
  fi
else
  echo "Warn: unable to read net.ipv4.ip_forward" >&2
fi

resolved_uplink="$UPLINK_IFACE"
if [ -z "$resolved_uplink" ] && command -v ip >/dev/null 2>&1; then
  resolved_uplink="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -n "$resolved_uplink" ] || resolved_uplink="$DNSMASQ_IFACE"

src_subnet=""
if [ -n "$ipv4_cidrs" ] && command -v ip >/dev/null 2>&1; then
  first_cidr="$(printf '%s\n' "$ipv4_cidrs" | head -n1)"
  src_subnet="$(ip -4 route show dev "$DNSMASQ_IFACE" 2>/dev/null | awk -v cidr="$first_cidr" '$1 ~ /\// {print $1; exit}')"
  if [ -z "$src_subnet" ]; then
    src_subnet="$first_cidr"
  fi
fi

if command -v iptables >/dev/null 2>&1; then
  if [ -n "$src_subnet" ]; then
    nat_args=(-t nat -C POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -s "$src_subnet" -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-s $src_subnet -o $resolved_uplink -j MASQUERADE"
  else
    nat_args=(-t nat -C POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    add_args=(-t nat -A POSTROUTING -o "$resolved_uplink" -j MASQUERADE)
    nat_desc="-o $resolved_uplink -j MASQUERADE"
  fi

  if iptables "${nat_args[@]}" >/dev/null 2>&1; then
    echo "OK: iptables NAT rule present ($nat_desc)"
  else
    if [ "$AUTO_ENABLE_NAT" = "1" ]; then
      if iptables "${add_args[@]}" >/dev/null 2>&1; then
        echo "Added iptables NAT rule ($nat_desc)"
      else
        echo "Warn: failed to add iptables NAT rule ($nat_desc)" >&2
      fi
    else
      echo "Warn: iptables NAT rule missing ($nat_desc; set AUTO_ENABLE_NAT=1 to add)" >&2
    fi
  fi
else
  echo "Warn: iptables not found; skipping NAT MASQUERADE check" >&2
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

