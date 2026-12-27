# Inserted into omarchy-drive-password before its main. --login changes every
# LUKS volume listed in luks-volumes.conf, not only the root parent.
#
# shellcheck disable=SC1091
if [[ -f /usr/lib/omarchy-iso/luks-volumes.sh ]]; then
  . /usr/lib/omarchy-iso/luks-volumes.sh
  if declare -F change_system_password >/dev/null && declare -F change_luks_key >/dev/null &&
    declare -F omarchy_luks_other_devices >/dev/null; then
    eval "$(declare -f change_system_password | sed '1s/change_system_password/_omarchy_change_system_password_one/')"
    change_system_password() {
      _omarchy_change_system_password_one "$@" || return
      local current=$1 new=$2 extra
      while IFS= read -r extra; do
        [[ -n $extra ]] || continue
        change_luks_key "$extra" "$current" "$new" || return
      done < <(omarchy_luks_other_devices "${root_drive:-}")
    }
  fi
fi
