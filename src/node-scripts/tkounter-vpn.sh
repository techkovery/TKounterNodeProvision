#!/bin/sh
# Configures the GL.iNet built-in Tailscale to join the TKounter VPN (Headscale).
#
#   tkounter-vpn.sh check  [--login-server URL] [--magic-dns-domain DOMAIN]
#   tkounter-vpn.sh apply  --login-server URL --magic-dns-domain DOMAIN [--auth-key-file FILE]
#   tkounter-vpn.sh revert
#   tkounter-vpn.sh status [--login-server URL]
#
# /usr/bin/gl_tailscale is patched by compatibility of the two places we change
# (not by firmware version or checksum): the single `tailscale up` line gets
# --accept-routes=false and our --login-server, and modify_dns_resolv() returns
# early so GL.iNet stops writing MagicDNS entries into dnsmasq. Anything else in
# the script may change between firmware versions.
#
# `apply` is idempotent and all-or-nothing: on any failure every file it touched
# is restored and the node is left as it was. Machine-readable KEY=VALUE lines go
# to stdout, progress to stderr. Exit codes: 0 ok, 1 error, 2 incompatible node.

GL_SCRIPT=/usr/bin/gl_tailscale
TAILSCALE=/usr/sbin/tailscale
BACKUP_DIR=/etc/tkounter/backup
ROLLBACK_DIR=/tmp/tkounter-vpn-rollback
LOCK_DIR=/tmp/tkounter-vpn.lock
SYSUPGRADE_CONF=/etc/sysupgrade.conf
DNS_MARKER='    return 0 # TKounter: disable GL.iNet MagicDNS configuration'

ACTION="$1"
[ $# -gt 0 ] && shift
LOGIN_SERVER=""
MAGIC_DNS_DOMAIN=""
AUTH_KEY_FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --login-server) LOGIN_SERVER="$2"; shift 2 ;;
    --magic-dns-domain) MAGIC_DNS_DOMAIN="$2"; shift 2 ;;
    --auth-key-file) AUTH_KEY_FILE="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

log() { echo "[tkounter-vpn] $*" >&2; }

validate_args() {
  if [ -n "$LOGIN_SERVER" ]; then
    echo "$LOGIN_SERVER" | grep -qE '^https://[A-Za-z0-9.-]+(:[0-9]+)?$' || { log "Invalid --login-server"; exit 1; }
  fi
  if [ -n "$MAGIC_DNS_DOMAIN" ]; then
    echo "$MAGIC_DNS_DOMAIN" | grep -qE '^[a-z0-9.-]+$' || { log "Invalid --magic-dns-domain"; exit 1; }
  fi
}

# Prints UP_LINES, PATCH_UP (original|patched|patched_other|incompatible) and
# PATCH_DNS (original|patched|incompatible) for the given gl_tailscale file.
analyze_gl_script() {
  awk -v ls="$LOGIN_SERVER" -v marker="$DNS_MARKER" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    { lines[NR] = $0 }
    /^[ \t]*#/ { next }
    index($0, "/usr/sbin/tailscale up") { up++; upline = $0 }
    /^modify_dns_resolv\(\)[ \t]*$/ { fn++; fnline = NR }
    END {
      if (up != 1 || index(upline, " --reset ") == 0 || index(upline, "$param") == 0 || index(upline, "--accept-dns=false") == 0) ust = "incompatible"
      else if (ls != "" && index(upline, "--accept-routes=false --login-server=" ls " ")) ust = "patched"
      else if (upline ~ /--accept-routes=false --login-server=[^ ]+ /) ust = "patched_other"
      else if (index(upline, " --accept-routes ") && index(upline, "--login-server") == 0) ust = "original"
      else ust = "incompatible"

      if (fn != 1 || trim(lines[fnline + 1]) != "{") dst = "incompatible"
      else if (trim(lines[fnline + 2]) == trim(marker)) dst = "patched"
      else dst = "original"

      print "UP_LINES=" (up + 0)
      print "PATCH_UP=" ust
      print "PATCH_DNS=" dst
    }' "$1"
}

patch_gl_script() {
  awk -v ls="$LOGIN_SERVER" -v marker="$DNS_MARKER" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    {
      line = $0
      if (line !~ /^[ \t]*#/ && index(line, "/usr/sbin/tailscale up")) {
        if (line ~ /--accept-routes=false --login-server=[^ ]+ /)
          sub(/--accept-routes=false --login-server=[^ ]+ /, "--accept-routes=false --login-server=" ls " ", line)
        else
          sub(/ --accept-routes /, " --accept-routes=false --login-server=" ls " ", line)
      }
      if (state == 2) {
        if (trim(line) != trim(marker)) print marker
        state = 0
      }
      print line
      if (state == 1) state = 2
      if (line ~ /^modify_dns_resolv\(\)[ \t]*$/) state = 1
    }' "$1"
}

unpatch_gl_script() {
  awk -v marker="$DNS_MARKER" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    {
      line = $0
      if (line !~ /^[ \t]*#/ && index(line, "/usr/sbin/tailscale up"))
        sub(/--accept-routes=false --login-server=[^ ]+ /, "--accept-routes ", line)
      if (trim(line) == trim(marker)) next
      print line
    }' "$1"
}

install_gl_script() {
  cp "$1" "$GL_SCRIPT.tkounter-new" && chmod 755 "$GL_SCRIPT.tkounter-new" && mv -f "$GL_SCRIPT.tkounter-new" "$GL_SCRIPT"
}

field() { echo "$1" | sed -n "s/^$2=//p"; }

ts_backend_state() { "$TAILSCALE" status --json --peers=false 2>/dev/null | jsonfilter -e '@.BackendState' 2>/dev/null; }
ts_node_id() { "$TAILSCALE" status --json --peers=false 2>/dev/null | jsonfilter -e '@.Self.ID' 2>/dev/null; }
ts_control_url() { "$TAILSCALE" debug prefs 2>/dev/null | jsonfilter -e '@.ControlURL' 2>/dev/null; }
ts_ipv4() { "$TAILSCALE" ip -4 2>/dev/null | head -n1; }

is_registered_here() {
  [ "$(ts_backend_state)" = "Running" ] && [ "$(ts_control_url)" = "$LOGIN_SERVER" ]
}

wait_registered() {
  i=0
  while [ $i -lt "$1" ]; do
    is_registered_here && return 0
    sleep 2
    i=$((i + 2))
  done
  return 1
}

# Prints CHECK=ok or CHECK=incompatible with the reasons; never modifies anything.
run_check() {
  reasons=""
  [ -x "$TAILSCALE" ] || reasons="$reasons tailscale_missing"
  [ -f /etc/config/tailscale ] || reasons="$reasons tailscale_uci_missing"
  [ -x /etc/init.d/tailscale ] || reasons="$reasons tailscale_init_missing"
  command -v jsonfilter >/dev/null 2>&1 || reasons="$reasons jsonfilter_missing"
  [ "$(uci -q get glconfig.general.mode)" = "router" ] || reasons="$reasons not_router_mode"
  [ -z "$(uci -q get tailscale.settings.exit_node_ip)" ] || reasons="$reasons exit_node_configured"

  if [ -f "$GL_SCRIPT" ]; then
    analysis=$(analyze_gl_script "$GL_SCRIPT")
    echo "$analysis"
    [ "$(field "$analysis" PATCH_UP)" = "incompatible" ] && reasons="$reasons gl_tailscale_up_line"
    [ "$(field "$analysis" PATCH_DNS)" = "incompatible" ] && reasons="$reasons gl_tailscale_modify_dns_resolv"
  else
    reasons="$reasons gl_tailscale_missing"
  fi

  echo "FIRMWARE=$(cat /etc/glversion 2>/dev/null)"
  echo "GL_SHA256=$(sha256sum "$GL_SCRIPT" 2>/dev/null | cut -d' ' -f1)"
  if [ -n "$reasons" ]; then
    echo "CHECK=incompatible"
    echo "REASONS=${reasons# }"
    return 2
  fi
  echo "CHECK=ok"
  return 0
}

ROLLBACK_READY=0
REGISTERED_BEFORE=0
REGISTERED_NOW=0

rollback() {
  [ "$ROLLBACK_READY" = "1" ] || return 0
  log "Rolling back changes..."
  cp "$ROLLBACK_DIR/gl_tailscale" "$GL_SCRIPT"
  cp "$ROLLBACK_DIR/tailscale" /etc/config/tailscale
  cp "$ROLLBACK_DIR/dhcp" /etc/config/dhcp
  cp "$ROLLBACK_DIR/dnsmasq.conf" /etc/dnsmasq.conf
  if [ "$REGISTERED_BEFORE" = "0" ] && [ "$REGISTERED_NOW" = "1" ]; then
    "$TAILSCALE" logout >/dev/null 2>&1
  fi
  /etc/init.d/dnsmasq restart >/dev/null 2>&1
  "$GL_SCRIPT" restart >/dev/null 2>&1
  log "Rollback done"
}

fail() {
  log "ERROR: $*"
  rollback
  echo "RESULT=error"
  echo "ERROR=$*"
  exit 1
}

cleanup() {
  [ -n "$AUTH_KEY_FILE" ] && rm -f "$AUTH_KEY_FILE"
  rm -rf "$ROLLBACK_DIR" "$LOCK_DIR"
}

# Removes only our MagicDNS entries (the ones GL.iNet kept appending); the LAN
# domain and any other dnsmasq setting are preserved.
clean_dns() {
  changed=0
  line="server=/$MAGIC_DNS_DOMAIN/100.100.100.100"
  if grep -qxF "$line" /etc/dnsmasq.conf 2>/dev/null; then
    grep -vxF "$line" /etc/dnsmasq.conf > /tmp/tkounter-dnsmasq.conf
    cat /tmp/tkounter-dnsmasq.conf > /etc/dnsmasq.conf && rm -f /tmp/tkounter-dnsmasq.conf
    changed=1
  fi

  domain=$(uci -q get dhcp.@dnsmasq[0].domain)
  clean=$(for d in $domain; do [ "$d" = "$MAGIC_DNS_DOMAIN" ] || echo "$d"; done | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ $//')
  if [ "$clean" != "$domain" ]; then
    [ -n "$clean" ] || return 1
    uci set dhcp.@dnsmasq[0].domain="$clean" && uci commit dhcp || return 1
    changed=1
  fi

  [ "$changed" = "1" ] && { log "Removed stale MagicDNS entries from dnsmasq"; /etc/init.d/dnsmasq restart >/dev/null 2>&1; }
  return 0
}

configure_tailscale_uci() {
  uci set tailscale.settings.enabled='1' &&
    uci set tailscale.settings.lan_enabled='0' &&
    uci set tailscale.settings.wan_enabled='0' &&
    uci commit tailscale
}

run_apply() {
  validate_args
  [ -n "$LOGIN_SERVER" ] || { log "--login-server is required"; exit 1; }
  [ -n "$MAGIC_DNS_DOMAIN" ] || { log "--magic-dns-domain is required"; exit 1; }
  mkdir "$LOCK_DIR" 2>/dev/null || { log "Another tkounter-vpn.sh is running"; exit 1; }
  trap cleanup EXIT

  check_out=$(run_check)
  check_rc=$?
  echo "$check_out"
  [ $check_rc -eq 0 ] || { echo "RESULT=incompatible"; exit 2; }

  [ -z "$(uci changes tailscale)" ] && [ -z "$(uci changes dhcp)" ] ||
    { echo "RESULT=error"; echo "ERROR=pending uncommitted UCI changes in tailscale/dhcp"; exit 1; }

  is_registered_here && REGISTERED_BEFORE=1

  rm -rf "$ROLLBACK_DIR" && mkdir -p "$ROLLBACK_DIR" || { echo "RESULT=error"; exit 1; }
  cp "$GL_SCRIPT" "$ROLLBACK_DIR/gl_tailscale" &&
    cp /etc/config/tailscale "$ROLLBACK_DIR/tailscale" &&
    cp /etc/config/dhcp "$ROLLBACK_DIR/dhcp" &&
    cp /etc/dnsmasq.conf "$ROLLBACK_DIR/dnsmasq.conf" ||
    { echo "RESULT=error"; echo "ERROR=could not snapshot current configuration"; exit 1; }
  ROLLBACK_READY=1

  up_state=$(field "$check_out" PATCH_UP)
  dns_state=$(field "$check_out" PATCH_DNS)
  firmware=$(cat /etc/glversion 2>/dev/null)

  # Pristine copy of the firmware script, never overwritten with a patched one;
  # renewed when the firmware version changes.
  if [ "$up_state" = "original" ] && [ "$dns_state" = "original" ] &&
     [ "$(cat "$BACKUP_DIR/gl_tailscale.firmware" 2>/dev/null)" != "$firmware" ]; then
    mkdir -p "$BACKUP_DIR" &&
      cp "$GL_SCRIPT" "$BACKUP_DIR/gl_tailscale.orig" &&
      echo "$firmware" > "$BACKUP_DIR/gl_tailscale.firmware" ||
      fail "could not back up $GL_SCRIPT"
  fi

  if [ "$up_state" != "patched" ] || [ "$dns_state" != "patched" ]; then
    log "Patching $GL_SCRIPT"
    patch_gl_script "$GL_SCRIPT" > /tmp/gl_tailscale.tkounter || fail "could not patch $GL_SCRIPT"
    sh -n /tmp/gl_tailscale.tkounter || fail "patched $GL_SCRIPT has syntax errors"
    patched=$(analyze_gl_script /tmp/gl_tailscale.tkounter)
    [ "$(field "$patched" PATCH_UP)" = "patched" ] && [ "$(field "$patched" PATCH_DNS)" = "patched" ] ||
      fail "patched $GL_SCRIPT failed verification"
    install_gl_script /tmp/gl_tailscale.tkounter || fail "could not install patched $GL_SCRIPT"
    rm -f /tmp/gl_tailscale.tkounter
  fi

  clean_dns || fail "could not clean MagicDNS entries from dnsmasq"
  configure_tailscale_uci || fail "could not configure tailscale UCI settings"

  log "Restarting Tailscale through GL.iNet"
  "$GL_SCRIPT" restart >/dev/null 2>&1

  if ! wait_registered 20; then
    [ -n "$AUTH_KEY_FILE" ] && [ -s "$AUTH_KEY_FILE" ] || fail "node is not registered in the VPN and no --auth-key-file was given"
    log "Registering node in the VPN"
    REGISTERED_NOW=1
    # Success is judged by the resulting state: `up` can exit non-zero even though the
    # node registered (e.g. racing the interactive login GL.iNet's restart starts).
    up_out=$("$TAILSCALE" up --reset --login-server="$LOGIN_SERVER" --auth-key="file:$AUTH_KEY_FILE" \
      --accept-routes=false --accept-dns=false --timeout=60s 2>&1) ||
      log "tailscale up reported an error: $(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
    wait_registered 30 ||
      fail "node did not reach Running state after registration: $(echo "$up_out" | tail -n 3 | tr '\n' ' ')"
  fi
  rm -f "$AUTH_KEY_FILE"

  # The node must stay registered through GL.iNet's own restart flow (patched script).
  log "Verifying registration survives a GL.iNet Tailscale restart"
  "$GL_SCRIPT" restart >/dev/null 2>&1
  wait_registered 40 || fail "node lost its VPN registration after a GL.iNet Tailscale restart"
  [ -n "$(ts_ipv4)" ] || fail "node has no VPN IPv4 address"
  [ "$(uci -q get firewall.tailscale0.name)" = "tailscale0" ] || fail "firewall zone tailscale0 is missing"
  final=$(analyze_gl_script "$GL_SCRIPT")
  [ "$(field "$final" PATCH_UP)" = "patched" ] && [ "$(field "$final" PATCH_DNS)" = "patched" ] ||
    fail "$GL_SCRIPT patch was not preserved"

  if ! grep -qxF "/etc/tkounter/" "$SYSUPGRADE_CONF" 2>/dev/null; then
    [ -s "$SYSUPGRADE_CONF" ] && [ -n "$(tail -c1 "$SYSUPGRADE_CONF")" ] && echo >> "$SYSUPGRADE_CONF"
    echo "/etc/tkounter/" >> "$SYSUPGRADE_CONF"
  fi

  ROLLBACK_READY=0
  echo "RESULT=ok"
  echo "VPN_IPV4=$(ts_ipv4)"
  echo "VPN_NODE_ID=$(ts_node_id)"
}

run_revert() {
  mkdir "$LOCK_DIR" 2>/dev/null || { log "Another tkounter-vpn.sh is running"; exit 1; }
  trap cleanup EXIT
  [ -f "$GL_SCRIPT" ] || { echo "RESULT=error"; echo "ERROR=$GL_SCRIPT missing"; exit 1; }

  unpatch_gl_script "$GL_SCRIPT" > /tmp/gl_tailscale.tkounter || { echo "RESULT=error"; exit 1; }
  sh -n /tmp/gl_tailscale.tkounter || { echo "RESULT=error"; echo "ERROR=reverted script has syntax errors"; exit 1; }
  reverted=$(analyze_gl_script /tmp/gl_tailscale.tkounter)
  [ "$(field "$reverted" PATCH_UP)" = "original" ] && [ "$(field "$reverted" PATCH_DNS)" = "original" ] ||
    { echo "RESULT=error"; echo "ERROR=reverted script failed verification"; exit 1; }
  install_gl_script /tmp/gl_tailscale.tkounter || { echo "RESULT=error"; exit 1; }
  rm -f /tmp/gl_tailscale.tkounter

  if [ -f "$BACKUP_DIR/gl_tailscale.orig" ] && cmp -s "$GL_SCRIPT" "$BACKUP_DIR/gl_tailscale.orig"; then
    echo "MATCHES_BACKUP=yes"
  else
    echo "MATCHES_BACKUP=no"
  fi
  log "Patch reverted. GL.iNet will log in to its default control server on the next Tailscale restart."
  echo "RESULT=ok"
}

run_status() {
  [ -f "$GL_SCRIPT" ] && analyze_gl_script "$GL_SCRIPT"
  echo "FIRMWARE=$(cat /etc/glversion 2>/dev/null)"
  echo "GL_SHA256=$(sha256sum "$GL_SCRIPT" 2>/dev/null | cut -d' ' -f1)"
  echo "BACKEND_STATE=$(ts_backend_state)"
  echo "CONTROL_URL=$(ts_control_url)"
  echo "VPN_IPV4=$(ts_ipv4)"
  echo "VPN_NODE_ID=$(ts_node_id)"
  grep -qxF "/etc/tkounter/" "$SYSUPGRADE_CONF" 2>/dev/null && echo "SYSUPGRADE_KEEP=yes" || echo "SYSUPGRADE_KEEP=no"
}

case "$ACTION" in
  check) validate_args; run_check; exit $? ;;
  apply) run_apply ;;
  revert) run_revert ;;
  status) run_status ;;
  *) echo "Usage: $0 {check|apply|revert|status} [--login-server URL] [--magic-dns-domain DOMAIN] [--auth-key-file FILE]" >&2; exit 1 ;;
esac
