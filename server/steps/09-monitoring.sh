#!/usr/bin/env bash
# STARVEX step 9: the server's own health check, reported to healthchecks.io.
#
#   What     failed services and the ones that must run, disk space, every HTTPS certificate, a restart left
#            pending, automatic updates (what HostAfrica's resource alerts cannot see from outside the machine)
#   When     every morning at 06:00 UTC and 5 minutes after every start; this step also runs it right now
#   Alarm    healthchecks.io emails you when something is wrong, and when it is fine again. The outside view
#            (does the website answer from the internet?) is UptimeRobot's job, set up in your browser.
#
# It asks for the ping URL of your second healthchecks.io check ("vds1 daily health") the first time; Enter
# skips it. Running it twice is safe. Afterwards, prove the alarms work:  sudo bash /opt/starvex-kit/steps/09b-alarm-test.sh
#
# Run:  sudo bash /opt/starvex-kit/steps/09-monitoring.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly ENV_FILE=/etc/starvex/health.env
for need in curl openssl; do command -v "$need" >/dev/null || die "$need is missing. Steps 1 to 8 come first."; done
[[ -f /usr/local/lib/starvex/apps.sh && -d /etc/starvex ]] || die "step 7 has not been run on this server."

say "Step 9 · 1 of 3 · The health alarm (healthchecks.io, the check \"vds1 daily health\")"
current="$(sed -n 's/^HC_PING_URL=//p' "$ENV_FILE" 2>/dev/null | tail -n 1 || true)"
if [[ -n $current ]]; then
  ok "Already set (${current:0:28}...); kept."
else
  url=""
  if [[ $TEST_MODE == 1 ]]; then
    url="${STARVEX_TEST_HC_URL:-}"
  else
    echo "    Paste the ping URL of your SECOND healthchecks.io check, \"vds1 daily health\" (not the backup one)."
    echo "    Nothing shows while you paste. Press Enter alone to add it later."
    read -r -s -p "    Ping URL: " url; echo
  fi
  url="$(tr -d '[:space:]' <<<"$url")"
  backup_url="$(sed -n 's/^HC_PING_URL=//p' /etc/starvex/backup.env 2>/dev/null | tail -n 1 || true)"
  if [[ -n $url && $url == "$backup_url" ]]; then
    die "that is the BACKUP check's address. Each check needs its own: make a second check in healthchecks.io."
  elif [[ -z $url ]]; then
    warn "No alarm for now: run this step again to add it. Until then the health check reports to nobody."
  elif ! [[ $url =~ ^https://hc-ping\.com/[A-Za-z0-9/_-]+$ || ( $TEST_MODE == 1 && $url =~ ^http://127\.0\.0\.1:[0-9]+/ ) ]]; then
    die "that is not a healthchecks.io ping URL (it starts with https://hc-ping.com/). Nothing was changed."
  fi
  install -o root -g root -m 0600 /dev/null "$ENV_FILE"
  printf '# STARVEX step 9: where the daily health check reports to (healthchecks.io). Root only.\nHC_PING_URL=%s\n' "$url" > "$ENV_FILE"
  [[ -n $url ]] && ok "Alarm address saved in $ENV_FILE (root only)."
fi
chown root:root "$ENV_FILE"; chmod 0600 "$ENV_FILE"

say "Step 9 · 2 of 3 · The health check and its timer"
install_file bin/starvex-health /usr/local/sbin/starvex-health 0755
bash -n /usr/local/sbin/starvex-health || die "the health check does not parse. Send me this screen."
install_file files/systemd/starvex-health.service /etc/systemd/system/starvex-health.service 0644
install_file files/systemd/starvex-health.timer /etc/systemd/system/starvex-health.timer 0644
systemctl daemon-reload
bad="$(systemd-analyze verify /etc/systemd/system/starvex-health.service /etc/systemd/system/starvex-health.timer 2>&1 | grep -E 'starvex-health' || true)"
[[ -z $bad ]] || die "systemd does not accept the health units: $bad"
systemctl enable --now starvex-health.timer >/dev/null 2>&1
ok "Every morning at 06:00 UTC and 5 minutes after every start; next: $(systemctl list-timers starvex-health.timer --no-legend 2>/dev/null | awk '{print $1, $2, $3, $4}')."

say "Step 9 · 3 of 3 · The first health check, now"
systemctl start starvex-health.service || { journalctl -u starvex-health -n 30 --no-pager -o cat || true; die "the health check could not run (its log is above). Send me this screen."; }
journalctl -u starvex-health -n 12 --no-pager -o cat --since '-2 min' | grep -E '^(OK|PROBLEM|No healthchecks)|: (all well|[0-9]+ problem)' | sed 's/^/          /' || true

cat <<EOF

${C_OK}Step 9 finished on the server.${C_OFF} healthchecks.io now hears from this server every morning.
Prove that the alarms really reach you (about 15 minutes; it tells you what to look for):

  1. Here:    sudo bash /opt/starvex-kit/steps/09b-alarm-test.sh
  2. Then:    sudo starvex-check all       and on your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 9

EOF
