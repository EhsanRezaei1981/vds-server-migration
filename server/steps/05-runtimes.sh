#!/usr/bin/env bash
# STARVEX step 5: what the apps run on, and the web server in front of them.
#
#   .NET 10   ASP.NET Core runtime from Ubuntu's own archive (main, security-patched by Ubuntu)
#   Node 24   from NodeSource (Ubuntu 26.04 only has Node 22)
#   Caddy     from Caddy's own repo (Ubuntu 26.04 only has 2.6.2), with NO websites yet, and its
#             control channel on a socket only the caddy account can open
#   Tools     fonts (IAM's invoice PDFs), sqlite3 (website backups), age (backup encryption)
#
# The two outside repos are trusted only after their keys match the fingerprints pinned below, and each
# may supply only its own program. The nightly updates install their fixes too. Running it twice is safe.
#
# Run:  sudo bash /opt/starvex-kit/steps/05-runtimes.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly NODESOURCE_FPR=6F71F525282841EEDAF851B42F59B5F99B1BE0B4   # NSolid <nsolid-gpg@nodesource.com>
readonly CADDY_FPR=65760C51EDEA2017CEA2CA15155B6D79CA56EA34        # Caddy Web Server <contact@caddyserver.com>
readonly NODE_MINIMUM=24.22.1

fingerprint() { gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}'; }

say "Step 5 · 1 of 5 · The two outside repos (NodeSource, Caddy): keys checked, each limited to its own program"
apt_quiet install gpg
for pair in "nodesource.asc:$NODESOURCE_FPR" "caddy-stable.asc:$CADDY_FPR"; do
  key=${pair%%:*} want=${pair#*:}
  got=$(fingerprint "$KIT_DIR/files/apt/keys/$key")
  [[ $got == "$want" ]] || die "the key $key has fingerprint '$got', not the pinned $want. Nothing was installed. Send me this screen."
  install_file "files/apt/keys/$key" "/etc/apt/keyrings/$key" 0644
done
install_file files/apt/nodesource.sources /etc/apt/sources.list.d/nodesource.sources 0644
install_file files/apt/caddy-stable.sources /etc/apt/sources.list.d/caddy-stable.sources 0644
install_file files/apt/starvex-outside-repos.pref /etc/apt/preferences.d/starvex-outside-repos.pref 0644
install_file files/apt/53starvex-outside-repos /etc/apt/apt.conf.d/53starvex-outside-repos 0644
apt_quiet update
ok "Keys match their pinned fingerprints; NodeSource may supply nodejs only, Caddy's repo caddy only."

say "Step 5 · 2 of 5 · .NET 10 (ASP.NET Core runtime) from Ubuntu"
apt_quiet install aspnetcore-runtime-10.0
ok "$(dotnet --list-runtimes | grep -m1 'Microsoft.AspNetCore.App' | awk '{print $1, $2}')"

say "Step 5 · 3 of 5 · Node 24 from NodeSource"
apt_quiet install nodejs
node_version=$(node -p 'process.versions.node')
[[ "$(printf '%s\n%s\n' "$NODE_MINIMUM" "$node_version" | sort -V | head -n 1)" == "$NODE_MINIMUM" ]] \
  || die "Node $node_version is older than the $NODE_MINIMUM the shops need. Send me this screen."
ok "Node $node_version"

say "Step 5 · 4 of 5 · Caddy, with no websites yet"
# The settings go in BEFORE Caddy is installed, so even its very first start has no websites and no open
# control port. The package then keeps our Caddyfile (existing settings files are always kept).
# Once step 6 has given Caddy its websites, running this step again keeps them: it never steps backwards.
if cmp -s "$KIT_DIR/files/caddy/Caddyfile" /etc/caddy/Caddyfile; then
  caddyfile=files/caddy/Caddyfile
  ok "Caddy already has the websites from step 6; its Caddyfile is kept."
else
  caddyfile=files/caddy/Caddyfile-no-sites
  install_file "$caddyfile" /etc/caddy/Caddyfile 0644
fi
install_file files/caddy/caddy-starvex.conf /etc/systemd/system/caddy.service.d/10-starvex.conf 0644
systemctl daemon-reload
apt_quiet install caddy
cmp -s "$KIT_DIR/$caddyfile" /etc/caddy/Caddyfile || die "the Caddy package replaced the kit's Caddyfile. Send me this screen."
systemctl enable caddy >/dev/null 2>&1
systemctl restart caddy
sleep 2
systemctl is-active --quiet caddy || die "Caddy did not start. Send me: sudo journalctl -u caddy -n 30"
[[ -S /run/caddy/admin.sock ]] || die "Caddy's control socket is missing. Send me: sudo journalctl -u caddy -n 30"
if ss -H -tln | awk '{print $4}' | grep -qE ':2019$'; then die "Caddy opened its control port on the network. Send me this screen."; fi
if [[ $caddyfile == files/caddy/Caddyfile-no-sites ]] && ss -H -tln | awk '{print $4}' | grep -qE ':(80|443)$'; then
  die "Caddy opened a web port although it has no websites yet. Send me this screen."
fi
ok "$(caddy version | awk '{print "Caddy", $1}') runs as user $(ps -o user= -C caddy | head -n 1), control socket for the caddy account only."

say "Step 5 · 5 of 5 · Fonts, sqlite3 and age"
apt_quiet install fontconfig fonts-dejavu-core fonts-liberation sqlite3 age
ok "Helvetica (asked for by IAM's invoice PDFs) is drawn with: $(fc-match -f '%{family}' Helvetica)"
ok "sqlite3 $(sqlite3 --version | awk '{print $1}'), age $(age --version)"

cat <<EOF

${C_OK}Step 5 finished.${C_OFF} .NET 10, Node $node_version and Caddy are installed; nothing new listens on the network.
Restart once, so the checks also prove everything comes back by itself:

  1. Here:                         sudo reboot
  2. Wait 2 minutes. On your PC:   G:\\STARVEX\\Projects\\Server\\pc\\check-from-pc.ps1 -Step 5
  3. Then:                         ssh vds        and then        sudo starvex-check all

EOF
