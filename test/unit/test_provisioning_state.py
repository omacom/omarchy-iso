"""Unit tests for deferred-provisioning install support in the orchestrator.

Covers the InstallContext deferred-provisioning plumbing (marker file, credential-less input,
throwaway LUKS passphrase injection) and the stage_provisioning_state /
create_factory_snapshot / configure_login phases against a temp target with
subprocess mocked out.
"""

import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from subprocess import CompletedProcess
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "configs/airootfs/usr/share/omarchy-iso"))

sys.modules.setdefault(
    "orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter")
)

from orchestrator import phases_impl  # noqa: E402
from orchestrator.context import InstallContext  # noqa: E402


class ContextDeferProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.state_dir = self.dir / "state"

        self.env = {
            "OMARCHY_INSTALL_CONFIG": str(self.dir / "user_configuration.json"),
            "OMARCHY_INSTALL_CREDS": str(self.dir / "user_credentials.json"),
            "OMARCHY_INSTALL_STATE_DIR": str(self.state_dir),
        }

    def write_config(self, config):
        (self.dir / "user_configuration.json").write_text(json.dumps(config))

    def write_creds(self, creds):
        (self.dir / "user_credentials.json").write_text(json.dumps(creds))

    def from_env(self, **extra_env):
        env = {**self.env, **extra_env}
        with mock.patch.dict(os.environ, env, clear=False):
            for key in ("OMARCHY_INSTALL_DEFER_PROVISIONING_FILE", "OMARCHY_INSTALL_OEM_DIR"):
                if key not in env:
                    os.environ.pop(key, None)
            return InstallContext.from_env()

    def base_config(self, defer_provisioning=None, disk_encryption=None):
        config = {
            "disk_config": {"config_type": "default_layout"},
            "omarchy_install": {"mode": "full_disk", "target_mount": "/mnt"},
        }
        if defer_provisioning is not None:
            config["omarchy_install"]["defer_provisioning"] = defer_provisioning
        if disk_encryption is not None:
            config["disk_config"]["disk_encryption"] = disk_encryption
        return config

    def test_defer_provisioning_flag_from_config(self):
        self.write_config(self.base_config(defer_provisioning=True))
        ctx = self.from_env()
        self.assertTrue(ctx.defer_provisioning)
        self.assertEqual(ctx.user_credentials, {"users": []})
        self.assertEqual(ctx.username, "")

    def test_marker_file_arms_deferred_provisioning_without_credentials(self):
        self.write_config(self.base_config())
        marker = self.dir / "defer_provisioning"
        marker.touch()
        ctx = self.from_env(OMARCHY_INSTALL_DEFER_PROVISIONING_FILE=str(marker))
        self.assertTrue(ctx.defer_provisioning)
        self.assertTrue(ctx.omarchy_install["defer_provisioning"])

    def test_absent_marker_file_is_not_deferred_provisioning(self):
        self.write_config(self.base_config())
        self.write_creds({"users": [{"username": "jeff"}]})
        ctx = self.from_env(OMARCHY_INSTALL_DEFER_PROVISIONING_FILE=str(self.dir / "missing-defer_provisioning"))
        self.assertFalse(ctx.defer_provisioning)
        self.assertEqual(ctx.username, "jeff")

    def test_an_oem_bundle_is_taken_only_by_an_install_for_another_owner(self):
        # Its branding and agreement are for the owner first boot sets up; an
        # install that creates its user has nobody to show them to.
        oem = self.dir / "oem"
        oem.mkdir()
        self.write_config(self.base_config(defer_provisioning=True))
        self.assertEqual(self.from_env(OMARCHY_INSTALL_OEM_DIR=str(oem)).oem_dir, oem)
        self.assertIsNone(self.from_env(OMARCHY_INSTALL_OEM_DIR=str(self.dir / "no-bundle")).oem_dir)

        self.write_config(self.base_config())
        self.write_creds({"users": [{"username": "jeff"}]})
        self.assertIsNone(self.from_env(OMARCHY_INSTALL_OEM_DIR=str(oem)).oem_dir)

    def test_unencrypted_install_is_opt_in_and_never_deferred(self):
        self.write_creds({"users": [{"username": "jeff"}]})
        self.write_config(self.base_config())
        self.assertTrue(self.from_env().encrypt)

        config = self.base_config()
        config["omarchy_install"]["encrypt"] = False
        self.write_config(config)
        self.assertFalse(self.from_env().encrypt)

        config["disk_config"]["disk_encryption"] = {"encryption_type": "luks", "partitions": ["x"]}
        self.write_config(config)
        with self.assertRaisesRegex(RuntimeError, "asks for LUKS"):
            self.from_env()

        config = self.base_config(defer_provisioning=True)
        config["omarchy_install"]["encrypt"] = False
        self.write_config(config)
        with self.assertRaisesRegex(RuntimeError, "always encrypted"):
            self.from_env()

    def test_missing_credentials_without_defer_provisioning_raises(self):
        self.write_config(self.base_config())
        with self.assertRaisesRegex(RuntimeError, "credentials file missing"):
            self.from_env()

    def test_deferred_provisioning_generates_throwaway_luks_passphrase(self):
        self.write_config(self.base_config(defer_provisioning=True, disk_encryption={
            "encryption_type": "luks", "partitions": ["x"],
        }))
        ctx = self.from_env()

        password = ctx.user_configuration["disk_config"]["disk_encryption"]["encryption_password"]
        self.assertTrue(password)
        self.assertEqual(ctx.user_credentials["encryption_password"], password)

        # archinstall reads both files from disk; the injected passphrase must
        # be present in each.
        arch_config = json.loads(ctx.arch_config_path.read_text())
        self.assertEqual(
            arch_config["disk_config"]["disk_encryption"]["encryption_password"], password
        )
        synthesized = json.loads(ctx.creds_path.read_text())
        self.assertEqual(synthesized["encryption_password"], password)

    def test_deferred_provisioning_reuses_rig_supplied_passphrase(self):
        self.write_config(self.base_config(defer_provisioning=True, disk_encryption={
            "encryption_type": "luks", "partitions": ["x"],
        }))
        self.write_creds({"users": [], "encryption_password": "rig-secret"})
        ctx = self.from_env()
        self.assertEqual(
            ctx.user_configuration["disk_config"]["disk_encryption"]["encryption_password"],
            "rig-secret",
        )

    def test_deferred_provisioning_discards_account_material(self):
        # A rig credentials file must not smuggle in users or a root password.
        self.write_config(self.base_config(defer_provisioning=True))
        self.write_creds({
            "users": [{"username": "backdoor", "enc_password": "x", "sudo": True}],
            "root_enc_password": "x",
            "encryption_password": "rig-secret",
        })
        ctx = self.from_env()
        self.assertEqual(ctx.user_credentials["users"], [])
        self.assertNotIn("root_enc_password", ctx.user_credentials)
        self.assertEqual(ctx.user_credentials["encryption_password"], "rig-secret")
        synthesized = json.loads(ctx.creds_path.read_text())
        self.assertEqual(synthesized["users"], [])
        self.assertNotIn("root_enc_password", synthesized)

    def test_defer_provisioning_strips_account_fields(self):
        config = self.base_config(defer_provisioning=True)
        config["!users"] = [{"username": "rig"}]
        config["!root-password"] = "hunter2"
        config["root_enc_password"] = "x"
        config["auth_config"] = {"users": [{"username": "rig"}], "root_enc_password": "x"}
        self.write_config(config)
        ctx = self.from_env()

        arch_config = json.loads(ctx.arch_config_path.read_text())
        for key in ("!users", "!root-password", "root_enc_password", "users"):
            self.assertNotIn(key, arch_config)
        self.assertEqual(arch_config["auth_config"], {})

    def test_persistent_device_alias_is_canonicalized_only_for_archinstall(self):
        target = self.dir / "vda"
        target.touch()
        alias = self.dir / "by-id" / "virtio-omarchy-lab"
        alias.parent.mkdir()
        alias.symlink_to(target)
        config = self.base_config()
        config["disk_config"]["device_modifications"] = [{"device": str(alias), "wipe": True}]
        self.write_config(config)
        self.write_creds({"users": [{"username": "jeff"}]})

        with mock.patch.object(Path, "is_block_device", return_value=True):
            ctx = self.from_env()

        # Cleanup/support retains the stable identity from cidata.
        self.assertEqual(
            ctx.user_configuration["disk_config"]["device_modifications"][0]["device"],
            str(alias),
        )
        # Archinstall receives the canonical key used by its BlockDevice map.
        arch_config = json.loads(ctx.arch_config_path.read_text())
        self.assertEqual(
            arch_config["disk_config"]["device_modifications"][0]["device"],
            str(target.resolve()),
        )

    def test_missing_install_device_fails_before_archinstall(self):
        config = self.base_config()
        missing = self.dir / "by-id" / "missing"
        config["disk_config"]["device_modifications"] = [{"device": str(missing), "wipe": True}]
        self.write_config(config)
        self.write_creds({"users": [{"username": "jeff"}]})

        with self.assertRaisesRegex(RuntimeError, "install device does not exist"):
            self.from_env()

    def test_non_block_install_device_fails_before_archinstall(self):
        regular_file = self.dir / "not-a-disk"
        regular_file.touch()
        config = self.base_config()
        config["disk_config"]["device_modifications"] = [{"device": str(regular_file), "wipe": True}]
        self.write_config(config)
        self.write_creds({"users": [{"username": "jeff"}]})

        with self.assertRaisesRegex(RuntimeError, "install device is not a block device"):
            self.from_env()


def make_ctx(target, **overrides):
    defaults = dict(
        target=target,
        defer_provisioning=True,
        username="",
        omarchy_install={"mode": "full_disk", "defer_provisioning": True, "storage": {}},
        user_configuration={"disk_config": {"disk_encryption": {
            "encryption_type": "luks",
            "encryption_password": "throwaway-secret",
        }}},
        user_credentials={"users": []},
        state_dir=target / "state",
        authorized_keys_path=None,
        tailscale_authkey_path=None,
        oem_dir=None,
        is_protected=False,
        state={"boot_loader": "limine"},
    )
    defaults.update(overrides)
    return types.SimpleNamespace(**defaults)


class StageProvisioningStateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "mnt"
        self.target.mkdir()

        info_patch = mock.patch.object(phases_impl, "info")
        info_patch.start()
        self.addCleanup(info_patch.stop)

        # The live ISO's /opt/packages: empty unless a test bundles Node.
        self.packages = Path(self.tmp.name) / "opt-packages"
        self.packages.mkdir()
        node_patch = mock.patch.object(phases_impl, "NODE_PACKAGES_DIR", self.packages)
        node_patch.start()
        self.addCleanup(node_patch.stop)

    def bundle_node(self):
        (self.packages / "node-v24.0.0-linux-x64.tar.gz").write_bytes(b"node")

    def install_runtime_provisioning_support(self):
        service = self.target / "usr/share/omarchy/install/provisioning/omarchy-provision-owner.service"
        service.parent.mkdir(parents=True, exist_ok=True)
        service.write_text("[Unit]\n")
        setup_bin = self.target / "usr/bin/omarchy-provision-owner"
        setup_bin.parent.mkdir(parents=True, exist_ok=True)
        setup_bin.write_text("#!/bin/bash\n")

    def provisioning_dir(self):
        return self.target / "var/lib/omarchy/provisioning"

    def test_normal_install_arms_nothing(self):
        ctx = make_ctx(self.target, defer_provisioning=False)
        phases_impl.stage_provisioning_state(ctx)

        self.assertEqual(list(self.provisioning_dir().iterdir()), [])
        self.assertFalse((self.provisioning_dir() / "pending").exists())
        self.assertFalse((self.target / "etc/systemd/system/omarchy-provision-owner.service").exists())

    def test_bundled_node_stays_on_the_target_for_a_later_factory_reset(self):
        # A runtime that unpacks the bundled Node reads it from provisioning
        # state once /opt/packages is gone, and factory reset carries it on.
        self.bundle_node()
        ctx = make_ctx(self.target, defer_provisioning=False)
        phases_impl.stage_provisioning_state(ctx)

        self.assertEqual((self.provisioning_dir() / "packages/node-v24.0.0-linux-x64.tar.gz").read_bytes(), b"node")
        self.assertFalse((self.provisioning_dir() / "pending").exists())

    def test_bundled_node_stays_on_the_target_for_first_boot_setup(self):
        self.bundle_node()
        self.install_runtime_provisioning_support()
        ctx = make_ctx(self.target)
        phases_impl.stage_provisioning_state(ctx)

        self.assertEqual((self.provisioning_dir() / "packages/node-v24.0.0-linux-x64.tar.gz").read_bytes(), b"node")
        self.assertTrue((self.provisioning_dir() / "pending").exists())

    def test_deferred_provisioning_against_runtime_without_support_fails_clearly(self):
        ctx = make_ctx(self.target)
        with self.assertRaisesRegex(RuntimeError, "does not ship"):
            phases_impl.stage_provisioning_state(ctx)

    def test_deferred_provisioning_arms_first_boot_setup(self):
        self.install_runtime_provisioning_support()
        ctx = make_ctx(self.target)
        phases_impl.stage_provisioning_state(ctx)

        self.assertTrue((self.provisioning_dir() / "pending").exists())
        self.assertTrue((self.target / "etc/systemd/system/omarchy-provision-owner.service").exists())
        link = self.target / "etc/systemd/system/multi-user.target.wants/omarchy-provision-owner.service"
        self.assertTrue(link.is_symlink())
        self.assertEqual(
            os.readlink(link), "/etc/systemd/system/omarchy-provision-owner.service"
        )

    def test_deferred_provisioning_encrypted_stages_luks_auto_unlock(self):
        self.install_runtime_provisioning_support()
        ctx = make_ctx(
            self.target,
            user_configuration={"disk_config": {"disk_encryption": {
                "encryption_type": "luks",
                "encryption_password": "throwaway-secret",
            }}},
        )
        phases_impl.stage_provisioning_state(ctx)

        # Byte-for-byte the slot passphrase — no trailing newline.
        self.assertEqual((self.provisioning_dir() / "luks-key").read_text(), "throwaway-secret")
        keyfile = self.target / "etc/omarchy/provisioning.key"
        self.assertEqual(keyfile.read_text(), "throwaway-secret")
        self.assertEqual(keyfile.stat().st_mode & 0o777, 0o600)

        cmdline = (self.target / "etc/limine-entry-tool.d/99-omarchy-provisioning-unlock.conf").read_text()
        self.assertIn("cryptkey=rootfs:/etc/omarchy/provisioning.key", cmdline)
        files = (self.target / "etc/mkinitcpio.conf.d/99-omarchy-provisioning-key.conf").read_text()
        self.assertIn("FILES+=(/etc/omarchy/provisioning.key)", files)

    def test_deferred_provisioning_pre_encrypted_without_passphrase_fails(self):
        self.install_runtime_provisioning_support()
        ctx = make_ctx(
            self.target,
            omarchy_install={"mode": "protected", "defer_provisioning": True, "storage": {"luks_uuid": "abc"}},
            user_configuration={"disk_config": {}},
        )
        with self.assertRaisesRegex(RuntimeError, "passphrase"):
            phases_impl.stage_provisioning_state(ctx)

    def oem_bundle(self, *names):
        oem = Path(self.tmp.name) / "oem"
        (oem / "scripts").mkdir(parents=True)
        for name in names:
            (oem / name).write_text(name)
        return oem

    def test_an_oem_bundle_is_laid_down_where_first_boot_setup_reads_it(self):
        self.install_runtime_provisioning_support()
        (self.target / "usr/share/omarchy/install/provisioning/oem.sh").write_text("")
        oem = self.oem_bundle("oem.json", "logo.txt", "eula.txt", "scripts/01-setup.sh")
        phases_impl.stage_provisioning_state(make_ctx(self.target, oem_dir=oem))

        laid_down = self.target / "etc/omarchy/oem"
        self.assertEqual(sorted(path.name for path in laid_down.iterdir()), ["eula.txt", "logo.txt", "oem.json"])
        # Read by setup before the owner exists, and by the owner afterwards.
        self.assertEqual({path.stat().st_mode & 0o777 for path in laid_down.iterdir()}, {0o644})
        # The boot entry the final Limine build writes, unlocking with the staged key.
        (self.target / "boot").mkdir(exist_ok=True)
        (self.target / "boot/limine.conf").write_text("cmdline: cryptkey=rootfs:/etc/omarchy/provisioning.key\n")
        phases_impl._validate_provisioning_state(make_ctx(self.target, oem_dir=oem))

        # Nor may an OEM script that rewrote it ship terms the build never checked.
        (laid_down / "eula.txt").write_text("")
        with self.assertRaisesRegex(RuntimeError, "eula.txt is no longer the eula.txt this ISO was built with"):
            phases_impl._validate_provisioning_state(make_ctx(self.target, oem_dir=oem))

        # An OEM script that lost the agreement must not ship a machine that never asks for it.
        (laid_down / "eula.txt").unlink()
        with self.assertRaisesRegex(RuntimeError, "eula.txt is missing"):
            phases_impl._validate_provisioning_state(make_ctx(self.target, oem_dir=oem))

    def test_laying_down_a_bundle_leaves_nothing_of_another(self):
        self.install_runtime_provisioning_support()
        (self.target / "usr/share/omarchy/install/provisioning/oem.sh").write_text("")
        earlier = self.target / "etc/omarchy/oem"
        earlier.mkdir(parents=True)
        (earlier / "eula.txt").write_text("another OEM's terms")
        phases_impl.stage_provisioning_state(make_ctx(self.target, oem_dir=self.oem_bundle("oem.json")))
        self.assertEqual([path.name for path in earlier.iterdir()], ["oem.json"])

    def test_an_oem_bundle_against_a_runtime_that_cannot_show_it_fails_clearly(self):
        # Without this the machine would ship with no agreement asked, silently.
        self.install_runtime_provisioning_support()
        oem = self.oem_bundle("oem.json", "eula.txt")
        with self.assertRaisesRegex(RuntimeError, "does not ship install/provisioning/oem.sh"):
            phases_impl.stage_provisioning_state(make_ctx(self.target, oem_dir=oem))

    def test_oem_scripts_alone_need_nothing_from_the_runtime(self):
        self.install_runtime_provisioning_support()
        oem = self.oem_bundle("scripts/01-setup.sh")
        phases_impl.stage_provisioning_state(make_ctx(self.target, oem_dir=oem))
        self.assertFalse((self.target / "etc/omarchy/oem").exists())


class OemSetupTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "mnt"
        self.target.mkdir()
        self.oem = Path(self.tmp.name) / "oem"
        (self.oem / "scripts").mkdir(parents=True)
        self.ran = []
        self.failing = None

        for name, replacement in (("info", mock.DEFAULT), ("_join_target_keyring_init", mock.DEFAULT),
                                  ("_run_target_setup_command", self.fake_target_command)):
            patch = mock.patch.object(phases_impl, name, side_effect=None if replacement is mock.DEFAULT else replacement)
            patch.start()
            self.addCleanup(patch.stop)

    def fake_target_command(self, ctx, cmd):
        # The script has to be inside the target when the chroot runs it.
        interpreter, script = cmd
        self.assertEqual(interpreter, "/bin/bash")
        self.assertTrue((self.target / script.lstrip("/")).is_file(), script)
        self.ran.append(Path(script).name)
        if Path(script).name == self.failing:
            raise phases_impl.subprocess.CalledProcessError(7, cmd)

    def scripts(self, *names):
        for name in names:
            (self.oem / "scripts" / name).write_text("#!/bin/bash\n")
        return make_ctx(self.target, oem_dir=self.oem)

    def test_scripts_run_in_the_new_system_in_order_and_leave_nothing_behind(self):
        ctx = self.scripts("02-second.sh", "01-first.sh", "10-last")
        phases_impl.run_oem_setup(ctx)
        self.assertEqual(self.ran, ["01-first.sh", "02-second.sh", "10-last"])
        self.assertFalse((self.target / "var/lib/omarchy/oem-setup").exists())

    def test_a_failing_script_stops_the_install_and_names_itself(self):
        # At the factory, where the OEM sees it, not on a machine that ships half set up.
        ctx = self.scripts("01-first.sh", "02-broken.sh", "03-never.sh")
        self.failing = "02-broken.sh"
        with self.assertRaisesRegex(RuntimeError, "02-broken.sh exited with status 7"):
            phases_impl.run_oem_setup(ctx)
        self.assertEqual(self.ran, ["01-first.sh", "02-broken.sh"])
        self.assertFalse((self.target / "var/lib/omarchy/oem-setup").exists())

    def test_the_phase_is_listed_only_where_there_are_scripts_and_before_the_checks(self):
        from orchestrator import main

        def phases(ctx):
            return [name for name, _ in main.build_phases(ctx)]

        self.assertNotIn("Running OEM setup", phases(make_ctx(self.target)))
        self.assertNotIn("Running OEM setup", phases(make_ctx(self.target, oem_dir=self.oem)))
        listed = phases(self.scripts("01-first.sh"))
        self.assertLess(listed.index("Finalizing boot and user"), listed.index("Running OEM setup"))
        self.assertLess(listed.index("Running OEM setup"), listed.index("Validating boot setup"))
        self.assertLess(listed.index("Running OEM setup"), listed.index("Creating factory snapshot"))


class ConfigureLoginDeferProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name)
        self.calls = []

        run_patch = mock.patch.object(
            phases_impl.subprocess, "run",
            side_effect=lambda cmd, **kw: (self.calls.append(cmd), CompletedProcess(cmd, 0))[1],
        )
        run_patch.start()
        self.addCleanup(run_patch.stop)

    def login(self, *args):
        """The target's omarchy-system-login, run on the target's tree."""
        return [str(self.target / "usr/bin/omarchy-system-login"), "--root", str(self.target), *args]

    def test_deferred_provisioning_login_leaves_user_state_to_first_boot(self):
        ctx = make_ctx(self.target)
        phases_impl.configure_login(ctx)

        self.assertNotIn(self.login()[0], [cmd[0] for cmd in self.calls])

    def test_normal_login_autologs_in(self):
        ctx = make_ctx(self.target, defer_provisioning=False, username="jeff")
        phases_impl.configure_login(ctx)

        self.assertIn(self.login("jeff", "--autologin"), self.calls)
        self.assertNotIn("arch-chroot", [cmd[0] for cmd in self.calls])

    def test_unencrypted_login_asks_for_the_password(self):
        # With no LUKS prompt in front of it, autologin would let anyone in.
        ctx = make_ctx(self.target, defer_provisioning=False, username="jeff", encrypt=False)
        phases_impl.configure_login(ctx)

        self.assertIn(self.login("jeff"), self.calls)


class ConfigureSshAccessDeferProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "mnt"
        self.target.mkdir()

        info_patch = mock.patch.object(phases_impl, "info")
        info_patch.start()
        self.addCleanup(info_patch.stop)

        def fake_run(cmd, **kwargs):
            self.calls.append(cmd)
            if "ufw" in cmd:
                rules = self.target / "etc/ufw/user.rules"
                rules.parent.mkdir(parents=True, exist_ok=True)
                rules.write_text("-A ufw-user-input -p tcp --dport 22 -j ACCEPT\n")
            return CompletedProcess(cmd, 0)

        self.calls = []
        run_patch = mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run)
        run_patch.start()
        self.addCleanup(run_patch.stop)

    def test_deferred_provisioning_stages_keys_for_first_boot(self):
        keys = Path(self.tmp.name) / "authorized_keys"
        keys.write_text("ssh-ed25519 AAAA rig@host\n")
        ctx = make_ctx(self.target, authorized_keys_path=keys)

        phases_impl.configure_ssh_access(ctx)

        staged = self.target / "var/lib/omarchy/provisioning/authorized_keys"
        self.assertEqual(staged.read_text(), "ssh-ed25519 AAAA rig@host\n")
        self.assertEqual(staged.stat().st_mode & 0o777, 0o600)
        # No user yet — nothing under /home, no chown.
        self.assertFalse((self.target / "home").exists())
        self.assertFalse(any("chown" in cmd for cmd in self.calls))
        # The door is still opened for first boot.
        self.assertTrue(any("sshd.service" in cmd for cmd in self.calls))


class CreateFactorySnapshotTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "mnt"
        self.target.mkdir()
        self.state_dir = Path(self.tmp.name) / "state"
        self.state_dir.mkdir()

        info_patch = mock.patch.object(phases_impl, "info")
        info_patch.start()
        self.addCleanup(info_patch.stop)

        self.findmnt = {
            "FSTYPE": "btrfs",
            "OPTIONS": "rw,noatime,compress=zstd:3,subvol=/@",
            "SOURCE": "/dev/mapper/omarchy_root[/@]",
        }
        self.calls = []

        def fake_run(cmd, **kwargs):
            self.calls.append(cmd)
            if cmd[0] == "findmnt":
                return CompletedProcess(cmd, 0, stdout=self.findmnt[cmd[2]] + "\n", stderr="")
            if cmd[0] == "mount":
                # Simulate the top level containing @.
                (Path(cmd[-1]) / "@").mkdir(parents=True, exist_ok=True)
            return CompletedProcess(cmd, 0, stdout="", stderr="")

        run_patch = mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run)
        run_patch.start()
        self.addCleanup(run_patch.stop)

    def ctx(self):
        return make_ctx(self.target, defer_provisioning=False, state_dir=self.state_dir)

    def test_snapshots_root_as_factory(self):
        phases_impl.create_factory_snapshot(self.ctx())

        top = str(self.state_dir / "factory-top")
        self.assertIn(["mount", "-o", "subvolid=5", "/dev/mapper/omarchy_root", top], self.calls)
        self.assertIn(
            ["btrfs", "subvolume", "snapshot", f"{top}/@", f"{top}/@factory"],
            self.calls,
        )
        self.assertIn(
            ["btrfs", "property", "set", "-ts", f"{top}/@factory", "ro", "true"],
            self.calls,
        )
        self.assertIn(["umount", top], self.calls)

    def test_factory_snapshot_scrubs_provisioning_credentials(self):
        # Simulate the snapshot carrying deployment credentials; the scrub
        # must drop them before the snapshot goes read-only.
        top = self.state_dir / "factory-top"
        factory = top / "@factory"
        secrets = [
            factory / "var/lib/omarchy/provisioning/authorized_keys",
            factory / "etc/tailscale/authkey",
            factory / "etc/omarchy/provisioning.key",
        ]
        keep = factory / "var/lib/omarchy/provisioning/groups"
        for path in [*secrets, keep]:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("secret")

        phases_impl.create_factory_snapshot(self.ctx())

        for path in secrets:
            self.assertFalse(path.exists(), path)
        self.assertTrue(keep.exists())

    def test_non_btrfs_target_skips(self):
        self.findmnt["FSTYPE"] = "ext4"
        phases_impl.create_factory_snapshot(self.ctx())
        self.assertFalse(any(cmd[0] == "mount" for cmd in self.calls))

    def test_non_subvol_root_skips(self):
        self.findmnt["OPTIONS"] = "rw,noatime"
        phases_impl.create_factory_snapshot(self.ctx())
        self.assertFalse(any(cmd[0] == "mount" for cmd in self.calls))


if __name__ == "__main__":
    unittest.main()
