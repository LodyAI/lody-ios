import {
  StreamsQuality,
  type Route,
  type SyncSignal,
  type RouteSignal,
} from './streams-quality.ts';
import type { StreamsClientWebSocketOptions } from '@loro-dev/streams-client';

declare const LODY_MOBILE_STORAGE_SUFFIX: string;
declare const LODY_MOBILE_STREAMS_WS: boolean;
type LocalTrial = { gateway: string };
declare const LODY_MOBILE_STREAMS_TRIAL: LocalTrial | null;
const localTrial =
  typeof LODY_MOBILE_STREAMS_TRIAL === 'undefined'
    ? null
    : LODY_MOBILE_STREAMS_TRIAL;
type Factory = NonNullable<StreamsClientWebSocketOptions['webSocketFactory']>;
const tokyo = 'https://tokyo-streams.lody.ai';
const gcp = 'https://streams-api.loro.dev';
// Only map an already supplied, trusted Streams origin to its primary gateway.
export function managedGatewayFor(origin: string): string | undefined {
  if (
    !/^https:\/\/(?:api|api-[ab]|control-[abc]|write-[abcd]|presence(?:-(?:0[1-9]|[12][0-9]|3[0-2]))?)\.streams-api-x\.loro\.dev$/u.test(
      origin,
    )
  )
    return;
  const url = new URL(origin);
  url.hostname = url.hostname.replace(/^[^.]+/u, 'api');
  return url.origin;
}
// Routine re-race. Network, foreground and online changes still race at once.
const interval = 10 * 60_000;
// After a transport failure falls back, measure again sooner.
const retry = 60_000;
type SyncSocket = WebSocket & {
  // Optional observer called by the pinned streams-client patch. No payload or request identity crosses the hook.
  lodySyncSample?: (signal: 'heartbeat_timeout' | 'connect_timeout') => void;
  lodyWriteObserver?: () =>
    ((signal: 'ack' | 'ack_timeout') => boolean) | undefined;
};
type Scores = Record<Route, number>;
const faster = (candidate: number, current: number) =>
  candidate + 50 < current * 0.8;

// Every offered route competes equally. The fastest wins a cold race; after
// that it must be clearly faster than the current route (hysteresis). Ties
// prefer the gateway, then Tokyo.
const routeOrder: readonly Route[] = ['direct', 'tokyo', 'gcp'];
function choose(current: Route | undefined, scores: Scores): Route {
  let best: Route = 'direct';
  for (const route of routeOrder)
    if (scores[route] < scores[best]) best = route;
  if (!Number.isFinite(scores[best])) return 'direct';
  if (!current || current === best) return best;
  return faster(scores[best], scores[current]) ? best : current;
}

// No bearer, stream id or user data. /readyz must reach the upstream gateway.
async function probe(
  base: string,
  ws: boolean,
  cancel: AbortSignal,
): Promise<number> {
  const controller = new AbortController();
  const abort = () => controller.abort();
  cancel.addEventListener('abort', abort, { once: true });
  let socket: WebSocket | undefined;
  const start = performance.now();
  const timer = setTimeout(() => controller.abort(), 3500);
  try {
    const { signal } = controller;
    if (
      ws &&
      typeof LODY_MOBILE_STREAMS_WS !== 'undefined' &&
      !LODY_MOBILE_STREAMS_WS
    )
      return 0;
    if (ws) {
      await new Promise<void>((resolve, reject) => {
        socket = new WebSocket(base.replace('https:', 'wss:') + '/ds/ws', [
          'loro-ds-v1.1',
          'loro-ds-v1',
        ]);
        socket.onopen = () => {
          if (
            socket &&
            ['loro-ds-v1.1', 'loro-ds-v1'].includes(socket.protocol)
          )
            resolve();
          else reject();
        };
        socket.onerror = socket.onclose = () => reject();
        signal.onabort = () => reject();
      });
    } else {
      const result = await fetch(base + '/readyz', {
        signal,
        credentials: 'omit',
        cache: 'no-store',
        redirect: 'error',
      });
      if (result.status !== 200 || (await result.text()).trim() !== 'ready')
        return Infinity;
    }
    return performance.now() - start;
  } catch {
    return Infinity;
  } finally {
    cancel.removeEventListener('abort', abort);
    clearTimeout(timer);
    socket?.close();
  }
}

type NetworkHint = {
  revision: number;
  foreground: boolean;
  available: boolean;
  constrained: boolean;
  expensive: boolean;
  transport: string;
};

type Sample = { at: number; scores: Scores };

// The last race result per gateway, offer and transport, so a cold start can
// use it at once and race in the background. Local only, never uploaded.
type RouteMemory = Pick<Storage, 'getItem' | 'setItem'>;
const rememberedFor = 24 * 60 * 60_000;

// A timeout is evidence even when the next probe is fast. Compare the same
// operation across paths, never an authenticated request against a handshake.
function rank(samples: Sample[], route: Route) {
  const values = samples.map((x) => x.scores[route]);
  const latest = values[values.length - 1];
  if (!Number.isFinite(latest)) return Infinity;
  const ok = values.filter(Number.isFinite);
  const failures = values.length - ok.length;
  let variation = 0;
  for (let i = 1; i < ok.length; i++) variation += Math.abs(ok[i] - ok[i - 1]);
  ok.sort((a, b) => a - b);
  const middle = Math.floor(ok.length / 2);
  const median = (ok[middle] + ok[Math.floor((ok.length - 1) / 2)]) / 2;
  return (
    (latest + median) / 2 +
    (0.25 * variation) / Math.max(1, ok.length - 1) +
    (3500 * failures) / values.length
  );
}

type Selection = {
  scope: symbol;
  samples: Sample[];
  quality: StreamsQuality;
  direct: string;
  origins: Set<string>;
  expires: number;
  selected: Route;
  // Grant offers. `three` also races GCP and scores write ACKs.
  tokyo: boolean;
  three: boolean;
  next: number;
  scores?: Partial<Scores>;
  cancel?: AbortController;
  pending?: Promise<void>;
  startup?: Promise<void>;
  // The route remembered for this network. The startup waits only for its own
  // probe; it is used once that probe passes, never before.
  warm?: Route;
  verify?: Promise<number>;
};

// Keep the logical gateway unchanged for storage, socket pooling and grant renewal.
export class StreamsRoutes {
  private state?: Selection;
  private active = true;
  private network?: NetworkHint;
  private settleTimer?: ReturnType<typeof setTimeout>;
  private reportedHttp = false;
  private readonly proxiedSockets = new Set<WebSocket>();
  private measure: typeof probe;
  memory?: RouteMemory;
  // Local-trial timing of the first socket after a fresh selection.
  private startupAt?: number;
  report: (route: string) => void;
  diagnostic: (
    route: Route,
    network: string,
    signal: RouteSignal,
    ms: number,
  ) => void = () => {};
  constructor(measure = probe, report: (route: string) => void = () => {}) {
    this.measure = measure;
    this.report = report;
  }

  flushDiagnostics = () => {};

  reset() {
    this.flushDiagnostics();
    this.state?.cancel?.abort();
    this.state = undefined;
    clearTimeout(this.settleTimer);
    this.settleTimer = undefined;
    this.reportedHttp = false;
    // Never renew credentials on a socket after the offer is withdrawn.
    for (const socket of this.proxiedSockets) socket.close(1000);
    this.proxiedSockets.clear();
  }

  private memoryKey(state: Pick<Selection, 'direct' | 'tokyo' | 'three'>) {
    const offer = (state.tokyo ? 't' : '') + (state.three ? 'g' : '');
    const transport = this.network?.transport ?? 'unknown';
    return `lody.streamsRoute.v1:${state.direct}:${offer}:${transport}`;
  }

  private recall(
    state: Pick<Selection, 'direct' | 'tokyo' | 'three'>,
  ): Route | undefined {
    try {
      const raw = this.memory?.getItem(this.memoryKey(state));
      if (!raw) return;
      const { route, at } = JSON.parse(raw) as {
        route?: unknown;
        at?: unknown;
      };
      const age = Date.now() - Number(at);
      if (!(age >= 0 && age < rememberedFor)) return;
      if (route === 'direct') return route;
      if (route === 'tokyo' && state.tokyo) return route;
      if (route === 'gcp' && state.three) return route;
    } catch {
      // A broken or unavailable store only costs the startup wait.
    }
  }

  private remember() {
    const state = this.state;
    if (!state || !this.memory) return;
    try {
      this.memory.setItem(
        this.memoryKey(state),
        JSON.stringify({ route: state.selected, at: Date.now() }),
      );
    } catch {
      // Optional cache.
    }
  }

  configure(
    gateway: string,
    candidates: readonly string[] | undefined,
    expires: number,
    shardOrigins: ReadonlySet<string> = new Set(),
    trial: LocalTrial | null = localTrial,
  ) {
    if (trial) {
      // A local opt-in survives grant renewal. The grant still has its own expiry.
      if (gateway.replace(/\/$/u, '') !== trial.gateway) {
        this.reset();
        return;
      }
      candidates = ['tokyo', 'gcp'];
    }
    if (
      !Array.isArray(candidates) ||
      !(candidates.includes('tokyo') || candidates.includes('gcp')) ||
      !/^https:\/\/[a-z0-9.-]+\.loro\.dev\/?$/u.test(gateway)
    ) {
      this.reset();
      return;
    }
    let direct: string;
    try {
      direct = new URL(gateway).origin;
    } catch {
      this.reset();
      return;
    }
    const offersTokyo = candidates.includes('tokyo');
    // GCP serves only the managed gateway's deployment.
    const three =
      candidates.includes('gcp') && direct === managedGatewayFor(direct);
    if (!offersTokyo && !three) {
      this.reset();
      return;
    }
    if (
      this.state &&
      (this.state.direct !== direct ||
        this.state.tokyo !== offersTokyo ||
        this.state.three !== three ||
        this.state.expires <= Date.now() ||
        expires <= Date.now())
    )
      this.reset();
    if (expires <= Date.now()) return;
    if (!this.state) {
      const warm = this.recall({ direct, tokyo: offersTokyo, three });
      this.state = {
        direct,
        expires,
        scope: Symbol(),
        origins: new Set(),
        samples: [],
        quality: new StreamsQuality(),
        selected: 'direct',
        tokyo: offersTokyo,
        three,
        next: 0,
        warm,
      };
      this.startupAt = performance.now();
    }
    this.state.origins = new Set(
      [direct, ...shardOrigins].filter((origin) =>
        /^https:\/\/[a-z0-9.-]+\.loro\.dev$/u.test(origin),
      ),
    );
    this.state.expires = expires;
    return this.refresh();
  }

  // While direct is still connecting its elapsed time is a lower bound. Let
  // the first pooled socket benefit from a fast, fully verified alternative.
  async waitForStartup(decision: Promise<void>) {
    const state = this.state;
    if (!state || state.next || state.pending !== decision) return;
    const budget = 900;
    const waitStart = performance.now();
    // A remembered route only needs its own probe; the race goes on behind it.
    if (state.warm) {
      const { warm, verify } = state;
      let timer: ReturnType<typeof setTimeout> | undefined;
      const ok =
        warm !== 'direct' &&
        verify !== undefined &&
        (await Promise.race([
          verify.then(Number.isFinite),
          new Promise<boolean>((resolve) => {
            timer = setTimeout(() => resolve(false), budget);
          }),
        ]));
      clearTimeout(timer);
      if (
        ok &&
        state === this.state &&
        Date.now() < state.expires &&
        !state.next
      )
        state.selected = warm;
      if (localTrial)
        this.report(
          `startup_wait_${Math.round(performance.now() - waitStart)}_memory`,
        );
      return;
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([
        state.startup ?? decision,
        new Promise<void>((resolve) => {
          timer = setTimeout(() => {
            // Any alternative already verified on both protocols may win.
            const scores = state.scores ?? {};
            const verified = {
              direct: scores.direct ?? Infinity,
              tokyo: scores.tokyo ?? Infinity,
              gcp: scores.gcp ?? Infinity,
            };
            const alternative: Route =
              verified.gcp < verified.tokyo ? 'gcp' : 'tokyo';
            if (
              state === this.state &&
              Date.now() < state.expires &&
              state.pending === decision
            ) {
              // Three-route cold race: the fastest verified route, as the full race would.
              if (state.three) state.selected = choose(undefined, verified);
              else if (
                faster(verified[alternative], Math.min(budget, verified.direct))
              )
                state.selected = alternative;
            }
            resolve();
          }, budget);
        }),
      ]);
    } finally {
      clearTimeout(timer);
      if (localTrial)
        this.report(
          `startup_wait_${Math.round(performance.now() - waitStart)}_cold`,
        );
    }
  }

  // Treat online/resume as a hint, never as proof of reachability. Keep live
  // sockets, discard old measurements (including any queued completions).
  networkChanged(path: NetworkHint) {
    if (this.network && path.revision <= this.network.revision) return;
    const previous = this.network;
    const initial = !previous && path.revision === 1;
    this.network = path;
    // iOS can notify every few seconds while the cellular path remains usable.
    // Keep the pending race and history until the TTL, unless a meaningful
    // transition (including foreground or restored connectivity) occurs.
    if (
      previous &&
      previous.transport === path.transport &&
      previous.foreground === path.foreground &&
      previous.available === path.available &&
      previous.constrained === path.constrained &&
      previous.expensive === path.expensive &&
      (this.settleTimer ||
        this.state?.pending ||
        Date.now() < (this.state?.next ?? 0))
    )
      return;
    if (localTrial) this.report('path_' + path.transport + '_' + path.revision);
    // Initial snapshot is not a handoff. The grant already starts a cold probe.
    if (initial && path.foreground && path.available) return;
    // Background and foreground on the same network keep the selection.
    if (
      previous &&
      previous.transport === path.transport &&
      previous.available === path.available &&
      previous.constrained === path.constrained &&
      previous.expensive === path.expensive
    )
      return path.foreground ? this.resume() : this.pause();
    this.scheduleChange();
  }

  // Drop an in-flight race, whose probes the OS may starve, and the receipts of
  // sockets it suspends, but keep the selection and race history.
  private pause() {
    clearTimeout(this.settleTimer);
    this.settleTimer = undefined;
    this.flushDiagnostics();
    const state = this.state;
    if (!state) return;
    state.cancel?.abort();
    this.state = {
      ...state,
      scores: undefined,
      pending: undefined,
      startup: undefined,
      cancel: undefined,
      quality: new StreamsQuality(),
      warm: undefined,
      verify: undefined,
    };
  }

  // Back in the foreground on the same network: keep using the selection and
  // re-race in the background, with the usual margin for switching.
  private resume() {
    if (this.settleTimer) return;
    const state = this.state;
    if (!state || !this.canProbe()) return;
    state.next = 1;
    if (!this.network) return this.refresh();
    this.settleTimer = setTimeout(() => {
      this.settleTimer = undefined;
      void this.refresh();
    }, 400);
  }

  online() {
    // WebKit's online event can precede or follow the native callback.
    if (!this.network) this.scheduleChange();
  }

  private scheduleChange() {
    clearTimeout(this.settleTimer);
    this.settleTimer = undefined;
    this.invalidatePath();
    if (!this.state || !this.canProbe()) return;
    this.settleTimer = setTimeout(() => {
      this.settleTimer = undefined;
      void this.refresh();
    }, 400);
  }

  private canProbe() {
    return (
      this.active &&
      (!this.network || (this.network.available && this.network.foreground))
    );
  }

  private invalidatePath() {
    this.flushDiagnostics();
    const state = this.state;
    if (!state) return;
    state.cancel?.abort();
    this.state = {
      ...state,
      scores: undefined,
      pending: undefined,
      startup: undefined,
      cancel: undefined,
      next: 0,
      selected: 'direct',
      samples: [],
      quality: new StreamsQuality(),
      warm: undefined,
      verify: undefined,
    };
  }

  pathChanged() {
    this.invalidatePath();
    return this.refresh();
  }

  setForeground(active: boolean) {
    if (this.active === active) return;
    this.active = active;
    return active ? this.resume() : this.pause();
  }

  refresh() {
    const state = this.state;
    if (
      !state ||
      this.settleTimer ||
      !this.canProbe() ||
      Date.now() >= state.expires
    )
      return;
    if (state.pending) return state.pending;
    if (Date.now() < state.next) return;
    const cancel = new AbortController();
    state.cancel = cancel;
    const scores: Partial<Scores> = {};
    state.scores = scores;
    // Both protocols must work. This measures setup cost, not packet loss.
    const score = async (route: Route, base: string) => {
      const [http, ws] = await Promise.all(
        [false, true].map((socket) =>
          this.measure(base, socket, cancel.signal).catch(() => Infinity),
        ),
      );
      if (localTrial && state === this.state) {
        const duration = (ms: number) =>
          Number.isFinite(ms) ? String(Math.round(ms)) : 'failed';
        this.record(
          route,
          http < 3500 ? 'http_probe' : 'http_probe_failed',
          http < 3500 ? http : 0,
        );
        this.record(
          route,
          ws < 3500 ? 'ws_probe' : 'ws_probe_failed',
          ws < 3500 ? ws : 0,
        );
        this.report(`probe_${route}_http_${duration(http)}_ws_${duration(ws)}`);
      }
      const cost = Math.max(http, ws);
      scores[route] = cost < 3500 ? cost : Infinity;
      return scores[route];
    };
    const coldTrial = state.three && !state.next;
    const before = state.selected;
    const viaDirect = score('direct', state.direct);
    const viaTokyo = state.tokyo ? score('tokyo', tokyo) : Infinity;
    const viaGcp = state.three ? score('gcp', gcp) : Infinity;
    if (!state.next && state.warm && state.warm !== 'direct')
      state.verify = Promise.resolve(
        state.warm === 'tokyo' ? viaTokyo : viaGcp,
      );
    const primary = Promise.all([viaDirect, viaTokyo]);
    const pending = Promise.all([primary, viaGcp])
      .then(([[direct, via], hk]) => {
        if (state !== this.state || Date.now() >= state.expires) return;
        const now = Date.now();
        const raw = { direct, tokyo: via, gcp: hk };
        const at = performance.now();
        state.samples = state.samples
          .filter((x) => at - x.at < 5 * interval)
          .slice(-4);
        state.samples.push({ at, scores: raw });
        const cost = (route: Route) =>
          rank(state.samples, route) + state.quality.penalty(route, at);
        const ranked = state.three
          ? {
              direct: cost('direct'),
              tokyo: cost('tokyo'),
              gcp: cost('gcp'),
            }
          : raw;
        const selected = choose(coldTrial ? undefined : state.selected, ranked);
        const wait = this.network?.constrained ? 3 * interval : interval;
        state.next = now + wait;
        if (state.selected !== selected)
          this.state = {
            ...state,
            selected,
            pending: undefined,
            startup: undefined,
            cancel: undefined,
          };
        this.remember();
        // A kept route found down (e.g. after resume) must not hold sockets
        // still connecting to it until the SDK's own connect timeout.
        if (before !== 'direct' && !Number.isFinite(raw[before]))
          for (const socket of this.proxiedSockets)
            if (socket.readyState === 0 /* CONNECTING */) socket.close();
        this.report(selected);
        if (state.three) this.record(selected, 'selected');
      })
      .finally(() => {
        state.cancel = undefined;
        state.pending = undefined;
        state.startup = undefined;
      });
    // A slow third handshake must not extend the cold path for healthy primaries.
    if (coldTrial) {
      state.startup = primary.then(([direct, via]) => {
        if (state !== this.state || Date.now() >= state.expires) return;
        // GCP counts only if it has already finished; never wait for it here.
        const hk = scores.gcp ?? Infinity;
        if (!Number.isFinite(Math.min(direct, via, hk))) return pending;
        state.selected =
          hk < Math.min(direct, via)
            ? 'gcp'
            : via < direct
              ? 'tokyo'
              : 'direct';
      });
    }
    state.pending = pending;
    return pending;
  }

  private record(route: Route, signal: RouteSignal, ms = 0) {
    try {
      this.diagnostic(
        route,
        this.network?.transport ?? 'other',
        signal,
        Math.min(600_000, Math.round(ms)),
      );
    } catch {
      // Diagnostic delivery never changes a write outcome.
    }
  }

  private observe(state: Selection, route: Route, signal: SyncSignal, ms = 0) {
    const current = this.state;
    if (
      !state.three ||
      !current ||
      current.quality !== state.quality ||
      !this.canProbe() ||
      Date.now() >= current.expires ||
      !Number.isFinite(ms) ||
      ms < 0
    )
      return;
    this.record(route, signal, ms);
    const review = current.quality.observe(route, signal, ms);
    if (current.selected !== route || current !== state) return;
    if (signal !== 'ack' && signal !== 'http_ack') {
      this.fail(current);
    } else if (review && !current.pending && !this.network?.constrained) {
      // Nonzero means this is a warm probe, so the startup race cannot
      // overwrite our preference before all quality scores are available.
      current.next = 1;
      void this.refresh();
    }
  }

  private fail(state: Selection) {
    if (this.state !== state || !this.canProbe() || Date.now() >= state.expires)
      return;
    // Keep only recent, successful candidates on this network. A second
    // failure must not send the next write back to the first failed route.
    const fresh = state.three && !state.pending && Date.now() < state.next;
    const scores = fresh
      ? { ...state.scores, [state.selected]: Infinity }
      : undefined;
    let fallback: Route = 'direct';
    if (!Number.isFinite(scores?.direct)) {
      const via = (scores?.tokyo ?? Infinity) + state.quality.penalty('tokyo');
      const hk = (scores?.gcp ?? Infinity) + state.quality.penalty('gcp');
      if (Number.isFinite(Math.min(via, hk)))
        fallback = via <= hk ? 'tokyo' : 'gcp';
      else if (state.selected === 'direct') return;
    }
    state.cancel?.abort();
    // Invalidate in-flight probe results and late errors from this generation.
    this.state = {
      ...state,
      pending: undefined,
      startup: undefined,
      selected: fallback,
      cancel: undefined,
      scores,
      // Re-measure within a minute even when the last race is still recent.
      next: Math.min(fresh ? state.next : Infinity, Date.now() + retry),
    };
    this.remember();
    if (state.three) this.record(fallback, 'fallback');
    this.report('fallback');
    if (localTrial) this.report(fallback);
  }

  private route(target: URL) {
    const state = this.state;
    if (
      !state ||
      Date.now() >= state.expires ||
      target.username ||
      target.password ||
      !target.pathname.startsWith('/ds/') ||
      !state.origins.has(target.origin.replace(/^wss:/u, 'https:'))
    )
      return;
    void this.refresh();
    if (state.three || state.selected !== 'direct') return state;
  }

  async fetch(
    original: typeof fetch,
    target: URL,
    input: string | URL,
    init?: RequestInit,
  ) {
    const state = this.route(target);
    if (!state) return original(input, init);
    const route = state.selected;
    const started = performance.now();
    const append =
      state.three &&
      init?.method?.toUpperCase() === 'POST' &&
      /^\/ds\/[^/]+\/[^/]+$/u.test(target.pathname);
    const direct = route === 'direct';
    const safe =
      !direct &&
      /^(GET|HEAD)$/iu.test(init?.method ?? 'GET') &&
      init?.body == null;
    try {
      const base = route === 'gcp' ? gcp : tokyo;
      const response = direct
        ? await original(input, init)
        : await original(base + target.pathname + target.search, {
            ...init,
            credentials: 'omit',
            redirect: 'error',
          });
      if (
        append &&
        !init?.signal?.aborted &&
        (response.status === 200 || response.status === 204) &&
        response.headers.get('Stream-Next-Offset')?.trim()
      ) {
        this.observe(state, route, 'http_ack', performance.now() - started);
      }
      if (
        localTrial &&
        !this.reportedHttp &&
        response.ok &&
        this.state === state
      ) {
        this.reportedHttp = true;
        this.report(state.selected + '_http_ok');
      }
      if (
        response.status < 500 ||
        init?.signal?.aborted ||
        state !== this.state
      )
        return response;
      this.fail(state);
      if (!safe) return response;
      void response.body?.cancel().catch(() => {});
    } catch (error) {
      if (state !== this.state) throw error;
      if (init?.signal?.aborted) {
        // The SDK cancels at its deadline. Don't replay the expired request.
        const reason = init.signal.reason;
        // streams-client 0.17.1's TimeoutError retains Error.name.
        const deadline =
          reason?.name === 'TimeoutError' ||
          (reason?.phase === 'upload' &&
            Number.isFinite(reason?.timeoutMs) &&
            ['total', 'idle'].includes(reason?.timeoutKind));
        if (deadline && append) this.observe(state, route, 'http_timeout');
        else if (deadline) this.fail(state);
        throw error;
      }
      this.fail(state);
      if (!safe) throw error;
    }
    // Retry a safe read once. A known-bad gateway must not mask the
    // remaining verified alternate. Writes never reach this point.
    const next = this.state;
    if (
      next &&
      next.scope === state.scope &&
      next.selected !== 'direct' &&
      next.selected !== route
    ) {
      const origin = next.selected === 'tokyo' ? tokyo : gcp;
      return original(origin + target.pathname + target.search, {
        ...init,
        credentials: 'omit',
        redirect: 'error',
      });
    }
    return original(input, init);
  }

  webSocketFactory: Factory = (url, init) => {
    if (init.headers) throw new Error('WebView requires first-frame auth');
    const target = new URL(url);
    const state =
      target.protocol === 'wss:' && target.pathname === '/ds/ws'
        ? this.route(target)
        : undefined;
    const route = state?.selected ?? 'direct';
    const proxied = state && route !== 'direct';
    if (proxied)
      target.host = new URL(state.selected === 'gcp' ? gcp : tokyo).host;
    try {
      const socket = new WebSocket(proxied ? target.href : url, [
        ...init.protocols,
      ]);
      if (state) {
        if (proxied) this.proxiedSockets.add(socket);
        // The SDK can signal a timeout, then the browser sends error + close.
        // Count one transport failure for the entire socket.
        let ended = false;
        const transport = this.network?.transport;
        let owner = state;
        const end = (signal: SyncSignal) => {
          if (ended) return;
          ended = true;
          if (state.three) this.observe(owner, route, signal);
          else if (state.selected === route) this.fail(state);
        };
        if (state.three) {
          const measured = socket as SyncSocket;
          measured.lodySyncSample = end;
          // A retained socket may outlive a foreground transition. Capture
          // each write's generation at send, not at open or ACK delivery.
          measured.lodyWriteObserver = () => {
            const sent = this.state;
            if (
              ended ||
              !sent ||
              sent.scope !== state.scope ||
              !this.canProbe() ||
              transport !== this.network?.transport ||
              Date.now() >= sent.expires
            )
              return;
            owner = sent;
            const start = performance.now();
            return (signal) => {
              if (ended) return false;
              this.observe(sent, route, signal, performance.now() - start);
              // Ask the SDK to retire this socket only after other in-flight
              // writes settle. Never let a stale timeout retire a new path.
              return (
                signal === 'ack_timeout' &&
                this.state?.quality === sent.quality &&
                this.state.selected !== route
              );
            };
          };
        }
        if (localTrial)
          socket.addEventListener('open', () => {
            if (this.state === state) this.report(route + '_ws_open');
            if (this.startupAt === undefined) return;
            const ms = Math.round(performance.now() - this.startupAt);
            this.startupAt = undefined;
            this.report(
              `startup_ws_open_${ms}_${route}_${state.warm ? 'memory' : 'cold'}`,
            );
          });
        socket.addEventListener('error', () => end('disconnect'));
        socket.addEventListener('close', ({ code }) => {
          this.proxiedSockets.delete(socket);
          // 4202 is the Streams SDK's liveness timeout.
          if (code === 4202) end('heartbeat_timeout');
          else if ([1006, 1011, 1012, 1013, 1014].includes(code))
            end('disconnect');
          ended = true;
        });
      }
      return socket as unknown as ReturnType<Factory>;
    } catch (error) {
      if (state) this.fail(state);
      throw error;
    }
  };
}

export const streamsRoutes = new StreamsRoutes();
export const productionRoutes =
  typeof LODY_MOBILE_STORAGE_SUFFIX !== 'undefined' &&
  LODY_MOBILE_STORAGE_SUFFIX === '';
