#!/usr/bin/env bash
# STARVEX step 10h: a shop's catalogue photos into its own photo folder, before its first catalogue import.
# First used for Royal Persian Carpets' rugs (shop-rpc), 28 Nov 2026: the rugs made on your PC move once, with their
# photos; after that the shop's admin keeps the catalogue.
#
# Takes the folder your PC's  deploy\vds\move-catalogue.ps1  (Bite & Delight project) filled here, normally ~/<app>-photos:
#   photos.zip     the photo files (each with its small version), under their places in the photo folder (p/2026/11/...)
#   files.sha256   one "checksum  place" line per photo, made on your PC from the shop's own records
#   SHA256SUMS     the checksums of those two
# and:
#   1. checks both files, and every photo in the zip against files.sha256 (none missing, none extra, none changed)
#   2. puts the photos into /srv/<app>/shared/uploads (the shop's own: 750/640 <app>). A photo already there with the
#      same content is left as it is; one with different content stops the step before anything is moved.
#   3. deletes the folder
# The database rows that point at the photos come next, from your PC (move-catalogue.ps1 imports them through the tunnel).
#
# Run:  sudo bash /opt/starvex-kit/steps/10h-shop-photos.sh shop-rpc ~/shop-rpc-photos
source "$(dirname "$0")/../lib/common.sh"
require_root
require_ubuntu_2604

readonly APP=${1:-}
readonly DIR=${2:-}
case "$APP" in
  shop-bnd|shop-rpc) ;;
  *) die "say which shop: $0 shop-rpc ~/shop-rpc-photos" ;;
esac
readonly UPLOADS=/srv/$APP/shared/uploads
[[ -n $DIR ]] || die "say which folder holds the photos. Usage: $0 $APP ~/$APP-photos"
[[ -d $DIR ]] || die "$DIR does not exist. On your PC, run the Bite & Delight project's  deploy\\vds\\move-catalogue.ps1  first."
for f in photos.zip files.sha256 SHA256SUMS; do
  [[ -f $DIR/$f ]] || die "$DIR has no $f. On your PC, run the Bite & Delight project's  deploy\\vds\\move-catalogue.ps1  again."
done
[[ -d $UPLOADS ]] || die "$UPLOADS does not exist: $APP is not set up here yet (steps 10f or 10g come first)."

WORK="$(mktemp -d "/srv/$APP/shared/.incoming.XXXXXX")"   # on the same disk as the photo folder: moving is instant
trap 'rm -rf -- "$WORK"' EXIT
chmod 700 "$WORK"

say "Step 10h · 1 of 3 · The photos match what your PC sent"
for f in photos.zip files.sha256; do
  grep -qE "^[0-9a-f]{64}  $f\$" "$DIR/SHA256SUMS" || die "SHA256SUMS does not list $f. Send the photos again."
done
(cd "$DIR" && sha256sum --strict --quiet -c SHA256SUMS) || die "a file differs from what your PC sent (checksum above). Send the photos again."
python3 -I - "$DIR/photos.zip" "$DIR/files.sha256" "$WORK" "$UPLOADS" <<'PY' || die "the photos cannot be used (reason above). Nothing was moved."
import hashlib, os, re, stat, sys, zipfile
src, listing, work, uploads = sys.argv[1:5]
want = {}
for n, line in enumerate(open(listing, encoding="utf-8"), 1):
    line = line.rstrip("\n")
    if not line:
        continue
    m = re.fullmatch(r"([0-9a-f]{64})  ([a-z0-9]+(?:/[A-Za-z0-9._-]+)+)", line)
    if not m or ".." in m.group(2).split("/"):
        sys.exit(f"files.sha256 line {n} is not 'checksum  place'")
    want[m.group(2)] = m.group(1)
seen, clash, same = set(), [], 0
with zipfile.ZipFile(src) as z:
    bad = z.testzip()
    if bad:
        sys.exit(f"{bad} is damaged in the zip")
    for info in z.infolist():
        name = info.filename.replace("\\", "/")
        if name.endswith("/"):
            continue
        if stat.S_ISLNK(info.external_attr >> 16):
            sys.exit(f"{name}: a link, not a photo")
        if name not in want:
            sys.exit(f"{name} is in the zip but not in files.sha256")
        data = z.read(info)
        if hashlib.sha256(data).hexdigest() != want[name]:
            sys.exit(f"{name} does not match its checksum")
        target = os.path.join(uploads, name)
        if os.path.exists(target):
            with open(target, "rb") as f:
                if hashlib.sha256(f.read()).hexdigest() == want[name]:
                    same += 1
                    seen.add(name)
                    continue
            clash.append(name)
            continue
        dest = os.path.join(work, name)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as f:
            f.write(data)
        seen.add(name)
missing = sorted(set(want) - seen - set(clash))
if missing:
    sys.exit(f"{len(missing)} photo(s) listed but not in the zip, e.g. {missing[0]}")
if clash:
    sys.exit(f"{len(clash)} photo(s) are already in the photo folder with other content, e.g. {clash[0]}: nothing was moved")
print(f"    {len(want)} photos checked; {len(want) - same} new, {same} already there and the same")
PY
ok "Every photo matches its checksum from your PC."

say "Step 10h · 2 of 3 · Into $UPLOADS (the shop's own)"
moved=0
while IFS= read -r -d '' f; do
  rel=${f#"$WORK/"}
  install -d -o "$APP" -g "$APP" -m 0750 "$(dirname "$UPLOADS/$rel")"
  mv -n -- "$f" "$UPLOADS/$rel"
  chown "$APP:$APP" "$UPLOADS/$rel"
  chmod 0640 "$UPLOADS/$rel"
  moved=$((moved + 1))
done < <(find "$WORK" -type f -print0)
# Folders made on the way (install -d sets owner and mode on the last one only): the shop's own, closed to others.
find "$UPLOADS" -type d \( ! -user "$APP" -o ! -group "$APP" -o -perm /o+rwx \) -exec chown "$APP:$APP" {} + -exec chmod 0750 {} +
ok "$moved photos put in place (640 $APP); $(find "$UPLOADS" -type f | wc -l) files in the photo folder now."

say "Step 10h · 3 of 3 · Deleting $DIR"
for f in photos.zip files.sha256 SHA256SUMS; do rm -f -- "$DIR/$f"; done
rmdir -- "$DIR" 2>/dev/null && ok "$DIR deleted." || warn "$DIR holds other files too; the three from your PC are deleted, the folder is left."

cat <<EOF

${C_OK}Step 10h finished.${C_OFF} The photos are in place. The shop shows them once their records are imported:
go back to your PC: where move-catalogue.ps1 asks, type  yes  and press Enter.

EOF
