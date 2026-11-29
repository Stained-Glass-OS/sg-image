#!/bin/sh
# Run IN the guest as root (boot-test, install-test: ssh ... sh -s USER < test/profile-check.sh):
# USER's profile is one a person can use, as Windows gives every account one (i0708) --
#   - their home is their own folder (theirs, nothing for others), not the SYSTEM account's
#     /var/lib/stained-glass (the lab account's was: Firefox could not make its profile there);
#   - the usual folders, and a file saved to Documents and to the Desktop;
#   - Firefox starts and makes its profile in it (headless: a page drawn to a picture).
# Prints PASS/FAIL lines; exits 1 on a failure.
# SPDX-License-Identifier: AGPL-3.0-or-later
U=${1:?user}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
H=$(getent passwd "$U" | cut -d: -f6)
R=$(readlink -f "$H" 2>/dev/null)
if [ -n "$R" ] && [ -d "$R" ] && [ "$(stat -c %U "$R")" = "$U" ] && [ $(( 0$(stat -c %a "$R") & 07 )) = 0 ] \
   && [ "$R" != /var/lib/stained-glass ]; then
    pass "$U's home ($H) is their own folder, nothing for others ($(stat -c '%U %a' "$R"))"
else fail "$U's home: $H -> ${R:-none} ($(stat -c '%U:%G %a' "$R" 2>&1))"; fi
miss=
for d in Desktop Documents Downloads Music Pictures Videos; do [ -d "$H/$d" ] || miss="$miss $d"; done
[ -z "$miss" ] && pass "it has the usual folders" || fail "missing in $U's home:$miss"
# shellcheck disable=SC2016  # the inner shell's
if runuser -u "$U" -- env HOME="$H" sh -c 'echo saved > "$HOME/Documents/profile-check.txt" && echo saved > "$HOME/Desktop/profile-check.txt"' 2>/dev/null; then
    pass "$U saves a file to Documents and to the Desktop"
    rm -f "$H/Documents/profile-check.txt" "$H/Desktop/profile-check.txt"
else fail "$U cannot save to Documents or the Desktop"; fi
shot=/tmp/profile-check-$U.png; rm -f "$shot"
runuser -u "$U" -- env -i HOME="$H" USER="$U" LOGNAME="$U" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
    timeout 180 firefox-esr --headless --screenshot "$shot" about:blank > /tmp/profile-check-ff.log 2>&1
rc=$?
# (~/.mozilla before Firefox 147, ~/.config/mozilla since)
prof=$(find "$H/.mozilla/firefox" "$H/.config/mozilla/firefox" -maxdepth 1 -name '*.default*' 2>/dev/null | head -1)
if [ "$rc" = 0 ] && [ -s "$shot" ] && [ -n "$prof" ] && [ "$(stat -c %U "$prof")" = "$U" ]; then
    pass "Firefox starts as $U and makes its profile in their home ($prof)"
else fail "Firefox as $U: exit $rc, picture $( [ -s "$shot" ] && echo yes || echo no), profile '${prof:-none}': $(tail -3 /tmp/profile-check-ff.log | tr '\n' ' ')"; fi
rm -f "$shot"
exit $RC
