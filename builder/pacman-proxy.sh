#!/bin/bash
#
# A local caching proxy for the build's package downloads (--pacman-proxy).
#
# OMARCHY_PACMAN_PROXY is the base URL of a pacoloco-style cache, for example
# http://127.0.0.1:9129/repo: each upstream it caches is a repo under that
# base, named the way pacoloco.yaml names them:
#
#   https://mirror.omarchy.org/...            -> <proxy>/archlinux/...
#   https://stable-mirror.omarchy.org/...     -> <proxy>/archlinux-stable/...
#   https://rc-mirror.omarchy.org/...         -> <proxy>/archlinux-rc/...
#   https://arm-mirror.omarchy.org/...        -> <proxy>/archlinuxarm/...
#   https://arm-stable-mirror.omarchy.org/... -> <proxy>/archlinuxarm-stable/...
#   https://arm-rc-mirror.omarchy.org/...     -> <proxy>/archlinuxarm-rc/...
#   https://pkgs.omarchy.org/<channel>/$arch  -> <proxy>/omarchy-<channel>-$arch
#
# The proxy's server goes in front of the upstream one, which stays as the
# fallback: pacman moves on to the next server when the proxy is down or does
# not cache that repo (404). Only the build's own pacman configuration changes;
# nothing of it reaches the ISO.

# The proxy's Server line for an upstream one, or nothing when the upstream is
# not one the proxy is known to cache.
pacman_proxy_server() {
  local line=$1 proxy=${OMARCHY_PACMAN_PROXY:-} host rest repo channel
  proxy=${proxy%/}
  [[ -n $proxy && $line =~ ^Server[[:space:]]*=[[:space:]]*(https://([^/]+)(/.*)?)$ ]] || return 0
  host=${BASH_REMATCH[2]} rest=${BASH_REMATCH[3]}
  case $host in
    mirror.omarchy.org) repo=archlinux ;;
    stable-mirror.omarchy.org | rc-mirror.omarchy.org) repo=archlinux-${host%%-*} ;;
    arm-mirror.omarchy.org) repo=archlinuxarm ;;
    arm-stable-mirror.omarchy.org | arm-rc-mirror.omarchy.org)
      repo=${host#arm-}
      repo=archlinuxarm-${repo%%-*}
      ;;
    pkgs.omarchy.org)
      # One repo per channel and architecture: pacoloco keeps a repo's files
      # flat by name, and every architecture's database is omarchy.db.
      [[ $rest =~ ^/([a-z]+)/(\$arch|x86_64|aarch64)/?$ ]] || return 0
      channel=${BASH_REMATCH[1]}
      printf 'Server = %s/omarchy-%s-%s\n' "$proxy" "$channel" "${BASH_REMATCH[2]}"
      return 0
      ;;
    *) return 0 ;;
  esac
  printf 'Server = %s/%s%s\n' "$proxy" "$repo" "$rest"
}

# Copy a pacman.conf or mirrorlist ($1) to $2 (the same file is fine) with the
# proxy's server in front of the first server of every repository, and of a
# mirrorlist's first server. A file that already names the proxy is copied as
# it is.
pacman_proxy_rewrite() {
  local in=$1 out=$2 line proxy_line section_done=0 text
  text=$(<"$in")
  if [[ -z ${OMARCHY_PACMAN_PROXY:-} ]] || grep -qF "= ${OMARCHY_PACMAN_PROXY%/}/" <<<"$text"; then
    [[ $in -ef $out ]] || printf '%s\n' "$text" >"$out"
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ ^\[.*\][[:space:]]*$ ]]; then
      section_done=0
    elif ((!section_done)) && [[ $line =~ ^Server[[:space:]]*= ]]; then
      section_done=1
      proxy_line=$(pacman_proxy_server "$line")
      [[ -z $proxy_line ]] || printf '%s\n' "$proxy_line"
    fi
    printf '%s\n' "$line"
  done <<<"$text" >"$out.pacman-proxy"
  cat "$out.pacman-proxy" >"$out"
  rm -f "$out.pacman-proxy"
}

# One line in the build log on whether the proxy answers for the [core]
# database of a configuration ($1) on this architecture ($2). Only a note:
# pacman falls back to the upstream servers either way.
pacman_proxy_check() {
  local conf=$1 arch=$2 url code
  url=$(awk -v p="${OMARCHY_PACMAN_PROXY%/}/" '/^\[/ { s = $0 } s == "[core]" && /^Server/ && index($0, p) { sub(/^Server[[:space:]]*=[[:space:]]*/, ""); print; exit }' "$conf")
  if [[ -z $url ]]; then
    echo "pacman proxy: no proxy server for [core] in ${conf##*/}; its packages come from upstream"
    return 0
  fi
  url=${url//\$repo/core}
  url=${url//\$arch/$arch}
  if code=$(curl -fsS -o /dev/null --connect-timeout 5 -w '%{http_code}' "${url%/}/core.db" 2>&1); then
    echo "pacman proxy: ${url%/}/core.db answers HTTP $code; packages download through it"
  else
    echo "pacman proxy: ${url%/}/core.db failed (${code:-no answer}); pacman falls back to the upstream servers"
  fi
}
