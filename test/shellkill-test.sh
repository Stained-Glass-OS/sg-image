#!/bin/bash
# shellcheck disable=SC2015,SC2016  # pass/fail chains; commands run in the guest
# The shell ended again and again (wine-sg 8921, ledger i1617), in QEMU: after the shell
# (explorer) was ended a second time in a session, its restart never finished -- Xwayland spun at
# 100% freeing the restarted shell's desktop window and every X client blocked with it. With two
# programs with notification-area icons running (as Discord and ShareX), the shell is ended three
# times in a row; each time a new shell must come up, the X server answer, Xwayland not spin, and
# both programs keep running with their icons added again (TaskbarCreated).
#
# Needs: KVM, a disk with Stained Glass installed and an account (SG_SHELLKILL_DISK, used through a
# qcow2 overlay -- never changed; SG_SHELLKILL_USER / SG_SHELLKILL_PW), mingw (the probe).
# The packages under test: SG_SHELLKILL_DEBS (installed in the overlay), and/or SG_SHELLKILL_FILES
# "SRC=/guest/path ..." (single files over the installed ones: a dev build, a mutant's -- e.g.
# winex11.so built with SG_MUTANT_DROP_TARGET_WHOLE).
# Never runs on qa4/qa5; its own VM, 4 GB, ssh SG_SSH_PORT (default 2399).
#   SG_SHELLKILL_DISK=/path/disk.qcow2 sh test/shellkill-test.sh
set -u
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BUILD=${SG_BUILD:-$HERE/build}
KEY="$BUILD/ssh/id_ed25519"
PORT=${SG_SSH_PORT:-2399}
W=${SG_SHELLKILL_WORK:-/var/tmp/sg-shellkill-test}
DISK=${SG_SHELLKILL_DISK:-}
U=${SG_SHELLKILL_USER:-alice}
PW=${SG_SHELLKILL_PW:-Pw-12345}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${SG_SHELLKILL_VARS:-${OVMF_CODE/CODE/VARS}}
MINGW=${MINGW64:-x86_64-w64-mingw32-gcc}
KILLS=${SG_SHELLKILL_TIMES:-3}
RC=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; RC=1; }
[ -f "$KEY" ] || { echo "SKIP: no ssh key ($KEY)"; exit 77; }
[ -n "$DISK" ] && [ -f "$DISK" ] || { echo "SKIP: no SG_SHELLKILL_DISK"; exit 77; }
command -v "$MINGW" >/dev/null || { echo "SKIP: no mingw"; exit 77; }
[ -e /dev/kvm ] || { echo "SKIP: no KVM"; exit 77; }
mkdir -p "$W"
QPID=''
stop() { [ -n "$QPID" ] && kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; QPID=; }
trap 'stop; rm -f "$W/overlay.qcow2"' EXIT; trap 'exit 1' INT TERM
SSHO=(-i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)
g() { ssh "${SSHO[@]}" -p "$PORT" root@127.0.0.1 "$@"; }
put() { scp -q "${SSHO[@]}" -P "$PORT" "$1" root@127.0.0.1:"$2"; }
nap() { python3 -c "import time; time.sleep($1)"; }
q() { python3 "$HERE/test/qmp.py" "$W/qmp.sock" "$@" >/dev/null; }

# ---- the probe: a window and a notification-area icon, added again on TaskbarCreated -----------
cat > "$W/trayprobe.c" <<'EOC'
#include <windows.h>
#include <shellapi.h>
#include <stdio.h>
/* trayprobe NAME OUTFILE: a window titled NAME with a tray icon; on each TaskbarCreated it adds
 * the icon again and writes "READDED n" (the count) to OUTFILE */
static UINT taskbar_created; static int readded; static const char *out; static NOTIFYICONDATAA nid;
static void say( void ) { FILE *f = fopen( out, "w" ); if (f) { fprintf( f, "READDED %d\n", readded ); fclose( f ); } }
static LRESULT CALLBACK proc( HWND h, UINT m, WPARAM w, LPARAM l )
{
    if (m == taskbar_created && taskbar_created)
    {
        if (Shell_NotifyIconA( NIM_ADD, &nid )) readded++;
        say();
        return 0;
    }
    return DefWindowProcA( h, m, w, l );
}
int main( int argc, char **argv )
{
    WNDCLASSA wc = { 0 }; MSG msg; HWND h;
    if (argc < 3) return 2;
    out = argv[2];
    taskbar_created = RegisterWindowMessageA( "TaskbarCreated" );
    wc.lpfnWndProc = proc; wc.lpszClassName = "SgTrayProbe"; wc.hbrBackground = GetStockObject( WHITE_BRUSH );
    RegisterClassA( &wc );
    h = CreateWindowA( "SgTrayProbe", argv[1], WS_OVERLAPPEDWINDOW | WS_VISIBLE, 100, 100, 400, 300, NULL, NULL, NULL, NULL );
    nid.cbSize = sizeof(nid); nid.hWnd = h; nid.uID = 1; nid.uFlags = NIF_ICON | NIF_TIP;
    nid.hIcon = LoadIconA( NULL, (LPCSTR)IDI_APPLICATION ); lstrcpyA( nid.szTip, argv[1] );
    Shell_NotifyIconA( NIM_ADD, &nid );
    say();
    while (GetMessageA( &msg, NULL, 0, 0 )) { TranslateMessage( &msg ); DispatchMessageA( &msg ); }
    return 0;
}
EOC
"$MINGW" -O2 -o "$W/trayprobe.exe" "$W/trayprobe.c" -lshell32 -luser32 -lgdi32 2>"$W/cc.log" || { echo "FAIL  probe build"; cat "$W/cc.log"; exit 1; }

# ---- the VM -------------------------------------------------------------------------------------
qemu-img create -q -f qcow2 -F "$(qemu-img info --output=json "$DISK" | python3 -c 'import json,sys; print(json.load(sys.stdin)["format"])')" \
    -b "$(readlink -f "$DISK")" "$W/overlay.qcow2" || { echo "FAIL  overlay"; exit 1; }
cp "$OVMF_VARS" "$W/vars.fd"
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4096 -smp 4 \
    -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE" -drive if=pflash,format=raw,unit=1,file="$W/vars.fd" \
    -drive if=none,id=d0,format=qcow2,file="$W/overlay.qcow2" -device virtio-blk-pci,drive=d0,bootindex=0 \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$PORT"-:22 -device virtio-net-pci,netdev=n0 \
    -device qemu-xhci -device usb-tablet -device virtio-vga,id=video0,xres=1920,yres=1080 -display none \
    -audiodev none,id=snd0 \
    -smbios "type=11,value=io.systemd.credential.binary:ssh.authorized_keys.root=$(base64 -w0 < "$KEY.pub")" \
    -serial file:"$W/serial.log" -qmp unix:"$W/qmp.sock",server,nowait >"$W/qemu.log" 2>&1 &
QPID=$!
i=0; nap 15; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh"; exit 1; }; nap 5; done

# the packages / files under test
if [ -n "${SG_SHELLKILL_DEBS:-}" ]; then
    for d in $SG_SHELLKILL_DEBS; do put "$d" /root/; done
    # shellcheck disable=SC2086
    g "cd /root && DEBIAN_FRONTEND=noninteractive apt-get -y -q install $(for d in $SG_SHELLKILL_DEBS; do printf './%s ' "$(basename "$d")"; done)" \
        > "$W/install.log" 2>&1 || { echo "FAIL  install (install.log)"; exit 1; }
fi
for f in ${SG_SHELLKILL_FILES:-}; do
    put "${f%%=*}" /root/shellkill-file && g "install -m \$(stat -c %a '${f#*=}') /root/shellkill-file '${f#*=}'" \
        || { echo "FAIL  could not put $f"; exit 1; }
done
put "$W/trayprobe.exe" /var/tmp/sg-shellkill-probe.exe && g "chmod 755 /var/tmp/sg-shellkill-probe.exe"
g "cat > /root/g.sh" <<EOS
# run as $U with the session's environment
P=\$(pgrep -u $U -f "explorer.exe /desktop" | head -1)
ENV=\$(tr '\0' '\n' < /proc/\$P/environ | grep -E '^(DISPLAY|WAYLAND_DISPLAY|XDG_RUNTIME_DIR|DBUS_SESSION_BUS_ADDRESS|XAUTHORITY|HOME|USER|PATH|WINEPREFIX|WINEDEBUG)=' | tr '\n' ' ')
exec runuser -u $U -- env \$ENV "\$@"
EOS
g "systemctl reboot" >/dev/null 2>&1; nap 20
i=0; until g true 2>/dev/null; do i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no ssh after the restart"; exit 1; }; nap 5; done

# sign in
i=0; until g "journalctl -b -t sg-login --no-pager -o cat | grep -q 'greeter ready'" 2>/dev/null; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no sign-in screen"; exit 1; }; nap 5; done
nap 10; q type "$U"; q key ret; nap 6; q type "$PW"; q key ret
i=0; until g "pgrep -u $U -f 'explorer.exe /desktop' >/dev/null"; do
    i=$((i + 1)); [ $i -lt 60 ] || { echo "FAIL  no desktop after sign-in"; exit 1; }; nap 5; done
nap 25

# two programs with tray icons
for n in 1 2; do
    # (setsid -f: in a session of its own, so the ssh command returns and its end does not end it)
    g "rm -f /var/tmp/sg-shellkill-$n.out; cd /var/tmp && setsid -f sh /root/g.sh wine /var/tmp/sg-shellkill-probe.exe sgkill-probe-$n 'Z:\\var\\tmp\\sg-shellkill-$n.out' </dev/null >/dev/null 2>&1" </dev/null
done
probes() { g "pgrep -u $U -f '[s]g-shellkill-probe.exe' | wc -l"; }
readded() { g "cat /var/tmp/sg-shellkill-$1.out 2>/dev/null" | tr -d '\r' | awk '/READDED/ {print $2}'; }
i=0; while [ "$(probes)" != 2 ] || [ -z "$(readded 1)" ] || [ -z "$(readded 2)" ]; do
    i=$((i + 1)); [ $i -lt 20 ] || break; nap 3; done
[ "$(probes)" = 2 ] && [ -n "$(readded 1)" ] && [ -n "$(readded 2)" ] && pass "two programs with tray icons running" \
    || { fail "the probes did not start ($(probes) running)"; }

shell() { g "pgrep -u $U -f '^C:.windows.system32.explorer.exe /desktop' | head -1"; }
for k in $(seq 1 "$KILLS"); do
    old=$(shell)
    g "kill -9 $old"
    new='' i=0
    while [ $i -lt 30 ]; do
        nap 3; i=$((i + 1))
        new=$(shell)
        [ -n "$new" ] && [ "$new" != "$old" ] && break
        new=''
    done
    nap 12
    answers=no
    g 'timeout 8 sh /root/g.sh xdpyinfo >/dev/null 2>&1' && answers=yes
    cpu=$(g "X=\$(pgrep -u $U -x Xwayland | head -1); top -b -n 2 -d 2 -p \$X | awk '/Xwayland/ {c=\$9} END {print int(c)}'")
    [ -n "$new" ] && [ "$answers" = yes ] && [ "${cpu:-100}" -lt 60 ] \
        && pass "end $k: the shell came back (pid $new), the X server answers, Xwayland at ${cpu}%" \
        || { fail "end $k: shell '${new:-none}', X server answering: $answers, Xwayland at ${cpu:-?}%"; break; }
    n=$(probes); r1=$(readded 1); r2=$(readded 2)
    [ "$n" = 2 ] && [ "${r1:-0}" -ge "$k" ] && [ "${r2:-0}" -ge "$k" ] \
        && pass "end $k: both programs still running, their icons added again ($r1, $r2)" \
        || fail "end $k: programs running $n, icons added again ${r1:-0} / ${r2:-0} times (want $k)"
done

g "journalctl -b --no-pager" > "$W/journal.log" 2>&1
[ "$RC" = 0 ] && echo "RESULT: PASS" || echo "RESULT: FAIL"
exit "$RC"
