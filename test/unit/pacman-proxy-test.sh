#!/bin/bash
#
# --pacman-proxy: the build downloads its packages through a local
# pacoloco-style cache first and keeps the upstream servers behind it as the
# fallback (builder/pacman-proxy.sh). Without the option nothing changes.

# shellcheck disable=SC2016 # the Server lines carry pacman's literal $repo and $arch

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-iso.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# shellcheck source=builder/pacman-proxy.sh
source "$ROOT/builder/pacman-proxy.sh"
P=http://127.0.0.1:9129/repo
export OMARCHY_PACMAN_PROXY=$P

# Each upstream ($1) gets the repo README.md's pacoloco.yaml names for it ($2)
# right in front of it; a server the proxy does not cache stays alone.
expect() {
  local want=$1
  [[ -z $2 ]] || want="Server = $P/$2"$'\n'"$1"
  printf '%s\n' "$1" >"$work/server"
  pacman_proxy_rewrite "$work/server"
  [[ $(<"$work/server") == "$want" ]] || fail "'$1' became: $(<"$work/server")"
}
expect 'Server = https://mirror.omarchy.org/$repo/os/$arch' 'archlinux/$repo/os/$arch'
expect 'Server = https://stable-mirror.omarchy.org/$repo/os/$arch' 'archlinux-stable/$repo/os/$arch'
expect 'Server = https://rc-mirror.omarchy.org/$repo/os/$arch' 'archlinux-rc/$repo/os/$arch'
expect 'Server = https://arm-mirror.omarchy.org/$arch/$repo' 'archlinuxarm/$arch/$repo'
expect 'Server = https://arm-stable-mirror.omarchy.org/$arch/$repo' 'archlinuxarm-stable/$arch/$repo'
expect 'Server = https://arm-rc-mirror.omarchy.org/$arch/$repo' 'archlinuxarm-rc/$arch/$repo'
expect 'Server = https://pkgs.omarchy.org/edge/$arch' 'omarchy-edge-$arch'
expect 'Server = https://pkgs.omarchy.org/rc/$arch' 'omarchy-rc-$arch'
expect 'Server = file:///packages' ''
expect 'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch' ''
expect 'Server = http://mirror.omarchy.org/$repo/os/$arch' ''
expect 'Server = https://pkgs.omarchy.org/edge/os/$arch' ''
echo "ok - each Omarchy upstream gets its proxy repo in front of it, and nothing else does"

# Every channel's configuration: one proxy line per upstream, nothing else
# changed, and pacman reads the proxy first and the upstream second.
for conf in "$ROOT"/configs/pacman-online-*.conf; do
  name=${conf##*/}
  cp "$conf" "$work/$name"
  pacman_proxy_rewrite "$work/$name"
  diff <(grep -vF "Server = $P/" "$work/$name") "$conf" >/dev/null || fail "$name: more than the proxy lines changed"
  [[ $(grep -cF "Server = $P/" "$work/$name") == $(grep -c '^Server = https://' "$conf") ]] || fail "$name: an upstream has no proxy"
  servers=$(pacman-conf --config "$work/$name" --repo core Server)
  [[ $servers == "$P/"*$'\n'https://*mirror.omarchy.org/* ]] || fail "$name: pacman's [core] servers are: $servers"
done
echo "ok - every channel's configuration tries the proxy first and keeps its upstream servers"

# The builder rewrites both containers' mirrorlists, and the online
# configuration before its first download. Without a proxy a file stays as it is.
[[ $(grep -c '^  pacman_proxy_rewrite /etc/pacman.d/mirrorlist$' "$builder") == 2 ]] || fail "a build container's mirrorlist skips the proxy"
awk '/pacman_proxy_rewrite "\$online_pacman_conf"/ { seen = 1 } /pacman --config "\$online_pacman_conf"/ { exit !seen }' "$builder" \
  || fail "the online configuration downloads before it is rewritten"
cp "$ROOT/configs/pacman-online-edge.conf" "$work/none.conf"
OMARCHY_PACMAN_PROXY='' pacman_proxy_rewrite "$work/none.conf"
cmp -s "$ROOT/configs/pacman-online-edge.conf" "$work/none.conf" || fail "without a proxy the configuration changed"
echo "ok - the builder rewrites what it downloads from, and nothing without --pacman-proxy"

# A proxy that does not answer is a note in the log, not a failed build.
OMARCHY_PACMAN_PROXY=http://127.0.0.1:9/repo pacman_proxy_rewrite "$work/none.conf"
msg=$(pacman_proxy_check "$work/none.conf" 2>/dev/null) || fail "an unreachable proxy fails the check"
[[ $msg == "pacman proxy: http://127.0.0.1:9/repo/archlinux/core/os/"*"/core.db failed;"* ]] || fail "an unreachable proxy is reported as: $msg"
echo "ok - a proxy that is down is reported and the build carries on upstream"

# bin/omarchy-iso-make refuses a value that is not a URL before docker runs, and
# hands a proxy to the build container, which then runs on the host's network.
unset OMARCHY_PACMAN_PROXY
mkdir -p "$work/bin" "$work/home"
printf '#!/bin/bash\n[[ $1 == submodule ]] && exit 0\nexec %q "$@"\n' "$(command -v git)" >"$work/bin/git"
printf '#!/bin/bash\n[[ $1 == version ]] && exit 0\nprintf "%%s\\n" "$@" >"%s/docker-args"\nexit 42\n' "$work" >"$work/bin/docker"
chmod +x "$work/bin"/*
run_make() { (cd "$ROOT" && PATH="$work/bin:$PATH" HOME="$work/home" bash "$ROOT/bin/omarchy-iso-make" --edge --no-cache "$@") 2>"$work/err"; }

! OMARCHY_PACMAN_PROXY=ftp://example.org/repo run_make || fail "a proxy that is not an http URL was accepted"
grep -q "must be an http:// or https:// URL" "$work/err" || fail "a bad proxy was refused without saying why: $(cat "$work/err")"
! run_make --pacman-proxy || fail "--pacman-proxy without a URL was accepted"
grep -q "requires a URL" "$work/err" || fail "--pacman-proxy without a URL was refused without saying why: $(cat "$work/err")"
[[ ! -e $work/docker-args ]] || fail "a refused proxy got as far as docker"

run_make --pacman-proxy "$P/" >/dev/null && fail "the stub build succeeded"
grep -qx "OMARCHY_PACMAN_PROXY=$P" "$work/docker-args" || fail "the proxy did not reach the container: $(cat "$work/docker-args")"
[[ $(grep -x -A1 -- '--network' "$work/docker-args") == $'--network\nhost' ]] || fail "the container does not run on the host's network"
run_make >/dev/null && fail "the stub build succeeded"
grep -qx 'OMARCHY_PACMAN_PROXY=' "$work/docker-args" || fail "without a proxy the container got one: $(grep PROXY "$work/docker-args")"
! grep -qx -- '--network' "$work/docker-args" || fail "without a proxy the container runs on the host's network"
echo "ok - omarchy-iso-make hands the proxy to the build container on the host's network"

# A release build does not take the proxy from the environment.
printf '#!/bin/bash\necho "proxy=${OMARCHY_PACMAN_PROXY:-}" >"%s/release-env"\nexit 42\n' "$work" >"$work/bin/omarchy-iso-make"
chmod +x "$work/bin/omarchy-iso-make"
OMARCHY_PACMAN_PROXY=$P PATH="$work/bin:$PATH" bash "$ROOT/bin/omarchy-iso-release" 9.9.9 >/dev/null 2>&1 && fail "the stub release build succeeded"
grep -qx 'proxy=' "$work/release-env" || fail "a release build got the proxy: $(cat "$work/release-env" 2>&1)"
echo "ok - omarchy-iso-release builds without the proxy"
