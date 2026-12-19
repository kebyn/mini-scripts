#!/usr/bin/env bash
# Unified sandbox helper: build QEMU, run a cloud VM, or stop it.
set -Eeuo pipefail

VM_DIR="${VM_DIR:-/data}"
VM_LANG="${VM_LANG:-auto}"
LANG_CODE=en

# ---------------------------------------------------------------------------
# Language and common output helpers.
# ---------------------------------------------------------------------------
t() {
    if [ "$LANG_CODE" = zh ]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

die() { printf 'sandbox: %s %s\n' "$(t '错误:' 'error:')" "$*" >&2; exit 1; }
warn() { printf 'sandbox: %s %s\n' "$(t '警告:' 'warning:')" "$*" >&2; }
log() { printf '==> %s\n' "$*"; }

resolve_lang() {
    local opt="${1:-auto}" locale
    case "$opt" in
        zh|zh_*|zh-*) LANG_CODE=zh ;;
        en|en_*|en-*) LANG_CODE=en ;;
        auto)
            locale="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
            case "$locale" in
                zh*|ZH*) LANG_CODE=zh ;;
                *) LANG_CODE=en ;;
            esac
            ;;
        *)
            LANG_CODE=en
            die "invalid --lang: $opt (use auto, zh or en)"
            ;;
    esac
}

usage_zh() {
    cat <<'EOF'
用法:
  sandbox.sh <命令> [选项]

命令:
  bootstrap   安装依赖、编译 QEMU，可选安装 MicroVM 工具
  run         准备镜像和磁盘并启动 VM
  stop        正常关闭后台 VM

全局选项:
  --lang auto|zh|en   输出语言（默认 auto）
  -h, --help          显示帮助

运行 'sandbox.sh <命令> --help' 查看子命令选项。
EOF
}

usage_en() {
    cat <<'EOF'
Usage:
  sandbox.sh <command> [options]

Commands:
  bootstrap   Install dependencies, build QEMU, optionally install MicroVM tools
  run         Prepare the image/disk and start a VM
  stop        Request a clean shutdown of the background VM

Global options:
  --lang auto|zh|en   Output language (default: auto)
  -h, --help          Show this help

Run 'sandbox.sh <command> --help' for command-specific options.
EOF
}

bootstrap_usage_zh() {
    cat <<'EOF'
用法:
  sandbox.sh bootstrap [选项]

  --qemu-version TAG   要编译的 QEMU tag（默认 v11.1.2；latest 解析最新 tag）
  --qemu-sha256 HEX    可选：校验 QEMU 源码 tarball 的 SHA256
  --jobs N             并行 make 任务数（默认 nproc）
  --lto / --no-lto     启用/禁用 LTO（默认启用）
  --keep-old-builds    保留其它 /root/qemu-* 源码/构建目录
  --microvm            安装 MicroVM 工具和 Firecracker/Cloud Hypervisor
  --firecracker-version TAG / --cloud-hypervisor-version TAG
  --firecracker-sha256 HEX / --cloud-hypervisor-sha256 HEX / --ch-remote-sha256 HEX
  --force-rebuild      已安装同版本时也重新编译
  --skip-deps          跳过 apt-get
  --dry-run            只打印计划
  --lang auto|zh|en    输出语言（默认 auto）
  -h, --help           显示帮助
EOF
}

bootstrap_usage_en() {
    cat <<'EOF'
Usage:
  sandbox.sh bootstrap [options]

  --qemu-version TAG   QEMU tag to build (default: v11.1.2; "latest" resolves the newest tag)
  --qemu-sha256 HEX    Optional: verify the QEMU source tarball SHA256
  --jobs N             Parallel make jobs (default: nproc)
  --lto / --no-lto     Enable/disable LTO (default: enabled)
  --keep-old-builds    Keep other /root/qemu-* source/build directories
  --microvm            Install MicroVM tools and Firecracker/Cloud Hypervisor
  --firecracker-version TAG / --cloud-hypervisor-version TAG
  --firecracker-sha256 HEX / --cloud-hypervisor-sha256 HEX / --ch-remote-sha256 HEX
  --force-rebuild      Rebuild even if this version is already installed
  --skip-deps          Do not run apt-get
  --dry-run            Print the plan without changing anything
  --lang auto|zh|en    Output language (default: auto)
  -h, --help           Show this help
EOF
}

run_usage_zh() {
    cat <<'EOF'
用法:
  sandbox.sh run [选项]

  -d, --distro NAME            发行版别名（默认 debian；--list-distros 查看）
      --list-distros           列出支持的发行版别名、版本和镜像地址
      --backend NAME           引擎: qemu|qemu-microvm|cloud-hypervisor|firecracker（默认 qemu）
      --list-backends          列出 backend、网络要求和说明
  -i, --image PATH             使用已有镜像作为基底
      --url URL                覆盖基底下载地址
      --image-sha256 HEX       可选：校验基底镜像（下载或缓存/本地）的 SHA256
      --kernel PATH            MicroVM kernel（默认从 cloud 镜像提取）
      --initrd PATH            MicroVM initrd（默认从 cloud 镜像提取）
      --kernel-cmdline STRING  MicroVM 内核命令行（默认提取或生成）
  -c, --cpus N                 vCPU 数（默认 nproc）
  -m, --mem MiB                guest 内存 MiB（默认 可用 RAM + swap - 1024）
      --mem-swap on|off        默认内存是否计入 swap（默认 on）
  -s, --disk SIZE              guest 磁盘大小（默认剩余空间 90%；K/M/G/T）
      --user-data PATH         cloud-init user-data（默认 ~/user-data.yaml）
      --seed PATH              seed 镜像（QEMU 默认 /data/seed.img；MicroVM 默认 /data/seed-vfat.img）
      --disk-path PATH         工作盘（默认 /data/disk.img）
      --keep-disk              启动现有工作盘，不重置
      --fresh-image            启动前重新下载基底镜像
      --net-backend passt|user|tap  网络后端（QEMU/Cloud Hypervisor 默认 passt；Firecracker 使用 tap；Cloud Hypervisor 可选 tap）
      --accel kvm|tcg          加速器（默认自动检测；Cloud Hypervisor/Firecracker 只支持 kvm）
      --aio io_uring|threads|native
      --ssh-port PORT          主机 SSH 端口（默认 8022）
      --http-port PORT         主机 HTTP 端口（默认 8080）
      --https-port PORT        主机 HTTPS 端口（默认 8443）
      --bind-addr ADDR         转发端口绑定地址（默认 IPv4+IPv6 全部）
      --ssh-user USER          登录提示中的用户（默认 dev）
      --ssh-key PATH           登录提示中的私钥
      --fqdn FQDN              cloud-init FQDN（默认 kebyn.cc）
      --profile dev|minimal    预装配置（默认 dev；minimal 跳过开发工具）
      --foreground             使用终端串口运行（QEMU 下为 serial/monitor 复用）
      --background             后台运行并等待 SSH
      --wait-timeout SEC       后台启动超时（默认 600）
      --recreate-seed          强制重建 seed 镜像
      --stop                   正常关闭运行中的 VM
      --dry-run                只打印启动命令或配置
      --qemu-bin PATH          QEMU 可执行文件（默认 /usr/local/bin/qemu-system-x86_64）
      --cloud-hypervisor-bin PATH  Cloud Hypervisor 可执行文件
      --ch-remote PATH         ch-remote 可执行文件（默认在 cloud-hypervisor 同目录或 PATH）
      --firecracker-bin PATH   Firecracker 可执行文件
      --lang auto|zh|en        输出语言（默认 auto）
  -h, --help
EOF
}

run_usage_en() {
    cat <<'EOF'
Usage:
  sandbox.sh run [options]

  -d, --distro NAME            Distro alias (default: debian; see --list-distros)
      --list-distros           List supported distro aliases, versions and image URLs
      --backend NAME           Engine: qemu|qemu-microvm|cloud-hypervisor|firecracker (default: qemu)
      --list-backends          List backends, networking requirements and notes
  -i, --image PATH             Use an existing image as the base
      --url URL                Override the base image URL
      --image-sha256 HEX       Optional: verify the base image (downloaded, cached or local) SHA256
      --kernel PATH            MicroVM kernel (default: extract from the cloud image)
      --initrd PATH            MicroVM initrd (default: extract from the cloud image)
      --kernel-cmdline STRING  MicroVM kernel command line (default: extract or generate)
  -c, --cpus N                 vCPUs (default: nproc)
  -m, --mem MiB                Guest RAM in MiB (default: available RAM + swap - 1024)
      --mem-swap on|off        Count swap in the default RAM calculation (default: on)
  -s, --disk SIZE              Guest disk size (default: 90% of free space; K/M/G/T suffix)
      --user-data PATH         cloud-init user-data (default: ~/user-data.yaml)
      --seed PATH              cloud-init seed (QEMU default /data/seed.img; MicroVM default /data/seed-vfat.img)
      --disk-path PATH         Work disk (default: /data/disk.img)
      --keep-disk              Boot the existing work disk instead of resetting it
      --fresh-image            Re-download the base image before starting
      --net-backend passt|user|tap  Network backend (QEMU/Cloud Hypervisor default: passt; Firecracker: tap; Cloud Hypervisor may use tap)
      --accel kvm|tcg          Accelerator (default: auto-detect; Cloud Hypervisor/Firecracker only support kvm)
      --aio io_uring|threads|native
      --ssh-port PORT          Host SSH port (default: 8022)
      --http-port PORT         Host HTTP port (default: 8080)
      --https-port PORT        Host HTTPS port (default: 8443)
      --bind-addr ADDR         Bind forwarded ports to ADDR (default: all IPv4+IPv6)
      --ssh-user USER          User shown in the login hint (default: dev)
      --ssh-key PATH           Private key shown in the login hint
      --fqdn FQDN              cloud-init FQDN (default: kebyn.cc)
      --profile dev|minimal    Provisioning profile (default: dev; minimal skips dev tools)
      --foreground             Run with a terminal serial console (QEMU muxes serial/monitor)
      --background             Run the VM in the background and wait for SSH
      --wait-timeout SEC       Background startup timeout (default: 600)
      --recreate-seed          Rebuild the seed image even if it is current
      --stop                   Request a clean shutdown of the running VM
      --dry-run                Print the launch command or config without changing anything
      --qemu-bin PATH          QEMU binary (default: /usr/local/bin/qemu-system-x86_64)
      --cloud-hypervisor-bin PATH  Cloud Hypervisor binary
      --ch-remote PATH         ch-remote binary (default: next to cloud-hypervisor or in PATH)
      --firecracker-bin PATH   Firecracker binary
      --lang auto|zh|en        Output language (default: auto)
  -h, --help
EOF
}

stop_usage_zh() {
    cat <<'EOF'
用法:
  sandbox.sh stop [--lang auto|zh|en]

通过对应 backend 的控制通道请求 guest 正常关机。
EOF
}

stop_usage_en() {
    cat <<'EOF'
Usage:
  sandbox.sh stop [--lang auto|zh|en]

Request a clean guest shutdown through the active backend.
EOF
}

usage() {
    if [ "$LANG_CODE" = zh ]; then usage_zh; else usage_en; fi
}

bootstrap_usage() {
    if [ "$LANG_CODE" = zh ]; then bootstrap_usage_zh; else bootstrap_usage_en; fi
}

run_usage() {
    if [ "$LANG_CODE" = zh ]; then run_usage_zh; else run_usage_en; fi
}

stop_usage() {
    if [ "$LANG_CODE" = zh ]; then stop_usage_zh; else stop_usage_en; fi
}

# ---------------------------------------------------------------------------
# Detect whether the script is a file (local mode) or a pipe (curl mode).
# ---------------------------------------------------------------------------
SELF="${BASH_SOURCE[0]:-}"
if [ -n "$SELF" ] && [ -f "$SELF" ]; then
    SCRIPT_DIR="$(cd -- "$(dirname -- "$SELF")" && pwd)"
else
    SCRIPT_DIR="$PWD"
fi

# Keep this in sync with user-data.yaml.tmpl. It is the fallback for
#   curl .../sandbox.sh | bash
write_embedded_user_data() {
    cat <<'EOF'
## template: jinja
#cloud-config
{% set profile = ds.meta_data.sandbox.profile %}
{% set is_alpine = v1.distro == 'alpine' %}
{% set is_debian = v1.distro in ['debian', 'ubuntu'] %}
{% set is_rhel = v1.distro in ['rhel', 'centos', 'rocky', 'almalinux', 'fedora'] %}
{% set is_suse = v1.distro in ['opensuse', 'opensuse-leap', 'opensuse-tumbleweed', 'sles', 'suse'] %}
{% set is_arch = v1.distro == 'arch' %}
{% set sandbox_shell = '/bin/sh' if is_alpine else '/bin/bash' %}
users:
  - name: dev
    shell: "{{ sandbox_shell }}"
    lock_passwd: false
    passwd: "*"
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - __SSH_PUBKEY__
ssh_pwauth: false
disable_root: true
package_update: {% if profile == 'dev' %}true{% else %}false{% endif %}

hostname: local
fqdn: "{{ ds.meta_data.sandbox.fqdn }}"
preserve_hostname: false
create_hostname_file: true
prefer_fqdn_over_hostname: false
manage_etc_hosts: true

{% if profile == 'dev' and is_rhel %}
yum_repos:
  docker-ce-stable:
    name: Docker CE Stable - $basearch
    baseurl: "{% if v1.distro == 'fedora' %}https://download.docker.com/linux/fedora/$releasever/$basearch/stable{% else %}https://download.docker.com/linux/centos/$releasever/$basearch/stable{% endif %}"
    enabled: true
    gpgcheck: true
    gpgkey: "{% if v1.distro == 'fedora' %}https://download.docker.com/linux/fedora/gpg{% else %}https://download.docker.com/linux/centos/gpg{% endif %}"
{% endif %}

{% if profile == 'dev' %}
packages:
{% if is_debian %}
  - ca-certificates
  - curl
  - git
  - jq
  - build-essential
  - python3
  - python3-pip
  - docker.io
{% if v1.distro == 'debian' %}
  - docker-compose
{% else %}
  - docker-compose-v2
{% endif %}
  - nodejs
  - npm
{% elif is_rhel %}
  - ca-certificates
  - curl
  - git
  - jq
  - gcc
  - gcc-c++
  - make
  - python3
  - python3-pip
  - dnf-plugins-core
  - docker-ce
  - docker-ce-cli
  - containerd.io
  - docker-buildx-plugin
  - docker-compose-plugin
  - nodejs
  - npm
{% elif is_suse %}
  - ca-certificates
  - curl
  - git
  - jq
  - gcc
  - gcc-c++
  - make
  - python3
  - python3-pip
  - docker
  - docker-compose
  - nodejs
  - npm
{% elif is_arch %}
  - ca-certificates
  - curl
  - git
  - jq
  - sudo
  - base-devel
  - python
  - python-pip
  - docker
  - docker-compose
  - nodejs-lts
  - npm
  - uv
{% elif is_alpine %}
  - ca-certificates
  - curl
  - git
  - jq
  - sudo
  - build-base
  - python3
  - py3-pip
  - docker
  - docker-cli-compose
  - nodejs
  - npm
  - uv
{% endif %}
{% endif %}

write_files:
  - path: /etc/ssh/sshd_config.d/99-sandbox-hardening.conf
    permissions: '0644'
    content: |
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      PubkeyAuthentication yes
      PermitRootLogin no
  - path: /etc/sysctl.d/99-sandbox.conf
    permissions: '0644'
    content: |
      vm.swappiness = 10
      vm.max_map_count = 262144
      fs.inotify.max_user_watches = 524288
      fs.inotify.max_user_instances = 512
      net.core.somaxconn = 65535
      net.ipv4.ip_forward = 1
  - path: /etc/modules-load.d/sandbox.conf
    permissions: '0644'
    content: |
      br_netfilter
      overlay
  - path: /etc/sandbox-profile
    permissions: '0644'
    content: "{{ profile }}"

runcmd:
  - [ "{{ sandbox_shell }}", "-c", 'if command -v systemctl >/dev/null 2>&1; then systemctl restart systemd-modules-load.service 2>/dev/null || true; sysctl --system 2>/dev/null || true; else for m in $(cat /etc/modules-load.d/sandbox.conf 2>/dev/null); do modprobe "$m" 2>/dev/null || true; done; sysctl -p /etc/sysctl.d/99-sandbox.conf 2>/dev/null || true; fi' ]
  - [ "{{ sandbox_shell }}", "-c", 'sysctl -w net.bridge.bridge-nf-call-iptables=1 2>/dev/null || true; sysctl -w net.bridge.bridge-nf-call-ip6tables=1 2>/dev/null || true; sysctl -w net.core.default_qdisc=fq 2>/dev/null || true; sysctl -w net.ipv4.tcp_congestion_control=bbr 2>/dev/null || true' ]
  - [ "{{ sandbox_shell }}", "-c", '{% if is_alpine %}rc-service sshd reload{% else %}systemctl reload ssh 2>/dev/null || systemctl reload sshd{% endif %}' ]
{% if profile == 'dev' %}
{% if is_rhel %}
  - [ "{{ sandbox_shell }}", "-c", 'dnf install -y "kernel-modules-extra-$(uname -r)" "kernel-modules-$(uname -r)" || true; modprobe xt_addrtype 2>/dev/null || true; modprobe iptable_nat 2>/dev/null || true' ]
{% endif %}
{% if is_alpine %}
  - [ "{{ sandbox_shell }}", "-c", 'sed -i "s/^#rc_cgroup_mode=\"unified\"/rc_cgroup_mode=\"unified\"/" /etc/rc.conf 2>/dev/null || true; rm -f /run/openrc/starting/cgroups /run/openrc/stopping/cgroups; rc-update add cgroups default 2>/dev/null || true; service cgroups start 2>/dev/null || true; grep -q " /sys/fs/cgroup " /proc/mounts || { mkdir -p /sys/fs/cgroup; mount -t cgroup2 none /sys/fs/cgroup 2>/dev/null || true; }; rc-update add docker default 2>/dev/null || true; service docker start; addgroup dev docker 2>/dev/null || true' ]
{% elif is_arch or is_suse or is_debian or is_rhel %}
  - [ "{{ sandbox_shell }}", "-c", 'systemctl enable --now docker; usermod -aG docker dev' ]
{% else %}
  - [ "{{ sandbox_shell }}", "-c", 'echo "unsupported distro: {{ v1.distro }}"; exit 1' ]
{% endif %}
{% if not is_arch and not is_alpine %}
  - [ "{{ sandbox_shell }}", "-c", 'if curl -LsSf --retry 3 https://astral.sh/uv/install.sh -o /tmp/uv-install.sh; then UV_INSTALL_DIR=/usr/local/bin sh /tmp/uv-install.sh || sh /tmp/uv-install.sh || true; rm -f /tmp/uv-install.sh; fi; [ -x /root/.local/bin/uv ] && ln -sf /root/.local/bin/uv /usr/local/bin/uv || true' ]
{% endif %}
  - [ "{{ sandbox_shell }}", "-c", 'for i in 1 2 3 4 5; do docker info >/dev/null 2>&1 && break; sleep 2; done; docker --version; docker compose version || true; node --version; npm --version; uv --version; docker info >/dev/null 2>&1; touch /var/log/sandbox-provision.done' ]
{% endif %}
EOF
}

# ---------------------------------------------------------------------------
# Shared helpers.
# ---------------------------------------------------------------------------
parse_size() {
    local value="$1" n u
    if ! [[ "$value" =~ ^([0-9]+)([KkMmGgTt])?$ ]]; then
        die "$(t '无效大小' 'invalid size'): $value ($(t '使用字节或 K/M/G/T 后缀' 'use bytes or a K/M/G/T suffix'))"
    fi
    n="${BASH_REMATCH[1]}"
    u="${BASH_REMATCH[2]:-}"
    case "$u" in
        K|k) n=$((n * 1024)) ;;
        M|m) n=$((n * 1024 * 1024)) ;;
        G|g) n=$((n * 1024 * 1024 * 1024)) ;;
        T|t) n=$((n * 1024 * 1024 * 1024 * 1024)) ;;
    esac
    printf '%s\n' "$n"
}

human_size() {
    numfmt --to=iec-i --suffix=B "$1" 2>/dev/null || printf '%s bytes\n' "$1"
}

validate_sha256_hex() {
    local hex="$1" flag="$2"
    if ! [[ "$hex" =~ ^[0-9a-fA-F]{64}$ ]]; then
        die "$(t "${flag} 必须是 64 位十六进制 SHA256" "${flag} must be a 64-character hexadecimal SHA256"): $hex"
    fi
}

verify_file_sha256() {
    local file="$1" expected="$2" label="$3" remove_on_fail="${4:-0}" actual exp_lc
    validate_sha256_hex "$expected" "sha256"
    [ -f "$file" ] || die "$(t '找不到待校验文件' 'file to verify not found'): $file"
    exp_lc="${expected,,}"
    actual="$(sha256sum "$file" | awk '{print tolower($1)}')"
    if [ "$actual" != "$exp_lc" ]; then
        if [ "$remove_on_fail" -eq 1 ]; then
            rm -f -- "$file"
        fi
        die "$(t "${label} SHA256 校验失败（期望: ${exp_lc}，实际: ${actual}）" "${label} SHA256 mismatch (expected: ${exp_lc}, actual: ${actual})")"
    fi
    log "$(t "${label} SHA256 校验通过" "${label} SHA256 verified"): $file"
}

microvm_parse_cmdline() {
    local dump="$1" kernel_path="$2" uuid="$3" fstype="$4"
    python3 - "$dump" "$kernel_path" "$uuid" "$fstype" <<'PY'
import os
import re
import sys

dump, kernel_path, uuid, fstype = sys.argv[1:5]
kernel = os.path.basename(kernel_path)
lines = open(dump, errors="replace").read().splitlines()
candidates = []

for i, line in enumerate(lines):
    s = line.strip()
    m = re.match(r"(?i)^(?:linux|linuxefi|linux16)\s+(\S+)(?:\s+(.*))?$", s)
    if not m:
        continue
    kpath, args = m.group(1), (m.group(2) or "").strip()
    if os.path.basename(kpath) != kernel and kernel not in kpath:
        continue
    if "root=" not in args:
        for j in range(i + 1, min(i + 8, len(lines))):
            m2 = re.match(r"(?i)^(?:options|append)\s+(.*)$", lines[j].strip())
            if m2:
                args = m2.group(1).strip()
                break
    if "root=" in args:
        candidates.append(args)

if not candidates:
    for line in lines:
        m = re.match(r"(?i)^(?:options|append)\s+(.*)$", line.strip())
        if m and "root=" in m.group(1):
            candidates.append(m.group(1).strip())

cmdline = candidates[0] if candidates else f"root=UUID={uuid} ro rootfstype={fstype}"
cmdline = " ".join(cmdline.split())
if "root=" not in cmdline:
    cmdline = f"root=UUID={uuid} ro rootfstype={fstype} " + cmdline
if not re.search(r"(?:^|\s)ro(?:\s|$)", cmdline) and not re.search(r"(?:^|\s)rw(?:\s|$)", cmdline):
    cmdline += " ro"
if not re.search(r"(?:^|\s)console=ttyS0(?:[,:\s]|$)", cmdline):
    cmdline += " console=ttyS0"
if not re.search(r"(?:^|\s)ds=", cmdline):
    cmdline += " ds=nocloud"
print(cmdline)
PY
}

ensure_microvm_cmdline_flags() {
    local cmd="$1"
    if ! [[ "$cmd" =~ (^|[[:space:]])console=ttyS0([,:[:space:]]|$) ]]; then
        cmd="$cmd console=ttyS0"
    fi
    if ! [[ "$cmd" =~ (^|[[:space:]])ds= ]]; then
        cmd="$cmd ds=nocloud"
    fi
    printf '%s\n' "$cmd"
}

# ---------------------------------------------------------------------------
# Composable EXIT hook stack (LIFO) so nested helpers never clobber traps.
# ---------------------------------------------------------------------------
EXIT_HOOKS=()
_GF_PID=""
_GF_TMP=""
_BOOT_MVM_TMPD=""

run_exit_hooks() {
    local idx hook
    for ((idx = ${#EXIT_HOOKS[@]} - 1; idx >= 0; idx--)); do
        hook="${EXIT_HOOKS[$idx]}"
        [ -n "$hook" ] || continue
        "$hook" || true
    done
}

register_exit_hook() {
    local hook="$1"
    [ -n "$hook" ] || return 0
    EXIT_HOOKS+=("$hook")
    trap run_exit_hooks EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

unregister_exit_hook() {
    local target="$1" idx remove_idx=-1
    local -a next=()
    for ((idx = ${#EXIT_HOOKS[@]} - 1; idx >= 0; idx--)); do
        if [ "${EXIT_HOOKS[$idx]}" = "$target" ]; then
            remove_idx="$idx"
            break
        fi
    done
    [ "$remove_idx" -ge 0 ] || return 0
    for ((idx = 0; idx < ${#EXIT_HOOKS[@]}; idx++)); do
        if [ "$idx" -ne "$remove_idx" ]; then
            next+=("${EXIT_HOOKS[$idx]}")
        fi
    done
    EXIT_HOOKS=("${next[@]}")
    if [ "${#EXIT_HOOKS[@]}" -eq 0 ]; then
        trap - EXIT INT TERM
    fi
}

cleanup_gf() {
    if [ -n "${_GF_PID:-}" ]; then
        GUESTFISH_PID="$_GF_PID" guestfish --remote -- exit >/dev/null 2>&1 || true
        _GF_PID=""
    fi
    if [ -n "${_GF_TMP:-}" ]; then
        rm -rf -- "$_GF_TMP"
        _GF_TMP=""
    fi
}

cleanup_bootstrap_mvm_tmp() {
    if [ -n "${_BOOT_MVM_TMPD:-}" ]; then
        rm -rf -- "$_BOOT_MVM_TMPD"
        _BOOT_MVM_TMPD=""
    fi
}

cleanup_transient_net() {
    if [ "${NET_PERSIST:-0}" -ne 1 ] && [ -n "${VM_DIR:-}" ]; then
        cleanup_tap_network "$VM_DIR"
    fi
}

prepare_microvm_boot() {
    local base="$1" cache_root="$2" kernel_override="$3" initrd_override="$4" cmdline_override="$5"
    local key cache tmp rootdev uuid fstype kernels initrd_sel kernel_sel
    local cmdline_auto gf_out

    if [ -n "$kernel_override" ] && [ -n "$cmdline_override" ]; then
        [ -f "$kernel_override" ] || die "$(t 'kernel 不存在' 'kernel not found'): $kernel_override"
        if [ -n "$initrd_override" ]; then
            [ -f "$initrd_override" ] || die "$(t 'initrd 不存在' 'initrd not found'): $initrd_override"
        fi
        MICROVM_KERNEL="$kernel_override"
        MICROVM_INITRD="$initrd_override"
        MICROVM_CMDLINE="$(ensure_microvm_cmdline_flags "$cmdline_override")"
        return 0
    fi

    command -v guestfish >/dev/null 2>&1 \
        || die "$(t '缺少 guestfish；安装 libguestfs 工具，或用 --kernel/--initrd/--kernel-cmdline 手动提供启动产物' 'guestfish is missing; install libguestfs tools or provide --kernel/--initrd/--kernel-cmdline manually')"

    key="$(printf '%s|%s|%s\n' "$base" "$(stat -c '%s' "$base")" "$(stat -c '%Y' "$base")" | sha256sum | awk '{print substr($1, 1, 16)}')"
    cache="$cache_root/$key"
    mkdir -p "$cache"

    if [ -s "$cache/kernel" ] && [ -f "$cache/initrd" ] && [ -s "$cache/cmdline" ] && [ -s "$cache/root.uuid" ]; then
        :
    else
        tmp="$(mktemp -d)"
        _GF_TMP="$tmp"
        _GF_PID=""
        register_exit_hook cleanup_gf

        gf_out="$( ( close_vm_lock_fd; exec guestfish --listen --ro -a "$base" -i ) 2>"$tmp/guestfish.err" || true )"
        _GF_PID="$(printf '%s\n' "$gf_out" | sed -n 's/^GUESTFISH_PID=\([0-9][0-9]*\).*/\1/p' | head -1)"
        if [ -z "$_GF_PID" ]; then
            if [ -s "$tmp/guestfish.err" ]; then
                cat "$tmp/guestfish.err" >&2
            fi
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t 'guestfish 无法启动或无法识别镜像中的 Linux 系统' 'guestfish failed to start or inspect a Linux OS in the image'): $base"
        fi
        rootdev="$(GUESTFISH_PID="$_GF_PID" guestfish --remote -- inspect-get-roots 2>/dev/null | head -1 || true)"
        if [ -z "$rootdev" ]; then
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t '无法从镜像中识别 Linux 系统' 'could not find a Linux OS in the image'): $base"
        fi
        uuid="$(GUESTFISH_PID="$_GF_PID" guestfish --remote -- vfs-uuid "$rootdev" 2>/dev/null | head -1 || true)"
        fstype="$(GUESTFISH_PID="$_GF_PID" guestfish --remote -- vfs-type "$rootdev" 2>/dev/null | head -1 || true)"
        if [ -z "$uuid" ] || [ -z "$fstype" ]; then
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t '无法读取根文件系统 UUID/类型' 'could not read root filesystem UUID/type'): $base"
        fi

        kernels="$(GUESTFISH_PID="$_GF_PID" guestfish --remote -- glob-expand '/boot/vmlinuz*' 2>/dev/null || true)"
        kernel_sel="$(printf '%s\n' "$kernels" | sed '/^$/d' | sort -V | tail -1)"
        [ -n "$kernel_sel" ] || {
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t '镜像 /boot 中没有找到 vmlinuz，使用 --kernel 手动指定' 'no vmlinuz found under /boot; specify --kernel manually')"
        }
        initrd_sel="$(
            {
                GUESTFISH_PID="$_GF_PID" guestfish --remote -- glob-expand '/boot/initrd*' 2>/dev/null || true
                GUESTFISH_PID="$_GF_PID" guestfish --remote -- glob-expand '/boot/initramfs*' 2>/dev/null || true
            } | sed '/^$/d' | sort -u | sort -V | tail -1
        )"

        GUESTFISH_PID="$_GF_PID" guestfish --remote -- download "$kernel_sel" "$tmp/kernel" >/dev/null 2>&1 || {
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t '无法从镜像下载 kernel/initrd' 'failed to download kernel/initrd from the image'): $base"
        }
        if [ -n "$initrd_sel" ]; then
            GUESTFISH_PID="$_GF_PID" guestfish --remote -- download "$initrd_sel" "$tmp/initrd" >/dev/null 2>&1 || {
                cleanup_gf
                unregister_exit_hook cleanup_gf
                die "$(t '无法从镜像下载 kernel/initrd' 'failed to download kernel/initrd from the image'): $base"
            }
        fi
        [ -s "$tmp/kernel" ] || {
            cleanup_gf
            unregister_exit_hook cleanup_gf
            die "$(t '提取出的 kernel 为空' 'extracted kernel is empty'): $base"
        }
        if [ -z "$initrd_sel" ] || [ ! -s "$tmp/initrd" ]; then
            : > "$tmp/initrd"
        fi

        # shellcheck disable=SC2016
        GUESTFISH_PID="$_GF_PID" guestfish --remote -- sh \
            'for f in /boot/loader/entries/*.conf /boot/grub/grub.cfg /boot/grub2/grub.cfg /boot/extlinux/extlinux.conf /boot/extlinux.conf /boot/syslinux/syslinux.cfg; do if [ -f "$f" ]; then echo "###FILE:$f"; cat "$f"; fi; done' \
            > "$tmp/bootconfigs" 2>/dev/null || true
        GUESTFISH_PID="$_GF_PID" guestfish --remote -- exit >/dev/null 2>&1 || true
        _GF_PID=""

        cmdline_auto="$(microvm_parse_cmdline "$tmp/bootconfigs" "$kernel_sel" "$uuid" "$fstype")"

        rm -rf "$cache"
        mkdir -p "$cache"
        mv "$tmp/kernel" "$cache/kernel"
        mv "$tmp/initrd" "$cache/initrd"
        printf '%s\n' "$cmdline_auto" > "$cache/cmdline"
        printf '%s\n' "$uuid" > "$cache/root.uuid"
        printf '%s\n' "$kernel_sel" > "$cache/kernel.path"
        printf '%s\n' "$initrd_sel" > "$cache/initrd.path"
        cleanup_gf
        unregister_exit_hook cleanup_gf
    fi

    MICROVM_KERNEL="$cache/kernel"
    MICROVM_INITRD="$cache/initrd"
    MICROVM_CMDLINE="$(cat "$cache/cmdline")"
    if [ -n "$kernel_override" ]; then
        [ -f "$kernel_override" ] || die "$(t 'kernel 不存在' 'kernel not found'): $kernel_override"
        MICROVM_KERNEL="$kernel_override"
    fi
    if [ -n "$initrd_override" ]; then
        [ -f "$initrd_override" ] || die "$(t 'initrd 不存在' 'initrd not found'): $initrd_override"
        MICROVM_INITRD="$initrd_override"
    fi
    if [ -n "$cmdline_override" ]; then
        MICROVM_CMDLINE="$cmdline_override"
    fi
    MICROVM_CMDLINE="$(ensure_microvm_cmdline_flags "$MICROVM_CMDLINE")"
}

backend_needs_kernel() {
    [ "$1" != qemu ]
}

backend_needs_tap() {
    case "$1" in
        cloud-hypervisor|firecracker) return 0 ;;
        *) return 1 ;;
    esac
}

# True when the current run (BACKEND + NET_BACKEND) uses TAP/bridge/NAT and so
# needs root. Cloud Hypervisor only does so with --net-backend tap.
run_needs_tap() {
    backend_needs_tap "$BACKEND" && [ "$NET_BACKEND" = tap ]
}

# True when sandbox.sh owns companion networking processes (passt or TAP stack)
# whose lifecycle is tied to the VMM.
backend_uses_managed_net() {
    [ "$BACKEND" = cloud-hypervisor ] || run_needs_tap
}

derive_guest_mac() {
    local h
    h="$(printf '%s' "${1%/}" | sha256sum | awk '{print substr($1, 1, 8)}')"
    printf '52:54:00:%s:%s:%s\n' "${h:0:2}" "${h:2:2}" "${h:4:2}"
}

# ---------------------------------------------------------------------------
# Locking, PID safety, passt probing, and host port checks.
# ---------------------------------------------------------------------------
VM_LOCK_FD=""
VM_STATE_FILES=(
    vm.pid vm.pid.meta qemu.pid qemu.pid.meta
    vm.backend vmm.bin ch-remote.bin
    monitor.sock ch-api.sock
    ssh.user ssh.key ssh.port bind.addr net.mode
)

clear_vm_state() {
    local dir="$1" f
    [ -n "$dir" ] || return 0
    for f in "${VM_STATE_FILES[@]}"; do
        rm -f "${dir}/${f}"
    done
}

passt_supports_vhost_user() {
    command -v passt >/dev/null 2>&1 || return 1
    passt --help 2>&1 | grep -q -- '--vhost-user'
}

# Debian's passt --version emits nothing when stdout is not a TTY; fall back
# to the package manager query so version logs are never empty.
passt_version_string() {
    local v=""
    v="$(passt --version 2>&1 | head -1 || true)"
    if [ -z "$v" ] && command -v dpkg-query >/dev/null 2>&1; then
        v="$(dpkg-query -W -f='passt ${Version}\n' passt 2>/dev/null | head -1 || true)"
    fi
    if [ -z "$v" ] && command -v rpm >/dev/null 2>&1; then
        v="$(rpm -q passt 2>/dev/null | head -1 || true)"
    fi
    printf '%s\n' "${v:-passt}"
}

bootstrap_check_passt_vhost_user() {
    local pver
    if ! command -v passt >/dev/null 2>&1; then
        warn "$(t '未找到 passt；Cloud Hypervisor 默认的 passt vhost-user 模式将不可用（请安装新版 passt，或使用 sudo 与 --net-backend tap）' 'passt not found; Cloud Hypervisor default passt vhost-user mode will be unavailable (install a newer passt, or use sudo with --net-backend tap)')"
        return 1
    fi
    pver="$(passt_version_string)"
    if passt_supports_vhost_user; then
        log "$(t 'passt vhost-user 检查通过:' 'passt vhost-user check passed:') ${pver}"
        return 0
    fi
    warn "$(t "当前 passt (${pver}) 不支持 --vhost-user；Cloud Hypervisor 默认模式将不可用，请升级 passt 或使用 sudo 与 --net-backend tap" "installed passt (${pver}) does not support --vhost-user; Cloud Hypervisor default mode will be unavailable—upgrade passt or use sudo with --net-backend tap")"
    return 1
}

close_vm_lock_fd() {
    if [ -n "${VM_LOCK_FD:-}" ]; then
        exec {VM_LOCK_FD}>&- 2>/dev/null || true
        VM_LOCK_FD=""
    fi
}

acquire_vm_lock() {
    local dir="$1" lock="${1}/.lock"
    if ! command -v flock >/dev/null 2>&1; then
        warn "$(t '缺少 flock；跳过并发锁保护' 'flock not found; skipping concurrency lock')"
        return 0
    fi
    if [ -n "${VM_LOCK_FD:-}" ]; then
        return 0
    fi
    mkdir -p "$dir" 2>/dev/null \
        || die "$(t "无法创建状态目录 $dir（请检查权限或使用 sudo）" "cannot create state directory $dir (check permissions or use sudo)")"
    if ! exec {VM_LOCK_FD}>"$lock" 2>/dev/null; then
        VM_LOCK_FD=""
        die "$(t "无法打开锁文件 $lock（请检查权限或使用 sudo）" "cannot open lock file $lock (check permissions or use sudo)")"
    fi
    if ! flock -n "$VM_LOCK_FD"; then
        close_vm_lock_fd
        die "$(t "另一个 sandbox 进程正在操作 $dir（锁文件: $lock）；请等待其完成" "another sandbox process is already operating on $dir (lock: $lock); wait for it to finish")"
    fi
}

# Outputs "<state> <pgrp> <sid> <starttime>" from /proc/<pid>/stat.
proc_pid_stat() {
    local pid="$1"
    [ -r "/proc/${pid}/stat" ] || return 1
    awk '{
        i = match($0, /\)[^)]*$/)
        if (!i) exit 1
        rest = substr($0, i + 2)
        n = split(rest, a, " ")
        if (n < 20) exit 1
        print a[1], a[3], a[4], a[20]
    }' "/proc/${pid}/stat" 2>/dev/null
}

read_pid_meta_field() {
    local meta="$1" key="$2"
    [ -f "$meta" ] || return 0
    awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$meta" 2>/dev/null || true
}

record_pid_meta() {
    local pidfile="$1" pgid_flag="${2:-0}" pid i stat_line state="" pgrp="" sid="" start="" comm=""
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    for i in $(seq 1 25); do
        stat_line="$(proc_pid_stat "$pid" || true)"
        [ -n "$stat_line" ] || return 1
        read -r state pgrp sid start <<< "$stat_line"
        if [ "$state" = Z ] || [ "$state" = X ]; then
            return 1
        fi
        comm="$(tr -d '\r\n' < "/proc/${pid}/comm" 2>/dev/null || true)"
        if [ "$pgid_flag" -eq 1 ]; then
            if [ "$pgrp" != "$pid" ] || [ "$sid" != "$pid" ] || [ "$comm" = "setsid" ] || [ "$comm" = "env" ]; then
                sleep 0.02
                continue
            fi
        fi
        break
    done
    [ -n "$start" ] || return 1
    if [ "$pgid_flag" -eq 1 ] && { [ "$pgrp" != "$pid" ] || [ "$sid" != "$pid" ]; }; then
        pgid_flag=0
    fi
    printf 'starttime=%s\ncomm=%s\npgid=%s\n' "$start" "$comm" "$pgid_flag" > "${pidfile}.meta"
}

write_pid_file() {
    local pidfile="$1" pid="$2" pgid_flag="${3:-0}"
    printf '%s\n' "$pid" > "$pidfile"
    record_pid_meta "$pidfile" "$pgid_flag" || true
}

# Always returns 0 and prints one of: alive, eperm, dead, mismatch.
pid_file_state() {
    local pidfile="$1" pid stat_line state pgrp sid start meta meta_start meta_comm cur_comm
    if [ ! -f "$pidfile" ]; then
        printf 'dead\n'
        return 0
    fi
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    if ! [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        printf 'dead\n'
        return 0
    fi
    stat_line="$(proc_pid_stat "$pid" || true)"
    if [ -z "$stat_line" ]; then
        if kill -0 "$pid" 2>/dev/null; then
            printf 'alive\n'
        elif [ -d "/proc/${pid}" ]; then
            printf 'eperm\n'
        else
            printf 'dead\n'
        fi
        return 0
    fi
    read -r state pgrp sid start <<< "$stat_line"
    if [ "$state" = Z ] || [ "$state" = X ]; then
        printf 'dead\n'
        return 0
    fi
    meta="${pidfile}.meta"
    if [ -f "$meta" ]; then
        meta_start="$(read_pid_meta_field "$meta" starttime)"
        meta_comm="$(read_pid_meta_field "$meta" comm)"
        if [ -n "$meta_start" ] && [ "$start" != "$meta_start" ]; then
            printf 'mismatch\n'
            return 0
        fi
        cur_comm="$(tr -d '\r\n' < "/proc/${pid}/comm" 2>/dev/null || true)"
        if [ -n "$meta_comm" ] && [ "$meta_comm" != "setsid" ] && [ "$meta_comm" != "env" ] && [ "$cur_comm" != "$meta_comm" ]; then
            printf 'mismatch\n'
            return 0
        fi
    fi
    if kill -0 "$pid" 2>/dev/null; then
        printf 'alive\n'
    else
        printf 'eperm\n'
    fi
}

# Returns 0 if signaled, 1 if dead/eperm, 2 if PID identity mismatched.
kill_pid_file() {
    local pidfile="$1" sig="${2:-TERM}" state pid meta_pgid stat_line pgrp sid start _st
    state="$(pid_file_state "$pidfile")"
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    case "$state" in
        dead) return 1 ;;
        mismatch)
            warn "$(t "pidfile $pidfile 中的 PID $pid 身份不匹配（可能已复用），拒绝发送 SIG$sig" "PID $pid in $pidfile does not match recorded identity (likely reused); refusing to send SIG$sig")"
            return 2
            ;;
        eperm)
            warn "$(t "无权向 pidfile $pidfile 中的 PID $pid 发送 SIG$sig" "permission denied sending SIG$sig to PID $pid from $pidfile")"
            return 1
            ;;
    esac
    meta_pgid="$(read_pid_meta_field "${pidfile}.meta" pgid)"
    if [ "${meta_pgid:-0}" = "1" ]; then
        stat_line="$(proc_pid_stat "$pid" || true)"
        if [ -n "$stat_line" ]; then
            read -r _st pgrp sid start <<< "$stat_line"
            if [ "$pgrp" = "$pid" ] && [ "$sid" = "$pid" ]; then
                kill "-${sig}" -- "-${pid}" 2>/dev/null || kill "-${sig}" "$pid" 2>/dev/null || true
                return 0
            fi
        fi
    fi
    kill "-${sig}" "$pid" 2>/dev/null || true
    return 0
}

passt_log_has_bind_error() {
    local logfile="$1"
    [ -s "$logfile" ] && grep -Eiq '(address already in use|failed to bind|cannot bind|unable to bind|port forwarding.*fail)' "$logfile"
}

check_port_free() {
    local port="$1" bind_addr="${2:-${BIND_ADDR:-}}" bind_norm="" conflicts h
    local -a hosts
    bind_norm="${bind_addr#[}"
    bind_norm="${bind_norm%]}"
    if command -v ss >/dev/null 2>&1; then
        conflicts="$(ss -ltnH "sport = :${port}" 2>/dev/null | awk -v bind="$bind_norm" '
            {
                addr = $4
                sub(/:[^:]+$/, "", addr)
                gsub(/^\[|\]$/, "", addr)
                sub(/%.*$/, "", addr)
                if (bind == "" || bind == "0.0.0.0" || bind == "::" || bind == "*") {
                    print
                } else if (addr == bind || addr == "*" || addr == "0.0.0.0" || addr == "::") {
                    if (bind ~ /:/ && addr == "0.0.0.0") next
                    print
                }
            }
        ')"
        if [ -n "$conflicts" ]; then
            printf 'sandbox: %s %s\n' "$(t '主机端口已被占用:' 'host port is already in use:')" "$port" >&2
            ss -ltnp "sport = :${port}" >&2 || true
            return 1
        fi
        return 0
    fi
    case "$bind_norm" in
        ""|"*")  hosts=(127.0.0.1 ::1) ;;
        0.0.0.0) hosts=(127.0.0.1) ;;
        ::)      hosts=(::1) ;;
        *)       hosts=("$bind_norm") ;;
    esac
    for h in "${hosts[@]}"; do
        if command -v timeout >/dev/null 2>&1; then
            # shellcheck disable=SC2016
            if timeout 1 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$h" "$port" >/dev/null 2>&1; then
                printf 'sandbox: %s %s (%s)\n' "$(t '主机端口已被占用:' 'host port is already in use:')" "$port" "$h" >&2
                return 1
            fi
        elif (exec 3<>"/dev/tcp/${h}/${port}") >/dev/null 2>&1; then
            printf 'sandbox: %s %s (%s)\n' "$(t '主机端口已被占用:' 'host port is already in use:')" "$port" "$h" >&2
            return 1
        fi
    done
    return 0
}

# Unprivileged user-mode networking for Cloud Hypervisor: passt serves
# virtio-net over a vhost-user socket and handles DHCP, NAT and port forwards.
start_passt_vhost_user() {
    local dir="$1" mtu="$2" bind_addr="$3" ssh_port="$4" http_port="$5" https_port="$6"
    local net_dir="$dir/net" pid i ports bind_err=0
    PASST_SOCK="$net_dir/passt.sock"
    mkdir -p "$net_dir"
    rm -f "$PASST_SOCK"
    ports="${ssh_port}:22,${http_port}:80,${https_port}:443"
    if [ -n "$bind_addr" ]; then
        bind_addr="${bind_addr#[}"; bind_addr="${bind_addr%]}"
        ports="${bind_addr}/${ports}"
    fi
    (
        close_vm_lock_fd
        exec setsid passt --vhost-user --foreground --socket "$PASST_SOCK" \
            --mtu "$mtu" -t "$ports"
    ) </dev/null >"$net_dir/passt.log" 2>&1 &
    pid=$!
    write_pid_file "$net_dir/passt.pid" "$pid" 1
    for i in $(seq 1 50); do
        if passt_log_has_bind_error "$net_dir/passt.log"; then
            bind_err=1
            break
        fi
        if [ -S "$PASST_SOCK" ]; then
            sleep 0.25
            if passt_log_has_bind_error "$net_dir/passt.log"; then
                bind_err=1
                break
            fi
            record_pid_meta "$net_dir/passt.pid" 1 || true
            if [ "$(pid_file_state "$net_dir/passt.pid")" = alive ] && [ -S "$PASST_SOCK" ]; then
                return 0
            fi
            break
        fi
        if [ "$(pid_file_state "$net_dir/passt.pid")" != alive ]; then
            break
        fi
        sleep 0.1
    done
    if passt_log_has_bind_error "$net_dir/passt.log"; then
        bind_err=1
    fi
    cat "$net_dir/passt.log" >&2 || true
    cleanup_tap_network "$dir"
    if [ "$bind_err" -eq 1 ]; then
        die "$(t 'passt 端口绑定失败（端口可能已被占用）' 'passt failed to bind forwarding port (port may already be in use)')"
    fi
    die "$(t 'passt vhost-user 启动失败' 'passt vhost-user failed to start')"
}

list_backends() {
    if [ "$LANG_CODE" = zh ]; then
        printf '%-20s %-12s %s\n' "后端" "网络" "说明"
        row() { printf '%-20s %-12s %s\n' "$1" "$2" "$3"; }
        row qemu "passt/user" "现有 QEMU q35 云镜像 VM（默认）"
        row qemu-microvm "passt/user" "QEMU microvm 机型，直接内核启动"
        row cloud-hypervisor "passt/tap" "Cloud Hypervisor；默认 passt（无需 root），tap 需要 root"
        row firecracker "tap" "Firecracker，需要 root"
    else
        printf '%-20s %-12s %s\n' "BACKEND" "NETWORK" "DESCRIPTION"
        row() { printf '%-20s %-12s %s\n' "$1" "$2" "$3"; }
        row qemu "passt/user" "Existing QEMU q35 cloud VM (default)"
        row qemu-microvm "passt/user" "QEMU microvm machine with direct kernel boot"
        row cloud-hypervisor "passt/tap" "Cloud Hypervisor; passt by default (no root), tap requires root"
        row firecracker "tap" "Firecracker; requires root"
    fi
}

mvm_net_names() {
    local dir="$1" norm h octet
    norm="${dir%/}"
    [ -n "$norm" ] || norm="/"
    h="$(printf '%s' "$norm" | sha256sum | awk '{print substr($1, 1, 8)}')"
    octet=$(( (16#${h:0:2} % 254) + 1 ))
    MVM_OCTET="$octet"
    MVM_BRIDGE="sb${h}"
    MVM_TAP="st${h}"
    MVM_NFT_TABLE="sb_${h}"
    MVM_NET_DIR="$dir/net"
    MVM_GUEST_IP="10.233.${octet}.2"
    MVM_BRIDGE_IP="10.233.${octet}.1"
    MVM_NETWORK="10.233.${octet}.0/24"
    MVM_GUEST_MAC="52:54:00:${h:0:2}:${h:2:2}:${h:4:2}"
}

mvm_subnet_in_use() {
    local octet="$1" snapshot="${2:-}"
    if [ -z "$snapshot" ]; then
        command -v ip >/dev/null 2>&1 || return 1
        snapshot="$(ip -4 route show 2>/dev/null || true)"$'\n'"$(ip -4 addr show 2>/dev/null || true)"
    fi
    [[ "$snapshot" =~ (^|[[:space:]])10\.233\.${octet}\. ]]
}

mvm_resolve_free_subnet() {
    local base_octet="${MVM_OCTET:-1}" offset cand snapshot=""
    if command -v ip >/dev/null 2>&1; then
        snapshot="$(ip -4 route show 2>/dev/null || true)"$'\n'"$(ip -4 addr show 2>/dev/null || true)"
    fi
    for ((offset = 0; offset < 254; offset++)); do
        cand=$(( ((base_octet - 1 + offset) % 254) + 1 ))
        if ! mvm_subnet_in_use "$cand" "$snapshot"; then
            MVM_OCTET="$cand"
            MVM_GUEST_IP="10.233.${cand}.2"
            MVM_BRIDGE_IP="10.233.${cand}.1"
            MVM_NETWORK="10.233.${cand}.0/24"
            if [ "$offset" -gt 0 ]; then
                log "$(t "TAP 子网 10.233.${base_octet}.0/24 已被占用，顺延使用 10.233.${cand}.0/24" "TAP subnet 10.233.${base_octet}.0/24 is in use; rolling over to 10.233.${cand}.0/24")"
            fi
            return 0
        fi
    done
    die "$(t '10.233.1.0/24 ~ 10.233.254.0/24 网段已全部占用' 'all TAP subnets in 10.233.1.0/24..10.233.254.0/24 are in use')"
}

cleanup_tap_network() {
    local dir="$1" net_dir f pid tbl tap bridge
    [ -n "$dir" ] || return 0
    net_dir="$dir/net"
    [ -d "$net_dir" ] || return 0

    if [ -d "$net_dir" ]; then
        local signaled=0
        while IFS= read -r f; do
            if kill_pid_file "$f" TERM; then
                signaled=1
            fi
        done < <(find "$net_dir" -maxdepth 1 -type f -name '*.pid' 2>/dev/null)
        if [ "$signaled" -eq 1 ]; then
            sleep 0.2
        fi
        while IFS= read -r f; do
            kill_pid_file "$f" KILL || true
        done < <(find "$net_dir" -maxdepth 1 -type f -name '*.pid' 2>/dev/null)
    fi

    if [ -f "$net_dir/nft.table" ]; then
        tbl="$(cat "$net_dir/nft.table" 2>/dev/null || true)"
        if [ -n "$tbl" ]; then
            nft delete table inet "$tbl" 2>/dev/null || true
        fi
    fi
    if [ -f "$net_dir/tap" ]; then
        tap="$(cat "$net_dir/tap" 2>/dev/null || true)"
        if [ -n "$tap" ]; then
            ip link del "$tap" 2>/dev/null || true
        fi
    fi
    if [ -f "$net_dir/bridge" ]; then
        bridge="$(cat "$net_dir/bridge" 2>/dev/null || true)"
        if [ -n "$bridge" ]; then
            ip link del "$bridge" 2>/dev/null || true
        fi
    fi
    if [ -f "$net_dir/iptables.network" ] && command -v iptables >/dev/null 2>&1; then
        local net
        net="$(cat "$net_dir/iptables.network" 2>/dev/null || true)"
        if [ -n "$net" ]; then
            iptables -D FORWARD -s "$net" -j ACCEPT 2>/dev/null || true
            iptables -D FORWARD -d "$net" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
            iptables -D FORWARD -d "$net" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
            iptables -D FORWARD -d "$net" -j ACCEPT 2>/dev/null || true
        fi
    fi
    if [ -f "$net_dir/iptables.bridge" ] && command -v iptables >/dev/null 2>&1; then
        local ibr
        ibr="$(cat "$net_dir/iptables.bridge" 2>/dev/null || true)"
        if [ -n "$ibr" ]; then
            iptables -D INPUT -i "$ibr" -p udp --dport 67 -j ACCEPT 2>/dev/null || true
            iptables -D INPUT -i "$ibr" -p udp --dport 53 -j ACCEPT 2>/dev/null || true
            iptables -D INPUT -i "$ibr" -p tcp --dport 53 -j ACCEPT 2>/dev/null || true
        fi
    fi
    if [ -f "$net_dir/ip_forward.changed" ]; then
        if ! ip -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | grep -Eq '^sb[0-9a-f]{8}$'; then
            printf '0\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
        fi
    fi
    rm -rf "$net_dir"
}

start_socat_listener() {
    local label="$1" proto="$2" bind="$3" host_port="$4" guest_port="$5"
    local listen pid
    case "$proto" in
        tcp4)
            if [ -n "$bind" ]; then
                listen="TCP-LISTEN:${host_port},bind=${bind},reuseaddr,fork"
            else
                listen="TCP-LISTEN:${host_port},reuseaddr,fork"
            fi
            ;;
        tcp6)
            if [ -n "$bind" ]; then
                listen="TCP6-LISTEN:${host_port},bind=[${bind}],reuseaddr,fork,ipv6only=1"
            else
                listen="TCP6-LISTEN:${host_port},reuseaddr,fork,ipv6only=1"
            fi
            ;;
        *) return 1 ;;
    esac
    (
        close_vm_lock_fd
        exec setsid socat "$listen" "TCP:${MVM_GUEST_IP}:${guest_port}"
    ) </dev/null >"$MVM_NET_DIR/socat-${label}.log" 2>&1 &
    pid=$!
    write_pid_file "$MVM_NET_DIR/socat-${label}.pid" "$pid" 1
    sleep 0.15
    if [ "$(pid_file_state "$MVM_NET_DIR/socat-${label}.pid")" = alive ]; then
        record_pid_meta "$MVM_NET_DIR/socat-${label}.pid" 1 || true
        return 0
    fi
    rm -f "$MVM_NET_DIR/socat-${label}.pid" "$MVM_NET_DIR/socat-${label}.pid.meta"
    return 1
}

setup_tap_network() {
    local dir="$1" mtu="$2" bind_addr="$3" ssh_port="$4" http_port="$5" https_port="$6"
    local bind4="" bind6="" pair hp gp
    mvm_net_names "$dir"
    cleanup_tap_network "$dir"
    mkdir -p "$MVM_NET_DIR"
    mvm_resolve_free_subnet

    [ "$(id -u)" -eq 0 ] || die "$(t 'TAP 网络需要 root（用于创建网桥、TAP 和 NAT 规则）' 'TAP networking requires root (bridge, TAP and NAT rules)')"

    if [ -n "$bind_addr" ]; then
        case "$bind_addr" in
            *:*) bind6="${bind_addr#[}"; bind6="${bind6%]}" ;;
            *) bind4="$bind_addr" ;;
        esac
    fi

    ip link add "$MVM_BRIDGE" type bridge
    printf '%s\n' "$MVM_BRIDGE" > "$MVM_NET_DIR/bridge"
    ip addr add "${MVM_BRIDGE_IP}/24" dev "$MVM_BRIDGE"
    ip link set "$MVM_BRIDGE" up
    ip tuntap add dev "$MVM_TAP" mode tap
    printf '%s\n' "$MVM_TAP" > "$MVM_NET_DIR/tap"
    ip link set "$MVM_TAP" up
    ip link set "$MVM_TAP" master "$MVM_BRIDGE"

    local orig_forward
    orig_forward="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || true)"
    if [ "$orig_forward" = 0 ]; then
        printf '1\n' > /proc/sys/net/ipv4/ip_forward
        printf '1\n' > "$MVM_NET_DIR/ip_forward.changed"
    fi

    printf '%s\n' "$MVM_NFT_TABLE" > "$MVM_NET_DIR/nft.table"
    if ! nft add table inet "$MVM_NFT_TABLE" 2>"$MVM_NET_DIR/nft.log" \
        || ! nft "add chain inet $MVM_NFT_TABLE natpost { type nat hook postrouting priority srcnat; policy accept; }" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add rule inet $MVM_NFT_TABLE natpost ip saddr $MVM_NETWORK masquerade" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add chain inet $MVM_NFT_TABLE forward { type filter hook forward priority 0; policy accept; }" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add rule inet $MVM_NFT_TABLE forward ip saddr $MVM_NETWORK accept" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add rule inet $MVM_NFT_TABLE forward ip daddr $MVM_NETWORK ct state established,related accept" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add chain inet $MVM_NFT_TABLE input { type filter hook input priority 0; policy accept; }" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add rule inet $MVM_NFT_TABLE input iifname \"$MVM_BRIDGE\" udp dport { 53, 67 } accept" 2>>"$MVM_NET_DIR/nft.log" \
        || ! nft "add rule inet $MVM_NFT_TABLE input iifname \"$MVM_BRIDGE\" tcp dport 53 accept" 2>>"$MVM_NET_DIR/nft.log"; then
        cat "$MVM_NET_DIR/nft.log" >&2 || true
        cleanup_tap_network "$dir"
        die "$(t '无法建立 nftables NAT 规则' 'failed to install nftables NAT rules')"
    fi

    if command -v iptables >/dev/null 2>&1; then
        iptables -I FORWARD 1 -s "$MVM_NETWORK" -j ACCEPT 2>/dev/null || true
        iptables -I FORWARD 1 -d "$MVM_NETWORK" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
            || iptables -I FORWARD 1 -d "$MVM_NETWORK" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
            || true
        printf '%s\n' "$MVM_NETWORK" > "$MVM_NET_DIR/iptables.network"
        iptables -I INPUT 1 -i "$MVM_BRIDGE" -p udp --dport 67 -j ACCEPT 2>/dev/null || true
        iptables -I INPUT 1 -i "$MVM_BRIDGE" -p udp --dport 53 -j ACCEPT 2>/dev/null || true
        iptables -I INPUT 1 -i "$MVM_BRIDGE" -p tcp --dport 53 -j ACCEPT 2>/dev/null || true
        printf '%s\n' "$MVM_BRIDGE" > "$MVM_NET_DIR/iptables.bridge"
    fi

    (
        close_vm_lock_fd
        exec setsid dnsmasq --conf-file=/dev/null --keep-in-foreground \
            --interface="$MVM_BRIDGE" --bind-interfaces --dhcp-authoritative \
            --dhcp-range="${MVM_GUEST_IP},${MVM_GUEST_IP},255.255.255.0,12h" \
            --dhcp-host="${MVM_GUEST_MAC},${MVM_GUEST_IP},12h" \
            --dhcp-option=option:router,"$MVM_BRIDGE_IP" \
            --dhcp-option=option:dns-server,"$MVM_BRIDGE_IP" \
            --dhcp-option=26,"$mtu"
    ) </dev/null >"$MVM_NET_DIR/dnsmasq.log" 2>&1 &
    local dpid=$!
    write_pid_file "$MVM_NET_DIR/dnsmasq.pid" "$dpid" 1
    sleep 0.3
    if [ "$(pid_file_state "$MVM_NET_DIR/dnsmasq.pid")" != alive ]; then
        cat "$MVM_NET_DIR/dnsmasq.log" >&2 || true
        cleanup_tap_network "$dir"
        die "$(t 'dnsmasq 启动失败' 'dnsmasq failed to start')"
    fi
    record_pid_meta "$MVM_NET_DIR/dnsmasq.pid" 1 || true

    for pair in "${ssh_port}:22" "${http_port}:80" "${https_port}:443"; do
        hp="${pair%%:*}"; gp="${pair##*:}"
        if [ -n "$bind4" ]; then
            start_socat_listener "${hp}-v4" tcp4 "$bind4" "$hp" "$gp" \
                || { cleanup_tap_network "$dir"; die "$(t '主机端口转发启动失败' 'failed to start host port forward'): $hp"; }
        elif [ -n "$bind6" ]; then
            start_socat_listener "${hp}-v6" tcp6 "$bind6" "$hp" "$gp" \
                || { cleanup_tap_network "$dir"; die "$(t '主机端口转发启动失败' 'failed to start host port forward'): $hp"; }
        else
            start_socat_listener "${hp}-v4" tcp4 "" "$hp" "$gp" \
                || { cleanup_tap_network "$dir"; die "$(t '主机端口转发启动失败' 'failed to start host port forward'): $hp"; }
            if ! start_socat_listener "${hp}-v6" tcp6 "" "$hp" "$gp"; then
                warn "$(t "IPv6 端口转发未启动: $hp" "IPv6 port forward was not started: $hp")"
            fi
        fi
    done
}

stop_cloud_hypervisor() {
    local pidfile="$1" api_socket="$2" ch_remote="$3" pid i
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [ "$(pid_file_state "$pidfile")" = alive ] || return 0
    if [ -n "$ch_remote" ] && [ -x "$ch_remote" ]; then
        log "$(t '正在请求 Cloud Hypervisor 电源按钮，pid' 'requesting Cloud Hypervisor power button for pid') $pid"
        "$ch_remote" --api-socket "$api_socket" power-button >/dev/null 2>&1 || true
        for i in $(seq 1 60); do
            [ "$(pid_file_state "$pidfile")" = alive ] || return 0
            sleep 1
        done
        warn "$(t 'guest 60 秒内没有关机；请求关闭 VMM' 'guest did not power off in 60s; requesting VMM shutdown')"
        "$ch_remote" --api-socket "$api_socket" shutdown-vmm >/dev/null 2>&1 || true
        for i in $(seq 1 5); do
            [ "$(pid_file_state "$pidfile")" = alive ] || return 0
            sleep 1
        done
    fi
}

stop_firecracker() {
    local pidfile="$1" dir="$2" user key port host bind i
    [ "$(pid_file_state "$pidfile")" = alive ] || return 0
    user="$(cat "$dir/ssh.user" 2>/dev/null || true)"
    key="$(cat "$dir/ssh.key" 2>/dev/null || true)"
    port="$(cat "$dir/ssh.port" 2>/dev/null || true)"
    bind="$(cat "$dir/bind.addr" 2>/dev/null || true)"
    host="$(probe_host "$bind")"
    if [ -n "$user" ] && [ -n "$key" ] && [ -f "$key" ] && [ -n "$port" ]; then
        log "$(t '正在通过 SSH 同步并关闭 Firecracker guest' 'syncing and shutting down the Firecracker guest over SSH')"
        ssh -i "$key" -p "$port" \
            -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
            -o LogLevel=ERROR "$user@$host" 'sudo sync; sudo poweroff' >/dev/null 2>&1 || true
        for i in $(seq 1 10); do
            [ "$(pid_file_state "$pidfile")" = alive ] || return 0
            if ! ssh-keyscan -T 1 -p "$port" "$host" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        sleep 2
    else
        warn "$(t '没有可用的 SSH 密钥，跳过 guest 同步' 'no usable SSH key; skipping guest sync')"
    fi
}

stop_via_monitor() {
    python3 - "$1" <<'PY'
import socket
import sys
import time

sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(3)
sock.connect(sys.argv[1])
time.sleep(0.2)
try:
    sock.recv(65536)
except OSError:
    pass
sock.sendall(b"system_powerdown\n")
time.sleep(0.5)
sock.close()
PY
}

img_format() {
    "$QEMU_IMG" info "$1" 2>/dev/null | sed -n 's/^file format: //p' | head -1
}

img_virtual_size() {
    "$QEMU_IMG" info "$1" 2>/dev/null \
        | sed -n 's/^virtual size: .* (\([0-9][0-9]*\) bytes)$/\1/p' \
        | head -1
}

probe_host() {
    local host="${1:-$BIND_ADDR}"
    host="${host#[}"
    host="${host%]}"
    if [ -z "$host" ]; then
        host="127.0.0.1"
    fi
    case "$host" in
        0.0.0.0) host="127.0.0.1" ;;
        ::) host="::1" ;;
    esac
    printf '%s\n' "$host"
}

print_ssh_hint() {
    local host cmd
    host="$(probe_host)"
    cmd="ssh -p ${SSH_PORT}"
    if [ -n "$SSH_KEY" ]; then
        cmd+=" -i ${SSH_KEY}"
    fi
    cmd+=" ${SSH_USER}@${host}"
    printf '%s\n' "$cmd"
}

check_runtime_alive() {
    local dir="$1" vmm_pf="" st pst
    if [ -f "$dir/vm.pid" ]; then
        vmm_pf="$dir/vm.pid"
    elif [ -f "$dir/qemu.pid" ]; then
        vmm_pf="$dir/qemu.pid"
    fi
    if [ -n "$vmm_pf" ]; then
        st="$(pid_file_state "$vmm_pf")"
        if [ "$st" = dead ] || [ "$st" = mismatch ]; then
            return 1
        fi
    fi
    if [ -f "$dir/net/passt.pid" ]; then
        pst="$(pid_file_state "$dir/net/passt.pid")"
        if [ "$pst" = dead ] || [ "$pst" = mismatch ] || passt_log_has_bind_error "$dir/net/passt.log"; then
            warn "$(t 'passt 进程异常退出或端口绑定失败' 'passt exited prematurely or failed to bind ports')"
            tail -n 20 "$dir/net/passt.log" >&2 || true
            return 1
        fi
    fi
    return 0
}

wait_for_ssh_port() {
    local deadline host
    host="$(probe_host)"
    deadline=$(( SECONDS + WAIT_TIMEOUT ))
    while [ "$SECONDS" -lt "$deadline" ]; do
        check_runtime_alive "$VM_DIR" || return 1
        # A successful authenticated connection is the strongest readiness
        # signal: it covers both host keys and the cloud-init user. When an
        # SSH key is configured, require authentication instead of falling
        # back to ssh-keyscan (which succeeds before the user is created).
        if [ -n "$SSH_KEY" ] && [ -f "$SSH_KEY" ]; then
            if ssh -i "$SSH_KEY" -p "$SSH_PORT" \
                -o BatchMode=yes -o StrictHostKeyChecking=no \
                -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
                -o LogLevel=ERROR "$SSH_USER@$host" true >/dev/null 2>&1; then
                sleep 5
                if ssh -i "$SSH_KEY" -p "$SSH_PORT" \
                    -o BatchMode=yes -o StrictHostKeyChecking=no \
                    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
                    -o LogLevel=ERROR "$SSH_USER@$host" true >/dev/null 2>&1; then
                    return 0
                fi
            fi
        else
            # Without a known SSH key (e.g. custom user-data.yaml), fall back
            # to ssh-keyscan, which performs a real SSH handshake. sshd still
            # restarts during cloud-init, so require a second success.
            if ssh-keyscan -T 2 -p "$SSH_PORT" "$host" >/dev/null 2>&1; then
                sleep 6
                if ssh-keyscan -T 2 -p "$SSH_PORT" "$host" >/dev/null 2>&1; then
                    return 0
                fi
            fi
        fi
        check_runtime_alive "$VM_DIR" || return 1
        sleep 2
    done
    return 1
}

do_stop() {
    local pid pidfile backend ch_api ch_remote net_mode st
    [ -d "$VM_DIR" ] || die "$(t '找不到运行中的 VM' 'no running VM found')"
    # Pre-check root requirement before acquiring lock so non-root stop on a
    # root-owned TAP VM reports the clear root-required error.
    backend="$(cat "$VM_DIR/vm.backend" 2>/dev/null || true)"
    if [ -z "$backend" ]; then
        [ -f "$VM_DIR/qemu.pid" ] && backend=qemu
    fi
    if [ -n "$backend" ]; then
        net_mode="$(cat "$VM_DIR/net.mode" 2>/dev/null || true)"
        if [ -z "$net_mode" ]; then
            if backend_needs_tap "$backend"; then net_mode=tap; else net_mode=user; fi
        fi
        if [ "$net_mode" = tap ] && [ "$(id -u)" -ne 0 ]; then
            die "$(t '停止此 backend 需要 root（用于结束进程和清理 TAP 网络）' 'stopping this backend requires root (to stop the process and clean up TAP networking)')"
        fi
    fi

    acquire_vm_lock "$VM_DIR"

    backend="$(cat "$VM_DIR/vm.backend" 2>/dev/null || true)"
    if [ -z "$backend" ]; then
        [ -f "$VM_DIR/qemu.pid" ] && backend=qemu
    fi
    if [ -z "$backend" ]; then
        die "$(t '找不到运行中的 VM' 'no running VM found')"
    fi
    case "$backend" in
        qemu|qemu-microvm) pidfile="$VM_DIR/qemu.pid" ;;
        cloud-hypervisor|firecracker) pidfile="$VM_DIR/vm.pid" ;;
        *) die "$(t '未知 backend' 'unknown backend'): $backend" ;;
    esac
    if [ ! -f "$pidfile" ] && [ -f "$VM_DIR/vm.pid" ]; then
        pidfile="$VM_DIR/vm.pid"
    fi
    if [ ! -f "$pidfile" ]; then
        die "$(t '找不到 pidfile' 'no pidfile at'): $pidfile"
    fi
    net_mode="$(cat "$VM_DIR/net.mode" 2>/dev/null || true)"
    if [ -z "$net_mode" ]; then
        if backend_needs_tap "$backend"; then net_mode=tap; else net_mode=user; fi
    fi
    if [ "$net_mode" = tap ] && [ "$(id -u)" -ne 0 ]; then
        die "$(t '停止此 backend 需要 root（用于结束进程和清理 TAP 网络）' 'stopping this backend requires root (to stop the process and clean up TAP networking)')"
    fi
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    st="$(pid_file_state "$pidfile")"
    if [ "$st" = eperm ]; then
        die "$(t '无权停止运行中的 VM，pid' 'permission denied stopping running VM, pid') $pid ($(t '请使用 sudo' 'try running with sudo'))"
    fi
    if [ "$st" = dead ] || [ "$st" = mismatch ]; then
        if [ "$st" = mismatch ]; then
            warn "$(t "pidfile $pidfile 中的 PID $pid 已复用，拒绝终止并清理残留状态" "PID $pid in $pidfile was reused; refusing to terminate and cleaning stale state")"
        fi
        clear_vm_state "$VM_DIR"
        cleanup_tap_network "$VM_DIR"
        die "$(t '没有运行中的 VM（已清理失效 pidfile）' 'no running VM (stale pidfile removed)')"
    fi

    case "$backend" in
        qemu|qemu-microvm)
            log "$(t '正在请求 ACPI 关机，pid' 'requesting ACPI poweroff for pid') $pid"
            if [ -S "$VM_DIR/monitor.sock" ] && command -v python3 >/dev/null 2>&1; then
                if ! stop_via_monitor "$VM_DIR/monitor.sock" 2>/dev/null; then
                    warn "$(t 'monitor 命令失败；发送 SIGTERM' 'monitor command failed; sending SIGTERM')"
                    kill_pid_file "$pidfile" TERM || true
                fi
            else
                warn "$(t 'monitor socket 不可用；发送 SIGTERM' 'monitor socket unavailable; sending SIGTERM')"
                kill_pid_file "$pidfile" TERM || true
            fi
            for _ in $(seq 1 60); do
                if [ "$(pid_file_state "$pidfile")" != alive ]; then
                    break
                fi
                sleep 1
            done
            ;;
        cloud-hypervisor)
            ch_api="$VM_DIR/ch-api.sock"
            ch_remote="$(cat "$VM_DIR/ch-remote.bin" 2>/dev/null || true)"
            if [ -n "$ch_remote" ] && [ -x "$ch_remote" ] && [ -S "$ch_api" ]; then
                stop_cloud_hypervisor "$pidfile" "$ch_api" "$ch_remote"
            else
                warn "$(t 'Cloud Hypervisor API 不可用；发送 SIGTERM' 'Cloud Hypervisor API unavailable; sending SIGTERM')"
            fi
            ;;
        firecracker)
            stop_firecracker "$pidfile" "$VM_DIR"
            ;;
    esac

    if [ "$(pid_file_state "$pidfile")" = alive ]; then
        case "$backend" in
            qemu|qemu-microvm)
                warn "$(t 'guest 60 秒内没有关机；发送 SIGTERM' 'guest did not power off in 60s; sending SIGTERM')" ;;
            cloud-hypervisor)
                warn "$(t 'Cloud Hypervisor 仍在运行；发送 SIGTERM' 'Cloud Hypervisor is still running; sending SIGTERM')" ;;
            firecracker)
                log "$(t '正在结束 Firecracker 进程' 'terminating the Firecracker process')" ;;
        esac
        kill_pid_file "$pidfile" TERM || true
        for _ in $(seq 1 10); do
            if [ "$(pid_file_state "$pidfile")" != alive ]; then
                break
            fi
            sleep 1
        done
    fi
    if [ "$(pid_file_state "$pidfile")" = alive ]; then
        warn "$(t 'VM 仍在运行；发送 SIGKILL' 'still running; sending SIGKILL')"
        kill_pid_file "$pidfile" KILL || true
        for _ in $(seq 1 3); do
            [ "$(pid_file_state "$pidfile")" = alive ] || break
            sleep 1
        done
    fi
    if [ "$(pid_file_state "$pidfile")" = alive ]; then
        die "$(t '无法终止 VM 进程，pid' 'failed to terminate VM process, pid') $pid"
    fi
    cleanup_tap_network "$VM_DIR"
    clear_vm_state "$VM_DIR"
    log "$(t 'VM 已停止' 'VM stopped')"
}

# ---------------------------------------------------------------------------
# bootstrap
# ---------------------------------------------------------------------------
bootstrap_installed_ok() {
    local ver_re="${BOOT_VER//./\\.}"
    [ -x "$BOOT_QEMU_BIN" ] || return 1
    "$BOOT_QEMU_BIN" --version 2>/dev/null | grep -Eq "version ${ver_re}([^0-9]|$)" || return 1
    "$BOOT_QEMU_BIN" -netdev help 2>&1 | grep -qi passt || return 1
}

bootstrap_microvm_install() {
    local fc_ver="$1" fc_sha="$2" ch_ver="$3" ch_sha="$4" chr_sha="$5"
    local arch tmpd ver_out
    arch="$(uname -m)"
    [ "$arch" = x86_64 ] || die "$(t 'MicroVM 静态二进制当前只支持 x86_64' 'MicroVM static binaries are currently x86_64 only')"
    mkdir -p /usr/local/bin
    tmpd="$(mktemp -d)"
    _BOOT_MVM_TMPD="$tmpd"
    register_exit_hook cleanup_bootstrap_mvm_tmp

    if [ -x /usr/local/bin/cloud-hypervisor ] \
        && /usr/local/bin/cloud-hypervisor --version 2>/dev/null | grep -q "$ch_ver"; then
        log "$(t 'Cloud Hypervisor 已安装；跳过下载' 'Cloud Hypervisor is already installed; skipping download')"
    else
        log "$(t '正在下载 Cloud Hypervisor' 'downloading Cloud Hypervisor') $ch_ver"
        curl -fL --retry 3 --remove-on-error -o "$tmpd/cloud-hypervisor" \
            "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/${ch_ver}/cloud-hypervisor-static"
        printf '%s  %s\n' "$ch_sha" "$tmpd/cloud-hypervisor" | sha256sum -c -
        install -m 0755 "$tmpd/cloud-hypervisor" /usr/local/bin/cloud-hypervisor
    fi

    if [ -x /usr/local/bin/ch-remote ] \
        && /usr/local/bin/ch-remote --version 2>/dev/null | grep -q "$ch_ver"; then
        log "$(t 'ch-remote 已安装；跳过下载' 'ch-remote is already installed; skipping download')"
    else
        log "$(t '正在下载 ch-remote' 'downloading ch-remote')"
        curl -fL --retry 3 --remove-on-error -o "$tmpd/ch-remote" \
            "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/${ch_ver}/ch-remote-static"
        printf '%s  %s\n' "$chr_sha" "$tmpd/ch-remote" | sha256sum -c -
        install -m 0755 "$tmpd/ch-remote" /usr/local/bin/ch-remote
    fi

    if [ -x /usr/local/bin/firecracker ] \
        && /usr/local/bin/firecracker --version 2>/dev/null | grep -q "Firecracker ${fc_ver}"; then
        log "$(t 'Firecracker 已安装；跳过下载' 'Firecracker is already installed; skipping download')"
    else
        log "$(t '正在下载 Firecracker' 'downloading Firecracker') $fc_ver"
        curl -fL --retry 3 --remove-on-error -o "$tmpd/firecracker.tgz" \
            "https://github.com/firecracker-microvm/firecracker/releases/download/${fc_ver}/firecracker-${fc_ver}-x86_64.tgz"
        printf '%s  %s\n' "$fc_sha" "$tmpd/firecracker.tgz" | sha256sum -c -
        tar -xzf "$tmpd/firecracker.tgz" -C "$tmpd"
        local fc_bin
        fc_bin="$(find "$tmpd" -type f -name "firecracker-${fc_ver}-x86_64" | head -1)"
        [ -n "$fc_bin" ] || die "$(t 'Firecracker 压缩包中没有找到可执行文件' 'Firecracker binary not found in archive')"
        install -m 0755 "$fc_bin" /usr/local/bin/firecracker
    fi
    cleanup_bootstrap_mvm_tmp
    unregister_exit_hook cleanup_bootstrap_mvm_tmp
    ver_out="$(/usr/local/bin/cloud-hypervisor --version 2>/dev/null || true)"
    log "$(t '完成:' 'done:') $ver_out"
    ver_out="$(/usr/local/bin/firecracker --version 2>/dev/null | head -1 || true)"
    log "$(t '完成:' 'done:') $ver_out"
    bootstrap_check_passt_vhost_user || true
}

bootstrap_main() {
    BOOT_QEMU_VERSION="${QEMU_VERSION:-v11.1.2}"
    BOOT_QEMU_SHA256="${QEMU_SHA256:-}"
    BOOT_JOBS="${JOBS:-$(nproc)}"
    BOOT_LTO="${LTO:-1}"
    BOOT_KEEP_OLD_BUILDS=0
    BOOT_FORCE_REBUILD=0
    BOOT_SKIP_DEPS=0
    BOOT_DRY_RUN=0
    BOOT_MICROVM=0
    local default_fc_ver="v1.19.0"
    local default_fc_sha="400ed33374acad0ab938d0462bfcc4b86a972ea0ae36c8caaab2cf9dc9df5d4a"
    local default_ch_ver="v55.0"
    local default_ch_sha="ce7133bf535ed5a4e2a63ea1f26025445a5b1241f73ddfb81ff2fbcb2e803a59"
    local default_chr_sha="2a77651c6a628a5a0edf9ec07b79a2996104577662489ec670ae65511f17ba69"

    BOOT_FC_VERSION="${FIRECRACKER_VERSION:-$default_fc_ver}"
    BOOT_FC_SHA256="${FIRECRACKER_SHA256:-$default_fc_sha}"
    BOOT_CH_VERSION="${CLOUD_HYPERVISOR_VERSION:-$default_ch_ver}"
    BOOT_CH_SHA256="${CLOUD_HYPERVISOR_SHA256:-$default_ch_sha}"
    BOOT_CH_REMOTE_SHA256="${CH_REMOTE_SHA256:-$default_chr_sha}"

    while [ $# -gt 0 ]; do
        case "$1" in
            --microvm)      BOOT_MICROVM=1; shift ;;
            --firecracker-version) BOOT_FC_VERSION="${2:?missing value for --firecracker-version}"; shift 2 ;;
            --firecracker-sha256)  BOOT_FC_SHA256="${2:?missing value for --firecracker-sha256}"; shift 2 ;;
            --cloud-hypervisor-version) BOOT_CH_VERSION="${2:?missing value for --cloud-hypervisor-version}"; shift 2 ;;
            --cloud-hypervisor-sha256)  BOOT_CH_SHA256="${2:?missing value for --cloud-hypervisor-sha256}"; shift 2 ;;
            --ch-remote-sha256)   BOOT_CH_REMOTE_SHA256="${2:?missing value for --ch-remote-sha256}"; shift 2 ;;
            --qemu-version) BOOT_QEMU_VERSION="${2:?missing value for --qemu-version}"; shift 2 ;;
            --qemu-sha256)  BOOT_QEMU_SHA256="${2:?missing value for --qemu-sha256}"; shift 2 ;;
            --jobs)         BOOT_JOBS="${2:?missing value for --jobs}"; shift 2 ;;
            --lto)          BOOT_LTO=1; shift ;;
            --no-lto)       BOOT_LTO=0; shift ;;
            --keep-old-builds) BOOT_KEEP_OLD_BUILDS=1; shift ;;
            --force-rebuild)   BOOT_FORCE_REBUILD=1; shift ;;
            --skip-deps)    BOOT_SKIP_DEPS=1; shift ;;
            --dry-run)      BOOT_DRY_RUN=1; shift ;;
            --lang)         resolve_lang "${2:?missing value for --lang}"; shift 2 ;;
            --lang=*)       resolve_lang "${1#*=}"; shift ;;
            -h|--help)      bootstrap_usage; exit 0 ;;
            *) die "$(t '未知选项' 'unknown option'): $1" ;;
        esac
    done

    if ! [[ "$BOOT_JOBS" =~ ^[1-9][0-9]*$ ]]; then
        die "$(t '--jobs 必须是正整数' '--jobs must be a positive integer')"
    fi
    if [ -n "$BOOT_QEMU_SHA256" ]; then
        validate_sha256_hex "$BOOT_QEMU_SHA256" "--qemu-sha256"
    fi
    if [ "$BOOT_MICROVM" -eq 1 ]; then
        if [ "$BOOT_FC_VERSION" != "$default_fc_ver" ] && [ "$BOOT_FC_SHA256" = "$default_fc_sha" ]; then
            die "$(t '更改 --firecracker-version 时必须同时指定 --firecracker-sha256' 'changing --firecracker-version also requires --firecracker-sha256')"
        fi
        if [ "$BOOT_CH_VERSION" != "$default_ch_ver" ] \
            && { [ "$BOOT_CH_SHA256" = "$default_ch_sha" ] || [ "$BOOT_CH_REMOTE_SHA256" = "$default_chr_sha" ]; }; then
            die "$(t '更改 --cloud-hypervisor-version 时必须同时指定 --cloud-hypervisor-sha256 和 --ch-remote-sha256' 'changing --cloud-hypervisor-version also requires --cloud-hypervisor-sha256 and --ch-remote-sha256')"
        fi
    fi

    if [ "$BOOT_QEMU_VERSION" = "latest" ]; then
        BOOT_TAG=""
        if command -v git >/dev/null 2>&1; then
            BOOT_TAG="$(git ls-remote --tags --refs https://gitlab.com/qemu-project/qemu.git 'v*' 2>/dev/null \
                | awk -F/ '{print $NF}' \
                | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
                | sort -V | tail -1 || true)"
        fi
        if [ -z "$BOOT_TAG" ]; then
            BOOT_TAG="$(curl -fsSL 'https://gitlab.com/api/v4/projects/qemu-project%2Fqemu/repository/tags?per_page=100' 2>/dev/null \
                | grep -o '"name":"v[0-9][0-9.]*"' \
                | sed 's/.*"name":"//; s/"$//' \
                | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
                | sort -V | tail -1 || true)"
        fi
        [ -n "$BOOT_TAG" ] || die "$(t '无法解析最新的 QEMU tag' 'could not resolve the latest QEMU tag')"
    else
        BOOT_TAG="v${BOOT_QEMU_VERSION#v}"
    fi

    BOOT_VER="${BOOT_TAG#v}"
    BOOT_SRC_DIR="/root/qemu-${BOOT_VER}"
    BOOT_TARBALL="/root/qemu-${BOOT_VER}.tar.gz"
    BOOT_ARCHIVE_URL="https://gitlab.com/qemu-project/qemu/-/archive/${BOOT_TAG}/qemu-${BOOT_TAG}.tar.gz"
    BOOT_QEMU_BIN="/usr/local/bin/qemu-system-x86_64"

    local -a boot_pkgs=(
        build-essential pkg-config ninja-build git curl ca-certificates tar
        python3 python3-venv
        libglib2.0-dev libfdt-dev libpixman-1-dev zlib1g-dev
        libslirp-dev libaio-dev liburing-dev libseccomp-dev
        libcap-ng-dev libattr1-dev libnuma-dev
        passt cloud-image-utils openssh-client qemu-utils
    )
    if [ "$BOOT_MICROVM" -eq 1 ]; then
        boot_pkgs+=(guestfish dosfstools mtools dnsmasq-base socat nftables iptables)
    fi

    local -a boot_conf=(
        --target-list=x86_64-softmmu --enable-strip --disable-docs --disable-werror
    )
    if [ "$BOOT_LTO" -eq 1 ]; then
        boot_conf=(--enable-lto "${boot_conf[@]}")
    fi

    if [ "$BOOT_DRY_RUN" -eq 1 ]; then
        log "$(t 'QEMU tag:' 'QEMU tag:') $BOOT_TAG"
        log "$(t '源码/构建:' 'source/build:') $BOOT_SRC_DIR"
        log "$(t '安装前缀:' 'install prefix:') /usr/local (default)"
        log "$(t '压缩包:' 'archive:') $BOOT_ARCHIVE_URL"
        if [ -n "$BOOT_QEMU_SHA256" ]; then
            log "$(t 'QEMU SHA256:' 'QEMU SHA256:') ${BOOT_QEMU_SHA256,,}"
        fi
        log "$(t 'configure:' 'configure:') ${boot_conf[*]}"
        log "$(t 'make:' 'make:') make -j$BOOT_JOBS && make install"
        log "$(t 'apt 软件包:' 'apt packages:') ${boot_pkgs[*]}"
        if [ "$BOOT_MICROVM" -eq 1 ]; then
            log "$(t 'MicroVM 二进制:' 'MicroVM binaries:') Firecracker $BOOT_FC_VERSION, Cloud Hypervisor $BOOT_CH_VERSION -> /usr/local/bin"
        fi
        if [ "$BOOT_KEEP_OLD_BUILDS" -eq 0 ]; then
            log "$(t '清理:' 'cleanup:') $(t '安装成功后删除其它 /root/qemu-* 构建' 'remove other /root/qemu-* builds after a successful install')"
        fi
        exit 0
    fi

    [ "$(id -u)" -eq 0 ] || die "$(t '需要 root（apt 和安装到 /usr/local）' "must run as root (apt and install to /usr/local)")"

    if [ "$BOOT_SKIP_DEPS" -eq 0 ]; then
        command -v apt-get >/dev/null 2>&1 \
            || die "$(t '缺少 apt-get；非 Debian/Ubuntu 系统请手动安装依赖并加 --skip-deps' 'apt-get not found; install dependencies manually and pass --skip-deps on non-Debian/Ubuntu hosts')"
        log "$(t '正在安装编译依赖' 'installing build dependencies')"
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${boot_pkgs[@]}"
    fi

    if [ "$BOOT_FORCE_REBUILD" -eq 0 ] && bootstrap_installed_ok; then
        log "$(t "QEMU $BOOT_VER 已安装在 $BOOT_QEMU_BIN；跳过编译" "QEMU $BOOT_VER is already installed at $BOOT_QEMU_BIN; skipping build")"
    else
        if [ ! -x "$BOOT_SRC_DIR/configure" ]; then
            log "$(t '正在下载' 'downloading') $BOOT_ARCHIVE_URL"
            curl -fL --retry 3 --remove-on-error -o "$BOOT_TARBALL" "$BOOT_ARCHIVE_URL"
            if [ -n "$BOOT_QEMU_SHA256" ]; then
                verify_file_sha256 "$BOOT_TARBALL" "$BOOT_QEMU_SHA256" "QEMU tarball" 1
            fi
            rm -rf "$BOOT_SRC_DIR"
            mkdir -p "$BOOT_SRC_DIR"
            log "$(t '正在解压到' 'extracting to') $BOOT_SRC_DIR"
            tar -xzf "$BOOT_TARBALL" -C "$BOOT_SRC_DIR" --strip-components=1
        elif [ -n "$BOOT_QEMU_SHA256" ]; then
            if [ -f "$BOOT_TARBALL" ]; then
                verify_file_sha256 "$BOOT_TARBALL" "$BOOT_QEMU_SHA256" "QEMU tarball" 0
            else
                warn "$(t '复用已解压源码目录，且找不到 tarball 无法执行 --qemu-sha256 校验:' 'reusing existing extracted source directory; tarball missing so --qemu-sha256 was skipped:') $BOOT_SRC_DIR"
            fi
        fi

        if [ "$BOOT_FORCE_REBUILD" -eq 1 ]; then
            rm -rf "$BOOT_SRC_DIR/build"
        fi

        mkdir -p "$BOOT_SRC_DIR/build"
        cd "$BOOT_SRC_DIR/build"
        local conf_sig_file=".sandbox-configure-flags" conf_sig="${boot_conf[*]}"
        if [ ! -f config-host.mak ] || [ "$(cat "$conf_sig_file" 2>/dev/null || true)" != "$conf_sig" ]; then
            if [ -f config-host.mak ]; then
                log "$(t 'configure 参数已变化，清理旧构建目录并重新配置' 'configure flags changed; resetting build directory and reconfiguring')"
                cd "$BOOT_SRC_DIR"
                rm -rf "$BOOT_SRC_DIR/build"
                mkdir -p "$BOOT_SRC_DIR/build"
                cd "$BOOT_SRC_DIR/build"
            fi
            log "$(t "正在配置 QEMU $BOOT_VER" "configuring QEMU $BOOT_VER")"
            "$BOOT_SRC_DIR/configure" "${boot_conf[@]}"
            printf '%s\n' "$conf_sig" > "$conf_sig_file"
        fi

        log "$(t "正在编译 QEMU $BOOT_VER，$BOOT_JOBS 个任务" "building QEMU $BOOT_VER with $BOOT_JOBS jobs")"
        make -j"$BOOT_JOBS"
        log "$(t '正在安装到 /usr/local' 'installing to /usr/local')"
        make install

        "$BOOT_QEMU_BIN" --version
        "$BOOT_QEMU_BIN" -netdev help 2>&1 | grep -qi passt \
            || die "$(t '编译出的 QEMU 不支持 passt netdev 后端' 'the built QEMU does not advertise the passt netdev backend')"
    fi

    if [ "$BOOT_KEEP_OLD_BUILDS" -eq 0 ]; then
        shopt -s nullglob
        for dir in /root/qemu-*; do
            [ -d "$dir" ] || continue
            [ "$dir" = "$BOOT_SRC_DIR" ] && continue
            case "$(basename "$dir")" in
                qemu-[0-9]*) log "$(t '删除旧构建' 'removing old build') $dir"; rm -rf -- "$dir" ;;
            esac
        done
        for file in /root/qemu-*.tar.gz; do
            [ -f "$file" ] || continue
            [ "$file" = "$BOOT_TARBALL" ] && continue
            case "$(basename "$file")" in
                qemu-[0-9]*) log "$(t '删除旧压缩包' 'removing old tarball') $file"; rm -f -- "$file" ;;
            esac
        done
        shopt -u nullglob
    fi

    if [ "$BOOT_MICROVM" -eq 1 ]; then
        bootstrap_microvm_install "$BOOT_FC_VERSION" "$BOOT_FC_SHA256" \
            "$BOOT_CH_VERSION" "$BOOT_CH_SHA256" "$BOOT_CH_REMOTE_SHA256"
    fi

    local version
    version="$("$BOOT_QEMU_BIN" --version | head -1)"
    log "$(t '完成:' 'done:') $version"
}

# ---------------------------------------------------------------------------
# Distro registry and listing.
# ---------------------------------------------------------------------------
distro_info() {
    local name="$1"
    DISTRO_FORMAT=qcow2
    case "$name" in
        debian|debian-13)
            DISTRO_LABEL="Debian 13"
            DISTRO_ALIASES="debian, debian-13"
            DISTRO_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2"
            ;;
        ubuntu|ubuntu-24.04)
            DISTRO_LABEL="Ubuntu 24.04 LTS"
            DISTRO_ALIASES="ubuntu, ubuntu-24.04"
            DISTRO_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
            ;;
        ubuntu-26.04)
            DISTRO_LABEL="Ubuntu 26.04 LTS"
            DISTRO_ALIASES="ubuntu-26.04"
            DISTRO_URL="https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img"
            ;;
        rocky|rocky-10)
            DISTRO_LABEL="Rocky Linux 10"
            DISTRO_ALIASES="rocky, rocky-10"
            DISTRO_URL="https://dl.rockylinux.org/pub/rocky/10/images/x86_64/Rocky-10-GenericCloud-Base.latest.x86_64.qcow2"
            ;;
        alma|almalinux|alma-10)
            DISTRO_LABEL="AlmaLinux 10"
            DISTRO_ALIASES="alma, almalinux, alma-10"
            DISTRO_URL="https://repo.almalinux.org/almalinux/10/cloud/x86_64/images/AlmaLinux-10-GenericCloud-latest.x86_64.qcow2"
            ;;
        centos|centos-10)
            DISTRO_LABEL="CentOS Stream 10"
            DISTRO_ALIASES="centos, centos-10"
            DISTRO_URL="https://cloud.centos.org/centos/10-stream/x86_64/images/CentOS-Stream-GenericCloud-10-latest.x86_64.qcow2"
            ;;
        fedora|fedora-44)
            DISTRO_LABEL="Fedora 44"
            DISTRO_ALIASES="fedora, fedora-44"
            DISTRO_URL="https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-44-1.7.x86_64.qcow2"
            ;;
        opensuse|leap|leap-16.0)
            DISTRO_LABEL="openSUSE Leap 16.0"
            DISTRO_ALIASES="opensuse, leap, leap-16.0"
            DISTRO_URL="https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.x86_64-Cloud.qcow2"
            ;;
        tumbleweed)
            DISTRO_LABEL="openSUSE Tumbleweed"
            DISTRO_ALIASES="tumbleweed"
            DISTRO_URL="https://download.opensuse.org/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.x86_64-Cloud.qcow2"
            ;;
        arch|archlinux)
            DISTRO_LABEL="Arch Linux"
            DISTRO_ALIASES="arch, archlinux"
            DISTRO_URL="https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2"
            ;;
        alpine|alpine-3.23)
            DISTRO_LABEL="Alpine 3.23"
            DISTRO_ALIASES="alpine, alpine-3.23"
            DISTRO_URL="https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/cloud/nocloud_alpine-3.23.4-x86_64-bios-cloudinit-r0.qcow2"
            ;;
        *) return 1 ;;
    esac
    return 0
}

list_distros() {
    local alias
    printf '%-30s %-20s %s\n' "$(t '别名' 'ALIAS')" "$(t '版本' 'VERSION')" "$(t '镜像地址' 'URL')"
    for alias in debian ubuntu ubuntu-26.04 rocky alma centos fedora opensuse tumbleweed arch alpine; do
        if distro_info "$alias"; then
            printf '%-30s %-20s %s\n' "$DISTRO_ALIASES" "$DISTRO_LABEL" "$DISTRO_URL"
        fi
    done
}

validate_user_data() {
    local file="$1" strict="${2:-0}" tmpd
    if ! command -v cloud-init >/dev/null 2>&1; then
        return 0
    fi
    if head -n 1 "$file" 2>/dev/null | grep -q '## template: jinja'; then
        if ! command -v python3 >/dev/null 2>&1 \
            || ! python3 -c 'import jinja2' >/dev/null 2>&1; then
            warn "$(t 'Jinja2 不可用，跳过 user-data schema 校验' 'Jinja2 unavailable; skipping user-data schema validation')"
            return 0
        fi
        tmpd="$(mktemp -d)"
        if ! python3 - "$file" "$tmpd" "$FQDN" "$PROFILE" "$strict" <<'PY'
import pathlib
import sys

import jinja2

src, outdir, fqdn, profile, strict = sys.argv[1:6]
text = pathlib.Path(src).read_text()
undef = jinja2.StrictUndefined if strict == "1" else jinja2.Undefined
env = jinja2.Environment(undefined=undef)
for distro in ("debian", "ubuntu", "almalinux", "fedora", "opensuse", "arch", "alpine"):
    for render_profile in ("dev", "minimal"):
        ctx = {
            "v1": {"distro": distro},
            "ds": {
                "meta_data": {
                    "instance_id": "iid-test",
                    "local_hostname": "local",
                    "sandbox": {
                        "fqdn": fqdn,
                        "profile": render_profile,
                    },
                }
            },
        }
        rendered = env.from_string(text).render(**ctx)
        lines = rendered.splitlines()
        if lines and lines[0].startswith("## template: jinja"):
            lines = lines[1:]
        pathlib.Path(outdir, f"user-data-{distro}-{render_profile}.yaml").write_text(
            "\n".join(lines) + "\n"
        )
PY
        then
            rm -rf "$tmpd"
            die "$(t 'user-data 模板渲染失败' 'user-data template rendering failed'): $file"
        fi
        for rendered in "$tmpd"/user-data-*.yaml; do
            if ! cloud-init schema -c "$rendered" >/dev/null; then
                rm -rf "$tmpd"
                die "$(t 'user-data 未通过 cloud-init schema 校验' 'user-data failed cloud-init schema validation'): $rendered"
            fi
        done
        rm -rf "$tmpd"
    else
        if ! cloud-init schema -c "$file" >/dev/null; then
            die "$(t 'user-data 未通过 cloud-init schema 校验' 'user-data failed cloud-init schema validation'): $file"
        fi
    fi
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
mem_summary() {
    local note=""
    if [ "$MEM_SWAP_USED" -eq 1 ]; then
        note=", $(t '已计入 swap' 'includes swap')"
    fi
    printf '%s MiB RAM, prealloc=%s%s' "$MEM_MIB" "$PREALLOC" "$note"
}

build_netdev() {
    local p gp
    NETDEV=""
    if [ "$NET_BACKEND" = passt ]; then
        NETDEV="passt,id=net,vhost-user=on,quiet=off"
        # QEMU joins repeated tcp-ports options into one comma-separated
        # argument for passt; passt accepts the bind address only once, at
        # the start of that list.
        if [ -n "$BIND_ADDR" ]; then
            NETDEV+=",tcp-ports=${BIND_ADDR}/${SSH_PORT}:22"
        else
            NETDEV+=",tcp-ports=${SSH_PORT}:22"
        fi
        NETDEV+=",tcp-ports=${HTTP_PORT}:80"
        NETDEV+=",tcp-ports=${HTTPS_PORT}:443"
        NET_DEVICE="virtio-net-pci,netdev=net,mq=on,host_mtu=${MTU}"
    else
        NETDEV="user,id=net"
        for pair in "${SSH_PORT}:22" "${HTTP_PORT}:80" "${HTTPS_PORT}:443"; do
            p="${pair%%:*}"
            gp="${pair##*:}"
            if [ -n "$BIND_ADDR" ]; then
                NETDEV+=",hostfwd=tcp:${BIND_ADDR}:${p}-:${gp}"
            else
                NETDEV+=",hostfwd=tcp::${p}-:${gp}"
            fi
        done
        NET_DEVICE="virtio-net-pci,netdev=net,host_mtu=${MTU}"
    fi
}

build_qemu_args() {
    QEMU_ARGS=(
        -name cloud-vm
        -machine "q35,accel=${ACCEL}"
        -cpu "${CPU_MODEL}"
        -smp "${CPUS},sockets=1,cores=${CPUS},threads=1"
        -m "${MEM_MIB}"
        -object "memory-backend-memfd,id=mem,size=${MEM_MIB}M,share=on,prealloc=${PREALLOC}"
        -numa "node,memdev=mem"
        -object "iothread,id=iothread"
        -device "virtio-blk-pci,drive=hd0,iothread=iothread"
        -drive "file=${DISK},format=${DISK_FORMAT},cache=none,discard=on,detect-zeroes=on,aio=${AIO},if=none,id=hd0"
        -cdrom "${SEED_PATH}"
        -device "${NET_DEVICE}"
        -netdev "${NETDEV}"
        -rtc "base=utc,driftfix=slew"
        -pidfile "${VM_DIR}/qemu.pid"
    )
    if [ "$BACKGROUND" -eq 1 ]; then
        QEMU_ARGS+=(
            -display none
            -serial "file:${VM_DIR}/console.log"
            -monitor "unix:${VM_DIR}/monitor.sock,server=on,wait=off"
            -daemonize
        )
    else
        QEMU_ARGS+=(-nographic -serial mon:stdio)
    fi
}

build_qemu_microvm_args() {
    QEMU_ARGS=(
        -name cloud-vm
        -machine "microvm,pcie=on,acpi=on,pic=off,pit=off,rtc=off,accel=${ACCEL}"
        -cpu "${CPU_MODEL}"
        -smp "${CPUS},sockets=1,cores=${CPUS},threads=1"
        -m "${MEM_MIB}"
        -kernel "${MICROVM_KERNEL}"
        -append "${MICROVM_CMDLINE}"
        -drive "file=${DISK},format=raw,if=none,id=hd0,cache=none,discard=on,aio=${AIO}"
        -device "virtio-blk-pci,drive=hd0"
        -drive "file=${SEED_PATH},format=raw,if=none,id=seed0,readonly=on"
        -device "virtio-blk-pci,drive=seed0"
        -device "${NET_DEVICE}"
        -netdev "${NETDEV}"
        -pidfile "${VM_DIR}/qemu.pid"
    )
    if [ -s "$MICROVM_INITRD" ]; then
        QEMU_ARGS+=(-initrd "${MICROVM_INITRD}")
    fi
    if [ "$BACKGROUND" -eq 1 ]; then
        QEMU_ARGS+=(
            -display none
            -serial "file:${VM_DIR}/console.log"
            -monitor "unix:${VM_DIR}/monitor.sock,server=on,wait=off"
            -daemonize
        )
    else
        QEMU_ARGS+=(-nographic -serial mon:stdio)
    fi
}

build_cloud_hypervisor_args() {
    if [ "$NET_BACKEND" = passt ]; then
        CH_SHARED_MEM=",shared=on"
        CH_NET_ARG="vhost_user=true,socket=${PASST_SOCK},mac=${MVM_GUEST_MAC},mtu=${MTU}"
    else
        CH_SHARED_MEM=""
        CH_NET_ARG="tap=${MVM_TAP},mac=${MVM_GUEST_MAC},mtu=${MTU}"
    fi
    CH_ARGS=(
        --kernel "${MICROVM_KERNEL}"
        --cmdline "${MICROVM_CMDLINE}"
        --cpus "boot=${CPUS}"
        --memory "size=${MEM_MIB}M${CH_SHARED_MEM}"
        --disk "path=${DISK},image_type=raw,direct=on"
        --disk "path=${SEED_PATH},image_type=raw,readonly=on"
        --net "${CH_NET_ARG}"
        --console off
        --log-file "${VM_DIR}/ch.log"
    )
    if [ -s "$MICROVM_INITRD" ]; then
        CH_ARGS+=(--initramfs "${MICROVM_INITRD}")
    fi
    if [ "$BACKGROUND" -eq 1 ]; then
        CH_ARGS+=(--serial "file=${VM_DIR}/console.log" --api-socket "${VM_DIR}/ch-api.sock")
    else
        CH_ARGS+=(--serial tty)
    fi
}

fc_config_json() {
    python3 - "$MICROVM_KERNEL" "$MICROVM_INITRD" "$MICROVM_CMDLINE" "$DISK" "$SEED_PATH" \
        "$VM_DIR" "$CPUS" "$MEM_MIB" "${MVM_TAP:-tap0}" "${MVM_GUEST_MAC:-52:54:00:12:34:56}" <<'PY'
import json
import os
import sys

kernel, initrd, cmdline, disk, seed, vm_dir, cpus, mem, tap, mac = sys.argv[1:11]
boot_args = cmdline
if "reboot=" not in boot_args:
    boot_args += " reboot=k"
if "panic=" not in boot_args:
    boot_args += " panic=1"
cfg = {
    "boot-source": {
        "kernel_image_path": kernel,
        "boot_args": boot_args,
    },
    "drives": [
        {
            "drive_id": "root",
            "path_on_host": disk,
            "is_root_device": False,
            "is_read_only": False,
            "cache_type": "Writeback",
            "io_engine": "Async",
        },
        {
            "drive_id": "seed",
            "path_on_host": seed,
            "is_root_device": False,
            "is_read_only": True,
        },
    ],
    "machine-config": {
        "vcpu_count": int(cpus),
        "mem_size_mib": int(mem),
        "smt": False,
    },
    "network-interfaces": [
        {
            "iface_id": "eth0",
            "host_dev_name": tap,
            "guest_mac": mac,
        }
    ],
    "logger": {
        "log_path": os.path.join(vm_dir, "firecracker.log"),
        "level": "Warning",
        "show_level": False,
        "show_log_origin": False,
    },
}
if initrd and os.path.exists(initrd) and os.path.getsize(initrd) > 0:
    cfg["boot-source"]["initrd_path"] = initrd
print(json.dumps(cfg, indent=2))
PY
}

run_init_defaults() {
    DISTRO="${VM_DISTRO:-debian}"
    BACKEND="${VM_BACKEND:-qemu}"
    LIST_DISTROS=0
    LIST_BACKENDS=0
    CPUS="${VM_CPUS:-}"
    MEM_MIB="${VM_MEM_MIB:-}"
    MEM_SWAP="${VM_MEM_SWAP:-on}"
    DISK_SPEC="${VM_DISK:-}"
    DISK_SET=0
    IMAGE="${VM_IMAGE:-}"
    URL="${VM_URL:-}"
    IMAGE_SHA256="${VM_IMAGE_SHA256:-}"
    USER_DATA="${VM_USER_DATA:-$HOME/user-data.yaml}"
    SEED="${VM_SEED:-$VM_DIR/seed.img}"
    SEED_SET=0
    DISK="${VM_DISK_PATH:-$VM_DIR/disk.img}"
    FRESH_IMAGE=0
    KEEP_DISK=0
    NET_BACKEND="${VM_NET_BACKEND:-passt}"
    NET_BACKEND_SET=0
    ACCEL="${VM_ACCEL:-auto}"
    AIO="${VM_AIO:-io_uring}"
    SSH_PORT="${VM_SSH_PORT:-8022}"
    HTTP_PORT="${VM_HTTP_PORT:-8080}"
    HTTPS_PORT="${VM_HTTPS_PORT:-8443}"
    BIND_ADDR="${VM_BIND_ADDR:-}"
    SSH_USER="${VM_SSH_USER:-dev}"
    SSH_KEY="${VM_SSH_KEY:-}"
    FQDN="${VM_FQDN:-kebyn.cc}"
    PROFILE="${VM_PROFILE:-dev}"
    FOREGROUND=0
    TTY_STDIN=0
    BACKGROUND=0
    WAIT_TIMEOUT="${VM_WAIT_TIMEOUT:-600}"
    RECREATE_SEED=0
    DRY_RUN=0
    STOP=0
    MTU="${VM_MTU:-1450}"
    QEMU_BIN="${QEMU_BIN:-}"
    QEMU_IMG="${QEMU_IMG:-}"
    CH_BIN="${CLOUD_HYPERVISOR_BIN:-}"
    CH_REMOTE="${CH_REMOTE:-}"
    FC_BIN="${FIRECRACKER_BIN:-}"
    KERNEL_IMG="${VM_KERNEL:-}"
    INITRD_IMG="${VM_INITRD:-}"
    KERNEL_CMDLINE="${VM_KERNEL_CMDLINE:-}"
    MICROVM_KERNEL=""
    MICROVM_INITRD=""
    MICROVM_CMDLINE=""
    SEED_PATH=""
    NET_PERSIST=0
}

run_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -d|--distro)      DISTRO="${2:?missing value for --distro}"; shift 2 ;;
            --backend)        BACKEND="${2:?missing value for --backend}"; shift 2 ;;
            --list-backends)  LIST_BACKENDS=1; shift ;;
            --list-distros)   LIST_DISTROS=1; shift ;;
            -i|--image)       IMAGE="${2:?missing value for --image}"; shift 2 ;;
            --url)            URL="${2:?missing value for --url}"; shift 2 ;;
            --image-sha256)   IMAGE_SHA256="${2:?missing value for --image-sha256}"; shift 2 ;;
            -c|--cpus)        CPUS="${2:?missing value for --cpus}"; shift 2 ;;
            -m|--mem)         MEM_MIB="${2:?missing value for --mem}"; shift 2 ;;
            --mem-swap)       MEM_SWAP="${2:?missing value for --mem-swap}"; shift 2 ;;
            -s|--disk)        DISK_SPEC="${2:?missing value for --disk}"; DISK_SET=1; shift 2 ;;
            --user-data)      USER_DATA="${2:?missing value for --user-data}"; shift 2 ;;
            --seed)           SEED="${2:?missing value for --seed}"; SEED_SET=1; shift 2 ;;
            --disk-path)      DISK="${2:?missing value for --disk-path}"; shift 2 ;;
            --keep-disk)      KEEP_DISK=1; shift ;;
            --fresh-image)    FRESH_IMAGE=1; shift ;;
            --net-backend)    NET_BACKEND="${2:?missing value for --net-backend}"; NET_BACKEND_SET=1; shift 2 ;;
            --accel)          ACCEL="${2:?missing value for --accel}"; shift 2 ;;
            --aio)            AIO="${2:?missing value for --aio}"; shift 2 ;;
            --ssh-port)       SSH_PORT="${2:?missing value for --ssh-port}"; shift 2 ;;
            --http-port)      HTTP_PORT="${2:?missing value for --http-port}"; shift 2 ;;
            --https-port)     HTTPS_PORT="${2:?missing value for --https-port}"; shift 2 ;;
            --bind-addr)      BIND_ADDR="${2:?missing value for --bind-addr}"; shift 2 ;;
            --ssh-user)       SSH_USER="${2:?missing value for --ssh-user}"; shift 2 ;;
            --ssh-key)        SSH_KEY="${2:?missing value for --ssh-key}"; shift 2 ;;
            --fqdn)           FQDN="${2:?missing value for --fqdn}"; shift 2 ;;
            --profile)        PROFILE="${2:?missing value for --profile}"; shift 2 ;;
            --foreground)     FOREGROUND=1; shift ;;
            --background)     BACKGROUND=1; shift ;;
            --wait-timeout)   WAIT_TIMEOUT="${2:?missing value for --wait-timeout}"; shift 2 ;;
            --recreate-seed)  RECREATE_SEED=1; shift ;;
            --stop)           STOP=1; shift ;;
            --dry-run)        DRY_RUN=1; shift ;;
            --qemu-bin)       QEMU_BIN="${2:?missing value for --qemu-bin}"; shift 2 ;;
            --cloud-hypervisor-bin) CH_BIN="${2:?missing value for --cloud-hypervisor-bin}"; shift 2 ;;
            --ch-remote)      CH_REMOTE="${2:?missing value for --ch-remote}"; shift 2 ;;
            --firecracker-bin) FC_BIN="${2:?missing value for --firecracker-bin}"; shift 2 ;;
            --kernel)         KERNEL_IMG="${2:?missing value for --kernel}"; shift 2 ;;
            --initrd)         INITRD_IMG="${2:?missing value for --initrd}"; shift 2 ;;
            --kernel-cmdline) KERNEL_CMDLINE="${2:?missing value for --kernel-cmdline}"; shift 2 ;;
            --lang)           resolve_lang "${2:?missing value for --lang}"; shift 2 ;;
            --lang=*)         resolve_lang "${1#*=}"; shift ;;
            -h|--help)        run_usage; exit 0 ;;
            *) die "$(t '未知选项' 'unknown option'): $1" ;;
        esac
    done
}

run_validate_options() {
    if [ "$LIST_DISTROS" -eq 1 ]; then
        list_distros
        exit 0
    fi
    if [ "$LIST_BACKENDS" -eq 1 ]; then
        list_backends
        exit 0
    fi

    if [ "$STOP" -eq 1 ]; then
        do_stop
        exit 0
    fi

    case "$BACKEND" in
        qemu|qemu-microvm|cloud-hypervisor|firecracker) ;;
        *) die "$(t '--backend 必须是 qemu、qemu-microvm、cloud-hypervisor 或 firecracker' '--backend must be qemu, qemu-microvm, cloud-hypervisor or firecracker')" ;;
    esac

    if [ "$FOREGROUND" -eq 1 ] && [ "$BACKGROUND" -eq 1 ]; then
        die "$(t '--foreground 和 --background 不能同时使用' '--foreground and --background cannot be used together')"
    fi

    if [ "$FOREGROUND" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ ! -t 0 ]; then
        if [ -r /dev/tty ] && [ -t 1 ]; then
            TTY_STDIN=1
        else
            die "$(t '--foreground 需要控制终端（/dev/tty）和终端输出；改用 --background 或 bash <(curl ...)' '--foreground requires a controlling terminal (/dev/tty) and terminal output; use --background or bash <(curl ...)')"
        fi
    fi

    if [ "$BACKGROUND" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ "$FOREGROUND" -eq 0 ] && [ ! -t 0 ]; then
        BACKGROUND=1
        log "$(t '标准输入不是终端，自动切换到后台模式' 'stdin is not a TTY; switching to background mode')"
    fi

    case "$PROFILE" in
        dev|minimal) ;;
        *) die "$(t '--profile 必须是 dev 或 minimal' '--profile must be dev or minimal')" ;;
    esac
    if [ -z "$FQDN" ]; then
        die "$(t '--fqdn 不能为空' '--fqdn must not be empty')"
    fi
    if ! [[ "$FQDN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || [[ "$FQDN" == *..* ]]; then
        die "$(t '无效的 --fqdn' 'invalid --fqdn'): $FQDN"
    fi
    if ! [[ "$WAIT_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
        die "$(t '--wait-timeout 必须是正整数' '--wait-timeout must be a positive integer')"
    fi
    if ! distro_info "$DISTRO"; then
        if [ -n "$IMAGE" ] || [ -n "$URL" ]; then
            DISTRO_LABEL="$DISTRO"
            DISTRO_ALIASES="$DISTRO"
            DISTRO_URL=""
            DISTRO_FORMAT=qcow2
        else
            die "$(t '不支持的发行版' 'unsupported distro'): $DISTRO ($(t '使用 --list-distros 查看' 'use --list-distros'))"
        fi
    fi
    DEFAULT_URL="$DISTRO_URL"
    DEFAULT_FORMAT="$DISTRO_FORMAT"

    if [ "$NET_BACKEND_SET" -eq 0 ]; then
        case "$BACKEND" in
            cloud-hypervisor) NET_BACKEND=passt ;;
            firecracker) NET_BACKEND=tap ;;
        esac
    fi
    case "$BACKEND" in
        qemu|qemu-microvm)
            case "$NET_BACKEND" in
                passt|user) ;;
                tap) die "$(t '此 backend 不支持 TAP；使用 --net-backend passt 或 user' 'this backend does not support TAP; use --net-backend passt or user')" ;;
                *) die "$(t '--net-backend 必须是 passt 或 user' '--net-backend must be passt or user')" ;;
            esac
            ;;
        cloud-hypervisor)
            case "$NET_BACKEND" in
                passt|tap) ;;
                *) die "$(t 'Cloud Hypervisor 的 --net-backend 必须是 passt 或 tap' 'Cloud Hypervisor --net-backend must be passt or tap')" ;;
            esac
            ;;
        firecracker)
            [ "$NET_BACKEND" = tap ] || die "$(t '此 backend 只支持 --net-backend tap，并且需要 root' 'this backend only supports --net-backend tap and requires root')"
            ;;
    esac
    case "$ACCEL" in auto|kvm|tcg) ;; *) die "$(t '--accel 必须是 auto、kvm 或 tcg' '--accel must be auto, kvm or tcg')" ;; esac
    case "$AIO" in io_uring|threads|native) ;; *) die "$(t '--aio 必须是 io_uring、threads 或 native' '--aio must be io_uring, threads or native')" ;; esac
    case "$MEM_SWAP" in on|off) ;; *) die "$(t '--mem-swap 必须是 on 或 off' '--mem-swap must be on or off')" ;; esac

    if [ -n "$IMAGE" ] && [ -n "$URL" ]; then
        die "$(t '--image 和 --url 不能同时使用' '--image and --url cannot be used together')"
    fi
    if [ -n "$IMAGE" ] && [ "$FRESH_IMAGE" -eq 1 ]; then
        die "$(t '--fresh-image 只适用于下载的基底镜像' '--fresh-image only applies to downloaded base images')"
    fi
    if [ -n "$IMAGE_SHA256" ]; then
        validate_sha256_hex "$IMAGE_SHA256" "--image-sha256"
    fi

    for port in "$SSH_PORT" "$HTTP_PORT" "$HTTPS_PORT"; do
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
            die "$(t '无效端口' 'invalid port'): $port"
        fi
    done
    if [ "$SSH_PORT" = "$HTTP_PORT" ] || [ "$SSH_PORT" = "$HTTPS_PORT" ] || [ "$HTTP_PORT" = "$HTTPS_PORT" ]; then
        die "$(t '转发端口不能重复' 'forwarded ports must be distinct')"
    fi
}

run_resolve_toolchain() {
    if [ "$BACKEND" = qemu ] || [ "$BACKEND" = qemu-microvm ]; then
        if [ -z "$QEMU_BIN" ]; then
            if [ -x /usr/local/bin/qemu-system-x86_64 ]; then
                QEMU_BIN=/usr/local/bin/qemu-system-x86_64
            else
                QEMU_BIN="$(command -v qemu-system-x86_64 || true)"
            fi
        fi
        if [ -z "$QEMU_BIN" ] || [ ! -x "$QEMU_BIN" ]; then
            die "$(t '找不到 qemu-system-x86_64；先运行 sandbox.sh bootstrap' 'qemu-system-x86_64 not found; run sandbox.sh bootstrap first')"
        fi
        if [ "$BACKEND" = qemu-microvm ] \
            && ! "$QEMU_BIN" -machine help 2>/dev/null | grep -qw microvm; then
            die "$(t '此 QEMU 构建不支持 microvm 机型' 'this QEMU build does not support the microvm machine')"
        fi
    fi

    if [ -z "$QEMU_IMG" ]; then
        if [ -x /usr/local/bin/qemu-img ]; then
            QEMU_IMG=/usr/local/bin/qemu-img
        else
            QEMU_IMG="$(command -v qemu-img || true)"
        fi
    fi
    if [ -z "$QEMU_IMG" ] || [ ! -x "$QEMU_IMG" ]; then
        die "$(t '找不到 qemu-img；先运行 sandbox.sh bootstrap' 'qemu-img not found; run sandbox.sh bootstrap first')"
    fi

    if [ "$BACKEND" = cloud-hypervisor ]; then
        if [ -z "$CH_BIN" ]; then
            if [ -x /usr/local/bin/cloud-hypervisor ]; then
                CH_BIN=/usr/local/bin/cloud-hypervisor
            else
                CH_BIN="$(command -v cloud-hypervisor || true)"
            fi
        fi
        if [ -z "$CH_BIN" ] || [ ! -x "$CH_BIN" ]; then
            die "$(t '找不到 cloud-hypervisor；先运行 sandbox.sh bootstrap --microvm 或指定 --cloud-hypervisor-bin' 'cloud-hypervisor not found; run sandbox.sh bootstrap --microvm or pass --cloud-hypervisor-bin')"
        fi
        if [ -z "$CH_REMOTE" ]; then
            if [ -x "$(dirname "$CH_BIN")/ch-remote" ]; then
                CH_REMOTE="$(dirname "$CH_BIN")/ch-remote"
            else
                CH_REMOTE="$(command -v ch-remote || true)"
            fi
        fi
        if [ -z "$CH_REMOTE" ] || [ ! -x "$CH_REMOTE" ]; then
            die "$(t '找不到 ch-remote；它应与 cloud-hypervisor 一同安装' 'ch-remote not found; install it next to cloud-hypervisor')"
        fi
    fi
    if [ "$BACKEND" = firecracker ]; then
        if [ -z "$FC_BIN" ]; then
            if [ -x /usr/local/bin/firecracker ]; then
                FC_BIN=/usr/local/bin/firecracker
            else
                FC_BIN="$(command -v firecracker || true)"
            fi
        fi
        if [ -z "$FC_BIN" ] || [ ! -x "$FC_BIN" ]; then
            die "$(t '找不到 firecracker；先运行 sandbox.sh bootstrap --microvm 或指定 --firecracker-bin' 'firecracker not found; run sandbox.sh bootstrap --microvm or pass --firecracker-bin')"
        fi
    fi

    local -a required_tools=(cloud-localds curl ssh-keygen ssh-keyscan df numfmt sha256sum cmp)
    if backend_needs_kernel "$BACKEND"; then
        required_tools+=(python3)
    fi
    for tool in "${required_tools[@]}"; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            die "$(t '缺少工具' 'missing required tool'): $tool ($(t '运行 sandbox.sh bootstrap' 'run sandbox.sh bootstrap'))"
        fi
    done
    if [ "$BACKEND" = qemu ]; then
        if ! command -v genisoimage >/dev/null 2>&1 \
            && ! command -v xorriso >/dev/null 2>&1 \
            && ! command -v mkisofs >/dev/null 2>&1; then
            die "$(t 'cloud-localds 需要 genisoimage、xorriso 或 mkisofs' 'cloud-localds needs genisoimage, xorriso or mkisofs')"
        fi
    fi
    if backend_needs_kernel "$BACKEND"; then
        for tool in mkfs.vfat mcopy; do
            command -v "$tool" >/dev/null 2>&1 \
                || die "$(t '缺少工具' 'missing required tool'): $tool ($(t '运行 sandbox.sh bootstrap --microvm' 'run sandbox.sh bootstrap --microvm'))"
        done
        if [ -z "$KERNEL_IMG" ] || [ -z "$KERNEL_CMDLINE" ]; then
            command -v guestfish >/dev/null 2>&1 \
                || die "$(t '缺少 guestfish；安装 libguestfs 工具，或用 --kernel/--initrd/--kernel-cmdline 手动提供启动产物' 'guestfish is missing; install libguestfs tools or provide --kernel/--initrd/--kernel-cmdline manually')"
        fi
    fi
    if [ "$BACKEND" = cloud-hypervisor ] && [ "$NET_BACKEND" = passt ]; then
        command -v passt >/dev/null 2>&1 \
            || die "$(t '缺少 passt；运行 sandbox.sh bootstrap，或用 --net-backend tap（需要 root）' 'passt is missing; run sandbox.sh bootstrap, or use --net-backend tap (requires root)')"
        if ! passt_supports_vhost_user; then
            die "$(t '此 passt 版本不支持 --vhost-user；请升级 passt，或用 --net-backend tap（需要 root）' 'this passt does not support --vhost-user; upgrade passt or use --net-backend tap (requires root)')"
        fi
        if [ "$DRY_RUN" -eq 0 ] && { [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; }; then
            die "$(t '/dev/kvm 不可读写；把当前用户加入 kvm 组' '/dev/kvm is not readable/writable; add the current user to the kvm group')"
        fi
    fi
    if run_needs_tap; then
        if [ "$DRY_RUN" -eq 0 ]; then
            [ "$(id -u)" -eq 0 ] \
                || die "$(t 'TAP 网络需要 root；Cloud Hypervisor 可改用默认 passt，或使用 qemu/qemu-microvm' 'TAP networking requires root; use the default passt for Cloud Hypervisor, or qemu/qemu-microvm')"
        fi
        for tool in ip dnsmasq socat nft; do
            command -v "$tool" >/dev/null 2>&1 \
                || die "$(t '缺少工具' 'missing required tool'): $tool ($(t '运行 sandbox.sh bootstrap --microvm' 'run sandbox.sh bootstrap --microvm'))"
        done
    fi

    if [ "$BACKEND" = qemu ] || [ "$BACKEND" = qemu-microvm ]; then
        if [ "$ACCEL" = auto ]; then
            if [ -r /dev/kvm ] && [ -w /dev/kvm ] \
                && "$QEMU_BIN" -accel help 2>/dev/null | grep -qw kvm; then
                ACCEL=kvm
            else
                ACCEL=tcg
            fi
        fi
        if [ "$ACCEL" = kvm ]; then
            if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
                die "$(t '/dev/kvm 不可写；使用 --accel tcg' '/dev/kvm is not writable; use --accel tcg')"
            fi
            if ! "$QEMU_BIN" -accel help 2>/dev/null | grep -qw kvm; then
                die "$(t '此 QEMU 构建没有 KVM 加速器；使用 --accel tcg' 'this QEMU build has no KVM accelerator; use --accel tcg')"
            fi
            CPU_MODEL=host
        else
            CPU_MODEL=max
            warn "$(t 'TCG 模式比 KVM 慢很多' 'TCG mode is much slower than KVM')"
        fi

        HAS_PASST_QEMU=0
        if "$QEMU_BIN" -netdev help 2>&1 | grep -qi passt; then
            HAS_PASST_QEMU=1
        fi
        HAS_PASST_BIN=0
        if command -v passt >/dev/null 2>&1; then
            HAS_PASST_BIN=1
        fi
        if [ "$NET_BACKEND" = passt ] && { [ "$HAS_PASST_QEMU" -eq 0 ] || [ "$HAS_PASST_BIN" -eq 0 ]; }; then
            if [ "$NET_BACKEND_SET" -eq 1 ]; then
                die "$(t 'passt 后端不可用' 'passt backend is unavailable') (qemu: $HAS_PASST_QEMU, passt: $HAS_PASST_BIN)"
            fi
            warn "$(t 'passt 后端不可用；回退到 QEMU user 网络' 'passt backend is unavailable; falling back to QEMU user networking')"
            NET_BACKEND=user
        fi
    else
        [ "$ACCEL" != tcg ] \
            || die "$(t '此 backend 不支持 --accel tcg' 'this backend does not support --accel tcg')"
        if [ "$DRY_RUN" -eq 0 ]; then
            if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
                die "$(t '/dev/kvm 不可写；此 backend 需要 KVM' '/dev/kvm is not writable; this backend requires KVM')"
            fi
        fi
        ACCEL=kvm
        CPU_MODEL=host
    fi
}

run_resolve_resources() {
    if [ -z "$CPUS" ]; then
        CPUS="$(nproc)"
    fi
    if ! [[ "$CPUS" =~ ^[1-9][0-9]*$ ]]; then
        die "$(t '--cpus 必须是正整数' '--cpus must be a positive integer')"
    fi

    HOST_RAM_AVAIL_KB="$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)"
    MEM_SWAP_USED=0
    if [ -z "$MEM_MIB" ]; then
        [ -n "$HOST_RAM_AVAIL_KB" ] || die "$(t '无法从 /proc/meminfo 读取 MemAvailable' 'cannot read MemAvailable from /proc/meminfo')"
        swap_kb="$(awk '/^SwapFree:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)"
        [ -n "$swap_kb" ] || swap_kb=0
        avail_kb="$HOST_RAM_AVAIL_KB"
        if [ "$MEM_SWAP" = on ]; then
            avail_kb=$((avail_kb + swap_kb))
            if [ "$swap_kb" -gt 0 ]; then
                MEM_SWAP_USED=1
                log "$(t "内存: $((HOST_RAM_AVAIL_KB / 1024)) MiB RAM + $((swap_kb / 1024)) MiB swap 可用" "memory: $((HOST_RAM_AVAIL_KB / 1024)) MiB RAM + $((swap_kb / 1024)) MiB swap available")"
            fi
        fi
        mem=$((avail_kb / 1024 - 1024))
        if [ "$mem" -lt 1024 ]; then
            die "$(t '可用内存（RAM + swap）不足 1 GiB；释放内存或使用 --mem' 'less than 1 GiB of memory available (RAM + swap); free memory or use --mem')"
        fi
        MEM_MIB=$((mem / 128 * 128))
    fi
    if ! [[ "$MEM_MIB" =~ ^[1-9][0-9]*$ ]]; then
        die "$(t '--mem 必须是正整数（MiB）' '--mem must be a positive integer (MiB)')"
    fi

    PREALLOC=on
    [ "$BACKEND" = qemu ] || PREALLOC=off
    if [ -n "$HOST_RAM_AVAIL_KB" ] && [ $((MEM_MIB * 1024 + 1048576)) -gt "$HOST_RAM_AVAIL_KB" ]; then
        PREALLOC=off
        if [ "$BACKEND" = qemu ]; then
            warn "$(t 'guest 内存超过主机可用 RAM；关闭 prealloc，QEMU 将延迟分配并可能使用 swap（性能下降）' 'guest RAM exceeds available host RAM; disabling prealloc, QEMU will allocate lazily and may use swap (slower)')"
        else
            warn "$(t 'guest 内存超过主机可用 RAM；VMM 将延迟分配并可能使用 swap（性能下降）' 'guest RAM exceeds available host RAM; the VMM will allocate lazily and may use swap (slower)')"
        fi
    fi

    mkdir -p "$VM_DIR" "$(dirname "$SEED")" "$(dirname "$DISK")"

    if [ -n "$IMAGE" ]; then
        BASE="$IMAGE"
        if [ ! -s "$BASE" ]; then
            die "$(t '镜像不存在' 'image not found'): $BASE"
        fi
    else
        URL="${URL:-$DEFAULT_URL}"
        name="${URL##*/}"
        name="${name%%\?*}"
        if [ -z "$name" ]; then
            die "$(t '无法从 URL 推导镜像文件名' 'cannot derive an image name from URL'): $URL"
        fi
        BASE="$VM_DIR/images/$name"
    fi

    if [ "$BASE" = "$DISK" ]; then
        KEEP_DISK=1
    fi

    if [ "$DISK_SET" -eq 1 ]; then
        DISK_BYTES="$(parse_size "$DISK_SPEC")"
    elif [ "$KEEP_DISK" -eq 1 ]; then
        DISK_BYTES=""
    else
        avail_bytes="$(df -B1 --output=avail "$VM_DIR" | tail -1 | tr -d '[:space:]')"
        if ! [[ "$avail_bytes" =~ ^[0-9]+$ ]]; then
            die "$(t '无法确定可用空间' 'cannot determine free space for'): $VM_DIR"
        fi
        DISK_BYTES=$((avail_bytes * 90 / 100))
        DISK_BYTES=$((DISK_BYTES / 1073741824 * 1073741824))
        if [ "$DISK_BYTES" -lt 1073741824 ]; then
            die "$(t '可用空间不足 1 GiB 给 guest 磁盘；使用 --disk 或释放空间' 'less than 1 GiB free for the guest disk; use --disk or free space')"
        fi
    fi
}

run_print_dry_run() {
    DISK_FORMAT="$DEFAULT_FORMAT"
    if [ -s "$BASE" ]; then
        detected="$(img_format "$BASE" || true)"
        if [ -n "$detected" ]; then
            DISK_FORMAT="$detected"
        fi
    fi
    if [ "$BACKEND" = qemu ]; then
        SEED_PATH="$SEED"
    elif [ "$SEED_SET" -eq 1 ]; then
        SEED_PATH="$SEED"
    else
        SEED_PATH="$VM_DIR/seed-vfat.img"
    fi
    if backend_needs_kernel "$BACKEND"; then
        DISK_FORMAT=raw
        MICROVM_KERNEL="${KERNEL_IMG:-<extracted-from-base>/kernel}"
        MICROVM_INITRD="${INITRD_IMG:-<extracted-from-base>/initrd}"
        MICROVM_CMDLINE="${KERNEL_CMDLINE:-root=<extracted> ro console=ttyS0 ds=nocloud}"
        if run_needs_tap; then
            mvm_net_names "$VM_DIR"
        else
            PASST_SOCK="$VM_DIR/net/passt.sock"
            MVM_GUEST_MAC="$(derive_guest_mac "$VM_DIR")"
        fi
    fi
    if [ "$BACKEND" = qemu ] || [ "$BACKEND" = qemu-microvm ]; then
        build_netdev
    fi
    case "$BACKEND" in
        qemu) build_qemu_args ;;
        qemu-microvm) build_qemu_microvm_args ;;
        cloud-hypervisor) build_cloud_hypervisor_args ;;
        firecracker) : ;;
    esac
    log "$(t '基底镜像:' 'base image:') $BASE"
    log "$(t '工作盘:' 'work disk:') $DISK ($(t '格式:' 'format:') $DISK_FORMAT)"
    log "$(t 'seed:' 'seed:') $SEED_PATH"
    if [ -n "$DISK_BYTES" ]; then
        log "$(t '磁盘大小:' 'disk size:') $(human_size "$DISK_BYTES")"
    else
        log "$(t '磁盘大小:' 'disk size:') $(t '保留现有' 'keep existing')"
    fi
    log "$(t '资源:' 'resources:') ${CPUS} vCPU, $(mem_summary), ${ACCEL}, ${NET_BACKEND}"
    if [ "$KEEP_DISK" -eq 1 ]; then
        reset_text="$(t '否' 'no')"
    else
        reset_text="$(t '是' 'yes')"
    fi
    log "$(t '重置磁盘:' 'reset disk:') $reset_text"
    case "$BACKEND" in
        qemu|qemu-microvm)
            printf '%s\n' "$(t 'qemu 命令:' 'qemu command:')"
            printf '%q ' "$QEMU_BIN" "${QEMU_ARGS[@]}"
            printf '\n'
            ;;
        cloud-hypervisor)
            printf '%s\n' "$(t 'cloud-hypervisor 命令:' 'cloud-hypervisor command:')"
            printf '%q ' "$CH_BIN" "${CH_ARGS[@]}"
            printf '\n'
            ;;
        firecracker)
            printf '%s\n' "$(t 'firecracker 命令:' 'firecracker command:')"
            printf '%q ' "$FC_BIN" --config-file "${VM_DIR}/firecracker.json" --no-api
            printf '\n'
            printf '%s\n' "$(t 'firecracker 配置:' 'firecracker config:')"
            fc_config_json
            ;;
    esac
}

run_prepare_storage_and_seed() {
    local need_base=1 base_verified=0
    if [ "$KEEP_DISK" -eq 1 ] && [ "$FRESH_IMAGE" -eq 0 ]; then
        if ! backend_needs_kernel "$BACKEND" || { [ -n "$KERNEL_IMG" ] && [ -n "$KERNEL_CMDLINE" ]; }; then
            need_base=0
        fi
    fi

    if [ "$need_base" -eq 1 ]; then
        if [ -z "$IMAGE" ]; then
            mkdir -p "$(dirname "$BASE")"
            if [ "$FRESH_IMAGE" -eq 1 ] && [ -f "$BASE" ]; then
                log "$(t '删除缓存的基底镜像:' 'removing cached base image:') $BASE"
                rm -f "$BASE"
            fi
            if [ ! -s "$BASE" ]; then
                log "$(t '正在下载' 'downloading') $URL"
                tmp="${BASE}.part"
                rm -f "$tmp"
                curl -fL --retry 3 --remove-on-error -o "$tmp" "$URL"
                if [ -n "$IMAGE_SHA256" ]; then
                    verify_file_sha256 "$tmp" "$IMAGE_SHA256" "base image" 1
                    base_verified=1
                fi
                mv "$tmp" "$BASE"
            fi
        fi

        if [ -n "$IMAGE_SHA256" ] && [ "$base_verified" -eq 0 ]; then
            verify_file_sha256 "$BASE" "$IMAGE_SHA256" "base image" 0
        fi

        BASE_FORMAT="$(img_format "$BASE")"
        if [ -z "$BASE_FORMAT" ]; then
            die "$(t '无法读取镜像元数据' 'cannot read image metadata'): $BASE"
        fi
        if [ "$BASE_FORMAT" = qcow2 ]; then
            if ! "$QEMU_IMG" check "$BASE" >/dev/null 2>&1; then
                warn "$(t 'qemu-img check 报告镜像有问题' 'qemu-img check reported issues in') $BASE"
            fi
        fi
    fi

    if backend_needs_kernel "$BACKEND"; then
        prepare_microvm_boot "$BASE" "$VM_DIR/images/.microvm" \
            "$KERNEL_IMG" "$INITRD_IMG" "$KERNEL_CMDLINE"
    fi

    if [ "$KEEP_DISK" -eq 0 ]; then
        log "$(t '正在用基底重置工作盘（用 --keep-disk 保留状态）' 'resetting work disk from base (use --keep-disk to preserve state)')"
        rm -f "$DISK"
        cp --reflink=auto --sparse=always -- "$BASE" "$DISK"
    else
        if [ ! -s "$DISK" ]; then
            die "$(t '指定了 --keep-disk，但工作盘不存在' '--keep-disk requested but work disk does not exist'): $DISK"
        fi
        log "$(t '保留现有工作盘:' 'keeping existing work disk:') $DISK"
    fi

    DISK_FORMAT="$(img_format "$DISK")"
    if [ -z "$DISK_FORMAT" ]; then
        die "$(t '无法读取工作盘元数据' 'cannot read work disk metadata'): $DISK"
    fi

    if [ -n "$DISK_BYTES" ]; then
        current_bytes="$(img_virtual_size "$DISK")"
        if [ -z "$current_bytes" ]; then
            die "$(t '无法读取虚拟大小' 'cannot read virtual size of') $DISK"
        fi
        if [ "$DISK_BYTES" -gt "$current_bytes" ]; then
            log "$(t '正在把工作盘扩容到' 'resizing work disk to') $(human_size "$DISK_BYTES")"
            "$QEMU_IMG" resize -f "$DISK_FORMAT" "$DISK" "$DISK_BYTES"
        elif [ "$DISK_BYTES" -lt "$current_bytes" ] && [ "$DISK_SET" -eq 1 ]; then
            die "$(t '拒绝缩小工作盘' 'refusing to shrink') $DISK ($(t '当前:' 'current:') $(human_size "$current_bytes"))"
        fi
    fi

    if backend_needs_kernel "$BACKEND" && [ "$DISK_FORMAT" != raw ]; then
        if [ "$BASE" = "$DISK" ]; then
            die "$(t 'MicroVM backend 需要 raw 工作盘，不能直接把 qcow2 基底镜像当作 --disk-path；请使用单独的 --disk-path' 'MicroVM backends need a raw work disk; use a separate --disk-path instead of the qcow2 base image')"
        fi
        log "$(t '正在把工作盘转换为稀疏 raw 以适配 MicroVM backend' 'converting the work disk to sparse raw for the MicroVM backend')"
        tmp="${DISK}.raw.tmp"
        rm -f "$tmp"
        if ! "$QEMU_IMG" convert -O raw "$DISK" "$tmp"; then
            rm -f "$tmp"
            die "$(t '无法把工作盘转换为 raw' 'failed to convert work disk to raw')"
        fi
        mv "$tmp" "$DISK"
        DISK_FORMAT=raw
    fi

    local user_data_generated=0
    if [ ! -s "$USER_DATA" ]; then
        user_data_generated=1
        log "$(t '正在从模板生成' 'creating') $USER_DATA"
        mkdir -p "$(dirname "$USER_DATA")"
        if [ ! -f "$VM_DIR/id_ed25519" ]; then
            ssh-keygen -q -t ed25519 -N '' -f "$VM_DIR/id_ed25519" -C cloud-vm
        fi
        pub="$(cat "$VM_DIR/id_ed25519.pub")"
        template="$SCRIPT_DIR/user-data.yaml.tmpl"
        template_tmp=0
        if [ ! -f "$template" ]; then
            template="$(mktemp)"
            write_embedded_user_data > "$template"
            template_tmp=1
        fi

        tmp="$(mktemp)"
        PUBKEY="$pub" awk '{
            while ((idx = index($0, "__SSH_PUBKEY__")) > 0) {
                $0 = substr($0, 1, idx - 1) ENVIRON["PUBKEY"] substr($0, idx + 14)
            }
            print
        }' "$template" > "$tmp"
        install -m 600 "$tmp" "$USER_DATA"
        rm -f "$tmp"
        if [ "$template_tmp" -eq 1 ]; then
            rm -f "$template"
        fi
        if [ -z "$SSH_KEY" ]; then
            SSH_KEY="$VM_DIR/id_ed25519"
        fi
    fi

    if [ -z "$SSH_KEY" ] && [ -f "$VM_DIR/id_ed25519" ] && [ -s "$VM_DIR/id_ed25519.pub" ]; then
        if grep -qF "$(cat "$VM_DIR/id_ed25519.pub")" "$USER_DATA" 2>/dev/null; then
            SSH_KEY="$VM_DIR/id_ed25519"
        fi
    fi

    validate_user_data "$USER_DATA" "$user_data_generated"

    hash="$(printf '%s\n%s\n%s\n' "$(cat "$USER_DATA")" "$FQDN" "$PROFILE" \
        | sha256sum | awk '{print substr($1, 1, 12)}')"
    meta_tmp="$(mktemp)"
    printf 'instance-id: iid-%s\nlocal-hostname: local\nsandbox:\n  fqdn: "%s"\n  profile: "%s"\n' \
        "$hash" "$FQDN" "$PROFILE" > "$meta_tmp"
    if ! cmp -s "$meta_tmp" "$VM_DIR/meta-data" 2>/dev/null; then
        mv "$meta_tmp" "$VM_DIR/meta-data"
    else
        rm -f "$meta_tmp"
    fi

    if [ "$BACKEND" = qemu ]; then
        SEED_PATH="$SEED"
    elif [ "$SEED_SET" -eq 1 ]; then
        SEED_PATH="$SEED"
    else
        SEED_PATH="$VM_DIR/seed-vfat.img"
    fi
    mkdir -p "$(dirname "$SEED_PATH")"

    if [ "$SEED_SET" -eq 1 ] && [ -s "$SEED_PATH" ] && [ "$RECREATE_SEED" -eq 0 ]; then
        if backend_needs_kernel "$BACKEND" && command -v file >/dev/null 2>&1 \
            && file "$SEED_PATH" | grep -qi 'ISO 9660'; then
            die "$(t 'MicroVM 后端需要 raw/VFAT 的 seed；当前 --seed 是 ISO 镜像' 'MicroVM backends need a raw/VFAT seed; the supplied --seed is an ISO image')"
        fi
        log "$(t '使用现有自定义 seed（加 --recreate-seed 可重建）:' 'using existing custom seed (pass --recreate-seed to rebuild):') $SEED_PATH"
    else
        need_seed=0
        if [ ! -s "$SEED_PATH" ]; then
            need_seed=1
        fi
        if [ "$USER_DATA" -nt "$SEED_PATH" ]; then
            need_seed=1
        fi
        if [ "$VM_DIR/meta-data" -nt "$SEED_PATH" ]; then
            need_seed=1
        fi
        if [ "$RECREATE_SEED" -eq 1 ]; then
            need_seed=1
        fi
        if [ "$need_seed" -eq 1 ]; then
            log "$(t '正在生成 cloud-init seed:' 'building cloud-init seed:') $SEED_PATH"
            if [ "$BACKEND" = qemu ]; then
                cloud-localds "$SEED_PATH" "$USER_DATA" "$VM_DIR/meta-data"
            else
                cloud-localds -d raw -f vfat "$SEED_PATH" "$USER_DATA" "$VM_DIR/meta-data"
            fi
        fi
        if backend_needs_kernel "$BACKEND" && [ "$SEED_SET" -eq 1 ] && [ -s "$SEED_PATH" ] \
            && command -v file >/dev/null 2>&1 && file "$SEED_PATH" | grep -qi 'ISO 9660'; then
            die "$(t 'MicroVM 后端需要 raw/VFAT 的 seed；当前 --seed 是 ISO 镜像' 'MicroVM backends need a raw/VFAT seed; the supplied --seed is an ISO image')"
        fi
    fi
}

run_launch_vm() {
    local vmm_bin=""
    case "$BACKEND" in
        qemu)
            build_netdev
            build_qemu_args
            vmm_bin="$QEMU_BIN"
            ;;
        qemu-microvm)
            build_netdev
            build_qemu_microvm_args
            vmm_bin="$QEMU_BIN"
            ;;
        cloud-hypervisor)
            register_exit_hook cleanup_transient_net
            if [ "$NET_BACKEND" = passt ]; then
                MVM_GUEST_MAC="$(derive_guest_mac "$VM_DIR")"
                start_passt_vhost_user "$VM_DIR" "$MTU" "$BIND_ADDR" "$SSH_PORT" "$HTTP_PORT" "$HTTPS_PORT"
            else
                setup_tap_network "$VM_DIR" "$MTU" "$BIND_ADDR" "$SSH_PORT" "$HTTP_PORT" "$HTTPS_PORT"
            fi
            build_cloud_hypervisor_args
            vmm_bin="$CH_BIN"
            ;;
        firecracker)
            register_exit_hook cleanup_transient_net
            setup_tap_network "$VM_DIR" "$MTU" "$BIND_ADDR" "$SSH_PORT" "$HTTP_PORT" "$HTTPS_PORT"
            vmm_bin="$FC_BIN"
            ;;
    esac

    if [ "$BACKEND" = cloud-hypervisor ] && [ "$NET_BACKEND" = passt ]; then
        if [ "$(pid_file_state "$VM_DIR/net/passt.pid")" != alive ] || passt_log_has_bind_error "$VM_DIR/net/passt.log"; then
            if [ -s "$VM_DIR/net/passt.log" ]; then
                cat "$VM_DIR/net/passt.log" >&2
            fi
            cleanup_tap_network "$VM_DIR"
            die "$(t 'passt 在启动 Cloud Hypervisor 前已退出或绑定端口失败' 'passt exited or failed to bind ports before launching Cloud Hypervisor')"
        fi
    fi

    log "$(t "正在启动 ${BACKEND}:" "starting ${BACKEND}:") ${CPUS} vCPU, $(mem_summary), ${ACCEL}, ${NET_BACKEND}, disk ${DISK}"
    printf '%s %s\n' "$(t '登录:' 'login:')" "$(print_ssh_hint)"

    if [ "$BACKGROUND" -eq 1 ]; then
        printf '%s\n' "$BACKEND" > "$VM_DIR/vm.backend"
        printf '%s\n' "$vmm_bin" > "$VM_DIR/vmm.bin"
        printf '%s\n' "$NET_BACKEND" > "$VM_DIR/net.mode"
        if [ -n "$CH_REMOTE" ]; then
            printf '%s\n' "$CH_REMOTE" > "$VM_DIR/ch-remote.bin"
        else
            rm -f "$VM_DIR/ch-remote.bin"
        fi
        printf '%s\n' "$SSH_USER" > "$VM_DIR/ssh.user"
        printf '%s\n' "$SSH_PORT" > "$VM_DIR/ssh.port"
        printf '%s\n' "$BIND_ADDR" > "$VM_DIR/bind.addr"
        if [ -n "$SSH_KEY" ]; then
            printf '%s\n' "$SSH_KEY" > "$VM_DIR/ssh.key"
        else
            rm -f "$VM_DIR/ssh.key"
        fi
        : > "$VM_DIR/console.log"
        rm -f "$VM_DIR/monitor.sock" "$VM_DIR/ch-api.sock" \
            "$VM_DIR/vm.pid" "$VM_DIR/vm.pid.meta" "$VM_DIR/qemu.pid" "$VM_DIR/qemu.pid.meta"

        case "$BACKEND" in
            qemu|qemu-microvm)
                (
                    close_vm_lock_fd
                    exec "$QEMU_BIN" "${QEMU_ARGS[@]}"
                )
                if [ -s "$VM_DIR/qemu.pid" ]; then
                    record_pid_meta "$VM_DIR/qemu.pid" 0 || true
                    cp -- "$VM_DIR/qemu.pid" "$VM_DIR/vm.pid"
                    if [ -f "$VM_DIR/qemu.pid.meta" ]; then
                        cp -- "$VM_DIR/qemu.pid.meta" "$VM_DIR/vm.pid.meta"
                    fi
                fi
                ;;
            cloud-hypervisor)
                (
                    close_vm_lock_fd
                    exec setsid "$CH_BIN" "${CH_ARGS[@]}"
                ) </dev/null >"$VM_DIR/ch-stderr.log" 2>&1 &
                write_pid_file "$VM_DIR/vm.pid" "$!" 1
                sleep 0.2
                if [ "$(pid_file_state "$VM_DIR/vm.pid")" != alive ] \
                    || { [ "$NET_BACKEND" = passt ] && [ "$(pid_file_state "$VM_DIR/net/passt.pid")" != alive ]; }; then
                    if [ -s "$VM_DIR/ch-stderr.log" ]; then
                        tail -n 30 "$VM_DIR/ch-stderr.log" >&2
                    fi
                    if [ -s "$VM_DIR/net/passt.log" ]; then
                        tail -n 30 "$VM_DIR/net/passt.log" >&2
                    fi
                    kill_pid_file "$VM_DIR/vm.pid" TERM || true
                    sleep 0.2
                    kill_pid_file "$VM_DIR/vm.pid" KILL || true
                    cleanup_tap_network "$VM_DIR"
                    clear_vm_state "$VM_DIR"
                    die "$(t 'Cloud Hypervisor 或 passt 启动后立即退出' 'Cloud Hypervisor or passt exited immediately after launch')"
                fi
                ;;
            firecracker)
                fc_config_json > "$VM_DIR/firecracker.json"
                (
                    close_vm_lock_fd
                    exec setsid "$FC_BIN" --config-file "$VM_DIR/firecracker.json" --no-api
                ) </dev/null >"$VM_DIR/console.log" 2>"$VM_DIR/fc-stderr.log" &
                write_pid_file "$VM_DIR/vm.pid" "$!" 1
                ;;
        esac

        if ! wait_for_ssh_port; then
            printf 'sandbox: %s %ss\n' "$(t 'VM 在以下时间内仍不可达:' 'VM did not become reachable within')" "$WAIT_TIMEOUT" >&2
            tail -n 40 "$VM_DIR/console.log" >&2 || true
            if backend_uses_managed_net; then
                kill_pid_file "$VM_DIR/vm.pid" TERM || true
                sleep 1
                kill_pid_file "$VM_DIR/vm.pid" KILL || true
                cleanup_tap_network "$VM_DIR"
                clear_vm_state "$VM_DIR"
                die "$(t '启动超时，已清理 VM 和网络' 'startup timed out; VM and network cleaned up')"
            fi
            die "$(t '启动超时；使用 sandbox.sh stop 停止' 'startup timed out; use sandbox.sh stop to stop it')"
        fi
        if backend_uses_managed_net; then
            NET_PERSIST=1
        fi
        log "$(t 'VM 已启动（控制台:' 'VM is up (console:') $VM_DIR/console.log)"
    else
        case "$BACKEND" in
            qemu|qemu-microvm)
                printf '%s\n' "$(t '按 Ctrl-A X 退出。' 'Press Ctrl-A X to quit.')"
                if [ "$TTY_STDIN" -eq 1 ]; then
                    log "$(t '把 QEMU stdin 接到 /dev/tty' 'attaching QEMU stdin to /dev/tty')"
                    exec "$QEMU_BIN" "${QEMU_ARGS[@]}" < /dev/tty
                else
                    exec "$QEMU_BIN" "${QEMU_ARGS[@]}"
                fi
                ;;
            cloud-hypervisor)
                printf '%s\n' "$(t '按 Ctrl-C 退出。' 'Press Ctrl-C to quit.')"
                if [ "$TTY_STDIN" -eq 1 ]; then
                    log "$(t '把 Cloud Hypervisor stdin 接到 /dev/tty' 'attaching Cloud Hypervisor stdin to /dev/tty')"
                    "$CH_BIN" "${CH_ARGS[@]}" < /dev/tty || true
                else
                    "$CH_BIN" "${CH_ARGS[@]}" || true
                fi
                cleanup_tap_network "$VM_DIR"
                ;;
            firecracker)
                fc_config_json > "$VM_DIR/firecracker.json"
                printf '%s\n' "$(t '按 Ctrl-C 退出。' 'Press Ctrl-C to quit.')"
                if [ "$TTY_STDIN" -eq 1 ]; then
                    log "$(t '把 Firecracker stdin 接到 /dev/tty' 'attaching Firecracker stdin to /dev/tty')"
                    "$FC_BIN" --config-file "$VM_DIR/firecracker.json" --no-api < /dev/tty || true
                else
                    "$FC_BIN" --config-file "$VM_DIR/firecracker.json" --no-api || true
                fi
                cleanup_tap_network "$VM_DIR"
                ;;
        esac
    fi
}

run_main() {
    run_init_defaults
    run_parse_args "$@"
    run_validate_options
    run_resolve_toolchain
    run_resolve_resources

    if [ "$DRY_RUN" -eq 1 ]; then
        run_print_dry_run
        exit 0
    fi

    acquire_vm_lock "$VM_DIR"

    for pf in "$VM_DIR/vm.pid" "$VM_DIR/qemu.pid"; do
        if [ -f "$pf" ]; then
            pid="$(cat "$pf" 2>/dev/null || true)"
            st="$(pid_file_state "$pf")"
            if [ "$st" = alive ] || [ "$st" = eperm ]; then
                die "$(t '已有 VM 在运行，pid' 'a VM is already running with pid') $pid ($(t '若已失效请删除' 'remove if stale'): $pf)"
            fi
            if [ "$st" = mismatch ]; then
                warn "$(t "忽略已复用的过期 pidfile:" "ignoring stale pidfile with reused PID:") $pf (pid $pid)"
            fi
            rm -f "$pf" "${pf}.meta"
        fi
    done
    clear_vm_state "$VM_DIR"
    cleanup_tap_network "$VM_DIR"

    for port in "$SSH_PORT" "$HTTP_PORT" "$HTTPS_PORT"; do
        if ! check_port_free "$port"; then
            die "$(t '用 --ssh-port/--http-port/--https-port 换端口' 'choose another port with --ssh-port/--http-port/--https-port')"
        fi
    done

    run_prepare_storage_and_seed
    run_launch_vm
}

# ---------------------------------------------------------------------------
# stop
# ---------------------------------------------------------------------------
stop_main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --lang) resolve_lang "${2:?missing value for --lang}"; shift 2 ;;
            --lang=*) resolve_lang "${1#*=}"; shift ;;
            -h|--help) stop_usage; exit 0 ;;
            *) die "$(t '未知选项' 'unknown option'): $1" ;;
        esac
    done
    do_stop
}

# ---------------------------------------------------------------------------
# Pre-scan --lang so help and errors use the requested language regardless of
# whether --lang appears before or after the subcommand.
# ---------------------------------------------------------------------------
LANG_OPT="$VM_LANG"
argv=("$@")
for ((i = 0; i < ${#argv[@]}; i++)); do
    case "${argv[$i]}" in
        --lang)
            if [ $((i + 1)) -lt ${#argv[@]} ]; then
                LANG_OPT="${argv[$((i + 1))]}"
            fi
            ;;
        --lang=*) LANG_OPT="${argv[$i]#*=}" ;;
    esac
done
resolve_lang "$LANG_OPT"

# ---------------------------------------------------------------------------
# Dispatch.
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --lang) resolve_lang "${2:?missing value for --lang}"; shift 2 ;;
        --lang=*) resolve_lang "${1#*=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        bootstrap|run|stop) break ;;
        *) die "$(t '未知命令' 'unknown command'): $1" ;;
    esac
done

if [ $# -eq 0 ]; then
    usage
    exit 0
fi

command_name="$1"
shift

case "$command_name" in
    bootstrap) bootstrap_main "$@" ;;
    run)       run_main "$@" ;;
    stop)      stop_main "$@" ;;
    *)         die "$(t '未知命令' 'unknown command'): $command_name" ;;
esac
