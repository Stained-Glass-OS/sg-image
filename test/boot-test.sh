#!/usr/bin/env bash
# The Phase 0 gate, host side.
#
# Boots the image headless in QEMU, waits for ssh, and runs sg-session-check in
# the guest. Saves a screenshot either way, because a failing gate with no
# picture is a bad afternoon.
#
# Exit code is the gate's verdict.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
BUILD="$HERE/build"
ARTIFACTS="$BUILD/artifacts"
IMAGE="${SG_IMAGE:-$BUILD/sg-image.raw}"
# Who signs in: the image's lab account unless a gate installed another one
# (test/install-test.sh boots the installed disk as the owner it created).
LOGIN_USER="${SG_LOGIN_USER:-sguser}"
SSH_KEY="$BUILD/ssh/id_ed25519"

SSH_PORT="${SG_SSH_PORT:-2222}"
MEM="${SG_VM_MEM:-4096}"
CPUS="${SG_VM_CPUS:-4}"

# TCG is roughly an order of magnitude slower than KVM, and a Wine session
# start is not a light workload, so the budget scales with the accelerator.
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    ACCEL=kvm
    BOOT_TIMEOUT="${SG_BOOT_TIMEOUT:-300}"
    CHECK_TIMEOUT="${SG_CHECK_TIMEOUT:-180}"
else
    ACCEL=tcg
    BOOT_TIMEOUT="${SG_BOOT_TIMEOUT:-1800}"
    CHECK_TIMEOUT="${SG_CHECK_TIMEOUT:-900}"
fi

# The QMP socket lives in a short-lived temp directory rather than under
# build/, because a UNIX socket path cannot exceed 108 bytes and a checkout a
# few directories deep blows past that. QEMU's error for it is
# "UNIX socket path is too long", which does not obviously point at the gate.
# Honour TMPDIR when it is short enough, and fall back to /tmp when it is not,
# since TMPDIR itself is often the deep path that causes the problem.
qmp_base="${TMPDIR:-/tmp}"
[[ ${#qmp_base} -gt 60 ]] && qmp_base=/tmp
QMP_DIR=$(mktemp -d "$qmp_base/sg-boot-test.XXXXXX")
QMP_SOCK="$QMP_DIR/qmp.sock"
SERIAL_LOG="$ARTIFACTS/serial.log"
QEMU_PID=""

log()  { echo "[boot-test] $*"; }
fail() { echo "[boot-test] FAIL: $*" >&2; }

cleanup() {
    local rc=$?
    # SG_KEEP_VM=1 leaves the guest running so a failure can be inspected live.
    # Diagnosing a broken session from artifacts alone means a full rebuild per
    # hypothesis; with the guest up it is an ssh away. The command to reach it
    # is printed rather than remembered.
    if [[ "${SG_KEEP_VM:-0}" == "1" && -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
        log "SG_KEEP_VM=1 -- leaving the guest running (qemu pid $QEMU_PID)"
        log "  ssh -i $SSH_KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p $SSH_PORT root@127.0.0.1"
        log "  kill $QEMU_PID   # when done"
        exit "$rc"
    fi
    if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
        log "shutting down the VM"
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" quit >/dev/null 2>&1 || true
        # Give QEMU a moment to go on its own before insisting.
        for _ in $(seq 1 20); do
            kill -0 "$QEMU_PID" 2>/dev/null || break
            sleep 0.5
        done
        kill -9 "$QEMU_PID" 2>/dev/null || true
    fi
    rm -rf "$QMP_DIR"
    exit $rc
}
trap cleanup EXIT INT TERM

# --- preflight -------------------------------------------------------------
[[ -f "$IMAGE"   ]] || { fail "image not found at $IMAGE -- run 'make image' first"; exit 2; }
[[ -f "$SSH_KEY" ]] || { fail "ssh key not found at $SSH_KEY -- run 'make image' first"; exit 2; }

OVMF_CODE=""
for candidate in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
                 /usr/share/edk2/ovmf/OVMF_CODE.fd /usr/share/qemu/OVMF_CODE.fd; do
    [[ -f "$candidate" ]] && { OVMF_CODE="$candidate"; break; }
done
[[ -n "$OVMF_CODE" ]] || { fail "no OVMF firmware found; install the 'ovmf' package"; exit 2; }
OVMF_VARS_SRC="${OVMF_CODE/CODE/VARS}"
[[ -f "$OVMF_VARS_SRC" ]] || { fail "no OVMF vars template beside $OVMF_CODE"; exit 2; }

# Clear the artifacts directory each run. Leaving it means a failed run's
# journal or screenshot survives into the next one, and reading a stale journal
# while diagnosing a live failure sends you somewhere there is nothing to find.
rm -rf "$ARTIFACTS"
mkdir -p "$ARTIFACTS"
: > "$SERIAL_LOG"

# The image and the firmware vars are both written to during a boot. Work on
# copies so the gate is repeatable and never mutates the build output.
RUN_IMAGE="$BUILD/run-disk.raw"
RUN_VARS="$BUILD/run-vars.fd"
log "copying image for this run"
cp --reflink=auto "$IMAGE" "$RUN_IMAGE"
cp "$OVMF_VARS_SRC" "$RUN_VARS"

# --- boot ------------------------------------------------------------------
log "booting: accel=$ACCEL mem=${MEM}M cpus=$CPUS ssh=localhost:$SSH_PORT"
rm -f "$QMP_SOCK"

if [[ "${SG_BASIC_DISPLAY:-0}" == 1 ]]; then
    # no GPU driver at all: the firmware's framebuffer (efifb, from OVMF's
    # ramfb) and no DRM device -- the Basic Display Adapter (sg-compositor's
    # software rendering through sg-basic-displayd)
    SG_DISPLAY_ARGS=(-vga none -device ramfb -display none)
elif [[ "${SG_GPU:-}" == virgl ]]; then
    SG_DISPLAY_ARGS=(-device virtio-vga-gl -display "egl-headless,rendernode=${SG_RENDER_NODE:-/dev/dri/renderD128}")
elif [[ -n "${SG_DISPLAY_SIZE:-}" ]]; then
    # a screen of that size (WxH, e.g. a Surface Pro 7's 2736x1824): the
    # display scale, the splash and the login screen on a high-resolution one
    SG_DISPLAY_ARGS=(-device "virtio-vga,xres=${SG_DISPLAY_SIZE%x*},yres=${SG_DISPLAY_SIZE#*x},max_outputs=1" -display none)
else
    SG_DISPLAY_ARGS=(-device virtio-vga -display none)
fi
# shellcheck disable=SC2054  # the commas are inside quoted QEMU arguments
qemu_args=(
    -machine "q35,accel=$ACCEL"
    -m "$MEM"
    -smp "$CPUS"
    -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE"
    -drive "if=pflash,format=raw,unit=1,file=$RUN_VARS"
    -drive "if=virtio,format=raw,file=$RUN_IMAGE"
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22"
    -device virtio-net-pci,netdev=net0
    # virtio-gpu gives the compositor a real DRM device without a host GPU.
    # SG_GPU=virgl instead passes OpenGL through to this machine's GPU
    # (virtio-vga-gl, rendered headless on the host's render node).
    "${SG_DISPLAY_ARGS[@]}"
    -serial "file:$SERIAL_LOG"
    -qmp "unix:$QMP_SOCK,server,nowait"
    -no-reboot
)
[[ "$ACCEL" == kvm ]] && qemu_args+=(-cpu host)

# lab ssh: the gate key as a systemd credential (tmpfiles writes it to
# /root/.ssh/authorized_keys); the image itself carries no key
qemu_args+=(-smbios "type=11,value=io.systemd.credential.binary:ssh.authorized_keys.root=$(base64 -w0 < "$SSH_KEY.pub")")
qemu-system-x86_64 "${qemu_args[@]}" &
QEMU_PID=$!

# The screen while the machine starts, every two seconds until ssh is up: the
# splash check below looks for our splash among these frames.
mkdir -p "$QMP_DIR/frames"
( sleep 2; n=0
  while kill -0 "$QEMU_PID" 2>/dev/null && [[ ! -e "$QMP_DIR/frames/stop" ]] && (( n < 90 )); do
      python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$QMP_DIR/frames/$(printf %03d $n).ppm" >/dev/null 2>&1 || true
      n=$((n + 1)); sleep 2
  done ) &
FRAMES_PID=$!

ssh_guest() {
    ssh -i "$SSH_KEY" \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=5 \
        -p "$SSH_PORT" root@127.0.0.1 "$@"
}

# --- wait for the guest ----------------------------------------------------
log "waiting up to ${BOOT_TIMEOUT}s for ssh"
deadline=$(( SECONDS + BOOT_TIMEOUT ))
until ssh_guest true 2>/dev/null; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        fail "QEMU exited during boot"
        tail -40 "$SERIAL_LOG" | sed 's/^/    /'
        exit 1
    fi
    if (( SECONDS >= deadline )); then
        fail "guest did not come up for ssh within ${BOOT_TIMEOUT}s"
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-boot-timeout.ppm" || true
        tail -60 "$SERIAL_LOG" | sed 's/^/    /'
        exit 1
    fi
    sleep 5
done
log "ssh is up after $(( BOOT_TIMEOUT - (deadline - SECONDS) ))s"
# the splash stays until the login screen (plymouth-quit waits for the prefix):
# keep watching a little longer, then give QMP back to the checks
sleep 6
touch "$QMP_DIR/frames/stop"; wait "$FRAMES_PID" 2>/dev/null || true

# --- the actual check ------------------------------------------------------
# Which guest-side check to run is selectable so the same QEMU, ssh and QMP
# machinery can drive more than one gate. The default is the Phase 0 session
# check; SG_GUEST_CHECK=multiuser runs the S2 gate, =d3d the Direct3D one
# and =apps the bundled-applications one.
case "${SG_GUEST_CHECK:-session}" in
    session)
        # sg-session-check runs as the session user: it talks to that session's
        # X display and inspects that user's Wine processes.
        CHECK_CMD="SG_CHECK_TIMEOUT=$CHECK_TIMEOUT runuser -u $LOGIN_USER -- /usr/bin/sg-session-check"
        CHECK_NAME="sg-session-check"
        ;;
    custom)
        # A check the caller supplies (SG_CHECK_CMD, run as root in the guest
        # after sign-in), for one-off investigations on the same machinery.
        CHECK_CMD="${SG_CHECK_CMD:?SG_GUEST_CHECK=custom needs SG_CHECK_CMD}"
        CHECK_NAME="${SG_CHECK_NAME:-custom check}"
        ;;
    d3d)
        # The D3D gate runs as the session user: it creates Direct3D devices,
        # which needs that user's prefix and their session.
        #
        # Waits for the prefix first. sg-prefix-init takes a couple of minutes
        # on first boot, and the DLLs are copied several seconds before the
        # overrides are written -- so a gate that starts too early sees every
        # file in place and not one override, and reports a convincing failure
        # about something that is merely unfinished. The session gate has the
        # same need and waits for session.env; this waits for the stamp.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] \
              || { echo 'FAIL  prefix was still initializing after ${CHECK_TIMEOUT}s'; exit 1; }; \
            runuser -u $LOGIN_USER -- /usr/bin/sg-d3d-check"
        CHECK_NAME="sg-d3d-check (Direct3D)"
        ;;
    apps)
        # The bundled-applications gate runs as the session user, the way a
        # person reaches PowerShell and Python: through their PATH. It waits for
        # the prefix stamp for the same reason the D3D gate does -- the copies
        # land before PATH and the registration are written.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] \
              || { echo 'FAIL  prefix was still initializing after ${CHECK_TIMEOUT}s'; exit 1; }; \
            PAM_TYPE=open_session PAM_USER=$LOGIN_USER /usr/libexec/stained-glass/sg-profile-create; \
            runuser -u $LOGIN_USER -- /usr/bin/sg-apps-check"
        CHECK_NAME="sg-apps-check (PowerShell, Python)"
        ;;
    print)
        # Printing as a person does it: Notepad prints to the Print to PDF
        # printer (CUPS, cups-pdf) and the PDF lands in their Documents. As
        # the session user, once the prefix and their profile exist.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] \
              || { echo 'FAIL  prefix was still initializing after ${CHECK_TIMEOUT}s'; exit 1; }; \
            PAM_TYPE=open_session PAM_USER=$LOGIN_USER /usr/libexec/stained-glass/sg-profile-create; \
            runuser -u $LOGIN_USER -- /usr/bin/sg-print-check"
        CHECK_NAME="sg-print-check (Print to PDF)"
        ;;
    fileaccess)
        # ADR 0013's gate runs as root: it acts as the session user and as
        # SYSTEM, comparing what Unix allows each with what Wine lets them do.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            /usr/bin/sg-file-access-check"
        CHECK_NAME="sg-file-access-check (ADR 0013)"
        ;;
    procagent)
        # Debt D16/D19 (ADR 0014): can a user's program read/write another of
        # the user's processes? Runs as the session user; the check starts and
        # stops its own agent, proving the positive and the mutant.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            runuser -u $LOGIN_USER -- /usr/bin/sg-procagent-check"
        CHECK_NAME="sg-procagent-check (D16/D19)"
        ;;
    elevate)
        # ADR 0012: does "Run as administrator" run a program as the SYSTEM
        # account, and only after consent? Root: the check starts a test-mode
        # broker and acts as the session user (an administrator in the lab).
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            /usr/bin/sg-elevate-check"
        CHECK_NAME="sg-elevate-check (ADR 0012 elevation)"
        ;;
    netlock)
        # A VPN client's kill switch (Eddie's Network Lock): the firewall
        # tools a root helper uses, driven from a system service; a desktop
        # user cannot change the firewall unelevated; no firewall of our own
        # at boot. Root, after sign-in.
        CHECK_CMD="/usr/bin/sg-netlock-check $LOGIN_USER"
        CHECK_NAME="sg-netlock-check (VPN Network Lock)"
        ;;
    firewall)
        # Stained Glass Firewall (sg-session's sg-firewall): on, its own
        # table, SSH open on every network (this gate got in over it), an
        # unallowed system service kept out, a port rule opening and closing,
        # a VPN's table beside it left alone and ours put back. Root.
        CHECK_CMD="/usr/bin/sg-firewall-check"
        CHECK_NAME="sg-firewall-check (Stained Glass Firewall)"
        ;;
    policy)
        # Machine Group Policy: an administrator's policy binds every user and a
        # user cannot override it (both Windows programs and the shell honour
        # it). Root: acts as SYSTEM and as the session user.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            /usr/bin/sg-policy-check"
        CHECK_NAME="sg-policy-check (Group Policy)"
        ;;
    token)
        # Debt D17's gate: can an ordinary user's program make itself an
        # administrator? Root, like fileaccess: it runs the probe as both.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            PAM_TYPE=open_session PAM_USER=$LOGIN_USER /usr/libexec/stained-glass/sg-profile-create; \
            /usr/bin/sg-token-check"
        CHECK_NAME="sg-token-check (D17)"
        ;;
    privilege)
        # Both privilege-boundary gates in one boot: files (ADR 0013) and
        # tokens (D17).
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            PAM_TYPE=open_session PAM_USER=$LOGIN_USER /usr/libexec/stained-glass/sg-profile-create; \
            rc=0; /usr/bin/sg-file-access-check || rc=1; /usr/bin/sg-token-check || rc=1; exit \$rc"
        CHECK_NAME="sg-file-access-check + sg-token-check"
        ;;
    elevated)
        # Elevated programs' displays (ADR 0012, bug B56): the interactive work
        # is host-side (below), driving the consent prompt and the installer
        # with the real keyboard. The guest check only waits for the prefix.
        CHECK_CMD="for i in \$(seq 1 $CHECK_TIMEOUT); do \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] && break; sleep 1; done; \
            [ -e /var/lib/stained-glass/prefix/.sg-initialized ] \
              || { echo 'FAIL  prefix was still initializing'; exit 1; }; \
            echo 'PASS  prefix ready for the elevated-display gate'"
        CHECK_NAME="elevated-display gate (ADR 0012, B56)"
        ;;
    multiuser)
        # The S2 gate runs as root: it creates test users and runs Wine as each.
        CHECK_CMD="/usr/bin/sg-multiuser-check"
        CHECK_NAME="sg-multiuser-check (S2 gate)"
        ;;
    *)
        fail "unknown SG_GUEST_CHECK: ${SG_GUEST_CHECK}"
        exit 2
        ;;
esac

# --- what a calling gate does before the sign-in ----------------------------
# install-test.sh walks the first-run setup (the OOBE), which comes before the
# login screen at an installed machine's first boot. Its failure fails the gate.
if [[ -n "${SG_PRE_LOGIN:-}" ]]; then
    log "before signing in: $SG_PRE_LOGIN"
    if ! SG_QMP_SOCK="$QMP_SOCK" SG_SSH_PORT="$SSH_PORT" SG_SSH_KEY="$SSH_KEY" SG_ARTIFACTS="$ARTIFACTS" \
            SG_WAIT="$CHECK_TIMEOUT" "$SG_PRE_LOGIN" 2>&1 | tee "$ARTIFACTS/pre-login.log"; then
        fail "the steps before signing in failed"
        exit 1
    fi
fi

# --- sign in through the real login screen -------------------------------
# There is no autologin: greetd shows the Windows-style greeter (ADR 0008).
# Sign in the way a person does -- key events through QEMU's keyboard, so they
# travel the kernel, libinput, the compositor, Wine and PAM. The lab password
# was generated into build/ by `make image` and never committed.
LAB_PASSWORD_FILE="${SG_LOGIN_PASSWORD_FILE:-$BUILD/lab-password}"
if [[ "${SG_SKIP_LOGIN:-0}" != "1" ]]; then
    [[ -s "$LAB_PASSWORD_FILE" ]] || { fail "no lab password at $LAB_PASSWORD_FILE -- run 'make image'"; exit 2; }
    log "waiting for the login screen"
    deadline=$(( SECONDS + CHECK_TIMEOUT ))
    # Wait for the greeter to say it can take input -- the bridge logs
    # "greeter ready" when the greeter's window exists. Waiting on the
    # process instead was wrong: on first boot the process exists well before
    # it draws, and keys typed into a black screen are lost.
    until ssh_guest "journalctl -b -t sg-login --no-pager -o cat | grep -q 'greeter ready'" 2>/dev/null; do
        if (( SECONDS > deadline )); then
            fail "the login screen never appeared"
            python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-no-greeter.ppm" || true
            exit 1
        fi
        sleep 3
    done
    sleep 2   # the window exists; give the compositor a moment to focus it
    python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-login.ppm" >/dev/null || true
    log "login screen is up; signing in as $LOGIN_USER"
    type_credentials() {
        # Warm up the greeter's keymap; the first keys are otherwise lost.
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "x" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key backspace >/dev/null
        sleep 1
        # Ctrl+A first: on a second try the box may hold what got through
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ctrl+a >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "$LOGIN_USER" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ret >/dev/null
        sleep 4
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ctrl+a >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "$(cat "$LAB_PASSWORD_FILE")" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ret >/dev/null
    }
    type_credentials
    log "credentials typed; waiting for the session"
    # Releases 621-628: under host load the VM sometimes takes none of the
    # keys (the lock screen's clock stays up, no sign-in is even tried). The
    # keys are typed once more if no session has begun after 60s; that it
    # was needed is logged, so a greeter that really drops keys still shows.
    deadline=$(( SECONDS + 60 ))
    until ssh_guest "test -e /var/lib/stained-glass/state/session-\$(id -u $LOGIN_USER).env" 2>/dev/null; do
        if (( SECONDS > deadline )); then
            python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-keys-lost.ppm" >/dev/null || true
            log "no session 60s after the credentials (screenshot-keys-lost.ppm): typing them once more"
            type_credentials
            break
        fi
        sleep 3
    done
fi

log "running $CHECK_NAME in the guest"
set +e
ssh_guest "$CHECK_CMD" 2>&1 | tee "$ARTIFACTS/${SG_GUEST_CHECK:-session}-check.log"
RC=${PIPESTATUS[0]}

# Extra checks a calling gate wants in the guest (test/install-test.sh checks
# what the installer did); their failure fails the gate.
if [[ -n "${SG_POST_CHECK:-}" ]]; then
    ssh_guest "$SG_POST_CHECK" 2>&1 | tee "$ARTIFACTS/post-check.log"
    [[ ${PIPESTATUS[0]} -eq 0 ]] || RC=1
fi

# --- the session's keyring (Secret Service) ---------------------------------
# Signing in opens the person's keyring with their password (pam_gnome_keyring
# in greetd's PAM file; gnome-keyring from sg-session's Depends): a program in
# the session stores and finds a secret with secret-tool, and nothing prompts
# (a prompt would fail here: no display in an ssh command). Eddie, browsers
# and mail programs keep their passwords there. SG_TEST_KEYRING=0 skips.
kr_session() {   # CMD... as the session user, on the session's bus
    ssh_guest "uid=\$(id -u $LOGIN_USER); runuser -u $LOGIN_USER -- env XDG_RUNTIME_DIR=/run/user/\$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\$uid/bus timeout 30 $*"
}
# "true" / "false": asked through sg-session's sg-keyring, which introduces
# itself to the keyring daemon first. A bare first-message Properties.Get of
# the collection (gdbus call, as this was) can abort gnome-keyring 48 -- it
# may not know the client yet -- and leave the keyring locked (ledger i1646).
kr_locked() {
    kr_session "/usr/libexec/stained-glass/sg-keyring status" 2>/dev/null | tr -d '\r' \
        | sed -n 's/^locked$/true/p; s/^open$/false/p'
}
# the keyring daemon must not have died in this boot (it comes back locked)
kr_crashes() {
    ssh_guest "journalctl -b --no-pager -o cat | grep -E 'gnome-keyring-d(aemon)?.*(dumped core|terminated abnormally)|gkd_secret_service_get_pkcs11_session: assertion' | head -3" 2>/dev/null | tr -d '\r'
}
KR_SECRET="sg-boot-test-$RANDOM$RANDOM"
if [[ "${SG_GUEST_CHECK:-session}" == session && $RC -eq 0 && "${SG_TEST_KEYRING:-1}" == 1 ]]; then
    printf '%s' "$KR_SECRET" | kr_session "secret-tool store --label='SG boot test' app sg-boot-test" 2>"$ARTIFACTS/keyring-store.err"
    got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
    crashed=$(kr_crashes)
    if [[ "$got" == "$KR_SECRET" && "$(kr_locked)" == false && -z "$crashed" ]]; then
        echo "PASS  the session's keyring is open at sign-in: secret-tool stores and finds a secret, no prompt, the keyring daemon never died"
    elif [[ -n "$crashed" ]]; then
        echo "FAIL  the keyring daemon died after sign-in (it comes back locked): $crashed"
        RC=1
    else
        echo "FAIL  keyring: lookup '$got', locked '$(kr_locked)'; $(head -c 300 "$ARTIFACTS/keyring-store.err")"
        ssh_guest "journalctl -b --no-pager -o cat | grep -i 'gkr-pam\|gnome-keyring' | tail -20" 2>/dev/null | sed 's/^/    /'
        RC=1
    fi
fi

# The session user must not be able to read raw input devices. Membership of
# `input` would let any program in the session read keystrokes straight from
# the kernel -- including a password typed at the lock screen -- going round
# the compositor (ADR 0009). logind grants the compositor its devices; the
# user needs no group for it.
if [[ "${SG_GUEST_CHECK:-session}" == session ]]; then
    readable=$(ssh_guest "runuser -u $LOGIN_USER -- sh -c 'for f in /dev/input/event*; do [ -r \"\$f\" ] && echo \"\$f\"; done; true'" 2>/dev/null)
    if [[ -z "$readable" ]]; then
        echo "PASS  the session user cannot read raw input devices"
    else
        echo "FAIL  the session user can read raw input: $readable"
        RC=1
    fi
fi

# SG Office is not installed by default (David, 2026-10-07: Microsoft Office
# installs now; SG Office is one choice in the Store): neither sg-office nor
# its editors, and no LibreOffice -- but the Store offers it.
if [[ "${SG_GUEST_CHECK:-session}" == session ]]; then
    st=$(ssh_guest "dpkg-query -W -f '\${Status}' sg-office 2>/dev/null | grep -q 'install ok installed' && echo OFFICE; dpkg-query -W -f '\${Status}' sg-office-editors 2>/dev/null | grep -q 'install ok installed' && echo EDITORS; test -e '/var/lib/stained-glass/prefix/drive_c/Program Files/LibreOffice' && echo BUNDLED-LIBREOFFICE; grep -rqs 'ours:apt:sg-office' /usr/share/stained-glass/defaults.d 2>/dev/null && echo STORE; true" 2>/dev/null | tr '\n' ' ')
    if [[ "$st" == "STORE " ]]; then
        echo "PASS  SG Office is not installed by default, and the Store offers it"
    else
        echo "FAIL  SG Office by default: $st (want only STORE)"
        RC=1
    fi
fi

# Firefox comes installed and is the browser Linux opens links in
# (sg-session 0.1.0-171; the first-run setup asks for none)
st=$(ssh_guest "dpkg-query -W -f '\${Status}' firefox-esr 2>/dev/null; echo; runuser -u $LOGIN_USER -- env XDG_CONFIG_HOME=/tmp/ffcheck xdg-mime query default x-scheme-handler/https 2>/dev/null" 2>/dev/null | tr '\n' ' ')
case "$st" in
    "install ok installed "*firefox*) echo "PASS  Firefox comes installed and opens links ($st)" ;;
    *) echo "FAIL  Firefox by default: $st"; RC=1 ;;
esac
# ...and the signed-in account has a profile to run it in: its own home, the
# usual folders, Firefox makes its profile there (i0708: the lab account's home
# was the SYSTEM account's /var/lib/stained-glass, and Firefox refused it)
out=$(ssh_guest "sh -s $LOGIN_USER" < "$HERE/test/profile-check.sh" 2>&1)
echo "$out"
echo "$out" | grep -q '^PASS  Firefox starts' && ! echo "$out" | grep -q '^FAIL' || RC=1

# An administrator reads the system journal (sg-session 0.1.0-169: sg-admins
# gets the journal's ACL, as adm and wheel do; before, an administrator's
# journalctl showed only their own session -- David, 2026-10-07). the signed-in account (sguser, or the owner Setup made) is
# in sg-admins: systemd's own messages (PID 1) are system entries.
n=$(ssh_guest "runuser -u $LOGIN_USER -- journalctl -b -q --no-pager -n 5 _PID=1 2>/dev/null | wc -l" 2>/dev/null | tr -d '\r')
if [[ "${n:-0}" -ge 1 ]]; then
    echo "PASS  an administrator (sg-admins) reads the system journal ($n of systemd's lines)"
else
    echo "FAIL  an administrator cannot read the system journal (${n:-?} lines of systemd's own)"
    RC=1
fi

# The splash from the first second (David 2026-09-29: hide the Linux boot
# text behind a loading screen): the boot entry loads sg-theme.initrd; Plymouth
# and our theme are in the initrds; and the splash started in the initrd, before
# the switch to the real root (it only started after it, text until then) --
# which proves Plymouth is in mkosi's initrd. Each initrd is listed on its own:
# one cpio -t stops at the first archive's end.
st=$(ssh_guest 'E=$(sed -n "s/^BOOT_ROOT=//p" /etc/kernel/install.conf 2>/dev/null | tail -1); { [ -n "$E" ] && ls "$E/loader/entries" >/dev/null 2>&1; } || E=$(bootctl --print-boot-path 2>/dev/null || bootctl --print-esp-path 2>/dev/null); f=$(ls "$E"/loader/entries/*.conf 2>/dev/null | grep -v -- -live.conf | head -1); grep -c "^initrd /[^/]*/sg-theme.initrd" "$f"; for i in $(sed -n "s/^initrd //p" "$f"); do { zstd -dc "$E$i" 2>/dev/null || cat "$E$i"; } | cpio -t 2>/dev/null; done | grep -cE "themes/stained-glass/(stained-glass.script|diamond.png)$"; journalctl -b -o cat --no-pager | awk "/Plymouth Boot Screen/{if(!p)p=NR} /Switching root/{if(!r)r=NR} END{print (p && r && p < r) ? \"early\" : \"late\"}"' 2>/dev/null | tr '\n' ' ')
if [[ "$st" == "1 2 early " ]]; then
    echo "PASS  the splash is in the initrd: Plymouth and our theme, shown before the switch to the real root"
else
    echo "FAIL  boot splash: $st (want: entry loads sg-theme.initrd, our theme in it, splash before switch-root)"
    RC=1
fi

# ... and the splash was on the screen, not Plymouth's text fallback: with a
# serial console on the command line (console=ttyS0, ours) Plymouth forced its
# text "details" mode and never drew the theme unless told
# plymouth.ignore-serial-consoles (found 2026-09-30).
if python3 "$HERE/test/splash-frames.py" "$QMP_DIR"/frames/*.ppm; then
    echo "PASS  the boot showed the splash (the diamond on its background), not text"
else
    echo "FAIL  no frame of the boot showed the splash"
    cp "$QMP_DIR"/frames/0[0-2]?.ppm "$ARTIFACTS/" 2>/dev/null || true
    # why: when the graphics devices came, and what Plymouth did (its debug
    # log when the command line asks for plymouth.debug)
    ssh_guest 'journalctl -b -o short-monotonic --no-pager | grep -iE "drm|bochs|virtio.gpu|simpledrm|fb0|efifb|plymouth" | head -60; cat /var/log/plymouth-debug.log 2>/dev/null | head -400' \
        > "$ARTIFACTS/splash-why.log" 2>&1 || true
    RC=1
fi
st=$(ssh_guest 'systemctl show -p After plymouth-reboot.service plymouth-poweroff.service plymouth-quit.service | grep -c "user.slice\|sg-prefix-init"; dpkg -s plymouth-label >/dev/null 2>&1 && echo label' 2>/dev/null | tr '\n' ' ')
if [[ "$st" == "3 label " ]]; then
    echo "PASS  the shutdown splash waits for the sessions, the boot splash for the login screen, and can write words"
else
    echo "FAIL  splash ordering/label: $st (want: 3 label)"
    RC=1
fi

# Debian's sysctl defaults (linux-sysctl-defaults, a Recommends): a Wine
# process maps every DLL section on its own, and big programs and games run
# past the kernel's default of 65530 mappings.
st=$(ssh_guest 'cat /proc/sys/vm/max_map_count' 2>/dev/null | tr -d '\n')
if [[ "$st" == 1048576 ]]; then
    echo "PASS  vm.max_map_count is Debian's 1048576"
else
    echo "FAIL  vm.max_map_count is '$st' (want 1048576: linux-sysctl-defaults)"
    RC=1
fi

# One Debian source: mkosi's build-time <release>.sources (deb-src, the -debug
# archive, "main" twice) is not left beside debian.sources -- apt warned
# "Target Packages ... is configured multiple times" on every update (David
# 2026-09-29).
st=$(ssh_guest "ls /etc/apt/sources.list.d/; grep -hE '^URIs:.*deb\.debian\.org/debian\$' /etc/apt/sources.list.d/*.sources /etc/apt/sources.list 2>/dev/null | wc -l" 2>/dev/null | tr '\n' ' ')
if [[ "$st" == "debian.sources stained-glass.sources 1 " ]]; then
    echo "PASS  apt has one Debian source (debian.sources) and ours, no duplicate from the build"
else
    echo "FAIL  apt sources: $st"
    RC=1
fi

# Voice typing's model comes installed (make speech: the package
# sg-speech-model-parakeet), root-owned so no user or SYSTEM can swap it, and it recognises
# speech -- a sentence spoken by espeak-ng on the host, when that is there.
if [[ "${SG_GUEST_CHECK:-session}" == session ]]; then
    st=$(ssh_guest "runuser -u $LOGIN_USER -- sg-dictate --status | head -1; dpkg-query -W -f '\${Status}' sg-speech-model-parakeet; echo; stat -c '%U' /usr/share/stained-glass-speech/parakeet-tdt-0.6b-v3-int8/encoder-model.int8.onnx" 2>/dev/null | tr '\n' ' ')
    if [[ "$st" == "MODEL installed install ok installed root " ]]; then
        echo "PASS  the speech model is installed from its package (sg-speech-model-parakeet), root-owned"
    else
        echo "FAIL  the speech model is not installed as expected: $st"
        RC=1
    fi
    if command -v espeak-ng >/dev/null; then
        wav=$(mktemp --suffix=.wav)
        espeak-ng -s 150 -w "$wav" "Stained glass voice typing works" 2>/dev/null
        heard=$(ssh_guest "f=\$(mktemp --suffix=.wav); cat > \$f; chmod 644 \$f; runuser -u $LOGIN_USER -- sg-dictate --transcribe-file \$f 2>/dev/null; rm -f \$f" < "$wav" 2>/dev/null)
        rm -f "$wav"
        if tr 'A-Z' 'a-z' <<<"$heard" | grep -q 'voice typing works'; then
            echo "PASS  the baked-in model recognises speech in the guest: $heard"
        else
            echo "FAIL  the baked-in model did not recognise the sentence: '$heard'"
            RC=1
        fi
    fi
fi
# --- lock and unlock with the real keyboard --------------------------------
# Win+L through QEMU's keyboard must lock (the compositor reserves it), the
# lock screen must come up as the machine account (sgsystem), and the lab
# password typed through the keyboard must unlock. Only after a good session.
if [[ "${SG_GUEST_CHECK:-session}" == session && $RC -eq 0 && "${SG_TEST_LOCK:-1}" == 1 ]]; then
    ctl="SG_LOCK_CONTROL=/run/stained-glass-seat/seat0/\$(id -u $LOGIN_USER)/control.sock /usr/libexec/stained-glass/sg-lockctl"
    lock_status() { ssh_guest "$ctl STATUS" 2>/dev/null | tr -d '\r'; }
    python3 "$HERE/test/qmp.py" "$QMP_SOCK" key meta_l+l >/dev/null
    sleep 3
    if [[ "$(lock_status)" == "OK locked" ]]; then echo "PASS  Win+L on the keyboard locks the session"
    else echo "FAIL  Win+L did not lock: $(lock_status)"; RC=1; fi
    deadline=$(( SECONDS + 90 ))
    until ssh_guest "pgrep -u sgsystem -f 'sg-greeter64.exe /lock' >/dev/null" 2>/dev/null; do
        (( SECONDS > deadline )) && break; sleep 2
    done
    if ssh_guest "pgrep -u sgsystem -f 'sg-greeter64.exe /lock' >/dev/null" 2>/dev/null; then
        echo "PASS  the lock screen is up, running as the machine account"
    else echo "FAIL  no lock screen appeared"; RC=1; fi
    # The greeter's process is up well before it has drawn: on a slow runner
    # (software rendering, CI) the password went to a black screen. Wait
    # until the screen shows something, then type.
    _w=0
    while (( _w < 180 )); do
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-locked.ppm" >/dev/null 2>&1 || true
        if python3 - "$ARTIFACTS/screenshot-locked.ppm" <<'PY'
import sys
d = open(sys.argv[1], 'rb').read()
parts = d.split(b'\n', 3)                     # P6, W H, 255, pixels
px = parts[3] if len(parts) == 4 else b''
lit = sum(1 for i in range(0, len(px), 3 * 97) if px[i] + px[i + 1] + px[i + 2] > 60) if px else 0
sys.exit(0 if lit > 50 else 1)
PY
        then break; fi
        sleep 3; _w=$((_w + 3))
    done
    echo "info  the lock screen drew after ${_w}s"
    sleep 3
    # The lock screen's X server is freshly started, and its first keystrokes
    # are lost while XWayland loads the keymap -- which would corrupt the
    # password's first characters. Warm up with a throwaway key and clear it,
    # then type the password. Retry the whole exchange a few times: a dropped
    # key means a wrong password, and the greeter simply re-prompts.
    # Whatever is already in the box (a warm-up key, or a key still repeating
    # from the Win+L that locked) is selected and deleted first. Unlocking can
    # take a while on software rendering: poll for it, do not guess.
    for _try in 1 2 3; do
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "x" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ctrl+a >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key backspace >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key end >/dev/null
        for _b in $(seq 48); do python3 "$HERE/test/qmp.py" "$QMP_SOCK" key backspace >/dev/null; done
        sleep 1
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "$(cat "$LAB_PASSWORD_FILE")" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ret >/dev/null
        _w=0; until [[ "$(lock_status)" == "OK unlocked" ]] || (( _w >= 30 )); do sleep 2; _w=$((_w + 2)); done
        [[ "$(lock_status)" == "OK unlocked" ]] && break
    done
    if [[ "$(lock_status)" == "OK unlocked" ]]; then echo "PASS  the password typed at the lock screen unlocks"
    else echo "FAIL  still locked after typing the password: $(lock_status)"; RC=1; fi
fi
# ... and the lock screen leaves it open (stained-glass-lock reopens it if
# something had closed it)
if [[ "${SG_GUEST_CHECK:-session}" == session && $RC -eq 0 && "${SG_TEST_KEYRING:-1}" == 1 && "${SG_TEST_LOCK:-1}" == 1 ]]; then
    got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
    if [[ "$got" == "$KR_SECRET" && "$(kr_locked)" == false ]]; then echo "PASS  after locking and unlocking, the keyring is open and has the secret"
    else echo "FAIL  after lock/unlock: lookup '$got', locked '$(kr_locked)'"; RC=1; fi
fi

# --- changing your password keeps the keyring (make keyring-test) -----------
# What Control Panel's "Change your password" runs (sg-admind's
# user-password-own): sg-password-change, as root, with the current and the
# new password. Then sign out and in again with the new password, through the
# login screen: the keyring must open with it and still hold the secret.
if [[ "${SG_GUEST_CHECK:-session}" == session && $RC -eq 0 && "${SG_TEST_KEYRING_PWCHANGE:-0}" == 1 ]]; then
    LAB_PW=$(cat "$LAB_PASSWORD_FILE")
    NEW_PW="Kr-${RANDOM}x${RANDOM}"
    r=$(printf '%s\0%s\0%s\0' "$LOGIN_USER" "$LAB_PW" "$NEW_PW" | ssh_guest /usr/libexec/stained-glass/sg-password-change 2>&1 | tr -d '\r')
    [[ "$r" == OK ]] && echo "PASS  the password changes, with the current one (sg-password-change)" \
        || { echo "FAIL  sg-password-change: $r"; RC=1; }
    got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
    [[ "$got" == "$KR_SECRET" ]] && echo "PASS  ... the running session keeps its secrets" || { echo "FAIL  after the change: '$got'"; RC=1; }
    ready_before=$(ssh_guest "journalctl -b -t sg-login --no-pager -o cat | grep -c 'greeter ready'" 2>/dev/null | tr -d '\r')
    log "signing out"
    ssh_guest "loginctl terminate-user $LOGIN_USER" >/dev/null 2>&1 || true
    deadline=$(( SECONDS + CHECK_TIMEOUT ))
    until [[ "$(ssh_guest "journalctl -b -t sg-login --no-pager -o cat | grep -c 'greeter ready'" 2>/dev/null | tr -d '\r')" -gt "${ready_before:-0}" ]]; do
        (( SECONDS > deadline )) && break; sleep 3
    done
    sleep 3
    python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-login-again.ppm" >/dev/null 2>&1 || true
    # The login screen's curtain lifts on the first key; then it asks for the
    # account and the password as at the first sign-in -- or, offering the
    # last account, only the password (the second try).
    signed_in() { ssh_guest "test -S /run/user/\$(id -u $LOGIN_USER)/bus && pgrep -u $LOGIN_USER -f explorer.exe >/dev/null" 2>/dev/null; }
    for _try in 1 2 3; do
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "x" >/dev/null
        sleep 2
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ctrl+a >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key backspace >/dev/null
        sleep 1
        if [[ $_try != 2 ]]; then
            python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "$LOGIN_USER" >/dev/null
            python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ret >/dev/null
            sleep 4
        fi
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" type "$NEW_PW" >/dev/null
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" key ret >/dev/null
        _w=0; until signed_in || (( _w >= 90 )); do sleep 3; _w=$((_w + 3)); done
        signed_in && break
    done
    if signed_in; then
        echo "PASS  signed out and in again with the new password"
        sleep 10
        got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
        if [[ "$got" == "$KR_SECRET" && "$(kr_locked)" == false ]]; then
            echo "PASS  ... and the keyring opened with it, the secret still there, no prompt"
        else
            echo "FAIL  after signing in with the new password: lookup '$got', locked '$(kr_locked)'"
            ssh_guest "journalctl -b --no-pager -o cat | grep -i 'gkr-pam\|gnome-keyring' | tail -20" 2>/dev/null | sed 's/^/    /'
            RC=1
        fi
    else
        echo "FAIL  could not sign in again with the new password"
        python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/screenshot-relogin-failed.ppm" >/dev/null 2>&1 || true
        RC=1
    fi
    # the lab password back, for anything after this
    printf '%s\0%s\0%s\0' "$LOGIN_USER" "$NEW_PW" "$LAB_PW" | ssh_guest /usr/libexec/stained-glass/sg-password-change >/dev/null 2>&1 || true
fi

# --- an administrator's reset: saved passwords are locked (make keyring-reset-test)
# What "Reset password" on another account and Setup run (chpasswd: no current
# password, so the keyring stays on the old one). Sign out and in with the new
# password: the sign-in must say "Saved passwords are locked" (sg-shell's
# sg-control /keyring-signin, the Run key) -- the screen is kept -- and typing
# the password used before and the current one opens the keyring, re-encrypted
# with the current one: the secret is there, and the next sign-in opens it.
if [[ "${SG_GUEST_CHECK:-session}" == session && $RC -eq 0 && "${SG_TEST_KEYRING_RESET:-0}" == 1 ]]; then
    LAB_PW=$(cat "$LAB_PASSWORD_FILE")
    NEW_PW="Rs-${RANDOM}x${RANDOM}"
    qmp() { python3 "$HERE/test/qmp.py" "$QMP_SOCK" "$@" >/dev/null 2>&1; }
    signed_in() { ssh_guest "test -S /run/user/\$(id -u $LOGIN_USER)/bus && pgrep -u $LOGIN_USER -f explorer.exe >/dev/null" 2>/dev/null; }
    sign_in() { # PASSWORD: through the login screen, as at the first sign-in
        local ready_before _try _w
        ready_before=$(ssh_guest "journalctl -b -t sg-login --no-pager -o cat | grep -c 'greeter ready'" 2>/dev/null | tr -d '\r')
        ssh_guest "loginctl terminate-user $LOGIN_USER" >/dev/null 2>&1 || true
        deadline=$(( SECONDS + CHECK_TIMEOUT ))
        until [[ "$(ssh_guest "journalctl -b -t sg-login --no-pager -o cat | grep -c 'greeter ready'" 2>/dev/null | tr -d '\r')" -gt "${ready_before:-0}" ]]; do
            (( SECONDS > deadline )) && break; sleep 3
        done
        sleep 3
        for _try in 1 2 3; do
            qmp type "x"; sleep 2; qmp key ctrl+a; qmp key backspace; sleep 1
            if [[ $_try != 2 ]]; then qmp type "$LOGIN_USER"; qmp key ret; sleep 4; fi
            qmp type "$1"; qmp key ret
            _w=0; until signed_in || (( _w >= 90 )); do sleep 3; _w=$((_w + 3)); done
            signed_in && return 0
        done
        return 1
    }
    locked_window() { ssh_guest "pgrep -u $LOGIN_USER -f 'sg-control64.exe /keyring-signin' >/dev/null" 2>/dev/null; }
    printf '%s\n' "$LOGIN_USER:$NEW_PW" | ssh_guest chpasswd 2>/dev/null \
        && echo "PASS  an administrator resets the password (chpasswd)" || { echo "FAIL  chpasswd"; RC=1; }
    if sign_in "$NEW_PW"; then
        echo "PASS  signed in with the reset password"
        _w=0; until locked_window || (( _w >= 120 )); do sleep 3; _w=$((_w + 3)); done
        sleep 12
        qmp screendump "$ARTIFACTS/screenshot-keyring-reset.ppm"
        if locked_window && [[ "$(kr_locked)" == true ]]; then
            echo "PASS  the sign-in says the saved passwords are locked (screenshot-keyring-reset.ppm)"
        else
            echo "FAIL  no question at sign-in after the reset (keyring locked: $(kr_locked))"; RC=1
        fi
        qmp type "$LAB_PW"; qmp key tab; qmp key tab; qmp type "$NEW_PW"; qmp key ret
        sleep 8
        qmp screendump "$ARTIFACTS/screenshot-keyring-unlocked.ppm"
        qmp key ret
        sleep 3
        got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
        if [[ "$got" == "$KR_SECRET" && "$(kr_locked)" == false ]]; then
            echo "PASS  the password used before and the current one unlock them: the secret is there"
        else
            echo "FAIL  after answering: lookup '$got', locked '$(kr_locked)'"; RC=1
        fi
        if sign_in "$NEW_PW"; then
            sleep 10
            got=$(kr_session "secret-tool lookup app sg-boot-test" 2>/dev/null | tr -d '\r')
            if [[ "$got" == "$KR_SECRET" && "$(kr_locked)" == false ]] && ! locked_window; then
                echo "PASS  ... and the next sign-in opens them with the current password, no question"
            else
                echo "FAIL  next sign-in: lookup '$got', locked '$(kr_locked)'"; RC=1
            fi
        else echo "FAIL  could not sign in again"; RC=1; fi
    else
        echo "FAIL  could not sign in with the reset password"
        qmp screendump "$ARTIFACTS/screenshot-reset-signin-failed.ppm"
        RC=1
    fi
    printf '%s\0%s\0%s\0' "$LOGIN_USER" "$NEW_PW" "$LAB_PW" | ssh_guest /usr/libexec/stained-glass/sg-password-change >/dev/null 2>&1 || true
fi
set -e

# --- elevated programs' displays (ADR 0012, bug B56) -----------------------
# The interactive gate: a real GUI installer that demands administrator rights
# runs through the consent prompt and shows its window on a display of its own,
# usable with the real keyboard, out of the session's reach. Then "Add someone
# else to this PC" the same way. Guest steps: test/elevated/guest.sh.
if [[ "${SG_GUEST_CHECK:-session}" == elevated && $RC -eq 0 ]]; then
    set +e
    q() { python3 "$HERE/test/qmp.py" "$QMP_SOCK" "$@" >/dev/null; }
    scp_guest() { scp -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -P "$SSH_PORT" "$1" root@127.0.0.1:"$2"; }
    G=/home/$LOGIN_USER/sgtest
    g() { ssh_guest "runuser -u $LOGIN_USER -- sh $G/guest.sh $*" 2>/dev/null | tr -d '\r'; }
    wait_status() {   # $1 = wanted STATUS reply, $2 = seconds
        local w=0; until [[ "$(g status)" == "$1" ]] || (( w >= $2 )); do sleep 2; w=$((w + 2)); done
        [[ "$(g status)" == "$1" ]]
    }
    wait_window() {   # $1 = title pattern, $2 = seconds; prints the WINDOWS line
        local w=0; until g windows | grep -qi "$1" || (( w >= $2 )); do sleep 2; w=$((w + 2)); done
        g windows | grep -i "$1" | head -1
    }
    FX=$(mktemp -d)
    if "$HERE/test/elevated/build-fixtures.sh" "$FX" > "$ARTIFACTS/elevated-fixtures.log" 2>&1; then
        cp "$HERE/test/elevated/guest.sh" "$FX/"
        ssh_guest "install -d -o $LOGIN_USER -m 755 $G" 2>/dev/null
        for f in guest.sh sg-test-setup.exe sg-runas.exe sg-xadversary; do scp_guest "$FX/$f" "$G/$f" >/dev/null 2>&1; done
        ssh_guest "chown $LOGIN_USER $G/*; chmod 755 $G/sg-xadversary" 2>/dev/null
        word="elevatedok"

        # 1. Run as administrator on the installer: the consent prompt.
        g launch
        if wait_status "OK secure" 90; then echo "PASS  Run as administrator raised the consent prompt (secure surface)"
        else echo "FAIL  no consent prompt (STATUS: $(g status))"; RC=1; fi
        q screendump "$ARTIFACTS/screenshot-elevated-consent.ppm"
        sleep 3; q key alt+y
        wait_status "OK unlocked" 30 || { echo "FAIL  the prompt did not go away: $(g status)"; RC=1; }

        # 2. The installer: an elevated window of its own.
        line=$(wait_window 'SG Test App' 120)
        if [[ -n "$line" ]]; then
            echo "PASS  the installer shows an elevated window of its own: $line"
            edisplay=$(awk '{print $1}' <<<"$line"); ewindow=$(awk '{print $2}' <<<"$line")
            [[ "$line" == *" shown focused "* ]] && echo "PASS  it is shown and has the keyboard" \
                || { echo "FAIL  it is not shown and focused"; RC=1; }
        else echo "FAIL  no elevated installer window; WINDOWS: $(g windows | tr '\n' ' ')"; RC=1; fi
        sleep 3; q screendump "$ARTIFACTS/screenshot-elevated-installer.ppm"

        # 3. The session cannot reach it (UIPI): no connection to its display,
        #    and its window is not on the session's X server to be sent to or read.
        if [[ -n "${edisplay:-}" ]]; then
            adv=$(g adversary "$edisplay" "$ewindow")
            echo "      adversary: $(tr '\n' ' ' <<<"$adv")"
            grep -qx 'CONNECT refused' <<<"$adv" && echo "PASS  a session program cannot connect to the elevated display" \
                || { echo "FAIL  a session program connected to the elevated display"; RC=1; }
            grep -qE '^XTEST [1-9]' <<<"$adv" && echo "PASS  (teeth) the same program's XTEST works on the session's own display" \
                || { echo "FAIL  XTEST did not run in the session -- result meaningless"; RC=1; }
            [[ "$(g windows | grep -c " $ewindow ")" -ge 1 ]] || { echo "FAIL  the installer window went away during the attack"; RC=1; }
        fi

        # 4. The real keyboard drives it: the word, then Install.
        q type "x"; q key backspace; sleep 1         # first key after a keymap load
        q type "$word"; sleep 1; q key ret           # first page
        sleep 3; q key ret                           # directory page: Install
        w=0; until g verify | grep -q INSTALLED || (( w >= 120 )); do sleep 3; w=$((w + 3)); done
        v=$(g verify)
        echo "      installed: $(tr '\n' ' ' <<<"$v")"
        grep -qx "TYPED $word" <<<"$v" && echo "PASS  the real keyboard reached the elevated installer (it typed '$word')" \
            || { echo "FAIL  the installer did not get the keyboard"; RC=1; }
        grep -qx INSTALLED <<<"$v" && echo "PASS  it installed to Program Files" || { echo "FAIL  not installed"; RC=1; }
        grep -qx SHORTCUT <<<"$v" && echo "PASS  the Start menu shortcut is there for the user (all users)" \
            || { echo "FAIL  no Start menu shortcut"; RC=1; }
        grep -qx ARP <<<"$v" && echo "PASS  it is listed in Apps & features" || { echo "FAIL  no Apps & features entry"; RC=1; }
        w=0; while g windows | grep -qi 'SG Test App' && (( w < 60 )); do sleep 2; w=$((w + 2)); done
        g windows | grep -qi 'SG Test App' && { echo "FAIL  the installer's window outlived it"; RC=1; } \
            || echo "PASS  its display went with it"

        # 5. "Add someone else to this PC": the elevated account form.
        g accounts
        if wait_status "OK secure" 90; then sleep 3; q key alt+y; wait_status "OK unlocked" 30; fi
        line=$(wait_window 'Create an account' 120)
        if [[ -n "$line" ]]; then
            echo "PASS  Add someone else to this PC shows its elevated form: $line"
            q screendump "$ARTIFACTS/screenshot-elevated-adduser.ppm"
            q type "x"; q key backspace; sleep 1
            q type "sgnewbie"; q key tab; q key tab     # user name, (full name)
            q type "pw24681357"; q key tab; q type "pw24681357"; q key ret
            w=0; until ssh_guest "getent passwd sgnewbie >/dev/null" 2>/dev/null || (( w >= 60 )); do sleep 3; w=$((w + 3)); done
            ssh_guest "getent passwd sgnewbie >/dev/null" 2>/dev/null && echo "PASS  and the account was created (sgnewbie)" \
                || { echo "FAIL  no account created from the form"; RC=1; }
        else echo "FAIL  Add someone else to this PC showed nothing; WINDOWS: $(g windows | tr '\n' ' ')"; RC=1; fi
    else
        echo "FAIL  could not build the fixtures (see elevated-fixtures.log)"; RC=1
    fi
    rm -rf "$FX"
    set -e
fi

# --- evidence --------------------------------------------------------------
# Always screenshot. A passing gate should show a desktop; a failing one shows
# whatever went wrong, which is usually more informative than the log.
log "capturing screenshot"
SHOT="$ARTIFACTS/screenshot.ppm"
if python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$SHOT"; then
    if command -v qemu-img >/dev/null && command -v convert >/dev/null 2>&1; then
        convert "$SHOT" "$ARTIFACTS/screenshot.png" 2>/dev/null || true
    fi
    log "screenshot: $SHOT"
else
    fail "could not capture a screenshot"
fi

ssh_guest "journalctl -b --no-pager" > "$ARTIFACTS/journal.log" 2>/dev/null || true

# The session's own output does not reach the journal -- greetd's child writes
# to its stdout, and sg-session logs to /var/log/stained-glass. Without these,
# a session that comes up broken leaves no trace of why, which has cost real
# time more than once.
ssh_guest "tail -n 200 /var/log/stained-glass/* 2>/dev/null" > "$ARTIFACTS/session-logs.txt" 2>/dev/null || true
ssh_guest "systemctl status sg-wineserver sg-prefix-init greetd --no-pager -l 2>&1 | head -60" \
    > "$ARTIFACTS/unit-status.txt" 2>/dev/null || true
ssh_guest "ps -eo user,pid,comm 2>/dev/null | grep -iE 'wine|explorer|cage' || true" \
    > "$ARTIFACTS/processes.txt" 2>/dev/null || true

echo
if [[ $RC -eq 0 ]]; then
    log "GATE PASS"
else
    log "GATE FAIL (rc=$RC) -- artifacts in $ARTIFACTS"
fi
exit $RC
