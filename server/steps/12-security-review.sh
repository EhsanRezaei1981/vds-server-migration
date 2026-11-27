#!/usr/bin/env bash
# STARVEX step 12: the security review, once every app runs here.
#
#   1. Caddy's newer settings: no other website may show an app's pages inside a frame (clickjacking: IAM and
#      PAVEX sent no such header), and the www names send HSTS and no longer name the server software.
#      The new Caddyfile and every live app's site are checked together before anything is replaced, and
#      Caddy reloads without dropping a connection; no app restarts.
#   2. Tells you what comes next: the step 12 checks, then the restart test.
# Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/12-security-review.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

say "Step 12 · 1 of 2 · Caddy's newer settings, checked before they replace the running ones"
mapfile -t live < <(find /var/lib/starvex/live -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)
(( ${#live[@]} )) || die "no app is marked live on this server (/var/lib/starvex/live is empty)."
for app in "${live[@]}"; do
  [[ -f $KIT_DIR/files/caddy/sites/$app.caddy ]] || die "$app is live but the kit has no Caddy site for it (files/caddy/sites/$app.caddy)."
done
stage=$(mktemp -d /run/starvex-caddy.XXXXXX)
trap 'rm -rf "$stage"' EXIT
cp "$KIT_DIR/files/caddy/Caddyfile" "$stage/Caddyfile"
if [[ $TEST_MODE == 1 ]] && ! grep -q local_certs "$stage/Caddyfile"; then
  # The throwaway test copy has no public names: Caddy's own test certificates, as step 10b does there.
  awk '{print} /^[[:space:]]*email / {print "\tlocal_certs"}' "$KIT_DIR/files/caddy/Caddyfile" > "$stage/Caddyfile"
fi
install -d "$stage/sites"
for app in "${live[@]}"; do cp "$KIT_DIR/files/caddy/sites/$app.caddy" "$stage/sites/"; done
chmod -R a+rX "$stage"
runuser -u caddy -- caddy validate --config "$stage/Caddyfile" --adapter caddyfile >/dev/null 2>"$stage/validate.err" \
  || { cat "$stage/validate.err" >&2; die "the new Caddy settings do not validate (above). Nothing was changed. Send me this screen."; }
ok "The new settings validate, with the sites of: ${live[*]}"

if [[ $TEST_MODE == 1 ]]; then
  install -o root -g root -m 0644 "$stage/Caddyfile" /etc/caddy/Caddyfile
else
  install_file files/caddy/Caddyfile /etc/caddy/Caddyfile 0644
fi
for app in "${live[@]}"; do install_file "files/caddy/sites/$app.caddy" "/etc/caddy/sites/$app.caddy" 0644; done
systemctl reload caddy || die "Caddy did not take the new settings. Send me: sudo journalctl -u caddy -n 40"
sleep 2
systemctl is-active --quiet caddy || die "Caddy stopped after the reload. Send me: sudo journalctl -u caddy -n 40"
ok "Caddy reloaded (the old settings are kept in $BACKUP_DIR)."

say "Step 12 · 2 of 2 · What the browsers get now"
mapfile -t names < <(cat /etc/caddy/Caddyfile /etc/caddy/sites/*.caddy \
  | grep -E '^[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,}([[:space:]]*,[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,})*[[:space:]]*\{' \
  | sed 's/{.*//' | tr ',' '\n' | tr -d ' \t' | sed '/^$/d')
for n in "${names[@]}"; do
  # A header that is not there is the normal case here (grep finding nothing is not an error).
  h=$(curl -q -s -o /dev/null -D - --max-time 10 --resolve "$n:443:127.0.0.1" "https://$n/" 2>/dev/null | tr -d '\r' || true)
  code=$(awk 'NR == 1 {print $2}' <<<"$h")
  frame=$(grep -iE '^(x-frame-options|content-security-policy):' <<<"$h" | grep -ioE 'DENY|SAMEORIGIN|frame-ancestors[^;]*' | head -n 1 || true)
  hsts=$(grep -i '^strict-transport-security:' <<<"$h" | grep -oE 'max-age=[0-9]+' || true)
  server=$(grep -i '^server:' <<<"$h" | cut -d: -f2- | tr -d ' ' || true)
  printf '    %-30s HTTP %-4s HSTS %-17s frames %-22s server %s\n' "$n" "${code:--}" "${hsts:-none}" "${frame:--}" "${server:-hidden}"
done

cat <<EOF

${C_OK}Step 12's change is in place.${C_OFF} Now:
  1.  sudo starvex-check 12          (the review: headers, logins and sudo, stale services, secrets,
                                      backups after the move, visitors' addresses, Lynis, Ubuntu Pro)
  2.  The restart test:  sudo reboot   then, 5 minutes later:  sudo starvex-check all
  3.  On your PC, from home and again from your phone's hotspot:
        G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 12
EOF
