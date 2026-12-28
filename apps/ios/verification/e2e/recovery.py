"""Partition only one Simulator's connection to the loopback self-host.

The byte relay never terminates TLS or interprets requests. The other Simulator,
the execution host and the independent readback stay on the original listener.
"""

from contextlib import closing, contextmanager, suppress
import ctypes
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sqlite3
from select import select
import socket
from socketserver import BaseRequestHandler, ThreadingTCPServer
import threading

from evidence import origins, require


class _Connection(BaseRequestHandler):
    def handle(self):
        gate = self.server
        with gate.lock:
            if not gate.online:
                gate.rejected += 1
                return
            gate.clients.add(self.request)
        try:
            with socket.create_connection(gate.upstream, timeout=5) as remote:
                remote.settimeout(None)
                peers = {self.request: remote, remote: self.request}
                while True:
                    for source in select(list(peers), [], [])[0]:
                        data = source.recv(65536)
                        if not data:
                            return
                        peers[source].sendall(data)
        except OSError:
            # Either side can close during termination or a network transition.
            return
        finally:
            with gate.lock:
                gate.clients.remove(self.request)


class _Link(ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, port, peer_port):
        self.lock = threading.Lock()
        self.clients = set()
        self.online = True
        self.rejected = 0
        self.upstream = ('127.0.0.1', port)
        super().__init__(('127.0.0.1', peer_port), _Connection)

    def disconnect(self):
        with self.lock:
            self.online = False
            for client in self.clients:
                with suppress(OSError):
                    client.shutdown(socket.SHUT_RDWR)
            return len(self.clients)

    def reconnect(self):
        with self.lock:
            self.online = True

    def app_config(self, config):
        origin = f'https://127.0.0.1:{self.server_address[1]}'
        return dict(config, backend=origin, convexUrl=origin, convexSiteUrl=origin, cfWorkerUrl=origin)


@contextmanager
def partitionable_link(config):
    ports = origins(config, False)
    require(len(set(ports.values())) == 1 and config['backend'] == config['convexUrl'] and config['caPath'],
            'Recovery needs one local HTTPS self-host with its own CA')
    peer_port = config.get('iosPeerPort')
    require(type(peer_port) is int and 1024 <= peer_port <= 65535 and peer_port not in ports.values(),
            'Start the fixture with --ios-webview --ios-peer-port <free port>')
    with _Link(ports['convexUrl'], peer_port) as link:
        thread = threading.Thread(target=link.serve_forever, daemon=True)
        thread.start()
        try:
            yield link
        finally:
            link.disconnect()
            link.shutdown()
            thread.join()


@contextmanager
def paused_agent(audit, hold):
    """Keep exactly this test worker from acknowledging the next RPC until the relay is down."""
    start = audit.acp_event(hold, 'prompt-start', mode='hold')
    require(start and type(start.get('pid')) is int and start['pid'] > 1, 'Missing scripted ACP process')
    pid = start['pid']
    parent, path = subprocess.check_output(
        ['ps', '-p', str(pid), '-o', 'ppid=,comm='], text=True).strip().split(maxsplit=1)
    require(int(parent) == audit.daemon_pid and Path(path).name == 'lody-scripted-acp',
            'Expected this isolated daemon’s scripted ACP child')
    os.kill(pid, signal.SIGSTOP)
    try:
        yield
    finally:
        os.kill(pid, signal.SIGCONT)


def crash_app(launch, app):
    """Simulate abrupt process loss only for the installed app on the leased Simulator."""
    pid = int(launch['stdout'].rsplit(':', 1)[-1])
    require(pid > 1, 'Missing Simulator app process')
    executable = Path(subprocess.check_output(['ps', '-p', str(pid), '-o', 'comm='], text=True).strip())
    require(executable.resolve() == (app / 'Lody').resolve(), 'Refusing to stop a different process')
    os.kill(pid, signal.SIGKILL)


def user_input(items, text):
    """Require one actual chat body. Ignore the title, reply, draft, queue and hint."""
    ids = [item['AXUniqueId'].rsplit(':', 1)[0] for item in items
           if (item.get('AXUniqueId') or '').endswith((':user', ':user-text'))
           and text in (item.get('AXLabel'), item.get('AXValue'))]
    require(len(ids) <= 1, 'Duplicate user bubble')
    return ids[0] if ids else None


def _cache_json(value):
    # LocalStore stores large compressible plaintext rows with this LZFSE header.
    if isinstance(value, bytes) and value.startswith(b'LZFS'):
        length = int.from_bytes(value[4:8], 'little')
        require(0 < length <= 12 * 1024 * 1024, 'Invalid test cache length')
        output = ctypes.create_string_buffer(length)
        decode = ctypes.CDLL('/usr/lib/libcompression.dylib').compression_decode_buffer
        decode.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t,
                           ctypes.c_void_p, ctypes.c_int]
        decode.restype = ctypes.c_size_t
        require(decode(output, length, value[8:], len(value) - 8, None, 0x801) == length,
                'Unreadable LZFSE cache row')
        value = output.raw
    return json.loads(value)


class RecoveryCache:
    """Inspect only the isolated plaintext test workspace, using SQLite read-only."""
    def __init__(self, data, built, config, workspace, sid):
        for key, field in [('CONVEX_URL', 'convexUrl'), ('CONVEX_SITE_URL', 'convexSiteUrl'),
                           ('CF_WORKER_URL', 'cfWorkerUrl')]:
            require(built[key] == config[field], 'Test app origin mismatch')
        suffix = built['STORAGE_SUFFIX']
        require(re.fullmatch('-[a-f0-9]{24}', suffix) and workspace and config['userId'], 'Expected isolated app storage')
        self.path = data / 'Library/Application Support' / ('Lody' + suffix) / 'catalog.sqlite'
        self.outbox = f"pending-sends:{config['userId']}:{workspace}"
        self.session = 'session:' + json.dumps([config['userId'], workspace, sid], separators=(',', ':'))
        self.sid = sid

    def snapshot(self):
        with closing(sqlite3.connect(self.path.as_uri() + '?mode=ro', uri=True)) as db:
            rows = dict(db.execute('SELECT key,value FROM cache WHERE key IN (?,?)', (self.outbox, self.session)))
        pending = [r['send'] for r in _cache_json(rows.get(self.outbox, '[]')) if r['session']['id'] == self.sid]
        return pending, _cache_json(rows.get(self.session, '{}'))

    def steerable(self, text, input_id):
        pending, session = self.snapshot()
        # Match SessionFeed. Only Roost publishes an explicit readiness flag.
        ready = session.get('controlReady', session.get('status') == 'live')
        if not ready or any(row['id'] == input_id for row in pending):
            return False
        return any(row.get('canSteer') and row['task'] == text and row['id'] == input_id
                   for row in session.get('queuedMessages', []))

    def local(self, text, input_id):
        rows, _ = self.snapshot()
        matching = [r for r in rows if r.get('text') == text]
        require(len(matching) <= 1, 'Duplicate Outbox input')
        if matching:
            require(matching[0]['id'] == input_id, 'Outbox identity differs from the local bubble')
            return matching[0]['phase']

    def settled(self, inputs):
        pending, session = self.snapshot()
        users = [r for r in session.get('entries', []) if r.get('role') == 'user']
        if any(row['id'] in inputs or row.get('text') in inputs.values() for row in pending):
            return False
        for key, text in inputs.items():
            def contains(row):
                return any(item.get('text') == text for item in row.get('items', []))
            matches = [row for row in users if row['id'] == key or contains(row)]
            require(len(matches) <= 1, 'Duplicate user entry in the local history cache')
            if not matches:
                return False
            row = matches[0]
            require(row['id'] == key and contains(row), 'Persisted history lost the input identity or body')
            if row.get('status') != 'handled':
                return False
        return True
