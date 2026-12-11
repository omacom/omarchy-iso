#!/usr/bin/env python3
"""Run inside the live QEMU guest; formats only newly-created scratch files."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time


BOOTMNT_ARCH_DIR = Path('/run/archiso/bootmnt/arch')


def command(argv, **kwargs):
    start = time.monotonic()
    result = subprocess.run(argv, check=True, capture_output=True, **kwargs)
    return result, time.monotonic() - start


def wait_for_calibration(unit, timeout=120):
    """Wait for an actual successful execution, with or without a cache.

    Before a queued Type=exec service starts, it can also be inactive with
    Result=success. ExecMainCode=1 means its process exited normally; zero
    means it has not run. A failed, killed or missing service is not a skip.
    """
    deadline = time.monotonic() + timeout
    while True:
        result, _ = command([
            'systemctl', 'show', unit,
            '--property=LoadState,ActiveState,Result,ExecMainCode,ExecMainStatus',
        ], text=True)
        status = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
        if status.get('LoadState') != 'loaded' or status.get('ActiveState') == 'failed':
            raise AssertionError(f'Calibration service failed: {status}')
        if status.get('ActiveState') == 'inactive' and status.get('ExecMainCode') != '0':
            assert (status.get('Result'), status.get('ExecMainCode'), status.get('ExecMainStatus')) == (
                'success', '1', '0'), f'Calibration service did not exit successfully: {status}'
            return status
        if time.monotonic() >= deadline:
            raise TimeoutError(f'Calibration service did not finish: {status}')
        time.sleep(1)


def check_pacman_init_disabled(report):
    """archiso's pacman-init.service stays installed for manual recovery,
    disabled on live boot, and never runs."""
    result, _ = command([
        'systemctl', 'show', 'pacman-init.service',
        '--property=LoadState,UnitFileState,ActiveState,InactiveExitTimestampMonotonic',
    ], text=True)
    status = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
    report['pacman_init'] = status
    assert (
        status.get('LoadState') == 'loaded'
        and status.get('UnitFileState') == 'disabled'
        and status.get('ActiveState') == 'inactive'
        and status.get('InactiveExitTimestampMonotonic') == '0'
    ), f'pacman-init.service must remain installed, disabled, and inactive: {status}'


def check_ran_alone(calibration, report):
    """What we control of the benchmark: in a VM the boot's other jobs start
    only once it has exited, and archiso's unused pacman-init never runs."""
    def stamp(unit, event):
        result, _ = command(['systemctl', 'show', unit, '--value', f'--property=ExecMain{event}TimestampMonotonic'], text=True)
        return int(result.stdout)

    check_pacman_init_disabled(report)
    finished = stamp(calibration.UNIT, 'Exit')
    report['others_started'] = {unit: stamp(unit, 'Start') for unit in (
        'omarchy-mirror-verify.service', 'omarchy-root-image-verify.service',
        calibration.EARLY_KEYRING_UNIT, calibration.CACHE_WARM_UNIT)}
    for unit, started in report['others_started'].items():
        assert started == 0 or started >= finished, f'{unit} started beside the LUKS calibration'


def wait_for_verify_unit(unit, timeout=180):
    """Wait for a Type=oneshot RemainAfterExit=yes verify unit to succeed."""
    deadline = time.monotonic() + timeout
    while True:
        result, _ = command([
            'systemctl', 'show', unit,
            '--property=LoadState,ActiveState,Result',
        ], text=True)
        status = dict(line.split('=', 1) for line in result.stdout.splitlines() if '=' in line)
        if status.get('LoadState') != 'loaded' or status.get('ActiveState') == 'failed':
            raise AssertionError(f'Verify unit {unit} failed: {status}')
        if status.get('ActiveState') == 'active':
            assert status.get('Result') == 'success', f'Verify unit {unit} did not succeed: {status}'
            return status
        if time.monotonic() >= deadline:
            raise TimeoutError(f'Timed out waiting for {unit}: {status}')
        time.sleep(0.5)


def fincore_resident_bytes(path):
    result, _ = command(['fincore', '-b', '-n', '-o', 'RES', str(path)], text=True)
    return sum(int(tok) for tok in result.stdout.split() if tok.isdigit())


def check_mirror_cache_dropped(calibration, report):
    """On an 8 GiB guest, verify omarchy-mirror-verify drops the duplicate
    airootfs.sfs backing cache so omarchy-root.sfs stays cached and MemFree
    retains room for Argon2id's 1 GiB arena (MAX_MEMORY) before luksFormat."""
    for unit in ('omarchy-mirror-verify.service', 'omarchy-root-image-verify.service'):
        wait_for_verify_unit(unit)
    arch_dir = BOOTMNT_ARCH_DIR / os.uname().machine
    airootfs = arch_dir / 'airootfs.sfs'
    root_image = arch_dir / 'omarchy-root.sfs'
    if not (airootfs.is_file() and root_image.is_file()):
        return
    airootfs_res = fincore_resident_bytes(airootfs)
    root_res = fincore_resident_bytes(root_image)
    root_size = root_image.stat().st_size
    mem_free_kib = calibration.memory_free()
    report['mirror_cache'] = dict(
        airootfs_cached_bytes=airootfs_res,
        root_image_cached_bytes=root_res,
        root_image_size_bytes=root_size,
        mem_free_kib=mem_free_kib,
        max_memory_kib=calibration.MAX_MEMORY,
    )
    assert airootfs_res < 128 * 1024 * 1024, (
        f'airootfs.sfs backing cache was not dropped after mirror verify: '
        f'{airootfs_res // (1024 * 1024)} MiB resident'
    )
    assert mem_free_kib >= calibration.MAX_MEMORY, (
        f'8 GiB guest MemFree {mem_free_kib // 1024} MiB < MAX_MEMORY '
        f'{calibration.MAX_MEMORY // 1024} MiB before luksFormat'
    )
    assert root_res >= int(root_size * 0.98), (
        f'omarchy-root.sfs evicted before luksFormat: '
        f'{root_res // (1024 * 1024)} / {root_size // (1024 * 1024)} MiB resident'
    )


def exercise_formats(calibration, Luks2, report, expect_no_cache=False):
    state = calibration.STATE
    saved = state.read_bytes() if state.exists() else None
    cache = json.loads(saved) if saved is not None else None
    report['calibration'] = cache
    report['cache_status'] = 'ready' if cache is not None else 'skipped'
    if expect_no_cache:
        assert saved is None, 'small-memory guest unexpectedly cached calibration'
    if saved is not None:
        assert calibration.cached_options(2000, 512), 'boot service produced unusable calibration'
    else:
        assert not calibration.cached_options(2000, 512)
    modes = (('cached',) if cache is not None else ()) + ('absent', 'malformed', 'archinstall')
    try:
        with tempfile.TemporaryDirectory(prefix='luks-calibration-', dir='/var/tmp') as tmp:
            tmp = Path(tmp)
            key = tmp / 'test-key'
            password = b'only-a-disposable-vm-test'
            key.write_bytes(password)
            key.chmod(0o600)
            for mode in modes:
                if mode == 'malformed':
                    state.write_text('{partial')
                elif mode == 'absent' or saved is None:
                    state.unlink(missing_ok=True)
                else:
                    state.write_bytes(saved)
                image = tmp / f'{mode}.img'
                with image.open('xb') as stream:
                    stream.truncate(64 * 1024 * 1024)
                if mode == 'archinstall':
                    start = time.monotonic()
                    returned = Luks2(image).encrypt(iter_time=2000, key_file=key)
                    assert returned == key
                    elapsed = time.monotonic() - start
                    output = ''
                else:
                    result, elapsed = command(['omarchy-luks-calibrate', 'format', str(image)], input=password)
                    output = result.stderr.decode()
                    assert ('Using this boot' in output) == (mode == 'cached'), output
                result, _ = command(['cryptsetup', 'luksDump', '--dump-json-metadata', str(image)])
                metadata = json.loads(result.stdout)
                slot = metadata['keyslots']['0']
                kdf = slot['kdf']
                assert kdf['type'] == 'argon2id'
                assert slot['key_size'] == calibration.volume_key_size() // 8
                if not calibration.has_aes_acceleration():
                    assert metadata['segments']['0']['encryption'] == calibration.ADIANTUM_CIPHER
                assert kdf['time'] >= 4 and 1 <= kdf['cpus'] <= 4
                assert calibration.MIN_MEMORY <= kdf['memory'] <= calibration.MAX_MEMORY
                if cache is not None:
                    if mode in ('cached', 'archinstall'):
                        assert (kdf['time'], kdf['memory'], kdf['cpus']) == (
                            cache['iterations'], cache['memory'], cache['parallel'])
                    else:
                        assert kdf['cpus'] == cache['parallel']
                unlock = []
                for _ in range(3):
                    _, duration = command(['cryptsetup', 'open', '--test-passphrase', '--key-file', str(key), str(image)])
                    unlock.append(duration)
                report['runs'].append(dict(mode=mode, format_seconds=elapsed, unlock_seconds=unlock,
                                           kdf=kdf, metadata=metadata, stderr=output))
                image.unlink()
            if cache is not None:
                runs = {row['mode']: row for row in report['runs']}
                report['cached_to_ordinary_unlock_ratio'] = (statistics.median(runs['cached']['unlock_seconds'])
                                                             / statistics.median(runs['absent']['unlock_seconds']))
                report['format_saved_seconds'] = runs['absent']['format_seconds'] - runs['cached']['format_seconds']
                # Recorded, not asserted: each format above ran a benchmark of its
                # own, and two benchmarks of one machine can pick counts 2x apart.
                # A shift shows over many reports, never in one.
                ordinary = max(runs['absent']['kdf']['time'], runs['malformed']['kdf']['time'])
                report['cached_to_ordinary_iterations_ratio'] = runs['cached']['kdf']['time'] / ordinary
            assert len({row['kdf']['salt'] for row in report['runs']}) == len(modes)
    finally:
        if saved is None:
            state.unlink(missing_ok=True)
        else:
            state.write_bytes(saved)


def exercise_volume_key(calibration, Luks2, report):
    """Both callers open the volume they just formatted with the volume key
    the format was given: no second key derivation, the open flags stored in
    the header, the key file gone afterwards, and the passphrase still
    opening the volume, as it must at every boot."""
    flags = ['--persistent', '--allow-discards', '--perf-no_read_workqueue']
    expected_key_bytes = calibration.volume_key_size() // 8
    with tempfile.TemporaryDirectory(prefix='luks-volume-key-', dir='/var/tmp') as tmp:
        tmp = Path(tmp)
        password = b'only-a-disposable-vm-test'
        key = tmp / 'test-key'
        key.write_bytes(password)
        key.chmod(0o600)

        def image(name):
            path = tmp / f'{name}.img'
            with path.open('xb') as stream:
                stream.truncate(64 * 1024 * 1024)
            return path

        def archinstall(path, name):
            handler = Luks2(path, mapper_name=name, password=password)
            handler.encrypt(iter_time=2000)
            volume_key = handler.omarchy_volume_key
            assert volume_key.stat().st_mode & 0o777 == 0o600 and volume_key.stat().st_size == expected_key_bytes, volume_key
            handler.password = None  # only the volume key can open it now
            start = time.monotonic()
            handler.unlock()
            return volume_key, time.monotonic() - start

        def free_space(path, name):
            result, _ = command(['omarchy-luks-calibrate', 'volume-key'], text=True)
            volume_key = Path(result.stdout.strip())
            assert volume_key.stat().st_mode & 0o777 == 0o600 and volume_key.stat().st_size == expected_key_bytes, volume_key
            command(['omarchy-luks-calibrate', 'format', str(path), str(volume_key)], input=password)
            _, seconds = command(['cryptsetup', 'open', *flags, '--volume-key-file', str(volume_key), str(path), name])
            volume_key.unlink()
            return volume_key, seconds

        report['volume_key'] = {}
        for caller in (archinstall, free_space):
            name = f'omarchy-test-{caller.__name__.replace("_", "-")}'
            path = image(caller.__name__)
            volume_key, opened = caller(path, name)
            try:
                assert not volume_key.exists(), f'{caller.__name__} left {volume_key} behind'
                status, _ = command(['cryptsetup', 'status', name], text=True)
                assert 'discards' in status.stdout and 'no_read_workqueue' in status.stdout, status.stdout
            finally:
                command(['cryptsetup', 'close', name])
            result, _ = command(['cryptsetup', 'luksDump', '--dump-json-metadata', str(path)])
            stored = json.loads(result.stdout)['config'].get('flags', [])
            assert {'allow-discards', 'no-read-workqueue'} <= set(stored), stored
            _, by_passphrase = command(['cryptsetup', 'open', '--test-passphrase', '--key-file', str(key), str(path)])
            report['volume_key'][caller.__name__] = dict(open_seconds=opened, passphrase_seconds=by_passphrase, flags=stored)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--expect-no-cache', action='store_true')
    args = parser.parse_args()
    sys.path.insert(0, '/usr/share/omarchy-iso')
    from orchestrator import luks_calibration as calibration
    report = {'memory_kib': calibration.memory_available(), 'runs': []}
    try:
        report['service'] = wait_for_calibration(calibration.UNIT)
        check_ran_alone(calibration, report)
        if not args.expect_no_cache:
            check_mirror_cache_dropped(calibration, report)
        # archinstall parses argv on import; use the real dependency on the ISO.
        sys.argv = sys.argv[:1]
        from archinstall.lib.disk.luks import Luks2
        from orchestrator import luks_tuning
        luks_tuning.apply()
        exercise_formats(calibration, Luks2, report, args.expect_no_cache)
        exercise_volume_key(calibration, Luks2, report)
    finally:
        print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
