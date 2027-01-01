#!/bin/bash
#
# UEFI installs swap the image's Limine stack for omarchy-boot-systemd from the
# offline mirror, by default. The build ships it only with a runtime that can
# finish the swap (omarchy-boot-switch), stops when pacman can't resolve it or
# when systemd-boot was asked for and can't be had, ships what a local build of
# it depends on without letting it stand in for omarchy-boot in the image, and
# a release rehearsal builds it with the omarchy it is released in lockstep
# with.

# shellcheck disable=SC2034 # the variables are read by the builder lines run through eval

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-iso.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# ------------------------------------------------- choosing the swap package
choice=$(sed -n '/^boot_swap_package=""$/,/^fi$/p' "$builder")
[[ -n $choice ]] || fail "the builder has no boot swap choice"
choice=${choice//\/omarchy-source/$work/src}

choose() { # resolvable: yes or no [boot-loader] [local_packages...]
  local resolvable=$1 OMARCHY_ISO_BOOT_LOADER=${2:-}
  shift 2 || shift 1
  pacman() {
    case " $* " in
      *" -Sp "*) [[ $resolvable != absent ]] ;;
      *" -Sw "*) return 0 ;;
      *" --print "*) [[ $resolvable == yes ]] && echo omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst ;;
    esac
  }
  local_packages=("${@:-omarchy-settings omarchy}")
  if (( $# == 0 )); then local_packages=(omarchy-settings omarchy); else local_packages=("$@"); fi
  LOCAL_OMARCHY_BUILD=1 OMARCHY_ARCH=x86_64 online_pacman_conf=/dev/null offline_mirror_dir=$work/mirror
  required_package_files=(base-1-1-any.pkg.tar.zst)
  eval "$choice"
  echo "${boot_swap_package:-none} ${required_package_files[*]}"
}

mkdir -p "$work/src/bin"
[[ $(choose yes "" 2>/dev/null) == "none base-1-1-any.pkg.tar.zst" ]] ||
  fail "a default build from a runtime without omarchy-boot-switch should fall back to Limine"
if (choose yes systemd-boot) >/dev/null 2>&1; then fail "systemd-boot asked for by name builds without omarchy-boot-switch"; fi
if (choose yes systemd-boot omarchy-settings omarchy omarchy-boot-systemd) >/dev/null 2>&1; then
  fail "systemd-boot asked for by name builds a local omarchy-boot-systemd without omarchy-boot-switch"
fi
touch "$work/src/bin/omarchy-boot-switch"
[[ $(choose yes "") == "omarchy-boot-systemd base-1-1-any.pkg.tar.zst omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst" ]] ||
  fail "the default build does not ship omarchy-boot-systemd: $(choose yes "")"
[[ $(choose no "" omarchy-settings omarchy omarchy-boot-systemd) == "omarchy-boot-systemd base-1-1-any.pkg.tar.zst" ]] ||
  fail "a local omarchy-boot-systemd should not query pacman"
[[ $(choose yes limine 2>/dev/null) == "none base-1-1-any.pkg.tar.zst" ]] ||
  fail "OMARCHY_ISO_BOOT_LOADER=limine should not ship omarchy-boot-systemd"
[[ $(choose yes systemd-boot) == "omarchy-boot-systemd base-1-1-any.pkg.tar.zst omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst" ]] ||
  fail "OMARCHY_ISO_BOOT_LOADER=systemd-boot does not get omarchy-boot-systemd: $(choose yes systemd-boot)"
[[ $(choose absent "" 2>/dev/null) == "none base-1-1-any.pkg.tar.zst" ]] ||
  fail "a default build from a channel without omarchy-boot-systemd should fall back to Limine"
if (choose absent systemd-boot) >/dev/null 2>&1; then fail "systemd-boot asked for by name builds from a channel without it"; fi
if (choose no "") >/dev/null 2>&1; then fail "an omarchy-boot-systemd pacman can't resolve is shipped anyway"; fi
echo "ok - builds ship omarchy-boot-systemd by default, fall back only when not asked for it by name, and keep Limine on request"

# ------------------------------------ what the image takes from local builds
# omarchy depends on omarchy-boot; a local omarchy-boot-systemd provides it but
# never goes into the image, so the channel's omarchy-boot must still be fetched.
naming=$(sed -n '/^# Leaving the local builds out of the download also leaves out what they$/,/^fi$/p' "$builder")
[[ -n $naming ]] || fail "the builder does not name what the local builds depend on"
mkdir -p "$work/local"
for spec in "omarchy:depend = omarchy-boot|depend = omarchy-themes-intros" \
  "omarchy-settings:provides = omarchy-security-functions" \
  "omarchy-boot-systemd:provides = omarchy-boot|depend = systemd|depend = systemd-ukify"; do
  name=${spec%%:*}
  rm -rf "$work/pkg" && mkdir -p "$work/pkg"
  { echo "pkgname = $name"; tr '|' '\n' <<<"${spec#*:}"; echo "depend = omarchy-security-functions"; } >"$work/pkg/.PKGINFO"
  bsdtar -C "$work/pkg" --zstd -cf "$work/local/$name-1-1-x86_64.pkg.tar.zst" .PKGINFO
done
LOCAL_OMARCHY_BUILD=1 offline_mirror_dir=$work/local local_packages=(omarchy-settings omarchy omarchy-boot-systemd)
all_packages=(base) target_packages=(base)
eval "$naming"
for want in omarchy-boot omarchy-themes-intros systemd systemd-ukify; do
  grep -qx "$want" < <(printf '%s\n' "${all_packages[@]}") || fail "the download leaves out $want: ${all_packages[*]}"
done
if grep -qx omarchy-security-functions < <(printf '%s\n' "${all_packages[@]}"); then
  fail "what a local build provides is fetched on top of it: ${all_packages[*]}"
fi
echo "ok - a local omarchy-boot-systemd doesn't stand in for the omarchy-boot the image needs"

# ----------------------------------------------- what a local build ships with
shipping=$(sed -n '/^# The boot swap package is never in the image/,/^fi$/p' "$builder")
[[ -n $shipping ]] || fail "the builder does not ship the boot swap package's dependencies"
mkdir -p "$work/pkg" "$work/mirror"
printf 'pkgname = omarchy-boot-systemd\ndepend = systemd\ndepend = systemd-ukify\ndepend = efibootmgr\ndepend = some-new-dependency>=2\n' >"$work/pkg/.PKGINFO"
bsdtar -C "$work/pkg" --zstd -cf "$work/mirror/omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst" .PKGINFO
touch "$work/mirror/omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst.sig"
pacman() { echo "resolved:${*: -4}"; }
bake_systemd_boot=0 boot_swap_package=omarchy-boot-systemd LOCAL_OMARCHY_BUILD=1 local_packages=(omarchy omarchy-boot-systemd)
offline_mirror_dir=$work/mirror online_pacman_conf=/dev/null installable_files=base-1-1-any.pkg.tar.zst
eval "$shipping"
[[ $installable_files == $'base-1-1-any.pkg.tar.zst\nomarchy-boot-systemd-1-1-x86_64.pkg.tar.zst\nresolved:systemd systemd-ukify efibootmgr some-new-dependency>=2' ]] ||
  fail "a local omarchy-boot-systemd does not ship with what it depends on: $installable_files"
unset -f pacman
echo "ok - a local omarchy-boot-systemd ships with every dependency it was built with"

# When x86_64 bakes omarchy-boot-systemd into the root image, the offline mirror
# ships omarchy-boot (Limine) instead for BIOS, Intel Macs, and protected mode.
mkdir -p "$work/limine-pkg" "$work/limine-mirror"
printf 'pkgname = omarchy-boot\ndepend = limine\ndepend = limine-mkinitcpio-hook\ndepend = limine-snapper-sync\ndepend = snapper\n' >"$work/limine-pkg/.PKGINFO"
bsdtar -C "$work/limine-pkg" --zstd -cf "$work/limine-mirror/omarchy-boot-1-1-x86_64.pkg.tar.zst" .PKGINFO
pacman() { echo "resolved:${*: -4}"; }
bake_systemd_boot=1 boot_swap_package=omarchy-boot-systemd LOCAL_OMARCHY_BUILD=1 local_packages=(omarchy omarchy-boot omarchy-boot-systemd)
offline_mirror_dir=$work/limine-mirror online_pacman_conf=/dev/null installable_files=base-1-1-any.pkg.tar.zst
eval "$shipping"
[[ $installable_files == $'base-1-1-any.pkg.tar.zst\nomarchy-boot-1-1-x86_64.pkg.tar.zst\nresolved:limine limine-mkinitcpio-hook limine-snapper-sync snapper' ]] ||
  fail "a baked systemd-boot x86_64 ISO does not ship a local omarchy-boot with its Limine deps: $installable_files"
unset -f pacman
echo "ok - a baked systemd-boot x86_64 ISO ships omarchy-boot and its Limine dependencies in the offline mirror"

# ------------------------------------------------------- the release rehearsal
mkdir -p "$work/repo/bin" "$work/repo/configs" "$work/repo/release" "$work/stubs" "$work/home" "$work/omarchy" "$work/pkgs"
cp "$ROOT/bin/omarchy-iso-make" "$work/repo/bin/"
cp "$ROOT/configs/profiledef.sh" "$work/repo/configs/"
printf '#!/bin/bash\nexit 0\n' >"$work/stubs/git"
printf '#!/bin/bash\necho "podman version"\n' >"$work/stubs/docker"
printf '#!/bin/bash\nexec "$@"\n' >"$work/stubs/sudo"
cat >"$work/stubs/podman" <<'STUB'
#!/bin/bash
[[ $1 == run ]] || exit 1
printf '%s\n' "$@" >>"$TEST_PODMAN_LOG"
STUB
chmod +x "$work/stubs"/*
export TEST_PODMAN_LOG="$work/podman.log"
unset OMARCHY_ISO_BOOT_LOADER
rehearsal_packages() {
  : >"$TEST_PODMAN_LOG"
  (cd "$work/repo" && PATH="$work/stubs:$PATH" HOME="$work/home" \
    "$work/repo/bin/omarchy-iso-make" --no-boot-offer --local-source "$work/omarchy" "$work/pkgs" --rehearsal) >/dev/null 2>&1 || true
  sed -n 's/^OMARCHY_LOCAL_PACKAGES=//p' "$TEST_PODMAN_LOG"
}
[[ $(rehearsal_packages) == "omarchy-settings omarchy" ]] || fail "a rehearsal without omarchy-boot-systemd: $(rehearsal_packages)"
mkdir -p "$work/pkgs/pkgbuilds/omarchy-boot-systemd"
[[ $(OMARCHY_ISO_BOOT_LOADER=limine rehearsal_packages) == "omarchy-settings omarchy" ]] ||
  fail "a Limine rehearsal builds omarchy-boot-systemd: $(OMARCHY_ISO_BOOT_LOADER=limine rehearsal_packages)"
[[ $(rehearsal_packages) == "omarchy-settings omarchy omarchy-boot-systemd" ]] ||
  fail "a rehearsal does not build omarchy-boot-systemd with omarchy: $(rehearsal_packages)"
echo "ok - a systemd-boot rehearsal builds omarchy-boot-systemd with the omarchy it is released with"

: >"$TEST_PODMAN_LOG"
(cd "$work/repo" && PATH="$work/stubs:$PATH" HOME="$work/home" OMARCHY_ISO_BOOT_LOADER=systemd-boot \
  "$work/repo/bin/omarchy-iso-make" --no-boot-offer --local-source "$work/omarchy" "$work/pkgs" --rehearsal) >/dev/null 2>&1 || true
[[ $(sed -n 's/^OMARCHY_ISO_BOOT_LOADER=//p' "$TEST_PODMAN_LOG") == "systemd-boot" ]] ||
  fail "omarchy-iso-make did not forward OMARCHY_ISO_BOOT_LOADER into the container"
: >"$TEST_PODMAN_LOG"
invalid_err=""
if invalid_err=$(cd "$work/repo" && PATH="$work/stubs:$PATH" HOME="$work/home" OMARCHY_ISO_BOOT_LOADER=sd-boot \
  "$work/repo/bin/omarchy-iso-make" --no-boot-offer --local-source "$work/omarchy" "$work/pkgs" --rehearsal 2>&1); then
  fail "omarchy-iso-make accepted an invalid OMARCHY_ISO_BOOT_LOADER value"
fi
[[ $invalid_err == *"OMARCHY_ISO_BOOT_LOADER must be 'limine' or 'systemd-boot' (got 'sd-boot')"* ]] ||
  fail "omarchy-iso-make did not report invalid OMARCHY_ISO_BOOT_LOADER" "$invalid_err"
[[ ! -s $TEST_PODMAN_LOG ]] ||
  fail "omarchy-iso-make invoked Podman despite invalid OMARCHY_ISO_BOOT_LOADER" "$(cat "$TEST_PODMAN_LOG")"
echo "ok - omarchy-iso-make forwards OMARCHY_ISO_BOOT_LOADER and rejects invalid values"
