#!/usr/bin/env bash
# STARVEX step 10c: put IAM's data from Azure onto this server.
#
# Takes the folder your PC's  Vds\send-iam-data.ps1  (IAM project) filled here, normally ~/iam-move:
#   dbStarvexIAM.dump   the Azure database (pg_dump custom format, from Azure\backup-azure.ps1)
#   aspnet-keys.zip     Azure's key ring (from Azure\backup-files.ps1)
#   iam.env             IAM's settings from Azure, Key Vault values filled in, one NAME='value' per line
#   SHA256SUMS          the checksums your PC made of those three
# and:
#   1. checks the three files against the checksums
#   2. writes the settings into /etc/starvex/iam.env (root only), leaving out Azure's own ones; the master key
#      must be there (it opens the email passwords stored in the database)
#   3. rebuilds dbStarvexIAM from the dump: everything owned by starvex_admin, the app login starvex_app with
#      exactly the grants Plan/schema.sql gives it, every row-level security rule as on Azure, and none of
#      Azure's own grants (to its system roles, which do not exist here)
#   4. proves on the real rows that the app login sees nothing without its organisation context
#   5. puts the key ring into /srv/iam/shared/dp-keys (kept by the nightly backup)
#   6. installs IAM's service settings and starts it again (the test app until the real IAM is deployed)
#   7. deletes the folder: it holds the master key and every person's data
# It refuses to run over a live IAM (that would replace its live data) unless --replace-live is added.
#
# Run:  sudo bash /opt/starvex-kit/steps/10c-iam-data.sh ~/iam-move
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly APP=iam DB=dbStarvexIAM OWNER=starvex_admin APP_ROLE=starvex_app
readonly DIR=${1:-}
readonly REPLACE_LIVE=${2:-}
readonly PG_BIN=/usr/lib/postgresql/18/bin
readonly ENV_FILE=/etc/starvex/iam.env
readonly KEYS_DIR=/srv/iam/shared/dp-keys
readonly FILES=(dbStarvexIAM.dump aspnet-keys.zip iam.env)

[[ -n $DIR ]] || die "say which folder holds the files. Usage: $0 ~/iam-move"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the IAM project's  Vds\\send-iam-data.ps1  first."
for f in "${FILES[@]}" SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the IAM project's  Vds\\send-iam-data.ps1  again."
done
id "$APP" >/dev/null 2>&1 && [[ -d /srv/$APP/shared ]] || die "IAM has no place on this server yet. Step 7 comes first."
PG_PORT="$(pg_lsclusters -h | awk '$1 == "18" && $2 == "main" {print $3}')"
[[ -n $PG_PORT ]] || die "PostgreSQL 18 is not installed. Steps 2 and 4 come first."
runuser -u postgres -- "$PG_BIN/psql" -X -qAt -h /var/run/postgresql -p "$PG_PORT" -d postgres \
  -c "SELECT 1 FROM pg_roles WHERE rolname = '$OWNER'" | grep -q 1 || die "the login $OWNER does not exist. Step 4 comes first."
if [[ -e /var/lib/starvex/live/$APP && $REPLACE_LIVE != --replace-live ]]; then
  die "IAM is live on this server. This would replace its live data with the copy in $DIR.
         If that is really what you want, add --replace-live (after a backup:  sudo systemctl start starvex-backup)."
fi
pg()     { runuser -u postgres -- "$PG_BIN/psql" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$PG_PORT" "$@"; }
as_app() { runuser -u "$APP" -- "$PG_BIN/psql" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$PG_PORT" -U "$APP_ROLE" -d "$DB" "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chown postgres:postgres "$WORK"
chmod 700 "$WORK"

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 1 of 7 · The files match what your PC sent"
for f in "${FILES[@]}"; do
  grep -qE "^[0-9a-f]{64}  $f\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $f. Send the files again."
done
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "a file differs from what your PC sent (checksum above). Send the files again."
ok "dbStarvexIAM.dump ($(du -h "$DIR/dbStarvexIAM.dump" | cut -f1)), aspnet-keys.zip and iam.env match their checksums."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 2 of 7 · IAM's settings into $ENV_FILE (root only)"
python3 -I - "$DIR/iam.env" "$WORK/env" <<'PY' || die "iam.env cannot be used (reason above). Nothing was changed."
import base64, re, sys
src, out = sys.argv[1:3]
# Set by this server, never by Azure's settings: the unit file holds the VDS values for these.
drop = re.compile(r"^(Starvex__Db__ConnectionString|ConnectionStrings__.*|Starvex__HttpPort|Starvex__HttpBindAddress|"
                  r"Starvex__DataProtection__KeysPath|ASPNETCORE_.*|DOTNET_.*|WEBSITE_.*|WEBSITES_.*|SCM_.*|APPSETTING_.*|"
                  r"APPINSIGHTS.*|APPLICATIONINSIGHTS.*|ApplicationInsights.*|XDT_.*|DIAGNOSTICS_.*|PORT|HOME)$")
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
key = settings.get("Starvex__SecretsMasterKey", "")
try:
    ok = len(base64.b64decode(key, validate=True)) == 32
except Exception:
    ok = False
if not ok:
    sys.exit("Starvex__SecretsMasterKey is missing or is not 32 bytes of base64. Without Azure's master key the "
             "email passwords stored in the database cannot be opened.")
with open(out, "w", encoding="utf-8") as f:
    for name, value in kept:
        f.write(f"{name}='{value}'\n")
print("    kept:    " + ", ".join(n for n, _ in kept))
if dropped:
    print("    dropped: " + ", ".join(n for n, _ in dropped) + "  (this server sets its own)")
PY
{
  printf '%s\n' "# STARVEX: IAM's settings and secrets, one NAME='value' per line. Written by step 10c from Azure's" \
                "# app settings ($(date -u '+%Y-%m-%d %H:%M') UTC). systemd reads it as root when IAM starts; IAM itself cannot." \
                "# The VDS's own values (database, listen address, key ring) are in /etc/systemd/system/iam.service." \
                "# After a change:  sudo systemctl restart iam"
  cat "$WORK/env"
} > "$WORK/env.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
ok "$ENV_FILE written (600 root), with Azure's master key."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 3 of 7 · Rebuilding $DB from the Azure copy"
install -o postgres -g postgres -m 0600 "$DIR/dbStarvexIAM.dump" "$WORK/db.dump"
runuser -u postgres -- "$PG_BIN/pg_restore" -l "$WORK/db.dump" > "$WORK/toc.all" 2>"$WORK/toc.err" \
  || die "the dump cannot be read: $(head -n 3 "$WORK/toc.err")"
# Left out: Azure's grants on PostgreSQL's own functions (to its system roles), and the public schema's grants and
# comment (Azure lets everyone create objects there). This server gives the schema exactly schema.sql's grants.
grep -vE '^[0-9]+; [0-9]+ [0-9]+ ACL pg_catalog |^[0-9]+; [0-9]+ [0-9]+ (ACL|COMMENT) - SCHEMA public ' "$WORK/toc.all" > "$WORK/toc.use"
left_out=$(( $(grep -c '^[0-9]' "$WORK/toc.all") - $(grep -c '^[0-9]' "$WORK/toc.use") ))
want_policies=$(grep -c '^[0-9]*; [0-9]* [0-9]* POLICY ' "$WORK/toc.use" || true)
want_rls=$(grep -c '^[0-9]*; [0-9]* [0-9]* ROW SECURITY ' "$WORK/toc.use" || true)
other_owners=$(grep -E '^[0-9]+; [0-9]+ [0-9]+ ' "$WORK/toc.use" | grep -vE ' (ACL|COMMENT|EXTENSION) ' | awk '{print $NF}' | sort -u | grep -vx "$OWNER" | paste -sd' ' || true)
[[ -z $other_owners ]] || warn "objects owned by other roles on Azure ($other_owners) will be owned by $OWNER here."
systemctl stop "$APP.service" 2>/dev/null || true
pg -d postgres -c "DROP DATABASE IF EXISTS \"$DB\" WITH (FORCE)" >/dev/null
pg -d postgres -c "CREATE DATABASE \"$DB\" OWNER $OWNER ENCODING 'UTF8' LOCALE 'en_US.UTF-8' TEMPLATE template0" >/dev/null
pg -d postgres -c "REVOKE ALL ON DATABASE \"$DB\" FROM PUBLIC" -c "GRANT CONNECT, TEMPORARY ON DATABASE \"$DB\" TO $APP_ROLE" >/dev/null
if ! runuser -u postgres -- "$PG_BIN/pg_restore" -h /var/run/postgresql -p "$PG_PORT" -d "$DB" \
       --no-owner --role="$OWNER" --exit-on-error --single-transaction -L "$WORK/toc.use" "$WORK/db.dump" 2>"$WORK/restore.err"; then
  pg -d postgres -c "DROP DATABASE IF EXISTS \"$DB\" WITH (FORCE)" >/dev/null
  pg -d postgres -c "CREATE DATABASE \"$DB\" OWNER $OWNER ENCODING 'UTF8' LOCALE 'en_US.UTF-8' TEMPLATE template0" >/dev/null
  pg -d postgres -c "REVOKE ALL ON DATABASE \"$DB\" FROM PUBLIC" -c "GRANT CONNECT, TEMPORARY ON DATABASE \"$DB\" TO $APP_ROLE" >/dev/null
  die "the restore stopped (the database is empty again): $(head -n 5 "$WORK/restore.err")"
fi
pg -d "$DB" >/dev/null <<SQL
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO $APP_ROLE;
SQL
ok "Restored as $OWNER ($left_out Azure-only entries left out); the public schema has schema.sql's grants only."
runuser -u postgres -- "$PG_BIN/vacuumdb" -h /var/run/postgresql -p "$PG_PORT" -d "$DB" --analyze-in-stages -q
ok "Fresh planner statistics (vacuumdb --analyze-in-stages)."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 4 of 7 · Ownership and row-level security, proven on the real rows"
read -r not_owned definers bad_definers rls forced policies app_bypass <<<"$(pg -d "$DB" -F' ' -c "
  SELECT (SELECT count(*) FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace
            AND c.relkind IN ('r','p','v','m','S','f') AND pg_get_userbyid(c.relowner) <> '$OWNER'),
         (SELECT count(*) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef),
         (SELECT count(*) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
            AND pg_get_userbyid(p.proowner) <> '$OWNER'),
         (SELECT count(*) FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relrowsecurity),
         (SELECT count(*) FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relforcerowsecurity),
         (SELECT count(*) FROM pg_policy),
         (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = '$APP_ROLE')")"
(( not_owned == 0 )) || die "$not_owned objects are not owned by $OWNER."
(( bad_definers == 0 )) || die "$bad_definers SECURITY DEFINER functions are not owned by $OWNER."
ok "Every table, view and sequence belongs to $OWNER; its $definers SECURITY DEFINER functions too."
(( rls == want_rls && policies == want_policies )) \
  || die "row-level security differs from the dump: $rls tables with it and $policies rules here, $want_rls and $want_policies in the dump."
(( forced == rls )) || die "$((rls - forced)) tables have row-level security without FORCE (on Azure every one has it)."
[[ $app_bypass == f ]] || die "$APP_ROLE can bypass row-level security. Step 4 sets it NOBYPASSRLS; run step 4 again."
ok "Row-level security on $rls tables (all FORCEd), $policies rules: the same as on Azure; $APP_ROLE cannot bypass them."
read -r orgs tenants users subs invoices events newest <<<"$(pg -d "$DB" -F' ' -c "
  SELECT (SELECT count(*) FROM organizations), (SELECT count(*) FROM tenants), (SELECT count(*) FROM users),
         (SELECT count(*) FROM subscriptions), (SELECT count(*) FROM invoices), (SELECT count(*) FROM event_log),
         (SELECT max(filename COLLATE \"C\") FROM schema_migrations)")"
(( tenants > 0 && users > 0 )) || die "the restored database holds no tenants or no users. Is this the right dump?"
seen_by_app="$(as_app -c 'SELECT count(*) FROM tenants' 2>&1)" || die "the app login cannot reach $DB: $seen_by_app"
[[ $seen_by_app == 0 ]] || die "the app login sees $seen_by_app tenants without any organisation context. Row-level security is not holding."
seen_users="$(as_app -c 'SELECT count(*) FROM users' 2>&1)" || die "the app login cannot read users: $seen_users"
[[ $seen_users == 0 ]] || die "the app login sees $seen_users users without any organisation context. Row-level security is not holding."
ok "The app login (peer login as Linux user $APP) sees 0 of $tenants tenants and 0 of $users users without context."
ok "Rows: $orgs organisations, $tenants tenants, $users users, $subs subscriptions, $invoices invoices, $events audit events."
ok "Newest migration in the copy: $newest. deploy-database.ps1 -Target vds applies any newer ones."
pinned="$(pg -d "$DB" -c "SELECT string_agg(name, ', ') FROM api_keys WHERE cardinality(allowed_ips) > 0")"
if [[ -n $pinned ]]; then
  warn "API keys pinned to IP addresses: $pinned. Calls from apps on this server arrive from 127.0.0.1; check them."
else
  ok "No API key is pinned to IP addresses."
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 5 of 7 · The key ring into $KEYS_DIR"
install -d -o "$APP" -g "$APP" -m 0700 "$KEYS_DIR"
python3 -I - "$DIR/aspnet-keys.zip" "$WORK/keys" <<'PY' || die "aspnet-keys.zip cannot be used (reason above)."
import os, re, sys, zipfile
import xml.etree.ElementTree as ET
src, out = sys.argv[1:3]
os.makedirs(out, exist_ok=True)
found = 0
with zipfile.ZipFile(src) as z:
    bad = z.testzip()
    if bad:
        sys.exit(f"{bad} is damaged")
    for info in z.infolist():
        name = os.path.basename(info.filename)
        if info.is_dir() or not name:
            continue
        if not re.fullmatch(r"key-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.xml", name):
            print(f"    skipped {info.filename} (not a key file)")
            continue
        data = z.read(info)
        root = ET.fromstring(data)
        if root.tag != "key":
            sys.exit(f"{name} is not a key (its root is <{root.tag}>)")
        expires = (root.findtext("expirationDate") or "?")[:10]
        with open(os.path.join(out, name), "wb") as f:
            f.write(data)
        print(f"    {name}  expires {expires}")
        found += 1
if not found:
    sys.exit("it holds no key-*.xml file")
PY
n_keys=0
for k in "$WORK"/keys/key-*.xml; do
  install -o "$APP" -g "$APP" -m 0600 "$k" "$KEYS_DIR/$(basename "$k")"
  n_keys=$((n_keys + 1))
done
ok "$n_keys Azure keys in $KEYS_DIR (700 $APP). Expired keys still open old values; IAM makes a new one when it needs it."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 6 of 7 · IAM's service settings, and starting it again"
install_file files/systemd/iam.service /etc/systemd/system/iam.service 0644
systemctl daemon-reload
systemctl start "$APP.service"
sleep 3
if [[ ! -e /srv/$APP/current ]]; then
  ok "No release of IAM yet: it starts with its first deploy (Vds\\deploy-iam.ps1)."
elif [[ -f /srv/$APP/current/CANARY ]]; then
  ok "IAM runs its test app until the real IAM is deployed (Vds\\deploy-iam.ps1)."
elif systemctl is-active --quiet "$APP.service"; then
  ok "IAM runs release $(readlink "/srv/$APP/current" | sed 's#releases/##') on the restored data."
else
  warn "IAM did not stay up. If the copy is older than its code, run deploy-database.ps1 -Target vds, then: sudo systemctl restart iam"
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10c · 7 of 7 · Deleting $DIR (it holds the master key and everyone's data)"
for f in "${FILES[@]}" SHA256SUMS; do shred -u -- "$DIR/$f" 2>/dev/null || rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the four from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10c finished.${C_OFF} IAM's database, settings and key ring are in place.
Next, on your PC (IAM project folder):
  1. In a second PowerShell window, open the tunnel and leave it open:   ssh -N -L 15432:127.0.0.1:5432 vds
  2. .\\Azure\\deploy-database.ps1 -Target vds -WhatIf     then the same without -WhatIf (starvex_admin's password)
  3. .\\Vds\\deploy-iam.ps1

EOF
