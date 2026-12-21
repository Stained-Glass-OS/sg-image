#!/bin/bash
# shellcheck disable=SC2015,SC2016  # pass/fail chains; commands run in the guest
# The consent prompt on two monitors of different sizes (ledger i1671): every display shows the
# dimmed picture for as long as the prompt is up, as Windows' secure desktop does -- not only the
# display with the prompt on it. The prompt goes on the requesting window's display (wine-sg 8941,
# sg-session 351); the other display, with none of the prompt on it, kept the frame it had before
# the prompt, undimmed, for the prompt's whole life (sg-compositor sg99: wlroots scanned the
# picture's buffer out directly, its translucency ignored). In QEMU: one virtio-vga with two heads
# on QEMU's D-Bus display (SetUIInfo sets each head's size), 1920x1080 and 1280x1024; the heads
# are read with QMP screendump, which is what the display shows (a screen capture by a program
# would not do: wlroots stops direct scan-out while it captures).
# Checked:
#   1. the prompt is up: a white panel on one display;
#   2. both displays dimmed (the top of each, away from the prompt: 25-50% of its light before);
#   3. still both dimmed 8 s later;
#   4. answered (Enter: No), both displays as before.
#
# Needs: KVM, mingw-w64 (the requesting program), a disk with Stained Glass installed and an
# account (SG_HEADS_DISK, used through a qcow2 overlay -- never changed; SG_HEADS_USER /
# SG_HEADS_PW), wine-sg 10.0-1349 and sg-session 0.1.0-351 or newer on it or in SG_HEADS_DEBS
# (before them the prompt straddled both displays). The packages under test: SG_HEADS_DEBS
# (installed in the overlay) and/or SG_HEADS_FILES "SRC=/guest/path ..." (single files over the
# installed ones: an sg-compositor built with -DSG_MUTANT_BACKDROP_SCANOUT fails 2 and 3 on the
# display without the prompt). Never runs on qa4/qa5; its own VM, 4 GB, ssh SG_SSH_PORT (2397).
#   SG_HEADS_DISK=/path/disk.qcow2 test/consent-dim-heads-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BUILD=${SG_BUILD:-$HERE/build}
KEY="$BUILD/ssh/id_ed25519"
PORT=${SG_SSH_PORT:-2397}
W=${SG_HEADS_WORK:-/var/tmp/sg-consent-dim-heads-test}
DISK=${SG_HEADS_DISK:-}
U=${SG_HEADS_USER:-alice}
PW=${SG_HEADS_PW:-Pw-12345}
MINGW=${MINGW64:-x86_64-w64-mingw32-gcc}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${SG_HEADS_VARS:-${OVMF_CODE/CODE/VARS}}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ -f "$KEY" ] || { echo "SKIP: no ssh key ($KEY)"; exit 77; }
[ -n "$DISK" ] && [ -f "$DISK" ] || { echo "SKIP: no SG_HEADS_DISK"; exit 77; }
[ -e /dev/kvm ] || { echo "SKIP: no KVM"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw-w64"; exit 77; }
python3 -c 'import PIL' 2>/dev/null || { echo "SKIP: no python3-pil"; exit 77; }
mkdir -p "$W"
QPID='' DPID=''
stop() { [ -n "$QPID" ] && kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; QPID=
         [ -n "$DPID" ] && kill "$DPID" 2>/dev/null; DPID=; }
trap 'stop; rm -f "$W/overlay.qcow2" "$W/bus.sock"' EXIT; trap 'exit 1' INT TERM
SSHO=(-i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)
g() { timeout 120 ssh "${SSHO[@]}" -p "$PORT" root@127.0.0.1 "$@"; }
put() { timeout 120 scp -q "${SSHO[@]}" -P "$PORT" "$1" root@127.0.0.1:"$2"; }
nap() { python3 -c "import time; time.sleep($1)"; }
q() { python3 "$HERE/test/qmp.py" "$W/qmp.sock" "$@" >/dev/null; }
# heads W1xH1 W2xH2: each head's size
heads() { local i=0 g; for g in "$1" "$2"; do
    gdbus call --address "unix:path=$W/bus.sock" --dest org.qemu --object-path /org/qemu/Display1/Console_$i \
        --method org.qemu.Display1.Console.SetUIInfo 530 300 0 0 "${g%x*}" "${g#*x}" >/dev/null; i=$((i + 1)); done; }
shot() { python3 - "$W" "$1" "$HERE/test" <<'PY'
import sys
sys.path.insert(0, sys.argv[3])
from qmp import QMP
q = QMP(sys.argv[1] + '/qmp.sock')
for h in (0, 1):
    q.command('screendump', filename='%s/%s-head%d.png' % (sys.argv[1], sys.argv[2], h), format='png', device='video0', head=h)
q.close()
PY
}
# light HEAD BEFORE AFTER: the top eighth of the head (away from the prompt, which is centred on its
# display), mean luminance AFTER / BEFORE
light() { python3 - "$W/$2-head$1.png" "$W/$3-head$1.png" <<'PY'
import sys
from PIL import Image, ImageStat
a, b = (Image.open(p).convert('L') for p in sys.argv[1:3])
box = (0, 0, a.width, a.height // 8)
ma, mb = ImageStat.Stat(a.crop(box)).mean[0], ImageStat.Stat(b.crop(box)).mean[0]
print('%.2f' % (mb / ma if ma > 1 else 0))
PY
}
# panel SHOT: the head with the prompt's white panel in its middle (a long run of white), or none
panel() { python3 - "$W" "$1" <<'PY'
import sys
from PIL import Image
for h in (0, 1):
    im = Image.open('%s/%s-head%d.png' % (sys.argv[1], sys.argv[2], h)).convert('RGB'); w, ht = im.size; px = im.load()
    best = 0
    for y in range(ht * 3 // 10, ht * 7 // 10, 2):
        run = 0
        for x in range(w // 8, w * 7 // 8):
            r, g, b = px[x, y]
            run = run + 1 if min(r, g, b) > 225 else 0
            best = max(best, run)
    if best >= 200:
        print(h); sys.exit(0)
print('none')
PY
}
between() { python3 -c "import sys; sys.exit(0 if $2 <= float('$1') <= $3 else 1)"; }

# ---- the requesting program: a window, then ShellExecute "runas" on regedit from it -------------
cat > "$W/runas.c" <<'EOC'
#include <windows.h>
#include <shellapi.h>
#include <stdlib.h>
static void pump(DWORD ms) { DWORD e = GetTickCount() + ms; MSG m;
    while ((LONG)(e - GetTickCount()) > 0) { while (PeekMessageW(&m, 0, 0, 0, PM_REMOVE)) { TranslateMessage(&m); DispatchMessageW(&m); } Sleep(20); } }
int main(int argc, char **argv) {
    WNDCLASSW wc = {0}; HWND w; SHELLEXECUTEINFOW sei = {sizeof(sei)};
    if (argc < 5) return 2;
    wc.lpfnWndProc = DefWindowProcW; wc.hInstance = GetModuleHandleW(0); wc.hbrBackground = GetStockObject(WHITE_BRUSH);
    wc.lpszClassName = L"ConsentDimRequester"; RegisterClassW(&wc);
    w = CreateWindowExW(0, L"ConsentDimRequester", L"requester", WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                        atoi(argv[1]), atoi(argv[2]), atoi(argv[3]), atoi(argv[4]), 0, 0, wc.hInstance, 0);
    SetForegroundWindow(w); pump(2000);
    sei.hwnd = w; sei.lpVerb = L"runas"; sei.lpFile = L"C:\\windows\\regedit.exe"; sei.nShow = SW_SHOWNORMAL;
    ShellExecuteExW(&sei);
    pump(30000);
    return 0; }
EOC
"$MINGW" -O2 -o "$W/runas.exe" "$W/runas.c" -mwindows -lshell32 2>"$W/mingw.log" || { echo "FAIL  the requester did not build (mingw.log)"; exit 1; }

# ---- the VM -------------------------------------------------------------------------------------
qemu-img create -q -f qcow2 -F "$(qemu-img info --output=json "$DISK" | python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])')" \
    -b "$(readlink -f "$DISK")" "$W/overlay.qcow2" || { echo "FAIL  overlay"; exit 1; }
cp "$OVMF_VARS" "$W/vars.fd"
rm -f "$W/bus.sock"
dbus-daemon --session --address="unix:path=$W/bus.sock" --nofork --nopidfile >/dev/null 2>&1 & DPID=$!
nap 1
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 4 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" -drive if=pflash,format=raw,unit=1,file="$W/vars.fd" \
    -drive if=none,id=d0,format=qcow2,file="$W/overlay.qcow2" -device virtio-blk-pci,drive=d0,bootindex=0 \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$PORT"-:22 -device virtio-net-pci,netdev=n0 \
    -device qemu-xhci -device usb-tablet -device virtio-vga,id=video0,max_outputs=2,edid=on,xres=1920,yres=1080 \
    -display dbus,addr="unix:path=$W/bus.sock",gl=off -audiodev none,id=snd0 \
    -smbios "type=11,value=io.systemd.credential.binary:ssh.authorized_keys.root=$(base64 -w0 < "$KEY.pub")" \
    -serial file:"$W/serial.log" -qmp unix:"$W/qmp.sock",server,nowait >"$W/qemu.log" 2>&1 &
QPID=$!
i=0; nap 15; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh"; exit 1; }; nap 5; done
heads 1920x1080 1280x1024

if [ -n "${SG_HEADS_DEBS:-}" ]; then
    for d in $SG_HEADS_DEBS; do put "$d" /root/; done
    # shellcheck disable=SC2086
    g "cd /root && DEBIAN_FRONTEND=noninteractive apt-get -y -q install $(for d in $SG_HEADS_DEBS; do printf './%s ' "$(basename "$d")"; done)" \
        > "$W/install.log" 2>&1 || { echo "FAIL  install (install.log)"; exit 1; }
fi
for f in ${SG_HEADS_FILES:-}; do
    put "${f%%=*}" /root/heads-file && g "install -m \$(stat -c %a '${f#*=}') /root/heads-file '${f#*=}'" \
        || { echo "FAIL  could not put $f"; exit 1; }
done
# g.sh CMD: CMD as the account, detached, with its desktop's environment (all of it: the
# elevation request goes through the session's own variables), less what is per process
g "cat > /root/g.sh" <<EOS
P=\$(pgrep -u $U -x explorer.exe | head -1)
ENV=\$(tr '\0' '\n' < /proc/\$P/environ | grep -v -e ' ' -e '^WINESERVERSOCKET=' -e '^WINEPRELOADRESERVE=' -e '^WINELOADERNOEXEC=' | tr '\n' ' ')
cd /tmp && exec setsid -f runuser -u $U -- env -i \$ENV "\$@" >/tmp/consent-dim-g.log 2>&1 </dev/null
EOS
g "systemctl reboot" >/dev/null 2>&1; nap 20
i=0; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh after the restart"; exit 1; }; nap 5; done
heads 1920x1080 1280x1024
i=0; until g "journalctl -b -t sg-login --no-pager -o cat | grep -q 'greeter ready'" 2>/dev/null; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no sign-in screen"; exit 1; }; nap 5; done
nap 15
q key ret; nap 3; q type "$U"; q key ret; nap 6; q type "$PW"; q key ret
i=0; until g "pgrep -u $U -x explorer.exe >/dev/null"; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no desktop after signing in"; exit 1; }; nap 5; done
nap 30

# ---- the prompt -----------------------------------------------------------------------------------
# (here: /tmp is emptied by the restart)
put "$W/runas.exe" /tmp/consent-dim-runas.exe && g "chmod 755 /tmp/consent-dim-runas.exe" || { echo "FAIL  could not put the requester"; exit 1; }
shot before
# the requesting window near the top left of the main display: the prompt goes on that display
g "sh /root/g.sh wine /tmp/consent-dim-runas.exe 200 300 500 300"
i=0; until g "pgrep -f '[s]g-consent64.exe /consent' >/dev/null"; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  1: no consent prompt"; exit 1; }; nap 1; done
nap 8
shot up
p=$(panel up)
[ "$p" != none ] && pass "1: the prompt is up, on head $p" || fail "1: no prompt panel on either display (up-head0/1.png)"
other=0; [ "$p" = 0 ] && other=1
for h in 0 1; do
    l=$(light "$h" before up); what="head $h"; [ "$h" = "$other" ] && what="head $h (no prompt on it)"
    between "$l" 0.25 0.5 && pass "2: $what dimmed ($l of its light)" || fail "2: $what not dimmed: $l of its light (up-head$h.png)"
done
nap 8
shot later
for h in 0 1; do
    l=$(light "$h" before later)
    between "$l" 0.25 0.5 && pass "3: head $h still dimmed 8 s later ($l)" || fail "3: head $h 8 s later: $l of its light (later-head$h.png)"
done
q key ret; nap 6
shot after
for h in 0 1; do
    l=$(light "$h" before after)
    between "$l" 0.85 1.15 && pass "4: answered, head $h as before ($l)" || fail "4: answered, head $h: $l of its light (after-head$h.png)"
done

g "journalctl -b --no-pager" > "$W/journal.log" 2>&1
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
