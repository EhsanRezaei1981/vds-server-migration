#!/usr/bin/env bash
# STARVEX: install a newer copy of the kit, uploaded with pc\push-kit.ps1 into ~/starvex-kit,
# as /opt/starvex-kit, together with the check tool. It lists the files that changed and changes
# nothing else on the server.
#
# Run:  sudo bash ~/starvex-kit/steps/00-update-kit.sh
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604
[[ "$KIT_DIR" != /opt/starvex-kit ]] || die "run it from the uploaded copy:  sudo bash ~/starvex-kit/steps/00-update-kit.sh"

listing() { (cd /opt/starvex-kit 2>/dev/null && find . -type f -print0 | sort -z | xargs -0 -r sha256sum) || true; }

say "Updating /opt/starvex-kit and the check tool"
before="$(listing)"
install_kit_and_checks
after="$(listing)"
changed="$( { diff <(echo "$before") <(echo "$after") || true; } | sed -n 's/^[<>] [0-9a-f]\{64\}  \.\///p' | sort -u)"
if [[ -z "$changed" ]]; then
  ok "Nothing changed: the kit on the server was already this version."
else
  ok "Updated. Files new or changed:"
  sed 's/^/          /' <<<"$changed"
fi
