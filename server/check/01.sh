# Step 1 checks: base security. Sourced by starvex-check, which provides pass/fail/note/info/expect.
# shellcheck shell=bash

section "Step 1 · The basics"
# shellcheck disable=SC1091
. /etc/os-release
expect "Ubuntu version" "${VERSION_ID:-}" "26.04"
expect "Server name" "$(hostname)" "vds1"
expect "Full server name" "$(hostname --fqdn 2>/dev/null)" "vds1.starvex.co.za"
if [[ -f /etc/cloud/templates/hosts.debian.tmpl ]]; then
  expect "cloud-init writes the full name at every start" \
         "$(grep -E '^127\.0\.1\.1[[:space:]]' /etc/cloud/templates/hosts.debian.tmpl | xargs)" "127.0.1.1 vds1.starvex.co.za vds1"
fi
expect "Time zone" "$(timedatectl show -p Timezone --value 2>/dev/null)" "Etc/UTC"
expect "Clock synchronised from the internet" "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" "yes"
if locale -a 2>/dev/null | grep -qix 'en_US.utf8'; then pass "Language en_US.UTF-8 available"; else fail "Language en_US.UTF-8 is missing"; fi
swap_mb=$(( $(swapon --noheadings --bytes --show=SIZE 2>/dev/null | awk '{s += $1} END {print s + 0}') / 1048576 ))
if (( swap_mb >= 4000 )); then pass "Swap: $swap_mb MB"; else fail "Swap: $swap_mb MB, should be 4096 MB"; fi
journal_cfg=$(systemd-analyze cat-config systemd/journald.conf 2>/dev/null)
expect "System log kept across restarts" "$(sed -n 's/^Storage=//p' <<<"$journal_cfg" | tail -n 1)" "persistent"
expect "System log size cap" "$(sed -n 's/^SystemMaxUse=//p' <<<"$journal_cfg" | tail -n 1)" "2G"

section "Logins and accounts"
# From step 7 two more logins exist, each pinned to one job: deploy (the release tool) and backup-pull
# (read-only sftp). Their keys sit in /etc/ssh/starvex-keys; check 7 checks them in detail.
step7_logins=0
[[ -e /etc/ssh/sshd_config.d/03-starvex-logins.conf ]] && step7_logins=1
if id ehsan >/dev/null 2>&1; then pass "Your login 'ehsan' exists"; else fail "Your login 'ehsan' is missing"; fi
want_ssh_users="ehsan"
(( step7_logins )) && want_ssh_users="backup-pull deploy ehsan"
expect "Who may log in over SSH (group ssh-users)" "$(getent group ssh-users | cut -d: -f4 | tr ',' '\n' | LC_ALL=C sort | paste -sd' ')" "$want_ssh_users"
expect "Who may use sudo (group sudo)" "$(getent group sudo | cut -d: -f4)" "ehsan"
want_fp=$(ssh-keygen -lf "$KIT/keys/admin.pub" 2>/dev/null | awk '{print $2}')
have_fp=$(ssh-keygen -lf /home/ehsan/.ssh/authorized_keys 2>/dev/null | awk '{print $2}' | sort -u | paste -sd' ')
expect "Keys that may log in as ehsan" "$have_fp" "$want_fp"
expect "ehsan's key file (permissions, owner)" "$(stat -c '%a %U' /home/ehsan/.ssh/authorized_keys 2>/dev/null)" "600 ehsan"
expect "ehsan has a password (sudo asks for it)" "$(passwd -S ehsan 2>/dev/null | awk '{print $2}')" "P"
if [[ "$(passwd -S root 2>/dev/null | awk '{print $2}')" == "P" ]]; then
  pass "root has a password (for HostAfrica's web console)"
  info "root password last changed: $(chage -l root 2>/dev/null | sed -n 's/^Last password change[[:space:]]*:[[:space:]]*//p')"
else
  fail "root has no usable password: the web console could not log in in an emergency"
fi
root_keys=$(cat /root/.ssh/authorized_keys /root/.ssh/authorized_keys2 2>/dev/null | grep -cE '^[^#[:space:]]' || true)
expect "Keys that may log in as root" "$root_keys" "0"
key_files=""
while IFS= read -r f; do
  case $f in
    /home/ehsan/.ssh/authorized_keys) continue ;;
    /etc/ssh/starvex-keys/deploy|/etc/ssh/starvex-keys/backup-pull) (( step7_logins )) && continue ;;
  esac
  n=$(grep -cE '^[^#[:space:]]' "$f" 2>/dev/null || true)
  if (( n > 0 )); then key_files+="$f ($n keys) "; else info "$f exists but holds no keys (HostAfrica's cloud-init recreates it at every start)"; fi
done < <(find /home /root /etc/ssh -type f \( -name 'authorized_keys*' -o -path '/etc/ssh/starvex-keys/*' \) 2>/dev/null)
expect "Other files that let a key log in" "${key_files:-none}" "none"
# An account can log in if it has SSH keys, or a shell and a usable password. Service accounts such as
# postgres have a shell but a locked password and no keys, so they cannot.
can_login="" empty_password=""
while IFS=: read -r user _ _ _ _ home shell; do
  status=$(passwd -S "$user" 2>/dev/null | awk '{print $2}')
  keys=$(cat "$home/.ssh/authorized_keys" "/etc/ssh/starvex-keys/$user" 2>/dev/null | grep -cE '^[^#[:space:]]' || true)
  [[ $status == NP ]] && empty_password+="$user "
  if (( ${keys:-0} > 0 )); then
    can_login+="$user "
  elif [[ $shell =~ (nologin|false|sync)$ ]]; then
    continue
  elif [[ $status == P || $status == NP ]]; then
    can_login+="$user "
  else
    info "$user has a shell but cannot log in (password locked, no keys)"
  fi
done < /etc/passwd
want_logins="ehsan root"
(( step7_logins )) && want_logins="backup-pull deploy ehsan root"
expect "Accounts that can log in" "$(tr ' ' '\n' <<<"$can_login" | sed '/^$/d' | LC_ALL=C sort | paste -sd' ')" "$want_logins"
expect "Accounts with an EMPTY password" "${empty_password:-none}" "none"

section "SSH settings in force (what SSH really uses, after every file is read)"
effective=$(sshd -T 2>/dev/null)
for kv in "permitrootlogin no" "passwordauthentication no" "kbdinteractiveauthentication no" \
          "pubkeyauthentication yes" "authenticationmethods publickey" "allowgroups ssh-users" \
          "maxauthtries 3" "x11forwarding no" "allowagentforwarding no" "allowtcpforwarding no" \
          "permittunnel no" "permituserenvironment no" "authorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2"; do
  k=${kv%% *}; w=${kv#* }
  expect "SSH $k" "$(awk -v k="$k" '$1 == k {sub(/^[^ ]+ /, ""); print; exit}' <<<"$effective")" "$w"
done
for f in /etc/ssh/sshd_config.d/*.conf; do [[ -e $f ]] && info "SSH settings file: $f"; done

section "Firewall"
ufw_verbose=$(ufw status verbose 2>/dev/null)
expect "Firewall" "$(sed -n 's/^Status: //p' <<<"$ufw_verbose")" "active"
fw_default=$(sed -n 's/^Default: //p' <<<"$ufw_verbose")
case "$fw_default" in
  # "disabled (routed)" means the kernel forwards nothing at all, which is stricter than "deny".
  "deny (incoming), allow (outgoing), disabled (routed)"|"deny (incoming), allow (outgoing), deny (routed)")
    pass "Firewall defaults: $fw_default" ;;
  *) fail "Firewall defaults: is '${fw_default:-nothing}', should be 'deny (incoming), allow (outgoing), disabled (routed)'" ;;
esac
expect "Server forwards no traffic (IPv4)" "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" "0"
expect "Server forwards no traffic (IPv6)" "$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null)" "0"
expect "Firewall rules" "$(ufw show added 2>/dev/null | grep '^ufw ' | sed -E "s/ comment '.*'$//" | LC_ALL=C sort | paste -sd';')" \
       "ufw allow 443/tcp;ufw allow 443/udp;ufw allow 80/tcp;ufw limit 22/tcp"
expect "Firewall covers IPv6 too" "$(sed -n 's/^IPV6=//p' /etc/default/ufw)" "yes"

section "What listens on the network"
unexpected=""
ssh_listening=0
while read -r proto laddr proc; do
  addr=${laddr%:*} port=${laddr##*:}
  if [[ $addr == 127.* || $addr == \[::1\]* ]]; then info "$proto $laddr (this machine only) $proc"; continue; fi
  if [[ $proto == tcp && $port == 22 ]]; then ssh_listening=1; info "$proto $laddr (SSH) $proc"; continue; fi
  # From step 6: Caddy, and only Caddy, serves the websites on 80 and 443 (443/udp is HTTP/3).
  if [[ $proc == *'"caddy"'* && ( ($proto == tcp && ( $port == 80 || $port == 443 )) || ($proto == udp && $port == 443) ) ]]; then
    info "$proto $laddr (websites, Caddy) $proc"; continue
  fi
  if [[ $proto == udp && ( $port == 68 || $port == 546 ) ]]; then info "$proto $laddr (network setup, DHCP client) $proc"; continue; fi
  unexpected+="$proto $laddr $proc; "
done < <(ss -H -tulnp 2>/dev/null | awk '{print $1, $5, $7}')
if (( ssh_listening )); then pass "SSH listens on port 22"; else fail "Nothing listens on port 22"; fi
expect "Anything else open to the internet" "${unexpected:-nothing}" "nothing"

section "fail2ban"
expect "fail2ban running" "$(systemctl is-active fail2ban 2>/dev/null)" "active"
if fail2ban-client status sshd >/dev/null 2>&1; then pass "SSH jail is on"; else fail "SSH jail is not running"; fi
jm=$(fail2ban-client get sshd journalmatch 2>/dev/null | tr -s ' \n' ' ')
if [[ $jm == *sshd-session* ]]; then pass "fail2ban reads the log lines OpenSSH 10 writes (sshd-session)"; else fail "fail2ban only watches: ${jm:-nothing}"; fi
info "Never banned (your address when step 1b ran): $(fail2ban-client get sshd ignoreip 2>/dev/null | grep -Eo '[0-9a-fA-F:.]+[.:][0-9a-fA-F:.]+' | grep -vE '^(127\.|::1$)' | paste -sd' ')"
refused=$(journalctl --since '-24 hours' --no-pager -o cat _COMM=sshd _COMM=sshd-session _COMM=sshd-auth 2>/dev/null \
          | grep -cE 'not allowed because|Invalid user|Failed (password|publickey)|maximum authentication attempts' || true)
if (( refused > 0 )); then
  pass "Refused SSH logins are logged where fail2ban reads them ($refused in the last 24 hours)"
else
  note "No refused SSH login logged yet. Run the PC check first (it tries root on purpose), then this check again."
fi

section "Automatic updates"
apt_cfg=$(apt-config dump 2>/dev/null)
apt_value() { sed -n "s/^$1 \"\\(.*\\)\";\$/\\1/p" <<<"$apt_cfg" | tail -n 1; }
expect "Daily automatic updates" "$(apt_value 'APT::Periodic::Unattended-Upgrade')" "1"
expect "Restart when an update needs it" "$(apt_value 'Unattended-Upgrade::Automatic-Reboot')" "true"
expect "Restart time (UTC)" "$(apt_value 'Unattended-Upgrade::Automatic-Reboot-Time')" "01:30"
expect "Update service enabled" "$(systemctl is-enabled unattended-upgrades 2>/dev/null)" "enabled"
# Is the server really getting its updates? Fresh updates waiting for tonight's run are normal (NOTE).
# No run in 26 hours, a run that didn't finish, or a run that left an update behind is not (FAIL).
# The facts come from the update log itself (current + last rotated). This check makes no dry run of its
# own: a dry run with nothing to do logs exactly like a real one and would hide a real problem.
# "Lock file is already taken" lines are written before a run's "Starting" line, so they are dropped;
# a run that never happened shows up as "not run in 26 hours" anyway.
next_trigger=$(systemctl show apt-daily-upgrade.timer -p NextElapseUSecRealtime --value 2>/dev/null)
uu_log=/var/log/unattended-upgrades/unattended-upgrades.log
last_real_run=$(cat "$uu_log.1" "$uu_log" 2>/dev/null | awk '
  /Starting unattended upgrades script/ { if (cur != "" && !dry) last = cur; cur = ""; dry = 0 }
  /Lock file is already taken/ { next }
  { cur = cur $0 "\n" }
  /dry-run given/ { dry = 1 }
  END { if (cur != "" && !dry) last = cur; printf "%s", last }')
run_in_progress=0
if pgrep -f '/usr/bin/unattended-upgrade( |$)' >/dev/null 2>&1; then run_in_progress=1; fi
if (( run_in_progress )); then
  note "An automatic update run is in progress right now. Run this check again in a few minutes."
else
  run_start=$(grep -m 1 'Starting unattended upgrades script' <<<"$last_real_run" | cut -c1-19)
  run_epoch=0
  if [[ -n $run_start ]]; then run_epoch=$(date -d "$run_start" +%s 2>/dev/null || echo 0); fi
  hours_ago=$(( ($(date +%s) - run_epoch) / 3600 ))
  if (( run_epoch > 0 && hours_ago <= 26 )); then
    pass "Automatic updates last ran $hours_ago hours ago ($run_start UTC)"
  else
    fail "Automatic updates have not run in the last 26 hours (last run: ${run_start:-none in the update log})"
  fi
  if [[ -n $last_real_run ]]; then
    left_behind=$(grep -E 'kept back|conffile prompt|ERROR' <<<"$last_real_run" | sed -E 's/^[0-9-]+ [0-9:,]+ //' | paste -sd';')
    finished=$(grep -cE 'All upgrades installed|No packages found that can be upgraded unattended' <<<"$last_real_run" || true)
    if [[ -n $left_behind ]]; then
      fail "The last automatic run left something behind: $left_behind"
    elif (( finished == 0 )); then
      fail "The last automatic run ($run_start UTC) did not finish. Its log is in /var/log/unattended-upgrades/"
    else
      pass "The last automatic run finished and installed everything it was allowed to"
    fi
  fi
fi
apt-get update -qq >/dev/null 2>&1 || note "Couldn't refresh the package lists (is the internet reachable?)"
waiting=$(apt list --upgradable 2>/dev/null | sed 1d | cut -d/ -f1 | paste -sd' ')
if [[ -z $waiting ]]; then
  pass "Updates waiting to be installed: 0"
else
  note "Updates waiting: $(wc -w <<<"$waiting") ($waiting). Published since the last run; they install at the next one ($next_trigger), or now with:  sudo unattended-upgrade"
fi
if [[ -f /var/run/reboot-required ]]; then fail "A restart is needed to finish updates. Run:  sudo reboot"; else pass "No restart pending"; fi

section "Crash dumps (a dump would copy app secrets to disk)"
apport_states=$(systemctl list-unit-files 'apport*' --no-legend 2>/dev/null | awk '{print $1 "=" $2}' | paste -sd' ')
apport_open=$(systemctl list-unit-files 'apport*' --no-legend 2>/dev/null | awk '$2 != "masked"' | wc -l)
if [[ -z $apport_states ]]; then pass "Crash reporter (apport) not installed"
elif (( apport_open == 0 )); then pass "Crash reporter (apport) blocked: $apport_states"
else fail "Crash reporter (apport) not blocked: $apport_states. Run step 1c."; fi
expect "Crash reporter running" "$(systemctl is-active apport.service 2>/dev/null)" "inactive"

section "Kernel network hardening"
while IFS= read -r line; do
  [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
  read -r k v <<<"${line/=/ }"
  expect "$k" "$(sysctl -n "$k" 2>/dev/null)" "$v"
done < "$KIT/files/sysctl/90-starvex.conf"

section "Settings files still match the kit (nobody changed them by hand)"
for pair in "files/ssh/01-starvex.conf:/etc/ssh/sshd_config.d/01-starvex.conf" \
            "files/apt/20auto-upgrades:/etc/apt/apt.conf.d/20auto-upgrades" \
            "files/apt/52starvex-unattended:/etc/apt/apt.conf.d/52starvex-unattended" \
            "files/sysctl/90-starvex.conf:/etc/sysctl.d/90-starvex.conf" \
            "files/journald/90-starvex.conf:/etc/systemd/journald.conf.d/90-starvex.conf"; do
  src="$KIT/${pair%%:*}" dst="${pair#*:}"
  if cmp -s "$src" "$dst"; then pass "$dst"; else fail "$dst differs from the kit (or is missing)"; fi
done

section "Security audit (Lynis)"
if command -v lynis >/dev/null 2>&1; then
  report=/var/log/lynis-report.dat
  rm -f "$report"
  (cd / && lynis audit system --quick --quiet --no-colors >/dev/null 2>&1) || true
  hardening=$(sed -n 's/^hardening_index=//p' "$report" 2>/dev/null)
  warnings=$(grep -c '^warning\[\]=' "$report" 2>/dev/null || true)
  if [[ -z $hardening ]]; then
    fail "Lynis did not produce a report, so nothing was audited. Run:  sudo lynis audit system"
  else
    info "Hardening index: $hardening (write it down: step 12 compares)"
  fi
  if [[ -z $hardening ]]; then
    :
  elif (( warnings == 0 )); then
    pass "Lynis warnings: none"
  else
    note "Lynis warnings: $warnings. Each needs a fix or a written reason:"
    grep '^warning\[\]=' "$report" | cut -d= -f2- | awk -F'|' '{printf "          %s  %s\n", $1, $2}'
  fi
  info "Lynis suggestions: $(grep -c '^suggestion\[\]=' "$report" 2>/dev/null || true) (full report: /var/log/lynis-report.dat)"
else
  fail "Lynis is not installed"
fi
