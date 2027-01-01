#!/usr/bin/env bash
# shellcheck disable=SC2034

iso_name="omarchy"
[[ ${OMARCHY_OEM_INSTALL:-} == "1" ]] && iso_name="omarchy-oem"
[[ -n ${OMARCHY_PRESET:-} ]] && iso_name="$iso_name-$OMARCHY_PRESET"
iso_label="OMARCHY_$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y%m)"
iso_publisher="Omarchy <https://omarchy.org>"
iso_application="Omarchy Installer"
iso_version="$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y.%m.%d)"
install_dir="arch"
buildmodes=('iso')
# build-iso.sh exports OMARCHY_ARCH into the mkarchiso environment. aarch64
# firmware is UEFI-only, so the BIOS syslinux boot mode is dropped there.
arch="${OMARCHY_ARCH:-x86_64}"
if [[ $arch == aarch64 ]]; then
  bootmodes=('uefi.grub')
else
  bootmodes=('bios.syslinux' 'uefi.grub')
fi
pacman_conf="pacman-offline.conf"
airootfs_image_type="squashfs"
# Package archives in the offline mirror are already zstd-compressed. Storing
# them in an outer stream saves little space but makes pacman decompress the
# outer layer while hashing and extracting every package during installation.
# (The root image stream is a plain file on the ISO, outside the squashfs.)
#
# Everything else in the live root is zstd rather than xz. Squashfs decompresses
# on the page-fault path through a single stream (CONFIG_SQUASHFS_DECOMP_SINGLE),
# where xz manages ~100MB/s against zstd's ~900MB/s, and the live root is read
# cold on every boot: kernel, plymouth, systemd, python, archinstall, gum. The
# whole ISO grows well under a percent for it, and with no x86 BCJ filter the
# same options build the aarch64 image too.
airootfs_zstd_level=19
[[ ${OMARCHY_FAST_COMPRESSION:-} == "1" ]] && airootfs_zstd_level=1
# Jetson AGX Thor: the L4T kernel has SQUASHFS_XZ and no
# SQUASHFS_ZSTD, so the Thor image stores the live root (and the root image,
# builder/build-root-image.sh) as xz; every other build keeps zstd.
if [[ -n ${OMARCHY_THOR:-} ]]; then
  airootfs_image_tool_options=(
    '-comp' 'xz'
    '-b' '1M'
    '-action' 'uncompressed@subpathname(var/cache/omarchy/mirror/offline)'
  )
else
  airootfs_image_tool_options=(
    '-comp' 'zstd'
    '-Xcompression-level' "$airootfs_zstd_level"
    '-b' '1M'
    '-action' 'uncompressed@subpathname(var/cache/omarchy/mirror/offline)'
  )
fi
bootstrap_tarball_compression=('zstd' '-c' '-T0' '--auto-threads=logical' '--long' '-19')
file_permissions=(
  ["/etc/shadow"]="0:0:400"
  ["/root"]="0:0:750"
  ["/root/.automated_script.sh"]="0:0:755"
  ["/root/.gnupg"]="0:0:700"
  ["/root/configurator"]="0:0:755"
  ["/root/customize_airootfs.sh"]="0:0:755"
  ["/usr/local/bin/choose-mirror"]="0:0:755"
  ["/usr/local/bin/omarchy-cidata-load"]="0:0:755"
  ["/usr/local/bin/omarchy-wait-greeter-ready"]="0:0:755"
  ["/usr/local/bin/omarchy-wait-root-image-verify"]="0:0:755"
  ["/usr/local/bin/omarchy-image-write"]="0:0:755"
  ["/usr/local/bin/omarchy-iso-cleanup-disk"]="0:0:755"
  ["/usr/local/bin/omarchy-release-install-target"]="0:0:755"
  ["/usr/local/bin/omarchy-install-dashboard"]="0:0:755"
  ["/usr/local/bin/omarchy-install-diagnose-media"]="0:0:755"
  ["/etc/systemd/system-generators/omarchy-luks-calibrate-order"]="0:0:755"
  ["/usr/local/bin/omarchy-luks-calibrate"]="0:0:755"
  ["/usr/local/bin/omarchy-installer-cpus"]="0:0:755"
  ["/usr/local/bin/omarchy-try"]="0:0:755"
  ["/usr/local/bin/omarchy-iso-install"]="0:0:755"
  ["/usr/local/bin/omarchy-target-keyring-early"]="0:0:755"
  ["/usr/local/bin/omarchy-cache-warm"]="0:0:755"
  ["/usr/local/sbin/omarchy-n1x-live-probe"]="0:0:755"
  ["/var/cache/omarchy/mirror/offline/"]="0:0:775"
)
