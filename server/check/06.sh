# Step 6 checks: HTTPS on vds1.starvex.co.za, tested from the server itself (the PC check tests it from
# outside). Sourced by starvex-check.
# shellcheck shell=bash

site=vds1.starvex.co.za
caddy_store=/var/lib/caddy/.local/share/caddy

section "Step 6 · Caddy on the internet"
expect "Caddy's open ports (web only)" \
       "$(ss -H -tulnp 2>/dev/null | grep '"caddy"' | awk '{print $1 ":" $5}' | LC_ALL=C sort -u | paste -sd' ')" \
       "tcp:*:443 tcp:*:80 udp:*:443"
if grep -qE "^${site//./\\.} \{" /etc/caddy/Caddyfile; then pass "Site $site is in the Caddyfile"; else fail "Site $site is not in the Caddyfile"; fi

section "Step 6 · Answers for $site (from this server, through Caddy)"
redirect=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 --resolve "$site:80:127.0.0.1" "http://$site/" 2>&1)
expect "http:// is redirected to https://" "$redirect" "308 https://$site/"
headers=$(curl -sS -D - -o /tmp/starvex-check-body --max-time 10 --resolve "$site:443:127.0.0.1" "https://$site/" 2>&1); curl_rc=$?
if (( curl_rc == 0 )); then pass "https:// works with a certificate this server trusts"; else fail "https:// failed (curl exit $curl_rc): $(head -n 1 <<<"$headers")"; fi
expect "Status" "$(head -n 1 <<<"$headers" | awk '{print $2}')" "200"
expect "Page" "$(cat /tmp/starvex-check-body 2>/dev/null)" "VDS ready"
rm -f /tmp/starvex-check-body
hdr() { grep -i "^$1:" <<<"$headers" | head -n 1 | cut -d: -f2- | tr -d '\r' | sed 's/^ *//'; }
expect "HSTS (browsers keep using https for a year)" "$(hdr strict-transport-security)" "max-age=31536000"
expect "X-Content-Type-Options" "$(hdr x-content-type-options)" "nosniff"
expect "Referrer-Policy" "$(hdr referrer-policy)" "strict-origin-when-cross-origin"
expect "X-Frame-Options" "$(hdr x-frame-options)" "DENY"
expect "Content-Security-Policy" "$(hdr content-security-policy)" "default-src 'none'; frame-ancestors 'none'"
expect "Server header (hidden)" "$(hdr server)" ""
if [[ $(hdr alt-svc) == *h3=* ]]; then pass "HTTP/3 offered: $(hdr alt-svc)"; else note "HTTP/3 not offered (alt-svc: $(hdr alt-svc))"; fi

section "Step 6 · The certificate"
cert=$(echo | timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$site" 2>/dev/null | openssl x509 -noout -issuer -enddate -ext subjectAltName 2>/dev/null)
issuer=$(sed -n 's/^issuer=//p' <<<"$cert")
public_issuer="O ?= ?(Let's Encrypt|ZeroSSL)"
if [[ $issuer =~ $public_issuer ]]; then pass "Issued by a public authority: $issuer"; else fail "Issuer: '${issuer:-no certificate}' (should be Let's Encrypt or ZeroSSL, not staging)"; fi
expect "Names in the certificate" "$(grep -oE 'DNS:[^, ]+' <<<"$cert" | paste -sd' ')" "DNS:$site"
end=$(sed -n 's/^notAfter=//p' <<<"$cert")
days_left=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
if (( days_left >= 14 )); then pass "Valid for another $days_left days (Caddy renews well before the end)"; else fail "Only $days_left days left (Caddy should have renewed it). Send: sudo journalctl -u caddy -n 60"; fi
expect "Certificates from the staging (test) service left on the server" \
       "$(find "$caddy_store/certificates" -maxdepth 1 -type d -name '*staging*' 2>/dev/null | wc -l)" "0"
expect "Caddy's certificate store: permissions, owner" "$(stat -c '%a %U' "$caddy_store" 2>/dev/null)" "700 caddy"
expect "Private keys readable by anyone but caddy" \
       "$(find "$caddy_store" -name '*.key' -perm /077 2>/dev/null | wc -l)" "0"

section "Step 6 · Protocols, and names Caddy does not serve"
# handshake <openssl options...>: "ok" if a TLS handshake completed, "refused" otherwise
handshake() { if echo | timeout 10 openssl s_client -connect 127.0.0.1:443 "$@" 2>/dev/null | grep -q -- '-----BEGIN CERTIFICATE-----'; then echo ok; else echo refused; fi; }
expect "TLS 1.3" "$(handshake -servername "$site" -tls1_3)" "ok"
expect "TLS 1.2" "$(handshake -servername "$site" -tls1_2)" "ok"
expect "TLS 1.1 (old, unsafe)" "$(handshake -servername "$site" -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0')" "refused"
expect "TLS 1.0 (old, unsafe)" "$(handshake -servername "$site" -tls1 -cipher 'DEFAULT:@SECLEVEL=0')" "refused"
expect "HTTPS for a name this server does not serve" "$(handshake -servername unknown.example.com)" "refused"
expect "HTTPS with no name at all (bare IP)" "$(handshake -noservername)" "refused"
unknown_body=$(curl -sS --max-time 10 -H 'Host: unknown.example.com' http://127.0.0.1/ 2>/dev/null)
expect "Content shown over http:// for a name this server does not serve" "${unknown_body:-nothing}" "nothing"
