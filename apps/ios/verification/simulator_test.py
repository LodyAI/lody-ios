import base64
from contextlib import closing
import copy
import fcntl
import hashlib
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


MODULE_PATH = Path(__file__).with_name('simulator.py')


def load_simulator_module():
    if not MODULE_PATH.exists():
        return None
    spec = importlib.util.spec_from_file_location('lody_verify_simulator', MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def hold_lock(path, ready, release):
    with Path(path).open('w') as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        ready.set()
        release.wait(timeout=10)


class FakeSimctl:
    def __init__(
        self,
        inventory,
        fail_on=None,
        returncode_on=None,
        minimum_boot_timeout=None,
    ):
        self.inventory = copy.deepcopy(inventory)
        self.erase_counts = {}
        self.fail_on = fail_on
        self.returncode_on = returncode_on
        self.minimum_boot_timeout = minimum_boot_timeout

    def __call__(self, *command, check=True, timeout=120):
        if command[0] == self.fail_on:
            raise subprocess.CalledProcessError(1, command)
        if command[0] == self.returncode_on:
            return subprocess.CompletedProcess(command, 1, '', 'injected failure')
        if (
            command[0] == 'bootstatus'
            and self.minimum_boot_timeout is not None
            and timeout < self.minimum_boot_timeout
        ):
            raise subprocess.TimeoutExpired(command, timeout)
        if command == ('list', 'devices', '--json'):
            return subprocess.CompletedProcess(command, 0, json.dumps(self.inventory), '')
        if command[0] == 'create':
            device = {
                'udid': 'CREATED',
                'name': command[1],
                'state': 'Shutdown',
                'isAvailable': True,
                'deviceTypeIdentifier': command[2],
            }
            self.inventory['devices'].setdefault(command[3], []).append(device)
            return subprocess.CompletedProcess(command, 0, 'CREATED\n', '')

        device = self.device(command[1])
        if command[0] == 'shutdown':
            if device['state'] == 'Shutdown':
                return subprocess.CompletedProcess(
                    command,
                    149,
                    '',
                    'Unable to shutdown device in current state: Shutdown',
                )
            device['state'] = 'Shutdown'
        elif command[0] == 'erase':
            self.erase_counts[device['udid']] = self.erase_counts.get(device['udid'], 0) + 1
        elif command[0] == 'rename':
            device['name'] = command[2]
        elif command[0] == 'boot':
            device['state'] = 'Booted'
        elif command[0] != 'bootstatus':
            raise AssertionError(f'Unexpected simctl command: {command}')
        return subprocess.CompletedProcess(command, 0, '', '')

    def device(self, udid):
        for devices in self.inventory['devices'].values():
            for device in devices:
                if device['udid'] == udid:
                    return device
        raise AssertionError(f'Unknown fake device: {udid}')


class ReusableDeviceTests(unittest.TestCase):
    def test_watch_runtime_is_separate_from_iphone_pool(self):
        simulator = load_simulator_module()
        runtime = 'com.apple.CoreSimulator.SimRuntime.watchOS-27-0'
        watch = {'udid': 'WATCH', 'name': 'Lody Watch Verify', 'isAvailable': True,
                 'deviceTypeIdentifier': simulator.DEVICE_TYPES['watch']}
        inventory = {'devices': {runtime: [watch]}}
        self.assertEqual(simulator.reusable_devices(inventory), [])
        self.assertEqual(simulator.reusable_devices(inventory, simulator.DEVICE_TYPES['watch'], runtime), [watch])

    def test_only_lody_verify_devices_enter_the_reuse_pool(self):
        simulator = load_simulator_module()
        self.assertIsNotNone(simulator, 'simulator allocator module is missing')
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'LODY-VERIFY',
                        'name': 'Lody File Preview Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                    {
                        'udid': 'PERSONAL',
                        'name': 'iPhone 17 Pro',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                    {
                        'udid': 'OTHER-PROJECT',
                        'name': 'Yohaku Acceptance',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                    {
                        'udid': 'LODY-ACCEPTANCE',
                        'name': 'Lody iOS Acceptance',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                ]
            }
        }

        devices = simulator.reusable_devices(inventory)

        self.assertEqual([device['udid'] for device in devices], ['LODY-VERIFY'])

    def test_only_available_devices_with_the_pinned_model_and_runtime_are_reused(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'VALID',
                        'name': 'Lody Valid Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                    {
                        'udid': 'WRONG-TYPE',
                        'name': 'Lody Wrong Type Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro',
                    },
                    {
                        'udid': 'UNAVAILABLE',
                        'name': 'Lody Unavailable Verify',
                        'state': 'Shutdown',
                        'isAvailable': False,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                ],
                'com.apple.CoreSimulator.SimRuntime.iOS-18-6': [
                    {
                        'udid': 'WRONG-RUNTIME',
                        'name': 'Lody Wrong Runtime Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ],
            }
        }

        devices = simulator.reusable_devices(inventory)

        self.assertEqual([device['udid'] for device in devices], ['VALID'])

    def test_ipad_checks_select_only_the_pinned_ipad_model(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                simulator.RUNTIME: [
                    {
                        'udid': 'PHONE',
                        'name': 'Lody Phone Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': simulator.DEVICE_TYPES['iphone'],
                    },
                    {
                        'udid': 'PAD',
                        'name': 'Lody Pad Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': simulator.DEVICE_TYPES['ipad'],
                    },
                ]
            }
        }

        devices = simulator.reusable_devices(
            inventory, simulator.DEVICE_TYPES['ipad']
        )

        self.assertEqual([device['udid'] for device in devices], ['PAD'])

    def test_invalid_verify_names_are_rejected_before_creating_a_device(self):
        simulator = load_simulator_module()

        for name in ['', '   ', 'Line\nBreak']:
            with self.subTest(name=name):
                with self.assertRaises(ValueError):
                    simulator.managed_name(name)


class SimulatorLeaseTests(unittest.TestCase):
    def test_invalid_name_is_rejected_before_a_device_is_touched(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'PRESERVE',
                        'name': 'Lody Preserve Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as lock_directory:
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=Path(lock_directory)
            )
            with self.assertRaises(ValueError):
                with pool.lease('Line\nBreak'):
                    self.fail('invalid lease must not start')

            self.assertNotIn('PRESERVE', simctl.erase_counts)
            self.assertEqual(simctl.device('PRESERVE')['name'], 'Lody Preserve Verify')
            self.assertEqual(simctl.device('PRESERVE')['state'], 'Shutdown')

    def test_reuse_renames_and_releases_a_stale_booted_device(self):
        simulator = load_simulator_module()
        self.assertTrue(hasattr(simulator, 'SimulatorPool'), 'SimulatorPool is missing')
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'REUSABLE',
                        'name': 'Lody Old Verify',
                        'state': 'Booted',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as lock_directory:
            lock_directory = Path(lock_directory)
            (lock_directory / 'REUSABLE.managed').touch()
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=lock_directory
            )
            with pool.lease('File Preview') as udid:
                self.assertEqual(udid, 'REUSABLE')
                self.assertEqual(simctl.device(udid)['name'], 'Lody File Preview Verify')
                self.assertEqual(simctl.device(udid)['state'], 'Booted')
                self.assertNotIn(udid, simctl.erase_counts)

            self.assertEqual(simctl.device('REUSABLE')['state'], 'Shutdown')
            self.assertFalse((lock_directory / 'REUSABLE.managed').exists())

    def test_an_untracked_booted_device_is_treated_as_occupied(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'EXTERNAL',
                        'name': 'Lody External Verify',
                        'state': 'Booted',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                    {
                        'udid': 'IDLE',
                        'name': 'Lody Idle Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    },
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as lock_directory:
            lock_directory = Path(lock_directory)
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=lock_directory
            )
            with pool.lease('Settings') as udid:
                self.assertEqual(udid, 'IDLE')
                self.assertTrue((lock_directory / 'IDLE.managed').exists())
                self.assertEqual(simctl.device('EXTERNAL')['state'], 'Booted')
                self.assertEqual(
                    simctl.device('EXTERNAL')['name'], 'Lody External Verify'
                )

    def test_a_locked_device_is_not_reclaimed(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'BUSY',
                        'name': 'Lody Send Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as directory:
            lock_directory = Path(directory)
            busy_lock = lock_directory / 'BUSY.lock'
            ready = multiprocessing.Event()
            release = multiprocessing.Event()
            locker = multiprocessing.Process(
                target=hold_lock, args=(busy_lock, ready, release)
            )
            locker.start()
            self.assertTrue(ready.wait(timeout=5), 'fixture did not acquire the device lock')
            try:
                pool = simulator.SimulatorPool(
                    simctl=simctl, lock_directory=lock_directory
                )
                with pool.lease('Onboarding') as udid:
                    self.assertEqual(udid, 'CREATED')
                    self.assertEqual(simctl.device('BUSY')['name'], 'Lody Send Verify')
                    self.assertEqual(simctl.device('BUSY')['state'], 'Shutdown')
                    self.assertEqual(
                        simctl.device('CREATED')['name'], 'Lody Onboarding Verify'
                    )
            finally:
                release.set()
                locker.join(timeout=5)
                if locker.is_alive():
                    locker.kill()
                    locker.join()

    def test_a_failed_boot_is_shut_down_before_releasing_the_lock(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'BROKEN',
                        'name': 'Lody Broken Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory, fail_on='bootstatus')

        with tempfile.TemporaryDirectory() as lock_directory:
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=Path(lock_directory)
            )
            with self.assertRaises(subprocess.CalledProcessError):
                with pool.lease('Broken'):
                    self.fail('lease must not start after bootstatus fails')

            self.assertEqual(simctl.device('BROKEN')['state'], 'Shutdown')

    def test_fresh_boot_allows_slow_data_migration(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'SLOW-MIGRATION',
                        'name': 'Lody Slow Migration Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory, minimum_boot_timeout=180)

        with tempfile.TemporaryDirectory() as lock_directory:
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=Path(lock_directory)
            )
            try:
                with pool.lease('Slow Migration') as udid:
                    self.assertEqual(udid, 'SLOW-MIGRATION')
            except subprocess.TimeoutExpired as error:
                self.fail(f'bootstatus timeout was too short: {error.timeout}')

    def test_a_failed_release_surfaces_the_error_and_unlocks_for_recovery(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'SHUTDOWN-FAILURE',
                        'name': 'Lody Shutdown Failure Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory, returncode_on='shutdown')

        with tempfile.TemporaryDirectory() as directory:
            lock_directory = Path(directory)
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=lock_directory
            )
            lease = pool.lease('Shutdown Failure')
            with self.assertRaises(subprocess.CalledProcessError):
                with lease:
                    pass

            with (lock_directory / 'SHUTDOWN-FAILURE.lock').open('a+') as lock_file:
                fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(
                (lock_directory / 'SHUTDOWN-FAILURE.managed').exists()
            )

    def test_release_failure_is_not_hidden_by_an_unrelated_caller_exception(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'AMBIENT-EXCEPTION',
                        'name': 'Lody Ambient Exception Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory, returncode_on='shutdown')

        with tempfile.TemporaryDirectory() as lock_directory:
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=Path(lock_directory)
            )
            try:
                raise RuntimeError('unrelated caller error')
            except RuntimeError:
                with self.assertRaises(subprocess.CalledProcessError):
                    with pool.lease('Ambient Exception'):
                        pass

    def test_release_accepts_a_device_the_wrapped_command_already_shut_down(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'ALREADY-SHUTDOWN',
                        'name': 'Lody Already Shutdown Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as directory:
            lock_directory = Path(directory)
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=lock_directory
            )
            try:
                with pool.lease('Already Shutdown') as udid:
                    simctl.device(udid)['state'] = 'Shutdown'
            except subprocess.CalledProcessError as error:
                self.fail(f'already-shutdown release was rejected: {error}')

            self.assertFalse(
                (lock_directory / 'ALREADY-SHUTDOWN.managed').exists()
            )

    def test_command_receives_the_leased_udid_and_returns_its_exit_code(self):
        simulator = load_simulator_module()
        self.assertTrue(
            hasattr(simulator, 'run_with_simulator'), 'run_with_simulator is missing'
        )
        inventory = {
            'devices': {
                'com.apple.CoreSimulator.SimRuntime.iOS-27-0': [
                    {
                        'udid': 'COMMAND',
                        'name': 'Lody Command Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro',
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)

        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'udid.txt'
            pool = simulator.SimulatorPool(
                simctl=simctl, lock_directory=Path(directory) / 'locks'
            )
            exit_code = simulator.run_with_simulator(
                pool,
                'Command',
                [
                    sys.executable,
                    '-c',
                    (
                        'import os, pathlib; '
                        'pathlib.Path(os.environ["OUTPUT"]).write_text('
                        'os.environ["LODY_VERIFY_UDID"]); '
                        'raise SystemExit(7)'
                    ),
                ],
                environment={'OUTPUT': str(output)},
            )

            self.assertEqual(exit_code, 7)
            self.assertEqual(output.read_text(), 'COMMAND')
            self.assertEqual(simctl.device('COMMAND')['state'], 'Shutdown')

class VerifyEntryPointTests(unittest.TestCase):
    def test_verify_commands_do_not_require_a_manually_supplied_udid(self):
        scripts = [
            MODULE_PATH.with_name('e2e') / 'selfhost_e2e.py',
            MODULE_PATH.with_name('ui') / 'run.py',
        ]

        for script in scripts:
            with self.subTest(script=script.name):
                result = subprocess.run(
                    [sys.executable, str(script), '--help'],
                    check=True,
                    capture_output=True,
                    text=True,
                    # Python 3.14 argparse colours help when FORCE_COLOR is set, even into a pipe.
                    env={**os.environ, 'PYTHON_COLORS': '0'},
                )
                self.assertIn('[--udid UDID]', result.stdout)


class FastInfraTests(unittest.TestCase):
    def test_ensure_root_ca_trusted_reboots_once_and_caches_marker(self):
        simulator = load_simulator_module()
        calls = []

        def fake_simctl(*args, check=True, timeout=120):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, '', '')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ca = root / 'rootCA.pem'
            ca.write_text('---FAKE CA---\n')
            markers = root / 'markers'

            first = simulator.ensure_root_ca_trusted('UDID-1', ca, simctl=fake_simctl, marker_dir=markers)
            self.assertTrue(first['trusted'])
            self.assertTrue(first['rebooted'])
            self.assertEqual(
                calls,
                [
                    ('keychain', 'UDID-1', 'add-root-cert', str(ca.resolve())),
                    ('shutdown', 'UDID-1'),
                    ('boot', 'UDID-1'),
                    ('bootstatus', 'UDID-1', '-b'),
                ],
            )

            calls.clear()
            second = simulator.ensure_root_ca_trusted('UDID-1', ca, simctl=fake_simctl, marker_dir=markers)
            self.assertTrue(second['trusted'])
            self.assertFalse(second['rebooted'])
            self.assertEqual(calls, [])

    @staticmethod
    def _pem_from_der(der_bytes):
        body = base64.encodebytes(der_bytes).decode('ascii')
        return f'-----BEGIN CERTIFICATE-----\n{body}-----END CERTIFICATE-----\n'.encode('ascii')

    @staticmethod
    def _write_trust_store(db_path, rows, *, include_sha256=True):
        db_path.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(db_path)) as conn:
            conn.execute('DROP TABLE IF EXISTS tsettings')
            if include_sha256:
                conn.execute('CREATE TABLE tsettings (sha256 BLOB, data BLOB)')
                conn.executemany(
                    'INSERT INTO tsettings (sha256, data) VALUES (?, ?)',
                    [(hashlib.sha256(der).digest(), der) for der in rows],
                )
            else:
                conn.execute('CREATE TABLE tsettings (data BLOB)')
                conn.executemany('INSERT INTO tsettings (data) VALUES (?)', [(der,) for der in rows])
            conn.commit()

    def test_ensure_root_ca_trusted_checks_trust_store_and_recovers_after_erase(self):
        simulator = load_simulator_module()
        calls = []
        der = b'\x30\x03\x01\x01\x00'
        pem = self._pem_from_der(der)

        def fake_simctl(*args, check=True, timeout=120):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, '', '')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ca = root / 'rootCA.pem'
            ca.write_bytes(pem)
            markers = root / 'markers'
            devices = root / 'devices'
            udid = 'UDID-REAL-1'
            device_dir = devices / udid
            trust_store = device_dir / 'data/private/var/protected/trustd/private/TrustStore.sqlite3'
            self._write_trust_store(trust_store, [der])

            first = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(first['rebooted'])
            self.assertEqual(len(calls), 4)

            # Matching cert still present in TrustStore -> cache hit.
            calls.clear()
            second = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertFalse(second['rebooted'])
            self.assertEqual(calls, [])

            # Inject a stale hash to verify invalidation prunes all stale entries.
            marker_file = markers / f'{udid}.trusted-cas.json'
            ca_hash = hashlib.sha256(pem).hexdigest()
            marker_file.write_text(json.dumps(['stale-hash', ca_hash]))

            # Simulate `simctl erase` recreating TrustStore with empty tsettings.
            self._write_trust_store(trust_store, [])
            calls.clear()
            after_empty = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(after_empty['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))
            self.assertEqual(json.loads(marker_file.read_text()), [ca_hash])

            # Simulate `simctl erase` removing data/ completely.
            marker_file.write_text(json.dumps(['stale-hash', ca_hash]))
            shutil.rmtree(device_dir / 'data')
            calls.clear()
            after_wipe = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(after_wipe['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))
            self.assertEqual(json.loads(marker_file.read_text()), [ca_hash])

    def test_ensure_root_ca_trusted_supports_legacy_data_column_multi_cert_and_corrupt_db(self):
        simulator = load_simulator_module()
        calls = []
        der_a = b'\x30\x03\x01\x01\x01'
        der_b = b'\x30\x03\x01\x01\x02'

        def fake_simctl(*args, check=True, timeout=120):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, '', '')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            markers = root / 'markers'
            devices = root / 'devices'
            udid = 'UDID-LEGACY-1'
            legacy_store = devices / udid / 'data/Library/Keychains/TrustStore.sqlite3'
            ca = root / 'bundle.pem'
            ca.write_bytes(self._pem_from_der(der_a) + self._pem_from_der(der_b))

            # Seed marker directly to test TrustStore validation paths.
            markers.mkdir(parents=True)
            ca_hash = hashlib.sha256(ca.read_bytes()).hexdigest()
            (markers / f'{udid}.trusted-cas.json').write_text(json.dumps([ca_hash]))

            # Legacy DB with only `data` column and both certs -> cache hit.
            self._write_trust_store(legacy_store, [der_a, der_b], include_sha256=False)
            res = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertFalse(res['rebooted'])
            self.assertEqual(calls, [])

            # Missing one cert from a multi-cert PEM -> fail closed and re-trust.
            self._write_trust_store(legacy_store, [der_a], include_sha256=False)
            calls.clear()
            res = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(res['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))

            # Corrupt/unreadable TrustStore.sqlite3 -> fail closed and re-trust.
            legacy_store.write_bytes(b'not a sqlite database')
            calls.clear()
            res = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(res['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))

    def test_ensure_root_ca_trusted_supports_raw_der_cert(self):
        simulator = load_simulator_module()
        calls = []
        der = b'\x30\x05\x02\x01\x01\x05\x00'

        def fake_simctl(*args, check=True, timeout=120):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, '', '')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            markers = root / 'markers'
            devices = root / 'devices'
            udid = 'UDID-DER-1'
            trust_store = devices / udid / 'data/private/var/protected/trustd/private/TrustStore.sqlite3'
            ca = root / 'rootCA.cer'
            ca.write_bytes(der)
            self._write_trust_store(trust_store, [der])

            markers.mkdir(parents=True)
            ca_hash = hashlib.sha256(der).hexdigest()
            (markers / f'{udid}.trusted-cas.json').write_text(json.dumps([ca_hash]))

            hit = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertFalse(hit['rebooted'])
            self.assertEqual(calls, [])

            self._write_trust_store(trust_store, [b'\x30\x03\x01\x01\x09'])
            miss = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(miss['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))

    def test_ensure_root_ca_trusted_fails_closed_on_unparseable_ca_even_with_unrelated_cert(self):
        simulator = load_simulator_module()
        calls = []

        def fake_simctl(*args, check=True, timeout=120):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0, '', '')

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            markers = root / 'markers'
            devices = root / 'devices'
            udid = 'UDID-UNPARSEABLE-1'
            trust_store = devices / udid / 'data/private/var/protected/trustd/private/TrustStore.sqlite3'
            ca_bytes = b'---NOT A VALID PEM OR DER CERT---\n'
            ca = root / 'unparseable.pem'
            ca.write_bytes(ca_bytes)
            self._write_trust_store(trust_store, [b'\x30\x03\x01\x01\x09'])

            markers.mkdir(parents=True)
            (markers / f'{udid}.trusted-cas.json').write_text(
                json.dumps([hashlib.sha256(ca_bytes).hexdigest()])
            )

            res = simulator.ensure_root_ca_trusted(
                udid, ca, simctl=fake_simctl, marker_dir=markers, devices_dir=devices
            )
            self.assertTrue(res['rebooted'])
            self.assertEqual(calls[0], ('keychain', udid, 'add-root-cert', str(ca.resolve())))

    def test_snapshot_and_restore_app_data_preserves_metadata_and_resets_files(self):
        simulator = load_simulator_module()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            container = root / 'container'
            (container / 'Library' / 'Preferences').mkdir(parents=True)
            (container / 'Library' / 'Preferences' / 'prefs.plist').write_text('clean')
            (container / '.com.apple.mobile_container_manager.metadata.plist').write_text('meta-current')
            snapshot = root / 'snap'

            def fake_simctl(*args, check=True, timeout=120):
                if args[:3] == ('spawn', 'UDID-1', 'launchctl'):
                    return subprocess.CompletedProcess(args, 0, '-\t0\tUIKitApplication:ai.lody.mobile[0]\n', '')
                if args[:4] == ('get_app_container', 'UDID-1', 'ai.lody.mobile', 'data'):
                    return subprocess.CompletedProcess(args, 0, f'{container}\n', '')
                raise AssertionError(f'Unexpected simctl: {args}')

            def portable_copy(cmd, **kwargs):
                # Emulate cp -cR in temp dir tests even on non-APFS environments.
                import shutil
                sources = cmd[2:-1]
                dest = Path(cmd[-1])
                if len(sources) == 1 and not dest.exists():
                    shutil.copytree(sources[0], dest)
                else:
                    for src in sources:
                        s = Path(src)
                        target = dest / s.name
                        if s.is_dir():
                            shutil.copytree(s, target)
                        else:
                            shutil.copy2(s, target)
                return subprocess.CompletedProcess(cmd, 0, '', '')

            snap_res = simulator.snapshot_app_data(
                'UDID-1', 'ai.lody.mobile', snapshot_dir=snapshot, simctl=fake_simctl, copy_runner=portable_copy
            )
            self.assertIn('elapsedMs', snap_res)

            (container / 'Library' / 'Preferences' / 'prefs.plist').write_text('dirty')
            (container / 'Documents').mkdir()
            (container / 'Documents' / 'extra.txt').write_text('stale')

            restore_res = simulator.restore_app_data(
                'UDID-1', 'ai.lody.mobile', snapshot_dir=snapshot, simctl=fake_simctl, copy_runner=portable_copy
            )
            self.assertIn('elapsedMs', restore_res)
            self.assertEqual((container / 'Library' / 'Preferences' / 'prefs.plist').read_text(), 'clean')
            self.assertFalse((container / 'Documents').exists())
            self.assertEqual((container / '.com.apple.mobile_container_manager.metadata.plist').read_text(), 'meta-current')

    def test_keep_booted_lease_reuses_warm_simulator_without_reboot(self):
        simulator = load_simulator_module()
        inventory = {
            'devices': {
                simulator.RUNTIME: [
                    {
                        'udid': 'WARM-1',
                        'name': 'Lody Selfhost E2E Verify',
                        'state': 'Shutdown',
                        'isAvailable': True,
                        'deviceTypeIdentifier': simulator.DEVICE_TYPES['iphone'],
                    }
                ]
            }
        }
        simctl = FakeSimctl(inventory)
        with tempfile.TemporaryDirectory() as directory:
            pool = simulator.SimulatorPool(simctl=simctl, lock_directory=Path(directory) / 'locks')
            with pool.lease('Selfhost E2E', keep_booted=True) as udid:
                self.assertEqual(udid, 'WARM-1')
                self.assertEqual(simctl.device('WARM-1')['state'], 'Booted')
            self.assertEqual(simctl.device('WARM-1')['state'], 'Booted')

            # Second warm lease reuses already-booted device without shutting it down.
            simctl_calls = []
            orig_call = simctl.__call__
            def recording(*args, **kwargs):
                simctl_calls.append(args)
                return orig_call(*args, **kwargs)
            pool.simctl = recording
            with pool.lease('Selfhost E2E', keep_booted=True) as udid:
                self.assertEqual(udid, 'WARM-1')
            self.assertNotIn(('shutdown', 'WARM-1'), simctl_calls)
            self.assertNotIn(('boot', 'WARM-1'), simctl_calls)


if __name__ == '__main__':
    unittest.main()
