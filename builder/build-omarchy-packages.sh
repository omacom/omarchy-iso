#!/bin/bash
# Build Omarchy packages from mounted source (/omarchy-source + /omarchy-pkgs)
# and place the resulting .pkg.tar.zst files in the offline mirror.

set -e

offline_mirror_dir="${1:-}"
online_pacman_conf="${2:-}"
if [[ -z $offline_mirror_dir || -z $online_pacman_conf ]]; then
  echo "Usage: build-omarchy-packages.sh <offline-mirror-dir> <online-pacman-conf>" >&2
  exit 1
fi
if [[ ! -f $online_pacman_conf ]]; then
  echo "ERROR: online pacman config not found: $online_pacman_conf" >&2
  exit 1
fi

install_build_dependencies() {
  local pkg_work="$1" srcinfo arch="${OMARCHY_ARCH:-x86_64}"
  local -a package_build_dependencies=()
  if ! srcinfo=$(su builder -c "cd '$pkg_work' && makepkg --printsrcinfo"); then
    echo "ERROR: cannot read build dependencies for $pkg_work" >&2
    return 1
  fi
  mapfile -t package_build_dependencies < <(
    printf '%s\n' "$srcinfo" |
      awk -F ' = ' -v arch="$arch" '{
        sub(/^[[:space:]]+/, "", $1)
        if ($1 == "depends" || $1 == "makedepends" || $1 == "checkdepends" ||
            $1 == "depends_" arch || $1 == "makedepends_" arch || $1 == "checkdepends_" arch)
          print $2
      }' |
      sort -u
  )
  if (( ${#package_build_dependencies[@]} > 0 )); then
    pacman --config "$online_pacman_conf" -S --needed --noconfirm "${package_build_dependencies[@]}"
  fi
}

register_local_builds() {
  local package_file
  local -a archives=()
  shopt -s nullglob
  for package_file in "$work_dir"/*.pkg.tar.*; do
    [[ $package_file == *.sig ]] || archives+=("$package_file")
  done
  shopt -u nullglob
  if (( ${#archives[@]} == 0 )); then
    echo "ERROR: makepkg produced no package archives in $work_dir" >&2
    return 1
  fi
  repo-add "$work_dir/omarchy-local-build.db.tar.gz" "${archives[@]}"
  pacman --config "$local_pacman_conf" -Sy --noconfirm
  online_pacman_conf="$local_pacman_conf"
}

if [[ ! -d /omarchy-source ]]; then
  echo "ERROR: /omarchy-source not mounted (pass --local-source)" >&2
  exit 1
fi
if [[ ! -d /omarchy-pkgs ]]; then
  echo "ERROR: /omarchy-pkgs not mounted (pass --local-source)" >&2
  exit 1
fi

work_dir=/tmp/omarchy-pkg-build
rm -rf "$work_dir"
mkdir -p "$work_dir"

if ! id builder &>/dev/null; then
  useradd -m -s /bin/bash builder
fi
# Parallel compression for the package archives; the defaults are single-threaded.
cat > /home/builder/.makepkg.conf <<'CONF'
COMPRESSXZ=(xz -c -z -T0 -)
COMPRESSZST=(zstd -c -z -q -T0 -)
CONF
chown builder:builder /home/builder/.makepkg.conf
echo 'builder ALL=(ALL) NOPASSWD: /usr/bin/pacman' > /etc/sudoers.d/99-omarchy-pkg-builder
chmod 440 /etc/sudoers.d/99-omarchy-pkg-builder
chown builder:builder "$work_dir"

pacman --config "$online_pacman_conf" -Sy --noconfirm
local_pacman_conf="$work_dir/local-pacman.conf"
{
  printf '[omarchy-local-build]\nSigLevel = Optional DatabaseOptional\nServer = file://%s\n\n' "$work_dir"
  cat "$online_pacman_conf"
} >"$local_pacman_conf"

: "${OMARCHY_RUNTIME_PACKAGE:=omarchy-dev}"
: "${OMARCHY_SETTINGS_PACKAGE:=omarchy-settings-dev}"
: "${OMARCHY_NVIM_PACKAGE:=omarchy-nvim}"

# build-iso.sh names them in OMARCHY_LOCAL_PACKAGES; all three by default.
read -ra packages <<<"${OMARCHY_LOCAL_PACKAGES:-$OMARCHY_SETTINGS_PACKAGE $OMARCHY_RUNTIME_PACKAGE $OMARCHY_NVIM_PACKAGE}"

# Local-source packages must replace every cached build of the same package,
# even when the checkout's generated pkgver sorts below a published build.
# Otherwise the later generic cache pruning can silently keep edge instead.
for pkg in "${packages[@]}"; do
  rm -f "$offline_mirror_dir/$pkg-"*.pkg.tar.*
done

for pkg in "${packages[@]}"; do
  echo "----------------------------------------"
  echo "Building $pkg"
  echo "----------------------------------------"
  pkg_work="$work_dir/$pkg"
  if [[ ! -d "/omarchy-pkgs/pkgbuilds/$pkg" ]]; then
    echo "ERROR: package source not found: /omarchy-pkgs/pkgbuilds/$pkg" >&2
    exit 1
  fi
  cp -a "/omarchy-pkgs/pkgbuilds/$pkg" "$pkg_work"
  chown -R builder:builder "$pkg_work"

  install_build_dependencies "$pkg_work"

  # The container's makepkg.conf compresses single-threaded and makes with one
  # job; use every core of the build host for both. su resets the environment,
  # so the source path is passed explicitly.
  su builder -c "
    cd '$pkg_work' &&
    PKGDEST='$work_dir' \
    OMARCHY_SRC=/omarchy-source \
    ${SOURCE_DATE_EPOCH:+SOURCE_DATE_EPOCH='$SOURCE_DATE_EPOCH'} \
    MAKEFLAGS='-j$(nproc)' \
    makepkg --noconfirm --skippgpcheck --skipchecksums --nodeps -f
  "
  register_local_builds
done

mkdir -p "$offline_mirror_dir"
# Arch Linux ARM's makepkg.conf still produces .pkg.tar.xz, so match every
# archive extension rather than assuming zstd.
shopt -s nullglob
package_files=("$work_dir"/*.pkg.tar.*)
shopt -u nullglob
if (( ${#package_files[@]} == 0 )); then
  echo "ERROR: makepkg produced no package archives in $work_dir" >&2
  exit 1
fi
for package_file in "${package_files[@]}"; do
  [[ $package_file == *.sig ]] && continue
  destination="$offline_mirror_dir/$(basename "$package_file")"

  # A cached signature belongs to the previously downloaded or locally built
  # package. Keeping it beside a newly built package makes pacman reject the
  # otherwise valid local-source build.
  rm -f "$destination" "$destination.sig"
  mv "$package_file" "$destination"
done

echo
echo "Built Omarchy packages, placed in $offline_mirror_dir:"
# shellcheck disable=SC2010 # package file names, which makepkg makes
ls "$offline_mirror_dir"/omarchy*.pkg.tar.* | grep -v '\.sig$' | sed 's|^|  |'
