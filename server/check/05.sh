# Step 5 checks: .NET 10, Node 24, Caddy (no websites yet), fonts, sqlite3, age, and the outside repos.
# Sourced by starvex-check.
# shellcheck shell=bash

section "Step 5 · Where the software comes from"
# Every repo source names its own key; no key sits in the global trust store except Ubuntu's own.
unsigned=""
for f in /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
  [[ -e $f ]] || continue
  if [[ $f == *.sources ]]; then
    grep -q '^Signed-By:' "$f" || unsigned+="$f "
  else
    grep -E '^deb ' "$f" | grep -qv 'signed-by=' && unsigned+="$f "
  fi
done
expect "Repo sources without their own key" "${unsigned:-none}" "none"
global_keys=$(find /etc/apt/trusted.gpg /etc/apt/trusted.gpg.d -type f ! -name 'ubuntu-keyring-*' 2>/dev/null | paste -sd' ')
expect "Outside keys trusted for every repo (global trust store)" "${global_keys:-none}" "none"
fpr() { gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}'; }
expect "NodeSource key fingerprint" "$(fpr /etc/apt/keyrings/nodesource.asc)" "6F71F525282841EEDAF851B42F59B5F99B1BE0B4"
expect "Caddy repo key fingerprint" "$(fpr /etc/apt/keyrings/caddy-stable.asc)" "65760C51EDEA2017CEA2CA15155B6D79CA56EA34"
policy=$(apt-cache policy 2>/dev/null)
expect "Priority of anything else from NodeSource" "$(grep -E '^ +[0-9]+ https://deb\.nodesource\.com' <<<"$policy" | awk '{print $1}' | sort -u | paste -sd' ')" "1"
expect "Priority of anything else from Caddy's repo" "$(grep -E '^ +[0-9]+ https://dl\.cloudsmith\.io' <<<"$policy" | awk '{print $1}' | sort -u | paste -sd' ')" "1"
for pair in "files/apt/nodesource.sources:/etc/apt/sources.list.d/nodesource.sources" \
            "files/apt/caddy-stable.sources:/etc/apt/sources.list.d/caddy-stable.sources" \
            "files/apt/starvex-outside-repos.pref:/etc/apt/preferences.d/starvex-outside-repos.pref" \
            "files/apt/53starvex-outside-repos:/etc/apt/apt.conf.d/53starvex-outside-repos"; do
  src="$KIT/${pair%%:*}" dst="${pair#*:}"
  if cmp -s "$src" "$dst"; then pass "$dst matches the kit"; else fail "$dst differs from the kit (or is missing)"; fi
done
patterns=$(apt-config dump 2>/dev/null | grep -E '^Unattended-Upgrade::Origins-Pattern' | grep -oE '"[^"]+"' | tr -d '"' | paste -sd' ')
if [[ $patterns == *site=deb.nodesource.com* && $patterns == *origin=cloudsmith/caddy/stable* ]]; then
  pass "The nightly updates include Node and Caddy fixes"
else
  fail "The nightly updates do not cover Node and Caddy: ${patterns:-no patterns}"
fi

section "Step 5 · .NET 10"
# origin_of <package>: the repo the INSTALLED version came from
origin_of() {
  local v
  v=$(dpkg-query -W -f='${Version}' "$1" 2>/dev/null)
  # madison pads its columns with spaces (e.g. "    2.11.9"), so every field is trimmed before comparing
  apt-cache madison "$1" 2>/dev/null | awk -F'[|]' -v v="$v" '
    { for (i = 1; i <= NF; i++) gsub(/^ +| +$/, "", $i) }
    $2 == v { sub(/ Packages$/, "", $3); print $3; exit }'
}
expect "ASP.NET Core 10 runtime installed" "$(dotnet --list-runtimes 2>/dev/null | awk '$1 == "Microsoft.AspNetCore.App" && $2 ~ /^10\./ {print "yes"; exit}')" "yes"
info "Runtimes: $(dotnet --list-runtimes 2>/dev/null | awk '{print $1, $2}' | paste -sd',' | sed 's/,/, /g')"
if [[ $(origin_of aspnetcore-runtime-10.0) == *ubuntu.com/ubuntu* ]]; then pass "From Ubuntu's archive: $(origin_of aspnetcore-runtime-10.0)"; else fail "aspnetcore-runtime-10.0 comes from: $(origin_of aspnetcore-runtime-10.0)"; fi
expect "Unicode support for .NET (ICU)" "$(ldconfig -p 2>/dev/null | grep -c 'libicuuc\.so\.[0-9]' | awk '{print ($1 > 0) ? "present" : "missing"}')" "present"

section "Step 5 · Node 24"
node_version=$(node -p 'process.versions.node' 2>/dev/null)
if [[ -n $node_version && "$(printf '%s\n%s\n' 24.22.1 "$node_version" | sort -V | head -n 1)" == 24.22.1 && $node_version == 24.* ]]; then
  pass "Node $node_version (24.22.1 or newer, still 24)"
else
  fail "Node '${node_version:-not installed}', should be 24.22.1 or newer within 24"
fi
if [[ $(origin_of nodejs) == *deb.nodesource.com* ]]; then pass "From NodeSource: $(origin_of nodejs)"; else fail "nodejs comes from: $(origin_of nodejs)"; fi

section "Step 5 · Caddy (no websites yet)"
caddy_version=$(caddy version 2>/dev/null | awk '{print $1}')
if [[ $caddy_version == v2.* ]]; then pass "Caddy $caddy_version"; else fail "Caddy '${caddy_version:-not installed}'"; fi
if [[ $(origin_of caddy) == *dl.cloudsmith.io* ]]; then pass "From Caddy's own repo: $(origin_of caddy)"; else fail "caddy comes from: $(origin_of caddy)"; fi
expect "Caddy running" "$(systemctl is-active caddy 2>/dev/null)" "active"
expect "Starts by itself after a restart" "$(systemctl is-enabled caddy 2>/dev/null)" "enabled"
expect "Caddy runs as" "$(ps -o user= -C caddy 2>/dev/null | sort -u | paste -sd' ')" "caddy"
if runuser -u caddy -- caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1; then pass "Caddyfile is valid"; else fail "Caddyfile does not validate: run  sudo -u caddy caddy validate --config /etc/caddy/Caddyfile"; fi
expect "Control channel (a socket file, not a network port)" "$(stat -c '%F %a %U' /run/caddy/admin.sock 2>/dev/null)" "socket 600 caddy"
expect "Folder holding it" "$(stat -c '%a %U' /run/caddy 2>/dev/null)" "750 caddy"
caddy_ports=$(ss -H -tulnp 2>/dev/null | grep '"caddy"' | awk '{print $1 ":" $5}' | LC_ALL=C sort -u | paste -sd' ')
if [[ -z $caddy_ports ]]; then
  pass "Caddy network ports: none (no websites yet)"
elif [[ $caddy_ports == "tcp:*:443 tcp:*:80 udp:*:443" ]]; then
  pass "Caddy network ports: the web ports only ($caddy_ports)"
else
  fail "Caddy network ports: $caddy_ports (only tcp 80, tcp 443 and udp 443 are allowed)"
fi
# Before step 6 the Caddyfile is the kit's no-websites one; from step 6 it is the kit's full one.
if cmp -s "$KIT/files/caddy/Caddyfile" /etc/caddy/Caddyfile; then
  pass "/etc/caddy/Caddyfile matches the kit (with the websites from step 6)"
elif cmp -s "$KIT/files/caddy/Caddyfile-no-sites" /etc/caddy/Caddyfile; then
  pass "/etc/caddy/Caddyfile matches the kit (no websites yet)"
else
  fail "/etc/caddy/Caddyfile differs from the kit (or is missing)"
fi
if cmp -s "$KIT/files/caddy/caddy-starvex.conf" /etc/systemd/system/caddy.service.d/10-starvex.conf; then
  pass "/etc/systemd/system/caddy.service.d/10-starvex.conf matches the kit"
else
  fail "/etc/systemd/system/caddy.service.d/10-starvex.conf differs from the kit (or is missing)"
fi

section "Step 5 · Tools"
expect "Font used when a PDF asks for Helvetica" "$(fc-match -f '%{family}' Helvetica 2>/dev/null)" "Liberation Sans"
if command -v sqlite3 >/dev/null 2>&1; then pass "sqlite3 $(sqlite3 --version | awk '{print $1}')"; else fail "sqlite3 is not installed"; fi
if command -v age >/dev/null 2>&1; then pass "age $(age --version)"; else fail "age is not installed"; fi
