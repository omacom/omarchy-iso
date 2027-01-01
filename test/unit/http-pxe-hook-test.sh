#!/bin/bash
#
# configs/airootfs/etc/initcpio/hooks/archiso_pxe_http overrides archiso's
# HTTP hook so Omarchy can boot and install over HTTP PXE (including UEFI
# iPXE and netboot.xyz). Prove the real hook downloads airootfs.sfs once plus
# omarchy-root.sfs.sha256 and every file it lists, aborts without falling
# through on unsafe/missing manifests when launch_interactive_shell returns,
# clears archisosearchfilename, runs archiso_mount_handler with copytoram=n
# so bootmnt stays mounted, and restores copytoram=y for archiso_pxe_common.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK="$ROOT/configs/airootfs/etc/initcpio/hooks/archiso_pxe_http"

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f $HOOK ]] || fail "custom archiso_pxe_http hook missing at $HOOK"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

run_hook_case() {
  local case_dir="$work/$1"
  local srv_url="$2"
  local sums_content="$3"
  local extra_args="${4:-}"
  mkdir -p "$case_dir/bin" "$case_dir/srv/arch/x86_64" "$case_dir/run/archiso"
  printf "fake-airootfs" >"$case_dir/srv/arch/x86_64/airootfs.sfs"
  printf "fake-sha512" >"$case_dir/srv/arch/x86_64/airootfs.sha512"
  printf "fake-root" >"$case_dir/srv/arch/x86_64/omarchy-root.sfs"
  printf "fake-layer" >"$case_dir/srv/arch/x86_64/omarchy-layer.intel-ptl-ipu7.tar.zst"
  if [[ $sums_content != "__MISSING__" ]]; then
    printf "%s" "$sums_content" >"$case_dir/srv/arch/x86_64/omarchy-root.sfs.sha256"
  fi

  sed "s#/run/archiso#$case_dir/run/archiso#g" "$HOOK" >"$case_dir/hook.sh"

  cat >"$case_dir/bin/curl" <<STUB
#!/bin/sh
out=""
url=""
speed_time=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    --speed-time) speed_time="\$2"; shift 2 ;;
    -r|--retry|--retry-delay) shift 2 ;;
    -*) shift ;;
    *) url="\$1"; shift ;;
  esac
done
[ "\$speed_time" -gt 0 ] || { echo "no timeout for stalled downloads" >&2; exit 1; }
printf "%s\n" "\$url" >>"$case_dir/downloads.log"
rel="\${url#http://srv}"
rel="\${rel#/}"
src="$case_dir/srv/\$rel"
[ -f "\$src" ] || exit 22
mkdir -p "\$(dirname "\$out")"
cp "\$src" "\$out"
STUB
  cat >"$case_dir/bin/mount" <<STUB
#!/bin/sh
printf "%s\n" "\$*" >>"$case_dir/mount.log"
mkdir -p "\$(eval printf %s \\\${\$#})"
STUB
  chmod +x "$case_dir/bin/curl" "$case_dir/bin/mount"

  # Model real mkinitcpio behavior: launch_interactive_shell returns on exit,
  # while reboot terminates execution (and fails closed if _curl_get loops).
  PATH="$case_dir/bin:$PATH" /bin/sh -eu -c "
    shell_calls=0
    msg() { :; }
    launch_interactive_shell() {
      shell_calls=\$((shell_calls + 1))
      echo SHELL_CALLED >>\"$case_dir/shell.log\"
      [ \"\$shell_calls\" -lt 2 ] || exit 43
    }
    reboot() {
      echo REBOOT_CALLED >\"$case_dir/reboot.log\"
      exit 42
    }
    getarg() {
      case \"\$1\" in
        ip) printf dhcp ;;
        archiso_http_srv) printf %s \"$srv_url\" ;;
        archiso_http_spc) printf %s \"\${2:-}\" ;;
        checksum) printf %s \"${extra_args}\" ;;
        *) printf %s \"\${2:-}\" ;;
      esac
    }
    archisobasedir=arch
    arch=x86_64
    archisosearchfilename=/boot/fake.uuid
    archiso_http_srv=\"$srv_url\"
    archiso_mount_handler() {
      grep -Fq \"x-initrd.mount,bind $case_dir/run/archiso/httpspace $case_dir/run/archiso/bootmnt\" \"$case_dir/mount.log\" ||
        { echo 'bootmnt is not bound to httpspace before handoff' >&2; exit 1; }
      printf \"copytoram=%s search=%s newroot=%s\n\" \"\$copytoram\" \"\$archisosearchfilename\" \"\$1\" >\"$case_dir/handler.log\"
    }
    . \"$case_dir/hook.sh\"
    run_hook
    printf \"after_run_hook_copytoram=%s spc=%s\n\" \"\$copytoram\" \"\$archiso_http_spc\" >\"$case_dir/state.log\"
    archiso_pxe_http_mount_handler /new_root
    printf \"after_mount_copytoram=%s\n\" \"\$copytoram\" >>\"$case_dir/state.log\"
  " >"$case_dir/stdout.log" 2>"$case_dir/stderr.log"
}

valid_sums="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  omarchy-root.sfs
bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  omarchy-layer.intel-ptl-ipu7.tar.zst
"

# 1. Happy path: airootfs.sfs downloaded exactly once (no Range probe), root + layers fetched
run_hook_case happy "http://srv/" "$valid_sums" "y" || fail "happy path failed: $(<"$work/happy/stderr.log")"
[[ $(grep -cx "http://srv/arch/x86_64/airootfs.sfs" "$work/happy/downloads.log") == 1 ]] \
  || fail "airootfs.sfs should be downloaded exactly once"
grep -qx "http://srv/arch/x86_64/airootfs.sha512" "$work/happy/downloads.log" || fail "airootfs.sha512 not downloaded"
grep -qx "http://srv/arch/x86_64/omarchy-root.sfs.sha256" "$work/happy/downloads.log" || fail "omarchy-root.sfs.sha256 not downloaded"
grep -qx "http://srv/arch/x86_64/omarchy-root.sfs" "$work/happy/downloads.log" || fail "omarchy-root.sfs not downloaded"
grep -qx "http://srv/arch/x86_64/omarchy-layer.intel-ptl-ipu7.tar.zst" "$work/happy/downloads.log" || fail "hardware layer not downloaded"
grep -qx "copytoram=n search= newroot=/new_root" "$work/happy/handler.log" || fail "archiso_mount_handler state wrong: $(<"$work/happy/handler.log")"
grep -qx "after_run_hook_copytoram=y spc=90%" "$work/happy/state.log" || fail "run_hook state wrong: $(<"$work/happy/state.log")"
grep -qx "after_mount_copytoram=y" "$work/happy/state.log" || fail "copytoram not restored to y: $(<"$work/happy/state.log")"
echo "ok: happy path downloads airootfs once + root image + layers, keeps bootmnt, restores copytoram=y"

# 2. Trailing slash omitted on archiso_http_srv
run_hook_case noslash "http://srv" "$valid_sums" "" || fail "no-trailing-slash failed: $(<"$work/noslash/stderr.log")"
grep -qx "http://srv/arch/x86_64/omarchy-root.sfs" "$work/noslash/downloads.log" || fail "no-trailing-slash URL malformed"
echo "ok: archiso_http_srv without trailing slash works"

# 3. Path traversal aborts without curling the unsafe path even when shell returns
traversal_sums="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  ../escape.sfs
"
rc=0
run_hook_case traversal "http://srv/" "$traversal_sums" "" || rc=$?
[[ $rc -eq 42 && -f $work/traversal/shell.log && -f $work/traversal/reboot.log ]] \
  || fail "path traversal did not abort via reboot (rc=$rc)"
grep -q "Unsafe filename" "$work/traversal/stdout.log" || fail "missing unsafe filename message"
! grep -q "escape.sfs" "$work/traversal/downloads.log" || fail "hook fell through and curled rejected path"
[[ ! -e $work/traversal/handler.log ]] || fail "hook fell through to archiso_mount_handler"
echo "ok: path traversal aborts cleanly without curling rejected path"

# 4. Manifest missing omarchy-root.sfs aborts cleanly
no_root_sums="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  omarchy-layer.intel-ptl-ipu7.tar.zst
"
rc=0
run_hook_case noroot "http://srv/" "$no_root_sums" "" || rc=$?
[[ $rc -eq 42 && -f $work/noroot/reboot.log && ! -e $work/noroot/handler.log ]] \
  || fail "manifest without omarchy-root.sfs did not abort (rc=$rc)"
grep -q "omarchy-root.sfs not listed" "$work/noroot/stdout.log" || fail "missing omarchy-root.sfs refusal message"
echo "ok: manifest without omarchy-root.sfs aborts cleanly"

# 5. Missing omarchy-root.sfs.sha256 fails closed without mounting
rc=0
run_hook_case missing "http://srv/" "__MISSING__" "" || rc=$?
[[ $rc -eq 43 && -f $work/missing/shell.log && ! -e $work/missing/handler.log ]] \
  || fail "missing omarchy-root.sfs.sha256 was not refused (rc=$rc)"
grep -q "ERROR: Downloading.*omarchy-root.sfs.sha256" "$work/missing/stdout.log" || fail "missing download error message"
echo "ok: missing omarchy-root.sfs.sha256 fails closed"
