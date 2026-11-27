#!/usr/bin/env bash
# STARVEX server kit: shared helpers. Every step script sources this file; it is never run on its own.
set -Eeuo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly KIT_DIR
readonly SERVER_IP="102.68.98.247"
readonly SERVER_SHORT="vds1"
readonly SERVER_FQDN="vds1.starvex.co.za"
readonly ADMIN_USER="ehsan"
readonly SSH_GROUP="ssh-users"
readonly BACKUP_DIR="/var/backups/starvex-kit"

# STARVEX_TEST_MODE=1 is only for the throwaway WSL copy used to test the kit before you run it.
# WSL shares one network and one kernel between all its Linux copies, so test mode skips whatever
# would reach outside the copy: firewall, kernel settings, swap, server name, clock and fail2ban.
readonly TEST_MODE="${STARVEX_TEST_MODE:-0}"

if [[ -t 1 ]]; then
  C_HEAD=$'\e[1;36m' C_OK=$'\e[32m' C_WARN=$'\e[33m' C_ERR=$'\e[1;31m' C_OFF=$'\e[0m'
else
  C_HEAD='' C_OK='' C_WARN='' C_ERR='' C_OFF=''
fi

say()  { printf '\n%s==> %s%s\n' "$C_HEAD" "$*" "$C_OFF"; }
ok()   { printf '    %sOK%s  %s\n' "$C_OK" "$C_OFF" "$*"; }
warn() { printf '    %s!!%s  %s\n' "$C_WARN" "$C_OFF" "$*"; }
die()  { printf '\n%sSTOPPED: %s%s\n\n' "$C_ERR" "$*" "$C_OFF" >&2; exit 1; }
trap 'die "unexpected error on line $LINENO of $(basename "$0") (while running: $BASH_COMMAND). Nothing after that line ran. Send me this screen."' ERR

require_root() {
  [[ $EUID -eq 0 ]] || die "this needs administrator rights. Put sudo in front of the command."
}

require_ubuntu_2604() {
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "26.04" ]] \
    || die "this kit is written for Ubuntu 26.04 LTS, but this machine runs ${PRETTY_NAME:-something else}."
}

# install_file <path inside the kit> <destination> <mode>
# Copies a settings file from the kit into place. Whatever it replaces is kept in $BACKUP_DIR first
# (not next to the original, because some config folders read every file in them).
install_file() {
  local src="$KIT_DIR/$1" dest="$2" mode="$3"
  [[ -f "$src" ]] || die "the kit is missing $1"
  install -d -m 0755 "$(dirname "$dest")"
  if [[ -f "$dest" ]] && ! cmp -s "$src" "$dest"; then
    install -d -m 0700 "$BACKUP_DIR"
    cp -a "$dest" "$BACKUP_DIR/$(tr '/' '_' <<<"${dest#/}").$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  install -o root -g root -m "$mode" "$src" "$dest"
}

# Copy this kit to /opt/starvex-kit (root-owned, read-only for everyone else) and install the check
# tool from that copy. Used by step 1a and by 00-update-kit.sh.
install_kit_and_checks() {
  if [[ "$KIT_DIR" != /opt/starvex-kit ]]; then
    rm -rf /opt/starvex-kit.new
    cp -r "$KIT_DIR" /opt/starvex-kit.new
    rm -rf /opt/starvex-kit
    mv /opt/starvex-kit.new /opt/starvex-kit
  fi
  chown -R root:root /opt/starvex-kit
  chmod -R u=rwX,go=rX /opt/starvex-kit
  install -d -m 0755 /usr/local/lib/starvex-check
  install -m 0755 /opt/starvex-kit/check/starvex-check /usr/local/sbin/starvex-check
  rm -f /usr/local/lib/starvex-check/[0-9][0-9].sh
  install -m 0644 /opt/starvex-kit/check/[0-9][0-9].sh /usr/local/lib/starvex-check/
  install -d -m 0700 /var/log/starvex-setup
}

# apt without questions: keep existing config files, restart services that need it.
apt_quiet() {
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}
