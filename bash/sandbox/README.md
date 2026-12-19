# sandbox

[中文](README.zh.md) | English

Launch Linux cloud images with QEMU (q35 / microvm), Cloud Hypervisor or Firecracker on KVM.

## Files

- `sandbox.sh`: the single implementation. Subcommands: `bootstrap`, `run`, `stop`; supports Chinese/English output and `curl | bash`.
- `user-data.yaml.tmpl`: used to generate `~/user-data.yaml` when it is missing. It contains the cloud-init Jinja logic and package lists. `sandbox.sh` embeds the same template for pipe mode.
- `test_sandbox.sh`: offline regression test suite covering syntax, template parity, networking helpers, cmdline extraction, dry-run validation and Jinja rendering (no KVM or root required).
- `scripts/smoke-ch-passt.sh`: manual smoke test for unprivileged Cloud Hypervisor + `passt` vhost-user boot, SSH, outbound connectivity and clean shutdown (requires KVM, `cloud-hypervisor` and `passt --vhost-user`).
- `scripts/sync-embedded-template.sh`: checks (`--check`) or syncs `write_embedded_user_data()` inside `sandbox.sh` from `user-data.yaml.tmpl`.
- `.gitignore`: images, disks, seeds, logs and keys stay out of the repository.

## Quick start

### Local

```bash
./sandbox.sh bootstrap --qemu-version v11.1.2 --jobs "$(nproc)"
./sandbox.sh run --background
./sandbox.sh stop
```

`bootstrap` needs root (apt and installation to `/usr/local/`). Prefix it with `sudo` when needed. LTO is enabled by default; use `--no-lto` on low-memory hosts. Re-running with the same tag skips the build; upgrade by changing the tag:

```bash
./sandbox.sh bootstrap --qemu-version latest
```

QEMU sources and build trees live in `/root/qemu-<tag>`. After a successful install, other `qemu-*` build trees are removed by default; `--keep-old-builds` keeps them.


### curl

```bash
# Build QEMU (root required)
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | sudo bash -s -- bootstrap --qemu-version v11.1.2 --lang en

# Foreground console (interactive terminal)
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- run --foreground --lang en

# Background
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- run --background --lang en

# Clean shutdown
curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh \
  | bash -s -- stop
```

Pipe mode uses the embedded user-data template, so it does not depend on local files. `curl | bash` executes remote code; review the commit or download the script first in production.

## MicroVM backends

Besides the default QEMU q35 backend, `run` supports:

```bash
./sandbox.sh run --list-backends
./sandbox.sh run --backend qemu-microvm --background
./sandbox.sh run --backend cloud-hypervisor --background                      # passt vhost-user, no root
sudo ./sandbox.sh run --backend cloud-hypervisor --net-backend tap --background # legacy TAP
sudo ./sandbox.sh run --backend firecracker --background
```

| Backend | Network | Root | Notes |
| --- | --- | --- | --- |
| `qemu` | passt/user | No | Default full q35 cloud VM |
| `qemu-microvm` | passt/user | No | QEMU microvm machine, direct kernel boot, virtio-pci devices |
| `cloud-hypervisor` | passt (default) / TAP | No with passt; yes with TAP | Cloud Hypervisor, virtio-pci + ACPI, API power-button; passt via vhost-user |
| `firecracker` | TAP | Yes | Firecracker, virtio-mmio, minimal device model |

MicroVM backends boot the kernel directly:

- On first use, `guestfish` extracts the kernel, initrd and bootloader command line from the cloud image (GRUB, RHEL-style BLS, etc.) and caches them under `$VM_DIR/images/.microvm/`. If no bootloader command line is found, it falls back to `root=UUID=... ro` and appends `console=ttyS0 ds=nocloud`.
- If extraction fails or the image has no `/boot/vmlinuz*`, pass `--kernel PATH --initrd PATH --kernel-cmdline 'root=...'` explicitly.
- The cloud-init seed is generated as raw/VFAT (default `$VM_DIR/seed-vfat.img`) and attached as a second read-only virtio-blk disk. QEMU q35 keeps using the ISO seed (`$VM_DIR/seed.img`). A custom `--seed` supplied to a MicroVM backend must be a raw/VFAT seed.
- MicroVM work disks are converted to sparse raw with `qemu-img convert -O raw`. `--keep-disk` preserves and reuses that disk. Firecracker requires raw storage.

Cloud Hypervisor defaults to **passt over vhost-user** (unprivileged; passt does DHCP/NDP, NAT and port forwarding; requires a passt build with `--vhost-user`, and the VM memory is created with `shared=on`). Under `passt` the guest gets **dual-stack IPv4 + IPv6** sharing the host's addresses. If passt is missing or too old the run fails with an error; pass `--net-backend tap` to use TAP instead. Firecracker has no user-mode network backend and always uses TAP. The rest of this section describes TAP:

- With TAP, `run` and `stop` require root to create/remove the bridge, TAP, nftables NAT rules, dnsmasq and socat port forwards. Both QEMU backends remain usable as a normal user.
- The guest gets an IPv4 address (`10.233.<id>.2`, derived from the `$VM_DIR` hash so separate `VM_DIR` instances do not collide) over DHCP and reaches the outside through a private NAT subnet. Host SSH/HTTP/HTTPS ports are forwarded to the guest IPv4 address with `socat`; the usual `--ssh-port`, `--http-port` and `--https-port` options apply.
- Guest networking is IPv4 only for now. Host `--bind-addr` supports IPv4 or IPv6 listeners. Failed starts and `stop` clean up the TAP, bridge, dnsmasq, socat and nft table.

Shutdown differs by backend: QEMU requests ACPI poweroff through its monitor; Cloud Hypervisor uses `ch-remote power-button`; Firecracker runs `sudo sync; sudo poweroff` over SSH before terminating the VMM process. Without a usable SSH key, Firecracker can only be signalled and unflushed data may be lost.

Debian 13 is validated with all four backends; Rocky Linux 10 is validated with `qemu-microvm` for BLS/LVM command-line extraction and boot. Firecracker requires virtio-mmio/virtio-blk support in the guest initramfs; otherwise use `qemu-microvm`, `cloud-hypervisor`, or provide a compatible kernel/initrd explicitly.

Install MicroVM tools and static VMM binaries:

```bash
sudo ./sandbox.sh bootstrap --microvm
```

This additionally installs `guestfish`, `dosfstools`, `mtools`, `dnsmasq-base`, `socat`, `nftables` and `iptables`, and downloads pinned Firecracker/Cloud Hypervisor binaries to `/usr/local/bin`. Override them with `--firecracker-version`, `--cloud-hypervisor-version` and the corresponding `--*-sha256` flags.

## Language

```bash
./sandbox.sh run --lang zh --dry-run
./sandbox.sh run --lang en --dry-run
VM_LANG=zh ./sandbox.sh run --dry-run
```

`--lang` accepts `auto`, `zh` or `en` and defaults to `auto`. `auto` checks `LC_ALL`, then `LC_MESSAGES`, then `LANG`; `zh*` selects Chinese, everything else English.

## run defaults

- Distro: Debian 13
- vCPUs: `nproc`
- RAM: `MemAvailable + SwapFree - 1024` MiB; no fixed upper limit
- Disk: 90% of free space on the filesystem containing `/data`
- Ports: SSH `8022`, HTTP `8080`, HTTPS `8443`; all IPv4 and IPv6 addresses by default
- Hostname: `local`; FQDN from `--fqdn` (default `kebyn.cc`)

Swap is counted by default. Guest RAM that exceeds available host RAM is allocated lazily and may be swapped, which is slower; use `--mem-swap off` to size from RAM only.

## Default guest environment

The generated user-data is a cloud-init Jinja template:

- Alpine gets `dev` shell `/bin/sh`; other distros get `/bin/bash`.
- SSH password login and keyboard-interactive auth are disabled; only keys are accepted.
- sysctl tuning is applied through `/etc/sysctl.d/99-sandbox.conf`, with `br_netfilter` and `overlay` in `/etc/modules-load.d/sandbox.conf`.
- `--profile dev` (default) installs Docker, Node.js and common tools through cloud-init `packages`; `runcmd` only starts services, adds `dev` to the docker group, applies sysctl/modules, and installs uv where no distro package exists.
- `--profile minimal` keeps SSH hardening, hostname and sysctl, and skips `packages` and dev-related `runcmd`.
- Node.js comes from the distro repository (Arch uses `nodejs-lts`). On RHEL-family images Docker CE is added via `yum_repos` and may install a newer kernel; a small `runcmd` step installs the running kernel's extra modules so Docker starts immediately.
- The completion marker is `/var/log/sandbox-provision.done`; cloud-init output is in `/var/log/cloud-init-output.log`.

Log in:

```bash
ssh -p 8022 dev@127.0.0.1
```

If `~/user-data.yaml` exists, it is used unchanged. The script cannot infer its user or key; use `--ssh-user` / `--ssh-key` to adjust the login hint. If it is missing, the script creates `~/user-data.yaml` and `/data/id_ed25519`.

Foreground mode needs a terminal:

```bash
./sandbox.sh run
```

Quit QEMU with `Ctrl-A X`.

## Supported distributions

| Alias | Version |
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

Aliases are pinned to the versions above. Use `--url` for a newer build or a custom image; `--image` still accepts a local qcow2/raw image.

Alpine's cloud image uses a partitionless disk and rejects a locked cloud-init account. The generated template sets `lock_passwd: false`, `passwd: "*"` and uses Jinja to select `/bin/sh` on Alpine and `/bin/bash` elsewhere; add the same settings if you use a custom `~/user-data.yaml`.

## Disk behavior

Every start overwrites `/data/disk.img` from the base image, so guest changes are lost. This is intended for sandboxes.

Keep the previous system disk:

```bash
./sandbox.sh run --keep-disk --background
./sandbox.sh stop
```

Force a fresh base image download (the work disk still follows `--keep-disk`):

```bash
./sandbox.sh run --fresh-image --background
```

## Common options

```bash
./sandbox.sh run --distro rocky --cpus 4 --mem 8192 --disk 100G
./sandbox.sh run --mem-swap off              # size RAM from host RAM only
./sandbox.sh run --list-distros              # supported aliases
./sandbox.sh run --accel tcg                 # no KVM
./sandbox.sh run --net-backend user          # passt unavailable
./sandbox.sh run --bind-addr 127.0.0.1       # localhost only
./sandbox.sh run --image-sha256 <64-hex>     # optional base image SHA256 check
./sandbox.sh bootstrap --qemu-sha256 <64-hex> # optional QEMU tarball SHA256 check
./sandbox.sh run --fqdn local.kebyn.cc       # custom FQDN
./sandbox.sh run --profile minimal           # skip Docker/Node/uv
./sandbox.sh run --foreground                # foreground console in pipe mode
./sandbox.sh run --dry-run                   # print the QEMU command
./sandbox.sh run --help                      # all options
```

The Rocky image is about 520 MB; Debian is about 440 MB. `--disk` is sized dynamically and does not preallocate the full virtual size.

> **Security note:** by default `--bind-addr` is empty (forwarded SSH/HTTP/HTTPS ports bind on all IPv4+IPv6 interfaces), and the generated `dev` user has passwordless `sudo` inside the guest. On public or shared hosts, pass `--bind-addr 127.0.0.1` (and use `--image-sha256` / `--qemu-sha256` when pinning downloaded artifacts).

## Pipe mode and the foreground console

- `bash <(curl ...) run`: stdin stays attached to the terminal, so this runs in the foreground:
  ```bash
  bash <(curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh) run
  ```
- `curl ... | bash -s -- run --foreground`: attaches QEMU stdin to `/dev/tty`; a controlling terminal and terminal output are required. `--foreground` and `--background` are mutually exclusive.
- `curl ... | bash -s -- run`: automatically uses background mode when stdin is not a TTY, matching the previous behavior.
- CI, cron and `setsid` environments have no controlling terminal; use `--background`.
- For a foreground console you can also download the script first:
  ```bash
  curl -fsSL https://raw.githubusercontent.com/kebyn/mini-scripts/master/bash/sandbox/sandbox.sh -o sandbox.sh
  chmod +x sandbox.sh
  ./sandbox.sh run
  ```
- `stop`, `--dry-run` and `bootstrap` work normally in pipe mode.

## Troubleshooting

**`passt` unavailable**: make sure `passt` is installed and QEMU's `-netdev help` lists `passt`. Note that Debian 13's packaged `qemu-system-x86` (`10.0.x`) does not include the `passt` netdev backend; use `./sandbox.sh bootstrap` to build QEMU with `passt` support. The QEMU backends fall back to user networking by default; an explicit `--net-backend passt` fails instead. Cloud Hypervisor needs `passt --help` to list `--vhost-user` and fails otherwise (no fallback); upgrade passt or use `--net-backend tap` as root. Firecracker uses TAP.

**KVM unavailable**: `/dev/kvm` must be readable and writable. QEMU backends can use `--accel tcg` without nested virtualization, with much slower boot; Cloud Hypervisor and Firecracker require KVM (add your user to the `kvm` group for unprivileged Cloud Hypervisor).

**MicroVM reports a TAP/root error**: Firecracker, and Cloud Hypervisor with `--net-backend tap`, need root to create the bridge, TAP, NAT and port forwards. Use `qemu`/`qemu-microvm` to run as a normal user.

**MicroVM cannot find a kernel/initrd or fails to boot**: `guestfish` is needed to extract boot artifacts from the image; you can pass `--kernel`, `--initrd` and `--kernel-cmdline` explicitly. Firecracker also requires virtio-mmio/virtio-blk support in the guest initramfs. If you switched users with `su`/`setpriv` and `guestfish` reports an unwritable `XDG_RUNTIME_DIR`, run with `env -u XDG_RUNTIME_DIR` (`scripts/smoke-ch-passt.sh` does this automatically). On Debian 13 (`6.12.122`) under nested KVM, `qemu-microvm` has been observed stalling at `ACPI: Core revision 20240827` with both QEMU 10.0 and 11.1.2; prefer `cloud-hypervisor` or `qemu` in that environment.

**Port in use**: the script checks 8022/8080/8443 before starting and prints the owner. Change ports with `--ssh-port` and friends.

**Stopping the background VM**: prefer `./sandbox.sh stop`. QEMU requests ACPI shutdown through its monitor, Cloud Hypervisor uses the API power-button, and Firecracker syncs over SSH before stopping the VMM. `kill` or `Ctrl-A X` can terminate the VMM abruptly; with `--keep-disk`, an unclean ext4 can lose the Debian cloud image's SSH host keys and break the next `sshd` start.

**cloud-init changes ignored**: the instance-id is derived from the user-data hash. Restart after editing user-data, or add `--recreate-seed` to force a new seed.
