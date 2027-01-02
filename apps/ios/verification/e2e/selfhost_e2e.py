#!/usr/bin/env python3
"""Real-Simulator E2E driver against a local HTTPS self-host backend (zero --ui-verify)."""

import argparse
from contextlib import ExitStack, closing, contextmanager, nullcontext
from datetime import datetime, timezone
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import select
import socket
import sqlite3
import ssl
import tempfile
import threading
import subprocess
import sys
import time
import urllib.error
from urllib.parse import urlsplit
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[4]
VERIFICATION_DIR = ROOT / 'apps/ios/verification'
UI_DIR = VERIFICATION_DIR / 'ui'
sys.path.insert(0, str(VERIFICATION_DIR))
sys.path.insert(0, str(UI_DIR))

sys.path.insert(0, str(Path(__file__).resolve().parent))
from evidence import Evidence, origins, poll, require, verify_routes
from recovery import RecoveryCache, crash_app, partitionable_link, paused_agent, user_input
import catalog  # noqa: E402
import build as build_tool  # noqa: E402
from driver import UI  # noqa: E402
import simulator as sim_tool  # noqa: E402

BUNDLE_ID = 'ai.lody.mobile'
DEFAULT_ARTIFACTS_ROOT = ROOT / '.artifacts/e2e-selfhost'
SNAPSHOT_CACHE_ROOT = Path.home() / 'Library/Caches/ai.lody.mobile/e2e-snapshots'


def utc_now_iso():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def local_log_timestamp():
    return datetime.now().strftime('%Y-%m-%d %H:%M:%S')


ELECTRON_VAULT_SCENARIO = 'e2ee-electron-vault'
PLAINTEXT_FILES_SCENARIO = 'plaintext-files'
SESSION_ACCESS_MODES = ('owner', 'teammate', 'null-context', 'denied', 'matrix')
ENCRYPTED_CHAT = ('e2ee-chat', 'e2ee-resume', 'e2ee-roost', 'e2ee-today', 'e2ee-files', 'e2ee-all')
ENCRYPTED = (*ENCRYPTED_CHAT, ELECTRON_VAULT_SCENARIO)
LIVE = ('plaintext', 'permission-recovery', *ENCRYPTED_CHAT)
BUILD_ORIGINS = {
    'CONVEX_URL': 'convexUrl',
    'CONVEX_SITE_URL': 'convexSiteUrl',
    'CF_WORKER_URL': 'cfWorkerUrl',
    'LODY_MOBILE_STREAMS_URL': 'streamsUrl',
}


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ready-file', type=Path, help='JSON ready file emitted by mobile-selfhost-server.mts')
    parser.add_argument('--ready-timeout', type=float, default=30.0, help='Seconds to wait for --ready-file (default 30)')
    parser.add_argument('--backend', help='HTTPS origin for self-host backend (e.g. https://127.0.0.1:18443)')
    parser.add_argument('--convex-url', help='Override CONVEX_URL (defaults to --backend)')
    parser.add_argument('--convex-site-url', help='Override CONVEX_SITE_URL (defaults to --backend)')
    parser.add_argument('--cf-worker-url', help='Override CF_WORKER_URL (defaults to --backend)')
    parser.add_argument('--state-url', help='Override backend /__state URL (defaults to <backend>/__state)')
    parser.add_argument('--ca', type=Path, help='Path to Root CA PEM file (e.g. mkcert rootCA.pem)')
    parser.add_argument('--email', help='Login email address')
    parser.add_argument('--password', help='Login password')
    parser.add_argument('--engine', choices=['webview', 'rust'], default='webview', help='Data runtime engine (default webview)')
    parser.add_argument('--scenario', choices=['login-smoke', 'chat-roundtrip', 'rust-history', PLAINTEXT_FILES_SCENARIO, *LIVE, ELECTRON_VAULT_SCENARIO], default='login-smoke', help='E2E scenario to execute')
    parser.add_argument('--session-access-mode', choices=SESSION_ACCESS_MODES, default='matrix', help='machines:listSessionAccess mode for plaintext-files (default matrix)')
    parser.add_argument('--message-recovery', choices=('loro', 'roost'),
                        help='Test sends across two Simulators, restart and a network partition')
    parser.add_argument('--split-origins', action='store_true', help='Require separate control, Site and Worker evidence')
    parser.add_argument('--access-log', type=Path, help='JSONL from observe.cjs in the local self-host process')
    parser.add_argument('--lody-root', type=Path, help='Lody checkout with the connected dev-custody CLI and scripted ACP')
    parser.add_argument('--no-rebuild', action='store_true', help='Skip prebuild and xcodebuild; reuse built Lody.app')
    parser.add_argument('--reset-app', action='store_true', help='Restore clean App data container via APFS cp -cR before launch')
    parser.add_argument('--app', type=Path, help='Explicit Lody.app path (optional, resolves DerivedData product by default)')
    parser.add_argument('--udid', default=os.environ.get('LODY_VERIFY_UDID') or None, help='Existing booted Simulator UDID')
    parser.add_argument('--output', type=Path, help='Artifact output directory (default .artifacts/e2e-selfhost/<run-id>)')
    parser.add_argument('--session-id', help='Existing session ID for rust-history or chat-roundtrip')
    parser.add_argument('--nonce', help='Exact prompt sent to the scripted ACP before rust-history')
    parser.add_argument('--reply-timeout', type=float, default=45.0, help='Seconds to wait for remote reply in chat-roundtrip')
    parser.add_argument('--login-timeout', type=float, default=45.0, help='Seconds to wait for login transition to Home')
    parser.add_argument('--shutdown-on-exit', action='store_true', help='Shutdown leased Simulator on exit instead of keeping warm')
    return parser


def load_ready_file(path, timeout=30.0):
    """Read and parse mobile-selfhost-server.mts ready JSON, waiting up to timeout if newly spawning."""
    ready_path = Path(path).expanduser().resolve()
    deadline = time.monotonic() + max(0.0, timeout)
    last_error = None
    while True:
        if ready_path.is_file():
            try:
                raw = ready_path.read_text(encoding='utf-8').strip()
                if raw:
                    data = json.loads(raw)
                    if isinstance(data, dict):
                        return data
            except (OSError, json.JSONDecodeError) as error:
                last_error = error
        if time.monotonic() >= deadline:
            detail = f': {last_error}' if last_error else ''
            raise FileNotFoundError(f'Timed out waiting for ready file {ready_path}{detail}')
        time.sleep(0.25)


def resolve_run_config(args):
    """Merge CLI flags with optional --ready-file JSON and validate HTTPS origins."""
    ready_data = {}
    ready_dir = None
    if args.ready_file is not None:
        ready_path = Path(args.ready_file).expanduser().resolve()
        ready_dir = ready_path.parent
        ready_data = load_ready_file(ready_path, timeout=args.ready_timeout)

    creds = ready_data.get('credentials') if isinstance(ready_data.get('credentials'), dict) else {}
    auth = ready_data.get('auth') if isinstance(ready_data.get('auth'), dict) else {}
    test_account = ready_data.get('testAccount') if isinstance(ready_data.get('testAccount'), dict) else {}

    backend = (
        args.backend
        or ready_data.get('httpsOrigin')
        or ready_data.get('backend')
        or ready_data.get('backendUrl')
        or ready_data.get('url')
        or ready_data.get('baseUrl')
        or ready_data.get('origin')
        or ready_data.get('convexUrl')
        or ready_data.get('convexSiteUrl')
        or ready_data.get('CONVEX_SITE_URL')
    )
    convex_url = args.convex_url or ready_data.get('convexUrl') or ready_data.get('CONVEX_URL') or backend
    convex_site_url = args.convex_site_url or ready_data.get('siteUrl') or ready_data.get('convexSiteUrl') or ready_data.get('CONVEX_SITE_URL') or backend
    cf_worker_url = args.cf_worker_url or ready_data.get('workerUrl') or ready_data.get('cfWorkerUrl') or ready_data.get('CF_WORKER_URL') or backend
    streams_url = ready_data.get('streamsUrl') or cf_worker_url

    if not backend:
        raise ValueError('Missing --backend (or ready-file backend/url)')
    for label, value in [('backend', backend), ('CONVEX_URL', convex_url), ('CONVEX_SITE_URL', convex_site_url),
                         ('CF_WORKER_URL', cf_worker_url), ('LODY_MOBILE_STREAMS_URL', streams_url)]:
        if not str(value).startswith('https://'):
            raise ValueError(f'{label} must be an https:// origin, got {value!r}')

    ca_raw = (
        str(args.ca)
        if args.ca is not None
        else (
            ready_data.get('ca')
            or ready_data.get('caPath')
            or ready_data.get('caPem')
            or ready_data.get('caCertPath')
            or ready_data.get('caCert')
        )
    )
    ca_path = None
    if ca_raw:
        candidate = Path(ca_raw).expanduser()
        if not candidate.is_absolute() and ready_dir is not None and (ready_dir / candidate).exists():
            candidate = ready_dir / candidate
        ca_path = candidate.resolve()

    email = (
        args.email
        or ready_data.get('email')
        or ready_data.get('userEmail')
        or test_account.get('email')
        or creds.get('email')
        or auth.get('email')
    )
    password = (
        args.password
        or ready_data.get('password')
        or ready_data.get('userPassword')
        or test_account.get('password')
        or creds.get('password')
        or auth.get('password')
    )
    if not email or not password:
        raise ValueError('Missing --email and --password (or ready-file credentials)')

    state_url = args.state_url or ready_data.get('stateUrl') or ready_data.get('stateEndpoint') or f"{backend.rstrip('/')}/__state"
    return {
        'backend': backend.rstrip('/'),
        'convexUrl': convex_url.rstrip('/'),
        'convexSiteUrl': convex_site_url.rstrip('/'),
        'cfWorkerUrl': cf_worker_url.rstrip('/'),
        'streamsUrl': streams_url.rstrip('/') if streams_url.rstrip('/') != cf_worker_url.rstrip('/') else '',
        'stateUrl': state_url,
        'caPath': str(ca_path) if ca_path else None,
        'email': email,
        'password': password,
        'userId': test_account.get('userId'),
        'iosPeerPort': ready_data.get('iosPeerPort'),
        'e2eeWorkspaceId': ready_data.get('e2eeWorkspaceId'),
    }


def _needs_prebuild(backend_env):
    """Return (needs_prebuild, needs_assets) to keep repeated fixed-port runs near-instant."""
    ios_root = ROOT / 'apps/ios'
    project_pbxproj = ios_root / 'Lody.xcodeproj/project.pbxproj'
    backend_json = ios_root / '.generated/backend-config.json'
    generated_plist = ios_root / '.generated/Lody/Info.plist'
    runtime_html = ios_root / '.generated/Resources/DataRuntime.html'

    if not (project_pbxproj.is_file() and backend_json.is_file() and generated_plist.is_file() and runtime_html.is_file()):
        return True, True

    try:
        current_cfg = json.loads(backend_json.read_text())
    except (OSError, json.JSONDecodeError):
        return True, True

    for key in BUILD_ORIGINS:
        if current_cfg.get(key, '') != backend_env[key]:
            return True, True

    project_mtime = project_pbxproj.stat().st_mtime
    watch_paths = [
        ios_root / 'project.yml',
        ios_root / 'App/Info.plist',
        ios_root / 'scripts/prebuild-native.py',
    ]
    for path in watch_paths:
        if path.exists() and path.stat().st_mtime > project_mtime:
            return True, True

    for source_dir in (ios_root / 'App', ios_root / 'Extensions'):
        if source_dir.is_dir():
            for item in source_dir.rglob('*.swift'):
                if item.stat().st_mtime > project_mtime:
                    return True, False

    asset_mtime = runtime_html.stat().st_mtime
    for asset_src_dir in (ROOT / 'packages/cloud-runtime/src',):
        if asset_src_dir.is_dir():
            for item in asset_src_dir.rglob('*'):
                if item.is_file() and item.stat().st_mtime > asset_mtime:
                    return False, True

    return False, False


def ensure_built_app(args, config, udid):
    """Run incremental prebuild + verify:build unless --no-rebuild is set; return build detail dict."""
    env = os.environ.copy()
    env.update({key: config[field] for key, field in BUILD_ORIGINS.items()})
    env['LODY_VERIFY_UDID'] = udid
    if args.engine == 'webview':
        env.setdefault('LODY_REQUIRE_RUST_UNIFFI', '0')
    if args.lody_root and not env.get('LODY_GENUI_ROOT'):
        genui = Path(args.lody_root).expanduser().resolve() / 'packages/genui'
        if (genui / 'src/index.ts').is_file():
            env['LODY_GENUI_ROOT'] = str(genui)
    if args.no_rebuild:
        if args.app is not None:
            app_path = args.app.expanduser().resolve()
        else:
            build_args = build_tool.parser.parse_args(['--destination', f'id={udid}'])
            app_path, _ = build_tool.resolve_product(build_tool.xcodebuild(build_args))
        if not app_path.exists():
            raise FileNotFoundError(f'--no-rebuild specified, but app does not exist at {app_path}')
        return {'rebuilt': False, 'prebuildRan': False, 'assetsBundled': False, 'app': str(app_path)}

    needs_prebuild, needs_assets = _needs_prebuild(env)
    if needs_prebuild:
        subprocess.run(['pnpm', '--filter', '@lody-ios/ios', 'prebuild'], cwd=ROOT, env=env, check=True)
    elif needs_assets:
        subprocess.run(['pnpm', '--filter', '@lody-ios/ios', 'bundle'], cwd=ROOT, env=env, check=True)

    build_argv = ['--destination', f'id={udid}', '--json', '--skip-assets']
    result = subprocess.run(
        [sys.executable, str(VERIFICATION_DIR / 'build.py'), *build_argv],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f'verify:build failed:\n{result.stderr}\n{result.stdout}'.strip())
    payload = json.loads(result.stdout.strip().splitlines()[-1])
    app_path = Path(payload['app'])
    return {
        'rebuilt': True,
        'prebuildRan': needs_prebuild,
        'assetsBundled': needs_prebuild or needs_assets,
        'app': str(app_path),
        'derivedData': payload.get('derivedData'),
        'buildLog': payload.get('log'),
    }


def launch_real_app(udid, engine, *, session_status=False, require_termination=False, roost=False, behavior=None):
    """Launch Lody.app without --ui-verify and with real runtime/gate env variables."""
    if require_termination:
        sim_tool.run_simctl('terminate', udid, BUNDLE_ID)
    else:
        sim_tool.terminate_app(udid, BUNDLE_ID)
    launch_env = os.environ.copy()
    launch_env['SIMCTL_CHILD_LODY_USE_RUST_RUNTIME'] = '1' if engine == 'rust' else '0'
    launch_env.pop('SIMCTL_CHILD_LODY_E2E_SESSION_STATUS', None)
    if engine == 'rust':
        if session_status:
            launch_env['SIMCTL_CHILD_LODY_E2E_SESSION_STATUS'] = '1'
        launch_env['SIMCTL_CHILD_LODY_E2E_REQUIRE_RUST_LINKED'] = '1'
        launch_env['SIMCTL_CHILD_LODY_E2E_FORBID_WEBVIEW'] = '1'
    else:
        launch_env.pop('SIMCTL_CHILD_LODY_E2E_REQUIRE_RUST_LINKED', None)
        launch_env.pop('SIMCTL_CHILD_LODY_E2E_FORBID_WEBVIEW', None)

    args = [
        'xcrun',
        'simctl',
        'launch',
        udid,
        BUNDLE_ID,
        '-UITestDisableAnimations',
        '-AppleLanguages',
        '(en)',
        '-AppleLocale',
        'en_US',
        # The one-time notification offer would cover the conversation after the first send.
        '-lody.notifications.offered',
        'YES',
    ]
    if behavior:
        args.extend(['-queuedMessageBehavior', behavior])
    if roost:
        args.extend(['-developerModeEnabled', 'YES', '-roostHistoryExperimentEnabled', 'YES'])
    result = subprocess.run(args, env=launch_env, capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        raise RuntimeError(f'Failed to launch {BUNDLE_ID}: {result.stderr.strip() or result.stdout.strip()}')
    return {
        'stdout': result.stdout.strip(),
        'engine': engine,
        'rustGateRequired': engine == 'rust',
        'webViewForbidden': engine == 'rust',
    }


def fetch_backend_state(state_url, ca_path=None):
    """Query backend /__state snapshot over HTTPS (trusting CA if provided, bypassing env proxies)."""
    context = ssl.create_default_context(cafile=ca_path) if ca_path else ssl.create_default_context()
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        urllib.request.HTTPSHandler(context=context),
    )
    request = urllib.request.Request(state_url, headers={'Accept': 'application/json'})
    with opener.open(request, timeout=10) as response:
        body = response.read().decode('utf-8', errors='replace')
        status = response.status
    try:
        parsed = json.loads(body)
    except json.JSONDecodeError:
        parsed = {'raw': body}
    return {'status': status, 'body': parsed}


def collect_simulator_log(udid, start_timestamp, output_path):
    """Capture Simulator unified logs for ai.lody.mobile since launch."""
    predicate = 'subsystem == "ai.lody.mobile" OR process == "Lody"'
    result = subprocess.run(
        ['xcrun', 'simctl', 'spawn', udid, 'log', 'show', '--style', 'compact', '--start', start_timestamp, '--predicate', predicate],
        capture_output=True,
        text=True,
        timeout=30,
    )
    result.check_returncode()
    output_path.write_text(result.stdout + ('\n' + result.stderr if result.stderr else ''), encoding='utf-8')
    return str(output_path)


def rust_startup_evidence(lines):
    """Require the app's own gate readings and workspace Ready, not just a visible Home."""
    gates = False
    ready = False
    for line in lines:
        if ('WKWebView instantiated count=' in line or 'LODY_E2E_FORBID_WEBVIEW=1:' in line
                or (' webViews=' in line and 'webViews=0' not in line.split())):
            raise AssertionError('WebView construction attempted in Rust mode')
        if 'Rust runtime linked=' in line:
            gates = 'Rust runtime linked=1 forbidWebView=1 webViews=0 ' in line
            ready = False
        elif 'RustRuntimeBackend state=' in line:
            if 'state=failed ' in line:
                raise AssertionError('Rust runtime failed during startup (see simulator.log)')
            ready = gates and 'state=live reason=rust_ready ' in line and line.rstrip().endswith('webViews=0')
    return ready


def wait_for_rust_startup(udid, launch, start, output_path, timeout):
    # log show starts at whole-second resolution. Ignore a previous process on reset/relaunch.
    pid = int(launch['stdout'].rsplit(':', 1)[-1].strip())
    deadline = time.monotonic() + timeout
    while True:
        collect_simulator_log(udid, start, output_path)
        lines = output_path.read_text(encoding='utf-8').splitlines()
        if rust_startup_evidence(line for line in lines if f'Lody[{pid}:' in line):
            return {'rustLinked': True, 'webViewForbidden': True, 'webViewInstantiationCount': 0, 'state': 'rust_ready'}
        if time.monotonic() >= deadline:
            raise AssertionError('Missing linked Rust startup, zero WebView count or workspace Ready (see simulator.log)')
        time.sleep(0.5)


def is_home_visible(items):
    """True only when onboarding-sheet is gone and HomeController + Home content are visible."""
    ids = {item.get('AXUniqueId') for item in items if item.get('AXUniqueId')}
    if 'onboarding-sheet' in ids:
        return False
    has_home = 'home' in ids or 'ipad-home' in ids
    has_chrome = bool(ids.intersection({'home-chat-list', 'home-tab-chats', 'home-new-session', 'home-sync-status', 'ipad-inbox-list'}))
    return has_home and has_chrome


def extract_auth_error(items):
    for item in items:
        if item.get('AXUniqueId') == 'auth-error':
            text = (item.get('AXLabel') or item.get('AXValue') or '').strip()
            if text:
                return text
    return None


def find_element(items, identifier):
    return next((item for item in items if item.get('AXUniqueId') == identifier), None)


SYSTEM_ALERT_ACCEPT_LABELS = {
    'allow',
    '允许',
    '允許',
    'ok',
    'open',
    '打开',
    '開啟',
    'continue',
}


def dismiss_system_alert_if_present(ui, items):
    """Dismiss SpringBoard permission/scheme sheets (e.g. notification prompt on first real launch)."""
    is_springboard = any(item.get('AXUniqueId') == 'SBSwitcherWindow:Main' for item in items)
    if not is_springboard:
        return False
    buttons = [item for item in items if item.get('type') == 'Button' and isinstance(item.get('AXLabel'), str)]
    for preferred in ('allow', '允许', '允許', 'open', '打开', '開啟', 'ok', 'continue'):
        match = next((b for b in buttons if b['AXLabel'].strip().casefold() == preferred), None)
        if match and match.get('frame'):
            ui.tap_frame(match['frame'], post_delay='.4', tap_style='physical')
            return True
    sheet = next((item for item in items if item.get('type') == 'Sheet'), None)
    if sheet is not None:
        fallback = next((b for b in buttons if b['AXLabel'].strip().casefold() in SYSTEM_ALERT_ACCEPT_LABELS and b.get('frame')), None)
        if fallback:
            ui.tap_frame(fallback['frame'], post_delay='.4', tap_style='physical')
            return True
    return False


def ensure_english_keyboard_baseline(ui, udid):
    """Keep US QWERTY keyboard active so AXe composite typing is never intercepted by CJK preedit."""
    ui.simctl('spawn', udid, 'defaults', 'write', 'com.apple.keyboard.preferences', 'AutomaticMinimizationEnabled', '-bool', 'false', check=False)
    ui.simctl('spawn', udid, 'defaults', 'write', 'com.apple.Preferences', 'AppleKeyboards', '-array', 'en_US@sw=QWERTY', check=False)
    ui.simctl('spawn', udid, 'defaults', 'write', 'com.apple.keyboard.preferences', 'KeyboardAutocorrection', '-bool', 'false', check=False)


def perform_login(ui, config, timeout=45.0):
    """Wait for either Onboarding or Home, and complete native email/password sign-in if on Onboarding."""
    def detect_initial_screen(items):
        if dismiss_system_alert_if_present(ui, items):
            return None
        if find_element(items, 'onboarding-sheet'):
            return 'onboarding'
        if is_home_visible(items):
            return 'home'
        return None

    initial = ui.wait(
        detect_initial_screen,
        'Neither onboarding-sheet nor HomeController became visible after launch',
        timeout=timeout,
    )
    if initial == 'home':
        ui.screenshot('03-home-already-signed-in')
        return {'signedInViaUI': False, 'alreadyAuthenticated': True}

    ui.capture('01-onboarding')
    ui.tap_id('auth-email-entry', tap_style='simulator', wait_timeout=5.0)
    ui.wait(
        lambda items: all(find_element(items, i) for i in ('auth.native.email', 'auth.native.password', 'auth-email-submit')),
        'Email sign-in form controls did not appear',
        timeout=15.0,
    )
    ui.capture('02-email-form')
    try:
        ui.fill_and_submit(
            [('auth.native.email', config['email']), ('auth.native.password', config['password'])],
            submit_id='auth-email-submit',
            tap_style='simulator',
        )
    except (subprocess.SubprocessError, RuntimeError):
        raise AssertionError('Could not enter self-host credentials') from None

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        items = ui.state()
        if dismiss_system_alert_if_present(ui, items):
            continue
        err = extract_auth_error(items)
        if err:
            ui.screenshot('login-error')
            raise AssertionError(f'Native email sign-in failed with auth-error: {err}')
        if is_home_visible(items):
            ui.capture('03-home')
            return {'signedInViaUI': True, 'alreadyAuthenticated': False}
        time.sleep(0.25)

    ui.screenshot('login-timeout')
    raise AssertionError('Timed out waiting for onboarding-sheet to dismiss into HomeController')


def _first_session_row(items):
    if any(item.get('AXUniqueId') == 'SBSwitcherWindow:Main' for item in items):
        return None
    reserved = {
        'home', 'ipad-home', 'home-chat-list', 'ipad-inbox-list', 'home-tab-chats',
        'home-tab-today', 'home-tab-pullRequests', 'home-tab-schedules', 'home-tab-settings',
        'home-bottom-pill', 'home-navigation-menu', 'home-menu-customize',
        'home-new-session',
        'home-create', 'home-sync-status', 'workspace-menu', 'project-index', 'archive-delete',
        'LodyKit.LodyPage',
    }
    for item in items:
        uid = item.get('AXUniqueId') or ''
        if not uid or uid in reserved or uid.startswith(('label:', 'label-menu:', 'home-tab-', 'home-menu-item-', 'card:', 'LodyKit.')):
            continue
        if item.get('type') not in (None, 'Button', 'Cell'):
            continue
        frame = item.get('frame') or {}
        if frame.get('height', 0) >= 40 and frame.get('width', 0) >= 120:
            return item
    return None


def matching_session(state, nonce, session_id=None):
    """A title, queued prompt or reply from another session cannot prove a round trip."""
    sessions = state.get('body', {}).get('sessions') or []
    matches = [row for row in sessions if row.get('id') and (not session_id or row['id'] == session_id)
               and row.get('latestUserText') == nonce and row.get('latestAssistantText') == f'Echo: {nonce}']
    return matches[0]['id'] if len(matches) == 1 else None


def wait_for_backend(config, nonce, session_id, timeout):
    deadline = time.monotonic() + timeout
    while True:
        snapshot = fetch_backend_state(config['stateUrl'], ca_path=config['caPath'])
        matched = matching_session(snapshot, nonce, session_id)
        if matched:
            return matched, snapshot
        if time.monotonic() >= deadline:
            raise AssertionError('Missing exact user and assistant messages in the same /__state session')
        time.sleep(.5)


def _wait_clearing_system_alerts(ui, predicate, message, timeout=30.0):
    def wrapped(cur):
        if dismiss_system_alert_if_present(ui, cur):
            return None
        return predicate(cur)

    return ui.wait(wrapped, message, timeout=timeout)


def open_home_tab(ui, destination, *, post_delay='.6', timeout=15.0):
    """Select a Home destination directly if pinned, or via home-tab-more when collapsed."""
    tab_id = f'home-tab-{destination}'
    menu_item_id = f'home-menu-item-{destination}'

    def ready(items):
        if find_element(items, tab_id):
            return 'pinned'
        if find_element(items, menu_item_id):
            return 'menu-open'
        if find_element(items, 'home-tab-more'):
            return 'collapsed'
        return None

    mode = _wait_clearing_system_alerts(
        ui,
        ready,
        f'Neither {tab_id} nor home-tab-more became visible',
        timeout=timeout,
    )
    if mode == 'pinned':
        ui.tap_id(tab_id, post_delay=post_delay)
        return
    if mode == 'collapsed':
        ui.tap_id('home-tab-more', post_delay='.5')
        ui.element(menu_item_id, timeout=timeout)
    ui.tap_id(menu_item_id, post_delay=post_delay)


def history_bubbles(items, nonce):
    """Only accept a message and its scripted reply, never the title or draft."""
    user = assistant = None
    for node in items:
        uid = node.get('AXUniqueId') or ''
        values = (node.get('AXLabel'), node.get('AXValue'))
        if uid.endswith((':user', ':user-text')) and nonce in values:
            user = uid
        if uid.startswith('assistant-') and f'Echo: {nonce}' in values:
            assistant = uid
    if user and assistant and assistant.startswith('assistant-' + user.rsplit(':', 1)[0] + ':'):
        return {'user': user, 'assistant': assistant}


def perform_rust_history(ui, args, launch, start):
    """Open the exact pre-existing daemon session from Home without sending a turn."""
    _wait_clearing_system_alerts(ui, lambda items: find_element(items, args.session_id) if is_home_visible(items) else None,
                                 'Target session missing from Home', timeout=args.reply_timeout)
    ui.capture('05-home-row', reuse_state=True)
    opened_after = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    ui.tap_id(args.session_id)
    try:
        bubbles = _wait_clearing_system_alerts(ui, lambda items: history_bubbles(items, args.nonce),
                                              'Missing linked user and Echo bubbles', timeout=args.reply_timeout)
    finally:
        ui.capture('06-history', reuse_state=True)
    closed_after = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    ui.tap_id('BackButton')
    _wait_clearing_system_alerts(ui, is_home_visible, 'Back did not return to Home')
    ui.capture('07-returned', reuse_state=True)

    markers = {'Rust openSession succeeded': opened_after, 'Rust session decoded synced=true ': opened_after,
               'Rust sessionLiveStatus succeeded state=': opened_after, 'Rust closeSession succeeded': closed_after}
    wait_for_rust_session(ui, launch, start, args.reply_timeout, markers)
    return {'bubbles': bubbles, 'runtime': list(markers)}


def wait_for_rust_session(ui, launch, start, timeout, markers, *, reconnected_at=None):
    """Check the entire process lifetime for errors, and each marker after its triggering action."""
    pid = int(launch['stdout'].rsplit(':', 1)[-1])
    path = ui.output / 'simulator.log'
    deadline = time.monotonic() + timeout
    while True:
        collect_simulator_log(ui.udid, start, path)
        lines = [line for line in path.read_text().splitlines() if f'Lody[{pid}:' in line]
        offline_errors = 0
        for line in lines:
            if 'unsupported_method' in line or 'invalid_runtime_event' in line:
                raise AssertionError('Rust runtime error during session verification (see simulator.log)')
            if 'RustRuntimeBackend' in line and ' failed [' in line:
                if (reconnected_at and line[:23] < reconnected_at
                        and line.endswith('RustRuntimeBackend request_catalog failed [upstream_unavailable]')):
                    offline_errors += 1
                    continue
                raise AssertionError('Rust runtime error during session verification (see simulator.log)')
        missing = [marker for marker, earliest in markers.items()
                   if not any(line[:23] >= earliest and marker in line for line in lines)]
        if rust_startup_evidence(lines) and not missing:
            evidence = {'pid': pid, 'markers': list(markers), 'webViews': 0}
            if reconnected_at:
                evidence.update(reconnectedAt=reconnected_at, offlineCatalogFailures=offline_errors)
            return evidence
        if time.monotonic() >= deadline:
            raise AssertionError(f'Missing Rust session evidence {missing} or runtime readiness for PID {pid}')
        time.sleep(.5)


def verify_rust_chat(ui, launch, start, timeout, *, created=False, sent_after=None, reconnected_at=None):
    markers = {'Rust openSession succeeded': start, 'Rust session decoded synced=true ': reconnected_at or sent_after or start}
    if reconnected_at:
        markers['Rust machinePresence state=live online=1'] = reconnected_at
    if sent_after:
        markers['Rust sendTurn decoded state=accepted webViews=0'] = sent_after
        markers['Rust machinePresence state=live online=1'] = start
        if created:
            markers['Rust createSession decoded state=created webViews=0'] = sent_after
    return wait_for_rust_session(ui, launch, start, timeout, markers, reconnected_at=reconnected_at)


def select_sample_project(ui):
    def button(items, title):
        return next((item for item in items if item.get('type') == 'Button'
                     and (item.get('AXLabel') or '').split(', ', 1)[0] == title), None)

    project = 'sample-repo'
    items = ui.wait(lambda cur: cur if button(cur, project) or button(cur, catalog.text('create.context.chat')) else None,
                    'No project selector on the new chat page')
    if not button(items, project):
        ui.tap_frame(button(items, catalog.text('create.context.chat'))['frame'])
        option = ui.wait(lambda cur: button(cur, project), 'Missing sample-repo project')
        ui.capture('05-project-list', reuse_state=True)
        ui.tap_frame(option['frame'])
    ui.wait(lambda cur: button(cur, project) and not button(cur, catalog.text('create.context.chat')),
            'sample-repo was not selected')
    ui.capture('06-project', reuse_state=True)


def wait_for_home_machine(ui, timeout):
    summary = catalog.text('devices.summary', count=1, total=1)
    _wait_clearing_system_alerts(
        ui, lambda rows: is_home_visible(rows) and
        ((find_element(rows, 'workspace-menu') or {}).get('AXLabel') or '').endswith(', ' + summary),
        'Home did not show the online self-host device', timeout=timeout,
    )


def perform_chat_roundtrip(ui, udid, engine, config, args, launch, start, audit=None):
    """Require one scripted turn in the transcript, the daemon store and the restarted app."""
    encrypted = args.scenario in ENCRYPTED
    marker = audit.register('chat') if encrypted else uuid.uuid4().hex[:16]
    nonce = f'[MARK:{marker}]'
    timeout = args.reply_timeout
    rust = engine == 'rust'
    recovery = getattr(args, 'message_recovery', None)
    if rust or args.scenario == PLAINTEXT_FILES_SCENARIO:
        wait_for_home_machine(ui, max(105, timeout) if encrypted else timeout)
    entered_via = args.session_id
    if not entered_via:
        def entry(items):
            if not is_home_visible(items):
                return None
            return (find_element(items, 'home-new-session') or find_element(items, 'home-create')
                    or _first_session_row(items))
        entered_via = _wait_clearing_system_alerts(ui, entry, 'No chat entry on Home')['AXUniqueId']
    else:
        ui.element(entered_via, timeout=timeout)
    ui.capture('05-home', reuse_state=True)
    ui.tap_id(entered_via)
    created = entered_via in ('home-new-session', 'home-create')
    field = 'create-session-input' if created else 'session-input'
    ui.element(field, timeout=timeout)
    if recovery:
        require(created, 'Recovery must use a fresh chat')
    if created and (rust or args.scenario == PLAINTEXT_FILES_SCENARIO):
        ui.capture('05-create')
        select_sample_project(ui)
    ui.fill_and_submit([(field, nonce)])
    ui.wait(lambda cur: (find_element(cur, 'session-send') or {}).get('enabled'), 'Send is disabled')
    ui.capture('07-draft', reuse_state=True)
    sent_after = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    ui.tap_id('session-send', recover=False)
    ui.capture('08-sent')
    bubbles = _wait_clearing_system_alerts(ui, lambda cur: history_bubbles(cur, nonce),
                                          'Missing matching user and Echo bubbles', timeout=timeout)
    ui.capture('09-reply', reuse_state=True)
    if encrypted:
        # The control service cannot decrypt this turn. Correlate the remote ACP marker
        # and the exact AX turn across a fresh process instead of looking for plaintext.
        poll(lambda: audit.acp_event(marker, 'prompt-end', stop_reason='end_turn'), timeout, 'Missing daemon Echo completion')
        ui.tap_id('BackButton')
        def only_session(items):
            rows = [item['AXUniqueId'] for item in items if re.fullmatch(r'[a-f0-9-]{36}', item.get('AXUniqueId') or '')]
            return rows[0] if len(rows) == 1 and is_home_visible(items) else None
        sid = ui.wait(only_session, 'Expected one session in the fresh encrypted workspace', timeout=timeout)
        snapshot = fetch_backend_state(config['stateUrl'], config['caPath'])
    elif recovery == 'roost':
        # The fixture's messageCount and preview inspect Loro only. Verify the
        # new session by its Roost stream and by reopening the same exact AX turn.
        poll(lambda: audit.acp_event(marker, 'prompt-end', stop_reason='end_turn'), timeout, 'Missing Roost Echo')
        def new_session():
            snap = fetch_backend_state(config['stateUrl'], config['caPath'])
            ids = {row['id'] for row in snap['body']['sessions']} - audit.existing_sessions
            require(len(ids) <= 1, 'Ambiguous new Roost session')
            return (next(iter(ids)), snap) if ids else None
        sid, snapshot = poll(new_session, timeout, 'Missing new Roost session')
    else:
        sid, snapshot = wait_for_backend(config, nonce, None if created else entered_via, timeout)
    if recovery:
        audit.verify_history_store(sid, recovery)
        audit.verify_single_prompt(marker)
    evidence = {}
    if rust:
        evidence['live'] = verify_rust_chat(ui, launch, start, timeout, created=created, sent_after=sent_after)

    restart_start = local_log_timestamp()
    restart = launch_real_app(udid, engine, require_termination=True,
                              roost=args.scenario == 'e2ee-roost' or recovery == 'roost',
                              behavior='queue' if recovery else None)
    ui.invalidate_axe()
    if rust:
        if restart['stdout'] == launch['stdout']:
            raise AssertionError('Expected a new process after termination')
        wait_for_rust_startup(udid, restart, restart_start, ui.output / 'restart.log', timeout)
    _wait_clearing_system_alerts(ui, lambda cur: is_home_visible(cur) and find_element(cur, sid),
                                 'Exact session row missing after relaunch', timeout=timeout)
    ui.capture('10-restarted-home', reuse_state=True)
    ui.tap_id(sid)
    _wait_clearing_system_alerts(ui, lambda cur: history_bubbles(cur, nonce) == bubbles,
                                 'Original turn did not persist after relaunch', timeout=timeout)
    ui.capture('11-persisted', reuse_state=True)
    if rust:
        evidence['restarted'] = verify_rust_chat(ui, restart, restart_start, timeout)
    if args.scenario == 'e2ee-roost':
        evidence['acpPrompts'] = audit.verify_single_prompt(marker)
    return {'nonce': nonce, 'marker': marker, 'sessionId': sid, 'enteredVia': entered_via, 'bubbles': bubbles,
            'runtime': evidence, 'backendState': snapshot, 'restart': restart, 'restartStart': restart_start}


def stop_child(process):
    if process.stdin and not process.stdin.closed:
        process.stdin.close()
    try:
        process.wait(timeout=15)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def start_selfhost_server(lody_root, run_dir, *, access_log=None, split_origins=False):
    """Spawn mobile-selfhost-server.mts from a companion Lody checkout and return (process, ready_file)."""
    root = Path(lody_root).expanduser().resolve()
    server = root / 'apps/cli-rs/parity-e2e/mobile-selfhost-server.mts'
    resolver = root / 'apps/electron/scripts/node-test-ts-resolve.mjs'
    require(server.is_file() and resolver.is_file(), f'Missing mobile-selfhost-server.mts under {root}')
    certs_dir = run_dir / 'certs'
    ready_file = run_dir / 'ready.json'
    env = os.environ.copy()
    for key in ('http_proxy', 'https_proxy', 'all_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NODE_USE_ENV_PROXY'):
        env.pop(key, None)
    # Prefer prebuilt dev-custody binaries when present so startup takes seconds instead of a Cargo build.
    if not env.get('LODY_RUST_CLI_BIN') or not env.get('LODY_SCRIPTED_ACP_BIN'):
        for rel in ('apps/cli-rs/target/e2ee-local/debug', 'apps/cli-rs/target/debug'):
            cli_bin = root / rel / 'lody'
            acp_bin = root / rel / 'lody-scripted-acp'
            if cli_bin.is_file() and acp_bin.is_file():
                env.setdefault('LODY_RUST_CLI_BIN', str(cli_bin))
                env.setdefault('LODY_SCRIPTED_ACP_BIN', str(acp_bin))
                break
    cmd = ['node', '--no-use-env-proxy']
    if access_log is not None:
        env['LODY_E2E_ACCESS_LOG'] = str(access_log)
        cmd.extend(['--require', str(Path(__file__).resolve().with_name('observe.cjs'))])
    cmd.extend([
        '--import', str(resolver),
        str(server),
        '--no-seed-e2ee',
        '--port', '0',
        '--cert-dir', str(certs_dir),
        '--ready-file', str(ready_file),
    ])
    if split_origins:
        cmd.append('--split-origins')
    log_file = (run_dir / 'selfhost-server.log').open('wb')
    process = subprocess.Popen(cmd, cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=log_file, stderr=subprocess.STDOUT)
    return process, ready_file, log_file


def rewrite_session_access_payload(body_bytes, mode):
    """Rewrite a Convex machines:listSessionAccess query payload for plaintext-files E2E modes."""
    if mode == 'owner':
        return body_bytes, None
    data = json.loads(body_bytes.decode('utf-8'))
    if data.get('status') != 'success' or not isinstance(data.get('value'), list):
        return body_bytes, None
    rows = data['value']
    if mode == 'denied':
        data['value'] = []
    elif mode == 'teammate':
        for row in rows:
            if isinstance(row, dict):
                row['canManage'] = False
    elif mode == 'null-context':
        for row in rows:
            if isinstance(row, dict):
                row['codeCollabV3StreamsContext'] = None
    else:
        raise ValueError(f'Unsupported session access mode: {mode}')
    return json.dumps(data).encode('utf-8'), len(data['value'])


class SessionAccessForwarder:
    """Transparent local HTTPS forwarder for selfhost E2E (listSessionAccess modes + WebView CORS/WS)."""

    def __init__(self, upstream_url, ca_path, mode='owner', *, port=0):
        self.upstream = urlsplit(upstream_url)
        self.upstream_origin = f'{self.upstream.scheme}://{self.upstream.netloc}'
        self.ca_path = Path(ca_path).resolve()
        self.cert_path = self.ca_path.with_name('server-cert.pem')
        self.key_path = self.ca_path.with_name('server-key.pem')
        require(
            self.cert_path.is_file() and self.key_path.is_file(),
            f'Missing server-cert.pem / server-key.pem beside CA {self.ca_path}',
        )
        self.mode = mode
        self.requested_port = port
        self.queries = []
        self._lock = threading.Lock()
        self._client_ssl = ssl.create_default_context(cafile=str(self.ca_path))
        self._server = None
        self._thread = None

    @property
    def origin(self):
        return f'https://127.0.0.1:{self._server.server_address[1]}'

    def start(self):
        forwarder = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def log_message(self, fmt, *args):
                return

            def _tunnel_websocket(self):
                raw_sock = socket.create_connection((forwarder.upstream.hostname, forwarder.upstream.port), timeout=15)
                upstream_sock = forwarder._client_ssl.wrap_socket(raw_sock, server_hostname=forwarder.upstream.hostname)
                upstream_sock.settimeout(None)
                self.connection.settimeout(None)
                try:
                    lines = [f'{self.command} {self.path} HTTP/1.1']
                    for k, v in self.headers.items():
                        if k.lower() == 'host':
                            lines.append(f'Host: {forwarder.upstream.netloc}')
                        else:
                            lines.append(f'{k}: {v}')
                    raw_req = ('\r\n'.join(lines) + '\r\n\r\n').encode('latin-1')
                    upstream_sock.sendall(raw_req)
                    sockets = [self.connection, upstream_sock]
                    while True:
                        readable, _, _ = select.select(sockets, [], [], 60)
                        if not readable:
                            continue
                        for src in readable:
                            dst = upstream_sock if src is self.connection else self.connection
                            try:
                                chunk = src.recv(65536)
                            except OSError:
                                return
                            if not chunk:
                                return
                            try:
                                dst.sendall(chunk)
                            except OSError:
                                return
                finally:
                    upstream_sock.close()
                    self.close_connection = True

            def _proxy(self):
                if (self.headers.get('Upgrade') or '').lower() == 'websocket':
                    self._tunnel_websocket()
                    return
                length = int(self.headers.get('Content-Length') or '0')
                req_body = self.rfile.read(length) if length > 0 else b''
                hop_by_hop = {'host', 'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
                              'te', 'trailers', 'transfer-encoding', 'upgrade', 'accept-encoding'}
                fwd_headers = {k: v for k, v in self.headers.items() if k.lower() not in hop_by_hop}
                fwd_headers['Host'] = forwarder.upstream.netloc
                fwd_headers['Connection'] = 'close'
                conn = http.client.HTTPSConnection(
                    forwarder.upstream.hostname,
                    forwarder.upstream.port,
                    context=forwarder._client_ssl,
                    timeout=35,
                )
                try:
                    conn.request(self.command, self.path, body=req_body if req_body else None, headers=fwd_headers)
                    resp = conn.getresponse()
                    resp_body = resp.read()
                    status = resp.status
                    reason = resp.reason
                    headers = resp.getheaders()
                finally:
                    conn.close()

                req_path = urlsplit(self.path).path
                if self.command == 'POST' and req_path == '/api/query' and status == 200:
                    try:
                        req_json = json.loads(req_body.decode('utf-8'))
                    except Exception:
                        req_json = None
                    if isinstance(req_json, dict) and req_json.get('path') == 'machines:listSessionAccess':
                        with forwarder._lock:
                            active_mode = forwarder.mode
                        rewritten, count = rewrite_session_access_payload(resp_body, active_mode)
                        resp_body = rewritten
                        with forwarder._lock:
                            forwarder.queries.append({'mode': active_mode, 'rows': count})

                if self.command == 'POST' and req_path == '/api/loro-streams/token' and status == 200:
                    try:
                        token_json = json.loads(resp_body.decode('utf-8'))
                        if isinstance(token_json, dict):
                            if token_json.get('gatewayBaseUrl') == forwarder.upstream_origin:
                                token_json['gatewayBaseUrl'] = forwarder.origin
                            if isinstance(token_json.get('routeCandidates'), list):
                                for item in token_json['routeCandidates']:
                                    if isinstance(item, dict) and item.get('gatewayBaseUrl') == forwarder.upstream_origin:
                                        item['gatewayBaseUrl'] = forwarder.origin
                            resp_body = json.dumps(token_json).encode('utf-8')
                    except Exception:
                        pass

                out_headers = []
                saw_allow_origin = False
                saw_allow_creds = False
                saw_allow_headers = False
                saw_allow_methods = False
                saw_expose_headers = False
                req_origin = (self.headers.get('Origin') or '').strip()
                req_cors_headers = self.headers.get('Access-Control-Request-Headers') or ''
                for k, v in headers:
                    kl = k.lower()
                    if kl in {'transfer-encoding', 'content-length', 'connection', 'keep-alive'}:
                        continue
                    if kl == 'access-control-allow-origin':
                        saw_allow_origin = True
                        if req_origin == 'https://lody.ai':
                            v = req_origin
                    elif kl == 'access-control-allow-credentials':
                        saw_allow_creds = True
                    elif kl == 'access-control-allow-methods':
                        saw_allow_methods = True
                    elif kl == 'access-control-expose-headers':
                        saw_expose_headers = True
                    elif kl == 'access-control-allow-headers':
                        saw_allow_headers = True
                        extras = [h.strip() for h in req_cors_headers.split(',') if h.strip()]
                        existing_low = {h.strip().lower() for h in v.split(',') if h.strip()}
                        for extra in ['X-Request-ID', *extras]:
                            if extra.lower() not in existing_low:
                                v = f'{v}, {extra}'
                                existing_low.add(extra.lower())
                    out_headers.append((k, v))
                if req_origin == 'https://lody.ai':
                    if not saw_allow_origin:
                        out_headers.append(('Access-Control-Allow-Origin', req_origin))
                    if not saw_allow_creds:
                        out_headers.append(('Access-Control-Allow-Credentials', 'true'))
                    if not saw_expose_headers:
                        out_headers.append((
                            'Access-Control-Expose-Headers',
                            'Set-Better-Auth-Cookie, Stream-Next-Offset, Stream-Prev-Offset, '
                            'Stream-End-Offset, Stream-At-Start, Stream-At-Retained-Start, '
                            'Stream-Up-To-Date, Stream-Server-Time-Ms, Stream-SSE-Data-Encoding, '
                            'Stream-Content-Offset, Stream-Snapshot-Offset, Stream-Error-Code, '
                            'Stream-Closed, Producer-Epoch, Producer-Seq, Content-Encoding, Content-Length, ETag',
                        ))
                    if self.command == 'OPTIONS' and not saw_allow_methods:
                        out_headers.append(('Access-Control-Allow-Methods', 'GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS'))
                if self.command == 'OPTIONS' and not saw_allow_headers and req_cors_headers:
                    out_headers.append(('Access-Control-Allow-Headers', req_cors_headers))

                self.send_response(status, reason)
                for k, v in out_headers:
                    self.send_header(k, v)
                self.send_header('Content-Length', str(len(resp_body)))
                self.send_header('Connection', 'close')
                self.end_headers()
                if resp_body:
                    self.wfile.write(resp_body)

            do_GET = _proxy
            do_POST = _proxy
            do_PUT = _proxy
            do_DELETE = _proxy
            do_PATCH = _proxy
            do_HEAD = _proxy
            do_OPTIONS = _proxy

        class ReusableThreadingHTTPSServer(http.server.ThreadingHTTPServer):
            allow_reuse_address = True

        bind_port = self.requested_port
        try:
            self._server = ReusableThreadingHTTPSServer(('127.0.0.1', bind_port), Handler)
        except OSError:
            self._server = ReusableThreadingHTTPSServer(('127.0.0.1', 0), Handler)
        server_ssl = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server_ssl.load_cert_chain(certfile=str(self.cert_path), keyfile=str(self.key_path))
        self._server.socket = server_ssl.wrap_socket(self._server.socket, server_side=True)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self

    def stop(self):
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None


def plaintext_files_roundtrip(ui, udid, engine, args, sid, forwarder):
    """Verify Project Files browsing & preview across plaintext machines:listSessionAccess modes."""
    timeout = args.reply_timeout
    archived_copy = catalog.text('files.error.archived')
    denied_copy = catalog.text('files.error.permissionDenied')
    dir_error_copy = catalog.text('files.error.directory')
    phases = ['teammate', 'null-context', 'denied'] if args.session_access_mode == 'matrix' else [args.session_access_mode]
    results = {}

    for index, phase in enumerate(phases):
        if forwarder is not None:
            with forwarder._lock:
                forwarder.mode = phase
                before_queries = len(forwarder.queries)
        else:
            before_queries = 0

        if index > 0:
            launch_real_app(udid, engine, require_termination=True)
            ui.invalidate_axe()
            _wait_clearing_system_alerts(
                ui,
                lambda cur: is_home_visible(cur) and find_element(cur, sid),
                f'Session {sid} did not reappear after relaunch for phase {phase}',
                timeout=timeout,
            )
            ui.tap_id(sid)

        ui.element('chat-more', timeout=timeout)
        ui.tap_id('chat-more', post_delay='.5')
        ui.axe('tap', '--label', 'Project Files')

        if phase == 'denied':
            def denied_settled(items):
                if UI.find_text(items, archived_copy):
                    return ('archived_bug', archived_copy)
                if UI.find_text(items, denied_copy):
                    return ('denied_ok', denied_copy)
                if UI.find_text(items, dir_error_copy):
                    return ('dir_error', dir_error_copy)
                return None

            kind, text = ui.wait(
                denied_settled,
                'Project Files did not show a permission error in denied mode',
                timeout=timeout,
            )
            ui.capture(f'files-{phase}')
            require(
                kind == 'denied_ok',
                f'Expected "{denied_copy}" in denied mode, but saw "{text}" ({kind})',
            )
            results[phase] = {'status': 'denied_ok', 'message': text}
        else:
            expected_entries = {'entry:README.md', 'entry:src'}

            def listing_settled(items):
                ids = {n.get('AXUniqueId') for n in items}
                if expected_entries <= ids:
                    return ('ok', '')
                for label in (archived_copy, denied_copy, dir_error_copy):
                    if UI.find_text(items, label):
                        return ('error', label)
                return None

            kind, err_text = ui.wait(
                listing_settled,
                f'Project Files neither loaded entries nor surfaced an error in {phase} mode',
                timeout=timeout,
            )
            ui.capture(f'files-{phase}-list')
            require(
                kind == 'ok',
                f'Project Files failed in {phase} mode with visible error: "{err_text}"',
            )
            ui.tap_id('entry:README.md')
            ui.wait(
                lambda items: find_element(items, 'file-share') or find_element(items, 'file-preview-toggle'),
                f'README.md preview did not load in {phase} mode',
                timeout=timeout,
            )
            ui.capture(f'files-{phase}-preview')
            ui.tap_id('file-back', post_delay='.4')
            results[phase] = {'status': 'previewed', 'file': 'README.md'}

        if forwarder is not None:
            with forwarder._lock:
                phase_queries = forwarder.queries[before_queries:]
            require(
                any(q['mode'] == phase for q in phase_queries),
                f'Expected machines:listSessionAccess query during phase {phase}',
            )
            results[phase]['sessionAccessQueries'] = len(phase_queries)

    return results


def resolve_rust_binaries(lody_root, env=None, *, cwd=None):
    """Resolve Rust CLI and scripted ACP binaries, respecting env overrides and CARGO_TARGET_DIR."""
    env = os.environ if env is None else env
    root = Path(lody_root).expanduser().resolve()
    cli_dir = root / 'apps/cli-rs'
    base_cwd = Path.cwd() if cwd is None else Path(cwd).expanduser().resolve()
    cargo_target = (env.get('CARGO_TARGET_DIR') or '').strip()
    if cargo_target:
        target_path = Path(cargo_target).expanduser()
        if target_path.is_absolute():
            target_debug_dir = target_path.resolve() / 'debug'
        else:
            candidates = [
                (base_cwd / target_path).resolve() / 'debug',
                (root / target_path).resolve() / 'debug',
                (cli_dir / target_path).resolve() / 'debug',
            ]
            target_debug_dir = next((path for path in candidates if path.is_dir()), candidates[-1])
    else:
        target_debug_dir = cli_dir / 'target/debug'

    cli_override = (env.get('LODY_RUST_CLI_BIN') or '').strip()
    if cli_override:
        cli_path = Path(cli_override).expanduser()
        lody_bin = (cli_path if cli_path.is_absolute() else base_cwd / cli_path).resolve()
    else:
        lody_bin = target_debug_dir / 'lody'

    acp_override = (env.get('LODY_SCRIPTED_ACP_BIN') or '').strip()
    if acp_override:
        acp_path = Path(acp_override).expanduser()
        acp_bin = (acp_path if acp_path.is_absolute() else base_cwd / acp_path).resolve()
    elif cargo_target:
        acp_bin = target_debug_dir / 'lody-scripted-acp'
    elif cli_override and (lody_bin.parent / 'lody-scripted-acp').is_file():
        acp_bin = lody_bin.parent / 'lody-scripted-acp'
    else:
        acp_bin = target_debug_dir / 'lody-scripted-acp'

    return lody_bin, acp_bin


def recovery_save_target(items):
    if find_element(items, 'workspace-create-done-button'):
        return None
    save = next((n for n in items if n.get('AXLabel') in ('Save', '存储', '保存')), None)
    if save:
        if not save.get('enabled', True):
            return None
        frame = save['frame']
        return frame['x'] + frame['width'] / 2, frame['y'] + frame['height'] / 2
    # Files sometimes exposes only Cancel to AXe. Wait for its navigation
    # row before tapping the trailing action, never the underlying app.
    cancel = next((n for n in items if n.get('AXLabel') in ('Cancel', '取消')), None)
    if cancel:
        frame = cancel['frame']
        return items[0]['frame']['width'] - 42, frame['y'] + frame['height'] / 2
    return None


def stable_recovery_action():
    # Files can move its navigation row during presentation and briefly
    # disappear from the accessibility tree. A single frame can miss Save.
    previous = None

    def ready(items):
        nonlocal previous
        if (find_element(items, 'workspace-create-done-button') or {}).get('enabled'):
            return 'done'
        target = recovery_save_target(items)
        stable = target == previous
        previous = target
        return target if stable else None

    return ready


def create_and_pair(ui, config, args, audit, resources, launch, start):
    timeout = args.reply_timeout
    root = args.lody_root.resolve()
    lody_bin, acp_bin = resolve_rust_binaries(root)
    require(
        lody_bin.is_file() and acp_bin.is_file(),
        f'Missing connected CLI or ACP (lody={lody_bin}, lody-scripted-acp={acp_bin})',
    )
    ui.tap_id('workspace-menu')
    ui.tap_id('workspace-create-row', post_delay='.55')
    ui.element('workspace-create-name-field')
    ui.axe('tap', '--id', 'workspace-create-kind-encrypted', '--post-delay', '.4')
    name = 'Live' + uuid.uuid4().hex[:6]
    password = os.urandom(14).hex()
    ui.element('workspace-create-password-field')
    # On first focus iOS may interrupt secure typing to offer a password.
    # Refocusing the secure field replaces the incomplete value.
    for key, value in [('name', name), ('password', password), ('confirm', password), ('password', password)]:
        ui.tap_id('workspace-create-' + key + '-field', post_delay='.65')
        try:
            ui.axe('type', value, recover=False)
        except (subprocess.SubprocessError, RuntimeError):
            raise AssertionError('Could not enter workspace credentials') from None
        time.sleep(.45)
        if key == 'confirm' and ui.element('workspace-create-submit-button').get('enabled'):
            break
    ui.wait(lambda cur: (find_element(cur, 'workspace-create-submit-button') or {}).get('enabled'),
            'Workspace form was not ready', timeout=timeout)
    ui.tap_id('workspace-create-submit-button', recover=False)
    ui.element('workspace-create-save-recovery-button', timeout=timeout)
    ui.tap_id('workspace-create-save-recovery-button')
    # One retry if Files remains open. Only the app's readback completes the step.
    for _ in range(2):
        action = ui.wait(stable_recovery_action(), 'No stable Save action or verified export', timeout=timeout)
        if action == 'done':
            break
        x, y = action
        ui.axe('tap', '-x', str(x), '-y', str(y), '--tap-style', 'simulator', recover=False)
    else:
        ui.wait(lambda cur: (find_element(cur, 'workspace-create-done-button') or {}).get('enabled'),
                'Recovery export was not verified', timeout=timeout)
    ui.tap_id('workspace-create-done-button', post_delay='1')
    ui.wait(lambda cur: name in ((find_element(cur, 'workspace-menu') or {}).get('AXLabel') or ''),
            'New workspace not selected', timeout=timeout)
    check_mode(ui, launch, start, True, timeout)
    require(any(e.get('rpc') == 'e2eeWorkspaces:create' and e.get('result') == 'success' for e in audit.events()),
            'Missing workspace creation RPC')
    ui.element('home-open-download', timeout=timeout)
    if not find_element(ui.state(), 'home-copy-install-command'):
        ui.tap_id('home-machine-pairing-generate')
    ui.tap_id('home-copy-install-command')
    command = ui.simctl('pbpaste', ui.udid).stdout
    offer = re.search(r"--e2ee-offer\s+'?([a-zA-Z0-9_-]{200,})", command)
    require(offer, 'No pairing offer copied')

    # Use only the newly provisioned local test account, never desktop login state.
    machine = Path(resources.enter_context(tempfile.TemporaryDirectory(dir='/tmp', prefix='ios-pair-')))
    data, home = machine / 'data', machine / 'home'
    data.mkdir()
    home.mkdir()
    machine_id = str(uuid.uuid4())
    source = audit.root / 'd/credentials.json'
    require(not source.is_symlink(), 'Unexpected test credential path')
    creds = json.loads(source.read_text())
    require(creds['user']['id'] == config['userId'], 'Self-host account mismatch')
    creds['machine'] = dict(machineId=machine_id, machineName='Live-' + machine_id[:8])
    (data / 'machine-id').write_text(machine_id + '\n')
    (data / 'credentials.json').write_text(json.dumps(creds))
    audit.acp = machine / 'acp.jsonl'
    env = dict(HOME=str(home), PATH=os.environ['PATH'], LODY_HOME=str(home), LODY_DATA_DIR=str(data),
               LODY_PLATFORM='cloud', LODY_E2E='1', LODY_E2EE_DEV_CUSTODY='1', LODY_AUTH_URL=config['convexUrl'],
               LODY_AUTH_SITE_URL=config['convexSiteUrl'], LODY_SERVER_URL=config['cfWorkerUrl'],
               LODY_LORO_STREAMS_BASE_URL=config['streamsUrl'] or config['cfWorkerUrl'], LODY_CA_BUNDLE=config['caPath'],
               LODY_LORO_STREAMS_WS_ENABLED='1', LODY_SCRIPTED_ACP_LOG=str(audit.acp),
               LODY_RUST_CLI_BIN=str(lody_bin), ACP_BIN=str(acp_bin))
    pair = subprocess.Popen([lody_bin, 'machine', 'pair', '--e2ee-offer', '-', '--json'],
                            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            env=env, cwd=machine)
    resources.callback(stop_child, pair)
    pair.stdin.write(offer.group(1).encode())
    pair.stdin.close()
    ui.element('home-machine-pairing-approve', timeout=timeout)
    require(machine_id in ui.element('home-machine-pairing-status')['AXLabel'], 'Unexpected pairing claimant')
    wait_for_rust_session(ui, launch, start, timeout, {'op=poll status=claimed autoApproved=false': start})
    before = audit.events()
    begin = max(i for i, e in enumerate(before) if e.get('rpc') == 'e2eeMachinePairing:begin')
    grants = {'e2eeMachinePairing:authorizeExisting', 'e2eeWorkspaces:appendRecord',
              'e2eeMailbox:put', 'e2eeMachinePairing:complete'}
    require(pair.poll() is None and not any(e.get('rpc') in grants for e in before[begin:]),
            'Pairing granted access before approval')
    ui.tap_id('home-machine-pairing-approve', recover=False)
    require(pair.wait(timeout=timeout) == 0, 'CLI pairing failed')
    ui.wait(lambda items: (find_element(items, 'home-machine-pairing-dismiss') or {}).get('AXLabel') == 'Done',
            'Pairing did not finish', timeout=timeout)
    ui.tap_id('home-machine-pairing-dismiss')
    daemon = subprocess.Popen(['node', '--import', './apps/electron/scripts/node-test-ts-resolve.mjs',
                               Path(__file__).with_name('paired-daemon.mjs').resolve(), machine, machine_id, audit.workspace],
                              cwd=root, env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    resources.callback(stop_child, daemon)
    def project_ready():
        require(daemon.poll() is None, 'Paired daemon exited before project registration')
        return (machine / 'project').is_file()
    poll(project_ready, timeout, 'Missing registered sample project')
    audit.repo = Path((machine / 'project').read_text()).resolve()
    require(machine.resolve() in audit.repo.parents, 'Unexpected daemon project path')
    return dict(workspace=audit.workspace, machineId=machine_id, grantsBeforeApproval=0)


def today_roundtrip(ui, audit, args, launch, start):
    nonce = 'Today' + audit.register('today')
    day = datetime.now().date().isoformat()
    def row(items):
        for item in items:
            identifier = item.get('AXUniqueId') or ''
            if re.fullmatch('today-row-[^@]+@.+', identifier) and nonce in UI.visible_texts(UI._walk(item)):
                return identifier
    if not is_home_visible(ui.state()):
        ui.tap_id('BackButton')
    open_home_tab(ui, 'today', timeout=args.reply_timeout)
    ui.tap_id('today-append-' + day, post_delay='.6')
    ui.element('today-nav-done')
    before = audit.today_offset(day)
    ui.axe('type', nonce, recover=False)
    ui.tap_id('today-nav-done')
    saved = ui.wait(row, 'Missing exact saved Today row')
    ui.capture('today-saved')
    poll(lambda: audit.today_offset(day) > before, args.reply_timeout, 'Today stream did not advance')
    check_mode(ui, launch, start, True, args.reply_timeout)
    since = local_log_timestamp()
    restart = launch_real_app(ui.udid, 'rust', require_termination=True)
    require(restart['stdout'] != launch['stdout'], 'Today did not cold restart')
    ui.invalidate_axe()
    check_mode(ui, restart, since, True, args.reply_timeout)
    open_home_tab(ui, 'today', timeout=args.reply_timeout)
    ui.wait(lambda items: row(items) == saved, 'Restored Today row or note differs', timeout=args.reply_timeout)
    ui.capture('today-restored')
    return dict(row=saved, before=before, after=audit.today_offset(day), restart=restart, restartStart=since)


def paste_attachment(ui, name, content):
    import select
    sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
    with tempfile.TemporaryDirectory() as path:
        binary = Path(path) / 'attachment'
        subprocess.run(['xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-sdk', sdk, '-target', 'arm64-apple-ios16.4-simulator',
                        Path(__file__).with_name('attachment.swift'), '-o', binary], timeout=90, check=True)
        with subprocess.Popen(['xcrun', 'simctl', 'spawn', ui.udid, binary, name, content],
                              stdout=subprocess.PIPE) as provider:
            try:
                require(select.select([provider.stdout], [], [], 15)[0] and provider.stdout.readline().strip() == b'READY',
                        'Attachment provider did not start')
                ui.tap_id('session-input')
                frame = ui.element('session-input')['frame']
                ui.axe('touch', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2),
                       '--down', '--up', '--delay', '.8')
                paste = ui.wait(lambda items: max(
                    (n for n in items if n.get('AXLabel') == catalog.system('paste')),
                    key=lambda n: n['frame']['width'] * n['frame']['height'], default=None,
                ), 'Missing Paste in edit menu')
                ui.tap_frame(paste['frame'], post_delay='.5')
                if UI.find_text(ui.state(), 'Allow Paste'):
                    ui.axe('tap', '--label', 'Allow Paste')
                ui.wait_for_text(name)
            finally:
                provider.terminate()


def attachment_card(items, name):
    # The identifier may end in a local UUID even after upload. The cell
    # exposes upload progress as its accessibility value while loading.
    label = catalog.format_value(catalog.text('native.chat.attachment.preview'), [name])
    cards = [n for n in items if ':attachment:' in (n.get('AXUniqueId') or '')
             and n.get('AXLabel') == label]
    if len(cards) == 1 and not cards[0].get('AXValue'):
        return cards[0]


def files_roundtrip(ui, audit, args, sid):
    name = 'Live-' + uuid.uuid4().hex[:8] + '.txt'
    content = 'ATTACH' + audit.register('attachment')
    before = len(audit.events())
    paste_attachment(ui, name, content)
    send_text(ui, '[MARK:' + audit.register('caption') + ']')
    item = ui.wait(lambda items: attachment_card(items, name), 'Missing unique uploaded attachment',
                   timeout=args.reply_timeout)
    temp = Path(ui.simctl('get_app_container', ui.udid, BUNDLE_ID, 'data').stdout.strip()) / 'tmp'
    original = set(temp.rglob(name))
    ui.tap_frame(item['frame'])
    ui.element('QLPreviewControllerView', timeout=args.reply_timeout)
    poll(lambda: any(p.read_bytes() == content.encode() for p in set(temp.rglob(name)) - original),
         args.reply_timeout, 'Downloaded file bytes differ')
    evidence = audit.attachment(sid, len(content.encode()), after=before)
    ui.capture('decrypted-preview')
    ui.tap_id('QLOverlayDoneButtonAccessibilityIdentifier', post_delay='.6')
    filename = 'RPC' + audit.register('directory') + '.txt'
    with (audit.repo / filename).open('x') as f:
        f.write('directory probe')
    ui.element('chat-more', timeout=args.reply_timeout)
    ui.tap_id('chat-more', post_delay='.5')
    last = audit.last_entry()
    ui.axe('tap', '--label', 'Project Files')
    expected = {'entry:' + filename, 'entry:README.md', 'entry:src'}
    ui.wait(lambda items: expected <= {n.get('AXUniqueId') for n in items},
            'Missing actual daemon directory entries', timeout=args.reply_timeout)
    evidence['requestId'] = poll(lambda: audit.rpc_pair(last), args.reply_timeout,
                                 'No encrypted list-dir request/response with matching ID')
    ui.capture('project-files')
    return evidence


def check_mode(ui, launch, start, encrypted, timeout):
    """Bind Ready to the most recent workspace activation in this process."""
    path = ui.output / 'simulator.log'
    pid = int(launch['stdout'].rsplit(':', 1)[-1])
    def ready():
        collect_simulator_log(ui.udid, start, path)
        lines = [line for line in path.read_text().splitlines() if f'Lody[{pid}:' in line]
        require(not any(re.search('WriterNotBound|e2ee_attachment_unavailable|upstream_unavailable', line)
                        for line in lines), 'Runtime reported a failed write, attachment or upstream RPC')
        if not rust_startup_evidence(lines):
            return False
        gates = [line for line in lines if 'Rust runtime linked=' in line]
        return gates and gates[-1].endswith(' encrypted=' + str(encrypted).lower())
    poll(ready, timeout, 'Missing Ready in the expected workspace mode')
    return dict(pid=pid, encrypted=encrypted, webViews=0, WriterNotBound=0)


def send_text(ui, prompt):
    ui.fill_and_submit([('session-input', prompt)])
    ui.wait(lambda cur: (find_element(cur, 'session-send') or {}).get('enabled'), 'Send is disabled')
    sent = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    ui.tap_id('session-send', recover=False)
    return sent


def verify_followup(ui, launch, start, timeout, sent, markers):
    # The previous turn may still be settling. Callers also require its successor's
    # matching remote completion and visible Echo before accepting a queued receipt.
    runtime = wait_for_rust_session(ui, launch, start, timeout, {
        'Rust session decoded synced=true ': sent, 'Rust sendTurn decoded state=': sent, **markers,
    })
    states = [m[1] for line in (ui.output / 'simulator.log').read_text().splitlines()
              if line[:23] >= sent and f"Lody[{runtime['pid']}:" in line
              and (m := re.search(r'Rust sendTurn decoded state=(\w+) webViews=0', line))]
    require(states and all(state in ('accepted', 'queued') for state in states),
            'Recovery send was rejected or its receipt was missing')


def encrypted_resume(ui, audit, args, launch, start):
    """Finish a remote turn while iOS is suspended, then continue in the same process."""
    timeout = args.reply_timeout
    pid = int(launch['stdout'].rsplit(':', 1)[-1])
    hold = audit.register('hold')
    result = audit.register('background-reply')
    with tempfile.TemporaryDirectory(dir='/tmp', prefix='ios-hold-') as barrier:
        send_text(ui, f'[MARK:{hold}] [SCRIPTED:HOLD:{barrier}]')
        ui.wait_for_text('Hold started.', timeout=timeout)
        poll(lambda: (Path(barrier) / 'entered').is_file(), timeout, 'Missing daemon hold barrier')
        leaving = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
        ui.axe('button', 'home', recover=False)

        def suspended():
            path = ui.output / 'simulator.log'
            collect_simulator_log(ui.udid, start, path)
            return any(line[:23] >= leaving and f'Lody[{pid}:' in line
                       and 'RustRuntimeBackend state=background ' in line for line in path.read_text().splitlines())

        poll(suspended, timeout, 'Rust did not suspend before the remote reply')
        (Path(barrier) / 'release').write_text(result)
        poll(lambda: audit.acp_event(hold, 'prompt-end', stop_reason='end_turn'), timeout,
             'Agent did not finish while the app was in the background')

    returning = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    resumed = ui.simctl('launch', ui.udid, BUNDLE_ID)
    require(resumed.stdout.strip() == launch['stdout'], 'Foregrounding unexpectedly restarted the app')
    ui.invalidate_axe()
    ui.wait_for_text('Hold released: ' + result, timeout=timeout, case_sensitive=True)
    ui.wait_absent('session-stop', timeout=timeout)
    ui.capture('background-reply')
    marker = audit.register('resume')
    prompt = f'[MARK:{marker}]'
    sent = send_text(ui, prompt)
    bubbles = ui.wait(lambda items: history_bubbles(items, prompt), 'No Echo after resume', timeout=timeout)
    poll(lambda: audit.acp_event(marker, 'prompt-end', stop_reason='end_turn'), timeout,
         'Missing remote completion after resume')
    verify_followup(ui, launch, start, timeout, sent, {
        'RustRuntimeBackend state=live reason=rust_resumed ': returning,
        'Rust machinePresence state=live online=1': returning,
    })
    ui.capture('resume-echo')
    # A fresh Rust event can still be lost before Home sees the first live list.
    ui.tap_id('BackButton')
    wait_for_home_machine(ui, timeout)
    ui.capture('resume-home', reuse_state=True)
    return dict(pid=pid, bubbles=bubbles, onlineMachines=1, holdPrompts=audit.verify_single_prompt(hold, mode='hold'),
                replyPrompts=audit.verify_single_prompt(marker))


def recovery_cache(ui, config, audit, sid):
    data = sim_tool.get_app_container(ui.udid)
    app = sim_tool.get_app_container(ui.udid, container_type='app')
    built = plistlib.loads((app / 'Info.plist').read_bytes())['LodyBackends']
    return RecoveryCache(data, built, config, audit.plaintext, sid)


def new_message():
    marker = uuid.uuid4().hex[:12]
    return marker, f'[MARK:{marker}]'


def check_delivery_position(rows, key):
    # A visible AX button can still be covered by the connecting pill.
    overlay = find_element(rows, 'chat-overlay-status')
    if not overlay:
        return
    for suffix in (':pending', ':delivery'):
        row = find_element(rows, key + suffix)
        if not row:
            continue
        a, b = overlay['frame'], row['frame']
        clear = (a['x'] + a['width'] <= b['x'] or b['x'] + b['width'] <= a['x']
                 or a['y'] + a['height'] <= b['y'] or b['y'] + b['height'] <= a['y'])
        require(clear, 'Connection status covers the pending input action')


def queue_steer_action(rows):
    # The previous turn can already say "Steered" while the menu opens.
    label = catalog.text('native.chat.composer.steer')
    return next((r for r in rows if r.get('role') in ('AXButton', 'AXMenuItem')
                 and r.get('enabled') and r.get('AXLabel') == label), None)


def pending_steer_action(item, row, key, target, revision, operation, *, restarted):
    # The sender can exhaust its bounded checks while the link is cut.
    # Only the retained, unresolved queue move may explain the repair action.
    require(row and row.get('guide') is True and row.get('steerTarget') == target
            and row.get('queueSourceId') == key and row.get('queueSourceCid'),
            'Lost the original queue-to-Steer target or source')
    if revision:
        require(row['queueSourceCid'] == revision and row.get('queueSourceRevision') == revision[4:]
                and operation and row.get('queueOperationId') == operation,
                'Changed the pending Steer revision or operation')
    blocked = row.get('handoffBlocked') is True
    button = item.get('role') == 'AXButton' and item.get('enabled')
    if blocked:
        require(not row.get('queueTransferVerified') and row.get('steerDelivery') != 'accepted'
                and (not revision or row.get('phase') == 'unknown'), 'Unexpected blocked Steer state')
        repair = catalog.text('send.recover.title') + ' · ' + catalog.text('send.recover.action')
        return button and item.get('AXLabel') == repair
    label = item.get('AXLabel')
    if restarted:
        return button and label == catalog.text('native.chat.message.guide.unknown')
    return label in (catalog.text('native.chat.message.guide.confirming'),
                     catalog.text('native.chat.message.guide.unknown'))


class MessageRecovery:
    """Observe the actual UI, local SQLite and remote execution independently."""

    def __init__(self, primary, peer, config, peer_config, link, audit, args, sid):
        self.primary, self.peer, self.link = primary, peer, link
        self.audit, self.sid = audit, sid
        self.engine = args.engine
        self.timeout, self.roost = args.reply_timeout, args.message_recovery == 'roost'
        self.revisions = {}
        self.direct = recovery_cache(primary, config, audit, sid)
        self.local = recovery_cache(peer, peer_config, audit, sid)

    def bubble(self, view, text, step, expected=None, *, status=None, actionable=False, inspection=None):
        def visible(rows):
            key = user_input(rows, text)
            if key:
                check_delivery_position(rows, key)
                if inspection and not inspection(find_element(rows, key + ':delivery') or {}):
                    return None
            if key and status:
                suffix, labels = status
                item = find_element(rows, key + suffix) or {}
                if item.get('AXLabel') not in labels:
                    return None
                if actionable and (item.get('role') != 'AXButton' or not item.get('enabled')):
                    return None
            return key
        key = view.wait(visible, 'Missing bubble or status at ' + step, timeout=self.timeout)
        require(not expected or key == expected, 'Changed input identity at ' + step)
        view.capture(step, reuse_state=True)
        return key

    def launch_peer(self, behavior):
        self.reconnected_at = None
        self.peer_start = local_log_timestamp()
        self.peer_launch = launch_real_app(self.peer.udid, self.engine, roost=self.roost, behavior=behavior)
        return self.peer_launch

    def reconnect(self):
        # Compare against the simulator log's millisecond timestamps.
        self.reconnected_at = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
        self.link.reconnect()

    def verify_peer(self):
        return verify_rust_chat(self.peer, self.peer_launch, self.peer_start, self.timeout,
                                reconnected_at=self.reconnected_at)

    def open_peer(self):
        self.peer.element(self.sid, timeout=self.timeout)
        self.peer.tap_id(self.sid)

    def reopen(self, text, key, step, **kwargs):
        self.peer.tap_id('BackButton')
        self.open_peer()
        self.bubble(self.peer, text, step, key, **kwargs)

    def cold(self, launch, text, key, step, behavior, *, inspection=None):
        peer = self.peer
        require(not self.link.online and self.local.local(text, key), 'No durable offline send before termination')
        crash_app(launch, sim_tool.get_app_container(peer.udid, container_type='app'))
        require(self.local.local(text, key), 'Abrupt termination lost the pending send')
        peer.invalidate_axe()
        fresh = self.launch_peer(behavior)
        require(fresh['stdout'] != launch['stdout'], 'Expected a fresh app process')
        self.open_peer()
        self.bubble(peer, text, step, key, inspection=inspection)
        return fresh

    def settle(self, inputs, revisions=None):
        poll(lambda: self.direct.settled(inputs, revisions) and self.local.settled(inputs, revisions),
             self.timeout, 'Both clients must persist each handled input once and release its Outbox row')

    def check_while_offline(self, text, key, marker):
        peer = self.peer
        check = catalog.text('send.recover.action')
        label = catalog.text('send.recover.title') + ' · ' + check
        self.bubble(peer, text, 'check-offline', key, status=(':delivery', [label]), actionable=True)
        peer.tap_id(key + ':delivery', recover=False)

        def check_button(rows):
            return next((r for r in rows if r.get('role') == 'AXButton' and r.get('AXLabel') == check
                         and r.get('enabled')), None)

        peer.wait(check_button, 'Missing check action on the unconfirmed input')
        peer.axe('tap', '--label', check, recover=False)
        peer.wait(lambda rows: not check_button(rows) and user_input(rows, text) == key,
                  'Checking the unreachable owner lost the original bubble')
        require(not self.link.online and not self.audit.acp_event(marker, 'prompt-start'),
                'Offline inspection reached the Agent')

    def offline_send(self, launch, *, waiting=False):
        peer, audit, link = self.peer, self.audit, self.link
        marker, text = new_message()
        silent = self.engine == 'rust' and not waiting
        preflight = silent and self.roost
        failed = (':pending', [catalog.text('native.chat.message.retry')])
        prefix = 'waiting' if waiting else 'offline'
        if self.engine == 'rust':
            poll(lambda: self.local.snapshot()[1].get('sendReady') is True,
                 self.timeout, 'Rust peer was not ready before partition')
        rejected = link.rejected
        if waiting:
            # The session cache describes the last synced page. Start a new
            # subscription offline and observe the actual composer and Outbox.
            peer.tap_id('BackButton')
            peer.element(self.sid, timeout=self.timeout)
            require(link.disconnect(), 'No connection to cut before opening the offline session')
            self.open_peer()
            poll(lambda: link.rejected > rejected, self.timeout, 'No refused offline request')
        peer.fill_and_submit([('session-input', text)])
        peer.wait(lambda rows: (find_element(rows, 'session-send') or {}).get('enabled'), 'Send is disabled')
        if not waiting:
            require(link.disconnect(silent=silent), 'No active peer connection to interrupt')
        peer.tap_id('session-send', recover=False)
        waiting_status = (':delivery', [catalog.text('send.status.awaitingConnection')]) if waiting else None
        key = self.bubble(peer, text, prefix + '-local', status=waiting_status)
        revision = None
        if preflight:
            # Roost requires live metadata before it can prepare a request.
            poll(lambda: self.local.local(text, key) == 'failed', self.timeout,
                 'Roost did not preserve the preflight failure')
            require(not self.local.frozen_dispatch(text, key), 'Preflight failure followed a frozen dispatch')
        elif silent:
            revision = poll(lambda: self.local.frozen_dispatch(text, key), self.timeout,
                            'The Rust peer did not retain a frozen dispatch')
        if silent:
            link.disconnect()
        poll(lambda: self.local.local(text, key) and link.rejected > rejected,
             self.timeout, 'Expected local persistence and a refused connection')

        control, control_text = new_message()

        def control_turn():
            send_text(self.primary, control_text)
            return self.primary.wait(lambda rows: history_bubbles(rows, control_text),
                                     'Control client failed during partition', timeout=self.timeout)

        if waiting:
            require(self.local.local(text, key) == 'waiting' and not self.local.frozen_dispatch(text, key),
                    'Input dispatched despite blocked history writes')
            # Keep the chat offscreen through an independent durable roundtrip.
            # The catalog can look live while this session cannot send.
            peer.tap_id('BackButton')
            peer.element(self.sid, timeout=self.timeout)
            echo = control_turn()
            poll(lambda: self.direct.settled({echo['user'].rsplit(':', 1)[0]: control_text}),
                 self.timeout, 'The independent turn did not reach durable history')
            require(self.local.local(text, key) == 'waiting' and not self.local.frozen_dispatch(text, key),
                    'Background checks spent the retry budget while the session was offline')
            self.open_peer()
            self.bubble(peer, text, prefix + '-reopened', key, status=waiting_status)
        else:
            self.reopen(text, key, prefix + '-reopened', status=failed if preflight else None,
                        actionable=preflight)
        if revision:
            self.check_while_offline(text, key, marker)
        fresh = self.cold(launch, text, key, prefix + '-restarted', 'queue')
        if revision:
            require(self.local.frozen_dispatch(text, key) == revision, 'Restart changed the frozen dispatch')
        if preflight:
            self.bubble(peer, text, 'failed-restarted', key, status=failed, actionable=True)
            require(self.local.local(text, key) == 'failed', 'Restart changed the preflight failure')
        if waiting:
            require(self.local.local(text, key) == 'waiting' and not self.local.frozen_dispatch(text, key),
                    'Restart submitted the offline input before a connection returned')
        if not waiting:
            echo = control_turn()
        require(not user_input(peer.state(), control_text) and not user_input(self.primary.state(), text)
                and not audit.acp_event(marker, 'prompt-start'), 'Peer traffic bypassed the partition')
        self.bubble(peer, text, prefix + '-control', key)
        self.reconnect()

        # A known unsent input can resume. A killed in-flight send may instead
        # require explicit retry after reconciliation proves it was not saved.
        def result(rows):
            if history_bubbles(rows, text):
                return 'resumed'
            if self.local.local(text, key) == 'failed' and find_element(rows, key + ':pending'):
                require(not revision and not waiting, 'A pending Rust input became a fresh retry')
                return 'retry'
        route = peer.wait(result, 'No recovery or retry action after reconnection', timeout=self.timeout)
        if preflight:
            require(route == 'retry', 'A failed input restarted without the user')
        if route == 'retry':
            self.bubble(peer, text, 'failed', key, status=failed)
            self.reopen(text, key, 'failed-reopened', status=failed, actionable=True)
            require(self.local.local(text, key) == 'failed' and not audit.acp_event(marker, 'prompt-start'),
                    'Unsafe retry of a submitted message')
            peer.tap_id(key + ':pending', recover=False)
        self.bubble(peer, text, prefix + '-reconnected', key)
        pair = peer.wait(lambda rows: history_bubbles(rows, text), 'Missing recovered reply', timeout=self.timeout)
        require(pair['user'].rsplit(':', 1)[0] == key, 'Retry replaced the input ID')
        self.primary.wait(lambda rows: history_bubbles(rows, text) == pair,
                          'Different recovered turn on control client', timeout=self.timeout)
        self.settle({key: text, echo['user'].rsplit(':', 1)[0]: control_text}, {key: revision} if revision else None)
        # An Outbox-only first frame can otherwise hide every earlier turn
        # behind the local bubble, even after both SQLite copies converge.
        peer.wait(lambda rows: history_bubbles(rows, control_text) == echo,
                  'Synced control turn hidden after reopening', timeout=self.timeout)
        peer.capture(prefix + '-history', reuse_state=True)
        return fresh, dict(route=route, peerPrompts=audit.verify_single_prompt(marker),
                           controlPrompts=audit.verify_single_prompt(control)), (marker, control)

    @contextmanager
    def hold(self):
        marker, text = new_message()
        with tempfile.TemporaryDirectory(dir='/tmp', prefix='ios-hold-') as folder:
            barrier = Path(folder)
            prompt = f'{text} [SCRIPTED:HOLD:{barrier}]'
            try:
                send_text(self.primary, prompt)
                poll(lambda: (barrier / 'entered').exists(), self.timeout, 'Scripted ACP did not enter hold')
                key = self.primary.wait(lambda rows: user_input(rows, prompt), 'Missing held input')
                yield marker, prompt, 'assistant-' + key
            finally:
                (barrier / 'release').touch()
                if (barrier / 'entered').exists():
                    poll(lambda: self.audit.acp_event(marker, 'prompt-end', stop_reason='end_turn'),
                         self.timeout, 'Scripted ACP did not finish the held turn')

    def queue_action(self, view, text):
        send_text(view, text)
        return self.open_queue_menu(view, text)

    def open_queue_menu(self, view, text, *, edited=None):
        def queued(rows):
            actions = [row['AXUniqueId'] for row in rows if (row.get('AXUniqueId') or '').endswith(':queue-more')]
            require(len(actions) <= 1, 'Unexpected additional queued input')
            if actions:
                key = actions[0].removesuffix(':queue-more')
                row = find_element(rows, key + ':queued')
                if row and row['AXLabel'].endswith(': ' + text):
                    return actions[0]
        action = view.wait(queued, 'Missing queued input', timeout=self.timeout)
        key = action.removesuffix(':queue-more')
        # The menu is constructed from a specific queue revision. A local
        # draft can render before it is eligible to steer on the session.
        cache = self.local if view is self.peer else self.direct
        draft = poll(lambda: cache.steerable(text, key), self.timeout, 'No steerable queued input')
        if edited:
            require(key == edited and draft['cid'].startswith('qr1:')
                    and draft['cid'] != self.revisions[edited], 'Edit lost its input ID or reused a revision')
            local = poll(lambda: self.direct.steerable(text, key), self.timeout, 'Missing edit on sender')
            require(local['cid'] == draft['cid'], 'Clients disagree about the saved queue revision')
        if draft['cid'].startswith('qr1:'):
            require(draft['cid'][4:] == draft['revision'], 'Queue snapshot revision mismatch')
            self.revisions[key] = draft['cid']
        view.capture('edited-queue' if edited else 'queued')
        # Exercise the actual touch path of the UIButton's primary menu.
        view.tap_id(action, tap_style='physical', recover=False)
        try:
            view.wait(queue_steer_action, 'Missing enabled Steer action in queue menu')
        except AssertionError:
            view.capture('queue-menu-failed', reuse_state=True)
            raise
        return key

    def steer_rpc(self, *args, **kwargs):
        return self.audit.steer_rpc(*args, **kwargs, revisions=self.revisions)

    def lost_receipt(self, launch):
        peer, audit, link = self.peer, self.audit, self.link
        marker, text = new_message()
        with self.hold() as (held, prompt, target):
            self.bubble(peer, prompt, 'held-first', target.removeprefix('assistant-'))
            key = self.queue_action(peer, text)
            start = audit.last_entry()
            with paused_agent(audit, held):
                peer.axe('tap', '--label', catalog.text('native.chat.composer.steer'), recover=False)
                poll(lambda: self.steer_rpc(start, self.sid, target, [key], before_reply=True),
                     8, 'Missing pending queue-to-Steer RPC')
                require(link.disconnect(), 'No connection to cut before Agent receipt')
            receipts = poll(lambda: self.steer_rpc(start, self.sid, target, [key]),
                            self.timeout, 'Missing ownership receipt')
            if key in self.revisions:
                poll(lambda: self.direct.applied([key], target, receipts),
                     self.timeout, 'Missing applied receipt on connected client')
            audit.verify_steers(held, [marker])
            operation = (self.local.local_row(text, key) or {}).get('queueOperationId')

            def inspect(item, restarted=False):
                return pending_steer_action(item, self.local.local_row(text, key), key, target,
                                            self.revisions.get(key), operation, restarted=restarted)

            self.bubble(peer, text, 'lost-receipt', key, inspection=inspect)
            self.cold(launch, text, key, 'lost-receipt-restarted', 'guide',
                      inspection=lambda item: inspect(item, restarted=True))
            self.bubble(self.primary, text, 'accepted-remotely', key)
        poll(lambda: self.direct.settled({key: text}, receipts), self.timeout, 'Host did not settle accepted Steer')
        return start, held, target, marker, key, text

    def streak(self, lost):
        peer, audit = self.peer, self.audit
        start, previous, previous_target, previous_marker, previous_key, previous_text = lost
        with self.hold() as (held, prompt, target):
            self.reconnect()
            self.settle({previous_key: previous_text}, self.revisions)
            self.bubble(peer, prompt, 'next-turn', target.removeprefix('assistant-'))
            require(self.steer_rpc(start, self.sid, previous_target, [previous_key]), 'Missing first receipt')
            audit.verify_steers(previous, [previous_marker])
            marker, text = new_message()
            key = self.queue_action(self.primary, text)
            edited = key in self.revisions
            require(edited == (previous_key in self.revisions), 'Queue protocol changed between turns')
            original = marker
            sender = self.primary
            if edited:
                # Save on the first device and consume only the revision the other
                # device observes. The original body must not reach the Agent.
                sender.axe('tap', '--label', catalog.text('common.edit'), recover=False)
                sender.wait(lambda rows: find_element(rows, 'composer-queue-edit-save'),
                            'Missing queue editor', timeout=self.timeout)
                # The scripted Agent logs the last MARK in its actual input.
                marker, suffix = new_message()
                sender.axe('type', ' ' + suffix, recover=False)
                text += ' ' + suffix
                sender.wait_for_text(text, timeout=self.timeout, case_sensitive=True)
                sender.tap_id('composer-queue-edit-save', recover=False)
                sender = peer
                self.open_queue_menu(sender, text, edited=key)
            offset = audit.last_entry()
            sender.axe('tap', '--label', catalog.text('native.chat.composer.steer'), recover=False)
            self.bubble(self.primary, text, 'converted', key)
            self.bubble(peer, text, 'synced-conversion', key)
            markers, inputs = [marker], {key: text}
            # Wait for native rendering only, never the RPC response, between sends.
            for index in range(10):
                marker, text = new_message()
                send_text(peer, text)
                key = self.bubble(peer, text, f'steer-{index + 1:02d}')
                require(key not in inputs, 'Successive Steers reused an ID')
                markers.append(marker)
                inputs[key] = text
            self.reopen(text, key, 'burst-reopened')
            self.bubble(self.primary, text, 'synced-last', key)
            receipts = poll(lambda: self.steer_rpc(offset, self.sid, target, inputs),
                            self.timeout, 'Missing burst receipts')
            if edited:
                require(all(receipts.values()), 'A Steer bypassed input ownership')
                poll(lambda: self.direct.applied(inputs, target, receipts)
                     and self.local.applied(inputs, target, receipts, sending=True),
                     self.timeout, 'Missing applied input on one of the two clients')
            audit.verify_steers(held, markers)
        self.settle(inputs, receipts)
        if edited:
            require(not audit.acp_event(original, 'session-steer') and not audit.acp_event(original, 'prompt-start'),
                    'Agent received the unedited queue revision')
        for view in (self.primary, peer):
            self.bubble(view, text, 'settled', key)
            require(not find_element(view.state(), key + ':delivery'), 'Terminal Steer still needs confirmation')
        audit.verify_steers(previous, [previous_marker])
        require(self.steer_rpc(start, self.sid, previous_target, [previous_key]), 'Lost receipt replayed')
        require(self.steer_rpc(offset, self.sid, target, inputs), 'Burst evidence disappeared')
        return dict(steers=audit.verify_steers(held, markers), releasedInputs=len(inputs), lostReceiptSteers=1,
                    versionedQueueSteers=len(self.revisions), crossDeviceEdit=edited)


def perform_message_recovery(primary, config, args, audit, initial):
    with partitionable_link(config) as link, sim_tool.SimulatorPool().lease(
        'Recovery peer', keep_booted=not args.shutdown_on_exit,
    ) as udid:
        require(udid != primary.udid, 'Expected distinct leased Simulators')
        peer = UI(udid, primary.output / 'peer')
        peer_config = link.app_config(config)
        sim_tool.ensure_root_ca_trusted(udid, config['caPath'])
        ensure_english_keyboard_baseline(peer, udid)
        app = ensure_built_app(args, peer_config, udid)['app']
        sim_tool.terminate_app(udid, BUNDLE_ID)
        peer.simctl('install', udid, app)
        run = MessageRecovery(primary, peer, config, peer_config, link, audit, args, initial['sessionId'])
        try:
            launch = run.launch_peer('queue')
            if _wait_clearing_system_alerts(peer, lambda rows: 'home' if is_home_visible(rows) else
                                           'login' if find_element(rows, 'onboarding-sheet') else None,
                                           'Peer did not launch', timeout=args.login_timeout) == 'home':
                _sign_out_via_settings(peer)
            login = perform_login(peer, peer_config, timeout=args.login_timeout)
            require(login['signedInViaUI'], 'Expected a separate sign-in on the recovery peer')
            run.open_peer()
            peer.wait(lambda rows: history_bubbles(rows, initial['nonce']) == initial['bubbles'],
                      'Original turn missing on peer', timeout=run.timeout)
            rust = args.engine == 'rust'
            audit.verify_recovery_links(args.engine)
            # Each cold launch starts offline. Check that process after the
            # connection returns and before the next forced exit.
            peers = [run.verify_peer()] if rust else []
            launch, offline, ordinary = run.offline_send(launch)
            if rust:
                peers.append(run.verify_peer())
                if run.roost:
                    launch, offline['waiting'], markers = run.offline_send(launch, waiting=True)
                    ordinary += markers
                    peers.append(run.verify_peer())
            lost = run.lost_receipt(launch)
            result = run.streak(lost)
            if rust:
                peers.append(run.verify_peer())
                result['runtime'] = dict(
                    primary=verify_rust_chat(primary, initial['restart'], initial['restartStart'], run.timeout),
                    peer=peers,
                )
            for marker in ordinary:
                audit.verify_single_prompt(marker)
            audit.verify_single_prompt(initial['marker'])
            return dict(backend=audit.verify_history_store(run.sid, args.message_recovery),
                        offline=offline, **result)
        except Exception:
            peer.screenshot('recovery-failed')
            raise
        finally:
            sim_tool.terminate_app(udid, BUNDLE_ID)


def agent_failure(items, previous):
    # Production notice IDs contain the history item index. Match the visible
    # title and the exit reason on the same new notice, independent of its ID.
    labels = {n['AXUniqueId']: n.get('AXLabel') or '' for n in items if n.get('AXUniqueId')}
    return any(key.endswith(':title') and key not in previous and title == 'Reply interrupted'
               and labels.get(key.removesuffix(':title') + ':summary', '').startswith('ACP process exited unexpectedly')
               for key, title in labels.items())


def turn_controls(ui, audit, args, launch, start, sid):
    timeout = args.reply_timeout
    if args.scenario == 'permission-recovery':
        for choice, outcome in [('Reject', 'reject-once'), ('Allow once', 'allow-once')]:
            marker = uuid.uuid4().hex[:12]
            send_text(ui, f'[MARK:{marker}] [SCRIPTED:PERMISSION:Confirm {marker}]')
            ui.wait_for_text('Confirm ' + marker, timeout=timeout)
            ui.wait(lambda cur: any(node.get('AXLabel') == choice for node in cur), 'Permission choice absent')
            tap = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
            ui.axe('tap', '--label', choice, recover=False)
            poll(lambda: audit.acp_event(marker, 'permission-outcome', outcome=outcome), timeout,
                 'Daemon did not receive this permission choice')
            ui.wait_for_text('Permission outcome: ' + outcome, timeout=timeout)
            wait_for_rust_session(ui, launch, start, timeout, {'Rust respondPermission decoded state=accepted webViews=0': tap})
            ui.capture(outcome)

    with tempfile.TemporaryDirectory(dir='/tmp', prefix='ios-hold-') as barrier:
        marker = uuid.uuid4().hex[:12]
        send_text(ui, f'[MARK:{marker}] [SCRIPTED:HOLD:{barrier}]')
        ui.wait_for_text('Hold started.', timeout=timeout)
        poll(lambda: (Path(barrier) / 'entered').is_file(), timeout, 'Missing daemon hold barrier')
        ui.element('session-stop', timeout=timeout)
        tap = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
        ui.tap_id('session-stop', recover=False)
        poll(lambda: audit.acp_event(marker, 'prompt-end', stop_reason='cancelled'), timeout,
             'Missing matching cancelled ACP turn')
        wait_for_rust_session(ui, launch, start, timeout, {'Rust controlTurn decoded state=stopped webViews=0': tap})

    def recovery_echo():
        # While the previous turn is settling, sendTurn may queue the input.
        # Neither its initial status nor a UI bubble alone proves delivery.
        fresh = uuid.uuid4().hex[:16]
        prompt = f'[MARK:{fresh}]'
        sent = send_text(ui, prompt)
        ui.wait(lambda items: history_bubbles(items, prompt), 'Missing recovery Echo', timeout=timeout)
        completed = poll(lambda: audit.acp_event(fresh, 'prompt-end', stop_reason='end_turn'), timeout,
                         'No matching remote completion for the recovery turn')
        wait_for_backend(audit.config, prompt, sid, timeout)
        verify_followup(ui, launch, start, timeout, sent, {'Rust machinePresence state=live online=1': start})
        return completed

    recovery_echo()
    ui.capture('after-cancel')
    result = dict(cancelled=marker, recovered=True, permissionChecked=args.scenario == 'permission-recovery')
    if args.scenario == 'permission-recovery':
        # The disposable ACP exits. The daemon and the open session must survive.
        ui.wait_absent('session-stop', timeout=timeout)
        previous = {item.get('AXUniqueId') for item in ui.state()}
        crash = uuid.uuid4().hex[:16]
        send_text(ui, f'[MARK:{crash}] [SCRIPTED:CRASH]')
        exited = poll(lambda: audit.acp_event(crash, 'process-crash'), timeout, 'No matching agent exit')
        ui.wait(lambda items: agent_failure(items, previous),
                'Missing new failure row after ACP exit', timeout=timeout)
        ui.capture('agent-exited')
        ui.wait_absent('session-stop', timeout=timeout)
        completed = recovery_echo()
        require(exited['pid'] != completed['pid'], 'Expected a new ACP process after failure')
        ui.capture('agent-recovered')
        result['agentRestarted'] = True
    return result


def _find_by_label(items, needle):
    return next(
        (
            item
            for item in items
            if item.get('frame')
            and (needle in str(item.get('AXLabel') or '') or needle in str(item.get('AXValue') or ''))
        ),
        None,
    )


def seed_electron_vault(args, config, audit):
    """Seed an Electron-format (desktop verified ledger) password Recovery Vault and encrypted Today note."""
    require(args.ready_file is not None, f'{ELECTRON_VAULT_SCENARIO} requires --ready-file')
    lody_root = args.lody_root.resolve()
    seed_script = Path(__file__).with_name('electron-vault-seed.mjs').resolve()
    require(seed_script.is_file(), f'Missing Electron vault seed script: {seed_script}')
    env = dict(os.environ)
    for proxy_var in ('http_proxy', 'https_proxy', 'all_proxy', 'no_proxy', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY'):
        env.pop(proxy_var, None)
    env['LODY_ROOT'] = str(lody_root)
    if config.get('caPath'):
        env['NODE_EXTRA_CA_CERTS'] = config['caPath']

    vault_password = f'electron-vault-pw-{uuid.uuid4().hex[:16]}'
    today_canary = f'ELECTRON_VAULT_CANARY_{uuid.uuid4().hex[:16]}'
    audit.register_value(f'electron-vault-today-{uuid.uuid4().hex[:8]}', today_canary)
    audit.register_value(f'electron-vault-pw-{uuid.uuid4().hex[:8]}', vault_password)

    with tempfile.TemporaryDirectory(prefix='ios-ev-seed-') as tmp_dir:
        out_path = Path(tmp_dir) / 'seed.json'
        cmd = [
            'node',
            '--no-use-env-proxy',
            '--import',
            './apps/electron/scripts/node-test-ts-resolve.mjs',
            str(seed_script),
            '--ready-file',
            str(args.ready_file.resolve()),
            '--password',
            vault_password,
            '--canary',
            today_canary,
            '--out',
            str(out_path),
        ]
        subprocess.run(cmd, cwd=lody_root, env=env, check=True, text=True, capture_output=True)
        seed = json.loads(out_path.read_text(encoding='utf-8'))

    seed['password'] = vault_password
    seed['canary'] = today_canary
    audit.workspace = seed['workspaceId']
    config['e2eeWorkspaceId'] = seed['workspaceId']
    return seed


def perform_electron_vault_restore(ui, udid, config, args, launch, start, seed):
    """Restore the seeded Electron-format password Recovery Vault on booted Simulator and verify schema + Today UI."""
    timeout = args.reply_timeout
    ui.tap_id('workspace-menu')
    ws_row = _wait_clearing_system_alerts(
        ui,
        lambda cur: _find_by_label(cur, seed['workspaceName']),
        f"Workspace {seed['workspaceName']} missing from workspace switcher",
        timeout=timeout,
    )
    ui.capture('05-workspace-switcher', reuse_state=True)
    ui.tap_frame(ws_row['frame'], post_delay='.5')

    import_btn = _wait_clearing_system_alerts(
        ui,
        lambda cur: _find_by_label(cur, 'Import Recovery File'),
        'Locked gate Import Recovery File button did not appear',
        timeout=timeout,
    )
    ui.capture('06-locked-gate', reuse_state=True)
    ui.tap_frame(import_btn['frame'], post_delay='.5')

    ui.element('e2ee-recovery-restore-button', timeout=timeout)
    ui.capture('07-recovery-home', reuse_state=True)
    ui.tap_id('e2ee-recovery-restore-button', post_delay='.5')

    ui.wait(
        lambda cur: find_element(cur, 'e2ee-recovery-open-password-field')
        or find_element(cur, 'e2ee-recovery-open-password'),
        'Password recovery controls did not appear',
        timeout=timeout,
    )
    if not find_element(ui.state(), 'e2ee-recovery-open-password-field'):
        ui.tap_id('e2ee-recovery-open-password', post_delay='.4')
    ui.tap_id('e2ee-recovery-open-password-field', post_delay='.6')
    ui.axe('type', seed['password'], recover=False)
    ui.wait(
        lambda cur: (find_element(cur, 'e2ee-recovery-submit-button') or {}).get('enabled'),
        'Restore submit button stayed disabled',
        timeout=15.0,
    )
    ui.capture('08-before-submit', reuse_state=True)
    submit_at = local_log_timestamp()
    ui.tap_id('e2ee-recovery-submit-button', post_delay='.5', recover=False)

    ui.wait(
        lambda cur: find_element(cur, 'e2ee-recovery-status-banner')
        or find_element(cur, 'e2ee-recovery-workspace-status')
        or is_home_visible(cur),
        'Electron password Recovery Vault restore did not complete',
        timeout=timeout,
    )
    require(not find_element(ui.state(), 'e2ee-recovery-action-error'), 'Unexpected recovery error banner after restore')
    ui.capture('09-vault-restored', reuse_state=True)

    for _ in range(4):
        cur = ui.state()
        if is_home_visible(cur):
            break
        back = next(
            (
                n for n in cur
                if n.get('frame') and (
                    n.get('AXUniqueId') == 'BackButton'
                    or (n.get('type') == 'Button' and n.get('AXLabel') == 'Back')
                )
            ),
            None,
        )
        if back:
            ui.tap_frame(back['frame'], post_delay='.6')
        else:
            time.sleep(0.5)
    _wait_clearing_system_alerts(ui, is_home_visible, 'Did not return to Home after recovery restore', timeout=timeout)
    mode_info = check_mode(ui, launch, start, True, timeout)
    open_home_tab(ui, 'today', post_delay='.6', timeout=timeout)
    ui.wait_for_text(seed['canary'], timeout=timeout)
    ui.capture('10-today-canary', reuse_state=True)
    submit_log = collect_simulator_log(udid, submit_at, ui.output / 'restore-submit.log')
    log_text = Path(submit_log).read_text(encoding='utf-8')
    require('attach failed [internal]' not in log_text and 'Code=internal' not in log_text, 'Unexpected internal error in log')

    sim_tool.terminate_app(udid, BUNDLE_ID)
    container = sim_tool.get_app_container(udid, BUNDLE_ID, 'data')
    ws_hex = seed['workspaceId'].encode('utf-8').hex()
    ns_dbs = list(container.glob(f'Library/Application Support/Lody-*/rust-repo/accounts/*/repo/namespaces/ns_{ws_hex}.sqlite3'))
    require(ns_dbs, f"Missing namespace SQLite database for {seed['workspaceId']}")
    ns_db = max(ns_dbs, key=lambda path: path.stat().st_mtime)
    with closing(sqlite3.connect(f'{ns_db.as_uri()}?mode=ro', uri=True)) as db:
        meta = dict(db.execute('SELECT k, v FROM v2_meta').fetchall())
        tables = [r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()]
        lra1_oplog = db.execute("SELECT count(*) FROM v2_room_oplog WHERE hex(substr(payload, 1, 4)) = '4C524131'").fetchone()[0]
        lra1_snap = db.execute("SELECT count(*) FROM v2_room_snapshots WHERE hex(substr(snapshot, 1, 4)) = '4C524131'").fetchone()[0]
    require(meta.get('schema_version') == 1, f'Expected new E2EE workspace schema_version == 1, got {meta}')
    require('v2_at_rest' not in tables, f'Unexpected v2_at_rest table in new schema_version 1 db: {tables}')
    require(lra1_oplog == 0 and lra1_snap == 0, 'Unexpected LRA1 sealed rows in new workspace db')
    return {
        'workspaceId': seed['workspaceId'],
        'trustSource': seed['trustSource'],
        'canaryRendered': seed['canary'],
        'todayDate': seed['todayDate'],
        'modeInfo': mode_info,
        'schemaVersion': meta.get('schema_version'),
        'lra1Rows': lra1_oplog + lra1_snap,
    }


def _sign_out_via_settings(ui):
    """Best-effort UI sign out when Keychain held an older session during --reset-app."""
    for target in ('home-tab-settings', 'account', 'logout'):
        try:
            ui.tap_id(target, tap_style='simulator', wait_timeout=5.0)
        except (subprocess.CalledProcessError, AssertionError):
            # A fresh server can reject the cached session while Home is still visible.
            ui.invalidate_axe()
            if find_element(ui.state(), 'onboarding-sheet'):
                return
            raise

    def find_confirm_button(items):
        candidates = [
            i for i in items
            if i.get('type') == 'Button'
            and i.get('AXUniqueId') != 'logout'
            and (i.get('AXLabel') or '').strip().casefold() in {'sign out', 'log out', '退出登录'}
            and i.get('frame')
        ]
        # Prefer the confirmation dialog button (distinct from the Account list row above it).
        return max(candidates, key=lambda i: i['frame'].get('y', 0), default=None)

    confirm = ui.wait(find_confirm_button, 'Sign Out confirmation button did not appear', timeout=5.0)
    ui.tap_frame(confirm['frame'], tap_style='simulator')
    ui.element('onboarding-sheet', timeout=15.0)


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]
    if argv and argv[0] == '--':
        argv = argv[1:]
    parser = build_parser()
    args = parser.parse_args(argv)
    live = args.scenario in LIVE
    encrypted = args.scenario in ENCRYPTED
    vault_restore = args.scenario == ELECTRON_VAULT_SCENARIO
    plaintext_files = args.scenario == PLAINTEXT_FILES_SCENARIO
    recovery = args.message_recovery
    if recovery:
        if args.scenario != 'chat-roundtrip' or args.split_origins or args.session_id:
            parser.error('--message-recovery requires a new single-origin --scenario chat-roundtrip')
        if not args.ready_file or not args.access_log or args.no_rebuild or args.app or args.udid:
            parser.error('--message-recovery needs --ready-file, --access-log and two automatically leased builds')
        args.reset_app = True
    if (live or vault_restore or args.split_origins) and args.engine != 'rust':
        parser.error('live scenarios, e2ee-electron-vault, and --split-origins require --engine rust')
    if (args.split_origins or encrypted) and not args.access_log:
        parser.error('--split-origins and encrypted scenarios require --access-log')
    if encrypted and (not args.lody_root or args.session_id):
        parser.error('encrypted scenarios create their own session and require --lody-root')
    if vault_restore and not args.ready_file:
        parser.error('e2ee-electron-vault requires --ready-file')
    if live or vault_restore or plaintext_files:
        args.reset_app = True
    history = args.scenario == 'rust-history'
    if history and (args.engine != 'rust' or not args.session_id or not args.nonce):
        parser.error('rust-history requires --engine rust, --session-id and --nonce')

    run_id = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ') + '-' + uuid.uuid4().hex[:6]
    output_dir = (args.output.expanduser() if args.output else DEFAULT_ARTIFACTS_ROOT / run_id).resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    report_path = output_dir / 'report.json'

    report = {
        'runId': run_id,
        'status': 'failed',
        'scenario': args.scenario,
        'engine': args.engine,
        'startedAt': utc_now_iso(),
        'steps': [],
        'screenshots': [],
        'error': None,
    }
    started_mono = time.monotonic()
    udid = args.udid
    launch_start_log = local_log_timestamp()

    def run_step(name, fn):
        t0 = time.monotonic()
        try:
            detail = fn()
            recorded = detail or {}
            if name == 'resolve_config':
                recorded = {key: value for key, value in detail.items() if key not in ('email', 'password')}
            report['steps'].append({'name': name, 'status': 'passed', 'seconds': round(time.monotonic() - t0, 3), 'detail': recorded})
            return detail
        except Exception as exc:
            report['steps'].append(
                {'name': name, 'status': 'failed', 'seconds': round(time.monotonic() - t0, 3), 'error': f'{type(exc).__name__}: {exc}'}
            )
            report['error'] = {'step': name, 'type': type(exc).__name__, 'message': str(exc)}
            raise

    config = None
    lease_cm = nullcontext(udid) if udid else sim_tool.SimulatorPool().lease('Selfhost E2E', keep_booted=not args.shutdown_on_exit)
    with ExitStack() as outer_resources:
      try:
        if args.lody_root and not args.ready_file and not args.backend:
            server_dir = Path(outer_resources.enter_context(tempfile.TemporaryDirectory(prefix='lody-selfhost-')))
            server_proc, auto_ready, server_log = start_selfhost_server(
                args.lody_root, server_dir, access_log=args.access_log, split_origins=args.split_origins
            )
            outer_resources.callback(server_log.close)
            outer_resources.callback(stop_child, server_proc)
            args.ready_file = auto_ready

        config = run_step('resolve_config', lambda: resolve_run_config(args))
        forwarder = None
        if plaintext_files and (args.session_access_mode != 'owner' or args.engine == 'webview'):
            initial_mode = 'teammate' if args.session_access_mode == 'matrix' else args.session_access_mode
            upstream_port = urlsplit(config['convexUrl']).port or 0
            forwarder_port = upstream_port + 1 if upstream_port and upstream_port < 65535 else 0
            forwarder = SessionAccessForwarder(
                config['convexUrl'], config['caPath'], mode=initial_mode, port=forwarder_port
            ).start()
            outer_resources.callback(forwarder.stop)
            config['convexUrl'] = forwarder.origin
            if args.engine == 'webview':
                config['convexSiteUrl'] = forwarder.origin
                config['cfWorkerUrl'] = forwarder.origin
                config['streamsUrl'] = ''
        report['backend'] = config['backend']

        audit = None
        seed = None
        if live or vault_restore or args.split_origins or recovery:
            origins(config, args.split_origins)
            initial = fetch_backend_state(config['stateUrl'], config['caPath'])['body']
            audit = Evidence(config, args, initial)
            if recovery:
                require(config['userId'] and audit.plaintext, 'Expected isolated test user and plaintext workspace')
                report['messageRecovery'] = recovery
            if encrypted:
                if vault_restore:
                    require(config['userId'] and initial['workspaces']['e2ee'] is None,
                            'Start a fresh server with --no-seed-e2ee')
                    seed = run_step('seed_electron_vault', lambda: seed_electron_vault(args, config, audit))
                else:
                    require(config['e2eeWorkspaceId'] and config['userId'] and initial['workspaces']['e2ee'] is None,
                            'Start a fresh server with --no-seed-e2ee')

        # Keep exclusive ownership through the failure screenshot and log
        # collection. Both used to run after shutdown and lease release.
        udid = outer_resources.enter_context(lease_cm)
        with ExitStack() as resources:
            report['udid'] = udid
            ui = UI(udid, output_dir)

            if config['caPath']:
                run_step('trust_root_ca', lambda: sim_tool.ensure_root_ca_trusted(udid, config['caPath']))

            ensure_english_keyboard_baseline(ui, udid)

            build_info = run_step('build_app', lambda: ensure_built_app(args, config, udid))
            app_path = Path(build_info['app'])
            report['appPath'] = str(app_path)
            if audit:
                built = plistlib.loads((app_path / 'Info.plist').read_bytes())['LodyBackends']
                for key, field in BUILD_ORIGINS.items():
                    require(built.get(key, '') == config[field], f'App built for another {key}')

            run_step('install_app', lambda: (ui.simctl('install', udid, str(app_path)), {'installed': str(app_path)})[1])

            if recovery:
                outer_resources.callback(sim_tool.terminate_app, udid, BUNDLE_ID)
            backend_tag = hashlib.sha256(config['backend'].encode('utf-8')).hexdigest()[:12]
            clean_snapshot_dir = SNAPSHOT_CACHE_ROOT / udid / BUNDLE_ID / f'clean-{backend_tag}'

            if args.reset_app and clean_snapshot_dir.is_dir():
                run_step('restore_clean_container', lambda: sim_tool.restore_app_data(udid, BUNDLE_ID, snapshot_dir=clean_snapshot_dir))
            elif not clean_snapshot_dir.is_dir():
                run_step('snapshot_clean_container', lambda: sim_tool.snapshot_app_data(udid, BUNDLE_ID, snapshot_dir=clean_snapshot_dir))

            launch_start_log = local_log_timestamp()
            def launch_primary():
                return launch_real_app(udid, args.engine, session_status=history,
                                       roost=args.scenario == 'e2ee-roost' or recovery == 'roost',
                                       behavior='queue' if recovery else None)
            launch = run_step('launch_app', launch_primary)

            if args.reset_app:
                # If Simulator Keychain kept an old token across --reset-app, sign out once and re-restore clean container.
                items = _wait_clearing_system_alerts(
                    ui,
                    lambda cur: cur if (find_element(cur, 'onboarding-sheet') or is_home_visible(cur)) else None,
                    'App did not settle on Onboarding or Home after launch',
                    timeout=30.0,
                )
                if is_home_visible(items):
                    run_step('sign_out_stale_keychain', lambda: (_sign_out_via_settings(ui), {'signedOut': True})[1])
                    run_step('restore_clean_after_signout', lambda: sim_tool.restore_app_data(udid, BUNDLE_ID, snapshot_dir=clean_snapshot_dir))
                    launch_start_log = local_log_timestamp()
                    launch = run_step('relaunch_clean_app', launch_primary)
                    ui.invalidate_axe()

            login_detail = run_step('login_smoke', lambda: perform_login(ui, config, timeout=args.login_timeout))
            if args.engine == 'rust':
                if args.reset_app and (live or vault_restore or args.scenario == 'chat-roundtrip') and not login_detail['signedInViaUI']:
                    raise AssertionError('A reset Rust round trip must sign in through the email form')
                run_step('rust_startup', lambda: wait_for_rust_startup(
                    udid, launch, launch_start_log, output_dir / 'simulator.log', args.login_timeout
                ))
                ui.capture('04-rust-ready')
            if vault_restore:
                restore_detail = run_step(
                    'electron_vault_restore',
                    lambda: perform_electron_vault_restore(ui, udid, config, args, launch, launch_start_log, seed),
                )
                report['electronVaultRestore'] = restore_detail
                final = fetch_backend_state(config['stateUrl'], config['caPath'])
                report['backendStateSnapshot'] = final
                run_step('wire_canary', lambda: audit.scan_vault(final['body'], seed['workspaceId'], seed['todayDate']))
            elif encrypted:
                run_step('create_unlock_pair', lambda: create_and_pair(ui, config, args, audit, resources, launch, launch_start_log))
            if history:
                run_step('rust_history', lambda: perform_rust_history(ui, args, launch, launch_start_log))
            elif live or plaintext_files or args.scenario == 'chat-roundtrip':
                roundtrip_detail = run_step('chat_roundtrip', lambda: perform_chat_roundtrip(ui, udid, args.engine, config, args, launch, launch_start_log, audit))
                report['nonce'] = roundtrip_detail['nonce']
                report['backendStateSnapshot'] = roundtrip_detail['backendState']
                if plaintext_files:
                    sid = roundtrip_detail['sessionId']
                    report['plaintextFiles'] = run_step(
                        'plaintext_files',
                        lambda: plaintext_files_roundtrip(ui, udid, args.engine, args, sid, forwarder),
                    )
                elif recovery:
                    require(login_detail['signedInViaUI'], 'Expected a fresh primary login')
                    report['recovery'] = run_step('message_recovery', lambda: perform_message_recovery(
                        ui, config, args, audit, roundtrip_detail))
                elif live:
                    restart, since = roundtrip_detail['restart'], roundtrip_detail['restartStart']
                    sid = roundtrip_detail['sessionId']
                    if encrypted:
                        run_step('encrypted_restart', lambda: check_mode(ui, restart, since, True, args.reply_timeout))
                        if args.scenario in ('e2ee-resume', 'e2ee-all'):
                            run_step('encrypted_resume', lambda: encrypted_resume(ui, audit, args, restart, since))
                        if args.scenario in ('e2ee-today', 'e2ee-all'):
                            today = run_step('today', lambda: today_roundtrip(ui, audit, args, restart, since))
                            restart, since = today['restart'], today['restartStart']
                            open_home_tab(ui, 'chats', timeout=args.reply_timeout)
                            ui.tap_id(sid)
                        if args.scenario in ('e2ee-files', 'e2ee-all'):
                            run_step('files', lambda: files_roundtrip(ui, audit, args, sid))
                        run_step('encrypted_runtime', lambda: check_mode(ui, restart, since, True, args.reply_timeout))
                        final = fetch_backend_state(config['stateUrl'], config['caPath'])
                        report['backendStateSnapshot'] = final
                        run_step('wire_canary', lambda: audit.scan(final['body'], sid, roost=args.scenario == 'e2ee-roost'))
                    else:
                        run_step('plaintext_runtime', lambda: check_mode(ui, restart, since, False, args.reply_timeout))
                        run_step('controls', lambda: turn_controls(ui, audit, args, restart, since, sid))
            elif login_detail:
                try:
                    report['backendStateSnapshot'] = fetch_backend_state(config['stateUrl'], ca_path=config['caPath'])
                except (urllib.error.URLError, OSError, TimeoutError) as state_err:
                    report['backendStateError'] = str(state_err)

            if args.split_origins:
                fetch_backend_state(config['stateUrl'], config['caPath'])
                run_step('split_origins', lambda: audit.routes(encrypted))
        report['status'] = 'passed'
        return 0
      except Exception as error:
        if report['error'] is None:
            report['error'] = {'step': 'setup', 'type': type(error).__name__, 'message': str(error)}
        if report['error']['step'] in ('chat_roundtrip', 'controls', 'files', 'plaintext_files', 'today', 'create_unlock_pair', 'encrypted_resume', 'message_recovery'):
            try:
                ui.screenshot('scenario-failed')
            except Exception as capture_error:
                report['captureError'] = str(capture_error)
        print(f'[selfhost_e2e] FAILED at {report["error"]["step"]}: {report["error"]["message"]}', file=sys.stderr)
        return 1
      finally:
        if udid:
            try:
                report['simulatorLogPath'] = collect_simulator_log(udid, launch_start_log, output_dir / 'simulator.log')
            except Exception as log_err:
                report['simulatorLogError'] = str(log_err)
        if config and report.get('backendStateSnapshot') is None and report.get('backendStateError') is None:
            try:
                report['backendStateSnapshot'] = fetch_backend_state(config['stateUrl'], ca_path=config['caPath'])
            except Exception as state_err:
                report['backendStateError'] = str(state_err)
        report['screenshots'] = sorted(str(p) for p in output_dir.glob('*.png'))
        report['finishedAt'] = utc_now_iso()
        report['durationSeconds'] = round(time.monotonic() - started_mono, 2)
        report_path.write_text(json.dumps(report, indent=2, default=str) + '\n', encoding='utf-8')
        print(f'[selfhost_e2e] report={report_path} status={report["status"]} duration={report["durationSeconds"]}s', flush=True)


if __name__ == '__main__':
    sys.exit(main())
