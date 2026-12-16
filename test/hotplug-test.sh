#!/bin/bash
# shellcheck disable=SC2015,SC2016  # pass/fail chains; commands run in the guest
# Displays that go away and come back (GitHub #49: after sleep, two monitors), in QEMU: one
# virtio-vga with two heads on QEMU's D-Bus display, a head unplugged and plugged in again with
# SetUIInfo (0x0 = unplugged), as a DisplayPort monitor leaves and returns on sleep.
#
#   1. Locked, the main display (head 1, right) unplugged 10 s and back: while still locked the
#      layout kept for the two displays is back (compositor), and the lock screen covers both
#      heads, not only the main one (the greeter on Wine's virtual screen); unlocked, the main
#      display is the same, each window is back on its display at its place -- the maximized one
#      maximized there -- and the main display's work area stops at its taskbar.
#   2. Locked, both heads off 15 s (the PC asleep) and back: the same.
#   3. A window maximized on the left display, that display unplugged: restored, it is on the
#      main display, not off every screen where the left one was.
#   4. Locked, the session changes its main display (as a dock or Settings does while the PC is
#      locked): a program on the lock screen has the lock screen's own X screen as its one monitor
#      (wine-sg 8920: its own display list), not the session's monitors, and the lock screen
#      still covers its whole screen.
#
# Needs: KVM, a disk with Stained Glass installed and an account (SG_HOTPLUG_DISK, used through
# a qcow2 overlay -- never changed; SG_HOTPLUG_USER / SG_HOTPLUG_PW), mingw (the window probe).
# The packages under test: SG_HOTPLUG_DEBS (installed in the overlay), and/or SG_HOTPLUG_FILES
# "SRC=/guest/path ..." (single files over the installed ones: a dev build, a mutant's).
# Mutants are such files (explorer.exe/win32u.so/sg-greeter64.exe built with SG_MUTANT_*), or
# SG_HOTPLUG_COMPOSITOR_ENV="SG_MUTANT_LAYOUT_NOT_RESTORED=1" (the compositor run with it).
# Never runs on qa4/qa5; its own VM, 4 GB, ssh SG_SSH_PORT (default 2398).
#   SG_HOTPLUG_DISK=/path/disk.qcow2 sh test/hotplug-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BUILD=${SG_BUILD:-$HERE/build}
KEY="$BUILD/ssh/id_ed25519"
PORT=${SG_SSH_PORT:-2398}
W=${SG_HOTPLUG_WORK:-/var/tmp/sg-hotplug-test}
DISK=${SG_HOTPLUG_DISK:-}
U=${SG_HOTPLUG_USER:-alice}
PW=${SG_HOTPLUG_PW:-Pw-12345}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${SG_HOTPLUG_VARS:-${OVMF_CODE/CODE/VARS}}
MINGW=${MINGW64:-x86_64-w64-mingw32-gcc}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ -f "$KEY" ] || { echo "SKIP: no ssh key ($KEY)"; exit 77; }
[ -n "$DISK" ] && [ -f "$DISK" ] || { echo "SKIP: no SG_HOTPLUG_DISK"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw"; exit 77; }
[ -e /dev/kvm ] || { echo "SKIP: no KVM"; exit 77; }
mkdir -p "$W"
QPID='' DPID=''
stop() { [ -n "$QPID" ] && kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; QPID=
         [ -n "$DPID" ] && kill "$DPID" 2>/dev/null; DPID=; }
trap 'stop; rm -f "$W/overlay.qcow2" "$W/bus.sock"' EXIT; trap 'exit 1' INT TERM
SSHO=(-i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)
g() { ssh "${SSHO[@]}" -p "$PORT" root@127.0.0.1 "$@"; }
put() { scp -q "${SSHO[@]}" -P "$PORT" "$1" root@127.0.0.1:"$2"; }
nap() { python3 -c "import time; time.sleep($1)"; }
q() { python3 "$HERE/test/qmp.py" "$W/qmp.sock" "$@" >/dev/null; }
# heads W1xH1 W2xH2: each head's size, 0x0 unplugged
heads() { local i=0 g; for g in "$1" "$2"; do
    gdbus call --address "unix:path=$W/bus.sock" --dest org.qemu --object-path /org/qemu/Display1/Console_$i \
        --method org.qemu.Display1.Console.SetUIInfo 530 300 0 0 "${g%x*}" "${g#*x}" >/dev/null; i=$((i + 1)); done; }
# shot NAME: both heads' screendumps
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
# dark FILE: the share of near-black pixels, in percent
dark() { python3 -c "
from PIL import Image
im = Image.open('$1').convert('L').resize((96, 54))
px = list(im.getdata()); print(sum(p < 12 for p in px) * 100 // len(px))"; }

# ---- the window probe ---------------------------------------------------------------------------
cat > "$W/winpos.c" <<'EOC'
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
/* winpos list | mons | move TITLE X Y W H | max TITLE | restore TITLE */
static const char *want; static HWND found;
static BOOL CALLBACK listcb( HWND h, LPARAM lp )
{
    char t[256], c[64]; RECT r; WINDOWPLACEMENT wp = { sizeof(wp) };
    if (!IsWindowVisible( h )) return TRUE;
    GetWindowTextA( h, t, sizeof(t) ); GetClassNameA( h, c, sizeof(c) );
    if (want) { if (strstr( t, want ) && !found) found = h; return TRUE; }
    if (strcmp( c, "Notepad" ) && strcmp( c, "Shell_TrayWnd" )) return TRUE;
    GetWindowRect( h, &r ); GetWindowPlacement( h, &wp );
    printf( "W %s|%ld %ld %ld %ld %u\n", strcmp( c, "Notepad" ) ? c : t, r.left, r.top, r.right - r.left, r.bottom - r.top,
            IsZoomed( h ) ? 3 : 1 );
    return TRUE;
}
static BOOL CALLBACK moncb( HMONITOR m, HDC dc, LPRECT rc, LPARAM lp )
{
    MONITORINFO mi = { sizeof(mi) };
    GetMonitorInfoA( m, &mi );
    printf( "M %ld %ld %ld %ld work %ld %ld %ld %ld%s\n", mi.rcMonitor.left, mi.rcMonitor.top, mi.rcMonitor.right,
            mi.rcMonitor.bottom, mi.rcWork.left, mi.rcWork.top, mi.rcWork.right, mi.rcWork.bottom,
            (mi.dwFlags & MONITORINFOF_PRIMARY) ? " primary" : "" );
    return TRUE;
}
int main( int argc, char **argv )
{
    if (argc > 1 && !strcmp( argv[1], "mons" )) { EnumDisplayMonitors( NULL, NULL, moncb, 0 ); return 0; }
    if (argc > 2) want = argv[2];
    EnumWindows( listcb, 0 );
    if (!want) return 0;
    if (!found) return 1;
    if (!strcmp( argv[1], "move" ) && argc > 6)
        SetWindowPos( found, NULL, atoi( argv[3] ), atoi( argv[4] ), atoi( argv[5] ), atoi( argv[6] ), SWP_NOZORDER | SWP_NOACTIVATE );
    else if (!strcmp( argv[1], "max" )) ShowWindowAsync( found, SW_MAXIMIZE );
    else if (!strcmp( argv[1], "restore" )) ShowWindowAsync( found, SW_RESTORE );
    return 0;
}
EOC
"$MINGW" -O2 -o "$W/winpos.exe" "$W/winpos.c" 2>"$W/cc.log" || { echo "FAIL  probe build"; cat "$W/cc.log"; exit 1; }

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

# the packages / files under test
if [ -n "${SG_HOTPLUG_DEBS:-}" ]; then
    for d in $SG_HOTPLUG_DEBS; do put "$d" /root/; done
    # shellcheck disable=SC2086
    g "cd /root && DEBIAN_FRONTEND=noninteractive apt-get -y -q install $(for d in $SG_HOTPLUG_DEBS; do printf './%s ' "$(basename "$d")"; done)" \
        > "$W/install.log" 2>&1 || { echo "FAIL  install (install.log)"; exit 1; }
fi
for f in ${SG_HOTPLUG_FILES:-}; do
    put "${f%%=*}" /root/hotplug-file && g "install -m \$(stat -c %a '${f#*=}') /root/hotplug-file '${f#*=}'" \
        || { echo "FAIL  could not put $f"; exit 1; }
done
if [ -n "${SG_HOTPLUG_COMPOSITOR_ENV:-}" ]; then
    g "C=\$(command -v sg-compositor); mv \$C \$C.real && printf '#!/bin/sh\nexport %s\nexec %s.real \"\$@\"\n' '$SG_HOTPLUG_COMPOSITOR_ENV' \$C > \$C && chmod 755 \$C"
fi
put "$W/winpos.exe" /var/tmp/sg-hotplug-winpos.exe && g "chmod 755 /var/tmp/sg-hotplug-winpos.exe"
g "cat > /root/g.sh" <<EOS
# run as $U with the session's environment
P=\$(pgrep -u $U -f "explorer.exe /desktop" | head -1)
ENV=\$(tr '\0' '\n' < /proc/\$P/environ | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|XAUTHORITY|HOME|USER|PATH|WINEPREFIX|WINEDEBUG)=' | tr '\n' ' ')
exec runuser -u $U -- env \$ENV "\$@"
EOS
g "cat > /root/lockx.sh" <<'EOS'
P=$(pgrep -f '[s]g-greeter64.exe /lock' | head -1); [ -n "$P" ] || exit 1
E=$(tr '\0' '\n' < /proc/$P/environ | grep -E '^(DISPLAY|XAUTHORITY)=' | tr '\n' ' ')
exec runuser -u "$(stat -c %U /proc/$P)" -- env $E "$@"
EOS
# a program run as the lock screen's own (the greeter's account and whole environment)
g "cat > /root/lockwine.sh" <<'EOS'
P=$(pgrep -f '[s]g-greeter64.exe /lock' | head -1); [ -n "$P" ] || exit 1
cd /var/tmp && exec runuser -u "$(stat -c %U /proc/$P)" -- env -i $(tr '\0' '\n' < /proc/$P/environ | grep -v ' ' | tr '\n' ' ') "$@"
EOS
g "systemctl reboot" >/dev/null 2>&1; nap 20
i=0; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh after the restart"; exit 1; }; nap 5; done
heads 1920x1080 1280x1024

# sign in
i=0; until g "journalctl -b -t sg-login --no-pager -o cat | grep -q 'greeter ready'" 2>/dev/null; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no sign-in screen"; exit 1; }; nap 5; done
nap 10; q type "$U"; q key ret; nap 6; q type "$PW"; q key ret
i=0; until g "pgrep -u $U -f 'explorer.exe /desktop' >/dev/null"; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no desktop after sign-in"; exit 1; }; nap 5; done
nap 25
# the layout: Virtual-1 (head 0, 1920x1080) left and 360 lower, Virtual-2 (head 1) right, the main display
g "sh /root/g.sh sg-settingsctl display layout Virtual-1 0 360 Virtual-2 1920 0 >/dev/null; sh /root/g.sh sg-settingsctl display primary Virtual-2 >/dev/null"
nap 8
wp() { g "cd /tmp && sh /root/g.sh wine /var/tmp/sg-hotplug-winpos.exe $* 2>/dev/null" | tr -d '\r'; }
layout() { g "sh /root/g.sh wlr-randr" | awk '/^[^ ]/ {o = $1} /Position:/ {print o, $2}' | sort | tr '\n' ' '; }
prim() { g "sh /root/g.sh xrandr --listmonitors" | awk '$2 ~ /\*/ {print $NF}'; }
windows() {   # a b c: their rectangles and states
    g "for p in \$(pgrep -u $U -f '[n]otepad'); do kill \$p; done; sleep 1
       for f in a b c; do echo \$f > /tmp/\$f.txt; chmod 644 /tmp/\$f.txt; sh /root/g.sh setsid wine notepad 'Z:\\tmp\\'\$f.txt >/dev/null 2>&1 & done; sleep 12"
    wp move a.txt 200 150 700 500 >/dev/null; wp move b.txt -1500 600 700 500 >/dev/null; wp max c.txt >/dev/null; nap 3
}
state() { wp list | grep '^W [abc]\.txt' | sort | tr '\n' ';'; }
workok() {   # the main display's work area stops at its taskbar
    local m t
    m=$(wp mons | awk '/primary/ {print $10}'); t=$(wp list | awk -F'|' '/^W Shell_TrayWnd/ {split($2, a, " "); print a[2]}')
    [ -n "$m" ] && [ "$m" = "$t" ]
}
# lockcover: the lock screen's window over the whole of its X screen
lockcover() { local r w
    r=$(g "sh /root/lockx.sh xdpyinfo" | awk '/dimensions:/ {print $2}')
    w=$(g "sh /root/lockx.sh xwininfo -root -tree" | awk '/"Sign in"/ {print $(NF-1)}')
    python3 -c "
import re, sys
r, w = sys.argv[1], sys.argv[2]
m = re.fullmatch(r'(\d+)x(\d+)([+-]-?\d+)([+-]-?\d+)', w); s = re.fullmatch(r'(\d+)x(\d+)', r)
ok = m and s and int(m[3].replace('+-', '-')) <= 0 and int(m[4].replace('+-', '-')) <= 0 and int(m[3].replace('+-', '-')) + int(m[1]) >= int(s[1]) and int(m[4].replace('+-', '-')) + int(m[2]) >= int(s[2])
sys.exit(0 if ok else 1)" "$r" "$w" || { echo "lock window $w, screen $r"; return 1; }; }
# the session's Wine reads its displays, as any program does after a change: the lock screen's
# Wine shares them (one wineserver) -- sized by them, the lock screen sat in a corner (#49)
sessionlook() { wp mons >/dev/null; wp list >/dev/null; nap 4; }
unlock() { g "sh /root/lockx.sh xdotool mousemove 2560 300 click 1; sleep 1.5; sh /root/lockx.sh xdotool type --delay 80 '$PW'; sh /root/lockx.sh xdotool key Return" >/dev/null 2>&1
    nap 8; ! g "pgrep -f '[s]g-greeter64.exe /lock' >/dev/null"; }

windows
L0=$(layout) P0=$(prim) S0=$(state)
echo "before: layout $L0 main $P0 windows $S0"
case "$S0" in *"c.txt"*" 3;"*) ;; *) fail "the windows were not set up: $S0" ;; esac

# ---- 1. the main display unplugged while locked ---------------------------------------------------
q key meta_l+l; nap 10
heads 1920x1080 0x0; nap 12
heads 1920x1080 1280x1024; nap 18
sessionlook
L1=$(layout)
[ "$L1" = "$L0" ] && pass "1: locked, the main display back: the layout kept for the two (compositor), while still locked" \
    || fail "1: locked, layout after the main display came back: $L1 (was $L0)"
shot lock1
d0=$(dark "$W/lock1-head0.png") d1=$(dark "$W/lock1-head1.png")
[ "$d0" -lt 50 ] && [ "$d1" -lt 50 ] && pass "1: the lock screen covers both displays (dark: $d0% / $d1%)" \
    || fail "1: the lock screen does not cover both displays (near-black: head 0 $d0%, head 1 $d1%)"
c=$(lockcover) && pass "1: the lock screen's window covers its whole screen" || fail "1: $c"
unlock && pass "1: unlocked" || fail "1: did not unlock"
nap 6
[ "$(prim)" = "$P0" ] && pass "1: the main display is still $P0" || fail "1: the main display is $(prim), was $P0"
S1=$(state)
[ "$S1" = "$S0" ] && pass "1: each window back on its display, at its place; the maximized one maximized there" \
    || fail "1: windows after the main display came back: $S1 (were $S0)"
workok && pass "1: the main display's work area stops at its taskbar" || fail "1: main work area: $(wp mons | grep primary | tr '\n' ' ') taskbar $(wp list | grep Shell_TrayWnd)"

# ---- 2. both displays off while locked (asleep) ---------------------------------------------------
q key meta_l+l; nap 10
heads 0x0 0x0; nap 15
heads 1920x1080 1280x1024; nap 18
sessionlook
L2=$(layout)
[ "$L2" = "$L0" ] && pass "2: both displays back after sleep: the layout kept" || fail "2: layout after sleep: $L2 (was $L0)"
shot lock2
d0=$(dark "$W/lock2-head0.png") d1=$(dark "$W/lock2-head1.png")
[ "$d0" -lt 50 ] && [ "$d1" -lt 50 ] && pass "2: the lock screen covers both displays" \
    || fail "2: the lock screen does not cover both displays (near-black: $d0% / $d1%)"
c=$(lockcover) && pass "2: the lock screen's window covers its whole screen" || fail "2: $c"
unlock || fail "2: did not unlock"
nap 6
[ "$(prim)" = "$P0" ] && pass "2: the main display is still $P0" || fail "2: the main display is $(prim)"
S2=$(state)
[ "$S2" = "$S0" ] && pass "2: the windows where they were" || fail "2: windows after sleep: $S2 (were $S0)"
workok && pass "2: the main display's work area stops at its taskbar" || fail "2: main work area: $(wp mons | grep primary)"

# ---- 3. a maximized window's display unplugged, then the window restored ----------------------------
wp max b.txt >/dev/null; nap 3
heads 0x0 1280x1024; nap 15
wp restore b.txt >/dev/null; nap 3
b=$(wp list | awk -F'|' '/^W b\.txt/ {print $2}')
read -r bx by bw bh _ <<<"$b"
[ -n "$bx" ] && [ "$bx" -ge 0 ] && [ "$by" -ge 0 ] && [ $((bx + bw)) -le 1280 ] && [ $((by + bh)) -le 1024 ] \
    && pass "3: restored on the main display ($b)" || fail "3: restored at $b, not on the main display (0,0 1280x1024)"
heads 1920x1080 1280x1024; nap 10

# ---- 4. the session changes its main display while locked ---------------------------------------------
wp restore b.txt >/dev/null; nap 2
q key meta_l+l; nap 10
g "sh /root/g.sh xrandr --output Virtual-1 --primary" >/dev/null; nap 3
sessionlook
lm=$(g "sh /root/lockwine.sh wine /var/tmp/sg-hotplug-winpos.exe mons 2>/dev/null" | tr -d '\r')
lr=$(g "sh /root/lockx.sh xdpyinfo" | awk '/dimensions:/ {print $2}')
[ "$(printf '%s\n' "$lm" | grep -c '^M ')" = 1 ] && printf '%s\n' "$lm" | grep -q "^M 0 0 ${lr%x*} ${lr#*x} " \
    && pass "4: a program on the lock screen has its own screen ($lr) as its one monitor" \
    || fail "4: a program on the lock screen has the monitors: $(printf '%s' "$lm" | tr '\n' ';') (lock screen $lr)"
c=$(lockcover) && pass "4: the lock screen's window covers its whole screen" || fail "4: $c"
unlock || fail "4: did not unlock"
g "sh /root/g.sh xrandr --output Virtual-2 --primary" >/dev/null

g "journalctl -b --no-pager" > "$W/journal.log" 2>&1
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
