#!/bin/bash
# install.sh — interactive installer for muse-patrol (forced-command SSH patrol).
#
# What it does, step by step, asking before every change:
#   1. Environment report (privileges, sshd AllowUsers, account, fail2ban)
#   2. Create dedicated unprivileged user muse-ro (no sudo, no docker group)
#   3. Download patrol script from the public repo, verify sha256, install
#      root-owned and not writable by muse-ro
#   4. Install the restricted public key (forced command, no shell/tty)
#   5. If sshd AllowUsers exists and lacks muse-ro, offer to append it
#      (backs up config first, validates with sshd -t before reload)
#   6. If fail2ban is present, offer the counts exporter + systemd timer
#   7. Self-test as muse-ro and print an acceptance checklist
#
# Usage:
#   sudo bash install.sh [--dry-run] [--yes] [--uninstall]
#     --dry-run    print the plan and every command, change nothing
#     --yes        answer yes to every prompt (still verifies checksums)
#     --uninstall  remove key line, exporter and timer (asks about account)
#
# Security notes:
#   - Review this script before running it. It needs root because it
#     creates a user and edits sshd config; the patrol itself never does.
#   - Downloads are pinned by sha256 below; a mismatch aborts the install.
#   - Nothing here grants muse-ro sudo, docker, adm, or a shell.

set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
LC_ALL=C
export LC_ALL

REPO_RAW="https://raw.githubusercontent.com/rookis1/vps-patrol/main"
PATROL_SHA256="8b422f82274fea9dc039856f22465f8ad6120c96eb6a4c0f12f16aad4585ac4f"
EXPORTER_SHA256="fe145b93c028e4dda850c4bb091c208d1e2c41c1f3a0c1ea35cafc7fe956478f"
SERVICE_SHA256="ed39099d925221192837b2113c34f7eaa5de2d9b0ef9f56fb7b866ae3b21cd1a"
TIMER_SHA256="7d0c1dbfc6c12371b804628da443e10a250f0e8188cd110c4e6bf016b6fcd9cc"
PATROL_USER="muse-ro"
PATROL_BIN="/usr/local/bin/muse-patrol.sh"
EXPORTER_BIN="/usr/local/bin/fail2ban-export.sh"
RESTRICTED_KEY='restrict,command="/usr/local/bin/muse-patrol.sh" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ/z7Xw82v7l2yZKmUUToZmORpCT41UqGWDNG1A3j97X hatch'

DRY_RUN=0
ASSUME_YES=0
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --yes|-y)    ASSUME_YES=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "unknown option: $arg (try --help)" >&2; exit 2 ;;
  esac
done

LOG_FILE="/var/log/muse-patrol-install.log"
if [ "$DRY_RUN" -eq 1 ] || [ ! -w "$(dirname "$LOG_FILE")" ]; then
  LOG_FILE="/tmp/muse-patrol-install.log"
fi

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE" 2>/dev/null || true; }
say() { echo "$*"; log "$*"; }
die() { say "ERROR: $*"; exit 1; }
# run a command as the patrol user without depending on sudo being installed
as_patrol() {
  if command -v runuser >/dev/null 2>&1; then
    runuser -u "$PATROL_USER" -- "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo -u "$PATROL_USER" "$@"
  else
    return 127
  fi
}

patrol_runner_ok() {
  command -v runuser >/dev/null 2>&1 || command -v sudo >/dev/null 2>&1
}

# Prints the effective AllowUsers line (possibly empty). Returns non-zero
# when sshd -T itself fails, so callers must not mistake "could not check"
# for "no whitelist".
sshd_allowusers() {
  out="$(sshd -T -C "user=$PATROL_USER,host=localhost,addr=127.0.0.1" 2>/dev/null)" || return 1
  printf '%s\n' "$out" | grep -i '^allowusers' || true
}

# ask "question" -> 0 yes, 1 no. q aborts the whole installer.
ask() {
  if [ "$ASSUME_YES" -eq 1 ]; then say "  [auto-yes] $1"; return 0; fi
  while true; do
    printf "  %s [y/n/q] " "$1"
    read -r ans </dev/tty || ans="q"
    case "$ans" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO)   return 1 ;;
      q|Q) say "Aborted by user. Nothing further was changed."; exit 0 ;;
      *) echo "  please answer y, n, or q" ;;
    esac
  done
}

# run "description" cmd... — shows the command, asks, then executes.
# In dry-run mode it only prints.
run() {
  desc="$1"; shift
  say "  -> $desc"
  say "     \$ $*"
  if [ "$DRY_RUN" -eq 1 ]; then say "     [dry-run, skipped]"; return 0; fi
  if ask "Run this step?"; then
    log "RUN: $*"
    "$@" || die "step failed: $desc"
  else
    say "     [skipped by user]"
    return 1
  fi
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    die "please run as root (sudo bash install.sh). Current user: $(id -un)"
  fi
}

fetch_verified() {
  # fetch_verified <url> <sha256> <dest>
  url="$1"; want="$2"; dest="$3"
  say "  -> download $url"
  if [ "$DRY_RUN" -eq 1 ]; then say "     [dry-run, skipped]"; return 0; fi
  curl -fsSL "$url" -o "$dest" || die "download failed: $url"
  got="$(sha256sum "$dest" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    rm -f "$dest"
    die "sha256 mismatch for $url (got $got, want $want). Aborting; do not install."
  fi
  say "     sha256 OK"
}

env_report() {
  say ""
  say "=== Environment report ==="
  say "  host:        $(hostname 2>/dev/null || echo unknown)"
  say "  running as:  $(id -un) (uid $(id -u))"
  if id "$PATROL_USER" >/dev/null 2>&1; then
    say "  user $PATROL_USER: exists ($(id "$PATROL_USER"))"
  else
    say "  user $PATROL_USER: not present yet"
  fi
  if [ -f "$PATROL_BIN" ]; then
    ver="$(grep -m1 -o 'muse-patrol v[0-9]*' "$PATROL_BIN" 2>/dev/null || echo unknown)"
    say "  patrol script: installed ($ver)"
  else
    say "  patrol script: not installed"
  fi
  if command -v fail2ban-client >/dev/null 2>&1; then
    say "  fail2ban:    installed"
  else
    say "  fail2ban:    not installed (exporter step will be skipped)"
  fi
  if allow="$(sshd_allowusers)"; then
    if [ -n "$allow" ]; then
      say "  sshd:        $allow"
    else
      say "  sshd:        no AllowUsers whitelist"
    fi
  else
    say "  sshd:        WARNING could not run sshd -T; AllowUsers state unknown"
  fi
  command -v curl >/dev/null 2>&1 || die "curl is required but not found"
  say ""
}

step_user() {
  say "=== Step 1: dedicated user $PATROL_USER ==="
  if id "$PATROL_USER" >/dev/null 2>&1; then
    say "  already exists, keeping it. Groups: $(id -nG "$PATROL_USER")"
    case " $(id -nG "$PATROL_USER") " in
      *" sudo "*|*" docker "*|*" adm "*)
        say "  WARNING: $PATROL_USER is in a privileged group. Remove it before relying on the read-only boundary." ;;
    esac
    return 0
  fi
  run "create user (shell /bin/sh so sshd runs the forced command; no interactive shell is reachable)" \
    useradd --create-home --shell /bin/sh "$PATROL_USER" || return 0
  run "lock password to '*' (key login still works; '!' would block keys on some distros)" \
    usermod --password '*' "$PATROL_USER" || true
}

step_script() {
  say "=== Step 2: patrol script ==="
  tmp="$(mktemp /tmp/muse-patrol.XXXXXX.sh)"
  fetch_verified "$REPO_RAW/muse-patrol.sh" "$PATROL_SHA256" "$tmp"
  run "install root-owned, mode 0755" \
    install -o root -g root -m 0755 "$tmp" "$PATROL_BIN" || { rm -f "$tmp"; return 0; }
  rm -f "$tmp"
  if [ "$DRY_RUN" -eq 0 ] && id "$PATROL_USER" >/dev/null 2>&1; then
    if ! patrol_runner_ok; then
      die "cannot verify $PATROL_BIN writability: neither runuser nor sudo is available"
    fi
    as_patrol test -w "$PATROL_BIN" 2>/dev/null
    rc=$?
    if [ "$rc" -eq 0 ]; then
      die "$PATROL_BIN is writable by $PATROL_USER — boundary broken, fix ownership/permissions"
    elif [ "$rc" -ne 1 ]; then
      die "could not verify $PATROL_BIN writability as $PATROL_USER (exit $rc)"
    fi
    say "  verified: not writable by $PATROL_USER"
  fi
}

step_key() {
  say "=== Step 3: restricted public key ==="
  ssh_dir="/home/$PATROL_USER/.ssh"
  auth="$ssh_dir/authorized_keys"
  if [ "$DRY_RUN" -eq 0 ] && [ -f "$auth" ] && grep -qxF "$RESTRICTED_KEY" "$auth"; then
    say "  restricted key already present in $auth, keeping it"
    install -d -o root -g "$PATROL_USER" -m 0750 "$ssh_dir"
    chown "root:$PATROL_USER" "$auth"; chmod 0640 "$auth"
    say "  verified ownership/permissions ($ssh_dir root:$PATROL_USER 0750, authorized_keys root:$PATROL_USER 0640, not writable by $PATROL_USER)"
    return 0
  fi
  if [ "$DRY_RUN" -eq 0 ] && [ -f "$auth" ] && grep -qF 'command="/usr/local/bin/muse-patrol.sh"' "$auth"; then
    say "  NOTE: an older forced-command key line exists; writing the current"
    say "  line below will replace all forced-command patrol lines in $auth."
  fi
  run "create $ssh_dir (0750, root:$PATROL_USER so $PATROL_USER cannot rewrite its own keys)" \
    install -d -o root -g "$PATROL_USER" -m 0750 "$ssh_dir" || return 0
  say "  -> append restricted key line to $auth"
  say "     $RESTRICTED_KEY"
  if [ "$DRY_RUN" -eq 1 ]; then say "     [dry-run, skipped]"; return 0; fi
  if ask "Write this key line?"; then
    if [ -f "$auth" ]; then
      sed -i '\|command="/usr/local/bin/muse-patrol.sh"|d' "$auth"
    fi
    if [ -s "$auth" ] && [ -n "$(tail -c 1 "$auth")" ]; then printf '\n' >> "$auth"; fi
    printf '%s\n' "$RESTRICTED_KEY" >> "$auth" || die "cannot write $auth"
    chown "root:$PATROL_USER" "$auth"
    chmod 0640 "$auth"
    log "key line written to $auth"
    say "     done (0640, root:$PATROL_USER, not writable by $PATROL_USER)"
  else
    say "     [skipped by user]"
  fi
}

step_allowusers() {
  say "=== Step 4: sshd AllowUsers whitelist ==="
  if ! allow="$(sshd_allowusers)"; then
    say "  WARNING: sshd -T failed; cannot determine AllowUsers. Check manually:"
    say "    sshd -T -C user=$PATROL_USER,host=localhost,addr=127.0.0.1 | grep -i allowusers"
    return 0
  fi
  if [ -z "$allow" ]; then
    say "  no AllowUsers whitelist; nothing to do"
    return 0
  fi
  case " $allow " in
    *" $PATROL_USER "*)
      say "  $PATROL_USER already in AllowUsers; nothing to do"
      return 0 ;;
  esac
  say "  current: $allow"
  say "  $PATROL_USER is NOT whitelisted — key login would be refused."
  cfg="$(grep -RIlE '^[[:space:]]*AllowUsers' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null | head -n 1)"
  [ -n "$cfg" ] || die "AllowUsers is set but its config file was not found; add $PATROL_USER manually"
  say "  config file: $cfg"
  say "  NOTE: keep your current admin session open until you verify a new login works."
  say "  If $cfg uses Match blocks or trailing comments on AllowUsers lines,"
  say "  answer n here and add $PATROL_USER manually instead."
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  [dry-run] would back up $cfg, append $PATROL_USER to its AllowUsers line,"
    say "            run sshd -t, then systemctl reload ssh"
    return 0
  fi
  if ask "Append $PATROL_USER to AllowUsers in $cfg (with backup)?"; then
    backup="$cfg.bak.$(date '+%Y%m%d%H%M%S')"
    cp -a "$cfg" "$backup" || die "backup failed"
    say "  backup: $backup"
    sed -i -E "s/^([[:space:]]*AllowUsers[[:space:]]+.*)$/\1 $PATROL_USER/" "$cfg"
    if ! sshd -t; then
      cp -a "$backup" "$cfg"
      die "sshd -t failed; restored $cfg from backup"
    fi
    systemctl reload ssh || systemctl reload sshd || die "sshd reload failed; config is valid, reload manually"
    log "AllowUsers updated in $cfg (backup $backup)"
    say "  done. Verify: $(sshd_allowusers)"
  else
    say "  [skipped] patrol login will be refused until $PATROL_USER is whitelisted"
  fi
}

step_sshd_match() {
  say "=== Step 4b: sshd Match block (defense in depth, optional) ==="
  conf="/etc/ssh/sshd_config.d/99-muse-ro.conf"
  if [ ! -d /etc/ssh/sshd_config.d ] || ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config 2>/dev/null; then
    say "  sshd_config.d Include not found; skipping (key-level restrict still applies)"
    return 0
  fi
  say "  -> write $conf with Match User $PATROL_USER ForceCommand + forwarding/TTY off"
  if [ "$DRY_RUN" -eq 1 ]; then say "     [dry-run, skipped]"; return 0; fi
  if ! ask "Install the sshd Match block?"; then say "  [skipped by user]"; return 0; fi
  cat > "$conf" <<EOF2
Match User $PATROL_USER
    ForceCommand $PATROL_BIN
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    GatewayPorts no
    PermitTTY no
EOF2
  chmod 0644 "$conf"
  if ! sshd -t; then
    rm -f "$conf"
    die "sshd -t failed with $conf; removed it, sshd config unchanged"
  fi
  systemctl reload ssh || systemctl reload sshd || die "sshd reload failed; config is valid, reload manually"
  log "sshd Match block installed at $conf"
  say "  done. Keep your admin session open and verify a new admin login still works."
}

step_fail2ban() {
  say "=== Step 5: fail2ban counts exporter (optional) ==="
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    say "  fail2ban not installed; skipping (patrol reports fail2ban=unavailable)"
    return 0
  fi
  if [ "$DRY_RUN" -eq 0 ] && ! ask "Install the root timer that exports jail ban counts (no IPs) for the patrol?"; then
    say "  [skipped by user]"
    return 0
  fi
  tmp="$(mktemp /tmp/fail2ban-export.XXXXXX.sh)"
  fetch_verified "$REPO_RAW/fail2ban-export.sh" "$EXPORTER_SHA256" "$tmp"
  run "install exporter root-owned, mode 0755" \
    install -o root -g root -m 0755 "$tmp" "$EXPORTER_BIN" || { rm -f "$tmp"; return 0; }
  rm -f "$tmp"
  for unit in fail2ban-export.service fail2ban-export.timer; do
    utmp="$(mktemp /tmp/$unit.XXXXXX)"
    case "$unit" in
      *.service) unit_sha="$SERVICE_SHA256" ;;
      *.timer)   unit_sha="$TIMER_SHA256" ;;
    esac
    fetch_verified "$REPO_RAW/$unit" "$unit_sha" "$utmp"
    run "install /etc/systemd/system/$unit" \
      install -o root -g root -m 0644 "$utmp" "/etc/systemd/system/$unit" || true
    rm -f "$utmp"
  done
  run "reload systemd units" systemctl daemon-reload || return 0
  run "enable and start the 10-minute export timer" \
    systemctl enable --now fail2ban-export.timer || return 0
  run "run one export now" systemctl start fail2ban-export.service || return 0
  if [ "$DRY_RUN" -eq 0 ] && [ -r /var/lib/muse-patrol/fail2ban.txt ]; then
    say "  export file:"
    sed 's/^/    /' /var/lib/muse-patrol/fail2ban.txt
  fi
}

self_test() {
  say "=== Self-test ==="
  if [ "$DRY_RUN" -eq 1 ]; then say "  [dry-run, skipped]"; return 0; fi
  if ! id "$PATROL_USER" >/dev/null 2>&1; then
    say "  $PATROL_USER does not exist; self-test skipped"
    return 0
  fi
  say "  running patrol as $PATROL_USER:"
  if patrol_runner_ok; then
    patrol_out="$(as_patrol "$PATROL_BIN" 2>&1)"
    patrol_rc=$?
    printf '%s\n' "$patrol_out" | sed 's/^/    /'
    [ "$patrol_rc" -eq 0 ] || say "  WARNING: patrol exited with status $patrol_rc"
  else
    say "  WARNING: neither runuser nor sudo available; cannot run patrol as $PATROL_USER"
  fi
  say ""
  say "=== Acceptance checklist ==="
  check() { if eval "$2" >/dev/null 2>&1; then say "  [x] $1"; else say "  [ ] $1"; fi; }
  check "patrol script installed, root-owned" "[ -f $PATROL_BIN ] && [ \$(stat -c %U $PATROL_BIN) = root ]"
  if patrol_runner_ok; then
    as_patrol test -w "$PATROL_BIN" 2>/dev/null
    if [ $? -eq 1 ]; then say "  [x] script not writable by $PATROL_USER"; else say "  [ ] script not writable by $PATROL_USER"; fi
  else
    say "  [ ] script not writable by $PATROL_USER (unverified: no runuser/sudo)"
  fi
  if grep -qxF "$RESTRICTED_KEY" "/home/$PATROL_USER/.ssh/authorized_keys" 2>/dev/null; then
    say "  [x] restricted key present (exact current key)"
  else
    say "  [ ] restricted key present (exact current key)"
  fi
  if patrol_runner_ok; then
    as_patrol test -w "/home/$PATROL_USER/.ssh/authorized_keys" 2>/dev/null
    if [ $? -eq 1 ]; then say "  [x] authorized_keys not writable by $PATROL_USER"; else say "  [ ] authorized_keys not writable by $PATROL_USER"; fi
  else
    say "  [ ] authorized_keys not writable by $PATROL_USER (unverified: no runuser/sudo)"
  fi
  check "$PATROL_USER has no sudo/docker/adm group" "! id -nG $PATROL_USER | grep -Eq '(^| )(sudo|docker|adm)( |$)'"
  if ! allow="$(sshd_allowusers)"; then
    say "  [ ] AllowUsers state (unverified: sshd -T failed)"
  elif [ -z "$allow" ]; then
    say "  [x] no AllowUsers whitelist blocking $PATROL_USER"
  else
    case " $allow " in
      *" $PATROL_USER "*) say "  [x] $PATROL_USER in AllowUsers" ;;
      *) say "  [ ] $PATROL_USER in AllowUsers  <-- login will be refused" ;;
    esac
  fi
  if command -v fail2ban-client >/dev/null 2>&1; then
    check "fail2ban export file present" "[ -r /var/lib/muse-patrol/fail2ban.txt ]"
    check "fail2ban-export.timer active" "systemctl is-active --quiet fail2ban-export.timer"
  fi
  say ""
  say "Remote acceptance (from the patrol side): ssh $PATROL_USER@<host> id"
  say "must return patrol output, not uid information."
}

do_uninstall() {
  say "=== Uninstall ==="
  auth="/home/$PATROL_USER/.ssh/authorized_keys"
  if [ -f "$auth" ] && grep -qF 'command="/usr/local/bin/muse-patrol.sh"' "$auth"; then
    if [ "$DRY_RUN" -eq 1 ]; then
      say "  [dry-run] would remove the restricted key line from $auth"
    elif ask "Remove the restricted key line from $auth? (access stops immediately)"; then
      sed -i '\|command="/usr/local/bin/muse-patrol.sh"|d' "$auth"
      log "key line removed from $auth"
      say "  key removed"
    fi
  else
    say "  no restricted key line found"
  fi
  if systemctl list-unit-files fail2ban-export.timer >/dev/null 2>&1; then
    run "disable fail2ban-export.timer" systemctl disable --now fail2ban-export.timer || true
    run "remove exporter units and script" \
      rm -f /etc/systemd/system/fail2ban-export.service /etc/systemd/system/fail2ban-export.timer "$EXPORTER_BIN" || true
    run "reload systemd units" systemctl daemon-reload || true
    run "remove exported counts" rm -rf /var/lib/muse-patrol || true
  fi
  if [ -f /etc/ssh/sshd_config.d/99-muse-ro.conf ]; then
    run "remove sshd Match block and reload sshd" bash -c 'rm -f /etc/ssh/sshd_config.d/99-muse-ro.conf && sshd -t && (systemctl reload ssh || systemctl reload sshd)' || true
  fi
  if ask "Also remove $PATROL_BIN?"; then
    run "remove patrol script" rm -f "$PATROL_BIN" || true
  fi
  if [ "$ASSUME_YES" -eq 1 ]; then
    say "  keeping user $PATROL_USER (--yes never auto-deletes the account; rerun interactively to remove it)"
  elif id "$PATROL_USER" >/dev/null 2>&1 && ask "Also delete user $PATROL_USER and its home directory?"; then
    run "delete user $PATROL_USER" userdel --remove "$PATROL_USER" || true
  fi
  say "Uninstall finished. Log: $LOG_FILE"
}

main() {
  say "muse-patrol interactive installer"
  [ "$DRY_RUN" -eq 1 ] && say "(dry-run: nothing will be changed)"
  log "installer started (dry_run=$DRY_RUN yes=$ASSUME_YES uninstall=$UNINSTALL)"
  if [ "$DRY_RUN" -eq 0 ]; then require_root; fi
  env_report
  if [ "$UNINSTALL" -eq 1 ]; then
    do_uninstall
    exit 0
  fi
  step_user
  step_script
  step_key
  step_allowusers
  step_sshd_match
  step_fail2ban
  self_test
  say ""
  say "Done. Log: $LOG_FILE"
  log "installer finished"
}

main
