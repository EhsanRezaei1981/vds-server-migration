# Step 7 checks: where the apps live, who can touch what, the deploy and backup-pull logins, and (while the
# canaries are deployed) what an app can and cannot do from inside its sandbox. Sourced by starvex-check.
# shellcheck shell=bash

# shellcheck source=/dev/null
source "$KIT/lib/apps.sh"
mapfile -t apps7 < <(app_names)
key_dir=/etc/ssh/starvex-keys
release_tool=/usr/local/sbin/starvex-release

# denied <linux account> <command...>: PASS-worthy when the account is refused
denied() { local who=$1; shift; ! runuser -u "$who" -- "$@" >/dev/null 2>&1; }
same_as_kit() {  # same_as_kit <kit path> <installed path>
  if cmp -s "$KIT/$1" "$2"; then pass "$2 matches the kit"; else fail "$2 differs from the kit (or is missing)"; fi
}

section "Step 7 · The deploy and backup-pull logins"
for who in deploy backup-pull; do
  if id "$who" >/dev/null 2>&1; then pass "Login $who exists"; else fail "Login $who is missing"; fi
done
expect "deploy: shell (needed to start the release tool), password" \
       "$(getent passwd deploy | cut -d: -f7) $(passwd -S deploy 2>/dev/null | awk '{print $2}')" "/bin/sh L"
expect "backup-pull: shell, password" \
       "$(getent passwd backup-pull | cut -d: -f7) $(passwd -S backup-pull 2>/dev/null | awk '{print $2}')" "/usr/sbin/nologin L"
expect "deploy's groups (its own, SSH, and each app's code)" \
       "$(id -nG deploy 2>/dev/null | tr ' ' '\n' | LC_ALL=C sort | paste -sd' ')" \
       "$(printf '%s\n' deploy ssh-users "${apps7[@]}" | LC_ALL=C sort | paste -sd' ')"
expect "backup-pull's groups" "$(id -nG backup-pull 2>/dev/null | tr ' ' '\n' | LC_ALL=C sort | paste -sd' ')" "backup-pull ssh-users"
for f in deploy:deploy backup-pull:backup; do
  who=${f%%:*} kit_key="$KIT/keys/${f#*:}.pub"
  case $who in
    deploy) want="restrict,command=\"$release_tool\" $(head -n 1 "$kit_key")" ;;
    *)      want="restrict $(head -n 1 "$kit_key")" ;;
  esac
  if [[ "$(cat "$key_dir/$who" 2>/dev/null)" == "$want" ]]; then
    pass "$key_dir/$who: only the $who key from the kit ($(ssh-keygen -lf "$kit_key" | awk '{print $2}')), restricted"
  else
    fail "$key_dir/$who differs from what the kit expects (or is missing)"
  fi
  expect "$key_dir/$who (permissions, owner)" "$(stat -c '%a %U' "$key_dir/$who" 2>/dev/null)" "644 root"
done
expect "Key files in $key_dir" "$(find "$key_dir" -mindepth 1 2>/dev/null | LC_ALL=C sort | paste -sd' ')" "$key_dir/backup-pull $key_dir/deploy"
expect "$key_dir (permissions, owner)" "$(stat -c '%a %U' "$key_dir" 2>/dev/null)" "755 root"

section "Step 7 · SSH rules for them (what SSH really uses)"
as_deploy=$(sshd -T -C "user=deploy,host=pc,addr=203.0.113.1" 2>/dev/null)
as_backup=$(sshd -T -C "user=backup-pull,host=pc,addr=203.0.113.1" 2>/dev/null)
as_you=$(sshd -T -C "user=ehsan,host=pc,addr=203.0.113.1" 2>/dev/null)
sshv() { awk -v k="$2" '$1 == k {sub(/^[^ ]+ /, ""); print; exit}' <<<"$1"; }
expect "deploy: the only thing it can run" "$(sshv "$as_deploy" forcecommand)" "$release_tool"
expect "deploy: terminal" "$(sshv "$as_deploy" permittty)" "no"
expect "deploy: tunnels and forwarding" "$(sshv "$as_deploy" disableforwarding)" "yes"
expect "deploy: where its key may be" "$(sshv "$as_deploy" authorizedkeysfile)" "$key_dir/%u"
expect "backup-pull: the only thing it can run" "$(sshv "$as_backup" forcecommand)" "internal-sftp -R"
expect "backup-pull: locked inside" "$(sshv "$as_backup" chrootdirectory)" "/var/backups/starvex"
expect "backup-pull: terminal" "$(sshv "$as_backup" permittty)" "no"
expect "backup-pull: tunnels and forwarding" "$(sshv "$as_backup" disableforwarding)" "yes"
expect "backup-pull: where its key may be" "$(sshv "$as_backup" authorizedkeysfile)" "$key_dir/%u"
expect "Your login: no forced command" "$(sshv "$as_you" forcecommand)" "none"
expect "Your login: keys still in your own file" "$(sshv "$as_you" authorizedkeysfile)" ".ssh/authorized_keys .ssh/authorized_keys2"
expect "Socket forwarding (anyone)" "$(sshv "$as_you" allowstreamlocalforwarding)" "no"
same_as_kit files/ssh/03-starvex-logins.conf /etc/ssh/sshd_config.d/03-starvex-logins.conf
bad_path=""
for p in /var /var/backups /var/backups/starvex; do
  [[ "$(stat -c '%U' "$p" 2>/dev/null)" == root && "$(stat -c '%A' "$p" 2>/dev/null | cut -c9)" != w ]] || bad_path+="$p "
  [[ $p == /var/backups/starvex || "$(stat -c '%A' "$p" 2>/dev/null | cut -c6)" != w ]] || bad_path+="$p "
done
expect "backup-pull's jail: every folder on the way owned by root and closed to writers" "${bad_path:-ok}" "ok"
expect "/var/backups/starvex (permissions, owner, group)" "$(stat -c '%a %U %G' /var/backups/starvex 2>/dev/null)" "750 root backup-pull"

section "Step 7 · The release tool and its sudo rule"
same_as_kit bin/starvex-release "$release_tool"
same_as_kit lib/apps.sh /usr/local/lib/starvex/apps.sh
expect "$release_tool (permissions, owner)" "$(stat -c '%a %U' "$release_tool" 2>/dev/null)" "755 root"
same_as_kit files/sudoers/starvex-deploy /etc/sudoers.d/starvex-deploy
expect "/etc/sudoers.d/starvex-deploy (permissions, owner)" "$(stat -c '%a %U' /etc/sudoers.d/starvex-deploy 2>/dev/null)" "440 root"
sudo_bad=""
for app in "${apps7[@]}"; do
  sudo -l -U deploy /usr/bin/systemctl restart "$app.service" >/dev/null 2>&1 || sudo_bad+="cannot restart $app; "
done
for cmd in "/usr/bin/systemctl stop iam.service" "/usr/bin/systemctl restart ssh.service" "/usr/bin/systemctl restart iam.service --now" \
           "/bin/sh" "/usr/bin/bash" "/usr/bin/cat /etc/starvex/iam.env" "/usr/bin/systemctl edit iam.service"; do
  # shellcheck disable=SC2086
  sudo -l -U deploy $cmd >/dev/null 2>&1 && sudo_bad+="may run: $cmd; "
done
expect "deploy's sudo: restart each app, nothing else (tried 7 other commands)" "${sudo_bad:-exactly that}" "exactly that"
# Anyone else with a password-less rule (root needs none; deploy's single rule is the file compared above).
nopasswd=$(grep -rhE '^[^#]*NOPASSWD' /etc/sudoers /etc/sudoers.d 2>/dev/null | awk '{print $1}' | grep -vxE 'root|deploy' | LC_ALL=C sort -u | paste -sd' ')
expect "Others allowed sudo without a password" "${nopasswd:-none}" "none"

section "Step 7 · App folders and secret files"
for app in "${apps7[@]}"; do
  got="$(stat -c '%a %U:%G' "/srv/$app" "/srv/$app/releases" "/srv/$app/shared" "/srv/$app/shared/home" "/srv/$app/shared/var" 2>/dev/null | paste -sd' ')"
  expect "/srv/$app: folder, releases, shared, shared/home, shared/var" "$got" \
         "750 deploy:$app 2750 deploy:$app 700 $app:$app 750 $app:$app 750 $app:$app"
done
expect "/etc/starvex (permissions, owner)" "$(stat -c '%a %U' /etc/starvex 2>/dev/null)" "700 root"
env_bad=""
for app in "${apps7[@]}"; do [[ "$(stat -c '%a %U' "/etc/starvex/$app.env" 2>/dev/null)" == "600 root" ]] || env_bad+="$app.env "; done
others=$(find /etc/starvex -mindepth 1 \( ! -type f -o ! -perm 0600 -o ! -user root \) 2>/dev/null | paste -sd' ')
expect "Secret files: one per app, each 600 root" "${env_bad:-ok}" "ok"
expect "Anything else in /etc/starvex that is not a 600 root file" "${others:-none}" "none"

section "Step 7 · Who can touch what (real attempts)"
own_code="" own_folder="" own_shared="" secrets="" cross="" deploy_data=""
for app in "${apps7[@]}"; do
  denied "$app" touch "/srv/$app/releases/.starvex-check" || own_code+="$app "
  denied "$app" touch "/srv/$app/.starvex-check" || own_folder+="$app "
  if runuser -u "$app" -- touch "/srv/$app/shared/var/.starvex-check" 2>/dev/null; then rm -f "/srv/$app/shared/var/.starvex-check"; else own_shared+="$app "; fi
  denied "$app" cat "/etc/starvex/$app.env" || secrets+="$app "
  for other in "${apps7[@]}"; do
    [[ $other == "$app" ]] && continue
    denied "$app" ls "/srv/$other" || cross+="$app>$other "
  done
  denied deploy ls "/srv/$app/shared" || deploy_data+="$app "
done
rm -f /srv/*/releases/.starvex-check /srv/*/.starvex-check
expect "An app changing its own code (releases/)" "${own_code:-refused for all}" "refused for all"
expect "An app replacing its own current release (/srv/<app>)" "${own_folder:-refused for all}" "refused for all"
expect "An app writing its own shared/var" "${own_shared:-works for all}" "works for all"
expect "An app reading its own secret file" "${secrets:-refused for all}" "refused for all"
expect "An app looking into another app's folder ($(( ${#apps7[@]} * (${#apps7[@]} - 1) )) pairs)" "${cross:-refused for all}" "refused for all"
expect "deploy looking into an app's data (shared/)" "${deploy_data:-refused for all}" "refused for all"
risky=$(find /srv/*/releases \( -type f -perm /6000 \) -o \( ! -type l -perm /022 \) 2>/dev/null | head -n 5 | paste -sd' ')
expect "Release files with set-id bits, or writable by anyone but deploy" "${risky:-none}" "none"
if denied deploy cat /etc/starvex/iam.env; then pass "deploy reading a secret file: refused"; else fail "deploy can read /etc/starvex/iam.env"; fi
if denied backup-pull ls /srv/iam; then pass "backup-pull looking into an app's folder: refused"; else fail "backup-pull can look into /srv/iam"; fi

section "Step 7 · The app services"
for app in "${apps7[@]}"; do
  unit_ok=1
  cmp -s "$KIT/files/systemd/$app.service" "/etc/systemd/system/$app.service" || unit_ok=0
  cmp -s "$KIT/files/systemd/20-sandbox.conf" "/etc/systemd/system/$app.service.d/20-sandbox.conf" || unit_ok=0
  if (( unit_ok )); then pass "$app.service and its sandbox match the kit"; else fail "$app.service or its sandbox differs from the kit (or is missing)"; fi
  expect "$app: starts by itself after a restart" "$(systemctl is-enabled "$app.service" 2>/dev/null)" "enabled"
  expect "$app: running" "$(systemctl is-active "$app.service" 2>/dev/null)" "active"
  expect "$app: runs as" "$(systemctl show -p User --value "$app.service" 2>/dev/null) $(ps -o user= -p "$(systemctl show -p MainPID --value "$app.service" 2>/dev/null)" 2>/dev/null | xargs)" "$app $app"
  exposure=$(systemd-analyze security --no-pager "$app.service" 2>/dev/null | sed -n 's/.*Overall exposure level for [^:]*: \([0-9.]*\) \([A-Z]*\).*/\1 \2/p')
  if [[ -n $exposure ]] && awk -v e="${exposure%% *}" 'BEGIN {exit !(e <= 1.5)}'; then
    pass "$app sandbox score (systemd-analyze security, 0 = sealed, 10 = wide open): $exposure"
  else
    fail "$app sandbox score: ${exposure:-not available}, should be 1.5 or lower"
  fi
  # The rehearsal guard: no internet until the cut-over (steps 13-15), when its file is removed on purpose.
  if [[ -f /etc/systemd/system/$app.service.d/90-rehearsal-guard.conf ]]; then
    deny=$(systemctl show -p IPAddressDeny --value "$app.service" 2>/dev/null)
    allow=$(systemctl show -p IPAddressAllow --value "$app.service" 2>/dev/null)
    if [[ $deny == *0.0.0.0/0* && $deny == *::/0* && $allow == *127.0.0.0/8* && $allow != *0.0.0.0/0* ]]; then
      pass "$app: rehearsal guard on (internet blocked; this machine allowed: $allow)"
    else
      fail "$app: rehearsal guard file is there but not in force (deny: '${deny:-none}', allow: '${allow:-none}')"
    fi
  else
    info "$app: rehearsal guard removed (the app is live on the internet)"
  fi
done

section "Step 7 · From inside each sandbox (the canaries' reports)"
for app in "${apps7[@]}"; do
  read -r _ port _ _ _ <<<"$(app_line "$app")"
  if [[ ! -f /srv/$app/current/CANARY ]]; then
    if [[ -e /srv/$app/current ]]; then info "$app: the real app is deployed; the canary probes are done"; else fail "$app: nothing is deployed (run canary\\deploy-canaries.ps1 on your PC)"; fi
    continue
  fi
  report=$(curl -q -s --max-time 30 "http://127.0.0.1:$port/starvex-canary" 2>/dev/null)
  if [[ $(sed -n 's/^canary=//p' <<<"$report") != "$app" ]]; then
    fail "$app canary did not answer on 127.0.0.1:$port"
    continue
  fi
  pg_own=n/a
  case $app in iam|pavex|sprout) pg_own=ok ;; esac
  wrong=""
  for kv in "code_dir_writable=no" "app_folder_writable=no" "shared_writable=yes" "secrets_readable=no" \
            "other_apps_readable=none" "home_readable=no" "other_processes_visible=0" "no_new_privs=1" "seccomp=2" \
            "capabilities=0000000000000000" "internet=blocked" "postgres_own=$pg_own" "postgres_other=refused" "mysql_local=reachable"; do
    k=${kv%%=*} w=${kv#*=}
    if [[ ! -f /etc/systemd/system/$app.service.d/90-rehearsal-guard.conf && $k == internet ]]; then continue; fi
    got=$(sed -n "s/^$k=//p" <<<"$report")
    [[ $got == "$w" ]] || wrong+="$k is '${got:-missing}' (should be $w); "
  done
  if [[ -z $wrong ]]; then
    pass "$app ($(sed -n 's/^runtime=//p' <<<"$report")): own code and folder read-only, shared/var writable, secrets/other apps/home unreadable, other processes invisible, no privileges, system calls filtered, internet blocked, PostgreSQL $( [[ $pg_own == ok ]] && echo 'own login with no password, other apps refused' || echo 'refused'), MySQL reachable"
  else
    fail "$app canary: $wrong"
  fi
done

section "Step 7 · No secret lying around"
# A master key, the JWT key or a shop's data key written out with a value anywhere outside /etc/starvex.
# Placeholders (<...>, \${...}) and values encrypted with the master key (enc:...) are not secrets.
# A value means 16+ key characters (real keys are 44-character base64), so code that only names the setting,
# like the shop's `DATA_ENCRYPTION_KEY: base64Key(32, true)` or this kit's own patterns, is not counted.
found=$(grep -rIoE '(SecretsMasterKey|JwtSigningKey|DATA_ENCRYPTION_KEY)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[A-Za-z0-9+/=_-]{16,}' \
          /srv /home /root 2>/dev/null \
        | grep -vE '[:=][[:space:]]*["'"'"']?(<|\$|\{|enc:)' | cut -d: -f1 | LC_ALL=C sort -u | paste -sd' ')
expect "Files under /srv, /home and /root holding a key setting with a value" "${found:-none}" "none"
