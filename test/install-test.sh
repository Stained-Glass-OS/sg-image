#!/usr/bin/env bash
# The F5 gate: install Stained Glass OS from the live system, then boot the
# installed disk alone and sign in as the owner Setup created.
#
# Three scenarios (SG_INSTALL_SCENARIO):
#
#   blank     the hybrid path, as a person trying it first would take it:
#             Setup's first screen -> "Try Stained Glass OS" -> the live
#             desktop, whose own session gate must pass -> "Install Stained
#             Glass OS" from its Start menu shortcut, Setup in a window, in front of
#             the Notepad the session check left open -> on the
#             blank disk, New (which also makes the system partition), then
#             install onto the new partition.
#   dualboot  a disk that already carries Windows' layout -- an EFI system
#             partition holding a Windows boot manager, a reserved partition,
#             a data partition -- and unallocated space. Setup, full screen
#             from the login screen, installs into the unallocated space.
#             Afterwards the Windows boot manager, the reserved and data
#             partitions and their table entries must be byte-identical, and
#             the installed system must boot from its own boot partition.
#   dualtarget  Windows' layout again, its 100 MB EFI system partition, and no
#             unallocated space: a leftover partition where Setup installs
#             (sg-install --target). The kernels must not go into Windows'
#             EFI partition: the first 1 GiB of the chosen partition becomes
#             the boot partition (XBOOTLDR), the rest the system; everything
#             else checked as for dualboot.
#
# Both then power off, boot the installed disk ALONE (fresh firmware
# variables, no stick) and run the full boot gate as the owner -- sign in by
# typing, session check, lock and unlock -- plus checks of what the installer
# did.
#
# SG_INSTALL_LIVE_DEBS=DIR: DIR/*.deb installed into the live system first.
# SG_INSTALL_CHECK_MUTANT=ANY_NOTEPAD: the live session check matches any
# Notepad window (as before i0637): the window check after it must fail.
#
# Needs mtools, dosfstools, e2fsprogs, fdisk, and what boot-test.sh needs.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
BUILD="$HERE/build"
IMAGE="${SG_IMAGE:-$BUILD/sg-image.raw}"
SCENARIO="${SG_INSTALL_SCENARIO:-blank}"
SSH_KEY="$BUILD/ssh/id_ed25519"
SSH_PORT="${SG_SSH_PORT:-2223}"
TARGET="$BUILD/install-target.raw"
LIVE_IMAGE="$BUILD/install-live.raw"
# SG_LIVE_ISO=build/sg-live.iso installs from the ISO instead of the disk
# image's live entry: written to a USB stick (SG_LIVE_ISO_AS=disk, the
# default: the hybrid path) or in a CD drive (SG_LIVE_ISO_AS=cdrom).
LIVE_ISO="${SG_LIVE_ISO:-}"
LIVE_ISO_AS="${SG_LIVE_ISO_AS:-disk}"
LIVE_DEV=vda; TGT_DEV=vdb
if [[ -n "$LIVE_ISO" && "$LIVE_ISO_AS" == cdrom ]]; then LIVE_DEV=sr0; TGT_DEV=vda; fi
LIVE_VARS="$BUILD/install-live-vars.fd"
OWNER=alice
OWNER_PASS_FILE="$BUILD/install-owner-password"
ARTIFACTS="$BUILD/artifacts-install-$SCENARIO"
QMP_SOCK="$BUILD/install-qmp.sock"
QEMU_PID=""
PATH="$PATH:/usr/sbin:/sbin"
ESP_GUID=C12A7328-F81F-11D2-BA4B-00A0C93EC93B

log()  { echo "[install-test:$SCENARIO] $*"; }
fail() { echo "[install-test:$SCENARIO] FAIL: $*" >&2; RC=1; }
pass() { echo "PASS  $*"; }
RC=0

case "$SCENARIO" in blank|dualboot|dualtarget) ;; *) echo "SG_INSTALL_SCENARIO is blank, dualboot or dualtarget"; exit 2 ;; esac
[[ -f "$IMAGE" ]] || { echo "no image at $IMAGE -- run 'make image'"; exit 2; }
[[ -f "$SSH_KEY" ]] || { echo "no ssh key -- run 'make image'"; exit 2; }
for t in sfdisk mkfs.vfat mkfs.ext4 mcopy mtype; do command -v "$t" >/dev/null || { echo "need $t"; exit 2; }; done
if [[ -r /dev/kvm && -w /dev/kvm ]]; then ACCEL=kvm; BOOT_TIMEOUT=300; INSTALL_TIMEOUT=900
else ACCEL=tcg; BOOT_TIMEOUT=1800; INSTALL_TIMEOUT=5400; fi
OVMF_CODE=""
for c in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd; do [[ -f "$c" ]] && { OVMF_CODE=$c; break; }; done
[[ -n "$OVMF_CODE" ]] || { echo "no OVMF"; exit 2; }
# The live VM runs Secure Boot capable firmware with no keys enrolled (setup
# mode): the SecureBoot variable exists, so mokutil works as on a real PC, but
# nothing is enforced, so the unsigned boot loader still starts.
LIVE_CODE=$OVMF_CODE LIVE_MACHINE="q35,accel=__ACCEL__"
if [[ -f /usr/share/OVMF/OVMF_CODE_4M.secboot.fd ]]; then
    LIVE_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd LIVE_MACHINE="q35,smm=on,accel=__ACCEL__"
fi

# (OVMF's Secure Boot build resets at once with ramfb as the only display:
# the Basic Display Adapter run boots the plain build.)
if [[ "${SG_BASIC_DISPLAY:-0}" == 1 ]]; then LIVE_CODE=$OVMF_CODE LIVE_MACHINE="q35,accel=__ACCEL__"; fi

rm -rf "$ARTIFACTS"; mkdir -p "$ARTIFACTS"
# shellcheck disable=SC2317  # invoked via trap
cleanup() { set +e; [[ -n "$QEMU_PID" ]] && kill "$QEMU_PID" 2>/dev/null; return 0; }
trap cleanup EXIT
trap 'exit 130' INT TERM     # and stop: a gate killed must not carry on

# The owner's password: generated here, lower-case letters and digits so it
# types as plain keys, never committed.
python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_lowercase + string.digits) for _ in range(14)), end="")' > "$OWNER_PASS_FILE"
chmod 600 "$OWNER_PASS_FILE"
export MTOOLS_SKIP_CHECK=1

# --- the stick: a copy of the image that boots its live entry ---------------
log "preparing the live medium"
cp "${OVMF_CODE/CODE/VARS}" "$LIVE_VARS"
if [[ -n "$LIVE_ISO" ]]; then
    [[ -f "$LIVE_ISO" ]] || { echo "no ISO at $LIVE_ISO -- run 'make iso'"; exit 2; }
    cp --reflink=auto "$LIVE_ISO" "$LIVE_IMAGE"
    live_entry="the ISO's ($LIVE_ISO_AS)"
else
cp --reflink=auto "$IMAGE" "$LIVE_IMAGE"
esp_start=$(sfdisk -d "$LIVE_IMAGE" | awk -F'[ ,=]+' -v t="$ESP_GUID" 'toupper($0) ~ "TYPE=" t {
    for (i = 1; i <= NF; i++) if ($i == "start") { print $(i + 1); exit } }')
ESP="$LIVE_IMAGE@@$((esp_start * 512))"
live_entry=$(mdir -b -i "$ESP" ::/loader/entries | sed -n 's#.*/\([^/]*-live\.conf\)$#\1#p' | head -1)
[[ -n "$live_entry" ]] || { echo "FAIL: the image has no live boot entry (mkosi.postoutput)"; exit 1; }
printf 'default %s\ntimeout 0\n' "$live_entry" > "$ARTIFACTS/loader.conf"
mcopy -o -i "$ESP" "$ARTIFACTS/loader.conf" ::/loader/loader.conf
fi

# --- the disk to install to ----------------------------------------------------
rm -f "$TARGET"
# Partition N's raw bytes and its table entry, for "untouched" checks.
part_sum() {
    local start size
    read -r start size < <(sfdisk -d "$TARGET" | awk -v n="$1" -F'[ ,=]+' '$1 ~ "raw" n "$" {
        for (i = 1; i <= NF; i++) { if ($i == "start") s = $(i + 1); if ($i == "size") z = $(i + 1) } print s, z }')
    dd if="$TARGET" bs=512 skip="$start" count="$size" status=none | sha256sum | cut -d' ' -f1
}
part_entry() { sfdisk -d "$TARGET" | grep -E "raw$1 :"; }
if [[ "$SCENARIO" == blank ]]; then
    truncate -s 24G "$TARGET"
else
    # Windows' layout: ESP (100 MB, with a boot manager), MSR (16 MB), a data
    # partition (4 GB), then 27 GB unallocated -- or (dualtarget) a 27 GB
    # leftover partition there, of another Linux.
    truncate -s 32G "$TARGET"
    leftover=""
    [[ "$SCENARIO" == dualtarget ]] && leftover='type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="old Linux"\n'
    printf "label: gpt\nstart=2048, size=204800, type=%s, name=\"EFI system partition\"\nsize=32768, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, name=\"Microsoft reserved partition\"\nsize=8388608, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=\"Basic data partition\"\n$leftover" \
        "$ESP_GUID" | sfdisk -q "$TARGET"
    W="$BUILD/win-parts"; rm -rf "$W"; mkdir -p "$W/data"
    head -c 1500000 /dev/urandom > "$W/bootmgfw.efi"
    mkfs.vfat -F 32 -n SYSTEM -C "$W/esp.img" 102400 >/dev/null
    mmd -i "$W/esp.img" ::/EFI ::/EFI/Microsoft ::/EFI/Microsoft/Boot
    mcopy -i "$W/esp.img" "$W/bootmgfw.efi" ::/EFI/Microsoft/Boot/bootmgfw.efi
    head -c 4096 /dev/urandom > "$W/data/marker.bin"
    mkfs.ext4 -q -F -L Windows -d "$W/data" "$W/data.img" 4G
    dd if="$W/esp.img" of="$TARGET" bs=512 seek=2048 conv=notrunc status=none
    head -c $((16 * 1024 * 1024)) /dev/urandom | dd of="$TARGET" bs=512 seek=206848 conv=notrunc status=none
    dd if="$W/data.img" of="$TARGET" bs=512 seek=239616 conv=notrunc status=none
    if [[ "$SCENARIO" == dualtarget ]]; then
        # the leftover partition holds a file system (an old Linux's): Setup
        # never preselects it, and erases it only after its warning
        mkdir -p "$W/old"; echo "old files" > "$W/old/readme.txt"
        mkfs.ext4 -q -F -L "old Linux" -d "$W/old" "$W/old.img" 64M
        dd if="$W/old.img" of="$TARGET" bs=512 seek=8628224 conv=notrunc,sparse status=none
    fi
    BOOTMGR_SUM=$(sha256sum < "$W/bootmgfw.efi" | cut -d' ' -f1)
    MSR_SUM=$(part_sum 2); DATA_SUM=$(part_sum 3)
    ENTRIES_BEFORE=$(for n in 1 2 3; do part_entry "$n"; done)
    if [[ "$SCENARIO" == dualtarget ]]; then log "the target carries Windows' layout: ESP (100 MB) with a boot manager, MSR, data, and a 27 GB leftover partition"
    else log "the target carries Windows' layout: ESP with a boot manager, MSR, data, 27 GB unallocated"; fi
fi

# SG_BASIC_DISPLAY=1: the live system, Setup, the installed machine's first
# boot, its first-run setup, login screen and desktop all on the Basic Display
# Adapter -- no GPU driver, only the firmware's framebuffer (OVMF's ramfb:
# efifb, no DRM device), as on a PC whose GPU the kernel cannot drive.
DISPLAY_ARGS=(-device virtio-vga -display none)
[[ "${SG_BASIC_DISPLAY:-0}" == 1 ]] && DISPLAY_ARGS=(-vga none -device ramfb -display none)
ssh_guest() {
    ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=5 -p "$SSH_PORT" root@127.0.0.1 "$@"
}

# shellcheck disable=SC2054  # the commas are inside quoted QEMU arguments
qemu_args=(
    -machine "${LIVE_MACHINE/__ACCEL__/$ACCEL}" -m 4096 -smp 4
    -drive "if=pflash,format=raw,unit=0,readonly=on,file=$LIVE_CODE"
    -drive "if=pflash,format=raw,unit=1,file=$LIVE_VARS"
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" -device virtio-net-pci,netdev=net0
    "${DISPLAY_ARGS[@]}" -serial "file:$ARTIFACTS/live-serial.log" -no-reboot
    -qmp "unix:$QMP_SOCK,server,nowait"
)
if [[ -n "$LIVE_ISO" && "$LIVE_ISO_AS" == cdrom ]]; then
    # shellcheck disable=SC2054  # the commas are inside quoted QEMU arguments
    qemu_args+=(-drive "if=none,id=live,format=raw,media=cdrom,readonly=on,file=$LIVE_IMAGE" -device ide-cd,drive=live,bootindex=0)
    qemu_args+=(-drive "if=virtio,format=raw,file=$TARGET")
else
    # The stick first, so it is vda and the target vdb.
    qemu_args+=(-drive "if=virtio,format=raw,file=$LIVE_IMAGE" -drive "if=virtio,format=raw,file=$TARGET")
fi
[[ "$ACCEL" == kvm ]] && qemu_args+=(-cpu host)
[[ "$LIVE_CODE" == *secboot* ]] && qemu_args+=(-global "driver=cfi.pflash01,property=secure,value=on")
if ssh_guest true 2>/dev/null; then echo "FAIL: something already answers on port $SSH_PORT -- a VM left over?"; exit 1; fi
log "booting the live entry: $live_entry"
# lab ssh: the gate key as a systemd credential (tmpfiles writes it to
# /root/.ssh/authorized_keys); the image itself carries no key
qemu_args+=(-smbios "type=11,value=io.systemd.credential.binary:ssh.authorized_keys.root=$(base64 -w0 < "$SSH_KEY.pub")")
qemu-system-x86_64 "${qemu_args[@]}" &
QEMU_PID=$!
deadline=$(( SECONDS + BOOT_TIMEOUT ))
until ssh_guest true 2>/dev/null; do
    kill -0 "$QEMU_PID" 2>/dev/null || { echo "FAIL: QEMU exited during the live boot"; tail -30 "$ARTIFACTS/live-serial.log"; exit 1; }
    (( SECONDS < deadline )) || { echo "FAIL: the live system did not come up"; exit 1; }
    sleep 5
done
log "live system is up"
# SG_INSTALL_LIVE_DEBS=DIR: packages not yet in the image, installed into the
# live system first (its services left as they are: policy-rc.d says no).
if [[ -n "${SG_INSTALL_LIVE_DEBS:-}" ]]; then
    # shellcheck disable=SC2015  # log cannot fail
    ssh_guest "mkdir -p /root/debs" && scp -q -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -P "$SSH_PORT" "$SG_INSTALL_LIVE_DEBS"/*.deb root@127.0.0.1:/root/debs/ \
        && ssh_guest "printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d \
            && dpkg -i --force-depends /root/debs/*.deb; r=\$?; rm -f /usr/sbin/policy-rc.d; exit \$r" > "$ARTIFACTS/live-debs.log" 2>&1 \
        && log "installed into the live system: $(cd "$SG_INSTALL_LIVE_DEBS" && echo ./*.deb)" \
        || { fail "installing $SG_INSTALL_LIVE_DEBS: $(tail -3 "$ARTIFACTS/live-debs.log")"; exit 1; }
fi

# --- the installer's own checks ----------------------------------------------
# / is the overlay; the stick's root partition under it must be mounted
# read-only (the kernel's ext4 state: one superblock, one state).
if [[ -n "$LIVE_ISO" ]]; then ro_check="grep -qw sg.live=iso /proc/cmdline && mountpoint -q /run/sg-iso \
        && [ \"\$(blkid -o value -s TYPE \$(blkid -L SGLIVEROOT))\" = erofs ]"
else ro_check="grep -qx ro /proc/fs/ext4/vda2/options"; fi
if ssh_guest "grep -q systemd.volatile=overlay /proc/cmdline && [ \"\$(findmnt -n -o FSTYPE /)\" = overlay ] \
        && $ro_check"; then
    pass "the live system runs with its root read-only under an overlay"
else fail "the live boot is not read-only"; fi
layout=$(ssh_guest "sg-install --layout" 2>&1 || true)
echo "$layout" > "$ARTIFACTS/layout-before.txt"
if printf '%s\n' "$layout" | grep -q "^DISK /dev/$TGT_DEV" && ! printf '%s\n' "$layout" | grep -q "/dev/$LIVE_DEV"; then
    pass "the layout offers the target disk and nothing of the disk it runs from"
else fail "--layout: $layout"; fi
if ssh_guest "echo x | sg-install --disk /dev/$LIVE_DEV --user bob --password-stdin --yes" >/dev/null 2>&1; then
    fail "installing over the running disk was allowed"
else pass "it refuses to install over the disk it runs from"; fi
if ssh_guest "sg-install --delete /dev/${LIVE_DEV}2 --yes" >/dev/null 2>&1; then
    fail "deleting a partition of the disk it runs from was allowed"
else pass "it refuses to change the partitions of the disk it runs from"; fi
if ssh_guest "echo x | sg-install --disk /dev/$TGT_DEV --user bob --password-stdin" >/dev/null 2>&1; then
    fail "it erased a disk without --yes"
else pass "it will not erase a disk without --yes"; fi
if [[ "$(ssh_guest "stat -c '%U:%G %a' /run/stained-glass-setup/installd.sock" 2>/dev/null)" == "root:sgsetup 660" ]]; then
    pass "the installer service's socket is Setup's alone (root:sgsetup 660)"
else fail "installd socket: $(ssh_guest "ls -l /run/stained-glass-setup/installd.sock" 2>&1)"; fi
# Secure Boot module signing, as Setup does it with Secure Boot on (forced
# here: the VM's firmware has it off): a key of this machine's own, DKMS told
# to sign with it, and an enrollment request the firmware holds for the next
# boot. The request is withdrawn again afterwards.
mok=$(ssh_guest "r=\$(mktemp -d); mkdir -p \$r/etc; echo mok-test > \$r/etc/hostname
    pw=\$(SG_SECUREBOOT=1 sg-drivers --secure-boot-enroll --root \$r) || { echo FAILED; exit; }
    echo \"\$pw\" | grep -Eq '^MOKPASSWORD [0-9]{8}\$' && echo password
    [ \"\$(stat -c %a \$r/var/lib/dkms/mok.key)\" = 600 ] && echo private
    openssl x509 -inform der -in \$r/var/lib/dkms/mok.pub -noout -subject | grep -q 'Stained Glass OS mok-test' && echo cert
    grep -q mok.key \$r/etc/dkms/framework.conf.d/50-stained-glass-mok.conf && echo dkms
    mokutil --list-new 2>/dev/null | grep -q 'Stained Glass OS mok-test' && echo requested
    mokutil --revoke-import >/dev/null 2>&1; rm -rf \$r" 2>&1)
echo "$mok" > "$ARTIFACTS/secure-boot.txt"
if [[ "$LIVE_CODE" != *secboot* ]]; then
    echo "SKIP  Secure Boot module signing: the firmware has no Secure Boot here (the Basic Display Adapter run)"
elif [[ "$(printf '%s\n' "$mok" | paste -sd' ')" == "password private cert dkms requested" ]]; then
    pass "Secure Boot: a key of the machine's own, root-only, DKMS signing with it, enrollment requested with a one-time password"
else fail "Secure Boot module signing: $mok"; fi
if ssh_guest "grep -q 'non-free non-free-firmware' /etc/apt/sources.list.d/debian.sources && [ -x /usr/bin/nvidia-detect ]"; then
    pass "Debian's non-free archive is a package source, and nvidia-detect is here to choose NVIDIA drivers"
else fail "non-free sources or nvidia-detect missing"; fi

LIVE_MACHINE_ID=$(ssh_guest "cat /etc/machine-id")

# --- Setup, driven from the keyboard -----------------------------------------
qmp()  { python3 "$HERE/test/qmp.py" "$QMP_SOCK" "$@" >/dev/null; }
shot() { python3 "$HERE/test/qmp.py" "$QMP_SOCK" screendump "$ARTIFACTS/$1.ppm" >/dev/null 2>&1 || true; }
# How many times Setup has reported page $1 (the wizard logs each change).
seen() {
    local n
    n=$(ssh_guest "journalctl -b -t sg-setup --no-pager -o cat | grep -c 'page $1\$'; true" 2>/dev/null | head -1)
    echo "${n:-0}"
}
# Wait until page $1 has been reported $2 times (default 1).
page() {
    local want=${2:-1} limit=${3:-120} t=0
    until [[ "$(seen "$1")" -ge "$want" ]]; do
        (( t < limit )) || { fail "Setup never reached its '$1' page (#$want)"; shot "stuck-$1"; return 1; }
        sleep 2; t=$(( t + 2 ))
    done
    sleep 1
}
logged() { ssh_guest "journalctl -b -t sg-setup --no-pager -o cat | grep -q '$1'" 2>/dev/null; }
# Setup's done page. The install copies the whole system: about 11 minutes on a quiet host
# (next53's retry: 653 s from the installing page), against INSTALL_TIMEOUT 900 s -- and on a host
# loaded by other work it took longer and the gate failed twice (next47, next53) while Setup was
# still installing. Slower is not stuck: past INSTALL_TIMEOUT it waits on while the target disk is
# still being read or written (the guest's /proc/diskstats), and fails when it has not been for
# SG_INSTALL_STALL seconds (a real stall) or at three times INSTALL_TIMEOUT.
target_io() { ssh_guest "awk '\$3 == \"$TGT_DEV\" { print \$6 + \$10 }' /proc/diskstats" 2>/dev/null; }
wait_install_done() {
    local t=0 idle=0 last="" io cap=$(( INSTALL_TIMEOUT * 3 )) stall=${SG_INSTALL_STALL:-240}
    until [[ "$(seen "done")" -ge 1 ]]; do
        io=$(target_io)
        if [[ -n "$io" && "$io" != "$last" ]]; then idle=0; last=$io; else idle=$(( idle + 10 )); fi
        if (( t >= cap )); then
            fail "Setup never reached its 'done' page (${t}s, the target disk still in use)"; shot stuck-done; return 1
        fi
        if (( t >= INSTALL_TIMEOUT && idle >= stall )); then
            fail "Setup never reached its 'done' page: nothing read or written on /dev/$TGT_DEV for ${idle}s (${t}s in)"
            shot stuck-done; return 1
        fi
        sleep 10; t=$(( t + 10 ))
    done
    log "Setup's done page after ${t}s$( (( t > INSTALL_TIMEOUT )) && echo " (past ${INSTALL_TIMEOUT}s: the install was still writing)")"
    sleep 1
}
wait_logged() {
    local t=0
    until logged "$1"; do (( t < ${2:-90} )) || { fail "Setup never logged '$1'"; return 1; }; sleep 2; t=$(( t + 2 )); done
}
# Press Enter until page $1 has been seen $2 times: the first keys after a
# window appears can be lost (see boot-test.sh).
press_until() {
    local _
    for _ in 1 2 3 4; do
        qmp key ret
        for _ in 1 2 3 4 5; do [[ "$(seen "$1")" -ge "${2:-1}" ]] && return 0; sleep 2; done
    done
    return 1
}
t=0; until logged 'setup ready'; do
    (( t < BOOT_TIMEOUT )) || { shot stuck-setup; fail "Setup did not appear in place of the login screen"; exit 1; }
    sleep 3; t=$(( t + 3 ))
done
pass "the live system shows Setup in place of the login screen"
# Setup is up: sg-live ran before it (Before=greetd.service).
if ssh_guest "getent passwd live >/dev/null && [ -z \"\$(getent shadow live | cut -d: -f2)\" ] && id -nG live | tr ' ' '\\n' | grep -qx sgsetup"; then
    pass "the live session's account exists on the live boot, with no password"
else fail "live account: $(ssh_guest 'getent passwd live; id live' 2>&1)"; fi
if ssh_guest "test -f '/var/lib/stained-glass/prefix/drive_c/users/Public/Desktop/Install Stained Glass OS.lnk' \
        && test -f '/var/lib/stained-glass/prefix/drive_c/ProgramData/Microsoft/Windows/Start Menu/Programs/Install Stained Glass OS.lnk'"; then
    pass "'Install Stained Glass OS' is on the desktop and in the Start menu"
else fail "no Install shortcuts: $(ssh_guest 'journalctl -b -u sg-live --no-pager -o cat | tail -5' 2>&1)"
    # sg-live skips the shortcuts when sg-wineserver is not active (632: it
    # was not, and Setup then took no keys): say why it was not
    ssh_guest "systemctl --no-pager --lines=0 status sg-prefix-init sg-wineserver; systemctl list-jobs --no-pager | grep -E 'JOB|running'; journalctl -b -u sg-prefix-init -u sg-wineserver --no-pager -o short-monotonic | tail -30; uptime" 2>&1 | cut -c1-200 | sed 's/^/    /'
fi
set +e
page welcome && sleep 2 && shot setup-welcome
qmp key shift; sleep 1

# The account page, then: the owner, typed.
account() {
    qmp type "Alice Owner"; qmp key tab
    qmp type "$OWNER"; qmp key tab
    qmp type "$(cat "$OWNER_PASS_FILE")"; qmp key tab
    qmp type "$(cat "$OWNER_PASS_FILE")"; qmp key tab
    qmp type sg-installed; shot setup-account
    qmp key ret
}
# From Setup's start page on, to the partitioner. (Only the first two pages
# are seen twice on the hybrid path: the full-screen Setup is left from its
# start page.)
to_disk() {
    local n=1
    qmp key ret                                   # Install now
    page license "$n" && shot setup-license
    qmp key spc; qmp key ret                      # accept, Next
    page type "$n" && shot setup-type
    qmp key ret                                   # Custom
    page account "$n"
    account
    page disk "$n"
}

if [[ "$SCENARIO" == blank ]]; then
    press_until start 1 || fail "Setup's first page did not move on"
    shot setup-start
    qmp key tab; sleep 1; qmp key ret             # Try Stained Glass OS
    wait_logged 'sg-setup: try' 60
    log "trying the live system"
    t=0; until ssh_guest "loginctl list-sessions --no-legend | grep -qw live"; do
        (( t < BOOT_TIMEOUT )) || { fail "the live session never started"; shot stuck-try; break; }
        sleep 3; t=$(( t + 3 ))
    done
    if ssh_guest "SG_CHECK_TIMEOUT=240 SG_CHECK_MUTANT=${SG_INSTALL_CHECK_MUTANT:-} runuser -u live -- /usr/bin/sg-session-check" \
            > "$ARTIFACTS/live-session-check.log" 2>&1; then
        pass "'Try Stained Glass OS' signs in to a working live desktop"
    else fail "the live desktop's session check: $(tail -5 "$ARTIFACTS/live-session-check.log")"; fi
    # the live account's profile: its own home, the usual folders, Firefox makes
    # its profile there and starts (i0708)
    out=$(ssh_guest "sh -s live" < "$HERE/test/profile-check.sh" 2>&1)
    echo "$out"
    echo "$out" | grep -q '^PASS  Firefox starts' && ! echo "$out" | grep -q '^FAIL' || RC=1
    # The live session's windows, as the live user: "TITLE PID" for each
    # window inside the desktop, the topmost first.
    ssh_guest "cat > /tmp/sg-gate-windows.sh" <<'EOS'
. /usr/lib/stained-glass/sg-common.sh
. "$(sg_session_env)"
export DISPLAY
d=$(xwininfo -root -children | grep -i 'shell - wine desktop' | awk '{print $1}' | head -1)
xwininfo -id "$d" -children | grep -o '^ *0x[0-9a-f]* "[^"]*"' | while read -r w t; do
    echo "$t $(xprop -id "$w" _NET_WM_PID 2>/dev/null | awk '{print $3}')"
done
EOS
    # The check leaves its 32-bit Notepad open, deliberately; its window must
    # be up when the check returns. In next33 it came up seconds later, over
    # the Setup opened next, and took the keys meant for Setup (i0637): the
    # check had taken the closing 64-bit Notepad's window for it.
    # (one ssh, the list kept: grep -q on the ssh's pipe ends it early, and
    # pipefail took that for a failure)
    wins=$(ssh_guest "pgrep -f 'syswow64.notepad\\.exe' | head -1; runuser -u live -- sh /tmp/sg-gate-windows.sh")
    np32=$(head -1 <<< "$wins")
    if [[ "$np32" =~ ^[0-9]+$ ]] && grep -q "Notepad\" $np32\$" <<< "$wins"; then
        pass "the session check returns with its 32-bit Notepad's window up (pid $np32), none still to come"
    else fail "the session check returned before its 32-bit Notepad's window was up (pid ${np32:-none}): $(grep -e Notepad -e Setup <<< "$wins" | tr '\n' ';')"; fi
    sleep 3; shot live-desktop
    # Both shortcuts start Setup (the desktop's is checked for its target).
    lnk='/var/lib/stained-glass/prefix/drive_c/users/Public/Desktop/Install Stained Glass OS.lnk'
    if ssh_guest "grep -aqF 'Z:\\usr\\libexec\\stained-glass\\sg-setup64.exe' '$lnk'"; then
        pass "the desktop shortcut points at Setup"
    else fail "the desktop shortcut's target"; fi
    # Setup opened the way a person opens it with Notepad in front: Start,
    # "install", Enter -- the shell starts it from its shortcut, for the
    # person who just typed, and it comes to the front. (Started from ssh it
    # was a program nobody asked for at that moment; Windows would leave such
    # a window behind the one being typed into.) The desktop icon itself is
    # under Notepad, and Win+D does not give the desktop the keyboard yet.
    qmp key meta_l; sleep 2
    qmp type install; sleep 2; shot setup-start-search
    qmp key ret
    if page welcome 2 90; then pass "Setup, opened from the Start menu (its shortcut), starts its bridge and opens in a window"; fi
    sleep 3; shot setup-windowed
    wins=$(ssh_guest "runuser -u live -- sh /tmp/sg-gate-windows.sh")
    top=$(grep -m1 -e 'Notepad' -e 'Stained Glass OS Setup' <<< "$wins")
    if [[ "$top" == '"Stained Glass OS Setup"'* ]]; then pass "Setup opens in front of the Notepad left open"
    else fail "Setup opened behind another window: in front is $top"; fi
    qmp key shift; sleep 1
    press_until start 2
    to_disk
    wait_logged 'selected Drive 0 Unallocated Space' 60
    sleep 2; shot setup-disk
    # New on the blank disk: Refresh, then New; the size offered is all of
    # it; Apply; and OK to the system partition it needs.
    qmp key tab; qmp key tab; qmp key ret
    sleep 2; shot setup-new
    qmp key ret                                   # Apply
    sleep 2; shot setup-new-system
    qmp key ret                                   # OK: additional partitions
    wait_logged 'selected Drive 0 Partition 2' 90 && pass "New on a blank disk made a system partition and the new one, and selected it"
    sleep 2; shot setup-after-new
    qmp key ret                                   # Next
    page ready 1
else
    press_until start 1 || fail "Setup's first page did not move on"
    to_disk
    if [[ "$SCENARIO" == dualtarget ]]; then
        # no unallocated space, and the only place holds a file system:
        # nothing preselected; chosen by hand, it is erased only after the
        # warning (which opens on No) is answered Yes
        wait_logged 'sg-setup: nothing preselected' 60 && pass "with no unallocated space nothing is preselected (never a partition that holds files)"
        sleep 2; shot setup-disk
        qmp key end                               # the leftover partition, the list's last row
        wait_logged 'selected Drive 0 Partition 4' 60 && pass "the leftover partition chosen by hand"
        sleep 1; qmp key ret                      # Next: the warning
        wait_logged 'confirm erase Drive 0 Partition 4' 60 && pass "...Next warns that everything on it will be erased"
        sleep 2; shot setup-erase-warning
        qmp key y                                 # Yes
        wait_logged 'erase Drive 0 Partition 4.*: yes' 60
    else
        wait_logged 'selected Drive 0 Unallocated Space' 60 && pass "the partitioner preselects the unallocated space beside Windows"
        sleep 2; shot setup-disk
        qmp key ret                               # Next
    fi
    page ready 1
fi
shot setup-ready
qmp key tab; qmp key ret                          # focus starts on Back; Tab to Install
log "installing onto /dev/$TGT_DEV as $OWNER, through Setup"
page installing 1
sleep 20; shot setup-installing
wait_install_done && shot setup-done
set -e
ssh_guest "journalctl -b -t sg-setup -t sg-installd --no-pager -o cat; journalctl -b -u 'sg-installd@*' --no-pager -o cat" \
    > "$ARTIFACTS/setup.log" 2>&1 || true
ssh_guest "sg-install --layout" > "$ARTIFACTS/layout-after.txt" 2>&1 || true
if grep -q 'page done$' "$ARTIFACTS/setup.log"; then
    pass "Setup installed Stained Glass OS"
else
    fail "Setup did not finish"; grep -E 'page|sg-installd|failed' "$ARTIFACTS/setup.log" | tail -20; exit 1
fi
# The mutant that proves the first-run setup is checked: the installed
# machine's marker removed, so its first boot goes straight to the login
# screen. SG_MUTANT_NO_OOBE=1 must make this gate fail.
if [[ "${SG_MUTANT_NO_OOBE:-0}" == 1 ]]; then
    ssh_guest "p=\$(lsblk -nrpo NAME,PARTTYPE /dev/$TGT_DEV | awk '\$2 == \"4f68bce3-e8cd-4db1-96e7-fbcaf984b709\" { print \$1 }' | head -1)
        m=\$(mktemp -d) && mount \$p \$m && rm -f \$m/etc/stained-glass/oobe.pending && umount \$m && echo 'MUTANT: removed the first-run marker'"
fi
qmp key ret                                       # Restart now
for _ in $(seq 1 60); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 2; done
if kill -0 "$QEMU_PID" 2>/dev/null; then
    fail "'Restart now' did not restart the machine"
    kill "$QEMU_PID" 2>/dev/null || true
else
    pass "'Restart now' restarts the machine"
fi
wait "$QEMU_PID" 2>/dev/null || true; QEMU_PID=""

# --- what else is on the disk: untouched ----------------------------------------
if [[ "$SCENARIO" != blank ]]; then
    tesp="$TARGET@@$((2048 * 512))"
    if [[ "$(mtype -i "$tesp" ::/EFI/Microsoft/Boot/bootmgfw.efi | sha256sum | cut -d' ' -f1)" == "$BOOTMGR_SUM" ]]; then
        pass "the Windows boot manager is byte-identical"
    else fail "the Windows boot manager changed"; fi
    if [[ "$(part_sum 2)" == "$MSR_SUM" && "$(part_sum 3)" == "$DATA_SUM" ]]; then
        pass "the reserved and data partitions are byte-identical"
    else fail "the reserved or data partition changed"; fi
    if [[ "$(for n in 1 2 3; do part_entry "$n"; done)" == "$ENTRIES_BEFORE" ]]; then
        pass "the existing partitions' table entries are unchanged"
    else fail "partition table entries changed: $(sfdisk -d "$TARGET")"; fi
    sfdisk -d "$TARGET" > "$ARTIFACTS/table-after.txt"
    if grep -qi 'type=BC13C2FF-59E6-4262-A352-B275FD6F7172' "$ARTIFACTS/table-after.txt" \
            && grep -qi 'type=4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709' "$ARTIFACTS/table-after.txt"; then
        pass "Setup made a boot partition and a root partition of its own (in the unallocated space, or the partition chosen)"
    else fail "new partitions: $(cat "$ARTIFACTS/table-after.txt")"; fi
    if ! mdir -i "$tesp" ::/stained-glass >/dev/null 2>&1 && ! mdir -i "$tesp" ::/debian >/dev/null 2>&1 \
            && [[ -z "$(mdir -i "$tesp" -b ::/loader/entries 2>/dev/null)" ]]; then
        pass "no kernels or boot entries in Windows' 100 MB system partition: only the boot loader"
    else fail "Windows' system partition holds our kernels: $(mdir -i "$tesp" -/ -b :: 2>&1 | head -20 | tr '\n' ' ')"; fi
    if mtype -i "$tesp" ::/loader/loader.conf 2>/dev/null | grep -q '^timeout 5'; then
        pass "with Windows on the disk, the boot menu is shown"
    else fail "loader.conf: $(mtype -i "$tesp" ::/loader/loader.conf 2>&1)"; fi
fi

# --- the installed disk, alone ------------------------------------------------
log "booting the installed disk alone, signing in as $OWNER"
POST_CHECK="set -e
[ \"\$(hostname)\" = sg-installed ] && echo 'PASS  hostname is the one chosen' || { echo 'FAIL  hostname'; exit 1; }
[ \"\$(cat /etc/machine-id)\" != '$LIVE_MACHINE_ID' ] && [ -s /etc/machine-id ] && echo 'PASS  a machine id of its own' || { echo 'FAIL  machine id'; exit 1; }
sz=\$(df -B1 --output=size / | tail -1); [ \"\$sz\" -gt 12000000000 ] && echo \"PASS  the root fills its partition (\$sz bytes)\" || { echo \"FAIL  root size (\$sz)\"; exit 1; }
grep -q 'root=PARTUUID=' /proc/cmdline && [ \"\$(findmnt -n -o PARTUUID /)\" = \"\$(sed -n 's/.*root=PARTUUID=\\([^ ]*\\).*/\\1/p' /proc/cmdline)\" ] && echo 'PASS  the root is named on the kernel command line, and it is the one mounted' || { echo 'FAIL  root= on the command line'; cat /proc/cmdline; exit 1; }
grep -q 'root=PARTUUID=' /etc/kernel/cmdline && echo 'PASS  later kernels get the same command line' || { echo 'FAIL  /etc/kernel/cmdline'; exit 1; }
[ \"\$(findmnt -n -o FSTYPE /)\" = btrfs ] && [ \"\$(findmnt -n -o FSROOT /)\" = /@ ] && grep -qw 'rootflags=subvol=@' /proc/cmdline && grep -qw 'rootflags=subvol=@' /etc/kernel/cmdline && echo 'PASS  the system drive is btrfs, the system its @ subvolume (rootflags=subvol=@, for later kernels too)' || { echo 'FAIL  the root is not btrfs @'; findmnt /; exit 1; }
for m in /home:@home /var/log:@var-log /var/cache:@var-cache /var/tmp:@var-tmp /var/lib/stained-glass/prefix:@prefix; do [ \"\$(findmnt -n -o FSTYPE,FSROOT \${m%%:*} | tr -s ' ')\" = \"btrfs /\${m#*:}\" ] || { echo \"FAIL  \${m%%:*} is not the subvolume \${m#*:}\"; findmnt \${m%%:*}; exit 1; }; done; echo 'PASS  homes, logs, caches, temporary files and the Windows programs prefix are subvolumes of their own (restore points leave them alone), in the same partition'
[ \"\$(findmnt -n -o UUID /)\" = \"\$(findmnt -n -o UUID /home)\" ] && [ \"\$(stat -c %a /var/tmp)\" = 1777 ] && echo 'PASS  one file system, one pool of free space; /var/tmp keeps its sticky bit' || { echo 'FAIL  not one file system, or /var/tmp mode'; exit 1; }
ls /boot /efi /xbootldr >/dev/null 2>&1 || true; ! ls /boot/loader/entries/ /efi/loader/entries/ /xbootldr/loader/entries/ 2>/dev/null | grep -q -- -live.conf && echo 'PASS  no live entry on the installed machine' || { echo 'FAIL  live entry left behind'; exit 1; }
[ \"\$(findmnt -n -o FSTYPE --target /boot)\" != vfat ] && ls /boot/vmlinuz-* >/dev/null 2>&1 && grep -q '^BOOT_ROOT=/' /etc/kernel/install.conf && grep -qx layout=bls /etc/kernel/install.conf && echo 'PASS  /boot is on the root file system with Debian'\"'\"'s kernels; kernel-install writes entries into the boot partition (BOOT_ROOT)' || { echo 'FAIL  the boot layout'; findmnt --target /boot; cat /etc/kernel/install.conf; exit 1; }
! getent passwd sguser >/dev/null && echo 'PASS  no lab account' || { echo 'FAIL  lab account left behind'; exit 1; }
! getent passwd live >/dev/null && ! systemctl is-active --quiet sg-live.service && [ ! -e /run/stained-glass-setup/installd.sock ] && echo 'PASS  no live account and no installer service' || { echo 'FAIL  live pieces on the installed machine'; exit 1; }
id -nG $OWNER | tr ' ' '\\n' | grep -qx sg-admins && echo 'PASS  the owner is an administrator' || { echo 'FAIL  owner not in sg-admins'; exit 1; }
[ -s /etc/ssh/ssh_host_ed25519_key ] && echo 'PASS  ssh host keys generated on this machine' || { echo 'FAIL  no host keys'; exit 1; }
grep -q freesoft.page/apt /etc/apt/sources.list.d/stained-glass.sources && [ -s /usr/share/keyrings/stained-glass-archive-keyring.gpg ] && [ -f /etc/apt/sources.list.d/debian.sources ] && echo 'PASS  Debian and the Stained Glass OS repository, with its key, are the package sources' || { echo 'FAIL  package sources'; exit 1; }
dpkg -s wine-sg sg-session >/dev/null 2>&1 && echo 'PASS  wine-sg and sg-session are installed packages' || { echo 'FAIL  packages'; exit 1; }
grep -q 'non-free non-free-firmware' /etc/apt/sources.list.d/debian.sources && echo 'PASS  the installed machine has Debian non-free and non-free-firmware' || { echo 'FAIL  non-free sources'; exit 1; }
t=0; while [ -e /etc/stained-glass/drivers.pending ] && [ \$t -lt 180 ]; do sleep 5; t=\$((t + 5)); done
[ ! -e /etc/stained-glass/drivers.pending ] && journalctl -b -u sg-drivers --no-pager -o cat | grep -q 'needs no third-party drivers' && echo 'PASS  third-party drivers, chosen in Setup, were settled at the first boot (this VM needs none)' || { echo 'FAIL  sg-drivers at the first boot'; journalctl -b -u sg-drivers --no-pager -o cat | tail -5; exit 1; }
printf '0000:01:00.0 10de 1c82 030000\\n' > /tmp/pci-current; printf '0000:01:00.0 10de 1180 030000\\n' > /tmp/pci-kepler; printf '0000:00:01.0 1af4 1050 030000\\n' > /tmp/pci-none
cur=\$(SG_DRIVERS_PCI=/tmp/pci-current sg-drivers --list | cut -f4); kep=\$(SG_DRIVERS_PCI=/tmp/pci-kepler sg-drivers --list | cut -f4); none=\$(SG_DRIVERS_PCI=/tmp/pci-none sg-drivers --list | cut -f4)
[ \"\$cur\" = 'nvidia-driver firmware-misc-nonfree linux-image-amd64 linux-headers-amd64' ] && [ \"\$kep\" = - ] && [ -z \"\$none\" ] && echo 'PASS  Debian nvidia-detect chooses: a GeForce GTX 1050 Ti gets nvidia-driver; a Kepler card nothing (nouveau stays); no NVIDIA card nothing' || { echo \"FAIL  driver choice: current='\$cur' kepler='\$kep' none='\$none'\"; exit 1; }
if timeout 300 apt-get -q update >/tmp/apt-update.log 2>&1; then
    rec=\$(SG_DRIVERS_PCI=/tmp/pci-current sg-drivers --recommended)
    apt-get -q -s install \$rec >/tmp/apt-sim.log 2>&1 && grep -q '^Inst nvidia-driver ' /tmp/apt-sim.log && grep -q '^Inst nvidia-kernel-dkms ' /tmp/apt-sim.log && echo \"PASS  apt resolves the NVIDIA set against the archive (\$rec; DKMS module included)\" || { echo 'FAIL  apt cannot resolve the NVIDIA set'; tail -15 /tmp/apt-sim.log; exit 1; }
else echo 'SKIP  the archive is unreachable from the VM: apt resolution not checked'; fi"
if [[ "${SG_BASIC_DISPLAY:-0}" == 1 ]]; then
    # the installed machine on the Basic Display Adapter: no DRM device, the
    # first-run setup, login screen and desktop drawn by sg-basic-displayd,
    # and no compositor waited ten seconds for a GPU first (sg-session's
    # sg_basic_display_env)
    POST_CHECK="$POST_CHECK
[ ! -e /dev/dri ] && [ -e /dev/fb0 ] && journalctl -b -u sg-basic-display --no-pager -o cat | grep -q draws && echo 'PASS  the installed machine draws on the firmware framebuffer (Basic Display Adapter), no DRM device' || { echo 'FAIL  not on the basic display'; ls /dev/dri; exit 1; }
w=\$(journalctl -b --no-pager -o cat | grep -cE '[0-9]{2}:[0-9]{2}:([0-9][1-9]|[1-9][0-9])\\.[0-9]+ .*No GPU can be used' || true); a=\$(journalctl -b --no-pager -o cat | grep -c 'the Basic Display Adapter at once' || true)
[ \"\$w\" = 0 ] && [ \"\$a\" -ge 1 ] && echo \"PASS  the first-run setup, the login screen and the session went to it at once (\$a starts, none waited ten seconds for a GPU)\" || { echo \"FAIL  compositors waited ten seconds for a GPU: \$w waits, \$a at once\"; journalctl -b --no-pager -o short-monotonic | grep -e 'No GPU can be used' -e 'at once' | head; exit 1; }"
fi
if [[ "$SCENARIO" != blank ]]; then
    POST_CHECK="$POST_CHECK
ls /xbootldr >/dev/null; [ \"\$(lsblk -n -o PARTTYPE \"\$(findmnt -n -o SOURCE -t vfat /xbootldr)\")\" = bc13c2ff-59e6-4262-a352-b275fd6f7172 ] && grep -qx BOOT_ROOT=/xbootldr /etc/kernel/install.conf && echo 'PASS  the kernels are on its own boot partition (/xbootldr), not in Windows'\"'\"' system partition' || { echo 'FAIL  /xbootldr'; findmnt /xbootldr; exit 1; }
[ -f /efi/EFI/Microsoft/Boot/bootmgfw.efi ] && echo 'PASS  the Windows boot manager is still in the system partition' || { echo 'FAIL  bootmgfw.efi'; exit 1; }"
else
    POST_CHECK="$POST_CHECK
ls /efi >/dev/null; [ -d /efi/stained-glass ] && [ -f /efi/loader/loader.conf ] && grep -qx BOOT_ROOT=/efi /etc/kernel/install.conf && echo 'PASS  the kernels are in the system partition (/efi) under its own name' || { echo 'FAIL  /efi layout'; ls -R /efi | head -20; exit 1; }"
fi

# The first-run setup's choices, as the owner's session got them at the first
# sign-in: the region's format (wine-sg 0168 keeps it), the country, the
# layouts Windows programs see, the per-user privacy switches; and the
# session's compositor with both layouts.
read -r -d '' OOBE_POST <<'EOS' || true
q() { runuser -u "$O" -- sh -c '. /usr/lib/stained-glass/sg-common.sh; . "$(sg_session_env)"; export DISPLAY XDG_RUNTIME_DIR WAYLAND_DISPLAY WINEPREFIX; sg_wine_env; wine reg query "$1" /v "$2" 2>/dev/null' sh "$1" "$2" | tr -d '\r' | awk -v v="$2" '$1 == v { print $3 }'; }
intl='HKCU\Control Panel\International'
r="$(q "$intl" LocaleName) $(q "$intl" sShortDate) $(q "$intl\Geo" Nation)"
[ "$r" = "en-GB dd/MM/yyyy 242" ] && echo "PASS  the owner's region from the first-run setup: en-GB formats (dd/MM/yyyy), country 242" || { echo "FAIL  the owner's region: '$r'"; exit 1; }
cs='HKCU\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore'
# As Windows writes them: the en-GB language's input methods, the US keyboard
# substituted for its plain id and the German one for d0010809 (sg-session 300)
kl='HKCU\Keyboard Layout'
r="$(q "$kl\Preload" 1) $(q "$kl\Preload" 2) $(q "$kl\Substitutes" 00000809) $(q "$kl\Substitutes" d0010809) $(q "$cs\location" Value) $(q "$cs\microphone" Value)"
[ "$r" = "00000809 d0010809 00000409 00000407 Allow Allow" ] && echo "PASS  the owner's keyboard layouts (US, German, as the en-GB language's input methods) and privacy switches (location, microphone) from the first-run setup" || { echo "FAIL  the owner's layouts/privacy: '$r'"; exit 1; }
ok=0; for p in $(pgrep -u "$O" -x sg-compositor); do tr '\0' '\n' < /proc/$p/environ | grep -qx 'XKB_DEFAULT_LAYOUT=us,de' && ok=1; done
[ "$ok" = 1 ] && echo "PASS  the owner's session runs with both keyboard layouts" || { echo "FAIL  the session's compositor has no XKB_DEFAULT_LAYOUT=us,de"; exit 1; }
EOS
POST_CHECK="$POST_CHECK
O=$OWNER
$OOBE_POST"

set +e
SG_IMAGE="$TARGET" SG_LOGIN_USER="$OWNER" SG_LOGIN_PASSWORD_FILE="$OWNER_PASS_FILE" SG_PRE_LOGIN="$HERE/test/oobe-walk.sh" \
    SG_POST_CHECK="$POST_CHECK" SG_SSH_PORT="$SSH_PORT" "$HERE/test/boot-test.sh"
BRC=$?
set -e
[[ $BRC -eq 0 ]] || RC=1

echo
if [[ $RC -eq 0 ]]; then log "GATE PASS"; else log "GATE FAIL"; fi
exit $RC
