# Cloud images

Omarchy Cloud Images are generic, UEFI-only GPT disk images for headless cloud VMs on `x86_64` and `aarch64`. Each image boots into Arch Linux + Omarchy Cloud backed by `vkms`, provisions itself on first boot with `cloud-init`, expands its root volume via `growpart`, and exposes a remote Hyprland desktop over SSH via `gliff`.

Images carry no default password, no pre-baked human users (root is locked), no SSH host keys, and no machine ID.

> **Firmware & Secure Boot:** UEFI-only GPT (`BOOTX64.EFI` / `BOOTAA64.EFI` + `systemd-boot`). Legacy BIOS providers and UEFI Secure Boot / Trusted Launch are unsupported.

## What the image contains

- **Boot & storage**: 1 MiB-aligned GPT disk with a 512 MiB FAT32 ESP and `ext4` (default) or `btrfs` root. Kernels (`linux-lts` on `x86_64`, `linux-omarchy` on `aarch64`) are verified upfront for `nvme`, `ena`, `gve`, `virtio_blk`, `virtio_net`, `virtio_scsi`, `hv_vmbus`, `hv_storvsc`, `hv_netvsc`, `vkms`, and the root filesystem.
- **First-boot provisioning**: `cloud-init` (`NoCloud`, `ConfigDrive`, `Ec2`, `GCE`, `Azure`, `Hetzner`, `OpenStack`, `None`) + `dhcpcd`, locked `omarchy` default user (passwordless sudo, SSH key auth), fresh `ed25519` + `rsa` SSH host keys (`sshdgenkeys.service` masked), `growpart`/`resizefs`, ACPI `HandlePowerKey=poweroff`, primary-NIC-only DHCP fallback (`omarchy-cloud-network-fallback`), and deferred `pacman` keyring init before `cloud-config`/`cloud-final`.
- **Headless Omarchy Cloud**: `seatd.service`, `sshd.service` (`UsePAM yes`, `/etc/security/pam_env.conf` exposing `OMARCHY_PATH` + `PATH` for non-interactive SSH), `tailscaled.service`, and `docker.socket`. `/etc/udev/rules.d/70-omarchy-vkms.rules` pins `AQ_DRM_DEVICES` to `/dev/dri/vkms` so Hyprland ignores `simpledrm` (`Unknown-1`). `/etc/skel` pre-seeds `Virtual-1` (`1920x1080@60`, `scale = 1`, `GDK_SCALE = 1`, also guarded across `omarchy-settings` upgrades by `omarchy-cloud-boot-guard`), fallback Tokyo Night `foot.ini`, and an unlocked passwordless GNOME keyring. `omarchy-cloud-setup.service` idempotently provisions both `omarchy` and custom cloud-init usernames with DRM/seat groups (`seat`, `video`, `render`), shell/Cloud configs, real headless `omarchy-theme-set`, keyring, linger, and `user@<uid>.service`.
- **Lean Omarchy Cloud packages**: `builder/cloud.packages` ships the stock Omarchy CLI & ergonomics (`fastfetch`, `inxi`, `tldr`, `plocate`, `omarchy-nvim`, `tree-sitter-cli`, `imagemagick`, `yay`, `herdr`, `ufw`, `ufw-docker`, `disktree-bin`), browser (`google-chrome` on `x86_64`, `chromium` on `aarch64`), stock fonts (`noto-fonts-cjk-vf`, `maplemono-nf-cn-basic`, `terminus-font`, `ttf-jetbrains-mono-nerd-basic`), headless Wayland runtime (`omarchy-tiny-background`, `omarchy-tiny-launcher`, `omarchy-tiny-status`, `omarchy-hyprland-titlebars`, `gnome-keyring`, `libsecret`, `xdg-desktop-portal-hyprland`, `xdg-desktop-portal-gtk`, `qt6-wayland`, `qt6-imageformats`, `hyprland-guiutils`, `hyprland-preview-share-picker`, `hyprpicker`), and dev runtimes (`cmake`, `nodejs`, `ruby`, `uv`, `libyaml`, `libvips`, `mariadb-libs`, `postgresql-libs`, `playwright-cli`, `pi-coding-agent`, Docker), while omitting physical-hardware and heavy desktop/office packages (`linux-firmware`, Bluetooth, CUPS, LibreOffice, Obsidian, `fcitx5*`, standalone GUI apps) and disabling desktop-only services at build time.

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

## Publishing

### AWS EC2

```bash
./bin/omarchy-cloud-publish-aws \
  --region us-east-2 \
  --s3-bucket my-omarchy-imports \
  --copy-regions eu-north-1,eu-central-1 \
  release/omarchy-cloud-<ver>-x86_64.raw
```

Uploads to S3 under a unique per-run key, imports the snapshot via `ec2 import-snapshot` (requires the AWS `vmimport` IAM service role in the target account), registers a UEFI/ENA/IMDSv2 AMI, optionally copies to additional Regions, and removes the staged S3 object (including its exact object version in versioned buckets) on exit. If `register-image` fails, the orphaned snapshot is deleted; once an AMI is registered, its backing snapshot is retained and any later copy/promotion failure lists already-created AMIs for manual recovery. Add `--public` for public launch permission or `--encrypted` for encrypted private AMIs.

### Google Compute Engine (GCP)

```bash
./bin/omarchy-cloud-publish-gcp \
  --bucket my-omarchy-images \
  --project my-gcp-project \
  --delete-gcs-object \
  release/omarchy-cloud-<ver>-x86_64-gcp.tar.gz
```

Uploads with `--if-generation-match=0 --print-created-message`, registers a Compute Engine image with `UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE` (using channel-scoped default families: `omarchy-cloud-<arch>` for `stable`, `omarchy-cloud-<channel>-<arch>` for `rc`/`edge`), and removes the exact created GCS generation on exit when `--delete-gcs-object` is set. Because the image does not ship the Google guest agent, provision SSH keys on GCE via cloud-init `user-data` or `omarchy:`/`cloudinit:` metadata SSH keys.

### Azure Gen 2 & UEFI qcow2 clouds

Upload `<stem>.vhd` to a Page Blob and create an Azure Gallery Image (`--hyper-v-generation V2`, `--security-type Standard`). For OpenStack/OVH/Proxmox/Hetzner ARM64, import `<stem>.qcow2` or `<stem>.raw.zst` with UEFI firmware (`OVMF`, Secure Boot disabled).

## Connecting with gliff

```bash
ssh omarchy@<host> 'cloud-init status --wait && systemctl --user is-active omarchy-cloud-headless.service'
gliff omarchy@<host>
```

## Sealing a Layer-2 golden image

Before snapshotting a customized VM into a reusable image, close other interactive shells, clear all per-instance state, and scrub known credential stores. `omarchy-cloud-seal` overwrites scrubbed credential files with zeros before unlinking, drops privileges per user via `setpriv` when scrubbing homes on live systems (failing closed before mutating SSH access if any credential directory cannot be inspected or remains behind), and on a live system or mounted `--root` trims (or zero-fills) freed disk blocks on `/` and `/boot` before reporting success (failing closed if freed blocks cannot be cleared). Note that `fstrim` depends on underlying storage discard semantics and may not guarantee zero-readback on all CoW or cloud block backends — for public distribution, prefer fresh Layer-1 builds over sealing VMs that held sensitive secrets. When targeting an unmounted `--root` directory, only file-level zero-shredding and state cleanup run. To remove a temporary build user cleanly (without tripping the `SUDO_USER` self-removal guard or rewriting `.bash_history` on logout), seal via an independent root systemd unit; or pass `--keep-users` with `unset HISTFILE` to acknowledge sealing with retained users:

```bash
# Option A: remove temporary build user and power off cleanly
sudo systemd-run --collect --unit=omarchy-seal /bin/sh -c 'omarchy-cloud-seal --remove-user <build-user> && poweroff'

# Option B: seal while keeping existing human users (single root shell, since seal removes cloud-init sudoers)
unset HISTFILE && sudo sh -c 'omarchy-cloud-seal --keep-users && poweroff'
```

## Verification suite

```bash
# Static checks, ShellCheck, udevadm verify, fake-root & mocked publisher tests (no root/KVM needed)
./test/unit/cloud-static-test.sh

# Full static + image inspection + QEMU UEFI NoCloud boot verification
./test/cloud/run-all.sh --image release/omarchy-cloud-<ver>-x86_64.raw --boot
```
