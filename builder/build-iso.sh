#!/bin/bash

set -e

export TZ=UTC LC_ALL=C.UTF-8
if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
  if [[ ! $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]]; then
    echo "ERROR: SOURCE_DATE_EPOCH must be a non-negative integer (got '$SOURCE_DATE_EPOCH')" >&2
    exit 1
  fi
else
  SOURCE_DATE_EPOCH=$(date +%s)
fi
export SOURCE_DATE_EPOCH

OMARCHY_ISO_REF="${OMARCHY_ISO_REF:-quattro}"
OMARCHY_MIRROR="${OMARCHY_MIRROR:-stable}"
OMARCHY_ARCH="${OMARCHY_ARCH:-x86_64}"
# A Snapdragon image (--snapdragon) is the aarch64 image plus what only the
# Snapdragon laptops need: the live UKI with their device trees, the Qualcomm
# firmware and its tools, and every OEM's signed firmware package, over 1 GiB.
# The plain aarch64 image, for NVIDIA and Raspberry Pi boards, carries none of it.
OMARCHY_SNAPDRAGON="${OMARCHY_SNAPDRAGON:-}"
# A CIX Sky1 image (--cix) boots linux-omarchy-cix for Radxa Orion O6 / O6N and
# keeps board-specific display handoff, CMA/clock flags, and Mali firmware off
# the plain aarch64 image while Sky1 remains out-of-tree.
OMARCHY_CIX="${OMARCHY_CIX:-}"
if [[ -n $OMARCHY_CIX ]]; then
  OMARCHY_KERNEL="${OMARCHY_KERNEL:-linux-omarchy-cix}"
else
  OMARCHY_KERNEL="${OMARCHY_KERNEL:-linux-omarchy}"
fi
# profiledef.sh reads these in the mkarchiso environment.
export OMARCHY_ARCH OMARCHY_KERNEL OMARCHY_OEM_INSTALL OMARCHY_PRESET OMARCHY_FAST_COMPRESSION OMARCHY_THOR

# A step that fails must fail the build wherever it runs: errexit misses it in
# an `if`, behind `||`, and in a hardware layer the build can do without. What
# is noted here fails the build at the end. Bash runs the function for every
# command it cannot find, in every bash script under this one; inside a chroot
# there is no such file, and builder/pacstrap-shim judges what runs there.
export OMARCHY_SWALLOWED_ERRORS=/tmp/omarchy-swallowed-errors
: >"$OMARCHY_SWALLOWED_ERRORS"
chmod 666 "$OMARCHY_SWALLOWED_ERRORS" # --local-source runs makepkg as a user
command_not_found_handle() {
  echo "${BASH_SOURCE[1]:-bash}: line ${BASH_LINENO[0]:-0}: $1: command not found" >&2
  [[ ! -f $OMARCHY_SWALLOWED_ERRORS ]] || echo "${BASH_SOURCE[1]:-bash}: $1: command not found" >>"$OMARCHY_SWALLOWED_ERRORS"
  return 127
}
export -f command_not_found_handle
fail_on_swallowed_errors() {
  [[ ! -s $OMARCHY_SWALLOWED_ERRORS ]] && return 0
  echo "ERROR: the build went on after these failures:" >&2
  sort "$OMARCHY_SWALLOWED_ERRORS" | uniq -c >&2
  return 1
}
export PATH="/builder/pacstrap-shim:$PATH"

# shellcheck source=SCRIPTDIR/node-release.sh
source /builder/node-release.sh
# shellcheck source=SCRIPTDIR/arm64-kernel-image.sh
source /builder/arm64-kernel-image.sh
# shellcheck source=SCRIPTDIR/archiso-aarch64-mkinitcpio.sh
source /builder/archiso-aarch64-mkinitcpio.sh
# shellcheck source=SCRIPTDIR/iso-partition-table.sh
source /builder/iso-partition-table.sh
# shellcheck source=SCRIPTDIR/grub-platform.sh
source /builder/grub-platform.sh
# shellcheck source=SCRIPTDIR/try-kernel.sh
source /builder/try-kernel.sh
# shellcheck source=SCRIPTDIR/boot-menu-theme.sh
source /builder/boot-menu-theme.sh
# shellcheck source=SCRIPTDIR/required-packages.sh
source /builder/required-packages.sh

# The online pacman configuration drives every package download below: one per
# architecture and channel. On aarch64 it points at Omarchy's aarch64
# repository and its mirror of Arch Linux ARM in the build's channel, and at a
# package bundle mounted at /packages first when there is one.
case "$OMARCHY_ARCH" in
  x86_64)
    online_pacman_conf="/configs/pacman-online-${OMARCHY_MIRROR}.conf"
    ;;
  aarch64)
    online_pacman_conf="/configs/pacman-online-aarch64-${OMARCHY_MIRROR}.conf"
    # Each aarch64 variant boots one fixed kernel: linux-omarchy-cix on --cix,
    # linux-omarchy everywhere else.
    if [[ -n $OMARCHY_CIX ]]; then
      if [[ $OMARCHY_KERNEL != linux-omarchy-cix ]]; then
        echo "ERROR: CIX builds boot linux-omarchy-cix (got '$OMARCHY_KERNEL')" >&2
        exit 1
      fi
    elif [[ $OMARCHY_KERNEL != linux-omarchy ]]; then
      echo "ERROR: aarch64 builds boot linux-omarchy (got '$OMARCHY_KERNEL')" >&2
      exit 1
    fi
    if [[ -d /packages && ! -f /packages/SHA256SUMS ]]; then
      echo "ERROR: the package bundle mounted at /packages needs a SHA256SUMS" >&2
      exit 1
    fi
    if [[ ! -f $online_pacman_conf ]]; then
      echo "ERROR: aarch64 builds use the stable, rc or edge channel (got '$OMARCHY_MIRROR')" >&2
      exit 1
    fi
    ;;
  *)
    echo "ERROR: unsupported OMARCHY_ARCH: $OMARCHY_ARCH" >&2
    exit 1
    ;;
esac
if [[ -n $OMARCHY_SNAPDRAGON && $OMARCHY_ARCH != aarch64 ]]; then
  echo "ERROR: a Snapdragon image is an aarch64 image (got '$OMARCHY_ARCH')" >&2
  exit 1
fi
if [[ -n $OMARCHY_CIX && $OMARCHY_ARCH != aarch64 ]]; then
  echo "ERROR: a CIX image is an aarch64 image (got '$OMARCHY_ARCH')" >&2
  exit 1
fi
if [[ -n $OMARCHY_SNAPDRAGON && -n $OMARCHY_CIX ]]; then
  echo "ERROR: OMARCHY_SNAPDRAGON and OMARCHY_CIX cannot be combined" >&2
  exit 1
fi

# Edge, dev, and local-source ISOs install the dev packages explicitly. Those
# package recipes track the quattro branch. This avoids relying on pacman's
# provides=omarchy resolution and shows the real package names being tested in
# the offline mirror and target install. Every other ref, the default quattro
# build included, installs the published omarchy packages.
case "$OMARCHY_ISO_REF" in
  edge|dev|local)
    : "${OMARCHY_RUNTIME_PACKAGE:=omarchy-dev}"
    : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings-dev}"
    ;;
  *)
    : "${OMARCHY_RUNTIME_PACKAGE:=omarchy}"
    : "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings}"
    ;;
esac
: "${OMARCHY_NVIM_PACKAGE:=omarchy-nvim}"
export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
# The ones --local-source builds from the mounted checkouts, all three unless
# OMARCHY_LOCAL_PACKAGES names fewer; the others come from the channel. The
# release rehearsal (--rehearsal) builds only the pinned omarchy and
# omarchy-settings (and omarchy-boot-systemd, released with them), and takes
# omarchy-nvim as published, as a release does.
# The image boots through Limine's stack: on x86_64 the omarchy-boot package,
# on aarch64 its packages by name. UEFI installs swap it for
# omarchy-boot-systemd. A pkgs checkout that has them builds them with the
# runtime that depends on them.
boot_stack_packages=""
if [[ -d /omarchy-pkgs/pkgbuilds/omarchy-boot-systemd ]]; then
  case $OMARCHY_ARCH in
    x86_64) boot_stack_packages=" omarchy-boot omarchy-boot-systemd" ;;
    aarch64) boot_stack_packages=" omarchy-boot-systemd" ;;
  esac
fi
read -ra local_packages <<<"${OMARCHY_LOCAL_PACKAGES:-$OMARCHY_SETTINGS_PACKAGE $OMARCHY_RUNTIME_PACKAGE $OMARCHY_NVIM_PACKAGE$boot_stack_packages}"
export OMARCHY_LOCAL_PACKAGES="${local_packages[*]}"
# The runtime and settings packages come from one commit and are released in
# lockstep, so a build makes both from source; omarchy-nvim may come from the
# channel. Only these three can be built here.
for local_package_name in "$OMARCHY_RUNTIME_PACKAGE" "$OMARCHY_SETTINGS_PACKAGE"; do
  [[ " $OMARCHY_LOCAL_PACKAGES " == *" $local_package_name "* ]] ||
    { echo "ERROR: OMARCHY_LOCAL_PACKAGES must name $OMARCHY_RUNTIME_PACKAGE and $OMARCHY_SETTINGS_PACKAGE (got '$OMARCHY_LOCAL_PACKAGES')" >&2; exit 1; }
done
for local_package_name in "${local_packages[@]}"; do
  case $local_package_name in
    "$OMARCHY_RUNTIME_PACKAGE" | "$OMARCHY_SETTINGS_PACKAGE" | "$OMARCHY_NVIM_PACKAGE") ;;
    omarchy-boot | omarchy-boot-systemd) [[ " $boot_stack_packages " == *" $local_package_name "* ]] || { echo "ERROR: this $OMARCHY_ARCH build can't build $local_package_name" >&2; exit 1; } ;;
    *) echo "ERROR: OMARCHY_LOCAL_PACKAGES names $local_package_name, which this build does not install" >&2; exit 1 ;;
  esac
done

# pacman 7 sandboxes its downloads with Landlock and fails every sync on a
# kernel without it (Namespace's AmpereOne arm64 machines): "restricting
# filesystem access failed because Landlock is not supported by the kernel".
# There, every pacman in this container (pacstrap's too) runs with
# --disable-sandbox, which pacman provides for exactly this. A wrapper rather
# than DisableSandbox in a config: pacman-offline.conf ships on the ISO.
# The LSM list is only served by securityfs, which a container leaves
# unmounted: /sys/kernel/security is empty there even when the kernel has
# Landlock, and every pacman would be wrapped for nothing. The build container
# is privileged, so mount securityfs when the list is missing before asking.
pacman_landlock() {
  local lsm=/sys/kernel/security/lsm
  if [[ ! -r $lsm ]] && command -v mount >/dev/null 2>&1; then
    mount -t securityfs securityfs "${lsm%/lsm}" 2>/dev/null || true
  fi
  grep -qw landlock "$lsm" 2>/dev/null
}
# pacman_sandbox is set while pacman keeps its Landlock sandbox: without it
# pacman runs a configured XferCommand unprivileged, and curl then cannot
# write its output (the sync directory), so add_curl_xfer_command is only
# used with the sandbox.
pacman_sandbox=1
if ! pacman_landlock; then
  pacman_sandbox=
  echo "No Landlock in this kernel: pacman runs with --disable-sandbox in this container"
  printf '#!/bin/sh\nexec /usr/bin/pacman --disable-sandbox "$@"\n' >/usr/local/bin/pacman
  chmod +x /usr/local/bin/pacman
  hash -r
fi
# The aarch64 build host's mirror link can stall mid-download, where pacman's
# own downloader fails the transfer; curl retries and resumes the same file.
add_curl_xfer_command() {
  sed -i '/^\[options\]/a XferCommand = /usr/bin/curl --connect-timeout 30 --speed-limit 1000 --speed-time 120 --retry 8 --retry-delay 2 --retry-all-errors -L -C - -f -o %o %u' "$1"
}

# Packages installed into the Arch container used to build the ISO.
pacman-key --init
# The [core] server of an online configuration: the build channel's Omarchy
# mirror, which the build container installs its own tools from.
channel_core_server() {
  local server
  server=$(awk '/^\[core\]$/ { getline server; print server; exit }' "$1")
  if [[ $server != "Server = https://"*"mirror.omarchy.org/"* ]]; then
    echo "ERROR: no Omarchy mirror for [core] in $1" >&2
    return 1
  fi
  printf '%s\n' "$server"
}

# Only --local-source builds packages inside the container; normal builds skip
# makepkg, go, imagemagick and the neovim/node/tree-sitter toolchain.
local_build_packages=()
if [[ -d /omarchy-source && -d /omarchy-pkgs ]]; then
  local_build_packages+=(git sudo base-devel go imagemagick)
  if [[ " $OMARCHY_LOCAL_PACKAGES " == *" $OMARCHY_NVIM_PACKAGE "* ]]; then
    local_build_packages+=(neovim nodejs npm tree-sitter-cli)
  fi
fi

if [[ $OMARCHY_ARCH == aarch64 ]]; then
  channel_pacman_conf=$online_pacman_conf
  online_pacman_conf=/tmp/pacman-online-aarch64.conf
  if [[ -d /packages ]]; then
    # The platform bundle is the [platform] repo for this build. Verify it and
    # index it before pacman first consults it.
    if ! (cd /packages && sha256sum --check --strict --quiet SHA256SUMS); then
      echo "ERROR: package bundle checksum verification failed" >&2
      exit 1
    fi
    bundle_index=/tmp/packages-index
    rm -rf "$bundle_index"; mkdir -p "$bundle_index"
    # repo-add writes next to the archives, but /packages is read-only. Index a
    # symlink farm instead and serve the repo through it.
    for archive in /packages/*.pkg.tar.*; do
      [[ $archive == *.sig ]] && continue
      ln -s "$archive" "$bundle_index/${archive##*/}"
    done
    repo-add -q "$bundle_index/platform.db.tar.gz" "$bundle_index"/*.pkg.tar.* 2>/dev/null || \
      repo-add "$bundle_index/platform.db.tar.gz" "$bundle_index"/*.pkg.tar.*
    sed "s|^Server = file:///packages$|Server = file://$bundle_index|" "$channel_pacman_conf" > "$online_pacman_conf"
  else
    # No bundle, so no [platform] repo: pacman refuses a repo it cannot sync.
    awk '/^\[platform\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' \
      "$channel_pacman_conf" > "$online_pacman_conf"
  fi

  # The container image arrives pointed at Arch Linux ARM's own mirrors. Its
  # packages come from the same place the ISO's do: Omarchy's mirror of them.
  channel_core_server "$online_pacman_conf" >/etc/pacman.d/mirrorlist || exit 1
  sed -i -E 's/^#?ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 16/' /etc/pacman.conf
  # The container's own tool install syncs from the same Omarchy mirrors as the
  # ISO's packages: both download through curl when the sandbox can run it.
  if [[ -n $pacman_sandbox ]]; then
    add_curl_xfer_command /etc/pacman.conf
    add_curl_xfer_command "$online_pacman_conf"
  fi
  pacman --noconfirm -Sy --needed archlinuxarm-keyring
  pacman-key --populate archlinuxarm
  # Arch Linux ARM does not publish archiso. Install its runtime dependencies
  # and run the repository's pinned submodule copy, patched for arm64-efi GRUB.
  # Databases were just synced above; -Su --needed skips redundant DB syncs and
  # avoids reinstalling already-current packages like e2fsprogs.
  pacman --noconfirm -Su --needed \
    arch-install-scripts dosfstools e2fsprogs libarchive libisoburn \
    mtools squashfs-tools gcc xxhash b3sum diffutils patch jq grub btrfs-progs python \
    "${local_build_packages[@]}"
  mkarchiso_command=/tmp/mkarchiso-aarch64
  cp /archiso/archiso/mkarchiso "$mkarchiso_command"
  patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-v87-aarch64-grub.patch
  # A Snapdragon laptop boots the live system from a UKI built into /boot;
  # carry it onto the ISO beside the kernel when the build made one.
  patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-v87-aarch64-boot-efi.patch
  chmod 0755 "$mkarchiso_command"
else
  # The container's own tools come from the channel's Omarchy mirror too; the
  # image's mirrors stay after it as the fallback the online configuration
  # reaches through its Include.
  core_server=$(channel_core_server "$online_pacman_conf") || exit 1
  sed -i "1i $core_server" /etc/pacman.d/mirrorlist
  sed -i -E 's/^#?ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 16/' /etc/pacman.conf
  pacman --noconfirm -Sy --needed archlinux-keyring
  # Full upgrade, not just -Sy: the pinned container can fall behind the mirror
  # it installs from. A plain -Sy install is then a partial upgrade — new packages
  # can link against a glibc the container doesn't have yet.
  pacman --noconfirm -Syu archiso gcc xxhash b3sum diffutils jq grub imagemagick terminus-font btrfs-progs python patch "${local_build_packages[@]}"
  # The x86_64 ISO gets a valid GPT, as the aarch64 one has
  # (builder/archiso-valid-gpt.patch says why).
  mkarchiso_command=/tmp/mkarchiso-x86_64
  cp "$(command -v mkarchiso)" "$mkarchiso_command"
  patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-valid-gpt.patch
  # mkarchiso relies on unsorted readdir() order for modalias.gz (find ... -quit)
  # and efiboot.img (mcopy -s), which differs between XFS and ext4 build hosts.
  patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-reproducible-order.patch
  chmod 0755 "$mkarchiso_command"
fi

# xorriso preserves source file mtimes newer than SOURCE_DATE_EPOCH, and
# mkarchiso writes arch/grubenv and boot/*.uuid right before _build_iso_image.
# Clamp every entry in isofs_dir immediately before xorriso runs.
if [[ $(grep -cFx '    _msg_info "Creating ISO image..."' "$mkarchiso_command") != 1 ]]; then
  echo "ERROR: $mkarchiso_command missing _build_iso_image anchor for mtime clamp" >&2
  exit 1
fi
sed -i 's|^    _msg_info "Creating ISO image..."$|    find "${isofs_dir}" -newermt "@${SOURCE_DATE_EPOCH}" -exec touch -h -m -d "@${SOURCE_DATE_EPOCH}" {} +\n&|' "$mkarchiso_command"

# The root image writer (builder/omarchy-image-write.c): build-root-image.sh
# seals the image with it below, and the live root ships it to write the image
# at install time. The container's libzstd is the one the
# live root gets. Built with Arch's own package flags (FORTIFY_SOURCE=3, stack
# clash protection, CET, full RELRO), like every other binary in the live root.
# Speed flags would not matter: the time is in libzstd and libc, which pick
# their code for the CPU at run time (-O2, Arch's flags and -O3 -march=native
# -flto all measure 0.78 s on the root image).
(
  # shellcheck source=/dev/null # Arch's, in the builder container
  source /etc/makepkg.conf
  # shellcheck disable=SC2086,SC2154 # makepkg.conf sets the flag lists, which are meant to split
  gcc -std=gnu11 $CFLAGS -Wall -Wextra -pthread $LDFLAGS \
    -o /usr/local/bin/omarchy-image-write /builder/omarchy-image-write.c -lzstd
) &
image_write_gcc_pid=$!

# Pre-import the omarchy signing key (so pacman trusts our [omarchy] repo
# during the build without keyserver lookups).
pacman-key --add /builder/omarchy.gpg
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571

# omarchy-keyring is needed inside the offline mirror too; its post_install
# scriptlet already runs pacman-key --populate omarchy.
pacman --config "$online_pacman_conf" --noconfirm -Sy omarchy-keyring
wait "$image_write_gcc_pid"

# Probe whether a mkfs.btrfs binary builds byte-identical --rootdir --subvol
# images under SOURCE_DATE_EPOCH and DETERMINISTIC_SEED=1, including
# multi-extent zstd compression and fallocate() unwritten extents. The first
# image is built on 1 CPU, where zra_start() starts no workers, and the two
# parallel ones have to match it.
mkfs_btrfs_subvol_reproducible() {
  local bin=$1 d affinity rc=1
  local -a args=(
    -q -U 00000000-0000-5000-8000-000000000001
    --shrink --subvol rw:sub --compress zstd:1
  )
  # Match zra_start()'s sched_getaffinity() check rather than quota-capped nproc.
  affinity=$(taskset -cp "$$" 2>/dev/null) || return 1
  affinity=${affinity##*: }
  [[ $affinity =~ ^[0-9]+([-,][0-9]+)*$ ]] || return 1
  if [[ $affinity != *[-,]* ]]; then
    echo "Note: CPU affinity is single-CPU ($affinity); parallel zstd is inactive, probing serial reproducibility only" >&2
  fi
  d=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-mkfs-btrfs-probe.XXXXXX") || return 1
  [[ -n $d ]] || return 1
  if mkdir -p "$d/root/sub" \
     && printf 'probe\n' >"$d/root/sub/f" \
     && printf '%262144s' '' >"$d/root/sub/compressible" \
     && fallocate -l 2M "$d/root/sub/prealloc" \
     && touch -d '@1700000000' "$d/root/sub/f" "$d/root/sub/compressible" "$d/root/sub/prealloc" "$d/root/sub" "$d/root" \
     && SOURCE_DATE_EPOCH=1700000000 DETERMINISTIC_SEED=1 taskset -c "${affinity%%[-,]*}" "$bin" --rootdir "$d/root" "${args[@]}" "$d/serial.img" >/dev/null 2>&1 \
     && SOURCE_DATE_EPOCH=1700000000 DETERMINISTIC_SEED=1 "$bin" --rootdir "$d/root" "${args[@]}" "$d/parallel1.img" >/dev/null 2>&1 \
     && SOURCE_DATE_EPOCH=1700000000 DETERMINISTIC_SEED=1 "$bin" --rootdir "$d/root" "${args[@]}" "$d/parallel2.img" >/dev/null 2>&1 \
     && cmp -s "$d/serial.img" "$d/parallel1.img" \
     && cmp -s "$d/serial.img" "$d/parallel2.img"; then
    rc=0
  fi
  rm -rf "$d" || return 1
  return "$rc"
}

# Build a temporary mkfs.btrfs carrying upstream commit c0cf3e3d, for
# reproducible --subvol support, and the parallel zstd compression no
# btrfs-progs release has. Used solely inside this builder container; never
# shipped in the ISO.
ensure_reproducible_mkfs_btrfs() {
  echo "Building mkfs.btrfs v7.3 + c0cf3e3d + parallel zstd for this ISO build"
  pacman --noconfirm -S --needed make pkgconf
  local build_dir tarball_url tarball_sha256
  tarball_url="https://www.kernel.org/pub/linux/kernel/people/kdave/btrfs-progs/btrfs-progs-v7.3.tar.xz"
  tarball_sha256="d37b63403d25fe025704c758e6a3da0979ae50c30c5f02aa78e4410e7b346e3a"
  build_dir=$(mktemp -d /tmp/omarchy-btrfs-progs.XXXXXX)
  (
    set -euo pipefail
    trap 'rm -rf "$build_dir"' EXIT
    cd "$build_dir"
    curl -fsSL --retry 3 --retry-delay 2 "$tarball_url" -o btrfs-progs.tar.xz
    printf '%s  btrfs-progs.tar.xz\n' "$tarball_sha256" | sha256sum -c -
    tar -xf btrfs-progs.tar.xz
    cd btrfs-progs-v7.3
    patch -p1 --batch --forward --fuzz=0 </builder/btrfs-progs-v7.3-reproducible-subvol.patch
    patch -p1 --batch --forward --fuzz=0 </builder/btrfs-progs-v7.3-parallel-zstd.patch
    # Autoconf probes optional commands (hostname, sh) that are absent in the
    # container; keep those feature probes out of OMARCHY_SWALLOWED_ERRORS.
    unset -f command_not_found_handle
    unset OMARCHY_SWALLOWED_ERRORS
    ./configure --disable-documentation --disable-python --disable-convert --disable-zoned --disable-libudev --quiet >configure.log 2>&1 || { cat configure.log >&2; exit 1; }
    make -j"$(nproc)" mkfs.btrfs >make.log 2>&1 || { cat make.log >&2; exit 1; }
    install -m 755 mkfs.btrfs /tmp/mkfs.btrfs
  )
  if ! mkfs_btrfs_subvol_reproducible /tmp/mkfs.btrfs; then
    echo "ERROR: built /tmp/mkfs.btrfs failed reproducible --subvol probe" >&2
    exit 1
  fi
  export OMARCHY_MKFS_BTRFS=/tmp/mkfs.btrfs
}

ensure_reproducible_mkfs_btrfs

# Put OPR first in the container too so makepkg resolves the same overrides
# as the online installer configuration.
if ! grep -q '^\[omarchy\]' /etc/pacman.conf; then
  opr_section=$(awk '/^\[omarchy\]/,/^$/' "$online_pacman_conf")
  awk -v opr="$opr_section" '/^\[core\]/ { print opr; print "" } { print }' \
    /etc/pacman.conf >/tmp/pacman-opr-first.conf
  install -m 644 /tmp/pacman-opr-first.conf /etc/pacman.conf
  rm -f /tmp/pacman-opr-first.conf
fi

# Build locations. Keep the full offline mirror cache outside airootfs so
# mkarchiso does not copy gigabytes of packages that customize_airootfs.sh
# would immediately delete; only the shipped subset is staged into airootfs.
build_cache_dir=/var/cache
offline_mirror_dir=/var/cache/omarchy-offline-cache/mirror/offline
mkdir -p "$build_cache_dir" "$offline_mirror_dir"

# Seed from the official Arch releng profile.
cp -R /archiso/configs/releng/* "$build_cache_dir/"
rm "$build_cache_dir/airootfs/etc/motd"

# We rely on the global CDN; drop reflector.
rm -rf "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/reflector.service"
rm -rf "$build_cache_dir/airootfs/etc/systemd/system/reflector.service.d"
rm -rf "$build_cache_dir/airootfs/etc/xdg/reflector"

# The live installer never configures Wi-Fi or cellular modems (and
# customize_airootfs.sh strips radio firmware); drop iwd and ModemManager from
# live boot so they do not burn CPU or I/O before the greeter. Try Omarchy and
# installed systems keep their own service enablement in omarchy-root.
rm -rf "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/iwd.service"
rm -rf "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/ModemManager.service"

# The live ISO's /etc/pacman.conf only enables the bundled [offline] repo with
# SigLevel = Never, and both the installed system (omarchy-target-keyring-early)
# and Try Omarchy build their own keyrings. Drop archiso's pacman-init.service
# from live boot so gpg key generation and --populate never burn CPU beside
# omarchy-luks-calibrate.service or an uncached luksFormat. Leave the unit file
# unmasked so `systemctl start pacman-init` still works on demand.
rm -rf "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/pacman-init.service"

# Bring in our archiso profile additions.
cp -R /configs/* "$build_cache_dir/"
install -Dm755 /usr/local/bin/omarchy-image-write "$build_cache_dir/airootfs/usr/local/bin/omarchy-image-write"
mkdir -p "$build_cache_dir/airootfs/usr/share/omarchy-iso"
echo "$OMARCHY_MIRROR" > "$build_cache_dir/airootfs/root/omarchy_mirror"
echo "$OMARCHY_ISO_REF" > "$build_cache_dir/airootfs/root/omarchy_iso_ref"
echo "$OMARCHY_ARCH" > "$build_cache_dir/airootfs/root/omarchy_arch"
if [[ ${OMARCHY_OEM_INSTALL:-} == "1" ]]; then
  touch "$build_cache_dir/airootfs/usr/share/omarchy-iso/oem-install"
fi
# A preset ISO (--preset): the configurator takes the answers presets/<code>.json
# gives instead of asking, and the orchestrator hands its region to the target.
if [[ -f /preset.json ]]; then
  cp /preset.json "$build_cache_dir/airootfs/usr/share/omarchy-iso/preset.json"
fi
# The OEM's own bundle (--oem-config), as builder/oem-bundle.py checked and laid
# it out: the installer hands its agreement to first-boot setup.
rm -rf "$build_cache_dir/airootfs/usr/share/omarchy-iso/oem"
if [[ -d /oem ]]; then
  cp -R /oem "$build_cache_dir/airootfs/usr/share/omarchy-iso/oem"
fi
# The kernel the installer puts on the target: the image's own on aarch64,
# empty on x86_64, where the installer picks per machine.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  echo "$OMARCHY_KERNEL" > "$build_cache_dir/airootfs/root/omarchy_kernel"
else
  : > "$build_cache_dir/airootfs/root/omarchy_kernel"
fi

# The live kernel's archiso initramfs. x86_64 also keeps linux-t2's, which
# GRUB boots on a Mac (configs/grub/grub.cfg).
cp "/builder/${OMARCHY_KERNEL}.preset" "$build_cache_dir/airootfs/etc/mkinitcpio.d/${OMARCHY_KERNEL}.preset"
if [[ -n ${OMARCHY_THOR:-} && $OMARCHY_ARCH == aarch64 ]]; then
  # Jetson AGX Thor: the unified image also boots raytone-thor-linux (Jetson AGX
  # Thor) live; its archiso initramfs has a preset and config of its own.
  cp /builder/raytone-thor-linux.preset "$build_cache_dir/airootfs/etc/mkinitcpio.d/raytone-thor-linux.preset"
fi

# Architecture overlay on the shared profile: live kernel, initramfs hooks,
# GRUB entries.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  # releng's live package list is x86-flavoured; drop what arm64 cannot use.
  arm_live_excludes=(amd-ucode broadcom-wl edk2-shell hyperv intel-ucode linux memtest86+ memtest86+-efi open-vm-tools refind reflector syslinux virtualbox-guest-utils-nox)
  cp "$build_cache_dir/packages.x86_64" "$build_cache_dir/packages.aarch64"
  for excluded_package in "${arm_live_excludes[@]}"; do
    escaped_package=${excluded_package//+/[+]}
    sed -i "\\|^${escaped_package}$|d" "$build_cache_dir/packages.aarch64"
  done
  rm -f "$build_cache_dir/packages.x86_64"
  rm -f "$build_cache_dir/airootfs/etc/mkinitcpio.d/linux.preset" "$build_cache_dir/airootfs/etc/mkinitcpio.d/linux-t2.preset"
  # Drops the x86-only microcode/memdisk hooks and adds the Tegra/MediaTek
  # I2C-HID keyboard modules.
  thor_archiso_conf="$build_cache_dir/airootfs/etc/mkinitcpio.conf.d/archiso-thor.conf"
  if [[ -n ${OMARCHY_THOR:-} ]]; then
    cp "$build_cache_dir/airootfs/etc/mkinitcpio.conf.d/archiso.conf" "$thor_archiso_conf"
  fi
  configure_archiso_aarch64_mkinitcpio "$build_cache_dir/airootfs/etc/mkinitcpio.conf.d/archiso.conf" "$OMARCHY_CIX"
  if [[ -n ${OMARCHY_THOR:-} ]]; then
    configure_archiso_aarch64_mkinitcpio "$thor_archiso_conf" "" thor
  fi
  # The initramfs waits for the live medium only on x86_64 (configs/airootfs/
  # etc/initcpio/hooks/udev); the aarch64 boards keep the full settle, which
  # the Qualcomm firmware staging before media discovery was proven with.
  rm -f "$build_cache_dir/airootfs/etc/initcpio/hooks/udev"
  boot_splash_kernel_options="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0 disablehooks=plymouth plymouth.enable=0 "
  # The RTX Spark firmware's SPCR serial console would take the console from the
  # panel, hence console=tty0 acpi=nospcr.
  kernel_options="console=tty0 acpi=nospcr initramfs_async=0"
  if [[ -n $OMARCHY_SNAPDRAGON ]]; then
    # Snapdragon firmware hands the kernel no device tree. Once the live kernel
    # and initramfs exist, build omarchy-live.efi (systemd-stub, kernel, .hwids
    # and DTBs) alongside a separate Qualcomm initramfs; GRUB boots them with
    # linux + initrd so Ventoy can hook the initramfs (configs/grub/grub.cfg).
    install -Dm0644 /builder/qualcomm/live-uki.sh "$build_cache_dir/airootfs/root/qualcomm-live-uki.sh"
    # Into the live root's customize_airootfs.sh, ahead of its pruning of the
    # mirror, which can end the script early.
    customize="$build_cache_dir/airootfs/root/customize_airootfs.sh"
    grep -qx 'set -euo pipefail' "$customize" || { echo "ERROR: $customize has no 'set -euo pipefail' line to start after" >&2; exit 1; }
    sed -i "0,/^set -euo pipefail\$/s||set -euo pipefail\\n\\n# The Snapdragon laptops' live UKI.\\nbash /root/qualcomm-live-uki.sh $OMARCHY_KERNEL\\nrm -f /root/qualcomm-live-uki.sh|" "$customize"
    # Keep the existing late-start path when early firmware is unavailable.
    install -Dm0755 /builder/qualcomm/omarchy-live-dsp "$build_cache_dir/airootfs/usr/local/bin/omarchy-live-dsp"
    install -Dm0644 /builder/qualcomm/omarchy-live-dsp.service "$build_cache_dir/airootfs/etc/systemd/system/omarchy-live-dsp.service"
    mkdir -p "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants"
    ln -sf /etc/systemd/system/omarchy-live-dsp.service "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/omarchy-live-dsp.service"
    printf '%s\n' 'file_permissions["/usr/local/bin/omarchy-live-dsp"]="0:0:755"' >>"$build_cache_dir/profiledef.sh"
    install -Dm0755 /builder/qualcomm/early-startup-install "$build_cache_dir/airootfs/usr/lib/initcpio/install/qcom_early_startup"
    install -Dm0755 /builder/qualcomm/early-startup "$build_cache_dir/airootfs/usr/lib/initcpio/hooks/qcom_early_startup"
    install -Dm0644 /builder/qualcomm/early-firmware.py "$build_cache_dir/airootfs/usr/lib/initcpio/qcom-early-firmware.py"
  fi
  if [[ -n $OMARCHY_CIX ]]; then
    install -Dm0755 /builder/radxa/live-display-install "$build_cache_dir/airootfs/usr/lib/initcpio/install/omarchy-radxa-orion-live"
  fi
  install -Dm0755 /builder/qualcomm/quiet-efivars-install "$build_cache_dir/airootfs/usr/lib/initcpio/install/omarchy_quiet_efivars"
  rm -rf "$build_cache_dir/syslinux" "$build_cache_dir/efiboot"
else
  # Stock linux is removed from packages.x86_64 below; drop releng's preset so
  # mkinitcpio does not error out looking for /boot/vmlinuz-linux.
  rm -f "$build_cache_dir/airootfs/etc/mkinitcpio.d/linux.preset"
  boot_splash_kernel_options="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0 disablehooks=plymouth plymouth.enable=0 "
  # The boot menu offers Install only, so nothing starts releng's
  # memory test or UEFI shell, which mkarchiso copies onto the medium
  # whenever their packages are in the live system.
  for excluded_package in memtest86+ memtest86+-efi edk2-shell; do
    sed -i "\\|^${excluded_package//+/[+]}$|d" "$build_cache_dir/packages.x86_64"
  done
  kernel_options="xe.enable_panel_replay=0 initramfs_async=0 intel_idle.states_off=0x3fc"
fi
# The live boot is black until the installer draws its first screen: no
# splash, whose logo would only be replaced by the installer's a moment later
# (and without one Plymouth would show the boot log, so it is off), no boot
# messages, and no console cursor blinking in the corner.
for grub_config in "$build_cache_dir/grub/grub.cfg" "$build_cache_dir/grub/loopback.cfg"; do
  configure_grub_platform "$grub_config" "$OMARCHY_ARCH" "$OMARCHY_CIX"
  sed -i \
    -e "s|%KERNEL%|$OMARCHY_KERNEL|g" \
    -e "s|%BOOT_SPLASH_KERNEL_OPTIONS%|$boot_splash_kernel_options|g" \
    -e "s|%KERNEL_OPTIONS%|$kernel_options|g" \
    "$grub_config"
done
if [[ -n ${OMARCHY_N1X_DEV_SSH:-} ]]; then
  # DEV ONLY (--dev-ssh): key-only SSH into the live ISO and the installed
  # system. See builder/n1x-dev-ssh/omarchy-n1x-dev-ssh; removing that
  # directory and this block removes it.
  if [[ $OMARCHY_ARCH != aarch64 ]]; then
    echo "ERROR: --dev-ssh is only for aarch64 images" >&2
    exit 1
  fi
  install -Dm0755 /builder/n1x-dev-ssh/omarchy-n1x-dev-ssh "$build_cache_dir/airootfs/usr/local/sbin/omarchy-n1x-dev-ssh"
  install -Dm0644 /dev-ssh/authorized_keys "$build_cache_dir/airootfs/usr/local/share/omarchy-n1x-dev-ssh/authorized_keys"
  install -Dm0644 /builder/n1x-dev-ssh/omarchy-n1x-dev-ssh.service "$build_cache_dir/airootfs/etc/systemd/system/omarchy-n1x-dev-ssh.service"
  mkdir -p "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants"
  ln -sf /etc/systemd/system/omarchy-n1x-dev-ssh.service "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/omarchy-n1x-dev-ssh.service"
  printf '%s\n' 'file_permissions["/usr/local/sbin/omarchy-n1x-dev-ssh"]="0:0:755"' >>"$build_cache_dir/profiledef.sh"
fi
cat > "$build_cache_dir/airootfs/usr/share/omarchy-iso/package-targets" <<EOF
OMARCHY_RUNTIME_PACKAGE=$OMARCHY_RUNTIME_PACKAGE
OMARCHY_SETTINGS_PACKAGE=$OMARCHY_SETTINGS_PACKAGE
OMARCHY_NVIM_PACKAGE=$OMARCHY_NVIM_PACKAGE
EOF

if [[ ${OMARCHY_INSTALL_DEBUG:-} == "1" ]]; then
  touch "$build_cache_dir/airootfs/usr/share/omarchy-iso/install-debug"
  {
    echo "debug=1"
    echo "built_at=$(date -u -d "@$SOURCE_DATE_EPOCH" -Is)"
    echo "ref=$OMARCHY_ISO_REF"
    echo "mirror=$OMARCHY_MIRROR"
    echo "runtime_package=$OMARCHY_RUNTIME_PACKAGE"
    echo "settings_package=$OMARCHY_SETTINGS_PACKAGE"
    echo "nvim_package=$OMARCHY_NVIM_PACKAGE"
    if [[ -d /omarchy-source ]]; then
      echo "omarchy_source=/omarchy-source"
      git -c safe.directory=/omarchy-source -C /omarchy-source rev-parse HEAD 2>/dev/null | sed 's/^/omarchy_commit=/' || true
      git -c safe.directory=/omarchy-source -C /omarchy-source status --short 2>/dev/null | sed 's/^/omarchy_status=/' || true
    fi
    if [[ -d /omarchy-pkgs ]]; then
      echo "omarchy_pkgs_source=/omarchy-pkgs"
      git -c safe.directory=/omarchy-pkgs -C /omarchy-pkgs rev-parse HEAD 2>/dev/null | sed 's/^/omarchy_pkgs_commit=/' || true
      git -c safe.directory=/omarchy-pkgs -C /omarchy-pkgs status --short 2>/dev/null | sed 's/^/omarchy_pkgs_status=/' || true
    fi
  } > "$build_cache_dir/airootfs/usr/share/omarchy-iso/build-info"
fi

# When --local-source is in effect, build omarchy* from the mounted source
# trees and drop them in the offline mirror. Otherwise pacman -Syw below
# downloads the published versions from the omarchy network mirror.
if [[ -d /omarchy-source && -d /omarchy-pkgs ]]; then
  bash /builder/build-omarchy-packages.sh "$offline_mirror_dir"
  LOCAL_OMARCHY_BUILD=1
  # A rebuild of the same revision produces the same filename with different
  # bytes. pacman consults /var/cache/pacman/pkg (the host's cache, kept across
  # --keep-pkg-cache builds) before the mirror, and a stale copy from an
  # earlier build fails the checksum against the mirror's fresh db.
  for local_package_name in "${local_packages[@]}"; do
    rm -f /var/cache/pacman/pkg/"$local_package_name"-*.pkg.tar.zst{,.sig}
  done

  # Every board this image installs boots like the x86_64 machines: the
  # installer reads the Limine template, and the target needs the initramfs
  # hooks and Limine drop-ins. The installer adds the Limine/Snapper stack
  # itself on aarch64, where the runtime does not depend on it because Apple
  # Silicon boots differently.
  if [[ $OMARCHY_ARCH == aarch64 ]]; then
    settings_archive=$(find "$offline_mirror_dir" -maxdepth 1 -name "$OMARCHY_SETTINGS_PACKAGE-[0-9]*.pkg.tar.*" ! -name '*.sig' | head -1)
    for required in usr/share/omarchy/default/limine/default.conf etc/mkinitcpio.conf.d/omarchy_hooks.conf etc/limine-entry-tool.d/omarchy-defaults.conf; do
      if ! bsdtar -tf "$settings_archive" "$required" >/dev/null 2>&1; then
        echo "ERROR: ${settings_archive:-$OMARCHY_SETTINGS_PACKAGE} lacks $required, which an aarch64 install needs" >&2
        exit 1
      fi
    done
  fi
fi

# Packages installed into the live ISO environment itself (NOT the target system).
# The selected omarchy-settings package is needed here so its post_install hook
# drops Omarchy's plymouthd.conf into /etc/plymouth before mkarchiso builds the
# live initramfs.
# kmscon draws the installer in JetBrains Mono, Omarchy's own terminal font,
# and the CJK font carries it in the languages the Linux console cannot draw;
# customize_airootfs.sh trims that font to the one face kmscon uses.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  # Plymouth stays out of the live initramfs (archiso-aarch64-mkinitcpio.sh);
  # openssh and pciutils serve the recovery entry and remote debugging.
  arch_packages=("$OMARCHY_KERNEL" archlinuxarm-keyring b3sum git gum jq openssl openssh pciutils plymouth ttfx terminus-font tzupdate omarchy-keyring "$OMARCHY_SETTINGS_PACKAGE" lvm2 cryptsetup parted python kmscon noto-fonts-cjk ttf-jetbrains-mono-nerd-basic)
  # Jetson AGX Thor: the unified image boots linux-omarchy on the DGX Spark /
  # RTX Spark and raytone-thor-linux (the port's L4T kernel) on the Jetson AGX
  # Thor. Its firmware comes as a dependency, and raytone-thor-core carries the
  # L4T userspace that loads the display modules (nv-load-display-modules.service,
  # enabled below) so the installer TUI comes up on Thor's display.
  if [[ -n ${OMARCHY_THOR:-} ]]; then
    arch_packages+=(raytone-thor-linux raytone-thor-core)
  fi
  # For the Snapdragon laptops: ukify builds the live UKI on systemd-stub-omarchy's
  # stub, whose header holds every device tree, its initramfs takes the ADSP
  # firmware from linux-firmware-qcom, and the installer saves a laptop's signed
  # firmware from Windows with qcom-firmware-extract.
  if [[ -n $OMARCHY_SNAPDRAGON ]]; then
    arch_packages+=(systemd-ukify systemd-stub-omarchy linux-firmware-qcom qcom-firmware-extract)
  fi
else
  # linux-t2 is the live kernel on a Mac (configs/grub/grub.cfg).
  arch_packages=("$OMARCHY_KERNEL" linux-t2 b3sum git gum jq openssl plymouth ttfx terminus-font tzupdate omarchy-keyring "$OMARCHY_SETTINGS_PACKAGE" lvm2 cryptsetup parted kmscon noto-fonts-cjk ttf-jetbrains-mono-nerd-basic)
fi
live_packages_file="$build_cache_dir/packages.$OMARCHY_ARCH"
printf '%s\n' "${arch_packages[@]}" >> "$live_packages_file"

# The live ISO boots linux-omarchy, or linux-t2 on a Mac, so stock linux is a
# kernel nobody boots: ~147MB of ISO, plus its own archiso initramfs.
#
# It cannot just be deleted — releng's broadcom-wl hard-depends on it, and it is
# the only releng package that does, so pacman would drag the kernel straight back
# in. broadcom-wl is a prebuilt module for stock linux and cannot load on the
# kernel we boot, so it has done nothing since we started booting T2 anyway. The
# install is entirely offline and the live environment needs no Wi-Fi driver.
#
# Anchored so linux-omarchy, linux-t2 and linux-firmware are untouched.
sed -i -E '/^(linux|broadcom-wl)$/d' "$live_packages_file"
# Jetson AGX Thor: raytone-thor-firmware ships nvidia/tegra264/vic.bin, the same
# path linux-firmware-nvidia (20261124+) carries. The Thor live root takes the
# linux-firmware splits without the nvidia one instead of the meta package.
if [[ -n ${OMARCHY_THOR:-} ]]; then
  mapfile -t _thor_live < <(grep -vx -e linux-firmware -e linux-firmware-nvidia "$live_packages_file")
  mapfile -t _thor_firmware_splits < <(grep -Ev '^[[:space:]]*(#|$)' /builder/thor/linux-firmware-splits)
  printf '%s\n' "${_thor_live[@]}" "${_thor_firmware_splits[@]}" | awk '!seen[$0]++' > "$live_packages_file"
fi

# Seed /tmp/offlinedb/sync from the databases just synced above for
# omarchy-keyring (same $online_pacman_conf), falling back to pacman -Sy if any
# repository database is missing.
rm -rf /tmp/offlinedb/sync
mkdir -p /tmp/offlinedb/sync
offlinedb_seeded=1
while IFS= read -r repo; do
  if [[ -f /var/lib/pacman/sync/$repo.db ]]; then
    cp -p "/var/lib/pacman/sync/$repo.db" "/tmp/offlinedb/sync/$repo.db"
    [[ ! -f /var/lib/pacman/sync/$repo.db.sig ]] || cp -p "/var/lib/pacman/sync/$repo.db.sig" "/tmp/offlinedb/sync/$repo.db.sig"
  else
    offlinedb_seeded=0
    break
  fi
done < <(sed -n 's/^\[\([^]]*\)\][[:space:]]*$/\1/p' "$online_pacman_conf" | grep -vx options)
if (( ! offlinedb_seeded )); then
  pacman --config "$online_pacman_conf" --noconfirm -Sy --dbpath /tmp/offlinedb >/dev/null
fi

# Extract required and optional runtime metadata in a single bsdtar pass.
# bsdtar exits 1 with "<pattern>: Not found in archive" for every --include
# pattern that matches nothing, even after extracting all present members.
# Tolerate that condition alone so optional files absent from older runtimes
# do not abort the build (and missing required files reach the actionable
# errors below), while still surfacing any real archive or I/O failure.
extract_runtime_metadata() {
  local pkg=$1 dest=$2 err_file rc=0 unexpected
  err_file=$(mktemp)
  LC_ALL=C bsdtar -xf "$pkg" -C "$dest" \
    --include='usr/share/omarchy/install/omarchy-base.packages' \
    --include='usr/share/omarchy/install/omarchy-other.packages' \
    --include='usr/share/omarchy/install/provisioning/setup-form.sh' \
    --include='usr/share/omarchy/install/provisioning/progress-icon.sh' \
    --include='usr/share/omarchy/install/provisioning/kmscon.sh' \
    --include='usr/share/omarchy/install/provisioning/console-font.sh' \
    --include='usr/share/omarchy/install/provisioning/console-font.py' \
    --include='usr/share/omarchy/install/user/mise-work.sh' \
    --include='usr/share/omarchy/install/omarchy-aarch64*.packages' \
    --include='usr/share/omarchy/install/omarchy-other-aarch64.packages' \
    --include='usr/share/omarchy/install/omarchy-x86_64-only.packages' \
    --include='usr/bin/omarchy-hw-platform' \
    2>"$err_file" || rc=$?
  if (( rc != 0 )); then
    unexpected=$(grep -Ev '^bsdtar: (.+: Not found in archive|Error exit delayed from previous errors)$' "$err_file" || true)
    if [[ -n $unexpected ]] || ! grep -Eq '^bsdtar: .+: Not found in archive$' "$err_file"; then
      cat "$err_file" >&2
      rm -f "$err_file"
      return "$rc"
    fi
  fi
  rm -f "$err_file"
}

# Build the offline mirror: everything pacstrap might want during the target
# install. With --local-source, the omarchy* packages we just built are
# already in the mirror and we filter them out below. Without it, pacman -Sw
# pulls the published omarchy* from the network mirror like any other package.
if [[ -d /omarchy-source ]]; then
  base_pkg_lists=(/omarchy-source/install/omarchy-base.packages /omarchy-source/install/omarchy-other.packages)
  setup_form=/omarchy-source/install/provisioning/setup-form.sh
  progress_icon=/omarchy-source/install/provisioning/progress-icon.sh
  kmscon_lib=/omarchy-source/install/provisioning/kmscon.sh
  console_font=/omarchy-source/install/provisioning/console-font
  mise_work=/omarchy-source/install/user/mise-work.sh
else
  # Pull the same package lists out of the Omarchy runtime package without
  # fetching its dependency tree (-Sddw) and cache it straight in the offline
  # mirror so the full download below reuses it.
  rm -rf /tmp/omarchy-pkglists
  omarchy_pkg_file=$(pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Sddp --print-format '%f' "$OMARCHY_RUNTIME_PACKAGE")
  download_bootstrap_runtime() {
    pacman --config "$online_pacman_conf" --noconfirm -Sddw "$OMARCHY_RUNTIME_PACKAGE" \
      --cachedir "$offline_mirror_dir/" --dbpath /tmp/offlinedb >/dev/null
  }
  if ! download_bootstrap_runtime; then
    pacman --config "$online_pacman_conf" --noconfirm -Sy --dbpath /tmp/offlinedb >/dev/null
    omarchy_pkg_file=$(pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Sddp --print-format '%f' "$OMARCHY_RUNTIME_PACKAGE")
    download_bootstrap_runtime
  fi
  omarchy_pkg="$offline_mirror_dir/$omarchy_pkg_file"
  if [[ -z $omarchy_pkg_file || ! -f $omarchy_pkg ]]; then
    echo "ERROR: downloaded package for $OMARCHY_RUNTIME_PACKAGE not found at $omarchy_pkg" >&2
    exit 1
  fi
  mkdir -p /tmp/omarchy-pkglists
  extract_runtime_metadata "$omarchy_pkg" /tmp/omarchy-pkglists
  base_pkg_lists=(/tmp/omarchy-pkglists/usr/share/omarchy/install/omarchy-base.packages /tmp/omarchy-pkglists/usr/share/omarchy/install/omarchy-other.packages)
  for required_list in "${base_pkg_lists[@]}"; do
    if [[ ! -f $required_list ]]; then
      echo "ERROR: $OMARCHY_RUNTIME_PACKAGE does not ship ${required_list#/tmp/omarchy-pkglists/}" >&2
      exit 1
    fi
  done
  setup_form=/tmp/omarchy-pkglists/usr/share/omarchy/install/provisioning/setup-form.sh
  progress_icon=/tmp/omarchy-pkglists/usr/share/omarchy/install/provisioning/progress-icon.sh
  kmscon_lib=/tmp/omarchy-pkglists/usr/share/omarchy/install/provisioning/kmscon.sh
  console_font=/tmp/omarchy-pkglists/usr/share/omarchy/install/provisioning/console-font
  mise_work=/tmp/omarchy-pkglists/usr/share/omarchy/install/user/mise-work.sh
fi

# Jetson AGX Thor: inject the Jetson Thor platform list and a detector that
# classifies Tegra264 boards ahead of the upstream one (see builder/thor/).
if [[ -n ${OMARCHY_THOR:-} && $OMARCHY_ARCH == aarch64 ]]; then
  install -Dm0644 /builder/thor/omarchy-aarch64-thor.packages \
    /tmp/omarchy-pkglists/usr/share/omarchy/install/omarchy-aarch64-thor.packages
  # The installer's base delta reads this list to stand the splits in for the
  # linux-firmware meta package; plain images keep their original behaviour.
  install -Dm0644 /builder/thor/linux-firmware-splits \
    "$build_cache_dir/airootfs/usr/share/omarchy-iso/linux-firmware-splits"
  thor_detector=/tmp/omarchy-pkglists/usr/bin/omarchy-hw-platform
  mv "$thor_detector" "$thor_detector-upstream"
  install -m 0644 /builder/thor/omarchy-hw-platform "$thor_detector"

  # The Thor live console needs the L4T display driver (nvidia-drm/nvidia-modeset
  # over nv_platform) loaded before getty@tty1 draws the installer TUI.
  install -d "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants"
  ln -sf /usr/lib/systemd/system/nv-load-display-modules.service \
    "$build_cache_dir/airootfs/etc/systemd/system/multi-user.target.wants/nv-load-display-modules.service"
  # Start the L4T display stack before getty@tty1: kmscon must open the
  # nvidia-drm card, not the firmware framebuffer that nvidia-drm replaces.
  install -Dm0644 /builder/thor/nv-load-display-modules-before-getty.conf \
    "$build_cache_dir/airootfs/etc/systemd/system/nv-load-display-modules.service.d/10-before-getty.conf"
  # Jetson AGX Thor: make mkinitcpio hooks for modules the L4T kernel lacks
  # optional, before any kernel package's mkinitcpio alpm hook runs.
  install -Dm0755 /builder/thor/fix-initcpio-l4t-modules.sh \
    "$build_cache_dir/airootfs/usr/share/raytone-thor/fix-initcpio-l4t-modules.sh"
  install -Dm0644 /builder/thor/89-raytone-thor-initcpio-modules.hook \
    "$build_cache_dir/airootfs/usr/share/libalpm/hooks/89-raytone-thor-initcpio-modules.hook"

  # The shared root and live lists take the linux-firmware splits without the
  # nvidia one (raytone-thor-firmware owns usr/lib/firmware/nvidia/tegra264/vic.bin),
  # so the two NVIDIA boards ask for linux-firmware-nvidia on their own lists;
  # the installer's base delta adds it back on every other non-Thor target.
  thor_install_dir=/tmp/omarchy-pkglists/usr/share/omarchy/install
  for gpu_board_list in "$thor_install_dir/omarchy-aarch64-n1x.packages" \
                       "$thor_install_dir/omarchy-aarch64-gb10.packages"; do
    [[ -f $gpu_board_list ]] || continue
    grep -qx 'linux-firmware-nvidia' "$gpu_board_list" ||
      printf '%s\n' linux-firmware-nvidia >> "$gpu_board_list"
  done
fi

# One aarch64 image serves every board, so the runtime it installs has to tell
# them apart and carry each one's setup and packages. Refuse a runtime from
# before the platform detector, the Snapdragon setup or a platform's package
# list: a Snapdragon laptop installed from it would have no device tree to boot
# with, and a GB10 or an RTX Spark would get none of its own packages.
platform_lists=()
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  required_platform_files=(bin/omarchy-hw-platform install/omarchy-aarch64-n1x.packages install/omarchy-aarch64-gb10.packages)
  if [[ -n $OMARCHY_SNAPDRAGON ]]; then
    required_platform_files+=(install/hardware/qualcomm/dtb-uki.sh install/omarchy-aarch64-qualcomm.packages)
  fi
  if [[ -n $OMARCHY_CIX ]]; then
    required_platform_files+=(install/hardware/radxa/orion.sh install/omarchy-other-aarch64.packages)
  fi
  for required in "${required_platform_files[@]}"; do
    if [[ -d /omarchy-source ]]; then
      [[ -f /omarchy-source/$required ]]
    else
      bsdtar -tf "$omarchy_pkg" "usr/share/omarchy/$required" >/dev/null 2>&1
    fi || {
      echo "ERROR: the Omarchy runtime for this image ships no $required." >&2
      echo "       The installer asks the runtime's detector which board it is on and installs" >&2
      echo "       that platform's packages, and a Snapdragon laptop boots only with the device" >&2
      echo "       trees its hardware setup lists." >&2
      echo "       Build with --local-source against a checkout that has the platform support." >&2
      exit 1
    }
  done
  if [[ -d /omarchy-source ]]; then
    hw_platform=/omarchy-source/bin/omarchy-hw-platform
  else
    hw_platform=/tmp/omarchy-pkglists/usr/bin/omarchy-hw-platform
  fi
fi

# aarch64 takes the runtime's own default sets, as omarchy-pkg-defaults composes
# them: the base list, then the aarch64 additions (zram-generator, rtkit) and a
# platform's own (the RTX Spark kernel and NVIDIA stack, say), minus the base packages
# with no aarch64 build anywhere (its x86_64-only list). The installer asks the
# machine which platform it is on and installs that platform's set, so the image
# carries one list per platform and the plain aarch64 one for every other
# machine. Apple Silicon is installed from macOS, never from this image, and a
# Snapdragon laptop only from the Snapdragon one. A Googlebook has no UEFI and
# cannot boot any of these images, so none carries its set.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  pkglist_dir=$(dirname "${base_pkg_lists[0]}")
  aarch64_default_set() {
    grep -hv '^#\|^$' "$@" | sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' |
      awk -v skips="$pkglist_dir/omarchy-x86_64-only.packages" '
        BEGIN { while ((getline line < skips) > 0) { sub(/[ \t]*#.*$/, "", line); if (line != "") skip[line] = 1 } }
        skip[$0] { print "aarch64: excluding " $0 ", which the runtime marks x86_64-only" > "/dev/stderr"; next }
        !seen[$0]++'
  }
  aarch64_lists=("${base_pkg_lists[0]}")
  [[ ! -f $pkglist_dir/omarchy-aarch64.packages ]] || aarch64_lists+=("$pkglist_dir/omarchy-aarch64.packages")
  platform_base_dir=/tmp/omarchy-platform-base
  rm -rf "$platform_base_dir"
  mkdir -p "$platform_base_dir"
  for platform_list in "$pkglist_dir"/omarchy-aarch64-*.packages; do
    [[ -f $platform_list && $platform_list != */omarchy-aarch64-apple.packages ]] || continue
    [[ $platform_list != */omarchy-aarch64-googlebook.packages ]] || continue
    [[ -z ${OMARCHY_CIX:-} ]] || continue
    [[ -n ${OMARCHY_SNAPDRAGON:-} || $platform_list != */omarchy-aarch64-qualcomm.packages ]] || continue
    platform_lists+=("$platform_list")
    platform=${platform_list##*/omarchy-}
    aarch64_default_set "${aarch64_lists[@]}" "$platform_list" 2>/dev/null >"$platform_base_dir/omarchy-base.${platform%.packages}.packages"
  done
  aarch64_base_list=/tmp/omarchy-aarch64-base.packages
  aarch64_default_set "${aarch64_lists[@]}" >"$aarch64_base_list"
  base_pkg_lists[0]=$aarch64_base_list
  if [[ -f $pkglist_dir/omarchy-other-aarch64.packages ]]; then
    base_pkg_lists+=("$pkglist_dir/omarchy-other-aarch64.packages")
  fi
fi

mkdir -p "$build_cache_dir/airootfs/usr/share/omarchy-iso"
cp "${base_pkg_lists[0]}" "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.packages"
cp "${base_pkg_lists[1]}" "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-other.packages"
shipped_lists=(omarchy-base.packages omarchy-other.packages)
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  # The runtime's own detector, which stands alone wherever a copy of it is
  # shipped, and the default set of each platform it can name.
  install -Dm0644 "$hw_platform" "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-hw-platform"
  if [[ -n ${OMARCHY_THOR:-} ]]; then
    install -Dm0755 /tmp/omarchy-pkglists/usr/bin/omarchy-hw-platform-upstream \
      "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-hw-platform-core"
  fi
  if [[ -f $pkglist_dir/omarchy-other-aarch64.packages ]]; then
    cp "$pkglist_dir/omarchy-other-aarch64.packages" "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-other-aarch64.packages"
    shipped_lists+=(omarchy-other-aarch64.packages)
  fi
  for platform_base in "$platform_base_dir"/omarchy-base.*.packages; do
    [[ -f $platform_base ]] || continue
    cp "$platform_base" "$build_cache_dir/airootfs/usr/share/omarchy-iso/"
    shipped_lists+=("${platform_base##*/}")
  done
fi
# The installer reads the shipped copies to pacstrap the target, so on aarch64
# they must carry the same substitutions the offline mirror was built with.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  source /builder/aarch64-package-filter.sh
  for shipped_list in "${shipped_lists[@]}"; do
    shipped_path="$build_cache_dir/airootfs/usr/share/omarchy-iso/$shipped_list"
    mapfile -t shipped_packages < <(grep -hv '^#\|^$' "$shipped_path")
    # Jetson AGX Thor: the Thor platform's own set is filtered for its L4T
    # kernel; the other platforms keep the base kernel's view.
    shipped_kernel=$OMARCHY_KERNEL
    if [[ $shipped_list == *aarch64-thor.packages ]]; then
      shipped_kernel=raytone-thor-linux
    fi
    filter_aarch64_packages "$shipped_kernel" "${shipped_packages[@]}" > "$shipped_path"
  done
  # archinstall's list is only read at build time; keep a filtered copy for the
  # resolution below.
  mapfile -t archinstall_packages < <(grep -hv '^#\|^$' /builder/archinstall.packages)
  filter_aarch64_packages "$OMARCHY_KERNEL" "${archinstall_packages[@]}" > /tmp/archinstall.packages
  archinstall_packages_file=/tmp/archinstall.packages
else
  archinstall_packages_file=/builder/archinstall.packages
fi

# The configurator's setup form comes from the runtime this ISO bundles, so the
# installer and the first-boot setup that finishes a deferred install can never
# disagree. A runtime predating the split ships no such file, which would leave
# the configurator with no prompts at all.
if [[ ! -f $setup_form ]]; then
  if [[ -d /omarchy-source ]]; then
    echo "ERROR: the --local-source checkout ships no install/provisioning/setup-form.sh" >&2
    remedy="Update the checkout to a revision carrying the shared setup form."
  else
    echo "ERROR: $OMARCHY_RUNTIME_PACKAGE does not ship install/provisioning/setup-form.sh" >&2
    remedy="Publish a runtime carrying the shared setup form, or build with --local-source against a checkout that has it."
  fi
  echo "       The configurator sources its prompts from that file, so this ISO" >&2
  echo "       would boot into an installer with no questions to ask." >&2
  echo "       $remedy" >&2
  exit 1
fi
cp "$setup_form" "$build_cache_dir/airootfs/usr/share/omarchy-iso/setup-form.sh"

# The install progress screen comes from the same runtime, so the install and
# the first-boot setup that finishes a deferred install draw the same screen. A
# runtime predating the split ships no such file, which would leave the install
# dashboard with nothing to draw.
if [[ ! -f $progress_icon ]]; then
  if [[ -d /omarchy-source ]]; then
    echo "ERROR: the --local-source checkout ships no install/provisioning/progress-icon.sh" >&2
    remedy="Update the checkout to a revision carrying the shared progress screen."
  else
    echo "ERROR: $OMARCHY_RUNTIME_PACKAGE does not ship install/provisioning/progress-icon.sh" >&2
    remedy="Publish a runtime carrying the shared progress screen, or build with --local-source against a checkout that has it."
  fi
  echo "       The install dashboard draws its progress with that file, so this ISO" >&2
  echo "       would boot into an installer that cannot show the install." >&2
  echo "       $remedy" >&2
  exit 1
fi
cp "$progress_icon" "$build_cache_dir/airootfs/usr/share/omarchy-iso/progress-icon.sh"

# The installer is drawn in kmscon by the runtime's own launcher, the one
# first-boot owner setup is drawn with, so the two look and type alike. A
# runtime predating it ships no such file, which would leave the installer
# with nothing to draw in.
if [[ ! -f $kmscon_lib ]]; then
  if [[ -d /omarchy-source ]]; then
    echo "ERROR: the --local-source checkout ships no install/provisioning/kmscon.sh" >&2
    remedy="Update the checkout to a revision carrying the kmscon launcher."
  else
    echo "ERROR: $OMARCHY_RUNTIME_PACKAGE does not ship install/provisioning/kmscon.sh" >&2
    remedy="Publish a runtime carrying the kmscon launcher, or build with --local-source against a checkout that has it."
  fi
  echo "       The installer starts kmscon with that file, so this ISO would boot" >&2
  echo "       into no installer at all." >&2
  echo "       $remedy" >&2
  exit 1
fi
cp "$kmscon_lib" "$build_cache_dir/airootfs/usr/share/omarchy-iso/kmscon.sh"

# The console font comes from the same runtime too, so the installer and
# first-boot setup are set in one font at one size. A runtime predating the
# split ships none, and i18n.sh then builds the font with the copy of
# console-font.py this repository still carries.
rm -f "$build_cache_dir/airootfs/usr/share/omarchy-iso/console-font.sh"
if [[ -f $console_font.sh && -f $console_font.py ]]; then
  cp "$console_font.sh" "$console_font.py" "$build_cache_dir/airootfs/usr/share/omarchy-iso/"
fi

# Omarchy installs Node lazily through mise since omacom/omarchy#15876. A
# runtime from before it unpacks a bundled Node tarball during setup and stops
# the install without one, so it still gets the build for its architecture.
# Remove this once every channel's runtime installs Node lazily.
if grep -qF /opt/packages "$mise_work" 2>/dev/null; then
  # The version is resolved from the "latest" alias, the file is fetched from
  # its own versioned directory: the alias directory changes under a release,
  # and a CDN edge can answer 404 for the new filename there for hours.
  # Versioned paths never change once published.
  NODE_DIST="https://nodejs.org/dist"
  NODE_SHASUMS=$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 "$NODE_DIST/latest/SHASUMS256.txt")
  node_platform=linux-x64
  [[ $OMARCHY_ARCH == aarch64 ]] && node_platform=linux-arm64
  if ! IFS=$'\t' read -r NODE_FILENAME NODE_SHA < <(select_node_release "$node_platform" <<<"$NODE_SHASUMS"); then
    echo "ERROR: could not find Node.js $node_platform release metadata" >&2
    exit 1
  fi
  NODE_VERSION=${NODE_FILENAME#node-}; NODE_VERSION=${NODE_VERSION%%-*}
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 10 "$NODE_DIST/$NODE_VERSION/$NODE_FILENAME" -o "/tmp/$NODE_FILENAME"
  echo "$NODE_SHA /tmp/$NODE_FILENAME" | sha256sum -c -
  mkdir -p "$build_cache_dir/airootfs/opt/packages/"
  cp "/tmp/$NODE_FILENAME" "$build_cache_dir/airootfs/opt/packages/"
fi

# Collect every package we want available in the offline mirror.
declare -a all_packages
mapfile -t all_packages < <(
  {
    cat "$live_packages_file"
    grep -hv '^#\|^$' "${base_pkg_lists[@]}" "${platform_lists[@]}"
    grep -hv '^#\|^$' /builder/archinstall.packages
    # The root image is pacstrapped from the pruned mirror, so its packages
    # must be in the keep-set even when nothing in the lists depends on them.
    grep -hv '^#\|^$' /builder/image.packages
    # Always include the selected Omarchy packages so the target install can
    # find the runtime and companion packages in the offline mirror.
    printf '%s\n' "$OMARCHY_RUNTIME_PACKAGE" "$OMARCHY_SETTINGS_PACKAGE" "$OMARCHY_NVIM_PACKAGE"
  } | sort -u
)

# Arch dropped the prebuilt broadcom-wl on 2026-09-02 and rebuilt broadcom-wl-dkms
# with replaces=(broadcom-wl). A replaces entry only helps upgrades of an already
# installed package; as an explicit pacman target the old name now fails with
# "target not found". Published Omarchy runtime packages that predate the rename
# still list it in omarchy-other.packages, so map it here until every channel
# ships a runtime that names broadcom-wl-dkms itself.
# apple-bcm-firmware, which arch-mact2 dropped for apple-bcm-firmware-fetcher,
# is not mapped here: renamed_packages below follows it, into the
# mirror and into the install scripts that still ask for the old name.
mapfile -t all_packages < <(
  printf '%s\n' "${all_packages[@]}" |
    sed -e 's/^broadcom-wl$/broadcom-wl-dkms/' |
    sort -u
)

# The names an install can ask pacman for: everything above except the live
# system's own package list (packages.x86_64). The live root is pacstrapped
# from the same mirror, so its tools (grub, nmap, vim, espeak-ng, man pages ...)
# are downloaded too, but nothing on the target ever installs them; see the
# shipped-mirror selection below.
declare -a target_packages
mapfile -t target_packages < <(
  {
    grep -hv '^#\|^$' "${base_pkg_lists[@]}" "${platform_lists[@]}"
    grep -hv '^#\|^$' "$archinstall_packages_file"
    grep -hv '^#\|^$' /builder/image.packages
    printf '%s\n' "$OMARCHY_RUNTIME_PACKAGE" "$OMARCHY_SETTINGS_PACKAGE" "$OMARCHY_NVIM_PACKAGE"
  } | sed 's/^broadcom-wl$/broadcom-wl-dkms/' | sort -u
)

# x86_64: Omarchy's optional list also names packages for aarch64 boards,
# which have no x86_64 build. Each exclusion is explicit and printed, and the
# list is a file of its own so it can be read without parsing this script.
if [[ $OMARCHY_ARCH == x86_64 ]]; then
  mapfile -t aarch64_only < <(grep -hv '^#\|^$' /builder/aarch64-only.packages)
  printf 'x86_64: excluding aarch64-only package %s\n' "${aarch64_only[@]}" >&2
  mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" | grep -Fxv -f <(printf '%s\n' "${aarch64_only[@]}"))
  mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" | grep -Fxv -f <(printf '%s\n' "${aarch64_only[@]}"))
fi

# aarch64: the Omarchy manifests are written for x86_64 machines. Swap the
# kernel for the platform kernel and drop packages that only exist for x86.
# Every exclusion is explicit and printed; anything else missing from the
# mirror still fails the build below.
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  source /builder/aarch64-package-filter.sh
  mapfile -t all_packages < <(filter_aarch64_packages "$OMARCHY_KERNEL" "${all_packages[@]}")
  mapfile -t target_packages < <(filter_aarch64_packages "$OMARCHY_KERNEL" "${target_packages[@]}")
  # The kernel pair and the Limine/Snapper stack the installer adds on aarch64,
  # and everything in a package bundle (the ASUS ProArt P14's amplifier
  # firmware, say). Each platform's own packages come from its list above.
  platform_packages=()
  if [[ -d /packages ]]; then
    mapfile -t platform_packages < <(
      for archive in /packages/*.pkg.tar.*; do
        [[ $archive == *.sig ]] || pacman -Qqp "$archive"
      done
    )
  fi
  kernel_header_names=("$OMARCHY_KERNEL-headers")
  all_packages+=("$OMARCHY_KERNEL" "${kernel_header_names[@]}" "${platform_packages[@]}" archlinuxarm-keyring limine limine-mkinitcpio-hook limine-snapper-sync snapper pciutils)
  mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" | sort -u)
  # An aarch64 install asks for the same ones.
  target_packages+=("$OMARCHY_KERNEL" "${kernel_header_names[@]}" "${platform_packages[@]}" archlinuxarm-keyring limine limine-mkinitcpio-hook limine-snapper-sync snapper)
  mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" | sort -u)
fi

# Leaving the local builds out of the download also leaves out what they
# depend on, so a dependency no package list names (omarchy-dev's
# omarchy-themes-intros) would be missing from the mirror. Name each one,
# except what the local builds provide themselves (omarchy-settings-dev's
# omarchy-security-functions): asked for by name, pacman would fetch the
# published provider on top of the local build.
if [[ -n ${LOCAL_OMARCHY_BUILD:-} ]]; then
  pkginfo_of() {
    local pkg archive
    for pkg; do
      for archive in "$offline_mirror_dir/$pkg"-[0-9]*.pkg.tar.*; do
        [[ $archive == *.sig ]] || bsdtar -xOf "$archive" .PKGINFO
      done
    done
  }
  local_pkginfo=$(pkginfo_of "${local_packages[@]}")
  # The boot swap package never goes into the image, so what it provides
  # (omarchy-boot) still comes from the channel; the image would otherwise
  # take it as omarchy's boot stack, and it conflicts with limine.
  mapfile -t image_local_packages < <(printf '%s\n' "${local_packages[@]}" | grep -vx omarchy-boot-systemd || true)
  mapfile -t local_provides < <(pkginfo_of "${image_local_packages[@]}" | sed -n 's/^\(pkgname\|provides\) = //p' | sed 's/[<>=].*//')
  mapfile -t local_depends < <(
    sed -n 's/^depend = //p' <<<"$local_pkginfo" | sed 's/[<>=].*//' |
      grep -Fxv -f <(printf '%s\n' "${local_provides[@]}") || true
  )
  mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" "${local_depends[@]}" | sort -u)
  # The install asks for what the local builds depend on, from the shipped mirror.
  mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" "${local_depends[@]}" | sort -u)
fi

# With --local-source we already built these omarchy* packages directly into
# the mirror; strip them from the pacman -Syw list so it doesn't try to fetch
# the published versions on top.
if [[ -n ${LOCAL_OMARCHY_BUILD:-} ]]; then
  mapfile -t all_packages < <(
    printf '%s\n' "${all_packages[@]}" |
      grep -Fxv -f <(printf '%s\n' "${local_packages[@]}") || true
  )
  # They are in the image, so never shipped; and the online db the closure is
  # resolved against does not know the local builds.
  mapfile -t target_packages < <(
    printf '%s\n' "${target_packages[@]}" |
      grep -Fxv -f <(printf '%s\n' "${local_packages[@]}") || true
  )
fi

# A package name the lists carry but no repository offers any more makes
# pacman -Sw fail as a whole ("target not found"), and the offline mirror is
# never written. Third-party repositories do this without notice: arch-mact2
# replaced apple-bcm-firmware with apple-bcm-firmware-fetcher (a different
# mechanism, it conflicts with the old name) while the published omarchy
# package list still names the old one. Drop the names nothing offers in the
# synced databases above, and warn. A builder cache that still holds the old
# file hides the failure.
# Snapdragon: every OEM firmware package, found by the qcom-firmware-<folder>
# name it provides. Omarchy installs a machine's package by that name during
# the install, so the mirror carries all of them.
qcom_oem_firmware=()
if [[ -n $OMARCHY_SNAPDRAGON ]]; then
  source /builder/qcom-oem-firmware.sh
  qcom_oem_firmware_output=$(qcom_oem_firmware_packages /tmp/offlinedb/sync/*.db)
  if [[ -n $qcom_oem_firmware_output ]]; then
    mapfile -t qcom_oem_firmware <<<"$qcom_oem_firmware_output"
  fi
  echo "aarch64: adding ${#qcom_oem_firmware[@]} Snapdragon OEM firmware packages: ${qcom_oem_firmware[*]}" >&2
  mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" "${qcom_oem_firmware[@]}" | sort -u)
  mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" "${qcom_oem_firmware[@]}" | sort -u)
fi
mapfile -t offered < <(pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Slq | sort -u)
mapfile -t missing_required < <(printf '%s\n' "${offered[@]}" | missing_required_packages "$OMARCHY_ARCH" "$OMARCHY_KERNEL")
if (( ${#missing_required[@]} )); then
  echo "ERROR: no configured repository offers ${missing_required[*]}, which this $OMARCHY_ARCH image ($OMARCHY_KERNEL) must carry" >&2
  exit 1
fi
mapfile -t unresolved < <(comm -23 <(printf '%s\n' "${all_packages[@]}" | sort -u) <(printf '%s\n' "${offered[@]}"))
if (( ${#unresolved[@]} )); then
  # Groups and virtual names (base-devel, ttfx, ...) are not in -Slq; keep
  # anything -Sp can still turn into a download.
  mapfile -t unresolved < <(for p in "${unresolved[@]}"; do
    pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Sp "$p" >/dev/null 2>&1 || echo "$p"; done)
fi
# Dropping a name keeps the build alive but loses whatever needed the package,
# and the hardware-conditional ones are needed where no VM test looks: the
# runtime's T2 step asks for apple-bcm-firmware in one pacman -S with linux-t2,
# its headers, the audio config and t2fanrd, so "target not found" costs a T2
# Mac all five. A known rename is followed instead: the new name goes
# into the mirror here, and build-root-image.sh rewrites the old name in the
# image's install scripts (arch-mact2's package has no provides= for it).
# Only names nothing offers are looked up, so an entry goes inert by itself
# once the old name is back or the runtime stops asking for it.
declare -A renamed_packages=(
  [apple-bcm-firmware]=apple-bcm-firmware-fetcher
)
renamed_list="$build_cache_dir/airootfs/usr/share/omarchy-iso/renamed-packages.txt"
unresolved_list="$build_cache_dir/airootfs/usr/share/omarchy-iso/unresolved-packages.txt"
rm -f "$renamed_list" "$unresolved_list"
still_unresolved=()
for p in "${unresolved[@]}"; do
  new=${renamed_packages[$p]:-}
  if [[ -n $new ]] && grep -Fxq "$new" < <(printf '%s\n' "${offered[@]}"); then
    echo "NOTE: $p is gone from every repository; following its rename to $new" >&2
    all_packages+=("$new")
    printf '%s %s\n' "$p" "$new" >>"$renamed_list"
    mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" | grep -Fxv "$p" | sort -u)
  else
    still_unresolved+=("$p")
  fi
done
unresolved=("${still_unresolved[@]}")
# The same renames and drops for the names an install can ask for.
for p in "${!renamed_packages[@]}"; do
  if [[ -f $renamed_list ]] && grep -q "^$p " "$renamed_list"; then
    mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" | sed "s/^${p}\$/${renamed_packages[$p]}/" | sort -u)
  fi
done
if (( ${#unresolved[@]} )); then
  mapfile -t target_packages < <(printf '%s\n' "${target_packages[@]}" | grep -Fxv -f <(printf '%s\n' "${unresolved[@]}"))
fi
if (( ${#unresolved[@]} )); then
  echo "WARNING: dropping package names no configured repository offers: ${unresolved[*]}" >&2
  mapfile -t all_packages < <(printf '%s\n' "${all_packages[@]}" | grep -Fxv -f <(printf '%s\n' "${unresolved[@]}"))
  printf '%s\n' "${unresolved[@]}" > "$build_cache_dir/airootfs/usr/share/omarchy-iso/unresolved-packages.txt"
fi
download_offline_packages() {
  local op=${1:--Sw}
  pacman --config "$online_pacman_conf" --noconfirm "$op" \
    "${all_packages[@]}" --cachedir "$offline_mirror_dir/" --dbpath /tmp/offlinedb --needed
}

# A repository may occasionally republish a package without changing its
# filename. Pacman detects that the persistent cached copy no longer matches
# the refreshed repository checksum and deletes it, but still fails the
# transaction. Retry once after syncing so the now-missing package is downloaded.
if ! download_offline_packages -Sw; then
  echo "Offline package download failed; retrying after pacman cleaned invalid cached files..." >&2
  download_offline_packages -Syw
fi

# Jetson AGX Thor: the Thor bundle's raytone-thor-graphics provides egl-gbm and
# conflicts with nvidia-utils. With both in the main transaction pacman
# satisfies the nvidia-utils dependency on egl-gbm through the Thor provider
# and never pulls the real package, so an NVIDIA board (DGX Spark, RTX Spark)
# could not install its driver stack from the offline mirror. Fetch the real
# egl-gbm in a transaction of its own and keep it beside them in the mirror.
thor_extra_package_files=()
if [[ -n ${OMARCHY_THOR:-} && $OMARCHY_ARCH == aarch64 ]]; then
  if ! pacman --config "$online_pacman_conf" --noconfirm -Sw egl-gbm \
      --cachedir "$offline_mirror_dir/" --dbpath /tmp/offlinedb --needed; then
    echo "ERROR: Jetson AGX Thor: could not download egl-gbm for the NVIDIA boards" >&2
    exit 1
  fi
  thor_extra_package_files=("$(pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb \
    -Sddp --print-format '%f' egl-gbm)")
  if [[ -z ${thor_extra_package_files[0]} || ! -f $offline_mirror_dir/${thor_extra_package_files[0]} ]]; then
    echo "ERROR: Jetson AGX Thor: egl-gbm package file missing from the offline mirror" >&2
    exit 1
  fi
fi

# mkarchiso expects the mirror at /var/cache/omarchy/mirror/offline inside the
# container (the airootfs path), and the root image is pacstrapped through the
# same path; symlink rather than duplicate.
mkdir -p /var/cache/omarchy/mirror
ln -sfn "$offline_mirror_dir" /var/cache/omarchy/mirror/offline

sync_db_order=$(sed -n 's/^\[\([^]]*\)\][[:space:]]*$/\1/p' "$online_pacman_conf" | grep -vx options | paste -sd' ')
local_package_files=()

# Assemble offline.db from the synced repository databases (and repo-add only
# for --local-source packages), avoiding re-hashing and listing gigabytes of
# archives.
rebuild_offline_repo_db() {
  OMARCHY_SYNC_DBS_DIR=/tmp/offlinedb/sync \
  OMARCHY_SYNC_DB_ORDER="$sync_db_order" \
  OMARCHY_LOCAL_PACKAGE_FILES="${local_package_files[*]}" \
    bash /builder/index-offline-mirror.sh "$offline_mirror_dir"
}

# Resolve the exact filenames chosen by the same synced package databases used
# for the download. Pruning by this transaction (rather than merely keeping the
# newest version of every cached package name) removes packages that have left
# the lists or dependency closure, such as an old Electron major version. This
# is the build cache: it keeps the whole closure so the next build downloads
# nothing; what the ISO ships is decided below.
if ! resolved_package_files="$(
  pacman --config "$online_pacman_conf" --noconfirm \
    --dbpath /tmp/offlinedb -S --print --print-format '%f' "${all_packages[@]}"
)"; then
  echo "ERROR: could not resolve the package files required by the offline mirror" >&2
  exit 1
fi
mapfile -t required_package_files <<< "$resolved_package_files"
if (( ${#thor_extra_package_files[@]} )); then
  mapfile -t -O "${#required_package_files[@]}" required_package_files \
    < <(printf '%s\n' "${thor_extra_package_files[@]}")
fi

# Fresh UEFI installs boot systemd-boot: the offline mirror ships
# omarchy-boot-systemd, and the installer swaps Limine's stack for it (BIOS,
# Intel Macs and installs into existing partitions keep Limine; see _boot_loader).
# OMARCHY_ISO_BOOT_LOADER=limine keeps every install on Limine. Because
# omarchy-boot-systemd conflicts with omarchy-boot, it is resolved in a
# transaction of its own and kept in the mirror next to it. Built locally, it
# is kept with the other local builds below and its dependencies came in with
# theirs. The installer finishes the swap with the runtime's
# omarchy-boot-switch. Asked for by name, systemd-boot that can't be had stops
# the build; by default, a channel or checkout without it (stable before 4.6)
# builds Limine and says so.
boot_swap_package=""
without_swap() {
  if [[ -n ${OMARCHY_ISO_BOOT_LOADER:-} ]]; then
    echo "ERROR: $OMARCHY_ARCH: $1, so OMARCHY_ISO_BOOT_LOADER=systemd-boot can't be met" >&2
    exit 1
  fi
  echo "WARNING: $OMARCHY_ARCH: $1; UEFI installs will boot Limine" >&2
}
if [[ ${OMARCHY_ISO_BOOT_LOADER:-systemd-boot} != "systemd-boot" ]]; then
  echo "$OMARCHY_ARCH: OMARCHY_ISO_BOOT_LOADER=$OMARCHY_ISO_BOOT_LOADER; UEFI installs will boot Limine" >&2
elif [[ -d /omarchy-source && ! -f /omarchy-source/bin/omarchy-boot-switch ]]; then
  without_swap "the Omarchy checkout has no omarchy-boot-switch"
elif [[ " ${local_packages[*]} " == *" omarchy-boot-systemd "* && -n ${LOCAL_OMARCHY_BUILD:-} ]]; then
  boot_swap_package=omarchy-boot-systemd
elif pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Sp omarchy-boot-systemd >/dev/null 2>&1; then
  boot_swap_package=omarchy-boot-systemd
  pacman --config "$online_pacman_conf" --noconfirm -Sw omarchy-boot-systemd \
    --cachedir "$offline_mirror_dir/" --dbpath /tmp/offlinedb --needed
  if ! swap_package_files="$(pacman --config "$online_pacman_conf" --noconfirm \
    --dbpath /tmp/offlinedb -S --print --print-format '%f' omarchy-boot-systemd)"; then
    echo "ERROR: could not resolve the package files of omarchy-boot-systemd" >&2
    exit 1
  fi
  mapfile -t -O "${#required_package_files[@]}" required_package_files <<<"$swap_package_files"
else
  without_swap "no repository offers omarchy-boot-systemd"
fi

# On x86_64, UEFI installs default to systemd-boot: bake omarchy-boot-systemd
# into the root image and ship omarchy-boot (Limine) in the offline mirror for
# BIOS, Intel Macs, and protected-mode installs so UEFI skips the pacman swap.
bake_systemd_boot=0
if [[ $OMARCHY_ARCH == x86_64 && $boot_swap_package == omarchy-boot-systemd ]]; then
  bake_systemd_boot=1
fi

# The online transaction intentionally excludes packages built from the local
# checkouts. Add those exact artifacts back to the keep-set after verifying
# that the local build left exactly one file for each selected package name.
# The settings package is a live ISO package; the runtime and nvim packages
# are only in the image now, but keeping all three in the mirror leaves
# omarchy-apply-system able to resolve them like any published build.
if [[ -n ${LOCAL_OMARCHY_BUILD:-} ]]; then
  for local_package_name in "${local_packages[@]}"; do
    local_package_file=""
    for candidate in "$offline_mirror_dir/$local_package_name-"*.pkg.tar.*; do
      [[ -f $candidate && $candidate != *.sig ]] || continue
      read -r candidate_name _ < <(pacman -Qp "$candidate" 2>/dev/null) || continue
      [[ $candidate_name == "$local_package_name" ]] || continue
      if [[ -n $local_package_file ]]; then
        echo "ERROR: multiple local builds found for $local_package_name" >&2
        exit 1
      fi
      local_package_file="${candidate##*/}"
    done
    if [[ -z $local_package_file ]]; then
      echo "ERROR: local build not found for $local_package_name" >&2
      exit 1
    fi
    required_package_files+=("$local_package_file")
    local_package_files+=("$local_package_file")
  done
fi

printf '%s\n' "${required_package_files[@]}" |
  bash /builder/prune-offline-mirror.sh "$offline_mirror_dir"

# Index the mirror only now, from scratch, so size/checksum/depends entries
# reflect only the package files selected for this build. The cache persists
# across builds and can hold several versions of a package; repo-add keeps
# whichever it processes last (a warning on downgrade, hidden by -q), and the
# glob orders by name, not version. Indexing the unpruned cache could build the
# root image from an older package than the mirror beside it advertises.
rebuild_offline_repo_db

# The root image holds what every install gets. archinstall.packages also
# names packages an install adds only on the machines that need them, so the
# shipped mirror carries them; the image leaves those out:
#   alsa-firmware, sof-firmware  archinstall's audio step adds each by the
#                                sound driver the live system loaded, and
#                                omarchy's sof-firmware.sh adds SOF on Intel
#                                audio DSPs
#   tailscale                    installed only when an autoinstall drive
#                                staged an auth key
# Both CPU microcodes stay in the image although a machine needs only one: a
# pre-built UKI, where the image has one, is made with autodetect skipped, so
# its microcode hook bundles both, and every install early-loads its own on
# first boot.
# omarchy-apply-system still installs more from omarchy-other.packages as the
# hardware dictates.
per_machine_packages=(alsa-firmware sof-firmware tailscale)

# On aarch64 the image also holds what the x86_64 runtime pulls in by
# dependency and the aarch64 one does not: the Limine/Snapper stack, which UEFI
# aarch64 machines boot like x86_64 ones; and archlinuxarm-keyring, whose keys
# sign every Arch Linux ARM package (the installer populates it with the rest).
image_arch_packages=()
if [[ $OMARCHY_ARCH == aarch64 ]]; then
  image_arch_packages=(archlinuxarm-keyring limine-mkinitcpio-hook limine-snapper-sync snapper)
fi
image_package_list() {
  {
    # The architecture's list: on aarch64 the kernel is the image's and the
    # x86_64-only packages are gone.
    grep -hv '^#\|^$' "$archinstall_packages_file" |
      grep -Fxv -f <(printf '%s\n' "${per_machine_packages[@]}") || true
    grep -hv '^#\|^$' /builder/image.packages
    ((${#image_arch_packages[@]} == 0)) || printf '%s\n' "${image_arch_packages[@]}"
    # xbox-controllers.sh installs linux-omarchy-xpadneo and xpadneo on every
    # install whose only kernel is linux-omarchy (x86_64 and aarch64). Bake
    # them into the image (80 KiB) so flush-packages.sh does not run pacman on
    # every default install; phases_impl.py removes them when another kernel
    # (such as linux-t2) is also installed.
    if [[ -n ${all_packages[*]:-} ]] &&
      grep -qxF linux-omarchy "$archinstall_packages_file" &&
      grep -qxF linux-omarchy-xpadneo < <(printf '%s\n' "${all_packages[@]}") &&
      grep -qxF xpadneo < <(printf '%s\n' "${all_packages[@]}"); then
      printf '%s\n' linux-omarchy-xpadneo xpadneo
    fi
    # The shipped copy, which is what the install reads too. A Snapdragon ISO
    # installs Snapdragon laptops only, so baking its platform set into the
    # root image avoids pacstrapping ~600 MiB of firmware and tools at install
    # time and drops them from the shipped mirror checksums.
    if [[ -n ${OMARCHY_SNAPDRAGON:-} && -f $build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.aarch64-qualcomm.packages ]]; then
      grep -hv '^#\|^$' "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.aarch64-qualcomm.packages"
    else
      grep -hv '^#\|^$' "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.packages"
    fi
    printf '%s\n' "$OMARCHY_RUNTIME_PACKAGE" "$OMARCHY_SETTINGS_PACKAGE" "$OMARCHY_NVIM_PACKAGE"
    if (( ${bake_systemd_boot:-0} )); then
      printf '%s\n' omarchy-boot-systemd
    fi
  } | if [[ -n ${OMARCHY_THOR:-} ]]; then
    # Jetson AGX Thor: raytone-thor-firmware ships usr/lib/firmware/nvidia/tegra264/vic.bin,
    # the same path linux-firmware-nvidia (20261124+) carries: the Thor root
    # image takes the other linux-firmware splits and not the nvidia one.
    grep -Fxv -e linux-firmware -e linux-firmware-nvidia || true
    grep -Ev '^[[:space:]]*(#|$)' /builder/thor/linux-firmware-splits
  elif (( ${bake_systemd_boot:-0} )); then
    grep -Fxv -e limine -e limine-mkinitcpio-hook -e limine-snapper-sync -e omarchy-boot || true
  else
    cat
  fi | sort -u
}
mapfile -t image_packages < <(image_package_list)

# pacstrap resolves the image against the offline repo and, with CacheDir on
# the mirror itself, extracts the package files in place instead of copying
# several GiB into a cache first (the same trick the installer's bind mount
# plays on the target).
image_pacman_conf="$build_cache_dir/pacman-root-image.conf"
sed "/^\[options\]/a CacheDir = /var/cache/omarchy/mirror/offline/" \
  "$build_cache_dir/pacman-offline.conf" >"$image_pacman_conf"

# The image ships as a plain file in the ISO9660 tree next to airootfs.sfs,
# not inside the squashfs: mkarchiso packs its work/iso directory as is, so a
# file seeded there ends up on the ISO with the boot records intact. Read
# straight off the boot medium it skips squashfs's per-block copy,
# mkarchiso no longer copies 3GB into the squashfs, and the
# image can be pulled out of the ISO with any ISO9660 tool. The live system
# finds it at /run/archiso/bootmnt/<install_dir>/<arch>/.
#
# profiledef.sh cannot be sourced standalone (its file_permissions needs
# mkarchiso's declare -A first); read install_dir from it. Its arch is
# "${OMARCHY_ARCH:-x86_64}", the architecture this build is for.
iso_subdir="$(sed -n 's/^install_dir="\(.*\)"$/\1/p' "$build_cache_dir/profiledef.sh")/$OMARCHY_ARCH"
[[ $iso_subdir == ?*/"$OMARCHY_ARCH" ]] || { echo "ERROR: could not read install_dir from profiledef.sh: '$iso_subdir'" >&2; exit 1; }
root_image_dir="$build_cache_dir/work/iso/$iso_subdir"
root_image="$root_image_dir/omarchy-root.sfs"
# The Try Omarchy layer (builder/build-try-layer.sh) beside it, which the
# installer mounts over the image when Try is picked (omarchy-try). Consumer
# media only, on both architectures: the installer offers Try wherever the
# layer is, and OEM factory-flashing media install directly.
try_layer=""
[[ ${OMARCHY_OEM_INSTALL:-} != "1" ]] && try_layer="$root_image_dir/omarchy-try.sfs"
mkdir -p "$root_image_dir"
# Builds from before the raw image left a send stream (and, briefly, its
# checksum) in the persistent build cache, where they would ship inside the
# squashfs.
rm -f /var/cache/omarchy-offline-cache/rootfs/omarchy-root.btrfs* \
  "$build_cache_dir/airootfs/var/cache/omarchy/rootfs/omarchy-root.btrfs"*

# Resolve the root image's exact package closure ahead of time so the shipped
# mirror subset and its checksums are ready before build-root-image.sh finishes,
# allowing mkarchiso's live root build to overlap with the root image build.
rm -rf /tmp/omarchy-image-resolve
mkdir -p /tmp/omarchy-image-resolve
pacman --config "$image_pacman_conf" --noconfirm --dbpath /tmp/omarchy-image-resolve -Sy >/dev/null
if ! image_resolved="$(
  pacman --config "$image_pacman_conf" --noconfirm --dbpath /tmp/omarchy-image-resolve \
    -S --print --print-format $'%n\t%v' "${image_packages[@]}"
)"; then
  echo "ERROR: could not resolve the root image package set from the offline mirror" >&2
  exit 1
fi

# What the ISO ships out of this mirror. mkarchiso pacstraps the live root from
# the complete mirror at build time, but at install time only packages the
# root image does not already hold can ever be downloaded from it: the
# per-machine packages, and whatever omarchy-apply-system adds from
# omarchy-other.packages. The repo db stays complete on purpose: the hardware
# scripts run `pacman -S --needed` over lists that mix packages the image has
# with ones it lacks, and pacman must still resolve every name, even the ones
# it then skips as up to date.
mirror_package_index() {
  bsdtar -xOf "$offline_mirror_dir/offline.db.tar.gz" --include='*/desc' |
    awk '/^%FILENAME%$/ { getline f } /^%NAME%$/ { getline n } /^%VERSION%$/ { getline v; print n "\t" v "\t" f }'
}
image_package_index() {
  find "$image_localdb/local" -maxdepth 2 -name desc -exec \
    awk '/^%NAME%$/ { getline n } /^%VERSION%$/ { getline v; print n "\t" v }' {} +
}
#
# And of what the image lacks, only what an install can reach: the dependency
# closure of the names it can ask for. The rest is the live system's own
# tooling (about 180 packages, 125 MB), downloaded because
# the live root is pacstrapped from this mirror and then left in it.
if ! installable_files="$(
  pacman --config "$online_pacman_conf" --noconfirm \
    --dbpath /tmp/offlinedb -S --print --print-format '%f' "${target_packages[@]}"
)"; then
  echo "ERROR: could not resolve the packages an install can ask for" >&2
  exit 1
fi
# Jetson AGX Thor: the NVIDIA boards' egl-gbm must ship even though the Thor
# provider already satisfies that dependency name in the combined target list.
if (( ${#thor_extra_package_files[@]} )); then
  installable_files+=$'\n'"${thor_extra_package_files[0]}"
fi
# The boot swap package is never in the image, and what it adds to it ships.
if [[ -n $boot_swap_package ]]; then
  mirror_swap_package=$boot_swap_package
  (( ${bake_systemd_boot:-0} )) && mirror_swap_package=omarchy-boot
  if [[ -n ${LOCAL_OMARCHY_BUILD:-} && " ${local_packages[*]} " == *" $mirror_swap_package "* ]]; then
    # What it depends on, as built: the channel's database doesn't know it.
    swap_depends=()
    for archive in "$offline_mirror_dir/$mirror_swap_package"-[0-9]*.pkg.tar.*; do
      [[ $archive == *.sig ]] && continue
      installable_files+=$'\n'"${archive##*/}"
      mapfile -t -O "${#swap_depends[@]}" swap_depends < <(bsdtar -xOf "$archive" .PKGINFO | sed -n 's/^depend = //p')
    done
    (( ${#swap_depends[@]} )) || { echo "ERROR: the $mirror_swap_package build names no dependencies" >&2; exit 1; }
  else
    swap_depends=("$mirror_swap_package")
  fi
  if ! swap_files="$(pacman --config "$online_pacman_conf" --noconfirm \
    --dbpath /tmp/offlinedb -S --print --print-format '%f' "${swap_depends[@]}")"; then
    echo "ERROR: could not resolve the boot stack ($mirror_swap_package)" >&2
    exit 1
  fi
  installable_files+=$'\n'"$swap_files"
fi
shipped_list="$build_cache_dir/airootfs/usr/share/omarchy-iso/offline-mirror.shipped"
# archlinuxarm-keyring stays too, with its signature: on aarch64 validate_boot
# checks the target keyring against them (_validate_package_signing).
awk -F'\t' '
  FILENAME == ARGV[1] { installable[$1] = 1; next }
  FILENAME == ARGV[2] { image[$1 "\t" $2] = 1; next }
  (!(($1 "\t" $2) in image) && ($3 in installable)) || $1 == "archlinuxarm-keyring" { print $3 }
' <(printf '%s\n' "$installable_files") <(printf '%s\n' "$image_resolved") <(mirror_package_index) | sort -u >"$shipped_list"
# grep -c exits 1 on no match; the count check below wants the 0.
shipped_count=$(grep -c . "$shipped_list" || true)
mirror_count=$(mirror_package_index | wc -l)
if (( shipped_count == 0 || shipped_count >= mirror_count )); then
  echo "ERROR: the shipped-mirror selection looks wrong: $shipped_count of $mirror_count packages" >&2
  exit 1
fi
mapfile -t missing_shipped < <(
  {
    cut -f1 <<<"$image_resolved"
    awk -F'\t' 'NR == FNR { shipped[$1] = 1; next } $3 in shipped { print $1 }' \
      "$shipped_list" <(mirror_package_index)
  } | sort -u | missing_required_packages "$OMARCHY_ARCH" "$OMARCHY_KERNEL"
)
if (( ${#missing_shipped[@]} )); then
  echo "ERROR: final $OMARCHY_ARCH image/offline mirror ($OMARCHY_KERNEL) is missing required package(s): ${missing_shipped[*]}" >&2
  exit 1
fi
echo "Shipping $shipped_count of $mirror_count mirror packages; the root image provides the rest."

# The shipped mirror's own checksums, for omarchy-mirror-verify.service: the
# per-machine packages an install pacstraps from it are read off the medium
# like the root image, and a corrupt one would otherwise surface as a pacman
# error after the disk is gone. Its repo db rides along; pacman reads it too.
# So does every package's signature: on aarch64 validate_boot checks the
# target keyring against archlinuxarm-keyring's, after the disk is written
# (on x86_64 about 120 files, 32 KB in all).
mirror_files() {
  local file
  while IFS= read -r file; do
    echo "$file"
    [[ ! -f $file.sig ]] || echo "$file.sig"
  done <"$shipped_list"
  echo offline.db.tar.gz
}
write_mirror_checksums() {
  local mirror_dir=${1:-$offline_mirror_dir}
  local target_airootfs=${2:-$build_cache_dir/airootfs}
  local mirror_sums mirror_bytes mirror_dropin_dir
  mirror_sums="$target_airootfs/usr/share/omarchy-iso/offline-mirror.b3"
  mkdir -p "${mirror_sums%/*}"
  (cd "$mirror_dir" && mirror_files | xargs -d '\n' b3sum) >"$mirror_sums"
  mirror_bytes=$(cd "$mirror_dir" && mirror_files | xargs -d '\n' stat -L -c %s | awk '{ s += $1 } END { print s }')
  mirror_dropin_dir="$target_airootfs/etc/systemd/system/omarchy-mirror-verify.service.d"
  mkdir -p "$mirror_dropin_dir"
  printf '%s\n' "# Generated by build-iso.sh: 2 MiB/s floor over the $mirror_bytes bytes of the shipped mirror." \
    "[Service]" "TimeoutStartSec=$((mirror_bytes / (2 * 1024 * 1024) + 600))" >"$mirror_dropin_dir/50-size-timeout.conf"
  echo "Mirror checksums: $(wc -l <"$mirror_sums") files, $((mirror_bytes >> 20)) MiB"
}

# Live ISO uses the same offline pacman.conf.
cp "$build_cache_dir/pacman-offline.conf" "$build_cache_dir/airootfs/etc/pacman.conf"

# mkarchiso pacstraps the live root from the profile's copy of it. With
# CacheDir on the mirror itself, as for the root image, pacman takes each
# package file where the mirror's db describes it. With pacman's default
# cache, /var/cache/pacman/pkg, it copied them there first, and a file of the
# same name already in that directory won: the container's own pacman fetches
# land there too. A --local-source build of the commit edge had published names
# its packages exactly as edge's are, so the published omarchy-settings-dev was
# taken for the local one and failed the mirror's checksum ("invalid or
# corrupted package"), ending the build.
sed -i "/^\[options\]/a CacheDir = /var/cache/omarchy/mirror/offline/" "$build_cache_dir/pacman-offline.conf"
# Mask fontconfig.hook during mkarchiso's build-time live pacstrap only (the
# shipped airootfs/etc/pacman.conf was already copied untouched above):
# customize_airootfs.sh trims 280 MiB of CJK fonts and runs fc-cache -s -f
# unconditionally right afterwards.
live_hooks_dir=/tmp/omarchy-live-hooks
rm -rf "$live_hooks_dir"
mkdir -p "$live_hooks_dir"
ln -s /dev/null "$live_hooks_dir/fontconfig.hook"
sed -i "/^\[options\]/a HookDir = $live_hooks_dir/" "$build_cache_dir/pacman-offline.conf"

# Stage only the shipped mirror packages and repo db into airootfs rather than
# copying the entire 4.5-5.4 GB build cache and deleting ~1,000 packages later.
# Recompress low-level zstd packages in the staged copy (leaving the persistent
# build cache untouched), verify completeness, then compute
# offline-mirror.b3 over the final staged bytes.
stage_shipped_mirror() {
  local dst=${1:-$build_cache_dir/airootfs/var/cache/omarchy/mirror/offline}
  local meta_root=${2:-$build_cache_dir/airootfs}
  local file staged_count=0
  rm -rf "$dst"
  mkdir -p "$dst"
  cp -a "$offline_mirror_dir"/offline.db* "$offline_mirror_dir"/offline.files* "$dst/"
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    cp -a --reflink=auto "$offline_mirror_dir/$file" "$dst/"
    [[ ! -f "$offline_mirror_dir/$file.sig" ]] || cp -a --reflink=auto "$offline_mirror_dir/$file.sig" "$dst/"
  done <"$shipped_list"
  bash /builder/recompress-offline-mirror.sh "$dst"
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    if [[ ! -f "$dst/$file" ]]; then
      echo "ERROR: shipped mirror selection names a missing package: $file" >&2
      return 1
    fi
    staged_count=$((staged_count + 1))
  done <"$shipped_list"
  if (( staged_count == 0 )); then
    echo "ERROR: refusing to stage an empty shipped mirror" >&2
    return 1
  fi
  write_mirror_checksums "$dst" "$meta_root"
}

image_localdb=/tmp/omarchy-root-image-localdb
run_root_image_build() {
  echo "[timing] root image start $(date +%s)"
  OMARCHY_IMAGE_LOCALDB_COPY="$image_localdb" OMARCHY_IMAGE_SYNC_DBS=/tmp/offlinedb/sync \
    OMARCHY_TRY_LAYER="$try_layer" OMARCHY_TRY_CHANNEL="$OMARCHY_MIRROR" \
    OMARCHY_TRY_NODE_DIR="$build_cache_dir/airootfs/opt/packages" \
    OMARCHY_RENAMED_PACKAGES="$renamed_list" OMARCHY_UNRESOLVED_PACKAGES="$unresolved_list" \
    OMARCHY_SNAPDRAGON="${OMARCHY_SNAPDRAGON:-}" OMARCHY_CIX="${OMARCHY_CIX:-}" OMARCHY_THOR="${OMARCHY_THOR:-}" \
    OMARCHY_HARDWARE_LAYERS="$build_cache_dir/airootfs/usr/share/omarchy-iso/hardware-layers" \
    bash /builder/build-root-image.sh "$image_pacman_conf" "$root_image" "${image_packages[@]}"
  echo "[timing] root image end $(date +%s)"
}

# Denominator for the install dashboard's progress bar: what the image holds
# plus the kernel's closure on top of it, resolved against the image's own
# local db with the pruned mirror, which is the question the installer's delta
# pacstrap asks. Both x86 microcodes already live in the image, and aarch64
# has none. phases.py records expected and actual in the timing JSON, so drift
# shows up in acceptance runs.
prepare_expected_packages_root() {
  local resolve_root=/tmp/omarchy-expected-packages
  rm -rf "$resolve_root"
  mkdir -p "$resolve_root/var/lib/pacman"
  cp -a "$image_localdb/local" "$resolve_root/var/lib/pacman/"
  pacman --config "$build_cache_dir/pacman-offline.conf" \
    --root "$resolve_root" --dbpath "$resolve_root/var/lib/pacman" \
    --noconfirm -Sy >/dev/null || return 1
}

resolve_expected_packages() {
  # $1, if given: a platform's own default set, whose packages the installer
  # adds to the image's plain set on that platform.
  local base_list=${1:-}
  local resolve_root=/tmp/omarchy-expected-packages
  local image_count resolved
  # The kernel an install gets: --needed counts nothing for it while the
  # image carries it, and a kernel no install gets would count one more.
  local -a targets=("$OMARCHY_KERNEL")
  if [[ -n $base_list ]]; then
    mapfile -t -O 1 targets < <(
      grep -hv '^#\|^$' "$base_list" | grep -Fxv -f <(printf '%s\n' "${image_packages[@]}") || true
    )
  fi

  if [[ ${expected_packages_root_ready:-0} != 1 ]]; then
    rm -rf "$resolve_root"
    mkdir -p "$resolve_root/var/lib/pacman"
    cp -a "$image_localdb/local" "$resolve_root/var/lib/pacman/"
    pacman --config "$build_cache_dir/pacman-offline.conf" \
      --root "$resolve_root" --dbpath "$resolve_root/var/lib/pacman" \
      --noconfirm -Sy >/dev/null || return 1
  fi
  image_count=$(find "$resolve_root/var/lib/pacman/local" -mindepth 1 -maxdepth 1 -type d | wc -l)

  # Capture before counting: no pipefail here, so a pacman failure inside a
  # pipeline would become a plausible partial count, which never trips the
  # dashboard's fallback.
  # pacman names the unsatisfied dependency on stdout, so show it on failure.
  if ! resolved="$(pacman --config "$build_cache_dir/pacman-offline.conf" \
    --root "$resolve_root" --dbpath "$resolve_root/var/lib/pacman" \
    --noconfirm -S --print --print-format '%n' --needed "${targets[@]}")"; then
    printf '%s\n' "$resolved" >&2
    return 1
  fi

  echo $(( image_count + $(printf '%s\n' "$resolved" | sort -u | grep -c .) ))
}

write_root_image_checksum() {
  # The installer verifies the image against this before it touches the disk
  # (orchestrator prepare_install_target), so a truncated copy on a badly
  # flashed USB fails the install while it is still free to fail. Next to the
  # image, so it ships on the ISO beside it. A platform layer next to the image
  # (the RTX Spark's, build-root-image.sh) is listed in the same file, so the same
  # boot-time `b3sum --check` covers it.
  (
    cd "$root_image_dir"
    shopt -s nullglob
    b3sum "${root_image##*/}" omarchy-layer.*.tar.zst >"$root_image.b3"
  )
}

stage_snapdragon_firmware() {
  # Snapdragon: each laptop's ADSP firmware, as plain files next to the
  # root image with a SHA256SUMS list. The Qualcomm live initramfs holds only
  # linux-firmware's; the OEM packages' ADSP files are over 300 MiB, over the
  # 128 MiB live initramfs gate (omarchy-iso#128). Without its ADSP a laptop never
  # reports its USB-C plug orientation, so a stick plugged in one way round runs
  # at USB 2. The live initramfs (qualcomm/early-startup) copies the files its
  # board names from here, checked against SHA256SUMS, before it starts the ADSP.
  # Which files to stage comes from the kernel's device trees
  # (qualcomm/stage-medium-firmware.sh).
  local provided_root=$1
  if [[ -n $OMARCHY_SNAPDRAGON ]]; then
    # -Sp prints dependencies too; keep only the packages named here.
    qcom_kernel_file=''
    qcom_tree_packages=()
    qcom_firmware_files=()
    while read -r name file; do
      if [[ $name == "$OMARCHY_KERNEL" ]]; then
        qcom_kernel_file=$file
      elif [[ $name == "$OMARCHY_KERNEL-dtbs" ]]; then
        # The kernel's device trees, when it depends on a package for them.
        qcom_tree_packages=(--trees "$offline_mirror_dir/$file")
      elif [[ " ${qcom_oem_firmware[*]} " == *" $name "* ]]; then
        qcom_firmware_files+=("$offline_mirror_dir/$file")
      fi
    done < <(pacman --config "$online_pacman_conf" --dbpath /tmp/offlinedb -Sp \
      --print-format '%n %f' "$OMARCHY_KERNEL" "${qcom_oem_firmware[@]}")
    [[ -n $qcom_kernel_file ]] || { echo "ERROR: $OMARCHY_KERNEL is not in the offline mirror" >&2; exit 1; }
    bash /builder/qualcomm/stage-medium-firmware.sh \
      --zap-out "$provided_root/usr/lib/firmware" \
      --zap-manifest "$provided_root/usr/share/omarchy-iso/qcom-live-zap.list" \
      "${qcom_tree_packages[@]}" "$offline_mirror_dir/$qcom_kernel_file" \
      "$root_image_dir/qcom-firmware" "${qcom_firmware_files[@]}"
    # Include shipped omarchy-platform-qualcomm board-support packages as well:
    # they can carry provided.d lists for boot-firmware-loaded blobs (e.g.
    # Glymur SOCCP) without providing qcom-firmware-<folder>.
    local qcom_platform_files qcom_provided_output
    qcom_platform_files=$(qcom_shipped_platform_package_files \
      "$offline_mirror_dir/offline.db.tar.gz" "$shipped_list" "$offline_mirror_dir") || return
    qcom_provided_output=$(
      set -o pipefail
      {
        if (( ${#qcom_firmware_files[@]} )); then
          printf '%s\n' "${qcom_firmware_files[@]}"
        fi
        if [[ -n $qcom_platform_files ]]; then
          printf '%s\n' "$qcom_platform_files"
        fi
      } | LC_ALL=C sort -u
    ) || return
    qcom_provided_files=()
    if [[ -n $qcom_provided_output ]]; then
      mapfile -t qcom_provided_files <<<"$qcom_provided_output"
    fi
    stage_live_qcom_provided_lists "$provided_root" "${qcom_provided_files[@]}"
  fi
}

finalize_root_image_metadata() {
  # $1: airootfs tree where post-image files go (profile airootfs before
  # mkarchiso, or work/<arch>/airootfs between pass 1 and pass 2).
  # $2: optional --skip-checksum-and-qcom when the overlap path already runs both
  # concurrently with mkarchiso.
  local target_airootfs=$1
  local skip_async=${2:-}

  # Cross-check that the packages actually installed into the root image match
  # what was pre-resolved for offline-mirror.shipped.
  local mismatch
  mismatch=$(LC_ALL=C comm -3 <(printf '%s\n' "$image_resolved" | LC_ALL=C sort) <(image_package_index | LC_ALL=C sort))
  if [[ -n $mismatch ]]; then
    printf '%s\n' "$mismatch" >&2
    echo "ERROR: root image packages differed from pre-resolved package set" >&2
    exit 1
  fi

  if [[ $skip_async != "--skip-checksum-and-qcom" ]]; then
    write_root_image_checksum
    stage_snapdragon_firmware "$target_airootfs"
  fi

  # Bound the boot-time hash: Type=oneshot units are exempt from systemd's
  # default start timeout, so a stick that stalls reads instead of returning an
  # error would hang omarchy-root-image-verify.service -- and with it the
  # install -- forever. Budget a floor of 2 MiB/s over the image size (a USB 2.0
  # port sustains ~30 MB/s; the margin covers the idle-class hash yielding to
  # the live system's page-ins) plus ten minutes of slack for boot. On timeout
  # systemd sets Result=timeout and omarchy-wait-root-image-verify turns that
  # into a "medium too slow" message instead of the corrupt-medium one.
  # The platform layers beside the image are read in the same hash.
  root_image_files=("$root_image" "${root_image%/*}"/omarchy-layer.*.tar.zst)
  [[ -e ${root_image_files[-1]} ]] || unset 'root_image_files[-1]'
  root_image_bytes=$(stat -c %s "${root_image_files[@]}" | awk '{ bytes += $1 } END { print bytes }')
  verify_dropin_dir="$target_airootfs/etc/systemd/system/omarchy-root-image-verify.service.d"
  mkdir -p "$verify_dropin_dir"
  cat >"$verify_dropin_dir/50-size-timeout.conf" <<EOF
# Generated by build-iso.sh: 2 MiB/s floor over the root image and its layers, $root_image_bytes bytes.
[Service]
TimeoutStartSec=$((root_image_bytes / (2 * 1024 * 1024) + 600))
EOF

  # Prepare and sync /tmp/omarchy-expected-packages once for the generic and
  # per-platform target package resolutions below.
  if ! prepare_expected_packages_root; then
    echo "ERROR: could not prepare the offline package database for target count resolution." >&2
    exit 1
  fi
  local expected_packages_root_ready=1

  # Both failures are worth the build: -S --print only aborts when a target is
  # missing from the offline repo, which would fail the delta pacstrap the same
  # way, and the count is image packages plus the kernel closure, so one outside
  # the plausible range means the root image itself is short of packages. (The
  # dashboard falls back to a time-based curve without the file, but nothing
  # else would catch a short image before an install.)
  if ! expected_packages="$(resolve_expected_packages)"; then
    echo "ERROR: could not resolve the target package count from the offline mirror." >&2
    echo "       pacman -S --print aborts the whole transaction if any single target" >&2
    echo "       is missing, so this almost certainly means the installer's delta" >&2
    echo "       pacstrap would fail the same way." >&2
    exit 1
  fi
  if (( expected_packages < 600 || expected_packages > 2000 )); then
    echo "ERROR: resolved target package count $expected_packages is outside the" >&2
    echo "       expected 600-2000 range. The count is the image's package count" >&2
    echo "       plus the kernel closure, so this means the root image is short." >&2
    exit 1
  fi
  printf '%s\n' "$expected_packages" \
    >"$target_airootfs/usr/share/omarchy-iso/expected-packages"
  echo "Target install resolves to $expected_packages packages."

  # One count for each platform's own default set (aarch64 boards), which the
  # dashboard picks on that platform (phases._expected_package_count).
  for platform_list in "$build_cache_dir"/airootfs/usr/share/omarchy-iso/omarchy-base.*.packages; do
    [[ -f $platform_list ]] || continue
    platform=${platform_list##*/omarchy-base.}
    platform=${platform%.packages}
    if ! expected_packages="$(resolve_expected_packages "$platform_list")"; then
      echo "ERROR: could not resolve the target package count for $platform from the offline mirror." >&2
      exit 1
    fi
    printf '%s\n' "$expected_packages" \
      >"$target_airootfs/usr/share/omarchy-iso/expected-packages.$platform"
    echo "Target install on $platform resolves to $expected_packages packages."
  done
}

# The boot menus' theme (builder/boot-menu-theme.sh). x86_64's BIOS menu
# draws on its splash. GRUB boots Install at once and shows its menu only when
# that boot fails. aarch64 carries no theme.
build_boot_menu_theme() {
  if [[ $OMARCHY_ARCH == aarch64 ]]; then
    rm -rf "$build_cache_dir/grub/themes"
  else
    settings_archive=$(find "$offline_mirror_dir" -maxdepth 1 -name "$OMARCHY_SETTINGS_PACKAGE-[0-9]*.pkg.tar.*" ! -name '*.sig' | head -1)
    if [[ -z $settings_archive ]]; then
      echo "ERROR: $OMARCHY_SETTINGS_PACKAGE is not in the offline mirror, so the boot menu has no logo" >&2
      return 1
    fi
    build_grub_theme "$build_cache_dir/grub/themes/omarchy" "$settings_archive" || return 1
    build_syslinux_splash "$build_cache_dir/syslinux/splash.png" "$settings_archive" || return 1
  fi
}

# Overlap build-root-image.sh, stage_shipped_mirror (recompression + checksums),
# Snapdragon firmware staging, and mkarchiso's live root pacstrap, initramfs,
# customize_airootfs and bootmodes. Pre-stamping mkarchiso's _run_once markers
# for mksquashfs and xorriso lets pass 1 build the live root immediately without
# waiting for mirror recompression (and without copying 1.1 GiB of packages
# through _make_custom_airootfs), then pass 2a squashes airootfs.sfs while
# omarchy-root.sfs is hashed in parallel, and pass 2b writes the final ISO.
mkarchiso_path=$(command -v "$mkarchiso_command")
overlap_mkarchiso=0
if grep -Fq '_run_once _prepare_airootfs_image' "$mkarchiso_path" &&
   grep -Fq '_run_once _build_iso_image' "$mkarchiso_path" &&
   grep -Fq '_run_once "_build_buildmode_${buildmode}"' "$mkarchiso_path"; then
  overlap_mkarchiso=1
fi

# Jetson AGX Thor: the live root cannot install linux-firmware-nvidia next to
# raytone-thor-firmware (both own usr/lib/firmware/nvidia/tegra264/vic.bin),
# so stage the package file in the live airootfs for customize_airootfs.sh,
# which unpacks its NVIDIA firmware (nouveau's GSP files for GB10 / RTX Spark)
# there before the live root is squashed. Staged here, before mkarchiso runs,
# so both the overlap and the plain path carry it.
if [[ -n ${OMARCHY_THOR:-} && $OMARCHY_ARCH == aarch64 ]]; then
  nvidia_firmware_pkg=$(find "$offline_mirror_dir" -maxdepth 1 -name 'linux-firmware-nvidia-[0-9]*.pkg.tar.*' ! -name '*.sig' | head -1)
  if [[ -z $nvidia_firmware_pkg ]]; then
    echo "ERROR: --thor build: linux-firmware-nvidia is missing from the offline mirror" >&2
    exit 1
  fi
  install -Dm0644 "$nvidia_firmware_pkg" "$build_cache_dir/airootfs/usr/share/omarchy-iso/${nvidia_firmware_pkg##*/}"
fi

# Build the ISO into a fresh staging directory on /out/ (same filesystem, so
# mv is an instant rename) so the size gate checks only the ISO this build
# produced, never pre-existing foreign-arch ISOs sharing /out/
# (bin/omarchy-iso-make mounts release/ there).
iso_staging=$(mktemp -d /out/.omarchy-iso-out.XXXXXX)
trap 'rm -rf "$iso_staging"' EXIT
if (( overlap_mkarchiso )); then
  # Ensure airootfs has no staged mirror during pass 1 so customize_airootfs.sh
  # finishes trimming firmware/fonts/fc-cache and exits cleanly at its mirror
  # presence check, while stage_shipped_mirror runs in parallel and moves the
  # finished mirror directly into work/<arch>/airootfs before pass 2.
  rm -rf "$build_cache_dir/airootfs/var/cache/omarchy/mirror/offline"
  # Strip the staged-mirror file_permissions entry from the container copy of
  # profiledef.sh so pass 1's _make_custom_airootfs does not fail realpath on
  # the not-yet-moved directory; we apply 0:0:775 after moving it in below.
  sed -i '\|^[[:space:]]*\["/var/cache/omarchy/mirror/offline/"\]=|d' "$build_cache_dir/profiledef.sh"
  staged_mirror_dir="$build_cache_dir/staged-mirror"
  staged_mirror_meta="$build_cache_dir/staged-mirror-meta"
  rm -rf "$staged_mirror_dir" "$staged_mirror_meta"
  mkdir -p "$staged_mirror_meta"

  stage_mirror_log=/tmp/omarchy-stage-mirror.log
  {
    echo "[timing] stage mirror start $(date +%s)"
    stage_shipped_mirror "$staged_mirror_dir" "$staged_mirror_meta"
    echo "[timing] stage mirror end $(date +%s)"
  } >"$stage_mirror_log" 2>&1 &
  stage_mirror_pid=$!

  root_image_log=/tmp/omarchy-root-image.log
  run_root_image_build >"$root_image_log" 2>&1 &
  root_image_pid=$!

  qcom_fw_pid=""
  qcom_fw_log=/tmp/omarchy-qcom-fw.log
  qcom_provided_dir=/tmp/omarchy-qcom-provided
  if [[ -n $OMARCHY_SNAPDRAGON ]]; then
    rm -rf "$qcom_provided_dir"
    mkdir -p "$qcom_provided_dir"
    stage_snapdragon_firmware "$qcom_provided_dir" >"$qcom_fw_log" 2>&1 &
    qcom_fw_pid=$!
  fi

  mkarchiso_prep_status=0
  if build_boot_menu_theme; then
    mkdir -p "$build_cache_dir/work"
    touch "$build_cache_dir/work/base._prepare_airootfs_image" \
          "$build_cache_dir/work/iso._build_iso_image"
    echo "[timing] mkarchiso start $(date +%s)"
    "$mkarchiso_command" -v -w "$build_cache_dir/work/" -o "$iso_staging/" "$build_cache_dir/" || mkarchiso_prep_status=$?
    echo "[timing] mkarchiso prep end $(date +%s)"
  else
    mkarchiso_prep_status=$?
  fi

  # Join the root image first so its checksum and metadata finalization can
  # overlap with any remaining mirror recompression.
  root_image_status=0
  wait "$root_image_pid" || root_image_status=$?
  cat "$root_image_log"

  pacstrap_airootfs="$build_cache_dir/work/$OMARCHY_ARCH/airootfs"
  root_checksum_pid=""
  finalize_status=0
  if (( root_image_status == 0 && mkarchiso_prep_status == 0 )); then
    write_root_image_checksum &
    root_checksum_pid=$!
    ( finalize_root_image_metadata "$pacstrap_airootfs" --skip-checksum-and-qcom ) || finalize_status=$?
  fi

  stage_mirror_status=0
  wait "$stage_mirror_pid" || stage_mirror_status=$?
  cat "$stage_mirror_log"

  qcom_fw_status=0
  if [[ -n $qcom_fw_pid ]]; then
    wait "$qcom_fw_pid" || qcom_fw_status=$?
    cat "$qcom_fw_log"
  fi

  if (( root_image_status != 0 || mkarchiso_prep_status != 0 || finalize_status != 0 || stage_mirror_status != 0 || qcom_fw_status != 0 )); then
    [[ -n $root_checksum_pid ]] && wait "$root_checksum_pid" 2>/dev/null || true
    (( root_image_status == 0 )) || exit "$root_image_status"
    (( finalize_status == 0 )) || exit "$finalize_status"
    (( stage_mirror_status == 0 )) || exit "$stage_mirror_status"
    (( qcom_fw_status == 0 )) || exit "$qcom_fw_status"
    exit "$mkarchiso_prep_status"
  fi

  # Place the finished mirror into work/<arch>/airootfs by same-filesystem
  # rename and restore the exact 0:0:775 permissions declared in profiledef.sh.
  # Copy only leaf metadata files (never /usr or /etc directory mtimes) so
  # systemd-update-done's ConditionNeedsUpdate= stamps stay newer than /usr.
  mkdir -p "$pacstrap_airootfs/var/cache/omarchy/mirror"
  rm -rf "$pacstrap_airootfs/var/cache/omarchy/mirror/offline"
  mv "$staged_mirror_dir" "$pacstrap_airootfs/var/cache/omarchy/mirror/offline"
  chown -fhR 0:0 "$pacstrap_airootfs/var/cache/omarchy/mirror/offline"
  chmod -fhR 775 "$pacstrap_airootfs/var/cache/omarchy/mirror/offline"
  install -Dm644 "$staged_mirror_meta/usr/share/omarchy-iso/offline-mirror.b3" \
    "$pacstrap_airootfs/usr/share/omarchy-iso/offline-mirror.b3"
  install -Dm644 "$staged_mirror_meta/etc/systemd/system/omarchy-mirror-verify.service.d/50-size-timeout.conf" \
    "$pacstrap_airootfs/etc/systemd/system/omarchy-mirror-verify.service.d/50-size-timeout.conf"
  rm -rf "$staged_mirror_meta"

  if [[ -n $OMARCHY_SNAPDRAGON && -d $qcom_provided_dir/usr/share/qcom-firmware-extract/provided.d ]]; then
    mkdir -p "$pacstrap_airootfs/usr/share/qcom-firmware-extract/provided.d"
    cp -a "$qcom_provided_dir/usr/share/qcom-firmware-extract/provided.d/." \
      "$pacstrap_airootfs/usr/share/qcom-firmware-extract/provided.d/"
  fi
  if [[ -n $OMARCHY_SNAPDRAGON && -d $qcom_provided_dir/usr/lib/firmware ]]; then
    while IFS= read -r -d '' rel; do
      install -Dm0644 "$qcom_provided_dir/usr/lib/firmware/$rel" \
        "$pacstrap_airootfs/usr/lib/firmware/$rel"
    done < <(cd "$qcom_provided_dir/usr/lib/firmware" && find . -type f -printf '%P\0')
  fi
  if [[ -n $OMARCHY_SNAPDRAGON && -f $qcom_provided_dir/usr/share/omarchy-iso/qcom-live-zap.list ]]; then
    install -Dm0644 "$qcom_provided_dir/usr/share/omarchy-iso/qcom-live-zap.list" \
      "$pacstrap_airootfs/usr/share/omarchy-iso/qcom-live-zap.list"
  fi
  rm -rf "$qcom_provided_dir"

  # Pass 2a: dedup + mksquashfs airootfs.sfs + sha512sum while omarchy-root.sfs
  # finishes hashing in the background (iso._build_iso_image stays stamped).
  rm -f "$build_cache_dir/work/base._prepare_airootfs_image" \
        "$build_cache_dir/work/build._build_buildmode_iso"
  echo "[timing] mkarchiso pack start $(date +%s)"
  # The live system goes in as a layer over the root image, which then carries
  # what both hold (builder/mksquashfs-shim, builder/dedup-airootfs.sh).
  mkarchiso_pack_status=0
  OMARCHY_ROOT_IMAGE="$root_image" PATH="/builder/mksquashfs-shim:$PATH" \
    "$mkarchiso_command" -v -w "$build_cache_dir/work/" -o "$iso_staging/" "$build_cache_dir/" || mkarchiso_pack_status=$?

  root_checksum_status=0
  wait "$root_checksum_pid" || root_checksum_status=$?
  (( mkarchiso_pack_status == 0 )) || exit "$mkarchiso_pack_status"
  (( root_checksum_status == 0 )) || exit "$root_checksum_status"

  # Pass 2b: xorriso ISO assembly once omarchy-root.sfs.b3 is in work/iso/.
  rm -f "$build_cache_dir/work/iso._build_iso_image" \
        "$build_cache_dir/work/build._build_buildmode_iso"
  "$mkarchiso_command" -v -w "$build_cache_dir/work/" -o "$iso_staging/" "$build_cache_dir/"
  echo "[timing] mkarchiso end $(date +%s)"
else
  build_boot_menu_theme || exit 1
  stage_shipped_mirror
  run_root_image_build
  finalize_root_image_metadata "$build_cache_dir/airootfs"
  echo "[timing] mkarchiso start $(date +%s)"
  # The live system goes in as a layer over the root image, which then carries
  # what both hold (builder/mksquashfs-shim, builder/dedup-airootfs.sh).
  OMARCHY_ROOT_IMAGE="$root_image" PATH="/builder/mksquashfs-shim:$PATH" \
    "$mkarchiso_command" -v -w "$build_cache_dir/work/" -o "$iso_staging/" "$build_cache_dir/"
  echo "[timing] mkarchiso end $(date +%s)"
fi

# Before the ISO leaves the staging directory, whose trap removes it.
fail_on_swallowed_errors || exit 1

built_isos=()
for iso in "$iso_staging"/*.iso; do
  [[ -f $iso ]] || continue
  dest="/out/$(basename "$iso")"
  mv -f "$iso" "$dest"
  built_isos+=("$dest")
done
rm -rf "$iso_staging"
trap - EXIT

# Match host UID/GID on the output before any post-build gate can exit, so a
# failed size check still leaves the produced ISO owned by the host user.
if [[ -n $HOST_UID && -n $HOST_GID ]]; then
  chown -R "$HOST_UID:$HOST_GID" /out/
fi

# Firmware has to find the ISO's partitions in a GPT it accepts, or a USB disk
# that reports itself as fixed may never appear in the boot menu
# (builder/iso-partition-table.sh).
for built_iso in "${built_isos[@]}"; do
  if ! iso_has_valid_gpt "$built_iso"; then
    echo "ERROR: $built_iso has no valid GPT: blkid finds none behind a protective MBR entry" >&2
    exit 1
  fi
done

# The live initramfs must stay small enough for GRUB and the kernel to place
# it. omarchy-iso#128: at 241 MiB (every DRM driver's firmware, via the kms
# hook) GRUB could not allocate it on a Lenovo Yoga's EFI memory map and booted
# the kernel without it; measured under OVMF it needs 1 GB of RAM where the
# 91 MiB one boots in 512 MB. 128 MiB leaves headroom over today's size and
# none for that class of regression.
live_initramfs_limit=$((128 * 1024 * 1024))
for live_initramfs in "$build_cache_dir/work/iso/${iso_subdir%/*}/boot/$OMARCHY_ARCH"/initramfs-*.img; do
  [[ -f $live_initramfs ]] || { echo "ERROR: no live initramfs under work/iso/${iso_subdir%/*}/boot/$OMARCHY_ARCH" >&2; exit 1; }
  live_initramfs_bytes=$(stat -c %s "$live_initramfs")
  echo "live initramfs $(basename "$live_initramfs"): $live_initramfs_bytes bytes"
  if (( live_initramfs_bytes > live_initramfs_limit )); then
    echo "ERROR: live initramfs is $live_initramfs_bytes bytes, over the $live_initramfs_limit limit (omarchy-iso#128)" >&2
    exit 1
  fi
done

# Try Omarchy runs the live kernel with the root image's modules
# (builder/try-kernel.sh).
if [[ -n $try_layer ]]; then
  check_try_kernel "$build_cache_dir/work/$OMARCHY_ARCH/airootfs" "$image_localdb" "$OMARCHY_KERNEL" || exit 1
fi

# The x86_64 ISO has to fit an 8 GB stick. Fail over 7.7 GB and warn over
# 7.5 GB, so an image or mirror that grows shows up in the build that grew it.
# ARM images are not limited to an 8 GB stick. A fast build (--fast, which
# pull-request CI makes) compresses the root image at zstd 1, not the shipped
# 15: the same ISO measured 7.76 GB fast and 7.03 GB as shipped. So a fast
# build only reports its size, and the nightly and release builds, at the
# shipped compression, hold the limit.
check_iso_size() {
  local iso=$1 iso_bytes iso_fail_bytes=7700000000 iso_warn_bytes=7500000000
  iso_bytes=$(stat -c %s "$iso") || return 1
  echo "ISO ${iso##*/}: $iso_bytes bytes"
  [[ $OMARCHY_ARCH == "x86_64" ]] || return 0
  if [[ ${OMARCHY_FAST_COMPRESSION:-} == 1 ]]; then
    echo "${iso##*/} is a fast build, larger than the shipped one; builds at the shipped compression hold the $iso_fail_bytes limit for an 8 GB stick"
  elif (( iso_bytes > iso_fail_bytes )); then
    echo "ERROR: ${iso##*/} is $iso_bytes bytes, over the $iso_fail_bytes limit for an 8 GB stick" >&2
    return 1
  elif (( iso_bytes > iso_warn_bytes )); then
    echo "WARNING: ${iso##*/} is $iso_bytes bytes, over $iso_warn_bytes; $iso_fail_bytes fails the build" >&2
  fi
}
for iso in "${built_isos[@]}"; do
  [[ -f $iso ]] || continue
  check_iso_size "$iso" || exit 1
done
