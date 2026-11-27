# Step 12 checks: the security review once every app runs here (D14 moved the apps straight across, so this also
# carries what the skipped rehearsal and waves would have proven: headers on every name, the backups holding the
# moved apps, visitors' real addresses reaching the apps, and a restart bringing everything back).
# Sourced by starvex-check; read-only.
source "$KIT/lib/apps.sh"
pg_port12=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
psql12() { runuser -u postgres -- /usr/lib/postgresql/18/bin/psql -X -qAt -h /var/run/postgresql -p "${pg_port12:-5432}" "$@" 2>/dev/null; }
live12=$(find /var/lib/starvex/live -maxdepth 1 -type f -printf '%T@ %f\n' 2>/dev/null | sort -n)
newest_live12=$(tail -n 1 <<<"$live12" | cut -d' ' -f1 | cut -d. -f1)

section "Step 12 · Every public name, as a browser sees it (through Caddy, on this machine)"
mapfile -t names12 < <(cat /etc/caddy/Caddyfile /etc/caddy/sites/*.caddy 2>/dev/null \
  | grep -E '^[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,}([[:space:]]*,[[:space:]]*([a-z0-9-]+\.)+[a-z]{2,})*[[:space:]]*\{' \
  | sed 's/{.*//' | tr ',' '\n' | tr -d ' \t' | sed '/^$/d')
for n in "${names12[@]}"; do
  hdrs12=$(curl -q -s -o /dev/null -D - --max-time 10 --resolve "$n:443:127.0.0.1" "https://$n/" 2>/dev/null | tr -d '\r')
  hv12() { grep -i "^$1:" <<<"$hdrs12" | head -n 1 | cut -d: -f2- | sed 's/^ *//'; }
  code12=$(awk 'NR == 1 {print $2}' <<<"$hdrs12")
  if [[ -z $code12 ]]; then fail "https://$n/: no answer within 10 seconds (is its app running?  sudo starvex-check 10)"; continue; fi
  problems12=""
  age12=$(hv12 strict-transport-security | grep -oE 'max-age=[0-9]+' | cut -d= -f2)
  (( ${age12:-0} >= 15552000 )) || problems12+="HSTS missing or under 180 days; "
  [[ -z $(hv12 server) ]] || problems12+="names its server software ($(hv12 server)); "
  [[ -z $(hv12 x-powered-by) ]] || problems12+="says what it is built with (X-Powered-By: $(hv12 x-powered-by)); "
  if [[ $code12 =~ ^30[178]$ ]]; then
    loc12=$(hv12 location)
    [[ $loc12 =~ ^https:// ]] || problems12+="redirects to '${loc12:-nowhere}', not https; "
    what12="sends visitors to ${loc12%/}, with HSTS"
  elif [[ $code12 =~ ^2 ]]; then
    [[ $(hv12 x-content-type-options) == nosniff ]] || problems12+="no X-Content-Type-Options nosniff; "
    xfo12=$(hv12 x-frame-options); csp12=$(hv12 content-security-policy)
    [[ ${xfo12^^} =~ ^(DENY|SAMEORIGIN)$ || $csp12 == *frame-ancestors* ]] \
      || problems12+="any website may show it inside a frame (no X-Frame-Options, no CSP frame-ancestors); "
    what12="HTTP $code12; HSTS, nosniff, no framing by other websites"
  else
    problems12+="answered HTTP ${code12:-nothing}; "
  fi
  if [[ -z $problems12 ]]; then pass "https://$n/: $what12; server software not named"; else fail "https://$n/: ${problems12%; }"; fi
done

section "Step 12 · Who may log in, and who may use sudo"
count_keys12() { local c=0; [[ -f $1 ]] && c=$(grep -cE '^[^#[:space:]]' "$1" 2>/dev/null); echo "${c:-0}"; }
keys12="ehsan:$(count_keys12 /home/ehsan/.ssh/authorized_keys) deploy:$(count_keys12 /etc/ssh/starvex-keys/deploy)"
keys12+=" backup-pull:$(count_keys12 /etc/ssh/starvex-keys/backup-pull) root:$(count_keys12 /root/.ssh/authorized_keys)"
expect "SSH keys, per login (one each, none for root)" "$keys12" "ehsan:1 deploy:1 backup-pull:1 root:0"
# Every sudo rule, wherever it is. Expected: root, the sudo group (members checked in step 1), Ubuntu's %admin
# (harmless while that group has no members) and deploy's restart lines in starvex-deploy (checked in step 7).
bad12=""; harmless12=""
while IFS=: read -r file12 line12; do
  line12="${line12#"${line12%%[![:space:]]*}"}"
  subject12=${line12%%[[:space:]]*}
  case "$subject12" in
    root|%sudo) continue ;;
    deploy) [[ $file12 == /etc/sudoers.d/starvex-deploy ]] && continue ;;
    %admin) [[ -z $(getent group admin | cut -d: -f4) ]] && continue ;;
  esac
  if [[ $subject12 == %* ]]; then
    members12=$(getent group "${subject12#%}" | cut -d: -f4)
    if [[ -n $members12 ]]; then bad12+="$subject12 in $file12 (members: $members12); "
    else harmless12+="$subject12 in $file12 (no such group, or no members); "; fi
  elif id -u "$subject12" >/dev/null 2>&1; then
    bad12+="$subject12 in $file12; "
  else
    harmless12+="$subject12 in $file12 (no such account); "
  fi
done < <(grep -HvE '^[[:space:]]*(#|$|Defaults|@include|(User|Runas|Host|Cmnd)_Alias)' /etc/sudoers /etc/sudoers.d/* 2>/dev/null \
         | grep -vE '^/etc/sudoers\.d/[^:]*[.~][^:]*:')
expect "sudo rules for anyone else" "${bad12:-none}" "none"
[[ -z $harmless12 ]] || note "sudo rules for accounts or groups that do not exist (cloud-init writes one for its default user): ${harmless12%; }. Harmless while they do not exist; read the file and delete it if nothing needs it"
info "Files in /etc/sudoers.d: $(ls /etc/sudoers.d 2>/dev/null | paste -sd' ')"

section "Step 12 · Nothing stale"
nr12=$(needrestart -b -r l 2>/dev/null)
ksta12=$(sed -n 's/^NEEDRESTART-KSTA: *//p' <<<"$nr12")
case "$ksta12" in
  1) pass "The running kernel is the newest installed ($(uname -r))" ;;
  "") note "needrestart gave no kernel status" ;;
  *) fail "A newer kernel is installed than the one running ($(uname -r)): restart the server (sudo reboot)" ;;
esac
svc12=$(sed -n 's/^NEEDRESTART-SVC: *//p' <<<"$nr12" | paste -sd' ')
if [[ -z $svc12 ]]; then
  pass "Services still running old libraries after an update: none"
else
  fail "Services still running old libraries after an update: $svc12. Restart the server (sudo reboot), or just them:  sudo needrestart -r a"
fi
if [[ -e /var/run/reboot-required ]]; then
  fail "A restart is waiting (for: $(paste -sd' ' /var/run/reboot-required.pkgs 2>/dev/null)): sudo reboot"
else
  pass "No restart waiting"
fi

section "Step 12 · Secrets"
expect "/etc/starvex (permissions, owner)" "$(stat -c '%a %U' /etc/starvex 2>/dev/null)" "700 root"
loose12=$(find /etc/starvex -mindepth 1 \( ! -type f -o ! -perm 0600 -o ! -user root \) -printf '%f ' 2>/dev/null)
expect "Files in /etc/starvex that are not plain files, 600, root's" "${loose12:-none}" "none"
# The same secret in two apps' files means one app's leak opens the other. Values are compared, never shown.
# Not secrets, so not compared: IDs (GUIDs), addresses (URLs, emails, host names) and numbers.
shared12=$(python3 -I - /etc/starvex/*.env <<'PY'
import re, sys
seen = {}
skip = re.compile(r'^([0-9a-fA-F-]{36}|https?://\S+|[^@\s]+@[^@\s]+|([a-z0-9-]+\.)+[a-z]{2,}|\d+)$')
for path in sys.argv[1:]:
    for raw in open(path, encoding='utf-8', errors='replace'):
        m = re.match(r'^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$', raw.rstrip('\n'))
        if not m:
            continue
        name, value = m.group(1), m.group(2).strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in '"\'':
            value = value[1:-1]
        if len(value) < 16 or skip.match(value):
            continue
        seen.setdefault(value, set()).add((path.rsplit('/', 1)[-1], name))
key = re.compile(r'SecretsMasterKey|JwtSigningKey|APP_SECRET|DATA_ENCRYPTION_KEY|ADMIN_JWT_SECRET|ApiKey|PASSWORD|Password', re.I)
for value, where in seen.items():
    if len({f for f, _ in where}) < 2:
        continue
    names = sorted({n for _, n in where})
    kind = 'FAIL' if any(key.search(n) for n in names) else 'NOTE'
    print(kind + '\t' + ', '.join(names) + ' in ' + ', '.join(sorted({f for f, _ in where})))
PY
)
if [[ -z $shared12 ]]; then
  pass "No secret is used by two apps (every value of 16+ characters in /etc/starvex is in one file only)"
else
  while IFS=$'\t' read -r kind12 what12; do
    if [[ $kind12 == FAIL ]]; then fail "The same key or password in two apps' files: $what12"; else note "The same value in two apps' files: $what12"; fi
  done <<<"$shared12"
fi
info "Settings carried over from Azure (D15) and which to replace: decision D17 in the runbook"

section "Step 12 · The backups hold the moved apps"
latest12=$(find /var/backups/starvex -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
  -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}' -printf '%f\n' 2>/dev/null | sort | tail -n 1)
if [[ -z $latest12 || -z $newest_live12 ]]; then
  fail "No backup, or no app marked live, to compare"
else
  hhmm12=${latest12#*_}
  backup_s12=$(date -d "${latest12%_*} ${hhmm12:0:2}:${hhmm12:2:2} UTC" +%s 2>/dev/null || echo 0)
  if (( backup_s12 > newest_live12 )); then
    pass "Newest backup ($latest12 UTC) was made after the last app went live ($(date -u -d "@$newest_live12" '+%Y-%m-%d %H:%M') UTC): every moved app's data is in it (step 8's checks list each file)"
  else
    fail "Newest backup ($latest12 UTC) is older than the last app's move ($(date -u -d "@$newest_live12" '+%Y-%m-%d %H:%M') UTC). Wait for tonight's (00:30 UTC) or run:  sudo systemctl start starvex-backup"
  fi
fi
info "On your PC: check-from-pc.ps1 -Step 12 checks the copy it pulled; then run restore-drill.ps1 on it"

section "Step 12 · Visitors' real addresses reach the apps"
# IAM limits sign-in attempts per address, so it must see each visitor's own, not Caddy's 127.0.0.1.
iam_live12=$(stat -c %Y /var/lib/starvex/live/iam 2>/dev/null)
if [[ -n $iam_live12 ]]; then
  own12=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
  read -r total12 local12 self12 < <(psql12 -d dbStarvexIAM -F ' ' -c "
    SELECT count(*),
           count(*) FILTER (WHERE ip_address << inet '127.0.0.0/8' OR ip_address = inet '::1'
                              OR ip_address << inet '10.0.0.0/8' OR ip_address << inet '172.16.0.0/12'
                              OR ip_address << inet '192.168.0.0/16' OR ip_address << inet 'fc00::/7'),
           count(*) FILTER (WHERE host(ip_address) = '${own12:-0.0.0.0}')
      FROM sessions WHERE created_at > to_timestamp($iam_live12)")
  if [[ -z $total12 ]]; then
    fail "Could not read IAM's sign-ins (database dbStarvexIAM)"
  elif (( total12 == 0 )); then
    note "Nobody has signed in to IAM since it moved: sign in once at https://iam.starvex.co.za, then run this again"
  elif (( local12 > 0 )); then
    fail "IAM recorded this machine's own or a private address for $local12 of $total12 sign-ins since it moved: it does not see visitors' addresses"
  else
    pass "IAM sees visitors' own addresses: $((total12 - self12)) of $total12 sign-ins since the move came from the internet$( (( self12 )) && echo ", $self12 from this server's public address (an app signing someone in)")"
  fi
else
  info "IAM is not live here"
fi

section "Step 12 · Lynis and Ubuntu Pro"
index12=$(sed -n 's/^hardening_index=//p' /var/log/lynis-report.dat 2>/dev/null | tail -n 1)
if [[ -z $index12 ]]; then
  note "No Lynis report yet: run  sudo starvex-check 1"
elif (( index12 >= 71 )); then
  pass "Lynis hardening index $index12 (step 1's was 71; report of $(date -u -r /var/log/lynis-report.dat '+%Y-%m-%d %H:%M') UTC)"
else
  fail "Lynis hardening index $index12 is below step 1's 71"
fi
pro12=$(pro security-status --format json 2>/dev/null | python3 -I -c '
import json, sys
d = json.load(sys.stdin); s = d.get("summary", {})
ua = s.get("ua", {})
print(int(bool(ua.get("attached"))), " ".join(ua.get("enabled_services") or []) or "-", s.get("num_universe_packages", "?"))' 2>/dev/null)
read -r attached12 services12 universe12 <<<"${pro12:-? - ?}"
if [[ $attached12 == 1 && $services12 == *esm-apps* ]]; then
  pass "Ubuntu Pro attached; ESM Apps on (security fixes for the $universe12 packages from universe)"
else
  note "$universe12 installed packages come from Ubuntu's universe section (fail2ban, lynis, age among them): they get security fixes only with Ubuntu Pro's ESM Apps, which is not on. Decision D16"
fi

section "Step 12 · A restart brings everything back"
boot12=$(date -d "$(uptime -s)" +%s 2>/dev/null || echo 0)
if [[ -n $newest_live12 ]] && (( boot12 > newest_live12 )); then
  pass "This server restarted after the last app went live (up since $(uptime -s)) and every check here ran after that restart"
else
  note "Not restarted since the last app went live (up since $(uptime -s)). The restart test:  sudo reboot  then, 5 minutes later,  sudo starvex-check all"
fi
