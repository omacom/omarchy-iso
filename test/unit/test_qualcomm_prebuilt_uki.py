"""Unit tests for the Snapdragon pre-built UKI build and matching logic."""

import json
import re
import struct
import subprocess
import sys
import tempfile
import types
import hashlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UNIT_DIR = Path(__file__).resolve().parent
if str(UNIT_DIR) not in sys.path:
    sys.path.insert(0, str(UNIT_DIR))
ZENBOOK_CHID = "5b6d366d-9a43-536d-9637-8e47abfb8e63"


def _minimal_dtb(compatibles: list[str]) -> bytes:
    """Build a minimal valid Flattened Device Tree with root `compatible`."""
    prop_name = b"compatible\x00"
    val = b"".join(c.encode("utf-8") + b"\x00" for c in compatibles)
    val_padded = val + b"\x00" * ((4 - len(val) % 4) % 4)
    struct_blk = (
        struct.pack(">I", 1) + b"\x00\x00\x00\x00"  # FDT_BEGIN_NODE ""
        + struct.pack(">III", 3, len(val), 0) + val_padded  # FDT_PROP compatible
        + struct.pack(">II", 2, 9)  # FDT_END_NODE, FDT_END
    )
    rsvmap = struct.pack(">QQ", 0, 0)
    off_rsv = 40
    off_struct = off_rsv + len(rsvmap)
    off_strings = off_struct + len(struct_blk)
    totalsize = off_strings + len(prop_name)
    header = struct.pack(
        ">10I",
        0xD00DFEED, totalsize, off_struct, off_strings, off_rsv,
        17, 16, 0, len(prop_name), len(struct_blk),
    )
    return header + rsvmap + struct_blk + prop_name


class QualcommPrebuiltUkiTests(unittest.TestCase):
    """Snapdragon pre-built UKI matching: standard laptops take it; boards with
    extra hooks, early DSP loading, extra firmware files, BINARIES, pinned
    DeviceTree=, unexpected modprobe/initcpio changes, or missing HWID/CHID
    matches build their own."""

    @classmethod
    def setUpClass(cls):
        orchestrator_root = str(ROOT / "configs/airootfs/usr/share/omarchy-iso")
        cls._added_path = orchestrator_root not in sys.path
        if cls._added_path:
            sys.path.insert(0, orchestrator_root)
            cls.addClassCleanup(lambda: sys.path.remove(orchestrator_root) if orchestrator_root in sys.path else None)
        adapter_name = "orchestrator.archinstall_adapter"
        if adapter_name not in sys.modules:
            sys.modules[adapter_name] = types.ModuleType(adapter_name)
            cls.addClassCleanup(lambda: sys.modules.pop(adapter_name, None))
        from orchestrator import phases_impl
        cls.phases_impl = phases_impl

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "target"
        self.state = self.target / "var/lib/omarchy-iso"
        self.state.mkdir(parents=True)
        self.conf = self.target / "etc/mkinitcpio.conf.d"
        self.conf.mkdir(parents=True)
        self.hwids = self.target / "usr/lib/systemd/boot/hwids/aa64"
        self.hwids.mkdir(parents=True)
        self.modprobe = self.target / "etc/modprobe.d"
        self.modprobe.mkdir(parents=True)
        (self.target / "etc/mkinitcpio.conf").write_text("MODULES=()\n")
        (self.modprobe / "omarchy-usb-autosuspend.conf").write_text("options usbcore autosuspend=-1\n")

        (self.state / "prebuilt-uki-qualcomm.efi").write_bytes(b"MZ")
        (self.state / "prebuilt-uki-qualcomm.modules").write_text(
            "hid_asus\ni2c_hid_of\nasus_glymur_ec\nqrtr\nqcom_pd_mapper\npmic_glink\n"
            "pmic_glink_altmode\nps883x\nphy_nxp_ptn3222\npinctrl_glymur\n"
        )
        (self.state / "prebuilt-uki-qualcomm.files").write_text("qcom/gen80100_sqe.fw\nqcom/gen80100_gmu.bin\n")
        (self.state / "prebuilt-uki-qualcomm.dropins").write_text("00-omarchy-hooks.conf\nomarchy_hooks.conf\n")
        (self.state / "prebuilt-uki-qualcomm.compatibles").write_text("asus,zenbook-a16-ux3607oa\n")
        inputs = self.phases_impl._qualcomm_initramfs_inputs(self.target)
        (self.state / "prebuilt-uki-qualcomm.inputs").write_text(
            "".join(f"{digest}  {rel}\n" for rel, digest in sorted(inputs.items()))
        )

        (self.hwids / "glymur-asus-zenbook-a16-ux3607oa.json").write_text(
            json.dumps({
                "type": "devicetree",
                "name": "ASUS Zenbook A16 UX3607OA",
                "compatible": "asus,zenbook-a16-ux3607oa",
                "hwids": [ZENBOOK_CHID],
            })
        )
        self.compat = Path(self.tmp.name) / "compatible"
        self.compat.write_bytes(b"asus,zenbook-a16-ux3607oa\x00qcom,glymur\x00")
        (self.conf / "qualcomm-platform.conf").write_text("MODULES+=(pinctrl-glymur?)\nHOOKS+=(omarchy-quiet-efivars)\n")
        (self.conf / "zenbook-a16-initramfs.conf").write_text(
            "MODULES+=(hid-asus? i2c-hid-of? asus_glymur_ec? qrtr? qcom_pd_mapper? pmic_glink?\n"
            "  ps883x? pmic_glink_altmode? phy-nxp-ptn3222?)\n"
            "for firmware in qcom/gen80100_sqe.fw qcom/gen80100_gmu.bin; do\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
        )
        # Standard omarchy-update-qualcomm-device-trees managed uki.conf block.
        uki_conf = self.target / "etc/kernel/uki.conf"
        uki_conf.parent.mkdir(parents=True)
        uki_conf.write_text(
            "# BEGIN OMARCHY QUALCOMM DEVICE TREES\n"
            "[UKI]\n"
            "Stub=/usr/lib/systemd-stub-omarchy/linuxaa64.efi.stub\n"
            "DeviceTree=/boot/dtbs/linux-omarchy/qcom/glymur-asus-zenbook-a16-ux3607oa.dtb\n"
            "DeviceTreeAuto=/boot/dtbs/linux-omarchy/qcom/glymur-asus-zenbook-a16-ux3607oa.dtb\n"
            "# END OMARCHY QUALCOMM DEVICE TREES\n"
        )

    def check_plan(self, platform_name="aarch64-qualcomm", live_chids=None):
        return self.phases_impl._qualcomm_prebuilt_uki(
            self.target,
            platform_name,
            dt_compatible_path=self.compat,
            live_chids={ZENBOOK_CHID} if live_chids is None else live_chids,
        )

    def check(self, platform_name="aarch64-qualcomm", live_chids=None):
        plan = self.check_plan(platform_name=platform_name, live_chids=live_chids)
        return plan[0] if plan else None

    def test_matching_snapdragon_laptop_takes_prebuilt_uki(self):
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")

    def test_toprow_modprobe_dropin_is_allowed(self):
        (self.modprobe / "omarchy-toprow.conf").write_text("options hid_asus fnlock_default=0\n")
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")

    def test_literal_firmware_path_is_normalized_against_covered_files(self):
        (self.conf / "literal-fw.conf").write_text("FILES+=(/usr/lib/firmware/qcom/gen80100_sqe.fw.zst)\n")
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")

    def test_other_platforms_never_take_it(self):
        self.assertIsNone(self.check("aarch64-n1x"))
        self.assertIsNone(self.check(""))

    def test_custom_hook_like_galaxy_book4_edge_builds_its_own(self):
        (self.conf / "samsung-galaxy-book4-edge-14.conf").write_text("HOOKS+=(samsung-galaxy-book4-edge-14)\n")
        self.assertIsNone(self.check())

    def test_early_dsp_module_like_surface_laptop8_builds_its_own(self):
        (self.conf / "surface-laptop8-initramfs.conf").write_text("MODULES+=(qcom_q6v5_pas?)\n")
        self.assertIsNone(self.check())

    def test_binaries_in_board_dropin_builds_its_own(self):
        (self.conf / "board-bin.conf").write_text("BINARIES+=(/usr/bin/custom-tool)\n")
        self.assertIsNone(self.check())

    def test_extra_board_firmware_files_build_their_own(self):
        from unittest.mock import patch

        (self.conf / "surface-pro-11-initramfs.conf").write_text(
            "for firmware in \\\n  qcom/gen80100_sqe.fw \\\n  ath12k/WCN7850/hw2.0/board.bin; do\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
        )
        messages: list[str] = []
        with patch.object(self.phases_impl, "info", side_effect=messages.append):
            self.assertIsNone(self.check())
        self.assertTrue(
            any("ath12k/WCN7850/hw2.0/board.bin" in m and "surface-pro-11-initramfs.conf" in m for m in messages),
            f"expected uncovered firmware skip log, got: {messages}",
        )

    def test_glymur_display_aqe_firmware_is_accepted_when_covered(self):
        (self.state / "prebuilt-uki-qualcomm.files").write_text(
            "qcom/gen80100_sqe.fw\nqcom/gen80100_gmu.bin\nqcom/gen80100_aqe.fw\n"
        )
        (self.conf / "qualcomm-glymur-display.conf").write_text(
            "MODULES+=(qrtr? qcom_pd_mapper? pmic_glink? pmic_glink_altmode?)\n"
            "for firmware in qcom/gen80100_sqe.fw qcom/gen80100_gmu.bin qcom/gen80100_aqe.fw; do\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
        )
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")

    def test_unrelated_dollar_var_next_to_covered_loop_builds_its_own(self):
        (self.conf / "mixed-files.conf").write_text(
            "for firmware in qcom/gen80100_sqe.fw; do\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
            'FILES+=("$zap_path")\n'
        )
        self.assertIsNone(self.check())

    def test_windows_extracted_qcom_firmware_conf_uses_initrd_append_when_valid(self):
        from test_uki_initrd_append import _make_fake_uki

        # Real unsigned PE32+ UKI with trailing .initrd + tiny board zap shader
        (self.state / "prebuilt-uki-qualcomm.efi").write_bytes(_make_fake_uki())
        fw_path = self.target / "usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn.xz"
        fw_path.parent.mkdir(parents=True, exist_ok=True)
        fw_path.write_bytes(b"ZAP" * 64)
        (self.conf / "qcom-firmware.conf").write_text(
            "_qcom_fw_files=(/usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn.xz)\n"
            "_qcom_fw_names=(qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn)\n"
        )
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")
        resolved = self.phases_impl._qualcomm_qcom_firmware_files(self.target)
        self.assertEqual(
            resolved,
            [("usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn.xz", fw_path)],
        )

        # Projected UKI size exceeding _QUALCOMM_MAX_UKI_BYTES falls back cleanly to rebuilding
        from unittest.mock import patch
        uki_len = (self.state / "prebuilt-uki-qualcomm.efi").stat().st_size
        with patch.object(self.phases_impl, "_QUALCOMM_MAX_UKI_BYTES", uki_len):
            self.assertIsNone(self.check())

        # Signed UKI (cannot append) falls back cleanly to rebuilding
        (self.state / "prebuilt-uki-qualcomm.efi").write_bytes(_make_fake_uki(signed=True))
        self.assertIsNone(self.check())

        # Unrecognized qcom-firmware.conf syntax falls back cleanly to rebuilding
        (self.state / "prebuilt-uki-qualcomm.efi").write_bytes(_make_fake_uki())
        (self.conf / "qcom-firmware.conf").write_text("FILES+=(/usr/lib/firmware/updates/qcom/zap.mbn)\n")
        self.assertIsNone(self.check())

    def test_nested_hwid_subdir_and_quiet_efivars_hook_are_accepted(self):
        # Move HWID JSON into a linux-omarchy/ subdirectory (matching linux-omarchy-dtbs)
        src = self.hwids / "glymur-asus-zenbook-a16-ux3607oa.json"
        nested = self.hwids / "linux-omarchy" / src.name
        nested.parent.mkdir(parents=True, exist_ok=True)
        src.rename(nested)
        # Add the busybox-only omarchy-quiet-efivars install hook written by qualcomm/initramfs.sh
        hook = self.target / "etc/initcpio/install/omarchy-quiet-efivars"
        hook.parent.mkdir(parents=True, exist_ok=True)
        hook.write_text("#!/bin/bash\nbuild() { :; }\n")
        self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")

    def test_qcom_firmware_conf_rejects_extra_files_entries(self):
        fw = self.target / "usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook/zap.mbn.xz"
        fw.parent.mkdir(parents=True, exist_ok=True)
        fw.write_bytes(b"zap")
        extra = self.target / "usr/lib/firmware/qcom/extra.bin"
        extra.write_bytes(b"extra")
        # Real qcom-firmware-extract generated qcom-firmware.conf is accepted.
        real_qcom_fw_body = (
            "# Generated by qcom-firmware-extract for early DRM firmware loading.\n"
            "_qcom_fw_files=(/usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook/zap.mbn.xz)\n"
            "_qcom_fw_names=(qcom/x1p42100/ASUSTeK/zenbook/zap.mbn)\n"
            "_qcom_fw_suffixes=('' .zst .xz)\n"
            "_qcom_fw_dirs=(/usr/lib/firmware/updates /usr/lib/firmware)\n"
            'for _qcom_fw_i in "${!_qcom_fw_files[@]}"; do\n'
            "  _qcom_fw_found=${_qcom_fw_files[_qcom_fw_i]}\n"
            "  if [[ ! -f $_qcom_fw_found ]]; then\n"
            "    _qcom_fw_found=\n"
            '    for _qcom_fw_suffix in "${_qcom_fw_suffixes[@]}"; do\n'
            '      for _qcom_fw_dir in "${_qcom_fw_dirs[@]}"; do\n'
            "        _qcom_fw_file=$_qcom_fw_dir/${_qcom_fw_names[_qcom_fw_i]}$_qcom_fw_suffix\n"
            "        if [[ -z $_qcom_fw_found && -f $_qcom_fw_file ]]; then\n"
            "          _qcom_fw_found=$_qcom_fw_file\n"
            "        fi\n"
            "      done\n"
            "    done\n"
            "  fi\n"
            "  if [[ -n $_qcom_fw_found ]]; then\n"
            '    FILES+=("$_qcom_fw_found")\n'
            "  fi\n"
            "done\n"
            "unset _qcom_fw_files _qcom_fw_names _qcom_fw_suffixes _qcom_fw_dirs "
            "_qcom_fw_i _qcom_fw_found _qcom_fw_suffix _qcom_fw_dir _qcom_fw_file\n"
        )
        (self.conf / "qcom-firmware.conf").write_text(real_qcom_fw_body)
        # Note: dummy UKI in setUp is not a real PE binary, so can_append_initrd returns False;
        # mock can_append_initrd to verify qcom-firmware.conf parsing directly.
        from unittest.mock import patch
        with patch("orchestrator.uki_initrd_append.can_append_initrd", return_value=True):
            self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")
            # Extra literal FILES+=, conditional FILES+=, scalar overwrite of _qcom_fw_files,
            # or a custom loop binding _qcom_fw_found must all trigger a full rebuild.
            for extra_line in (
                "FILES+=(/usr/lib/firmware/qcom/extra.bin)\n",
                "[[ -f /usr/lib/firmware/qcom/extra.bin ]] && FILES+=(/usr/lib/firmware/qcom/extra.bin)\n",
                "_qcom_fw_files=/usr/lib/firmware/qcom/extra.bin\n",
                'for _qcom_fw_found in /usr/lib/firmware/qcom/extra.bin; do FILES+=("$_qcom_fw_found"); done\n',
            ):
                (self.conf / "qcom-firmware.conf").write_text(real_qcom_fw_body + extra_line)
                self.assertIsNone(self.check())

    def test_optional_module_lookup_with_target_module_tree(self):
        from unittest.mock import patch
        import subprocess

        kdir = self.target / "usr/lib/modules/7.3.6-10-omarchy"
        kdir.mkdir(parents=True, exist_ok=True)
        (kdir / "pkgbase").write_text("linux-omarchy\n")
        (kdir / "modules.dep").write_text("kernel/drivers/soc/qcom/present_mod.ko.zst:\n")
        (self.state / "prebuilt-uki.kernel").write_text("linux-omarchy\n")

        seen_cmds = []

        def fake_modinfo(cmd, **kwargs):
            seen_cmds.append(list(cmd))
            mod = cmd[-1]
            if mod == "present_mod":
                return subprocess.CompletedProcess(
                    cmd, 0, stdout="/usr/lib/modules/7.3.6-10-omarchy/kernel/present_mod.ko.zst\n", stderr=""
                )
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="modinfo: ERROR: Module not found.\n")

        expected_prefix = ["modinfo", "--basedir", str(self.target), "-k", kdir.name, "-F", "filename"]
        with patch("orchestrator.phases_impl.subprocess.run", side_effect=fake_modinfo):
            # Absent optional module (smem?) is skipped cleanly.
            (self.conf / "qualcomm-platform.conf").write_text("MODULES+=(pinctrl-glymur? smem?)\n")
            self.assertEqual(self.check(), self.state / "prebuilt-uki-qualcomm.efi")
            self.assertEqual(seen_cmds, [[*expected_prefix, "smem"]])
            seen_cmds.clear()
            # Present optional module not covered by prebuilt UKI forces rebuild.
            (self.conf / "qualcomm-platform.conf").write_text("MODULES+=(pinctrl-glymur? present_mod?)\n")
            self.assertIsNone(self.check())
            self.assertEqual(seen_cmds, [[*expected_prefix, "present_mod"]])
            seen_cmds.clear()
            # Required absent module (no trailing ?) forces rebuild without calling modinfo.
            (self.conf / "qualcomm-platform.conf").write_text("MODULES+=(pinctrl-glymur? smem)\n")
            self.assertIsNone(self.check())
            self.assertEqual(seen_cmds, [])

    def test_adsp_blacklist_and_unexpected_modprobe_build_their_own(self):
        (self.modprobe / "qualcomm-adsp-nofw.conf").write_text("blacklist qcom_q6v5_pas\n")
        self.assertIsNone(self.check())
        (self.modprobe / "qualcomm-adsp-nofw.conf").unlink()
        (self.modprobe / "board-blacklist.conf").write_text("blacklist msm\n")
        self.assertIsNone(self.check())

    def test_modified_mkinitcpio_conf_or_custom_initcpio_hook_builds_its_own(self):
        (self.target / "etc/mkinitcpio.conf").write_text("MODULES=(extra_mod)\n")
        self.assertIsNone(self.check())

    def test_pinned_devicetree_override_builds_its_own(self):
        # DeviceTree= outside the managed block (e.g. Surface Pro 11 / IdeaPad Slim 5x).
        (self.target / "etc/kernel/uki.conf").write_text(
            "[UKI]\nDeviceTree=/boot/dtbs/linux-omarchy/qcom/x1p64100-microsoft-denali.dtb\n"
        )
        self.assertIsNone(self.check())
        # Managed block restored, but uki.conf.d drop-in adds DeviceTree=.
        (self.target / "etc/kernel/uki.conf").write_text(
            "# BEGIN OMARCHY QUALCOMM DEVICE TREES\n[UKI]\n"
            "DeviceTree=/boot/dtbs/linux-omarchy/qcom/glymur-asus-zenbook-a16-ux3607oa.dtb\n"
            "DeviceTreeAuto=/boot/dtbs/linux-omarchy/qcom/glymur-asus-zenbook-a16-ux3607oa.dtb\n"
            "# END OMARCHY QUALCOMM DEVICE TREES\n"
        )
        dropin_dir = self.target / "etc/kernel/uki.conf.d"
        dropin_dir.mkdir(parents=True)
        (dropin_dir / "50-panel.conf").write_text("[UKI]\nDeviceTree=/boot/dtbs/qcom/custom.dtb\n")
        self.assertIsNone(self.check())

    def test_hwid_gate_requires_board_compatible_devicetree_type_baked_dtb_and_chid(self):
        # Missing compatible file.
        self.assertIsNone(
            self.phases_impl._qualcomm_prebuilt_uki(
                self.target, "aarch64-qualcomm",
                dt_compatible_path=Path(self.tmp.name) / "missing",
                live_chids={ZENBOOK_CHID},
            )
        )
        # CHID mismatch.
        self.assertIsNone(self.check(live_chids={"00000000-0000-0000-0000-000000000000"}))
        # Empty CHIDs.
        self.assertIsNone(self.check(live_chids=set()))
        # Board compatible not in baked compatibles list.
        (self.state / "prebuilt-uki-qualcomm.compatibles").write_text("lenovo,yoga-slim7x\n")
        self.assertIsNone(self.check())
        (self.state / "prebuilt-uki-qualcomm.compatibles").write_text("asus,zenbook-a16-ux3607oa\n")
        # SoC-only match must not pass when board-level compatible differs.
        (self.hwids / "soc.json").write_text(json.dumps({
            "type": "devicetree", "compatible": "qcom,glymur", "hwids": [ZENBOOK_CHID],
        }))
        self.compat.write_bytes(b"vendor,unknown-board\x00qcom,glymur\x00")
        self.assertIsNone(self.check())
        self.compat.write_bytes(b"asus,zenbook-a16-ux3607oa\x00qcom,glymur\x00")
        # Malformed JSON is skipped safely; wrong type ("acpi") is rejected.
        (self.hwids / "broken.json").write_text("{not valid json")
        (self.hwids / "glymur-asus-zenbook-a16-ux3607oa.json").write_text(json.dumps({
            "type": "acpi", "compatible": "asus,zenbook-a16-ux3607oa", "hwids": [ZENBOOK_CHID],
        }))
        self.assertIsNone(self.check())

    def test_build_root_image_helpers_and_guards(self):
        code = (ROOT / "builder/build-root-image.sh").read_text()
        mod_fn = re.search(r"^qualcomm_module_names\(\) \{\n.*?^\}\n", code, re.S | re.M).group(0)
        dtb_fn = re.search(r"^qualcomm_dtb_compatibles\(\) \{\n.*?^\}\n", code, re.S | re.M).group(0)
        build_fn = re.search(r"^build_qualcomm_uki_in\(\) \{\n.*?^\}\n", code, re.S | re.M).group(0)

        # qualcomm_module_names strips inline comments, excludes qcom_q6v5_pas, works under set -euo pipefail.
        root = Path(self.tmp.name) / "imgroot"
        hw = root / "usr/share/omarchy/install/hardware/microsoft"
        hw.mkdir(parents=True)
        (hw / "surface-laptop8.sh").write_text(
            "if omarchy-hw-aarch64-qualcomm; then\n"
            '  cat >"$mkinitcpio_dir/surface-laptop8-initramfs.conf" <<\'CONF\'\n'
            "MODULES+=(hid-asus? qcom_q6v5_pas? pmic_glink? # trailing comment word\n)\n"
            "CONF\nfi\n"
        )
        result = subprocess.run(
            ["bash", "-c", f'set -euo pipefail\n{mod_fn}\nqualcomm_module_names "{root}"'],
            capture_output=True, text=True, check=True,
        )
        mods = result.stdout.splitlines()
        self.assertEqual(mods, ["hid_asus", "pmic_glink"])

        # qualcomm_dtb_compatibles extracts root board-level compatible from real FDT binaries.
        dtb_file = Path(self.tmp.name) / "zenbook.dtb"
        dtb_file.write_bytes(_minimal_dtb(["asus,zenbook-a16-ux3607oa", "qcom,glymur"]))
        dtb_res = subprocess.run(
            ["bash", "-c", f'set -euo pipefail\n{dtb_fn}\nqualcomm_dtb_compatibles "{dtb_file}"'],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(dtb_res.stdout.splitlines(), ["asus,zenbook-a16-ux3607oa"])

        # qualcomm_initramfs_inputs (bash) and _qualcomm_initramfs_inputs (Python) must
        # hash both regular files and symlinks identically.
        inputs_fn = re.search(r"^qualcomm_initramfs_inputs\(\) \{\n.*?^\}\n", code, re.S | re.M).group(0)
        (self.modprobe / "masked.conf").symlink_to("/dev/null")
        sh_inputs = subprocess.run(
            ["bash", "-c", f'set -euo pipefail\n{inputs_fn}\nqualcomm_initramfs_inputs "{self.target}"'],
            capture_output=True, text=True, check=True,
        ).stdout
        py_inputs = "".join(
            f"{digest}  {rel}\n"
            for rel, digest in sorted(self.phases_impl._qualcomm_initramfs_inputs(self.target).items())
        )
        self.assertEqual(py_inputs, sh_inputs)

        # builder/qualcomm/adreno-firmware.py merges default Adreno firmware with any
        # shared Adreno GPU microcode referenced by Qualcomm hardware scripts (including
        # backslash-continued loops and inline comments), while excluding board-specific
        # DSP/Wi-Fi/audio blobs and non-Qualcomm scripts.
        import importlib.util

        fw_array = re.search(r"^QUALCOMM_ADRENO_FIRMWARE=\(\n.*?\n\)\n", code, re.S | re.M).group(0)
        fw_fn = re.search(r"^qualcomm_adreno_firmware\(\) \{\n.*?^\}\n", code, re.S | re.M).group(0)
        self.assertIn("qcom/gen80100_aqe.fw", fw_array)
        self.assertIn("qcom/a660_sqe.fw", fw_array)
        self.assertIn("qcom/a660_gmu.bin", fw_array)
        self.assertIn("qualcomm/adreno-firmware.py", fw_fn)

        helper_path = ROOT / "builder/qualcomm/adreno-firmware.py"
        spec = importlib.util.spec_from_file_location("adreno_firmware", helper_path)
        self.assertIsNotNone(spec)
        adreno_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adreno_mod)

        qcom_hw = root / "usr/share/omarchy/install/hardware/qualcomm"
        qcom_hw.mkdir(parents=True, exist_ok=True)
        (qcom_hw / "future-display.sh").write_text(
            "if omarchy-hw-aarch64-qualcomm; then\n"
            '  cat >"$mkinitcpio_dir/future-display.conf" <<\'CONF\'\n'
            "for firmware in \\\n"
            "  qcom/gen80200_sqe.fw \\\n"
            "  qcom/gen80200_aqe.fw \\\n"
            "  qcom/glymur/microsoft/mahua/qcadsp8480.mbn \\\n"
            "  ath12k/WCN7850/hw2.0/board.bin \\\n"
            "  qcom/x1e80100/X1E80100-Board-tplg.bin; do # trailing comment\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
            "CONF\nfi\n"
        )
        (qcom_hw / "non-qualcomm.sh").write_text(
            "for firmware in qcom/gen99999_sqe.fw; do\n"
            '  FILES+=("$directory/$firmware$suffix")\n'
            "done\n"
        )
        defaults = ("qcom/a660_sqe.fw", "qcom/a660_gmu.bin", "qcom/gen80100_aqe.fw")
        fw_list = adreno_mod.collect_adreno_firmware(root, defaults)
        self.assertIn("qcom/gen80100_aqe.fw", fw_list)
        self.assertIn("qcom/a660_sqe.fw", fw_list)
        self.assertIn("qcom/a660_gmu.bin", fw_list)
        self.assertIn("qcom/gen80200_sqe.fw", fw_list)
        self.assertIn("qcom/gen80200_aqe.fw", fw_list)
        self.assertNotIn("qcom/gen99999_sqe.fw", fw_list)
        self.assertNotIn("qcom/glymur/microsoft/mahua/qcadsp8480.mbn", fw_list)
        self.assertNotIn("ath12k/WCN7850/hw2.0/board.bin", fw_list)
        self.assertNotIn("qcom/x1e80100/X1E80100-Board-tplg.bin", fw_list)

        cli_res = subprocess.run(
            [sys.executable, str(helper_path), str(root), *defaults],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(cli_res.stdout.splitlines(), fw_list)

        # build_qualcomm_uki_in static invariants: excludes -el2 DTBs, passes HWIDs=,
        # checks mkinitcpio exit status, verifies .hwids/.dtbauto with ukify inspect,
        # resolves modinfo inside chroot, and searches updates/ before base dir.
        self.assertIn("*-el2.dtb", build_fn)
        self.assertIn("HWIDs=%s", build_fn)
        self.assertIn("-S autodetect 2>&1 | tail -25 || return 1", build_fn)
        self.assertIn("ukify inspect", build_fn)
        self.assertIn('arch-chroot "$merged" modinfo', build_fn)
        self.assertIn("if [[ $derived_mod == qcom_q6v5_pas ]]; then", build_fn)
        self.assertLess(build_fn.index("for dir in /usr/lib/firmware/updates"), build_fn.index("for suffix in '' .zst .xz"))


    def test_splash_qualcomm_rejects_edited_baseline_or_conditional_hook(self):
        base = self.conf / "00-omarchy-hooks.conf"
        base.write_text("HOOKS=(base udev omarchy-splash encrypt)\n")
        (self.state / "prebuilt-uki.splash").write_text("\n")
        digest = hashlib.sha256(base.read_bytes()).hexdigest()
        (self.state / "prebuilt-uki.dropins").write_text(f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")
        self.assertIsNotNone(self.check())

        # Conditional hook in a new drop-in must trigger rebuild.
        extra = self.conf / "50-extra.conf"
        extra.write_text("[[ -e /etc/fstab ]] && HOOKS+=(resume)\n")
        self.assertIsNone(self.check())
        extra.unlink()
        self.assertIsNotNone(self.check())

        # Unchanged hashed baseline drop-in with dynamic MODULES expansion must still be accepted.
        dyn = self.conf / "10-dyn.conf"
        dyn.write_text('early=(qcom_camss); MODULES+=("${early[@]}")\n')
        dyn_digest = hashlib.sha256(dyn.read_bytes()).hexdigest()
        (self.state / "prebuilt-uki.dropins").write_text(
            f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n{dyn_digest}  mkinitcpio.conf.d/10-dyn.conf\n"
        )
        self.assertIsNotNone(self.check())
        dyn.unlink()
        (self.state / "prebuilt-uki.dropins").write_text(f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")

        # Quoted # before HOOKS+=, HOOKS=(), variable MODULES, indexed/scalar/unterminated/sourced
        # assignments in new drop-ins must all trigger rebuild.
        for label, body in (
            ("quoted_hash", '[[ $x == "a #b" ]] && HOOKS+=(resume)\n'),
            ("hooks_wipe", "HOOKS=()\n"),
            ("nested_idx", "HOOKS[${#HOOKS[@]}]=resume\n"),
            ("indexed_files", "FILES[0]=/etc/early.conf\n"),
            ("unterminated_files", "FILES+=(\n"),
            ("source_dropin", "source /etc/extra-initramfs.conf\n"),
            ("dot_source_dropin", ". /etc/extra-initramfs.conf\n"),
            ("modules_wipe", "MODULES=()\n"),
            ("multiline_quote_hook", 'desc="board\n# notes"; HOOKS+=(resume)\n'),
            ("var_modules", 'early=(i2c_hid_of); MODULES+=("${early[@]}")\n'),
            ("mid_dollar_opt_module", "MODULES+=(i2c_${bus}?)\n"),
            ("brace_opt_module", "MODULES+=({foo,bar}?)\n"),
            ("semi_comment_apostrophe", ":;# don't\nx='a # b'; HOOKS+=(resume)\n"),
            ("line_cont_comment_hook", "x=1\\\n# y; HOOKS+=(resume)\n"),
            ("spaced_line_cont_comment", "x=1 \\\n# don't\ny='a # b'; HOOKS+=(resume)\n"),
            ("ansi_c_quote_hook", "x=$'don\\'t'; y='a # b'; HOOKS+=(resume)\n"),
            ("heredoc_quote_hook", "cat <<'EOF' >/dev/null\ndon't\nEOF\nx='a # b'; HOOKS+=(resume)\n"),
            ("multiline_for_firmware", (
                "for firmware in qcom/gen80100_sqe.fw; do\n"
                '  FILES+=("$directory/$firmware$suffix")\n'
                "done\n"
                "for firmware in other.bin\n"
                "do\n"
                '  FILES+=("$directory/$firmware$suffix")\n'
                "done\n"
            )),
        ):
            with self.subTest(qcom_dropin=label):
                extra.write_text(body)
                self.assertIsNone(self.check())
                extra.unlink()
        self.assertIsNotNone(self.check())

        # qcom-firmware.conf tampering: empty list + manual _qcom_fw_found, or second _qcom_fw_files+=.
        qfw = self.conf / "qcom-firmware.conf"
        for qlabel, qbody in (
            ("empty_names_manual_found", '_qcom_fw_names=()\n_qcom_fw_found=/usr/lib/firmware/qcom/panel.bin\nFILES+=("$_qcom_fw_found")\n'),
            ("second_fw_files_append", "_qcom_fw_files=()\n_qcom_fw_files+=(/usr/lib/firmware/qcom/panel.bin)\n"),
        ):
            with self.subTest(qcom_fw=qlabel):
                qfw.write_text(qbody)
                self.assertIsNone(self.check())
                qfw.unlink()
        self.assertIsNotNone(self.check())

        # The installer's own zz-omarchy-kernel-modules.conf filter must still allow reuse.
        flt = self.conf / self.phases_impl.INITRAMFS_MODULES_CONF
        flt.write_text(self.phases_impl._render_installer_module_filter_dropin(["thunderbolt"]))
        self.assertIsNotNone(self.check())
        flt.unlink()

        def refresh_inputs():
            cur = self.phases_impl._qualcomm_initramfs_inputs(self.target)
            (self.state / "prebuilt-uki-qualcomm.inputs").write_text(
                "".join(f"{d}  {r}\n" for r, d in sorted(cur.items()))
            )

        # Hashed /etc/mkinitcpio.conf requesting qcom_q6v5_pas (literal or via $) must reject reuse
        # even when prebuilt-uki-qualcomm.inputs matches the modified mkinitcpio.conf.
        main_conf = self.target / "etc/mkinitcpio.conf"
        for mlabel, mbody in (
            ("literal_qcom_q6v5_pas", "MODULES=(qcom_q6v5_pas)\n"),
            ("var_qcom_q6v5_pas", 'soc=qcom\nMODULES=("${soc}_q6v5_pas")\n'),
        ):
            with self.subTest(main_conf=mlabel):
                main_conf.write_text(mbody)
                refresh_inputs()
                mc_digest = hashlib.sha256(main_conf.read_bytes()).hexdigest()
                (self.state / "prebuilt-uki.dropins").write_text(
                    f"{mc_digest}  mkinitcpio.conf\n{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n"
                )
                self.assertIsNone(self.check())
        main_conf.write_text("MODULES=()\n")
        refresh_inputs()
        (self.state / "prebuilt-uki.dropins").write_text(f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")
        self.assertIsNotNone(self.check())

        # Non-UTF-8 prebuilt-uki-qualcomm.inputs or .compatibles must fail closed instead of crashing.
        saved_inputs = (self.state / "prebuilt-uki-qualcomm.inputs").read_bytes()
        (self.state / "prebuilt-uki-qualcomm.inputs").write_bytes(b"deadbeef  etc/modprobe.d/caf\xe9.conf\n")
        self.assertIsNone(self.check())
        (self.state / "prebuilt-uki-qualcomm.inputs").write_bytes(saved_inputs)
        self.assertIsNotNone(self.check())

        for rec_name, bad_bytes in (
            ("prebuilt-uki-qualcomm.compatibles", b"asus,zenbook\xe9\n"),
            ("prebuilt-uki-qualcomm.modules", b"pinctrl_glymur\nqcom_\xe9camss\n"),
            ("prebuilt-uki-qualcomm.dropins", b"00-omarchy-hooks.conf\nbad\xe9.conf\n"),
            ("prebuilt-uki-qualcomm.files", b"qcom/gen80100_sqe.fw\nqcom/bad\xe9.bin\n"),
        ):
            with self.subTest(bad_qcom_record=rec_name):
                rec_path = self.state / rec_name
                saved = rec_path.read_bytes()
                rec_path.write_bytes(bad_bytes)
                self.assertIsNone(self.check())
                rec_path.write_bytes(saved)
                self.assertIsNotNone(self.check())

        # Non-UTF-8 byte before # in a new drop-in must fail closed instead of dropping the byte.
        extra.write_bytes(b"x\xe9# not a comment; HOOKS+=(resume)\n")
        self.assertIsNone(self.check())
        extra.unlink()
        self.assertIsNotNone(self.check())

        # Non-UTF-8 prebuilt-uki.kernel during optional module check must fail closed without crashing.
        kdir = self.target / "usr/lib/modules/7.3.6-omarchy"
        kdir.mkdir(parents=True, exist_ok=True)
        (kdir / "modules.dep").write_text("")
        (self.state / "prebuilt-uki.kernel").write_bytes(b"linux\xe9\n")
        extra.write_text("MODULES+=(smem?)\n")
        self.assertIsNone(self.check())
        extra.unlink()
        (self.state / "prebuilt-uki.kernel").unlink()
        self.assertIsNotNone(self.check())

        # Empty manifest on a splash image must fail closed.
        (self.state / "prebuilt-uki.dropins").write_text("")
        self.assertIsNone(self.check())
        (self.state / "prebuilt-uki.dropins").write_text(f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")
        self.assertIsNotNone(self.check())

        # On a legacy image (no prebuilt-uki.splash), a present but corrupt dropins
        # manifest must also fail closed rather than silently bypassing baseline verification.
        (self.state / "prebuilt-uki.splash").unlink()
        (self.state / "prebuilt-uki.dropins").write_bytes(b"deadbeef\xe9  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")
        self.assertIsNone(self.check())
        (self.state / "prebuilt-uki.splash").write_text("\n")
        (self.state / "prebuilt-uki.dropins").write_text(f"{digest}  mkinitcpio.conf.d/00-omarchy-hooks.conf\n")
        self.assertIsNotNone(self.check())

        # In-place edit to a recorded baseline drop-in must trigger rebuild.
        base.write_text("HOOKS=(base udev omarchy-splash encrypt resume)\n")
        self.assertIsNone(self.check())

    def test_hashed_qcom_firmware_conf_and_finalize_limine_boot_staging(self):
        import hashlib
        import types
        from unittest.mock import patch
        from test_prebuilt_uki_keymap import _TEST_SPLASH_LAYOUTS_SCRIPT, _make_splash_test_uki
        from orchestrator.uki_cmdline import read_cmdline
        from orchestrator.uki_initrd_append import _parse_trailing_initrd

        # Prepare a real unsigned PE32+ splash UKI and splash baseline state.
        splash_uki = _make_splash_test_uki()
        uki_path = self.state / "prebuilt-uki-qualcomm.efi"
        uki_path.write_bytes(splash_uki)
        (self.state / "prebuilt-uki.efi").write_bytes(splash_uki)
        (self.state / "prebuilt-uki.splash").write_text("\n")
        (self.state / "prebuilt-uki.kernel").write_text("linux-omarchy\n")
        (self.state / "prebuilt-uki.kver").write_text("7.3.6-omarchy\n")
        kdir = self.target / "usr/lib/modules/7.3.6-omarchy"
        kdir.mkdir(parents=True, exist_ok=True)
        (kdir / "pkgbase").write_text("linux-omarchy\n")
        layouts = self.target / "usr/share/omarchy/default/splash/layouts"
        layouts.parent.mkdir(parents=True, exist_ok=True)
        layouts.write_text(_TEST_SPLASH_LAYOUTS_SCRIPT)
        layouts.chmod(0o755)
        (self.target / "etc/vconsole.conf").write_text("KEYMAP=us\nXKBLAYOUT=us\n")
        for rel, content in {
            "usr/bin/limine-update": "",
            "etc/default/limine": 'ESP_PATH="/boot"\nCUSTOM_UKI_NAME="omarchy"\nKERNEL_CMDLINE[default]+="root=UUID=test-uuid rw"\n',
            "etc/snapper/configs/root": "",
            "boot/limine.conf": "/+Omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.keymap": "\n",
        }.items():
            (self.target / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.target / rel).write_text(content)

        # Ship a hashed qcom-firmware.conf whose loop resolves a blob extracted later on target.
        fw_arc = "usr/lib/firmware/qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn"
        fw_blob = b"QUALCOMM-EARLY-DRM-FIRMWARE-BLOB"
        fw_path = self.target / fw_arc
        fw_path.parent.mkdir(parents=True, exist_ok=True)
        fw_path.write_bytes(fw_blob)
        qcom_fw_conf = self.conf / "qcom-firmware.conf"
        qcom_fw_conf.write_text(
            "# Generated by qcom-firmware-extract for early DRM firmware loading.\n"
            f"_qcom_fw_files=(/{fw_arc})\n"
            "_qcom_fw_names=(qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcdxkmsucpurwa.mbn)\n"
            "_qcom_fw_suffixes=('' .zst .xz)\n"
            "_qcom_fw_dirs=(/usr/lib/firmware/updates /usr/lib/firmware)\n"
            'for _qcom_fw_i in "${!_qcom_fw_files[@]}"; do\n'
            "  _qcom_fw_found=${_qcom_fw_files[_qcom_fw_i]}\n"
            "  if [[ ! -f $_qcom_fw_found ]]; then\n"
            "    _qcom_fw_found=\n"
            '    for _qcom_fw_suffix in "${_qcom_fw_suffixes[@]}"; do\n'
            '      for _qcom_fw_dir in "${_qcom_fw_dirs[@]}"; do\n'
            "        _qcom_fw_file=$_qcom_fw_dir/${_qcom_fw_names[_qcom_fw_i]}$_qcom_fw_suffix\n"
            "        if [[ -z $_qcom_fw_found && -f $_qcom_fw_file ]]; then\n"
            "          _qcom_fw_found=$_qcom_fw_file\n"
            "        fi\n"
            "      done\n"
            "    done\n"
            "  fi\n"
            "  if [[ -n $_qcom_fw_found ]]; then\n"
            '    FILES+=("$_qcom_fw_found")\n'
            "  fi\n"
            "done\n"
            "unset _qcom_fw_files _qcom_fw_names _qcom_fw_suffixes _qcom_fw_dirs "
            "_qcom_fw_i _qcom_fw_found _qcom_fw_suffix _qcom_fw_dir _qcom_fw_file\n"
        )
        fw_digest = hashlib.sha256(qcom_fw_conf.read_bytes()).hexdigest()
        (self.state / "prebuilt-uki.dropins").write_text(f"{fw_digest}  mkinitcpio.conf.d/qcom-firmware.conf\n")

        # Hashed qcom-firmware.conf must still resolve firmware and return payload when it fits.
        plan = self.check_plan()
        self.assertIsNotNone(plan)
        self.assertEqual(plan[0], uki_path)
        self.assertEqual(plan[1], [(fw_arc, fw_blob)])

        # Over-ceiling firmware with hashed qcom-firmware.conf must still fall back to rebuild.
        with patch.object(self.phases_impl, "_QUALCOMM_MAX_UKI_BYTES", len(splash_uki)):
            self.assertIsNone(self.check_plan())

        # Unrecognized hashed qcom-firmware.conf must still fail closed.
        saved_conf = qcom_fw_conf.read_text()
        qcom_fw_conf.write_text("FILES+=(/usr/lib/firmware/evil.bin)\n")
        bad_digest = hashlib.sha256(qcom_fw_conf.read_bytes()).hexdigest()
        (self.state / "prebuilt-uki.dropins").write_text(f"{bad_digest}  mkinitcpio.conf.d/qcom-firmware.conf\n")
        self.assertIsNone(self.check_plan())
        qcom_fw_conf.write_text(saved_conf)
        (self.state / "prebuilt-uki.dropins").write_text(f"{fw_digest}  mkinitcpio.conf.d/qcom-firmware.conf\n")

        # End-to-end finalize_limine_boot must stage, append firmware, embed cmdline, and publish UKI.
        calls: list[list[str]] = []
        real_run = self.phases_impl.subprocess.run

        def fake_run(cmd, **kw):
            calls.append(list(cmd))
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, **kw)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx = types.SimpleNamespace(target=self.target, user_configuration={"kernels": ["linux-omarchy"]})
        orig_qcom = self.phases_impl._qualcomm_prebuilt_uki
        with patch.object(self.phases_impl.subprocess, "run", fake_run), \
             patch.object(self.phases_impl, "arch", types.SimpleNamespace(has_uefi=lambda: True)), \
             patch.object(self.phases_impl, "info", lambda *_: None), \
             patch.object(self.phases_impl, "_is_apple_t2_hardware", lambda: False), \
             patch.object(self.phases_impl, "hw_platform", lambda: "aarch64-qualcomm"), \
             patch.object(
                 self.phases_impl,
                 "_qualcomm_prebuilt_uki",
                 lambda target, plat: orig_qcom(target, plat, dt_compatible_path=self.compat, live_chids={ZENBOOK_CHID}),
             ):
            self.phases_impl.finalize_limine_boot(ctx)

        self.assertTrue(any("--add-uki" in c for c in calls))
        self.assertFalse(any("limine-mkinitcpio" in c for c in calls))
        deployed = self.target / "boot/EFI/Linux/omarchy_linux-omarchy.efi"
        self.assertTrue(deployed.is_file())
        deployed_bytes = deployed.read_bytes()
        self.assertIn(fw_arc.encode("ascii"), deployed_bytes)
        self.assertIn(fw_blob, deployed_bytes)
        self.assertIsNotNone(_parse_trailing_initrd(deployed_bytes[:65536], len(deployed_bytes)))
        self.assertIn("root=UUID=test-uuid rw", read_cmdline(deployed) or "")


if __name__ == "__main__":
    unittest.main()
