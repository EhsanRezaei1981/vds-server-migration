#!/usr/bin/env bash
# STARVEX step 10a: put a website's data from Azure onto this server (starvex.co.za or clearsightedge.co.za).
#
# Takes the two zips the site's backup_azure.ps1 made on your PC (database.zip and config.zip, copied here
# first) and:
#   - puts the SQLite database into /srv/<site>/shared/var/ (the site's own, outside its code) and checks it
#   - moves every secret out of config.json into /etc/starvex/<site>.env (root only; the site gets them as
#     settings when it starts), with a NEW admin sign-in key (the old one is in git), and puts the rest of
#     config.json into /srv/<site>/shared/var/config.json, where a changed admin password is kept
# The site's service is stopped while this runs and started again after. Running it twice replaces the data
# with the zips given; the secrets file is rewritten each time.
#
# Run:  sudo bash /opt/starvex-kit/steps/10a-website-data.sh site-starvex ~/database.zip ~/config.zip
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly APP=${1:-}
readonly DB_ZIP=${2:-}
readonly CONFIG_ZIP=${3:-}
[[ $APP == site-starvex || $APP == site-cse ]] || die "say which site: site-starvex or site-cse. Usage: $0 <site> <database.zip> <config.zip>"
[[ -f $DB_ZIP && -f $CONFIG_ZIP ]] || die "the two zips were not found: '$DB_ZIP' and '$CONFIG_ZIP'. Copy them here first (scp, see the instructions)."
id "$APP" >/dev/null 2>&1 && [[ -d /srv/$APP/shared/var ]] || die "$APP has no place on this server yet. Step 7 comes first."
readonly SHARED=/srv/$APP/shared/var
readonly ENV_FILE=/etc/starvex/$APP.env

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chmod 700 "$WORK"

say "Step 10a · 1 of 4 · Opening the zips"
python3 -I - "$DB_ZIP" "$CONFIG_ZIP" "$WORK" <<'PY' || die "a zip is damaged or not what was expected (details above)."
import sys, zipfile, os
db_zip, cfg_zip, out = sys.argv[1:4]
for path, wanted in ((db_zip, ("dbPortal.db", "dbPortal.db-wal", "dbPortal.db-shm")), (cfg_zip, ("config.json",))):
    with zipfile.ZipFile(path) as z:
        bad = z.testzip()
        if bad: sys.exit(f"{path}: {bad} is damaged")
        names = {os.path.basename(n): n for n in z.namelist() if not n.endswith("/")}
        if wanted[0] not in names: sys.exit(f"{path} holds no {wanted[0]} (it holds: {', '.join(sorted(names))})")
        for w in wanted:
            if w in names:
                with z.open(names[w]) as src, open(os.path.join(out, w), "wb") as dst:
                    dst.write(src.read())
                print(f"    {w}")
PY
ok "Both zips open; every file in them reads."

say "Step 10a · 2 of 4 · Secrets out of config.json, into $ENV_FILE (root only)"
python3 -I - "$WORK/config.json" "$WORK/env" "$WORK/config.clean.json" "$SHARED/dbPortal.db" <<'PY' || die "config.json could not be read or a secret holds a character that cannot be stored safely (details above)."
import json, secrets, sys
src, env_out, cfg_out, db_path = sys.argv[1:5]
c = json.load(open(src, encoding="utf-8"))
take = {   # setting name on the server: where it is in config.json
    "GRAPH_CLIENT_SECRET": ("email", "azureGraphApi", "clientSecret"),
    "RECAPTCHA_SECRET_KEY": ("recaptcha", "secretKey"),
    "SMTP_PASSWORD": ("email", "smtp", "auth", "pass"),
}
env = {"ADMIN_JWT_SECRET": secrets.token_hex(48)}   # new: the old one is in git; admins simply sign in again
def walk(o, keys):
    for k in keys[:-1]:
        o = o.get(k) if isinstance(o, dict) else None
    return o if isinstance(o, dict) else None
for name, keys in take.items():
    parent = walk(c, keys)
    if parent is not None and parent.get(keys[-1]):
        env[name] = str(parent[keys[-1]])
        parent[keys[-1]] = ""
for name, value in env.items():
    if any(ch in value for ch in "'\n\r\\"):
        sys.exit(f"{name} contains a quote, a backslash or a line break; set it by hand in the secrets file")
c.setdefault("admin", {})["jwtSecret"] = ""
c.setdefault("database", {})["path"] = db_path
with open(env_out, "w", encoding="utf-8") as f:
    for name in sorted(env):
        f.write(f"{name}='{env[name]}'\n")
json.dump(c, open(cfg_out, "w", encoding="utf-8"), indent=2)
print("    moved: " + ", ".join(sorted(env)) + " (ADMIN_JWT_SECRET is new)")
PY
{
  printf '%s\n' "# STARVEX: secrets for $APP, one NAME='value' per line. Written by step 10a from the site's config.json" \
                "# ($(date -u '+%Y-%m-%d %H:%M') UTC). systemd reads it as root when $APP starts; the site itself cannot." \
                "# After a change:  sudo systemctl restart $APP"
  cat "$WORK/env"
} > "$WORK/env.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
ok "$ENV_FILE written (600 root). config.json keeps no secret any more."

say "Step 10a · 3 of 4 · The site's database and settings into $SHARED"
systemctl stop "$APP.service" 2>/dev/null || true
rm -f -- "$SHARED/dbPortal.db" "$SHARED/dbPortal.db-wal" "$SHARED/dbPortal.db-shm"
for f in dbPortal.db dbPortal.db-wal dbPortal.db-shm; do
  [[ -f $WORK/$f ]] && install -o "$APP" -g "$APP" -m 0640 "$WORK/$f" "$SHARED/$f"
done
install -o "$APP" -g "$APP" -m 0600 "$WORK/config.clean.json" "$SHARED/config.json"
check="$(runuser -u "$APP" -- sqlite3 "$SHARED/dbPortal.db" 'PRAGMA integrity_check;' 2>&1 | head -n 1)"
[[ $check == ok ]] || die "the database does not pass SQLite's integrity check: $check. Nothing else was changed; send me this screen."
counts="$(runuser -u "$APP" -- sqlite3 "$SHARED/dbPortal.db" \
  "SELECT group_concat(name || ' ' || n, ', ') FROM (SELECT 'contacts' AS name, (SELECT count(*) FROM contacts) AS n UNION ALL SELECT 'consultations', (SELECT count(*) FROM consultations));" 2>/dev/null || echo 'tables not found')"
ok "Database checks out (integrity: ok); rows: $counts."

say "Step 10a · 4 of 4 · Starting $APP again"
systemctl start "$APP.service"
sleep 2
if [[ -f /srv/$APP/current/CANARY ]]; then
  ok "$APP runs its test app until you deploy the real site (deploy_vds.ps1 in the site's folder)."
else
  systemctl is-active --quiet "$APP.service" || die "$APP did not start with the new data. Send me: sudo journalctl -u $APP -n 40"
  ok "$APP runs with the restored data."
fi

cat <<EOF

${C_OK}Step 10a finished for $APP.${C_OFF} Its data and settings are in place; its secrets are in $ENV_FILE.
Next, on your PC:  the site's own  deploy_vds.ps1  (it builds the site and sends it to this server).

EOF
