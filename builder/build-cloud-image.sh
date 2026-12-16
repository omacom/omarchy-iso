#!/bin/bash
# Build a clean, reproducible UEFI GPT Omarchy Tiny Cloud disk image (disk.raw)
# inside the pinned Arch Linux (x86_64) or Arch Linux ARM (aarch64) builder
# container. Invoked by bin/omarchy-cloud-make.

set -euo pipefail

export TZ=UTC LC_ALL=C.UTF-8

if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
  if [[ ! $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]]; then
    echo "ERROR: SOURCE_DATE_EPOCH must be a non-negative integer (got '$SOURCE_DATE_EPOCH')" >&2
    exit 1
  fi
else
  SOURCE_DATE_EPOCH=$(date -u +%s)
fi
export SOURCE_DATE_EPOCH

OMARCHY_ARCH="${OMARCHY_ARCH:-x86_64}"
OMARCHY_MIRROR="${OMARCHY_MIRROR:-stable}"
OMARCHY_CLOUD_REF="${OMARCHY_CLOUD_REF:-$OMARCHY_MIRROR}"
OMARCHY_CLOUD_VERSION="${OMARCHY_CLOUD_VERSION:-$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y.%m.%d)}"
OMARCHY_CLOUD_DISK_SIZE="${OMARCHY_CLOUD_DISK_SIZE:-12G}"
OMARCHY_CLOUD_DISK_SIZE_MIB="${OMARCHY_CLOUD_DISK_SIZE_MIB:-12288}"
OMARCHY_CLOUD_FS="${OMARCHY_CLOUD_FS:-ext4}"
OMARCHY_ISO_COMMIT="${OMARCHY_ISO_COMMIT:-unknown}"
HOST_UID="${HOST_UID:-}"
HOST_GID="${HOST_GID:-}"

if [[ -z ${OMARCHY_CLOUD_KERNEL:-} ]]; then
  if [[ $OMARCHY_ARCH == aarch64 ]]; then
    OMARCHY_CLOUD_KERNEL="linux-omarchy"
  else
    OMARCHY_CLOUD_KERNEL="linux-lts"
  fi
fi

case "$OMARCHY_ARCH" in
x86_64)
  online_pacman_conf="/configs/pacman-online-${OMARCHY_MIRROR}.conf"
  efi_fallback_name="BOOTX64.EFI"
  expected_pe_machine="8664"
  root_gpt_type="4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709"
  serial_consoles="console=ttyS0,115200n8"
  image_target_platform="x86"
  ;;
aarch64)
  online_pacman_conf="/configs/pacman-online-aarch64-${OMARCHY_MIRROR}.conf"
  efi_fallback_name="BOOTAA64.EFI"
  expected_pe_machine="aa64"
  root_gpt_type="B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
  # Include both PL011 (QEMU virt / Ampere) and 16550 UART (AWS Graviton).
  serial_consoles="console=ttyAMA0,115200n8 console=ttyS0,115200n8"
  image_target_platform="aarch64"
  ;;
*)
  echo "ERROR: unsupported OMARCHY_ARCH: $OMARCHY_ARCH" >&2
  exit 1
  ;;
esac

if [[ ! -f $online_pacman_conf ]]; then
  echo "ERROR: pacman config not found: $online_pacman_conf" >&2
  exit 1
fi

case "$OMARCHY_CLOUD_FS" in
ext4 | btrfs) ;;
*)
  echo "ERROR: unsupported OMARCHY_CLOUD_FS: $OMARCHY_CLOUD_FS" >&2
  exit 1
  ;;
esac

case "$OMARCHY_CLOUD_REF" in
edge | local)
  : "${OMARCHY_RUNTIME_PACKAGE:=omarchy-dev}"
  : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings-dev}"
  ;;
*)
  : "${OMARCHY_RUNTIME_PACKAGE:=omarchy}"
  : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings}"
  ;;
esac
export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE

# Match builder/build-iso.sh: pacman 7 uses Landlock sandboxing which fails on
# kernels without Landlock enabled.
if ! grep -qw landlock /sys/kernel/security/lsm 2>/dev/null; then
  echo "No Landlock in this kernel: pacman runs with --disable-sandbox in this container"
  printf '#!/bin/sh\nexec /usr/bin/pacman --disable-sandbox "$@"\n' >/usr/local/bin/pacman
  chmod +x /usr/local/bin/pacman
  hash -r
fi

channel_core_server() {
  local server
  server=$(awk '/^\[core\]$/ { getline server; print server; exit }' "$1")
  if [[ $server != "Server = https://"*"mirror.omarchy.org/"* ]]; then
    echo "ERROR: no Omarchy mirror for [core] in $1" >&2
    return 1
  fi
  printf '%s\n' "$server"
}

work=$(mktemp -d /tmp/omarchy-cloud-build.XXXXXX)
mount_root="$work/mnt"
raw_disk="$work/disk.raw"
esp_loop=""
root_loop=""

stop_image_gpg_agents() {
  [[ -d "$mount_root/etc/pacman.d/gnupg" ]] || return 0
  gpgconf --homedir "$mount_root/etc/pacman.d/gnupg" --kill all 2>/dev/null || true
  pkill -f "$mount_root/etc/pacman.d/gnupg" 2>/dev/null || true
}

cleanup() {
  local status=$?
  local unmount_failed=0
  set +e
  stop_image_gpg_agents
  if mountpoint -q "$mount_root/boot" 2>/dev/null; then
    if ! umount "$mount_root/boot"; then
      sleep 1
      if ! umount "$mount_root/boot"; then
        echo "WARNING: $mount_root/boot is still mounted; leaving $work in place" >&2
        unmount_failed=1
      fi
    fi
  fi
  if mountpoint -q "$mount_root" 2>/dev/null; then
    if ! umount -R "$mount_root"; then
      sleep 1
      if ! umount -R "$mount_root"; then
        echo "WARNING: $mount_root is still mounted; leaving $work in place" >&2
        unmount_failed=1
      fi
    fi
  fi
  if (( unmount_failed == 0 )); then
    if [[ -n $esp_loop ]]; then
      losetup -d "$esp_loop" || echo "WARNING: failed to detach loop device $esp_loop" >&2
    fi
    if [[ -n $root_loop ]]; then
      losetup -d "$root_loop" || echo "WARNING: failed to detach loop device $root_loop" >&2
    fi
    rm -rf --one-file-system "$work"
  else
    [[ -n $esp_loop ]] && echo "WARNING: retaining loop device $esp_loop" >&2
    [[ -n $root_loop ]] && echo "WARNING: retaining loop device $root_loop" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

# Prepare container pacman configuration and bootstrap build tooling.
pacman-key --init

local_build_packages=()
if [[ -d /omarchy-source && -d /omarchy-pkgs ]]; then
  local_build_packages+=(git sudo base-devel imagemagick)
fi

channel_pacman_conf="$online_pacman_conf"
effective_online_conf="$work/pacman-online.conf"
declare -A verified_bundle_hashes=()
verified_bundle_names=()

if [[ $OMARCHY_ARCH == aarch64 ]]; then
  if [[ -d /packages ]]; then
    if [[ ! -f /packages/SHA256SUMS ]]; then
      echo "ERROR: /packages bundle missing SHA256SUMS" >&2
      exit 1
    fi
    (cd /packages && sha256sum --check --strict --quiet SHA256SUMS)
    bundle_index="$work/packages-index"
    mkdir -p "$bundle_index"
    # Strictly parse /packages/SHA256SUMS once (valid 64-hex digest + bare filename,
    # ignoring comments/blank lines), reject any unlisted archive in /packages, and
    # reuse the verified map for both repo-add and .buildinfo provenance.
    while IFS= read -r line; do
      [[ -z $line || $line == \#* ]] && continue
      if [[ $line =~ ^([0-9a-fA-F]{64})[[:space:]][[:space:]\*]([^/]+)$ ]]; then
        sha="${BASH_REMATCH[1]}"
        fname="${BASH_REMATCH[2]}"
        verified_bundle_hashes["$fname"]="$sha"
        verified_bundle_names+=("$fname")
      else
        echo "ERROR: malformed line in /packages/SHA256SUMS: $line" >&2
        exit 1
      fi
    done </packages/SHA256SUMS
    shopt -s nullglob
    for archive in /packages/*.pkg.tar.*; do
      [[ $archive != *.sig ]] || continue
      arch_base="${archive##*/}"
      if [[ -z ${verified_bundle_hashes[$arch_base]:-} ]]; then
        echo "ERROR: unlisted package archive in /packages (absent from SHA256SUMS): $arch_base" >&2
        exit 1
      fi
    done
    shopt -u nullglob
    verified_bundle_pkgs=()
    for fname in "${verified_bundle_names[@]}"; do
      case "$fname" in
      *.pkg.tar.*)
        [[ $fname != *.sig ]] || continue
        [[ -f "/packages/$fname" ]] || { echo "ERROR: verified package missing: /packages/$fname" >&2; exit 1; }
        ln -s "/packages/$fname" "$bundle_index/$fname"
        verified_bundle_pkgs+=("$bundle_index/$fname")
        ;;
      esac
    done
    if (( ${#verified_bundle_pkgs[@]} == 0 )); then
      echo "ERROR: /packages/SHA256SUMS contains no package archives" >&2
      exit 1
    fi
    repo-add -q "$bundle_index/platform.db.tar.gz" "${verified_bundle_pkgs[@]}"
    sed "s|^Server = file:///packages$|Server = file://$bundle_index|" "$channel_pacman_conf" >"$effective_online_conf"
  else
    awk '/^\[platform\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' \
      "$channel_pacman_conf" >"$effective_online_conf"
  fi

  channel_core_server "$effective_online_conf" >/etc/pacman.d/mirrorlist
  sed -i -E 's/^#?ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 16/' /etc/pacman.conf
  pacman --noconfirm -Sy --needed archlinuxarm-keyring
  pacman-key --populate archlinuxarm
else
  cp "$channel_pacman_conf" "$effective_online_conf"
  channel_core_server "$effective_online_conf" >/etc/pacman.d/mirrorlist
  sed -i -E 's/^#?ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 16/' /etc/pacman.conf
  pacman --noconfirm -Sy --needed archlinux-keyring
  pacman-key --populate archlinux
fi

pacman --noconfirm -Su --needed \
  arch-install-scripts dosfstools e2fsprogs btrfs-progs util-linux parted gptfdisk jq curl \
  "${local_build_packages[@]}"

# Trust the Omarchy repository signing key inside the build container.
pacman-key --add /builder/omarchy.gpg
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571
pacman --config "$effective_online_conf" --noconfirm -Sy omarchy-keyring

# Build local Omarchy packages when --local-source is mounted.
local_repo_dir="$work/local-repo"
if [[ -d /omarchy-source && -d /omarchy-pkgs ]]; then
  boot_local=""
  if [[ -d /omarchy-pkgs/pkgbuilds/omarchy-boot-systemd ]]; then
    boot_local=" omarchy-boot-systemd"
  fi
  export OMARCHY_LOCAL_PACKAGES="${OMARCHY_LOCAL_PACKAGES:-$OMARCHY_SETTINGS_PACKAGE $OMARCHY_RUNTIME_PACKAGE$boot_local}"
  mkdir -p "$local_repo_dir"
  bash /builder/build-omarchy-packages.sh "$local_repo_dir"
  shopt -s nullglob
  local_archives=("$local_repo_dir"/*.pkg.tar.*)
  shopt -u nullglob
  repo_pkgs=()
  for archive in "${local_archives[@]}"; do
    [[ $archive == *.sig ]] && continue
    repo_pkgs+=("$archive")
  done
  if (( ${#repo_pkgs[@]} == 0 )); then
    echo "ERROR: build-omarchy-packages.sh produced no archives" >&2
    exit 1
  fi
  repo-add -q "$local_repo_dir/local-cloud.db.tar.gz" "${repo_pkgs[@]}"
  {
    awk '/^\[omarchy\]$/ {
      print "[local-cloud]"
      print "SigLevel = Optional TrustAll"
      print "Server = file://" repo
      print ""
    } { print }' repo="$local_repo_dir" "$effective_online_conf"
  } >"$work/pacman-online-local.conf"
  effective_online_conf="$work/pacman-online-local.conf"
fi

# Record repository DB digests before pacstrap for the .buildinfo sidecar.
record_repo_db_hashes() {
  local conf=$1 out=$2 repo="" server="" url="" sha=""
  : >"$out"
  while IFS= read -r line; do
    if [[ $line =~ ^\[([^]]+)\]$ ]]; then
      repo="${BASH_REMATCH[1]}"
      continue
    fi
    [[ $repo == options || $repo == local-cloud || $repo == platform || -z $repo ]] && continue
    if [[ $line =~ ^Server[[:space:]]*=[[:space:]]*(https://[^[:space:]]+) ]]; then
      server="${BASH_REMATCH[1]}"
      server="${server//\$repo/$repo}"
      server="${server//\$arch/$OMARCHY_ARCH}"
      url="${server}/${repo}.db"
      if curl -fsSL --retry 3 -o "$work/repo.db" "$url"; then
        sha=$(sha256sum "$work/repo.db" | awk '{print $1}')
        printf 'db %s %s\n' "$url" "$sha" >>"$out"
      fi
      repo=""
    fi
  done <"$conf"
}

db_hashes_file="$work/repo-dbs.txt"
record_repo_db_hashes "$effective_online_conf" "$db_hashes_file"
if (( ${#verified_bundle_names[@]} > 0 )); then
  for fname in "${verified_bundle_names[@]}"; do
    printf 'bundle %s %s\n' "$fname" "${verified_bundle_hashes[$fname]}" >>"$db_hashes_file"
  done
fi

# Deterministic UUIDs derived from SOURCE_DATE_EPOCH + arch + version + fs.
det_uuid() {
  uuidgen --sha1 --namespace @dns --name "omarchy-tiny-cloud:${SOURCE_DATE_EPOCH}:${OMARCHY_ARCH}:${OMARCHY_CLOUD_VERSION}:${OMARCHY_CLOUD_FS}:$1"
}

disk_guid=$(det_uuid "gpt-disk")
esp_partuuid=$(det_uuid "gpt-esp")
root_partuuid=$(det_uuid "gpt-root")
root_fs_uuid=$(det_uuid "fs-root")
esp_vol_id=$(det_uuid "fs-esp" | tr -d '-' | cut -c1-8 | tr '[:lower:]' '[:upper:]')

# Create 1 MiB-aligned sparse raw disk image with GPT:
#   p1: 512 MiB FAT32 EFI System Partition
#   p2: Remaining space for ext4/btrfs root (expanded on first boot by growpart)
disk_bytes=$((OMARCHY_CLOUD_DISK_SIZE_MIB * 1024 * 1024))
echo "Creating ${OMARCHY_CLOUD_DISK_SIZE} (${OMARCHY_CLOUD_DISK_SIZE_MIB} MiB) UEFI GPT disk image (${OMARCHY_CLOUD_FS})"
truncate -s "$disk_bytes" "$raw_disk"

sfdisk --quiet --label gpt "$raw_disk" <<SFDISK
label: gpt
label-id: $disk_guid
unit: sectors

start=2048, size=1048576, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=$esp_partuuid, name="OMARCHY-ESP"
start=1050624, type=$root_gpt_type, uuid=$root_partuuid, name="omarchy-root"
SFDISK

# Extract exact partition byte ranges from GPT and attach offset loop devices.
# Using offset/sizelimit loop devices avoids relying on udev/devtmpfs creating
# /dev/loopXpN partition nodes inside Docker containers. Docker's container /dev
# also omits pre-populated /dev/loopN nodes, so create them via mknod when absent.
ensure_loop_nodes() {
  local i
  for i in $(seq 0 31); do
    [[ -b "/dev/loop$i" ]] || mknod -m 0660 "/dev/loop$i" b 7 "$i" 2>/dev/null || true
  done
}
ensure_loop_nodes

part_json=$(sfdisk --json "$raw_disk")
sector_size=$(jq -r '.partitiontable.sectorsize // 512' <<<"$part_json")
esp_start_sec=$(jq -r '.partitiontable.partitions[0].start' <<<"$part_json")
esp_size_sec=$(jq -r '.partitiontable.partitions[0].size' <<<"$part_json")
root_start_sec=$(jq -r '.partitiontable.partitions[1].start' <<<"$part_json")
root_size_sec=$(jq -r '.partitiontable.partitions[1].size' <<<"$part_json")

esp_loop=$(losetup --find --show --offset "$((esp_start_sec * sector_size))" --sizelimit "$((esp_size_sec * sector_size))" "$raw_disk")
root_loop=$(losetup --find --show --offset "$((root_start_sec * sector_size))" --sizelimit "$((root_size_sec * sector_size))" "$raw_disk")

mkfs.fat -F 32 -n EFI -i "$esp_vol_id" "$esp_loop" >/dev/null
esp_fs_uuid=$(blkid -s UUID -o value "$esp_loop")

if [[ $OMARCHY_CLOUD_FS == btrfs ]]; then
  mkfs.btrfs -q -f -L omarchy-root -U "$root_fs_uuid" "$root_loop"
  mkdir -p "$mount_root"
  mount -o compress=zstd:3,noatime "$root_loop" "$mount_root"
else
  ext4_hash_seed=$(det_uuid "ext4-hash-seed")
  mkfs.ext4 -q -F -L omarchy-root -U "$root_fs_uuid" -E "hash_seed=$ext4_hash_seed" -O ^metadata_csum_seed "$root_loop"
  mkdir -p "$mount_root"
  mount -o noatime "$root_loop" "$mount_root"
fi

mkdir -p "$mount_root/boot"
mount -o umask=0077 "$esp_loop" "$mount_root/boot"

# Mask boot-image pacman hooks during pacstrap so we run mkinitcpio cleanly once
# after zz-omarchy-cloud.conf and bootloader configs are installed.
deferred_boot_hooks=(
  60-mkinitcpio-remove.hook
  60-limine-mkinitcpio-remove-pre.hook
  80-limine-efi-deploy.hook
  90-limine-mkinitcpio-remove-post.hook
  90-mkinitcpio-install.hook
  90-omarchy-boot-splash.hook
  91-omarchy-initcpio-rebuild.hook
)
mkdir -p "$work/hooks"
for hook in "${deferred_boot_hooks[@]}"; do
  ln -s /dev/null "$work/hooks/$hook"
done

cloud_noextract="etc/pacman.d/hooks/60-mkinitcpio-remove.hook etc/pacman.d/hooks/90-mkinitcpio-install.hook usr/lib/snapper/plugins/20-omarchy-boot"

target_pkg_cache="/var/cache/omarchy-cloud-target-pkg"
mkdir -p "$target_pkg_cache"
pacstrap_conf="$work/pacman-pacstrap.conf"
sed "/^\[options\]/a CacheDir = $target_pkg_cache/\nHookDir = $work/hooks/\nNoExtract = $cloud_noextract" \
  "$effective_online_conf" >"$pacstrap_conf"

# Sync pacman databases for availability checks of optional channel packages.
pacman --config "$effective_online_conf" --noconfirm -Sy >/dev/null

# Assemble final package list from builder/cloud-tiny.packages + arch/channel choices.
mapfile -t packages < <(grep -hv '^\s*#\|^\s*$' /builder/cloud-tiny.packages)
packages+=(
  "$OMARCHY_CLOUD_KERNEL"
  "$OMARCHY_RUNTIME_PACKAGE"
  "$OMARCHY_SETTINGS_PACKAGE"
)
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  packages+=(chromium archlinuxarm-keyring)
  # shellcheck source=aarch64-package-filter.sh
  source /builder/aarch64-package-filter.sh
  mapfile -t packages < <(filter_aarch64_packages "$OMARCHY_CLOUD_KERNEL" "${packages[@]}")
else
  packages+=(google-chrome)
fi

# On non-edge channels (e.g. stable before promotion), skip Tiny companion
# packages that have not yet been promoted from edge; on edge they are mandatory.
if [[ $OMARCHY_MIRROR != edge ]]; then
  filtered_packages=()
  for pkg in "${packages[@]}"; do
    case "$pkg" in
      omarchy-tiny-status|omarchy-tiny-launcher)
        if pacman --config "$effective_online_conf" -Si "$pkg" >/dev/null 2>&1; then
          filtered_packages+=("$pkg")
        else
          echo "Note: skipping $pkg (not yet published on channel=${OMARCHY_MIRROR})"
        fi
        ;;
      *)
        filtered_packages+=("$pkg")
        ;;
    esac
  done
  packages=("${filtered_packages[@]}")
fi

# Preflight: validate that every required package resolves in the selected channel + arch
# repositories before starting pacstrap so unsupported channel/arch combinations fail fast
# with an actionable missing-package report.
missing_pkgs=()
for pkg in "${packages[@]}"; do
  if ! pacman --config "$effective_online_conf" -Si "$pkg" >/dev/null 2>&1; then
    missing_pkgs+=("$pkg")
  fi
done
if (( ${#missing_pkgs[@]} > 0 )); then
  echo "ERROR: ${#missing_pkgs[@]} required cloud package(s) are not available for arch=${OMARCHY_ARCH} channel=${OMARCHY_MIRROR}:" >&2
  printf '  - %s\n' "${missing_pkgs[@]}" >&2
  echo "Hint: if cloud packages have not yet been promoted to '${OMARCHY_MIRROR}', build with --edge or --local-source." >&2
  exit 1
fi

echo "Pacstrapping ${#packages[@]} packages into cloud image (${OMARCHY_ARCH}, kernel=${OMARCHY_CLOUD_KERNEL}, fs=${OMARCHY_CLOUD_FS})"
build_start_epoch=$(( $(date -u +%s) - 1 ))
# -c: reuse builder cache; -G: never copy host keyring; -M: never copy host mirrorlist
pacstrap -C "$pacstrap_conf" -c -G -M "$mount_root" "${packages[@]}"
stop_image_gpg_agents
rm -rf "$mount_root/etc/pacman.d/gnupg"

# Write clean target /etc/pacman.conf without build-only [platform]/[local-cloud]
# sections, preserving NoExtract for omarchy-boot-systemd's desktop UKI hooks and
# snapper marker so omarchy-boot-backend returns 'none' and future kernel/settings
# updates use stock mkinitcpio with zz-omarchy-cloud.conf.
awk '/^\[(platform|local-cloud)\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' "$channel_pacman_conf" |
  sed "/^\[options\]/a NoExtract = $cloud_noextract" \
  >"$mount_root/etc/pacman.conf"

# Write target mirrorlist pointing at the build channel's Omarchy mirror.
channel_core_server "$channel_pacman_conf" >"$mount_root/etc/pacman.d/mirrorlist"

# Write UUID-based /etc/fstab so the image boots across NVMe, virtio, SCSI, and Hyper-V.
if [[ $OMARCHY_CLOUD_FS == btrfs ]]; then
  root_mount_opts="defaults,noatime,compress=zstd:3"
  root_fsck_pass=0
else
  root_mount_opts="defaults,noatime"
  root_fsck_pass=1
fi
cat >"$mount_root/etc/fstab" <<FSTAB
# Static information about the filesystems (Omarchy Tiny Cloud)
UUID=$root_fs_uuid  /      $OMARCHY_CLOUD_FS  $root_mount_opts  0  $root_fsck_pass
UUID=$esp_fs_uuid   /boot  vfat               defaults,umask=0077  0  2
FSTAB

# Basic OS identity & locale defaults (timezone UTC, locale en_US.UTF-8).
ln -sfn /usr/share/zoneinfo/UTC "$mount_root/etc/localtime"
printf 'LANG=en_US.UTF-8\n' >"$mount_root/etc/locale.conf"
printf 'KEYMAP=us\n' >"$mount_root/etc/vconsole.conf"
printf 'omarchy\n' >"$mount_root/etc/hostname"
if [[ -f $mount_root/etc/locale.gen ]] && grep -q '^#en_US.UTF-8 UTF-8' "$mount_root/etc/locale.gen"; then
  sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$mount_root/etc/locale.gen"
  arch-chroot "$mount_root" locale-gen >/dev/null
fi

# Install generic cloud-init, mkinitcpio, vkms, udev, logind, sysctl, network fallback,
# sshd, pacman boot guard, and PATH drop-ins.
install -Dm0644 /configs/cloud/cloud.cfg.d/99-omarchy.cfg \
  "$mount_root/etc/cloud/cloud.cfg.d/99-omarchy.cfg"
install -Dm0644 /configs/cloud/mkinitcpio/zz-omarchy-cloud.conf \
  "$mount_root/etc/mkinitcpio.conf.d/zz-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/modules-load.d/vkms.conf \
  "$mount_root/etc/modules-load.d/vkms.conf"
install -Dm0644 /configs/cloud/udev/70-omarchy-vkms.rules \
  "$mount_root/etc/udev/rules.d/70-omarchy-vkms.rules"
install -Dm0644 /configs/cloud/udev/75-omarchy-cloud-network-fallback.rules \
  "$mount_root/etc/udev/rules.d/75-omarchy-cloud-network-fallback.rules"
install -Dm0644 /configs/cloud/logind.conf.d/90-omarchy-cloud.conf \
  "$mount_root/etc/systemd/logind.conf.d/90-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/sysctl.d/90-omarchy-cloud.conf \
  "$mount_root/etc/sysctl.d/90-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/ssh/50-omarchy-cloud.conf \
  "$mount_root/etc/ssh/sshd_config.d/50-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/systemd/sshd.service.d/10-omarchy-cloud.conf \
  "$mount_root/etc/systemd/system/sshd.service.d/10-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/profile.d/omarchy-cloud-path.sh \
  "$mount_root/etc/profile.d/omarchy-cloud-path.sh"
install -Dm0644 /configs/cloud/environment.d/50-omarchy-cloud.conf \
  "$mount_root/etc/environment.d/50-omarchy-cloud.conf"
install -Dm0755 /configs/cloud/bin/omarchy-cloud-tiny-exec \
  "$mount_root/usr/local/bin/omarchy-cloud-tiny-exec"
install -Dm0755 /configs/cloud/bin/omarchy-cloud-tiny-setup \
  "$mount_root/usr/local/bin/omarchy-cloud-tiny-setup"
install -Dm0755 /configs/cloud/bin/omarchy-cloud-seal \
  "$mount_root/usr/local/bin/omarchy-cloud-seal"
install -Dm0755 /configs/cloud/bin/omarchy-cloud-network-fallback \
  "$mount_root/usr/local/bin/omarchy-cloud-network-fallback"
install -Dm0755 /configs/cloud/bin/omarchy-cloud-boot-guard \
  "$mount_root/usr/local/bin/omarchy-cloud-boot-guard"
install -Dm0644 /configs/cloud/systemd/omarchy-cloud-network-fallback.service \
  "$mount_root/etc/systemd/system/omarchy-cloud-network-fallback.service"
install -Dm0644 /configs/cloud/systemd/omarchy-cloud-tiny-setup.service \
  "$mount_root/etc/systemd/system/omarchy-cloud-tiny-setup.service"
install -Dm0644 /configs/cloud/systemd/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf \
  "$mount_root/etc/systemd/system/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/systemd/cloud-config.service.d/10-omarchy-cloud.conf \
  "$mount_root/etc/systemd/system/cloud-config.service.d/10-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/systemd/cloud-final.service.d/10-omarchy-cloud.conf \
  "$mount_root/etc/systemd/system/cloud-final.service.d/10-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf \
  "$mount_root/etc/systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf"
install -Dm0644 /configs/cloud/pacman/hooks/95-omarchy-cloud-boot-guard.hook \
  "$mount_root/etc/pacman.d/hooks/95-omarchy-cloud-boot-guard.hook"
install -Dm0755 /configs/cloud/hooks/10-omarchy-cloud-boot-guard \
  "$mount_root/etc/skel/.config/omarchy/hooks/pre-refresh-pacman.d/10-omarchy-cloud-boot-guard"
install -Dm0755 /configs/cloud/hooks/10-omarchy-cloud-boot-guard \
  "$mount_root/root/.config/omarchy/hooks/pre-refresh-pacman.d/10-omarchy-cloud-boot-guard"

# Mask Arch's sshdgenkeys.service so cloud-init owns SSH host key generation
# (honoring ssh_genkeytypes: [ed25519, rsa] without ECDSA/ML-DSA surprises).
ln -sfn /dev/null "$mount_root/etc/systemd/system/sshdgenkeys.service"

# Declare image-target manifest BEFORE invoking upstream omarchy-apply-system
# so omarchy_image_is_cloud / omarchy-apply-hardware / post-install/pacman.sh
# follow the generic cloud profile (zero desktop hardware leaves, deferred
# per-instance pacman keyring on both x86 and aarch64).
install -d -m 0755 -o 0 -g 0 "$mount_root/var/lib/omarchy/image"
cat >"$mount_root/var/lib/omarchy/image/target" <<MANIFEST
format=1
platform=$image_target_platform
profile=cloud
MANIFEST
chmod 0644 "$mount_root/var/lib/omarchy/image/target"
chown 0:0 "$mount_root/var/lib/omarchy/image/target"

# Run upstream Omarchy's cloud-profile system setup when the packaged runtime
# carries cloud-target support (omarchy_image_is_cloud in image-target.sh).
if [[ -f "$mount_root/usr/share/omarchy/install/helpers/image-target.sh" ]] &&
  grep -q 'omarchy_image_is_cloud' "$mount_root/usr/share/omarchy/install/helpers/image-target.sh" &&
  [[ -x "$mount_root/usr/share/omarchy/bin/omarchy-apply-system" ]]; then
  echo "Applying upstream Omarchy cloud profile (omarchy-apply-system --defer-provisioning --first-install)"
  arch-chroot "$mount_root" env OMARCHY_MIRROR="$OMARCHY_MIRROR" \
    /usr/share/omarchy/bin/omarchy-apply-system --defer-provisioning --first-install
  stop_image_gpg_agents
  rm -rf "$mount_root/etc/pacman.d/gnupg"
  # Re-apply NoExtract on /etc/pacman.conf if post-install/pacman.sh rewrote it.
  if [[ -f "$mount_root/etc/pacman.conf" ]] && ! grep -q '20-omarchy-boot' "$mount_root/etc/pacman.conf"; then
    sed -i "/^\[options\]/a NoExtract = $cloud_noextract" \
      "$mount_root/etc/pacman.conf"
  fi
else
  # Fallback for older published Omarchy packages predating upstream cloud profile.
  install -d -m 0755 "$mount_root/etc/omarchy"
  printf 'cloud\n' >"$mount_root/etc/omarchy/profile"
fi

# Always ensure /etc/skel/.config/hypr/monitors.lua pins vkms Virtual-1 to
# 1920x1080@60 scale=1 + GDK_SCALE=1 (otherwise vkms defaults to 1024x768 at scale 2).
if [[ -f "$mount_root/etc/skel/.config/hypr/monitors.lua" ]]; then
  if ! grep -Eq '^[[:space:]]*hl\.monitor\([^)]*"Virtual-1"' "$mount_root/etc/skel/.config/hypr/monitors.lua"; then
    cat >>"$mount_root/etc/skel/.config/hypr/monitors.lua" <<'MONITORS'

-- Omarchy Tiny Cloud default for vkms virtual display (gliff --headless auto-resizes to client)
hl.monitor({ output = "Virtual-1", mode = "1920x1080@60", position = "0x0", scale = 1 })
hl.env("GDK_SCALE", "1")
MONITORS
  fi
fi

# Ensure non-interactive SSH commands (e.g. `gliff user@host`) have /usr/share/omarchy/bin
# and OMARCHY_PATH via PAM environment (aligned with install/config/ssh-command-path.sh).
if [[ -f $mount_root/etc/security/pam_env.conf ]]; then
  if ! grep -q '/usr/share/omarchy/bin' "$mount_root/etc/security/pam_env.conf"; then
    cat >>"$mount_root/etc/security/pam_env.conf" <<'PAMENV'

# Omarchy Tiny Cloud: expose Omarchy and gliff-server binaries to non-interactive SSH
PATH DEFAULT=@{HOME}/.local/state/omarchy/agent-accounts/bin:@{HOME}/.local/share/mise/shims:/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/share/omarchy/bin:@{HOME}/.local/bin
PAMENV
  fi
  if ! grep -q '^OMARCHY_PATH[[:space:]]' "$mount_root/etc/security/pam_env.conf"; then
    printf 'OMARCHY_PATH DEFAULT=/usr/share/omarchy\n' >>"$mount_root/etc/security/pam_env.conf"
  fi
fi

# Pre-seed Tokyo Night foot theme in /etc/skel so foot launches cleanly on
# first boot (config/foot/foot.ini includes ~/.local/state/omarchy/current/theme/foot.ini).
install -Dm0644 /configs/cloud/skel/foot.ini \
  "$mount_root/etc/skel/.local/state/omarchy/current/theme/foot.ini"

# Seed an unlocked passwordless GNOME keyring in /etc/skel so users created via
# cloud-init or useradd on headless cloud VMs (no greetd/PAM password login)
# do not get a "Choose password for new keyring" dialog from Chromium/libsecret.
install -d -m 0755 "$mount_root/etc/skel/.local" "$mount_root/etc/skel/.local/share"
install -d -m 0700 "$mount_root/etc/skel/.local/share/keyrings"
cat >"$mount_root/etc/skel/.local/share/keyrings/Default_keyring.keyring" <<'KEYRING'
[keyring]
display-name=Default keyring
ctime=0
mtime=0
lock-on-idle=false
lock-after=false
KEYRING
printf 'Default_keyring' >"$mount_root/etc/skel/.local/share/keyrings/default"
chmod 0600 \
  "$mount_root/etc/skel/.local/share/keyrings/Default_keyring.keyring" \
  "$mount_root/etc/skel/.local/share/keyrings/default"

# Wire headless Omarchy Tiny user service: prefer upstream Omarchy's unit when
# present, otherwise install the fallback unit from configs/cloud/systemd/.
upstream_tiny_unit=""
for candidate in \
  /usr/lib/systemd/user/omarchy-tiny-headless.service \
  /usr/share/omarchy/default/systemd/user/omarchy-tiny-headless.service; do
  if [[ -f "$mount_root$candidate" ]]; then
    upstream_tiny_unit="$candidate"
    break
  fi
done

if [[ -n $upstream_tiny_unit ]]; then
  if [[ $upstream_tiny_unit == /usr/share/omarchy/* ]]; then
    install -Dm0644 "$mount_root$upstream_tiny_unit" \
      "$mount_root/etc/systemd/user/omarchy-tiny-headless.service"
    tiny_unit_target="/etc/systemd/user/omarchy-tiny-headless.service"
  else
    tiny_unit_target="$upstream_tiny_unit"
  fi
else
  install -Dm0644 /configs/cloud/systemd/omarchy-tiny-headless.service \
    "$mount_root/etc/systemd/user/omarchy-tiny-headless.service"
  tiny_unit_target="/etc/systemd/user/omarchy-tiny-headless.service"
fi

install -d -m 0755 "$mount_root/etc/systemd/user/default.target.wants"
ln -sfn "$tiny_unit_target" \
  "$mount_root/etc/systemd/user/default.target.wants/omarchy-tiny-headless.service"

# Always request deferred per-instance pacman keyring generation on first boot
# via upstream Omarchy's image-target.sh / omarchy-provision-hardware.service.
# This is mandatory: we strip /etc/pacman.d/gnupg from the image, so a missing
# provisioning unit would leave the booted system with an unusable pacman keyring.
install -m 0644 -o 0 -g 0 /dev/null "$mount_root/var/lib/omarchy/image/pacman-keyring"

if [[ -f "$mount_root/usr/share/omarchy/install/provisioning/omarchy-provision-hardware.service" ]]; then
  install -Dm0644 \
    "$mount_root/usr/share/omarchy/install/provisioning/omarchy-provision-hardware.service" \
    "$mount_root/etc/systemd/system/omarchy-provision-hardware.service"
elif [[ ! -f "$mount_root/usr/lib/systemd/system/omarchy-provision-hardware.service" && ! -f "$mount_root/etc/systemd/system/omarchy-provision-hardware.service" ]]; then
  echo "ERROR: omarchy-provision-hardware.service is missing from the installed Omarchy runtime ($OMARCHY_RUNTIME_PACKAGE); cannot guarantee deferred pacman keyring initialization" >&2
  exit 1
fi

# Enable cloud services (including seatd.service for lingering headless Hyprland
# under Arch libseat) and disable desktop-only units. Do NOT mask
# systemd-networkd-wait-online.service so cloud-init IMDS waits for DHCP.
unit_exists() {
  local unit=$1
  [[ -f "$mount_root/usr/lib/systemd/system/$unit" || -f "$mount_root/etc/systemd/system/$unit" ]]
}

enable_required() {
  local unit=$1
  if ! unit_exists "$unit"; then
    echo "ERROR: mandatory systemd unit not found in image: $unit" >&2
    exit 1
  fi
  arch-chroot "$mount_root" systemctl enable "$unit" >/dev/null
}

enable_optional() {
  local unit=$1
  if unit_exists "$unit"; then
    arch-chroot "$mount_root" systemctl enable "$unit" >/dev/null
  fi
}

for unit in \
  seatd.service \
  systemd-networkd.service \
  systemd-resolved.service \
  systemd-timesyncd.service \
  sshd.service \
  tailscaled.service \
  qemu-guest-agent.service \
  docker.socket \
  systemd-oomd.service \
  omarchy-cloud-network-fallback.service \
  omarchy-cloud-tiny-setup.service \
  omarchy-provision-hardware.service \
  cloud-init-local.service \
  cloud-config.service \
  cloud-final.service; do
  enable_required "$unit"
done

# Cloud-init's network stage unit name varies across upstream versions
# (cloud-init-main.service + cloud-init-network.service in 25+, cloud-init.service in 24).
# Require at least one to be present and enabled cleanly.
cloud_init_net_enabled=0
for unit in cloud-init-main.service cloud-init-network.service cloud-init.service; do
  if unit_exists "$unit"; then
    arch-chroot "$mount_root" systemctl enable "$unit" >/dev/null
    cloud_init_net_enabled=$((cloud_init_net_enabled + 1))
  fi
done
if (( cloud_init_net_enabled == 0 )); then
  echo "ERROR: no cloud-init network-stage systemd unit found (checked cloud-init-main.service, cloud-init-network.service, cloud-init.service)" >&2
  exit 1
fi

enable_optional cloud-init-hotplugd.socket

for unit in \
  greetd.service \
  NetworkManager.service \
  bluetooth.service \
  cups.service \
  cups.socket \
  cups.path \
  avahi-daemon.service \
  ufw.service; do
  arch-chroot "$mount_root" systemctl disable "$unit" >/dev/null 2>&1 || true
done

# Point /etc/resolv.conf at systemd-resolved's stub resolver.
ln -sfn /run/systemd/resolve/stub-resolv.conf "$mount_root/etc/resolv.conf"

pe_coff_machine() {
  local file=$1
  local magic pe_off pe_sig mach
  magic=$(dd if="$file" bs=1 count=2 status=none | od -An -tx1 | tr -d ' \n')
  [[ $magic == 4d5a ]] || return 1
  pe_off=$(dd if="$file" bs=1 skip=60 count=4 status=none | od -An -tu4 | tr -d ' \n')
  [[ $pe_off =~ ^[0-9]+$ ]] || return 1
  pe_sig=$(dd if="$file" bs=1 skip="$pe_off" count=4 status=none | od -An -tx1 | tr -d ' \n')
  [[ $pe_sig == 50450000 ]] || return 1
  mach=$(dd if="$file" bs=1 skip="$((pe_off + 4))" count=2 status=none | od -An -tx2 | tr -d ' \n')
  printf '%s\n' "$mach"
}

# Resolve the exact installed kernel matching $OMARCHY_CLOUD_KERNEL and validate
# its architecture and direct EFI-stub bootability before creating boot entries.
matched_kvers=()
for moddir in "$mount_root"/usr/lib/modules/*; do
  [[ -f "$moddir/vmlinuz" && -f "$moddir/pkgbase" ]] || continue
  pkgbase=$(<"$moddir/pkgbase")
  if [[ $pkgbase == "$OMARCHY_CLOUD_KERNEL" ]]; then
    matched_kvers+=("${moddir##*/}")
  fi
done
if (( ${#matched_kvers[@]} == 0 )); then
  echo "ERROR: could not find installed kernel for package '$OMARCHY_CLOUD_KERNEL' under /usr/lib/modules/*/pkgbase" >&2
  exit 1
elif (( ${#matched_kvers[@]} > 1 )); then
  echo "ERROR: ambiguous kernel match for '$OMARCHY_CLOUD_KERNEL': ${matched_kvers[*]}" >&2
  exit 1
fi
image_kver="${matched_kvers[0]}"
image_pkgbase="$OMARCHY_CLOUD_KERNEL"
kernel_src="$mount_root/usr/lib/modules/$image_kver/vmlinuz"

if [[ $OMARCHY_ARCH == aarch64 ]]; then
  # shellcheck source=arm64-kernel-image.sh
  source /builder/arm64-kernel-image.sh
  if ! is_raw_arm64_kernel_image "$kernel_src"; then
    echo "ERROR: aarch64 kernel $kernel_src is not an uncompressed ARM64 Image (missing ARMd magic)" >&2
    exit 1
  fi
fi
kernel_pe_machine=$(pe_coff_machine "$kernel_src" || true)
if [[ $kernel_pe_machine != "$expected_pe_machine" ]]; then
  echo "ERROR: kernel $kernel_src is not a valid EFI-stub PE/COFF binary for $OMARCHY_ARCH (expected machine 0x$expected_pe_machine, got '${kernel_pe_machine:-non-PE}')" >&2
  exit 1
fi

cp "$kernel_src" "$mount_root/boot/vmlinuz-$image_pkgbase"

mkdir -p "$mount_root/etc/mkinitcpio.d"
cat >"$mount_root/etc/mkinitcpio.d/${image_pkgbase}.preset" <<PRESET
# mkinitcpio preset for Omarchy Tiny Cloud ($image_pkgbase)
ALL_kver="/boot/vmlinuz-${image_pkgbase}"
PRESETS=('default')
default_image="/boot/initramfs-${image_pkgbase}.img"
PRESET

echo "Building cloud initramfs for $image_pkgbase ($image_kver)"
arch-chroot "$mount_root" mkinitcpio -p "$image_pkgbase"

initramfs_path="$mount_root/boot/initramfs-${image_pkgbase}.img"
if [[ ! -s $initramfs_path ]]; then
  echo "ERROR: mkinitcpio did not create $initramfs_path" >&2
  exit 1
fi

# Fatal per-architecture required cloud driver matrix (AWS NVMe/ENA, GCP gVNIC,
# VirtIO block/SCSI/net, Azure Hyper-V VMBus/storage/net, headless vkms, root fs).
case "$OMARCHY_ARCH" in
x86_64)
  required_cloud_modules=(nvme ena gve virtio_blk virtio_scsi virtio_net hv_vmbus hv_storvsc hv_netvsc vkms "$OMARCHY_CLOUD_FS")
  ;;
aarch64)
  required_cloud_modules=(nvme ena gve virtio_blk virtio_scsi virtio_net hv_vmbus hv_storvsc hv_netvsc vkms "$OMARCHY_CLOUD_FS")
  ;;
esac

initrd_listing=$(arch-chroot "$mount_root" lsinitcpio "/boot/initramfs-${image_pkgbase}.img")
missing_modules=()
for req_mod in "${required_cloud_modules[@]}"; do
  mod_file=$(arch-chroot "$mount_root" modinfo -k "$image_kver" -F filename "$req_mod" 2>/dev/null | head -n1 || true)
  if [[ $mod_file == "(builtin)" ]]; then
    continue
  elif [[ $mod_file == /* ]]; then
    alt_mod="${req_mod//_/-}"
    if ! grep -Eq "(^|/)(${req_mod}|${alt_mod})\.ko" <<<"$initrd_listing"; then
      missing_modules+=("$req_mod (present in kernel, missing from initramfs)")
    fi
  else
    missing_modules+=("$req_mod (not provided by kernel $image_kver)")
  fi
done
if (( ${#missing_modules[@]} > 0 )); then
  echo "ERROR: required cloud kernel driver(s) missing for $OMARCHY_ARCH ($image_pkgbase $image_kver):" >&2
  printf '  - %s\n' "${missing_modules[@]}" >&2
  exit 1
fi

# Install UEFI systemd-boot (with default removable EFI fallback BOOTX64/BOOTAA64).
echo "Installing UEFI systemd-boot ($efi_fallback_name)"
arch-chroot "$mount_root" bootctl install --esp-path=/boot --no-variables

efi_fallback_path="$mount_root/boot/EFI/BOOT/$efi_fallback_name"
if [[ ! -s $efi_fallback_path ]]; then
  echo "ERROR: missing UEFI fallback bootloader /boot/EFI/BOOT/$efi_fallback_name" >&2
  exit 1
fi
efi_pe_machine=$(pe_coff_machine "$efi_fallback_path" || true)
if [[ $efi_pe_machine != "$expected_pe_machine" ]]; then
  echo "ERROR: UEFI fallback $efi_fallback_name has wrong PE architecture (expected 0x$expected_pe_machine, got '${efi_pe_machine:-non-PE}')" >&2
  exit 1
fi

kernel_cmdline="root=PARTUUID=${root_partuuid} rw rootfstype=${OMARCHY_CLOUD_FS} console=tty0 ${serial_consoles} omarchy.tiny"
mkdir -p "$mount_root/etc/kernel" "$mount_root/boot/loader/entries"
printf '%s\n' "$kernel_cmdline" >"$mount_root/etc/kernel/cmdline"

cat >"$mount_root/boot/loader/loader.conf" <<'LOADER'
default omarchy-cloud.conf
timeout 1
console-mode max
editor no
LOADER

cat >"$mount_root/boot/loader/entries/omarchy-cloud.conf" <<ENTRY
title   Omarchy Tiny Cloud
linux   /vmlinuz-${image_pkgbase}
initrd  /initramfs-${image_pkgbase}.img
options ${kernel_cmdline}
ENTRY

# Rebuild the dynamic linker cache inside the image before finalizing so cold
# cloud boots (e.g. lazy-loaded AWS EBS snapshots) never stall ~50s running
# ldconfig.service.
arch-chroot "$mount_root" ldconfig

# Hygiene & reproducibility cleanup (zero baked secrets, host keys, or machine identity).
stop_image_gpg_agents
rm -rf \
  "$mount_root/etc/pacman.d/gnupg" \
  "$mount_root/etc/ssh/ssh_host_"* \
  "$mount_root/boot/loader/random-seed" \
  "$mount_root/var/lib/dbus/machine-id" \
  "$mount_root/var/lib/systemd/random-seed" \
  "$mount_root/var/lib/tailscale"/* \
  "$mount_root/var/lib/cloud"/* \
  "$mount_root/var/cache/pacman/pkg"/* \
  "$mount_root/var/cache/ldconfig/aux-cache" \
  "$mount_root/root/.ssh" \
  "$mount_root/tmp"/* \
  "$mount_root/var/tmp"/*

# Explicitly lock the root account and verify no account in /etc/shadow has an
# empty password field (Arch's system-auth includes nullok on local/serial TTYs).
arch-chroot "$mount_root" passwd -l root >/dev/null
if awk -F: '$2 == "" { exit 1 }' "$mount_root/etc/shadow"; then
  :
else
  echo "ERROR: /etc/shadow contains an account with an empty password field" >&2
  exit 1
fi

# Empty (0-byte) /etc/machine-id tells systemd to generate a fresh per-instance
# machine ID on boot while leaving ConditionFirstBoot=yes false (deferred cloud
# provisioning uses explicit marker files under /var/lib/omarchy/image/).
: >"$mount_root/etc/machine-id"
chmod 0444 "$mount_root/etc/machine-id"

# Strip build logs except sanitized pacman.log.
find "$mount_root/var/log" -mindepth 1 ! -name pacman.log -delete
if [[ -f "$mount_root/var/log/pacman.log" ]]; then
  log_ts=$(date -u -d "@$SOURCE_DATE_EPOCH" '+%Y-%m-%dT%H:%M:%S+0000')
  sed -i -E \
    -e "s|^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}\]|[$log_ts]|" \
    -e "s|$work|/tmp/omarchy-cloud-build|g" \
    -e "s|Running '/usr/bin/pacman --disable-sandbox |Running 'pacman |" \
    "$mount_root/var/log/pacman.log"
fi

# Verify no pre-baked human users exist (UID 1000..65533).
if awk -F: '$3 >= 1000 && $3 < 65534 { exit 1 }' "$mount_root/etc/passwd"; then
  :
else
  echo "ERROR: image contains pre-baked non-system users in /etc/passwd" >&2
  exit 1
fi

# Stamp clock-epoch and clamp build-time mtimes for reproducibility.
(umask 022; touch -m -d "@$SOURCE_DATE_EPOCH" "$mount_root/usr/lib/clock-epoch")
cutoff=$SOURCE_DATE_EPOCH
if (( build_start_epoch > cutoff )); then
  cutoff=$build_start_epoch
fi
find "$mount_root" -xdev -depth -newermt "@$cutoff" -exec touch -h -m -d "@$SOURCE_DATE_EPOCH" {} +

# Stamp /etc/.updated and /var/.updated at >= /usr's mtime (matching
# systemd-update-done) so ConditionNeedsUpdate=/etc|/var is false on first boot
# and ldconfig.service does not re-scan every shared library on cold EBS.
usr_mtime_nsec=$(stat -c '%Y000000000' "$mount_root/usr")
for stamp in "$mount_root/etc/.updated" "$mount_root/var/.updated"; do
  printf 'TIMESTAMP_NSEC=%s\n' "$usr_mtime_nsec" >"$stamp"
  chmod 0644 "$stamp"
  touch -r "$mount_root/usr" "$stamp"
done

# Reclaim unused blocks so disk.raw stays maximally sparse.
fstrim -v "$mount_root" 2>/dev/null || true
fstrim -v "$mount_root/boot" 2>/dev/null || true

sync
umount "$mount_root/boot"
umount -R "$mount_root"

# Verify filesystem and partition table integrity before publishing.
if [[ $OMARCHY_CLOUD_FS == ext4 ]]; then
  e2fsck_rc=0
  e2fsck -f -p "$root_loop" || e2fsck_rc=$?
  if (( e2fsck_rc > 1 )); then
    echo "ERROR: e2fsck failed with exit status $e2fsck_rc" >&2
    exit "$e2fsck_rc"
  fi
else
  btrfs check --readonly "$root_loop" >/dev/null
fi
fsck_fat_rc=0
fsck.fat -a "$esp_loop" >/dev/null 2>&1 || fsck_fat_rc=$?
if (( fsck_fat_rc > 1 )); then
  echo "ERROR: fsck.fat -a failed on ESP with exit status $fsck_fat_rc" >&2
  exit "$fsck_fat_rc"
fi
fsck.fat -n "$esp_loop" >/dev/null

losetup -d "$esp_loop"
esp_loop=""
losetup -d "$root_loop"
root_loop=""

sfdisk --verify "$raw_disk" >/dev/null

image_filename="omarchy-tiny-cloud-${OMARCHY_CLOUD_VERSION}-${OMARCHY_ARCH}.raw"
out_image="/out/$image_filename"
mv -f "$raw_disk" "$out_image"

image_sha=$(sha256sum "$out_image" | awk '{print $1}')
printf '%s  %s\n' "$image_sha" "$image_filename" >"${out_image}.sha256"

{
  printf 'commit=%s\n' "$OMARCHY_ISO_COMMIT"
  if [[ -d /omarchy-source ]]; then
    local_omarchy_rev="${OMARCHY_LOCAL_OMARCHY_COMMIT:-$(git -c safe.directory='*' -C /omarchy-source rev-parse HEAD 2>/dev/null || echo "unknown")}"
    printf 'local_omarchy_commit=%s\n' "$local_omarchy_rev"
  fi
  if [[ -d /omarchy-pkgs ]]; then
    local_pkgs_rev="${OMARCHY_LOCAL_PKGS_COMMIT:-$(git -c safe.directory='*' -C /omarchy-pkgs rev-parse HEAD 2>/dev/null || echo "unknown")}"
    printf 'local_pkgs_commit=%s\n' "$local_pkgs_rev"
  fi
  printf 'channel=%s\n' "$OMARCHY_MIRROR"
  printf 'ref=%s\n' "$OMARCHY_CLOUD_REF"
  printf 'arch=%s\n' "$OMARCHY_ARCH"
  printf 'version=%s\n' "$OMARCHY_CLOUD_VERSION"
  printf 'kernel=%s\n' "$image_pkgbase"
  printf 'kernel_version=%s\n' "$image_kver"
  printf 'filesystem=%s\n' "$OMARCHY_CLOUD_FS"
  printf 'disk_size=%s\n' "$OMARCHY_CLOUD_DISK_SIZE"
  printf 'source_date_epoch=%s\n' "$SOURCE_DATE_EPOCH"
  printf 'sha256=%s\n' "$image_sha"
  cat "$db_hashes_file"
} >"${out_image}.buildinfo"

if [[ -n $HOST_UID && -n $HOST_GID ]]; then
  chown "$HOST_UID:$HOST_GID" "$out_image" "${out_image}.sha256" "${out_image}.buildinfo"
fi

echo "Cloud image ready: $out_image (sha256=$image_sha)"
