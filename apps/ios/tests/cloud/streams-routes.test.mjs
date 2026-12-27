import test from 'node:test';
import assert from 'node:assert/strict';
import {
  StreamsRoutes,
  managedGatewayFor,
  parseRetryAfter,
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

test('slow or failing probes, small speed gains and expired grants stay direct', async () => {
  for (const ms of [Infinity, 3500, 550, 235, 170]) {
    const routes = new StreamsRoutes(async (base) =>
      base === direct ? 300 : ms,
    );
    await routes.configure(direct, ['tokyo'], expiry());
    const send = async (url) => {
      assert.equal(url, (ms === 170 ? tokyo : direct) + path);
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
  assert.equal(calls, 2);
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
      queueMicrotask(() => {
        this.onopen?.();
        this.dispatchEvent(new Event('open'));
      });
    }
    close(code) {
      this.closed = code;
    }
  }
  globalThis.WebSocket = Socket;
  const realFetch = globalThis.fetch;
  let clock = 0;
  t.mock.method(performance, 'now', () => clock);
  globalThis.fetch = async (url, init) => {
    if (String(url).endsWith('/readyz')) {
      assert.equal(init.credentials, 'omit');
      assert.equal(init.headers, undefined);
      clock += String(url).startsWith(direct) ? 300 : 20;
      return new Response('ready', { status: 200 });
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
  const routes = new StreamsRoutes(async (base) => {
    seen.push(base);
    return 150;
  });
  t.after(() => routes.reset());
  const probed = async (gatewayUrl, candidates) => {
    routes.reset();
    seen.length = 0;
    await routes.configure(gatewayUrl, candidates, expiry(), new Set(), null);
    return [...seen].sort();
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
  assert.deepEqual(seen, [gateway, tokyo, gcp]);
});

test('routine races run after the jittered ten-minute interval; a failure re-measures after one', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  t.mock.method(Math, 'random', () => 0.5);
  let probes = 0;
  const routes = new StreamsRoutes(async (base) => {
    probes++;
    return base === tokyo ? 60 : 300;
  });
  t.after(() => routes.reset());
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(probes, 2);
  t.mock.timers.tick(5 * 60_000);
  await selected(routes);
  assert.equal(probes, 2);
  t.mock.timers.tick(5 * 60_000 + 1);
  await selected(routes);
  await routes.refresh();
  assert.equal(probes, 4);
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
  assert.equal(probes, 6);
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
  assert.equal(probes, 3);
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
  assert.equal(probes, 6);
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
  t.mock.method(Math, 'random', () => 0.5);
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

test('partial offer changes close only sockets on withdrawn routes and keep still-authorized sockets open', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 10000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close(code) {
      this.closed = code;
    }
  };
  const times = { [gateway]: 800, [tokyo]: 100, [gcp]: 400 };
  const routes = new StreamsRoutes(async (host) => times[host]);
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
  // Widening the offer keeps still-authorized Tokyo sockets open.
  times[gcp] = 50;
  times[tokyo] = 400;
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(viaTokyo.closed, undefined);
  assert.equal(await selected(routes), gcp + path);
  const viaGcp = socket();
  assert.equal(viaGcp.url, 'wss://streams-api.loro.dev/ds/ws');
  // Revoking only Tokyo closes Tokyo sockets with 1000 while preserving GCP.
  await routes.configure(gateway, ['gcp'], expiry(), new Set(), null);
  assert.equal(viaTokyo.closed, 1000);
  assert.equal(viaGcp.closed, undefined);
  // Revoking all candidates closes the remaining GCP socket with 1000.
  await routes.configure(gateway, undefined, expiry(), new Set(), null);
  assert.equal(viaGcp.closed, 1000);
});

test('a healthy GCP can rescue both failed primary probes, never replay an ambiguous POST', async (t) => {
  const routes = new StreamsRoutes(async (host) => (host !== gcp ? 3500 : 100));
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
  const routes = new StreamsRoutes(async (host, signal) => {
    signals.add(signal);
    if (signals.size === 1) return host === gcp ? 10 : late.promise;
    if (host === gcp) return Infinity;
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

test('a GCP that fails its probe loses the next race', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1 });
  t.mock.method(Math, 'random', () => 0.5);
  let broken = false;
  const routes = new StreamsRoutes(async (host) => {
    if (host === gcp) return broken ? Infinity : 30;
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
  const routes = new StreamsRoutes(async (base, signal) => {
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
  assert.equal(requests, 3);
  routes.networkChanged(hint(3, { constrained: true }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(requests, 6);
  t.mock.timers.tick(61000);
  await selected(routes);
  assert.equal(requests, 6);
  routes.networkChanged(hint(4));
  routes.reset();
  t.mock.timers.tick(500);
  assert.equal(requests, 6);
});

test('an intermittent route cannot erase a timeout with one quick probe, but a new path starts fresh', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: 100 });
  let broken = true;
  const routes = new StreamsRoutes(async (base) => {
    if (base !== tokyo) return 600;
    return broken ? Infinity : 50;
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
  assert.equal(probes, 3);
  routes.networkChanged(hint(15, { transport: 'wifi', expensive: false }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(probes, 6);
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
  t.mock.method(Math, 'random', () => 0.5);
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
  broken.dispatchEvent(new Event('open'));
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
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 50_000 });
  const { routes, events, open } = await syncTrial(t);
  const socket = open();
  const old = socket.lodyWriteObserver();
  routes.networkChanged(hint(2, { foreground: false }));
  assert.equal(socket.lodyWriteObserver(), undefined);
  // After the 5-minute resume cooldown, returning to foreground re-races.
  t.mock.timers.tick(5 * 60_000);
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

const memoryStore = () => {
  const items = new Map();
  return {
    items,
    getItem: (key) => items.get(key) ?? null,
    setItem: (key, value) => items.set(key, value),
  };
};
class ConnectingSocket extends EventTarget {
  constructor(url) {
    super();
    this.url = url;
    this.readyState = 0;
  }
  close() {
    this.closed = true;
  }
}

test("a cold start waits only for the remembered route's own probe, never for the whole race", async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 50_000 });
  const memory = memoryStore();
  // First launch: nothing remembered, so the grant waits for the race.
  const first = new StreamsRoutes(async (host) => (host === tokyo ? 60 : 300));
  first.memory = memory;
  first.networkChanged(hint(1, { transport: 'wifi' }));
  await first.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(first), tokyo + path);
  first.reset();
  // Next launch on Wi-Fi: the gateway never answers, Tokyo does; startup
  // returns on Tokyo's probe alone, without the 900 ms budget.
  const routes = new StreamsRoutes((host) =>
    host === tokyo ? Promise.resolve(60) : new Promise(() => {}),
  );
  routes.memory = memory;
  routes.networkChanged(hint(1, { transport: 'wifi' }));
  const decision = routes.configure(
    gateway,
    ['tokyo'],
    expiry(),
    new Set(),
    null,
  );
  await routes.waitForStartup(decision);
  assert.equal(await selected(routes), tokyo + path);
  routes.reset();
  // Another transport, an offer without that route, or a day-old entry: none apply.
  for (const [transport, candidates, age] of [
    ['cellular', ['tokyo'], 0],
    ['wifi', ['gcp'], 0],
    ['wifi', ['tokyo'], 24 * 60 * 60_000],
  ]) {
    t.mock.timers.setTime(50_000 + age);
    const other = new StreamsRoutes(() => new Promise(() => {}));
    other.memory = memory;
    other.networkChanged(hint(1, { transport }));
    void other.configure(gateway, candidates, expiry(), new Set(), null);
    assert.equal(await selected(other), gateway + path, transport);
    other.reset();
  }
});

test('a remembered route that does not answer is never used and is forgotten', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 50_000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = ConnectingSocket;
  t.after(() => (globalThis.WebSocket = original));
  const memory = memoryStore();
  const key = `lody.streamsRoute.v1:${gateway}:t:wifi`;
  memory.setItem(key, JSON.stringify({ route: 'tokyo', at: 50_000 }));
  const tokyoDown = Promise.withResolvers();
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? tokyoDown.promise : 100,
  );
  t.after(() => routes.reset());
  routes.memory = memory;
  routes.networkChanged(hint(1, { transport: 'wifi' }));
  const decision = routes.configure(
    gateway,
    ['tokyo'],
    expiry(),
    new Set(),
    null,
  );
  // Requests before startup ends stay on the gateway.
  assert.equal(await selected(routes), gateway + path);
  const startup = routes.waitForStartup(decision);
  await flush();
  t.mock.timers.tick(900);
  await startup;
  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(socket.url, gateway.replace('https:', 'wss:') + '/ds/ws');
  tokyoDown.resolve(Infinity);
  await decision;
  assert.equal(JSON.parse(memory.getItem(key)).route, 'direct');
});

test('a route kept across background that is found down stops sockets still connecting to it', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 50_000 });
  const original = globalThis.WebSocket;
  globalThis.WebSocket = ConnectingSocket;
  t.after(() => (globalThis.WebSocket = original));
  const times = { [gateway]: 300, [tokyo]: 60 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => routes.reset());
  routes.networkChanged(hint(1));
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  routes.networkChanged(hint(2, { foreground: false }));
  times[tokyo] = Infinity;
  t.mock.timers.tick(5 * 60_000);
  routes.networkChanged(hint(3));
  // The reconnect right after resume still uses the kept route.
  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(socket.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  t.mock.timers.tick(400);
  await flush();
  await routes.refresh();
  assert.ok(socket.closed);
  assert.equal(await selected(routes), gateway + path);
});

test('background and foreground on the same network keep the route and re-race after cooldown', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 50_000 });
  const times = { [gateway]: 300, [tokyo]: 60 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => routes.reset());
  routes.networkChanged(hint(1));
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);
  routes.networkChanged(hint(2, { foreground: false }));
  routes.setForeground(false);
  t.mock.timers.tick(5 * 60_000);
  routes.setForeground(true);
  routes.networkChanged(hint(3));
  // Still Tokyo before the background race runs.
  assert.equal(await selected(routes), tokyo + path);
  // The background race keeps the usual margin: a slightly faster gateway does not switch.
  times[gateway] = 55;
  t.mock.timers.tick(400);
  await flush();
  await routes.refresh();
  assert.equal(await selected(routes), tokyo + path);
  // A different transport still starts over from the gateway.
  routes.networkChanged(hint(4, { transport: 'wifi' }));
  assert.equal(await selected(routes), gateway + path);
});

test('default probe uses stateless GET /readyz only, never opens anonymous WebSockets, and rejects captive portal HTML', async (t) => {
  const originalWs = globalThis.WebSocket;
  const originalFetch = globalThis.fetch;
  let wsOpened = 0;
  globalThis.WebSocket = class extends EventTarget {
    constructor() {
      super();
      wsOpened++;
    }
    close() {}
  };
  const fetched = [];
  globalThis.fetch = async (url, init) => {
    fetched.push({ url: String(url), init });
    if (String(url).startsWith(tokyo)) {
      // Simulate a captive portal returning 200 OK HTML instead of "ready".
      return new Response('<html><body>Sign in</body></html>', { status: 200 });
    }
    return new Response('ready\n', { status: 200 });
  };
  t.after(() => {
    globalThis.WebSocket = originalWs;
    globalThis.fetch = originalFetch;
  });

  const routes = new StreamsRoutes();
  t.after(() => routes.reset());
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);

  assert.equal(wsOpened, 0);
  assert.equal(fetched.length, 3);
  assert.deepEqual(
    fetched.map((item) => item.url).sort(),
    [gateway + '/readyz', tokyo + '/readyz', gcp + '/readyz'].sort(),
  );
  for (const item of fetched) {
    assert.equal(item.init.credentials, 'omit');
    assert.equal(item.init.cache, 'no-store');
    assert.equal(item.init.redirect, 'error');
    assert.equal(item.init.headers, undefined);
  }
  // Tokyo returned 200 HTML so it must not be selected.
  const chosen = await selected(routes);
  assert.notEqual(chosen, tokyo + path);
});

test('a route whose /readyz succeeds but business WS handshake fails enters exponential WS backoff without disabling working HTTPS', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  t.mock.method(Math, 'random', () => 0);
  let perfClock = 1_000;
  t.mock.method(performance, 'now', () => perfClock);
  const advance = (ms) => {
    perfClock += ms;
    t.mock.timers.tick(ms);
  };
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close(code) {
      this.closed = code;
    }
  };
  const times = { [gateway]: 400, [tokyo]: 50, [gcp]: 150 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });
  const openWs = () =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });

  routes.networkChanged(hint(1, { transport: 'wifi' }));
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);

  // Business WS to Tokyo fails before open (MITM stripping Upgrade: websocket).
  const tokyoSock1 = openWs();
  assert.equal(tokyoSock1.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  tokyoSock1.dispatchEvent(new Event('error'));
  tokyoSock1.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));

  // WS immediately switches to the second-best route (GCP), not looping on Tokyo,
  // while working HTTPS continues using Tokyo.
  assert.equal(await selected(routes), tokyo + path);
  const gcpSock = openWs();
  assert.equal(gcpSock.url, 'wss://streams-api.loro.dev/ds/ws');

  // If GCP also fails WS before open (e.g. 1002 PROTOCOL_ERROR), WS falls back to direct.
  gcpSock.dispatchEvent(Object.assign(new Event('close'), { code: 1002 }));
  const directSock = openWs();
  assert.equal(directSock.url, gateway.replace('https:', 'wss:') + '/ds/ws');

  // During the 60s WS backoff window, WS does not retry Tokyo or GCP.
  advance(59_000);
  assert.equal(openWs().url, gateway.replace('https:', 'wss:') + '/ds/ws');

  // Once the 1st WS backoff (60s) expires, Tokyo WS is tried again; a 2nd
  // pre-open failure doubles its backoff to 120s.
  advance(1_001);
  const tokyoSock2 = openWs();
  assert.equal(tokyoSock2.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  tokyoSock2.lodySyncSample('connect_timeout');
  // GCP's 1st backoff already expired, so WS immediately falls back to GCP.
  assert.equal(openWs().url, 'wss://streams-api.loro.dev/ds/ws');

  // At +60s, Tokyo is STILL inside its 120s 2nd-level WS backoff (no loop back to Tokyo).
  advance(60_001);
  assert.equal(openWs().url, 'wss://streams-api.loro.dev/ds/ws');

  // At +120s total, Tokyo's 2nd-level WS backoff expires and a successful open clears backoff.
  advance(60_000);
  const tokyoSock3 = openWs();
  assert.equal(tokyoSock3.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  tokyoSock3.dispatchEvent(new Event('open'));

  // A later pre-open failure triggers backoff, which a network switch clears immediately.
  const tokyoSock4 = openWs();
  tokyoSock4.dispatchEvent(new Event('error'));
  assert.equal(openWs().url, 'wss://streams-api.loro.dev/ds/ws');
  routes.networkChanged(hint(2, { transport: 'cellular' }));
  advance(400);
  await flush();
  await routes.refresh();
  assert.equal(openWs().url, 'wss://tokyo-streams.lody.ai/ds/ws');
});

test('when direct and GCP are unreachable, Tokyo WS failure still keeps working Tokyo HTTPS alive', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  t.mock.method(Math, 'random', () => 0);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? 50 : Infinity,
  );
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);

  // Tokyo WS handshake fails before open.
  const ws1 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(ws1.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  ws1.dispatchEvent(new Event('error'));
  ws1.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));

  // Next WS attempt avoids looping on WS-blocked Tokyo.
  const ws2 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.notEqual(ws2.url, 'wss://tokyo-streams.lody.ai/ds/ws');

  // HTTPS fetch() MUST keep using Tokyo and return 200 rather than failing onto 503 direct.
  const res = await request(
    routes,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response('ok', { status: 200 });
    },
    {},
    gateway + path,
  );
  assert.equal(res.status, 200);
});

test('configure renews in place when old grant expired slightly before renewal and candidate set is unchanged', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close(code) {
      this.closed = code;
    }
  };
  let probes = 0;
  const routes = new StreamsRoutes(async (host) => {
    probes++;
    return host === tokyo ? 60 : 400;
  });
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  const firstExpiry = Date.now() + 60_000;
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    firstExpiry,
    new Set(),
    null,
  );
  assert.equal(probes, 3);
  assert.equal(await selected(routes), tokyo + path);

  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  socket.dispatchEvent(new Event('open'));

  // Advance past old state.expires (token renewal arrived slightly late).
  t.mock.timers.tick(65_000);
  // While expired, new requests do not route through proxy.
  assert.equal(await selected(routes), gateway + path);
  assert.equal(socket.closed, undefined);

  // Renewal arrives with identical (direct, offersTokyo, three) and fresh expires + updated shard.
  const renewedExpiry = Date.now() + 3_600_000;
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    renewedExpiry,
    new Set([managedShard]),
    null,
  );
  // Active proxied socket MUST NOT be killed, selection and race schedule are preserved.
  assert.equal(socket.closed, undefined);
  assert.equal(probes, 3);
  assert.equal(await selected(routes), tokyo + path);
  // Updated shard origin is honored in place.
  let routedShard;
  await request(
    routes,
    async (url) => {
      routedShard = url;
      return new Response();
    },
    {},
    managedShard + path,
  );
  assert.equal(routedShard, tokyo + path);

  // Passing an already-expired new grant still resets and closes proxied sockets.
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    Date.now() - 1,
    new Set(),
    null,
  );
  assert.equal(socket.closed, 1000);
});

test('revoking only GCP keeps Tokyo sockets open and closes only GCP sockets with 1000', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  t.mock.method(Math, 'random', () => 0.5);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close(code) {
      this.closed = code;
    }
  };
  const times = { [gateway]: 800, [tokyo]: 60, [gcp]: 400 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });
  const openSocket = () =>
    routes.webSocketFactory(gateway.replace('https:', 'wss:') + '/ds/ws', {
      protocols: ['loro-ds-v1'],
    });

  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    Date.now() + 3 * 3_600_000,
    new Set(),
    null,
  );
  const tokyoSocket = openSocket();
  assert.equal(tokyoSocket.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  tokyoSocket.dispatchEvent(new Event('open'));

  // Switch selection to GCP on routine race (past the 60-min healthy quiet ceiling) and open a GCP socket too.
  times[tokyo] = 500;
  times[gcp] = 50;
  t.mock.timers.tick(60 * 60_000);
  await routes.refresh();
  const gcpSocket = openSocket();
  assert.equal(gcpSocket.url, 'wss://streams-api.loro.dev/ds/ws');

  // Revoke only GCP, keep Tokyo.
  times[tokyo] = 60;
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(gcpSocket.closed, 1000);
  assert.equal(tokyoSocket.closed, undefined);
  assert.equal(await selected(routes), tokyo + path);

  // An SDK connect_timeout racing an intentional close must be ignored (no WS backoff).
  gcpSocket.lodySyncSample('connect_timeout');
  assert.equal(await selected(routes), tokyo + path);

  // After downgrading from 3-route to 2-route mode, a retained open Tokyo socket
  // failing with 1006 must still fall back to direct instead of being dropped.
  tokyoSocket.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  assert.equal(await selected(routes), gateway + path);

  // Re-offering GCP confirms the ignored connect_timeout on the intentionally
  // closed socket did not put GCP into WS backoff.
  times[gcp] = 40;
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), gcp + path);
  assert.equal(openSocket().url, 'wss://streams-api.loro.dev/ds/ws');
});

test('resume skips immediate re-probe within 5 minutes unless a failure occurred', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  let probes = 0;
  const routes = new StreamsRoutes(async (host) => {
    probes++;
    return host === tokyo ? 60 : 400;
  });
  t.after(() => routes.reset());

  routes.networkChanged(hint(1, { transport: 'wifi' }));
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(probes, 3);
  assert.equal(await selected(routes), tokyo + path);

  // Frequent background/foreground switches within 5 min trigger zero probes.
  for (let i = 0; i < 4; i++) {
    t.mock.timers.tick(60_000);
    routes.networkChanged(
      hint(2 + i * 2, { transport: 'wifi', foreground: false }),
    );
    t.mock.timers.tick(1_000);
    routes.networkChanged(
      hint(3 + i * 2, { transport: 'wifi', foreground: true }),
    );
    t.mock.timers.tick(500);
    await flush();
  }
  assert.equal(probes, 3);
  assert.equal(await selected(routes), tokyo + path);

  // Once 5 minutes have elapsed since the last successful race, resume re-probes.
  t.mock.timers.tick(60_000);
  routes.networkChanged(hint(10, { transport: 'wifi', foreground: false }));
  routes.networkChanged(hint(11, { transport: 'wifi', foreground: true }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(probes, 6);

  // Within 5 minutes, if a failure occurred, resume DOES re-probe immediately.
  await request(
    routes,
    async (url) => {
      if (String(url).startsWith(tokyo))
        return new Response(null, { status: 503 });
      return new Response();
    },
    {},
    gateway + path,
  );
  routes.networkChanged(hint(12, { transport: 'wifi', foreground: false }));
  t.mock.timers.tick(10_000);
  routes.networkChanged(hint(13, { transport: 'wifi', foreground: true }));
  t.mock.timers.tick(400);
  await flush();
  assert.equal(probes, 9);
});

test('parseRetryAfter parses integer seconds and HTTP-dates and clamps to 1s..300s', () => {
  const now = Date.UTC(2026, 11, 27, 0, 0, 0);
  assert.equal(parseRetryAfter(null, now), undefined);
  assert.equal(parseRetryAfter('', now), undefined);
  assert.equal(parseRetryAfter('invalid', now), undefined);
  assert.equal(parseRetryAfter('0', now), 1_000);
  assert.equal(parseRetryAfter('45', now), 45_000);
  assert.equal(parseRetryAfter('999', now), 300_000);
  assert.equal(
    parseRetryAfter(new Date(now + 120_000).toUTCString(), now),
    120_000,
  );
  assert.equal(
    parseRetryAfter(new Date(now - 5_000).toUTCString(), now),
    1_000,
  );
  assert.equal(
    parseRetryAfter(new Date(now + 900_000).toUTCString(), now),
    300_000,
  );
});

test('429 and 503 Retry-After in probe() and fetch() suppress both routing and active probing during cooldown', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 0.5);
  const originalFetch = globalThis.fetch;
  const probeCalls = [];
  let tokyoProbeStatus = 429;
  let tokyoRetryAfter = '90';
  globalThis.fetch = async (url) => {
    const href = String(url);
    probeCalls.push(href);
    if (href === tokyo + '/readyz' && tokyoProbeStatus !== 200) {
      return new Response('rate limited', {
        status: tokyoProbeStatus,
        headers: { 'Retry-After': tokyoRetryAfter },
      });
    }
    return new Response('ready', { status: 200 });
  };
  t.after(() => {
    globalThis.fetch = originalFetch;
  });

  const routes = new StreamsRoutes();
  t.after(() => routes.reset());
  // 1) probe() receives 429 + Retry-After: 90s (with 0.5 random -> 99s cooldown).
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.notEqual(await selected(routes), tokyo + path);
  probeCalls.length = 0;

  // Trigger a refresh before 99s expires: Tokyo MUST NOT be probed.
  tokyoProbeStatus = 200;
  t.mock.timers.tick(60_000);
  routes.setForeground(false);
  // Simulate failure on current route to force an earlier retry while Tokyo is cooled down.
  routes.setForeground(true);
  await request(
    routes,
    async () => new Response(null, { status: 503 }),
    { method: 'POST', body: 'x' },
    gateway + path,
  );
  t.mock.timers.tick(30_000);
  await routes.refresh();
  assert.ok(!probeCalls.includes(tokyo + '/readyz'));

  // 2) fetch() receives 429 + Retry-After (HTTP-date, +120s -> with 0.5 random -> 132s).
  const probedHosts = [];
  const routes2 = new StreamsRoutes(async (host) => {
    probedHosts.push(host);
    return host === tokyo ? 40 : 400;
  });
  t.after(() => routes2.reset());
  await routes2.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(routes2), tokyo + path);
  probedHosts.length = 0;

  const retryDate = new Date(Date.now() + 120_000).toUTCString();
  const res = await request(
    routes2,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response(null, {
        status: 429,
        headers: { 'Retry-After': retryDate },
      });
    },
    {},
    gateway + path,
  );
  assert.equal(res.status, 429);
  // Traffic immediately switches off Tokyo; probing Tokyo is suppressed during cooldown.
  assert.equal(await selected(routes2), gateway + path);
  t.mock.timers.tick(61_000);
  await routes2.refresh();
  assert.deepEqual(probedHosts, []);
  assert.equal(await selected(routes2), gateway + path);

  // After cooldown expires (132s total), Tokyo is probed and eligible again.
  t.mock.timers.tick(72_000);
  await routes2.refresh();
  assert.ok(probedHosts.includes(tokyo));
  assert.equal(await selected(routes2), tokyo + path);

  // 3) fetch() receives 503 + Retry-After: 90s on a safe GET: retries once on fallback
  //    AND suppresses probing Tokyo during the 99s cooldown.
  probedHosts.length = 0;
  const fetchTargets = [];
  await request(
    routes2,
    async (url) => {
      fetchTargets.push(url);
      if (url === tokyo + path) {
        return new Response(null, {
          status: 503,
          headers: { 'Retry-After': '90' },
        });
      }
      return new Response();
    },
    {},
    gateway + path,
  );
  assert.deepEqual(fetchTargets, [tokyo + path, gateway + path]);
  t.mock.timers.tick(61_000);
  await routes2.refresh();
  assert.deepEqual(probedHosts, []);
  t.mock.timers.tick(40_000);
  await routes2.refresh();
  assert.ok(probedHosts.includes(tokyo));
});

test('routine interval applies ±25% jitter and healthy steady-state routes defer routine re-probing', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  let perfClock = 1_000;
  t.mock.method(performance, 'now', () => perfClock);
  const advance = (ms) => {
    perfClock += ms;
    t.mock.timers.tick(ms);
  };
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  t.after(() => {
    globalThis.WebSocket = originalWs;
  });

  // Verify ±25% jitter bounds: random()=0 -> 7.5 min (450s), random()=1 -> 12.5 min (750s).
  let rand = 0;
  t.mock.method(Math, 'random', () => rand);
  let probes = 0;
  const routes = new StreamsRoutes(async (host) => {
    probes++;
    return host === tokyo ? 60 : 400;
  });
  t.after(() => routes.reset());
  const longExpiry = Date.now() + 3 * 3_600_000;
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    longExpiry,
    new Set(),
    null,
  );
  assert.equal(probes, 3);
  advance(449_000);
  await routes.refresh();
  assert.equal(probes, 3);
  advance(1_001);
  await routes.refresh();
  assert.equal(probes, 6);

  // Next cycle with random=1 -> 750s; open a healthy WS and confirm routine probes are deferred.
  rand = 1;
  advance(750_001);
  await routes.refresh();
  assert.equal(probes, 9);

  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  socket.dispatchEvent(new Event('open'));
  // Healthy open socket defers routine probes past 12.5 min and 25 min.
  advance(13 * 60_000);
  await routes.refresh();
  assert.equal(probes, 9);
  advance(13 * 60_000);
  await routes.refresh();
  assert.equal(probes, 9);

  // After the 60-minute quiet ceiling, one periodic check runs.
  advance(40 * 60_000);
  await routes.refresh();
  assert.equal(probes, 12);

  // Closing the socket leaves no open WS, but a recent fast HTTP write ACK still defers routine probes.
  socket.dispatchEvent(Object.assign(new Event('close'), { code: 1000 }));
  await request(
    routes,
    async () => {
      perfClock += 120;
      return new Response(null, {
        status: 204,
        headers: { 'Stream-Next-Offset': '1' },
      });
    },
    { method: 'POST' },
    gateway + path,
  );
  advance(13 * 60_000);
  await routes.refresh();
  assert.equal(probes, 12);
});

test('two-route mode observes direct WS failure and direct 503 Retry-After and switches to Tokyo', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  t.mock.method(Math, 'random', () => 0);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  const probed = [];
  const routes = new StreamsRoutes(async (host) => {
    probed.push(host);
    return host === gateway ? 50 : 200;
  });
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(routes), gateway + path);
  probed.length = 0;

  // Direct business WS fails before open: next WS switches to Tokyo immediately.
  const ws1 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(ws1.url, gateway.replace('https:', 'wss:') + '/ds/ws');
  ws1.dispatchEvent(new Event('error'));
  ws1.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));

  const ws2 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(ws2.url, 'wss://tokyo-streams.lody.ai/ds/ws');

  // Direct HTTP fetch receives 503 Retry-After: 90s -> switches HTTP to Tokyo
  // and suppresses probing direct during its cooldown.
  const res = await request(
    routes,
    async (url) => {
      assert.equal(url, gateway + path);
      return new Response(null, {
        status: 503,
        headers: { 'Retry-After': '90' },
      });
    },
    {},
    gateway + path,
  );
  assert.equal(res.status, 503);
  assert.equal(await selected(routes), tokyo + path);
  t.mock.timers.tick(61_000);
  await routes.refresh();
  assert.ok(!probed.includes(gateway));
});

test('when all routes enter Retry-After cooldown, refresh recovers at the earliest unblock time instead of waiting ~10 minutes', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 0);
  const probed = [];
  let throttled = true;
  const routes = new StreamsRoutes(async (host) => {
    probed.push(host);
    if (!throttled) return host === tokyo ? 40 : 400;
    if (host === tokyo) return { ms: Infinity, retryAfterMs: 30_000 };
    return { ms: Infinity, retryAfterMs: 300_000 };
  });
  t.after(() => routes.reset());

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(probed.length, 3);
  probed.length = 0;

  // Before 30s, nothing is probed.
  throttled = false;
  t.mock.timers.tick(29_000);
  await routes.refresh();
  assert.deepEqual(probed, []);

  // Right after Tokyo's 30s cooldown expires, Tokyo is probed and selected
  // while direct and GCP remain suppressed under their 300s cooldowns.
  t.mock.timers.tick(1_001);
  await routes.refresh();
  assert.deepEqual(probed, [tokyo]);
  assert.equal(await selected(routes), tokyo + path);
});

test('retained sockets across offer upgrades and downgrades still observe ACK timeouts and disconnects', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close(code) {
      this.closed = code;
    }
  };
  const times = { [gateway]: 400, [tokyo]: 60, [gcp]: 150 };
  const routes = new StreamsRoutes(async (host) => times[host]);
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  // Start in 2-route mode (['tokyo']) and open a Tokyo socket.
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  const tokyoSocket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  tokyoSocket.dispatchEvent(new Event('open'));
  assert.equal(typeof tokyoSocket.lodyWriteObserver, 'function');

  // Upgrade offer to ['tokyo', 'gcp']: Tokyo socket is retained and its ACK timeout switches to GCP.
  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(tokyoSocket.closed, undefined);
  assert.equal(await selected(routes), tokyo + path);
  const finishUpgradeWrite = tokyoSocket.lodyWriteObserver();
  assert.equal(finishUpgradeWrite('ack_timeout'), true);
  assert.equal(await selected(routes), gcp + path);

  // Now open a fresh Tokyo socket in 3-route mode, start a write, then downgrade to ['tokyo'].
  await routes.pathChanged();
  assert.equal(await selected(routes), tokyo + path);
  const retained2 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  retained2.dispatchEvent(new Event('open'));
  const inFlightBeforeDowngrade = retained2.lodyWriteObserver();
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(retained2.closed, undefined);
  assert.equal(await selected(routes), tokyo + path);
  assert.equal(inFlightBeforeDowngrade('ack_timeout'), true);
  assert.equal(await selected(routes), gateway + path);
});

test('safe GET retry responses with 429 or 503 Retry-After also record cooldown without extra retries', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 0);
  const probed = [];
  const routes = new StreamsRoutes(async (host) => {
    probed.push(host);
    if (host === tokyo) return 50;
    if (host === gcp) return 150;
    return 400;
  });
  t.after(() => routes.reset());

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);
  probed.length = 0;

  // Tokyo returns 503 -> safe GET retries once on GCP -> GCP returns 429 Retry-After: 90.
  const calls = [];
  const res = await request(
    routes,
    async (url) => {
      calls.push(url);
      if (url === tokyo + path) return new Response(null, { status: 503 });
      return new Response(null, {
        status: 429,
        headers: { 'Retry-After': '90' },
      });
    },
    {},
    gateway + path,
  );
  assert.equal(res.status, 429);
  // Retried at most once (Tokyo -> GCP, never a 3rd request).
  assert.deepEqual(calls, [tokyo + path, gcp + path]);
  // GCP is cooled down and selection moved to direct; refresh skips probing GCP during cooldown.
  assert.equal(await selected(routes), gateway + path);
  t.mock.timers.tick(61_000);
  await routes.refresh();
  assert.ok(!probed.includes(gcp));
  assert.ok(probed.includes(tokyo));
});

test('healthy steady-state deferral never overshoots the 60-minute quiet ceiling', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 100_000 });
  t.mock.method(Math, 'random', () => 1);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  let probes = 0;
  const routes = new StreamsRoutes(async (host) => {
    probes++;
    return host === tokyo ? 60 : 400;
  });
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  const longExpiry = Date.now() + 3 * 3_600_000;
  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    longExpiry,
    new Set(),
    null,
  );
  assert.equal(probes, 3);
  const ws = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  ws.dispatchEvent(new Event('open'));

  // With random() = 1, routineWait() is 12.5 min (750s). Advance in 12.5-min
  // steps up to 50 min (4 * 750s = 3000s): each step defers without probing.
  for (let i = 0; i < 4; i++) {
    t.mock.timers.tick(750_000);
    await routes.refresh();
    assert.equal(probes, 3);
  }
  // At 50 min, the next deferral must be clamped to 60 min (remaining 10 min,
  // NOT 12.5 min = 62.5 min).
  t.mock.timers.tick(599_000);
  await routes.refresh();
  assert.equal(probes, 3);
  t.mock.timers.tick(1_000);
  await routes.refresh();
  assert.equal(probes, 6);
});

test('direct failure without a known-healthy alternate still shortens state.next to recover Tokyo within 60s', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 1);
  let tokyoUp = false;
  const probed = [];
  const routes = new StreamsRoutes(async (host) => {
    probed.push(host);
    if (host === gateway) return 50;
    return tokyoUp ? 60 : Infinity;
  });
  t.after(() => routes.reset());

  // Startup: direct succeeds, Tokyo is temporarily unreachable.
  await routes.configure(gateway, ['tokyo'], expiry(), new Set(), null);
  assert.equal(await selected(routes), gateway + path);
  probed.length = 0;

  // Tokyo recovers while direct starts returning 503 Retry-After: 90.
  tokyoUp = true;
  const res = await request(
    routes,
    async (url) => {
      assert.equal(url, gateway + path);
      return new Response(null, {
        status: 503,
        headers: { 'Retry-After': '90' },
      });
    },
    {},
    gateway + path,
  );
  assert.equal(res.status, 503);
  assert.equal(await selected(routes), gateway + path);

  // Within 60s (instead of waiting 7.5..12.5 min), refresh probes recovered Tokyo
  // (while skipping cooled-down direct) and immediately switches to Tokyo.
  t.mock.timers.tick(60_001);
  await routes.refresh();
  assert.deepEqual(probed, [tokyo]);
  assert.equal(await selected(routes), tokyo + path);
});

test('post-open WS 1006 or heartbeat_timeout preserves the only reachable HTTPS route when no healthy alternate exists', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 0.5);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? 50 : Infinity,
  );
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);

  // Open a Tokyo WS, then drop it with 1006: direct and GCP are known unreachable,
  // so HTTP fetch() must stay on Tokyo and keep returning 200.
  const ws1 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  assert.equal(ws1.url, 'wss://tokyo-streams.lody.ai/ds/ws');
  ws1.dispatchEvent(new Event('open'));
  ws1.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));

  const res1 = await request(
    routes,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response('ok', { status: 200 });
    },
    {},
    gateway + path,
  );
  assert.equal(res1.status, 200);

  // Same for post-open heartbeat_timeout (4202): keep working Tokyo HTTPS alive.
  const ws2 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  ws2.dispatchEvent(new Event('open'));
  ws2.dispatchEvent(Object.assign(new Event('close'), { code: 4202 }));
  const res2 = await request(
    routes,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response('ok', { status: 200 });
    },
    {},
    gateway + path,
  );
  assert.equal(res2.status, 200);
});

test('when Tokyo is the only reachable route, write ack_timeout still retires the faulty socket while preserving Tokyo HTTPS', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  const routes = new StreamsRoutes(async (host) =>
    host === tokyo ? 50 : Infinity,
  );
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);

  const ws = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  ws.dispatchEvent(new Event('open'));
  const finishWrite = ws.lodyWriteObserver();
  // Retire the broken socket even though HTTP stays on Tokyo (no healthy alternate).
  assert.equal(finishWrite('ack_timeout'), true);
  assert.equal(await selected(routes), tokyo + path);
});

test('when Tokyo is the only reachable route, WS 1006 during an in-flight probe or after score expiry preserves Tokyo HTTPS without aborting the probe', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  t.mock.method(Math, 'random', () => 0.5);
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  let probeRound = 0;
  let inFlightGate;
  let inFlightSignal;
  const routes = new StreamsRoutes(async (host, signal) => {
    if (probeRound === 1) {
      inFlightSignal = signal;
      await inFlightGate.promise;
    }
    return host === tokyo ? 50 : Infinity;
  });
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(
    gateway,
    ['tokyo', 'gcp'],
    Date.now() + 3 * 3_600_000,
    new Set(),
    null,
  );
  assert.equal(await selected(routes), tokyo + path);

  // 1) In-flight probe (state.pending) during WS 1006: do not abort probe or leave Tokyo.
  const ws1 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  ws1.dispatchEvent(new Event('open'));
  probeRound = 1;
  inFlightGate = Promise.withResolvers();
  // Advance past the 60-min quiet ceiling so refresh() launches a real in-flight probe.
  t.mock.timers.tick(60 * 60_000);
  const pending = routes.refresh();
  assert.ok(pending);
  ws1.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  assert.equal(inFlightSignal.aborted, false);
  const resDuringPending = await request(
    routes,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response('ok', { status: 200 });
    },
    {},
    gateway + path,
  );
  assert.equal(resDuringPending.status, 200);
  inFlightGate.resolve();
  await pending;
  assert.equal(await selected(routes), tokyo + path);

  // 2) Expired scores (now >= state.next, !fresh) during WS 1006: preserve Tokyo HTTPS and trigger refresh.
  probeRound = 2;
  const ws2 = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  ws2.dispatchEvent(new Event('open'));
  // Advance past routine interval (10 min) so scores are no longer fresh.
  t.mock.timers.tick(10 * 60_000 + 1);
  ws2.dispatchEvent(Object.assign(new Event('close'), { code: 1006 }));
  const resAfterExpiry = await request(
    routes,
    async (url) => {
      assert.equal(url, tokyo + path);
      return new Response('ok', { status: 200 });
    },
    {},
    gateway + path,
  );
  assert.equal(resAfterExpiry.status, 200);
  await flush();
  assert.equal(await selected(routes), tokyo + path);
});

test('retained socket still registers write observers and retires on ack_timeout after routes.online()', async (t) => {
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: 1_000_000 });
  const originalWs = globalThis.WebSocket;
  globalThis.WebSocket = class extends EventTarget {
    constructor(url) {
      super();
      this.url = url;
    }
    close() {}
  };
  const routes = new StreamsRoutes(async (host) => (host === tokyo ? 50 : 400));
  t.after(() => {
    routes.reset();
    globalThis.WebSocket = originalWs;
  });

  await routes.configure(gateway, ['tokyo', 'gcp'], expiry(), new Set(), null);
  assert.equal(await selected(routes), tokyo + path);

  const socket = routes.webSocketFactory(
    gateway.replace('https:', 'wss:') + '/ds/ws',
    { protocols: ['loro-ds-v1'] },
  );
  socket.dispatchEvent(new Event('open'));
  const preOnlineWrite = socket.lodyWriteObserver();
  assert.equal(typeof preOnlineWrite, 'function');

  // Browser online event invalidates pathId while keeping the open socket alive.
  routes.online();
  t.mock.timers.tick(400);
  await flush();
  await routes.refresh();
  assert.equal(await selected(routes), tokyo + path);

  // Late timeout from a write started BEFORE online() must not poison the new
  // path or retire the socket.
  assert.equal(preOnlineWrite('ack_timeout'), false);
  assert.equal(await selected(routes), tokyo + path);

  // A new write started AFTER online() on the retained socket must obtain an
  // active observer and return true on ack_timeout so the SDK retires it.
  const postOnlineWrite = socket.lodyWriteObserver();
  assert.equal(typeof postOnlineWrite, 'function');
  assert.equal(postOnlineWrite('ack_timeout'), true);
  assert.equal(await selected(routes), gateway + path);
});
