#!/usr/bin/env bash
# STARVEX step 1a: first login, run as root.
#
#   - installs every update, plus the security tools (firewall, fail2ban, automatic updates, Lynis)
#   - sets the clock to UTC with automatic time sync, the en_US.UTF-8 language, the server name
#     (vds1.starvex.co.za), a 4 GB swap file and a 2 GB cap on the system log
#   - creates your own admin login "ehsan" with your SSH key and a password for sudo
#   - offers to replace the root password HostAfrica made
#   - installs the check tool (starvex-check) and a copy of this kit in /opt/starvex-kit
#
# It does NOT change how SSH logins work. That is step 1b, which you run from your own login
# once you have proven it works. Running this script twice is safe.
#
# Run:  bash /root/starvex-kit/steps/01a-first-login.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

ADMIN_KEY="$KIT_DIR/keys/admin.pub"
[[ -s "$ADMIN_KEY" ]] || die "keys/admin.pub is missing from the kit."
ssh-keygen -lf "$ADMIN_KEY" >/dev/null 2>&1 || die "keys/admin.pub is not a valid SSH public key."

say "Step 1a · 1 of 8 · Installing all updates and the security tools (a few minutes)"
apt_quiet update
apt_quiet full-upgrade
apt_quiet install ufw fail2ban python3-systemd unattended-upgrades needrestart lynis locales ca-certificates
ok "System up to date. Installed: firewall (ufw), fail2ban, automatic updates, Lynis."

say "Step 1a · 2 of 8 · Clock: UTC, kept right automatically"
timedatectl set-timezone Etc/UTC
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: time sync not touched"
else
  if ! timedatectl set-ntp true 2>/dev/null; then
    apt_quiet install chrony
    timedatectl set-ntp true
  fi
  ok "Time zone $(timedatectl show -p Timezone --value); automatic time sync on."
fi

say "Step 1a · 3 of 8 · Language setting the databases will use (en_US.UTF-8)"
if ! locale -a 2>/dev/null | grep -qix 'en_US.utf8'; then
  locale-gen en_US.UTF-8 >/dev/null
fi
ok "en_US.UTF-8 is available."

say "Step 1a · 4 of 8 · Server name: $SERVER_FQDN"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: server name not changed"
else
  hostnamectl set-hostname "$SERVER_SHORT"
  if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $SERVER_FQDN $SERVER_SHORT/" /etc/hosts
  else
    printf '127.0.1.1 %s %s\n' "$SERVER_FQDN" "$SERVER_SHORT" >> /etc/hosts
  fi
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    install_file files/cloud/99-starvex.cfg /etc/cloud/cloud.cfg.d/99-starvex.cfg 0644
  fi
  ok "Name set to $SERVER_SHORT ($SERVER_FQDN). It stays after a restart."
fi

say "Step 1a · 5 of 8 · Swap: 4 GB of emergency memory on disk"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: swap not touched"
elif swapon --noheadings --show=NAME | grep -q .; then
  ok "Swap is already on: $(swapon --noheadings --show=NAME,SIZE | xargs)"
else
  fallocate -l 4G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  ok "4 GB swap file on, and switched on at every start."
fi

say "Step 1a · 6 of 8 · System log: kept across restarts, at most 2 GB"
install_file files/journald/90-starvex.conf /etc/systemd/journald.conf.d/90-starvex.conf 0644
systemctl restart systemd-journald
journalctl --flush >/dev/null 2>&1 || true
ok "Done."

say "Step 1a · 7 of 8 · Your own admin login: $ADMIN_USER"
getent group "$SSH_GROUP" >/dev/null || groupadd --system "$SSH_GROUP"
if id "$ADMIN_USER" >/dev/null 2>&1; then
  ok "The login $ADMIN_USER already exists."
else
  useradd --create-home --shell /bin/bash --comment "Ehsan (server administrator)" "$ADMIN_USER"
  ok "The login $ADMIN_USER is created."
fi
usermod -aG sudo,"$SSH_GROUP" "$ADMIN_USER"
install -d -m 0700 -o "$ADMIN_USER" -g "$ADMIN_USER" "/home/$ADMIN_USER/.ssh"
install -m 0600 -o "$ADMIN_USER" -g "$ADMIN_USER" "$ADMIN_KEY" "/home/$ADMIN_USER/.ssh/authorized_keys"
ok "Your key ($(ssh-keygen -lf "$ADMIN_KEY" | awk '{print $2}')) can log in as $ADMIN_USER."

if [[ "$(passwd -S "$ADMIN_USER" | awk '{print $2}')" == "P" ]]; then
  ok "$ADMIN_USER already has a password."
elif [[ $TEST_MODE == 1 ]]; then
  echo "$ADMIN_USER:${STARVEX_TEST_PASSWORD:?test mode needs STARVEX_TEST_PASSWORD}" | chpasswd
  warn "test mode: test password set for $ADMIN_USER"
else
  cat <<EOF

    Choose the password for $ADMIN_USER now. The server asks for it whenever a command
    starts with "sudo". Keep it somewhere safe. Make it different from your key passphrase
    and from the root password.

    Nothing shows on screen while you type: type it, press Enter, then type it again.

EOF
  until passwd "$ADMIN_USER"; do warn "That didn't work (the two didn't match, or it was too simple). Try again."; done
fi

say "Step 1a · 8 of 8 · Root password (only for HostAfrica's web console)"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: root password not touched"
else
  cat <<EOF

    The current root password is the one HostAfrica made, and their panel can show it.
    After step 1b root can no longer log in over SSH at all; this password is then only
    for the HostAfrica web console, in an emergency.
    Use letters, numbers and dashes only: the web console may type symbols wrongly.

EOF
  read -r -p "    Set a new root password now? [Y/n] " answer
  if [[ ! "${answer:-Y}" =~ ^[Nn] ]]; then
    echo "    Nothing shows on screen while you type."
    until passwd root; do warn "That didn't work. Try again."; done
  else
    warn "Root password left as it was. The check will remind you."
  fi
fi

say "Installing the check tool, and a copy of this kit for step 1b"
install_kit_and_checks
ok "starvex-check installed; kit copied to /opt/starvex-kit."

cat <<EOF

${C_OK}Step 1a finished.${C_OFF} Nothing about SSH logins has changed yet.

  KEEP THIS WINDOW OPEN. Now prove that your own login works:

  1. Open a NEW Windows Terminal window on your PC and run:

        ssh -i "\$env:USERPROFILE\.ssh\vds_admin" $ADMIN_USER@$SERVER_IP

     You should end up at a prompt ending in \$, like:   $ADMIN_USER@$SERVER_SHORT:~\$

  2. In that NEW window, run:

        sudo bash /opt/starvex-kit/steps/01b-lockdown.sh

     It asks for the $ADMIN_USER password you just chose.

  If anything goes wrong in the new window, come back to THIS one: you are still root here.

EOF
