# Cloud images

Omarchy Cloud Images are generic, UEFI-only GPT disk images for headless cloud VMs on `x86_64` and `aarch64`. Each image boots into Arch Linux + Omarchy Cloud backed by `vkms`, provisions itself on first boot with `cloud-init`, expands its root volume via `growpart`, and exposes a remote Hyprland desktop over SSH via `gliff`.

Images carry no default password, no pre-baked human users (root is locked), no SSH host keys, and no machine ID.

> **Firmware & Secure Boot:** UEFI-only GPT (`BOOTX64.EFI` / `BOOTAA64.EFI` + `systemd-boot`). Legacy BIOS providers and UEFI Secure Boot / Trusted Launch are unsupported.

## What the image contains

- **Boot & storage**: 1 MiB-aligned GPT disk with a 512 MiB FAT32 ESP (`systemd-boot` with `timeout 0`) and `ext4` (default) or `btrfs` root. Kernels (`linux-lts` on `x86_64`, `linux-omarchy` on `aarch64`) are verified upfront for `nvme`, `ena`, `gve`, `virtio_blk`, `virtio_net`, `virtio_scsi`, `hv_vmbus`, `hv_storvsc`, `hv_netvsc`, `vkms`, `virtiofs`, `vmw_vsock_virtio_transport`, and the root filesystem.
- **First-boot provisioning**: `cloud-init` (`NoCloud`, `ConfigDrive`, `Ec2`, `GCE`, `Azure`, `Hetzner`, `OpenStack`, `None`) + `dhcpcd`, locked `omarchy` default user (passwordless sudo, SSH key auth), fresh `ed25519` + `rsa` SSH host keys (`sshdgenkeys.service` masked), `growpart`/`resizefs`, ACPI `HandlePowerKey=poweroff`, fallback `systemd-networkd` DHCP profile (`20-omarchy-cloud-dhcp.network`, yielding to `10-cloud-init-*.network`), and deferred `pacman` keyring init before `cloud-final` (running in parallel with `cloud-config` and `omarchy-cloud-setup` so SSH and headless Hyprland start immediately). Avoid `package_upgrade: true` in cloud-init user-data (cloud-init runs raw `pacman -Syu`, which conflicts with Omarchy's update guard; use `omarchy-update` instead, which requires at least 10 GiB free on `/` so enlarge the VM volume first when booting the default 12 GiB disk).
- **Headless Omarchy Cloud**: `seatd.service`, `sshd.service` (`UsePAM yes`, `/etc/security/pam_env.conf` exposing `OMARCHY_PATH` + `PATH` for non-interactive SSH), `tailscaled.service`, and `docker.socket`. `/etc/udev/rules.d/70-omarchy-vkms.rules` pins `AQ_DRM_DEVICES` to `/dev/dri/vkms` so Hyprland ignores `simpledrm` (`Unknown-1`). `/etc/skel` pre-seeds `Virtual-1` (`1920x1080@60`, `scale = 1`, `GDK_SCALE = 1`, also guarded across `omarchy-settings` upgrades by `omarchy-cloud-boot-guard`), fallback Tokyo Night `foot.ini`, and an unlocked passwordless GNOME keyring. `omarchy-cloud-setup.service` idempotently provisions human cloud-init users with DRM/seat groups (`seat`, `video`, `render`), shell/Cloud configs, real headless `omarchy-theme-set`, and keyring, and arms linger + `omarchy-cloud-headless.service` for a single primary graphical owner (`omarchy`, or the lowest-UID custom user) so multiple users never compete for `vkms`/`seatd`. Sessions boot in lean **Tiny** mode by default (~400 MiB RAM) and ship `quickshell` so images with the Cloud-aware `omarchy` runtime (`cloud.lua`) can switch live to **Full Omarchy** with `omarchy system tiny off` (or `~/.local/state/omarchy/cloud-full`); older runtimes without `cloud.lua` remain in Tiny mode.
- **Lean Omarchy Cloud packages**: `builder/cloud.packages` ships the stock Omarchy CLI & ergonomics (`fastfetch`, `inxi`, `tldr`, `plocate`, `omarchy-nvim`, `tree-sitter-cli`, `imagemagick`, `yay`, `herdr`, `ufw`, `ufw-docker`, `disktree-bin`), browser (`google-chrome` on `x86_64`, `chromium` on `aarch64`), stock fonts (`noto-fonts-cjk-vf`, `maplemono-nf-cn-basic`, `terminus-font`, `ttf-jetbrains-mono-nerd-basic`), headless Wayland runtime (`quickshell`, `omarchy-tiny-background`, `omarchy-tiny-launcher`, `omarchy-tiny-status`, `omarchy-hyprland-titlebars`, `gnome-keyring`, `libsecret`, `xdg-desktop-portal-hyprland`, `xdg-desktop-portal-gtk`, `qt6-wayland`, `qt6-imageformats`, `hyprland-guiutils`, `hyprland-preview-share-picker`, `hyprpicker`), and dev runtimes (`cmake`, `nodejs`, `ruby`, `uv`, `libyaml`, `libvips`, `mariadb-libs`, `postgresql-libs`, `playwright-cli`, `pi-coding-agent`, Docker), while omitting physical-hardware and heavy desktop/office packages (`linux-firmware`, Bluetooth, CUPS, LibreOffice, Obsidian, `fcitx5*`, standalone GUI apps) and disabling desktop-only services at build time.

## Building

```bash
# Edge x86_64 image (default 12G ext4)
./bin/omarchy-cloud-make --edge

# Edge ARM64 image (requires native ARM64 or qemu-user-static/binfmt_misc)
./bin/omarchy-cloud-make --edge --arch aarch64

# Print resolved build plan without running Docker
./bin/omarchy-cloud-make --dry-run --edge
```

Emits `release/omarchy-cloud-<ver>-<arch>.raw`, `.sha256`, and `.buildinfo`.

## Exporting formats

```bash
./bin/omarchy-cloud-export --formats all release/omarchy-cloud-<ver>-x86_64.raw
```

| Format | Output | Target clouds |
|---|---|---|
| `qcow2` | `<stem>.qcow2` | OpenStack, OVH, Proxmox OVMF, Hetzner ARM64 |
| `raw.zst` | `<stem>.raw.zst` | Hetzner ARM64, archive / custom UEFI upload |
| `gcp` | `<stem>-gcp.tar.gz` | Google Compute Engine (1 GiB-aligned oldgnu sparse `disk.raw`) |
| `vhd` | `<stem>.vhd` | Microsoft Azure Gen 2 (1 MiB-aligned fixed VHD) |

Pass `--sign` to sign emitted artifacts with `bin/omarchy-iso-sign`.

## Importing into clouds & hypervisors

- **OpenStack, OVH, Proxmox OVMF, Hetzner ARM64, QEMU/KVM**: import `<stem>.qcow2`, or decompress `<stem>.raw.zst` (`zstd -d`) to `<stem>.raw` first, and boot with UEFI firmware (`OVMF` / `AAVMF`, Secure Boot disabled).
- **AWS EC2**: upload `<stem>.raw` to S3, import as a snapshot, and register an AMI with `--architecture x86_64` (or `arm64`), `--virtualization-type hvm`, `--root-device-name /dev/xvda` mapped to the imported EBS snapshot, `--boot-mode uefi`, `--ena-support`, and `--imds-support v2.0`.
- **Google Compute Engine**: upload `<stem>-gcp.tar.gz` to GCS and create an image with `--architecture=X86_64` (or `ARM64`) and `--guest-os-features=UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE`. Because the image does not ship the Google guest agent, provision SSH keys on GCE via cloud-init `user-data` or `omarchy:`/`cloudinit:` metadata SSH keys.
- **Azure Gen 2**: upload `<stem>.vhd` to a Page Blob, create an Azure Compute Gallery image definition (`az sig image-definition create --hyper-v-generation V2 --architecture x64` or `Arm64`), import the blob as an image version (`az sig image-version create --os-vhd-uri ... --os-vhd-storage-account ...`), and launch VMs with `--security-type Standard`.

## Connecting with gliff

```bash
ssh omarchy@<host> 'cloud-init status --wait && systemctl --user is-active omarchy-cloud-headless.service'
gliff omarchy@<host>
```

## Verification suite

```bash
# Static checks, ShellCheck, udevadm verify, fake-root & export tests (no root/KVM needed)
./test/unit/cloud-static-test.sh

# Full static + image inspection + QEMU UEFI NoCloud boot verification
./test/cloud/run-all.sh --image release/omarchy-cloud-<ver>-x86_64.raw --boot
```
