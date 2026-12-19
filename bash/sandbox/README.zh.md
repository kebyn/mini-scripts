# sandbox

[English](README.md) | 中文

用 QEMU（q35 / microvm）、Cloud Hypervisor 或 Firecracker + KVM 启动 Linux 云镜像。

## 文件

- `sandbox.sh`：唯一实现。子命令 `bootstrap`、`run`、`stop`，支持中文/英文和 `curl | bash`。
- `user-data.yaml.tmpl`：`~/user-data.yaml` 不存在时用于生成默认配置，包含 cloud-init Jinja 逻辑和软件包列表；`sandbox.sh` 内有同样的内嵌副本，供管道模式使用。
- `test_sandbox.sh`：离线自动化回归测试脚本（无需 KVM 或 root），覆盖语法、模板一致性、网络/cmdline 解析、dry-run 校验与 Jinja 渲染。
- `scripts/smoke-ch-passt.sh`：Cloud Hypervisor + `passt` vhost-user 手动冒烟测试脚本，验证非 root 启动、SSH、出网与清理（需要 KVM、`cloud-hypervisor` 与支持 `--vhost-user` 的 `passt`）。
- `scripts/sync-embedded-template.sh`：检查（`--check`）或从 `user-data.yaml.tmpl` 同步 `sandbox.sh` 内的 `write_embedded_user_data()` 副本。
- `.gitignore`：镜像、磁盘、seed、日志和密钥不进入仓库。

## 快速开始

### 本地

```bash
./sandbox.sh bootstrap --qemu-version v11.1.2 --jobs "$(nproc)"
./sandbox.sh run --background
./sandbox.sh stop
```

`bootstrap` 需要 root（apt 安装和写入 `/usr/local/`），非 root 用户请在命令前加 `sudo`。默认使用 LTO；内存较少的主机可以加 `--no-lto`。同一版本已安装时会跳过编译；升级时换一个 tag 重跑：

```bash
./sandbox.sh bootstrap --qemu-version latest
```

QEMU 源码和构建目录位于 `/root/qemu-<tag>`。安装成功后默认删除其它 `qemu-*` 构建目录，保留当前版本；`--keep-old-builds` 可跳过清理。


### curl

```bash
# 编译 QEMU（需要 root）
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | sudo bash -s -- bootstrap --qemu-version v11.1.2 --lang zh

# 前台串口（交互式终端）
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- run --foreground --lang zh

# 后台启动
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- run --background --lang zh

# 正常关闭
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- stop
```

管道模式使用脚本内置的 user-data 模板，不依赖本地文件。`curl | bash` 会执行远程代码；生产环境建议先检查对应提交，或下载后运行。

## MicroVM backend

除默认的 QEMU q35 外，`run` 支持以下引擎：

```bash
./sandbox.sh run --list-backends
./sandbox.sh run --backend qemu-microvm --background
./sandbox.sh run --backend cloud-hypervisor --background                      # passt vhost-user，无需 root
sudo ./sandbox.sh run --backend cloud-hypervisor --net-backend tap --background # 旧的 TAP 模式
sudo ./sandbox.sh run --backend firecracker --background
```

| 后端 | 网络 | root | 说明 |
| --- | --- | --- | --- |
| `qemu` | passt/user | 否 | 默认的完整 q35 云镜像 VM |
| `qemu-microvm` | passt/user | 否 | QEMU microvm 机型，直接内核启动，设备使用 virtio-pci |
| `cloud-hypervisor` | passt（默认）/ TAP | passt 否；TAP 是 | Cloud Hypervisor，virtio-pci + ACPI，API 关机；passt 通过 vhost-user 接入 |
| `firecracker` | TAP | 是 | Firecracker，virtio-mmio，最小设备面 |

MicroVM 后端需要直接内核启动：

- 首次运行会用 `guestfish` 从 cloud 镜像提取 kernel、initrd 和 bootloader 命令行（Debian/Ubuntu 的 grub、RHEL 系 BLS 等），缓存在 `$VM_DIR/images/.microvm/`。找不到时会回退到 `root=UUID=... ro`，并追加 `console=ttyS0 ds=nocloud`。
- 提取失败或镜像缺少 `/boot/vmlinuz*` 时，用 `--kernel PATH --initrd PATH --kernel-cmdline 'root=...'` 手动提供。
- cloud-init seed 会生成 raw/VFAT 版本（默认 `$VM_DIR/seed-vfat.img`），作为第二块只读 virtio-blk 磁盘挂载；QEMU q35 仍使用原有 ISO seed（默认 `$VM_DIR/seed.img`）。自定义 `--seed` 用于 MicroVM 时需要传入 raw/VFAT seed。
- MicroVM 工作盘会转换为稀疏 raw（`qemu-img convert -O raw`），`--keep-disk` 会保留并复用该盘；Firecracker 只支持 raw 盘。

Cloud Hypervisor 默认使用 **passt（vhost-user）**：无需 root，由 passt 负责 DHCP/NDP、NAT 和端口转发；需要支持 `--vhost-user` 的 passt，且虚拟机内存会以 `shared=on` 创建。`passt` 模式下客户机获取与主机对应的 **IPv4 + IPv6 双栈地址**。passt 缺失或版本过旧时直接报错，不自动回退；加 `--net-backend tap` 可改用 TAP。Firecracker 没有用户态网络后端，始终使用 TAP。以下说明 TAP 模式：

- TAP 模式下 `run` 和 `stop` 需要 root 以创建/删除网桥、TAP、nftables NAT 规则、dnsmasq 和 socat 端口转发；QEMU 两个后端仍可在普通用户下运行。
- 客户机通过 DHCP 获得按 `$VM_DIR` 哈希派生的独立私网 IPv4（`10.233.<id>.2`，不同 `VM_DIR` 实例互不冲突），访问外网经过独立私网 NAT；SSH/HTTP/HTTPS 由主机 `socat` 转发到客户机 IPv4。常用端口仍由 `--ssh-port`、`--http-port`、`--https-port` 控制。
- 当前只给客户机配置 IPv4；主机侧 `--bind-addr` 支持 IPv4 或 IPv6 入口。启动失败和 `stop` 会清理 TAP、网桥、dnsmasq、socat 和 nft 表。

停止方式随后端不同：QEMU 通过 monitor 发送 ACPI 关机；Cloud Hypervisor 通过 `ch-remote power-button`；Firecracker 先通过 SSH 执行 `sudo sync; sudo poweroff` 再结束 VMM 进程。没有可用 SSH 密钥时 Firecracker 只能发送信号，可能丢失未落盘数据。

已验证 Debian 13（四个 backend）和 Rocky 10（`qemu-microvm` 的 BLS/LVM 命令行提取与启动）。Firecracker 依赖客户机 initramfs 中的 virtio-mmio/virtio-blk 支持；不满足时请换用 `qemu-microvm`、`cloud-hypervisor` 或手动提供兼容的 kernel/initrd。

安装 MicroVM 工具和静态 VMM 二进制：

```bash
sudo ./sandbox.sh bootstrap --microvm
```

该选项会额外安装 `guestfish`、`dosfstools`、`mtools`、`dnsmasq-base`、`socat`、`nftables`、`iptables`，并下载固定版本的 Firecracker/Cloud Hypervisor 到 `/usr/local/bin`（可用 `--firecracker-version`、`--cloud-hypervisor-version` 和对应的 `--*-sha256` 覆盖）。

## 语言

```bash
./sandbox.sh run --lang zh --dry-run
./sandbox.sh run --lang en --dry-run
VM_LANG=zh ./sandbox.sh run --dry-run
```

`--lang` 支持 `auto`、`zh`、`en`，默认 `auto`。`auto` 按 `LC_ALL` → `LC_MESSAGES` → `LANG` 的顺序判断，`zh*` 用中文，其余用英文。

## run 默认值

- 发行版：Debian 13
- vCPU：`nproc`
- 内存：`MemAvailable + SwapFree - 1024` MiB；不设固定上限
- 磁盘：`/data` 所在文件系统剩余空间的 90%
- 端口：SSH `8022`、HTTP `8080`、HTTPS `8443`，默认监听 IPv4 和 IPv6 的所有地址
- 主机名：`local`；FQDN 由 `--fqdn` 指定（默认 `kebyn.cc`）

默认计入 swap。guest 内存超过主机可用 RAM 时会延迟分配并可能使用 swap，性能会下降；用 `--mem-swap off` 可以只按 RAM 计算。

## 默认 guest 环境

生成的 user-data 使用 cloud-init Jinja：

- Alpine 的 `dev` 用户 shell 为 `/bin/sh`，其它发行版为 `/bin/bash`。
- 关闭 SSH 密码登录和 keyboard-interactive，仅允许公钥。
- 通过 `/etc/sysctl.d/99-sandbox.conf` 调优内核参数，`/etc/modules-load.d/sandbox.conf` 加载 `br_netfilter` 和 `overlay`。
- `--profile dev`（默认）通过 cloud-init `packages` 安装 Docker、Node.js 和常用工具；`runcmd` 只负责启动服务、把 `dev` 加入 docker 组、应用 sysctl/modules，以及在没有发行版包时安装 uv。
- `--profile minimal` 保留 SSH 加固、主机名和 sysctl，跳过 `packages` 和 dev 相关 `runcmd`。
- Node.js 来自发行版仓库（Arch 使用 `nodejs-lts`）。RHEL 系镜像通过 `yum_repos` 添加 Docker CE 仓库，可能安装更新的内核；一小段 `runcmd` 会补装当前运行内核的额外模块，保证 Docker 能立即启动。
- 完成标记是 `/var/log/sandbox-provision.done`；cloud-init 输出在 `/var/log/cloud-init-output.log`。

登录：

```bash
ssh -p 8022 dev@127.0.0.1
```

如果 `~/user-data.yaml` 已经存在，脚本直接使用它，不修改内容，也不会自动知道其中配置的用户名和密钥；用 `--ssh-user` / `--ssh-key` 调整提示命令。文件不存在时，脚本会生成 `~/user-data.yaml` 和 `/data/id_ed25519`。

前台运行需要终端：

```bash
./sandbox.sh run
```

退出 QEMU：`Ctrl-A X`。

## 支持的发行版

| 别名 | 版本 |
| --- | --- |
| `debian`, `debian-13` | Debian 13 |
| `ubuntu`, `ubuntu-24.04` | Ubuntu 24.04 LTS |
| `ubuntu-26.04` | Ubuntu 26.04 LTS |
| `rocky`, `rocky-10` | Rocky Linux 10 |
| `alma`, `almalinux`, `alma-10` | AlmaLinux 10 |
| `centos`, `centos-10` | CentOS Stream 10 |
| `fedora`, `fedora-44` | Fedora 44 |
| `opensuse`, `leap`, `leap-16.0` | openSUSE Leap 16.0 |
| `tumbleweed` | openSUSE Tumbleweed |
| `arch`, `archlinux` | Arch Linux |
| `alpine`, `alpine-3.23` | Alpine 3.23 |

```bash
./sandbox.sh run --distro ubuntu --background
./sandbox.sh run --distro alpine --background
./sandbox.sh run --list-distros
```

别名固定到上表版本；需要更新的构建或自定义镜像时用 `--url`，本地镜像仍用 `--image`。

Alpine 云镜像使用无分区磁盘，并且会拒绝被锁定的 cloud-init 账户。生成的模板已设置 `lock_passwd: false`、`passwd: "*"`，并通过 Jinja 在 Alpine 上使用 `/bin/sh`、其它发行版使用 `/bin/bash`；使用自定义 `~/user-data.yaml` 时需要加上同样的设置。

## 磁盘语义

默认每次启动都用基底镜像覆盖 `/data/disk.img`，guest 内的改动会丢失。这适合 sandbox。

保留上次的系统盘：

```bash
./sandbox.sh run --keep-disk --background
./sandbox.sh stop
```

强制重新下载基底镜像（工作盘仍按 `--keep-disk` 决定是否保留）：

```bash
./sandbox.sh run --fresh-image --background
```

## 常用参数

```bash
./sandbox.sh run --distro rocky --cpus 4 --mem 8192 --disk 100G
./sandbox.sh run --mem-swap off              # 只按主机 RAM 计算内存
./sandbox.sh run --list-distros              # 支持的发行版
./sandbox.sh run --accel tcg                 # 没有 KVM 时
./sandbox.sh run --net-backend user          # passt 不可用时
./sandbox.sh run --bind-addr 127.0.0.1       # 只监听本机
./sandbox.sh run --image-sha256 <64-hex>     # 可选：校验基底镜像 SHA256
./sandbox.sh bootstrap --qemu-sha256 <64-hex> # 可选：校验 QEMU tarball SHA256
./sandbox.sh run --fqdn local.kebyn.cc       # 自定义 FQDN
./sandbox.sh run --profile minimal           # 跳过 Docker/Node/uv
./sandbox.sh run --foreground                # 管道模式前台串口
./sandbox.sh run --dry-run                   # 只打印 QEMU 命令
./sandbox.sh run --help                      # 全部选项
```

Rocky 镜像约 520 MB，Debian 镜像约 440 MB。`--disk` 默认按剩余空间动态计算，不会预分配全部空间。

> **安全提示**：默认 `--bind-addr` 为空（转发的 SSH/HTTP/HTTPS 端口监听所有 IPv4+IPv6 网卡），且模板创建的 `dev` 用户在客户机内拥有免密 `sudo`。在公网或共享主机上建议加上 `--bind-addr 127.0.0.1`，并在固定镜像/源码时配合 `--image-sha256` / `--qemu-sha256`。

## 管道模式与前台串口

- `bash <(curl ...) run`：stdin 仍是终端，直接前台运行：
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh) run
  ```
- `curl ... | bash -s -- run --foreground`：把 QEMU stdin 接到 `/dev/tty`，需要控制终端和终端输出。`--foreground` 与 `--background` 互斥。
- `curl ... | bash -s -- run`：stdin 不是 TTY 时自动后台，行为和之前一致。
- CI、cron、`setsid` 等没有控制终端的环境使用 `--background`。
- 需要前台串口时，也可以先下载再运行：
  ```bash
  curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh -o sandbox.sh
  chmod +x sandbox.sh
  ./sandbox.sh run
  ```
- `stop`、`--dry-run` 和 `bootstrap` 在管道模式下照常工作。

## 常见问题

**`passt` 不可用**：确认 `passt` 已安装，且 QEMU 的 `-netdev help` 包含 `passt`。注意 Debian 13 apt 源的 `qemu-system-x86`（`10.0.x`）不包含 `passt` netdev 后端，如需 QEMU 使用 `passt` 请运行 `./sandbox.sh bootstrap` 源码编译。QEMU 后端默认回退到 user 网络；显式 `--net-backend passt` 会直接报错。Cloud Hypervisor 要求 `passt --help` 列出 `--vhost-user`，否则报错（不回退）；请升级 passt，或以 root 用 `--net-backend tap`。Firecracker 使用 TAP。

**KVM 不可用**：`/dev/kvm` 必须可读写。QEMU 后端没有嵌套虚拟化时可用 `--accel tcg`，启动会明显变慢；Cloud Hypervisor 和 Firecracker 只支持 KVM（非 root 运行 Cloud Hypervisor 需把用户加入 `kvm` 组）。

**MicroVM 提示 TAP/root 错误**：Firecracker 以及 `--net-backend tap` 的 Cloud Hypervisor 需要 root 创建桥、TAP、NAT 和端口转发；换用 `qemu`/`qemu-microvm` 可以继续以普通用户运行。

**MicroVM 找不到 kernel/initrd 或启动不了**：需要 `guestfish` 从镜像提取启动产物；也可以显式传 `--kernel`、`--initrd`、`--kernel-cmdline`。Firecracker 还要求客户机 initramfs 含 virtio-mmio/virtio-blk 支持。若通过 `su`/`setpriv` 切换用户导致 `guestfish` 报 `XDG_RUNTIME_DIR` 不可写，请加 `env -u XDG_RUNTIME_DIR`（`scripts/smoke-ch-passt.sh` 已自动处理）。在 Debian 13（`6.12.122`）+ 嵌套 KVM 环境下，已复现 `qemu-microvm`（QEMU 10.0 与 11.1.2）停在 `ACPI: Core revision 20240827`，此类环境建议改用 `cloud-hypervisor` 或 `qemu`。

**端口被占用**：脚本会在启动前检查 8022/8080/8443 并打印占用进程，可用 `--ssh-port` 等参数改端口。

**停止后台 VM**：优先用 `./sandbox.sh stop`。QEMU 通过 monitor 请求 ACPI 关机，Cloud Hypervisor 通过 API power-button 关机，Firecracker 先通过 SSH 同步再结束 VMM。直接 `kill` 或 `Ctrl-A X` 可能强制结束 VMM；如果之后要用 `--keep-disk`，未清理的 ext4 可能让 Debian 云镜像丢失 SSH host key，导致下次 `sshd` 无法启动。

**cloud-init 修改不生效**：`instance-id` 由 user-data 的哈希生成。修改 user-data 后重启即可；需要强制重建 seed 时加 `--recreate-seed`。
