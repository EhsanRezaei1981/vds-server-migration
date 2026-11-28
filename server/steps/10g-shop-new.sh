#!/usr/bin/env bash
# STARVEX step 10g: a NEW Makeline shop on this server (one codebase, a database per shop), with no data to bring:
# its owner fills it in from the admin area. First used for Royal Persian Carpets (shop-rpc), 28 Nov 2026.
#
# Takes the folder your PC's  deploy\vds\new-shop.ps1  (Bite & Delight project) filled here, normally ~/<app>-new:
#   <app>.env     the shop's settings, one NAME='value' per line: its two keys (made on your PC and saved there),
#                 its addresses and its email settings
#   SHA256SUMS    the checksum your PC made of it
# and:
#   1. checks the file against the checksum, and that the shop can start with it (keys, https addresses, real email)
#   2. writes it into /etc/starvex/<app>.env (root only) with a NEW password for the website's database account, and
#      the privacy job's account and NEW password into /etc/starvex/<app>-privacy.env (the website never sees that one)
#   3. makes the two accounts <code>_app and <code>_privacy@127.0.0.1 with those passwords and no rights yet, on the
#      shop's EMPTY database (step 4 made it): your PC's deploy\vds\deploy.ps1 builds the tables, says what the shop
#      sells, and gives the accounts their table rights
#   4. makes the shop's folders: photos, privacy list, emails
#   5. installs the shop's service settings and its nightly privacy job
#   6. deletes the folder: it holds the shop's keys
# It refuses a shop that is live, or whose database already has tables.
#
# Run:  sudo bash /opt/starvex-kit/steps/10g-shop-new.sh shop-rpc ~/shop-rpc-new
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly APP=${1:-}
readonly DIR=${2:-}
# app | database (step 4 made it) | account prefix | name (for messages)
case "$APP" in
  shop-rpc) DB=dbshopping_royalpersiancarpets; CODE=rpc; NAME="Royal Persian Carpets" ;;
  shop-bnd) die "Bite & Delight came from Azure with its data (step 10f); this step is for a new shop." ;;
  *) die "say which new shop: $0 shop-rpc ~/shop-rpc-new" ;;
esac
readonly DB CODE NAME APP_USER=${CODE}_app PRIVACY_USER=${CODE}_privacy ADMIN_USER=${CODE}_admin
readonly ENV_FILE=/etc/starvex/$APP.env PRIVACY_ENV=/etc/starvex/$APP-privacy.env
readonly SHARED=/srv/$APP/shared

[[ -n $DIR ]] || die "say which folder holds the file. Usage: $0 $APP ~/$APP-new"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the Bite & Delight project's  deploy\\vds\\new-shop.ps1  first."
for f in "$APP.env" SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the Bite & Delight project's  deploy\\vds\\new-shop.ps1  again."
done
id "$APP" >/dev/null 2>&1 && [[ -d $SHARED ]] || die "$APP has no place on this server yet. Steps 4 and 7 come first (after the kit update)."
[[ -f /etc/systemd/system/$APP.service ]] || die "$APP.service is not installed. Step 7 comes first (after the kit update)."
systemctl is-active --quiet mysql || die "MySQL is not running. Step 3 comes first."
my() { mysql --protocol=socket -uroot -N -B "$@"; }
[[ $(my -e "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$DB'") == 1 ]] || die "the database $DB does not exist. Step 4 comes first (after the kit update)."
[[ $(my -e "SELECT COUNT(*) FROM mysql.user WHERE user = '$ADMIN_USER' AND host = '127.0.0.1'") == 1 ]] || die "the login $ADMIN_USER does not exist. Step 4 comes first (after the kit update)."
[[ ! -e /var/lib/starvex/live/$APP ]] || die "$APP is live on this server. This step is only for a new shop."
tables=$(my -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$DB'")
(( tables == 0 )) || die "$DB already holds $tables tables: the shop is installed. Deploy updates with deploy\\vds\\deploy.ps1."

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chmod 700 "$WORK"

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 1 of 6 · The settings match what your PC sent"
grep -qE "^[0-9a-f]{64}  $APP\.env\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $APP.env. Send it again."
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "$APP.env differs from what your PC sent (checksum above). Send it again."
ok "$APP.env matches its checksum."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 2 of 6 · $NAME's settings (root only), with new database passwords"
python3 -I - "$DIR/$APP.env" "$WORK/env" "$WORK/privacy.env" "$WORK/accounts.sql" "$APP_USER" "$PRIVACY_USER" <<'PY' \
  || die "$APP.env cannot be used (reason above). Nothing was changed."
import base64, re, secrets, string, sys
src, env_out, privacy_out, sql_out, app_user, privacy_user = sys.argv[1:7]
# Set by this server (the service file, or here), never by the PC's settings.
drop = re.compile(r"^(DB_HOST|DB_PORT|DB_NAME|DB_USER|DB_PASSWORD|DB_SSL|DB_SSL_CA|DB_APP_HOST|DB_ADMIN_.*|DB_PRIVACY_.*|DB_ACCOUNTS_MANAGED|"
                  r"UPLOAD_DIR|PRIVACY_DIR|MAIL_DROP_DIR|ADMIN_DIST_DIR|SERVER_DIR|API_HOST|API_PORT|PORT|NODE_ENV|TRUST_PROXY|HOME)$")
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
s = dict(kept)
for key in ("APP_SECRET", "DATA_ENCRYPTION_KEY"):
    try:
        good = len(base64.b64decode(s.get(key, ""), validate=True)) == 32
    except Exception:
        good = False
    if not good:
        sys.exit(f"{key} is missing or is not 32 bytes of base64")
if s["APP_SECRET"] == s["DATA_ENCRYPTION_KEY"]:
    sys.exit("APP_SECRET and DATA_ENCRYPTION_KEY are the same value: each must be its own")
for key in ("WEBSITE_URL", "ADMIN_URL"):
    if not re.fullmatch(r"https://[a-z0-9.-]+", s.get(key, "")):
        sys.exit(f"{key} must be https://<name> with nothing after it (the shop refuses to start otherwise)")
if s["WEBSITE_URL"] == s["ADMIN_URL"]:
    sys.exit("ADMIN_URL must be an address of its own (for example https://admin.<shop's domain>)")
# The shop refuses to start in production without real email (config.ts): check it here, before anything changes.
mail = s.get("MAIL_TRANSPORT", "")
if mail not in ("smtp", "graph"):
    sys.exit("MAIL_TRANSPORT must be smtp or graph: a live shop must really send its emails (invitations, orders)")
if "@" not in s.get("MAIL_FROM", ""):
    sys.exit("MAIL_FROM must hold the address the shop's emails come from")
need = ["SMTP_HOST", "SMTP_USER", "SMTP_PASSWORD"] if mail == "smtp" else ["GRAPH_TENANT_ID", "GRAPH_CLIENT_ID", "GRAPH_CLIENT_SECRET"]
missing = [k for k in need if not s.get(k)]
if missing:
    sys.exit(f"MAIL_TRANSPORT={mail} needs {', '.join(missing)}")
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
  printf '%s\n' "# STARVEX: $NAME's settings and secrets, one NAME='value' per line. Written by step 10g from your PC's" \
                "# deploy\\vds\\new-shop.ps1 ($(date -u '+%Y-%m-%d %H:%M') UTC), with a new password for its database account." \
                "# systemd reads it as root when the shop starts; the shop itself cannot. The VDS's own values (database," \
                "# folders, port, proxy) are in /etc/systemd/system/$APP.service. After a change:  sudo systemctl restart $APP"
  cat "$WORK/env"
} > "$WORK/env.final"
{
  printf '%s\n' "# STARVEX: $NAME's privacy job's own database account (step 10g). Only $APP-privacy@.service" \
                "# reads this file; the website never sees it."
  cat "$WORK/privacy.env"
} > "$WORK/privacy.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
install -o root -g root -m 0600 "$WORK/privacy.final" "$PRIVACY_ENV"
ok "$ENV_FILE and $PRIVACY_ENV written (600 root), with the keys from your PC and two new passwords."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 3 of 6 · The two database accounts, on the empty $DB"
mysql --protocol=socket -uroot < "$WORK/accounts.sql"
global=$(my -e "SELECT COUNT(*) FROM mysql.user WHERE user IN ('$APP_USER', '$PRIVACY_USER') AND host = '127.0.0.1'
                  AND 'Y' IN (Select_priv, Insert_priv, Update_priv, Delete_priv, Create_priv, Drop_priv, Super_priv, File_priv,
                              Grant_priv, Create_user_priv, Process_priv, Shutdown_priv, Reload_priv)")
(( global == 0 )) || die "$APP_USER or $PRIVACY_USER holds rights on every database. Send me this screen."
ok "Accounts $APP_USER and $PRIVACY_USER@127.0.0.1 ready (new passwords, no rights yet). deploy\\vds\\deploy.ps1 gives them their table rights."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 4 of 6 · The shop's folders"
install -d -o "$APP" -g "$APP" -m 0750 "$SHARED/uploads" "$SHARED/privacy" "$SHARED/var" "$SHARED/var/emails"
ok "$SHARED/uploads (photos), privacy (the privacy list) and var/emails: the shop's own, 750 $APP."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 5 of 6 · The shop's service settings and its nightly privacy job"
install_file "files/systemd/$APP.service" "/etc/systemd/system/$APP.service" 0644
install_file "files/systemd/$APP-privacy@.service" "/etc/systemd/system/$APP-privacy@.service" 0644
install_file "files/systemd/$APP-privacy.timer" "/etc/systemd/system/$APP-privacy.timer" 0644
install_file files/systemd/20-sandbox.conf "/etc/systemd/system/$APP-privacy@.service.d/20-sandbox.conf" 0644
systemctl daemon-reload
systemctl enable --now "$APP-privacy.timer" >/dev/null 2>&1
ok "Privacy job: every night $(systemctl show "$APP-privacy.timer" -p TimersCalendar --value | grep -oE 'OnCalendar=[^;]*' | head -1 | sed 's/OnCalendar=//'), as $APP with the privacy account only; it waits for the real shop."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10g · 6 of 6 · Deleting $DIR (it holds the shop's keys)"
for f in "$APP.env" SHA256SUMS; do shred -u -- "$DIR/$f" 2>/dev/null || rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the two from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10g finished.${C_OFF} $NAME's settings, accounts, folders and privacy job are in place; its database is empty.
Next, on your PC (Bite & Delight project folder):
  1. In a second PowerShell window, open the tunnel and leave it open:   ssh -N -L 13306:127.0.0.1:3306 vds
  2. .\\deploy\\vds\\deploy.ps1 -Shop RoyalPersianCarpets
       (builds; the first time it also builds the tables and says what the shop sells; gives the accounts their
        rights; sends the shop. It asks for $ADMIN_USER's password from step 4.)
Then its DNS, and:  sudo bash /opt/starvex-kit/steps/10b-go-live.sh $APP

EOF
