#!/bin/sh
# Every call on Direct3D 11's immediate context holds its lock when ID3D11Multithread protection is on.
# SwapDeviceContextState did not (dxvk/patches/0022): with another thread drawing, the program crashed
# (ledger i1794, Paint.NET: Direct2D swaps states). test/contextlock-probe.cpp:
#   - one thread holds the context with Enter, another makes a call: it waits until Leave, for the swap
#     and 23 other calls;
#   - without protection the swap waits for nobody;
#   - one thread swaps states for 5 seconds while another draws under the lock: no crash, and what it
#     bound is still bound.
#
#   test/contextlock-test.sh [DXVK_DIR]     (default: the staged payload; its x64 and x32)
#   WINE=<a current wine-sg>; SG_KM_HW_ICD=<icd json> picks the hardware driver.
#
# Host test: wine-sg, Xvfb, mingw-w64 g++, Mesa's lavapipe (and a hardware driver if any).
# Mutant (DXVK source, src/d3d11/d3d11_context_imm.cpp): SG_MUTANT_SWAP_STATE_UNLOCKED fails it.
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
DXVK=${1:-$HERE/build/d3d-payload/dxvk}
WINE=${WINE:-/opt/wine-sg/bin/wine}
WINESERVER=${WINESERVER:-$(dirname "$WINE")/wineserver}
ICDS=/usr/share/vulkan/icd.d
for t in Xvfb x86_64-w64-mingw32-g++ i686-w64-mingw32-g++; do command -v "$t" >/dev/null || { echo "SKIP: $t missing"; exit 77; }; done
[ -x "$WINE" ] || { echo "SKIP: no wine at $WINE"; exit 77; }
[ -f "$DXVK/x64/d3d11.dll" ] && [ -f "$DXVK/x32/d3d11.dll" ] || { echo "SKIP: no DXVK at $DXVK (make d3d)"; exit 77; }
[ -f "$ICDS/lvp_icd.json" ] || { echo "SKIP: no lavapipe ($ICDS/lvp_icd.json; mesa-vulkan-drivers)"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-contextlock.XXXXXX"); XP=
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINESERVER XDG_RUNTIME_DIR="$T/run" \
       WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d;dxgi,d3d11,d3d10core,d3d9=n"
mkdir -p "$HOME" "$T/run"; chmod 700 "$T/run"
trap '"$WINESERVER" -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
for a in x86_64 i686; do
    $a-w64-mingw32-g++ -O2 -static -w -o "$T/contextlock-$a.exe" "$HERE/test/contextlock-probe.cpp" \
        -ld3d11 -ldxgi -luuid || { echo "FAIL  probe did not build ($a)"; exit 1; }
done
Xvfb -displayfd 3 -screen 0 800x600x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & XP=$!
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
DISPLAY=":$(cat "$T/display")"; export DISPLAY WAYLAND_DISPLAY=sg-test-no-wayland
timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1; "$WINESERVER" -w
cp "$DXVK"/x64/*.dll "$WINEPREFIX/drive_c/windows/system32/"
cp "$DXVK"/x32/*.dll "$WINEPREFIX/drive_c/windows/syswow64/"
cp "$T"/contextlock-*.exe "$WINEPREFIX/drive_c/"

fail=0
run() {   # run NAME ICD_JSON ARCH
    (cd "$WINEPREFIX/drive_c" && VK_ICD_FILENAMES="$2" VK_DRIVER_FILES="$2" DXVK_LOG_LEVEL=none timeout -s KILL 300 \
        "$WINE" "C:\\contextlock-$3.exe" 2>/dev/null | tr -d '\r') > "$T/out"
    "$WINESERVER" -k 2>/dev/null; "$WINESERVER" -w
    if grep -q '^FAIL device' "$T/out"; then echo "SKIP  $1: DXVK made no device"; return; fi
    n=$(grep -c '^waits .*=' "$T/out")
    if [ "$n" = 24 ] && ! grep -q '^waits .*=0' "$T/out"; then echo "PASS  $1: 24 calls wait while another thread holds the context"
    else echo "FAIL  $1: of $n calls (24 expected) these do not wait: $(sed -n 's/^waits \(.*\)=0.*/\1/p' "$T/out" | tr '\n' ' ')"; fail=1; fi
    if grep -qx 'free SwapDeviceContextState=1' "$T/out"; then echo "PASS  $1: without protection the swap does not wait"
    else echo "FAIL  $1: without protection the swap waits"; fail=1; fi
    if grep -q '^stress=1' "$T/out"; then echo "PASS  $1: swapping in one thread, drawing in another: $(sed -n 's/^stress=1 //p' "$T/out")"
    else echo "FAIL  $1: swapping in one thread, drawing in another: $(sed -n 's/^stress=0 //p' "$T/out")"; fail=1; fi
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
