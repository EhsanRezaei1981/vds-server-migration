#!/usr/bin/env bash
# STARVEX step 7: where the apps will live, with no real app yet.
#
#   Folders     /srv/<app>: releases/ (code, written by deploy, read-only to the app), current (link to the
#               live release), shared/ (the only place the app may write, closed to everyone else)
#   Secrets     /etc/starvex/<app>.env: root only; systemd reads it, the app itself cannot. Empty for now:
#               step 10 fills them in from your password manager.
#   Services    one sandboxed systemd service per app, plus the rehearsal guard (no internet for the apps)
#   deploy      an SSH login that can only run the release tool, which can only restart the app services
#   backup-pull an SSH login that can only read /var/backups/starvex over sftp
#
# Nothing listens on the network until you deploy the test apps (canaries) from your PC afterwards.
# Running it twice is safe: secret files that already exist are never touched.
#
# Run:  sudo bash /opt/starvex-kit/steps/07-app-hosting.sh
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/apps.sh"
require_root
require_ubuntu_2604

readonly DEPLOY_USER=deploy
readonly BACKUP_USER=backup-pull
readonly KEY_DIR=/etc/ssh/starvex-keys
readonly BACKUP_ROOT=/var/backups/starvex
readonly RELEASE_TOOL=/usr/local/sbin/starvex-release
mapfile -t APPS < <(app_names)

for need in dotnet node caddy curl python3 flock; do
  command -v "$need" >/dev/null || die "$need is missing. Steps 5 and 6 come before step 7."
done
for u in iam pavex sprout shop-bnd shop-rpc; do id "$u" >/dev/null 2>&1 || die "Linux account $u is missing. Step 4 comes before step 7."; done
for k in deploy backup; do
  [[ -s $KIT_DIR/keys/$k.pub ]] || die "the kit is missing keys/$k.pub (your PC's vds_$k.pub)."
  ssh-keygen -lf "$KIT_DIR/keys/$k.pub" >/dev/null 2>&1 || die "keys/$k.pub is not a valid public key."
done

# install_text <destination> <mode> <owner:group>: installs what arrives on stdin, keeping a copy of what it replaces
install_text() {
  local tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if [[ -f $1 ]] && ! cmp -s "$tmp" "$1"; then
    install -d -m 0700 "$BACKUP_DIR"
    cp -a "$1" "$BACKUP_DIR/$(tr '/' '_' <<<"${1#/}").$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  install -o "${3%%:*}" -g "${3#*:}" -m "$2" "$tmp" "$1"
  rm -f "$tmp"
}

say "Step 7 · 1 of 7 · Linux accounts"
for app in "${APPS[@]}"; do
  if id "$app" >/dev/null 2>&1; then
    ok "$app already exists."
  else
    useradd --system --user-group --no-create-home --home-dir "/srv/$app" --shell /usr/sbin/nologin --comment "STARVEX app $app" "$app"
    ok "$app created (no shell, no password, cannot log in)."
  fi
done
if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  # A shell is needed only because SSH starts the release tool through it. The password stays locked.
  useradd --system --user-group --no-create-home --home-dir /srv --shell /bin/sh --comment "STARVEX deploy (release tool only)" "$DEPLOY_USER"
fi
# deploy writes the apps' code, so it belongs to each app's group (code is shared through the group, read-only).
# The apps' data folders are closed to the group, so deploy never sees app data.
usermod -a -G "$SSH_GROUP,$(IFS=,; echo "${APPS[*]}")" "$DEPLOY_USER"
ok "deploy: may log in with the deploy key only, and only to run the release tool."
if ! id "$BACKUP_USER" >/dev/null 2>&1; then
  useradd --system --user-group --no-create-home --home-dir / --shell /usr/sbin/nologin --comment "STARVEX backup pull (read-only sftp)" "$BACKUP_USER"
fi
usermod -a -G "$SSH_GROUP" "$BACKUP_USER"
ok "backup-pull: may log in with the backup key only, read-only, inside $BACKUP_ROOT."

say "Step 7 · 2 of 7 · Folders for each app"
for app in "${APPS[@]}"; do
  install -d -o "$DEPLOY_USER" -g "$app" -m 0750 "/srv/$app"
  install -d -o "$DEPLOY_USER" -g "$app" -m 2750 "/srv/$app/releases"
  install -d -o "$app" -g "$app" -m 0700 "/srv/$app/shared"
  install -d -o "$app" -g "$app" -m 0750 "/srv/$app/shared/home" "/srv/$app/shared/var"
done
ok "/srv/<app>: code by deploy (read-only to the app), shared/ for the app alone. $(printf '%s ' "${APPS[@]}")"

say "Step 7 · 3 of 7 · Secret files (root only)"
install -d -o root -g root -m 0700 /etc/starvex
for app in "${APPS[@]}"; do
  f=/etc/starvex/$app.env
  if [[ ! -e $f ]]; then
    printf '%s\n' \
      "# STARVEX: secrets and connection settings for $app, one NAME=value per line (no quotes, no spaces around =)." \
      "# systemd reads this file (as root) when $app.service starts; the $app account itself cannot read it." \
      "# Step 10 fills it in from your password manager. After a change:  sudo systemctl restart $app" >"$f"
    ok "$f created (empty; step 10 fills it in)."
  else
    ok "$f exists; its content is kept."
  fi
  chown root:root "$f"
  chmod 0600 "$f"
done

say "Step 7 · 4 of 7 · The release tool"
install -d -m 0755 /usr/local/lib/starvex
install_file lib/apps.sh /usr/local/lib/starvex/apps.sh 0644
install_file bin/starvex-release "$RELEASE_TOOL" 0755
bash -n "$RELEASE_TOOL" || die "the release tool does not parse. Send me this screen."
sudoers_tmp="$(mktemp)"
cp "$KIT_DIR/files/sudoers/starvex-deploy" "$sudoers_tmp"
visudo -cf "$sudoers_tmp" >/dev/null 2>&1 || { rm -f "$sudoers_tmp"; die "the sudo rule for deploy does not validate. Nothing was installed."; }
rm -f "$sudoers_tmp"
for app in "${APPS[@]}"; do
  grep -q "/usr/bin/systemctl restart $app.service" "$KIT_DIR/files/sudoers/starvex-deploy" \
    || die "the sudo rule for deploy does not cover $app. Send me this screen."
done
install_file files/sudoers/starvex-deploy /etc/sudoers.d/starvex-deploy 0440
ok "$RELEASE_TOOL installed; deploy may restart the app services with sudo, nothing else."

say "Step 7 · 5 of 7 · The app services (sandboxed, internet blocked for the rehearsal)"
for app in "${APPS[@]}"; do
  install_file "files/systemd/$app.service" "/etc/systemd/system/$app.service" 0644
  install_file files/systemd/20-sandbox.conf "/etc/systemd/system/$app.service.d/20-sandbox.conf" 0644
  # The rehearsal guard (no internet), except for an app that is live (steps/10b-go-live.sh marked it).
  if [[ -e /var/lib/starvex/live/$app ]]; then
    rm -f "/etc/systemd/system/$app.service.d/90-rehearsal-guard.conf"
  else
    install_file files/systemd/90-rehearsal-guard.conf "/etc/systemd/system/$app.service.d/90-rehearsal-guard.conf" 0644
  fi
done
systemctl daemon-reload
for app in "${APPS[@]}"; do
  bad="$(systemd-analyze verify "/etc/systemd/system/$app.service" 2>&1 | grep -E "$app\.service|20-sandbox|90-rehearsal" || true)"
  [[ -z $bad ]] || die "systemd does not accept $app.service: $bad"
  systemctl enable "$app.service" >/dev/null 2>&1
done
ok "$(printf '%s ' "${APPS[@]}")installed and enabled. Each starts once its first release is deployed."

say "Step 7 · 6 of 7 · The backup folder (read-only for backup-pull)"
install -d -o root -g "$BACKUP_USER" -m 0750 "$BACKUP_ROOT"
install_text "$BACKUP_ROOT/README.txt" 0640 "root:$BACKUP_USER" <<'EOF'
STARVEX backups. From step 8 the nightly encrypted backups appear here, one folder per night.
This login can read them; it cannot change or delete anything.
EOF
ok "$BACKUP_ROOT: owned by root, readable by backup-pull, writable by nobody else."

say "Step 7 · 7 of 7 · SSH: the deploy and backup-pull logins"
install -d -o root -g root -m 0755 "$KEY_DIR"
install_text "$KEY_DIR/$DEPLOY_USER" 0644 root:root <<<"restrict,command=\"$RELEASE_TOOL\" $(head -n 1 "$KIT_DIR/keys/deploy.pub")"
install_text "$KEY_DIR/$BACKUP_USER" 0644 root:root <<<"restrict $(head -n 1 "$KIT_DIR/keys/backup.pub")"
install_file files/ssh/03-starvex-logins.conf /etc/ssh/sshd_config.d/03-starvex-logins.conf 0644
undo_ssh() { rm -f /etc/ssh/sshd_config.d/03-starvex-logins.conf; }
if ! sshd_error="$(sshd -t 2>&1)"; then
  undo_ssh
  die "SSH's own self-test rejected the new logins, so I removed them again. Details: $sshd_error"
fi
as_deploy="$(sshd -T -C "user=$DEPLOY_USER,host=pc,addr=203.0.113.1")"
as_backup="$(sshd -T -C "user=$BACKUP_USER,host=pc,addr=203.0.113.1")"
as_you="$(sshd -T -C "user=$ADMIN_USER,host=pc,addr=203.0.113.1")"
grep -qx "forcecommand $RELEASE_TOOL" <<<"$as_deploy" && grep -qx 'permittty no' <<<"$as_deploy" \
  && grep -qx "authorizedkeysfile $KEY_DIR/%u" <<<"$as_deploy" \
  && grep -qx "chrootdirectory $BACKUP_ROOT" <<<"$as_backup" && grep -qx 'forcecommand internal-sftp -R' <<<"$as_backup" \
  && grep -qx 'forcecommand none' <<<"$as_you" && grep -qx 'allowtcpforwarding local' <<<"$as_you" \
  || { undo_ssh; die "the new SSH logins did not come out as intended, so I removed them again. Send me this screen."; }
systemctl try-restart ssh.service
ok "deploy runs the release tool only; backup-pull reads $BACKUP_ROOT only; your own login is unchanged."

cat <<EOF

${C_OK}Step 7 finished.${C_OFF} The apps' places are ready; nothing new listens on the network yet.
Next, put the test apps (canaries) in those places. They report, from inside each sandbox, what an app can
and cannot do:

  1. On your PC (PowerShell):      G:\\STARVEX\\Projects\\Server\\canary\\deploy-canaries.ps1
  2. Here:                         sudo reboot
  3. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 7
  4. Then:                         ssh vds        and then        sudo starvex-check all

EOF
