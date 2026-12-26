"""Unit tests for the live system's initramfs hook, Try layer build, dedup, and ISO gates."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HOOK = ROOT / "configs/airootfs/etc/initcpio/hooks/omarchy_try"
TRY_LAYER = ROOT / "builder/build-try-layer.sh"
BUILD_ISO = ROOT / "builder/build-iso.sh"
DEDUP = ROOT / "builder/dedup-airootfs.sh"
SHIM = ROOT / "builder/mksquashfs-shim/mksquashfs"


class OmarchyTryHookTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.bin = self.dir / "bin"
        self.bin.mkdir()
        self.log = self.dir / "calls.log"
        self.env = {
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "LOG": str(self.log),
        }

    def stub(self, name, body):
        path = self.bin / name
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)

    def run_hook_fn(self, script):
        return subprocess.run(
            ["sh", "-c", f'. "{HOOK}"\n{script}'],
            env=self.env,
            capture_output=True,
            text=True,
        )

    def test_boot_failed_quits_plymouth_before_shell(self):
        self.stub("plymouth", 'echo "plymouth $*" >>"$LOG"; exit 0')
        self.stub("reboot", 'echo "reboot $*" >>"$LOG"; exit 0')
        res = self.run_hook_fn(
            'err() { echo "err $*" >>"$LOG"; }\n'
            'launch_interactive_shell() { echo "shell" >>"$LOG"; }\n'
            'boot_failed "boom"'
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        calls = self.log.read_text().splitlines()
        self.assertEqual(
            calls,
            [
                "plymouth --ping",
                "plymouth --wait quit",
                "err Omarchy: boom. Nothing has been installed; the machine restarts when you leave this shell.",
                "shell",
                "reboot -f",
            ],
        )

    def test_boot_failed_skips_plymouth_quit_when_not_running(self):
        self.stub("plymouth", 'echo "plymouth $*" >>"$LOG"; [ "$1" = "--ping" ] && exit 1; exit 0')
        self.stub("reboot", 'echo "reboot $*" >>"$LOG"; exit 0')
        res = self.run_hook_fn(
            'err() { echo "err $*" >>"$LOG"; }\n'
            'launch_interactive_shell() { echo "shell" >>"$LOG"; }\n'
            'boot_failed "boom"'
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        calls = self.log.read_text().splitlines()
        self.assertNotIn("plymouth --wait quit", calls)
        self.assertIn("shell", calls)

    def test_mount_image_falls_back_when_threads_multi_refused(self):
        self.stub("mkdir", 'echo "mkdir $*" >>"$LOG"; exit 0')
        self.stub(
            "mount",
            'echo "mount $*" >>"$LOG"\n'
            'case "$*" in *threads=multi*) exit 32 ;; esac\n'
            'exit 0',
        )
        self.stub("losetup", 'echo "losetup $*" >>"$LOG"; echo /dev/loop9')
        res = self.run_hook_fn('mount_image /medium/omarchy-root.sfs')
        self.assertEqual(res.returncode, 0, res.stderr)
        calls = self.log.read_text().splitlines()
        self.assertEqual(
            calls,
            [
                "mkdir -p /run/omarchy-root/sfs /run/omarchy-root/image",
                "mount -t squashfs -o ro,loop,threads=multi /medium/omarchy-root.sfs /run/omarchy-root/sfs",
                "mount -t squashfs -o ro,loop /medium/omarchy-root.sfs /run/omarchy-root/sfs",
                "losetup --find --show --read-only -- /run/omarchy-root/sfs/omarchy-root.img",
                "mount -t btrfs -o ro,subvol=omarchy-root /dev/loop9 /run/omarchy-root/image",
            ],
        )

    def test_mount_image_cleans_up_on_btrfs_failure(self):
        self.stub("mkdir", 'exit 0')
        self.stub(
            "mount",
            'echo "mount $*" >>"$LOG"\n'
            'case "$*" in *-t\\ btrfs*) exit 32 ;; esac\n'
            'exit 0',
        )
        self.stub(
            "losetup",
            'echo "losetup $*" >>"$LOG"\n'
            'case "$1" in -d) exit 0 ;; esac\n'
            'echo /dev/loop9',
        )
        self.stub("umount", 'echo "umount $*" >>"$LOG"; exit 0')
        res = self.run_hook_fn('mount_image /medium/omarchy-root.sfs')
        self.assertNotEqual(res.returncode, 0)
        calls = self.log.read_text().splitlines()
        self.assertIn("losetup -d /dev/loop9", calls)
        self.assertIn("umount /run/omarchy-root/sfs", calls)

    def test_live_overlay_sets_index_off(self):
        self.assertIn("workdir=/run/archiso/cowspace/${cow_directory}/workdir,index=off", HOOK.read_text())


class BuildTryLayerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = TRY_LAYER.read_text()

    def test_enables_bluetooth_and_retires_networkd(self):
        self.assertRegex(self.text, r"greetd\.service\s+systemd-oomd\.service\s+bluetooth\.service")
        self.assertIn("systemd-networkd.service", self.text)
        self.assertIn("systemd-networkd-wait-online.service", self.text)

    def test_disables_drive_automount_in_try(self):
        # Hyprland autostart runs omarchy-drive-automount via uwsm-app with
        # /usr/share/omarchy/bin ahead of /usr/local/bin on PATH.
        self.assertIn("if [[ -x $merged/usr/bin/udiskie ]]; then", self.text)
        m = re.search(
            r'for target in "\$merged/usr/bin/omarchy-drive-automount" "\$merged/usr/share/omarchy/bin/omarchy-drive-automount"; do.*?\ndone',
            self.text,
            re.S,
        )
        self.assertIsNotNone(m, "omarchy-drive-automount is not replaced with a no-op in Try")

        # Execute the replacement loop against both packaged (symlinked) and
        # un-symlinked /usr/share/omarchy/bin layouts.
        with tempfile.TemporaryDirectory() as tmp:
            merged = Path(tmp) / "packaged"
            (merged / "usr/bin").mkdir(parents=True)
            (merged / "usr/share/omarchy/bin").mkdir(parents=True)
            real = merged / "usr/bin/omarchy-drive-automount"
            real.write_text("#!/bin/bash\nexit 42\n")
            real.chmod(0o755)
            # Point the symlink at an existing sentinel so [[ -f $link ]] is
            # true and only && ! -L $target protects it from replacement.
            sentinel = Path(tmp) / "host-automount"
            sentinel.write_text("#!/bin/bash\nexit 99\n")
            link = merged / "usr/share/omarchy/bin/omarchy-drive-automount"
            link.symlink_to(sentinel)

            subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'merged="{merged}"\n{m.group(0)}'],
                check=True,
            )
            self.assertTrue(link.is_symlink())
            self.assertIn("exit 99", sentinel.read_text())
            res = subprocess.run([str(real)], capture_output=True)
            self.assertEqual(res.returncode, 0)

            local = Path(tmp) / "local-source"
            (local / "usr/share/omarchy/bin").mkdir(parents=True)
            local_bin = local / "usr/share/omarchy/bin/omarchy-drive-automount"
            local_bin.write_text("#!/bin/bash\nexit 42\n")
            local_bin.chmod(0o755)

            subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'merged="{local}"\n{m.group(0)}'],
                check=True,
            )
            res = subprocess.run([str(local_bin)], capture_output=True)
            self.assertEqual(res.returncode, 0)

    def test_masks_disk_and_hibernate_units(self):
        for unit in (
            "systemd-hibernate-clear.service",
            "lvm2-monitor.service",
            "lvm2-lvmpolld.socket",
            "systemd-boot-random-seed.service",
            "snapper-timeline.timer",
            "limine-snapper-sync.service",
        ):
            self.assertIn(unit, self.text, f"{unit} should be masked in Try")

    def test_the_live_systems_network_state_does_not_reach_try(self):
        # A soft reboot keeps /run; timesyncd read the live system's stale
        # networkd state and never synchronized.
        m = re.search(r"/etc/tmpfiles.d/omarchy-try-netif.conf\" <<'EOF'\n(.*?)\nEOF", self.text, re.S)
        self.assertIsNotNone(m)
        self.assertEqual(m.group(1).split(), ["R", "/run/systemd/netif"])
        # ... before timesyncd starts, which reads it at start.
        m = re.search(r"/etc/systemd/system/systemd-timesyncd.service.d/10-omarchy-try.conf\" <<'EOF'\n(.*?)\nEOF", self.text, re.S)
        self.assertIsNotNone(m, "timesyncd is not ordered after the removal")
        self.assertIn("After=systemd-tmpfiles-setup.service", m.group(1).splitlines())

    def test_keyring_service_does_not_run_pacman_sy(self):
        m = re.search(
            r"omarchy-try-keyring\.service\" <<'EOF'\n(.*?)\nEOF",
            self.text,
            re.S,
        )
        self.assertIsNotNone(m)
        unit = m.group(1)
        self.assertIn("pacman-key --init && pacman-key --populate", unit)
        self.assertNotIn("pacman -Sy", unit)

    def test_isolates_build_host_hardware_during_user_provisioning(self):
        for stub in ("omarchy-hw-vm", "omarchy-hw-asus-rog", "omarchy-hw-match", "omarchy-hw-pci"):
            self.assertIn(stub, self.text)
        self.assertIn('for target in "$merged/usr/bin/$cmd" "$merged/usr/share/omarchy/bin/$cmd"; do', self.text)
        self.assertIn('[[ -f $target && ! -L $target ]]', self.text)
        self.assertIn("OMARCHY_PCI_DEVICES_PATH=/dev/null", self.text)
        self.assertIn("OMARCHY_NOUVEAU_DRIVER_PATH=/dev/null", self.text)

    def test_guards_nvidia_lua_when_proprietary_driver_absent(self):
        # The running driver, not a layer's config: a card nouveau kept after a
        # failed handover from the installer must not get NVIDIA's variables.
        self.assertIn('io.open("/sys/module/nvidia_drm/initstate", "r")', self.text)
        self.assertIn("no_hardware_cursors = true", self.text)

    def test_driver_layer_stubs_systemctl_on_pass_one_only(self):
        self.assertIn('printf \'#!/bin/sh\\nexit 0\\n\' >"$stubs/systemctl"', self.text)
        self.assertIn('rm -f "$stubs/systemctl"', self.text)

    def test_driver_layer_isolates_overlay_in_private_mount_and_pid_namespaces(self):
        driver_section = self.text.split("driver_layer_populate()", 1)[1].split("driver_pids=()", 1)[0]
        self.assertIn("unshare --mount --propagation private --fork --pid --mount-proc --kill-child", driver_section)
        self.assertIn('trap "exit 143" TERM INT', driver_section)
        self.assertNotIn('umount -R "$root"', driver_section)

    def test_the_bar_does_not_read_trys_sudo_as_a_warning(self):
        # omarchy-sudo-passwordless --active asks sudo for its own __status;
        # the last matching rule needs a password, every other command none.
        self.assertIn(
            "printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\\n%s ALL=(ALL:ALL) PASSWD: /usr/bin/omarchy-sudo-passwordless\\n'",
            self.text,
        )

    def test_idles_as_an_install_does(self):
        # Stay awake was on in every Try session; Omarchy's idle lock turns
        # itself down without the lock screen's PAM file, which Try lacks.
        self.assertNotIn("indicators/stay-awake", self.text)
        self.assertNotRegex(self.text, r"pam\.d/omarchy-lock-password[^\n]*<<")

    def test_arms_no_watchdog_for_a_reboot_from_try(self):
        # Closing it printed "watchdog did not stop!" over the screen.
        m = re.search(r"/etc/systemd/system.conf.d/90-omarchy-try.conf\" <<'EOF'\n(.*?)\nEOF", self.text, re.S)
        self.assertIsNotNone(m)
        self.assertEqual(m.group(1).split(), ["[Manager]", "RebootWatchdogSec=0"])

    def test_runs_the_installs_hardware_setup_from_the_offline_repository(self):
        m = re.search(r"omarchy-try-hardware\.service\" <<'EOF'\n(.*?)\nEOF", self.text, re.S)
        self.assertIsNotNone(m)
        unit = m.group(1).splitlines()
        self.assertIn("BindReadOnlyPaths=/run/omarchy-try/pacman-offline.conf:/etc/pacman.conf", unit)
        # Detection and pacman's ldconfig take seconds: not before the desktop,
        # and not holding multi-user.target up either.
        self.assertNotIn("Before=display-manager.service", unit)
        self.assertIn("Type=exec", unit)
        m = re.search(r"omarchy-try-hardware-user\.service\" <<'EOF'\n(.*?)\nEOF", self.text, re.S)
        self.assertIsNotNone(m)
        self.assertIn("Before=display-manager.service", m.group(1).splitlines())
        self.assertIn("in_try systemctl enable omarchy-try-hardware.service omarchy-try-hardware-user.service", self.text)
        script = (ROOT / "builder/try-layer/omarchy-try-hardware").read_text()
        self.assertIn('omarchy-apply-hardware --install-user "$user"', script)
        for name in ("mkinitcpio", "dkms", "limine-entry-tool", "limine-update", "ukify"):
            self.assertIn(name, self.text.split("for tool in ", 1)[1].split(";", 1)[0])
        # The user manager's reload hook re-executed it under a starting session.
        for hook in ("60-mkinitcpio-remove.hook", "60-limine-mkinitcpio-remove-pre.hook", "80-limine-efi-deploy.hook",
                     "90-limine-mkinitcpio-remove-post.hook", "90-mkinitcpio-install.hook",
                     "30-systemd-daemon-reload-user.hook"):
            self.assertIn(hook, self.text)

    def test_says_once_what_the_session_is(self):
        welcome = (ROOT / "builder/try-layer/omarchy-try-welcome").read_text()
        # The glyph is its own argument; without one, -g takes the title.
        self.assertRegex(welcome, r"omarchy-notification-send -u critical -g \$'\\u[0-9a-f]{4}' \"Try Omarchy!\"")
        self.assertIn('"Install apps, change themes, anything. When you\'re sold, reboot and pick install instead."', welcome)
        self.assertIn("in_try systemctl --global enable omarchy-try-welcome.service", self.text)

    def test_installs_and_links_custom_install_skill_for_agents(self):
        skill = ROOT / "builder/try-layer/skills/custom-install/SKILL.md"
        self.assertTrue(skill.is_file())
        skill_text = skill.read_text()
        for expected in ("Windows", "Linux", "macOS", "GRUB", "systemd-boot", "Limine", "omarchy-iso-install"):
            self.assertIn(expected, skill_text)
        for skill_dir in (".agents/skills", ".claude/skills", ".codex/skills", ".hermes/skills", ".pi/agent/skills", ".gemini/config/skills"):
            self.assertIn(skill_dir, self.text)

    def test_omarchy_try_exposes_live_installer_into_try(self):
        omarchy_try = (ROOT / "configs/airootfs/usr/local/bin/omarchy-try").read_text()
        iso_install = (ROOT / "configs/airootfs/usr/local/bin/omarchy-iso-install").read_text()
        verify = (ROOT / "configs/airootfs/usr/local/bin/omarchy-wait-root-image-verify").read_text()
        readme = (ROOT / "README.md").read_text()
        self.assertIn("/usr/local/lib/omarchy-live/usr", omarchy_try)
        self.assertIn("/usr/local/lib/omarchy-live/bootmnt", omarchy_try)
        self.assertIn("$nextroot/opt/packages", omarchy_try)
        self.assertIn("live-pacman.conf", omarchy_try)
        self.assertIn("omarchy-iso-install", omarchy_try)
        self.assertIn("omarchy-iso-cleanup-disk", omarchy_try)
        self.assertNotIn('mount_at --bind -o ro "$live_usr" "$nextroot/usr/local/lib/omarchy-live/usr" 2>/dev/null || true', omarchy_try)
        self.assertIn("/usr/local/lib/omarchy-live/usr/local/bin", iso_install)
        self.assertIn("/usr/local/lib/omarchy-live/bootmnt", iso_install)
        self.assertIn("/run/omarchy-try/live-pacman.conf", iso_install)
        self.assertIn("sha256sum --check --strict --quiet", verify)
        self.assertIn("direct_verify", verify)
        self.assertIn("custom-install", readme)

    def test_sets_utf8_locale_and_browser_policies(self):
        self.assertIn("LANG=en_US.UTF-8", self.text)
        self.assertIn("browser-policy.sh", self.text)
        self.assertIn("theme-system.sh", self.text)

    def test_greetd_logs_the_user_in(self):
        self.assertIn('in_try omarchy-system-login "$TRY_USER" --autologin', self.text)

    def test_strips_nvim_git_and_symlinks_duplicate_theme_backgrounds(self):
        snippet = re.search(
            r'(rm -rf "\$merged/home/\$TRY_USER"/\.local/share/nvim/lazy/\*/\.git'
            r'.*?try_theme_bgs="\$merged/home/\$TRY_USER/\.local/state/omarchy/current/theme/backgrounds".*?\nfi)',
            self.text,
            re.S,
        )
        self.assertIsNotNone(snippet)
        # Cleanup must run after user provisioning populates the Try home
        # directory and before mksquashfs packs the layer.
        provision_pos = self.text.index("omarchy-provision-user")
        pack_pos = self.text.index("mksquashfs")
        self.assertLess(provision_pos, snippet.start())
        self.assertLess(snippet.end(), pack_pos)

        with tempfile.TemporaryDirectory() as tmp:
            merged = Path(tmp) / "merged"
            lazy = merged / "home/omarchy/.local/share/nvim/lazy"
            for plugin, rel_file, content in (
                ("lazy.nvim", "lua/lazy/init.lua", b"return {}"),
                ("tokyonight.nvim", "colors/tokyonight.lua", b"vim.g.colors_name = 'tokyonight'"),
            ):
                (lazy / plugin / ".git/objects").mkdir(parents=True)
                (lazy / plugin / ".git/HEAD").write_text("ref: refs/heads/main\n")
                (lazy / plugin / ".git/objects/pack").write_bytes(b"pack-data")
                plugin_file = lazy / plugin / rel_file
                plugin_file.parent.mkdir(parents=True, exist_ok=True)
                plugin_file.write_bytes(content)

            unrelated_git = merged / "home/omarchy/.local/share/other/.git/HEAD"
            unrelated_git.parent.mkdir(parents=True)
            unrelated_git.write_text("ref: refs/heads/main\n")

            bgs = merged / "home/omarchy/.local/state/omarchy/current/theme/backgrounds"
            (bgs / "intros").mkdir(parents=True)
            src_bgs = merged / "usr/share/omarchy/themes/tokyo-night/backgrounds"
            (src_bgs / "intros").mkdir(parents=True)
            (src_bgs / "0-liftoff.webp").write_bytes(b"wallpaper-bytes")
            (src_bgs / "intros/0-liftoff.mp4").write_bytes(b"intro-video-bytes")
            (bgs / "0-liftoff.webp").write_bytes(b"wallpaper-bytes")
            (bgs / "intros/0-liftoff.mp4").write_bytes(b"intro-video-bytes")
            (bgs / "custom.webp").write_bytes(b"custom-only")

            subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'merged={merged}\nTRY_USER=omarchy\n{snippet.group(1)}'],
                check=True,
            )

            self.assertFalse((lazy / "lazy.nvim/.git").exists())
            self.assertFalse((lazy / "tokyonight.nvim/.git").exists())
            self.assertEqual((lazy / "lazy.nvim/lua/lazy/init.lua").read_bytes(), b"return {}")
            self.assertEqual(
                (lazy / "tokyonight.nvim/colors/tokyonight.lua").read_bytes(),
                b"vim.g.colors_name = 'tokyonight'",
            )
            self.assertTrue(unrelated_git.is_file())

            self.assertTrue((bgs / "0-liftoff.webp").is_symlink())
            self.assertEqual(
                os.readlink(bgs / "0-liftoff.webp"),
                "/usr/share/omarchy/themes/tokyo-night/backgrounds/0-liftoff.webp",
            )
            self.assertTrue((bgs / "intros/0-liftoff.mp4").is_symlink())
            self.assertEqual(
                os.readlink(bgs / "intros/0-liftoff.mp4"),
                "/usr/share/omarchy/themes/tokyo-night/backgrounds/intros/0-liftoff.mp4",
            )
            self.assertFalse((bgs / "custom.webp").is_symlink())
            self.assertEqual((bgs / "custom.webp").read_bytes(), b"custom-only")

        # Both builder containers install diffutils so cmp is available during the build.
        build_iso = BUILD_ISO.read_text()
        self.assertRegex(build_iso, r"pacman --noconfirm -Su --needed[^\n]*\\\n[^\n]*\\\n[^\n]*\bdiffutils\b")
        self.assertRegex(build_iso, r"pacman --noconfirm -Syu[^\n]*\bdiffutils\b")


class LiveSystemLeavesTheMachineTest(unittest.TestCase):
    # Every boot runs the live installer first, Just try included.
    def test_the_live_rtc_is_local_and_hibernate_state_is_kept(self):
        text = (ROOT / "configs/airootfs/root/customize_airootfs.sh").read_text()
        self.assertIn("printf '0.0 0 0\\n0\\nLOCAL\\n' >/etc/adjtime", text)
        self.assertIn("systemctl mask systemd-hibernate-clear.service", text)
        self.assertIn("ln -sf /dev/null /etc/udev/rules.d/64-md-raid-assembly.rules", text)
        # Before anything that can end the script early.
        self.assertLess(text.index("LOCAL"), text.index("fw=/usr/lib/firmware"))

    def test_live_blacklists_bluetooth_drivers_whose_firmware_is_stripped(self):
        customize = (ROOT / "configs/airootfs/root/customize_airootfs.sh").read_text()
        self.assertIn('"$fw"/intel/ibt-*', customize)
        conf = (ROOT / "configs/airootfs/etc/modprobe.d/blacklist-bluetooth.conf").read_text()
        directives = {
            " ".join(line.split())
            for line in conf.splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }
        self.assertIn("blacklist btusb", directives)
        self.assertIn("blacklist btintel_pcie", directives)


class DedupAndBuildIsoTest(unittest.TestCase):
    def test_dedup_keeps_firmware_dbus_polkit_and_creates_missing_keep_dirs(self):
        text = DEDUP.read_text()
        for rel in ("usr/lib/firmware", "usr/share/fonts", "usr/share/dbus-1", "usr/share/polkit-1"):
            self.assertIn(f'"{rel}"', text)
        # Extract and run the embedded Python dedup logic on synthetic trees.
        py_src = re.search(r"python3 - .*?<<'PY'\n(.*?)\nPY", text, re.S).group(1)
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            live = tmp / "live"
            image = tmp / "image"
            pseudo = tmp / "pseudo"
            # Missing WHITEOUT_TREES dir (usr/lib/firmware absent in live, present in image)
            # must be created and marked opaque so image firmware stays out.
            (image / "usr/lib/firmware/iwlwifi").mkdir(parents=True)
            (image / "usr/lib/firmware/iwlwifi/test.ucode").write_bytes(b"fw")
            # Present WHITEOUT_TREES dir (usr/share/fonts): identical kept files are
            # deduplicated, pruned image-only dirs/files get overlayfs whiteouts,
            # live-only files stay, and directory mtime is preserved for fc-cache.
            (image / "usr/share/fonts/noto").mkdir(parents=True)
            (image / "usr/share/fonts/noto/NotoSans.ttf").write_bytes(b"noto")
            (image / "usr/share/fonts/TTF").mkdir(parents=True)
            (image / "usr/share/fonts/TTF/JetBrainsMono.ttf").write_bytes(b"jb")
            (image / "usr/share/fonts/TTF/Pruned Font.ttf").write_bytes(b"pruned")
            (live / "usr/share/fonts/TTF").mkdir(parents=True)
            (live / "usr/share/fonts/TTF/JetBrainsMono.ttf").write_bytes(b"jb")
            (live / "usr/share/fonts/TTF/LiveOnly.ttf").write_bytes(b"live-only")
            font_epoch = 1700000000
            os.utime(live / "usr/share/fonts", (font_epoch, font_epoch))
            os.utime(live / "usr/share/fonts/TTF", (font_epoch, font_epoch))
            (live / "etc").mkdir(parents=True)
            # Identical file outside KEEP -> must be deduplicated!
            (live / "usr/bin").mkdir(parents=True)
            (image / "usr/bin").mkdir(parents=True)
            (live / "usr/bin/same").write_bytes(b"hello")
            (image / "usr/bin/same").write_bytes(b"hello")
            (live / "usr/bin/diff").write_bytes(b"live-version")
            (image / "usr/bin/diff").write_bytes(b"image-version")

            subprocess.run(
                ["python3", "-c", py_src, str(live), str(image), str(pseudo)],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertFalse((live / "usr/bin/same").exists())
            self.assertTrue((live / "usr/bin/diff").exists())
            self.assertTrue((live / "usr/lib/firmware").is_dir())
            pseudo_lines = pseudo.read_text().splitlines()
            self.assertFalse((live / "usr/share/fonts/TTF/JetBrainsMono.ttf").exists())
            self.assertTrue((live / "usr/share/fonts/TTF/LiveOnly.ttf").is_file())
            self.assertEqual(int((live / "usr/share/fonts/TTF").stat().st_mtime), font_epoch)
            self.assertIn("/usr/lib/firmware x trusted.overlay.opaque=y", pseudo_lines)
            self.assertNotIn("/usr/share/fonts x trusted.overlay.opaque=y", pseudo_lines)
            self.assertIn("/usr/share/fonts/noto c 0000 0 0 0 0", pseudo_lines)
            self.assertIn('"/usr/share/fonts/TTF/Pruned Font.ttf" c 0000 0 0 0 0', pseudo_lines)
            self.assertIn("/etc x trusted.overlay.opaque=y", pseudo_lines)
            self.assertTrue((live / "etc/omarchy-iso-live-over-image").is_file())

            # When present, usr/lib/firmware also deduplicates kept files and whiteouts pruned dirs.
            (live / "usr/lib/firmware/amdgpu").mkdir(parents=True)
            (image / "usr/lib/firmware/amdgpu").mkdir(parents=True)
            (live / "usr/lib/firmware/amdgpu/gc.bin.zst").write_bytes(b"amd")
            (image / "usr/lib/firmware/amdgpu/gc.bin.zst").write_bytes(b"amd")
            subprocess.run(
                ["python3", "-c", py_src, str(live), str(image), str(pseudo)],
                capture_output=True,
                text=True,
                check=True,
            )
            pseudo_lines = pseudo.read_text().splitlines()
            self.assertFalse((live / "usr/lib/firmware/amdgpu/gc.bin.zst").exists())
            self.assertNotIn("/usr/lib/firmware x trusted.overlay.opaque=y", pseudo_lines)
            self.assertIn("/usr/lib/firmware/iwlwifi c 0000 0 0 0 0", pseudo_lines)

    def test_customize_airootfs_clamps_font_dir_mtimes_before_fc_cache(self):
        text = (ROOT / "configs/airootfs/root/customize_airootfs.sh").read_text()
        self.assertIn('font_epoch=${SOURCE_DATE_EPOCH:-$(date +%s)}', text)
        self.assertIn('find /usr/share/fonts -type d -exec touch -m -d "@$font_epoch" {} +', text)
        self.assertIn("fc-cache -s -f", text)
        self.assertNotIn("fc-cache -f >/dev/null 2>&1 || true", text)
        self.assertIn('/var/cache/fontconfig/*.cache-*', text)
        # Clamp must run after trimming noto-cjk and before fc-cache.
        font_clamp = text.index('find /usr/share/fonts -type d -exec touch -m -d "@$font_epoch" {} +')
        self.assertLess(text.index("NotoSansCJK-Regular.ttc -delete"), font_clamp)
        self.assertLess(font_clamp, text.index("fc-cache -s -f"))

    def test_dedup_creates_missing_loop_node_before_attaching(self):
        text = DEDUP.read_text()
        self.assertNotIn("-o ro,loop", text)
        self.assertNotIn("losetup --find --show", text)
        fn = re.search(r"attach_ro_loop\(\) \{.*?\n\}", text, re.S).group(0)
        minor = next(n for n in range(99, 10000) if not Path(f"/dev/loop{n}").exists())
        dev = f"/dev/loop{minor}"
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            stub_bin = tmp / "bin"
            stub_bin.mkdir()
            log = tmp / "calls.log"
            (stub_bin / "losetup").write_text(
                '#!/bin/sh\n'
                'echo "losetup $*" >>"$LOG"\n'
                f'if [ "$1" = "--find" ]; then echo "{dev} (lost)"; exit 0; fi\n'
                'exit "${LOSETUP_ATTACH_RC:-0}"\n'
            )
            (stub_bin / "mknod").write_text('#!/bin/sh\necho "mknod $*" >>"$LOG"\n')
            for name in ("losetup", "mknod"):
                (stub_bin / name).chmod(0o755)
            env = {"PATH": f"{stub_bin}:/usr/bin:/bin", "LOG": str(log)}
            res = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'{fn}\ndev=$(attach_ro_loop /tmp/backing.img)\nprintf "%s\\n" "$dev"'],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(res.stdout.strip(), dev)
            calls = log.read_text().splitlines()
            self.assertIn(f"mknod {dev} b 7 {minor}", calls)
            self.assertIn(f"losetup --read-only {dev} /tmp/backing.img", calls)

            # Command substitution drops errexit in Bash: a failed attach must
            # still fail attach_ro_loop without printing a device path.
            fail_res = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'{fn}\ndev=$(attach_ro_loop /tmp/backing.img)\nprintf "%s\\n" "$dev"'],
                env={**env, "LOSETUP_ATTACH_RC": "1"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(fail_res.returncode, 0)
            self.assertEqual(fail_res.stdout.strip(), "")

    def test_mksquashfs_shim_cleans_up_pseudo_file(self):
        shim_text = SHIM.read_text()
        self.assertIn('trap \'rm -f "$pseudo"\' EXIT', shim_text)
        self.assertNotIn('exec /usr/bin/mksquashfs "$@" -pf "$pseudo"', shim_text)

    def test_oem_iso_skips_try_layer(self):
        # Without the layer the installer never asks Install or Try.
        text = BUILD_ISO.read_text()
        self.assertIn('[[ ${OMARCHY_OEM_INSTALL:-} != "1" ]] && try_layer=', text)

    def test_iso_size_gate_checks_only_newly_built_isos_after_chown(self):
        text = BUILD_ISO.read_text()
        self.assertIn('iso_staging=$(mktemp -d /out/.omarchy-iso-out.XXXXXX)', text)
        self.assertIn('for iso in "${built_isos[@]}"; do', text)
        self.assertNotIn("for iso in /out/*.iso; do", text)
        self.assertLess(text.index('chown -R "$HOST_UID:$HOST_GID" /out/'), text.index("iso_fail_bytes="))

    def test_customize_airootfs_keeps_adreno_gpu_firmware_and_drops_qcom_dsp(self):
        script = (ROOT / "configs/airootfs/root/customize_airootfs.sh").read_text()
        m = re.search(r"if \[\[ -d \$fw/qcom \]\]; then.*?\n  fi", script, re.S)
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory() as tmp:
            fw = Path(tmp) / "firmware"
            qcom = fw / "qcom"
            (qcom / "glymur").mkdir(parents=True)
            (qcom / "gen80100_sqe.fw.zst").write_bytes(b"sqe")
            (qcom / "gen80100_gmu.bin.zst").write_bytes(b"gmu")
            (qcom / "gen70500_sqe.fw").write_bytes(b"sqe7")
            (qcom / "a740_sqe.fw").write_bytes(b"a740")
            (qcom / "glymur" / "adsp.mbn").write_bytes(b"adsp")
            (qcom / "venus-6.0").mkdir()
            (qcom / "venus-6.0" / "vpu.mbn").write_bytes(b"vpu")
            zenbook = qcom / "x1p42100" / "ASUSTeK" / "zenbook-14-ux3480qa"
            zenbook.mkdir(parents=True)
            (zenbook / "qcdxkmsucpurwa.mbn.xz").write_bytes(b"zap")
            (zenbook / "qcadsp8380.mbn.xz").write_bytes(b"adsp")
            (zenbook / "qcvss8380.mbn.xz").write_bytes(b"vpu")
            (qcom / "x1p42100" / "gen71500_zap.mbn.zst").write_bytes(b"genzap")
            (zenbook / "board_custom_zap.mbn").write_bytes(b"customzap")
            manifest = Path(tmp) / "qcom-live-zap.list"
            manifest.write_text("qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/board_custom_zap.mbn\n")
            res = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'fw="{fw}"\nOMARCHY_QCOM_ZAP_MANIFEST="{manifest}"\n{m.group(0)}'],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(res.returncode, 0)
            self.assertTrue((qcom / "gen80100_sqe.fw.zst").is_file())
            self.assertTrue((qcom / "gen80100_gmu.bin.zst").is_file())
            self.assertTrue((qcom / "gen70500_sqe.fw").is_file())
            self.assertTrue((qcom / "a740_sqe.fw").is_file())
            self.assertTrue((zenbook / "qcdxkmsucpurwa.mbn.xz").is_file())
            self.assertTrue((qcom / "x1p42100" / "gen71500_zap.mbn.zst").is_file())
            self.assertTrue((zenbook / "board_custom_zap.mbn").is_file())
            self.assertFalse((zenbook / "qcadsp8380.mbn.xz").exists())
            self.assertFalse((zenbook / "qcvss8380.mbn.xz").exists())
            self.assertFalse((qcom / "glymur").exists())
            self.assertFalse((qcom / "venus-6.0").exists())


if __name__ == "__main__":
    unittest.main()
