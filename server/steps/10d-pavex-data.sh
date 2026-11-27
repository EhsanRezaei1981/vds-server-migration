#!/usr/bin/env bash
# STARVEX step 10d: put PAVEX's data from Azure onto this server.
#
# Takes the folder your PC's  Vds\send-pavex-data.ps1  (PAVEX project) filled here, normally ~/pavex-move:
#   dbPavex.dump   the Azure database (pg_dump custom format, from IAM's Azure\backup-azure.ps1)
#   storage.zip    PAVEX's storage folder from Azure: the project files and the .tenant-id they were written with
#   pavex.env      PAVEX's settings from Azure, Key Vault values filled in, one NAME='value' per line
#   SHA256SUMS     the checksums your PC made of those three
# and:
#   1. checks the three files against the checksums
#   2. writes the settings into /etc/starvex/pavex.env (root only), leaving out Azure's own ones; the master key
#      must be there (it opens the project files and PAVEX's stored IAM key)
#   3. rebuilds dbPavex from the dump, owned by pavex_admin (lib/pgrestore.sh), and points the files stored
#      before 14 Nov 2026 (absolute Azure paths) at this server's storage folder
#   4. proves on the real rows that the app login sees nothing without its tenant context
#   5. puts the storage folder into /srv/pavex/shared/storage and checks every file row finds its file
#   6. installs PAVEX's service settings and starts it again (the test app until the real PAVEX is deployed)
#   7. deletes the folder: it holds the master key and every project's data
# It refuses to run over a live PAVEX (that would replace its live data) unless --replace-live is added.
#
# Run:  sudo bash /opt/starvex-kit/steps/10d-pavex-data.sh ~/pavex-move
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/pgrestore.sh"
require_root
require_ubuntu_2604

readonly APP=pavex DB=dbPavex OWNER=pavex_admin APP_ROLE=pavex_app
readonly DIR=${1:-}
readonly REPLACE_LIVE=${2:-}
readonly ENV_FILE=/etc/starvex/pavex.env
readonly STORAGE=/srv/pavex/shared/storage
readonly AZURE_STORAGE=/home/site/wwwroot/storage/
readonly FILES=(dbPavex.dump storage.zip pavex.env)

[[ -n $DIR ]] || die "say which folder holds the files. Usage: $0 ~/pavex-move"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the PAVEX project's  Vds\\send-pavex-data.ps1  first."
for f in "${FILES[@]}" SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the PAVEX project's  Vds\\send-pavex-data.ps1  again."
done
id "$APP" >/dev/null 2>&1 && [[ -d /srv/$APP/shared ]] || die "PAVEX has no place on this server yet. Step 7 comes first."
[[ -n $(pg_port) ]] || die "PostgreSQL 18 is not installed. Steps 2 and 4 come first."
pg_as_postgres -d postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$OWNER'" | grep -q 1 || die "the login $OWNER does not exist. Step 4 comes first."
if [[ -e /var/lib/starvex/live/$APP && $REPLACE_LIVE != --replace-live ]]; then
  die "PAVEX is live on this server. This would replace its live data with the copy in $DIR.
         If that is really what you want, add --replace-live (after a backup:  sudo systemctl start starvex-backup)."
fi
as_app() { runuser -u "$APP" -- "$PGR_BIN/psql" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$(pg_port)" -U "$APP_ROLE" -d "$DB" "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chown postgres:postgres "$WORK"
chmod 700 "$WORK"

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 1 of 7 · The files match what your PC sent"
for f in "${FILES[@]}"; do
  grep -qE "^[0-9a-f]{64}  $f\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $f. Send the files again."
done
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "a file differs from what your PC sent (checksum above). Send the files again."
ok "dbPavex.dump ($(du -h "$DIR/dbPavex.dump" | cut -f1)), storage.zip ($(du -h "$DIR/storage.zip" | cut -f1)) and pavex.env match their checksums."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 2 of 7 · PAVEX's settings into $ENV_FILE (root only)"
python3 -I - "$DIR/pavex.env" "$WORK/env" <<'PY' || die "pavex.env cannot be used (reason above). Nothing was changed."
import base64, re, sys
src, out = sys.argv[1:3]
# Set by this server, never by Azure's settings: the unit file holds the VDS values for these.
drop = re.compile(r"^(Pavex__Database__ConnectionString|Pavex__StoragePath|ConnectionStrings__.*|ASPNETCORE_.*|DOTNET_.*|"
                  r"WEBSITE_.*|WEBSITES_.*|SCM_.*|APPSETTING_.*|APPINSIGHTS.*|APPLICATIONINSIGHTS.*|ApplicationInsights.*|"
                  r"XDT_.*|DIAGNOSTICS_.*|PORT|HOME)$")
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
key = dict(kept).get("Pavex__SecretsMasterKey", "")
try:
    good = len(base64.b64decode(key, validate=True)) == 32
except Exception:
    good = False
if not good:
    sys.exit("Pavex__SecretsMasterKey is missing or is not 32 bytes of base64. Without Azure's master key the "
             "project files and PAVEX's stored IAM key cannot be opened.")
with open(out, "w", encoding="utf-8") as f:
    for name, value in kept:
        f.write(f"{name}='{value}'\n")
print("    kept:    " + ", ".join(n for n, _ in kept))
if dropped:
    print("    dropped: " + ", ".join(n for n, _ in dropped) + "  (this server sets its own)")
PY
{
  printf '%s\n' "# STARVEX: PAVEX's settings and secrets, one NAME='value' per line. Written by step 10d from Azure's" \
                "# app settings ($(date -u '+%Y-%m-%d %H:%M') UTC). systemd reads it as root when PAVEX starts; PAVEX itself cannot." \
                "# The VDS's own values (database, storage folder) are in /etc/systemd/system/pavex.service." \
                "# After a change:  sudo systemctl restart pavex"
  cat "$WORK/env"
} > "$WORK/env.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
ok "$ENV_FILE written (600 root), with Azure's master key."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 3 of 7 · Rebuilding $DB from the Azure copy"
systemctl stop "$APP.service" 2>/dev/null || true
pg_restore_app "$DB" "$OWNER" "$APP_ROLE" "$DIR/dbPavex.dump" "$WORK"
ok "Restored as $OWNER ($PGR_LEFT_OUT Azure-only entries left out, default privileges re-pointed at $OWNER); each schema: USAGE for $APP_ROLE only."
ok "Everything belongs to $OWNER; row-level security on $PGR_RLS tables (all FORCEd), $PGR_POLICIES rules, as on Azure; $APP_ROLE cannot bypass them."
before=$(pg_as_postgres -d "$DB" -c "SELECT count(*) FROM pav.project_file WHERE storage_uri LIKE '${AZURE_STORAGE}%'")
pg_as_postgres -d "$DB" -c "UPDATE pav.project_file SET storage_uri = '$STORAGE/' || substr(storage_uri, length('$AZURE_STORAGE') + 1)
                             WHERE storage_uri LIKE '${AZURE_STORAGE}%'" >/dev/null
left=$(runuser -u postgres -- "$PGR_BIN/pg_dump" -h /var/run/postgresql -p "$(pg_port)" --data-only "$DB" | grep -c '/home/site/' || true)
(( left == 0 )) || die "$left Azure paths (/home/site/...) are still in $DB after the rewrite. Send me this screen."
ok "$before files stored before 14 Nov 2026 now point at $STORAGE (were $AZURE_STORAGE); no Azure path is left in $DB."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 4 of 7 · Row-level security, proven on the real rows"
read -r projects files tenants <<<"$(pg_as_postgres -d "$DB" -F' ' -c "SELECT (SELECT count(*) FROM pav.project), (SELECT count(*) FROM pav.project_file), (SELECT count(DISTINCT tenant_id) FROM pav.project)")"
# PAVEX's rules read app.current_tenant_id without a default (no tenant set at all is an error, which also keeps the
# rows hidden); a tenant that does not exist must see nothing.
seen_projects="$(as_app -c "SET app.current_tenant_id = '-1'" -c 'SELECT count(*) FROM pav.project' 2>&1)" || die "the app login cannot reach $DB: $seen_projects"
seen_files="$(as_app -c "SET app.current_tenant_id = '-1'" -c 'SELECT count(*) FROM pav.project_file' 2>&1)" || die "the app login cannot read pav.project_file: $seen_files"
[[ $seen_projects == 0 && $seen_files == 0 ]] \
  || die "the app login sees $seen_projects projects and $seen_files files as a tenant that does not exist. Row-level security is not holding."
ok "The app login (peer login as Linux user $APP) sees 0 of $projects projects and 0 of $files files outside its tenant ($tenants tenants hold projects)."
ok "Newest migration in the copy: $(pg_as_postgres -d "$DB" -c "SELECT max(file_name COLLATE \"C\") FROM pav.schema_migration"). Azure\\apply-db-migrations.ps1 -Vds applies any newer ones."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 5 of 7 · The storage folder into $STORAGE"
if [[ -d $STORAGE ]] && [[ -n $(ls -A "$STORAGE" 2>/dev/null) ]]; then
  aside="$STORAGE.replaced-$(date -u +%Y%m%dT%H%M%SZ)"
  mv -- "$STORAGE" "$aside"
  warn "the storage folder already held files; they are kept aside in $aside (delete it once PAVEX works)."
fi
install -d -o "$APP" -g "$APP" -m 0750 "$STORAGE"
python3 -I - "$DIR/storage.zip" "$STORAGE" <<'PY' || die "storage.zip cannot be unpacked safely (reason above)."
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
        if name.startswith("/") or ".." in name.split("/") or stat.S_ISLNK(info.external_attr >> 16):
            sys.exit(f"{info.filename}: not a plain path inside the folder")
        target = os.path.realpath(os.path.join(dest, name))
        if not (target == dest or target.startswith(dest + os.sep)):
            sys.exit(f"{info.filename}: lands outside the storage folder")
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
chown -R "$APP:$APP" "$STORAGE"
find "$STORAGE" -type d -exec chmod 0750 {} +
find "$STORAGE" -type f -exec chmod 0640 {} +
[[ -s $STORAGE/.tenant-id ]] || die "the storage folder has no .tenant-id: PAVEX would refuse to start (its files were written with it)."
missing=0 found=0
while IFS= read -r uri; do
  [[ -n $uri ]] || continue
  if [[ $uri == /* ]]; then
    if [[ -f $uri ]]; then found=$((found + 1)); else missing=$((missing + 1)); warn "missing: $uri"; fi
  elif compgen -G "$STORAGE/pavex/ProjectsFiles/tenant-*/$uri" >/dev/null; then
    found=$((found + 1))
  else
    missing=$((missing + 1)); warn "missing: pavex/ProjectsFiles/tenant-*/$uri"
  fi
done < <(pg_as_postgres -d "$DB" -c "SELECT storage_uri FROM pav.project_file WHERE storage_config_xid IS NULL OR storage_config_xid = '00000000-0000-0000-0000-000000000000'")
if (( missing == 0 )); then
  ok "The .tenant-id is in place; all $found project files the database names are in the storage folder."
else
  warn "$missing of $((found + missing)) project files the database names are not in the copy (listed above). PAVEX says so when one is opened."
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 6 of 7 · PAVEX's service settings, and starting it again"
install_file files/systemd/pavex.service /etc/systemd/system/pavex.service 0644
systemctl daemon-reload
systemctl start "$APP.service"
sleep 3
if [[ ! -e /srv/$APP/current ]]; then
  ok "No release of PAVEX yet: it starts with its first deploy (Vds\\deploy-pavex.ps1)."
elif [[ -f /srv/$APP/current/CANARY ]]; then
  ok "PAVEX runs its test app until the real PAVEX is deployed (Vds\\deploy-pavex.ps1)."
elif systemctl is-active --quiet "$APP.service"; then
  ok "PAVEX runs release $(readlink "/srv/$APP/current" | sed 's#releases/##') on the restored data."
else
  warn "PAVEX did not stay up. Send me: sudo journalctl -u $APP -n 60"
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10d · 7 of 7 · Deleting $DIR (it holds the master key and every project's data)"
for f in "${FILES[@]}" SHA256SUMS; do shred -u -- "$DIR/$f" 2>/dev/null || rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the four from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10d finished.${C_OFF} PAVEX's database, settings and project files are in place.
Next, on your PC (PAVEX project folder):  .\\Vds\\deploy-pavex.ps1

EOF
