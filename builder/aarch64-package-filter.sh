#!/bin/bash

# Adapt the x86_64-authored Omarchy package manifests to aarch64. The kernel
# names are swapped for the platform kernel, and packages that only exist for
# x86 are dropped with an explicit log line. The list is deliberately closed:
# anything not named here that is missing from the bundle, Omarchy's edge
# aarch64 repository or Arch Linux ARM still fails the build when pacman
# cannot resolve it.
filter_aarch64_packages() {
  local kernel=$1
  shift
  local package

  for package in "$@"; do
    case "$package" in
      linux|linux-omarchy|linux-t2)
        # linux-omarchy is also the aarch64 kernel's own name: it keeps it on an
        # image that boots it, and the image's kernel stands in everywhere else.
        [[ $package == "$kernel" ]] || echo "aarch64: replacing $package with $kernel" >&2
        printf '%s\n' "$kernel"
        ;;
      linux-headers|linux-omarchy-headers|linux-t2-headers)
        if [[ $kernel == raytone-thor-linux ]]; then
          echo "aarch64: excluding $package, which raytone-thor-linux has no headers package for" >&2
        else
          [[ $package == "$kernel-headers" ]] || echo "aarch64: replacing $package with $kernel-headers" >&2
          printf '%s\n' "$kernel-headers"
        fi
        ;;
      linux-omarchy-nvidia-open|linux-omarchy-v4l2loopback|linux-omarchy-xpadneo|microsoft-surface-laptop-8-support)
        if [[ $kernel == linux-omarchy ]]; then
          printf '%s\n' "$package"
        else
          echo "aarch64: excluding $package, which requires linux-omarchy (building $kernel)" >&2
        fi
        ;;
      linux-firmware)
        if [[ $kernel == raytone-thor-linux || -n ${OMARCHY_THOR:-} ]]; then
          # raytone-thor-firmware ships usr/lib/firmware/nvidia/tegra264/vic.bin,
          # which linux-firmware-nvidia (20261124+) carries too; the Thor image
          # takes the other linux-firmware splits and not the nvidia one. The
          # list is also installed into the image for the installer's base delta.
          echo "aarch64: replacing linux-firmware with its splits without linux-firmware-nvidia" >&2
          grep -Ev '^[[:space:]]*(#|$)' "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/thor/linux-firmware-splits"
        else
          printf '%s\n' "$package"
        fi
        ;;
      linux-firmware-nvidia)
        # Jetson AGX Thor: the shared root/live lists swap linux-firmware for the
        # splits without this one; the n1x and gb10 platform lists name it
        # explicitly, and the installer's base delta adds it back on every
        # non-Thor target, so the other boards still get their GPU firmware.
        printf '%s\n' "$package"
        ;;
      nvim)
        # Arch Linux ARM still ships Neovim under its previous name.
        echo "aarch64: replacing $package with neovim" >&2
        printf '%s\n' neovim
        ;;
      vi)
        echo "aarch64: replacing $package with ex-vi-compat" >&2
        printf '%s\n' ex-vi-compat
        ;;
      obs-studio|yay-debug)
        # omarchy-pkgs has aarch64 recipes, but edge does not publish them yet.
        echo "aarch64: excluding $package, not yet published for aarch64" >&2
        ;;
      amd-ucode|intel-ucode|syslinux|broadcom-wl|broadcom-wl-dkms|memtest86+|memtest86+-efi|edk2-shell|\
      apple-bcm-firmware|apple-bcm-firmware-fetcher|apple-t2-audio-config|t2fanrd|tiny-dfr|macbook12-spi-driver-dkms|facetimehd-dkms|facetimehd-firmware-fetcher|\
      asusctl|linux-omarchy-openrazer|openrazer-driver|dell-xps13-sidecar-amps|linux-firmware-cirrus-dx13260|intel-ipu7-camera|intel-ipu7-drivers-dkms|linux-omarchy-ipu7|intel-lpmd|intel-media-driver|libva-intel-driver|vpl-gpu-rt|thermald|\
      linux-ptl|linux-ptl-headers|tuxedo-drivers-nocompatcheck-dkms|yt6801-dkms|\
      amdsmi|rocminfo|rocm-smi-lib|linux-omarchy-nvidia-580xx|nvidia-580xx-dkms|nvidia-580xx-utils|nvidia-dkms|lib32-*|vulkan-intel|vulkan-radeon|vulkan-asahi)
        echo "aarch64: excluding x86-only package $package" >&2
        ;;
      *)
        printf '%s\n' "$package"
        ;;
    esac
  done
}
