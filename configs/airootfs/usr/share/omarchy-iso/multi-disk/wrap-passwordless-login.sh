# Inserted into omarchy-security-passwordless-login before its case dispatch.
# Passwordless login must enroll the keyfile on every LUKS volume and name
# each of them with rd.luks.key=, or the second disk still prompts at boot.
#
# shellcheck disable=SC1091
if [[ -f /usr/lib/omarchy-iso/luks-volumes.sh ]]; then
  . /usr/lib/omarchy-iso/luks-volumes.sh
fi

if declare -F enable_locked >/dev/null && declare -F omarchy_luks_other_devices >/dev/null; then
  eval "$(declare -f enable_locked | sed '1s/enable_locked/_omarchy_enable_locked_one/')"
  enable_locked() (
    local passphrase extra uuid
    IFS= read -r -d '' passphrase || true
    printf '%s\0' "$passphrase" | _omarchy_enable_locked_one || exit $?
    while IFS= read -r extra; do
      [[ -n $extra ]] || continue
      printf '%s' "$passphrase" | cryptsetup luksAddKey --iter-time 10 --key-file - "$extra" "$KEYFILE" || exit 1
      uuid=$(lsblk -dno UUID "$extra") && [[ -n $uuid ]] || exit 1
      if declare -F detect_initramfs_hook >/dev/null && [[ $(detect_initramfs_hook) == "sd-encrypt" ]]; then
        omarchy-boot-cmdline set "$CMDLINE_GROUP" "rd.luks.key=${uuid}=/crypto_keyfile.bin" || exit 1
      fi
    done < <(omarchy_luks_other_devices "$(root_luks_device 2>/dev/null || true)")
    if declare -F omarchy_luks_other_devices >/dev/null && [[ -n $(omarchy_luks_other_devices "$(root_luks_device 2>/dev/null || true)") ]]; then
      omarchy-boot-rebuild || exit 1
    fi
  )
fi

if declare -F disable_locked >/dev/null && declare -F revoke_keyfile_slot >/dev/null &&
  declare -F omarchy_luks_other_devices >/dev/null; then
  eval "$(declare -f disable_locked | sed '1s/disable_locked/_omarchy_disable_locked_one/')"
  disable_locked() {
    local extra
    if [[ -f ${KEYFILE:-/crypto_keyfile.bin} && ! -L ${KEYFILE:-/crypto_keyfile.bin} ]]; then
      while IFS= read -r extra; do
        [[ -n $extra ]] || continue
        revoke_keyfile_slot "$extra" || true
      done < <(omarchy_luks_other_devices "$(root_luks_device 2>/dev/null || true)")
    fi
    _omarchy_disable_locked_one "$@"
  }
fi
