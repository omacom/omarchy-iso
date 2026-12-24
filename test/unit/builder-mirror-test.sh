#!/bin/bash
#
# The build container installs its own tools (archiso, base-devel, ...) with
# pacman before it builds anything. Those must come from Omarchy's mirror for
# the build's channel, as the ISO's packages do, not from whatever mirror the
# container image came with: on x86_64 that was Arch's public mirror, and a
# stall there failed ISO builds.

# shellcheck disable=SC2034 # online_pacman_conf is read by the builder lines run through eval

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-iso.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

eval "$(sed -n '/^channel_core_server() {$/,/^}$/p' "$builder")"
declare -F channel_core_server >/dev/null || fail "the builder has no channel_core_server"

# Every channel's online configuration, on both architectures, names an Omarchy
# mirror for [core], and that is what the build container is given.
for conf in "$ROOT"/configs/pacman-online-*.conf; do
  server=$(channel_core_server "$conf") || fail "${conf##*/}: no Omarchy mirror for [core]"
  [[ $server == "Server = https://"*"mirror.omarchy.org/"* ]] || fail "${conf##*/}: [core] is $server"
done
echo "ok - every channel's [core] is an Omarchy mirror"

# A configuration whose [core] is somebody else's mirror is refused.
printf '[core]\nServer = https://fastly.mirror.pkgbuild.com/$repo/os/$arch\n' >"$work/foreign.conf"
if channel_core_server "$work/foreign.conf" >/dev/null 2>&1; then fail "a foreign [core] mirror is accepted"; fi
echo "ok - a [core] that is not an Omarchy mirror stops the build"

# On x86_64 the channel's mirror goes first in the container's mirrorlist and
# the image's own mirrors stay after it, the fallback the online configuration
# reaches through its Include. It happens before the first pacman call.
x86=$(sed -n '/^else$/,/^fi$/p' "$builder" | sed -n '1,/pacman --noconfirm -Sy archlinux-keyring/p')
grep -q 'channel_core_server "\$online_pacman_conf"' <<<"$x86" \
  || fail "the x86_64 build container installs its tools from the mirror its image came with"
mirrorlist="$work/mirrorlist"
printf 'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch\n' >"$mirrorlist"
step=$(sed -n '/channel_core_server "\$online_pacman_conf"/,/\/etc\/pacman.d\/mirrorlist$/p' <<<"$x86" | sed "s|/etc/pacman.d/mirrorlist|$mirrorlist|")
online_pacman_conf="$ROOT/configs/pacman-online-rc.conf"
eval "$step"
servers=$(grep '^Server' "$mirrorlist")
[[ $(head -n1 <<<"$servers") == 'Server = https://rc-mirror.omarchy.org/$repo/os/$arch' ]] \
  || fail "the channel's mirror is not first: $servers"
grep -qF 'fastly.mirror.pkgbuild.com' <<<"$servers" || fail "the image's own mirrors are gone: $servers"
# And a foreign [core] stops it before pacman runs, not with an empty line.
online_pacman_conf="$work/foreign.conf"
if (eval "$step") 2>/dev/null; then fail "the x86_64 step carries on with a foreign [core] mirror"; fi
echo "ok - the x86_64 build container prefers the channel's Omarchy mirror and keeps the rest as fallback"

eval "$(sed -n '/^install_build_dependencies() {$/,/^}$/p' "$ROOT/builder/build-omarchy-packages.sh")"
declare -F install_build_dependencies >/dev/null || fail "the local package builder has no dependency installer"
su() {
  cat <<'SRCINFO'
pkgbase = example
  depends = omarchy-speedtest
  makedepends = aquamarine>=0.16.0-2.3
  checkdepends = jq
  depends_x86_64 = x86-only
  depends_aarch64 = arm-only>=2
SRCINFO
}
pacman() { printf '%s\n' "$@" >"$work/pacman-args"; }
online_pacman_conf="$work/selected-channel.conf"
OMARCHY_ARCH=aarch64
install_build_dependencies "$work"
mapfile -t args <"$work/pacman-args"
[[ ${args[0]} == "--config" && ${args[1]} == "$online_pacman_conf" ]] ||
  fail "local build dependencies do not use the selected channel's repositories"
grep -Fxq 'omarchy-speedtest' "$work/pacman-args" || fail "a channel-only dependency is not installed"
grep -Fxq 'aquamarine>=0.16.0-2.3' "$work/pacman-args" || fail "a minimum dependency version was discarded"
grep -Fxq 'jq' "$work/pacman-args" || fail "check dependencies are not installed"
grep -Fxq 'arm-only>=2' "$work/pacman-args" || fail "the target architecture's dependency is not installed"
! grep -Fxq 'x86-only' "$work/pacman-args" || fail "another architecture's dependency was installed"
rm "$work/pacman-args"
su() { return 1; }
if install_build_dependencies "$work" 2>/dev/null; then fail "unreadable package metadata did not stop the build"; fi
[[ ! -e $work/pacman-args ]] || fail "dependencies were installed after metadata failed"
echo "ok - local package dependencies use the selected channel and retain version constraints"

# A rehearsal's runtime can depend on the exact, still unpublished version
# just built for settings. Exercise pacman's real dependency resolution against
# the builder's local repository without installing anything on the host.
unset -f su pacman
eval "$(sed -n '/^register_local_builds() {$/,/^}$/p' "$ROOT/builder/build-omarchy-packages.sh")"
work_dir="$work/local-repository"
mkdir -p "$work_dir" "$work/pkg" "$work/db/sync" "$work/root"
cat >"$work/pkg/.PKGINFO" <<'PKGINFO'
pkgname = omarchy-settings
pkgbase = omarchy-settings
pkgver = 9999.1-1
pkgdesc = rehearsal fixture
url = https://example.invalid
builddate = 1
packager = test
size = 0
arch = any
PKGINFO
bsdtar -czf "$work_dir/omarchy-settings-9999.1-1-any.pkg.tar.gz" -C "$work/pkg" .PKGINFO
online_pacman_conf="$work/channel.conf"
local_pacman_conf="$work_dir/local-pacman.conf"
printf '[options]\nArchitecture = auto\nSigLevel = Never\n' >"$online_pacman_conf"
eval "$(sed -n '/^local_pacman_conf="\$work_dir\/local-pacman.conf"$/,/^} >"\$local_pacman_conf"$/p' "$ROOT/builder/build-omarchy-packages.sh")"
pacman() { [[ $* == "--config $local_pacman_conf -Sy --noconfirm" ]]; }
register_local_builds >/dev/null
unset -f pacman
[[ $online_pacman_conf == "$local_pacman_conf" ]] || fail "subsequent builds do not use the local repository"
cp -L "$work_dir/omarchy-local-build.db" "$work/db/sync/omarchy-local-build.db"
resolved=$(pacman --config "$local_pacman_conf" --dbpath "$work/db" --root "$work/root" -Sp 'omarchy-settings=9999.1') ||
  fail "the unpublished settings version cannot satisfy the runtime"
[[ $resolved == *"/omarchy-settings-9999.1-1-any.pkg.tar.gz" ]] || fail "the wrong settings package was selected: $resolved"
if pacman --config "$local_pacman_conf" --dbpath "$work/db" --root "$work/root" -Sp 'omarchy-settings=9999.2' >/dev/null 2>&1; then
  fail "a mismatched unpublished version satisfies the runtime"
fi
echo "ok - an unpublished local settings package satisfies only its matching version"
