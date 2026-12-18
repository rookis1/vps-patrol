#!/bin/sh
# fail2ban-export.sh — run as root via systemd timer (see install doc).
# Writes jail ban/failure COUNTS only (never banned IP addresses) to a
# summary file readable only by root and muse-ro (0640) that the unprivileged patrol script reads.
# This keeps muse-ro at zero extra privilege: no sudo, no adm group,
# no access to the fail2ban socket or logs.

set -euf
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
LC_ALL=C
export LC_ALL

OUT_DIR=/var/lib/muse-patrol
OUT_FILE="$OUT_DIR/fail2ban.txt"
TMP_FILE="$OUT_DIR/.fail2ban.txt.tmp"

mkdir -p "$OUT_DIR"
chown root:muse-ro "$OUT_DIR" 2>/dev/null || true
chmod 0750 "$OUT_DIR"

{
  echo "fail2ban_exported_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  jails=$(fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' ')
  if [ -z "$jails" ]; then
    echo "fail2ban_jails=none"
  else
    for jail in $jails; do
      fail2ban-client status "$jail" 2>/dev/null | awk -v jail="$jail" '
        /Currently failed:/ { failed_now = $NF }
        /Total failed:/     { failed_total = $NF }
        /Currently banned:/ { banned_now = $NF }
        /Total banned:/     { banned_total = $NF }
        END {
          printf "jail=%s banned_now=%s banned_total=%s failed_now=%s failed_total=%s\n", \
            jail, banned_now, banned_total, failed_now, failed_total
        }'
    done
  fi
} > "$TMP_FILE"

chown root:muse-ro "$TMP_FILE" 2>/dev/null || true
chmod 0640 "$TMP_FILE"
mv "$TMP_FILE" "$OUT_FILE"
