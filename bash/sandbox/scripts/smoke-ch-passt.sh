#!/usr/bin/env bash
# Manual smoke test for Cloud Hypervisor with unprivileged passt vhost-user networking.
# Requires a Linux host with /dev/kvm read/write access, cloud-hypervisor, ch-remote,
# and a passt build that supports --vhost-user.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX="${SCRIPT_DIR}/../sandbox.sh"

usage() {
    cat <<'EOF'
Usage:
  scripts/smoke-ch-passt.sh [options] [-- extra args for sandbox.sh run]

Verifies the unprivileged Cloud Hypervisor + passt vhost-user lifecycle:
  1. Checks prerequisites (/dev/kvm, cloud-hypervisor, ch-remote, passt --vhost-user)
  2. Starts a minimal Cloud Hypervisor VM in the background bound to 127.0.0.1
  3. Checks net.mode, passt.sock, vm.pid and net/passt.pid
  4. Runs SSH checks inside the guest (and outbound curl unless skipped)
  5. Stops the VM and asserts no processes, sockets or state files remain

Environment variables:
  SMOKE_VM_DIR        State directory (default: temporary directory removed on exit)
  SMOKE_SSH_PORT      Host SSH port (default: 18022)
  SMOKE_HTTP_PORT     Host HTTP port (default: 18080)
  SMOKE_HTTPS_PORT    Host HTTPS port (default: 18443)
  SMOKE_CPUS          vCPUs (default: 2)
  SMOKE_MEM           Guest RAM in MiB (default: 2048)
  SMOKE_DISK          Guest disk size (default: 10G)
  SMOKE_TEST_URL      URL used for outbound check (default: https://deb.debian.org/)
  SMOKE_SKIP_INTERNET Set to 1 to skip outbound connectivity test
  SMOKE_KEEP_DIR      Set to 1 to preserve the temporary SMOKE_VM_DIR after exit
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi
if [ "${1:-}" = "--" ]; then
    shift
fi

die() { printf 'smoke-ch-passt: error: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

[ -x "$SANDBOX" ] || die "sandbox.sh not executable at $SANDBOX"

if [ "$(id -u)" -eq 0 ]; then
    printf 'smoke-ch-passt: warning: running as root; recommend testing as a normal user in the kvm group\n' >&2
fi

for cmd in cloud-hypervisor ch-remote passt ssh; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
done

if ! passt --help 2>&1 | grep -q -- '--vhost-user'; then
    die "passt does not advertise --vhost-user: $(passt --version 2>&1 | head -1 || true)"
fi

if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    die "/dev/kvm is not readable/writable"
fi

if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ ! -w "$XDG_RUNTIME_DIR" ]; then
    printf 'smoke-ch-passt: notice: unsetting unwritable XDG_RUNTIME_DIR=%s (for guestfish)\n' "$XDG_RUNTIME_DIR" >&2
    unset XDG_RUNTIME_DIR
fi

passt_ver="$(passt --version 2>&1 | head -1 || true)"
if [ -z "$passt_ver" ] && command -v dpkg-query >/dev/null 2>&1; then
    passt_ver="$(dpkg-query -W -f='passt ${Version}\n' passt 2>/dev/null | head -1 || true)"
fi
if [ -z "$passt_ver" ] && command -v rpm >/dev/null 2>&1; then
    passt_ver="$(rpm -q passt 2>/dev/null | head -1 || true)"
fi
log "versions:"
printf '  %s\n' "${passt_ver:-passt}"
printf '  %s\n' "$(cloud-hypervisor --version 2>&1 | head -1 || true)"

SMOKE_SSH_PORT="${SMOKE_SSH_PORT:-18022}"
SMOKE_HTTP_PORT="${SMOKE_HTTP_PORT:-18080}"
SMOKE_HTTPS_PORT="${SMOKE_HTTPS_PORT:-18443}"
SMOKE_CPUS="${SMOKE_CPUS:-2}"
SMOKE_MEM="${SMOKE_MEM:-2048}"
SMOKE_DISK="${SMOKE_DISK:-10G}"
SMOKE_TEST_URL="${SMOKE_TEST_URL:-https://deb.debian.org/}"
SMOKE_SKIP_INTERNET="${SMOKE_SKIP_INTERNET:-0}"
SMOKE_KEEP_DIR="${SMOKE_KEEP_DIR:-0}"

CREATED_TMP=0
if [ -n "${SMOKE_VM_DIR:-}" ]; then
    mkdir -p "$SMOKE_VM_DIR"
else
    SMOKE_VM_DIR="$(mktemp -d "${TMPDIR:-/tmp}/smoke-ch-passt.XXXXXX")"
    CREATED_TMP=1
fi

STOPPED=0
cleanup() {
    if [ "$STOPPED" -eq 0 ] && { [ -f "$SMOKE_VM_DIR/vm.pid" ] || [ -d "$SMOKE_VM_DIR/net" ]; }; then
        VM_DIR="$SMOKE_VM_DIR" "$SANDBOX" stop >/dev/null 2>&1 || true
    fi
    if [ "$CREATED_TMP" -eq 1 ] && [ "$SMOKE_KEEP_DIR" -ne 1 ]; then
        rm -rf -- "$SMOKE_VM_DIR"
    fi
}
trap cleanup EXIT

log "starting Cloud Hypervisor (passt vhost-user) in $SMOKE_VM_DIR"
VM_DIR="$SMOKE_VM_DIR" "$SANDBOX" run \
    --backend cloud-hypervisor \
    --profile minimal \
    --bind-addr 127.0.0.1 \
    --ssh-port "$SMOKE_SSH_PORT" \
    --http-port "$SMOKE_HTTP_PORT" \
    --https-port "$SMOKE_HTTPS_PORT" \
    --cpus "$SMOKE_CPUS" \
    --mem "$SMOKE_MEM" \
    --disk "$SMOKE_DISK" \
    --background \
    "$@"

log "checking runtime state"
net_mode="$(cat "$SMOKE_VM_DIR/net.mode" 2>/dev/null || true)"
[ "$net_mode" = "passt" ] || die "expected net.mode=passt, got '${net_mode}'"
[ -S "$SMOKE_VM_DIR/net/passt.sock" ] || die "missing vhost-user socket: $SMOKE_VM_DIR/net/passt.sock"
[ -s "$SMOKE_VM_DIR/vm.pid" ] || die "missing vm.pid"
[ -s "$SMOKE_VM_DIR/net/passt.pid" ] || die "missing net/passt.pid"

vm_pid="$(cat "$SMOKE_VM_DIR/vm.pid")"
passt_pid="$(cat "$SMOKE_VM_DIR/net/passt.pid")"
kill -0 "$vm_pid" 2>/dev/null || die "cloud-hypervisor pid $vm_pid is not running"
kill -0 "$passt_pid" 2>/dev/null || die "passt pid $passt_pid is not running"

ssh_key="$(cat "$SMOKE_VM_DIR/ssh.key" 2>/dev/null || printf '%s\n' "$SMOKE_VM_DIR/id_ed25519")"
ssh_user="$(cat "$SMOKE_VM_DIR/ssh.user" 2>/dev/null || printf 'dev\n')"
[ -f "$ssh_key" ] || die "SSH key not found: $ssh_key"

SSH_OPTS=(
    -i "$ssh_key"
    -p "$SMOKE_SSH_PORT"
    -o BatchMode=yes
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=10
    -o LogLevel=ERROR
)

log "running guest SSH check"
ssh "${SSH_OPTS[@]}" "${ssh_user}@127.0.0.1" 'uname -a && ip -br addr && ip route'

if [ "$SMOKE_SKIP_INTERNET" -ne 1 ]; then
    log "checking outbound connectivity to $SMOKE_TEST_URL"
    printf -v q_url '%q' "$SMOKE_TEST_URL"
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "${ssh_user}@127.0.0.1" \
        "curl -fsSI --max-time 15 ${q_url} >/dev/null"
fi

log "stopping VM"
VM_DIR="$SMOKE_VM_DIR" "$SANDBOX" stop
STOPPED=1

log "checking for residual processes and state files"
if kill -0 "$vm_pid" 2>/dev/null; then
    die "cloud-hypervisor pid $vm_pid still running after stop"
fi
if kill -0 "$passt_pid" 2>/dev/null; then
    die "passt pid $passt_pid still running after stop"
fi
[ ! -e "$SMOKE_VM_DIR/net" ] || die "residual directory exists: $SMOKE_VM_DIR/net"
for f in vm.pid vm.pid.meta vm.backend net.mode ch-api.sock; do
    [ ! -e "$SMOKE_VM_DIR/$f" ] || die "residual state file exists: $SMOKE_VM_DIR/$f"
done

log "PASS: Cloud Hypervisor + passt vhost-user smoke test succeeded"
