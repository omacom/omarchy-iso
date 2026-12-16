#!/bin/bash
# Build a deterministic UEFI GPT Omarchy Tiny Cloud disk image (disk.raw)
# inside the pinned Arch Linux (x86_64) or Arch Linux ARM (aarch64) container.

set -euo pipefail
export TZ=UTC LC_ALL=C.UTF-8

die() { echo "ERROR: $*" >&2; exit 1; }

if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
  [[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || die "SOURCE_DATE_EPOCH must be a non-negative integer"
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
  [[ $OMARCHY_ARCH == aarch64 ]] && OMARCHY_CLOUD_KERNEL="linux-omarchy" || OMARCHY_CLOUD_KERNEL="linux-lts"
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
  serial_consoles="console=ttyAMA0,115200n8 console=ttyS0,115200n8"
  image_target_platform="aarch64"
  ;;
*) die "unsupported OMARCHY_ARCH: $OMARCHY_ARCH" ;;
esac

[[ -f $online_pacman_conf ]] || die "pacman config not found: $online_pacman_conf"
[[ $OMARCHY_CLOUD_FS =~ ^(ext4|btrfs)$ ]] || die "unsupported OMARCHY_CLOUD_FS: $OMARCHY_CLOUD_FS"

case "$OMARCHY_CLOUD_REF" in
edge|local)
  : "${OMARCHY_RUNTIME_PACKAGE:=omarchy-dev}"
  : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings-dev}"
  ;;
*)
  : "${OMARCHY_RUNTIME_PACKAGE:=omarchy}"
  : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings}"
  ;;
esac
export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE

# pacman 7 Landlock sandboxing fails on kernels without Landlock enabled.
if ! grep -qw landlock /sys/kernel/security/lsm 2>/dev/null; then
  printf '#!/bin/sh\nexec /usr/bin/pacman --disable-sandbox "$@"\n' >/usr/local/bin/pacman
  chmod +x /usr/local/bin/pacman
  hash -r
fi

channel_core_server() {
  local server
  server=$(awk '/^\[core\]$/ { getline server; print server; exit }' "$1")
  [[ $server == "Server = https://"*"mirror.omarchy.org/"* ]] || die "no Omarchy mirror for [core] in $1"
  printf '%s\n' "$server"
}

work=$(mktemp -d /tmp/omarchy-cloud-build.XXXXXX)
mount_root="$work/mnt"
raw_disk="$work/disk.raw"
esp_loop="" root_loop=""

stop_image_gpg_agents() {
  [[ -d "$mount_root/etc/pacman.d/gnupg" ]] || return 0
  gpgconf --homedir "$mount_root/etc/pacman.d/gnupg" --kill all 2>/dev/null || true
  pkill -f "$mount_root/etc/pacman.d/gnupg" 2>/dev/null || true
}

cleanup() {
  local status=$? unmount_failed=0
  set +e
  stop_image_gpg_agents
  if mountpoint -q "$mount_root/boot" 2>/dev/null; then
    umount "$mount_root/boot" || { sleep 1; umount "$mount_root/boot"; } || unmount_failed=1
  fi
  if mountpoint -q "$mount_root" 2>/dev/null; then
    umount -R "$mount_root" || { sleep 1; umount -R "$mount_root"; } || unmount_failed=1
  fi
  if (( unmount_failed == 0 )); then
    [[ -n $esp_loop ]] && losetup -d "$esp_loop"
    [[ -n $root_loop ]] && losetup -d "$root_loop"
    rm -rf --one-file-system "$work"
  else
    echo "WARNING: mount still busy; retaining $work and loop devices" >&2
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

pacman-key --init
local_build_packages=()
[[ -d /omarchy-source && -d /omarchy-pkgs ]] && local_build_packages+=(git sudo base-devel imagemagick)

channel_pacman_conf="$online_pacman_conf"
effective_online_conf="$work/pacman-online.conf"
declare -A verified_bundle_hashes=()
verified_bundle_names=()

if [[ $OMARCHY_ARCH == aarch64 ]]; then
  if [[ -d /packages ]]; then
    [[ -f /packages/SHA256SUMS ]] || die "/packages bundle missing SHA256SUMS"
    (cd /packages && sha256sum --check --strict --quiet SHA256SUMS)
    bundle_index="$work/packages-index"
    mkdir -p "$bundle_index"
    while IFS= read -r line; do
      [[ -z $line || $line == \#* ]] && continue
      [[ $line =~ ^([0-9a-fA-F]{64})[[:space:]][[:space:]\*]([^/]+)$ ]] || die "malformed SHA256SUMS line: $line"
      verified_bundle_hashes["${BASH_REMATCH[2]}"]="${BASH_REMATCH[1]}"
      verified_bundle_names+=("${BASH_REMATCH[2]}")
    done </packages/SHA256SUMS
    shopt -s nullglob
    for archive in /packages/*.pkg.tar.*; do
      [[ $archive != *.sig ]] || continue
      [[ -n ${verified_bundle_hashes[${archive##*/}]:-} ]] || die "unlisted archive in /packages: ${archive##*/}"
    done
    shopt -u nullglob
    verified_bundle_pkgs=()
    for fname in "${verified_bundle_names[@]}"; do
      [[ $fname == *.pkg.tar.* && $fname != *.sig ]] || continue
      [[ -f "/packages/$fname" ]] || die "verified package missing: /packages/$fname"
      ln -s "/packages/$fname" "$bundle_index/$fname"
      verified_bundle_pkgs+=("$bundle_index/$fname")
    done
    (( ${#verified_bundle_pkgs[@]} > 0 )) || die "/packages/SHA256SUMS contains no package archives"
    repo-add -q "$bundle_index/platform.db.tar.gz" "${verified_bundle_pkgs[@]}"
    sed "s|^Server = file:///packages$|Server = file://$bundle_index|" "$channel_pacman_conf" >"$effective_online_conf"
  else
    awk '/^\[platform\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' "$channel_pacman_conf" >"$effective_online_conf"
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

pacman-key --add /builder/omarchy.gpg
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571
pacman --config "$effective_online_conf" --noconfirm -Sy omarchy-keyring

if [[ -d /omarchy-source && -d /omarchy-pkgs ]]; then
  boot_local=""
  [[ -d /omarchy-pkgs/pkgbuilds/omarchy-boot-systemd ]] && boot_local=" omarchy-boot-systemd"
  export OMARCHY_LOCAL_PACKAGES="${OMARCHY_LOCAL_PACKAGES:-$OMARCHY_SETTINGS_PACKAGE $OMARCHY_RUNTIME_PACKAGE$boot_local}"
  local_repo_dir="$work/local-repo"
  mkdir -p "$local_repo_dir"
  bash /builder/build-omarchy-packages.sh "$local_repo_dir"
  shopt -s nullglob
  repo_pkgs=()
  for archive in "$local_repo_dir"/*.pkg.tar.*; do
    [[ $archive == *.sig ]] || repo_pkgs+=("$archive")
  done
  shopt -u nullglob
  (( ${#repo_pkgs[@]} > 0 )) || die "build-omarchy-packages.sh produced no archives"
  repo-add -q "$local_repo_dir/local-cloud.db.tar.gz" "${repo_pkgs[@]}"
  awk '/^\[omarchy\]$/ { print "[local-cloud]\nSigLevel = Optional TrustAll\nServer = file://" repo "\n" } { print }' \
    repo="$local_repo_dir" "$effective_online_conf" >"$work/pacman-online-local.conf"
  effective_online_conf="$work/pacman-online-local.conf"
fi

# Record repository DB digests before pacstrap for .buildinfo provenance.
db_hashes_file="$work/repo-dbs.txt"
: >"$db_hashes_file"
repo=""
while IFS= read -r line; do
  if [[ $line =~ ^\[([^]]+)\]$ ]]; then repo="${BASH_REMATCH[1]}"; continue; fi
  [[ -z $repo || $repo =~ ^(options|local-cloud|platform)$ ]] && continue
  if [[ $line =~ ^Server[[:space:]]*=[[:space:]]*(https://[^[:space:]]+) ]]; then
    server="${BASH_REMATCH[1]//\$repo/$repo}"
    url="${server//\$arch/$OMARCHY_ARCH}/${repo}.db"
    if curl -fsSL --retry 3 -o "$work/repo.db" "$url"; then
      printf 'db %s %s\n' "$url" "$(sha256sum "$work/repo.db" | awk '{print $1}')" >>"$db_hashes_file"
    fi
    repo=""
  fi
done <"$effective_online_conf"
for fname in "${verified_bundle_names[@]}"; do
  printf 'bundle %s %s\n' "$fname" "${verified_bundle_hashes[$fname]}" >>"$db_hashes_file"
done

# Deterministic UUIDs & 1 MiB-aligned GPT disk (512 MiB FAT32 ESP + root).
det_uuid() { uuidgen --sha1 --namespace @dns --name "omarchy-tiny-cloud:${SOURCE_DATE_EPOCH}:${OMARCHY_ARCH}:${OMARCHY_CLOUD_VERSION}:${OMARCHY_CLOUD_FS}:$1"; }
disk_guid=$(det_uuid "gpt-disk")
esp_partuuid=$(det_uuid "gpt-esp")
root_partuuid=$(det_uuid "gpt-root")
root_fs_uuid=$(det_uuid "fs-root")
esp_vol_id=$(det_uuid "fs-esp" | tr -d '-' | cut -c1-8 | tr '[:lower:]' '[:upper:]')

echo "Creating ${OMARCHY_CLOUD_DISK_SIZE} (${OMARCHY_CLOUD_DISK_SIZE_MIB} MiB) UEFI GPT disk image (${OMARCHY_CLOUD_FS})"
truncate -s $((OMARCHY_CLOUD_DISK_SIZE_MIB * 1024 * 1024)) "$raw_disk"
sfdisk --quiet --label gpt "$raw_disk" <<SFDISK
label: gpt
label-id: $disk_guid
unit: sectors

start=2048, size=1048576, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=$esp_partuuid, name="OMARCHY-ESP"
start=1050624, type=$root_gpt_type, uuid=$root_partuuid, name="omarchy-root"
SFDISK

for i in $(seq 0 31); do [[ -b "/dev/loop$i" ]] || mknod -m 0660 "/dev/loop$i" b 7 "$i" 2>/dev/null || true; done
part_json=$(sfdisk --json "$raw_disk")
sector_size=$(jq -r '.partitiontable.sectorsize // 512' <<<"$part_json")
esp_loop=$(losetup --find --show \
  --offset "$(($(jq -r '.partitiontable.partitions[0].start' <<<"$part_json") * sector_size))" \
  --sizelimit "$(($(jq -r '.partitiontable.partitions[0].size' <<<"$part_json") * sector_size))" "$raw_disk")
root_loop=$(losetup --find --show \
  --offset "$(($(jq -r '.partitiontable.partitions[1].start' <<<"$part_json") * sector_size))" \
  --sizelimit "$(($(jq -r '.partitiontable.partitions[1].size' <<<"$part_json") * sector_size))" "$raw_disk")

mkfs.fat -F 32 -n EFI -i "$esp_vol_id" "$esp_loop" >/dev/null
esp_fs_uuid=$(blkid -s UUID -o value "$esp_loop")
mkdir -p "$mount_root"
if [[ $OMARCHY_CLOUD_FS == btrfs ]]; then
  mkfs.btrfs -q -f -L omarchy-root -U "$root_fs_uuid" "$root_loop"
  mount -o compress=zstd:3,noatime "$root_loop" "$mount_root"
else
  mkfs.ext4 -q -F -L omarchy-root -U "$root_fs_uuid" -E "hash_seed=$(det_uuid ext4-hash-seed)" -O ^metadata_csum_seed "$root_loop"
  mount -o noatime "$root_loop" "$mount_root"
fi
mkdir -p "$mount_root/boot"
mount -o umask=0077 "$esp_loop" "$mount_root/boot"

# Defer mkinitcpio/boot-splash hooks during pacstrap so initramfs builds once after config.
mkdir -p "$work/hooks"
for hook in 60-mkinitcpio-remove.hook 60-limine-mkinitcpio-remove-pre.hook 80-limine-efi-deploy.hook \
  90-limine-mkinitcpio-remove-post.hook 90-mkinitcpio-install.hook 90-omarchy-boot-splash.hook 91-omarchy-initcpio-rebuild.hook; do
  ln -s /dev/null "$work/hooks/$hook"
done

cloud_noextract="etc/pacman.d/hooks/60-mkinitcpio-remove.hook etc/pacman.d/hooks/90-mkinitcpio-install.hook usr/lib/snapper/plugins/20-omarchy-boot"
mkdir -p /var/cache/omarchy-cloud-target-pkg
pacstrap_conf="$work/pacman-pacstrap.conf"
sed "/^\[options\]/a CacheDir = /var/cache/omarchy-cloud-target-pkg/\nHookDir = $work/hooks/\nNoExtract = $cloud_noextract" \
  "$effective_online_conf" >"$pacstrap_conf"

pacman --config "$effective_online_conf" --noconfirm -Sy >/dev/null

# Assemble and validate final package list before pacstrap.
mapfile -t packages < <(grep -hv '^\s*#\|^\s*$' /builder/cloud-tiny.packages)
packages+=("$OMARCHY_CLOUD_KERNEL" "$OMARCHY_RUNTIME_PACKAGE" "$OMARCHY_SETTINGS_PACKAGE")
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  packages+=(chromium archlinuxarm-keyring)
  # shellcheck source=aarch64-package-filter.sh
  source /builder/aarch64-package-filter.sh
  mapfile -t packages < <(filter_aarch64_packages "$OMARCHY_CLOUD_KERNEL" "${packages[@]}")
else
  packages+=(google-chrome)
fi

if [[ $OMARCHY_MIRROR != edge ]]; then
  filtered_packages=()
  for pkg in "${packages[@]}"; do
    case "$pkg" in
    omarchy-tiny-status|omarchy-tiny-launcher)
      pacman --config "$effective_online_conf" -Si "$pkg" >/dev/null 2>&1 && filtered_packages+=("$pkg") ||
        echo "Note: skipping $pkg (not yet published on channel=${OMARCHY_MIRROR})"
      ;;
    *) filtered_packages+=("$pkg") ;;
    esac
  done
  packages=("${filtered_packages[@]}")
fi

missing_pkgs=()
for pkg in "${packages[@]}"; do
  pacman --config "$effective_online_conf" -Si "$pkg" >/dev/null 2>&1 || missing_pkgs+=("$pkg")
done
if (( ${#missing_pkgs[@]} > 0 )); then
  echo "ERROR: ${#missing_pkgs[@]} required cloud package(s) are not available for arch=${OMARCHY_ARCH} channel=${OMARCHY_MIRROR}:" >&2
  printf '  - %s\n' "${missing_pkgs[@]}" >&2
  exit 1
fi

echo "Pacstrapping ${#packages[@]} packages (${OMARCHY_ARCH}, kernel=${OMARCHY_CLOUD_KERNEL}, fs=${OMARCHY_CLOUD_FS})"
build_start_epoch=$(( $(date -u +%s) - 1 ))
pacstrap -C "$pacstrap_conf" -c -G -M "$mount_root" "${packages[@]}"
stop_image_gpg_agents
rm -rf "$mount_root/etc/pacman.d/gnupg"

awk '/^\[(platform|local-cloud)\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' "$channel_pacman_conf" |
  sed "/^\[options\]/a NoExtract = $cloud_noextract" >"$mount_root/etc/pacman.conf"
channel_core_server "$channel_pacman_conf" >"$mount_root/etc/pacman.d/mirrorlist"

root_opts="defaults,noatime"; root_pass=1
[[ $OMARCHY_CLOUD_FS == btrfs ]] && { root_opts="defaults,noatime,compress=zstd:3"; root_pass=0; }
cat >"$mount_root/etc/fstab" <<FSTAB
UUID=$root_fs_uuid  /      $OMARCHY_CLOUD_FS  $root_opts  0  $root_pass
UUID=$esp_fs_uuid   /boot  vfat               defaults,umask=0077  0  2
FSTAB

ln -sfn /usr/share/zoneinfo/UTC "$mount_root/etc/localtime"
printf 'LANG=en_US.UTF-8\n' >"$mount_root/etc/locale.conf"
printf 'KEYMAP=us\n' >"$mount_root/etc/vconsole.conf"
printf 'omarchy\n' >"$mount_root/etc/hostname"
if [[ -f $mount_root/etc/locale.gen ]] && grep -q '^#en_US.UTF-8 UTF-8' "$mount_root/etc/locale.gen"; then
  sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' "$mount_root/etc/locale.gen"
  arch-chroot "$mount_root" locale-gen >/dev/null
fi

# Install cloud configs, hooks, helpers, and systemd drop-ins.
install_cfg() { install -Dm"$1" "/configs/cloud/$2" "$mount_root/$3"; }
install_cfg 0644 cloud.cfg.d/99-omarchy.cfg                                        etc/cloud/cloud.cfg.d/99-omarchy.cfg
install_cfg 0644 mkinitcpio/zz-omarchy-cloud.conf                                  etc/mkinitcpio.conf.d/zz-omarchy-cloud.conf
install_cfg 0644 modules-load.d/vkms.conf                                          etc/modules-load.d/vkms.conf
install_cfg 0644 udev/70-omarchy-vkms.rules                                        etc/udev/rules.d/70-omarchy-vkms.rules
install_cfg 0644 udev/75-omarchy-cloud-network-fallback.rules                      etc/udev/rules.d/75-omarchy-cloud-network-fallback.rules
install_cfg 0644 logind.conf.d/90-omarchy-cloud.conf                               etc/systemd/logind.conf.d/90-omarchy-cloud.conf
install_cfg 0644 sysctl.d/90-omarchy-cloud.conf                                    etc/sysctl.d/90-omarchy-cloud.conf
install_cfg 0644 ssh/50-omarchy-cloud.conf                                         etc/ssh/sshd_config.d/50-omarchy-cloud.conf
install_cfg 0644 systemd/sshd.service.d/10-omarchy-cloud.conf                      etc/systemd/system/sshd.service.d/10-omarchy-cloud.conf
install_cfg 0644 profile.d/omarchy-cloud-path.sh                                   etc/profile.d/omarchy-cloud-path.sh
install_cfg 0644 environment.d/50-omarchy-cloud.conf                               etc/environment.d/50-omarchy-cloud.conf
install_cfg 0755 bin/omarchy-cloud-tiny-exec                                       usr/local/bin/omarchy-cloud-tiny-exec
install_cfg 0755 bin/omarchy-cloud-tiny-setup                                      usr/local/bin/omarchy-cloud-tiny-setup
install_cfg 0755 bin/omarchy-cloud-seal                                            usr/local/bin/omarchy-cloud-seal
install_cfg 0755 bin/omarchy-cloud-network-fallback                                usr/local/bin/omarchy-cloud-network-fallback
install_cfg 0755 bin/omarchy-cloud-boot-guard                                      usr/local/bin/omarchy-cloud-boot-guard
install_cfg 0644 systemd/omarchy-cloud-network-fallback.service                    etc/systemd/system/omarchy-cloud-network-fallback.service
install_cfg 0644 systemd/omarchy-cloud-tiny-setup.service                          etc/systemd/system/omarchy-cloud-tiny-setup.service
install_cfg 0644 systemd/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf etc/systemd/system/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf
install_cfg 0644 systemd/cloud-config.service.d/10-omarchy-cloud.conf              etc/systemd/system/cloud-config.service.d/10-omarchy-cloud.conf
install_cfg 0644 systemd/cloud-final.service.d/10-omarchy-cloud.conf               etc/systemd/system/cloud-final.service.d/10-omarchy-cloud.conf
install_cfg 0644 systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf etc/systemd/user/omarchy-tiny-headless.service.d/10-omarchy-cloud.conf
install_cfg 0644 pacman/hooks/95-omarchy-cloud-boot-guard.hook                     etc/pacman.d/hooks/95-omarchy-cloud-boot-guard.hook
install_cfg 0755 hooks/10-omarchy-cloud-boot-guard                                 etc/skel/.config/omarchy/hooks/pre-refresh-pacman.d/10-omarchy-cloud-boot-guard
install_cfg 0755 hooks/10-omarchy-cloud-boot-guard                                 root/.config/omarchy/hooks/pre-refresh-pacman.d/10-omarchy-cloud-boot-guard
install_cfg 0644 skel/foot.ini                                                     etc/skel/.local/state/omarchy/current/theme/foot.ini

# Let cloud-init own SSH host key generation (ed25519 + rsa).
arch-chroot "$mount_root" systemctl mask sshdgenkeys.service >/dev/null 2>&1 ||
  ln -sfn /dev/null "$mount_root/etc/systemd/system/sshdgenkeys.service"

# Write image-target manifest and run upstream Omarchy cloud profile setup when present.
install -d -m 0755 "$mount_root/var/lib/omarchy/image"
printf 'format=1\nplatform=%s\nprofile=cloud\n' "$image_target_platform" >"$mount_root/var/lib/omarchy/image/target"
if [[ -f "$mount_root/usr/share/omarchy/install/helpers/image-target.sh" ]] &&
   grep -q 'omarchy_image_is_cloud' "$mount_root/usr/share/omarchy/install/helpers/image-target.sh" &&
   [[ -x "$mount_root/usr/share/omarchy/bin/omarchy-apply-system" ]]; then
  arch-chroot "$mount_root" env OMARCHY_MIRROR="$OMARCHY_MIRROR" \
    /usr/share/omarchy/bin/omarchy-apply-system --defer-provisioning --first-install
  stop_image_gpg_agents
  rm -rf "$mount_root/etc/pacman.d/gnupg"
  grep -q '20-omarchy-boot' "$mount_root/etc/pacman.conf" ||
    sed -i "/^\[options\]/a NoExtract = $cloud_noextract" "$mount_root/etc/pacman.conf"
else
  install -d -m 0755 "$mount_root/etc/omarchy"
  printf 'cloud\n' >"$mount_root/etc/omarchy/profile"
fi

# Always ensure /etc/skel has Virtual-1 1920x1080@60 scale=1, PAM SSH PATH, and unlocked keyring.
if [[ -f "$mount_root/etc/skel/.config/hypr/monitors.lua" ]] &&
   ! grep -Eq '^[[:space:]]*hl\.monitor\([^)]*"Virtual-1"' "$mount_root/etc/skel/.config/hypr/monitors.lua"; then
  cat >>"$mount_root/etc/skel/.config/hypr/monitors.lua" <<'MONITORS'

-- Omarchy Tiny Cloud default for vkms virtual display (gliff --headless auto-resizes to client)
hl.monitor({ output = "Virtual-1", mode = "1920x1080@60", position = "0x0", scale = 1 })
hl.env("GDK_SCALE", "1")
MONITORS
fi
if [[ -f $mount_root/etc/security/pam_env.conf ]]; then
  grep -q '/usr/share/omarchy/bin' "$mount_root/etc/security/pam_env.conf" ||
    printf '\nPATH DEFAULT=@{HOME}/.local/state/omarchy/agent-accounts/bin:@{HOME}/.local/share/mise/shims:/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/share/omarchy/bin:@{HOME}/.local/bin\n' >>"$mount_root/etc/security/pam_env.conf"
  grep -q '^OMARCHY_PATH[[:space:]]' "$mount_root/etc/security/pam_env.conf" ||
    printf 'OMARCHY_PATH DEFAULT=/usr/share/omarchy\n' >>"$mount_root/etc/security/pam_env.conf"
fi
install -d -m 0755 "$mount_root/etc/skel/.local" "$mount_root/etc/skel/.local/share"
install -d -m 0700 "$mount_root/etc/skel/.local/share/keyrings"
printf '[keyring]\ndisplay-name=Default keyring\nctime=0\nmtime=0\nlock-on-idle=false\nlock-after=false\n' \
  >"$mount_root/etc/skel/.local/share/keyrings/Default_keyring.keyring"
printf 'Default_keyring' >"$mount_root/etc/skel/.local/share/keyrings/default"
chmod 0600 "$mount_root/etc/skel/.local/share/keyrings/Default_keyring.keyring" "$mount_root/etc/skel/.local/share/keyrings/default"

# Wire headless Omarchy Tiny user service (preferring upstream unit when present).
tiny_unit_target="/etc/systemd/user/omarchy-tiny-headless.service"
if [[ -f "$mount_root/usr/lib/systemd/user/omarchy-tiny-headless.service" ]]; then
  tiny_unit_target="/usr/lib/systemd/user/omarchy-tiny-headless.service"
elif [[ -f "$mount_root/usr/share/omarchy/default/systemd/user/omarchy-tiny-headless.service" ]]; then
  install -Dm0644 "$mount_root/usr/share/omarchy/default/systemd/user/omarchy-tiny-headless.service" "$mount_root$tiny_unit_target"
else
  install_cfg 0644 systemd/omarchy-tiny-headless.service etc/systemd/user/omarchy-tiny-headless.service
fi
install -d -m 0755 "$mount_root/etc/systemd/user/default.target.wants"
ln -sfn "$tiny_unit_target" "$mount_root/etc/systemd/user/default.target.wants/omarchy-tiny-headless.service"

# Deferred per-instance pacman keyring initialization on first boot.
install -m 0644 -o 0 -g 0 /dev/null "$mount_root/var/lib/omarchy/image/pacman-keyring"
if [[ -f "$mount_root/usr/share/omarchy/install/provisioning/omarchy-provision-hardware.service" ]]; then
  install -Dm0644 "$mount_root/usr/share/omarchy/install/provisioning/omarchy-provision-hardware.service" \
    "$mount_root/etc/systemd/system/omarchy-provision-hardware.service"
elif [[ ! -f "$mount_root/usr/lib/systemd/system/omarchy-provision-hardware.service" && ! -f "$mount_root/etc/systemd/system/omarchy-provision-hardware.service" ]]; then
  die "omarchy-provision-hardware.service missing from $OMARCHY_RUNTIME_PACKAGE"
fi

unit_exists() { [[ -f "$mount_root/usr/lib/systemd/system/$1" || -f "$mount_root/etc/systemd/system/$1" ]]; }
enable_required() { unit_exists "$1" || die "mandatory systemd unit missing: $1"; arch-chroot "$mount_root" systemctl enable "$1" >/dev/null; }

for unit in seatd.service systemd-networkd.service systemd-resolved.service systemd-timesyncd.service \
  sshd.service tailscaled.service qemu-guest-agent.service docker.socket systemd-oomd.service \
  omarchy-cloud-network-fallback.service omarchy-cloud-tiny-setup.service omarchy-provision-hardware.service \
  cloud-init-local.service cloud-config.service cloud-final.service; do
  enable_required "$unit"
done

ci_net=0
for unit in cloud-init-main.service cloud-init-network.service cloud-init.service; do
  unit_exists "$unit" && { arch-chroot "$mount_root" systemctl enable "$unit" >/dev/null; ci_net=$((ci_net + 1)); }
done
(( ci_net > 0 )) || die "no cloud-init network-stage systemd unit found"
unit_exists cloud-init-hotplugd.socket && arch-chroot "$mount_root" systemctl enable cloud-init-hotplugd.socket >/dev/null

for unit in greetd.service NetworkManager.service bluetooth.service cups.service cups.socket cups.path avahi-daemon.service ufw.service; do
  arch-chroot "$mount_root" systemctl disable "$unit" >/dev/null 2>&1 || true
done
ln -sfn /run/systemd/resolve/stub-resolv.conf "$mount_root/etc/resolv.conf"

# Validate kernel architecture/EFI-stub, build initramfs, and verify cloud driver matrix.
pe_coff_machine() {
  local f=$1 magic pe_off
  magic=$(dd if="$f" bs=1 count=2 status=none | od -An -tx1 | tr -d ' \n'); [[ $magic == 4d5a ]] || return 1
  pe_off=$(dd if="$f" bs=1 skip=60 count=4 status=none | od -An -tu4 | tr -d ' \n'); [[ $pe_off =~ ^[0-9]+$ ]] || return 1
  [[ $(dd if="$f" bs=1 skip="$pe_off" count=4 status=none | od -An -tx1 | tr -d ' \n') == 50450000 ]] || return 1
  dd if="$f" bs=1 skip="$((pe_off + 4))" count=2 status=none | od -An -tx2 | tr -d ' \n'
}

matched_kvers=()
for moddir in "$mount_root"/usr/lib/modules/*; do
  [[ -f "$moddir/vmlinuz" && -f "$moddir/pkgbase" && $(<"$moddir/pkgbase") == "$OMARCHY_CLOUD_KERNEL" ]] && matched_kvers+=("${moddir##*/}")
done
(( ${#matched_kvers[@]} == 1 )) || die "expected 1 kernel for '$OMARCHY_CLOUD_KERNEL', found: ${matched_kvers[*]:-none}"
image_kver="${matched_kvers[0]}"
image_pkgbase="$OMARCHY_CLOUD_KERNEL"
kernel_src="$mount_root/usr/lib/modules/$image_kver/vmlinuz"

if [[ $OMARCHY_ARCH == aarch64 ]]; then
  # shellcheck source=arm64-kernel-image.sh
  source /builder/arm64-kernel-image.sh
  is_raw_arm64_kernel_image "$kernel_src" || die "aarch64 kernel missing ARMd magic: $kernel_src"
fi
[[ $(pe_coff_machine "$kernel_src" || true) == "$expected_pe_machine" ]] || die "kernel PE architecture mismatch for $OMARCHY_ARCH"

cp "$kernel_src" "$mount_root/boot/vmlinuz-$image_pkgbase"
mkdir -p "$mount_root/etc/mkinitcpio.d"
printf "ALL_kver='/boot/vmlinuz-%s'\nPRESETS=('default')\ndefault_image='/boot/initramfs-%s.img'\n" "$image_pkgbase" "$image_pkgbase" \
  >"$mount_root/etc/mkinitcpio.d/${image_pkgbase}.preset"
arch-chroot "$mount_root" mkinitcpio -p "$image_pkgbase"
[[ -s "$mount_root/boot/initramfs-${image_pkgbase}.img" ]] || die "mkinitcpio produced no initramfs"

required_cloud_modules=(nvme ena gve virtio_blk virtio_scsi virtio_net hv_vmbus hv_storvsc hv_netvsc vkms "$OMARCHY_CLOUD_FS")
initrd_listing=$(arch-chroot "$mount_root" lsinitcpio "/boot/initramfs-${image_pkgbase}.img")
missing_modules=()
for req_mod in "${required_cloud_modules[@]}"; do
  mod_file=$(arch-chroot "$mount_root" modinfo -k "$image_kver" -F filename "$req_mod" 2>/dev/null | head -n1 || true)
  if [[ $mod_file == "(builtin)" ]]; then continue
  elif [[ $mod_file == /* ]]; then
    grep -Eq "(^|/)(${req_mod}|${req_mod//_/-})\.ko" <<<"$initrd_listing" || missing_modules+=("$req_mod (missing from initramfs)")
  else
    missing_modules+=("$req_mod (missing from kernel $image_kver)")
  fi
done
(( ${#missing_modules[@]} == 0 )) || die "missing required cloud kernel drivers: ${missing_modules[*]}"

# Install UEFI systemd-boot + removable fallback and boot entry.
arch-chroot "$mount_root" bootctl install --esp-path=/boot --no-variables
efi_fallback_path="$mount_root/boot/EFI/BOOT/$efi_fallback_name"
[[ -s $efi_fallback_path && $(pe_coff_machine "$efi_fallback_path" || true) == "$expected_pe_machine" ]] ||
  die "invalid or missing UEFI fallback /boot/EFI/BOOT/$efi_fallback_name"

kernel_cmdline="root=PARTUUID=${root_partuuid} rw rootfstype=${OMARCHY_CLOUD_FS} console=tty0 ${serial_consoles} omarchy.tiny"
mkdir -p "$mount_root/etc/kernel" "$mount_root/boot/loader/entries"
printf '%s\n' "$kernel_cmdline" >"$mount_root/etc/kernel/cmdline"
printf 'default omarchy-cloud.conf\ntimeout 1\nconsole-mode max\neditor no\n' >"$mount_root/boot/loader/loader.conf"
printf 'title   Omarchy Tiny Cloud\nlinux   /vmlinuz-%s\ninitrd  /initramfs-%s.img\noptions %s\n' \
  "$image_pkgbase" "$image_pkgbase" "$kernel_cmdline" >"$mount_root/boot/loader/entries/omarchy-cloud.conf"

# Pre-build ld.so.cache and scrub all per-instance state/secrets.
arch-chroot "$mount_root" ldconfig
stop_image_gpg_agents
rm -rf "$mount_root/etc/pacman.d/gnupg" "$mount_root/etc/ssh/ssh_host_"* "$mount_root/boot/loader/random-seed" \
  "$mount_root/var/lib/dbus/machine-id" "$mount_root/var/lib/systemd/random-seed" "$mount_root/var/lib/tailscale"/* \
  "$mount_root/var/lib/cloud"/* "$mount_root/var/cache/pacman/pkg"/* "$mount_root/var/cache/ldconfig/aux-cache" \
  "$mount_root/root/.ssh" "$mount_root/tmp"/* "$mount_root/var/tmp"/*

arch-chroot "$mount_root" passwd -l root >/dev/null
awk -F: '$2 == "" { exit 1 }' "$mount_root/etc/shadow" || die "/etc/shadow has an empty password field"
awk -F: '$3 >= 1000 && $3 < 65534 { exit 1 }' "$mount_root/etc/passwd" || die "/etc/passwd contains pre-baked human users"
: >"$mount_root/etc/machine-id"
chmod 0444 "$mount_root/etc/machine-id"

find "$mount_root/var/log" -mindepth 1 ! -name pacman.log -delete
if [[ -f "$mount_root/var/log/pacman.log" ]]; then
  log_ts=$(date -u -d "@$SOURCE_DATE_EPOCH" '+%Y-%m-%dT%H:%M:%S+0000')
  sed -i -E \
    -e "s|^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}\]|[$log_ts]|" \
    -e "s|$work|/tmp/omarchy-cloud-build|g" \
    -e "s|Running '/usr/bin/pacman --disable-sandbox |Running 'pacman |" \
    "$mount_root/var/log/pacman.log"
fi

# Reproducibility mtime clamp + /etc/.updated & /var/.updated stamps.
(umask 022; touch -m -d "@$SOURCE_DATE_EPOCH" "$mount_root/usr/lib/clock-epoch")
cutoff=$SOURCE_DATE_EPOCH; (( build_start_epoch > cutoff )) && cutoff=$build_start_epoch
find "$mount_root" -xdev -depth -newermt "@$cutoff" -exec touch -h -m -d "@$SOURCE_DATE_EPOCH" {} +
usr_mtime_nsec=$(stat -c '%Y000000000' "$mount_root/usr")
for stamp in "$mount_root/etc/.updated" "$mount_root/var/.updated"; do
  printf 'TIMESTAMP_NSEC=%s\n' "$usr_mtime_nsec" >"$stamp"
  chmod 0644 "$stamp"
  touch -r "$mount_root/usr" "$stamp"
done

fstrim -v "$mount_root" 2>/dev/null || true
fstrim -v "$mount_root/boot" 2>/dev/null || true
sync
umount "$mount_root/boot"
umount -R "$mount_root"

# Verify filesystems and GPT table before publishing.
if [[ $OMARCHY_CLOUD_FS == ext4 ]]; then
  e2fsck_rc=0; e2fsck -f -p "$root_loop" || e2fsck_rc=$?
  (( e2fsck_rc <= 1 )) || die "e2fsck failed (rc=$e2fsck_rc)"
else
  btrfs check --readonly "$root_loop" >/dev/null
fi
fsck_fat_rc=0; fsck.fat -a "$esp_loop" >/dev/null 2>&1 || fsck_fat_rc=$?
(( fsck_fat_rc <= 1 )) || die "fsck.fat -a failed (rc=$fsck_fat_rc)"
fsck.fat -n "$esp_loop" >/dev/null
losetup -d "$esp_loop"; esp_loop=""
losetup -d "$root_loop"; root_loop=""
sfdisk --verify "$raw_disk" >/dev/null

image_filename="omarchy-tiny-cloud-${OMARCHY_CLOUD_VERSION}-${OMARCHY_ARCH}.raw"
out_image="/out/$image_filename"
mv -f "$raw_disk" "$out_image"
image_sha=$(sha256sum "$out_image" | awk '{print $1}')
printf '%s  %s\n' "$image_sha" "$image_filename" >"${out_image}.sha256"

{
  printf 'commit=%s\n' "$OMARCHY_ISO_COMMIT"
  [[ -d /omarchy-source ]] && printf 'local_omarchy_commit=%s\n' "${OMARCHY_LOCAL_OMARCHY_COMMIT:-$(git -c safe.directory='*' -C /omarchy-source rev-parse HEAD 2>/dev/null || echo unknown)}"
  [[ -d /omarchy-pkgs ]] && printf 'local_pkgs_commit=%s\n' "${OMARCHY_LOCAL_PKGS_COMMIT:-$(git -c safe.directory='*' -C /omarchy-pkgs rev-parse HEAD 2>/dev/null || echo unknown)}"
  printf 'channel=%s\nref=%s\narch=%s\nversion=%s\nkernel=%s\nkernel_version=%s\nfilesystem=%s\ndisk_size=%s\nsource_date_epoch=%s\nsha256=%s\n' \
    "$OMARCHY_MIRROR" "$OMARCHY_CLOUD_REF" "$OMARCHY_ARCH" "$OMARCHY_CLOUD_VERSION" \
    "$image_pkgbase" "$image_kver" "$OMARCHY_CLOUD_FS" "$OMARCHY_CLOUD_DISK_SIZE" "$SOURCE_DATE_EPOCH" "$image_sha"
  cat "$db_hashes_file"
} >"${out_image}.buildinfo"

[[ -n $HOST_UID && -n $HOST_GID ]] && chown "$HOST_UID:$HOST_GID" "$out_image" "${out_image}.sha256" "${out_image}.buildinfo"
echo "Cloud image ready: $out_image (sha256=$image_sha)"
