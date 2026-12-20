"""Reject a migration that changes effective limits, volume metadata or firewall backups."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


spec = importlib.util.spec_from_file_location('podman_guest', Path(__file__).resolve().parents[1] / 'podman-migration-guest.py')
guest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guest)


class MigrationChecks(unittest.TestCase):
    def test_effective_limits_across_engines(self):
        limits = dict(Memory=128 << 20, MemorySwap=256 << 20, PidsLimit=64, ShmSize=128 << 20)
        source = dict(limits, NanoCpus=500_000_000)
        target = dict(limits, NanoCpus=0, CpuQuota=50_000, CpuPeriod=100_000)
        guest.check_limits(source, target)
        for key in (*limits, 'CpuQuota', 'CpuPeriod'):
            with self.subTest(key=key), self.assertRaises(AssertionError):
                guest.check_limits(source, {**target, key: target[key] + 1})

    def test_rules_and_exact_backups_for_both_address_families(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        rules = {name: {'text': f'# BEGIN UFW AND DOCKER\n# {name}\n'} for name in guest.FIREWALL_FILES}
        rules['/etc/unrelated'] = {'text': 'ignore'}
        fixture = guest.firewall_fixture({'files': {'system_config': rules}})
        self.assertEqual(set(fixture), {'/etc/ufw/after.rules', '/etc/ufw/after6.rules'})
        for name, original in fixture.items():
            path = root / Path(name).name
            backup = root / (path.name + '.before-podman')
            backup.write_text(original)
            path.write_text(original)
            with self.assertRaisesRegex(AssertionError, 'Legacy block'):
                guest.check_firewall(path, original)
            path.write_text('# local rules\n')
            guest.check_firewall(path, original)
            backup.write_text(original.rstrip())
            with self.assertRaisesRegex(AssertionError, 'Backup differs'):
                guest.check_firewall(path, original)

    def test_volume_changes_are_not_masked_by_matching_contents(self):
        volume = Path(self.enterContext(tempfile.TemporaryDirectory()))
        volume.chmod(0o775)
        proof = volume / 'metadata-proof'
        proof.write_bytes(b'preserved metadata\n')
        proof.chmod(0o640)
        os.setxattr(proof, 'user.migration', b'preserved')
        os.utime(proof, ns=(guest.STAMP, guest.STAMP))
        link = volume / 'hardlink-proof'
        link.hardlink_to(proof)
        (volume / 'symlink-proof').symlink_to(proof.name)
        subprocess.run(['setfacl', '-m', 'u:1234:r', proof], check=True)
        expected = guest.volume_metadata(volume)
        subprocess.run(['setfacl', '-m', 'u:1235:r', proof], check=True)
        with self.assertRaises(AssertionError):
            guest.check_volume(volume, expected)
        subprocess.run(['setfacl', '-x', 'u:1235', proof], check=True)
        guest.check_volume(volume, expected)
        link.unlink()
        link.write_bytes(proof.read_bytes())
        with self.assertRaisesRegex(AssertionError, 'Hard link'):
            guest.check_volume(volume, expected)
