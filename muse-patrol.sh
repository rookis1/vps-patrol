#!/bin/sh
# muse-patrol.sh v2 — read-only VPS health snapshot for forced-command SSH.
#
# Security contract (review before installing):
# - No writes, no network calls, no sudo, no package/service changes.
# - No IP addresses, credentials, environment variables, or process arguments.
# - Intended to run as a dedicated unprivileged user (e.g. muse-ro, no sudo,
#   no docker group) via an authorized_keys command="..." restriction.
# - The script file itself must be owned by root and not writable by that
#   user; otherwise the forced-command boundary is meaningless.

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
LC_ALL=C
export LC_ALL

echo "=== muse-patrol v2 ==="
echo "time_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
echo "hostname=$(hostname 2>/dev/null)"

# Uptime and load
if [ -r /proc/uptime ]; then
  awk '{printf "uptime_seconds=%d\n", $1}' /proc/uptime
fi
if [ -r /proc/loadavg ]; then
  awk '{printf "load_1m=%s load_5m=%s load_15m=%s\n", $1, $2, $3}' /proc/loadavg
fi
echo "cpu_count=$(nproc 2>/dev/null || echo unknown)"

# Memory and swap (from /proc/meminfo, values in kB)
if [ -r /proc/meminfo ]; then
  awk '
    /^MemTotal:/     { total = $2 }
    /^MemAvailable:/ { avail = $2 }
    /^SwapTotal:/    { swap_total = $2 }
    /^SwapFree:/     { swap_free = $2 }
    END {
      if (total > 0) {
        printf "mem_total_mb=%d mem_available_mb=%d mem_used_pct=%.1f\n", \
          total/1024, avail/1024, (total-avail)*100/total
      }
      if (swap_total > 0) {
        printf "swap_total_mb=%d swap_used_pct=%.1f\n", \
          swap_total/1024, (swap_total-swap_free)*100/swap_total
      } else {
        print "swap_total_mb=0"
      }
    }' /proc/meminfo
fi

# Disk space and inodes for real filesystems (mount point, %, free GB)
echo "--- disk ---"
df -P -k -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | \
  awk 'NR > 1 {printf "mount=%s used_pct=%s avail_gb=%.1f\n", $6, $5, $4/1048576}'
df -P -i -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | \
  awk 'NR > 1 {printf "inode_mount=%s inode_used_pct=%s\n", $6, $5}'

# Failed systemd units (names only). Covers services that have died;
# intentionally does not read journals or logs.
echo "--- failed_units ---"
if command -v systemctl >/dev/null 2>&1; then
  failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
  if [ -n "$failed" ]; then
    echo "$failed" | while IFS= read -r unit; do echo "failed_unit=$unit"; done
  else
    echo "failed_unit=none"
  fi
else
  echo "failed_unit=unavailable_no_systemctl"
fi

# Listening TCP ports (port numbers only, no bind addresses).
# Remove this section before installing if you do not want port numbers reported.
echo "--- listening_tcp_ports ---"
if command -v ss >/dev/null 2>&1; then
  ports=$(ss -H -tln 2>/dev/null | awk '{n = split($4, a, ":"); print a[n]}' | sort -n -u | tr '\n' ' ')
  echo "ports=${ports:-none}"
else
  echo "ports=unavailable_no_ss"
fi

# Top processes by CPU (command name only, never arguments)
echo "--- top_processes ---"
ps -eo comm=,%cpu=,%mem= --sort=-%cpu 2>/dev/null | head -n 5 | \
  awk '{printf "proc=%s cpu_pct=%s mem_pct=%s\n", $1, $2, $3}'

# Reboot required (Debian/Ubuntu marker), pending package updates (count
# only, no network: reads the local apt cache), NTP sync state.
echo "--- maintenance ---"
if [ -e /var/run/reboot-required ]; then
  echo "reboot_required=yes"
else
  echo "reboot_required=no"
fi
if command -v apt >/dev/null 2>&1; then
  upgradable=$(apt list --upgradable 2>/dev/null | grep -c '/')
  echo "packages_upgradable=${upgradable:-unknown}"
else
  echo "packages_upgradable=unavailable_no_apt"
fi
if command -v timedatectl >/dev/null 2>&1; then
  echo "ntp_synchronized=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
else
  echo "ntp_synchronized=unavailable_no_timedatectl"
fi

# fail2ban summary exported by a root timer (counts only, no banned IPs).
# Absent file = fail2ban not installed or exporter not set up on this host.
echo "--- fail2ban ---"
if [ -r /var/lib/muse-patrol/fail2ban.txt ]; then
  cat /var/lib/muse-patrol/fail2ban.txt
else
  echo "fail2ban=unavailable"
fi

echo "=== end ==="
