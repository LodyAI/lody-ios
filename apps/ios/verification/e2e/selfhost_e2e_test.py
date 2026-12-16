"""Unit tests for the selfhost_e2e driver (config resolution, launch guardrails, AX predicates)."""

import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

E2E_PATH = Path(__file__).with_name('selfhost_e2e.py')


def load_e2e():
    spec = importlib.util.spec_from_file_location('lody_selfhost_e2e', E2E_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SelfhostE2EConfigTests(unittest.TestCase):
    def test_resolves_ready_file_and_relative_ca_path_with_cli_overrides(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ca = root / 'certs/rootCA.pem'
            ca.parent.mkdir(parents=True)
            ca.write_text('CA')
            ready = root / 'ready.json'
            ready.write_text(
                json.dumps(
                    {
                        'backendUrl': 'https://127.0.0.1:18443/',
                        'caPath': 'certs/rootCA.pem',
                        'credentials': {'email': 'ready@lody.local', 'password': 'pw1'},
                    }
                )
            )
            args = e2e.build_parser().parse_args(['--ready-file', str(ready), '--email', 'cli@lody.local'])
            cfg = e2e.resolve_run_config(args)
            self.assertEqual(cfg['backend'], 'https://127.0.0.1:18443')
            self.assertEqual(cfg['convexUrl'], 'https://127.0.0.1:18443')
            self.assertEqual(cfg['convexSiteUrl'], 'https://127.0.0.1:18443')
            self.assertEqual(cfg['cfWorkerUrl'], 'https://127.0.0.1:18443')
            self.assertEqual(cfg['stateUrl'], 'https://127.0.0.1:18443/__state')
            self.assertEqual(cfg['caPath'], str(ca.resolve()))
            self.assertEqual(cfg['email'], 'cli@lody.local')
            self.assertEqual(cfg['password'], 'pw1')

    def test_resolves_mobile_selfhost_server_ready_file_schema(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            ca = root / 'ca-cert.pem'
            ca.write_text('CA')
            ready = root / 'ready.json'
            ready.write_text(
                json.dumps(
                    {
                        'ready': True,
                        'httpsOrigin': 'https://127.0.0.1:18443',
                        'wsOrigin': 'wss://127.0.0.1:18443',
                        'caCertPath': str(ca),
                        'testAccount': {'email': 'e2e@lody.local', 'password': 'pw-selfhost', 'userId': 'u1'},
                    }
                )
            )
            args = e2e.build_parser().parse_args(['--ready-file', str(ready)])
            cfg = e2e.resolve_run_config(args)
            self.assertEqual(cfg['backend'], 'https://127.0.0.1:18443')
            self.assertEqual(cfg['caPath'], str(ca.resolve()))
            self.assertEqual(cfg['email'], 'e2e@lody.local')
            self.assertEqual(cfg['password'], 'pw-selfhost')

    def test_mobile_server_origins_and_cli_precedence(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory:
            ready = Path(directory) / 'ready.json'
            public = 'https://localhost:18443'
            flags = ['--ready-file', str(ready), '--email', 'a@b.c', '--password', 'x']
            for split in (False, True):
                site = 'https://localhost:18444' if split else public
                worker = 'https://localhost:18445' if split else public
                ready.write_text(json.dumps({
                    'ready': True, 'httpsOrigin': public, 'convexUrl': public,
                    'siteUrl': site, 'workerUrl': worker,
                }))
                cfg = e2e.resolve_run_config(e2e.build_parser().parse_args(flags))
                self.assertEqual((cfg['convexUrl'], cfg['convexSiteUrl'], cfg['cfWorkerUrl']), (public, site, worker))
                self.assertEqual(cfg['stateUrl'], public + '/__state')

            overrides = ['--convex-url', site, '--convex-site-url', worker, '--cf-worker-url', public]
            cfg = e2e.resolve_run_config(e2e.build_parser().parse_args(flags + overrides))
            self.assertEqual((cfg['convexUrl'], cfg['convexSiteUrl'], cfg['cfWorkerUrl']), (site, worker, public))
            ready.write_text(json.dumps({'convexUrl': public, 'workerUrl': 'http://localhost:18445'}))
            with self.assertRaisesRegex(ValueError, 'CF_WORKER_URL'):
                e2e.resolve_run_config(e2e.build_parser().parse_args(flags))

    def test_rejects_non_https_backend(self):
        e2e = load_e2e()
        args = e2e.build_parser().parse_args(
            ['--backend', 'http://127.0.0.1:18443', '--email', 'a@b.c', '--password', 'x']
        )
        with self.assertRaises(ValueError):
            e2e.resolve_run_config(args)


class SelfhostLaunchAndPredicatesTests(unittest.TestCase):
    def test_reset_only_accepts_an_interrupted_signout_if_onboarding_returned(self):
        e2e = load_e2e()
        ui = Mock()
        ui.tap_id.side_effect = subprocess.CalledProcessError(1, ['axe', 'tap'])
        ui.state.return_value = [{'AXUniqueId': 'onboarding-sheet'}]
        e2e._sign_out_via_settings(ui)
        ui.invalidate_axe.assert_called_once()
        ui.state.return_value = []
        with self.assertRaises(subprocess.CalledProcessError):
            e2e._sign_out_via_settings(ui)

    def test_launch_real_app_never_passes_ui_verify_and_requires_rust_linked_for_rust_engine(self):
        e2e = load_e2e()
        with (
            patch.object(e2e.sim_tool, 'terminate_app'),
            patch.object(e2e.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, 'ai.lody.mobile: 123\n', '')) as run,
        ):
            e2e.launch_real_app('UDID-1', 'webview')
            cmd, env = run.call_args.args[0], run.call_args.kwargs['env']
            self.assertNotIn('--ui-verify', cmd)
            self.assertIn('-UITestDisableAnimations', cmd)
            self.assertEqual(env['SIMCTL_CHILD_LODY_USE_RUST_RUNTIME'], '0')
            self.assertNotIn('SIMCTL_CHILD_LODY_E2E_REQUIRE_RUST_LINKED', env)
            self.assertNotIn('SIMCTL_CHILD_LODY_E2E_FORBID_WEBVIEW', env)
            detail = e2e.launch_real_app('UDID-1', 'rust')
            self.assertTrue(detail['webViewForbidden'])
            cmd, env = run.call_args.args[0], run.call_args.kwargs['env']
            self.assertNotIn('--ui-verify', cmd)
            self.assertIn('-UITestDisableAnimations', cmd)
            self.assertEqual(env['SIMCTL_CHILD_LODY_USE_RUST_RUNTIME'], '1')
            self.assertEqual(env['SIMCTL_CHILD_LODY_E2E_REQUIRE_RUST_LINKED'], '1')
            self.assertEqual(env['SIMCTL_CHILD_LODY_E2E_FORBID_WEBVIEW'], '1')
            self.assertNotIn('SIMCTL_CHILD_LODY_E2E_SESSION_STATUS', env)
            e2e.launch_real_app('UDID-1', 'rust', session_status=True)
            self.assertEqual(run.call_args.kwargs['env']['SIMCTL_CHILD_LODY_E2E_SESSION_STATUS'], '1')
            self.assertNotIn('--ui-verify', run.call_args.args[0])

    def test_failed_termination_cannot_pass_as_a_restart(self):
        e2e = load_e2e()
        with patch.object(e2e.sim_tool, 'run_simctl', side_effect=RuntimeError('terminate failed')) as terminate, \
                patch.object(e2e.subprocess, 'run') as launch:
            with self.assertRaisesRegex(RuntimeError, 'terminate failed'):
                e2e.launch_real_app('UDID-1', 'rust', require_termination=True)
            terminate.assert_called_once_with('terminate', 'UDID-1', e2e.BUNDLE_ID)
            launch.assert_not_called()

    def test_rust_startup_needs_both_gates_and_a_current_ready_event(self):
        e2e = load_e2e()
        gates = 'Rust runtime linked=1 forbidWebView=1 webViews=0 issuer=https://127.0.0.1:18443'
        ready = 'RustRuntimeBackend state=live reason=rust_ready generation=1 webViews=0'
        self.assertFalse(e2e.rust_startup_evidence([ready]))
        self.assertFalse(e2e.rust_startup_evidence([gates]))
        self.assertFalse(e2e.rust_startup_evidence([gates, ready, 'RustRuntimeBackend state=offline reason=rust_degraded']))
        self.assertTrue(e2e.rust_startup_evidence([gates, ready]))
        self.assertFalse(e2e.rust_startup_evidence([gates, ready, gates]))
        for error in ('WriterNotBound', 'e2ee_attachment_unavailable', 'upstream_unavailable'):
            with self.subTest(error=error), self.assertRaises(AssertionError):
                e2e.rust_startup_evidence([gates, ready, error])
        with self.assertRaises(AssertionError):
            e2e.rust_startup_evidence([gates, ready, 'WKWebView instantiated count=1'])
        with self.assertRaises(AssertionError):
            e2e.rust_startup_evidence(['RustRuntimeBackend state=failed reason=upstream_unavailable'])

    def test_is_home_visible_requires_onboarding_dismissed(self):
        e2e = load_e2e()
        # Home exists underneath OnboardingController; must not report Home visible until onboarding-sheet is gone.
        with_sheet = [
            {'AXUniqueId': 'home'},
            {'AXUniqueId': 'home-chat-list'},
            {'AXUniqueId': 'onboarding-sheet'},
        ]
        self.assertFalse(e2e.is_home_visible(with_sheet))
        home_only = [
            {'AXUniqueId': 'home'},
            {'AXUniqueId': 'home-chat-list'},
        ]
        self.assertTrue(e2e.is_home_visible(home_only))

    def test_dismiss_system_alert_taps_localized_allow_button(self):
        e2e = load_e2e()
        items = [
            {'AXUniqueId': 'SBSwitcherWindow:Main', 'type': 'Group'},
            {'type': 'Sheet', 'AXLabel': '“Lody”想给你发送通知'},
            {'type': 'Button', 'AXLabel': '不允许', 'frame': {'x': 57, 'y': 473, 'width': 140, 'height': 48}},
            {'type': 'Button', 'AXLabel': '允许', 'frame': {'x': 205, 'y': 473, 'width': 140, 'height': 48}},
        ]

        class FakeUI:
            def __init__(self):
                self.tapped = []

            def tap_frame(self, frame, **kwargs):
                self.tapped.append((frame, kwargs))

        ui = FakeUI()
        self.assertTrue(e2e.dismiss_system_alert_if_present(ui, items))
        self.assertEqual(ui.tapped[0][0], {'x': 205, 'y': 473, 'width': 140, 'height': 48})

    def test_backend_requires_two_exact_messages_in_one_unambiguous_session(self):
        e2e = load_e2e()
        user = {'id': 'one', 'title': 'nonce', 'latestUserText': 'nonce'}
        assistant = {'id': 'two', 'latestAssistantText': 'Echo: nonce'}
        pair = {**user, **assistant}
        def match(rows, sid=None):
            return e2e.matching_session({'body': {'sessions': rows}}, 'nonce', sid)
        self.assertIsNone(match([user, assistant]))
        self.assertIsNone(match([dict(pair, latestAssistantText='Echo: nonce-extra')]))
        self.assertIsNone(match([dict(pair, latestUserText='Nonce')]))
        self.assertIsNone(match([pair], 'one'))
        self.assertIsNone(match([pair, dict(pair, id='three')]))
        self.assertEqual(match([pair], 'two'), 'two')

    def test_rust_chat_relaunch_needs_own_pid_gates_and_session(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory, patch.object(e2e, 'collect_simulator_log'):
            ui = Mock(output=Path(directory))
            launch = {'stdout': 'ai.lody.mobile: 42'}
            lines = ['Rust runtime linked=1 forbidWebView=1 webViews=0 issuer=https://127.0.0.1',
                     'RustRuntimeBackend state=live reason=rust_ready generation=1 webViews=0',
                     'Rust openSession succeeded', 'Rust session decoded synced=true bytes=200']
            def verify(current):
                log = [f'Lody[41:1] {line}' for line in lines] + [f'Lody[42:1] {line}' for line in current]
                (ui.output / 'simulator.log').write_text('\n'.join(log))
                return e2e.verify_rust_chat(ui, launch, '', 0)
            for i in range(len(lines)):
                with self.assertRaises(AssertionError):
                    verify(lines[:i] + lines[i + 1:])
            with self.assertRaises(AssertionError):
                verify(lines + ['WKWebView instantiated count=1'])
            self.assertEqual(verify(lines)['pid'], 42)

    def test_rust_writes_must_succeed_after_tapping_send(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory, patch.object(e2e, 'collect_simulator_log'):
            ui = Mock(output=Path(directory))
            launch = {'stdout': 'ai.lody.mobile: 42'}
            before = '2026-01-01 08:00:00.000'
            after = '2026-01-01 08:00:02.000'
            startup = ['Rust runtime linked=1 forbidWebView=1 webViews=0 issuer=https://127.0.0.1',
                       'RustRuntimeBackend state=live reason=rust_ready generation=1 webViews=0',
                       'Rust machinePresence state=live online=1']
            writes = ['Rust createSession decoded state=created webViews=0', 'Rust openSession succeeded',
                      'Rust sendTurn decoded state=accepted webViews=0', 'Rust session decoded synced=true bytes=200']

            def verify(current):
                lines = [f'{before} Df Lody[42:1] {line}' for line in startup + writes]
                lines.extend(f'{after} Df Lody[42:1] {line}' for line in current)
                (ui.output / 'simulator.log').write_text('\n'.join(lines))
                return e2e.verify_rust_chat(ui, launch, before, 0, created=True, sent_after=after)

            for invalid in (writes[1:], writes[:-1], [line.replace('accepted', 'queued') for line in writes],
                            writes + ['Rust sendTurn failed [unsupported_method]']):
                with self.assertRaises(AssertionError):
                    verify(invalid)
            self.assertEqual(verify(writes)['pid'], 42)

    def test_history_requires_both_exact_bubbles_from_the_same_turn(self):
        e2e = load_e2e()
        user = {'AXUniqueId': 'u-1:user', 'AXLabel': 'nonce'}
        answer = {'AXUniqueId': 'assistant-u-1:text', 'AXLabel': 'Echo: nonce'}
        for unrelated in (
            {'AXUniqueId': 'chat-navigation-title', 'AXLabel': 'Echo: nonce'},
            dict(answer, AXUniqueId='assistant-u-2:text'),
            dict(answer, AXLabel='Echo: nonce-extra'),
        ):
            self.assertIsNone(e2e.history_bubbles([user, unrelated], 'nonce'))
        self.assertIsNone(e2e.history_bubbles([answer], 'nonce'))
        self.assertEqual(e2e.history_bubbles([user, answer], 'nonce'),
                         {'user': 'u-1:user', 'assistant': 'assistant-u-1:text'})

    def test_first_session_row_ignores_springboard_card_and_page_group(self):
        e2e = load_e2e()
        springboard_items = [
            {'AXUniqueId': 'SBSwitcherWindow:Main', 'type': 'Group', 'frame': {'x': 0, 'y': 0, 'width': 402, 'height': 874}},
            {'AXUniqueId': 'card:ai.lody.mobile:sceneID:ai.lody.mobile-default', 'type': 'Group', 'frame': {'x': 0, 'y': 0, 'width': 402, 'height': 874}},
        ]
        self.assertIsNone(e2e._first_session_row(springboard_items))
        loading_home_items = [
            {'AXUniqueId': 'LodyKit.LodyPage', 'type': 'Group', 'frame': {'x': 0, 'y': 0, 'width': 402, 'height': 874}},
            {'AXUniqueId': 'sess-123', 'type': 'Button', 'frame': {'x': 16, 'y': 140, 'width': 370, 'height': 64}},
        ]
        self.assertEqual(e2e._first_session_row(loading_home_items)['AXUniqueId'], 'sess-123')


class SelfhostEvidenceTests(unittest.TestCase):
    def test_all_scenarios_parse_and_reject_incomplete_evidence_options(self):
        e2e = load_e2e()
        args = [sys.executable, str(E2E_PATH), '--', '--dry-run', '--engine', 'rust',
                '--backend', 'https://127.0.0.1:8001', '--convex-site-url', 'https://127.0.0.1:8002',
                '--cf-worker-url', 'https://127.0.0.1:8003', '--split-origins', '--audit-dir', '.',
                '--email', 'test@example.org', '--password', 'secret']
        extras = {'e2ee-create': ['--pair-cli', './test-cli'], 'e2ee-files': ['--session-id', 's'],
                  'rust-history': ['--session-id', 's', '--nonce', 'prompt']}
        for name in ('login-smoke', 'chat-roundtrip', *e2e.RUST_SCENARIOS):
            with self.subTest(scenario=name):
                result = subprocess.run(args + ['--scenario', name] + extras.get(name, []),
                                        capture_output=True, text=True, check=True)
                self.assertNotIn('secret', result.stdout + result.stderr)
                self.assertEqual(json.loads(result.stdout)['resetApp'], name == 'plaintext')
        for invalid in (['--engine', 'webview'], ['--cf-worker-url', 'https://127.0.0.1:8001'],
                        ['--scenario', 'e2ee-files'], ['--scenario', 'e2ee-create'],
                        ['--scenario', 'e2ee-chat', '--reset-app'], ['--reply-timeout', 'nan']):
            with self.subTest(options=invalid):
                self.assertEqual(subprocess.run(args + invalid, capture_output=True).returncode, 2)

    def test_listener_evidence_excludes_health_checks_and_rejects_site_misrouting(self):
        e2e = load_e2e()
        config = dict(convexUrl='https://localhost:1', convexSiteUrl='https://localhost:2',
                      cfWorkerUrl='https://localhost:3')
        rows = [dict(port=i, path=path, status=200) for i, path in
                enumerate(['/api/query', '/api/auth/token', '/ds/lody-ec/ws'], 1)]
        self.assertEqual(e2e.check_listeners(rows, config)['siteE2EE'], 0)
        with self.assertRaises(AssertionError):
            e2e.check_listeners(rows[1:] + [dict(port=1, path='/__state', status=200)], config)
        for path, status in [('/api/auth/token', 403), ('/api/auth/token', 410), ('/api/mutation', 200),
                             ('/ds/lody-ec/ws', 200), ('/api/%652ee', 200)]:
            with self.subTest(path=path, status=status), self.assertRaises(AssertionError):
                e2e.check_listeners(rows + [dict(port=2, path=path, status=status)], config)

    def test_file_download_must_match_worker_session_size_and_ciphertext(self):
        e2e = load_e2e()
        prefix = '/api/workspaces/w/session-encrypted-files/'
        upload = dict(port=3, method='POST', status=200, path=prefix + 'upload', bytes=55, sha256='digest')
        download = dict(upload, method='GET', path=prefix + 's/digest')
        self.assertEqual(e2e.attachment_digest([upload, download], 3, 'w', 's', 39), 'digest')
        for change in [dict(port=2), dict(bytes=39), dict(path=prefix + 'other/digest'), dict(sha256='other')]:
            self.assertIsNone(e2e.attachment_digest([upload, dict(download, **change)], 3, 'w', 's', 39))

    def test_canary_fails_on_plaintext_in_wal_body_or_missing_capture(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = e2e.build_parser().parse_args(['--audit-dir', directory])
            state = dict(canaryViolationCount=0, canaryViolations=[], agent=dict(acpEventLogPath=str(root / 'events')))
            for name in ('riverrun.sqlite', 'mailbox-test.sqlite'):
                (root / name).write_bytes(b'example')
            log = root / 'access.jsonl'
            def capture(data):
                digest = hashlib.sha256(data).hexdigest()
                log.write_text(json.dumps(dict(sha256=digest)) + '\n')
                (root / (digest + '.bin')).write_bytes(data)
            def scan():
                return e2e.scan_wire(args, state, 0, ['secret'])
            capture(b'ciphertext')
            self.assertEqual(scan()['plaintextBytes'], 0)
            wal = root / 'riverrun.sqlite-wal'
            wal.write_bytes(b'\x00secret\xff')
            with self.assertRaisesRegex(AssertionError, 'Plaintext'):
                scan()
            wal.unlink()
            capture(b'secret')
            with self.assertRaisesRegex(AssertionError, 'Plaintext'):
                scan()
            log.write_text(json.dumps(dict(sha256='a' * 64)))
            with self.assertRaises(FileNotFoundError):
                scan()


if __name__ == '__main__':
    unittest.main()
