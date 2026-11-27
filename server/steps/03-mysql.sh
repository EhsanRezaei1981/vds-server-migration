#!/usr/bin/env bash
# STARVEX step 3: install MySQL 8.4 from Ubuntu's own archive, with its base lock-down.
#
#   - the settings file goes in BEFORE MySQL is installed, so even its very first start listens on
#     this machine only, without the X protocol port (33060), without file loading, in UTC
#   - root signs in only through the server itself (auth_socket): it has no password to guess
#   - no anonymous accounts, no root account for other machines, no "test" database
#   - it starts by itself after every restart
#
# The app accounts and memory sizing come in step 4. Running this twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/03-mysql.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

my() { mysql --protocol=socket -uroot -N -B -e "$1"; }

say "Step 3 · 1 of 4 · Installing MySQL 8.4 from Ubuntu's archive"
install_file files/mysql/zz-starvex.cnf /etc/mysql/mysql.conf.d/zz-starvex.cnf 0644
apt_quiet install mysql-server
systemctl enable mysql >/dev/null 2>&1
systemctl restart mysql
ok "MySQL $(my "SELECT VERSION()") installed and running."

say "Step 3 · 2 of 4 · Root signs in only through the server itself"
if [[ "$(my "SELECT plugin FROM mysql.user WHERE user = 'root' AND host = 'localhost'")" != auth_socket ]]; then
  my "ALTER USER 'root'@'localhost' IDENTIFIED WITH auth_socket"
fi
for h in $(my "SELECT host FROM mysql.user WHERE user = 'root' AND host <> 'localhost'"); do
  my "DROP USER 'root'@'$h'"
  ok "Removed root@$h."
done
ok "root@localhost uses auth_socket: only the Linux root user can use it, and it has no password."

say "Step 3 · 3 of 4 · No anonymous accounts, no test database"
for account in $(my "SELECT CONCAT(QUOTE(user), '@', QUOTE(host)) FROM mysql.user WHERE user = ''"); do
  my "DROP USER $account"
  ok "Removed anonymous account $account."
done
mysql --protocol=socket -uroot <<'SQL'
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db = 'test' OR Db = 'test\\_%';
FLUSH PRIVILEGES;
SQL
ok "Done."

say "Step 3 · 4 of 4 · Checking the settings took effect"
[[ "$(my "SELECT @@bind_address")" == 127.0.0.1 ]] || die "MySQL is not limited to this machine (bind_address $(my "SELECT @@bind_address")). Send me this screen."
[[ "$(my "SELECT @@local_infile")" == 0 ]] || die "file loading (local_infile) is still on. Send me this screen."
if ss -H -tln | awk '{print $4}' | grep -q ':33060$'; then die "the X protocol port 33060 is still open. Send me this screen."; fi
ok "Listening on 127.0.0.1:3306 only; X protocol off; file loading off; time zone $(my "SELECT @@time_zone")."

cat <<EOF

${C_OK}Step 3 finished.${C_OFF} MySQL 8.4 runs, reachable from this machine only.
Restart once, so the checks also prove it comes back by itself:

  1. Here:                         sudo reboot
  2. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 3
  3. Then:                         ssh vds        and then        sudo starvex-check all

EOF
