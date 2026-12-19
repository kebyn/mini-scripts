#!/usr/bin/env bash
# Offline regression test suite for sandbox.sh (no KVM, root, or network required).
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX="$SCRIPT_DIR/sandbox.sh"
TEMPLATE="$SCRIPT_DIR/user-data.yaml.tmpl"
GITIGNORE="$SCRIPT_DIR/.gitignore"

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

assert_eq() {
    local actual="$1" expected="$2" msg="$3"
    if [ "$actual" = "$expected" ]; then
        ok "$msg"
    else
        fail "$msg (expected: '$expected', actual: '$actual')"
    fi
}

assert_ne() {
    local a="$1" b="$2" msg="$3"
    if [ "$a" != "$b" ]; then
        ok "$msg"
    else
        fail "$msg (both were: '$a')"
    fi
}

TMPD="$(mktemp -d)"
trap 'rm -rf -- "$TMPD"' EXIT

printf '==> 1. Syntax, template parity, and .gitignore\n'
if bash -n "$SANDBOX"; then
    ok "bash -n sandbox.sh"
else
    fail "bash -n sandbox.sh"
fi

# Extract embedded user-data template and verify byte-for-byte parity
awk '
    /^write_embedded_user_data\(\)/ { in_fn=1; next }
    in_fn && /cat <<'\''EOF'\''/ { printing=1; next }
    printing && /^EOF$/ { exit }
    printing { print }
' "$SANDBOX" > "$TMPD/embedded.tmpl"

if diff -u "$TEMPLATE" "$TMPD/embedded.tmpl" >/dev/null; then
    ok "embedded user-data matches user-data.yaml.tmpl"
else
    fail "embedded user-data differs from user-data.yaml.tmpl"
fi

if grep -qx '/ch-stderr.log' "$GITIGNORE" \
    && grep -qx '/fc-stderr.log' "$GITIGNORE" \
    && grep -qx '/vm.pid.meta' "$GITIGNORE" \
    && grep -qx '/qemu.pid.meta' "$GITIGNORE" \
    && grep -qx '/net.mode' "$GITIGNORE" \
    && grep -qx '/.lock' "$GITIGNORE"; then
    ok ".gitignore covers runtime logs, pid meta, net.mode and .lock"
else
    fail ".gitignore missing runtime entries"
fi

SMOKE="$SCRIPT_DIR/scripts/smoke-ch-passt.sh"
if [ -x "$SMOKE" ] && bash -n "$SMOKE"; then
    ok "smoke-ch-passt.sh exists, is executable, and passes bash -n"
else
    fail "smoke-ch-passt.sh missing, not executable, or syntax error"
fi

SYNC_TMPL="$SCRIPT_DIR/scripts/sync-embedded-template.sh"
if [ -x "$SYNC_TMPL" ] && bash -n "$SYNC_TMPL" && "$SYNC_TMPL" --check >/dev/null 2>&1; then
    ok "sync-embedded-template.sh is executable, valid, and repo template is in sync"
else
    fail "sync-embedded-template.sh check failed"
fi

SYNC_TEST_DIR="$TMPD/sync-test"
mkdir -p "$SYNC_TEST_DIR"
cp "$SANDBOX" "$SYNC_TEST_DIR/sandbox.sh"
cp "$TEMPLATE" "$SYNC_TEST_DIR/user-data.yaml.tmpl"
printf '\n# drift\n' >> "$SYNC_TEST_DIR/user-data.yaml.tmpl"
if ! "$SYNC_TMPL" --check --sandbox "$SYNC_TEST_DIR/sandbox.sh" --template "$SYNC_TEST_DIR/user-data.yaml.tmpl" >/dev/null 2>&1; then
    if "$SYNC_TMPL" --sandbox "$SYNC_TEST_DIR/sandbox.sh" --template "$SYNC_TEST_DIR/user-data.yaml.tmpl" >/dev/null 2>&1 \
        && "$SYNC_TMPL" --check --sandbox "$SYNC_TEST_DIR/sandbox.sh" --template "$SYNC_TEST_DIR/user-data.yaml.tmpl" >/dev/null 2>&1; then
        ok "sync-embedded-template.sh detects drift and syncs embedded copy cleanly"
    else
        fail "sync-embedded-template.sh failed to repair drifted copy"
    fi
else
    fail "sync-embedded-template.sh failed to detect drift"
fi

# sync-embedded-template.sh must refuse a standalone EOF line without modifying sandbox.sh
cp "$SANDBOX" "$SYNC_TEST_DIR/sandbox-eof.sh"
cp "$TEMPLATE" "$SYNC_TEST_DIR/eof.tmpl"
printf '\nEOF\n' >> "$SYNC_TEST_DIR/eof.tmpl"
if ! "$SYNC_TMPL" --check --sandbox "$SYNC_TEST_DIR/sandbox-eof.sh" --template "$SYNC_TEST_DIR/eof.tmpl" >/dev/null 2>&1 \
    && ! "$SYNC_TMPL" --sandbox "$SYNC_TEST_DIR/sandbox-eof.sh" --template "$SYNC_TEST_DIR/eof.tmpl" >/dev/null 2>&1 \
    && cmp -s "$SANDBOX" "$SYNC_TEST_DIR/sandbox-eof.sh"; then
    ok "sync-embedded-template.sh rejects standalone EOF line without modifying sandbox.sh"
else
    fail "sync-embedded-template.sh allowed standalone EOF line or modified sandbox.sh"
fi

printf '==> 2. Sourcing helper functions for unit tests\n'
# Build a sourceable library version (everything before the CLI pre-scan).
awk '/^# Pre-scan --lang/{exit} {print}' "$SANDBOX" > "$TMPD/sandbox_lib.sh"
# shellcheck source=/dev/null
source "$TMPD/sandbox_lib.sh"

# mvm_net_names: distinct subnets/MACs and trailing slash normalization
mvm_net_names "/data/vm-alpha"
br1="$MVM_BRIDGE"; tap1="$MVM_TAP"; ip1="$MVM_GUEST_IP"; net1="$MVM_NETWORK"; mac1="$MVM_GUEST_MAC"
mvm_net_names "/data/vm-alpha/"
assert_eq "$MVM_BRIDGE" "$br1" "mvm_net_names normalizes trailing slash (bridge)"
assert_eq "$MVM_GUEST_IP" "$ip1" "mvm_net_names normalizes trailing slash (guest IP)"
mvm_net_names "/data/vm-beta"
br2="$MVM_BRIDGE"; tap2="$MVM_TAP"; ip2="$MVM_GUEST_IP"; net2="$MVM_NETWORK"; mac2="$MVM_GUEST_MAC"
assert_ne "$br1" "$br2" "distinct VM_DIR gets distinct bridge"
assert_ne "$tap1" "$tap2" "distinct VM_DIR gets distinct tap"
assert_ne "$ip1" "$ip2" "distinct VM_DIR gets distinct guest IP"
assert_ne "$net1" "$net2" "distinct VM_DIR gets distinct subnet"
assert_ne "$mac1" "$mac2" "distinct VM_DIR gets distinct MAC"
if [[ "$mac1" =~ ^52:54:00:[0-9a-f]{2}:[0-9a-f]{2}:[0-9a-f]{2}$ ]]; then
    ok "derived MAC uses valid locally-administered unicast format ($mac1)"
else
    fail "invalid MAC format: $mac1"
fi

# mvm_resolve_free_subnet collision rollover & exhaustion
SUBNET_MOCK="$TMPD/subnet-mock"
SUBNET_FULL="$TMPD/subnet-full"
mkdir -p "$SUBNET_MOCK" "$SUBNET_FULL"
mvm_net_names "/data/vm-alpha"
base_oct="$MVM_OCTET"
next_oct=$(( (base_oct % 254) + 1 ))
cat > "$SUBNET_MOCK/ip" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-4" ] && [ "\${2:-}" = "route" ]; then
    echo "10.233.${base_oct}.0/24 dev sbdeadbeef proto kernel scope link"
fi
EOF
cat > "$SUBNET_FULL/ip" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-4" ] && [ "${2:-}" = "route" ]; then
    for o in $(seq 1 254); do
        echo "10.233.${o}.0/24 dev sb00000000 proto kernel scope link"
    done
fi
EOF
chmod +x "$SUBNET_MOCK/ip" "$SUBNET_FULL/ip"
PATH="$SUBNET_MOCK:$PATH" mvm_resolve_free_subnet >/dev/null
assert_eq "$MVM_OCTET" "$next_oct" "mvm_resolve_free_subnet rolls over past occupied subnet"
assert_eq "$MVM_BRIDGE_IP" "10.233.${next_oct}.1" "mvm_resolve_free_subnet updates bridge IP"
assert_eq "$MVM_GUEST_IP" "10.233.${next_oct}.2" "mvm_resolve_free_subnet updates guest IP"
assert_eq "$MVM_NETWORK" "10.233.${next_oct}.0/24" "mvm_resolve_free_subnet updates CIDR"
if ! ( PATH="$SUBNET_FULL:$PATH" mvm_resolve_free_subnet ) >/dev/null 2>&1; then
    ok "mvm_resolve_free_subnet fails cleanly when all 254 subnets are occupied"
else
    fail "mvm_resolve_free_subnet succeeded despite all subnets occupied"
fi

# probe_host
# shellcheck disable=SC2034
BIND_ADDR=""
assert_eq "$(probe_host)" "127.0.0.1" "probe_host empty -> 127.0.0.1"
assert_eq "$(probe_host "0.0.0.0")" "127.0.0.1" "probe_host 0.0.0.0 -> 127.0.0.1"
assert_eq "$(probe_host "::")" "::1" "probe_host :: -> ::1"
assert_eq "$(probe_host "[::1]")" "::1" "probe_host [::1] strips brackets -> ::1"
assert_eq "$(probe_host "::1")" "::1" "probe_host ::1 -> ::1"
assert_eq "$(probe_host "192.168.10.2")" "192.168.10.2" "probe_host IPv4 passthrough"

# microvm_parse_cmdline & ensure_microvm_cmdline_flags
cat > "$TMPD/grub.dump" <<'EOF'
###FILE:/boot/grub/grub.cfg
menuentry 'Debian' {
    linux /boot/vmlinuz-6.12.0 root=UUID=abc-123 ro console=ttyS0,115200n8 quiet
}
EOF
cmd_grub="$(microvm_parse_cmdline "$TMPD/grub.dump" "/boot/vmlinuz-6.12.0" "abc-123" "ext4")"
assert_eq "$cmd_grub" "root=UUID=abc-123 ro console=ttyS0,115200n8 quiet ds=nocloud" \
    "microvm_parse_cmdline does not duplicate console=ttyS0 when console=ttyS0,115200n8 exists"

cat > "$TMPD/bls.dump" <<'EOF'
###FILE:/boot/loader/entries/rocky.conf
title Rocky Linux 10
linux /vmlinuz-6.12.0-55.el10.x86_64
options root=/dev/mapper/rl-root ro crashkernel=auto
EOF
cmd_bls="$(microvm_parse_cmdline "$TMPD/bls.dump" "/boot/vmlinuz-6.12.0-55.el10.x86_64" "def-456" "xfs")"
assert_eq "$cmd_bls" "root=/dev/mapper/rl-root ro crashkernel=auto console=ttyS0 ds=nocloud" \
    "microvm_parse_cmdline parses BLS entries"

: > "$TMPD/empty.dump"
cmd_fb="$(microvm_parse_cmdline "$TMPD/empty.dump" "/boot/vmlinuz-6.12" "111-222" "ext4")"
assert_eq "$cmd_fb" "root=UUID=111-222 ro rootfstype=ext4 console=ttyS0 ds=nocloud" \
    "microvm_parse_cmdline fallback when no bootconfig found"

assert_eq "$(ensure_microvm_cmdline_flags "root=/dev/vda1 console=ttyS0 ds=nocloud-net")" \
    "root=/dev/vda1 console=ttyS0 ds=nocloud-net" \
    "ensure_microvm_cmdline_flags avoids duplicate console and ds flags"

# prepare_microvm_boot with manual --kernel + --kernel-cmdline (no initrd, no guestfish)
printf 'fake-kernel' > "$TMPD/vmlinux"
prepare_microvm_boot "$TMPD/unused.img" "$TMPD/cache" "$TMPD/vmlinux" "" "root=/dev/vda1 rw console=ttyS0"
assert_eq "$MICROVM_KERNEL" "$TMPD/vmlinux" "prepare_microvm_boot accepts manual kernel without initrd"
assert_eq "$MICROVM_INITRD" "" "prepare_microvm_boot leaves initrd empty when omitted"
assert_eq "$MICROVM_CMDLINE" "root=/dev/vda1 rw console=ttyS0 ds=nocloud" "prepare_microvm_boot deduplicates manual cmdline"

# bootstrap_installed_ok dot-escaping check
cat > "$TMPD/mock-qemu-bad" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "QEMU emulator version 11x1x2"; else echo "passt"; fi
EOF
cat > "$TMPD/mock-qemu-good" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then echo "QEMU emulator version 11.1.2"; else echo "passt"; fi
EOF
chmod +x "$TMPD/mock-qemu-bad" "$TMPD/mock-qemu-good"
# shellcheck disable=SC2034
BOOT_VER="11.1.2"
# shellcheck disable=SC2034
BOOT_QEMU_BIN="$TMPD/mock-qemu-bad"
if ! bootstrap_installed_ok; then
    ok "bootstrap_installed_ok rejects non-dot match (11x1x2)"
else
    fail "bootstrap_installed_ok falsely matched 11x1x2 for 11.1.2"
fi
# shellcheck disable=SC2034
BOOT_QEMU_BIN="$TMPD/mock-qemu-good"
if bootstrap_installed_ok; then
    ok "bootstrap_installed_ok accepts exact version (11.1.2)"
else
    fail "bootstrap_installed_ok rejected exact version 11.1.2"
fi

# Safe pubkey substitution with special sed characters (& and |)
special_pub='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest user|a&b/c'
PUBKEY="$special_pub" awk '{
    while ((idx = index($0, "__SSH_PUBKEY__")) > 0) {
        $0 = substr($0, 1, idx - 1) ENVIRON["PUBKEY"] substr($0, idx + 14)
    }
    print
}' "$TEMPLATE" > "$TMPD/rendered-special.yaml"
if grep -qF "      - ${special_pub}" "$TMPD/rendered-special.yaml"; then
    ok "awk pubkey substitution preserves | and & literally"
else
    fail "awk pubkey substitution corrupted special characters"
fi

# Item 1: bootstrap_check_passt_vhost_user probing
PCHECK_GOOD="$TMPD/pcheck-good"
PCHECK_OLD="$TMPD/pcheck-old"
PCHECK_EMPTY="$TMPD/pcheck-empty"
mkdir -p "$PCHECK_GOOD" "$PCHECK_OLD" "$PCHECK_EMPTY"
cat > "$PCHECK_GOOD/passt" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "passt 2025_05_01.abcdef" ;;
    --help)    echo "Usage: passt [--vhost-user]" ;;
esac
EOF
cat > "$PCHECK_OLD/passt" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --version) echo "passt 2023_01_01.old" ;;
    --help)    echo "Usage: passt [--foreground]" ;;
esac
EOF
chmod +x "$PCHECK_GOOD/passt" "$PCHECK_OLD/passt"
if PATH="$PCHECK_GOOD:$PATH" bootstrap_check_passt_vhost_user >/dev/null 2>&1; then
    ok "bootstrap_check_passt_vhost_user passes when passt supports --vhost-user"
else
    fail "bootstrap_check_passt_vhost_user rejected passt with --vhost-user"
fi
if ! PATH="$PCHECK_OLD:$PATH" bootstrap_check_passt_vhost_user >/dev/null 2>&1; then
    ok "bootstrap_check_passt_vhost_user warns and returns non-zero when --vhost-user missing"
else
    fail "bootstrap_check_passt_vhost_user accepted passt without --vhost-user"
fi
if ! PATH="$PCHECK_EMPTY" bootstrap_check_passt_vhost_user >/dev/null 2>&1; then
    ok "bootstrap_check_passt_vhost_user warns and returns non-zero when passt missing"
else
    fail "bootstrap_check_passt_vhost_user returned 0 with no passt binary"
fi

# Regression: passt_version_string falls back cleanly when passt --version emits nothing on non-TTY
PVER_SILENT="$TMPD/pver-silent"
mkdir -p "$PVER_SILENT"
printf '#!/usr/bin/env bash\nexit 0\n' > "$PVER_SILENT/passt"
printf '#!/usr/bin/env bash\necho "passt 9.9.9-mock"\n' > "$PVER_SILENT/dpkg-query"
chmod +x "$PVER_SILENT/passt" "$PVER_SILENT/dpkg-query"
assert_eq "$(PATH="$PVER_SILENT:$PATH" passt_version_string)" "passt 9.9.9-mock" \
    "passt_version_string falls back to dpkg-query when piped passt --version is empty"

# Regression: prepare_microvm_boot surfaces guestfish stderr instead of swallowing it
GF_FAIL_DIR="$TMPD/gf-fail"
mkdir -p "$GF_FAIL_DIR"
cat > "$GF_FAIL_DIR/guestfish" <<'EOF'
#!/usr/bin/env bash
echo "libguestfs: error: XDG_RUNTIME_DIR not writable" >&2
exit 1
EOF
chmod +x "$GF_FAIL_DIR/guestfish"
printf 'fake-img' > "$GF_FAIL_DIR/test.qcow2"
gf_err_out="$( ( PATH="$GF_FAIL_DIR:$PATH" prepare_microvm_boot "$GF_FAIL_DIR/test.qcow2" "$GF_FAIL_DIR/cache" "" "" "" ) 2>&1 || true )"
if printf '%s\n' "$gf_err_out" | grep -q 'XDG_RUNTIME_DIR not writable'; then
    ok "prepare_microvm_boot surfaces guestfish stderr on startup failure"
else
    fail "prepare_microvm_boot swallowed guestfish stderr: $gf_err_out"
fi

# Item 2: start_passt_vhost_user happy path, post-socket crash, and bind error
PVU_GOOD="$TMPD/pvu-good"
PVU_CRASH="$TMPD/pvu-crash"
PVU_BIND="$TMPD/pvu-bind"
mkdir -p "$PVU_GOOD" "$PVU_CRASH" "$PVU_BIND"
cat > "$PVU_GOOD/passt" <<'EOF'
#!/usr/bin/env bash
sock=""
while [ $# -gt 0 ]; do
    case "$1" in
        --socket) sock="$2"; shift 2 ;;
        *) shift ;;
    esac
done
exec python3 - "$sock" <<'PY'
import os, signal, socket, sys, time
p = sys.argv[1]
if os.path.exists(p):
    os.unlink(p)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(1)
def bye(*_):
    s.close()
    sys.exit(0)
signal.signal(signal.SIGTERM, bye)
while True:
    time.sleep(0.5)
PY
EOF
cat > "$PVU_CRASH/passt" <<'EOF'
#!/usr/bin/env bash
sock=""
while [ $# -gt 0 ]; do
    case "$1" in
        --socket) sock="$2"; shift 2 ;;
        *) shift ;;
    esac
done
python3 - "$sock" <<'PY'
import os, socket, sys
p = sys.argv[1]
if os.path.exists(p):
    os.unlink(p)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(1)
s.close()
PY
exit 1
EOF
cat > "$PVU_BIND/passt" <<'EOF'
#!/usr/bin/env bash
echo "Failed to bind port 8022: Address already in use" >&2
sleep 10
EOF
chmod +x "$PVU_GOOD/passt" "$PVU_CRASH/passt" "$PVU_BIND/passt"

PVU_DIR="$TMPD/pvu-vm"
if PATH="$PVU_GOOD:$PATH" start_passt_vhost_user "$PVU_DIR" 1450 "127.0.0.1" 18022 18080 18443; then
    pvu_pgid="$(read_pid_meta_field "$PVU_DIR/net/passt.pid.meta" pgid)"
    pvu_state="$(pid_file_state "$PVU_DIR/net/passt.pid")"
    if [ "$pvu_state" = alive ] && [ "$pvu_pgid" = "1" ] && [ -S "$PVU_DIR/net/passt.sock" ]; then
        ok "start_passt_vhost_user starts daemon, creates socket, records pgid=1"
    else
        fail "start_passt_vhost_user state wrong (state=$pvu_state pgid=$pvu_pgid)"
    fi
    cleanup_tap_network "$PVU_DIR"
    if [ ! -d "$PVU_DIR/net" ]; then
        ok "cleanup_tap_network terminates passt and removes net dir"
    else
        fail "cleanup_tap_network left net dir behind"
    fi
else
    fail "start_passt_vhost_user happy path failed"
    cleanup_tap_network "$PVU_DIR"
fi

if ! ( PATH="$PVU_CRASH:$PATH" start_passt_vhost_user "$TMPD/pvu-crash-vm" 1450 "127.0.0.1" 18022 18080 18443 ) >/dev/null 2>&1; then
    ok "start_passt_vhost_user detects post-socket crash"
else
    fail "start_passt_vhost_user missed post-socket crash"
    cleanup_tap_network "$TMPD/pvu-crash-vm"
fi

t_start=$SECONDS
if ! ( PATH="$PVU_BIND:$PATH" start_passt_vhost_user "$TMPD/pvu-bind-vm" 1450 "127.0.0.1" 18022 18080 18443 ) >/dev/null 2>&1; then
    t_elapsed=$(( SECONDS - t_start ))
    if [ "$t_elapsed" -lt 4 ] && [ ! -d "$TMPD/pvu-bind-vm/net" ]; then
        ok "start_passt_vhost_user fails fast on bind error and cleans up (${t_elapsed}s)"
    else
        fail "start_passt_vhost_user bind error too slow or dirty (${t_elapsed}s)"
    fi
else
    fail "start_passt_vhost_user ignored bind error"
    cleanup_tap_network "$TMPD/pvu-bind-vm"
fi

# Item 2: check_port_free /dev/tcp fallback when ss is absent
NOSS_BIN="$TMPD/noss-bin"
mkdir -p "$NOSS_BIN"
for cmd in bash timeout awk grep; do
    p="$(command -v "$cmd" || true)"
    [ -n "$p" ] && ln -sf "$p" "$NOSS_BIN/$cmd"
done
if ! PATH="$NOSS_BIN" command -v ss >/dev/null 2>&1; then
    port_file="$TMPD/listen.port"
    python3 - "$port_file" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(5)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
try:
    while True:
        try:
            c, _ = s.accept()
            c.close()
        except OSError:
            break
finally:
    s.close()
PY
    lpid=$!
    for _ in $(seq 1 30); do
        [ -s "$port_file" ] && break
        sleep 0.05
    done
    listen_port="$(cat "$port_file" 2>/dev/null || true)"
    if [ -n "$listen_port" ] && ! PATH="$NOSS_BIN" check_port_free "$listen_port" "127.0.0.1" >/dev/null 2>&1; then
        ok "check_port_free /dev/tcp fallback detects busy port without ss"
    else
        fail "check_port_free /dev/tcp fallback missed busy port ($listen_port)"
    fi
    kill -TERM "$lpid" 2>/dev/null || true
    wait "$lpid" 2>/dev/null || true
    if [ -n "$listen_port" ] && PATH="$NOSS_BIN" check_port_free "$listen_port" "127.0.0.1" >/dev/null 2>&1; then
        ok "check_port_free /dev/tcp fallback accepts free port without ss"
    else
        fail "check_port_free /dev/tcp fallback rejected free port ($listen_port)"
    fi
else
    fail "could not exclude ss from NOSS_BIN PATH"
fi

# Item 3: PID identity tracking, reuse protection, and pgid gating
PID_TEST_DIR="$TMPD/pid-tests"
mkdir -p "$PID_TEST_DIR"
sleep 30 &
spid=$!
pf="$PID_TEST_DIR/plain.pid"
write_pid_file "$pf" "$spid" 0
assert_eq "$(pid_file_state "$pf")" "alive" "pid_file_state reports alive for matching live PID"
assert_eq "$(read_pid_meta_field "${pf}.meta" pgid)" "0" "write_pid_file records pgid=0 for non-setsid child"

# Mutate starttime -> mismatch, kill_pid_file refuses (rc=2) and leaves process alive
cp "${pf}.meta" "${pf}.meta.orig"
sed -i 's/^starttime=.*/starttime=1/' "${pf}.meta"
assert_eq "$(pid_file_state "$pf")" "mismatch" "pid_file_state detects starttime mismatch"
rc=0
kill_pid_file "$pf" TERM 2>/dev/null || rc=$?
assert_eq "$rc" "2" "kill_pid_file returns 2 on starttime mismatch"
if kill -0 "$spid" 2>/dev/null; then
    ok "kill_pid_file refuses to signal PID with mismatched starttime"
else
    fail "kill_pid_file killed process despite starttime mismatch"
fi

# Mutate comm -> mismatch, kill_pid_file refuses (rc=2) and leaves process alive
cp "${pf}.meta.orig" "${pf}.meta"
sed -i 's/^comm=.*/comm=wrongproc/' "${pf}.meta"
assert_eq "$(pid_file_state "$pf")" "mismatch" "pid_file_state detects comm mismatch"
rc=0
kill_pid_file "$pf" TERM 2>/dev/null || rc=$?
assert_eq "$rc" "2" "kill_pid_file returns 2 on comm mismatch"
if kill -0 "$spid" 2>/dev/null; then
    ok "kill_pid_file refuses to signal PID with mismatched comm"
else
    fail "kill_pid_file killed process despite comm mismatch"
fi

# Restore meta -> kill_pid_file kills only the plain sleep (pgid=0)
cp "${pf}.meta.orig" "${pf}.meta"
if kill_pid_file "$pf" TERM; then
    wait "$spid" 2>/dev/null || true
    assert_eq "$(pid_file_state "$pf")" "dead" "pid_file_state reports dead after process exits"
else
    fail "kill_pid_file failed to terminate matching non-setsid process"
    kill -KILL "$spid" 2>/dev/null || true
    wait "$spid" 2>/dev/null || true
fi

# setsid child -> pgid=1 recorded and terminated cleanly
( exec setsid sleep 30 ) </dev/null >/dev/null 2>&1 &
gpid=$!
gpf="$PID_TEST_DIR/group.pid"
write_pid_file "$gpf" "$gpid" 1
assert_eq "$(read_pid_meta_field "${gpf}.meta" pgid)" "1" "write_pid_file records pgid=1 for setsid child"
if kill_pid_file "$gpf" TERM; then
    wait "$gpid" 2>/dev/null || true
    assert_eq "$(pid_file_state "$gpf")" "dead" "kill_pid_file terminates setsid process group cleanly"
else
    fail "kill_pid_file failed to terminate setsid process"
    kill -KILL "$gpid" 2>/dev/null || true
    wait "$gpid" 2>/dev/null || true
fi

# do_stop must refuse to kill a reused PID and still clean stale state
STOP_REUSE_DIR="$TMPD/stop-reuse"
mkdir -p "$STOP_REUSE_DIR"
sleep 30 &
unrelated_pid=$!
printf 'cloud-hypervisor\n' > "$STOP_REUSE_DIR/vm.backend"
printf 'passt\n' > "$STOP_REUSE_DIR/net.mode"
printf '%s\n' "$unrelated_pid" > "$STOP_REUSE_DIR/vm.pid"
printf 'starttime=1\ncomm=cloud-hyperviso\npgid=1\n' > "$STOP_REUSE_DIR/vm.pid.meta"
if ! ( VM_DIR="$STOP_REUSE_DIR" do_stop ) >/dev/null 2>&1; then
    if kill -0 "$unrelated_pid" 2>/dev/null \
        && [ ! -e "$STOP_REUSE_DIR/vm.pid" ] \
        && [ ! -e "$STOP_REUSE_DIR/vm.pid.meta" ] \
        && [ ! -e "$STOP_REUSE_DIR/net.mode" ]; then
        ok "do_stop refuses to kill reused PID and cleans stale state"
    else
        fail "do_stop killed reused PID or left stale files"
    fi
else
    fail "do_stop succeeded unexpectedly on reused PID"
fi
kill -KILL "$unrelated_pid" 2>/dev/null || true
wait "$unrelated_pid" 2>/dev/null || true

# Item 4: flock concurrency protection & no FD leak to background daemons
LOCK_DIR="$TMPD/lock-test"
mkdir -p "$LOCK_DIR"
lock_ready="$LOCK_DIR/ready"
lock_release="$LOCK_DIR/release"
(
    acquire_vm_lock "$LOCK_DIR"
    : > "$lock_ready"
    for _ in $(seq 1 50); do
        [ -f "$lock_release" ] && break
        sleep 0.05
    done
) &
holder_pid=$!
for _ in $(seq 1 40); do
    [ -f "$lock_ready" ] && break
    sleep 0.05
done
if ! ( acquire_vm_lock "$LOCK_DIR" ) >/dev/null 2>&1; then
    ok "acquire_vm_lock rejects concurrent holder"
else
    fail "acquire_vm_lock allowed concurrent access"
fi
: > "$lock_release"
wait "$holder_pid" 2>/dev/null || true

# Daemon spawned with close_vm_lock_fd must NOT hold the lock after parent exits
leak_child_file="$LOCK_DIR/child.pid"
(
    acquire_vm_lock "$LOCK_DIR"
    (
        close_vm_lock_fd
        exec setsid sleep 30
    ) </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$leak_child_file"
)
leak_pid="$(cat "$leak_child_file" 2>/dev/null || true)"
if [ -n "$leak_pid" ] && kill -0 "$leak_pid" 2>/dev/null; then
    if ( acquire_vm_lock "$LOCK_DIR" ) >/dev/null 2>&1; then
        ok "close_vm_lock_fd prevents spawned daemon from inheriting flock"
    else
        fail "spawned daemon inherited flock"
    fi
    kill -TERM -- "-$leak_pid" 2>/dev/null || kill -TERM "$leak_pid" 2>/dev/null || true
    wait "$leak_pid" 2>/dev/null || true
else
    fail "leak test daemon did not stay running"
fi

# do_stop respects external flock and leaves state files untouched
LOCK_STOP_DIR="$TMPD/lock-stop"
mkdir -p "$LOCK_STOP_DIR"
printf 'cloud-hypervisor\n' > "$LOCK_STOP_DIR/vm.backend"
printf 'passt\n' > "$LOCK_STOP_DIR/net.mode"
printf '999999\n' > "$LOCK_STOP_DIR/vm.pid"
stop_ready="$LOCK_STOP_DIR/ready"
stop_release="$LOCK_STOP_DIR/release"
(
    exec {fd}>"$LOCK_STOP_DIR/.lock"
    flock -x "$fd"
    : > "$stop_ready"
    for _ in $(seq 1 50); do
        [ -f "$stop_release" ] && break
        sleep 0.05
    done
) &
ext_lock_pid=$!
for _ in $(seq 1 40); do
    [ -f "$stop_ready" ] && break
    sleep 0.05
done
if ! ( VM_DIR="$LOCK_STOP_DIR" do_stop ) >/dev/null 2>&1 \
    && [ -f "$LOCK_STOP_DIR/vm.pid" ] \
    && [ -f "$LOCK_STOP_DIR/vm.backend" ]; then
    ok "do_stop fails fast when VM_DIR lock is held and preserves state files"
else
    fail "do_stop bypassed lock or modified state files"
fi
: > "$stop_release"
wait "$ext_lock_pid" 2>/dev/null || true

printf '==> 3. CLI dry-run and validation tests (mocked toolchain)\n'
MOCKBIN="$TMPD/bin"
mkdir -p "$MOCKBIN"
for tool in cloud-localds curl ssh-keygen ssh-keyscan mkfs.vfat mcopy ip dnsmasq socat nft genisoimage guestfish; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCKBIN/$tool"
    chmod +x "$MOCKBIN/$tool"
done
cat > "$MOCKBIN/passt" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    --help) echo "passt [--vhost-user]" ;;
esac
exit 0
EOF
chmod +x "$MOCKBIN/passt"
cat > "$MOCKBIN/qemu-system-x86_64" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -machine) echo "microvm  microvm (i386)" ;;
    -accel)   echo "kvm" ;;
    -netdev)  echo "passt user" ;;
    *)        echo "QEMU emulator version 11.1.2" ;;
esac
EOF
cat > "$MOCKBIN/qemu-img" <<'EOF'
#!/usr/bin/env bash
echo "file format: qcow2"
echo "virtual size: 2 GiB (2147483648 bytes)"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCKBIN/cloud-hypervisor"
printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCKBIN/ch-remote"
printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCKBIN/firecracker"
chmod +x "$MOCKBIN/qemu-system-x86_64" "$MOCKBIN/qemu-img" "$MOCKBIN/cloud-hypervisor" "$MOCKBIN/ch-remote" "$MOCKBIN/firecracker"

TEST_PATH="$MOCKBIN:$PATH"
TEST_VM_DIR="$TMPD/vm"

# bootstrap dry-run & version/sha256 coupling
if PATH="$TEST_PATH" "$SANDBOX" bootstrap --microvm --dry-run --lang zh >/dev/null 2>&1; then
    ok "bootstrap --microvm --dry-run --lang zh"
else
    fail "bootstrap --microvm --dry-run --lang zh"
fi

if ! PATH="$TEST_PATH" "$SANDBOX" bootstrap --microvm --firecracker-version v9.9.9 --dry-run >/dev/null 2>&1; then
    ok "bootstrap rejects --firecracker-version override without --firecracker-sha256"
else
    fail "bootstrap allowed --firecracker-version override with stale default sha256"
fi

if PATH="$TEST_PATH" "$SANDBOX" bootstrap --microvm --firecracker-version v9.9.9 --firecracker-sha256 deadbeef --dry-run >/dev/null 2>&1; then
    ok "bootstrap accepts --firecracker-version paired with --firecracker-sha256"
else
    fail "bootstrap rejected paired --firecracker-version + --firecracker-sha256"
fi

if ! PATH="$TEST_PATH" "$SANDBOX" bootstrap --microvm --cloud-hypervisor-version v99.0 --dry-run >/dev/null 2>&1; then
    ok "bootstrap rejects --cloud-hypervisor-version override without matching sha256s"
else
    fail "bootstrap allowed --cloud-hypervisor-version override with stale default sha256s"
fi

# run --list-distros / --list-backends
distros_out="$(PATH="$TEST_PATH" "$SANDBOX" run --list-distros --lang en)"
backends_out="$(PATH="$TEST_PATH" "$SANDBOX" run --list-backends --lang zh)"
if printf '%s\n' "$distros_out" | grep -q 'Debian 13' \
    && printf '%s\n' "$backends_out" | grep -q 'firecracker'; then
    ok "run --list-distros and --list-backends"
else
    fail "run --list-distros / --list-backends output mismatch"
fi

# run --dry-run across all 4 backends
for b in qemu qemu-microvm cloud-hypervisor firecracker; do
    if VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run \
        --backend "$b" --mem 2048 --disk 10G --qemu-bin "$MOCKBIN/qemu-system-x86_64" \
        --cloud-hypervisor-bin "$MOCKBIN/cloud-hypervisor" --ch-remote "$MOCKBIN/ch-remote" \
        --firecracker-bin "$MOCKBIN/firecracker" --dry-run >/dev/null 2>&1; then
        ok "run --backend $b --dry-run"
    else
        fail "run --backend $b --dry-run"
    fi
done

# Cloud Hypervisor defaults to passt vhost-user (no root, no TAP)
CH_COMMON=(--backend cloud-hypervisor --mem 2048 --disk 10G
    --cloud-hypervisor-bin "$MOCKBIN/cloud-hypervisor" --ch-remote "$MOCKBIN/ch-remote" --dry-run)
ch_out="$(VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run "${CH_COMMON[@]}" 2>&1 || true)"
if printf '%s\n' "$ch_out" | grep -q 'vhost_user=true.*socket=' \
    && printf '%s\n' "$ch_out" | grep -q 'shared=on' \
    && ! printf '%s\n' "$ch_out" | grep -q 'tap='; then
    ok "cloud-hypervisor defaults to passt vhost-user with shared memory"
else
    fail "cloud-hypervisor default is not passt vhost-user: $ch_out"
fi

if [ "$(id -u)" -ne 0 ]; then
    if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run "${CH_COMMON[@]/--dry-run}" \
        --net-backend tap </dev/null >/dev/null 2>&1; then
        ok "cloud-hypervisor --net-backend tap requires root"
    else
        fail "cloud-hypervisor --net-backend tap ran without root"
    fi
fi

ch_tap_out="$(VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run "${CH_COMMON[@]}" --net-backend tap 2>&1 || true)"
if printf '%s\n' "$ch_tap_out" | grep -q 'tap=st' && ! printf '%s\n' "$ch_tap_out" | grep -q 'vhost_user'; then
    ok "cloud-hypervisor --net-backend tap --dry-run keeps TAP args"
else
    fail "cloud-hypervisor tap dry-run args wrong: $ch_tap_out"
fi

if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run "${CH_COMMON[@]}" --net-backend user >/dev/null 2>&1; then
    ok "cloud-hypervisor rejects --net-backend user"
else
    fail "cloud-hypervisor accepted --net-backend user"
fi

# passt without --vhost-user support must fail with a clear error
OLD_PASST_BIN="$TMPD/oldpasst"
mkdir -p "$OLD_PASST_BIN"
printf '#!/usr/bin/env bash\necho "passt [--foo]"\n' > "$OLD_PASST_BIN/passt"
chmod +x "$OLD_PASST_BIN/passt"
if ! VM_DIR="$TEST_VM_DIR" PATH="$OLD_PASST_BIN:$TEST_PATH" "$SANDBOX" run "${CH_COMMON[@]}" >/dev/null 2>&1; then
    ok "cloud-hypervisor errors when passt lacks --vhost-user"
else
    fail "cloud-hypervisor accepted passt without --vhost-user"
fi

assert_eq "$(derive_guest_mac /data)" "$(derive_guest_mac /data/)" "derive_guest_mac ignores trailing slash"
assert_ne "$(derive_guest_mac /data)" "$(derive_guest_mac /other)" "derive_guest_mac differs per VM_DIR"

# run firecracker --dry-run WITHOUT guestfish when --kernel + --kernel-cmdline are provided (no --initrd)
NO_GF_BIN="$TMPD/bin-nogf"
mkdir -p "$NO_GF_BIN"
cp -a "$MOCKBIN"/* "$NO_GF_BIN/"
rm -f "$NO_GF_BIN/guestfish"
if VM_DIR="$TEST_VM_DIR" PATH="$NO_GF_BIN:/usr/bin:/bin" "$SANDBOX" run \
    --backend firecracker --mem 2048 --disk 10G \
    --firecracker-bin "$NO_GF_BIN/firecracker" \
    --kernel "$TMPD/vmlinux" --kernel-cmdline "root=/dev/vda1 ro" --dry-run >/dev/null 2>&1; then
    ok "firecracker --dry-run with manual --kernel + --kernel-cmdline succeeds without guestfish or --initrd"
else
    fail "firecracker manual kernel without initrd/guestfish failed"
fi

# Argument validation rejections
if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run --fqdn 'bad"fqdn' --dry-run >/dev/null 2>&1; then
    ok "run rejects unsafe --fqdn"
else
    fail "run accepted unsafe --fqdn"
fi

if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run --wait-timeout 0 --dry-run >/dev/null 2>&1; then
    ok "run rejects --wait-timeout 0"
else
    fail "run accepted --wait-timeout 0"
fi

if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run --foreground --background --dry-run >/dev/null 2>&1; then
    ok "run rejects --foreground combined with --background"
else
    fail "run accepted --foreground + --background"
fi

# Single-session guestfish --listen test (counts --listen invocations == 1)
GF_MOCK_DIR="$TMPD/gf-mock"
mkdir -p "$GF_MOCK_DIR"
cat > "$GF_MOCK_DIR/guestfish" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--listen" ]; then
    echo listen >> "$GF_MOCK_DIR/listen.count"
    echo "GUESTFISH_PID=99999; export GUESTFISH_PID"
    exit 0
fi
shift # --remote
shift # --
cmd="\${1:-}"
shift || true
case "\$cmd" in
    inspect-get-roots) echo "/dev/sda1" ;;
    vfs-uuid)          echo "uuid-1234" ;;
    vfs-type)          echo "ext4" ;;
    glob-expand)
        case "\${1:-}" in
            /boot/vmlinuz*) echo "/boot/vmlinuz-6.12.0" ;;
            /boot/initrd*)  echo "/boot/initrd.img-6.12.0" ;;
        esac
        ;;
    download)          printf 'mock-data' > "\$2" ;;
    sh)                echo "linux /boot/vmlinuz-6.12.0 root=UUID=uuid-1234 ro console=ttyS0" ;;
    exit)              exit 0 ;;
esac
EOF
chmod +x "$GF_MOCK_DIR/guestfish"
printf 'fake-base-image' > "$TMPD/base.qcow2"
PATH="$GF_MOCK_DIR:$PATH" prepare_microvm_boot "$TMPD/base.qcow2" "$TMPD/gf-cache" "" "" ""
listen_calls="$(wc -l < "$GF_MOCK_DIR/listen.count" | tr -d '[:space:]')"
assert_eq "$listen_calls" "1" "prepare_microvm_boot opens exactly 1 guestfish --listen session"
assert_eq "$MICROVM_CMDLINE" "root=UUID=uuid-1234 ro console=ttyS0 ds=nocloud" \
    "single-session guestfish extraction produces deduplicated cmdline"

# P0.1: clear_vm_state removes all tracked state files
STATE_TEST_DIR="$TMPD/state-clear"
mkdir -p "$STATE_TEST_DIR"
for sf in "${VM_STATE_FILES[@]}"; do
    : > "$STATE_TEST_DIR/$sf"
done
clear_vm_state "$STATE_TEST_DIR"
remaining_state="$(find "$STATE_TEST_DIR" -mindepth 1 | wc -l | tr -d '[:space:]')"
assert_eq "$remaining_state" "0" "clear_vm_state removes all ${#VM_STATE_FILES[@]} tracked state files"

# P0.1: EXIT hook stack executes LIFO and unregister does not clobber outer hook
HOOK_LOG="$TMPD/hook.log"
(
    # shellcheck disable=SC2317
    hook_outer() { echo "outer" >> "$HOOK_LOG"; }
    # shellcheck disable=SC2317
    hook_inner() { echo "inner" >> "$HOOK_LOG"; }
    # shellcheck disable=SC2317
    hook_temp()  { echo "temp"  >> "$HOOK_LOG"; }
    register_exit_hook hook_outer
    register_exit_hook hook_inner
    register_exit_hook hook_temp
    unregister_exit_hook hook_temp
)
assert_eq "$(tr '\n' ',' < "$HOOK_LOG")" "inner,outer," "EXIT hook stack runs LIFO and keeps outer hooks after unregister"

# SIGTERM must trigger EXIT cleanup stack and exit 143
TERM_LOG="$TMPD/term-hook.log"
TERM_READY="$TMPD/term-hook.ready"
(
    # shellcheck disable=SC2317
    hook_term() { echo "cleaned" > "$TERM_LOG"; }
    register_exit_hook hook_term
    : > "$TERM_READY"
    sleep 30 &
    wait $!
) &
term_pid=$!
for _ in $(seq 1 40); do
    [ -f "$TERM_READY" ] && break
    sleep 0.05
done
kill -TERM "$term_pid" 2>/dev/null || true
term_rc=0
wait "$term_pid" 2>/dev/null || term_rc=$?
assert_eq "$term_rc" "143" "SIGTERM exits with status 143 via exit hook trap"
assert_eq "$(cat "$TERM_LOG" 2>/dev/null || true)" "cleaned" "SIGTERM triggers registered EXIT cleanup hook"

# P1.2: backend_uses_managed_net predicate
if ! BACKEND=qemu NET_BACKEND=passt backend_uses_managed_net; then ok "backend_uses_managed_net false for qemu/passt"; else fail "backend_uses_managed_net true for qemu/passt"; fi
if BACKEND=cloud-hypervisor NET_BACKEND=passt backend_uses_managed_net; then ok "backend_uses_managed_net true for cloud-hypervisor/passt"; else fail "backend_uses_managed_net false for cloud-hypervisor/passt"; fi
if BACKEND=firecracker NET_BACKEND=tap backend_uses_managed_net; then ok "backend_uses_managed_net true for firecracker/tap"; else fail "backend_uses_managed_net false for firecracker/tap"; fi

# P1.2: check_runtime_alive detects dead VMM and passt bind errors
ALIVE_DIR="$TMPD/alive-test"
mkdir -p "$ALIVE_DIR/net"
sleep 30 &
apid=$!
write_pid_file "$ALIVE_DIR/vm.pid" "$apid" 0
write_pid_file "$ALIVE_DIR/net/passt.pid" "$apid" 0
: > "$ALIVE_DIR/net/passt.log"
if check_runtime_alive "$ALIVE_DIR"; then
    ok "check_runtime_alive returns 0 when VMM and passt are alive"
else
    fail "check_runtime_alive returned non-zero for live processes"
fi
echo "Failed to bind port 8022 (Address already in use)" > "$ALIVE_DIR/net/passt.log"
if ! check_runtime_alive "$ALIVE_DIR" >/dev/null 2>&1; then
    ok "check_runtime_alive returns 1 on passt bind error"
else
    fail "check_runtime_alive ignored passt bind error"
fi
kill -TERM "$apid" 2>/dev/null || true
wait "$apid" 2>/dev/null || true
: > "$ALIVE_DIR/net/passt.log"
if ! check_runtime_alive "$ALIVE_DIR" >/dev/null 2>&1; then
    ok "check_runtime_alive returns 1 on dead VMM pidfile"
else
    fail "check_runtime_alive ignored dead VMM pidfile"
fi

# P1.2: stop_cloud_hypervisor returns immediately on mismatched PID identity
MISMATCH_CH_DIR="$TMPD/ch-mismatch"
mkdir -p "$MISMATCH_CH_DIR"
sleep 30 &
mpid=$!
printf '%s\n' "$mpid" > "$MISMATCH_CH_DIR/vm.pid"
printf 'starttime=1\ncomm=cloud-hyperviso\npgid=1\n' > "$MISMATCH_CH_DIR/vm.pid.meta"
t0=$SECONDS
stop_cloud_hypervisor "$MISMATCH_CH_DIR/vm.pid" "$MISMATCH_CH_DIR/api.sock" "/bin/true"
elapsed=$(( SECONDS - t0 ))
if [ "$elapsed" -lt 3 ] && kill -0 "$mpid" 2>/dev/null; then
    ok "stop_cloud_hypervisor returns immediately on mismatched pidfile (${elapsed}s)"
else
    fail "stop_cloud_hypervisor stalled or killed mismatched PID (${elapsed}s)"
fi
kill -KILL "$mpid" 2>/dev/null || true
wait "$mpid" 2>/dev/null || true

# P1.1: Direct unit tests for hoisted builder functions
# shellcheck disable=SC2034
{
    NET_BACKEND=passt BIND_ADDR="127.0.0.1" SSH_PORT=18022 HTTP_PORT=18080 HTTPS_PORT=18443 MTU=1450
    build_netdev
    assert_eq "$NETDEV" "passt,id=net,vhost-user=on,quiet=off,tcp-ports=127.0.0.1/18022:22,tcp-ports=18080:80,tcp-ports=18443:443" \
        "build_netdev builds passt tcp-ports with bind address"
    NET_BACKEND=user BIND_ADDR=""
    build_netdev
    assert_eq "$NETDEV" "user,id=net,hostfwd=tcp::18022-:22,hostfwd=tcp::18080-:80,hostfwd=tcp::18443-:443" \
        "build_netdev builds user hostfwd without bind address"
    NET_BACKEND=passt MEM_MIB=2048 CPUS=2 MTU=1450 BACKGROUND=1 \
        MICROVM_KERNEL="/k" MICROVM_INITRD="" MICROVM_CMDLINE="root=/dev/vda1" \
        DISK="/d.raw" SEED_PATH="/s.img" VM_DIR="$TMPD" PASST_SOCK="/p.sock" \
        MVM_GUEST_MAC="52:54:00:01:02:03" MVM_TAP="st00000001"
    build_cloud_hypervisor_args
    ch_joined="${CH_ARGS[*]}"
    if printf '%s\n' "$ch_joined" | grep -q 'size=2048M,shared=on' \
        && printf '%s\n' "$ch_joined" | grep -q 'vhost_user=true,socket=/p.sock'; then
        ok "build_cloud_hypervisor_args builds passt vhost-user args"
    else
        fail "build_cloud_hypervisor_args passt wrong: $ch_joined"
    fi
    NET_BACKEND=tap
    build_cloud_hypervisor_args
    ch_joined="${CH_ARGS[*]}"
    if printf '%s\n' "$ch_joined" | grep -q 'tap=st00000001' \
        && ! printf '%s\n' "$ch_joined" | grep -q 'shared=on'; then
        ok "build_cloud_hypervisor_args builds legacy TAP args"
    else
        fail "build_cloud_hypervisor_args tap wrong: $ch_joined"
    fi
    fc_json="$(fc_config_json)"
    if printf '%s\n' "$fc_json" | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
assert cfg["machine-config"]["vcpu_count"] == 2
assert cfg["machine-config"]["mem_size_mib"] == 2048
assert len(cfg["drives"]) == 2
assert cfg["network-interfaces"][0]["host_dev_name"] == "st00000001"
'; then
        ok "fc_config_json emits valid Firecracker JSON config"
    else
        fail "fc_config_json emitted invalid config"
    fi
}

# P2.2: verify_file_sha256 & optional CLI checksum flags
SHA_FILE="$TMPD/sample.bin"
printf 'hello-sandbox\n' > "$SHA_FILE"
good_sha="$(sha256sum "$SHA_FILE" | awk '{print $1}')"
good_sha_upper="${good_sha^^}"
bad_sha="0000000000000000000000000000000000000000000000000000000000000000"
if verify_file_sha256 "$SHA_FILE" "$good_sha" "sample" >/dev/null 2>&1; then
    ok "verify_file_sha256 accepts matching lowercase SHA256"
else
    fail "verify_file_sha256 rejected matching lowercase SHA256"
fi
if verify_file_sha256 "$SHA_FILE" "$good_sha_upper" "sample" >/dev/null 2>&1; then
    ok "verify_file_sha256 accepts matching uppercase SHA256"
else
    fail "verify_file_sha256 rejected matching uppercase SHA256"
fi
if ! ( verify_file_sha256 "$SHA_FILE" "$bad_sha" "sample" ) >/dev/null 2>&1; then
    ok "verify_file_sha256 rejects mismatched SHA256"
else
    fail "verify_file_sha256 accepted mismatched SHA256"
fi
if ! ( verify_file_sha256 "$SHA_FILE" "not-a-sha" "sample" ) >/dev/null 2>&1; then
    ok "verify_file_sha256 rejects invalid hex format"
else
    fail "verify_file_sha256 accepted invalid hex format"
fi
if ! VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run --image-sha256 bad --dry-run >/dev/null 2>&1; then
    ok "run rejects invalid --image-sha256"
else
    fail "run accepted invalid --image-sha256"
fi
if VM_DIR="$TEST_VM_DIR" PATH="$TEST_PATH" "$SANDBOX" run --image-sha256 "$good_sha" --qemu-bin "$MOCKBIN/qemu-system-x86_64" --mem 2048 --disk 10G --dry-run >/dev/null 2>&1; then
    ok "run accepts valid 64-hex --image-sha256"
else
    fail "run rejected valid --image-sha256"
fi
if ! PATH="$TEST_PATH" "$SANDBOX" bootstrap --qemu-sha256 bad --dry-run >/dev/null 2>&1; then
    ok "bootstrap rejects invalid --qemu-sha256"
else
    fail "bootstrap accepted invalid --qemu-sha256"
fi
if PATH="$TEST_PATH" "$SANDBOX" bootstrap --qemu-sha256 "$good_sha" --dry-run >/dev/null 2>&1; then
    ok "bootstrap accepts valid 64-hex --qemu-sha256"
else
    fail "bootstrap rejected valid --qemu-sha256"
fi

printf '==> 4. Jinja2 template rendering verification (if jinja2 available)\n'
if python3 -c 'import jinja2' >/dev/null 2>&1; then
    if python3 - "$TMPD/rendered-special.yaml" <<'PY'
import pathlib, sys, jinja2

text = pathlib.Path(sys.argv[1]).read_text()
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
for distro in ("debian", "ubuntu", "almalinux", "fedora", "opensuse", "arch", "alpine"):
    for profile in ("dev", "minimal"):
        out = env.from_string(text).render(
            v1={"distro": distro},
            ds={"meta_data": {"instance_id": "iid-1", "sandbox": {"fqdn": "test.local", "profile": profile}}},
        )
        assert "fqdn: \"test.local\"" in out
        if profile == "dev" and distro == "fedora":
            assert "https://download.docker.com/linux/fedora/" in out
        if profile == "dev" and distro not in ("arch", "alpine"):
            assert "if curl -LsSf --retry 3 https://astral.sh/uv/install.sh" in out
PY
    then
        ok "Jinja2 renders all 7 distros x 2 profiles cleanly with StrictUndefined"
    else
        fail "Jinja2 template rendering failed"
    fi
else
    printf '  [SKIP] python3 jinja2 not installed\n'
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
