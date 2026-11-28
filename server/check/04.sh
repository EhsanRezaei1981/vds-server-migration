# Step 4 checks: both databases locked down; real login attempts that must work and must fail.
# Sourced by starvex-check.
# shellcheck shell=bash

pg_port=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
PSQL=/usr/lib/postgresql/18/bin/psql
pgq() { runuser -u postgres -- "$PSQL" -X -qAt -h /var/run/postgresql -p "${pg_port:-5432}" -d postgres -c "$1" 2>/dev/null; }
myq() { mysql --protocol=socket -uroot -N -B -e "$1" 2>/dev/null; }

section "Step 4 · Linux accounts for the apps"
for u in iam pavex sprout shop-bnd; do
  if ! id "$u" >/dev/null 2>&1; then fail "Linux account $u is missing"; continue; fi
  shell=$(getent passwd "$u" | cut -d: -f7)
  state=$(passwd -S "$u" 2>/dev/null | awk '{print $2}')
  groups=" $(id -nG "$u") "
  if [[ $shell == */nologin && $state == L && $groups != *" ssh-users "* && $groups != *" sudo "* ]]; then
    pass "Linux account $u: no shell, password locked, no SSH, no sudo"
  else
    fail "Linux account $u: shell $shell, password $state, groups$groups"
  fi
done

section "Step 4 · PostgreSQL settings"
for kv in "shared_buffers 4GB" "effective_cache_size 12GB" "work_mem 16MB" "maintenance_work_mem 512MB" \
          "max_connections 150" "max_locks_per_transaction 256" "random_page_cost 1.1" "effective_io_concurrency 200" \
          "wal_compression lz4" "max_wal_size 4GB" "TimeZone UTC" "log_min_duration_statement 1s" "log_lock_waits on" \
          "idle_in_transaction_session_timeout 10min" "listen_addresses localhost" "password_encryption scram-sha-256"; do
  k=${kv%% *}; w=${kv#* }
  expect "$k" "$(pgq "SHOW $k")" "$w"
done
expect "Settings waiting for a restart" "$(pgq "SELECT count(*) FROM pg_settings WHERE pending_restart")" "0"
expect "Settings files with errors" "$(pgq "SELECT count(*) FROM pg_file_settings WHERE error IS NOT NULL")" "0"
for pair in "files/postgresql/starvex.conf:/etc/postgresql/18/main/conf.d/starvex.conf" \
            "files/postgresql/pg_hba.conf:/etc/postgresql/18/main/pg_hba.conf" \
            "files/postgresql/pg_ident.conf:/etc/postgresql/18/main/pg_ident.conf"; do
  src="$KIT/${pair%%:*}" dst="${pair#*:}"
  if cmp -s "$src" "$dst"; then pass "$dst matches the kit"; else fail "$dst differs from the kit (or is missing)"; fi
done
not_private=$(find /etc/postgresql/18/main -type f ! \( -perm 0640 -user postgres \) 2>/dev/null | paste -sd' ')
expect "PostgreSQL settings files readable by others than postgres" "${not_private:-none}" "none"

section "Step 4 · PostgreSQL: who gets in (real login attempts)"
# try_pg <linux account> <database> <login> [host]: the first line PostgreSQL answers, and the exit code
try_pg() {
  local out rc
  out=$(runuser -u "$1" -- "$PSQL" -X -qAtw -h "${4:-/var/run/postgresql}" -p "${pg_port:-5432}" -d "$2" -U "$3" -c 'SELECT current_user' 2>&1); rc=$?
  printf '%s|%s' "$rc" "$(head -n 1 <<<"$out")"
}
for entry in "iam dbStarvexIAM starvex_app" "pavex dbPavex pavex_app" "sprout dbSprout sprout_app"; do
  read -r lu db role <<<"$entry"
  r=$(try_pg "$lu" "$db" "$role")
  if [[ $r == "0|$role" ]]; then pass "Linux account $lu logs in to $db as $role, with no password"; else fail "Linux account $lu could not log in to $db as $role: ${r#*|}"; fi
done
# must_refuse <what> <linux account> <database> <login> [host]
must_refuse() {
  local r reason
  r=$(try_pg "$2" "$3" "$4" "${5:-}")
  reason=$(grep -oE 'Peer authentication failed|rejects connection|no pg_hba.conf entry|password authentication failed|no password supplied' <<<"${r#*|}" | head -n 1)
  if [[ ${r%%|*} != 0 ]]; then pass "$1: refused (${reason:-${r#*|}})"; else fail "$1: it got in"; fi
}
must_refuse "PAVEX's Linux account posing as IAM's app login" pavex dbStarvexIAM starvex_app
must_refuse "Your own Linux account (ehsan) posing as IAM's app login" ehsan dbStarvexIAM starvex_app
must_refuse "IAM's app login reaching PAVEX's database" iam dbPavex starvex_app
must_refuse "IAM's app login reaching Sprout's database" iam dbSprout starvex_app
must_refuse "IAM's app login over the network address instead of the socket" iam dbStarvexIAM starvex_app 127.0.0.1
must_refuse "The postgres superuser over the network address" postgres postgres postgres 127.0.0.1
must_refuse "IAM's migration login without its password" ehsan dbStarvexIAM starvex_admin 127.0.0.1
must_refuse "IAM's migration login reaching PAVEX's database" ehsan dbPavex starvex_admin 127.0.0.1
must_refuse "PAVEX's migration login through the socket" ehsan dbPavex pavex_admin
wrong=$(runuser -u ehsan -- env PGPASSWORD='surely-not-the-password-0' "$PSQL" -X -qAtw -h 127.0.0.1 -p "${pg_port:-5432}" \
        -d dbStarvexIAM -U starvex_admin -c 'SELECT 1' 2>&1)
if grep -q 'password authentication failed' <<<"$wrong"; then pass "IAM's migration login with a wrong password: refused"; else fail "IAM's migration login with a wrong password: $wrong"; fi

section "Step 4 · PostgreSQL logins and databases"
expect "App logins with any power (superuser, create role or database, bypass RLS)" \
       "$(pgq "SELECT count(*) FROM pg_roles WHERE rolname IN ('starvex_app','pavex_app','sprout_app') AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls OR rolreplication)")" "0"
expect "App logins that have a password (they must have none)" \
       "$(pgq "SELECT count(*) FROM pg_authid WHERE rolname IN ('starvex_app','pavex_app','sprout_app') AND rolpassword IS NOT NULL")" "0"
expect "App login connection limits (starvex_app pavex_app sprout_app)" \
       "$(pgq "SELECT string_agg(rolconnlimit::text, ' ' ORDER BY array_position(ARRAY['starvex_app','pavex_app','sprout_app'], rolname::text)) FROM pg_roles WHERE rolname IN ('starvex_app','pavex_app','sprout_app')")" "40 25 40"
expect "Migration logins with a SCRAM password" \
       "$(pgq "SELECT count(*) FROM pg_authid WHERE rolname IN ('starvex_admin','pavex_admin','sprout_admin') AND rolpassword LIKE 'SCRAM-SHA-256\$%'")" "3"
expect "Migration logins that are superusers or can create roles or databases" \
       "$(pgq "SELECT count(*) FROM pg_roles WHERE rolname IN ('starvex_admin','pavex_admin','sprout_admin') AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication)")" "0"
expect "Databases and their owners" \
       "$(pgq "SELECT string_agg(datname || ':' || pg_get_userbyid(datdba), ' ' ORDER BY datname) FROM pg_database WHERE datname IN ('dbStarvexIAM','dbPavex','dbSprout')")" \
       "dbPavex:pavex_admin dbSprout:sprout_admin dbStarvexIAM:starvex_admin"
expect "App databases anyone (PUBLIC) may connect to" \
       "$(pgq "SELECT count(*) FROM pg_database WHERE datname IN ('dbStarvexIAM','dbPavex','dbSprout') AND (datacl IS NULL OR datacl::text ~ '[{,]=')")" "0"
expect "Each app login may connect to its own database only" \
       "$(pgq "SELECT string_agg(r || '>' || d, ' ' ORDER BY r, d) FROM unnest(ARRAY['starvex_app','pavex_app','sprout_app']) r, unnest(ARRAY['dbStarvexIAM','dbPavex','dbSprout']) d WHERE has_database_privilege(r, d, 'CONNECT')")" \
       "pavex_app>dbPavex sprout_app>dbSprout starvex_app>dbStarvexIAM"
expect "Sort order of the app databases" \
       "$(pgq "SELECT string_agg(DISTINCT datcollate, ' ') FROM pg_database WHERE datname IN ('dbStarvexIAM','dbPavex','dbSprout')")" "en_US.UTF-8"

section "Step 4 · MySQL"
expect "Buffer pool" "$(myq 'SELECT @@innodb_buffer_pool_size')" "2147483648"
expect "Max connections" "$(myq 'SELECT @@max_connections')" "100"
# Each shop: its database and its migration login (the same list as steps/04-databases.sh).
for shop4 in "dbshopping_bite_and_delight bnd_admin" "dbshopping_royalpersiancarpets rpc_admin"; do
  read -r db4 admin4 <<<"$shop4"
  expect "Database $db4" \
         "$(myq "SELECT CONCAT(DEFAULT_CHARACTER_SET_NAME, ' / ', DEFAULT_COLLATION_NAME) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$db4'")" \
         "utf8mb4 / utf8mb4_0900_ai_ci"
  expect "$admin4 exists for" "$(myq "SELECT GROUP_CONCAT(host) FROM mysql.user WHERE user = '$admin4'")" "127.0.0.1"
  expect "$admin4 signs in with" \
         "$(myq "SELECT CONCAT(plugin, IF(authentication_string <> '', ' and a password', ' and NO password')) FROM mysql.user WHERE user = '$admin4'")" \
         "caching_sha2_password and a password"
  expect "$admin4's rights" "$(myq "SHOW GRANTS FOR '$admin4'@'127.0.0.1'" | paste -sd'|')" \
         "GRANT USAGE ON *.* TO \`$admin4\`@\`127.0.0.1\`|GRANT ALL PRIVILEGES ON \`$db4\`.* TO \`$admin4\`@\`127.0.0.1\` WITH GRANT OPTION"
  wrong=$(mysql --protocol=tcp -h 127.0.0.1 -u "$admin4" -p'surely-not-the-password-0' -e 'SELECT 1' 2>&1)
  if grep -q 'Access denied' <<<"$wrong"; then pass "$admin4 with a wrong password: refused"; else fail "$admin4 with a wrong password: $wrong"; fi
done
if cmp -s "$KIT/files/mysql/zz-starvex-sizing.cnf" /etc/mysql/mysql.conf.d/zz-starvex-sizing.cnf; then
  pass "/etc/mysql/mysql.conf.d/zz-starvex-sizing.cnf matches the kit"
else
  fail "/etc/mysql/mysql.conf.d/zz-starvex-sizing.cnf differs from the kit (or is missing)"
fi

section "Step 4 · Database tunnels over SSH"
for_you=$(sshd -T -C "user=ehsan,host=pc,addr=203.0.113.1" 2>/dev/null)
for_others=$(sshd -T -C "user=nobody,host=pc,addr=203.0.113.1" 2>/dev/null)
expect "Tunnels for your login" "$(awk '$1 == "allowtcpforwarding" {print $2}' <<<"$for_you")" "local"
expect "Where your tunnels may go" "$(awk '$1 == "permitopen" {$1 = ""; sub(/^ /, ""); print}' <<<"$for_you")" "127.0.0.1:5432 127.0.0.1:3306"
expect "Tunnels for anyone else" "$(awk '$1 == "allowtcpforwarding" {print $2}' <<<"$for_others")" "no"
if cmp -s "$KIT/files/ssh/02-starvex-tunnels.conf" /etc/ssh/sshd_config.d/02-starvex-tunnels.conf; then
  pass "/etc/ssh/sshd_config.d/02-starvex-tunnels.conf matches the kit"
else
  fail "/etc/ssh/sshd_config.d/02-starvex-tunnels.conf differs from the kit (or is missing)"
fi
