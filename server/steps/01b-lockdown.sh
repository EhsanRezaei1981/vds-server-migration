#!/usr/bin/env bash
# STARVEX step 1b: lock-down, run from YOUR login (ehsan) with sudo.
#
#   - SSH: keys only, no root login, only members of ssh-users. Root's key is taken off.
#   - Firewall: everything coming in is blocked except 22 (SSH, rate-limited), 80 and 443.
#   - fail2ban: an address that keeps failing to log in is banned for an hour.
#   - Automatic updates every day; a restart at 01:30 UTC only when an update needs one.
#   - Kernel network hardening.
#
# It refuses to run as plain root: running it from your own key login proves that login works
# before root's is switched off. Running it twice is safe. Your open SSH windows stay connected.
#
# Run:  sudo bash /opt/starvex-kit/steps/01b-lockdown.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

[[ "${SUDO_USER:-}" == "$ADMIN_USER" ]] || die "run this from your own login, not as root. Log in as $ADMIN_USER with your key, then run:  sudo bash /opt/starvex-kit/steps/01b-lockdown.sh"
id -nG "$ADMIN_USER" | grep -qw "$SSH_GROUP" || die "$ADMIN_USER is not in the $SSH_GROUP group. Run step 1a again first."
[[ -s "/home/$ADMIN_USER/.ssh/authorized_keys" ]] || die "$ADMIN_USER has no SSH key. Run step 1a again first."

ADMIN_IP=""
if [[ $TEST_MODE != 1 ]]; then
  login_line="$(journalctl --since '-12 hours' --no-pager -o cat _COMM=sshd _COMM=sshd-session _COMM=sshd-auth 2>/dev/null \
                | grep -E "Accepted publickey for $ADMIN_USER from " | tail -n 1 || true)"
  [[ -n "$login_line" ]] || die "I can't find a key login for $ADMIN_USER in the last 12 hours. Log in with  ssh -i \"\$env:USERPROFILE\\.ssh\\vds_admin\" $ADMIN_USER@$SERVER_IP  and run this again from that window."
  ADMIN_IP="$(awk '{for (i = 1; i < NF; i++) if ($i == "from") { print $(i + 1); exit }}' <<<"$login_line")"
  ok "Your key login as $ADMIN_USER from $ADMIN_IP is confirmed."
fi

say "Step 1b · 1 of 6 · SSH: keys only, no root, named people only"
install_file files/ssh/01-starvex.conf /etc/ssh/sshd_config.d/01-starvex.conf 0644
if ! sshd_error="$(sshd -t 2>&1)"; then
  rm -f /etc/ssh/sshd_config.d/01-starvex.conf
  die "SSH's own self-test rejected the new settings, so I removed them again. Nothing changed. Details: $sshd_error"
fi
effective="$(sshd -T 2>/dev/null)"
for wanted in "permitrootlogin no" "passwordauthentication no" "kbdinteractiveauthentication no" \
              "pubkeyauthentication yes" "authenticationmethods publickey" "allowgroups $SSH_GROUP"; do
  if ! grep -qx "$wanted" <<<"$effective"; then
    rm -f /etc/ssh/sshd_config.d/01-starvex.conf
    die "after the change SSH would still have '$(grep "^${wanted%% *} " <<<"$effective")' instead of '$wanted', so I removed the change again. Nothing changed. Send me this screen."
  fi
done
systemctl daemon-reload
systemctl try-restart ssh.service
ok "SSH accepts keys only. Root and passwords are refused. Your open windows stay connected."

say "Step 1b · 2 of 6 · Taking the key off root"
removed=0
for f in /root/.ssh/authorized_keys /root/.ssh/authorized_keys2; do
  if [[ -s "$f" ]]; then
    install -d -m 0700 "$BACKUP_DIR"
    mv "$f" "$BACKUP_DIR/root_$(basename "$f").$(date -u +%Y%m%dT%H%M%SZ)"
    removed=1
  fi
done
if (( removed )); then ok "Removed (a copy is kept in $BACKUP_DIR)."; else ok "Root had no key."; fi

say "Step 1b · 3 of 6 · Firewall: block everything coming in except SSH, HTTP and HTTPS"
if [[ $TEST_MODE == 1 ]]; then
  ufw --dry-run limit 22/tcp >/dev/null
  warn "test mode: firewall rules checked but not switched on"
else
  sed -i -E 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
  ufw --force reset >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw default deny routed >/dev/null
  ufw limit 22/tcp comment 'SSH, rate-limited' >/dev/null
  ufw allow 80/tcp comment 'HTTP: redirect to HTTPS and certificate checks' >/dev/null
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw allow 443/udp comment 'HTTP/3' >/dev/null
  ufw --force enable >/dev/null
  ok "Firewall on. Open: 22 (SSH, at most 6 new connections per 30 seconds per address), 80, 443."
fi

say "Step 1b · 4 of 6 · fail2ban: ban addresses that keep failing to log in"
install_file files/fail2ban/starvex.local /etc/fail2ban/jail.d/starvex.local 0644
sed -i "s/@ADMIN_IP@/$ADMIN_IP/" /etc/fail2ban/jail.d/starvex.local
fail2ban-client -t >/dev/null 2>&1 || die "fail2ban rejected its new settings. Send me the output of:  sudo fail2ban-client -t"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: fail2ban settings checked but not started"
else
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
  ok "fail2ban watches SSH. Your address ($ADMIN_IP) is never banned."
fi

say "Step 1b · 5 of 6 · Automatic updates, restart at 01:30 UTC (03:30 SA time) only when needed"
install_file files/apt/20auto-upgrades /etc/apt/apt.conf.d/20auto-upgrades 0644
install_file files/apt/52starvex-unattended /etc/apt/apt.conf.d/52starvex-unattended 0644
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: update timers not switched on"
else
  systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1
  # One real run now, so the step 1 check finds a finished run straight away.
  unattended-upgrade || warn "the first automatic update run reported a problem; the step 1 check will show what"
  ok "Updates install themselves every day. The first run is done."
fi

say "Step 1b · 6 of 6 · Kernel network hardening"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: kernel settings not installed (WSL shares one kernel)"
else
  install_file files/sysctl/90-starvex.conf /etc/sysctl.d/90-starvex.conf 0644
  sysctl --system >/dev/null
  ok "Applied now and at every start."
fi

cat <<EOF

${C_OK}Step 1b finished.${C_OFF} Root can no longer log in over SSH, and passwords are refused.
Keep this window open until both checks pass:

  1. On your PC, in PowerShell:     G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 1
  2. Here, on the server:           sudo starvex-check 1

  Send me both outputs.

EOF
