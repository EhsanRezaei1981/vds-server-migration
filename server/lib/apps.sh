# STARVEX: the apps this server hosts, one line each. Step 7, its checks and the release tool all read
# this list; step 7 installs it as /usr/local/lib/starvex/apps.sh. It is never run on its own.
# shellcheck shell=bash
#
#   name    the app's Linux account, its systemd service (<name>.service) and its folder /srv/<name>
#   port    where the app listens, on 127.0.0.1 only (Caddy forwards to it from step 10)
#   entry   the file every release must contain: what systemd starts
#   health  the path the release tool asks after a restart; any answer from 200 to 499 means "it is up"
#   wait    how many seconds the release tool waits for that answer
#
# Makeline shops: one codebase, a database each (Royal Persian Carpets joined on 28 Nov 2026).
STARVEX_APPS=(
  # name        port  entry                 health           wait
  "iam          5101  Starvex.Api.dll       /v1/health       120"
  "pavex        5102  PAVEX.Api.dll         /api/v1/healthz  120"
  "sprout       5103  Sprout.Api.dll        /api/v1/health   120"
  "shop-bnd     5201  server/src/main.ts    /api/health      60"
  "shop-rpc     5202  server/src/main.ts    /api/health      60"
  "site-starvex 5301  server.js             /api/health      60"
  "site-cse     5302  server.js             /api/health      60"
)

# app_names: every app name, one per line
app_names() {
  local entry
  for entry in "${STARVEX_APPS[@]}"; do echo "${entry%% *}"; done
}

# app_line <name>: that app's line (fails if there is no such app)
app_line() {
  local entry
  for entry in "${STARVEX_APPS[@]}"; do
    [[ ${entry%% *} == "$1" ]] && { echo "$entry"; return 0; }
  done
  return 1
}
