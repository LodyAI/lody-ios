"""Unit tests for the selfhost_e2e driver (config resolution, launch guardrails, AX predicates)."""

from contextlib import closing
import hashlib
import importlib.util
import json
from pathlib import Path
import sqlite3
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
            {'AXUniqueId': 'home-bottom-pill', 'type': 'Group', 'frame': {'x': 16, 'y': 790, 'width': 240, 'height': 54}},
            {'AXUniqueId': 'home-navigation-menu', 'type': 'Group', 'frame': {'x': 16, 'y': 500, 'width': 268, 'height': 300}},
            {'AXUniqueId': 'home-menu-customize', 'type': 'Button', 'frame': {'x': 230, 'y': 510, 'width': 44, 'height': 44}},
            {'AXUniqueId': 'home-menu-item-today', 'type': 'Button', 'frame': {'x': 16, 'y': 640, 'width': 268, 'height': 48}},
            {'AXUniqueId': 'sess-123', 'type': 'Button', 'frame': {'x': 16, 'y': 140, 'width': 370, 'height': 64}},
        ]
        self.assertEqual(e2e._first_session_row(loading_home_items)['AXUniqueId'], 'sess-123')

    def _make_fake_ui(self, states):
        class FakeUI:
            def __init__(self, snapshots):
                self.snapshots = list(snapshots)
                self.index = 0
                self.taps = []
                self.frames = []
                self.waited_ids = []

            def state(self):
                return self.snapshots[min(self.index, len(self.snapshots) - 1)]

            def wait(self, predicate, message, timeout=30):
                while self.index < len(self.snapshots):
                    result = predicate(self.snapshots[self.index])
                    self.index += 1
                    if result:
                        return result
                raise AssertionError(message)

            def element(self, identifier, timeout=30):
                self.waited_ids.append(identifier)
                return self.wait(
                    lambda items: next((i for i in items if i.get('AXUniqueId') == identifier), None),
                    f'Missing {identifier}',
                    timeout=timeout,
                )

            def tap_id(self, identifier, **kwargs):
                self.taps.append((identifier, kwargs))

            def tap_frame(self, frame, **kwargs):
                self.frames.append((frame, kwargs))

        return FakeUI(states)

    def test_open_home_tab_taps_pinned_tab_directly(self):
        e2e = load_e2e()
        ui = self._make_fake_ui([[{'AXUniqueId': 'home-tab-today'}, {'AXUniqueId': 'home-tab-more'}]])
        e2e.open_home_tab(ui, 'today', post_delay='.4', timeout=5.0)
        self.assertEqual(ui.taps, [('home-tab-today', {'post_delay': '.4'})])
        self.assertEqual(ui.waited_ids, [])

    def test_open_home_tab_opens_more_menu_when_collapsed(self):
        e2e = load_e2e()
        ui = self._make_fake_ui([
            [{'AXUniqueId': 'home-tab-chats'}, {'AXUniqueId': 'home-tab-more'}],
            [{'AXUniqueId': 'home-menu-item-today'}],
        ])
        e2e.open_home_tab(ui, 'today', post_delay='.7', timeout=5.0)
        self.assertEqual(
            ui.taps,
            [
                ('home-tab-more', {'post_delay': '.5'}),
                ('home-menu-item-today', {'post_delay': '.7'}),
            ],
        )
        self.assertEqual(ui.waited_ids, ['home-menu-item-today'])

    def test_open_home_tab_taps_menu_item_directly_when_menu_already_open(self):
        e2e = load_e2e()
        ui = self._make_fake_ui([[{'AXUniqueId': 'home-menu-item-today'}]])
        e2e.open_home_tab(ui, 'today', post_delay='.6', timeout=5.0)
        self.assertEqual(ui.taps, [('home-menu-item-today', {'post_delay': '.6'})])
        self.assertEqual(ui.waited_ids, [])

    def test_open_home_tab_clears_system_alert_before_opening_more_menu(self):
        e2e = load_e2e()
        alert_frame = {'x': 200, 'y': 470, 'width': 120, 'height': 44}
        ui = self._make_fake_ui([
            [
                {'AXUniqueId': 'SBSwitcherWindow:Main', 'type': 'Group'},
                {'type': 'Button', 'AXLabel': 'Allow', 'frame': alert_frame},
            ],
            [{'AXUniqueId': 'home-tab-chats'}, {'AXUniqueId': 'home-tab-more'}],
            [{'AXUniqueId': 'home-menu-item-today'}],
        ])
        e2e.open_home_tab(ui, 'today', post_delay='.6', timeout=5.0)
        self.assertEqual(ui.frames[0][0], alert_frame)
        self.assertEqual(
            ui.taps,
            [
                ('home-tab-more', {'post_delay': '.5'}),
                ('home-menu-item-today', {'post_delay': '.6'}),
            ],
        )

    def test_resolve_rust_binaries_respects_overrides_and_cargo_target_dir(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory).resolve()
            lody_root = base / 'lody'
            cli_dir = lody_root / 'apps/cli-rs'
            default_debug = cli_dir / 'target/debug'
            default_debug.mkdir(parents=True)

            # Default fallback.
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={}, cwd=base),
                (default_debug / 'lody', default_debug / 'lody-scripted-acp'),
            )

            # Absolute CARGO_TARGET_DIR.
            abs_target = base / 'custom-target'
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'CARGO_TARGET_DIR': str(abs_target)}, cwd=base),
                (abs_target / 'debug/lody', abs_target / 'debug/lody-scripted-acp'),
            )

            # Relative CARGO_TARGET_DIR prefers existing cwd-relative debug dir, else root, else cli_dir.
            rel_target = Path('rel-target')
            (cli_dir / rel_target / 'debug').mkdir(parents=True)
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'CARGO_TARGET_DIR': str(rel_target)}, cwd=base),
                (cli_dir / rel_target / 'debug/lody', cli_dir / rel_target / 'debug/lody-scripted-acp'),
            )
            (lody_root / rel_target / 'debug').mkdir(parents=True)
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'CARGO_TARGET_DIR': str(rel_target)}, cwd=base),
                (lody_root / rel_target / 'debug/lody', lody_root / rel_target / 'debug/lody-scripted-acp'),
            )
            (base / rel_target / 'debug').mkdir(parents=True)
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'CARGO_TARGET_DIR': str(rel_target)}, cwd=base),
                (base / rel_target / 'debug/lody', base / rel_target / 'debug/lody-scripted-acp'),
            )

            # Explicit binary overrides take precedence over CARGO_TARGET_DIR.
            explicit_cli = base / 'bin/custom-lody'
            explicit_acp = base / 'bin/custom-acp'
            self.assertEqual(
                e2e.resolve_rust_binaries(
                    lody_root,
                    env={
                        'CARGO_TARGET_DIR': str(abs_target),
                        'LODY_RUST_CLI_BIN': str(explicit_cli),
                        'LODY_SCRIPTED_ACP_BIN': str(explicit_acp),
                    },
                    cwd=base,
                ),
                (explicit_cli, explicit_acp),
            )

            # LODY_RUST_CLI_BIN alone picks up sibling lody-scripted-acp when present, else default.
            sibling_dir = base / 'sibling'
            sibling_dir.mkdir()
            sibling_cli = sibling_dir / 'lody'
            sibling_acp = sibling_dir / 'lody-scripted-acp'
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'LODY_RUST_CLI_BIN': str(sibling_cli)}, cwd=base),
                (sibling_cli, default_debug / 'lody-scripted-acp'),
            )
            sibling_acp.write_text('')
            self.assertEqual(
                e2e.resolve_rust_binaries(lody_root, env={'LODY_RUST_CLI_BIN': str(sibling_cli)}, cwd=base),
                (sibling_cli, sibling_acp),
            )

            # CARGO_TARGET_DIR takes precedence over sibling when LODY_SCRIPTED_ACP_BIN is unset.
            self.assertEqual(
                e2e.resolve_rust_binaries(
                    lody_root,
                    env={
                        'CARGO_TARGET_DIR': str(abs_target),
                        'LODY_RUST_CLI_BIN': str(sibling_cli),
                    },
                    cwd=base,
                ),
                (sibling_cli, abs_target / 'debug/lody-scripted-acp'),
            )

    def test_paired_daemon_resolve_rust_binaries_matches_override_precedence(self):
        paired_daemon_url = Path(__file__).with_name('paired-daemon.mjs').resolve().as_uri()
        script = f"""
import assert from 'node:assert/strict';
import {{ mkdirSync, mkdtempSync, rmSync, writeFileSync, realpathSync }} from 'node:fs';
import {{ tmpdir }} from 'node:os';
import {{ join }} from 'node:path';
import {{ resolveRustBinaries }} from {json.dumps(paired_daemon_url)};

const base = realpathSync(mkdtempSync(join(tmpdir(), 'paired-daemon-bin-')));
try {{
  const cliDir = join(base, 'lody/apps/cli-rs');
  const defaultDebug = join(cliDir, 'target/debug');
  mkdirSync(defaultDebug, {{ recursive: true }});

  assert.deepEqual(
    resolveRustBinaries({{}}, cliDir, base),
    {{ lodyBin: join(defaultDebug, 'lody'), scriptedAcpBin: join(defaultDebug, 'lody-scripted-acp') }},
  );

  const absTarget = join(base, 'abs-target');
  assert.deepEqual(
    resolveRustBinaries({{ CARGO_TARGET_DIR: absTarget }}, cliDir, base),
    {{ lodyBin: join(absTarget, 'debug/lody'), scriptedAcpBin: join(absTarget, 'debug/lody-scripted-acp') }},
  );

  const relCliDebug = join(cliDir, 'rel-target/debug');
  mkdirSync(relCliDebug, {{ recursive: true }});
  assert.deepEqual(
    resolveRustBinaries({{ CARGO_TARGET_DIR: 'rel-target' }}, cliDir, base),
    {{ lodyBin: join(relCliDebug, 'lody'), scriptedAcpBin: join(relCliDebug, 'lody-scripted-acp') }},
  );
  const relCwdDebug = join(base, 'rel-target/debug');
  mkdirSync(relCwdDebug, {{ recursive: true }});
  assert.deepEqual(
    resolveRustBinaries({{ CARGO_TARGET_DIR: 'rel-target' }}, cliDir, base),
    {{ lodyBin: join(relCwdDebug, 'lody'), scriptedAcpBin: join(relCwdDebug, 'lody-scripted-acp') }},
  );

  const explicitCli = join(base, 'bin/lody-alt');
  const explicitAcp = join(base, 'bin/acp-alt');
  const fallbackAcp = join(base, 'bin/acp-env');
  assert.deepEqual(
    resolveRustBinaries(
      {{
        CARGO_TARGET_DIR: absTarget,
        LODY_RUST_CLI_BIN: explicitCli,
        LODY_SCRIPTED_ACP_BIN: explicitAcp,
        ACP_BIN: fallbackAcp,
      }},
      cliDir,
      base,
    ),
    {{ lodyBin: explicitCli, scriptedAcpBin: explicitAcp }},
  );
  assert.deepEqual(
    resolveRustBinaries(
      {{
        CARGO_TARGET_DIR: absTarget,
        LODY_RUST_CLI_BIN: explicitCli,
        ACP_BIN: fallbackAcp,
      }},
      cliDir,
      base,
    ),
    {{ lodyBin: explicitCli, scriptedAcpBin: fallbackAcp }},
  );

  const siblingDir = join(base, 'sibling');
  mkdirSync(siblingDir, {{ recursive: true }});
  const siblingCli = join(siblingDir, 'lody');
  const siblingAcp = join(siblingDir, 'lody-scripted-acp');
  assert.deepEqual(
    resolveRustBinaries({{ LODY_RUST_CLI_BIN: siblingCli }}, cliDir, base),
    {{ lodyBin: siblingCli, scriptedAcpBin: join(defaultDebug, 'lody-scripted-acp') }},
  );
  writeFileSync(siblingAcp, '');
  assert.deepEqual(
    resolveRustBinaries({{ LODY_RUST_CLI_BIN: siblingCli }}, cliDir, base),
    {{ lodyBin: siblingCli, scriptedAcpBin: siblingAcp }},
  );
  assert.deepEqual(
    resolveRustBinaries({{ CARGO_TARGET_DIR: absTarget, LODY_RUST_CLI_BIN: siblingCli }}, cliDir, base),
    {{ lodyBin: siblingCli, scriptedAcpBin: join(absTarget, 'debug/lody-scripted-acp') }},
  );
}} finally {{
  rmSync(base, {{ recursive: true, force: true }});
}}
"""
        result = subprocess.run(['node', '--input-type=module', '-e', script], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, msg=result.stderr or result.stdout)


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.driver = load_e2e()
        self.ports = dict(convexUrl=1000, convexSiteUrl=1001, cfWorkerUrl=1002)
        self.traffic = [
            dict(tls=True, port=1000, path='/api/query', code=200, rpc='e2eeWorkspaces:history', result='success'),
            dict(tls=True, port=1001, path='/api/auth/sign-in/email', code=200),
            dict(tls=True, port=1002, path='/ds/lody-ec/w:meta', code=200),
        ]

    def test_split_origins_rejects_collapsed_or_unrelated_listeners(self):
        config = {key: f'https://127.0.0.1:{port}' for key, port in self.ports.items()}
        config['stateUrl'] = config['convexUrl'] + '/__state'
        self.assertEqual(self.driver.origins(config, True), self.ports)
        for invalid in (dict(cfWorkerUrl=config['convexUrl']), dict(stateUrl='https://example.org/__state'),
                        dict(convexSiteUrl='https://127.0.0.1:1001/other')):
            with self.assertRaises(AssertionError):
                self.driver.origins({**config, **invalid}, True)

    def test_split_requires_all_listeners_and_rejects_site_proxy_requests(self):
        verify = lambda events: self.driver.verify_routes(events, self.ports, True)
        self.assertEqual(verify(self.traffic)['encryptedRPC'], 1)
        for i in range(3):
            with self.assertRaises(AssertionError):
                verify(self.traffic[:i] + self.traffic[i + 1:])
        for change in (dict(code=410), dict(code=403), dict(code=None), dict(tls=False),
                       dict(path='/api/query'), dict(rpc='e2eeWorkspaces:create'), dict(path='/ds/lody/w')):
            with self.assertRaises(AssertionError):
                verify(self.traffic + [{**self.traffic[1], **change}])

    def test_missing_or_ambiguous_violation_counts_and_leaks_fail_closed(self):
        from evidence import check_canaries
        state = dict(canaryViolationCount=0, canaryViolations=[])
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / 'wire'
            file.write_bytes(b'ciphertext')
            self.assertEqual(check_canaries(state, [file], ['needle'])['plaintextBytes'], 0)
            for invalid in ({}, {'canaryViolationCount': 0}, dict(state, canaryViolationCount=False),
                            dict(state, canaryViolationCount=1), dict(state, canaryViolations=['leak'])):
                with self.assertRaises(AssertionError):
                    check_canaries(invalid, [file], ['needle'])
            for data in (b'', b'needle', b'bmVlZGxl'):
                file.write_bytes(data)
                with self.assertRaises(AssertionError):
                    check_canaries(state, [file], ['needle'])

    def test_only_fresh_complete_access_logs_are_accepted(self):
        with tempfile.TemporaryDirectory(dir='/tmp', prefix='le2-') as folder:
            root = Path(folder)
            config = {key: f'https://127.0.0.1:{port}' for key, port in self.ports.items()}
            config['stateUrl'] = config['convexUrl'] + '/__state'
            log = root / 'http'
            log.write_text('stale data\n')
            args = self.driver.build_parser().parse_args(['--access-log', str(log), '--split-origins'])
            state = dict(ready=True, httpsOrigin=config['convexUrl'], daemon=dict(dataDir=str(root / 'd')),
                         agent=dict(acpEventLogPath=str(root / 'acp')))
            audit = self.driver.Evidence(config, args, state)
            with log.open('a') as stream:
                for row in self.traffic:
                    print(json.dumps(row), file=stream)
            with self.assertRaises(AssertionError):
                audit.routes(True)
            with log.open('a') as stream:
                print(json.dumps(dict(tls=True, port=1000, path='/__state', code=200)), file=stream)
            self.assertEqual(audit.routes(True)['workerStreams'], 1)
            log.rename(root / 'previous')
            log.write_bytes((root / 'previous').read_bytes())
            with self.assertRaises(AssertionError):
                audit.routes(True)

    def test_attachment_requires_matching_authenticated_download_and_real_ciphertext(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / 'http'
            payload = bytes(range(32))
            digest = hashlib.sha256(payload).hexdigest()
            captured = Path(str(log) + '.' + digest)
            captured.write_bytes(payload)
            audit = Mock(log=log, ports=self.ports, workspace='w', needles=['secret'])
            base = '/api/workspaces/w/session-encrypted-files/'
            upload = dict(method='POST', port=1002, path=base + 'upload', code=200, matchedIssuedToken=True,
                          sha256=digest, cipherBytes=len(payload))
            download = dict(upload, method='GET', path=base + 'sid/' + digest)
            def verify(events):
                audit.events.return_value = events
                return self.driver.Evidence.attachment(audit, 'sid', digest, 16)
            self.assertEqual(verify([upload, download])['sha256'], digest)
            for rows in ([download], [upload], [upload, dict(download, matchedIssuedToken=False)],
                         [upload, dict(download, port=1001)], [upload, dict(download, sha256='unrelated')]):
                with self.assertRaises(AssertionError):
                    verify(rows)
            captured.write_bytes(b'wrong')
            with self.assertRaises(AssertionError):
                verify([upload, download])

    def test_rpc_response_cannot_precede_its_request_or_use_another_id(self):
        audit = Mock(workspace='w')
        request = ('w:e2ee-rpc:req:x', json.dumps(dict(id='a' * 32, frame='ciphertext')))
        response = ('w:e2ee-rpc:res:y', request[1])
        for rows in ([response, request], [request, (response[0], json.dumps(dict(id='b' * 32, frame='x')))]):
            audit.rows.return_value = rows
            self.assertIsNone(self.driver.Evidence.rpc_pair(audit, 100))
        audit.rows.return_value = [request, response]
        self.assertEqual(self.driver.Evidence.rpc_pair(audit, 100), 'a' * 32)

    def test_agent_failure_requires_a_fresh_notice_with_its_own_exit_reason(self):
        title = dict(AXUniqueId='notice:idx:12:0:title', AXLabel='Reply interrupted')
        reason = dict(AXUniqueId='notice:idx:12:0:summary', AXLabel='ACP process exited unexpectedly (code: Some(1))')
        check = self.driver.agent_failure
        self.assertTrue(check([title, reason], set()))
        self.assertFalse(check([title, reason], {title['AXUniqueId']}))
        self.assertFalse(check([title, dict(reason, AXUniqueId='other:summary')], set()))
        self.assertFalse(check([title, dict(reason, AXLabel='Cancelled')], set()))

    def test_second_activation_requires_its_own_ready(self):
        gate = 'Rust runtime linked=1 forbidWebView=1 webViews=0 issuer=local encrypted='
        ready = 'RustRuntimeBackend state=live reason=rust_ready generation=1 webViews=0'
        self.assertFalse(self.driver.rust_startup_evidence([gate + 'false', ready, gate + 'true']))

    def test_electron_vault_scenario_requires_rust_split_ready_and_lody_root(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            log = root / 'http.jsonl'
            log.write_text('')
            for bad in (
                ['--scenario', 'e2ee-electron-vault', '--engine', 'webview', '--access-log', str(log)],
                ['--scenario', 'e2ee-electron-vault', '--engine', 'rust'],
                ['--scenario', 'e2ee-electron-vault', '--engine', 'rust', '--access-log', str(log)],
                [
                    '--scenario', 'e2ee-electron-vault', '--engine', 'rust',
                    '--access-log', str(log), '--lody-root', str(root),
                ],
            ):
                with self.assertRaises(SystemExit):
                    self.driver.main(bad)

    def test_roost_checks_single_prompt_across_restart(self):
        with tempfile.TemporaryDirectory() as folder:
            audit = object.__new__(self.driver.Evidence)
            audit.acp = Path(folder) / 'acp.jsonl'
            def event(marker, name, mode='reply'):
                return json.dumps(dict(event=name, marker=marker, mode=mode)) + '\n'
            unrelated = event('other', 'prompt-start') + event('turn', 'prompt-end') + event('turn', 'prompt-start', 'title')
            audit.acp.write_text(unrelated)
            with self.assertRaisesRegex(AssertionError, 'found 0'):
                audit.verify_single_prompt('turn')
            start = event('turn', 'prompt-start')
            audit.acp.write_text(start + unrelated)
            self.assertEqual(audit.verify_single_prompt('turn'), 1)
            audit.acp.write_text(start + unrelated + start)
            with self.assertRaisesRegex(AssertionError, 'found 2'):
                audit.verify_single_prompt('turn')

    def test_roost_requires_matching_encrypted_history_and_no_plaintext_workspace(self):
        with tempfile.TemporaryDirectory() as folder:
            audit = object.__new__(self.driver.Evidence)
            audit.root = Path(folder)
            audit.db = audit.root / 'riverrun.sqlite'
            audit.workspace, audit.needles, audit.log = 'ws', ['ROOST_CANARY'], None
            state = dict(workspaces=dict(e2ee='ws'), canaryViolationCount=0, canaryViolations=[])
            with closing(sqlite3.connect(audit.db)) as db:
                db.execute('CREATE TABLE streams (bucket_id TEXT, stream_id TEXT, next_offset INT)')
                db.executemany("INSERT INTO streams VALUES ('lody-ec', ?, ?)",
                               [('ws:s:sid', 1), ('ws:sh:other', 2), ('ws:sh:sid', 0)])
                db.commit()
                with self.assertRaisesRegex(AssertionError, 'Missing encrypted Roost history'):
                    audit.scan(state, 'sid', roost=True)
                db.execute("UPDATE streams SET next_offset=10 WHERE stream_id='ws:sh:sid'")
                db.commit()
                self.assertEqual(audit.scan(state, 'sid', roost=True)['violations'], 0)
                db.execute("INSERT INTO streams VALUES ('lody', 'ws:sh:sid', 1)")
                db.commit()
                with self.assertRaisesRegex(AssertionError, 'plaintext streams'):
                    audit.scan(state, 'sid', roost=True)

    def test_scan_vault_checks_today_stream_and_wire_canaries(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            db = root / 'riverrun.sqlite'
            db.write_bytes(b'opaque ciphertext')
            log = root / 'http.jsonl'
            log.write_text('{"path":"/api/query"}\n')
            audit = Mock(root=root, db=db, log=log, needles=['TODAY_CANARY', 'VAULT_PW'])
            audit.config = {'userId': 'user-1'}
            audit._scan_files = lambda: self.driver.Evidence._scan_files(audit)
            state = {'canaryViolationCount': 0, 'canaryViolations': []}
            audit.rows.return_value = [(1,)]
            stats = self.driver.Evidence.scan_vault(audit, state, 'ws-e2ee-1', '2026-12-18')
            self.assertEqual(stats['canaries'], 2)
            self.assertEqual(stats['violations'], 0)
            audit.rows.return_value = []
            with self.assertRaises(AssertionError):
                self.driver.Evidence.scan_vault(audit, state, 'ws-e2ee-1', '2026-12-18')
            audit.rows.return_value = [(1,)]
            log.write_text('leaked TODAY_CANARY\n')
            with self.assertRaises(AssertionError):
                self.driver.Evidence.scan_vault(audit, state, 'ws-e2ee-1', '2026-12-18')


if __name__ == '__main__':
    unittest.main()
