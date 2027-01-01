#!/usr/bin/env bash

configure_archiso_aarch64_mkinitcpio() {
  local config=$1
  local cix=${2:-}
  local thor=${3:-}
  local hook hook_body hook_line modules_line replacement
  local -a filtered_hooks=() hook_lines=() hooks=() module_lines=() modules=()
  local -a early_input_modules=(
    i2c_mt65xx
    i2c_tegra
    i2c_hid
    i2c_hid_acpi
    hid_generic
    hid_multitouch
  )
  # What a Snapdragon X1 or X2 laptop needs before its USB ports, keyboard and
  # panel work, on a kernel that builds these as modules. Arch Linux ARM's
  # kernel builds them in, and the ? skips one that a kernel does not have. The
  # DSP driver stays out (see grub.cfg).
  local -a snapdragon_platform_modules=(
    gcc-x1e80100? tcsrcc-x1e80100? dispcc-x1e80100? gpucc-x1e80100?
    # The Qualcomm live hook separately bundles the split X2 USB-C mux
    # driver. Keep it out of this unconditional preload list.
    gcc-glymur? tcsrcc-glymur? dispcc-glymur? gpucc-glymur?
    pinctrl-glymur? qnoc-glymur? thunderbolt?
    pinctrl-x1e80100? qnoc-x1e80100? qcom-rpmh-regulator? fixed? spmi-pmic-arb?
    qcom-spmi-pmic? pinctrl-spmi-gpio? gpio-shared-proxy? reset-gpio?
    qcom_hwspinlock? smem? smp2p? socinfo? llcc-qcom? qcom_aoss? icc-bwmon?
    qcom-cpucp-mbox? nvmem_qfprom? nvmem_qcom-spmi-sdam? qcom-pon? rtc-pm8xxx?
    qcom_tsens? qcom-spmi-temp-alarm? i2c-qcom-geni? i2c-hid-of?
    phy-qcom-qmp-pcie? phy-qcom-qmp-combo? phy-qcom-eusb2-repeater? phy-nxp-ptn3222?
    phy-qcom-qmp-usb? phy-qcom-m31-eusb2?
    phy-snps-eusb2? phy-qcom-edp? dwc3-qcom? xhci-plat-hcd? ps883x? pmic_glink?
    # Samsung Galaxy Book4 Edge 14/16 route USB-C through the S2MM006 EC
    # controller rather than pmic_glink; without samsung-emuec, ps883x powers
    # both Type-C retimers off at probe and the USB-C boot stick disappears.
    samsung-emuec? aux-hpd-bridge?
    # The chips before the X1 (sc7180, sc8180x, sc8280xp, sdm845, msm8998)
    # still describe USB the old way, with the controller as a child node,
    # and only this driver binds that. Without it the image never finds the
    # stick it started from.
    dwc3-qcom-legacy?
    pmic_glink_altmode? pci-pwrctrl-pwrseq? pwrseq-qcom-wcn? pwrseq-pcie-m2?
    # Boards without retimers (the X13s, the Zenbook 14 UX3480QA) switch their
    # USB-C SBU lines with GPIO muxes. When the early start brings up UCSI,
    # the Type-C ports and pmic_glink_altmode wait for them; without the
    # driver, UCSI retries for 10 s, resetting the port controller each time.
    gpio-sbu-mux?
  )
  # Every USB port, the Ethernet and the GPIO bank of a Raspberry Pi 5 sit
  # behind the RP1, a chip on the BCM2712's PCIe bus. rp1_pci binds the PCI
  # device and loads the RP1's own device tree; its clock and pin drivers come
  # before the USB controllers (dwc3, already in the block hook) can probe.
  # None of the three is a block or USB host driver, so the hooks leave them
  # out, and without them the image never finds the stick it started from.
  # The SD card's controller is the SoC's own.
  local -a raspberry_pi_5_platform_modules=(
    rp1_pci? clk-rp1? pinctrl-rp1? sdhci-brcmstb?
  )
  # Jetson AGX Thor: its L4T kernel builds USB storage,
  # xHCI, ext4 and squashfs in; these are the optional drivers the live
  # initramfs may need to find the stick and read the medium. The ? suffix
  # lets a kernel without one build.
  local -a thor_platform_modules=(
    uas? nvme? pcie_tegra264? phy_tegra194_p2u? xhci_tegra? tegra-ehci?
    i2c_tegra? i2c_hid? i2c_hid_acpi? hid_generic? hid_multitouch?
  )
  local -i memdisk_count=0 microcode_count=0 plymouth_count=0

  mapfile -t hook_lines < <(grep -E '^HOOKS=\([^)]*\)$' "$config")
  if (( ${#hook_lines[@]} != 1 )); then
    echo "ERROR: unexpected Archiso mkinitcpio hook layout: $config" >&2
    return 1
  fi

  # The live configuration's own modules (loop) stay, ahead of these.
  mapfile -t module_lines < <(grep -E '^MODULES=' "$config")
  if (( ${#module_lines[@]} > 1 )) || [[ ${#module_lines[@]} == 1 && ! ${module_lines[0]} =~ ^MODULES=\([^\)]*\)$ ]]; then
    echo "ERROR: unexpected Archiso mkinitcpio module layout: $config" >&2
    return 1
  fi
  if (( ${#module_lines[@]} == 1 )); then
    modules_line=${module_lines[0]#MODULES=\(}
    read -r -a modules <<<"${modules_line%\)}"
    sed -i '/^MODULES=/d' "$config"
  fi

  hook_line=${hook_lines[0]}
  hook_body=${hook_line#HOOKS=\(}
  hook_body=${hook_body%\)}
  read -r -a hooks <<<"$hook_body"

  for hook in "${hooks[@]}"; do
    case "$hook" in
      microcode) ((microcode_count += 1)) ;;
      memdisk) ((memdisk_count += 1)) ;;
      plymouth) ((plymouth_count += 1)); filtered_hooks+=("$hook") ;;
      *) filtered_hooks+=("$hook") ;;
    esac
  done
  if (( microcode_count != 1 || memdisk_count != 1 || plymouth_count != 1 )); then
    echo "ERROR: expected exactly one microcode, memdisk, and plymouth hook: $config" >&2
    return 1
  fi

  # CPU microcode packages and memdiskfind are x86-only. Keeping memdisk after
  # excluding memtest86+ makes mkinitcpio report an incomplete ARM64 image.
  # Plymouth stays: 26.134.222-2 aborted in the GB10 initramfs, but -3 runs
  # there.
  # CIX builds carry Orion display drivers for GRUB's board-scoped earlymodules
  # handoff; the plain aarch64 and Snapdragon images omit them.
  if [[ -n $cix ]]; then
    filtered_hooks+=(omarchy-radxa-orion-live)
  fi
  # Last, so it runs after base, which adds the init_functions it quiets
  # (builder/qualcomm/quiet-efivars-install).
  filtered_hooks+=(omarchy_quiet_efivars)
  printf -v replacement 'HOOKS=(%s)' "${filtered_hooks[*]}"
  sed -i "s|^HOOKS=.*$|$replacement|" "$config"

  # RTX Spark firmware exposes the built-in keyboard to Limine, but Linux needs the
  # I2C controller (MediaTek MT8901 IP on the RTX Spark, ACPI NVDA0200; Tegra on
  # other NVIDIA boards) and the I2C-HID transport before the live root is
  # mounted. The generic keyboard hook does not include drivers under
  # hid/i2c-hid.
  if [[ -n $thor ]]; then
    modules+=("${thor_platform_modules[@]}")
  elif [[ -n $cix ]]; then
    modules+=("${early_input_modules[@]}")
  else
    modules+=("${early_input_modules[@]}" "${snapdragon_platform_modules[@]}" "${raspberry_pi_5_platform_modules[@]}")
  fi
  printf -v modules_line 'MODULES=(%s)' "${modules[*]}"
  printf '%s\n' "$modules_line" >>"$config"

  mapfile -t hook_lines < <(grep -E '^HOOKS=\([^)]*\)$' "$config")
  if (( ${#hook_lines[@]} != 1 )) || [[ ${hook_lines[0]} != "$replacement" ]]; then
    echo "ERROR: failed to remove x86-only Archiso mkinitcpio hooks: $config" >&2
    return 1
  fi
  mapfile -t module_lines < <(grep -E '^MODULES=' "$config")
  if (( ${#module_lines[@]} != 1 )) || [[ ${module_lines[0]} != "$modules_line" ]]; then
    echo "ERROR: failed to add AArch64 early input modules: $config" >&2
    return 1
  fi
}
