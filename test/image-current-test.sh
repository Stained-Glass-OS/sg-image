#!/bin/sh
# The image ships our build of every package we build that it has: none of
# them at Debian's (older) version. mkosi resolves the package list against
# Debian only, and our packages go in by dpkg afterwards (mkosi.postinst.chroot);
# GTK's other packages came in as Debian's because image packages depend on
# them (orca: gir1.2-gtk-3.0, gcr4: libgtk-4-1, adwaita-icon-theme:
# gtk-update-icon-cache), and apt upgraded those four to ours right after an
# install (ledger i1714). The image step runs this on the image it just built.
#
#   sh test/image-current-test.sh IMAGE DEBDIR   IMAGE: a raw disk image (its
#        root partition's /var/lib/dpkg/status is read with debugfs, no mount,
#        no root); DEBDIR: our .debs (build/gtk-scale-out)
#   STATUS=<dpkg status file> sh test/image-current-test.sh - DEBDIR
#        the same against a status file (a QA machine's)
# Before the fix: the next91 image FAILs on those four; after: PASS.
set -u
IMAGE=${1:?usage: image-current-test.sh IMAGE DEBDIR}
DEBS=${2:?usage: image-current-test.sh IMAGE DEBDIR}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
ls "$DEBS"/*.deb >/dev/null 2>&1 || { echo "SKIP: no packages in $DEBS"; exit 77; }
T=$(mktemp -d) && trap 'rm -rf "$T"' EXIT
if [ -n "${STATUS:-}" ]; then
    cp "$STATUS" "$T/status" || { fail "cannot read $STATUS"; exit 1; }
else
    DEBUGFS=$(command -v debugfs || echo /sbin/debugfs)
    SFDISK=$(command -v sfdisk || echo /sbin/sfdisk)
    [ -x "$DEBUGFS" ] && [ -x "$SFDISK" ] || { echo "SKIP: needs debugfs and sfdisk"; exit 77; }
    [ -f "$IMAGE" ] || { echo "SKIP: no image at $IMAGE"; exit 77; }
    # the root partition (GPT type root-x86-64), in sectors of 512 bytes
    start=$("$SFDISK" -d "$IMAGE" 2>/dev/null | awk -F'[ ,=]+' 'toupper($0) ~ /4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709/ {
        for (i = 1; i <= NF; i++) if ($i == "start") { print $(i + 1); exit } }')
    [ -n "$start" ] || { fail "no root partition in $IMAGE"; exit 1; }
    timeout 120 "$DEBUGFS" -R "cat /var/lib/dpkg/status" "$IMAGE?offset=$((start * 512))" > "$T/status" 2>/dev/null
    [ -s "$T/status" ] || { fail "could not read the image's dpkg status"; exit 1; }
fi
# installed: "package:arch version" (arch-independent packages by name alone)
awk '/^Package: /{p=$2} /^Architecture: /{a=$2} /^Version: /{v=$2} /^Status: /{s=($4 == "installed")}
     /^$/{ if (s && p != "") print (a == "all" ? p : p ":" a), v; p = ""; s = 0 }
     END { if (s && p != "") print (a == "all" ? p : p ":" a), v }' "$T/status" > "$T/installed"
[ -s "$T/installed" ] || { fail "no installed packages in the status"; exit 1; }
n=0
for d in "$DEBS"/*.deb; do
    p=$(dpkg-deb -f "$d" Package); a=$(dpkg-deb -f "$d" Architecture); v=$(dpkg-deb -f "$d" Version)
    [ "$a" = all ] || p="$p:$a"
    have=$(awk -v p="$p" '$1 == p { print $2; exit }' "$T/installed")
    [ -n "$have" ] || continue   # not in the image: the apt repository's alone
    n=$((n + 1))
    if dpkg --compare-versions "$have" ge "$v"; then pass "$p $have (ours: $v)"
    else fail "$p is $have in the image, ours is $v (apt would upgrade it right after install)"; fi
done
[ "$n" -gt 0 ] || fail "none of the packages in $DEBS is in the image"
echo
if [ "$RC" = 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit "$RC"
