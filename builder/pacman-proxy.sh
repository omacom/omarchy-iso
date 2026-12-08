#!/bin/bash
#
# --pacman-proxy: OMARCHY_PACMAN_PROXY is the base URL of a pacoloco-style
# cache, for example http://127.0.0.1:9129/repo (README.md lists the repos it
# must carry). Only the build's own pacman configuration changes; nothing of it
# reaches the ISO.

# Put the proxy's Server line in front of every Omarchy upstream in a
# pacman.conf or mirrorlist ($1). The upstream stays right behind it: pacman
# falls back to it when the proxy is down or lacks that repo (404).
pacman_proxy_rewrite() {
  local proxy=${OMARCHY_PACMAN_PROXY:-} line lines
  [[ -n $proxy ]] || return 0
  mapfile -t lines <"$1"
  for line in "${lines[@]}"; do
    if [[ $line =~ ^Server\ =\ https://(arm)?-?((stable|rc)-)?mirror\.omarchy\.org(/.*)$ ]]; then
      printf 'Server = %s/archlinux%s%s%s\n' "$proxy" "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:+-${BASH_REMATCH[3]}}" "${BASH_REMATCH[4]}"
    elif [[ $line =~ ^Server\ =\ https://pkgs\.omarchy\.org/([a-z]+)/([^/]+)$ ]]; then
      # One repo per channel and architecture: pacoloco keeps a repo's files
      # flat by name, and every architecture's database is omarchy.db.
      printf 'Server = %s/omarchy-%s-%s\n' "$proxy" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    fi
    printf '%s\n' "$line"
  done >"$1"
}

# One line in the build log on whether the proxy answers for the [core]
# database of a rewritten configuration ($1).
pacman_proxy_check() {
  local url
  url=$(pacman-conf --config "$1" --repo core Server | head -n1)/core.db
  if curl -fsS -o /dev/null --max-time 10 "$url"; then
    echo "pacman proxy: $url answers; packages download through it"
  else
    echo "pacman proxy: $url failed; pacman falls back to the upstream servers"
  fi
}
