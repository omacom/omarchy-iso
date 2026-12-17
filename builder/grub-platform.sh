#!/usr/bin/env bash

# Plain/Snapdragon aarch64 images keep the Snapdragon UKI and RTX Spark
# recovery blocks (%AARCH64_ONLY_* and %N1X_ONLY_*); --cix images drop those
# and keep only the CIX Sky1 SMBIOS gate and serial debug entry (%CIX_ONLY_*),
# while non-CIX images strip ${orion_kernel_options} from the Install entry.
#
# Only an x86_64 image picks its live kernel at boot: linux-t2 on a Mac,
# %KERNEL% everywhere else. An aarch64 image has no linux-t2, so it drops that
# choice and its entries name %KERNEL% outright. Ventoy boots an ISO by
# hooking the initramfs it finds by literal path in grub.cfg; given
# initramfs-${live_kernel}.img it hooks nothing, and the live system can't find
# the ISO on the stick. So an x86_64 entry loads its initramfs through
# live_initrd, which names both in full.
configure_grub_platform() {
  local config=$1
  local arch=${2:-}
  local cix=${3:-}

  case "$arch" in
    aarch64)
      if [[ -n $cix ]]; then
        sed -i \
          -e '/^%AARCH64_ONLY_BEGIN%$/,/^%AARCH64_ONLY_END%$/d' \
          -e '/^%N1X_ONLY_BEGIN%$/,/^%N1X_ONLY_END%$/d' \
          -e '/^%CIX_ONLY_BEGIN%$/d' \
          -e '/^%CIX_ONLY_END%$/d' \
          -e '/^%X86_ONLY_BEGIN%$/,/^%X86_ONLY_END%$/d' \
          -e 's/%LIVE_KERNEL%/%KERNEL%/g' \
          -e 's|%LIVE_INITRD%|initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-%KERNEL%.img|g' \
          "$config"
      else
        sed -i \
          -e '/^%AARCH64_ONLY_BEGIN%$/d' \
          -e '/^%AARCH64_ONLY_END%$/d' \
          -e '/^%N1X_ONLY_BEGIN%$/d' \
          -e '/^%N1X_ONLY_END%$/d' \
          -e '/^%CIX_ONLY_BEGIN%$/,/^%CIX_ONLY_END%$/d' \
          -e '/^%X86_ONLY_BEGIN%$/,/^%X86_ONLY_END%$/d' \
          -e 's/ \${orion_kernel_options}//g' \
          -e 's/%LIVE_KERNEL%/%KERNEL%/g' \
          -e 's|%LIVE_INITRD%|initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-%KERNEL%.img|g' \
          "$config"
      fi
      ;;
    *)
      sed -i \
        -e '/^%AARCH64_ONLY_BEGIN%$/,/^%AARCH64_ONLY_END%$/d' \
        -e '/^%N1X_ONLY_BEGIN%$/,/^%N1X_ONLY_END%$/d' \
        -e '/^%CIX_ONLY_BEGIN%$/,/^%CIX_ONLY_END%$/d' \
        -e '/^%X86_ONLY_BEGIN%$/d' \
        -e '/^%X86_ONLY_END%$/d' \
        -e 's/ \${orion_kernel_options}//g' \
        -e 's/%LIVE_KERNEL%/${live_kernel}/g' \
        -e 's/%LIVE_INITRD%/live_initrd/g' \
        "$config"
      ;;
  esac

  # Jetson AGX Thor: the Thor entry (and its SMBIOS default) exists only on a
  # --thor image. Show the menu for a few seconds there so a board whose SMBIOS
  # was not recognised can still pick its entry; other images keep it hidden.
  if [[ -n ${OMARCHY_THOR:-} ]]; then
    sed -i -e '/^%THOR_ONLY_BEGIN%$/d' -e '/^%THOR_ONLY_END%$/d' \
      -e 's/^timeout=0$/timeout=5/' -e 's/^timeout_style=hidden$/timeout_style=menu/' "$config"
  else
    sed -i '/^%THOR_ONLY_BEGIN%$/,/^%THOR_ONLY_END%$/d' "$config"
  fi

  if grep -Eq '^%(AARCH64|CIX|N1X|X86|THOR)_ONLY_(BEGIN|END)%$|%LIVE_(KERNEL|INITRD)%' "$config"; then
    echo "ERROR: GRUB template markers remain in $config" >&2
    return 1
  fi
}
