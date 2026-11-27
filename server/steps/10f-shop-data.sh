#!/usr/bin/env bash
# STARVEX step 10f: put the Bite & Delight shop's data from Azure onto this server.
#
# Takes the folder your PC's  deploy\vds\send-data.ps1  (Bite & Delight project) filled here, normally ~/bnd-move:
#   bite_delight.sql  the Azure database (mysqldump, from deploy\azure\backup-databases.ps1)
#   data.zip          the shop's /home/data from Azure: the food and cake photos (uploads) and the privacy files
#   shop-bnd.env      the shop's settings from Azure, one NAME='value' per line (without the database ones)
#   SHA256SUMS        the checksums your PC made of those three
# and:
#   1. checks the three files against the checksums
#   2. writes the settings into /etc/starvex/shop-bnd.env (root only) with a NEW password for the website's database
#      account, and the privacy job's account and NEW password into /etc/starvex/shop-bnd-privacy.env (the website
#      never sees that one); APP_SECRET and DATA_ENCRYPTION_KEY must be Azure's (customers' sign-ins and their
#      encrypted details)
#   3. loads the dump into dbshopping_bite_and_delight as MySQL's root (through the socket), and makes the two
#      accounts bnd_app and bnd_privacy@127.0.0.1 with those passwords and no rights yet: your PC's
#      deploy\vds\deploy.ps1 brings the database up to date (migrate) and then gives them their table rights (grants)
#   4. puts the photos into /srv/shop-bnd/shared/uploads (the shop's own)
#   5. installs the shop's service settings and its nightly privacy job (00:00 UTC, before the backup)
#   6. starts the shop again (the test app until the real shop is deployed)
#   7. deletes the folder: it holds the shop's keys and customers' personal information
# It refuses to run over a live shop (that would replace its live data) unless --replace-live is added.
#
# Run:  sudo bash /opt/starvex-kit/steps/10f-shop-data.sh ~/bnd-move
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly APP=shop-bnd DB=dbshopping_bite_and_delight APP_USER=bnd_app PRIVACY_USER=bnd_privacy
readonly DIR=${1:-}
readonly REPLACE_LIVE=${2:-}
readonly ENV_FILE=/etc/starvex/shop-bnd.env PRIVACY_ENV=/etc/starvex/shop-bnd-privacy.env
readonly SHARED=/srv/shop-bnd/shared
readonly FILES=(bite_delight.sql data.zip shop-bnd.env)

[[ -n $DIR ]] || die "say which folder holds the files. Usage: $0 ~/bnd-move"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the Bite & Delight project's  deploy\\vds\\send-data.ps1  first."
for f in "${FILES[@]}" SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the Bite & Delight project's  deploy\\vds\\send-data.ps1  again."
done
id "$APP" >/dev/null 2>&1 && [[ -d $SHARED ]] || die "the shop has no place on this server yet. Step 7 comes first."
systemctl is-active --quiet mysql || die "MySQL is not running. Step 3 comes first."
my() { mysql --protocol=socket -uroot -N -B "$@"; }
[[ $(my -e "SELECT COUNT(*) FROM mysql.user WHERE user = 'bnd_admin' AND host = '127.0.0.1'") == 1 ]] || die "the login bnd_admin does not exist. Step 4 comes first."
if [[ -e /var/lib/starvex/live/$APP && $REPLACE_LIVE != --replace-live ]]; then
  die "the shop is live on this server. This would replace its live data with the copy in $DIR.
         If that is really what you want, add --replace-live (after a backup:  sudo systemctl start starvex-backup)."
fi

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chmod 700 "$WORK"

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 1 of 7 · The files match what your PC sent"
for f in "${FILES[@]}"; do
  grep -qE "^[0-9a-f]{64}  $f\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $f. Send the files again."
done
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "a file differs from what your PC sent (checksum above). Send the files again."
head -c 2000 "$DIR/bite_delight.sql" | grep -q '^-- MySQL dump' || die "bite_delight.sql is not a mysqldump file."
! grep -qE '^(CREATE DATABASE|USE |GRANT |CREATE USER|DROP USER|ALTER USER)' "$DIR/bite_delight.sql" \
  || die "bite_delight.sql holds statements beyond one database's tables (CREATE DATABASE, USE or accounts). It is not the copy expected."
ok "bite_delight.sql ($(du -h "$DIR/bite_delight.sql" | cut -f1)), data.zip ($(du -h "$DIR/data.zip" | cut -f1)) and shop-bnd.env match their checksums."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 2 of 7 · The shop's settings (root only), with new database passwords"
python3 -I - "$DIR/shop-bnd.env" "$WORK/env" "$WORK/privacy.env" "$WORK/accounts.sql" "$APP_USER" "$PRIVACY_USER" <<'PY' \
  || die "shop-bnd.env cannot be used (reason above). Nothing was changed."
import base64, re, secrets, string, sys
src, env_out, privacy_out, sql_out, app_user, privacy_user = sys.argv[1:7]
# Set by this server (the service file, or here), never by Azure's settings.
drop = re.compile(r"^(DB_HOST|DB_PORT|DB_NAME|DB_USER|DB_PASSWORD|DB_SSL|DB_SSL_CA|DB_APP_HOST|DB_ADMIN_.*|DB_PRIVACY_.*|DB_ACCOUNTS_MANAGED|"
                  r"UPLOAD_DIR|PRIVACY_DIR|MAIL_DROP_DIR|ADMIN_DIST_DIR|SERVER_DIR|API_HOST|API_PORT|PORT|NODE_ENV|TRUST_PROXY|HOME|"
                  r"WEBSITE_(?!URL$).*|WEBSITES_.*|SCM_.*|APPSETTING_.*|APPINSIGHTS.*|APPLICATIONINSIGHTS.*|ApplicationInsights.*|"
                  r"XDT_.*|DIAGNOSTICS_.*|ENABLE_ORYX_BUILD|PRE_BUILD_.*|POST_BUILD_.*)$")
kept, dropped, seen = [], [], set()
for n, line in enumerate(open(src, encoding="utf-8"), 1):
    line = line.rstrip("\n")
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    m = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)='([^'\\\r\n]*)'", line)
    if not m:
        sys.exit(f"line {n} is not NAME='value' (a value may not hold a quote, a backslash or a line break)")
    name, value = m.groups()
    if name in seen:
        sys.exit(f"{name} is set twice")
    seen.add(name)
    (dropped if drop.match(name) else kept).append((name, value))
settings = dict(kept)
for key in ("APP_SECRET", "DATA_ENCRYPTION_KEY"):
    try:
        good = len(base64.b64decode(settings.get(key, ""), validate=True)) == 32
    except Exception:
        good = False
    if not good:
        sys.exit(f"{key} is missing or is not 32 bytes of base64. Without Azure's value customers' sign-ins and their encrypted details are lost.")
for key in ("WEBSITE_URL", "ADMIN_URL"):
    if not settings.get(key, "").startswith("https://"):
        sys.exit(f"{key} is missing or not https:// (the shop refuses to start without it)")
alphabet = string.ascii_letters + string.digits
app_pw = "".join(secrets.choice(alphabet) for _ in range(40))
privacy_pw = "".join(secrets.choice(alphabet) for _ in range(40))
with open(env_out, "w", encoding="utf-8") as f:
    for name, value in kept:
        f.write(f"{name}='{value}'\n")
    f.write(f"DB_PASSWORD='{app_pw}'\n")
with open(privacy_out, "w", encoding="utf-8") as f:
    f.write(f"DB_PRIVACY_USER='{privacy_user}'\nDB_PRIVACY_PASSWORD='{privacy_pw}'\n")
with open(sql_out, "w", encoding="utf-8") as f:
    for user, pw in ((app_user, app_pw), (privacy_user, privacy_pw)):
        f.write(f"CREATE USER IF NOT EXISTS '{user}'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '{pw}';\n")
        f.write(f"ALTER USER '{user}'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '{pw}';\n")
print("    kept:    " + ", ".join(n for n, _ in kept))
if dropped:
    print("    dropped: " + ", ".join(n for n, _ in dropped) + "  (this server sets its own)")
PY
{
  printf '%s\n' "# STARVEX: the Bite & Delight shop's settings and secrets, one NAME='value' per line. Written by step 10f from" \
                "# Azure's app settings ($(date -u '+%Y-%m-%d %H:%M') UTC), with a new password for its database account." \
                "# systemd reads it as root when the shop starts; the shop itself cannot. The VDS's own values (database," \
                "# folders, port, proxy) are in /etc/systemd/system/shop-bnd.service. After a change:  sudo systemctl restart shop-bnd"
  cat "$WORK/env"
} > "$WORK/env.final"
{
  printf '%s\n' "# STARVEX: the Bite & Delight privacy job's own database account (step 10f). Only shop-bnd-privacy@.service" \
                "# reads this file; the website never sees it."
  cat "$WORK/privacy.env"
} > "$WORK/privacy.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
install -o root -g root -m 0600 "$WORK/privacy.final" "$PRIVACY_ENV"
ok "$ENV_FILE and $PRIVACY_ENV written (600 root), with Azure's APP_SECRET and DATA_ENCRYPTION_KEY and two new passwords."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 3 of 7 · Loading the Azure copy into $DB, and the two accounts"
systemctl stop "$APP.service" shop-bnd-privacy.timer 2>/dev/null || true
my -e "DROP DATABASE IF EXISTS \`$DB\`; CREATE DATABASE \`$DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci"
if ! mysql --protocol=socket -uroot "$DB" < "$DIR/bite_delight.sql" 2>"$WORK/import.err"; then
  my -e "DROP DATABASE IF EXISTS \`$DB\`; CREATE DATABASE \`$DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci"
  die "the import stopped (the database is empty again): $(head -n 3 "$WORK/import.err")"
fi
mysql --protocol=socket -uroot < "$WORK/accounts.sql"
read -r tables migrations <<<"$(my -e "SELECT (SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$DB'),
                                             (SELECT COUNT(*) FROM \`$DB\`.schema_migration)")"
(( tables > 0 )) || die "the database holds no tables after the import. Is this the right copy?"
ok "$tables tables loaded; $migrations scripts already applied on Azure ($(my -e "SELECT REPLACE(MAX(file_name), 'migrations/', '') FROM \`$DB\`.schema_migration WHERE file_name LIKE 'migrations/%'") is the newest)."
global=$(my -e "SELECT COUNT(*) FROM mysql.user WHERE user IN ('$APP_USER', '$PRIVACY_USER') AND host = '127.0.0.1'
                  AND 'Y' IN (Select_priv, Insert_priv, Update_priv, Delete_priv, Create_priv, Drop_priv, Super_priv, File_priv,
                              Grant_priv, Create_user_priv, Process_priv, Shutdown_priv, Reload_priv)")
(( global == 0 )) || die "$APP_USER or $PRIVACY_USER holds rights on every database. Send me this screen."
ok "Accounts $APP_USER and $PRIVACY_USER@127.0.0.1 ready (new passwords, no server-wide rights). Their table rights come from deploy\\vds\\deploy.ps1 (grants)."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 4 of 7 · The photos into $SHARED/uploads"
for d in uploads privacy; do
  if [[ -d $SHARED/$d ]] && [[ -n $(ls -A "$SHARED/$d" 2>/dev/null) ]]; then
    aside="$SHARED/$d.replaced-$(date -u +%Y%m%dT%H%M%SZ)"
    mv -- "$SHARED/$d" "$aside"
    warn "$d already held files; they are kept aside in $aside (delete it once the shop works)."
  fi
done
python3 -I - "$DIR/data.zip" "$SHARED" <<'PY' || die "data.zip cannot be unpacked safely (reason above)."
import os, stat, sys, zipfile
src, dest = sys.argv[1:3]
dest = os.path.realpath(dest)
count = size = 0
with zipfile.ZipFile(src) as z:
    bad = z.testzip()
    if bad:
        sys.exit(f"{bad} is damaged")
    for info in z.infolist():
        name = info.filename.replace("\\", "/")
        parts = name.split("/")
        if name.startswith("/") or ".." in parts or stat.S_ISLNK(info.external_attr >> 16):
            sys.exit(f"{info.filename}: not a plain path inside the folder")
        if parts[0] not in ("uploads", "privacy"):
            print(f"    skipped {info.filename} (not uploads/ or privacy/)")
            continue
        target = os.path.realpath(os.path.join(dest, name))
        if not target.startswith(dest + os.sep):
            sys.exit(f"{info.filename}: lands outside the shared folder")
        if name.endswith("/"):
            os.makedirs(target, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(info) as s, open(target, "wb") as d:
            while chunk := s.read(1 << 20):
                d.write(chunk)
        count += 1
        size += info.file_size
print(f"    {count} files, {size / 1048576:.1f} MB")
PY
install -d -o "$APP" -g "$APP" -m 0750 "$SHARED/uploads" "$SHARED/privacy" "$SHARED/var" "$SHARED/var/emails"
chown -R "$APP:$APP" "$SHARED/uploads" "$SHARED/privacy"
find "$SHARED/uploads" "$SHARED/privacy" -type d -exec chmod 0750 {} +
find "$SHARED/uploads" "$SHARED/privacy" -type f -exec chmod 0640 {} +
ok "$(find "$SHARED/uploads" -type f | wc -l) photos and files in $SHARED/uploads (the shop's own: 750/640 $APP)."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 5 of 7 · The shop's service settings and its nightly privacy job"
install_file files/systemd/shop-bnd.service /etc/systemd/system/shop-bnd.service 0644
install_file files/systemd/shop-bnd-privacy@.service /etc/systemd/system/shop-bnd-privacy@.service 0644
install_file files/systemd/shop-bnd-privacy.timer /etc/systemd/system/shop-bnd-privacy.timer 0644
install_file files/systemd/20-sandbox.conf /etc/systemd/system/shop-bnd-privacy@.service.d/20-sandbox.conf 0644
systemctl daemon-reload
systemctl enable --now shop-bnd-privacy.timer >/dev/null 2>&1
ok "Privacy job: every night $(systemctl show shop-bnd-privacy.timer -p TimersCalendar --value | grep -oE 'OnCalendar=[^;]*' | head -1 | sed 's/OnCalendar=//'), as $APP with the privacy account only; it waits for the real shop."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 6 of 7 · Starting the shop again"
systemctl start "$APP.service"
sleep 3
if [[ ! -e /srv/$APP/current ]]; then
  ok "No release of the shop yet: it starts with its first deploy (deploy\\vds\\deploy.ps1)."
elif [[ -f /srv/$APP/current/CANARY ]]; then
  ok "The shop runs its test app until the real shop is deployed (deploy\\vds\\deploy.ps1)."
elif systemctl is-active --quiet "$APP.service"; then
  ok "The shop runs release $(readlink "/srv/$APP/current" | sed 's#releases/##') (give its accounts their rights: deploy\\vds\\deploy.ps1)."
else
  warn "The shop did not stay up. Its accounts get their table rights from deploy\\vds\\deploy.ps1; then: sudo systemctl restart $APP"
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10f · 7 of 7 · Deleting $DIR (it holds the shop's keys and customers' personal information)"
for f in "${FILES[@]}" SHA256SUMS; do shred -u -- "$DIR/$f" 2>/dev/null || rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the four from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10f finished.${C_OFF} The shop's database, settings, photos and privacy job are in place.
Next, on your PC (Bite & Delight project folder):
  1. In a second PowerShell window, open the tunnel and leave it open:   ssh -N -L 13306:127.0.0.1:3306 vds
  2. .\\deploy\\vds\\deploy.ps1      (builds, brings the database up to date, gives the accounts their rights, sends)
Then here, once:  sudo systemctl start shop-bnd-privacy@reapply      (after a restore: deletes again whoever was deleted since)

EOF
