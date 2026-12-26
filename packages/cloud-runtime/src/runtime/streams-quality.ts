export type Route = 'direct' | 'tokyo' | 'gcp';
export type SyncSignal =
  | 'ack'
  | 'http_ack'
  | 'ack_timeout'
  | 'http_timeout'
  | 'connect_timeout'
  | 'heartbeat_timeout'
  | 'disconnect';

type Observation = { at: number; signal: SyncSignal; ms: number };

// One instance per network generation. ACKs are evidence about writes on a
// specific connection, not end-to-end replication or the other peer's state.
export class StreamsQuality {
  private samples: Record<Route, Observation[]> = {
    direct: [],
    tokyo: [],
    gcp: [],
  };
  private lastReview = -Infinity;

  observe(route: Route, signal: SyncSignal, ms = 0, at = performance.now()) {
    if (!Number.isFinite(ms) || ms < 0) return false;
    const samples = this.samples[route];
    samples.push({ at, signal, ms });
    if (samples.length > 32) samples.shift();
    // Don't launch a probe per write on a congested link.
    if (
      (signal !== 'ack' && signal !== 'http_ack') ||
      ms < 1500 ||
      at - this.lastReview < 30_000 ||
      !this.slow(route, signal, at)
    )
      return false;
    this.lastReview = at;
    return true;
  }

  private slow(route: Route, kind: 'ack' | 'http_ack', now: number) {
    const writes = this.samples[route]
      .filter((x) => x.signal === kind && now - x.at < 120_000)
      .slice(-3);
    return writes.filter((x) => x.ms >= 1500).length >= 2;
  }

  // Penalties expire independently of probe success. A fast /readyz cannot
  // erase a missing write receipt or an abnormal disconnect.
  penalty(route: Route, now = performance.now()) {
    const failures = this.samples[route].filter(
      (x) =>
        x.signal !== 'ack' && x.signal !== 'http_ack' && now - x.at < 120_000,
    );
    const slow =
      this.slow(route, 'ack', now) || this.slow(route, 'http_ack', now);
    return Math.min(2, failures.length) * 2000 + (slow ? 1500 : 0);
  }

  // True when the route has at least one recent, fast write confirmation and
  // no active failure or slow-ACK penalty.
  healthy(route: Route, windowMs: number, now = performance.now()) {
    if (this.penalty(route, now) > 0) return false;
    return this.samples[route].some(
      (x) =>
        (x.signal === 'ack' || x.signal === 'http_ack') &&
        x.ms < 1500 &&
        now - x.at < windowMs,
    );
  }
}

export type RouteSignal =
  | SyncSignal
  | 'selected'
  | 'fallback'
  | 'http_probe'
  | 'ws_probe'
  | 'http_probe_failed'
  | 'ws_probe_failed';

type Pending = {
  route: Route;
  network: string;
  signal: RouteSignal;
  sum: number;
  count: number;
  max: number;
};

// Send the first write promptly for support, then aggregate high-frequency
// receipts. Only fixed labels and bounded integers cross the native bridge.
export class StreamsSyncLog {
  private groups = new Map<string, Pending>();
  private timer?: ReturnType<typeof setTimeout>;
  private emit: (route: Route, code: string) => void;
  constructor(emit: (route: Route, code: string) => void) {
    this.emit = emit;
  }

  private write(item: Pending) {
    if (!item.count) return;
    const mean = Math.round(item.sum / item.count);
    try {
      this.emit(
        item.route,
        [item.network, item.signal, item.count, mean, item.max].join(':'),
      );
    } catch {
      /* Reporting never owns sync progress. */
    }
  }

  add(route: Route, network: string, signal: RouteSignal, ms: number) {
    const point = { route, network, signal, count: 1, sum: ms, max: ms };
    if (signal !== 'ack' && signal !== 'http_ack') {
      this.write(point);
      return;
    }
    const key = [route, network, signal].join(':');
    const group = this.groups.get(key);
    if (group) {
      group.sum += ms;
      group.max = Math.max(group.max, ms);
      group.count++;
      if (group.count >= 10000) this.flush();
      return;
    }
    this.write(point);
    this.groups.set(key, { ...point, sum: 0, count: 0, max: 0 });
    this.timer ??= setTimeout(() => this.flush(), 30000);
  }

  flush() {
    clearTimeout(this.timer);
    this.timer = undefined;
    for (const group of this.groups.values()) this.write(group);
    this.groups.clear();
  }
}
