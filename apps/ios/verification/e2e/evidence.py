"""Read-only checks against the local mobile-selfhost-server and its real Riverrun database."""
import base64
from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import ssl
import time
import urllib.request
from urllib.parse import urlsplit
import uuid


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def dispatch_revision(workspace, params):
    wire = [workspace, params['command']['historyBackend'] == 'roost', params]
    body = json.dumps(wire, sort_keys=True, ensure_ascii=False, separators=(',', ':'))
    return 'qr1:' + hashlib.sha256(body.encode()).hexdigest()


def poll(read, timeout, message):
    deadline = time.monotonic() + timeout
    while True:
        result = read()
        if result:
            return result
        if time.monotonic() >= deadline:
            raise AssertionError(message)
        time.sleep(.4)


def origins(config, split):
    ports = {}
    keys = ['convexUrl', 'convexSiteUrl', 'cfWorkerUrl']
    if config.get('streamsUrl'):
        keys.append('streamsUrl')
    for key in keys:
        url = urlsplit(config[key])
        require(url.hostname == '127.0.0.1' and url.port and config[key] == f'https://127.0.0.1:{url.port}',
                f'Expected a local self-host HTTPS listener for {key}')
        ports[key] = url.port
    if split:
        require(len(set(ports.values())) == len(keys), '--split-origins requires distinct HTTPS listeners')
    require(config['stateUrl'] == config['convexUrl'] + '/__state', 'State must come from the control listener')
    return ports


def verify_routes(events, ports, encrypted):
    control, site, worker = (ports[k] for k in ('convexUrl', 'convexSiteUrl', 'cfWorkerUrl'))
    gateway = ports.get('streamsUrl', worker)
    counts = dict(controlRPC=0, siteRequests=0, streamsRequests=0, encryptedRPC=0,
                  siteE2EE=0, site410=0, site403=0)
    for event in events:
        path, port = event['path'], event['port']
        code = event.get('code')
        require(event['tls'] is True and port in ports.values() and isinstance(path, str) and path.startswith('/')
                and (event.get('upgrade') is True or type(code) is int and 100 <= code <= 599),
                'Incomplete or unexpected HTTPS request evidence')
        rpc = event.get('rpc') or ''
        if path in ('/api/action', '/api/query', '/api/mutation'):
            require(isinstance(rpc, str) and rpc and not event.get('decodeError'), 'Undecodable RPC evidence')
        if port == site:
            counts['site410'] += code == 410
            counts['site403'] += code == 403
            counts['siteE2EE'] += rpc.startswith('e2ee') or path.startswith('/api/e2ee/')
            counts['siteRequests'] += path.startswith('/api/') and code is not None and 200 <= code < 400
        if path in ('/api/action', '/api/query', '/api/mutation') or rpc.startswith('e2ee'):
            require(port == control, 'RPC outside the control listener')
            if code == 200 and event.get('result') == 'success':
                counts['controlRPC'] += 1
                counts['encryptedRPC'] += rpc.startswith('e2ee')
        if path.startswith('/api/e2ee/machine-pairing/') or '/session-encrypted-' in path:
            require(port == worker, 'Machine pairing or attachment outside the Worker')
        if path.startswith('/ds/'):
            require(port == gateway, 'Streams traffic outside the gateway')
            counts['streamsRequests'] += code is not None and 200 <= code < 300
    require(all(counts[k] > 0 for k in ('controlRPC', 'siteRequests', 'streamsRequests')), 'Missing listener activity')
    require(not encrypted or counts['encryptedRPC'], 'Missing successful encrypted RPC')
    require(not any(counts[k] for k in ('siteE2EE', 'site410', 'site403')), 'Forbidden Site traffic')
    return counts


def check_canaries(state, files, needles):
    violations = state.get('canaryViolationCount')
    require(type(violations) is int and violations == 0 and state.get('canaryViolations') == [],
            'Missing or nonzero server canary evidence')
    require(needles and all(needles), 'Missing wire canary')
    size = 0
    for path in files:
        data = path.read_bytes()
        size += len(data)
        for value in needles:
            raw = value.encode()
            require(raw not in data and base64.b64encode(raw).rstrip(b'=') not in data,
                    f'Plaintext canary found in {path.name}')
    require(size > 0, 'Empty wire scan')
    return dict(canaries=len(needles), plaintextBytes=0, scannedBytes=size, files=len(files), violations=violations)


class Evidence:
    def __init__(self, config, args, state):
        self.ports = origins(config, args.split_origins)
        self.config = config
        self.log = args.access_log
        if self.log:
            info = self.log.stat()
            self.start, self.identity = info.st_size, (info.st_dev, info.st_ino)
        self.workspace = config.get('e2eeWorkspaceId')
        self.plaintext = state.get('workspaces', {}).get('plaintext')
        self.existing_sessions = {row['id'] for row in state.get('sessions', [])}
        self.daemon_pid = state['daemon'].get('pid')
        self.needles = []
        require(state['ready'] is True and state['httpsOrigin'] == config['convexUrl'], 'Wrong self-host instance')
        data = Path(state['daemon']['dataDir']).resolve()
        self.root = data.parent
        require(self.root.parent == Path('/tmp').resolve() and self.root.name.startswith('le2-') and data.name == 'd',
                'Expected the isolated mobile-selfhost-server sandbox')
        self.acp = Path(state['agent']['acpEventLogPath']).resolve()
        require(self.acp.parent == self.root, 'Unexpected ACP log location')
        self.db = self.root / 'riverrun.sqlite'

    def events(self):
        with self.log.open('rb') as stream:
            info = self.log.stat()
            require((info.st_dev, info.st_ino) == self.identity and info.st_size >= self.start,
                    'Access log was replaced or truncated')
            stream.seek(self.start)
            return [json.loads(line) for line in stream]

    def routes(self, encrypted):
        events = self.events()
        require(any(e.get('path') == '/__state' and e.get('port') == self.ports['convexUrl']
                    and e.get('code') == 200 for e in events), 'Missing current self-host state request')
        return verify_routes(events, self.ports, encrypted)

    def register(self, kind):
        nonce = uuid.uuid4().hex[:16]
        return self.register_value(f'ios-{kind}-{uuid.uuid4().hex}', nonce)

    def register_value(self, label, value):
        data = json.dumps(dict(label=label, text=value)).encode()
        req = urllib.request.Request(self.config['convexUrl'] + '/__audit/canaries', data,
                                     headers={'Content-Type': 'application/json'})
        context = ssl.create_default_context(cafile=self.config['caPath'])
        client = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=context))
        with client.open(req, timeout=10) as response:
            require(response.status == 201 and json.load(response)['ok'] is True, 'Canary registration failed')
        self.needles.append(value)
        return value

    def _scan_files(self):
        files = [*self.root.glob('riverrun.sqlite*'), *self.root.glob('mailbox-*.sqlite*')]
        files.extend(p for p in (self.root / 'riverrun').rglob('*') if p.is_file())
        if self.log:
            files.append(self.log)
        return files

    def scan(self, state, sid, *, roost=False):
        require(state['workspaces']['e2ee'] == self.workspace, 'Wrong encrypted workspace')
        require(self.db.stat().st_size > 0, 'Missing Riverrun database')
        require(self.rows("SELECT 1 FROM streams WHERE bucket_id='lody-ec' AND stream_id=? AND next_offset>0",
                          f'{self.workspace}:s:{sid}'), 'Missing encrypted session stream')
        if roost:
            require(self.rows("SELECT 1 FROM streams WHERE bucket_id='lody-ec' AND stream_id=? AND next_offset>0",
                              f'{self.workspace}:sh:{sid}'), 'Missing encrypted Roost history')
            require(not self.rows("SELECT 1 FROM streams WHERE bucket_id='lody' AND instr(stream_id, ?) = 1",
                                  f'{self.workspace}:'), 'Encrypted workspace wrote plaintext streams')
        return check_canaries(state, self._scan_files(), self.needles)

    def scan_vault(self, state, workspace_id, day):
        require(self.db.stat().st_size > 0, 'Missing Riverrun database')
        rows = self.rows("SELECT next_offset FROM streams WHERE bucket_id='lody-ec' AND stream_id=?",
                         f"{workspace_id}:td:{self.config['userId']}:{day}")
        require(rows and rows[0][0] > 0, 'Missing encrypted Today stream for restored vault workspace')
        return check_canaries(state, self._scan_files(), self.needles)

    def rows(self, query, *params):
        with closing(sqlite3.connect(self.db.as_uri() + '?mode=ro', uri=True)) as db:
            return list(db.execute(query, params))

    def today_offset(self, day):
        rows = self.rows("SELECT next_offset FROM streams WHERE bucket_id='lody-ec' AND stream_id=?",
                         f"{self.workspace}:td:{self.config['userId']}:{day}")
        return rows[0][0] if rows else 0

    def last_entry(self):
        return self.rows('SELECT coalesce(max(id),0) FROM entries')[0][0]

    def rpc_pair(self, after):
        requests = set()
        for stream, body in self.rows(
            """SELECT s.stream_id, e.body FROM entries e JOIN streams s ON s.id=e.stream_id_fk
               WHERE s.bucket_id='lody-ec' AND e.id>? AND s.stream_id LIKE ? ORDER BY e.id""",
            after, self.workspace + ':e2ee-rpc:%',
        ):
            frames = json.loads(body)
            for frame in frames if isinstance(frames, list) else [frames]:
                require(set(frame) == {'id', 'frame'} and re.fullmatch('[0-9a-f]{32}', frame['id'])
                        and frame['frame'], 'Invalid encrypted Streams envelope')
                if ':req:' in stream:
                    requests.add(frame['id'])
                if ':res:' in stream and frame['id'] in requests:
                    return frame['id']

    def attachment(self, sid, size, *, after):
        base = f'/api/workspaces/{self.workspace}/session-encrypted-files/'
        uploaded = None
        downloaded = False
        for event in self.events()[after:]:
            if (event.get('port') != self.ports['cfWorkerUrl'] or event.get('tls') is not True
                    or event.get('matchedIssuedToken') is not True or event.get('code') != 200
                    or event.get('cipherBytes') != size + 16):
                continue
            digest = event.get('sha256')
            if not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
                continue
            if (event['method'] == 'POST' and event['path'] == base + 'upload'
                    and event.get('sessionId') == sid):
                require(uploaded is None or uploaded == digest, 'Ambiguous ciphertext uploads for this session')
                uploaded = digest
            elif (event['method'] == 'GET' and digest == uploaded
                    and event['path'] == base + f'{sid}/{digest}'):
                downloaded = True
        require(uploaded, 'Missing authenticated ciphertext upload for this session')
        require(downloaded, 'No matching authenticated encrypted download after upload')
        payload = Path(str(self.log) + '.' + uploaded).read_bytes()
        require(len(payload) == size + 16 and hashlib.sha256(payload).hexdigest() == uploaded,
                'Captured ciphertext size or digest mismatch')
        require(all(n.encode() not in payload for n in self.needles), 'Attachment leaked plaintext')
        return dict(sha256=uploaded, cipherBytes=len(payload))

    def acp_event(self, marker, event, **fields):
        return next(self._acp_events(marker, event, **fields), None)

    def verify_single_prompt(self, marker, *, mode='reply'):
        # The independent title generator also receives the first turn's marker.
        modes = [row.get('mode') for row in self._acp_events(marker, 'prompt-start') if row.get('mode') != 'title']
        require(modes == [mode], f'Expected one scripted ACP {mode}, found {len(modes)} non-title prompts')
        return len(modes)

    def verify_recovery_links(self, engine):
        events = self.events()
        for port in (self.ports['convexUrl'], self.config['iosPeerPort']):
            traffic = [row for row in events if row.get('clientPort') == port and row.get('tls')
                       and row.get('port') == self.ports['cfWorkerUrl'] and row['path'].startswith('/ds/')]
            if engine == 'webview':
                require(any(row.get('iosWebView') and row.get('originAllowed') and row.get('code') == 204
                            for row in traffic), 'Missing successful iOS Streams preflight')
            else:
                require(engine == 'rust' and not any(row.get('iosWebView') for row in traffic),
                        'Unexpected WebView traffic during Rust recovery')
            require(any(row['method'] != 'OPTIONS' and (row.get('upgrade') or 200 <= row.get('code', 0) < 300)
                        for row in traffic), f'Missing {engine} Streams connection')

    def verify_history_store(self, sid, backend):
        """A selected preference does not prove where the input was persisted."""
        require(self.plaintext, 'Missing plaintext test workspace')
        rows = self.rows(
            "SELECT stream_id FROM streams WHERE bucket_id='lody' AND stream_id IN (?, ?) AND next_offset>0",
            f'{self.plaintext}:s:{sid}', f'{self.plaintext}:sh:{sid}',
        )
        expected = {f'{self.plaintext}:s:{sid}'}
        if backend == 'roost':
            expected.add(f'{self.plaintext}:sh:{sid}')
        require({k for k, in rows} == expected, 'Unexpected session or Roost stream for this history backend')
        return backend

    def steer_rpc(self, after, sid, target, input_ids, *, before_reply=False, revisions=None):
        """Return the verified revisions for comparison with each device's own cache."""
        requests, acknowledged, operations, applied = {}, {}, {}, set()
        revisions = revisions or {}
        by_revision = {rev: key for key, rev in revisions.items()}
        require(len(by_revision) == len(revisions), 'Queue revision associated with different inputs')
        for stream, body in self.rows(
            """SELECT s.stream_id, e.body FROM entries e JOIN streams s ON s.id=e.stream_id_fk
               WHERE s.bucket_id='lody' AND e.id>? AND s.stream_id LIKE ? ORDER BY e.id""",
            after, self.plaintext + ':rpc:%',
        ):
            frames = json.loads(body)
            for frame in frames if isinstance(frames, list) else [frames]:
                method = frame.get('method')
                if method not in ('session/steer', 'session/queue-operation'):
                    continue
                rpc_id = frame['id']
                if stream.startswith(self.plaintext + ':rpc:req:'):
                    params = frame['params']
                    if params['sessionId'] != sid:
                        continue
                    if method == 'session/queue-operation':
                        command = params['command']
                        action = command.get('action')
                        if action == 'steer':
                            revision = command['revisionId']
                            key = by_revision.get(revision)
                            require(key, 'Steer targeted an unobserved revision')
                        elif action == 'dispatch':
                            key = command['inputId']
                            if key not in input_ids:
                                continue
                            require(key not in revisions and params['operationId'] == 'dispatch:' + key,
                                    'Direct request bypassed a queue revision or reused an operation')
                            revision = dispatch_revision(self.plaintext, params)
                        else:
                            continue
                        # Rechecking an earlier cut also sees observed conversions on later turns.
                        if key not in input_ids:
                            continue
                        operations[rpc_id] = (params['operationId'], action, revision)
                    else:
                        key = params['userTurnId']
                        if key not in input_ids:
                            continue
                        require(key not in revisions, 'Host queue was bypassed')
                        command = params
                    require(command['expectedTurnId'] == target, 'Steer targeted a different turn')
                    require(key not in requests.values() and rpc_id not in requests,
                            'Unexpected or repeated Steer RPC')
                    requests[rpc_id] = key
                elif rpc_id in requests and stream.startswith(self.plaintext + ':rpc:res:'):
                    result = frame.get('result', {})
                    key = requests[rpc_id]
                    require(result.get('sessionId') == sid, 'Unmatched Steer session')
                    if rpc_id in operations:
                        receipt = result.get('receipt', {})
                        operation, action, revision = operations[rpc_id]
                        require(method == 'session/queue-operation' and receipt.get('action') == action
                                and receipt.get('state') in ('claimed', 'history_accepted', 'request_published', 'queue_consumed')
                                and receipt.get('inputId') == key and receipt.get('destinationId') == key
                                and receipt.get('expectedTurnId') == target
                                and receipt.get('operationId') == operation
                                and receipt.get('revisionId') == revision, 'Unmatched input handoff')
                        if receipt.get('outcome') == 'applied':
                            applied.add(key)
                    else:
                        require(result.get('applied') is True and result.get('userTurnId') == key,
                                'Unmatched Steer receipt')
                        applied.add(key)
                    acknowledged[key] = operations[rpc_id][2] if rpc_id in operations else None
        if before_reply:
            require(not applied, 'Agent verdict already in the stream before partition')
            return set(requests.values()) == set(input_ids)
        return acknowledged if acknowledged.keys() == set(input_ids) else None

    def verify_steers(self, held, markers):
        """Check the execution events after both clients have had time to replay."""
        starts = list(self._acp_events(held, 'prompt-start', mode='hold'))
        require(len(starts) == 1, 'Expected exactly one held ACP prompt')
        start = starts[0]
        require(start.get('session_id') and start.get('pid'), 'Held prompt lacks execution identity')
        require(len(set(markers)) == len(markers) and markers, 'Steer markers must be distinct')
        seen = []
        for row in map(json.loads, self.acp.read_bytes().splitlines()):
            marker = row.get('marker')
            if marker not in markers:
                continue
            require(row.get('event') != 'prompt-start' or row.get('mode') == 'title',
                    'Steer was also submitted as an ordinary prompt')
            if row.get('event') == 'session-steer':
                require(row.get('outcome') == 'injected', 'Steer was not injected')
                require(all(row.get(key) == start[key] for key in ('session_id', 'pid')),
                        'Steer reached another ACP session')
                seen.append(marker)
        require(seen == list(markers), 'Missing, duplicate or reordered Steer at the Agent')
        return len(seen)

    def _acp_events(self, marker, event, **fields):
        if self.acp.is_file():
            for line in self.acp.read_bytes().splitlines():
                row = json.loads(line)
                if row.get('event') == event and row.get('marker') == marker and all(
                        row.get(k) == v for k, v in fields.items()):
                    yield row
