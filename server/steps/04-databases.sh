#!/usr/bin/env bash
# STARVEX step 4: lock down both databases and create the empty app databases.
#
#   Linux       one locked account per app (iam, pavex, sprout, shop-bnd, shop-rpc): no shell, no login
#   PostgreSQL  login rules (apps: own Linux account, own database, no password; migration logins:
#               password, from this machine only), memory sizing, settings files readable by postgres
#               only, and three empty databases: dbStarvexIAM, dbPavex, dbSprout
#   MySQL       memory sizing, and for each shop an empty database with its migration login (from this
#               machine only, rights on that database only): dbshopping_bite_and_delight with bnd_admin,
#               dbshopping_royalpersiancarpets with rpc_admin
#   SSH         your login may open tunnels to 127.0.0.1:5432 and 127.0.0.1:3306, nowhere else
#
# It asks for a password for each migration login (starvex_admin, pavex_admin, sprout_admin, bnd_admin,
# rpc_admin) the first time only; on later runs the existing ones are kept. Running it twice is safe, and
# on a live server too: PostgreSQL, MySQL and SSH restart only when their settings file changed.
#
# Run:  sudo bash /opt/starvex-kit/steps/04-databases.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly PG_DIR=/etc/postgresql/18/main
readonly PSQL=/usr/lib/postgresql/18/bin/psql
# Each Makeline shop's own MySQL database and its migration login (one codebase, a database per shop).
# Royal Persian Carpets joined on 28 Nov 2026.
readonly MY_SHOPS=(
  "dbshopping_bite_and_delight bnd_admin"
  "dbshopping_royalpersiancarpets rpc_admin"
)
# database | migration login (password) | app login (no password) | app connection limit
readonly PG_DATABASES=(
  "dbStarvexIAM starvex_admin starvex_app 40"
  "dbPavex pavex_admin pavex_app 25"
  "dbSprout sprout_admin sprout_app 40"
)
readonly APP_USERS=(iam pavex sprout shop-bnd shop-rpc)

[[ -d $PG_DIR ]] || die "PostgreSQL 18 is not installed. Run step 2 first."
systemctl is-active --quiet mysql || die "MySQL is not running. Run step 3 first."
PG_PORT="$(pg_lsclusters -h | awk '$1 == "18" && $2 == "main" {print $3}')"
pg() { runuser -u postgres -- "$PSQL" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$PG_PORT" -d postgres "$@"; }
my() { mysql --protocol=socket -uroot -N -B -e "$1"; }

# ask_password <account>: asks twice, checks it, leaves it in NEW_PASSWORD. Never shown, never logged.
ask_password() {
  local LC_ALL=C first second
  if [[ $TEST_MODE == 1 ]]; then NEW_PASSWORD="${STARVEX_TEST_PASSWORD:?test mode needs STARVEX_TEST_PASSWORD}"; return; fi
  while true; do
    read -r -s -p "    Password for $1 (16 or more characters, nothing shows while you type): " first; echo
    read -r -s -p "    Type it again: " second; echo
    if [[ $first != "$second" ]]; then warn "The two didn't match. Try again."; continue; fi
    if (( ${#first} < 16 )); then warn "Too short: use at least 16 characters."; continue; fi
    if [[ $first =~ [^[:graph:]] ]]; then warn "Use letters, numbers and symbols only (no spaces, no accented letters)."; continue; fi
    NEW_PASSWORD=$first
    return
  done
}

# scram_verifier: reads a password on stdin and prints PostgreSQL's SCRAM-SHA-256 form of it, exactly
# what psql's \password sends. Only this scrambled form ever reaches PostgreSQL, so the readable
# password can never appear in a database log.
scram_verifier() {
  python3 -c '
import base64, hashlib, hmac, os, sys
password = sys.stdin.buffer.read()
salt, iterations = os.urandom(16), 4096
salted = hashlib.pbkdf2_hmac("sha256", password, salt, iterations)
client_key = hmac.new(salted, b"Client Key", hashlib.sha256).digest()
stored_key = hashlib.sha256(client_key).digest()
server_key = hmac.new(salted, b"Server Key", hashlib.sha256).digest()
b64 = lambda raw: base64.b64encode(raw).decode()
print("SCRAM-SHA-256$%d:%s$%s:%s" % (iterations, b64(salt), b64(stored_key), b64(server_key)))'
}

say "Step 4 · 1 of 7 · A locked Linux account for each app"
for u in "${APP_USERS[@]}"; do
  if id "$u" >/dev/null 2>&1; then
    ok "$u already exists."
  else
    useradd --system --user-group --no-create-home --home-dir "/srv/$u" --shell /usr/sbin/nologin --comment "STARVEX app $u" "$u"
    ok "$u created (no shell, no password, cannot log in)."
  fi
done

# differs <kit file> <installed file>: true when installing would change something. A database restarts only
# then, so running this step again on a live server (to add a shop) does not interrupt the apps.
differs() { ! cmp -s "$KIT_DIR/$1" "$2"; }

say "Step 4 · 2 of 7 · PostgreSQL settings for this server"
grep -qE "^[[:space:]]*include_dir[[:space:]]*=[[:space:]]*'conf\.d'" "$PG_DIR/postgresql.conf" \
  || die "postgresql.conf does not read the conf.d folder. Send me this screen."
pg_changed=0
differs files/postgresql/starvex.conf "$PG_DIR/conf.d/starvex.conf" && pg_changed=1
differs files/postgresql/pg_hba.conf "$PG_DIR/pg_hba.conf" && pg_changed=1
differs files/postgresql/pg_ident.conf "$PG_DIR/pg_ident.conf" && pg_changed=1
install_file files/postgresql/starvex.conf "$PG_DIR/conf.d/starvex.conf" 0640
chown postgres:postgres "$PG_DIR/conf.d/starvex.conf"
ok "Memory, logging and time settings in place."

say "Step 4 · 3 of 7 · PostgreSQL login rules"
install_file files/postgresql/pg_hba.conf "$PG_DIR/pg_hba.conf" 0640
install_file files/postgresql/pg_ident.conf "$PG_DIR/pg_ident.conf" 0640
chown postgres:postgres "$PG_DIR/pg_hba.conf" "$PG_DIR/pg_ident.conf"
# Every settings file readable by postgres only (Lynis DBS-1828). The folders stay as they are.
find "$PG_DIR" -type f -exec chown postgres:postgres {} + -exec chmod 0640 {} +
if (( pg_changed )); then
  systemctl restart "postgresql@18-main"
  for i in {1..20}; do pg -c 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
fi
pg -c 'SELECT 1' >/dev/null || die "PostgreSQL does not answer. Send me: sudo tail -n 30 /var/log/postgresql/postgresql-18-main.log"
[[ "$(pg -c "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")" == 0 ]] || die "a login rule has an error. Send me this screen."
[[ "$(pg -c "SELECT count(*) FROM pg_file_settings WHERE error IS NOT NULL")" == 0 ]] || die "a setting has an error. Send me this screen."
if (( pg_changed )); then
  ok "Login rules active; PostgreSQL restarted with the new settings (shared_buffers $(pg -c 'SHOW shared_buffers'))."
else
  ok "Settings and login rules unchanged: PostgreSQL keeps running (shared_buffers $(pg -c 'SHOW shared_buffers'))."
fi

say "Step 4 · 4 of 7 · PostgreSQL logins and the three empty databases"
# Databases renamed after they were first made. A rename keeps the database itself, its owner, its
# permissions and its migration password. (dbsprout became dbSprout on 26 Nov 2026.)
for rename in "dbsprout dbSprout"; do
  read -r old_name new_name <<<"$rename"
  old_exists="$(pg -c "SELECT count(*) FROM pg_database WHERE datname = '$old_name'")"
  new_exists="$(pg -c "SELECT count(*) FROM pg_database WHERE datname = '$new_name'")"
  if [[ $old_exists == 1 && $new_exists == 0 ]]; then
    pg -c "ALTER DATABASE \"$old_name\" RENAME TO \"$new_name\""
    ok "Database $old_name renamed to $new_name."
  fi
done
for entry in "${PG_DATABASES[@]}"; do
  read -r db owner app limit <<<"$entry"
  pg -f - <<SQL
SELECT 'CREATE ROLE $owner LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$owner')\gexec
ALTER ROLE $owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION BYPASSRLS CONNECTION LIMIT 10;
SELECT 'CREATE ROLE $app LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$app')\gexec
ALTER ROLE $app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT $limit PASSWORD NULL;
SELECT format('CREATE DATABASE %I OWNER %I ENCODING %L LOCALE %L TEMPLATE template0', '$db', '$owner', 'UTF8', 'en_US.UTF-8')
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '$db')\gexec
ALTER DATABASE "$db" OWNER TO $owner;
REVOKE ALL ON DATABASE "$db" FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE "$db" TO $app;
SQL
  if [[ "$(pg -c "SELECT rolpassword IS NOT NULL FROM pg_authid WHERE rolname = '$owner'")" == t ]]; then
    ok "$db ready. $owner keeps its existing password; $app has no password (Linux account login only)."
  else
    echo
    echo "    $owner is the migration login for $db. You will use it from your PC, through the SSH tunnel."
    ask_password "$owner"
    verifier="$(printf '%s' "$NEW_PASSWORD" | scram_verifier)"
    unset NEW_PASSWORD
    # On standard input, not the command line: other accounts can see command lines in the process list.
    printf "ALTER ROLE %s PASSWORD '%s';\n" "$owner" "$verifier" | pg -f - >/dev/null
    unset verifier
    ok "$db ready. $owner has its password; $app has no password (Linux account login only)."
  fi
done

say "Step 4 · 5 of 7 · MySQL memory sizing"
my_changed=0
differs files/mysql/zz-starvex-sizing.cnf /etc/mysql/mysql.conf.d/zz-starvex-sizing.cnf && my_changed=1
install_file files/mysql/zz-starvex-sizing.cnf /etc/mysql/mysql.conf.d/zz-starvex-sizing.cnf 0644
if (( my_changed )); then
  systemctl restart mysql
  for i in {1..20}; do my 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
  ok "MySQL restarted with a $(( $(my 'SELECT @@innodb_buffer_pool_size') / 1073741824 )) GB buffer pool."
else
  ok "Sizing unchanged: MySQL keeps running ($(( $(my 'SELECT @@innodb_buffer_pool_size') / 1073741824 )) GB buffer pool)."
fi

say "Step 4 · 6 of 7 · MySQL: each shop's empty database and its migration login"
for entry in "${MY_SHOPS[@]}"; do
  read -r MY_DB MY_ADMIN <<<"$entry"
  my "CREATE DATABASE IF NOT EXISTS \`$MY_DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci"
  if [[ "$(my "SELECT COUNT(*) FROM mysql.user WHERE user = '$MY_ADMIN' AND host = '127.0.0.1'")" == 0 ]]; then
    echo
    echo "    $MY_ADMIN is the migration login for $MY_DB. You will use it from your PC, through the SSH tunnel."
    ask_password "$MY_ADMIN"
    escaped=${NEW_PASSWORD//\\/\\\\}
    escaped=${escaped//\'/\\\'}
    unset NEW_PASSWORD
    # Sent on standard input, never on a command line. MySQL writes only a hash of it to its logs.
    printf "CREATE USER '%s'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '%s';\n" "$MY_ADMIN" "$escaped" \
      | mysql --protocol=socket -uroot
    unset escaped
    ok "$MY_ADMIN created."
  else
    ok "$MY_ADMIN already exists; its password is kept."
  fi
  my "GRANT ALL PRIVILEGES ON \`$MY_DB\`.* TO '$MY_ADMIN'@'127.0.0.1' WITH GRANT OPTION"
  ok "$MY_ADMIN may use $MY_DB only, and only from this machine."
done

say "Step 4 · 7 of 7 · Your database tunnel (SSH)"
ssh_changed=0
differs files/ssh/02-starvex-tunnels.conf /etc/ssh/sshd_config.d/02-starvex-tunnels.conf && ssh_changed=1
install_file files/ssh/02-starvex-tunnels.conf /etc/ssh/sshd_config.d/02-starvex-tunnels.conf 0644
if ! sshd_error="$(sshd -t 2>&1)"; then
  rm -f /etc/ssh/sshd_config.d/02-starvex-tunnels.conf
  die "SSH's own self-test rejected the tunnel setting, so I removed it again. Details: $sshd_error"
fi
for_you="$(sshd -T -C "user=$ADMIN_USER,host=pc,addr=203.0.113.1")"
for_others="$(sshd -T -C "user=nobody,host=pc,addr=203.0.113.1")"
grep -qx 'allowtcpforwarding local' <<<"$for_you" \
  && grep -qx 'permitopen 127.0.0.1:5432 127.0.0.1:3306' <<<"$for_you" \
  && grep -qx 'allowtcpforwarding no' <<<"$for_others" \
  || { rm -f /etc/ssh/sshd_config.d/02-starvex-tunnels.conf; die "the tunnel setting did not come out as intended, so I removed it again. Send me this screen."; }
if (( ssh_changed )); then systemctl try-restart ssh.service; fi
ok "You may tunnel to 127.0.0.1:5432 and 127.0.0.1:3306; nobody may tunnel anywhere else."

cat <<EOF

${C_OK}Step 4 finished.${C_OFF} Keep the migration passwords somewhere safe: you need them for deployments.
Restart once, so the checks also prove everything comes back by itself:

  1. Here:                         sudo reboot
  2. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 4
  3. Then:                         ssh vds        and then        sudo starvex-check all

EOF
