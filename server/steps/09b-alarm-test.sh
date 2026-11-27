#!/usr/bin/env bash
# STARVEX step 9, part 2: prove the alarms reach you, by breaking two things on purpose and mending them.
#
#   1. A service that fails on purpose -> the health check reports it -> healthchecks.io emails "DOWN".
#      Mended -> the health check reports all well -> healthchecks.io emails "UP".
#   2. The website stopped for 6 minutes -> UptimeRobot (checking from the internet every 5 minutes) emails
#      "down". Started again -> it emails "up".
#
# Nothing real is affected: the failing service is a throwaway one, and vds1.starvex.co.za serves no app yet.
# It waits for you to press Enter at each point. Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/09b-alarm-test.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604
[[ -x /usr/local/sbin/starvex-health ]] || die "run step 9 first."
readonly TEST_UNIT=starvex-alarm-test
pause() { if [[ $TEST_MODE == 1 ]]; then sleep 1; else read -r -p "    $1 " _; fi; }
mend() { systemctl reset-failed "$TEST_UNIT.service" >/dev/null 2>&1 || true; systemctl start caddy >/dev/null 2>&1 || true; }
trap mend EXIT

say "Alarm test · 1 of 2 · A failed service (healthchecks.io, \"vds1 daily health\")"
systemctl reset-failed "$TEST_UNIT.service" >/dev/null 2>&1 || true
systemd-run --quiet --unit="$TEST_UNIT" --description="STARVEX alarm test (fails on purpose)" /bin/false || true
sleep 2
[[ "$(systemctl is-failed "$TEST_UNIT.service")" == failed ]] || die "the test service did not end up failed. Send me this screen."
systemctl start starvex-health.service
journalctl -u starvex-health -n 10 --no-pager -o cat --since '-1 min' | grep -E '^PROBLEM' | sed 's/^/          /' || true
ok "The health check reported the failed service to healthchecks.io."
echo "    Look for an email from healthchecks.io: \"vds1 daily health\" is DOWN (it lists $TEST_UNIT.service)."
pause "Press Enter once it has arrived (usually within a minute)..."
systemctl reset-failed "$TEST_UNIT.service"
systemctl start starvex-health.service
ok "Mended, and the health check reported all well."
echo "    Look for the second email: \"vds1 daily health\" is UP again."
pause "Press Enter once it has arrived..."

say "Alarm test · 2 of 2 · The website down (UptimeRobot, from the internet)"
echo "    Caddy stops for 6 minutes. UptimeRobot checks every 5 minutes, so its \"down\" email comes within that time."
systemctl stop caddy
ok "Caddy stopped at $(date -u '+%H:%M') UTC. https://vds1.starvex.co.za/ does not answer now."
if [[ $TEST_MODE == 1 ]]; then sleep 2; else
  for minute in 6 5 4 3 2 1; do printf '\r    %d minute(s) to go... ' "$minute"; sleep 60; done; echo
fi
pause "Has UptimeRobot's \"down\" email arrived? Press Enter to start Caddy again..."
systemctl start caddy
sleep 2
systemctl is-active --quiet caddy || die "Caddy did not start again. Run:  sudo systemctl start caddy   and send me this screen."
ok "Caddy is back at $(date -u '+%H:%M') UTC. UptimeRobot's \"up\" email follows within 5 minutes."
trap - EXIT
mend

cat <<EOF

${C_OK}Alarm test finished.${C_OFF} You should have four emails: healthchecks.io DOWN and UP, UptimeRobot down and up.
Tell me which arrived. Then:   sudo starvex-check all     and on your PC:   check-from-pc.ps1 -Step 9

EOF
