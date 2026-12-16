# Cloud images

Omarchy Tiny Cloud Images are generic, UEFI-only GPT disk images built for headless cloud VMs on `x86_64` and `aarch64`. Each image boots directly into a minimal Arch Linux + Omarchy Tiny environment backed by `vkms`, configures itself on first boot with `cloud-init`, expands its root volume automatically with `growpart`, and exposes a remote Hyprland desktop over SSH via `gliff`.

Unlike the [testing VM images](vm-images.md), cloud images carry no default password, no pre-baked human users (root is explicitly locked), no SSH host keys, no machine ID, and no full desktop bloat. Every instance becomes a fresh machine on first boot using your cloud provider's metadata service or a `NoCloud` seed ISO.

> **Firmware & Secure Boot requirements**
>
> - **UEFI-only (no legacy BIOS boot)**: Images use GPT with an EFI System Partition (`BOOTX64.EFI` / `BOOTAA64.EFI`) and `systemd-boot`. Legacy BIOS-only providers (such as DigitalOcean Droplets and Hetzner x86 CX/CPX instances) are **not supported**.
> - **Secure Boot is unsupported**: The EFI bootloader, kernel, and initramfs are unsigned. Disable UEFI Secure Boot / Trusted Launch on every provider (details per provider below).

## What the image contains

- **Partitioning and boot**: 1 MiB-aligned GPT disk with a 512 MiB FAT32 EFI System Partition (`BOOTX64.EFI` / `BOOTAA64.EFI` fallback plus `systemd-boot`) and an unencrypted `ext4` (default) or `btrfs` root partition.
- **Kernel and cloud drivers**: `linux-lts` on `x86_64` and `linux-omarchy` on `aarch64`. The builder enforces a fatal required-driver check guaranteeing `nvme`, `ena`, `gve`, `virtio_blk`, `virtio_net`, `virtio_scsi`, `hv_vmbus`, `hv_storvsc`, `hv_netvsc`, `vkms`, and the root filesystem are either compiled into the kernel or present in the initramfs.
- **First-boot provisioning**: `cloud-init` configured with a single-line `datasource_list` (`NoCloud`, `ConfigDrive`, `Ec2`, `GCE`, `Azure`, `Hetzner`, `OpenStack`, `None`) plus `dhcpcd`. Creates the locked `omarchy` user (passwordless sudo, SSH key auth only, in `wheel,seat,video,render,input,docker`) unless overridden in `user-data`, generates fresh `ed25519` + `rsa` SSH host keys (`sshdgenkeys.service` masked), grows the root partition to fill the attached volume, and initializes the deferred `pacman` keyring on first boot via `omarchy-provision-hardware.service` (ordered before `cloud-config.service` and `cloud-final.service` so `packages:` in `user-data` never races keyring creation).
- **Cloud power management & networking**: `/etc/systemd/logind.conf.d/90-omarchy-cloud.conf` sets `HandlePowerKey=poweroff` so cloud provider stop/reboot ACPI signals shut the guest down cleanly. `omarchy-cloud-network-fallback.service` generates a primary-NIC-only DHCP fallback in `/run/systemd/network/` only when `cloud-init-local` did not render `10-cloud-init-*.network` files, avoiding unintended routes/DNS on secondary NICs.
- **Headless Omarchy Tiny**: `seatd.service`, `sshd.service` (with `UsePAM yes` and `/etc/security/pam_env.conf` setting `OMARCHY_PATH` + `PATH` for non-interactive SSH), `tailscaled.service`, and `docker.socket` are enabled. A udev rule (`/etc/udev/rules.d/70-omarchy-vkms.rules`) exposes `/dev/dri/vkms` and pins `AQ_DRM_DEVICES` to `vkms` so Hyprland never picks up UEFI `simpledrm` (`Unknown-1`). `/etc/skel` pre-seeds `Virtual-1` (`1920x1080@60`, `scale = 1`, `GDK_SCALE = 1`, also preserved across `omarchy-settings` upgrades by `omarchy-cloud-boot-guard`), fallback Tokyo Night `foot.ini`, and an unlocked passwordless GNOME keyring, while `omarchy-cloud-tiny-setup.service` idempotently enrolls both the default `omarchy` user and any custom cloud-init username with DRM/seat groups, shell & Tiny configs, real headless `omarchy-theme-set`, keyring, systemd user lingering, and `user@<uid>.service`.
- **Full Omarchy Tiny package set**: `builder/cloud-tiny.packages` includes the stock Omarchy Tiny CLI & ergonomics (`fastfetch`, `inxi`, `tldr`, `plocate`, `omarchy-nvim`, `tree-sitter-cli`, `imagemagick`, `yay`, `herdr`, `ufw`, `ufw-docker`, `disktree-bin`, etc.), browser (`google-chrome` on `x86_64`, `chromium` on `aarch64`), stock Omarchy fonts (`noto-fonts-cjk-vf`, `maplemono-nf-cn-basic`, `terminus-font`, `ttf-jetbrains-mono-nerd-basic`), Tiny/Wayland runtime (`omarchy-tiny-background`, `omarchy-tiny-launcher`, `omarchy-tiny-status`, `omarchy-hyprland-titlebars`, `gnome-keyring`, `libsecret`, `xdg-desktop-portal-hyprland`, `xdg-desktop-portal-gtk`, `qt6-wayland`, `qt6-imageformats`, `hyprland-guiutils`, `hyprland-preview-share-picker`, `hyprpicker`), and developer runtimes (`cmake`, `nodejs`, `ruby`, `uv`, `libyaml`, `libvips`, `mariadb-libs`, `postgresql-libs`, `playwright-cli`, `pi-coding-agent`, Docker) across both `x86_64` and `aarch64`, while excluding physical-hardware and heavy desktop-app bloat (`linux-firmware`, Bluetooth, CUPS, audio daemons, LibreOffice, Obsidian, fcitx5, Quickshell, etc.).

## Connecting with gliff

Launch an instance from a published image with your SSH public key (and optional `cloud-init` `user-data` to create a custom user, join Tailscale, or install extra tools). Once SSH is reachable:

```bash
# Optional: wait until cloud-init and first-boot headless setup finish
ssh omarchy@<host> 'cloud-init status --wait && systemctl --user is-active omarchy-tiny-headless.service'

# Open the remote Omarchy Tiny desktop over SSH
gliff omarchy@<host>
```

Useful `gliff` options:

- `gliff --headless omarchy@<host>`: create a private headless output sized and scaled to your local window.
- `gliff --video cpu omarchy@<host>`: force OpenH264 software encoding when no GPU encoder is available.
- `gliff --release-hotkey shift+escape omarchy@<host>`: release captured keyboard shortcuts back to your local compositor.

Because `gliff` tunnels everything over SSH (and pairs cleanly with Tailscale), instances never need public VNC, RDP, or web ports exposed to the internet.

## Building a cloud image

Run `./bin/omarchy-cloud-make` from the repository root. Like `bin/omarchy-iso-make`, it builds inside pinned Arch Linux (`x86_64`) and Arch Linux ARM (`aarch64`) containers and writes outputs into `release/` by default.

Prerequisites:

- **Channel availability**: The builder validates upfront that every package in `builder/cloud-tiny.packages` exists in the selected channel and architecture repository. Until cloud-specific packages (such as `gliff` and `omarchy-tiny-background`) are promoted to `stable`, build from `--edge` or `--local-source`.
- **ARM64 builds (`--arch aarch64`)**: Require either a native ARM64 host or Docker configured with `qemu-user-static` / `binfmt_misc` cross-architecture execution. `bin/omarchy-cloud-make` runs a preflight container check and fails early if ARM64 execution is unavailable.

```bash
# Edge x86_64 image (12G ext4, linux-lts)
./bin/omarchy-cloud-make --edge

# Stable x86_64 image (once cloud packages are promoted to stable)
./bin/omarchy-cloud-make

# ARM64 (AWS Graviton, GCP Tau T2A/C4A, Hetzner CAX, Azure Ampere)
./bin/omarchy-cloud-make --arch aarch64 --edge

# Explicit version, disk size, and btrfs root
./bin/omarchy-cloud-make --edge --version 4.6.0-edge --disk-size 16G --fs btrfs

# Local Omarchy + omarchy-pkgs checkouts
./bin/omarchy-cloud-make --local-source ../omarchy ../omarchy-pkgs

# Validate arguments and inspect the resolved build plan without running Docker
./bin/omarchy-cloud-make --dry-run --arch aarch64 --edge
```

Each build writes three files to `--output-dir` (default `release/`):

| File | Purpose |
| --- | --- |
| `omarchy-tiny-cloud-<ver>-<arch>.raw` | Sparse, 1 MiB-aligned UEFI GPT raw disk image |
| `omarchy-tiny-cloud-<ver>-<arch>.raw.sha256` | Standalone SHA-256 checksum (`sha256sum -c`) |
| `omarchy-tiny-cloud-<ver>-<arch>.raw.buildinfo` | Build provenance metadata (`commit`, `channel`, `ref`, `arch`, `version`, `kernel`, `kernel_version`, `filesystem`, `disk_size`, `source_date_epoch`, `sha256`, and mirror `db` hashes) |

### Rebuilding from `.buildinfo` provenance

Every build clamps file mtimes to `SOURCE_DATE_EPOCH`, derives deterministic GPT/filesystem UUIDs and ext4 `hash_seed`, and records build parameters, local source revisions (when `--local-source` is used), and repository database digests in `.buildinfo`. Note that live mirror channels are not historically pinned and `ext4` is populated online through a live mount (recording filesystem ctime/crtime), so rebuilding from `.buildinfo` is **provenance-guided**, not a guarantee of byte-identical image hashes across runs:

```bash
buildinfo=release/omarchy-tiny-cloud-4.6.0-edge-x86_64.raw.buildinfo
channel=$(awk -F= '$1=="channel"{print $2}' "$buildinfo")
channel_flag=(); [[ $channel == edge ]] && channel_flag=(--edge); [[ $channel == rc ]] && channel_flag=(--rc)

git checkout "$(awk -F= '$1=="commit"{print $2}' "$buildinfo")"
SOURCE_DATE_EPOCH="$(awk -F= '$1=="source_date_epoch"{print $2}' "$buildinfo")" \
  TZ=UTC LC_ALL=C.UTF-8 ./bin/omarchy-cloud-make \
  "${channel_flag[@]}" \
  --arch "$(awk -F= '$1=="arch"{print $2}' "$buildinfo")" \
  --version "$(awk -F= '$1=="version"{print $2}' "$buildinfo")" \
  --kernel "$(awk -F= '$1=="kernel"{print $2}' "$buildinfo")" \
  --fs "$(awk -F= '$1=="filesystem"{print $2}' "$buildinfo")" \
  --disk-size "$(awk -F= '$1=="disk_size"{print $2}' "$buildinfo")" \
  --output-dir release/rebuild \
  --no-cache
```

## Exporting multi-cloud formats

`bin/omarchy-cloud-export` verifies the source `.raw` image against `.buildinfo`, converts it into cloud-native formats (staging temporary padding under `--output-dir` rather than `/tmp`), writes `.sha256` sidecars alongside every artifact, optionally signs them with `bin/omarchy-iso-sign` (`.sig`), and emits a JSON manifest (`<stem>.manifest.json`).

```bash
# Export all formats with GPG detached signatures
./bin/omarchy-cloud-export \
  --formats qcow2,raw.zst,gcp,vhd \
  --output-dir release/exports \
  --sign \
  release/omarchy-tiny-cloud-4.6.0-x86_64.raw

# Preview planned commands and manifest JSON without writing files
./bin/omarchy-cloud-export --dry-run --formats all release/omarchy-tiny-cloud-4.6.0-x86_64.raw
```

| Format | Output filename | Target UEFI clouds | Conversion details |
| --- | --- | --- | --- |
| `qcow2` | `<stem>.qcow2` | OpenStack, OVH, Proxmox OVMF, Hetzner ARM64 | Compressed QCOW2 (`compat=1.1,cluster_size=65536`) via `qemu-img convert` |
| `raw.zst` | `<stem>.raw.zst` | Hetzner ARM64 / archive / custom UEFI upload | Multi-threaded Zstandard (`zstd -T0`, default level 15; `--fast` for level 3) |
| `gcp` | `<stem>-gcp.tar.gz` | Google Cloud Compute Engine | GNU `oldgnu` sparse tarball (`tar --format=oldgnu --owner=0 --group=0 --numeric-owner -Sczf`) containing a 1 GiB-aligned `disk.raw` with verified backup GPT |
| `vhd` | `<stem>.vhd` | Microsoft Azure (Generation 2) | Fixed-size 1 MiB-aligned VHD (`qemu-img convert -f raw -O vpc -o subformat=fixed,force_size`), verified to match `(N * 1 MiB) + 512` bytes |

Verify any downloaded artifact before importing it into a cloud account:

```bash
sha256sum -c omarchy-tiny-cloud-4.6.0-x86_64.qcow2.sha256
gpg --verify omarchy-tiny-cloud-4.6.0-x86_64.qcow2.sig omarchy-tiny-cloud-4.6.0-x86_64.qcow2
```

## Publishing across clouds

### AWS EC2

`bin/omarchy-cloud-publish-aws` verifies the `.raw` image's `.buildinfo`/`.sha256` checksum and architecture, checks that the AMI name is not already taken in target Regions, uploads the disk into an EBS snapshot, and registers a Nitro-ready HVM AMI with `--boot-mode uefi` (without UEFI Secure Boot), `--ena-support`, `--imds-support v2.0`, and `--root-device-name /dev/sda1` (`gp3`).

By default it uses the **EBS Direct API** (`ebs:StartSnapshot` with an idempotent `ClientToken`, parallel sparse 512 KiB `ebs:PutSnapshotBlock` calls with per-block SHA-256 checksums, and `ebs:CompleteSnapshot`). It uses `boto3` when installed and automatically falls back to parallel AWS CLI v2 calls when `boto3` is absent. If EBS Direct APIs are unavailable, pass `--upload-method s3-import --s3-bucket <bucket>` to upload to a unique per-run S3 staging key and run `ec2 import-snapshot` (the staged S3 object is automatically cleaned up on exit unless `--keep-s3-object` is set).

```bash
# Preview the planned AWS publish commands without calling AWS
./bin/omarchy-cloud-publish-aws --dry-run \
  --region us-east-2 \
  release/omarchy-tiny-cloud-4.6.0-x86_64.raw

# Publish a private AMI in a single Region (x86_64 or aarch64 -> arm64)
./bin/omarchy-cloud-publish-aws \
  --profile my-aws-profile \
  --region us-east-2 \
  --output-json release/aws-ami-x86_64.json \
  release/omarchy-tiny-cloud-4.6.0-x86_64.raw

# Official release: replicate across Regions and opt in to public launch permissions
# (public promotion is deferred until primary and all copies are available)
./bin/omarchy-cloud-publish-aws \
  --region us-east-1 \
  --copy-regions us-east-2,us-west-2,eu-central-1,eu-west-1 \
  --public \
  --output-json release/aws-ami-aarch64.json \
  release/omarchy-tiny-cloud-4.6.0-aarch64.raw
```

Notes for AWS operators:

- **Tags**: The primary AMI and its backing snapshot are explicitly tagged with `Name`, `OmarchyVersion`, `OmarchyChannel`, `OmarchyArch`, and (when `.buildinfo` is present) `OmarchyCommit`. Cross-Region copies preserve the AMI tags via `--copy-image-tags`.
- **Single-Region AWS projects**: If your AWS project is restricted to a single selected Region (confirm under AWS Settings or `~/.aws/config`), omit `--copy-regions` and publish only in that Region.
- **Private vs public encryption**: AMIs are private unless `--public` is passed. `--encrypted` cannot be combined with `--public`. To share an encrypted private AMI with another AWS account, pass `--encrypted --kms-key-arn <customer-managed-key-arn>` (snapshots encrypted with the default `aws/ebs` key cannot be shared cross-account). `--kms-key-arn` cannot be combined with `--copy-regions` because KMS keys are Region-scoped.
- **Failure cleanup & recovery**: Unregistered snapshots and staged S3 objects are cleaned up automatically on failure, and `--output-json` writes a `"status": "failed"` recovery manifest if any resource was already created.
- **Launching an instance**: Choose a Nitro instance family (`c7i`/`m7i`/`t3` for `x86_64`, `c7g`/`m7g`/`t4g` for `arm64`), keep IMDSv2 enforced (`HttpTokens=required`), and do not enable UEFI Secure Boot.

### Google Cloud Compute Engine

First export the `gcp` tarball, then publish it with `bin/omarchy-cloud-publish-gcp`. The script verifies the `.sha256` sidecar and `.buildinfo` architecture, uploads the tarball to GCS, and creates a Compute Engine image with `--guest-os-features=UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE`, `--architecture=X86_64|ARM64`, and RFC 1035 image family `omarchy-tiny-x86-64` or `omarchy-tiny-arm64`.

```bash
# Export GCP tarball
./bin/omarchy-cloud-export --formats gcp release/omarchy-tiny-cloud-4.6.0-x86_64.raw

# Preview gcloud commands
./bin/omarchy-cloud-publish-gcp --dry-run \
  --bucket my-omarchy-images \
  --project my-gcp-project \
  release/omarchy-tiny-cloud-4.6.0-x86_64-gcp.tar.gz

# Upload to GCS and create the Compute Engine image (add --public to grant allAuthenticatedUsers)
./bin/omarchy-cloud-publish-gcp \
  --bucket my-omarchy-images \
  --project my-gcp-project \
  --delete-gcs-object \
  release/omarchy-tiny-cloud-4.6.0-x86_64-gcp.tar.gz
```

Launch a GCE instance from the latest image in the family. Because the image does not ship the Google guest agent / OS Login daemon and disables password login, **explicitly attach an SSH key for `omarchy`** (the configured `cloud-init` default user; the GCE datasource accepts keys for `omarchy` or `cloudinit` and ignores other usernames) and **disable Shielded VM Secure Boot** (`--no-shielded-secure-boot`):

```bash
gcloud compute instances create omarchy-dev \
  --zone=us-central1-a \
  --machine-type=c3-standard-4 \
  --image-project=my-gcp-project \
  --image-family=omarchy-tiny-x86-64 \
  --boot-disk-size=40GB \
  --no-shielded-secure-boot \
  --metadata=ssh-keys="omarchy:$(cat ~/.ssh/id_ed25519.pub)"
```

For ARM64 (`--image-family=omarchy-tiny-arm64`), use an ARM machine type such as `t2a-standard-4` or `c4a-standard-4` with the same `--no-shielded-secure-boot` and `omarchy:` SSH key metadata flags.

### OpenStack, OVH, Proxmox VE, and Hetzner Cloud (ARM64)

Export `--formats qcow2,raw.zst`:

```bash
./bin/omarchy-cloud-export --formats qcow2,raw.zst release/omarchy-tiny-cloud-4.6.0-x86_64.raw
```

- **OpenStack / OVH Public Cloud**:
  ```bash
  openstack image create "omarchy-tiny-cloud-4.6.0-x86_64" \
    --disk-format qcow2 \
    --container-format bare \
    --property hw_firmware_type=uefi \
    --property hw_disk_bus=scsi \
    --property hw_scsi_model=virtio-scsi \
    --property hw_vif_model=virtio \
    --file release/omarchy-tiny-cloud-4.6.0-x86_64.qcow2
  ```
  Leave `os_secure_boot` disabled (unsigned UEFI boot chain).
- **Proxmox VE**: Import `<stem>.qcow2` with `qm importdisk <vmid> <image>.qcow2 <storage>`, set BIOS to **OVMF (UEFI)** with an EFI disk and **pre-enrolled keys disabled** (Secure Boot off), attach a `cloudinit` drive, and convert the VM to a template.
- **Hetzner Cloud (ARM64 CAX only)**: Hetzner ARM64 (`--architecture arm`) boots UEFI; Hetzner x86 (CX/CPX) boots legacy BIOS and is not supported. Upload the `aarch64` `.raw.zst` via `hcloud-upload-image`:
  ```bash
  hcloud-upload-image upload \
    --image-path release/omarchy-tiny-cloud-4.6.0-aarch64.raw.zst \
    --compression zstd \
    --architecture arm \
    --description "omarchy-tiny-cloud-4.6.0-aarch64"
  ```

### Microsoft Azure (Generation 2, Standard security)

Export a fixed-size 1 MiB-aligned VHD (`--formats vhd`), upload it as a Page Blob, and register a **Generation 2 (UEFI)** image. Because the bootloader and kernel are unsigned, deploy VMs with **Standard security (`--security-type Standard`)** rather than Trusted Launch / Secure Boot.

```bash
./bin/omarchy-cloud-export --formats vhd release/omarchy-tiny-cloud-4.6.0-x86_64.raw

az storage blob upload \
  --account-name myomarchyimages \
  --container-name vhds \
  --type page \
  --name omarchy-tiny-cloud-4.6.0-x86_64.vhd \
  --file release/omarchy-tiny-cloud-4.6.0-x86_64.vhd

az image create \
  --resource-group omarchy-images \
  --name omarchy-tiny-cloud-4.6.0-x86_64 \
  --os-type Linux \
  --hyper-v-generation V2 \
  --source "https://myomarchyimages.blob.core.windows.net/vhds/omarchy-tiny-cloud-4.6.0-x86_64.vhd"

az vm create \
  --resource-group omarchy-images \
  --name omarchy-dev \
  --image omarchy-tiny-cloud-4.6.0-x86_64 \
  --size Standard_D4s_v5 \
  --security-type Standard \
  --admin-username omarchy \
  --ssh-key-values ~/.ssh/id_ed25519.pub
```

For multi-Region Azure distribution or **ARM64** (`--architecture Arm64`), create an Azure Compute Gallery image definition with `--hyper-v-generation V2` and `--features SecurityType=Standard`, then publish an image version from the uploaded VHD blob:

```bash
az sig create \
  --resource-group omarchy-images \
  --gallery-name omarchy_gallery

az sig image-definition create \
  --resource-group omarchy-images \
  --gallery-name omarchy_gallery \
  --gallery-image-definition omarchy-tiny-arm64 \
  --publisher Omarchy \
  --offer OmarchyTinyCloud \
  --sku arm64-gen2 \
  --os-type Linux \
  --os-state Generalized \
  --hyper-v-generation V2 \
  --architecture Arm64 \
  --features SecurityType=Standard

az sig image-version create \
  --resource-group omarchy-images \
  --gallery-name omarchy_gallery \
  --gallery-image-definition omarchy-tiny-arm64 \
  --gallery-image-version 4.6.0 \
  --os-vhd-storage-account /subscriptions/<sub-id>/resourceGroups/omarchy-images/providers/Microsoft.Storage/storageAccounts/myomarchyimages \
  --os-vhd-uri "https://myomarchyimages.blob.core.windows.net/vhds/omarchy-tiny-cloud-4.6.0-aarch64.vhd"
```

## Layer-1 vs Layer-2 image pattern

Keep `omarchy-iso` strictly generic by separating base OS images from organization-specific developer environments:

```mermaid
flowchart LR
  L1["Layer 1: Official Omarchy Tiny Cloud Image\n(omarchy-iso: UEFI, kernel, cloud-init, vkms, gliff, tailscale)"]
  L2A["Layer 2a: Boot-time cloud-init user-data\n(small teams, rapid iteration)"]
  L2B["Layer 2b: Baked team image\n(Packer / Image Builder -> private AMI/GCE image)"]
  VM["Developer VM\n(ssh / gliff over Tailscale)"]

  L1 --> L2A --> VM
  L1 --> L2B --> VM
```

### Layer 1: Official generic Omarchy Tiny image

Owned by `omacom/omarchy-iso`. Contains only the generic Arch Linux + Omarchy Tiny base, cloud drivers, `cloud-init`, `tailscale`, `vkms`, and `gliff`. It never embeds company domains, internal mirrors, private keys, or individual accounts.

### Layer 2: Custom team developer image

Owned by each organization in its own cloud account or project, built directly on top of a Layer-1 image:

- **Option A — Boot-time customization (`cloud-init` `user-data`)**: Launch directly from a Layer-1 AMI / GCP family / snapshot and pass a `user-data` script to install language toolchains, clone repositories, apply dotfiles, and join your Tailscale tailnet non-interactively (always pass `--auth-key` and `--timeout` so `tailscale up` never blocks `cloud-init status --wait`):
  ```yaml
  #cloud-config
  hostname: acme-dev-01
  packages:
    - ripgrep
    - jq
  runcmd:
    - [systemctl, enable, --now, tailscaled]
    - [tailscale, up, --auth-key=tskey-auth-REPLACE_ME, --ssh, --hostname=acme-dev-01, --timeout=60s]
  ```
- **Option B — Pre-baked golden image (Packer or EC2 Image Builder)**: Boot a temporary VM from Layer 1, provision heavy dependencies (Docker images, language runtimes, internal CA certificates, pre-warmed caches), and generalize the VM with `omarchy-cloud-seal` before powering off and snapshotting:
  ```bash
  # When keeping the default 'omarchy' account (strips authorized_keys, linger, host keys, history):
  sudo omarchy-cloud-seal
  sudo poweroff

  # To also delete a temporary build user, invoke from an independent root context
  # (not from an active SSH/sudo session owned by that user, which blocks userdel):
  omarchy-cloud-seal --remove-user packer-build
  poweroff
  ```
  `omarchy-cloud-seal` stops `tailscaled` and `systemd-random-seed`, disables lingering and terminates user sessions before deleting any `--remove-user`, runs `cloud-init clean --logs --seed --configs network`, removes MAC-specific `10-cloud-init-*.{network,netdev}` files and Azure `/var/lib/waagent/*` provisioning caches, strips `~/.ssh/authorized_keys` and shell histories, deletes SSH host keys, Tailscale node state, Tiny setup stamps, user linger files, random seeds, and `/etc/pacman.d/gnupg`, re-arms `/var/lib/omarchy/image/pacman-keyring` and `omarchy-provision-hardware.service`, and truncates `/etc/machine-id` to 0 bytes so every clone boots with fresh per-instance identities.
