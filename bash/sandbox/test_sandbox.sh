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

if grep -qx '/ch-stderr.log' "$GITIGNORE" && grep -qx '/fc-stderr.log' "$GITIGNORE"; then
    ok ".gitignore covers ch-stderr.log and fc-stderr.log"
else
    fail ".gitignore missing runtime log entries"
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

# probe_host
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
BOOT_VER="11.1.2"
BOOT_QEMU_BIN="$TMPD/mock-qemu-bad"
if ! bootstrap_installed_ok; then
    ok "bootstrap_installed_ok rejects non-dot match (11x1x2)"
else
    fail "bootstrap_installed_ok falsely matched 11x1x2 for 11.1.2"
fi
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

printf '==> 3. CLI dry-run and validation tests (mocked toolchain)\n'
MOCKBIN="$TMPD/bin"
mkdir -p "$MOCKBIN"
for tool in cloud-localds curl ssh-keygen ssh-keyscan mkfs.vfat mcopy ip dnsmasq socat nft passt genisoimage guestfish; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCKBIN/$tool"
    chmod +x "$MOCKBIN/$tool"
done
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
