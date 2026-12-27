# Shared helpers for the extra LUKS volumes a multi-disk install created.
# Sourced by the ISO-installed wraps of luks-rekey, drive-password, and
# passwordless login. /etc/omarchy/luks-volumes.conf lists UUID=<luks-uuid>
# one volume per line, written by the installer.

omarchy_luks_volume_uuids() {
  local conf=${OMARCHY_LUKS_VOLUMES_CONF:-/etc/omarchy/luks-volumes.conf}
  local line
  [[ -f $conf ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == UUID=* ]] || continue
    printf '%s\n' "${line#UUID=}"
  done <"$conf"
}

# Devices other than $1 (a LUKS partition or mapper parent) listed in
# luks-volumes.conf. Resolves by UUID so a kernel rename cannot skip a disk.
omarchy_luks_other_devices() {
  local first=${1:-} uuid dev resolved first_resolved=""
  if [[ -n $first ]]; then
    first_resolved=$(readlink -f -- "$first" 2>/dev/null) || first_resolved=$first
  fi
  while IFS= read -r uuid; do
    [[ -n $uuid ]] || continue
    dev=/dev/disk/by-uuid/$uuid
    [[ -e $dev ]] || continue
    resolved=$(readlink -f -- "$dev") || continue
    [[ -n $first_resolved && $resolved == "$first_resolved" ]] && continue
    printf '%s\n' "$resolved"
  done < <(omarchy_luks_volume_uuids)
}
