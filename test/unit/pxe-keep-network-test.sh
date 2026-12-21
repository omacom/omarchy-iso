#!/bin/bash
#
# configs/airootfs/etc/initcpio/hooks/archiso_pxe_keep preserves the initramfs
# boot interface when the live root stays mounted over NBD or NFS (copytoram=n),
# so systemd-networkd does not acquire a second DHCP lease and stall the root
# mount (omacom/omarchy-iso#732).

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK="$ROOT/configs/airootfs/etc/initcpio/hooks/archiso_pxe_keep"
INSTALL="$ROOT/configs/airootfs/etc/initcpio/install/archiso_pxe_keep"
CONF="$ROOT/configs/airootfs/etc/mkinitcpio.conf.d/archiso.conf"

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -f $HOOK ]] || fail "hook missing: $HOOK"
[[ -f $INSTALL ]] || fail "install script missing: $INSTALL"
grep -Eq "^HOOKS=\(.*\barchiso_pxe_keep\b" "$CONF" || fail "archiso_pxe_keep not enabled in $CONF"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

run_case() {
  local name="$1" ip_arg="$2" copytoram_val="$3" nbd_arg="${4:-}" nfs_arg="${5:-}"
  local dir="$work/$name"
  mkdir -p "$dir/tmp" "$dir/sys/class/net/eth0" "$dir/sys/class/net/eth1" "$dir/run"
  printf "52:54:00:12:34:11\n" >"$dir/sys/class/net/eth0/address"
  printf "52:54:00:12:34:22\n" >"$dir/sys/class/net/eth1/address"
  cat >"$dir/tmp/net-eth0.conf" <<CONF
DEVICE='eth0'
IPV4ADDR='10.42.0.95'
CONF
  cat >"$dir/tmp/net-eth1.conf" <<CONF
DEVICE='eth1'
IPV4ADDR='0.0.0.0'
CONF

  sed -e "s#/tmp/net-#$dir/tmp/net-#g" \
      -e "s#/sys/class/net/#$dir/sys/class/net/#g" \
      -e "s#/run/systemd/network#$dir/run/systemd/network#g" \
      "$HOOK" >"$dir/hook.sh"

  /bin/sh -eu -c "
    getarg() {
      case \"\$1\" in
        ip) printf %s \"$ip_arg\" ;;
        archiso_nbd_srv) printf %s \"$nbd_arg\" ;;
        archiso_nfs_srv) printf %s \"$nfs_arg\" ;;
        *) printf %s \"\${2:-}\" ;;
      esac
    }
    copytoram=\"$copytoram_val\"
    . \"$dir/hook.sh\"
    run_latehook
  "
}

# 1. NBD/NFS PXE with copytoram=n: unmanages configured boot NIC by MAC, skips unconfigured NIC
run_case nbd "dhcp" "n" "10.42.0.1" ""
rule="$work/nbd/run/systemd/network/10-archiso-pxe-eth0.network"
[[ -f $rule ]] || fail "missing runtime network rule: $rule"
grep -qx "MACAddress=52:54:00:12:34:11" "$rule" || fail "wrong MACAddress in $rule: $(<"$rule")"
grep -qx "KeepConfiguration=yes" "$rule" || fail "missing KeepConfiguration=yes in $rule: $(<"$rule")"
grep -qx "LinkLocalAddressing=no" "$rule" || fail "missing LinkLocalAddressing=no in $rule: $(<"$rule")"
grep -qx "IPv6AcceptRA=no" "$rule" || fail "missing IPv6AcceptRA=no in $rule: $(<"$rule")"
! grep -q "^DHCP=" "$rule" || fail "must not enable DHCP in $rule"
[[ ! -e $work/nbd/run/systemd/network/10-archiso-pxe-eth1.network ]] || fail "unconfigured NIC eth1 must not be unmanaged"
echo "ok: copytoram=n unmanages configured PXE NIC by MAC and leaves other NICs managed"

# 2. NBD PXE with copytoram=y: writes nothing despite having a server
run_case nbd_ram "dhcp" "y" "10.42.0.1"
[[ ! -d $work/nbd_ram/run/systemd/network ]] || fail "copytoram=y must not write networkd rules"
echo "ok: copytoram=y writes no unmanaged rule"

# 3. No ip= arg: writes nothing despite having an NBD server
run_case no_ip "" "n" "10.42.0.1"
[[ ! -d $work/no_ip/run/systemd/network ]] || fail "boot without ip= must not write networkd rules"
echo "ok: boot without ip= writes no unmanaged rule"

# 4. Local USB/ISO boot with ip=dhcp but no NBD/NFS root: writes nothing
run_case usb_ip "dhcp" "n" "" ""
[[ ! -d $work/usb_ip/run/systemd/network ]] || fail "local boot with ip=dhcp must not write networkd rules"
echo "ok: local boot with ip=dhcp writes no unmanaged rule"

# 5. NFS PXE boot with copytoram=n: unmanages configured boot NIC by MAC
run_case nfs "dhcp" "n" "" "10.42.0.1:/run/archiso/bootmnt"
[[ -f $work/nfs/run/systemd/network/10-archiso-pxe-eth0.network ]] || fail "NFS PXE boot did not write networkd rule"
echo "ok: NFS PXE boot with copytoram=n unmanages configured PXE NIC"
