#!/bin/bash
# speech-model/from-repo.sh against a stand-in for our apt repository (a
# file:// URL) and a small package: the published file is staged byte for byte
# with its source id, from the cache when it is there; a file that is not the
# pinned one, and a package with another file in it, are refused.
#   test/speech-model-deb-test.sh [--mutants]
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
if [[ "${1:-}" == --mutants ]]; then
    rc=0
    for m in SG_MUTANT_SPEECH_DEB_UNCHECKED SG_MUTANT_SPEECH_FILES_UNCHECKED; do
        if env "$m=1" bash "$0" >/dev/null 2>&1; then echo "MUTANT $m: gate PASSED (should fail)"; rc=1
        else echo "MUTANT $m: gate failed, as it must"; fi
    done
    exit $rc
fi
W=$(mktemp -d /var/tmp/sg-speech-deb-test.XXXXXX); trap 'rm -rf "$W"' EXIT
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
D=$W/root/usr/share/stained-glass-speech/m1; mkdir -p "$D" "$W/root/DEBIAN" "$W/live" "$W/s/speech"
printf 'one' > "$D/a.bin"; printf 'two!' > "$D/b.bin"
printf 'Package: sg-speech-model-parakeet\nVersion: 1\nArchitecture: all\nMaintainer: x <x@example.org>\nDescription: x\n' > "$W/root/DEBIAN/control"
F=sg-speech-model-parakeet_1_all.deb
dpkg-deb --root-owner-group -Zgzip --build "$W/root" "$W/live/$F" >/dev/null; echo 0123src > "$W/live/$F.src"
define() { # SHA of b.bin
    cat > "$W/s/speech/sgspeech.py" <<EOF
MODEL_NAME = "m1"
FILES = [("a.bin", 3, "$(printf one | sha256sum | cut -d' ' -f1)"), ("b.bin", 4, "$1")]
PACKAGE_NAME = "sg-speech-model-parakeet"
PACKAGE_FILE = "$F"
PACKAGE_URL = "file://$W/live/$F"
PACKAGE_SHA256 = "$SUM"
EOF
}
SUM=$(sha256sum < "$W/live/$F" | cut -d' ' -f1); B=$(printf 'two!' | sha256sum | cut -d' ' -f1); define "$B"
run() { rm -rf "$W/out"; bash "$HERE/speech-model/from-repo.sh" "$W/s" "$W/cache" "$W/out" > "$W/log" 2>&1; }
run && cmp -s "$W/out/$F" "$W/live/$F" && grep -qx 'sg-speech-model-parakeet 0123src' "$W/out/SOURCES" \
    && pass "not cached: the published file, byte for byte, with its source id" || fail "not cached: $(tail -n2 "$W/log")"
mv "$W/live" "$W/gone"
run && cmp -s "$W/out/$F" "$W/gone/$F" && grep -qx 'sg-speech-model-parakeet 0123src' "$W/out/SOURCES" \
    && pass "cached: staged without the repository" || fail "cached: $(tail -n2 "$W/log")"
rm -rf "$W/cache"; run && fail "nothing cached and no repository, yet it went on" || pass "nothing cached and no repository: it fails"
# another package that is as good as this one, with the same model files: only its SHA-256 tells (a damaged file
# would do for some dpkg-deb versions alone: 1.23 refuses one of odd size)
mv "$W/gone" "$W/live"; cp "$W/live/$F" "$W/keep"; rm -rf "$W/cache"
echo 'Homepage: https://example.org/' >> "$W/root/DEBIAN/control"
dpkg-deb --root-owner-group -Zgzip --build "$W/root" "$W/live/$F" >/dev/null
run && fail "a file that is not the pinned one was staged" || pass "a file that is not the pinned one is refused"
cp "$W/keep" "$W/live/$F"; rm -rf "$W/cache"; define "$(printf 'two?' | sha256sum | cut -d' ' -f1)"
run && fail "a package with another b.bin was staged" || pass "a file in it that is not sgspeech.FILES' is refused"
[[ $RC == 0 ]] && echo "speech-model-deb-test: PASS" || echo "speech-model-deb-test: FAIL"
exit $RC
