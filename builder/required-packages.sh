# shellcheck shell=bash
# Packages an image must carry. Every image requires its selected kernel and
# headers so an unpublished kernel fails fast instead of dropping with a
# warning; an x86_64 image also requires the T2 Mac set that
# install/hardware/apple/fix-t2.sh installs in one pacman -S, and a --cix
# image requires vulkan-panfrost for install/hardware/vulkan.sh on Orion's
# Mali-G720 GPU.
x86_64_required_packages=(
  linux-t2
  linux-t2-headers
  apple-t2-audio-config
  apple-bcm-firmware-fetcher
  t2fanrd
)
cix_required_packages=(
  vulkan-panfrost
)

# missing_required_packages <arch> [kernel]: read the offered package names on
# stdin and print each required one that is not among them.
missing_required_packages() {
  local arch=$1 kernel=${2:-} offered p
  local -a required=()
  if [[ -n $kernel ]]; then
    required+=("$kernel")
    # raytone-thor-linux (Jetson AGX Thor) ships no headers package.
    [[ $kernel == raytone-thor-linux ]] || required+=("$kernel-headers")
  fi
  if [[ $arch == x86_64 ]]; then
    required+=("${x86_64_required_packages[@]}")
  elif [[ $kernel == linux-omarchy-cix ]]; then
    required+=("${cix_required_packages[@]}")
  fi
  if (( ${#required[@]} == 0 )); then
    cat >/dev/null
    return 0
  fi
  offered=$(cat)
  for p in "${required[@]}"; do
    grep -Fxq -- "$p" <<<"$offered" || echo "$p"
  done
}
