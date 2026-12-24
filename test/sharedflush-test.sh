#!/bin/sh
# A Direct3D 11 texture shared without a keyed mutex shows another device what was written before
# the writer's Flush (dxvk/patches/0017). Sigil's preview (Qt WebEngine hands its frames to Qt Quick
# this way) was black, or one change behind. test/sharedflush-probe.cpp queues slow work, writes the
# shared texture, calls Flush and reads it through a second device at once:
#   - every way of writing (clear, draw, copy, update, resolve, compute, ClearView, command lists,
#     a target that stays bound over submissions, an image opened from the other device, Direct3D 10),
#     both kinds of handle, another process as the reader, Flush1: no stale read;
#   - a texture drawn by a second device right after its creation keeps that drawing (0018;
#     created by Direct3D 9Ex: 0019);
#   - an event query instead of a Flush (Direct3D 9Ex's documented way, and Direct3D 11): once it
#     says the GPU is done, a clear of the shared texture is too; and a D3D11 fence;
#   - a Flush with shared textures that were not written returns while the GPU still works;
#   - two devices flushing at once, and a Flush on a queue that waits for a fence nobody has
#     signaled yet, do not hang; nor does creating shared textures on such a queue, and creating an
#     ordinary texture waits for nothing.
#
#   test/sharedflush-test.sh [DXVK_DIR]     (default: the staged payload; its x64 and x32)
#   WINE=<a current wine-sg>; SG_KM_HW_ICD=<icd json> picks the hardware driver.
#
# Host test: wine-sg, Xvfb, mingw-w64 g++, Mesa's lavapipe (and a hardware driver if any).
# Mutants (DXVK source, src/d3d11): SG_MUTANT_FLUSH_LEAVES_SHARED_WRITES,
# SG_MUTANT_COMMAND_LIST_WRITES_UNTRACKED, SG_MUTANT_FLUSH_WAITS_BEHIND_FENCE,
# SG_MUTANT_SHARED_INIT_UNSYNCED, SG_MUTANT_CREATE_WAITS_BEHIND_FENCE,
# SG_MUTANT_D3D9_SHARED_INIT_UNSYNCED (src/d3d9) and SG_MUTANT_EVENT_BEFORE_SHARED_CLEAR (src/dxvk) each fail it.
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
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-sharedflush.XXXXXX"); XP=
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINESERVER XDG_RUNTIME_DIR="$T/run" \
       WINEDLLOVERRIDES="mscoree,mshtml=;winemenubuilder.exe=d;dxgi,d3d11,d3d10core,d3d9=n"
mkdir -p "$HOME" "$T/run"; chmod 700 "$T/run"
trap '"$WINESERVER" -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
for a in x86_64 i686; do
    $a-w64-mingw32-g++ -O2 -static -w -o "$T/sharedflush-$a.exe" "$HERE/test/sharedflush-probe.cpp" \
        -ld3d11 -ld3d9 -ldxgi -luuid -ld3dcompiler_47 || { echo "FAIL  probe did not build ($a)"; exit 1; }
done
Xvfb -displayfd 3 -screen 0 800x600x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & XP=$!
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
export DISPLAY=":$(cat "$T/display")" WAYLAND_DISPLAY=sg-test-no-wayland
timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1; "$WINESERVER" -w
cp "$DXVK"/x64/*.dll "$WINEPREFIX/drive_c/windows/system32/"
cp "$DXVK"/x32/*.dll "$WINEPREFIX/drive_c/windows/syswow64/"
cp "$T"/sharedflush-*.exe "$WINEPREFIX/drive_c/"

fail=0
run() {   # run NAME ICD_JSON ARCH
    out=$(cd "$WINEPREFIX/drive_c" && VK_ICD_FILENAMES="$2" VK_DRIVER_FILES="$2" DXVK_LOG_LEVEL=none timeout -s KILL 300 \
          "$WINE" "C:\\sharedflush-$3.exe" 2>/dev/null | tr -d '\r')
    "$WINESERVER" -k 2>/dev/null; "$WINESERVER" -w
    case "$out" in *"FAIL device"*) echo "SKIP  $1: DXVK made no Direct3D 11 device"; return 77 ;; esac
    printf '%s\n' "$out" | grep INFO | sed "s/^INFO/INFO  $1:/"
    for k in clear draw copy copyregion update resolve compute clearuav clearview list nested stillbound keptbound \
             otherwork twoflushes flush1 kmthandle opened query querydraw created d3d10 d3d9 d3d9created fence process; do
        r=$(printf '%s\n' "$out" | sed -n "s/^$k=//p")
        case "$r" in
        0/*) echo "PASS  $1: $k: no stale read of ${r#*/}" ;;
        -1/*) [ $k = fence ] && echo "SKIP  $1: fence: the driver shares none" || { echo "FAIL  $1: $k: could not run"; fail=1; } ;;
        *) echo "FAIL  $1: $k: stale reads ${r:-(no result)}"; fail=1 ;;
        esac
    done
    for c in "nowait_unwritten:a Flush with shared textures not written waits for nothing" \
             "nowait_after:nor does one after the writes were finished" \
             "nowait_create:creating an ordinary texture waits for nothing" \
             "nowait_create9:nor does creating one in Direct3D 9Ex" \
             "both:two devices flushing at once do not hang" \
             "behind_fence:nor does a Flush behind a fence not signaled yet" \
             "create_behind_fence:nor does creating shared textures there"; do
        k=${c%%:*}
        if printf '%s\n' "$out" | grep -qx "$k=1"; then echo "PASS  $1: ${c#*:}"
        elif printf '%s\n' "$out" | grep -qx "$k=SKIP"; then echo "SKIP  $1: ${c#*:}"
        else echo "FAIL  $1: ${c#*:}"; fail=1; fi
    done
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
