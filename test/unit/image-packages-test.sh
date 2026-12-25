#!/bin/bash
#
# The root image holds what every install gets. Audio firmware and Tailscale
# go only to the machines that need them: archinstall's audio step adds the
# firmware by the loaded sound driver, and Tailscale comes with an autoinstall
# auth key. In the image they land on every disk, and every update downloads
# them again. Both microcodes stay: a pre-built UKI, where the image has one,
# bundles both, so every machine early-loads its own on first boot.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The selection alone, not the rest of the build, reading this checkout's
# lists where the builder container mounts them at /builder.
{
  grep '^per_machine_packages=' "$ROOT/builder/build-iso.sh"
  awk '/^image_package_list\(\) \{$/,/^\}$/' "$ROOT/builder/build-iso.sh"
} | sed "s#/builder/#$ROOT/builder/#g" >"$work/fn.sh"
grep -q '^image_package_list() {' "$work/fn.sh" || { echo "image_package_list not found in builder/build-iso.sh"; exit 1; }
# shellcheck source=/dev/null # the function this test just took out of the builder
source "$work/fn.sh"

archinstall_packages_file=$ROOT/builder/archinstall.packages
build_cache_dir=$work/cache
mkdir -p "$build_cache_dir/airootfs/usr/share/omarchy-iso"
printf '%s\n' hyprland snapper >"$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.packages"
# shellcheck disable=SC2034 # read by image_package_list, taken out of the builder
image_arch_packages=()
# shellcheck disable=SC2034 # as above
OMARCHY_RUNTIME_PACKAGE=omarchy OMARCHY_SETTINGS_PACKAGE=omarchy-settings OMARCHY_NVIM_PACKAGE=omarchy-nvim

mapfile -t image < <(image_package_list)
has() { grep -qxF "$1" < <(printf '%s\n' "${image[@]}"); }

fail=0
for pkg in alsa-firmware sof-firmware tailscale; do
  if has "$pkg"; then
    echo "the image holds $pkg, which only some machines get"
    fail=1
  fi
  # The shipped mirror is the closure of the lists an install can ask for,
  # archinstall.packages among them, less what the image holds.
  if ! grep -qxF "$pkg" "$archinstall_packages_file"; then
    echo "archinstall.packages no longer names $pkg, so the shipped mirror would lose it"
    fail=1
  fi
done
for pkg in amd-ucode intel-ucode linux-omarchy linux-omarchy-headers base linux-firmware hyprland omarchy; do
  has "$pkg" || { echo "the image lacks $pkg, which every install gets"; fail=1; }
done
(( fail == 0 )) || exit 1

echo "ok: the image leaves the audio firmware and Tailscale to the machines that need them"

# A Snapdragon ISO installs Snapdragon laptops only, so its root image bakes in
# the Qualcomm default set instead of pacstrapping it at install time.
printf '%s\n' hyprland snapper linux-firmware-qcom qcom-firmware-extract >"$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-base.aarch64-qualcomm.packages"
mapfile -t snapdragon_image < <(OMARCHY_SNAPDRAGON=1 image_package_list)
for pkg in linux-firmware-qcom qcom-firmware-extract; do
  grep -qxF "$pkg" < <(printf '%s\n' "${snapdragon_image[@]}") || {
    echo "the Snapdragon image lacks $pkg from omarchy-base.aarch64-qualcomm.packages"
    exit 1
  }
done
echo "ok: the Snapdragon image bakes in the Qualcomm default package set"

# linux-omarchy-xpadneo and xpadneo are baked into the root image whenever
# linux-omarchy is the image kernel and both packages are in the mirror, and
# omitted for custom kernels or mirrors that lack them.
# shellcheck disable=SC2034 # read by image_package_list
all_packages=(linux-omarchy-xpadneo xpadneo)
mapfile -t xpadneo_image < <(image_package_list)
for pkg in linux-omarchy-xpadneo xpadneo; do
  grep -qxF "$pkg" < <(printf '%s\n' "${xpadneo_image[@]}") || {
    echo "the root image lacks $pkg when linux-omarchy and both packages are in the mirror"
    exit 1
  }
done
printf '%s\n' linux-aarch64 linux-aarch64-headers >"$work/other-kernel.packages"
mapfile -t other_kernel_image < <(archinstall_packages_file="$work/other-kernel.packages" image_package_list)
for pkg in linux-omarchy-xpadneo xpadneo; do
  if grep -qxF "$pkg" < <(printf '%s\n' "${other_kernel_image[@]}"); then
    echo "a non-linux-omarchy image unexpectedly included $pkg"
    exit 1
  fi
done
# shellcheck disable=SC2034 # read by image_package_list
mapfile -t missing_pair_image < <(all_packages=(xpadneo); image_package_list)
if grep -qxF xpadneo < <(printf '%s\n' "${missing_pair_image[@]}"); then
  echo "the root image included xpadneo when linux-omarchy-xpadneo was absent"
  exit 1
fi
echo "ok: linux-omarchy images bake in linux-omarchy-xpadneo and xpadneo when in the mirror"

# x86_64 default systemd-boot builds bake omarchy-boot-systemd into the root
# image in place of limine so UEFI installs skip the pacman boot-stack swap.
mapfile -t baked_sdboot_image < <(bake_systemd_boot=1 image_package_list)
grep -qxF omarchy-boot-systemd < <(printf '%s\n' "${baked_sdboot_image[@]}") || {
  echo "bake_systemd_boot=1 root image lacks omarchy-boot-systemd"
  exit 1
}
if grep -qxF limine < <(printf '%s\n' "${baked_sdboot_image[@]}"); then
  echo "bake_systemd_boot=1 root image still included limine"
  exit 1
fi
echo "ok: bake_systemd_boot=1 bakes omarchy-boot-systemd in place of limine"

# build-root-image.sh must place base first before pacstrap so pacman's
# dependency sort installs base (grep, pacman, systemd) before alphabetically
# earlier desktop packages whose scriptlets rely on it.
eval "$(sed -n '/^order_pacstrap_packages() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")"
declare -F order_pacstrap_packages >/dev/null || { echo "order_pacstrap_packages not found in builder/build-root-image.sh"; exit 1; }
grep -qF 'mapfile -t packages < <(order_pacstrap_packages "${packages[@]}")' "$ROOT/builder/build-root-image.sh" || {
  echo "build-root-image.sh does not reorder packages with order_pacstrap_packages"
  exit 1
}

assert_order() {
  local expected=$1
  shift
  local actual
  actual=$(order_pacstrap_packages "$@" | tr '\n' ' ')
  actual=${actual% }
  if [[ $actual != "$expected" ]]; then
    echo "order_pacstrap_packages $* -> '$actual' (expected '$expected')"
    exit 1
  fi
}

assert_order "base aether alsa-utils pipewire" aether alsa-utils base pipewire
assert_order "base" base
assert_order "base aether pipewire" aether base base pipewire
assert_order "aether pipewire" aether pipewire
echo "ok: build-root-image.sh orders base first for pacstrap"
