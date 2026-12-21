import test from 'node:test';
import assert from 'node:assert/strict';
import {
  StreamsRoutes,
  managedGatewayFor,
  streamsRoutes,
} from '../../../../packages/cloud-runtime/src/runtime/streams-routes.ts';
import {
  NetworkIngressMeter,
  installFetchIngressMeter,
} from '../../../../packages/cloud-runtime/src/runtime/network-ingress.ts';
import { streamsWebSocket } from '../../../../packages/cloud-runtime/src/runtime/live-read.ts';

const direct = 'https://api.test.loro.dev';
const shard = 'https://control-1.test.loro.dev';
const tokyo = 'https://tokyo-streams.lody.ai';
const path = '/ds/test/w%3Ameta?offset=123%2B7';
// Longer than the ten-minute routine race, as a renewed grant keeps it alive.
const expiry = () => Date.now() + 3_600_000;
const fast = async (base) => (base === tokyo ? 60 : 300);
const request = (routes, original, init = {}, url = direct + path) =>
  routes.fetch(original, new URL(url), url, init);

test('only the granted gateway and shards can use Tokyo. Removing the offer restores direct immediately', async () => {
  const seen = [];
  const send = async (url) => {
    seen.push(url);
    return new Response();
  };
  const routes = new StreamsRoutes(fast);
  for (const candidates of [undefined, [], ['https://untrusted.invalid']]) {
    await routes.configure(direct, candidates, expiry());
    await request(routes, send);
  }
  await routes.configure(direct, ['tokyo'], expiry(), new Set([shard]));
  for (const url of [
    direct + path,
    shard + path,
    direct + '/readyz',
    'https://unlisted.loro.dev' + path,
  ])
    await request(routes, send, {}, url);
  await routes.configure(direct, undefined, expiry());
  await request(routes, send);
  assert.deepEqual(seen, [
    direct + path,
    direct + path,
    direct + path,
    tokyo + path,
    tokyo + path,
    direct + '/readyz',
    'https://unlisted.loro.dev' + path,
    direct + path,
  ]);
});

test('slow or broken socket, small speed gains and expired grants stay direct', async () => {
  for (const ws of [Infinity, 550, 235, 170]) {
    const routes = new StreamsRoutes(async (base, socket) =>
      base === direct ? 300 : socket ? ws : 20,
    );
    await routes.configure(direct, ['tokyo'], expiry());
    const send = async (url) => {
      assert.equal(url, (ws === 170 ? tokyo : direct) + path);
      return new Response();
    };
    await request(routes, send);
    await routes.configure(direct, ['tokyo'], Date.now() - 1);
    await request(routes, async (url) => {
      assert.equal(url, direct + path);
      return new Response();
    });
  }
});

test('an old workspace cannot select Tokyo after a reset or trigger duplicate probes', async () => {
  const done = Promise.withResolvers();
  let calls = 0;
  const routes = new StreamsRoutes(async (base) => {
    calls++;
    await done.promise;
    return fast(base);
  });
  const pending = routes.configure(direct, ['tokyo'], expiry());
  assert.equal(routes.refresh(), pending);
  assert.equal(calls, 4);
  routes.reset();
  done.resolve();
  await pending;
  await request(routes, async (url) => {
    assert.equal(url, direct + path);
    return new Response();
  });
});

test('transport errors retry reads once, never replay writes, and bypass Tokyo on the next request', async () => {
  for (const method of ['GET', 'POST', 'PUT', 'DELETE']) {
    const routes = new StreamsRoutes(fast);
    await routes.configure(direct, ['tokyo'], expiry());
    const seen = [];
    const send = async (url, init) => {
      seen.push(url);
      if (url === tokyo + path) {
        assert.equal(init.credentials, 'omit');
        assert.equal(init.redirect, 'error');
        throw new TypeError('offline');
      }
      return new Response();
    };
    if (method === 'GET') await request(routes, send, { method });
    else await assert.rejects(request(routes, send, { method }), /offline/);
    await request(routes, send);
    assert.deepEqual(
      seen,
      method === 'GET'
        ? [tokyo + path, direct + path, direct + path]
        : [tokyo + path, direct + path],
    );
  }
});

test('auth failures, throttling and caller cancellation do not switch routes', async () => {
  const routes = new StreamsRoutes(fast);
  await routes.configure(direct, ['tokyo'], expiry());
  for (const status of [401, 403, 429]) {
    const res = await request(routes, async (url) => {
      assert.equal(url, tokyo + path);
      return new Response(null, { status });
    });
    assert.equal(res.status, status);
  }
  await assert.rejects(
    request(
      routes,
      async () => {
        throw new Error('cancelled');
      },
      { signal: AbortSignal.abort() },
    ),
  );
  const seen = [];
  await request(routes, async (url) => {
    seen.push(url);
    return new Response(null, { status: 502 });
  });
  assert.deepEqual(seen, [tokyo + path, direct + path]);
});

test('production fetch wrapper and SDK socket options share the decision and cooldown', async (t) => {
  const seen = [];
  const original = globalThis.WebSocket;
  class Socket extends EventTarget {
    constructor(url, protocols) {
      super();
      this.protocol = protocols[0];
      seen.push([url, protocols]);
      queueMicrotask(() => this.onopen?.());
    }
    close(code) {
      this.closed = code;
    }
  }
  globalThis.WebSocket = Socket;
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    if (String(url).endsWith('/readyz')) {
      assert.equal(init.credentials, 'omit');
      assert.equal(init.headers, undefined);
      return new Response('ready', {
        status: String(url).startsWith(direct) ? 503 : 200,
      });
    }
    seen.push([url, init.headers.get('Authorization')]);
    return new Response();
  };
  const uninstall = installFetchIngressMeter(
    new NetworkIngressMeter(),
    new Set([direct]),
  );
  t.after(() => {
    streamsRoutes.reset();
    uninstall();
    globalThis.WebSocket = original;
    globalThis.fetch = realFetch;
  });
  await streamsRoutes.configure(direct, ['tokyo'], expiry());
  seen.length = 0;
  const options = streamsWebSocket(
    async () => ({ token: 'test' }),
    direct,
    'w1',
    true,
  );
  assert.equal(options.url, direct);
  const protocols = ['loro-ds-v1.1', 'loro-ds-v1'];
  const socket = options.webSocketFactory(
    direct.replace('https', 'wss') + '/ds/ws',
    { protocols },
  );
  const send = () =>
    fetch(direct + path, { headers: { Authorization: 'Bearer test' } });
  await send();
  socket.dispatchEvent(new Event('error'));
  await send();
  assert.deepEqual(seen, [
    [tokyo.replace('https', 'wss') + '/ds/ws', protocols],
    [tokyo + path, 'Bearer test'],
    [direct + path, 'Bearer test'],
  ]);
  streamsRoutes.configure(direct, undefined, expiry());
  assert.equal(socket.closed, 1000);
});

test('a slow direct handshake does not force the first pooled socket onto the slower path', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const wait = Promise.withResolvers();
  const routes = new StreamsRoutes(async (base) =>
    base === direct ? wait.promise : 120,
  );
  const pending = routes.configure(direct, ['tokyo'], expiry());
  const startup = routes.waitForStartup(pending);
  await new Promise((resolve) => setImmediate(resolve));
  t.mock.timers.tick(900);
  await startup;
  await request(routes, async (url) => {
    assert.equal(url, tokyo + path);
    return new Response();
  });
  wait.resolve(1800);
  await pending;
});

test('local routing survives the old cutoff and renewals but respects the grant and gateway', async (t) => {
  t.mock.timers.enable({
    apis: ['Date', 'setTimeout'],
    now: Date.UTC(2026, 11, 25),
  });
  const trial = { gateway: direct };
  const routes = new StreamsRoutes(fast);
  const seen = [];
  const send = async (url) => {
    seen.push(url);
    return new Response();
  };
  await routes.configure(shard, undefined, expiry(), new Set(), trial);
  await request(routes, send, {}, shard + path);
  await routes.configure(direct, undefined, expiry(), new Set(), trial);
  await request(routes, send);
  t.mock.timers.tick(8 * 86400000);
  await request(routes, send);
  await routes.configure(direct, undefined, expiry(), new Set(), trial);
  await request(routes, send);
  assert.deepEqual(seen, [
    shard + path,
    tokyo + path,
    direct + path,
    tokyo + path,
  ]);
});

const managedShard = 'https://write-a.streams-api-x.loro.dev';
const gateway = managedGatewayFor(managedShard);
test('managed gateway requires an exact HTTPS primary or known shard', () => {
  assert.ok(gateway);
  assert.notEqual(gateway, managedShard);
  assert.equal(managedGatewayFor(gateway), gateway);
  for (const value of [
    gateway + '.invalid',
    gateway + '/path',
    gateway.replace('https:', 'http:'),
    managedShard.replace('write-a', 'write-x'),
    direct,
  ]) {
    assert.equal(managedGatewayFor(value), undefined);
  }
});
const gcp = 'https://streams-api.loro.dev';
const pilot = (routes) =>
  routes.configure(gateway, undefined, expiry(), new Set(), {
    gateway,
  });
const selected = async (routes) => {
  let url;
  await request(
    routes,
    async (input) => {
      url = input;
      return new Response();
    },
    {},
    gateway + path,
  );
  return url;
};

test('GCP is raced only when the grant or a local trial offers it, and only for the managed gateway', async (t) => {
  const seen = [];
  const routes = new StreamsRoutes(async (base, socket) => {
    seen.push([base, socket]);
    return 150;
  });
  t.after(() => routes.reset());
  const probed = async (gatewayUrl, candidates) => {
    routes.reset();
    seen.length = 0;
    await routes.configure(gatewayUrl, candidates, expiry(), new Set(), null);
    return [...new Set(seen.map(([host]) => host))].sort();
  };
  assert.deepEqual(await probed(gateway, ['tokyo']), [gateway, tokyo].sort());
  assert.deepEqual(
    await probed(direct, ['tokyo', 'gcp']),
    [direct, tokyo].sort(),
  );
  assert.deepEqual(await probed(direct, ['gcp']), []);
  assert.deepEqual(
    await probed(gateway, ['tokyo', 'gcp']),
    [gateway, tokyo, gcp].sort(),
  );
  assert.deepEqual(await probed(gateway, ['gcp']), [gateway, gcp].sort());
  assert.deepEqual(await probed(gateway, [gcp, 'unknown']), []);
  routes.reset();
  seen.length = 0;
  await pilot(routes);
  assert.deepEqual(seen.slice(-2), [
    [gcp, false],
    [gcp, true],
  ]);
});

test('routine races run every ten minutes; a failure re-measures after one', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  let probes = 0;
  const routes = new StreamsRoutes(async (base) => {
    probes++;
    return base === tokyo ? 60 : 300;
  });
  t.after(() => routes.reset());
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(probes, 4);
  t.mock.timers.tick(5 * 60_000);
  await selected(routes);
  assert.equal(probes, 4);
  t.mock.timers.tick(5 * 60_000 + 1);
  await selected(routes);
  await routes.refresh();
  assert.equal(probes, 8);
  // Tokyo fails in transport: fall back, then measure again a minute later.
  await request(
    routes,
    async (url) => {
      if (String(url).startsWith(tokyo)) throw new Error('reset');
      return new Response();
    },
    {},
    gateway + path,
  );
  assert.equal(await selected(routes), gateway + path);
  t.mock.timers.tick(60_001);
  await selected(routes);
  await routes.refresh();
  assert.equal(probes, 12);
});

test('in three-route mode a transport failure also re-measures within a minute', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  let probes = 0;
  const routes = new StreamsRoutes(async (base) => {
    probes++;
    return base === tokyo ? 60 : 300;
  });
  t.after(() => routes.reset());
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(probes, 6);
  assert.equal(await selected(routes), tokyo + path);
  await request(
    routes,
    async (url) => {
      if (String(url).startsWith(tokyo)) throw new Error('reset');
      return new Response();
    },
    { method: 'POST', body: 'one' },
    gateway + path,
  ).catch(() => {});
  assert.equal(await selected(routes), gateway + path);
  t.mock.timers.tick(60_001);
  await selected(routes);
  await routes.refresh();
  assert.equal(probes, 12);
});

test('a GCP-only grant never sends traffic to Tokyo', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const times = { [gateway]: 800, [tokyo]: 10, [gcp]: 100 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => routes.reset());
  await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
  // Tokyo is never measured or used; the faster GCP wins the first race.
  assert.equal(await selected(routes), gcp + path);
  // A renewal that swaps the offer to Tokyo starts over without GCP.
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);
  await routes.configure(gateway, undefined, expiry(), new Set(), null);
  assert.equal(await selected(routes), gateway + path);
});

test('GCP competes equally, keeps hysteresis and never replaces an existing socket on a soft switch', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  const times = { [gateway]: 800, [tokyo]: 400, [gcp]: 100 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = original;
  });
  const socket = () =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });
  // One race is enough: the fastest route wins without a streak.
  await pilot(routes);
  assert.equal(await selected(routes), gcp + path);
  const first = socket();
  assert.equal(first.url, 'wss://streams-api.loro.dev/ds/ws');
  // Slightly slower than Tokyo now, but not clearly: stay.
  times[gcp] = 420;
  t.mock.timers.tick(600001);
  await routes.refresh();
  assert.equal(await selected(routes), gcp + path);
  // Clearly slower: new requests and sockets move; the open socket stays.
  times[gcp] = 2000;
  t.mock.timers.tick(600001);
  await routes.refresh();
  assert.equal(await selected(routes), tokyo + path);
  const second = socket();
  assert.equal(second.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  assert.ok(!first.closed);
  // A renewed grant no longer inherits a separate build-time shutdown timer.
  await pilot(routes);
  t.mock.timers.tick(180000);
  assert.ok(!second.closed);
  routes.reset();
  assert.ok(second.closed);
  assert.equal(await selected(routes), gateway + path);
});

test('a changed offer keeps healthy sockets on routes it still allows and closes the rest', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? 100 : 800,
  );
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = original;
  });
  const socket = () =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  const viaTokyo = socket();
  assert.equal(viaTokyo.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  // Widening the offer restarts the race; Tokyo is still allowed, so its socket stays.
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.ok(!viaTokyo.closed);
  // Narrowing to GCP only withdraws Tokyo: its socket closes.
  await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
  assert.ok(viaTokyo.closed);
});

test('a socket kept across an offer change still retires on an ACK timeout', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  const times = { [gateway]: 800, [tokyo]: 400, [gcp]: 100 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = original;
  });
  await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
  const viaGcp = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(viaGcp.url, 'wss://streams-api.loro.dev/ds/ws');
  // Widening the offer keeps GCP allowed and fastest: the socket stays.
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.ok(!viaGcp.closed);
  assert.equal(await selected(routes), gcp + path);
  // A write sent after the change is still observed: its timeout retires the
  // socket and moves the next request off GCP.
  const write = viaGcp.lodyWriteObserver();
  assert.equal(typeof write, 'function');
  assert.equal(write('ack_timeout'), true);
  assert.notEqual(await selected(routes), gcp + path);
});

test('a socket kept across an offer change falls back on a later failure, before or without a new write', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  t.after(() => (globalThis.WebSocket = original));
  const open = (routes) =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });
  // Tokyo only, then GCP added: the kept Tokyo socket now observes writes.
  {
    const routes = new StreamsRoutes(async (host) =>
      host === tokyo ? 100 : host === gcp ? 300 : 800,
    );
    await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
    const socket = open(routes);
    assert.equal(socket.url, 'wss://tokyo-streams.lody.ai/ds/ws');
    await routes.configure(
      gateway,
      ['tokyo', 'gcp'],
      expiry(),
      new Set(),
      null,
    );
    assert.ok(!socket.closed);
    assert.equal(await selected(routes), tokyo + path);
    const write = socket.lodyWriteObserver();
    assert.equal(typeof write, 'function');
    assert.equal(write('ack_timeout'), true);
    assert.notEqual(await selected(routes), tokyo + path);
    routes.reset();
  }
  // GCP only, then Tokyo added: a heartbeat timeout or abnormal close before
  // any new write still moves new requests off the kept GCP socket.
  for (const fault of [
    (socket) => socket.lodySyncSample('heartbeat_timeout'),
    (socket) =>
      socket.dispatchEvent(Object.assign(new Event('close'), { code: 1006 })),
  ]) {
    const routes = new StreamsRoutes(async (host) =>
      host === gcp ? 100 : host === tokyo ? 300 : 800,
    );
    await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
    const socket = open(routes);
    assert.equal(socket.url, 'wss://streams-api.loro.dev/ds/ws');
    await routes.configure(
      gateway,
      ['tokyo', 'gcp'],
      expiry(),
      new Set(),
      null,
    );
    assert.equal(await selected(routes), gcp + path);
    fault(socket);
    assert.notEqual(await selected(routes), gcp + path);
    routes.reset();
  }
});

test('a socket whose route was replaced and then reselected on the same network still falls back', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  t.after(() => (globalThis.WebSocket = original));
  const times = { [gateway]: 800, [tokyo]: 400, [gcp]: 100 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => routes.reset());
  // Outlives the routine races below.
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    Date.now() + 36_000_000,
    new Set(),
    null,
  );
  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(socket.url, 'wss://streams-api.loro.dev/ds/ws');
  // Routine races move away from GCP and back; the socket stays open.
  times[gcp] = 2000;
  t.mock.timers.tick(600001);
  await routes.refresh();
  assert.equal(await selected(routes), tokyo + path);
  times[gcp] = 100;
  // Recent samples are ranked: GCP needs a few good races to win back.
  for (let race = 0; race < 5; race++) {
    t.mock.timers.tick(600001);
    await routes.refresh();
  }
  assert.equal(await selected(routes), gcp + path);
  socket.lodySyncSample('heartbeat_timeout');
  assert.notEqual(await selected(routes), gcp + path);
});

test('a socket from before a network change stays isolated across a later offer change', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {
      this.closed = true;
    }
  };
  t.after(() => (globalThis.WebSocket = original));
  const times = { [gateway]: 800, [tokyo]: 300, [gcp]: 100 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => routes.reset());
  await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
  const old = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(old.url, 'wss://streams-api.loro.dev/ds/ws');
  // A new network where GCP is verified again.
  await routes.pathChanged();
  assert.equal(await selected(routes), gcp + path);
  // The offer widens; the old network's socket is kept but must not adopt the new network.
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), gcp + path);
  old.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  assert.equal(await selected(routes), gcp + path);
});

test('a healthy GCP can rescue both failed primary handshakes, never replay an ambiguous POST', async (t) => {
  const routes = new StreamsRoutes(async (host, ws) =>
    host !== gcp && ws ? 3500 : 100,
  );
  t.after(() => routes.reset());
  await pilot(routes);
  const calls = [];
  await assert.rejects(
    request(
      routes,
      async (url, init) => {
        calls.push(url);
        assert.equal(init.redirect, 'error');
        assert.equal(init.credentials, 'omit');
        throw new TypeError('missing ACK');
      },
      { method: 'POST', body: 'sample' },
      gateway + path,
    ),
    /missing ACK/,
  );
  assert.deepEqual(calls, [gcp + path]);
  assert.equal(await selected(routes), gateway + path);
});

test('an old path cannot decide a new race, no backup probes run in background', async (t) => {
  const late = Promise.withResolvers();
  const signals = new Set();
  const routes = new StreamsRoutes(async (host, ws, signal) => {
    signals.add(signal);
    if (signals.size === 1) return host === gcp ? 10 : late.promise;
    if (host === gcp && ws) return Infinity;
    return host === tokyo ? 100 : 600;
  });
  t.after(() => routes.reset());
  const pending = pilot(routes);
  routes.setForeground(false);
  assert.equal(routes.refresh(), undefined);
  assert.ok([...signals][0].aborted);
  assert.equal(signals.size, 1);
  await routes.setForeground(true);
  late.resolve(Infinity);
  await pending;
  assert.equal(await selected(routes), tokyo + path);
  await routes.pathChanged();
  assert.equal(signals.size, 3);
});

test('a GCP that fails its WebSocket probe loses the next race', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1 });
  let broken = false;
  const routes = new StreamsRoutes(async (host, ws) => {
    if (host === gcp) return broken && ws ? Infinity : 30;
    return 500;
  });
  t.after(() => routes.reset());
  await pilot(routes);
  await routes.pathChanged();
  assert.equal(await selected(routes), gcp + path);
  broken = true;
  t.mock.timers.tick(600001);
  await routes.refresh();
  assert.equal(await selected(routes), gateway + path);
});

test('cold trial uses the quicker primary without waiting for a slow third route', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const late = Promise.withResolvers();
  const routes = new StreamsRoutes(async (host) => {
    if (host === gcp) return late.promise;
    return host === tokyo ? 110 : 120;
  });
  t.after(() => routes.reset());
  const decision = pilot(routes);
  await routes.waitForStartup(decision);
  assert.equal(await selected(routes), tokyo + path);
  late.resolve(900);
  await decision;
  assert.equal(await selected(routes), tokyo + path);
});

test('the cold start budget lets an already verified GCP win when a primary hangs', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  for (const [candidates, times, expected] of [
    [['gcp'], { [gcp]: 40 }, gcp],
    [['tokyo', 'gcp'], { [tokyo]: 200, [gcp]: 40 }, gcp],
    [['tokyo', 'gcp'], { [gateway]: 300, [gcp]: 40 }, gcp],
    [['tokyo', 'gcp'], { [gateway]: 300, [tokyo]: 60 }, tokyo],
    // Three-route mode: the fastest verified route wins outright, even a slow one,
    // instead of the unreachable gateway.
    [['gcp'], { [gcp]: 700 }, gcp],
    [['tokyo', 'gcp'], { [gcp]: 680 }, gcp],
    [['tokyo', 'gcp'], { [tokyo]: 700, [gcp]: 800 }, tokyo],
    [['tokyo', 'gcp'], { [gateway]: 300, [gcp]: 250 }, gcp],
  ]) {
    // A host without a time never answers within the budget.
    const routes = new StreamsRoutes((host) =>
      host in times ? Promise.resolve(times[host]) : new Promise(() => {}),
    );
    const decision = routes.configure(
      gateway,
      candidates,
      expiry(),
      new Set(),
      null,
    );
    const startup = routes.waitForStartup(decision);
    await new Promise((resolve) => setImmediate(resolve));
    t.mock.timers.tick(900);
    await startup;
    assert.equal(
      await selected(routes),
      expected + path,
      JSON.stringify(candidates),
    );
    routes.reset();
  }
});

const hint = (revision, changes = {}) => ({
  revision,
  foreground: true,
  available: true,
  constrained: false,
  expensive: true,
  transport: 'cellular',
  ...changes,
});
const flush = () => new Promise((resolve) => setImmediate(resolve));

test('seamless Wi-Fi to cellular change cancels stale work and coalesces notifications', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100 });
  const first = Promise.withResolvers(),
    signals = new Set();
  const routes = new StreamsRoutes(async (base, ws, signal) => {
    signals.add(signal);
    if (signals.size === 1) return first.promise;
    return base === tokyo ? 80 : 600;
  });
  t.after(() => routes.reset());
  routes.networkChanged(hint(1, { transport: 'wifi' }));
  const pending = pilot(routes);
  routes.networkChanged(hint(2, { available: false }));
  assert.equal([...signals][0].aborted, true);
  t.mock.timers.tick(500);
  assert.equal(signals.size, 1);
  // The old interface returns briefly before the actual cellular handoff.
  routes.networkChanged(hint(3, { transport: 'wifi', expensive: false }));
  t.mock.timers.tick(200);
  routes.networkChanged(hint(4));
  routes.online();
  routes.networkChanged(hint(3, { available: false }));
  t.mock.timers.tick(399);
  assert.equal(await selected(routes), gateway + path);
  assert.equal(signals.size, 1);
  t.mock.timers.tick(1);
  await flush();
  first.resolve(1);
  await pending;
  assert.equal(signals.size, 2);
  assert.equal(await selected(routes), tokyo + path);
});

test('short background drain and low data mode respect the probe budget', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100 });
  let requests = 0;
  const routes = new StreamsRoutes(async () => {
    requests++;
    return 120;
  });
  t.after(() => routes.reset());
  routes.networkChanged(hint(1));
  await pilot(routes);
  routes.networkChanged(hint(2, { foreground: false }));
  t.mock.timers.tick(60100);
  await selected(routes);
  assert.equal(requests, 6);
  routes.networkChanged(hint(3, { constrained: true }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(requests, 12);
  t.mock.timers.tick(61000);
  await selected(routes);
  assert.equal(requests, 12);
  routes.networkChanged(hint(4));
  routes.reset();
  t.mock.timers.tick(500);
  assert.equal(requests, 12);
});

test('an intermittent route cannot erase a timeout with one quick handshake, but a new path starts fresh', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100 });
  let broken = true;
  const routes = new StreamsRoutes(async (base, ws) => {
    if (base !== tokyo) return 600;
    return broken && ws ? Infinity : 50;
  });
  t.after(() => routes.reset());
  await pilot(routes);
  broken = false;
  t.mock.timers.tick(60001);
  await routes.refresh();
  assert.equal(await selected(routes), gateway + path);
  await routes.pathChanged();
  assert.equal(await selected(routes), tokyo + path);
});

test('direct transport failure selects a verified alternative for the next request, without duplicating the original', async (t) => {
  const routes = new StreamsRoutes(
    async (host) => ({ [gateway]: 100, [tokyo]: 500, [gcp]: 300 })[host],
  );
  t.after(() => routes.reset());
  await pilot(routes);
  const attempts = [];
  await request(
    routes,
    async (url) => {
      attempts.push(url);
      return new Response(null, { status: 503 });
    },
    {},
    gateway + path,
  );
  assert.deepEqual(attempts, [gateway + path]);
  assert.equal(await selected(routes), gcp + path);
});

test('repeated carrier callbacks cannot cancel an ongoing probe, reset the winning route or bypass TTL', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100 });
  const wait = Promise.withResolvers();
  let probes = 0;
  const routes = new StreamsRoutes(async (host) => {
    probes++;
    await wait.promise;
    return host === tokyo ? 200 : 900;
  });
  t.after(() => routes.reset());
  routes.networkChanged(hint(1));
  const decision = pilot(routes);
  routes.networkChanged(hint(2));
  wait.resolve();
  await decision;
  for (let i = 3; i < 15; i++) {
    t.mock.timers.tick(3000);
    routes.networkChanged(hint(i));
    assert.equal(await selected(routes), tokyo + path);
  }
  assert.equal(probes, 6);
  routes.networkChanged(hint(15, { transport: 'wifi', expensive: false }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(probes, 12);
});

async function syncTrial(t) {
  const events = [];
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? 100 : 600,
  );
  routes.diagnostic = (...event) => events.push(event);
  const prior = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    close() {}
  };
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = prior;
  });
  routes.networkChanged(hint(1));
  await pilot(routes);
  const open = () =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });
  return { routes, events, open };
}

test('only repeated slow ACKs on the same transport trigger a new comparison, without migrating an open socket', async (t) => {
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  let clock = 1;
  t.mock.method(performance, 'now', () => clock);
  const first = socket.lodyWriteObserver();
  clock += 2200;
  first('ack');
  await flush();
  assert.equal(await selected(routes), tokyo + path);
  await request(
    routes,
    async () => {
      clock += 2500;
      return new Response(null, {
        status: 204,
        headers: { 'Stream-Next-Offset': '20' },
      });
    },
    { method: 'POST' },
    gateway + path,
  );
  await flush();
  assert.equal(await selected(routes), tokyo + path);
  const second = socket.lodyWriteObserver();
  clock += 1800;
  second('ack');
  await flush();
  assert.equal(await selected(routes), gateway + path);
  assert.equal(events.filter((x) => x[2] === 'selected').length, 2);
  socket.dispatchEvent(new Event('error'));
  assert.equal(await selected(routes), gateway + path);
  assert.deepEqual(events[1], ['tokyo', 'cellular', 'ack', 2200]);
});

test('a heartbeat timeout, error and close count once, remain penalized after a good probe, and expire', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100 });
  let now = 1;
  t.mock.method(performance, 'now', () => now);
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  socket.lodySyncSample('heartbeat_timeout');
  socket.dispatchEvent(new Event('error'));
  socket.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  assert.equal(await selected(routes), gateway + path);
  assert.deepEqual(
    events.map((x) => x[2]),
    ['selected', 'heartbeat_timeout', 'fallback'],
  );
  // The fallback retries after a minute; the penalty still holds.
  now += 61000;
  t.mock.timers.tick(61000);
  await routes.refresh();
  assert.equal(await selected(routes), gateway + path);
  // The next routine race, ten minutes later, sees the penalty expired.
  now += 600001;
  t.mock.timers.tick(600001);
  await routes.refresh();
  assert.equal(await selected(routes), tokyo + path);
});

test('old sockets, ordinary closure, auth rejection and cancelled uploads do not poison a new network', async (t) => {
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  const pending = socket.lodyWriteObserver();
  await routes.pathChanged();
  pending('ack_timeout');
  socket.dispatchEvent(new Event('error'));
  for (const code of [1000, 4101])
    open().dispatchEvent(Object.assign(new Event('close'), { code }));
  await assert.rejects(
    request(
      routes,
      async () => {
        throw Error('stopped');
      },
      { signal: AbortSignal.abort(), method: 'POST' },
      gateway + path,
    ),
  );
  assert.equal(await selected(routes), tokyo + path);
  assert.deepEqual(
    events.map((x) => x[2]),
    ['selected', 'selected'],
  );
  const broken = open();
  broken.dispatchEvent(new Event('error'));
  broken.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  assert.deepEqual(
    events.slice(-2).map((x) => x[2]),
    ['disconnect', 'fallback'],
  );
});

test('HTTP acknowledgment requires successful append with a next offset; SDK upload deadline does not replay a POST', async (t) => {
  const { routes, events } = await syncTrial(t);
  const ok = async () =>
    new Response(null, {
      status: 204,
      headers: { 'Stream-Next-Offset': '0000000000000000_0000000000000001' },
    });
  await request(routes, ok, { method: 'POST' }, gateway + path);
  await request(routes, ok, {}, gateway + path);
  await request(
    routes,
    async () => new Response(),
    { method: 'POST' },
    gateway + path,
  );
  await request(
    routes,
    ok,
    { method: 'POST' },
    gateway + '/ds/test/w/snapshot',
  );
  assert.deepEqual(
    events.map((x) => x[2]),
    ['selected', 'http_ack'],
  );
  const ctrl = new AbortController();
  let attempts = 0;
  await assert.rejects(
    request(
      routes,
      async () => {
        attempts++;
        ctrl.abort(
          Object.assign(Error('expired'), {
            phase: 'upload',
            timeoutMs: 5000,
            timeoutKind: 'total',
          }),
        );
        throw ctrl.signal.reason;
      },
      { method: 'POST', signal: ctrl.signal },
      gateway + path,
    ),
  );
  assert.equal(attempts, 1);
  assert.deepEqual(
    events.slice(-2).map((x) => x[2]),
    ['http_timeout', 'fallback'],
  );
  assert.equal(await selected(routes), gateway + path);
});

test('diagnostics batch receipts by protocol and route without losing timeouts or mixing networks', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { StreamsSyncLog } =
    await import('../../../../packages/cloud-runtime/src/runtime/streams-quality.ts');
  const rows = [];
  const log = new StreamsSyncLog((route, code) => rows.push([route, code]));
  log.add('tokyo', 'wifi', 'ack', 120);
  log.add('tokyo', 'wifi', 'ack', 200);
  log.add('tokyo', 'wifi', 'ack', 400);
  log.add('tokyo', 'wifi', 'ack_timeout', 0);
  log.add('tokyo', 'wifi', 'http_ack', 600);
  log.add('gcp', 'cellular', 'ack', 300);
  assert.equal(rows.length, 4);
  t.mock.timers.tick(30000);
  assert.deepEqual(rows, [
    ['tokyo', 'wifi:ack:1:120:120'],
    ['tokyo', 'wifi:ack_timeout:1:0:0'],
    ['tokyo', 'wifi:http_ack:1:600:600'],
    ['gcp', 'cellular:ack:1:300:300'],
    ['tokyo', 'wifi:ack:2:300:400'],
  ]);
  log.flush();
  assert.equal(rows.length, 5);
});

test('a sent ACK timeout changes only future requests, and a network change clears the penalty', async (t) => {
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  const pending = socket.lodyWriteObserver();
  socket.lodyWriteObserver()('ack_timeout');
  assert.equal(await selected(routes), gateway + path);
  assert.deepEqual(
    events.slice(-2).map((x) => x[2]),
    ['ack_timeout', 'fallback'],
  );
  await routes.pathChanged();
  assert.equal(await selected(routes), tokyo + path);
  pending('ack_timeout');
  assert.equal(await selected(routes), tokyo + path);
});

test('new writes on retained sockets work after resume but cannot cross an account or physical network', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  const old = socket.lodyWriteObserver();
  routes.networkChanged(hint(2, { foreground: false }));
  assert.equal(socket.lodyWriteObserver(), undefined);
  routes.networkChanged(hint(3));
  t.mock.timers.tick(400);
  await flush();
  old('ack_timeout');
  socket.lodyWriteObserver()('ack');
  assert.deepEqual(
    events.map((e) => e[2]),
    ['selected', 'selected', 'ack'],
  );
  routes.networkChanged(hint(4, { transport: 'wifi' }));
  assert.equal(socket.lodyWriteObserver(), undefined);
  routes.networkChanged(hint(5));
  routes.reset();
  await pilot(routes);
  assert.equal(socket.lodyWriteObserver(), undefined);
});

test('a failed gateway cannot hide a healthy third route after a Tokyo failure', async (t) => {
  const routes = new StreamsRoutes(async (base) =>
    base === gateway ? Infinity : base === tokyo ? 80 : 350,
  );
  t.after(() => routes.reset());
  await pilot(routes);
  const calls = [];
  await request(
    routes,
    async (url, init) => {
      calls.push(url);
      assert.equal(init.credentials, 'omit');
      assert.equal(init.redirect, 'error');
      return new Response(null, { status: calls.length === 1 ? 503 : 200 });
    },
    {},
    gateway + path,
  );
  assert.deepEqual(calls, [tokyo + path, gcp + path]);
  assert.equal(await selected(routes), gcp + path);
});

test('only a live generation can request retiring a timed-out socket', async (t) => {
  const { routes, open } = await syncTrial(t);
  const first = open().lodyWriteObserver();
  await routes.pathChanged();
  assert.equal(first('ack_timeout'), false);
  const current = open().lodyWriteObserver();
  assert.equal(current('ack_timeout'), true);
  assert.equal(await selected(routes), gateway + path);
});
