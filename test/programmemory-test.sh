#!/bin/sh
# A Direct3D 9Ex system memory texture or surface made on the program's own memory (its address in
# place of a shared handle) is that memory, as on Windows (dxvk/patches/0021). DXVK copied it once
# and kept a copy of its own: WPF, which reads a D3DImage's surface into its bitmap this way, never
# got a pixel, and the D3DImage stayed empty (ledger i1803). test/programmemory-probe.cpp, for
# textures and surfaces in four formats:
#   - LockRect gives the program's address;
#   - GetRenderTargetData (and GetFrontBufferData) have written there when they return: the program
#     has no lock to wait with;
#   - GetFrontBufferData writes the window's part only: what the program has around it stays;
#   - UpdateSurface and UpdateTexture take what the program wrote there without a lock;
#   - nothing outside is written, and nothing after the program freed it;
#   - without an address the surface is an ordinary, zeroed one.
# Rows that are not a multiple of 4 bytes (r5g6b5 of odd width) are still copied once: ours are padded.
#
#   test/programmemory-test.sh [DXVK_DIR]     (default: the staged payload; its x64 and x32)
#   WINE=<a current wine-sg>; SG_KM_HW_ICD=<icd json> picks the hardware driver.
#
# Host test: wine-sg, Xvfb, mingw-w64 g++, Mesa's lavapipe (and a hardware driver if any).
# Mutants (DXVK source, src/d3d9): SG_MUTANT_D3D9_PROGRAM_MEMORY_COPIED (d3d9_common_texture.cpp),
# SG_MUTANT_D3D9_PROGRAM_MEMORY_NO_WAIT and SG_MUTANT_D3D9_PROGRAM_MEMORY_WHOLE (d3d9_device.cpp) each fail it.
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
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-programmemory.XXXXXX"); XP=
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINESERVER XDG_RUNTIME_DIR="$T/run" \
       WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d;dxgi,d3d11,d3d10core,d3d9=n"
mkdir -p "$HOME" "$T/run"; chmod 700 "$T/run"
trap '"$WINESERVER" -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
for a in x86_64 i686; do
    $a-w64-mingw32-g++ -O2 -static -w -o "$T/programmemory-$a.exe" "$HERE/test/programmemory-probe.cpp" \
        -ld3d11 -ld3d9 -ldxgi -luuid || { echo "FAIL  probe did not build ($a)"; exit 1; }
done
Xvfb -displayfd 3 -screen 0 800x600x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & XP=$!
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
DISPLAY=":$(cat "$T/display")"; export DISPLAY WAYLAND_DISPLAY=sg-test-no-wayland
timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1; "$WINESERVER" -w
cp "$DXVK"/x64/*.dll "$WINEPREFIX/drive_c/windows/system32/"
cp "$DXVK"/x32/*.dll "$WINEPREFIX/drive_c/windows/syswow64/"
cp "$T"/programmemory-*.exe "$WINEPREFIX/drive_c/"

fail=0
run() {   # run NAME ICD_JSON ARCH
    (cd "$WINEPREFIX/drive_c" && VK_ICD_FILENAMES="$2" VK_DRIVER_FILES="$2" DXVK_LOG_LEVEL=none timeout -s KILL 300 \
        "$WINE" "C:\\programmemory-$3.exe" 2>/dev/null | tr -d '\r') > "$T/out"
    "$WINESERVER" -k 2>/dev/null; "$WINESERVER" -w
    if grep -q '^FAIL device' "$T/out"; then echo "SKIP  $1: DXVK made no device"; return; fi
    while read -r want name; do
        ok=$(grep -c "$name=1" "$T/out"); bad=$(grep -c "$name=0" "$T/out")
        if [ "$bad" = 0 ] && [ "$ok" = "$want" ]; then echo "PASS  $1: $name ($ok)"
        else echo "FAIL  $1: $name ($bad wrong, $ok right of $want)"; fail=1; grep "$name=0" "$T/out" | head -3 | sed 's/^/INFO    /'; fi
    done <<LIST
8 lock
8 readback
8 upload
8 bounds
2 front buffer
2 around it
2 past the end
1 no address
LIST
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
