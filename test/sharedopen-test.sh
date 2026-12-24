#!/bin/sh
# A shared texture keeps its contents when another device opens it by its handle, as on Windows
# (dxvk/patches/0020). Direct3D 9Ex cleared every shared texture it opened, for its maker too: a
# program that drew once with Direct3D 11 and showed it through Direct3D 9 (WPF's D3DImage) showed
# nothing. test/sharedopen-probe.cpp, for textures (render target, plain, mipmapped), render targets
# and offscreen surfaces in six formats, made by Direct3D 9Ex and 11, opened by Direct3D 9Ex, 10, 11:
#   - the opener reads what the maker drew, and so does the maker afterwards;
#   - after the opener fills a corner, the rest is still there;
#   - a newly made texture, shared or not, still starts out zero.
#     (Drivers hand out zeroed memory for shared ones, so this cannot tell a missing clear there;
#     sharedflush-test's d3d9created check with SG_MUTANT_D3D9_SHARED_INIT_UNSYNCED shows the clear runs.)
# "n/a": the combination does not exist (Direct3D 11 does not open Direct3D 9's r5g6b5).
#
#   test/sharedopen-test.sh [DXVK_DIR]     (default: the staged payload; its x64 and x32)
#   WINE=<a current wine-sg>; SG_KM_HW_ICD=<icd json> picks the hardware driver.
#
# Host test: wine-sg, Xvfb, mingw-w64 g++, Mesa's lavapipe (and a hardware driver if any).
# Mutant (DXVK source, src/d3d9/d3d9_initializer.cpp): SG_MUTANT_D3D9_OPEN_CLEARS fails it.
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
DXVK=${1:-$HERE/build/d3d-payload/dxvk}
WINE=${WINE:-/opt/wine-sg/bin/wine}
WINESERVER=${WINESERVER:-$(dirname "$WINE")/wineserver}
ICDS=/usr/share/vulkan/icd.d
for t in Xvfb x86_64-w64-mingw32-g++ i686-w64-mingw32-g++; do command -v "$t" >/dev/null || { echo "SKIP: $t missing"; exit 77; }; done
[ -x "$WINE" ] || { echo "SKIP: no wine at $WINE"; exit 77; }
[ -f "$DXVK/x64/d3d9.dll" ] && [ -f "$DXVK/x32/d3d9.dll" ] || { echo "SKIP: no DXVK at $DXVK (make d3d)"; exit 77; }
[ -f "$ICDS/lvp_icd.json" ] || { echo "SKIP: no lavapipe ($ICDS/lvp_icd.json; mesa-vulkan-drivers)"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-sharedopen.XXXXXX"); XP=
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINESERVER XDG_RUNTIME_DIR="$T/run" \
       WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d;dxgi,d3d11,d3d10core,d3d9=n"
mkdir -p "$HOME" "$T/run"; chmod 700 "$T/run"
trap '"$WINESERVER" -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
for a in x86_64 i686; do
    $a-w64-mingw32-g++ -O2 -static -w -o "$T/sharedopen-$a.exe" "$HERE/test/sharedopen-probe.cpp" \
        -ld3d11 -ld3d9 -ldxgi -luuid || { echo "FAIL  probe did not build ($a)"; exit 1; }
done
Xvfb -displayfd 3 -screen 0 800x600x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & XP=$!
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
DISPLAY=":$(cat "$T/display")"; export DISPLAY WAYLAND_DISPLAY=sg-test-no-wayland
timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1; "$WINESERVER" -w
cp "$DXVK"/x64/*.dll "$WINEPREFIX/drive_c/windows/system32/"
cp "$DXVK"/x32/*.dll "$WINEPREFIX/drive_c/windows/syswow64/"
cp "$T"/sharedopen-*.exe "$WINEPREFIX/drive_c/"

fail=0
run() {   # run NAME ICD_JSON ARCH
    (cd "$WINEPREFIX/drive_c" && VK_ICD_FILENAMES="$2" VK_DRIVER_FILES="$2" DXVK_LOG_LEVEL=none timeout -s KILL 300 \
        "$WINE" "C:\\sharedopen-$3.exe" 2>/dev/null | tr -d '\r') > "$T/out"
    "$WINESERVER" -k 2>/dev/null; "$WINESERVER" -w
    if grep -q '^FAIL device' "$T/out"; then echo "SKIP  $1: DXVK made no device"; return; fi
    for g in "d3d9>d3d9" "d3d11>d3d9" "d3d9>d3d10" "d3d11>d3d10" "d3d9>d3d11" "d3d11>d3d11" "new"; do
        ok=$(grep -c "^$g .*=1" "$T/out"); bad=$(grep -c "^$g .*=0" "$T/out"); na=$(grep -c "^$g .*=n/a" "$T/out")
        # how many must have run: a combination that stops working is not a pass
        case $g in "d3d9>d3d9") want=30 ;; "d3d9>"*) want=25 ;; new) want=5 ;; *) want=18 ;; esac
        case $g in new) what="new textures start out zero" ;; *) what="$g: the contents stay" ;; esac
        if [ "$bad" = 0 ] && [ "$ok" -ge $want ]; then echo "PASS  $1: $what ($ok kinds, $na n/a)"
        else echo "FAIL  $1: $what ($bad of $((ok + bad)) wrong, $na n/a, $want expected)"; fail=1; grep "^$g .*=0" "$T/out" | head -3 | sed 's/^/INFO    /'; fi
    done
    grep -qx done=1 "$T/out" || { echo "FAIL  $1: the probe did not finish"; fail=1; }
}
hw=${SG_KM_HW_ICD:-}
if [ -z "$hw" ]; then
    for j in nvidia_icd.json radeon_icd.json intel_icd.json; do [ -f "$ICDS/$j" ] && { hw=$ICDS/$j; break; }; done
fi
run "lavapipe" "$ICDS/lvp_icd.json" x86_64
run "lavapipe, 32-bit" "$ICDS/lvp_icd.json" i686
if [ -n "$hw" ]; then run "hardware ($(basename "$hw" .json))" "$hw" x86_64; else echo "INFO  no hardware Vulkan driver: lavapipe only"; fi
[ $fail = 0 ] && { echo "RESULT: PASS"; exit 0; }
echo "RESULT: FAIL"; exit 1
