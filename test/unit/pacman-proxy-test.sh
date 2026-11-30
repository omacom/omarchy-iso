#!/bin/bash
#
# --pacman-proxy: the build downloads its packages through a local
# pacoloco-style cache first and keeps the upstream servers behind it as the
# fallback (builder/pacman-proxy.sh). Without the option nothing changes.

# shellcheck disable=SC2016 # the expected Server lines carry pacman's literal $repo and $arch

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-iso.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# shellcheck source=builder/pacman-proxy.sh
source "$ROOT/builder/pacman-proxy.sh"
P=http://127.0.0.1:9129/repo

# Every upstream the channels use maps to the repo pacoloco.yaml names for it.
export OMARCHY_PACMAN_PROXY=$P/
expect() {
  local got
  got=$(pacman_proxy_server "$1")
  [[ $got == "$2" ]] || fail "'$1' gave '$got', not '$2'"
}
expect 'Server = https://mirror.omarchy.org/$repo/os/$arch' "Server = $P/archlinux/\$repo/os/\$arch"
expect 'Server = https://stable-mirror.omarchy.org/$repo/os/$arch' "Server = $P/archlinux-stable/\$repo/os/\$arch"
expect 'Server = https://rc-mirror.omarchy.org/$repo/os/$arch' "Server = $P/archlinux-rc/\$repo/os/\$arch"
expect 'Server = https://arm-mirror.omarchy.org/$arch/$repo' "Server = $P/archlinuxarm/\$arch/\$repo"
expect 'Server = https://arm-stable-mirror.omarchy.org/$arch/$repo' "Server = $P/archlinuxarm-stable/\$arch/\$repo"
expect 'Server = https://arm-rc-mirror.omarchy.org/$arch/$repo' "Server = $P/archlinuxarm-rc/\$arch/\$repo"
expect 'Server = https://pkgs.omarchy.org/edge/$arch' "Server = $P/omarchy-edge-\$arch"
expect 'Server = https://pkgs.omarchy.org/stable/$arch' "Server = $P/omarchy-stable-\$arch"
expect 'Server=https://pkgs.omarchy.org/rc/$arch' "Server = $P/omarchy-rc-\$arch"
# What the proxy is not known to cache keeps only its own server.
expect 'Server = file:///packages' ''
expect 'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch' ''
expect 'Server = http://mirror.omarchy.org/$repo/os/$arch' ''
expect 'Server = https://pkgs.omarchy.org/edge/os/$arch' ''
echo "ok - each Omarchy upstream maps to its proxy repo, and nothing else does"

# Each channel's online configuration gets the proxy in front of the first
# server of every repository that has an Omarchy upstream, the upstream right
# after it, and nothing else changed.
for conf in "$ROOT"/configs/pacman-online-*.conf; do
  name=${conf##*/}
  out="$work/$name"
  pacman_proxy_rewrite "$conf" "$out"
  diff <(grep -vF "Server = $P/" "$out") "$conf" >/dev/null || fail "$name: more than the proxy lines changed"
  sections=0
  while IFS= read -r section; do
    first=$(awk -v s="[$section]" '/^\[/ { in_s = ($0 == s); next } in_s && /^(Server|Include)/ { print; n++ } n == 2 { exit }' "$out")
    upstream=$(awk -v s="[$section]" '/^\[/ { in_s = ($0 == s); next } in_s && /^Server/ { print; exit }' "$conf")
    if [[ $upstream == "Server = file://"* ]]; then
      [[ $first != *"$P"* ]] || fail "$name: [$section] goes through the proxy: $first"
      continue
    fi
    [[ $(head -n1 <<<"$first") == "Server = $P/"* ]] || fail "$name: [$section] does not try the proxy first: $first"
    [[ $(sed -n 2p <<<"$first") == "$upstream" ]] || fail "$name: [$section] lost its upstream fallback: $first"
    sections=$((sections + 1))
  done < <(sed -n 's/^\[\([^]]*\)\][[:space:]]*$/\1/p' "$conf" | grep -vx options)
  ((sections >= 4)) || fail "$name: only $sections repositories go through the proxy"
  # Running it again (a container that sources it twice) adds nothing.
  cp "$out" "$work/again.conf"
  pacman_proxy_rewrite "$work/again.conf" "$work/again.conf"
  cmp -s "$out" "$work/again.conf" || fail "$name: a second rewrite changed it again"
  # pacman reads it the same way: the proxy first, the upstream second.
  if command -v pacman-conf >/dev/null; then
    servers=$(pacman-conf --config "$out" --repo core Server)
    [[ $(head -n1 <<<"$servers") == "$P/"* ]] || fail "$name: pacman's first [core] server is $(head -n1 <<<"$servers")"
    [[ $(sed -n 2p <<<"$servers") == https://*omarchy.org/* ]] || fail "$name: pacman's second [core] server is $(sed -n 2p <<<"$servers")"
  fi
done
echo "ok - every channel's configuration tries the proxy first and keeps its upstream servers"

# The build container's mirrorlist, as the x86_64 step leaves it: the proxy,
# the channel's mirror, then the image's own mirrors.
eval "$(sed -n '/^channel_core_server() {$/,/^}$/p' "$builder")"
x86=$(sed -n '/^else$/,/^fi$/p' "$builder" | sed -n '1,/pacman --noconfirm -Sy archlinux-keyring/p')
step=$(sed -n '/channel_core_server "\$online_pacman_conf"/,/pacman_proxy_rewrite \/etc\/pacman.d\/mirrorlist/p' <<<"$x86")
grep -q pacman_proxy_rewrite <<<"$step" || fail "the x86_64 build container's mirrorlist does not go through the proxy"
mirrorlist="$work/mirrorlist"
printf 'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch\n' >"$mirrorlist"
# shellcheck disable=SC2034 # read by the builder lines run through eval
online_pacman_conf="$ROOT/configs/pacman-online-rc.conf"
eval "${step//\/etc\/pacman.d\/mirrorlist/$mirrorlist}"
[[ $(grep '^Server' "$mirrorlist") == "Server = $P/archlinux-rc/\$repo/os/\$arch
Server = https://rc-mirror.omarchy.org/\$repo/os/\$arch
Server = https://fastly.mirror.pkgbuild.com/\$repo/os/\$arch" ]] || fail "the container's mirrorlist is: $(cat "$mirrorlist")"
grep -q 'pacman_proxy_rewrite /etc/pacman.d/mirrorlist' <(sed -n '/^if \[\[ \$OMARCHY_ARCH == aarch64 \]\]; then$/,/^else$/p' "$builder") \
  || fail "the aarch64 build container's mirrorlist does not go through the proxy"
echo "ok - the build container installs its tools through the proxy, the channel's mirror next"

# The online configuration is rewritten after the container's [core] server was
# read from it (channel_core_server wants the Omarchy mirror first), and before
# the first download that uses it.
line_of() { grep -nF -- "$1" "$builder" | head -n1 | cut -d: -f1; }
last_core=$(grep -nF 'channel_core_server "$online_pacman_conf"' "$builder" | tail -n1 | cut -d: -f1)
rewrite=$(line_of 'pacman_proxy_rewrite "$online_pacman_conf"')
first_use=$(line_of 'pacman --config "$online_pacman_conf"')
[[ -n $rewrite && $last_core -lt $rewrite && $rewrite -lt $first_use ]] \
  || fail "the online configuration is rewritten at line ${rewrite:-none}, not between $last_core and $first_use"
echo "ok - the online configuration goes through the proxy from its first download on"

# Without a proxy the files stay as they are.
unset OMARCHY_PACMAN_PROXY
pacman_proxy_rewrite "$ROOT/configs/pacman-online-edge.conf" "$work/none.conf"
cmp -s "$ROOT/configs/pacman-online-edge.conf" "$work/none.conf" || fail "without a proxy the configuration changed"
got=$(pacman_proxy_server 'Server = https://mirror.omarchy.org/$repo/os/$arch' 2>&1) || fail "without a proxy the mapping failed: $got"
[[ -z $got ]] || fail "without a proxy a proxy server is named: $got"
echo "ok - without --pacman-proxy nothing changes"

# A proxy that does not answer is a note in the log, not a failed build.
export OMARCHY_PACMAN_PROXY=http://127.0.0.1:9/repo
pacman_proxy_rewrite "$ROOT/configs/pacman-online-edge.conf" "$work/down.conf"
msg=$(pacman_proxy_check "$work/down.conf" x86_64) || fail "an unreachable proxy fails the check"
[[ $msg == *"falls back to the upstream servers"* && $msg == *"127.0.0.1:9/repo/archlinux/core/os/x86_64/core.db"* ]] \
  || fail "an unreachable proxy is reported as: $msg"
unset OMARCHY_PACMAN_PROXY
echo "ok - a proxy that is down is reported and the build carries on upstream"

# bin/omarchy-iso-make: the option reaches the build container, which runs on
# the host's network to reach 127.0.0.1; a value that is not a URL stops it
# before anything runs.
make="$ROOT/bin/omarchy-iso-make"
mkdir -p "$work/bin" "$work/home"
real_git=$(command -v git)
printf '#!/bin/bash\n[[ $1 == submodule ]] && exit 0\nexec %q "$@"\n' "$real_git" >"$work/bin/git"
printf '#!/bin/bash\n[[ $1 == version ]] && exit 0\nprintf "%%s\\n" "$@" >"%s/docker-args"\nexit 42\n' "$work" >"$work/bin/docker"
printf '#!/bin/bash\necho "reached sudo" >>"%s/reached"\nexit 99\n' "$work" >"$work/bin/sudo"
chmod +x "$work/bin"/*
run_make() { (cd "$ROOT" && PATH="$work/bin:$PATH" HOME="$work/home" bash "$make" "$@"); }

rm -f "$work/docker-args"
! run_make --pacman-proxy ftp://example.org/repo 2>"$work/err" || fail "a proxy that is not an http URL was accepted"
grep -q "must be an http:// or https:// URL" "$work/err" || fail "a bad proxy was refused without saying why: $(cat "$work/err")"
! run_make --pacman-proxy 2>"$work/err" || fail "--pacman-proxy without a URL was accepted"
grep -q "requires a URL" "$work/err" || fail "--pacman-proxy without a URL was refused without saying why: $(cat "$work/err")"
[[ ! -e $work/docker-args ]] || fail "a refused proxy got as far as docker"

run_make --edge --no-cache --pacman-proxy http://127.0.0.1:9129/repo/ >/dev/null 2>&1 && fail "the stub build succeeded"
grep -qx 'OMARCHY_PACMAN_PROXY=http://127.0.0.1:9129/repo' "$work/docker-args" || fail "the proxy did not reach the container: $(cat "$work/docker-args")"
[[ $(awk '/^--network$/{getline; print; exit}' "$work/docker-args") == host ]] || fail "the container does not run on the host's network"
OMARCHY_PACMAN_PROXY=http://desktop.lab:9129/repo run_make --edge --no-cache >/dev/null 2>&1 && fail "the stub build succeeded"
grep -qx 'OMARCHY_PACMAN_PROXY=http://desktop.lab:9129/repo' "$work/docker-args" || fail "OMARCHY_PACMAN_PROXY did not reach the container"
run_make --edge --no-cache >/dev/null 2>&1 && fail "the stub build succeeded"
grep -qx 'OMARCHY_PACMAN_PROXY=' "$work/docker-args" || fail "without a proxy the container got one: $(grep PROXY "$work/docker-args")"
! grep -qx -- '--network' "$work/docker-args" || fail "without a proxy the container runs on the host's network"
[[ ! -e $work/reached ]] || fail "omarchy-iso-make reached: $(cat "$work/reached")"
echo "ok - omarchy-iso-make hands the proxy to the build container on the host's network"
