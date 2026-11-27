#!/usr/bin/env bash
# STARVEX step 1c: two things the first real check found on 25 Nov 2026. Run after step 1b.
#
#   - HostAfrica's cloud-init rewrites /etc/hosts at every start from the panel's settings, which
#     still carry the old name. Its template now holds vds1.starvex.co.za, so every start keeps it.
#   - Ubuntu's crash reporter (apport) switches crash dumps back on when it starts. A crash dump is
#     a copy of a program's memory, and the apps will hold master keys and database passwords there.
#     apport is switched off and blocked, and the kernel throws every crash dump away.
#
# Running it twice is safe.
# Run:  sudo bash /opt/starvex-kit/steps/01c-finish.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

say "Step 1c · 1 of 2 · Keep the full server name ($SERVER_FQDN) across restarts"
template=/etc/cloud/templates/hosts.debian.tmpl
if [[ -f $template ]]; then
  if grep -qE '^127\.0\.1\.1[[:space:]]+\{\{' "$template"; then
    install -d -m 0700 "$BACKUP_DIR"
    cp -a "$template" "$BACKUP_DIR/etc_cloud_templates_hosts.debian.tmpl.$(date -u +%Y%m%dT%H%M%SZ)"
    sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $SERVER_FQDN $SERVER_SHORT/" "$template"
  fi
  ok "cloud-init's template for /etc/hosts now says $SERVER_FQDN."
fi
if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
  sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $SERVER_FQDN $SERVER_SHORT/" /etc/hosts
else
  printf '127.0.1.1 %s %s\n' "$SERVER_FQDN" "$SERVER_SHORT" >> /etc/hosts
fi
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: the server name itself is not changed, so the full name is not verified"
else
  [[ "$(hostname --fqdn)" == "$SERVER_FQDN" ]] || die "the full server name is still '$(hostname --fqdn)'. Send me this screen."
  ok "Full server name: $(hostname --fqdn)"
fi

say "Step 1c · 2 of 2 · No crash dumps (they would copy app secrets to disk)"
mapfile -t apport_units < <(systemctl list-unit-files 'apport*' --no-legend 2>/dev/null | awk '{print $1}')
for unit in "${apport_units[@]}"; do
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
  systemctl mask "$unit" >/dev/null 2>&1 || true
done
if (( ${#apport_units[@]} )); then ok "Crash reporter switched off and blocked: ${apport_units[*]}"; else ok "No crash reporter installed."; fi
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: kernel settings not installed (WSL shares one kernel)"
else
  install_file files/sysctl/90-starvex.conf /etc/sysctl.d/90-starvex.conf 0644
  sysctl --system >/dev/null
  [[ "$(sysctl -n fs.suid_dumpable)" == 0 && "$(sysctl -n kernel.core_pattern)" == "|/bin/false" ]] \
    || die "crash dumps are not off yet (suid_dumpable=$(sysctl -n fs.suid_dumpable), core_pattern=$(sysctl -n kernel.core_pattern)). Send me this screen."
  ok "The kernel now throws every crash dump away, now and at every start."
fi

cat <<EOF

${C_OK}Step 1c finished.${C_OFF}
Restart once more, so the checks prove both changes survive a restart:

  1. Here:                     sudo reboot
  2. Wait 2 minutes. On your PC:  G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 1
  3. Then:                     ssh vds        and then        sudo starvex-check 1

EOF
