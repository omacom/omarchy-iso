# Cloud images

Omarchy Tiny Cloud Images are generic, reproducible UEFI GPT disk images built for headless cloud VMs on `x86_64` and `aarch64`. Each image boots directly into a minimal Arch Linux + Omarchy Tiny environment backed by `vkms`, configures itself on first boot with `cloud-init`, expands its root volume automatically with `growpart`, and exposes a remote Hyprland desktop over SSH via `gliff`.

Unlike the [testing VM images](vm-images.md), cloud images carry no default password, no pre-baked human users, no SSH host keys, no machine ID, and no full desktop bloat. Every instance becomes a fresh machine on first boot using your cloud provider's metadata service or a `NoCloud` seed ISO.

## What the image contains

- **Partitioning and boot**: 1 MiB-aligned GPT disk with an EFI System Partition (`BOOTX64.EFI` / `BOOTAA64.EFI` fallback plus `systemd-boot`) and an unencrypted `ext4` (default) or `btrfs` root partition.
- **Kernel and cloud drivers**: `linux-lts` on `x86_64` and `linux-omarchy` on `aarch64`, with `nvme`, `ena`, `virtio_blk`, `virtio_net`, `virtio_scsi`, `vkms`, and root filesystem modules built into the initramfs.
- **First-boot provisioning**: `cloud-init` configured for `NoCloud`, `ConfigDrive`, `Ec2`, `GCE`, `Azure`, `Hetzner`, `OpenStack`, and `DigitalOcean`. Creates the `omarchy` user (passwordless sudo, SSH key auth only, in `wheel,seat,video,render,input,docker`) unless overridden in `user-data`, regenerates SSH host keys, grows the root partition to fill the attached volume, and initializes the deferred `pacman` keyring on first boot via `/var/lib/omarchy/image/target` (`profile=cloud`).
- **Headless Omarchy Tiny**: `seatd.service`, `sshd.service` (with `UsePAM yes` and `/etc/security/pam_env.conf` setting `OMARCHY_PATH` + `PATH` for non-interactive SSH), `tailscaled.service`, and `docker.socket` are enabled; `omarchy-cloud-tiny-setup.service` enables systemd user lingering so `omarchy-tiny-headless.service` (`/usr/bin/omarchy-tiny-headless`) brings up Hyprland on `vkms` (`Virtual-1` at `1920x1080@60`) ready for `gliff`.

## Connecting with gliff

Launch an instance from a published image with your SSH public key (and optional `cloud-init` `user-data` to join Tailscale or install extra tools). Once SSH is reachable:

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

Run `./bin/omarchy-cloud-make` from the repository root. Like `bin/omarchy-iso-make`, it builds inside pinned Arch Linux (`x86_64`) and Arch Linux ARM (`aarch64`) containers and writes outputs into `release/` by default:

```bash
# Stable x86_64 image (default: 12G ext4, linux-lts)
./bin/omarchy-cloud-make

# ARM64 (AWS Graviton, GCP Tau T2A, Hetzner CAX, Azure Ampere)
./bin/omarchy-cloud-make --arch aarch64

# Edge or release-candidate channels with explicit version and btrfs root
./bin/omarchy-cloud-make --edge --version 4.6.0-edge --disk-size 16G --fs btrfs

# Local Omarchy + omarchy-pkgs checkouts
./bin/omarchy-cloud-make --local-source ../omarchy ../omarchy-pkgs

# Validate arguments and inspect the resolved build plan without running Docker
./bin/omarchy-cloud-make --dry-run --arch aarch64
```

Each build writes three files to `--output-dir` (default `release/`):

| File | Purpose |
| --- | --- |
| `omarchy-tiny-cloud-<ver>-<arch>.raw` | Sparse, 1 MiB-aligned UEFI GPT raw disk image |
| `omarchy-tiny-cloud-<ver>-<arch>.raw.sha256` | Standalone SHA-256 checksum (`sha256sum -c`) |
| `omarchy-tiny-cloud-<ver>-<arch>.raw.buildinfo` | Reproducibility metadata (`commit`, `channel`, `arch`, `version`, `kernel`, `filesystem`, `disk_size`, `source_date_epoch`, `sha256`, and mirror `db` hashes) |

### Reproducing a build

```bash
buildinfo=release/omarchy-tiny-cloud-4.6.0-x86_64.raw.buildinfo
git checkout "$(awk -F= '$1=="commit"{print $2}' "$buildinfo")"
SOURCE_DATE_EPOCH="$(awk -F= '$1=="source_date_epoch"{print $2}' "$buildinfo")" \
  TZ=UTC LC_ALL=C.UTF-8 ./bin/omarchy-cloud-make \
  --arch "$(awk -F= '$1=="arch"{print $2}' "$buildinfo")" \
  --version "$(awk -F= '$1=="version"{print $2}' "$buildinfo")" \
  --no-cache
sha256sum -c release/omarchy-tiny-cloud-4.6.0-x86_64.raw.sha256
```

## Exporting multi-cloud formats

`bin/omarchy-cloud-export` converts a built `.raw` image into cloud-native formats, writes `.sha256` sidecars alongside every artifact, optionally signs them with `bin/omarchy-iso-sign` (`.sig`), and emits a JSON manifest (`<stem>.manifest.json`).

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

| Format | Output filename | Target clouds | Conversion details |
| --- | --- | --- | --- |
| `qcow2` | `<stem>.qcow2` | Hetzner, OVH, Proxmox, OpenStack, DigitalOcean | Compressed QCOW2 (`compat=1.1,cluster_size=65536`) via `qemu-img convert` |
| `raw.zst` | `<stem>.raw.zst` | Bare-metal / archive / custom upload | Multi-threaded Zstandard (`zstd -T0`, default level 15; `--fast` for level 3) |
| `gcp` | `<stem>-gcp.tar.gz` | Google Cloud Compute Engine | GNU `oldgnu` sparse tarball (`tar --format=oldgnu --owner=0 --group=0 --numeric-owner -Sczf`) containing a 1 GiB-aligned `disk.raw` |
| `vhd` | `<stem>.vhd` | Microsoft Azure | Fixed-size 1 MiB-aligned VHD (`qemu-img convert -f raw -O vpc -o subformat=fixed,force_size`), verified to match `(N * 1 MiB) + 512` bytes |

Verify any downloaded artifact before importing it into a cloud account:

```bash
sha256sum -c omarchy-tiny-cloud-4.6.0-x86_64.qcow2.sha256
gpg --verify omarchy-tiny-cloud-4.6.0-x86_64.qcow2.sig omarchy-tiny-cloud-4.6.0-x86_64.qcow2
```

## Publishing across clouds

### AWS EC2

`bin/omarchy-cloud-publish-aws` uploads a `.raw` image into an EBS snapshot and registers a Nitro-ready HVM AMI with `--boot-mode uefi`, `--ena-support`, `--imds-support v2.0`, and `--root-device-name /dev/sda1` (`gp3`).

By default it uses the **EBS Direct API** (`ebs:StartSnapshot`, parallel sparse 512 KiB `ebs:PutSnapshotBlock` calls with per-block SHA-256 checksums, and `ebs:CompleteSnapshot`). It uses `boto3` when installed and automatically falls back to parallel AWS CLI v2 calls when `boto3` is absent. If EBS Direct APIs are unavailable, pass `--upload-method s3-import --s3-bucket <bucket>` to upload via S3 and `ec2 import-snapshot`.

```bash
# Preview the exact AWS operations without calling AWS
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
./bin/omarchy-cloud-publish-aws \
  --region us-east-1 \
  --copy-regions us-east-2,us-west-2,eu-central-1,eu-west-1 \
  --public \
  release/omarchy-tiny-cloud-4.6.0-aarch64.raw
```

Notes for AWS operators:

- **Tags**: Every AMI and backing snapshot is tagged with `Name`, `OmarchyVersion`, `OmarchyChannel`, `OmarchyArch`, and (when `.buildinfo` is present) `OmarchyCommit`.
- **Single-Region AWS projects**: If your AWS project is restricted to a single selected Region (confirm under AWS Settings or `~/.aws/config`), omit `--copy-regions` and publish only in that Region.
- **Private vs public encryption**: AMIs are private unless `--public` is passed. `--encrypted` cannot be combined with `--public`. To share an encrypted private AMI with another AWS account, pass `--encrypted --kms-key-arn <customer-managed-key-arn>` (snapshots encrypted with the default `aws/ebs` key cannot be shared cross-account).
- **Launching an instance**: Choose a Nitro instance family (`c7i`/`m7i`/`t3` for `x86_64`, `c7g`/`m7g`/`t4g` for `arm64`) and keep IMDSv2 enforced (`HttpTokens=required`).

### Google Cloud Compute Engine

First export the `gcp` tarball, then publish it with `bin/omarchy-cloud-publish-gcp`. The script uploads the tarball to GCS and creates a Compute Engine image with `--guest-os-features=UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE`, `--architecture=X86_64|ARM64`, and RFC 1035 image family `omarchy-tiny-x86-64` or `omarchy-tiny-arm64`.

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
  release/omarchy-tiny-cloud-4.6.0-x86_64-gcp.tar.gz
```

Launch a GCE instance from the latest image in the family:

```bash
gcloud compute instances create omarchy-dev \
  --zone=us-central1-a \
  --machine-type=c3-standard-4 \
  --image-project=my-gcp-project \
  --image-family=omarchy-tiny-x86-64 \
  --boot-disk-size=40GB
```

For ARM64 (`--image-family=omarchy-tiny-arm64`), use an ARM machine type such as `t2a-standard-4` or `c4a-standard-4`.

### Hetzner Cloud, OVH, Proxmox, OpenStack, and DigitalOcean

Export `--formats qcow2` (or `raw.zst` for raw streaming):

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
- **Hetzner Cloud**: Upload `<stem>.raw.zst` (or `.qcow2`) via `hcloud-upload-image` (sets `architecture` to `x86` or `arm` and writes the image into a reusable Hetzner snapshot):
  ```bash
  hcloud-upload-image upload \
    --image-path release/omarchy-tiny-cloud-4.6.0-x86_64.raw.zst \
    --compression zstd \
    --architecture x86 \
    --description "omarchy-tiny-cloud-4.6.0-x86_64"
  ```
- **Proxmox VE**: Import `<stem>.qcow2` with `qm importdisk <vmid> <image>.qcow2 <storage>`, set BIOS to **OVMF (UEFI)** (add an EFI disk with pre-enrolled keys disabled), attach a `cloudinit` drive, and convert the VM to a template.
- **DigitalOcean**: Upload `<stem>.qcow2` under **Images -> Custom Images** and create Droplets from it with your SSH keys and `user-data`.

### Microsoft Azure

Export a fixed-size 1 MiB-aligned VHD (`--formats vhd`), upload it as a Page Blob, and register a **Generation 2 (UEFI)** image:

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
```

For multi-Region Azure distribution or ARM64 (`--architecture Arm64`), import the Page Blob into an Azure Compute Gallery (`az sig image-version create`) with `--hyper-v-generation V2`.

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

- **Option A — Boot-time customization (`cloud-init` `user-data`)**: Launch directly from a Layer-1 AMI / GCP family / snapshot and pass a `user-data` script to install language toolchains, clone repositories, apply dotfiles, and join your Tailscale tailnet:
  ```yaml
  #cloud-config
  hostname: acme-dev-01
  packages:
    - ripgrep
    - jq
  runcmd:
    - [systemctl, enable, --now, tailscaled]
    - [tailscale, up, --ssh, --hostname=acme-dev-01]
  ```
- **Option B — Pre-baked golden image (Packer or EC2 Image Builder)**: Boot a temporary VM from Layer 1, provision heavy dependencies (Docker images, language runtimes, internal CA certificates, pre-warmed caches), run `cloud-init clean --logs --seed` and remove `/etc/ssh/ssh_host_*` and `/etc/machine-id`, then snapshot the result as your team's private Layer-2 image. Developer VMs boot in seconds without re-running provisioning, while still inheriting upstream Omarchy Tiny security and kernel updates simply by re-baking against each new Layer-1 release.
