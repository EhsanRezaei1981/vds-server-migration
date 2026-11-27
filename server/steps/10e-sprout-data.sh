#!/usr/bin/env bash
# STARVEX step 10e: put Sprout's data from Azure onto this server.
#
# Takes the folder your PC's  Vds\send-sprout-data.ps1  (Sprout project) filled here, normally ~/sprout-move:
#   dbsprout.dump  the Azure database (pg_dump custom format, from Sprout's Azure\backup-database.ps1)
#   var.zip        Sprout's var folder from Azure: the schools' files and the children's photos (tenant-files)
#   sprout.env     Sprout's settings from Azure, Key Vault values filled in, one NAME='value' per line
#   SHA256SUMS     the checksums your PC made of those three
# and:
#   1. checks the three files against the checksums
#   2. writes the settings into /etc/starvex/sprout.env (root only), leaving out Azure's own ones; the master key
#      must be there (it opens the messages, documents and photos)
#   3. rebuilds dbSprout from the dump, owned by sprout_admin (lib/pgrestore.sh), without one big transaction:
#      Sprout's 787 tables would need more locks than one transaction may hold
#   4. proves on the real rows that the app login sees nothing without its school (tenant) context
#   5. puts the schools' files into /srv/sprout/shared/var/tenant-files (Sprout's only; never readable by
#      another app or login), and makes its storage and email folders
#   6. installs Sprout's service settings and starts it again (the test app until the real Sprout is deployed)
#   7. deletes the folder: it holds the master key and children's personal information
# It refuses to run over a live Sprout (that would replace its live data) unless --replace-live is added.
#
# Run:  sudo bash /opt/starvex-kit/steps/10e-sprout-data.sh ~/sprout-move
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/pgrestore.sh"
require_root
require_ubuntu_2604

readonly APP=sprout DB=dbSprout OWNER=sprout_admin APP_ROLE=sprout_app
readonly DIR=${1:-}
readonly REPLACE_LIVE=${2:-}
readonly ENV_FILE=/etc/starvex/sprout.env
readonly VAR=/srv/sprout/shared/var
readonly FILES=(dbsprout.dump var.zip sprout.env)

[[ -n $DIR ]] || die "say which folder holds the files. Usage: $0 ~/sprout-move"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the Sprout project's  Vds\\send-sprout-data.ps1  first."
for f in "${FILES[@]}" SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the Sprout project's  Vds\\send-sprout-data.ps1  again."
done
id "$APP" >/dev/null 2>&1 && [[ -d $VAR ]] || die "Sprout has no place on this server yet. Step 7 comes first."
[[ -n $(pg_port) ]] || die "PostgreSQL 18 is not installed. Steps 2 and 4 come first."
pg_as_postgres -d postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$OWNER'" | grep -q 1 || die "the login $OWNER does not exist. Step 4 comes first."
[[ $(pg_as_postgres -d postgres -c "SHOW max_locks_per_transaction") -ge 256 ]] \
  || die "PostgreSQL's lock table is too small for Sprout (max_locks_per_transaction below 256). Run step 4 again first."
if [[ -e /var/lib/starvex/live/$APP && $REPLACE_LIVE != --replace-live ]]; then
  die "Sprout is live on this server. This would replace its live data with the copy in $DIR.
         If that is really what you want, add --replace-live (after a backup:  sudo systemctl start starvex-backup)."
fi
as_app() { runuser -u "$APP" -- "$PGR_BIN/psql" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$(pg_port)" -U "$APP_ROLE" -d "$DB" "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT
chown postgres:postgres "$WORK"
chmod 700 "$WORK"

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 1 of 7 · The files match what your PC sent"
for f in "${FILES[@]}"; do
  grep -qE "^[0-9a-f]{64}  $f\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $f. Send the files again."
done
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "a file differs from what your PC sent (checksum above). Send the files again."
ok "dbsprout.dump ($(du -h "$DIR/dbsprout.dump" | cut -f1)), var.zip ($(du -h "$DIR/var.zip" | cut -f1)) and sprout.env match their checksums."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 2 of 7 · Sprout's settings into $ENV_FILE (root only)"
python3 -I - "$DIR/sprout.env" "$WORK/env" <<'PY' || die "sprout.env cannot be used (reason above). Nothing was changed."
import base64, re, sys
src, out = sys.argv[1:3]
# Set by this server, never by Azure's settings: the unit file holds the VDS values for these.
drop = re.compile(r"^(Sprout__Database__ConnectionString|Sprout__StoragePath|Email__DropDirectory|SPROUT_SECRETS_KEY_PATH|"
                  r"ConnectionStrings__.*|ASPNETCORE_.*|DOTNET_.*|WEBSITE_.*|WEBSITES_.*|SCM_.*|APPSETTING_.*|APPINSIGHTS.*|"
                  r"APPLICATIONINSIGHTS.*|ApplicationInsights.*|XDT_.*|DIAGNOSTICS_.*|PORT|HOME)$")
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
key = settings.get("Sprout__SecretsMasterKey") or settings.get("SPROUT_SECRETS_MASTER_KEY") or ""
try:
    good = len(base64.b64decode(key, validate=True)) == 32
except Exception:
    good = False
if not good:
    sys.exit("Sprout__SecretsMasterKey is missing or is not 32 bytes of base64. Without Azure's master key the "
             "messages, documents and photos cannot be opened.")
with open(out, "w", encoding="utf-8") as f:
    for name, value in kept:
        f.write(f"{name}='{value}'\n")
print("    kept:    " + ", ".join(n for n, _ in kept))
if dropped:
    print("    dropped: " + ", ".join(n for n, _ in dropped) + "  (this server sets its own)")
PY
{
  printf '%s\n' "# STARVEX: Sprout's settings and secrets, one NAME='value' per line. Written by step 10e from Azure's" \
                "# app settings ($(date -u '+%Y-%m-%d %H:%M') UTC). systemd reads it as root when Sprout starts; Sprout itself cannot." \
                "# The VDS's own values (database, storage and email folders) are in /etc/systemd/system/sprout.service." \
                "# After a change:  sudo systemctl restart sprout"
  cat "$WORK/env"
} > "$WORK/env.final"
install -o root -g root -m 0600 "$WORK/env.final" "$ENV_FILE"
ok "$ENV_FILE written (600 root), with Azure's master key."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 3 of 7 · Rebuilding $DB from the Azure copy (a few minutes: hundreds of tables)"
systemctl stop "$APP.service" 2>/dev/null || true
pg_restore_app "$DB" "$OWNER" "$APP_ROLE" "$DIR/dbsprout.dump" "$WORK" --no-single-transaction
ok "Restored as $OWNER ($PGR_LEFT_OUT Azure-only entries left out); each schema: USAGE for $APP_ROLE only."
ok "Everything belongs to $OWNER; row-level security on $PGR_RLS tables (all FORCEd), $PGR_POLICIES rules, as on Azure; $APP_ROLE cannot bypass them."
ok "Schema in the copy: $(pg_as_postgres -d "$DB" -c "SELECT 'Sprout_Schema.sql ' || left(sha256, 12) || ' of ' || to_char(applied_at, 'YYYY-MM-DD') FROM sprout.schema_deploy_log WHERE filename = 'Sprout_Schema.sql' ORDER BY applied_at DESC LIMIT 1" 2>/dev/null || echo 'no ledger row'). Azure\\deploy-database.ps1 -Target vds applies a newer one."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 4 of 7 · Row-level security, proven on the real rows"
read -r groups tenants <<<"$(pg_as_postgres -d "$DB" -F' ' -c "SELECT (SELECT count(*) FROM sprout.org_group), (SELECT count(DISTINCT tenant_id) FROM sprout.org_group)")"
seen_groups="$(as_app -c 'SELECT count(*) FROM sprout.org_group' 2>&1)" || die "the app login cannot reach $DB: $seen_groups"
[[ $seen_groups == 0 ]] || die "the app login sees $seen_groups of $groups classes and groups without a school context. Row-level security is not holding."
ok "The app login (peer login as Linux user $APP) sees 0 of $groups classes and groups ($tenants schools) without a school context."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 5 of 7 · The schools' files into $VAR/tenant-files"
if [[ -d $VAR/tenant-files ]] && [[ -n $(ls -A "$VAR/tenant-files" 2>/dev/null) ]]; then
  aside="$VAR/tenant-files.replaced-$(date -u +%Y%m%dT%H%M%SZ)"
  mv -- "$VAR/tenant-files" "$aside"
  warn "tenant-files already held files; they are kept aside in $aside (delete it once Sprout works)."
fi
python3 -I - "$DIR/var.zip" "$VAR" <<'PY' || die "var.zip cannot be unpacked safely (reason above)."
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
            sys.exit(f"{info.filename}: lands outside the var folder")
        if name.endswith("/"):
            os.makedirs(target, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(info) as s, open(target, "wb") as d:
            while chunk := s.read(1 << 20):
                d.write(chunk)
        count += 1
        size += info.file_size
print(f"    {count} files, {size / 1024:.0f} KB")
PY
install -d -o "$APP" -g "$APP" -m 0750 "$VAR/tenant-files" "$VAR/emails" /srv/sprout/shared/storage
chown -R "$APP:$APP" "$VAR"
find "$VAR" -type d -exec chmod 0750 {} +
find "$VAR" -type f -exec chmod 0640 {} +
ok "$(find "$VAR/tenant-files" -type f | wc -l) school files in $VAR/tenant-files (Sprout's own: 750/640 $APP); storage and email folders ready."

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 6 of 7 · Sprout's service settings, and starting it again"
install_file files/systemd/sprout.service /etc/systemd/system/sprout.service 0644
systemctl daemon-reload
systemctl start "$APP.service"
sleep 3
if [[ ! -e /srv/$APP/current ]]; then
  ok "No release of Sprout yet: it starts with its first deploy (Vds\\deploy-sprout.ps1)."
elif [[ -f /srv/$APP/current/CANARY ]]; then
  ok "Sprout runs its test app until the real Sprout is deployed (Vds\\deploy-sprout.ps1)."
elif systemctl is-active --quiet "$APP.service"; then
  ok "Sprout runs release $(readlink "/srv/$APP/current" | sed 's#releases/##') on the restored data."
else
  warn "Sprout did not stay up. Send me: sudo journalctl -u $APP -n 60"
fi

# ---------------------------------------------------------------------------------------------------------------
say "Step 10e · 7 of 7 · Deleting $DIR (it holds the master key and children's personal information)"
for f in "${FILES[@]}" SHA256SUMS; do shred -u -- "$DIR/$f" 2>/dev/null || rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the four from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10e finished.${C_OFF} Sprout's database, settings and school files are in place.
Next, on your PC (Sprout project folder):  .\\Vds\\deploy-sprout.ps1

EOF
