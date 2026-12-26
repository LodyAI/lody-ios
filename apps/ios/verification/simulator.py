"""Lease reusable Simulators for local Lody verification."""

import argparse
import base64
from contextlib import closing, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import time


DEVICE_TYPES = {
    'iphone': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
    # iOS 18 runtimes, used to check the deployment-target floor, predate the iPhone 17.
    'iphone-se': 'com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation',
    'iphone-16': 'com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro',
    'watch': 'com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-9-45mm',
    'watch-small': 'com.apple.CoreSimulator.SimDeviceType.Apple-Watch-SE-3-40mm',
    'ipad': 'com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M2',
}
RUNTIME = os.environ.get('LODY_VERIFY_RUNTIME', 'com.apple.CoreSimulator.SimRuntime.iOS-27-0')
MANAGED_NAME = re.compile(r'^Lody .+ Verify$')


def reusable_devices(inventory, device_type=DEVICE_TYPES['iphone'], runtime=RUNTIME):
    devices = inventory.get('devices', {}).get(runtime, [])
    return [
        device
        for device in devices
        if device.get('isAvailable')
        and device.get('deviceTypeIdentifier') == device_type
        and MANAGED_NAME.fullmatch(device.get('name', ''))
    ]


def managed_name(verify_name):
    verify_name = verify_name.strip()
    if not verify_name or any(ord(character) < 32 for character in verify_name):
        raise ValueError('verification name must be non-empty and single-line')
    return f'Lody {verify_name} Verify'


def run_simctl(*command, check=True, timeout=120):
    return subprocess.run(
        ['xcrun', 'simctl', *command],
        check=check,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def default_cache_directory():
    return Path.home() / 'Library/Caches/ai.lody.mobile/verify-simulators'


def default_devices_directory():
    return Path.home() / 'Library/Developer/CoreSimulator/Devices'


_PEM_CERT_PATTERN = re.compile(
    rb'-----BEGIN CERTIFICATE-----\s*([A-Za-z0-9+/=\s]+?)\s*-----END CERTIFICATE-----'
)
_TRUST_STORE_RELPATHS = (
    Path('data/private/var/protected/trustd/private/TrustStore.sqlite3'),
    Path('data/Library/Keychains/TrustStore.sqlite3'),
)


def _looks_like_der_sequence(data):
    """Return True if data is a single ASN.1 DER SEQUENCE covering all bytes."""
    if len(data) < 2 or data[0] != 0x30:
        return False
    length_byte = data[1]
    if length_byte < 0x80:
        return 2 + length_byte == len(data)
    num_len_bytes = length_byte & 0x7F
    if num_len_bytes == 0 or 2 + num_len_bytes > len(data):
        return False
    length = int.from_bytes(data[2 : 2 + num_len_bytes], 'big')
    return 2 + num_len_bytes + length == len(data)


def _certificate_sha256_digests(ca_bytes):
    """Extract DER SHA-256 digests from PEM or raw DER cert bytes, or None if unrecognized."""
    matches = _PEM_CERT_PATTERN.findall(ca_bytes)
    if matches:
        digests = set()
        for body in matches:
            compact = re.sub(rb'\s+', b'', body)
            try:
                der = base64.b64decode(compact, validate=True)
            except ValueError:
                return None
            digests.add(hashlib.sha256(der).digest())
        return digests or None
    if _looks_like_der_sequence(ca_bytes):
        return {hashlib.sha256(ca_bytes).digest()}
    return None


def _trust_store_has_certs(device_dir, cert_digests):
    """Check whether Simulator TrustStore.sqlite3 still contains the expected root cert(s)."""
    for relpath in _TRUST_STORE_RELPATHS:
        db_path = device_dir / relpath
        if not db_path.is_file():
            continue
        try:
            with closing(sqlite3.connect(f'{db_path.as_uri()}?mode=ro', uri=True)) as conn:
                columns = {row[1] for row in conn.execute('PRAGMA table_info(tsettings)').fetchall()}
                if not columns:
                    continue
                if cert_digests is None:
                    count = conn.execute('SELECT count(*) FROM tsettings').fetchone()[0]
                    if count > 0:
                        return True
                    continue
                stored = set()
                select_cols = [col for col in ('sha256', 'data') if col in columns]
                if not select_cols:
                    continue
                for row in conn.execute(f"SELECT {', '.join(select_cols)} FROM tsettings"):
                    row_map = dict(zip(select_cols, row))
                    digest_blob = row_map.get('sha256')
                    if digest_blob is not None:
                        stored.add(bytes(digest_blob))
                    data_blob = row_map.get('data')
                    if data_blob is not None:
                        stored.add(hashlib.sha256(bytes(data_blob)).digest())
                if cert_digests <= stored:
                    return True
        except (sqlite3.Error, OSError):
            continue
    return False


def ensure_root_ca_trusted(udid, ca_pem_path, simctl=run_simctl, marker_dir=None, devices_dir=None):
    """Idempotently install a Root CA into the Simulator keychain and reboot once if newly added."""
    ca_path = Path(ca_pem_path).expanduser().resolve()
    if not ca_path.is_file():
        raise FileNotFoundError(f'CA certificate not found: {ca_path}')
    ca_bytes = ca_path.read_bytes()
    sha256 = hashlib.sha256(ca_bytes).hexdigest()
    cert_digests = _certificate_sha256_digests(ca_bytes)
    markers = Path(marker_dir) if marker_dir is not None else default_cache_directory()
    markers.mkdir(parents=True, exist_ok=True)
    marker_file = markers / f'{udid}.trusted-cas.json'
    device_dir = (Path(devices_dir) if devices_dir is not None else default_devices_directory()) / udid
    verify_trust_store = devices_dir is not None or device_dir.is_dir()
    trusted = []
    if marker_file.is_file():
        try:
            loaded = json.loads(marker_file.read_text())
            if isinstance(loaded, list):
                trusted = [item for item in loaded if isinstance(item, str)]
        except json.JSONDecodeError:
            trusted = []
    if sha256 in trusted:
        if not verify_trust_store or _trust_store_has_certs(device_dir, cert_digests):
            return {'trusted': True, 'rebooted': False, 'sha256': sha256, 'marker': str(marker_file)}
        trusted = []
    try:
        simctl('keychain', udid, 'add-root-cert', str(ca_path))
    except subprocess.CalledProcessError as error:
        stderr = (error.stderr or '').casefold()
        if 'unable to lookup' in stderr or 'not booted' in stderr or 'current state: shutdown' in stderr:
            simctl('boot', udid)
            simctl('bootstatus', udid, '-b', timeout=300)
            simctl('keychain', udid, 'add-root-cert', str(ca_path))
        else:
            raise
    simctl('shutdown', udid, check=False)
    simctl('boot', udid)
    simctl('bootstatus', udid, '-b', timeout=300)
    if sha256 not in trusted:
        trusted.append(sha256)
    marker_file.write_text(json.dumps(trusted, indent=2) + '\n')
    return {'trusted': True, 'rebooted': True, 'sha256': sha256, 'marker': str(marker_file)}


def terminate_app(udid, bundle_id='ai.lody.mobile', simctl=run_simctl):
    """Terminate an app only when running; avoids simctl terminate hanging on absent UIKit processes."""
    running = simctl('spawn', udid, 'launchctl', 'list', check=False).stdout.splitlines()
    marker = f'UIKitApplication:{bundle_id}['
    if any(parts and parts[0].isdigit() and marker in line for line in running for parts in [line.split()]):
        simctl('terminate', udid, bundle_id, check=False)
        return True
    return False


def get_app_container(udid, bundle_id='ai.lody.mobile', container_type='data', simctl=run_simctl):
    result = simctl('get_app_container', udid, bundle_id, container_type)
    path = Path(result.stdout.strip())
    if not path.exists():
        raise FileNotFoundError(f'App container not found: {path}')
    return path


def _remove_entry(entry):
    if entry.is_symlink() or not entry.is_dir():
        entry.unlink()
    else:
        shutil.rmtree(entry)


def snapshot_app_data(
    udid,
    bundle_id='ai.lody.mobile',
    snapshot_dir=None,
    simctl=run_simctl,
    copy_runner=subprocess.run,
    container_path=None,
    terminate=True,
):
    """Snapshot an app data container using APFS copy-on-write (cp -cR)."""
    if snapshot_dir is None:
        raise ValueError('snapshot_dir is required')
    started = time.monotonic()
    if terminate:
        terminate_app(udid, bundle_id, simctl=simctl)
    container = Path(container_path) if container_path is not None else get_app_container(udid, bundle_id, 'data', simctl=simctl)
    target = Path(snapshot_dir)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        shutil.rmtree(target)
    copy_started = time.monotonic()
    copy_runner(['cp', '-cR', str(container), str(target)], check=True, capture_output=True, text=True)
    copy_elapsed_ms = round((time.monotonic() - copy_started) * 1000, 2)
    elapsed_ms = round((time.monotonic() - started) * 1000, 2)
    return {
        'snapshot': str(target),
        'container': str(container),
        'copyElapsedMs': copy_elapsed_ms,
        'elapsedMs': elapsed_ms,
    }


def restore_app_data(
    udid,
    bundle_id='ai.lody.mobile',
    snapshot_dir=None,
    simctl=run_simctl,
    copy_runner=subprocess.run,
    container_path=None,
    terminate=True,
):
    """Restore an app data container from an APFS CoW snapshot in <50ms without simctl erase."""
    if snapshot_dir is None:
        raise ValueError('snapshot_dir is required')
    source = Path(snapshot_dir)
    if not source.is_dir():
        raise FileNotFoundError(f'App data snapshot not found: {source}')
    started = time.monotonic()
    if terminate:
        terminate_app(udid, bundle_id, simctl=simctl)
    container = Path(container_path) if container_path is not None else get_app_container(udid, bundle_id, 'data', simctl=simctl)
    metadata_name = '.com.apple.mobile_container_manager.metadata.plist'
    copy_started = time.monotonic()
    for existing in list(container.iterdir()):
        if existing.name == metadata_name:
            continue
        _remove_entry(existing)
    entries = [str(entry) for entry in sorted(source.iterdir()) if entry.name != metadata_name]
    if entries:
        copy_runner(['cp', '-cR', *entries, str(container)], check=True, capture_output=True, text=True)
    copy_elapsed_ms = round((time.monotonic() - copy_started) * 1000, 2)
    elapsed_ms = round((time.monotonic() - started) * 1000, 2)
    return {
        'snapshot': str(source),
        'container': str(container),
        'copyElapsedMs': copy_elapsed_ms,
        'elapsedMs': elapsed_ms,
    }


class SimulatorPool:
    def __init__(self, simctl=run_simctl, lock_directory=None, device_type=DEVICE_TYPES['iphone'], runtime=RUNTIME):
        self.runtime = runtime
        self.simctl = simctl
        self.device_type = device_type
        self.lock_directory = lock_directory or (
            Path.home() / 'Library/Caches/ai.lody.mobile/verify-simulators'
        )

    def acquire_lock(self, name, blocking):
        lock_file = (self.lock_directory / name).open('a+')
        flags = fcntl.LOCK_EX
        if not blocking:
            flags |= fcntl.LOCK_NB
        try:
            fcntl.flock(lock_file, flags)
        except BlockingIOError:
            lock_file.close()
            return None
        return lock_file

    @contextmanager
    def lease(self, verify_name, keep_booted=False):
        name = managed_name(verify_name)
        self.lock_directory.mkdir(parents=True, exist_ok=True)
        pool_lock = self.acquire_lock('.pool.lock', blocking=True)
        device_lock = None
        try:
            inventory = json.loads(self.simctl('list', 'devices', '--json').stdout)
            device = None
            candidates = sorted(
                reusable_devices(inventory, self.device_type, self.runtime),
                key=lambda candidate: (
                    0 if (keep_booted and candidate.get('state') == 'Booted'
                          and (self.lock_directory / f"{candidate['udid']}.warm").exists()) else 1,
                    candidate.get('state') != 'Shutdown',
                ),
            )
            for candidate in candidates:
                marker = self.lock_directory / f"{candidate['udid']}.managed"
                warm_marker = self.lock_directory / f"{candidate['udid']}.warm"
                if candidate.get('state') != 'Shutdown' and not marker.exists() and not warm_marker.exists():
                    continue
                candidate_lock = self.acquire_lock(
                    f"{candidate['udid']}.lock", blocking=False
                )
                if candidate_lock is not None:
                    device = candidate
                    device_lock = candidate_lock
                    break
            if device is None:
                created = self.simctl('create', name, self.device_type, self.runtime)
                udid = created.stdout.strip()
                device = {'udid': udid, 'name': name, 'state': 'Shutdown'}
                device_lock = self.acquire_lock(f'{udid}.lock', blocking=True)
            (self.lock_directory / f"{device['udid']}.managed").touch()
        finally:
            pool_lock.close()

        udid = device['udid']
        marker = self.lock_directory / f'{udid}.managed'
        warm_marker = self.lock_directory / f'{udid}.warm'
        operation_failed = False
        try:
            already_warm = keep_booted and device.get('state') == 'Booted' and warm_marker.exists()
            if not already_warm:
                if device.get('state') != 'Shutdown':
                    self.simctl('shutdown', udid)
                self.simctl('rename', udid, name)
                self.simctl('boot', udid)
            elif device.get('name') != name:
                self.simctl('rename', udid, name)
            self.simctl('bootstatus', udid, '-b', timeout=300)
            yield udid
        except BaseException:
            operation_failed = True
            raise
        finally:
            cleanup_error = None
            try:
                if keep_booted:
                    warm_marker.touch()
                else:
                    warm_marker.unlink(missing_ok=True)
                    shutdown = self.simctl('shutdown', udid, check=False)
                    if shutdown.returncode != 0:
                        inventory = json.loads(
                            self.simctl('list', 'devices', '--json').stdout
                        )
                        current = next(
                            (
                                candidate
                                for devices in inventory.get('devices', {}).values()
                                for candidate in devices
                                if candidate.get('udid') == udid
                            ),
                            None,
                        )
                        if current is None or current.get('state') != 'Shutdown':
                            shutdown.check_returncode()
                marker.unlink(missing_ok=True)
            except Exception as error:
                cleanup_error = error
            finally:
                device_lock.close()
            if cleanup_error is not None:
                if operation_failed:
                    print(
                        f'Failed to release Simulator {udid}: {cleanup_error}',
                        file=sys.stderr,
                    )
                else:
                    raise cleanup_error


def run_with_simulator(pool, verify_name, command, environment=None):
    child_environment = os.environ.copy()
    child_environment.update(environment or {})
    with pool.lease(verify_name) as udid:
        child_environment['LODY_VERIFY_UDID'] = udid
        return subprocess.run(command, env=child_environment).returncode


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--name',
        required=True,
        help='Current verification name, for example "File Preview"',
    )
    parser.add_argument('--device', choices=DEVICE_TYPES, default='iphone')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    command = args.command
    if command and command[0] == '--':
        command = command[1:]
    if not command:
        parser.error('a command is required after --')
    try:
        managed_name(args.name)
    except ValueError as error:
        parser.error(str(error))
    return run_with_simulator(
        SimulatorPool(
            device_type=DEVICE_TYPES[args.device],
            runtime='com.apple.CoreSimulator.SimRuntime.watchOS-27-0' if args.device.startswith('watch') else RUNTIME,
        ), args.name, command
    )


if __name__ == '__main__':
    sys.exit(main())
