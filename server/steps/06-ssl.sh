#!/usr/bin/env bash
# STARVEX step 6: HTTPS, proven on the server's own name (vds1.starvex.co.za) before any app moves.
#
#   1. checks in PUBLIC DNS (Cloudflare's resolver) that vds1.starvex.co.za points at this server
#   2. gets a test certificate from Let's Encrypt's STAGING service first: a mistake there costs nothing
#   3. then the real certificate. From now on Caddy renews it by itself, well before it expires.
#
# Ports 80 and 443 start answering (the firewall has allowed them since step 1); every http:// request is
# redirected to https://. Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/06-ssl.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly SITE="$SERVER_FQDN"
readonly STAGING_CA=https://acme-staging-v02.api.letsencrypt.org/directory
readonly REAL_ISSUER="O ?= ?(Let's Encrypt|ZeroSSL)"
readonly CADDY_STORE=/var/lib/caddy/.local/share/caddy

systemctl is-active --quiet caddy || die "Caddy is not running. Run step 5 first."
apt_quiet install curl openssl >/dev/null

# The issuer of the certificate Caddy presents for the site right now (empty if none).
issuer_now() {
  echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$SITE" 2>/dev/null \
    | openssl x509 -noout -issuer 2>/dev/null
}
# wait_for_issuer <regex> <seconds>: true once the presented certificate's issuer matches.
wait_for_issuer() {
  local waited
  for ((waited = 0; waited < $2; waited += 5)); do
    ISSUER="$(issuer_now)"
    [[ $ISSUER =~ $1 ]] && return 0
    sleep 5
  done
  return 1
}
use_caddyfile() {   # validate, then load, the Caddyfile now in /etc/caddy
  runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
    || die "the Caddyfile does not validate. Send me: sudo -u caddy caddy validate --config /etc/caddy/Caddyfile"
  systemctl reload caddy
}

say "Step 6 · 1 of 3 · Does $SITE point at this server in public DNS?"
my_ip="$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
if [[ $TEST_MODE == 1 ]]; then
  warn "test mode: public DNS not checked (this copy is not on the internet)"
else
  dns_ip="$(curl -fsS --max-time 10 -H 'accept: application/dns-json' \
            "https://cloudflare-dns.com/dns-query?name=$SITE&type=A" \
            | python3 -c 'import json, sys; print(" ".join(a["data"] for a in json.load(sys.stdin).get("Answer", []) if a.get("type") == 1))')"
  [[ $dns_ip == "$my_ip" ]] || die "public DNS says $SITE is '${dns_ip:-nothing}', but this server is $my_ip. Fix the DNS record first."
  ok "$SITE -> $dns_ip, which is this server."
fi

say "Step 6 · 2 of 3 · A test certificate from Let's Encrypt's staging service"
if [[ $TEST_MODE == 1 ]]; then
  # The throwaway copy cannot be reached from the internet, so it uses Caddy's own local authority instead.
  if grep -q 'local_certs' "$KIT_DIR/files/caddy/Caddyfile"; then
    install_file files/caddy/Caddyfile /etc/caddy/Caddyfile 0644
  else
    awk '{print} /^[[:space:]]*email / {print "\tlocal_certs"}' "$KIT_DIR/files/caddy/Caddyfile" > /etc/caddy/Caddyfile
  fi
  use_caddyfile
  wait_for_issuer 'Caddy Local Authority' 60 || die "no local test certificate. Send me: sudo journalctl -u caddy -n 40"
  warn "test mode: local certificate ($ISSUER); the real one is skipped"
else
  awk -v ca="$STAGING_CA" '{print} /^[[:space:]]*email / {print "\tacme_ca " ca}' "$KIT_DIR/files/caddy/Caddyfile" > /etc/caddy/Caddyfile
  use_caddyfile
  wait_for_issuer 'STAGING' 180 \
    || die "no staging certificate after 3 minutes. Nothing real was asked for yet. Send me: sudo journalctl -u caddy -n 60"
  ok "Staging certificate obtained ($ISSUER): the whole chain works."

  say "Step 6 · 3 of 3 · The real certificate"
  install_file files/caddy/Caddyfile /etc/caddy/Caddyfile 0644
  use_caddyfile
  wait_for_issuer "$REAL_ISSUER" 180 \
    || die "no real certificate after 3 minutes. Send me: sudo journalctl -u caddy -n 60"
  ok "Real certificate obtained ($ISSUER)."
  # The staging certificate is no longer used; remove it so only real ones remain.
  rm -rf "$CADDY_STORE/certificates/acme-staging-v02.api.letsencrypt.org-directory" \
         "$CADDY_STORE/acme/acme-staging-v02.api.letsencrypt.org-directory"
fi

code_and_target="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 --resolve "$SITE:80:127.0.0.1" "http://$SITE/")"
[[ $code_and_target == "308 https://$SITE/" ]] || die "http://$SITE/ answered '$code_and_target' instead of a redirect to https. Send me this screen."
ok "http://$SITE/ redirects to https://$SITE/"

cat <<EOF

${C_OK}Step 6 finished.${C_OFF} https://$SITE/ shows "VDS ready" with a trusted certificate.
Restart once, so the checks also prove HTTPS comes back by itself:

  1. Here:                         sudo reboot
  2. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 6
  3. Then:                         ssh vds        and then        sudo starvex-check all
  4. In your browser:              https://www.ssllabs.com/ssltest/  ->  $SITE
                                   (tick "Do not show the results on the boards"); send me the grade.

EOF
