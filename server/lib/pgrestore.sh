# STARVEX server kit: rebuild one app's PostgreSQL database from an Azure copy (pg_dump custom format).
# Sourced by step scripts after lib/common.sh (10d PAVEX, 10e Sprout). IAM's 10c came first and keeps its own copy
# of the same steps; it also gives its app login CREATE on public, which IAM's partition job needs.
# shellcheck shell=bash

readonly PGR_BIN=/usr/lib/postgresql/18/bin

# pg_port: the port of the PostgreSQL 18 "main" cluster (5432 here; 5499 on the WSL test copy).
pg_port() { pg_lsclusters -h | awk '$1 == "18" && $2 == "main" {print $3}'; }

# pg_as_postgres <psql args...>: psql as postgres through the socket, stops on the first error.
pg_as_postgres() { runuser -u postgres -- "$PGR_BIN/psql" -X -qAt -v ON_ERROR_STOP=1 -h /var/run/postgresql -p "$(pg_port)" "$@"; }

# pg_create_app_db <db> <owner> <app_role>: an empty database exactly as step 4 makes it.
pg_create_app_db() {
  local db=$1 owner=$2 app_role=$3
  pg_as_postgres -d postgres -c "CREATE DATABASE \"$db\" OWNER $owner ENCODING 'UTF8' LOCALE 'en_US.UTF-8' TEMPLATE template0" >/dev/null
  pg_as_postgres -d postgres -c "REVOKE ALL ON DATABASE \"$db\" FROM PUBLIC" -c "GRANT CONNECT, TEMPORARY ON DATABASE \"$db\" TO $app_role" >/dev/null
}

# pg_restore_app <db> <owner> <app_role> <dump> <work dir> [--no-single-transaction]
#   Replaces <db> with the dump's content, everything owned by <owner>:
#   - left out of the dump: Azure's grants on PostgreSQL's own functions (to Azure's system roles, which do not
#     exist here), every schema's grants and the public schema's comment, and the default privileges
#   - every schema: nothing for PUBLIC, USAGE for <app_role> (no CREATE: the apps run no DDL; their owners migrate)
#   - default privileges: the dump's own, re-pointed at <owner>; only grants to <app_role> are accepted
#   - ownership and row-level security checked against the dump; fresh planner statistics
#   On any failure the database is left empty again (as step 4 made it) and the step stops.
#   Sets PGR_LEFT_OUT, PGR_RLS (tables with row-level security, all FORCEd) and PGR_POLICIES for the caller.
pg_restore_app() {
  local db=$1 owner=$2 app_role=$3 dump=$4 work=$5 single=--single-transaction
  [[ ${6:-} == --no-single-transaction ]] && single=""
  install -o postgres -g postgres -m 0600 "$dump" "$work/db.dump"
  runuser -u postgres -- "$PGR_BIN/pg_restore" -l "$work/db.dump" > "$work/toc.all" 2>"$work/toc.err" \
    || die "the dump cannot be read: $(head -n 3 "$work/toc.err")"
  local entry='^[0-9]+; [0-9]+ [0-9]+ '
  grep -vE "$entry(ACL pg_catalog |ACL - SCHEMA |COMMENT - SCHEMA public |DEFAULT ACL )" "$work/toc.all" > "$work/toc.use"
  grep -E "${entry}DEFAULT ACL " "$work/toc.all" > "$work/toc.defacl" || true
  PGR_LEFT_OUT=$(( $(grep -cE "$entry" "$work/toc.all") - $(grep -cE "$entry" "$work/toc.use") ))
  PGR_POLICIES=$(grep -cE "${entry}POLICY " "$work/toc.use" || true)
  PGR_RLS=$(grep -cE "${entry}ROW SECURITY " "$work/toc.use" || true)

  # The dump's default privileges, re-pointed at the new owner. Anything but a grant to the app login stops here.
  : > "$work/defacl.use"
  if [[ -s $work/toc.defacl ]]; then
    runuser -u postgres -- "$PGR_BIN/pg_restore" -f - -L "$work/toc.defacl" "$work/db.dump" 2>/dev/null \
      | grep -E '^ALTER DEFAULT PRIVILEGES ' \
      | sed -E "s/^ALTER DEFAULT PRIVILEGES FOR ROLE [A-Za-z0-9_]+ /ALTER DEFAULT PRIVILEGES FOR ROLE $owner /" > "$work/defacl.use"
    local odd
    odd=$(grep -vcE "^ALTER DEFAULT PRIVILEGES FOR ROLE $owner IN SCHEMA [a-z_]+ GRANT [A-Z, ]+ ON (TABLES|SEQUENCES|FUNCTIONS|TYPES) TO $app_role;\$" "$work/defacl.use" || true)
    (( odd == 0 )) || die "the dump's default privileges hold $odd statements other than grants to $app_role:
         $(grep -vE " TO $app_role;\$" "$work/defacl.use" | head -n 3)"
  fi

  pg_as_postgres -d postgres -c "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" >/dev/null
  pg_create_app_db "$db" "$owner" "$app_role"
  # shellcheck disable=SC2086
  if ! runuser -u postgres -- "$PGR_BIN/pg_restore" -h /var/run/postgresql -p "$(pg_port)" -d "$db" \
         --no-owner --role="$owner" --exit-on-error $single -L "$work/toc.use" "$work/db.dump" 2>"$work/restore.err"; then
    pg_as_postgres -d postgres -c "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" >/dev/null
    pg_create_app_db "$db" "$owner" "$app_role"
    die "the restore stopped (the database is empty again): $(head -n 5 "$work/restore.err")"
  fi
  {
    pg_as_postgres -d "$db" -c "SELECT format('REVOKE ALL ON SCHEMA %I FROM PUBLIC; GRANT USAGE ON SCHEMA %I TO %I;', nspname, nspname, '$app_role')
                                  FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'"
    cat "$work/defacl.use"
  } > "$work/grants.sql"
  pg_as_postgres -d "$db" -f "$work/grants.sql" >/dev/null || die "the grants could not be set (the restored data is in place; run this step again)."

  local not_owned rls forced policies bypass
  read -r not_owned rls forced policies bypass <<<"$(pg_as_postgres -d "$db" -F' ' -c "
    SELECT (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
               AND c.relkind IN ('r','p','v','m','S','f') AND pg_get_userbyid(c.relowner) <> '$owner')
         + (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND pg_get_userbyid(p.proowner) <> '$owner'
               AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')),
           (SELECT count(*) FROM pg_class WHERE relrowsecurity),
           (SELECT count(*) FROM pg_class WHERE relforcerowsecurity),
           (SELECT count(*) FROM pg_policy),
           (SELECT rolsuper OR rolbypassrls FROM pg_roles WHERE rolname = '$app_role')")"
  (( not_owned == 0 )) || die "$not_owned tables, sequences or functions in $db are not owned by $owner."
  (( rls == PGR_RLS && policies == PGR_POLICIES )) \
    || die "row-level security differs from the dump: $rls tables with it and $policies rules here, $PGR_RLS and $PGR_POLICIES in the dump."
  (( forced == rls )) || die "$((rls - forced)) tables in $db have row-level security without FORCE."
  [[ $bypass == f ]] || die "$app_role can bypass row-level security. Step 4 sets it NOBYPASSRLS; run step 4 again."
  runuser -u postgres -- "$PGR_BIN/vacuumdb" -h /var/run/postgresql -p "$(pg_port)" -d "$db" --analyze-in-stages -q
}
