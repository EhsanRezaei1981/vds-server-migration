#!/usr/bin/env bash
# STARVEX step 10i: the IAM address PAVEX uses (Starvex__BaseUrl in /etc/starvex/pavex.env).
# PAVEX's "Take me in" sends people there to sign in, PAVEX's links to IAM (tickets, "Open STARVEX-IAM") open there,
# and PAVEX's own calls to IAM go there. 29 Nov 2026: https://iam.pavex.cloud, IAM's third name. Before it:
# https://iam.starvex.co.za, brought over from Azure's settings by step 10d.
#
#   1. checks the address: https:// and a bare name, one of IAM's names on this server (files/caddy/sites/iam.caddy,
#      put live by  10b-go-live.sh iam), and IAM answers there, through public DNS, with a valid certificate
#   2. sets that one line in /etc/starvex/pavex.env (the file stays root-only; every other line is left as it is)
#   3. restarts PAVEX, waits until it answers, and checks it now gives browsers the new address
# Running it twice is safe. To go back, run it with the old address (step 2 shows it).
#
# Run:  sudo bash /opt/starvex-kit/steps/10i-pavex-iam.sh https://iam.pavex.cloud
source "$(dirname "$0")/../lib/common.sh"
source "$KIT_DIR/lib/apps.sh"
require_root
require_ubuntu_2604

readonly URL=${1:-}
readonly ENV_FILE=/etc/starvex/pavex.env
readonly IAM_SITE=/etc/caddy/sites/iam.caddy
[[ $URL =~ ^https://(([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,})$ ]] \
  || die "say which address, as https:// and the name, with nothing after it:  $0 https://iam.pavex.cloud"
readonly HOST=${BASH_REMATCH[1]}
[[ -f /var/lib/starvex/live/pavex && -f $ENV_FILE ]] || die "PAVEX is not live on this server (steps 10d and 10b come first)."
read -r _ PAVEX_PORT _ PAVEX_HEALTH PAVEX_WAIT <<<"$(app_line pavex)"
read -r _ _ _ IAM_HEALTH _ <<<"$(app_line iam)"
# The IAM address PAVEX gives browsers right now (nothing when PAVEX does not answer).
pavex_says() {
  curl -q -s --max-time 10 "http://127.0.0.1:$PAVEX_PORT/api/v1/auth/config" \
    | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("baseUrl", ""))' 2>/dev/null || true
}

say "Step 10i · 1 of 3 · IAM answers on $HOST"
grep -qE "(^|[[:space:],])${HOST//./\\.}([[:space:],]|\$)" "$IAM_SITE" 2>/dev/null \
  || die "$HOST is not one of IAM's names on this server yet. After the kit update, put it live first:  sudo bash $KIT_DIR/steps/10b-go-live.sh iam"
resolve=(); [[ $TEST_MODE == 1 ]] && resolve=(--resolve "$HOST:443:127.0.0.1")
code="$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 15 "${resolve[@]}" "$URL$IAM_HEALTH" || true)"
[[ $code =~ ^2 ]] || die "IAM does not answer on $URL$IAM_HEALTH (HTTP ${code:-nothing}; 000 means no connection or no valid certificate). Run  sudo bash $KIT_DIR/steps/10b-go-live.sh iam  and send me its screen."
ok "$URL$IAM_HEALTH: HTTP $code, with a valid certificate."

say "Step 10i · 2 of 3 · PAVEX's settings: Starvex__BaseUrl"
# Rewrites the file through a new one beside it (same owner and permissions), then swaps it in: never half-written.
old="$(python3 -I - "$ENV_FILE" "$URL" <<'PY'
import os, sys, tempfile
path, url = sys.argv[1], sys.argv[2]
st = os.stat(path)
with open(path, encoding='utf-8') as f:
    lines = f.read().splitlines()
hits = [i for i, line in enumerate(lines) if line.startswith('Starvex__BaseUrl=')]
if len(hits) > 1:
    sys.exit(f'Starvex__BaseUrl is in {path} {len(hits)} times: send me this screen.')
old = lines[hits[0]].split('=', 1)[1].strip("'\"") if hits else ''
new = f"Starvex__BaseUrl='{url}'"
if old != url:
    if hits:
        lines[hits[0]] = new
    else:
        lines.append(new)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.pavex.env.')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            f.write('\n'.join(lines) + '\n')
            f.flush()
            os.fsync(f.fileno())
        os.chown(tmp, st.st_uid, st.st_gid)
        os.chmod(tmp, st.st_mode & 0o7777)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
print(old)
PY
)" || die "$ENV_FILE could not be changed (reason above). Nothing was changed."
if [[ $old == "$URL" ]]; then
  ok "Already $URL: nothing to change."
else
  ok "Was ${old:-not set (PAVEX used its built-in address)}; now $URL. To go back:  sudo bash $0 ${old:-<old address>}"
fi
expect_mode="$(stat -c '%a %U' "$ENV_FILE")"
[[ $expect_mode == "600 root" ]] || warn "$ENV_FILE is $expect_mode (it should be 600 root): send me this screen."

say "Step 10i · 3 of 3 · PAVEX uses it"
# Restarted when the file changed, and also when PAVEX is not using the address yet (an earlier run that stopped).
if [[ $old != "$URL" || "$(pavex_says)" != "$URL" ]]; then
  systemctl restart pavex.service
fi
code=""
for ((waited = 0; waited < PAVEX_WAIT; waited += 2)); do
  code="$(curl -q -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$PAVEX_PORT$PAVEX_HEALTH" || true)"
  [[ $code =~ ^2 ]] && break
  sleep 2
done
[[ $code =~ ^2 ]] || die "PAVEX does not answer after its restart (HTTP ${code:-nothing}). Send me:  sudo journalctl -u pavex -n 60"
said="$(pavex_says)"
[[ $said == "$URL" ]] || die "PAVEX answers, but it still gives browsers '${said:-nothing}' as its IAM address, not $URL. Send me this screen."
ok "PAVEX answers (HTTP $code on $PAVEX_HEALTH) and sends people to $URL to sign in."

cat <<EOF

${C_OK}Step 10i finished.${C_OFF} PAVEX's "Take me in" now opens $URL.
Then:
  1. In a private browser window open https://pavex.cloud and click "Take me in": the sign-in page is on $HOST.
     Sign in; you land back in PAVEX.
  2. sudo starvex-check 10

EOF
