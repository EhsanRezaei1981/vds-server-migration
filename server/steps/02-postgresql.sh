#!/usr/bin/env bash
# STARVEX step 2: install PostgreSQL 18 from Ubuntu's own archive.
#
#   - one cluster, "18 main", made explicitly with the en_US.UTF-8 locale (the same sort order as
#     Azure) and data checksums (PostgreSQL notices if the disk ever damages a page)
#   - it starts by itself after every restart
#
# It changes NO security setting. PostgreSQL's own starting settings are already safe (this machine
# only, login by Linux user, no password on the superuser), and the step 2 checks prove that before
# step 4 builds on it. Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/02-postgresql.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604
locale -a 2>/dev/null | grep -qix 'en_US.utf8' || die "the en_US.UTF-8 language is missing. Run step 1a again first."

readonly PG_VERSION=18
readonly PG_CLUSTER=main
# The throwaway WSL test copy shares port 5432 with whatever else runs in WSL, so it uses another port.
if [[ $TEST_MODE == 1 ]]; then PG_PORT=5499; else PG_PORT=5432; fi

cluster_exists() { command -v pg_lsclusters >/dev/null && pg_lsclusters -h 2>/dev/null | awk '{print $1"/"$2}' | grep -qx "$PG_VERSION/$PG_CLUSTER"; }
cluster_existed_before=0
if cluster_exists; then cluster_existed_before=1; fi

say "Step 2 · 1 of 3 · Installing PostgreSQL $PG_VERSION from Ubuntu's archive"
# The package creates a cluster by itself. The language is passed in so even that one is right,
# but on a first install the kit replaces it anyway (below) with one made exactly as it needs.
LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 apt_quiet install "postgresql-$PG_VERSION"
ok "PostgreSQL $(dpkg-query -W -f='${Version}' "postgresql-$PG_VERSION") installed."

say "Step 2 · 2 of 3 · Cluster $PG_VERSION/$PG_CLUSTER: en_US.UTF-8, data checksums on"
pg() { runuser -u postgres -- psql -X -qAt -p "$PG_PORT" -d postgres -c "$1"; }
if (( cluster_existed_before )); then
  pg_ctlcluster "$PG_VERSION" "$PG_CLUSTER" start 2>/dev/null || true
  ok "The cluster was already there; it is checked, not touched."
else
  # Brand new: whatever the package just made is empty, so it is replaced by one made explicitly.
  if cluster_exists; then pg_dropcluster --stop "$PG_VERSION" "$PG_CLUSTER"; fi
  pg_createcluster --locale=en_US.UTF-8 --port="$PG_PORT" --start "$PG_VERSION" "$PG_CLUSTER" -- --data-checksums >/dev/null
  ok "Cluster created."
fi
collate="$(pg "SELECT datcollate FROM pg_database WHERE datname = 'template1'")"
checksums="$(pg "SHOW data_checksums")"
[[ $collate == en_US.UTF-8 ]] || die "the cluster's sort order is '$collate', not en_US.UTF-8. Send me this screen."
[[ $checksums == on ]] || die "data checksums are '$checksums', not on. Send me this screen."
ok "Sort order $collate, data checksums $checksums, listening on: $(pg "SHOW listen_addresses") port $PG_PORT."

say "Step 2 · 3 of 3 · Start by itself after every restart"
systemctl enable postgresql >/dev/null 2>&1
systemctl enable "postgresql@$PG_VERSION-$PG_CLUSTER" >/dev/null 2>&1 || true
ok "PostgreSQL starts after a restart."

cat <<EOF

${C_OK}Step 2 finished.${C_OFF} PostgreSQL $PG_VERSION runs, with its safe starting settings untouched.
Restart once, so the checks also prove it comes back by itself:

  1. Here:                         sudo reboot
  2. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 2
  3. Then:                         ssh vds        and then        sudo starvex-check all

  "all" runs the step 1 checks again too, so we see nothing from step 1 was undone.

EOF
