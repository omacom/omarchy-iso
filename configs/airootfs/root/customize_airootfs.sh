#!/bin/bash
#
# Runs inside the live root while mkarchiso builds it, after the live packages
# were pacstrapped from the bundled mirror. Drop the package files the root
# image already provides (build-iso.sh lists what to keep); nothing at install
# time can download them, since the same versions are installed from the
# image. The repo db is left complete so `pacman -S --needed` over package
# lists that mix image packages with new ones still resolves every name.

set -euo pipefail

# Stamp the ConditionNeedsUpdate= markers before anything below can exit early.
# pacstrap leaves /etc newer than the ld.so.cache, the journal catalog and the
# sysusers stamp it just wrote, so on every live boot systemd re-runs
# ldconfig.service, systemd-journal-catalog-update.service and
# systemd-sysusers.service against a read-only squashfs that cannot have
# changed since it was built. Measured on the live ISO: "Rebuild Dynamic Linker
# Cache" takes 403 ms, plus the catalog and sysusers runs.
#
# The installer does the same for the installed system. systemd-update-done
# is not in PATH: systemd ships it under /usr/lib/systemd, which is where the
# installer calls it from in the target too. If it is missing, the systemd
# layout is unexpected and live boots redo the work: slower, but not a build
# failure, so warn instead of failing.
if [[ -x /usr/lib/systemd/systemd-update-done ]]; then
  if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
    touch -m -d "@$SOURCE_DATE_EPOCH" /usr
  fi
  /usr/lib/systemd/systemd-update-done
  echo "Stamped /etc/.updated and /var/.updated; live boots skip ldconfig, the journal catalog and sysusers."
else
  echo "WARNING: /usr/lib/systemd/systemd-update-done missing; every live boot will redo the update units" >&2
fi

# Every boot of the stick runs this system first, whether the person goes on
# to install or to Just try, and Just try promises to leave the machine as it
# found it. Two things here would not:
#   - The clock. timesyncd keeps the kernel from writing the system time to
#     the RTC every 11 minutes only when the RTC is declared local time
#     (systemd's timesyncd-manager.c), and Windows keeps its RTC in local
#     time. The live system never sets a timezone, so local time is UTC and
#     the clock reads the same.
#   - systemd-hibernate-clear.service deletes the HibernateLocation EFI
#     variable an installed system hibernated with, since this boot did not
#     resume from it.
#   - mdadm's udev rule starts any RAID array whose members it finds, and a
#     started array can write its metadata or begin a resync. The installer
#     needs no array running: it wipes the disk it installs on, member
#     signatures included (omarchy-iso-cleanup-disk).
printf '0.0 0 0\n0\nLOCAL\n' >/etc/adjtime
systemctl mask systemd-hibernate-clear.service
ln -sf /dev/null /etc/udev/rules.d/64-md-raid-assembly.rules

# omarchy-settings installs a 60- rule that puts every disk on kyber, and the
# ISO's 72- rule immediately puts internal disks back on none or mq-deadline.
# Each whole-disk udev change event then switches the NVMe scheduler twice
# (57-75 ms per event on a Dell XPS 16, adding 0.22 s across cleanup and
# partitioning). Drop the 60- rule from the live root; the installed system
# keeps its own copy from the root image.
rm -f /etc/udev/rules.d/60-omarchy-io-scheduler.rules

# The live system installs from the stick and never joins a network on its
# own: the configurator has no Wi-Fi step, and the one network call it makes
# (tzupdate, for a timezone guess) only works over a cable that is already
# plugged in. So firmware for radios, datacenter NICs, cameras and ARM SoCs is
# 330 MB of ISO that no driver in this system can ask for. What stays is
# everything a machine may need to show the installer and speak it: GPU
# firmware (a GPU driver that fails for want of firmware has already taken the
# screen from the firmware framebuffer, and nouveau needs nvidia/ for GSP),
# audio, microcode, and wired NICs. A --thor live root keeps the Tegra firmware
# its L4T kernel runs with, and unpacks the NVIDIA package's firmware below.
# Under qcom/, keep only the top-level Adreno GPU microcode blobs (~2.4 MiB
# uncompressed across Adreno generations) and the tiny per-board GPU zap shaders
# (qcdxkmsuc*.mbn*, gen*_zap.mbn*; ~2-12 KiB each), dropping the large
# ADSP/CDSP/modem/video blobs: msm requests both microcode and the board zap
# shader during early bind / DRM open, and Try Omarchy soft-reboots with the
# already-bound msm driver. The DSP
# firmware a Snapdragon live boot needs before the medium appears is in its
# UKI's own initramfs, which build-iso.sh has this script build before it gets
# here.
# The installed system gets its firmware from the root image, not from here.
fw=/usr/lib/firmware
if [[ -d $fw ]]; then
  before=$(du -sm "$fw" | cut -f1)
  # Jetson AGX Thor: a --thor live root carries raytone-thor-linux and, with
  # it, raytone-thor-firmware (nvidia/tegra264/vic.bin for the running L4T
  # kernel); that firmware is in use and stays. Other images drop it all.
  tegra_fw=("$fw"/nvidia/tegra*)
  [[ -f /usr/share/omarchy-iso/linux-firmware-splits ]] && tegra_fw=()
  rm -rf "$fw"/intel/iwlwifi "$fw"/intel/ibt-* "$fw"/iwlwifi-* \
    "$fw"/mediatek "$fw"/mrvl "$fw"/ath[0-9]* "$fw"/ar3k "$fw"/brcm "$fw"/cypress \
    "$fw"/rtw88 "$fw"/rtw89 "$fw"/rtlwifi "$fw"/rtl_bt "$fw"/ti-connectivity "$fw"/qca \
    "$fw"/nxp "$fw"/libertas "$fw"/mwl8k "$fw"/mwlwifi "$fw"/airoha \
    "$fw"/wfx "$fw"/rsi "$fw"/mt76* "$fw"/mt79* \
    "$fw"/dpaa2 "$fw"/cxgb3 "$fw"/cxgb4 "$fw"/mellanox "$fw"/netronome "$fw"/liquidio \
    "$fw"/qed "$fw"/cavium "$fw"/intel/ice \
    "$fw"/dvb-* "$fw"/v4l-* "$fw"/intel/ipu* "$fw"/intel/vsc "$fw"/intel/irci* \
    "$fw"/imx "$fw"/meson "$fw"/rockchip "$fw"/powervr "${tegra_fw[@]}" \
    "$fw"/amlogic "$fw"/cnm "$fw"/cadence "$fw"/ti-keystone "$fw"/microchip
  if [[ -d $fw/arm ]]; then
    # On --cix images (linux-omarchy-cix), keep arm/mali so panthor can load
    # mali_csffw.bin after linlon_dp takes over the display; other images drop
    # all of arm/.
    if [[ $(cat "${OMARCHY_ISO_KERNEL_FILE:-/root/omarchy_kernel}" 2>/dev/null || true) == linux-omarchy-cix ]]; then
      find "$fw/arm" -mindepth 1 -maxdepth 1 ! -name mali -exec rm -rf -- {} +
    else
      rm -rf "$fw/arm"
    fi
  fi
  if [[ -d $fw/qcom ]]; then
    zap_keep_list=${OMARCHY_QCOM_ZAP_MANIFEST:-/usr/share/omarchy-iso/qcom-live-zap.list}
    zap_keep_args=()
    if [[ -f $zap_keep_list ]]; then
      while IFS= read -r rel; do
        [[ -n $rel ]] && zap_keep_args+=(-o -path "$fw/$rel")
      done <"$zap_keep_list"
    fi
    find "$fw/qcom" -mindepth 1 \( -type f -o -type l \) \
      ! \( \
        \( -path "$fw/qcom/*" ! -path "$fw/qcom/*/*" \( \
          -name 'gen*_sqe.fw*' -o -name 'gen*_gmu.bin*' -o -name 'gen*_aqe.fw*' \
          -o -name 'a*_sqe.fw*' -o -name 'a*_gmu.bin*' -o -name 'gmu_gen*.bin*' \
        \) \) \
        -o -name 'qcdxkmsuc*.mbn*' -o -name 'gen*_zap.mbn*' \
        "${zap_keep_args[@]}" \
      \) -delete
    find "$fw/qcom" -mindepth 1 -depth -type d -empty -delete
  fi
  echo "Live firmware: ${before} MB -> $(du -sm "$fw" | cut -f1) MB (no radio, datacenter NIC, camera or SoC firmware)."
fi

# Jetson AGX Thor: the --thor live list takes linux-firmware's splits without
# linux-firmware-nvidia, which cannot be installed next to
# raytone-thor-firmware (both own usr/lib/firmware/nvidia/tegra264/vic.bin).
# The other boards this image boots (GB10, RTX Spark) still need nouveau's
# NVIDIA firmware: unpack it from the package file build-iso.sh staged in
# /usr/share/omarchy-iso, leaving the Tegra firmware to raytone-thor-firmware.
if [[ -f /usr/share/omarchy-iso/linux-firmware-splits ]]; then
  nvidia_extracted=0
  for nvidia_pkg in /usr/share/omarchy-iso/linux-firmware-nvidia-[0-9]*.pkg.tar.*; do
    [[ -f $nvidia_pkg ]] || continue
    tar -xf "$nvidia_pkg" -C / --exclude='usr/lib/firmware/nvidia/tegra*' usr/lib/firmware/nvidia
    rm -f "$nvidia_pkg"
    nvidia_extracted=1
  done
  if (( ! nvidia_extracted )); then
    echo "ERROR: --thor live root: build-iso.sh staged no linux-firmware-nvidia package in /usr/share/omarchy-iso" >&2
    exit 1
  fi
fi

# Nobody reads documentation or compiles against headers in the installer, and
# it speaks English only. Drop build-time pacman.log and ldconfig aux-cache too.
# shellcheck disable=SC2114 # runs inside the live ISO airootfs chroot to trim headers
rm -rf /usr/share/doc /usr/share/man /usr/share/info /usr/share/gtk-doc /usr/share/gir-1.0 /usr/include \
  /var/log/pacman.log /var/cache/ldconfig/aux-cache \
  /etc/brlapi.key /etc/iscsi/initiatorname.iscsi /etc/nvme/hostid /etc/nvme/hostnqn
find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name 'en*' ! -name locale.alias -exec rm -rf {} +

# kmscon draws the CJK installer with one face: Noto Sans Mono CJK, which lives
# in the Regular collection. The other weights and the serif set are ~280 MB of
# live root nobody sees.
if [[ -d /usr/share/fonts/noto-cjk ]]; then
  find /usr/share/fonts/noto-cjk -type f ! -name NotoSansCJK-Regular.ttc -delete
fi

# Prebuild the live fontconfig cache so kmscon does not index fonts at boot.
# mkarchiso exports SOURCE_DATE_EPOCH from before pacstrap ran, so font
# directories created during pacstrap or trimming above are newer than
# SOURCE_DATE_EPOCH. fc-cache embeds SOURCE_DATE_EPOCH (with tv_nsec=0) in
# each cache header, and its own clean pass then deletes every cache file
# whose header mismatches the directory's mtime. Clamping font directory
# mtimes to whole seconds first keeps the cache valid both now and inside
# squashfs, which drops nanoseconds.
if [[ -d /usr/share/fonts ]] && command -v fc-cache >/dev/null 2>&1; then
  font_epoch=${SOURCE_DATE_EPOCH:-$(date +%s)}
  find /usr/share/fonts -type d -exec touch -m -d "@$font_epoch" {} +
  fc-cache -s -f
  if ! compgen -G '/var/cache/fontconfig/*.cache-*' >/dev/null; then
    echo "ERROR: fc-cache left no cache files in /var/cache/fontconfig" >&2
    exit 1
  fi
fi

mirror=/var/cache/omarchy/mirror/offline
shipped_list=/usr/share/omarchy-iso/offline-mirror.shipped

[[ -f $shipped_list && -d $mirror ]] || exit 0

declare -A shipped=()
while IFS= read -r filename; do
  [[ -n $filename ]] && shipped["$filename"]=1
done <"$shipped_list"

if (( ${#shipped[@]} == 0 )); then
  echo "ERROR: refusing to prune the shipped mirror with an empty selection" >&2
  exit 1
fi
for filename in "${!shipped[@]}"; do
  if [[ ! -f $mirror/$filename ]]; then
    echo "ERROR: shipped mirror selection names a missing package: $filename" >&2
    exit 1
  fi
done

removed=0
for path in "$mirror"/*.pkg.tar.*; do
  filename=${path##*/}
  [[ $filename == *.sig ]] && continue
  [[ -n ${shipped[$filename]+x} ]] && continue
  rm -f -- "$path" "$path.sig"
  removed=$((removed + 1))
done
echo "Removed $removed package files the root image already provides; ${#shipped[@]} remain."
