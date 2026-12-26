"""Fixture and verification operations for the disposable Podman migration guest."""
import json
import os
from fractions import Fraction
from pathlib import Path
import stat
import subprocess
import sys
import time


FIREWALL_FILES = ('/etc/ufw/after.rules', '/etc/ufw/after6.rules')
STAMP = 1720000000123456789


def firewall_fixture(manifest):
    files = manifest['files']['system_config']
    return {name: files[name]['text'] for name in FIREWALL_FILES}


def check_firewall(path, original):
    assert '# BEGIN UFW AND DOCKER' not in path.read_text(), f'Legacy block remains in {path}'
    assert path.with_name(path.name + '.before-podman').read_bytes() == original.encode(), f'Backup differs for {path}'


def seed_volume(volume):
    volume.chmod(0o775)
    proof = volume / 'metadata-proof'
    proof.write_bytes(b'preserved metadata\n')
    proof.chmod(0o640)
    os.chown(proof, 1000, 1000)
    os.setxattr(proof, 'user.migration', b'preserved')
    (volume / 'hardlink-proof').hardlink_to(proof)
    (volume / 'symlink-proof').symlink_to(proof.name)
    os.utime(proof, ns=(STAMP, STAMP))


def volume_metadata(volume):
    proof = volume / 'metadata-proof'
    info = proof.stat()
    assert proof.read_bytes() == b'preserved metadata\n', 'Volume contents changed'
    assert stat.S_IMODE(volume.stat().st_mode) == 0o775, 'Volume root mode changed'
    assert info.st_mtime_ns == STAMP, 'Nanosecond modification time changed'
    assert os.getxattr(proof, 'user.migration') == b'preserved', 'Volume xattr changed'
    hardlink = volume / 'hardlink-proof'
    assert not hardlink.is_symlink() and hardlink.samefile(proof), 'Hard link was split'
    assert (volume / 'symlink-proof').readlink() == Path(proof.name), 'Symlink target changed'
    return {
        'uid': info.st_uid, 'gid': info.st_gid, 'mode': stat.S_IMODE(info.st_mode),
        'acl': os.getxattr(proof, 'system.posix_acl_access').hex(),
    }


def check_volume(volume, expected):
    actual = volume_metadata(volume)
    assert actual == expected, (expected, actual)


def check_preflight():
    for name in ('redis', 'project-worker'):
        result = subprocess.run(['podman', 'container', 'exists', name])
        if result.returncode == 0:
            raise AssertionError(f'Preflight created a Podman container: {name}')
        # Only status 1 denotes absence. Storage and runtime errors are fatal.
        if result.returncode != 1:
            result.check_returncode()


def check_rootful():
    containers = subprocess.check_output(['sudo', 'podman', 'ps', '-aq'], text=True)
    if containers.strip():
        raise AssertionError(f'Unexpected rootful containers: {containers}')


def check_redis_health():
    for attempt in range(31):
        if attempt:
            time.sleep(1)
        health = subprocess.check_output(
            ['podman', 'inspect', 'redis', '--format', '{{.State.Health.Status}}'], text=True)
        if health.strip() == 'healthy':
            return
    raise AssertionError(f'Redis did not become healthy: {health.strip()}')


def cpu_limit(config):
    if config.get('NanoCpus', 0):
        return Fraction(config['NanoCpus'], 1_000_000_000)
    return Fraction(config['CpuQuota'], config['CpuPeriod'])


def check_limits(source, target):
    for key in ('Memory', 'MemorySwap', 'PidsLimit', 'ShmSize'):
        assert target[key] == source[key], (key, source[key], target[key])
    assert cpu_limit(target) == cpu_limit(source), ('CPU', cpu_limit(source), cpu_limit(target))


def main(action, *args):
    if action == 'firewall-fixture':
        json.dump(firewall_fixture(json.loads(Path(args[0]).read_text())), sys.stdout)
    elif action in ('install-firewall', 'check-firewall'):
        original = json.loads(Path('/tmp/legacy-firewall.json').read_text())
        for name in FIREWALL_FILES:
            if action == 'install-firewall':
                Path(name).write_text(original[name])
            else:
                check_firewall(Path(name), original[name])
    elif action == 'seed-volume':
        seed_volume(Path(args[0]))
    elif action == 'record-volume':
        actual = volume_metadata(Path(args[0]))
        assert (actual['uid'], actual['gid'], actual['mode']) == (1000, 1000, 0o640), actual
        Path('/tmp/source-volume-metadata.json').write_text(json.dumps(actual))
    elif action == 'check-volume':
        check_volume(Path(args[0]), json.loads(Path('/tmp/source-volume-metadata.json').read_text()))
    elif action == 'check-preflight':
        check_preflight()
    elif action == 'check-rootful':
        check_rootful()
    elif action == 'check-redis-health':
        check_redis_health()
    elif action == 'check-limits':
        source = json.loads(Path('/tmp/source-worker-limits.json').read_text())
        target = json.load(sys.stdin)[0]['HostConfig']
        check_limits(source, target)
    else:
        raise SystemExit(f'Unknown operation: {action}')


if __name__ == '__main__':
    main(*sys.argv[1:])
