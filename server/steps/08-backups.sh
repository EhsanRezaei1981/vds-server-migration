#!/usr/bin/env bash
# STARVEX step 8: the nightly encrypted backup.
#
#   What     every PostgreSQL and MySQL database, the websites' SQLite databases, and every app's shared folder
#            (photos, project files, key ring), each streamed through age to your backup key's PUBLIC half
#   When     every night at 00:30 UTC (a systemd timer); this step also runs the first one right now
#   Where    /var/backups/starvex/<YYYY-MM-DD_HHMM>/, readable only by the backup-pull login (read-only sftp),
#            the newest 14 nights kept. Your PC fetches them with pc\pull-backups.ps1.
#   Alarm    healthchecks.io hears when a night starts, succeeds or fails; a night without news emails you
#
# The private key that opens the backups is never on this server. Secrets (/etc/starvex) are never backed up.
# It asks for the healthchecks.io ping URL the first time (Enter skips it). Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/08-backups.sh
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/apps.sh"
require_root
require_ubuntu_2604

readonly ROOT=/var/backups/starvex
readonly ENV_FILE=/etc/starvex/backup.env
readonly RECIPIENT_KIT=keys/backup-age.txt
readonly RECIPIENT_FILE=/usr/local/lib/starvex/backup-age.txt
readonly PRIVATE_KEY_RE='AGE-SECRET-KEY-1[0-9A-Z]{58}'

for need in age curl sqlite3 pg_lsclusters mysql mysqldump flock; do
  command -v "$need" >/dev/null || die "$need is missing. Steps 2 to 5 come before step 8."
done
id backup-pull >/dev/null 2>&1 && [[ -d $ROOT ]] || die "the backup-pull login or $ROOT is missing. Step 7 comes before step 8."
[[ -f /usr/local/lib/starvex/apps.sh ]] || die "the app list is missing. Step 7 comes before step 8."

say "Step 8 · 1 of 4 · The backup key's public half"
recipient="$(head -n 1 "$KIT_DIR/$RECIPIENT_KIT" 2>/dev/null | tr -d '[:space:]')"
[[ $recipient =~ ^age1[0-9a-z]{58}$ ]] || die "the kit's $RECIPIENT_KIT does not hold an age1... public key."
printf 'test' | age -r "$recipient" -o /dev/null || die "age does not accept $recipient as a key. Send me this screen."
install_file "$RECIPIENT_KIT" "$RECIPIENT_FILE" 0644
ok "Backups will be encrypted to $recipient (its private half stays with you)."
# The private half must never be here. Look for one anywhere it could have been copied by mistake.
found="$(grep -rIlE "$PRIVATE_KEY_RE" /etc /root /home /srv /var/backups /opt /usr/local 2>/dev/null | head -n 5 || true)"
[[ -z $found ]] || die "a PRIVATE age key is on this server: $found. Delete it (it must only be on your side), then run this again."
ok "No private backup key anywhere on this server."

say "Step 8 · 2 of 4 · The missed-backup alarm (healthchecks.io)"
current="$(sed -n 's/^HC_PING_URL=//p' "$ENV_FILE" 2>/dev/null | tail -n 1 || true)"
if [[ -n $current ]]; then
  ok "Already set (${current:0:28}...); kept."
else
  url=""
  if [[ $TEST_MODE == 1 ]]; then
    url="${STARVEX_TEST_HC_URL:-}"
  else
    echo "    Paste the ping URL of your healthchecks.io check (https://hc-ping.com/...)."
    echo "    Nothing shows while you paste. Press Enter alone to add it later."
    read -r -s -p "    Ping URL: " url; echo
  fi
  url="$(tr -d '[:space:]' <<<"$url")"
  if [[ -z $url ]]; then
    warn "No alarm for now: run this step again to add it. Until then a missed night goes unnoticed."
  elif [[ $url =~ ^https://hc-ping\.com/[A-Za-z0-9/_-]+$ || ( $TEST_MODE == 1 && $url =~ ^http://127\.0\.0\.1:[0-9]+/ ) ]]; then
    install -d -o root -g root -m 0700 /etc/starvex
    install -o root -g root -m 0600 /dev/null "$ENV_FILE"
    printf '# STARVEX step 8: where the nightly backup reports to (healthchecks.io). Root only.\nHC_PING_URL=%s\n' "$url" > "$ENV_FILE"
    ok "Alarm address saved in $ENV_FILE (root only)."
  else
    die "that is not a healthchecks.io ping URL (it starts with https://hc-ping.com/). Nothing was changed."
  fi
fi
[[ ! -e $ENV_FILE ]] || { chown root:root "$ENV_FILE"; chmod 0600 "$ENV_FILE"; }

say "Step 8 · 3 of 4 · The backup program and its nightly timer"
install_file bin/starvex-backup /usr/local/sbin/starvex-backup 0755
bash -n /usr/local/sbin/starvex-backup || die "the backup program does not parse. Send me this screen."
install_file files/systemd/starvex-backup.service /etc/systemd/system/starvex-backup.service 0644
install_file files/systemd/starvex-backup.timer /etc/systemd/system/starvex-backup.timer 0644
systemctl daemon-reload
bad="$(systemd-analyze verify /etc/systemd/system/starvex-backup.service /etc/systemd/system/starvex-backup.timer 2>&1 | grep -E 'starvex-backup' || true)"
[[ -z $bad ]] || die "systemd does not accept the backup units: $bad"
systemctl enable --now starvex-backup.timer >/dev/null 2>&1
ok "Every night at 00:30 UTC; next: $(systemctl show starvex-backup.timer -p NextElapseUSecRealtime --value)."

say "Step 8 · 4 of 4 · The first backup, now"
if ! systemctl start starvex-backup.service; then
  journalctl -u starvex-backup -n 30 --no-pager -o cat || true
  die "the first backup failed (its log is above). Send me this screen."
fi
latest="$(find "$ROOT" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}' -printf '%f\n' | sort | tail -n 1)"
[[ -n $latest ]] || die "the backup ran but left no night folder. Send me: journalctl -u starvex-backup -n 40"
ok "$ROOT/$latest:"
sed -n '/^file\t/,$p' "$ROOT/$latest/MANIFEST.txt" | tail -n +2 | awk -F'\t' '{printf "          %-36s %9d bytes  %s\n", $1, $2, $3}'
journalctl -u starvex-backup -n 5 --no-pager -o cat | grep -E '^NOTE|ok,' | sed 's/^/          /' || true

cat <<EOF

${C_OK}Step 8 finished on the server.${C_OFF} Tonight at 00:30 UTC the next backup runs by itself.
Now on your PC:

  1. Fetch it, and let Windows fetch every night from now on:
       G:\\STARVEX\\Projects\\Server\\pc\\pull-backups.ps1 -Install
  2. Prove it opens (with Personal Vault unlocked; a passphrase-protected key asks for it once):
       G:\\STARVEX\\Projects\\Server\\pc\\restore-drill.ps1
  3. Restart the server once:        sudo reboot
  4. Wait 2 minutes, then:           G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 8
                                     ssh vds        and then        sudo starvex-check all

EOF
