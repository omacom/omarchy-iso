# Sourced at the end of the runtime's luks-rekey.sh. Adds the owner's key to
# every extra LUKS volume before the original luks_rekey shreds the staged
# install key, then retires the throwaway slots on those volumes.
#
# shellcheck disable=SC1091
[[ -f /usr/lib/omarchy-iso/luks-volumes.sh ]] && . /usr/lib/omarchy-iso/luks-volumes.sh
declare -F luks_rekey >/dev/null || return 0
declare -F omarchy_luks_other_devices >/dev/null || return 0

eval "$(declare -f luks_rekey | sed '1s/^luks_rekey ()/_omarchy_luks_rekey_one ()/')"

luks_rekey() {
  local first=$1
  local -a extras=()
  local extra orig_state=${REKEY_STATE:-} extra_state uuid

  mapfile -t extras < <(omarchy_luks_other_devices "$first")
  if ((${#extras[@]} == 0)); then
    _omarchy_luks_rekey_one "$first"
    return
  fi

  # The original luks_rekey shreds /var/lib/omarchy/provisioning/luks-key
  # after the first volume. Extra volumes must receive the owner key first.
  if declare -F luks_rekey_owner >/dev/null; then
    for extra in "${extras[@]}"; do
      uuid=$(blkid -s UUID -o value "$extra" 2>/dev/null || true)
      extra_state=${orig_state}.${uuid:-$(basename "$extra")}
      REKEY_STATE=$extra_state
      luks_rekey_owner "$extra" staged || {
        REKEY_STATE=$orig_state
        return 1
      }
    done
    REKEY_STATE=$orig_state
  fi

  _omarchy_luks_rekey_one "$first" || return

  if declare -F luks_rekey_retire >/dev/null; then
    for extra in "${extras[@]}"; do
      uuid=$(blkid -s UUID -o value "$extra" 2>/dev/null || true)
      extra_state=${orig_state}.${uuid:-$(basename "$extra")}
      REKEY_STATE=$extra_state
      luks_rekey_retire "$extra" || {
        REKEY_STATE=$orig_state
        return 1
      }
      if declare -F luks_rekey_verify >/dev/null; then
        luks_rekey_verify "$extra" || {
          REKEY_STATE=$orig_state
          return 1
        }
      fi
    done
    REKEY_STATE=$orig_state
  fi
}
