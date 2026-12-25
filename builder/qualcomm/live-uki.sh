#!/usr/bin/env bash
#
# Runs inside the live image of an aarch64 build, once the live kernel and
# initramfs exist, with the kernel package's name. Snapdragon laptops get no
# device tree from their firmware, so the live system boots a UKI that carries
# one for every supported laptop, and systemd-stub picks by the machine's SMBIOS
# data. On a machine it has no device tree for, the stub leaves the firmware's
# own tables alone.
set -euo pipefail

kernel=/boot/vmlinuz-$1
initrd=/boot/initramfs-$1.img
qcom_initrd=/boot/initramfs-$1-qcom.img
uki=/boot/omarchy-live.efi
hwids=/usr/lib/systemd/boot/hwids/aa64
stub=/usr/lib/systemd-stub-omarchy/linuxaa64.efi.stub

# The kernel package keeps its Snapdragon device trees under its own name.
dtb_dir=/boot/dtbs/$1/qcom

# Include supported Snapdragon generations.
# EL2 variants share hardware IDs with their base DTBs and would be ambiguous.
shopt -s nullglob
dtbs=()
for dtb in "$dtb_dir"/x1*.dtb "$dtb_dir"/hamoa*.dtb "$dtb_dir"/purwa*.dtb "$dtb_dir"/glymur*.dtb "$dtb_dir"/mahua*.dtb "$dtb_dir"/kalambo*.dtb "$dtb_dir"/sc8280xp*.dtb "$dtb_dir"/sc8180x*.dtb "$dtb_dir"/sdm850*.dtb "$dtb_dir"/msm8998-{asus,hp,lenovo}*.dtb "$dtb_dir"/sc7180-{acer,apcsilmic,ecs,lenovo,samsung,tcl}*.dtb "$dtb_dir"/sc7280-{hp,samsung}*.dtb; do
  [[ $dtb == *-el2.dtb ]] && continue
  dtbs+=("$dtb")
done
if (( ${#dtbs[@]} == 0 )); then
  echo "live-uki: $1 ships no Windows-on-ARM device trees under $dtb_dir; this image will not boot a Snapdragon laptop"
  exit 0
fi

for f in "$kernel" "$initrd"; do
  if [[ ! -s $f ]]; then
    echo "live-uki: $f is missing; the live kernel setup should have produced it" >&2
    exit 1
  fi
done
if ! command -v ukify >/dev/null; then
  echo "live-uki: ukify not found; is systemd-ukify among the live packages?" >&2
  exit 1
fi
if [[ ! -d $hwids ]]; then
  echo "live-uki: no SMBIOS-ID database at $hwids (systemd >= 260 ships it)" >&2
  exit 1
fi

# The direct-boot initramfs remains untouched. The Qualcomm UKI needs its
# firmware drivers and DT-named blobs before it can find USB installation media.
# Drop hooks that are never used on the Snapdragon live UKI (plymouth is
# disabled on aarch64 cmdline; PXE hooks pull hundreds of datacenter NIC drivers)
# and compress the initramfs at zstd -19 to minimize slow UEFI BlockIO load time.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
qcom_conf="$work/archiso-qcom.conf"
(
  HOOKS=()
  # shellcheck source=/dev/null
  source /etc/mkinitcpio.conf.d/archiso.conf
  filtered_hooks=()
  for hook in "${HOOKS[@]}"; do
    case $hook in
      plymouth|archiso_pxe_*) continue ;;
      *) filtered_hooks+=("$hook") ;;
    esac
  done
  grep -vE '^(HOOKS|COMPRESSION_OPTIONS)=' /etc/mkinitcpio.conf.d/archiso.conf || true
  printf 'HOOKS=(%s)\nCOMPRESSION_OPTIONS=(-T0 -19)\n' "${filtered_hooks[*]}"
) >"$qcom_conf"
printf '%s\n' "${dtbs[@]}" >"$work/dtbs.list"
OMARCHY_QCOM_DTBS_FILE="$work/dtbs.list" mkinitcpio \
  -k "$kernel" -c "$qcom_conf" \
  -A qcom_early_startup -g "$work/initramfs.img"

# Prefer the zstd EFI zboot kernel image when the kernel package ships one
# (~20 MiB vs ~62 MiB raw Image, fully compatible with systemd-stub & Secure
# Boot), keeping raw $kernel for mkinitcpio version detection above.
uki_linux="$kernel"
if [[ -s /boot/vmlinuz-$1.efi ]]; then
  uki_linux="/boot/vmlinuz-$1.efi"
else
  for pkgbase_file in /usr/lib/modules/*/pkgbase; do
    if [[ -r $pkgbase_file && $(<"$pkgbase_file") == "$1" ]]; then
      candidate="${pkgbase_file%/pkgbase}/vmlinuz.efi"
      if [[ -s $candidate ]]; then
        uki_linux="$candidate"
        break
      fi
    fi
  done
fi

# Each tree is a section of its own. ukify writes every section's header into
# the room the stub leaves before its first section and stops with "Not enough
# header space" once it is full. Arch Linux ARM's systemd 262 aa64 stub has
# room for about 120 trees beside .linux, .hwids, .osrel, .uname and
# .sbat, so the UKI is built on systemd-stub-omarchy's, the same release with
# room for 1024. At about 190 KB a tree, the size limit below is the one that
# binds.
args=()
if [[ -f $stub ]]; then
  args+=("--stub=$stub")
fi
for dtb in "${dtbs[@]}"; do
  args+=("--devicetree-auto=$dtb")
done

# Keep the Qualcomm initramfs out of omarchy-live.efi so GRUB loads it with
# a literal initrd command (LoadFile2) and Ventoy can append its boot hook.
# systemd-stub picks up the bootloader-supplied initrd via INITRD_PREVIOUS
# after installing the matched .dtbauto device tree.
echo "live-uki: wrapping $uki_linux with ${#dtbs[@]} device trees (separate initramfs $qcom_initrd)"
ukify build \
  --linux="$uki_linux" \
  --hwids="$hwids" \
  "${args[@]}" \
  --output="$work/omarchy-live.efi"

# Verify that ukify embedded every required section and no .initrd section.
sections="$(ukify inspect "$work/omarchy-live.efi")"
n_dtb="$(grep -c '^\.dtbauto:' <<<"$sections" || true)"
if ! grep -q '^\.hwids:' <<<"$sections"; then
  echo "live-uki: $uki has no .hwids section" >&2
  exit 1
fi
if grep -q '^\.initrd:' <<<"$sections"; then
  echo "live-uki: $uki must not embed .initrd; GRUB loads $qcom_initrd separately for Ventoy" >&2
  exit 1
fi
if (( n_dtb != ${#dtbs[@]} )); then
  echo "live-uki: $uki has $n_dtb .dtbauto sections, expected ${#dtbs[@]}" >&2
  exit 1
fi
# Without an embedded initramfs, omarchy-live.efi carries only systemd-stub,
# the kernel (~20 MiB zboot or ~62 MiB raw), .hwids and the DTBs. Cap it at
# 128 MiB so accidental payload growth fails the build early.
uki_bytes=$(stat -c %s "$work/omarchy-live.efi")
uki_limit=$((128 * 1024 * 1024))
if (( uki_bytes > uki_limit )); then
  echo "live-uki: $uki is $uki_bytes bytes, over the $uki_limit limit" >&2
  exit 1
fi
install -m 0644 "$work/omarchy-live.efi" "$uki"
install -m 0644 "$work/initramfs.img" "$qcom_initrd"
echo "live-uki: $uki: $uki_bytes bytes, $n_dtb .dtbauto sections, .hwids present; initramfs: $qcom_initrd"
