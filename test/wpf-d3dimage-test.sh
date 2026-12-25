#!/bin/sh
# WPF's D3DImage shows what Direct3D 9 and 11 drew, under our DXVK and Wine Mono. It stayed empty
# (ledger i1803): without a hardware device WPF reads the surface into its own bitmap, through a system
# memory texture on that bitmap's memory, which DXVK did not write (dxvk/patches/0021); and a Direct3D 11
# picture was wiped when Direct3D 9 opened it (0020). test/wpf-d3dimage-probe.cs draws three frames:
#   - the surface has each frame's colour;
#   - so has what WPF draws (RenderTargetBitmap; whether the window shows it at once is Wine's part).
#
#   test/wpf-d3dimage-test.sh [DXVK_DIR]     (default: the staged payload)
#   WINE=<a current wine-sg>; SG_MONO_DIR= a directory with wine-mono-*, default make mono-deb's, else
#   the installed one.
#
# Host test: wine-sg, Xvfb, mingw-w64 g++, Mesa's lavapipe.
# Mutants: DXVK's SG_MUTANT_D3D9_PROGRAM_MEMORY_COPIED and SG_MUTANT_D3D9_OPEN_CLEARS each fail it.
# SPDX-License-Identifier: AGPL-3.0-or-later
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
DXVK=${1:-$HERE/build/d3d-payload/dxvk}
WINE=${WINE:-/opt/wine-sg/bin/wine}
WINESERVER=${WINESERVER:-$(dirname "$WINE")/wineserver}
LVP=/usr/share/vulkan/icd.d/lvp_icd.json
MONO=
for d in ${SG_MONO_DIR:+"$SG_MONO_DIR"} "$HERE/build/mono-deb-root/usr/share/wine/mono" /usr/share/wine/mono; do
    [ -n "$MONO" ] || MONO=$(find "$d" -maxdepth 1 -name 'wine-mono-*' 2>/dev/null | head -1)
done
for t in Xvfb x86_64-w64-mingw32-g++; do command -v "$t" >/dev/null || { echo "SKIP: $t missing"; exit 77; }; done
[ -x "$WINE" ] || { echo "SKIP: no wine at $WINE"; exit 77; }
[ -f "$DXVK/x64/d3d9.dll" ] || { echo "SKIP: no DXVK at $DXVK (make d3d)"; exit 77; }
[ -f "$LVP" ] || { echo "SKIP: no lavapipe ($LVP; mesa-vulkan-drivers)"; exit 77; }
[ -n "$MONO" ] || { echo "SKIP: no Wine Mono (make mono-deb)"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/var/tmp}/sg-wpfd3dimage.XXXXXX"); XP=
export HOME="$T/home" WINEPREFIX="$T/prefix" WINEDEBUG=-all WINESERVER XDG_RUNTIME_DIR="$T/run" DXVK_LOG_LEVEL=none \
       VK_ICD_FILENAMES="$LVP" VK_DRIVER_FILES="$LVP" WINEDLLOVERRIDES="mshtml=;winemenubuilder.exe=d;dxgi,d3d11,d3d10core,d3d9=n"
mkdir -p "$HOME" "$T/run"; chmod 700 "$T/run"
trap '"$WINESERVER" -k 2>/dev/null; [ -n "$XP" ] && kill "$XP" 2>/dev/null; rm -rf "$T"' EXIT INT TERM
Xvfb -displayfd 3 -screen 0 800x600x24 -nolisten tcp 3>"$T/display" >/dev/null 2>&1 & XP=$!
i=0; while [ ! -s "$T/display" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
DISPLAY=":$(cat "$T/display")"; export DISPLAY WAYLAND_DISPLAY=sg-test-no-wayland
timeout -s KILL 300 "$WINE" wineboot -i >/dev/null 2>&1; "$WINESERVER" -w
C="$WINEPREFIX/drive_c"; cp "$DXVK"/x64/*.dll "$C/windows/system32/"
w() { "$WINE" winepath -w "$1" 2>/dev/null | tr -d '\r'; }
"$WINE" reg add 'HKCU\Software\Wine\Mono' /v RuntimePath /d "$(w "$MONO")" /f >/dev/null 2>&1
x86_64-w64-mingw32-g++ -O2 -static -shared -w -o "$C/feed.dll" "$HERE/test/wpf-d3dimage-feed.cpp" -ld3d11 -ld3d9 -ldxgi -luuid \
    || { echo "FAIL  feed.dll did not build"; exit 1; }
cp "$HERE/test/wpf-d3dimage-probe.cs" "$C/probe.cs"
refs=
for a in PresentationFramework PresentationCore WindowsBase System.Xaml; do
    refs="$refs -r:$(w "$(find "$MONO/lib/mono/gac/$a" -name "$a.dll" | head -1)")"
done
# shellcheck disable=SC2086  # one word per reference
(cd "$C" && timeout -s KILL 300 "$WINE" "$(w "$MONO/lib/mono/4.5/mcs.exe")" $refs -out:probe.exe probe.cs >"$T/mcs.out" 2>&1)
[ -f "$C/probe.exe" ] || { echo "FAIL  the probe did not compile: $(cat "$T/mcs.out")"; exit 1; }
fail=0
for mode in nine eleven; do
    case $mode in nine) what="a Direct3D 9 surface" ;; *) what="a Direct3D 11 texture through Direct3D 9" ;; esac
    rm -f "$C/wpf.txt"; (cd "$C" && timeout -s KILL 120 "$WINE" probe.exe $mode >/dev/null 2>&1)
    n=0
    for colour in "orange ffff8000" "blue ff0080ff" "green ff00(c0|bf)40"; do
        for part in "surface:the surface has" "wpf reads:WPF draws"; do
            if tr -d '\r' < "$C/wpf.txt" | grep -qE "^frame $n ${part%%:*} ${colour#* }"; then echo "PASS  $what: ${part#*:} frame $n (${colour%% *})"
            else echo "FAIL  $what: ${part#*:} frame $n (${colour%% *}): $(grep "^frame $n ${part%%:*}" "$C/wpf.txt" | tr -d '\r')"; fail=1; fi
        done
        n=$((n + 1))
    done
done
[ $fail = 0 ] && { echo "RESULT: PASS"; exit 0; }
echo "RESULT: FAIL"; exit 1
