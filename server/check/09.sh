# Step 9 checks: the server's own health check, and what it finds right now. Sourced by starvex-check.
# shellcheck shell=bash

section "Step 9 · The health check and its timer"
for pair in "bin/starvex-health:/usr/local/sbin/starvex-health" \
            "files/systemd/starvex-health.service:/etc/systemd/system/starvex-health.service" \
            "files/systemd/starvex-health.timer:/etc/systemd/system/starvex-health.timer"; do
  if cmp -s "$KIT/${pair%%:*}" "${pair#*:}"; then pass "${pair#*:} matches the kit"; else fail "${pair#*:} differs from the kit (or is missing)"; fi
done
expect "Health timer" "$(systemctl is-enabled starvex-health.timer 2>/dev/null) $(systemctl is-active starvex-health.timer 2>/dev/null)" "enabled active"
expect "When it runs" "$(sed -n 's/^OnCalendar=//p;s/^OnBootSec=/after every start +/p' /etc/systemd/system/starvex-health.timer | paste -sd',' | sed 's/,/, /')" "*-*-* 06:00:00 UTC, after every start +5min"
info "Next run: $(systemctl show starvex-health.timer -p NextElapseUSecRealtime --value 2>/dev/null)"
caps9=$(systemctl show starvex-health.service -p CapabilityBoundingSet --value 2>/dev/null)
expect "Root powers it keeps (it only reads)" "${caps9:-none}" "none"
last9=$(systemctl show starvex-health.service -p ExecMainExitTimestamp --value 2>/dev/null)
if [[ -z $last9 || $last9 == n/a ]]; then
  note "The health check has not run since the last start of the server (it runs 5 minutes after a start)"
else
  expect "Result of its last run ($last9)" "$(systemctl show starvex-health.service -p Result --value 2>/dev/null)" "success"
fi
expect "/etc/starvex/health.env (permissions, owner)" "$(stat -c '%a %U' /etc/starvex/health.env 2>/dev/null)" "600 root"
hc9=$(sed -n 's/^HC_PING_URL=//p' /etc/starvex/health.env 2>/dev/null | tail -n 1)
hcb=$(sed -n 's/^HC_PING_URL=//p' /etc/starvex/backup.env 2>/dev/null | tail -n 1)
if [[ $hc9 =~ ^https://hc-ping\.com/ ]]; then
  if [[ $hc9 == "$hcb" ]]; then fail "The health check reports to the BACKUP check's address: each needs its own check"; else pass "Health alarm (healthchecks.io) is set, separate from the backup alarm"; fi
else
  note "No health alarm yet: run step 9 again with the ping URL of your \"vds1 daily health\" check"
fi

section "Step 9 · What the health check finds right now"
while IFS= read -r line; do
  case $line in
    "OK      "*) pass "${line#OK      }" ;;
    "PROBLEM "*) fail "${line#PROBLEM }" ;;
  esac
done < <(/usr/local/sbin/starvex-health --dry-run 2>&1)
