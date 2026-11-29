# Step 10 checks: every app that is live on its real address. Sourced by starvex-check.
# shellcheck shell=bash

# shellcheck source=/dev/null
source "$KIT/lib/apps.sh"
section "Step 10 · Apps live on their real addresses"
mapfile -t live10 < <(ls /var/lib/starvex/live 2>/dev/null)
if (( ${#live10[@]} == 0 )); then
  info "No app is live yet"
fi
for app in "${live10[@]}"; do
  read -r _ port10 _ health10 _ <<<"$(app_line "$app")"
  if cmp -s "$KIT/files/caddy/sites/$app.caddy" "/etc/caddy/sites/$app.caddy"; then pass "$app: its Caddy site matches the kit"; else fail "$app: /etc/caddy/sites/$app.caddy differs from the kit (or is missing)"; fi
  if [[ -e /etc/systemd/system/$app.service.d/90-rehearsal-guard.conf ]]; then fail "$app is live but still has its rehearsal guard (no internet)"; else pass "$app: rehearsal guard lifted (it may reach the internet)"; fi
  if [[ -f /srv/$app/current/CANARY ]]; then fail "$app is live but runs the test app"; else pass "$app runs release $(readlink "/srv/$app/current" | sed 's#releases/##')"; fi
  mapfile -t names10 < <(grep -E '^[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,}([[:space:]]*,[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,})*[[:space:]]*\{' "/etc/caddy/sites/$app.caddy" 2>/dev/null \
                          | sed 's/{.*//' | tr ',' '\n' | tr -d ' \t' | sed '/^$/d')
  main10=${names10[0]:-}
  [[ -n $main10 ]] || { fail "$app: no address in its Caddy site"; continue; }
  code10=$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$main10:443:127.0.0.1" "https://$main10$health10" 2>/dev/null)
  if [[ $code10 =~ ^2 ]]; then pass "https://$main10$health10 answers: HTTP $code10"; else fail "https://$main10$health10 answers: HTTP ${code10:-nothing}"; fi
  for n in "${names10[@]}"; do
    issuer10=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$n" 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null)
    if [[ $issuer10 =~ O\ ?=\ ?(Let\'s\ Encrypt|ZeroSSL) ]]; then pass "$n: certificate from a public authority"; else fail "$n: certificate issuer '${issuer10:-none}'"; fi
  done
  # What UptimeRobot sends: HEAD. A GET-only route answers it 404 and the monitor reports the app down.
  headcode10=$(curl -q -s -I -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$main10:443:127.0.0.1" "https://$main10$health10" 2>/dev/null)
  if [[ $headcode10 =~ ^2 ]]; then pass "HEAD https://$main10$health10 answers: HTTP $headcode10 (what UptimeRobot sends)"; else fail "HEAD https://$main10$health10 answers: HTTP ${headcode10:-nothing} (UptimeRobot will say down)"; fi
  case $app in
    shop-bnd|shop-rpc)
      # Makeline shops: one codebase, each with its own database, accounts, photos, keys and privacy job.
      case $app in shop-bnd) code10=bnd db10=dbshopping_bite_and_delight ;; shop-rpc) code10=rpc db10=dbshopping_royalpersiancarpets ;; esac
      expect "$app: photos folder (permissions, owner)" "$(stat -c '%a %U' /srv/$app/shared/uploads 2>/dev/null)" "750 $app"
      expect "$app: photos or files another login could read, or that belong to someone else" \
        "$(find /srv/$app/shared/uploads /srv/$app/shared/privacy \( -perm /o+rwx -o ! -user $app \) 2>/dev/null | wc -l)" "0"
      for k10 in APP_SECRET DATA_ENCRYPTION_KEY; do
        if grep -qE "^$k10='[A-Za-z0-9+/]{43}='$" /etc/starvex/$app.env 2>/dev/null; then pass "$app: $k10 is in the root-only secrets file"; else fail "$app: no $k10 in /etc/starvex/$app.env"; fi
      done
      if grep -q '^DB_PRIVACY_' /etc/starvex/$app.env 2>/dev/null; then fail "$app: the website's secrets hold the privacy job's account (it must be in $app-privacy.env only)"; else pass "$app: the website never sees the privacy job's account"; fi
      expect "$app: the privacy job's secrets file (permissions, owner)" "$(stat -c '%a %U' /etc/starvex/$app-privacy.env 2>/dev/null)" "600 root"
      expect "$app: nightly privacy job" "$(systemctl is-enabled $app-privacy.timer 2>/dev/null) $(systemctl is-active $app-privacy.timer 2>/dev/null)" "enabled active"
      expect "$app listens only on this machine" "$(ss -H -tln "sport = :$port10" | awk '{print $4}' | sort -u | paste -sd' ')" "127.0.0.1:$port10"
      expect "$app: rights its two database accounts hold beyond their tables (server-wide or database-wide)" \
        "$(mysql --protocol=socket -uroot -N -B -e "SELECT (SELECT COUNT(*) FROM mysql.user WHERE user IN ('${code10}_app','${code10}_privacy') AND 'Y' IN (Select_priv, Insert_priv, Update_priv, Delete_priv, Create_priv, Drop_priv, Super_priv, File_priv, Grant_priv, Create_user_priv, Process_priv))
                                                     + (SELECT COUNT(*) FROM mysql.db WHERE user IN ('${code10}_app','${code10}_privacy'))" 2>&1)" "0"
      expect "$app: table rights its accounts hold in another shop's database" \
        "$(mysql --protocol=socket -uroot -N -B -e "SELECT COUNT(*) FROM mysql.tables_priv WHERE user IN ('${code10}_app','${code10}_privacy') AND db <> '$db10'" 2>&1)" "0"
      ;;
    sprout)
      pgport10=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
      expect "sprout: school files folder (permissions, owner)" "$(stat -c '%a %U' /srv/sprout/shared/var/tenant-files 2>/dev/null)" "750 sprout"
      others10=$(find /srv/sprout/shared/var/tenant-files \( -perm /o+rwx -o ! -user sprout \) 2>/dev/null | wc -l)
      expect "sprout: school files another login could read or that belong to someone else (children's information)" "$others10" "0"
      if grep -qE "^(Sprout__SecretsMasterKey|SPROUT_SECRETS_MASTER_KEY)='[A-Za-z0-9+/]{43}='$" /etc/starvex/sprout.env 2>/dev/null; then pass "sprout: its master key is in the root-only secrets file"; else fail "sprout: no master key (Sprout__SecretsMasterKey) in /etc/starvex/sprout.env"; fi
      expect "sprout listens only on this machine" "$(ss -H -tln 'sport = :5103' | awk '{print $4}' | sort -u | paste -sd' ')" "127.0.0.1:5103"
      expect "sprout: the app login sees no class or group without its school context (row-level security)" \
        "$(runuser -u sprout -- /usr/lib/postgresql/18/bin/psql -X -qAt -h /var/run/postgresql -p "${pgport10:-5432}" -U sprout_app -d dbSprout -c 'SELECT count(*) FROM sprout.org_group' 2>&1)" "0"
      ;;
    pavex)
      pgport10=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
      expect "pavex: storage folder (permissions, owner)" "$(stat -c '%a %U' /srv/pavex/shared/storage 2>/dev/null)" "750 pavex"
      if [[ -s /srv/pavex/shared/storage/.tenant-id ]]; then pass "pavex: the .tenant-id its files were written with is in place"; else fail "pavex: no .tenant-id in its storage folder (PAVEX refuses to start without it)"; fi
      if grep -qE "^Pavex__SecretsMasterKey='[A-Za-z0-9+/]{43}='$" /etc/starvex/pavex.env 2>/dev/null; then pass "pavex: its master key is in the root-only secrets file"; else fail "pavex: no master key (Pavex__SecretsMasterKey) in /etc/starvex/pavex.env"; fi
      expect "pavex listens only on this machine" "$(ss -H -tln 'sport = :5102' | awk '{print $4}' | sort -u | paste -sd' ')" "127.0.0.1:5102"
      expect "pavex: the app login sees no project outside its tenant (row-level security)" \
        "$(runuser -u pavex -- /usr/lib/postgresql/18/bin/psql -X -qAt -h /var/run/postgresql -p "${pgport10:-5432}" -U pavex_app -d dbPavex -c "SET app.current_tenant_id = '-1'" -c 'SELECT count(*) FROM pav.project' 2>&1)" "0"
      expect "pavex: file rows still pointing at Azure (/home/site/...)" \
        "$(runuser -u postgres -- /usr/lib/postgresql/18/bin/psql -X -qAt -p "${pgport10:-5432}" -d dbPavex -c "SELECT count(*) FROM pav.project_file WHERE storage_uri LIKE '/home/site/%'" 2>&1)" "0"
      # Its IAM address (Starvex__BaseUrl, step 10i): "Take me in" sends people there, so it must be one of IAM's names
      # here, and IAM must answer on it.
      iamurl10=$(curl -q -s --max-time 10 "http://127.0.0.1:5102/api/v1/auth/config" 2>/dev/null \
                 | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("baseUrl", ""))' 2>/dev/null)
      iamhost10=${iamurl10#https://}
      read -r _ _ _ iamhealth10 _ <<<"$(app_line iam)"
      if [[ $iamurl10 =~ ^https://([a-z0-9-]+\.)+[a-z]{2,}$ ]] && grep -qE "(^|[[:space:],])${iamhost10//./\\.}([[:space:],]|\$)" /etc/caddy/sites/iam.caddy 2>/dev/null; then
        code10=$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "$iamhost10:443:127.0.0.1" "$iamurl10$iamhealth10" 2>/dev/null)
        if [[ $code10 =~ ^2 ]]; then pass "pavex: signs people in at $iamurl10 (IAM answers there: HTTP $code10)"; else fail "pavex: signs people in at $iamurl10, where IAM answers HTTP ${code10:-nothing}"; fi
      else
        fail "pavex: its IAM address '${iamurl10:-none}' is not one of IAM's names on this server (/etc/caddy/sites/iam.caddy)"
      fi
      ;;
    site-*)
      expect "$app: settings file outside the code (permissions, owner)" "$(stat -c '%a %U' "/srv/$app/shared/var/config.json" 2>/dev/null)" "600 $app"
      leaked=$(python3 -I -c '
import json, sys
c = json.load(open(sys.argv[1]))
def get(*keys):
    o = c
    for k in keys:
        o = o.get(k) if isinstance(o, dict) else None
    return o
found = [name for name, keys in (("admin.jwtSecret", ("admin", "jwtSecret")),
                                 ("graph clientSecret", ("email", "azureGraphApi", "clientSecret")),
                                 ("recaptcha secretKey", ("recaptcha", "secretKey")),
                                 ("smtp pass", ("email", "smtp", "auth", "pass"))) if get(*keys)]
print(" ".join(found))' "/srv/$app/shared/var/config.json" 2>/dev/null)
      expect "$app: secrets left in its settings file (they belong in /etc/starvex/$app.env)" "${leaked:-none}" "none"
      if grep -q "^ADMIN_JWT_SECRET='[0-9a-f]\{96\}'$" "/etc/starvex/$app.env" 2>/dev/null; then pass "$app: its own admin sign-in key, in the root-only secrets file"; else fail "$app: no ADMIN_JWT_SECRET in /etc/starvex/$app.env"; fi
      ;;
    iam)
      expect "iam: key ring folder (permissions, owner)" "$(stat -c '%a %U' /srv/iam/shared/dp-keys 2>/dev/null)" "700 iam"
      keys10=$(find /srv/iam/shared/dp-keys -maxdepth 1 -name 'key-*.xml' 2>/dev/null | wc -l)
      if (( keys10 > 0 )); then pass "iam: $keys10 keys in its key ring"; else fail "iam: its key ring is empty (stored MFA and other secrets cannot be opened)"; fi
      if grep -qE "^Starvex__SecretsMasterKey='[A-Za-z0-9+/]{43}='$" /etc/starvex/iam.env 2>/dev/null; then pass "iam: its master key is in the root-only secrets file"; else fail "iam: no master key (Starvex__SecretsMasterKey) in /etc/starvex/iam.env"; fi
      expect "iam listens only on this machine" "$(ss -H -tln 'sport = :5101' | awk '{print $4}' | sort -u | paste -sd' ')" "127.0.0.1:5101"
      pgport10=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
      expect "iam: the app login sees no tenant without its organisation context (row-level security)" \
        "$(runuser -u iam -- /usr/lib/postgresql/18/bin/psql -X -qAt -h /var/run/postgresql -p "${pgport10:-5432}" -U starvex_app -d dbStarvexIAM -c 'SELECT count(*) FROM tenants' 2>&1)" "0"
      # Each verified organisation hostname IAM serves must show that organisation's brand. IAM falls back to the
      # platform's own brand, silently, when it cannot open the organisation's stored email secret, so this is
      # also the proof that the master key in /etc/starvex/iam.env is Azure's.
      while IFS='|' read -r host10 brand10; do
        [[ -n $host10 ]] || continue
        grep -qE "(^|[[:space:],])$host10([[:space:],]|\$)" "/etc/caddy/sites/iam.caddy" 2>/dev/null || continue
        title10=$(curl -q -s --max-time 15 --resolve "$host10:443:127.0.0.1" "https://$host10/" 2>/dev/null | grep -oE '<title>[^<]*</title>' | head -n 1 | sed -E 's#</?title>##g')
        expect "iam: https://$host10/ shows its organisation's brand" "$title10" "$brand10"
      done < <(runuser -u postgres -- /usr/lib/postgresql/18/bin/psql -X -qAt -p "${pgport10:-5432}" -d dbStarvexIAM -c \
                 "SELECT h.hostname, COALESCE(o.brand_name, o.name) FROM organization_hostnames h JOIN organizations o ON o.organization_id = h.organization_id
                   WHERE h.verified_at IS NOT NULL AND o.deleted_at IS NULL ORDER BY 1" 2>/dev/null)
      ;;
  esac
done
