# Step 8 checks: the nightly encrypted backup. Sourced by starvex-check.
# shellcheck shell=bash

broot=/var/backups/starvex
# shellcheck source=/dev/null
source "$KIT/lib/apps.sh"
mapfile -t apps8 < <(app_names)
pg_port8=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
psql8() { runuser -u postgres -- /usr/lib/postgresql/18/bin/psql -X -qAt -h /var/run/postgresql -p "${pg_port8:-5432}" "$@" 2>/dev/null; }

section "Step 8 · The backup program and its timer"
for pair in "keys/backup-age.txt:/usr/local/lib/starvex/backup-age.txt" "bin/starvex-backup:/usr/local/sbin/starvex-backup" \
            "files/systemd/starvex-backup.service:/etc/systemd/system/starvex-backup.service" \
            "files/systemd/starvex-backup.timer:/etc/systemd/system/starvex-backup.timer"; do
  if cmp -s "$KIT/${pair%%:*}" "${pair#*:}"; then pass "${pair#*:} matches the kit"; else fail "${pair#*:} differs from the kit (or is missing)"; fi
done
recipient8=$(head -n 1 /usr/local/lib/starvex/backup-age.txt 2>/dev/null | tr -d '[:space:]')
if [[ $recipient8 =~ ^age1[0-9a-z]{58}$ ]] && printf 't' | age -r "$recipient8" -o /dev/null 2>/dev/null; then
  pass "Backups are encrypted to: $recipient8"
else
  fail "The backup key's public half is missing or not usable: '${recipient8:-nothing}'"
fi
expect "Nightly timer" "$(systemctl is-enabled starvex-backup.timer 2>/dev/null) $(systemctl is-active starvex-backup.timer 2>/dev/null)" "enabled active"
expect "When it runs" "$(sed -n 's/^OnCalendar=//p' /etc/systemd/system/starvex-backup.timer)" "*-*-* 00:30:00 UTC"
info "Next run: $(systemctl show starvex-backup.timer -p NextElapseUSecRealtime --value 2>/dev/null)"
expect "Result of the last run" "$(systemctl show starvex-backup.service -p Result --value 2>/dev/null)" "success"
if [[ -f /etc/starvex/backup.env ]] && grep -qE '^HC_PING_URL=https://hc-ping\.com/' /etc/starvex/backup.env; then
  pass "Missed-backup alarm (healthchecks.io) is set"
else
  note "No missed-backup alarm yet: run step 8 again with your healthchecks.io ping URL"
fi
[[ ! -e /etc/starvex/backup.env ]] || expect "/etc/starvex/backup.env (permissions, owner)" "$(stat -c '%a %U' /etc/starvex/backup.env)" "600 root"

section "Step 8 · Last night's backup"
mapfile -t nights8 < <(find "$broot" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
  -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}' -printf '%f\n' 2>/dev/null | sort)
latest8=""
(( ${#nights8[@]} )) && latest8=${nights8[${#nights8[@]}-1]}
if [[ -z $latest8 ]]; then
  fail "No backup on the server yet. Run:  sudo systemctl start starvex-backup"
else
  hhmm8=${latest8#*_}
  age_h=$(( ($(date +%s) - $(date -d "${latest8%_*} ${hhmm8:0:2}:${hhmm8:2:2} UTC" +%s 2>/dev/null || echo 0)) / 3600 ))
  if (( age_h <= 26 )); then pass "Newest backup: $latest8 ($age_h hours old)"; else fail "Newest backup: $latest8 is $age_h hours old (should be under 26)"; fi
  dir8=$broot/$latest8
  # What must be in it: every database on this server right now, and every app's files
  want=(pg-globals.sql.age)
  while read -r db; do [[ -n $db ]] && want+=("pg-$db.dump.age"); done < <(psql8 -d postgres -c \
    "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname NOT IN ('postgres','starvex_check_rls') ORDER BY 1")
  while read -r db; do [[ -n $db ]] && want+=("mysql-$db.sql.age"); done < <(mysql --protocol=socket -uroot -N -B -e \
    "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql','information_schema','performance_schema','sys') ORDER BY 1" 2>/dev/null)
  for app in "${apps8[@]}"; do [[ -d /srv/$app/shared ]] && want+=("files-$app.tar.age"); done
  missing8=""
  for f in "${want[@]}"; do [[ -s $dir8/$f ]] || missing8+="$f "; done
  if [[ -z $missing8 ]]; then
    pass "Every database and every app's files are in it (${#want[@]} files)"
  else
    fail "Not in the newest backup: ${missing8}(new since it ran? Then run:  sudo systemctl start starvex-backup)"
  fi
  plain8=""
  for f in "$dir8"/*.age; do [[ "$(head -c 21 "$f" 2>/dev/null)" == "age-encryption.org/v1" ]] || plain8+="$(basename "$f") "; done
  expect "Files that are not encrypted" "${plain8:-none}" "none"
  if (cd "$dir8" && sha256sum --quiet -c SHA256SUMS >/dev/null 2>&1); then pass "Every file matches its checksum (SHA256SUMS)"; else fail "A file does not match SHA256SUMS in $dir8"; fi
  readable8=$(grep -rlE 'CREATE TABLE|INSERT INTO|COPY public\.' "$broot" 2>/dev/null | paste -sd' ')
  expect "Readable SQL anywhere in the backups" "${readable8:-none}" "none"
  info "$(sed -n '/^file\t/,$p' "$dir8/MANIFEST.txt" 2>/dev/null | tail -n +2 | awk -F'\t' '{n++; s += $2} END {printf "%d files, %.1f MB", n, s / 1048576}')"
  grep '^NOTE:' "$dir8/MANIFEST.txt" 2>/dev/null | while read -r line; do info "$line"; done
fi
expect "Nights kept on the server (at most 14)" "$(( ${#nights8[@]} <= 14 ? 1 : 0 ))" "1"
info "Nights on the server: ${#nights8[@]} (${nights8[0]:-none} ... ${latest8:-none})"
bad8=$(find "$broot" -mindepth 1 \( \( -type d ! \( -perm 0750 -user root -group backup-pull \) \) -o \
        \( -type f ! \( -perm 0640 -user root -group backup-pull \) \) \) -printf '%P ' 2>/dev/null)
expect "Backup files not 640 root:backup-pull (folders 750)" "${bad8:-none}" "none"
stale8=$(find "$broot" -mindepth 1 -maxdepth 1 -name '.*.partial' -mmin +720 -printf '%f ' 2>/dev/null)
expect "Half-finished backups left behind" "${stale8:-none}" "none"

section "Step 8 · The keys"
keyfiles8=$(grep -rIlE 'AGE-SECRET-KEY-1[0-9A-Z]{58}' /etc /root /home /srv /var/backups /opt /usr/local 2>/dev/null | paste -sd' ')
expect "Private backup keys on this server (it must not be able to open its own backups)" "${keyfiles8:-none}" "none"
if grep -rqE 'SecretsMasterKey|DATA_ENCRYPTION_KEY' /etc/starvex 2>/dev/null && [[ -n ${latest8:-} ]]; then
  info "The secret files (/etc/starvex) are deliberately not in the backup: they live in your password records"
fi

section "Step 8 · Row-level security cannot thin out a backup"
# A scratch database with one table whose policy hides every row, even from its owner (FORCE). A normal login
# sees none of its 3 rows; the backup's way of reading (pg_dump as postgres) must still get all 3.
psql8 -d postgres -c "DROP DATABASE IF EXISTS starvex_check_rls" >/dev/null
psql8 -d postgres -c "DROP ROLE IF EXISTS starvex_check_rls_reader" >/dev/null
if psql8 -d postgres -c "CREATE DATABASE starvex_check_rls" >/dev/null && psql8 -d starvex_check_rls -c "
     CREATE ROLE starvex_check_rls_reader NOLOGIN;
     CREATE TABLE secret_rows (id int);
     INSERT INTO secret_rows VALUES (1), (2), (3);
     ALTER TABLE secret_rows ENABLE ROW LEVEL SECURITY;
     ALTER TABLE secret_rows FORCE ROW LEVEL SECURITY;
     CREATE POLICY hide_everything ON secret_rows USING (false);
     GRANT SELECT ON secret_rows TO starvex_check_rls_reader;" >/dev/null; then
  seen=$(psql8 -d starvex_check_rls -c "SET ROLE starvex_check_rls_reader; SELECT count(*) FROM secret_rows;" | tail -n 1)
  dumped=$(runuser -u postgres -- /usr/lib/postgresql/18/bin/pg_dump -h /var/run/postgresql -p "${pg_port8:-5432}" \
             -d starvex_check_rls -t secret_rows --data-only 2>/dev/null | grep -cE '^[0-9]+$')
  expect "Rows a normal login sees / rows the backup gets (of 3)" "$seen / $dumped" "0 / 3"
else
  fail "Could not set up the row-level security test"
fi
psql8 -d postgres -c "DROP DATABASE IF EXISTS starvex_check_rls" >/dev/null
psql8 -d postgres -c "DROP ROLE IF EXISTS starvex_check_rls_reader" >/dev/null
