# Step 3 checks: MySQL 8.4 with its base lock-down. Sourced by starvex-check.
# shellcheck shell=bash

section "Step 3 · MySQL 8.4"
my() { mysql --protocol=socket -uroot -N -B -e "$1" 2>/dev/null; }

# Whichever package really provides the MySQL server program (on Ubuntu 26.04: mysql-server-core-8.4).
mysqld_path=$(command -v mysqld 2>/dev/null || echo /usr/sbin/mysqld)
mysql_pkg=$(dpkg -S "$(readlink -f "$mysqld_path")" 2>/dev/null | head -n 1 | cut -d: -f1)
if [[ -n $mysql_pkg ]]; then pass "Installed: $mysql_pkg $(dpkg-query -W -f='${Version}' "$mysql_pkg" 2>/dev/null)"; else fail "The MySQL server program is not installed"; fi
sources=$(apt-cache policy "${mysql_pkg:-mysql-server}" 2>/dev/null | grep -oE 'https?://[^ ]+ [^ ]+' | sort -u)
if [[ -n $sources ]] && ! grep -qv 'ubuntu\.com/ubuntu' <<<"$sources"; then
  pass "It comes only from Ubuntu's archive: $(paste -sd',' <<<"$sources" | sed 's/http[s]*:\/\///g')"
else
  fail "It comes from somewhere else: $(paste -sd',' <<<"$sources")"
fi
if grep -qE -- '-(security|updates)/' <<<"$sources"; then pass "Ubuntu publishes its fixes there, so the nightly updates install them"; else fail "No Ubuntu security channel for it"; fi
version=$(my "SELECT VERSION()")
if [[ $version == 8.4.* ]]; then pass "Server version: $version"; else fail "Server version: '${version:-no answer}', should be 8.4.x"; fi
expect "MySQL running" "$(systemctl is-active mysql 2>/dev/null)" "active"
expect "Starts by itself after a restart" "$(systemctl is-enabled mysql 2>/dev/null)" "enabled"

section "Who can reach MySQL, and how"
expect "Listens on" "$(my "SELECT @@bind_address")" "127.0.0.1"
expect "MySQL ports open (this machine only)" \
       "$(ss -H -tln 2>/dev/null | awk '$4 ~ /:(3306|33060)$/ {print $4}' | LC_ALL=C sort -u | paste -sd' ')" "127.0.0.1:3306"
xstate=$(my "SELECT IFNULL((SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME = 'mysqlx'), 'not loaded')")
if [[ $xstate == "not loaded" || $xstate == DISABLED ]]; then pass "X protocol (port 33060): $xstate"; else fail "X protocol (port 33060) is '$xstate', should be off"; fi
expect "Loading files from the server's disk (local_infile)" "$(my "SELECT @@local_infile")" "0"
expect "Name lookups on connect (skip_name_resolve)" "$(my "SELECT @@skip_name_resolve")" "1"
expect "Time zone" "$(my "SELECT @@time_zone")" "+00:00"
expect "SQL mode (as on Azure)" "$(my "SELECT @@sql_mode")" \
       "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION"
expect "Character set" "$(my "SELECT CONCAT(@@character_set_server, ' / ', @@collation_server)")" "utf8mb4 / utf8mb4_0900_ai_ci"

section "MySQL accounts"
expect "How root signs in" "$(my "SELECT CONCAT(host, ' via ', plugin) FROM mysql.user WHERE user = 'root'" | paste -sd' ')" "localhost via auth_socket"
if runuser -u ehsan -- mysql --protocol=socket -uroot -e 'SELECT 1' >/dev/null 2>&1; then
  fail "Your own login (ehsan) can open MySQL as root without sudo"
else
  pass "Only the Linux root user can use MySQL's root: as ehsan, 'mysql -u root' is refused"
fi
expect "Anonymous accounts" "$(my "SELECT COUNT(*) FROM mysql.user WHERE user = ''")" "0"
expect "Accounts reachable from another machine" \
       "$(my "SELECT COUNT(*) FROM mysql.user WHERE host NOT IN ('localhost', '127.0.0.1', '::1')")" "0"
expect "MySQL's own system accounts that are not locked" \
       "$(my "SELECT COUNT(*) FROM mysql.user WHERE user LIKE 'mysql.%' AND account_locked = 'N'")" "0"
expect "test database" "$(my "SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = 'test'")" "0"
while IFS=$'\t' read -r u h p l; do
  info "account $u@$h, signs in via $p, locked: $l"
done < <(my "SELECT user, host, plugin, account_locked FROM mysql.user ORDER BY user")

section "MySQL files"
data_dir=$(my "SELECT @@datadir")
expect "Data folder (${data_dir%/}): permissions, owner" "$(stat -c '%a %U' "${data_dir%/}" 2>/dev/null)" "700 mysql"
if [[ -f /etc/mysql/debian.cnf ]]; then
  expect "Maintenance password file (/etc/mysql/debian.cnf): permissions, owner" "$(stat -c '%a %U' /etc/mysql/debian.cnf)" "600 root"
fi
if cmp -s "$KIT/files/mysql/zz-starvex.cnf" /etc/mysql/mysql.conf.d/zz-starvex.cnf; then
  pass "/etc/mysql/mysql.conf.d/zz-starvex.cnf matches the kit"
else
  fail "/etc/mysql/mysql.conf.d/zz-starvex.cnf differs from the kit (or is missing)"
fi
