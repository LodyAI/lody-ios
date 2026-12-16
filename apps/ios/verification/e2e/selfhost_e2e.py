#!/usr/bin/env python3
"""Real-Simulator E2E driver against a local HTTPS self-host backend (zero --ui-verify)."""

import argparse
from contextlib import nullcontext
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import ssl
import tempfile
from urllib.parse import unquote, urlsplit
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[4]
VERIFICATION_DIR = ROOT / 'apps/ios/verification'
UI_DIR = VERIFICATION_DIR / 'ui'
sys.path.insert(0, str(VERIFICATION_DIR))
sys.path.insert(0, str(UI_DIR))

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


ENCRYPTED = ('e2ee-create', 'e2ee-chat', 'e2ee-today', 'e2ee-files')
RUST_SCENARIOS = ('plaintext', 'permission-recovery', 'rust-history', *ENCRYPTED)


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
    parser.add_argument('--scenario', choices=['login-smoke', 'chat-roundtrip', *RUST_SCENARIOS], default='login-smoke', help='E2E scenario to execute')
    parser.add_argument('--split-origins', action='store_true', help='Require three distinct HTTPS listeners and audit Site routing')
    parser.add_argument('--audit-dir', type=Path, default=os.environ.get('LODY_E2E_AUDIT'),
                        help='Local observer output directory (required for split origins and E2EE)')
    parser.add_argument('--acp-log', type=Path, help='Scripted ACP events JSONL (defaults to /__state agent.acpEventLogPath)')
    parser.add_argument('--project-dir', type=Path, help='Local daemon checkout for e2ee-files (defaults to /__state project.projectDir)')
    parser.add_argument('--pair-cli', type=Path, help='Isolated, self-host configured lody executable for e2ee-create')
    parser.add_argument('--dry-run', action='store_true', help='Validate CLI and origins without network, build or Simulator')
    parser.add_argument('--no-rebuild', action='store_true', help='Skip prebuild and xcodebuild; reuse built Lody.app')
    parser.add_argument('--reset-app', action='store_true', help='Restore clean App data container via APFS cp -cR before launch')
    parser.add_argument('--app', type=Path, help='Explicit Lody.app path (optional, resolves DerivedData product by default)')
    parser.add_argument('--udid', default=os.environ.get('LODY_VERIFY_UDID') or None, help='Existing booted Simulator UDID')
    parser.add_argument('--output', type=Path, help='Artifact output directory (default .artifacts/e2e-selfhost/<run-id>)')
    parser.add_argument('--session-id', help='Existing session ID (required for rust-history and e2ee-files)')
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

    if not backend:
        raise ValueError('Missing --backend (or ready-file backend/url)')
    for label, value in [('backend', backend), ('CONVEX_URL', convex_url), ('CONVEX_SITE_URL', convex_site_url), ('CF_WORKER_URL', cf_worker_url)]:
        parsed = urlsplit(str(value))
        if (parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None or parsed.port == 0
                or parsed.path not in ('', '/') or parsed.query or parsed.fragment or any(c.isspace() for c in value)):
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
    if urlsplit(state_url).scheme != 'https' or not urlsplit(state_url).hostname:
        raise ValueError('Expected HTTPS --state-url')
    origins = [urlsplit(v) for v in (convex_url, convex_site_url, cf_worker_url)]
    if args.scenario in (*ENCRYPTED, 'permission-recovery', 'plaintext') and urlsplit(state_url).hostname not in ('localhost', '127.0.0.1', '::1'):
        raise ValueError('Scenarios using local test files require a loopback state endpoint')
    if args.split_origins and len({v.port or 443 for v in origins}) != 3:
        raise ValueError('--split-origins requires three distinct HTTPS listener ports')
    return {
        'backend': backend.rstrip('/'),
        'convexUrl': convex_url.rstrip('/'),
        'convexSiteUrl': convex_site_url.rstrip('/'),
        'cfWorkerUrl': cf_worker_url.rstrip('/'),
        'stateUrl': state_url,
        'caPath': str(ca_path) if ca_path else None,
        'email': email,
        'password': password,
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

    for key in ('CONVEX_URL', 'CONVEX_SITE_URL', 'CF_WORKER_URL'):
        if current_cfg.get(key) != backend_env[key]:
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
    for asset_src_dir in (ROOT / 'packages/cloud-runtime/src', ios_root / 'runtime'):
        if asset_src_dir.is_dir():
            for item in asset_src_dir.rglob('*'):
                if item.is_file() and item.stat().st_mtime > asset_mtime:
                    return False, True

    return False, False


def ensure_built_app(args, config, udid):
    """Run incremental prebuild + verify:build unless --no-rebuild is set; return build detail dict."""
    env = os.environ.copy()
    env.update(
        {
            'CONVEX_URL': config['convexUrl'],
            'CONVEX_SITE_URL': config['convexSiteUrl'],
            'CF_WORKER_URL': config['cfWorkerUrl'],
            'LODY_VERIFY_UDID': udid,
        }
    )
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


def launch_real_app(udid, engine, *, session_status=False, require_termination=False):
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
    ]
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
        if any(token in line for token in ('WriterNotBound', 'e2ee_attachment_unavailable', 'upstream_unavailable')):
            raise AssertionError('Rust data path failure (see simulator.log)')
        if ('WKWebView instantiated count=' in line or 'LODY_E2E_FORBID_WEBVIEW=1:' in line
                or (' webViews=' in line and 'webViews=0' not in line.split())):
            raise AssertionError('WebView construction attempted in Rust mode')
        if 'RustRuntimeBackend state=' in line:
            if 'state=failed ' in line:
                raise AssertionError('Rust runtime failed during startup (see simulator.log)')
            ready = gates and 'state=live reason=rust_ready ' in line and line.rstrip().endswith('webViews=0')
        elif 'Rust runtime linked=' in line:
            if 'Rust runtime linked=1 forbidWebView=1 webViews=0 ' not in line:
                raise AssertionError('Rust linkage or WebView gate failed')
            gates, ready = True, False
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
    ui.fill_and_submit(
        [('auth.native.email', config['email']), ('auth.native.password', config['password'])],
        submit_id='auth-email-submit',
        tap_style='simulator',
    )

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
        'home-tab-today', 'home-tab-schedules', 'home-tab-settings', 'home-new-session',
        'home-create', 'home-sync-status', 'workspace-menu', 'project-index', 'archive-delete',
        'LodyKit.LodyPage',
    }
    for item in items:
        uid = item.get('AXUniqueId') or ''
        if not uid or uid in reserved or uid.startswith(('label:', 'label-menu:', 'home-tab-', 'card:', 'LodyKit.')):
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


def wait_for_rust_session(ui, launch, start, timeout, markers):
    """Check the entire process lifetime for errors, and each marker after its triggering action."""
    pid = int(launch['stdout'].rsplit(':', 1)[-1])
    path = ui.output / 'simulator.log'
    deadline = time.monotonic() + timeout
    while True:
        collect_simulator_log(ui.udid, start, path)
        lines = [line for line in path.read_text().splitlines() if f'Lody[{pid}:' in line]
        if any('unsupported_method' in line or 'invalid_runtime_event' in line
               or ('RustRuntimeBackend' in line and ' failed [' in line) for line in lines):
            raise AssertionError('Rust runtime error during session verification (see simulator.log)')
        missing = [marker for marker, earliest in markers.items()
                   if not any(line[:23] >= earliest and marker in line for line in lines)]
        if rust_startup_evidence(lines) and not missing:
            return {'pid': pid, 'markers': list(markers), 'webViews': 0}
        if time.monotonic() >= deadline:
            raise AssertionError(f'Missing Rust session evidence {missing} or runtime readiness for PID {pid}')
        time.sleep(.5)


def verify_rust_chat(ui, launch, start, timeout, *, created=False, sent_after=None):
    markers = {'Rust openSession succeeded': start, 'Rust session decoded synced=true ': sent_after or start}
    if sent_after:
        markers['Rust sendTurn decoded state=accepted webViews=0'] = sent_after
        markers['Rust machinePresence state=live online=1'] = start
        if created:
            markers['Rust createSession decoded state=created webViews=0'] = sent_after
    return wait_for_rust_session(ui, launch, start, timeout, markers)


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


def timestamp():
    return datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]


def poll(check, timeout, message):
    deadline = time.monotonic() + timeout
    while True:
        value = check()
        if value:
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(message)
        time.sleep(.25)


def audit_offset(args):
    return (args.audit_dir / 'access.jsonl').stat().st_size


def audit_rows(args, offset):
    with (args.audit_dir / 'access.jsonl').open('rb') as log:
        if log.seek(0, os.SEEK_END) < offset:
            raise AssertionError('Self-host observer log truncated during run')
        log.seek(offset)
        return [json.loads(line) for line in log if line.strip()]


def check_listeners(rows, config):
    def requests(key):
        port = urlsplit(config[key]).port or 443
        return [r for r in rows if r['port'] == port and not r['path'].startswith('/__')]

    site = requests('convexSiteUrl')
    paths = [unquote(r['path']).lower().rstrip('/') for r in site]
    counts = {'siteE2EE': sum('e2ee' in path or 'encrypted-' in path or path.startswith('/ds/lody-ec/')
                              or path in ('/api/action', '/api/query', '/api/mutation') for path in paths),
              'site410': sum(r['status'] == 410 for r in site),
              'site403': sum(r['status'] == 403 for r in site)}
    if any(counts.values()):
        raise AssertionError(f'Unexpected Site traffic: {counts}')
    for key in ('convexUrl', 'convexSiteUrl', 'cfWorkerUrl'):
        counts[key] = sum(200 <= r['status'] < 300 for r in requests(key))
        if not counts[key]:
            raise AssertionError(f'Missing successful {key} traffic in this run')
    return counts


def server_state(config):
    body = fetch_backend_state(config['stateUrl'], config['caPath'])['body']
    if body.get('ready') is not True:
        raise AssertionError('Self-host server is not ready')
    return body


def acp_event(args, state, marker, event, **expected):
    path = args.acp_log or Path(state['agent']['acpEventLogPath'])

    def match():
        if path.is_file():
            with path.open() as log:
                for line in log:
                    if line.endswith('\n') and marker in line:
                        row = json.loads(line)
                        if row.get('marker') == marker and row['event'] == event:
                            if not all(row.get(k) == v for k, v in expected.items()):
                                raise AssertionError(f'Wrong scripted ACP result for {event}')
                            return row

    return poll(match, args.reply_timeout, f'No matching scripted ACP {event}')


def wire_canary(args, config, offset, markers):
    return scan_wire(args, server_state(config), offset, markers)


def scan_wire(args, state, offset, markers):
    if state['canaryViolationCount'] != 0 or state['canaryViolations'] != []:
        raise AssertionError('Server reported a wire canary violation')
    root = Path(state['agent']['acpEventLogPath']).parent
    databases = [root / 'riverrun.sqlite', *root.glob('mailbox-*.sqlite')]
    if len(databases) < 2 or any(not p.is_file() for p in databases):
        raise AssertionError('Missing local Riverrun or mailbox database')
    paths = {args.audit_dir / 'access.jsonl'}
    for database in databases:
        paths.update(database.parent.glob(database.name + '*'))
    for row in audit_rows(args, offset):
        if row.get('sha256'):
            if not re.fullmatch('[0-9a-f]{64}', row['sha256']):
                raise AssertionError('Invalid wire digest')
            paths.add(args.audit_dir / (row['sha256'] + '.bin'))
    scanned = 0
    for path in paths:
        data = path.read_bytes()
        if path.suffix == '.sqlite' and not data:
            raise AssertionError('Empty wire database')
        if path.suffix == '.bin' and hashlib.sha256(data).hexdigest() != path.stem:
            raise AssertionError('Captured wire bytes do not match their digest')
        scanned += len(data)
        if any(marker.encode() in data for marker in markers):
            raise AssertionError(f'Plaintext canary found in {path.name}')
    return {'files': len(paths), 'bytes': scanned, 'plaintextBytes': 0}


def stream_writes(args, config, offset, workspace, prefix):
    port = urlsplit(config['cfWorkerUrl']).port or 443
    route = f'/ds/lody-ec/{workspace}:{prefix}'
    return [unquote(row['path'])[len(route):] for row in audit_rows(args, offset)
            if row['port'] == port and row['method'] in ('PUT', 'POST') and row.get('bytes', 0) > 0
            and 200 <= row['status'] < 300 and unquote(row['path']).startswith(route)]


def require_mode(ui, launch, start, encrypted, timeout):
    result = wait_for_rust_session(ui, launch, start, timeout, {})
    log = (ui.output / 'simulator.log').read_text().splitlines()
    gates = [line for line in log if f"Lody[{result['pid']}:" in line and 'Rust runtime linked=' in line]
    expected = ('encrypted=true', 'encrypted=1') if encrypted else ('encrypted=false', 'encrypted=0')
    if not gates or not set(expected).intersection(gates[-1].split()):
        raise AssertionError(f'Missing active Rust mode {expected}')
    return result


def tap_label(ui, label):
    button = ui.wait(lambda items: next((x for x in items if x.get('AXLabel') == label and x.get('enabled', True)
                                         and x.get('frame')), None), f'Missing enabled {label}')
    ui.tap_frame(button['frame'])


def send_text(ui, prompt):
    ui.fill_and_submit([('session-input', prompt)], recover=False)
    ui.wait(lambda items: (find_element(items, 'session-send') or {}).get('enabled'), 'Send is disabled')
    ui.tap_id('session-send', recover=False)


def verify_controls(ui, args, config, sid, launch, start):
    timeout = args.reply_timeout
    state = server_state(config)
    marker = uuid.uuid4().hex
    if args.scenario == 'plaintext':
        with tempfile.TemporaryDirectory(prefix='lody-hold-') as hold:
            send_text(ui, f'[MARK:{marker}] [SCRIPTED:HOLD:{hold}]')
            try:
                ui.wait_for_text('Hold started.', timeout=timeout)
                poll((Path(hold) / 'entered').is_file, timeout, 'Daemon never entered HOLD')
                after = timestamp()
                ui.tap_id('session-stop', recover=False)
                acp_event(args, state, marker, 'prompt-end', stop_reason='cancelled')
                operation = 'controlTurn decoded state=stopped'
            finally:
                (Path(hold) / 'release').touch()
    else:
        send_text(ui, f'[MARK:{marker}] [SCRIPTED:PERMISSION:Confirm {marker}]')
        ui.wait_for_text('Confirm ' + marker, timeout=timeout)
        after = timestamp()
        tap_label(ui, 'Allow once')
        acp_event(args, state, marker, 'permission-outcome', outcome='allow-once')
        ui.wait_for_text('Permission outcome: allow-once', timeout=timeout)
        operation = 'respondPermission decoded state=accepted'
        previous = {item.get('AXUniqueId') for item in ui.state()}
        crash = uuid.uuid4().hex
        send_text(ui, f'[MARK:{crash}] [SCRIPTED:CRASH]')
        acp_event(args, state, crash, 'process-crash')
        ui.wait(lambda items: any((x.get('AXUniqueId') or '').endswith(':failure:title')
                                  and x['AXUniqueId'] not in previous for x in items),
                'Missing visible failure after scripted ACP exit', timeout=timeout)
        ui.capture('12-agent-failed')
    ui.wait_absent('session-stop', timeout=timeout)
    recovery = f'[MARK:{uuid.uuid4().hex}]'
    send_text(ui, recovery)
    ui.wait(lambda items: history_bubbles(items, recovery), 'No fresh reply after recovery', timeout=timeout)
    wait_for_backend(config, recovery, sid, timeout)
    ui.capture('13-recovered')
    return wait_for_rust_session(ui, launch, start, timeout, {f'Rust {operation} webViews=0': after})


def create_and_pair(ui, args, config, launch, start):
    if server_state(config)['workspaces']['e2ee'] is not None:
        raise AssertionError('e2ee-create needs a fresh --no-seed-e2ee server')
    ui.tap_id('workspace-menu')
    ui.tap_id('workspace-create-row')
    ui.element('workspace-create-mode-picker')
    tap_label(ui, catalog.text('workspace.create.typeEncrypted'))
    password = uuid.uuid4().hex
    ui.fill_and_submit([('workspace-create-name-field', 'Encrypted ' + uuid.uuid4().hex[:8]),
                        ('workspace-create-password-field', password), ('workspace-create-confirm-field', password)],
                       submit_id='workspace-create-submit-button', recover=False)
    ui.element('workspace-create-save-recovery-button', timeout=args.reply_timeout)
    ui.tap_id('workspace-create-save-recovery-button')
    tap_label(ui, 'Save')
    ui.wait(lambda items: (find_element(items, 'workspace-create-done-button') or {}).get('enabled'),
            'The recovery file was not exported')
    ui.tap_id('workspace-create-done-button')
    ui.wait(lambda items: (find_element(items, 'home-copy-install-command') or {}).get('enabled'),
            'Encrypted offer unavailable', timeout=args.reply_timeout)
    require_mode(ui, launch, start, True, args.reply_timeout)
    ui.tap_id('home-copy-install-command')
    clipboard = subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True)
    match = re.search(r"--e2ee-offer '([A-Za-z0-9_-]+)'", clipboard)
    if not match:
        raise AssertionError('Expected a signed machine offer')
    # Never execute clipboard contents or put the offer in a command line.
    with subprocess.Popen([str(args.pair_cli.resolve()), 'machine', 'pair', '--e2ee-offer', '-'],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as cli:
        try:
            cli.stdin.write(match[1].encode())
            cli.stdin.close()
            ui.element('home-machine-pairing-approve', timeout=args.reply_timeout)
            wait_for_rust_session(ui, launch, start, args.reply_timeout,
                                  {'Rust e2eeMachineOffer op=poll status=claimed': start})
            pid = int(launch['stdout'].rsplit(':', 1)[1])
            log = '\n'.join(line for line in (ui.output / 'simulator.log').read_text().splitlines()
                            if f'Lody[{pid}:' in line)
            if cli.poll() is not None or 'op=approve ' in log or 'autoApproved=true' in log:
                raise AssertionError('Claim did not wait for explicit approval')
            approved = timestamp()
            ui.tap_id('home-machine-pairing-approve', recover=False)
            if cli.wait(timeout=args.reply_timeout) != 0:
                raise AssertionError('Machine pairing CLI failed')
        finally:
            if cli.poll() is None:
                cli.kill()
    return wait_for_rust_session(ui, launch, start, args.reply_timeout, {
        'Rust e2eeMachineOffer op=approve status=approved': approved,
        'Rust machinePresence state=live online=1': approved,
    })


def today_roundtrip(ui, args, config, launch, start, workspace):
    marker = 'Today' + uuid.uuid4().hex
    timeout = args.reply_timeout
    date = datetime.now().date().isoformat()

    def read():
        ui.wait(lambda items: any((x.get('AXUniqueId') or '').startswith('today-row-text-')
                                  and marker in (x.get('AXLabel'), x.get('AXValue')) for x in items),
                'Today row missing', timeout=timeout)

    ui.tap_id('home-tab-today')
    ui.element('today-append-' + date, timeout=timeout)
    offset = audit_offset(args)
    ui.tap_id('today-append-' + date)
    ui.element('today-nav-done')
    ui.axe('type', marker)
    ui.tap_id('today-nav-done')
    read()
    poll(lambda: [key for key in stream_writes(args, config, offset, workspace, 'td:') if date in key],
         timeout, 'Missing encrypted Today write for this date')
    ui.capture('today-written')
    require_mode(ui, launch, start, True, timeout)
    restarted = local_log_timestamp()
    next_launch = launch_real_app(ui.udid, 'rust', require_termination=True)
    if next_launch['stdout'] == launch['stdout']:
        raise AssertionError('Expected a new process')
    ui.invalidate_axe()
    wait_for_rust_startup(ui.udid, next_launch, restarted, ui.output / 'restart.log', timeout)
    _wait_clearing_system_alerts(ui, is_home_visible, 'No Home after restart', timeout)
    ui.tap_id('home-tab-today')
    read()
    ui.capture('today-restored')
    return {'restart': require_mode(ui, next_launch, restarted, True, timeout), 'WriterNotBound': 0,
            'wire': wire_canary(args, config, offset, [marker])}


def attachment_digest(rows, port, workspace, sid, size):
    rows = [row for row in rows if row['port'] == port]
    prefix = f'/api/workspaces/{workspace}/session-encrypted-files/'
    uploads = {r['sha256'] for r in rows if r['method'] == 'POST' and r['path'] == prefix + 'upload'
               and r['status'] == 200 and r.get('bytes') == size + 16}
    for row in rows:
        if (row['method'] == 'GET' and row['status'] == 200 and row.get('sha256') in uploads
                and row['path'] == prefix + sid + '/' + row['sha256'] and row.get('bytes') == size + 16):
            return row['sha256']


def files_roundtrip(ui, args, config, workspace, state):
    timeout = args.reply_timeout
    ui.element(args.session_id, timeout=timeout)
    ui.tap_id(args.session_id)
    ui.element('session-input', timeout=timeout)
    offset = audit_offset(args)
    content = 'Secret-' + uuid.uuid4().hex
    ui.paste_file('session-input', content)
    prompt = uuid.uuid4().hex
    send_text(ui, f'[MARK:{prompt}]')
    acp_event(args, state, prompt, 'prompt-end', stop_reason='end_turn')
    tile = ui.wait(lambda items: next((i for i in items if ':attachment:' in (i.get('AXUniqueId') or '')
                                       and 'clipboard-fixture.txt' in (i.get('AXLabel') or '')), None),
                   'Sent file missing', timeout=timeout)
    ui.tap_frame(tile['frame'])
    ui.wait_for_text(content, timeout=timeout, case_sensitive=True)
    ui.capture('decrypted-preview')
    port = urlsplit(config['cfWorkerUrl']).port or 443
    digest = poll(lambda: attachment_digest(audit_rows(args, offset), port, workspace, args.session_id, len(content)),
                  timeout, 'Missing matching ciphertext upload and download')
    back = ui.wait_for_any_id(['file-back', 'file-quicklook-close', 'BackButton'])
    ui.tap_id(back['AXUniqueId'])
    root = args.project_dir or Path(state['project']['projectDir'])
    filename = 'C3-' + uuid.uuid4().hex + '.txt'
    probe = root / filename
    probe.touch(exist_ok=False)
    try:
        listing = audit_offset(args)
        ui.tap_id('chat-more')
        tap_label(ui, catalog.text('session.action.projectFiles'))
        ui.element('entry:' + filename, timeout=timeout)
        ui.capture('encrypted-directory')
        for direction in ('req', 'res'):
            poll(lambda: stream_writes(args, config, listing, workspace, f'e2ee-rpc:{direction}:'),
                 timeout, f'Missing encrypted file/list-dir {direction}')
    finally:
        probe.unlink(missing_ok=True)
    return {'ciphertextSHA256': digest, 'e2ee_attachment_unavailable': 0,
            'wire': wire_canary(args, config, offset, [prompt, content, filename])}


def encrypted_scenario(ui, args, config, launch, start):
    if args.scenario == 'e2ee-create':
        return create_and_pair(ui, args, config, launch, start)
    require_mode(ui, launch, start, True, args.reply_timeout)
    state = server_state(config)
    workspace = state['workspaces']['e2ee']
    if not workspace:
        raise AssertionError('Backend has no encrypted workspace')
    if args.scenario == 'e2ee-today':
        return today_roundtrip(ui, args, config, launch, start, workspace)
    result = files_roundtrip(ui, args, config, workspace, state)
    result['runtime'] = require_mode(ui, launch, start, True, args.reply_timeout)
    return result


def perform_chat_roundtrip(ui, udid, engine, config, args, launch, start):
    """Require one scripted turn in the transcript, the daemon store and the restarted app."""
    nonce = f'[MARK:{uuid.uuid4().hex[:12]}]'
    timeout = args.reply_timeout
    rust = engine == 'rust'
    encrypted = args.scenario == 'e2ee-chat'
    if rust:
        require_mode(ui, launch, start, encrypted, timeout)
        summary = catalog.text('devices.summary', count=1, total=1)
        _wait_clearing_system_alerts(
            ui, lambda rows: is_home_visible(rows) and
            ((find_element(rows, 'workspace-menu') or {}).get('AXLabel') or '').endswith(', ' + summary),
            'Home did not show the online self-host device', timeout=timeout,
        )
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
    if created and rust:
        ui.capture('05-create')
        select_sample_project(ui)
    if encrypted:
        offset = audit_offset(args)
        state = server_state(config)
    ui.fill_and_submit([(field, nonce)])
    ui.wait(lambda cur: (find_element(cur, 'session-send') or {}).get('enabled'), 'Send is disabled')
    ui.capture('07-draft', reuse_state=True)
    sent_after = datetime.now().strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
    ui.tap_id('session-send', recover=False)
    ui.capture('08-sent')
    bubbles = _wait_clearing_system_alerts(ui, lambda cur: history_bubbles(cur, nonce),
                                          'Missing matching user and Echo bubbles', timeout=timeout)
    ui.capture('09-reply', reuse_state=True)
    evidence = {}
    if encrypted:
        acp_event(args, state, nonce[6:-1], 'prompt-end', stop_reason='end_turn')
        workspace = state['workspaces']['e2ee']
        def session_ids():
            return {sid.split('/')[0] for prefix in ('sh:', 's:')
                    for sid in stream_writes(args, config, offset, workspace, prefix) if sid}
        ids = poll(session_ids, timeout, 'Missing encrypted session append')
        if len(ids) != 1 or (not created and ids != {entered_via}):
            raise AssertionError('Ambiguous encrypted session write')
        sid, snapshot = ids.pop(), None
    else:
        sid, snapshot = wait_for_backend(config, nonce, None if created else entered_via, timeout)
    if rust:
        evidence['live'] = verify_rust_chat(ui, launch, start, timeout, created=created, sent_after=sent_after)

    restart_start = local_log_timestamp()
    restart = launch_real_app(udid, engine, require_termination=True)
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
        require_mode(ui, restart, restart_start, encrypted, timeout)
    if encrypted:
        evidence['wire'] = wire_canary(args, config, offset, [nonce[6:-1]])
    elif args.scenario in ('plaintext', 'permission-recovery'):
        evidence['controls'] = verify_controls(ui, args, config, sid, restart, restart_start)
    return {'nonce': nonce, 'sessionId': sid, 'enteredVia': entered_via, 'bubbles': bubbles,
            'runtime': evidence, 'backendState': snapshot}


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
    if any(not math.isfinite(v) or v <= 0 for v in (args.login_timeout, args.reply_timeout, args.ready_timeout)):
        parser.error('timeouts must be positive finite numbers')
    history = args.scenario == 'rust-history'
    if (args.scenario in RUST_SCENARIOS or args.split_origins) and args.engine != 'rust':
        parser.error('this scenario or --split-origins requires --engine rust')
    if (args.split_origins or args.scenario in ENCRYPTED) and not args.audit_dir:
        parser.error('--audit-dir or LODY_E2E_AUDIT required for split origins and E2EE')
    if args.scenario == 'plaintext':
        args.reset_app = True
    if args.scenario == 'e2ee-create' and not args.pair_cli:
        parser.error('e2ee-create requires --pair-cli')
    if args.scenario == 'e2ee-files' and not args.session_id:
        parser.error('e2ee-files requires --session-id')
    if args.scenario in ('e2ee-chat', 'e2ee-files', 'e2ee-today') and args.reset_app:
        parser.error('reuse the unlocked app container for encrypted scenarios')
    if args.app and not args.no_rebuild:
        parser.error('--app requires --no-rebuild')
    if history and (args.engine != 'rust' or not args.session_id or not args.nonce):
        parser.error('rust-history requires --engine rust, --session-id and --nonce')

    if args.dry_run:
        try:
            config = resolve_run_config(args)
        except (ValueError, OSError) as exc:
            parser.error(str(exc))
        print(json.dumps({'scenario': args.scenario, 'engine': args.engine, 'splitOrigins': args.split_origins,
                          'resetApp': args.reset_app, 'dryRun': True}))
        return 0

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
            # A subprocess error can include the full AXe command and password.
            message = 'External command failed' if isinstance(exc, subprocess.SubprocessError) else str(exc)
            report['steps'].append(
                {'name': name, 'status': 'failed', 'seconds': round(time.monotonic() - t0, 3), 'error': f'{type(exc).__name__}: {message}'}
            )
            report['error'] = {'step': name, 'type': type(exc).__name__, 'message': message}
            raise

    config = None
    lease_cm = nullcontext(udid) if udid else sim_tool.SimulatorPool().lease('Selfhost E2E', keep_booted=not args.shutdown_on_exit)
    try:
        config = run_step('resolve_config', lambda: resolve_run_config(args))
        report['backend'] = config['backend']

        audit_start = audit_offset(args) if args.split_origins or args.scenario in ENCRYPTED else None
        if args.scenario == 'e2ee-create' and not os.access(args.pair_cli, os.X_OK):
            raise ValueError('Expected an executable --pair-cli')
        with lease_cm as active_udid:
            udid = active_udid
            report['udid'] = udid
            ui = UI(udid, output_dir)

            if config['caPath']:
                run_step('trust_root_ca', lambda: sim_tool.ensure_root_ca_trusted(udid, config['caPath']))

            ensure_english_keyboard_baseline(ui, udid)

            build_info = run_step('build_app', lambda: ensure_built_app(args, config, udid))
            app_path = Path(build_info['app'])
            report['appPath'] = str(app_path)
            with (app_path / 'Info.plist').open('rb') as plist:
                origins = plistlib.load(plist)['LodyBackends']
            if any(origins[key] != config[name] for key, name in (
                    ('CONVEX_URL', 'convexUrl'), ('CONVEX_SITE_URL', 'convexSiteUrl'), ('CF_WORKER_URL', 'cfWorkerUrl'))):
                raise ValueError('Lody.app was built for different origins')

            run_step('install_app', lambda: (ui.simctl('install', udid, str(app_path)), {'installed': str(app_path)})[1])

            backend_tag = hashlib.sha256(json.dumps(origins, sort_keys=True).encode()).hexdigest()[:12]
            clean_snapshot_dir = SNAPSHOT_CACHE_ROOT / udid / BUNDLE_ID / f'clean-{backend_tag}'

            if args.reset_app and clean_snapshot_dir.is_dir():
                run_step('restore_clean_container', lambda: sim_tool.restore_app_data(udid, BUNDLE_ID, snapshot_dir=clean_snapshot_dir))
            elif not clean_snapshot_dir.is_dir():
                run_step('snapshot_clean_container', lambda: sim_tool.snapshot_app_data(udid, BUNDLE_ID, snapshot_dir=clean_snapshot_dir))

            launch_start_log = local_log_timestamp()
            launch = run_step('launch_app', lambda: launch_real_app(udid, args.engine, session_status=history))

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
                    launch = run_step('relaunch_clean_app', lambda: launch_real_app(udid, args.engine, session_status=history))
                    ui.invalidate_axe()

            login_detail = run_step('login_smoke', lambda: perform_login(ui, config, timeout=args.login_timeout))
            if args.reset_app and not login_detail['signedInViaUI']:
                raise AssertionError('A reset run must sign in through the email form')
            if args.engine == 'rust':
                run_step('rust_startup', lambda: wait_for_rust_startup(
                    udid, launch, launch_start_log, output_dir / 'simulator.log', args.login_timeout
                ))
                ui.capture('04-rust-ready')
            if history:
                run_step('rust_history', lambda: perform_rust_history(ui, args, launch, launch_start_log))
            elif args.scenario in ('plaintext', 'permission-recovery', 'chat-roundtrip', 'e2ee-chat'):
                roundtrip_detail = run_step('chat_roundtrip', lambda: perform_chat_roundtrip(ui, udid, args.engine, config, args, launch, launch_start_log))
                report['nonce'] = roundtrip_detail['nonce']
                report['backendStateSnapshot'] = roundtrip_detail['backendState']
            elif args.scenario in ENCRYPTED:
                run_step(args.scenario, lambda: encrypted_scenario(ui, args, config, launch, launch_start_log))
            elif login_detail:
                try:
                    report['backendStateSnapshot'] = fetch_backend_state(config['stateUrl'], ca_path=config['caPath'])
                except (urllib.error.URLError, OSError, TimeoutError) as state_err:
                    report['backendStateError'] = str(state_err)

            if args.split_origins:
                run_step('listener_isolation', lambda: check_listeners(audit_rows(args, audit_start), config))
            if args.engine == 'rust' and args.scenario in ('login-smoke', 'rust-history'):
                run_step('final_gates', lambda: wait_for_rust_session(ui, launch, launch_start_log, args.reply_timeout, {}))

        report['status'] = 'passed'
        return 0
    except Exception as error:
        if report['error'] is None:
            report['error'] = {'step': 'setup', 'type': type(error).__name__, 'message': str(error)}
        if 'ui' in locals() and report['error']['step'] in ('chat_roundtrip', 'e2ee-today', 'e2ee-files'):
            try:
                ui.capture('chat-failed')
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
