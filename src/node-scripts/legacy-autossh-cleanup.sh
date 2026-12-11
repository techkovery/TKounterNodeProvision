# Removes the legacy AutoSSH reverse tunnel (replaced by the TKounter VPN).
# Idempotent: on a node that never had it, it changes nothing.
# Prints LEGACY_REMOVED=<space separated list of removed items>.
removed=""

if [ -f /etc/init.d/ssh_tunnel ]; then
  /etc/init.d/ssh_tunnel stop >/dev/null 2>&1
  /etc/init.d/ssh_tunnel disable >/dev/null 2>&1
  rm -f /etc/init.d/ssh_tunnel
  removed="$removed ssh_tunnel_service"
fi
if [ -f /usr/bin/ssh_tunnel.sh ]; then
  rm -f /usr/bin/ssh_tunnel.sh
  removed="$removed ssh_tunnel_script"
fi

if opkg list-installed 2>/dev/null | grep -q "^autossh "; then
  [ -x /etc/init.d/autossh ] && { /etc/init.d/autossh stop >/dev/null 2>&1; /etc/init.d/autossh disable >/dev/null 2>&1; }
  opkg remove autossh >/dev/null 2>&1 && removed="$removed autossh_package"
fi
killall autossh >/dev/null 2>&1
# opkg keeps the config file; it is only removed while it still has the package default (disabled).
if [ -f /etc/config/autossh ] && [ ! -x /usr/sbin/autossh ] && [ "$(uci -q get autossh.@autossh[0].enabled)" != "1" ]; then
  rm -f /etc/config/autossh
  removed="$removed autossh_config"
fi

if [ -f /etc/crontabs/root ] && grep -q "ssh .*tunnel@" /etc/crontabs/root; then
  grep -v "ssh .*tunnel@" /etc/crontabs/root > /tmp/tkounter-crontab
  cat /tmp/tkounter-crontab > /etc/crontabs/root
  rm -f /tmp/tkounter-crontab
  /etc/init.d/cron restart >/dev/null 2>&1
  removed="$removed crontab_tunnel_line"
fi

if [ -f /root/.ssh/id_ed25519_tunnel ] || [ -f /root/.ssh/id_ed25519_tunnel.pub ]; then
  rm -f /root/.ssh/id_ed25519_tunnel /root/.ssh/id_ed25519_tunnel.pub
  removed="$removed tunnel_key"
fi
# Older nodes used /root/.ssh/id_ed25519 for the tunnel; removed only if nothing else references it.
if [ -f /root/.ssh/id_ed25519 ] &&
   ! grep -qs '/root/.ssh/id_ed25519\([^_]\|$\)' /etc/crontabs/root /etc/rc.local /etc/init.d/* /usr/bin/*.sh; then
  rm -f /root/.ssh/id_ed25519 /root/.ssh/id_ed25519.pub
  removed="$removed legacy_ssh_key"
fi

# Key of the server's root account, only used to reach nodes through the tunnel.
if [ -f /etc/dropbear/authorized_keys ] && grep -q " tkounter-server-admin$" /etc/dropbear/authorized_keys; then
  grep -v " tkounter-server-admin$" /etc/dropbear/authorized_keys > /tmp/tkounter-authorized_keys
  cat /tmp/tkounter-authorized_keys > /etc/dropbear/authorized_keys
  rm -f /tmp/tkounter-authorized_keys
  removed="$removed server_admin_key"
fi

echo "LEGACY_REMOVED=${removed# }"
exit 0
