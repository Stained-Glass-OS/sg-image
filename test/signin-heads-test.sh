#!/bin/bash
# shellcheck disable=SC2015,SC2016  # pass/fail chains; commands run in the guest
# The sign-in screen on two monitors of different sizes (GitHub #52: a 1440p monitor beside a
# 1080p one showed no sign-in at all after the 2026-12-18 update -- only a box of the picture in
# the middle of the 1440p monitor; Enter, the password and Enter still signed in). In QEMU: one
# virtio-vga with two heads on QEMU's D-Bus display (SetUIInfo sets each head's size), 1920x1080
# and 2560x1440 -- Wine gives them different scales (100% and 125%).
#
# As Windows' LogonUI: the sign-in screen's window covers the main display exactly, every other
# display is covered by the picture, and once the curtain is lifted the sign-in (a white text
# box) is on the main display. Checked:
#   1. heads 1920x1080 + 2560x1440, the sign-in screen started on them;
#   2. the other order, 2560x1440 + 1920x1080 (the sign-in screen started again: its Wine has the
#      new X server's displays, not the record the last sign-in screen left -- wine-sg 8923);
#   3. after a session that arranged the displays otherwise (the 1080p one 360 px lower, the
#      1440p one its main display) and signed out: the sign-in screen's Wine has its own X
#      server's displays, not the record the session's Wine left (wine-sg 8923).
#
# Needs: KVM, a disk with Stained Glass installed and an account (SG_HEADS_DISK, used through a
# qcow2 overlay -- never changed; SG_HEADS_USER / SG_HEADS_PW). The packages under test:
# SG_HEADS_DEBS (installed in the overlay) and/or SG_HEADS_FILES "SRC=/guest/path ..." (single
# files over the installed ones: a dev build, a mutant's: sg-greeter64.exe built with
# -DSG_MUTANT_GREETER_BOOT_SPAN fails 1, 2 and 3, a win32u.so with SG_MUTANT_DISPLAY_SERVER_IGNORED
# fails 2). Never runs on qa4/qa5; its own VM, 4 GB, ssh SG_SSH_PORT (default 2399).
#   SG_HEADS_DISK=/path/disk.qcow2 test/signin-heads-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BUILD=${SG_BUILD:-$HERE/build}
KEY="$BUILD/ssh/id_ed25519"
PORT=${SG_SSH_PORT:-2399}
W=${SG_HEADS_WORK:-/var/tmp/sg-signin-heads-test}
DISK=${SG_HEADS_DISK:-}
U=${SG_HEADS_USER:-alice}
PW=${SG_HEADS_PW:-Pw-12345}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${SG_HEADS_VARS:-${OVMF_CODE/CODE/VARS}}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ -f "$KEY" ] || { echo "SKIP: no ssh key ($KEY)"; exit 77; }
[ -n "$DISK" ] && [ -f "$DISK" ] || { echo "SKIP: no SG_HEADS_DISK"; exit 77; }
[ -e /dev/kvm ] || { echo "SKIP: no KVM"; exit 77; }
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
heads 1920x1080 2560x1440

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
# gx CMD: CMD on the sign-in screen's X server, as its account
g "cat > /root/gx.sh" <<'EOS'
X=$(ps -o args= -u sggreet | awk '$1 ~ /Xwayland$/ {print $2; exit}')
[ -n "$X" ] || exit 1
exec runuser -u sggreet -- env DISPLAY="$X" "$@"
EOS
g "cat > /root/g.sh" <<EOS
P=\$(pgrep -u $U -f "explorer.exe /desktop" | head -1)
ENV=\$(tr '\0' '\n' < /proc/\$P/environ | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|XAUTHORITY|HOME|USER|PATH|WINEPREFIX|WINEDEBUG)=' | tr '\n' ' ')
exec runuser -u $U -- env \$ENV "\$@"
EOS
g "systemctl reboot" >/dev/null 2>&1; nap 20
i=0; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh after the restart"; exit 1; }; nap 5; done
heads 1920x1080 2560x1440

ready() {   # the sign-in screen is up (since MARK, a journal cursor time)
    local i=0
    until g "journalctl -b -t sg-login --since '$1' --no-pager -o cat | grep -q 'greeter ready'" 2>/dev/null; do
        i=$((i + 1)); [ $i -lt 60 ] || return 1; nap 5; done
    nap 15
}
restart_greeter() { local t; t=$(g "date '+%Y-%m-%d %H:%M:%S'"); g "systemctl restart greetd"; ready "$t"; }
# check N: the sign-in screen's windows against its X server's outputs, then its form
check() {
    local n=$1 mons wins res ok=0
    mons=$(g "sh /root/gx.sh xrandr --listmonitors" | awk 'NR > 1 {print $3, $4}')
    wins=$(g "sh /root/gx.sh xwininfo -root -tree" | awk '/"sg-greeter64.exe"/ && !/Default IME/ {print ($2 == "\"Sign" ? "main" : "back"), $(NF-1)}')
    echo "$n: outputs: $(echo "$mons" | tr '\n' ';') greeter windows: $(echo "$wins" | tr '\n' ';')"
    # each output covered exactly by one greeter window, the main one by "Sign in"; print the head of the main one
    res=$(python3 - "$mons" "$wins" <<'PY'
import re, sys
mons = {}
for line in sys.argv[1].splitlines():
    geo, name = line.split()
    m = re.fullmatch(r'(\d+)/\d+x(\d+)/\d+\+(-?\d+)\+(-?\d+)', geo)
    mons[name] = (int(m[1]), int(m[2]), int(m[3]), int(m[4]))
wins = []
for line in sys.argv[2].splitlines():
    kind, geo = line.split()
    m = re.fullmatch(r'(\d+)x(\d+)\+(-?\d+)\+(-?\d+)', geo)
    if m and int(m[1]) >= 64 and int(m[2]) >= 64:
        wins.append((kind, (int(m[1]), int(m[2]), int(m[3]), int(m[4]))))
main = [n for n, r in mons.items() if ('main', r) in wins]
covered = [n for n, r in mons.items() if any(r == w for _, w in wins)]
if len(main) != 1 or len(covered) != len(mons) or len(wins) != len(mons):
    print('BAD main=%s covered=%s' % (main, covered)); sys.exit(1)
print(main[0])
PY
) || ok=1
    if [ "$ok" = 0 ]; then pass "$n: the sign-in screen covers $res exactly and each other display has the picture"
    else fail "$n: the sign-in screen's windows do not match the displays ($res)"; return; fi
    q key ret; nap 4
    shot "s$n"
    local head=0; [ "$res" = Virtual-2 ] && head=1
    python3 - "$W/s$n-head$head.png" <<'PY' && pass "$n: after a key, the sign-in (a text box) is on the main display ($res)" \
        || fail "$n: no sign-in text box on the main display ($res): s$n-head$head.png"
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert('RGB'); w, h = im.size; px = im.load()
best = 0
for y in range(h * 3 // 10, h * 7 // 10, 2):
    run = 0
    for x in range(w // 4, w * 3 // 4):
        r, g, b = px[x, y]
        run = run + 1 if min(r, g, b) > 225 else 0
        best = max(best, run)
print('longest white run', best)
sys.exit(0 if best >= 150 else 1)
PY
}

ready "$(g "date -d '-10 min' '+%Y-%m-%d %H:%M:%S'")" || { echo "FAIL  no sign-in screen"; exit 1; }
# ---- 1. 1920x1080 + 2560x1440 -------------------------------------------------------------------------
check 1
# ---- 2. the other order -------------------------------------------------------------------------------
heads 2560x1440 1920x1080; nap 3
restart_greeter || fail "2: no sign-in screen"
check 2
# ---- 3. after a session that arranged them otherwise ---------------------------------------------------
heads 1920x1080 2560x1440; nap 3
restart_greeter || fail "3: no sign-in screen"
q key ret; nap 3; q type "$U"; q key ret; nap 6; q type "$PW"; q key ret
i=0; until g "pgrep -u $U -f 'explorer.exe /desktop' >/dev/null"; do
    i=$((i + 1)); [ $i -lt 60 ] || { fail "3: no desktop after signing in"; break; }; nap 5; done
nap 25
g "sh /root/g.sh sg-settingsctl display layout Virtual-1 0 360 Virtual-2 1920 0 >/dev/null; sh /root/g.sh sg-settingsctl display primary Virtual-2 >/dev/null"
nap 10
t=$(g "date '+%Y-%m-%d %H:%M:%S'")
g "loginctl terminate-user $U"
ready "$t" || fail "3: no sign-in screen after signing out"
check 3

g "journalctl -b --no-pager" > "$W/journal.log" 2>&1
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
