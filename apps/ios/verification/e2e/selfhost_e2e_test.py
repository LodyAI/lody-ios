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
            self.assertEqual(cfg['streamsUrl'], '')
            ready.write_text(json.dumps({'convexUrl': public, 'siteUrl': site, 'workerUrl': worker,
                                         'streamsUrl': 'https://localhost:18446/'}))
            cfg = e2e.resolve_run_config(e2e.build_parser().parse_args(flags))
            self.assertEqual((cfg['cfWorkerUrl'], cfg['streamsUrl']), (worker, 'https://localhost:18446'))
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

    def test_recovery_save_waits_for_files_and_uses_its_navigation_row(self):
        e2e = load_e2e()
        app = {'type': 'Application', 'frame': {'width': 402}}
        cancel = {'type': 'Group', 'AXLabel': 'Cancel', 'frame': {'x': 264, 'y': 92, 'width': 36, 'height': 36}}
        pending = {'AXUniqueId': 'workspace-create-done-button', 'enabled': False}
        ready = e2e.stable_recovery_action()
        moving = dict(cancel, frame=dict(cancel['frame'], y=146))
        for frame in ([app, pending, cancel], [app, moving], [app, cancel], [app], [app, cancel]):
            self.assertIsNone(ready(frame))
        self.assertEqual(ready([app, cancel]), (360, 110))
        # Disappearing for a frame after the tap is not a successful export.
        after_tap = e2e.stable_recovery_action()
        self.assertIsNone(after_tap([app]))
        self.assertIsNone(after_tap([app, cancel]))
        self.assertIsNone(after_tap([app, pending, cancel]))
        self.assertEqual(after_tap([app, dict(pending, enabled=True)]), 'done')
        save = {'AXLabel': '存储', 'frame': {'x': 310, 'y': 74, 'width': 60, 'height': 44}, 'enabled': False}
        self.assertIsNone(e2e.recovery_save_target([app, cancel, save]))
        self.assertEqual(e2e.recovery_save_target([app, cancel, dict(save, enabled=True)]), (340, 96))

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

    def test_offline_rust_restart_needs_fresh_sync_and_presence_after_reconnect(self):
        e2e = load_e2e()
        with tempfile.TemporaryDirectory() as directory, patch.object(e2e, 'collect_simulator_log'):
            ui = Mock(output=Path(directory))
            launch = {'stdout': 'ai.lody.mobile: 42'}
            before, after = '2026-01-01 08:00:01.012', '2026-01-01 08:00:01.013'
            startup = ['Rust runtime linked=1 forbidWebView=1 webViews=0 issuer=https://127.0.0.1',
                       'RustRuntimeBackend state=live reason=rust_ready generation=1 webViews=0',
                       'Rust openSession succeeded']
            offline = 'RustRuntimeBackend request_catalog failed [upstream_unavailable]'
            online = ['Rust machinePresence state=live online=1', 'Rust session decoded synced=true bytes=200']

            def verify(earlier, later, reconnect=after):
                lines = [f'{before} Df Lody[42:1] {line}' for line in startup + online + earlier]
                lines.extend(f'{after} Df Lody[42:1] {line}' for line in later)
                (ui.output / 'simulator.log').write_text('\n'.join(lines))
                return e2e.verify_rust_chat(ui, launch, before, 0, reconnected_at=reconnect)

            self.assertEqual(verify([offline], online)['offlineCatalogFailures'], 1)
            for partial in (online[:1], online[1:], online + [offline]):
                with self.assertRaises(AssertionError):
                    verify([offline], partial)
            with self.assertRaises(AssertionError):
                verify([offline], online, None)
            for failure in (offline.replace('request_catalog', 'sendTurn'), 'invalid_runtime_event',
                            offline.replace('upstream_unavailable', 'unsupported_method')):
                with self.assertRaises(AssertionError):
                    verify([failure], online)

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

    def test_recovery_rejects_an_enabled_button_covered_by_the_connection_pill(self):
        e2e = load_e2e()
        pill = dict(AXUniqueId='chat-overlay-status', frame=dict(x=140, y=738, width=122, height=30))
        for suffix in (':pending', ':delivery'):
            row = dict(AXUniqueId='turn' + suffix, role='AXButton', enabled=True,
                       frame=dict(x=110, y=718, width=260, height=44))
            with self.assertRaisesRegex(AssertionError, 'covers'):
                e2e.check_delivery_position([row, pill], 'turn')
            row['frame']['y'] = 676
            e2e.check_delivery_position([row, pill], 'turn')

    def test_offline_steer_requires_the_action_for_the_retained_queue_move(self):
        e2e = load_e2e()
        revision = 'qr1:' + 'a' * 64
        row = dict(guide=True, steerTarget='held', queueSourceId='turn', queueSourceCid=revision,
                   queueSourceRevision=revision[4:], queueOperationId='move', phase='unknown')
        blocked = dict(row, handoffBlocked=True)
        unknown = dict(role='AXButton', enabled=True, AXLabel=e2e.catalog.text('native.chat.message.guide.unknown'))
        repair = dict(unknown, AXLabel=e2e.catalog.text('send.recover.title') + ' · ' +
                      e2e.catalog.text('send.recover.action'))
        confirming = dict(role='AXStaticText', AXLabel=e2e.catalog.text('native.chat.message.guide.confirming'))

        def matches(item, saved, restarted=True):
            return e2e.pending_steer_action(item, saved, 'turn', 'held', revision, 'move', restarted=restarted)

        self.assertTrue(matches(confirming, row, restarted=False))
        self.assertFalse(matches(confirming, row))
        self.assertTrue(matches(unknown, row))
        self.assertFalse(matches(repair, row))
        self.assertFalse(matches(unknown, blocked))
        self.assertTrue(matches(repair, blocked))
        for item, saved in [(unknown, row), (repair, blocked)]:
            self.assertFalse(matches(dict(item, enabled=False), saved))
            self.assertFalse(matches(dict(item, role='AXStaticText'), saved))
            for change in [dict(steerTarget='next'), dict(queueOperationId='new'), dict(queueSourceId='other'),
                           dict(queueSourceRevision='older'), dict(queueSourceCid='qr1:other'), dict(guide=False)]:
                with self.assertRaises(AssertionError):
                    matches(item, dict(saved, **change))
        for change in [dict(queueTransferVerified=True), dict(steerDelivery='accepted'), dict(phase='failed')]:
            with self.assertRaises(AssertionError):
                matches(repair, dict(blocked, **change))

    def test_queue_steer_waits_for_the_action_after_a_steered_reply(self):
        e2e = load_e2e()
        label = e2e.catalog.text('native.chat.composer.steer')
        reply = dict(role='AXStaticText', AXLabel='Hold started.Steered: [MARK:previous]', enabled=True)
        source = dict(reply, AXLabel=label)
        button = dict(role='AXButton', AXLabel=label, enabled=True)
        ui = self._make_fake_ui([[reply, source], [dict(button, enabled=False)], [button]])
        self.assertIs(ui.wait(e2e.queue_steer_action, 'Steer unavailable'), button)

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

    def test_recovery_needs_streams_on_both_links_with_the_selected_runtime(self):
        audit = object.__new__(self.driver.Evidence)
        audit.ports, audit.config = self.ports, {'iosPeerPort': 1003}
        reads = [dict(self.traffic[2], clientPort=port, method='GET') for port in (1000, 1003)]
        preflights = [dict(row, method='OPTIONS', code=204, iosWebView=True, originAllowed=True) for row in reads]

        def verify(engine, events):
            with patch.object(audit, 'events', return_value=events):
                audit.verify_recovery_links(engine)

        verify('rust', reads)
        verify('webview', reads + preflights)
        for engine in ('rust', 'webview'):
            for missing in (0, 1):
                remaining = [reads[1 - missing], dict(reads[missing], code=503)]
                with self.assertRaises(AssertionError):
                    verify(engine, remaining + (preflights if engine == 'webview' else []))
                with self.assertRaises(AssertionError):
                    verify(engine, reads + [preflights[missing]])

    def test_streams_and_worker_cannot_substitute_for_each_other(self):
        ports = dict(self.ports, streamsUrl=1003)
        traffic = self.traffic[:2] + [
            dict(self.traffic[2], port=1003),
            dict(tls=True, port=1002, path='/api/e2ee/machine-pairing/claim', code=200),
            dict(tls=True, port=1002, path='/api/workspaces/w/session-encrypted-files/upload', code=200),
        ]
        self.assertEqual(self.driver.verify_routes(traffic, ports, True)['streamsRequests'], 1)
        for event in traffic[2:]:
            wrong_port = 1002 if event['port'] == 1003 else 1003
            with self.assertRaises(AssertionError):
                self.driver.verify_routes(traffic + [dict(event, port=wrong_port)], ports, True)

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
            self.assertEqual(audit.routes(True)['streamsRequests'], 1)
            log.rename(root / 'previous')
            log.write_bytes((root / 'previous').read_bytes())
            with self.assertRaises(AssertionError):
                audit.routes(True)

    def test_attachment_card_keeps_local_uuid_after_upload(self):
        name = 'Live-abcd1234.txt'
        entry = '30F8CF9C-D74A-4549-98E6-8BD17202610B:attachment:'
        card = dict(AXUniqueId=entry + '667F8970-0149-4EE1-9833-293EF0C03447',
                    AXLabel='Preview attachment ' + name, AXValue=None, type='Button')
        find = self.driver.attachment_card
        unrelated = [dict(card, AXUniqueId='session-input'), dict(card, AXLabel=card['AXLabel'] + '.bak')]
        self.assertIs(find([*unrelated, card], name), card)
        remote = dict(card, AXUniqueId=entry + 'a' * 64)
        self.assertIs(find([remote], name), remote)
        self.assertIsNone(find([card, remote], name))
        self.assertIsNone(find(unrelated, name))
        self.assertIsNone(find([dict(card, AXValue='Uploading 50%')], name))

    def test_attachment_requires_matching_authenticated_download_and_real_ciphertext(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / 'http'
            size = 59
            payload = bytes(range(size + 16))
            digest = hashlib.sha256(payload).hexdigest()
            captured = Path(str(log) + '.' + digest)
            captured.write_bytes(payload)
            audit = Mock(log=log, ports=self.ports, workspace='w', needles=['secret'])
            base = '/api/workspaces/w/session-encrypted-files/'
            common = dict(tls=True, port=1002, code=200, matchedIssuedToken=True,
                          sha256=digest, cipherBytes=len(payload))
            upload = dict(common, method='POST', path=base + 'upload', sessionId='sid')
            download = dict(common, method='GET', path=base + 'sid/' + digest)
            def verify(events, after=0):
                audit.events.return_value = events
                return self.driver.Evidence.attachment(audit, 'sid', size, after=after)
            self.assertEqual(verify([upload, download, download, download]),
                             dict(sha256=digest, cipherBytes=75))
            other = 'a' * 64
            with self.assertRaises(AssertionError):
                verify([upload, download, download], after=2)
            for rows in ([download], [upload], [download, upload],
                         [dict(upload, sessionId='other'), download],
                         [dict(upload, path=base + 'other/upload'), download],
                         [upload, dict(download, path=base + 'other/' + digest)],
                         [upload, dict(download, path=base + 'sid/' + other)],
                         [upload, dict(upload, sha256=other), download],
                         [dict(route='encrypted-attachment', method='POST', status=201),
                          dict(route='encrypted-attachment', method='GET', status=200)]):
                with self.subTest(rows=rows), self.assertRaises(AssertionError):
                    verify(rows)
            for change in (dict(matchedIssuedToken=False), dict(port=1001), dict(tls=False), dict(code=201),
                           dict(cipherBytes=74), dict(sha256=other), dict(sha256='invalid')):
                for rows in ([dict(upload, **change), download], [upload, dict(download, **change)]):
                    with self.subTest(rows=rows), self.assertRaises(AssertionError):
                        verify(rows)
            captured.write_bytes(bytes(len(payload)))
            with self.assertRaises(AssertionError):
                verify([upload, download])
            captured.write_bytes(payload)
            audit.needles = ['ABC']
            with self.assertRaisesRegex(AssertionError, 'leaked plaintext'):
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
            held = event('turn', 'prompt-start', 'hold')
            audit.acp.write_text(held + unrelated)
            self.assertEqual(audit.verify_single_prompt('turn', mode='hold'), 1)
            audit.acp.write_text(held + unrelated + start)
            with self.assertRaisesRegex(AssertionError, 'found 2'):
                audit.verify_single_prompt('turn', mode='hold')

    def test_steer_evidence_rejects_reordering_replay_and_other_workers(self):
        with tempfile.TemporaryDirectory() as folder:
            audit = object.__new__(self.driver.Evidence)
            audit.acp = Path(folder) / 'acp'
            start = dict(event='prompt-start', marker='held', mode='hold', pid=5, session_id='worker')
            first = dict(start, event='session-steer', marker='one', mode='steer', outcome='injected')
            second = dict(first, marker='two')
            def verify(*events):
                audit.acp.write_text(''.join(json.dumps(row) + '\n' for row in [start, *events]))
                return audit.verify_steers('held', ['one', 'two'])
            self.assertEqual(verify(first, second), 2)
            for events in ((second, first), (first,), (first, second, first),
                           (first, dict(second, session_id='replacement')), (first, dict(second, pid=6)),
                           (first, dict(second, outcome='failed')), (first, second, dict(start, marker='two', mode='reply'))):
                with self.assertRaises(AssertionError):
                    verify(*events)

    def test_steer_rpc_distinguishes_storage_from_application_and_matches_the_revision(self):
        with tempfile.TemporaryDirectory() as folder:
            audit = object.__new__(self.driver.Evidence)
            audit.db = Path(folder) / 'streams'
            audit.plaintext = 'ws'
            request = dict(id='a', method='session/steer',
                           params=dict(sessionId='s', userTurnId='u', expectedTurnId='t'))
            reply = dict(id='a', method='session/steer', result=dict(sessionId='s', userTurnId='u', applied=True))
            with closing(sqlite3.connect(audit.db)) as db:
                db.executescript("""
                    CREATE TABLE streams(id INTEGER PRIMARY KEY, bucket_id TEXT, stream_id TEXT, next_offset INT);
                    CREATE TABLE entries(id INTEGER PRIMARY KEY, stream_id_fk INT, body TEXT);
                    INSERT INTO streams VALUES (1,'lody','ws:rpc:req:m',1), (2,'lody','ws:rpc:res:m:x',1),
                        (3,'lody','ws:s:s',1), (4,'lody','ws:sh:s',0);
                """)
                self.assertEqual(audit.verify_history_store('s', 'loro'), 'loro')
                with self.assertRaises(AssertionError):
                    audit.verify_history_store('s', 'roost')
                db.execute('UPDATE streams SET next_offset=1 WHERE id=4')
                def append(stream, frame):
                    db.execute('INSERT INTO entries(stream_id_fk,body) VALUES (?,?)', (stream, json.dumps([frame])))
                    db.commit()
                append(1, request)
                self.assertTrue(audit.steer_rpc(0, 's', 't', ['u'], before_reply=True))
                self.assertFalse(audit.steer_rpc(0, 's', 't', ['u']))
                append(2, dict(reply, id='unrelated'))
                self.assertFalse(audit.steer_rpc(0, 's', 't', ['u']))
                append(2, reply)
                self.assertEqual(audit.verify_history_store('s', 'roost'), 'roost')
                self.assertTrue(audit.steer_rpc(0, 's', 't', ['u']))
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(0, 's', 't', ['u'], before_reply=True)
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(0, 's', 'successor', ['u'])
                append(1, dict(request, id='repeated'))
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(0, 's', 't', ['u'])

                cut = audit.last_entry()
                revision = 'qr1:' + 'a' * 64
                queued = dict(method='session/queue-operation', id='queued')
                append(1, dict(queued, params=dict(sessionId='s', operationId='op',
                               command=dict(action='steer', revisionId=revision, expectedTurnId='t'))))
                revisions = dict(u=revision)
                self.assertTrue(audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions, before_reply=True))
                stored = dict(operationId='op', action='steer', state='claimed', inputId='u',
                              revisionId=revision, destinationId='u', expectedTurnId='t')
                append(2, dict(queued, result=dict(sessionId='s', receipt=stored)))
                self.assertTrue(audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions, before_reply=True))
                self.assertTrue(audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions))
                consumed = dict(operationId='op', action='steer', state='queue_consumed', inputId='u',
                                revisionId=revision, destinationId='u', expectedTurnId='t', outcome='applied')
                append(2, dict(queued, result=dict(sessionId='s', receipt=consumed)))
                self.assertTrue(audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions))
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(cut, 's', 't', ['u'], revisions={'u': 'qr1:' + 'b' * 64})
                revisions['v'] = 'qr1:' + 'b' * 64
                later = dict(queued, id='later')
                append(1, dict(later, params=dict(sessionId='s', operationId='op2',
                               command=dict(action='steer', revisionId=revisions['v'], expectedTurnId='next'))))
                append(2, dict(later, result=dict(sessionId='s', receipt=dict(
                    consumed, operationId='op2', inputId='v', destinationId='v',
                    revisionId=revisions['v'], expectedTurnId='next'))))
                self.assertTrue(audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions))
                self.assertTrue(audit.steer_rpc(cut, 's', 'next', ['v'], revisions=revisions))
                append(1, dict(queued, id='duplicate', params=dict(sessionId='s', operationId='replay',
                               command=dict(action='steer', revisionId=revision, expectedTurnId='next'))))
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(cut, 's', 't', ['u'], revisions=revisions)

                cut = audit.last_entry()
                params = dict(sessionId='s', machineId='owner', userId='me', operationId='dispatch:direct',
                              command=dict(action='dispatch', historyBackend='roost', inputId='direct',
                                           expectedTurnId='t', body=dict(task='第二版', acpSessionConfig=dict(prompt='第二版'))))
                direct = dict(queued, id='direct')
                append(1, dict(direct, params=params))
                expected = 'qr1:2434a4e7c886a3f5bc6b9fb3b7fd114586431b1d1f0af12e9a7e9f6f30445363'
                handoff = dict(stored, action='dispatch', operationId='dispatch:direct', inputId='direct',
                               destinationId='direct', revisionId=expected)
                append(2, dict(direct, result=dict(sessionId='s', receipt=handoff)))
                self.assertEqual(audit.steer_rpc(cut, 's', 't', ['direct']), {'direct': expected})
                append(2, dict(direct, result=dict(sessionId='s', receipt=dict(handoff, revisionId=revision))))
                with self.assertRaises(AssertionError):
                    audit.steer_rpc(cut, 's', 't', ['direct'])

    def test_recovery_requires_one_user_body_and_durable_history_handoff(self):
        text = '[MARK:probe]'
        nodes = [dict(AXUniqueId=uid, AXLabel=text) for uid in ['assistant-1', 'session-input', '2:queued']]
        self.assertIsNone(self.driver.user_input(nodes, text))
        nodes.append(dict(AXUniqueId='turn:user', AXLabel=text))
        self.assertEqual(self.driver.user_input(nodes, text), 'turn')
        with self.assertRaises(AssertionError):
            self.driver.user_input([*nodes, dict(AXUniqueId='2:user-text', AXLabel=text)], text)
        with self.assertRaises(AssertionError):
            self.driver.user_input([*nodes, dict(AXUniqueId='turn:user:local', AXLabel=text)], text)
        with tempfile.TemporaryDirectory() as folder:
            data = Path(folder)
            url = 'https://127.0.0.1:18443'
            built = dict(CONVEX_URL=url, CONVEX_SITE_URL=url, CF_WORKER_URL=url, STORAGE_SUFFIX='-' + 'a'*24)
            config = dict(convexUrl=url, convexSiteUrl=url, cfWorkerUrl=url, userId='u')
            cache = self.driver.RecoveryCache(data, built, config, 'ws', 's')
            cache.path.parent.mkdir(parents=True)
            row = dict(role='user', id='turn', items=[dict(text=text)], status='handled')
            outbox = [dict(session=dict(id='s'), send=dict(id='turn', text=text, phase='failed'))]
            with closing(sqlite3.connect(cache.path)) as db:
                db.execute('CREATE TABLE cache(key TEXT PRIMARY KEY, value TEXT)')
                def write(key, value):
                    db.execute('INSERT OR REPLACE INTO cache VALUES (?,?)', (key, json.dumps(value)))
                    db.commit()
                write('session:["u","ws","s"]', dict(entries=[row]))
                write('pending-sends:u:ws', outbox)
                self.assertEqual(cache.local(text, 'turn'), 'failed')
                queued = dict(controlReady=True, queuedMessages=[dict(id='turn', task=text, canSteer=True)])
                write(cache.session, queued)
                self.assertFalse(cache.steerable(text, 'turn'))
                write(cache.outbox, [])
                self.assertFalse(cache.steerable(text, 'other'))
                self.assertTrue(cache.steerable(text, 'turn'))
                live = dict(status='live', queuedMessages=queued['queuedMessages'])
                write(cache.session, live)
                self.assertTrue(cache.steerable(text, 'turn'))
                write(cache.session, dict(live, controlReady=False))
                self.assertFalse(cache.steerable(text, 'turn'))
                write(cache.session, dict(entries=[row]))
                write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=dict(id='turn', text=text)))
                with self.assertRaises(AssertionError):
                    cache.settled({'turn': text})
                write('pending-state:u:ws:abc', dict(phase='waiting'))
                self.assertEqual(cache.local(text, 'turn'), 'waiting')
                command = dict(action='dispatch', inputId='turn', historyBackend='loro', body=dict(prompt=text))
                params = dict(userId='u', machineId='m', sessionId='s', operationId='dispatch:turn', command=command)
                wire = json.dumps(['ws', False, params], sort_keys=True, separators=(',', ':'), ensure_ascii=False)
                revision = 'qr1:' + hashlib.sha256(wire.encode()).hexdigest()
                def freeze():
                    raw = json.dumps(dict(params, workspaceId='ws'))
                    write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=dict(
                        id='turn', text=text, ownedRequest=raw, ownedRevision=revision)))
                freeze()
                self.assertEqual(cache.frozen_dispatch(text, 'turn'), revision)
                command['body']['prompt'] += ' changed'
                freeze()
                with self.assertRaisesRegex(AssertionError, 'different revision'):
                    cache.frozen_dispatch(text, 'turn')
                params['operationId'] = 'dispatch:other'
                freeze()
                with self.assertRaisesRegex(AssertionError, 'changed its target'):
                    cache.frozen_dispatch(text, 'turn')
                write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=dict(id='turn', text=text)))
                write('pending-state:u:ws:abc', dict(phase='accepted'))
                self.assertEqual(cache.local(text, 'turn'), 'accepted')
                self.assertFalse(cache.settled({'turn': text}))
                db.execute("DELETE FROM cache WHERE key IN ('pending-input:u:ws:abc', 'pending-state:u:ws:abc')")
                db.commit()
                self.assertTrue(cache.settled({'turn': text}))
                version = 'qr1:' + 'a' * 64
                proof = {'turn': version}
                self.assertFalse(cache.settled({'turn': text}, proof))
                applied = dict(row, inputTarget='target', inputResult='steer_applied', inputRevision=version)
                write(cache.session, dict(entries=[applied]))
                self.assertTrue(cache.applied(['turn'], 'target', proof))
                with self.assertRaisesRegex(AssertionError, 'local copy'):
                    cache.applied({'turn': text}, 'target', proof, sending=True)
                retained = dict(id='turn', text=text, steerTarget='target', ownedRevision=version)
                write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=retained))
                write('pending-state:u:ws:abc', dict(phase='uploaded'))
                self.assertTrue(cache.applied({'turn': text}, 'target', proof, sending=True))
                write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=dict(retained, ownedRevision='older')))
                with self.assertRaisesRegex(AssertionError, 'different revision'):
                    cache.applied({'turn': text}, 'target', proof, sending=True)
                write('pending-input:u:ws:abc', dict(session=dict(id='s'), send=dict(id='op', editInputId='turn')))
                write(cache.session, live)
                self.assertFalse(cache.steerable(text, 'turn'))
                write(cache.session, dict(entries=[dict(applied, inputResult='settled')]))
                self.assertFalse(cache.settled({'turn': text}, proof))
                db.execute("DELETE FROM cache WHERE key IN ('pending-input:u:ws:abc', 'pending-state:u:ws:abc')")
                db.commit()
                write(cache.session, dict(entries=[applied]))
                with self.assertRaises(AssertionError):
                    cache.applied(['turn'], 'target', {})
                write(cache.session, dict(entries=[dict(applied, inputResult='settled')]))
                self.assertTrue(cache.settled({'turn': text}, proof))
                self.assertFalse(cache.settled({'turn': text}, {'turn': 'qr1:' + 'b' * 64}))
                write(cache.session, dict(entries=[dict(row, status='pending_apply')]))
                self.assertFalse(cache.settled({'turn': text}))
                write(cache.session, dict(entries=[row, dict(row, id='another')]))
                with self.assertRaises(AssertionError):
                    cache.settled({'turn': text})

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


class PlaintextFilesScenarioTests(unittest.TestCase):
    def test_rewrite_session_access_payload_modes(self):
        e2e = load_e2e()
        raw = json.dumps({
            'status': 'success',
            'value': [{'machineId': 'm1', 'canManage': True, 'readSharedSessionIds': []}],
        }).encode('utf-8')

        owner_bytes, owner_count = e2e.rewrite_session_access_payload(raw, 'owner')
        self.assertEqual(owner_bytes, raw)
        self.assertIsNone(owner_count)

        teammate_bytes, teammate_count = e2e.rewrite_session_access_payload(raw, 'teammate')
        self.assertEqual(teammate_count, 1)
        self.assertFalse(json.loads(teammate_bytes)['value'][0]['canManage'])

        null_bytes, null_count = e2e.rewrite_session_access_payload(raw, 'null-context')
        self.assertEqual(null_count, 1)
        row = json.loads(null_bytes)['value'][0]
        self.assertIn('codeCollabV3StreamsContext', row)
        self.assertIsNone(row['codeCollabV3StreamsContext'])

        denied_bytes, denied_count = e2e.rewrite_session_access_payload(raw, 'denied')
        self.assertEqual(denied_count, 0)
        self.assertEqual(json.loads(denied_bytes)['value'], [])


if __name__ == '__main__':
    unittest.main()
