# Step 2 checks: PostgreSQL 18 installed with safe starting settings. Sourced by starvex-check.
# shellcheck shell=bash

section "Step 2 · PostgreSQL 18"
pg_port=$(pg_lsclusters -h 2>/dev/null | awk '$1 == "18" && $2 == "main" {print $3}')
pg() { runuser -u postgres -- psql -X -qAt -p "${pg_port:-5432}" -d postgres -c "$1" 2>/dev/null; }

installed=$(dpkg-query -W -f='${Version}' postgresql-18 2>/dev/null)
if [[ -n $installed ]]; then pass "postgresql-18 installed: $installed"; else fail "postgresql-18 is not installed"; fi
sources=$(apt-cache policy postgresql-18 2>/dev/null | grep -oE 'https?://[^ ]+ [^ ]+' | sort -u)
if [[ -n $sources ]] && ! grep -qv 'ubuntu\.com/ubuntu' <<<"$sources"; then
  pass "It comes only from Ubuntu's archive: $(paste -sd',' <<<"$sources" | sed 's/http[s]*:\/\///g')"
else
  fail "It comes from somewhere else: $(paste -sd',' <<<"$sources")"
fi
if grep -qE -- '-(security|updates)/' <<<"$sources"; then pass "Ubuntu publishes its fixes there, so the nightly updates install them"; else fail "No Ubuntu security channel for it"; fi

expect "Clusters on this server" "$(pg_lsclusters -h 2>/dev/null | awk '{print $1 "/" $2}' | paste -sd' ')" "18/main"
expect "Port" "${pg_port:-none}" "5432"
expect "PostgreSQL running" "$(systemctl is-active postgresql@18-main 2>/dev/null)" "active"
expect "Starts by itself after a restart" "$(systemctl is-enabled postgresql 2>/dev/null)" "enabled"
version=$(pg "SHOW server_version")
if [[ $version == 18.* ]]; then pass "Server version: $version"; else fail "Server version: '${version:-no answer}', should be 18.x"; fi
expect "Data checksums (spots disk damage)" "$(pg "SHOW data_checksums")" "on"
expect "Sort order (same as Azure)" "$(pg "SELECT datcollate FROM pg_database WHERE datname = 'template1'")" "en_US.UTF-8"
expect "Encoding" "$(pg "SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = 'template1'")" "UTF8"

section "Who can reach PostgreSQL, and how"
expect "Listens on" "$(pg "SHOW listen_addresses")" "localhost"
expect "Port 5432 open on (this machine only)" \
       "$(ss -H -tln 2>/dev/null | awk '$4 ~ /:5432$/ {print $4}' | LC_ALL=C sort -u | paste -sd' ')" "127.0.0.1:5432 [::1]:5432"
expect "Login rules with errors" "$(pg "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL")" "0"
expect "Login rules that trust anyone without a password" "$(pg "SELECT count(*) FROM pg_hba_file_rules WHERE auth_method = 'trust'")" "0"
expect "Login rules that let in an address other than this machine" \
       "$(pg "SELECT count(*) FROM pg_hba_file_rules WHERE type LIKE 'host%' AND auth_method <> 'reject'
              AND NOT (address IN ('127.0.0.1', '::1') AND netmask IN ('255.255.255.255', 'ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff'))")" "0"
expect "Password hashing" "$(pg "SHOW password_encryption")" "scram-sha-256"
expect "Superusers" "$(pg "SELECT string_agg(rolname, ' ' ORDER BY rolname) FROM pg_roles WHERE rolsuper")" "postgres"
expect "Password on the postgres superuser (none: it logs in only as the Linux user postgres)" \
       "$(pg "SELECT CASE WHEN rolpassword IS NULL THEN 'none' ELSE 'set' END FROM pg_authid WHERE rolname = 'postgres'")" "none"
expect "Linux account postgres: password" "$(passwd -S postgres 2>/dev/null | awk '{print $2}')" "L"
if id -nG postgres 2>/dev/null | grep -qw ssh-users; then fail "Linux account postgres is in ssh-users"; else pass "Linux account postgres may not log in over SSH (not in ssh-users)"; fi
data_dir=$(pg "SHOW data_directory")
expect "Data folder ($data_dir): permissions, owner" "$(stat -c '%a %U' "$data_dir" 2>/dev/null)" "700 postgres"
hba_file=$(pg "SHOW hba_file")
expect "Login rules file ($hba_file): permissions, owner" "$(stat -c '%a %U' "$hba_file" 2>/dev/null)" "640 postgres"
info "SSL: $(pg "SHOW ssl") (only matters for network connections; PostgreSQL takes none here)"
