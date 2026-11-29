#!/usr/bin/env bash
# STARVEX step 10b: put an app live on its real address(es), once its DNS points at this server.
#
#   1. checks the app runs its real release (not the test app) and answers on this machine
#   2. checks in public DNS that every name of the app points at this server (otherwise Let's Encrypt fails)
#   3. lifts the app's rehearsal guard (it may reach the internet now: email, payments, IAM) and marks it live
#   4. adds its Caddy site (files/caddy/sites/<app>.caddy); Caddy fetches the real certificates
#   5. checks https:// for every name, from this server through the internet's view of the names
# Running it twice is safe. Run again for an app that is already live, it puts a new name of its site live (IAM's
# iam.pavex.cloud, 29 Nov 2026): the same checks for every name, then a short note instead of the first-time list.
#
# Run:  sudo bash /opt/starvex-kit/steps/10b-go-live.sh site-starvex
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/apps.sh"
require_root
require_ubuntu_2604

readonly APP=${1:-}
app_line "$APP" >/dev/null 2>&1 || die "say which app: $(app_names | paste -sd' ')"
read -r _ PORT _ HEALTH _ <<<"$(app_line "$APP")"
readonly SITE_FILE="files/caddy/sites/$APP.caddy"
[[ -f $KIT_DIR/$SITE_FILE ]] || die "the kit has no Caddy site for $APP ($SITE_FILE)."
mapfile -t NAMES < <(grep -E '^[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,}([[:space:]]*,[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,})*[[:space:]]*\{' "$KIT_DIR/$SITE_FILE" \
                      | sed 's/{.*//' | tr ',' '\n' | tr -d ' \t' | sed '/^$/d')
readonly MAIN=${NAMES[0]}
WAS_LIVE=0
if [[ -f /var/lib/starvex/live/$APP ]]; then WAS_LIVE=1; fi   # run again for an app already live, e.g. for a new name
readonly WAS_LIVE

say "Step 10b · 1 of 5 · $APP runs its real release"
[[ ! -f /srv/$APP/current/CANARY ]] || die "$APP still runs the test app. Deploy the real one first (its deploy_vds.ps1)."
code="$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT$HEALTH" || true)"
[[ $code =~ ^2 ]] || die "$APP does not answer on 127.0.0.1:$PORT$HEALTH (HTTP $code). Send me: sudo journalctl -u $APP -n 40"
ok "$APP answers on this machine (HTTP $code on $HEALTH), release $(readlink /srv/$APP/current | sed 's#releases/##')."

say "Step 10b · 2 of 5 · Public DNS for ${NAMES[*]}"
my_ip="$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: public DNS not checked"
else
  wrong=""
  for name in "${NAMES[@]}"; do
    got="$(curl -fsS --max-time 10 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$name&type=A" \
           | python3 -c 'import json, sys; print(" ".join(a["data"] for a in json.load(sys.stdin).get("Answer", []) if a.get("type") == 1))' || true)"
    [[ $got == "$my_ip" ]] || wrong+="$name -> ${got:-nothing}; "
  done
  [[ -z $wrong ]] || die "public DNS does not point at this server ($my_ip) yet: ${wrong}Change those records in HostAfrica's DNS, wait a few minutes, then run this again."
  ok "Every name points at this server ($my_ip)."
fi

say "Step 10b · 3 of 5 · $APP may reach the internet now"
install -d -m 0755 /var/lib/starvex/live
touch "/var/lib/starvex/live/$APP"
rm -f "/etc/systemd/system/$APP.service.d/90-rehearsal-guard.conf"
systemctl daemon-reload
systemctl restart "$APP.service"
sleep 3
systemctl is-active --quiet "$APP.service" || die "$APP did not start again. Send me: sudo journalctl -u $APP -n 40"
ok "Rehearsal guard lifted; $APP marked live (step 7 will not put the guard back)."

say "Step 10b · 4 of 5 · Its Caddy site, and the real certificates"
install_file files/caddy/Caddyfile /etc/caddy/Caddyfile 0644
if [[ $TEST_MODE == 1 ]] && ! grep -q local_certs /etc/caddy/Caddyfile; then
  awk '{print} /^[[:space:]]*email / {print "\tlocal_certs"}' "$KIT_DIR/files/caddy/Caddyfile" > /etc/caddy/Caddyfile
fi
install -d -m 0755 /etc/caddy/sites
install_file "$SITE_FILE" "/etc/caddy/sites/$APP.caddy" 0644
runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
  || die "the Caddy settings do not validate. Send me: sudo -u caddy caddy validate --config /etc/caddy/Caddyfile"
systemctl reload caddy
want_issuer="O ?= ?(Let's Encrypt|ZeroSSL)"
[[ $TEST_MODE == 1 ]] && want_issuer='Caddy Local Authority'
for name in "${NAMES[@]}"; do
  issuer=""
  for ((waited = 0; waited < 180; waited += 5)); do
    # Until the certificate is there this finds nothing, which is not an error: keep waiting.
    issuer="$(echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$name" 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null)" || true
    [[ $issuer =~ $want_issuer ]] && break
    sleep 5
  done
  [[ $issuer =~ $want_issuer ]] || die "no certificate for $name after 3 minutes. Send me: sudo journalctl -u caddy -n 60"
  ok "$name: certificate from ${issuer#*O = }"
done

say "Step 10b · 5 of 5 · https:// answers"
resolve=(); [[ $TEST_MODE == 1 ]] && for n in "${NAMES[@]}"; do resolve+=(--resolve "$n:443:127.0.0.1" --resolve "$n:80:127.0.0.1"); done
main_code="$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 15 "${resolve[@]}" "https://$MAIN$HEALTH" || true)"
[[ $main_code =~ ^2 ]] || die "https://$MAIN$HEALTH answered HTTP $main_code. Send me this screen."
ok "https://$MAIN$HEALTH: HTTP $main_code"
for name in "${NAMES[@]:1}"; do
  r="$(curl -q -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 "${resolve[@]}" "https://$name/" || true)"
  ok "https://$name/: $r"
done
r="$(curl -q -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 "${resolve[@]}" "http://$MAIN/" || true)"
ok "http://$MAIN/: $r"

if (( WAS_LIVE )); then
  cat <<EOF

${C_OK}$APP was already live; its site now has these names: ${NAMES[*]}.${C_OFF}
Then:  sudo starvex-check 10

EOF
  exit 0
fi
cat <<EOF

${C_OK}$APP is live on the new server.${C_OFF} https://$MAIN/
Then:
  1. Look at it in your browser. Sign in to its admin page (your password is unchanged).
  2. UptimeRobot: add a monitor for  https://$MAIN$HEALTH  (5 minutes, your email).
  3. Stop its Azure copy (it stays stopped for two weeks as a fallback, then step 16 deletes it).
  4. sudo starvex-check all

EOF
