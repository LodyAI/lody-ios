import { streamsRoutes } from './streams-routes.ts';
import manifest from '../../package.json' with { type: 'json' };

// Memory only. A page restart or clock rollback starts a new window.
let instance = '';
let started = 0;
function instanceField() {
  const now = Date.now();
  if (instance && now >= started && now - started < 900_000) return instance;
  try {
    const bytes = crypto.getRandomValues(new Uint8Array(8));
    instance =
      ';instance=' +
      Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
    started = now;
    return instance;
  } catch {
    return '';
  }
}

let release = '';
export function setStreamsAppVersion(version?: string) {
  release =
    version &&
    version.length <= 32 &&
    /^\d{1,10}\.\d{1,10}\.\d{1,10}(?:-(?:alpha|beta|rc|nightly|dev|canary)(?:\.\d{1,10})*)?$/u.test(
      version,
    )
      ? ';app_version=' + version
      : '';
}

/**
 * Privacy-safe coarse network ingress accounting for cloud-runtime.
 * Classifies response bytes into coarse stream categories only (never logs URLs, tokens, or bodies).
 */
export type NetworkIngressBucket =
  'meta' | 'workspace' | 'machine' | 'session' | 'roost' | 'other';

export function classifyStreamsIngressUrl(
  rawUrl: string,
): NetworkIngressBucket {
  let pathname: string;
  try {
    pathname = decodeURIComponent(new URL(rawUrl).pathname);
  } catch {
    return 'other';
  }
  const idx = pathname.indexOf('/ds/');
  if (idx < 0) return 'other';
  const rest = pathname.slice(idx + 4);
  const slash = rest.indexOf('/');
  if (slash < 0) return 'other';
  const stream = rest.slice(slash + 1).replace(/\/bootstrap$/, '');
  if (stream.endsWith(':meta')) return 'meta';
  if (stream.includes(':wf:')) return 'workspace';
  if (stream.includes(':mf:')) return 'machine';
  if (stream.includes(':sh:')) return 'roost';
  if (stream.includes(':s:') || stream.includes(':rpc:')) return 'session';
  return 'other';
}

export type NetworkIngressSummary = Record<NetworkIngressBucket, number>;

export class NetworkIngressMeter {
  private bytes: NetworkIngressSummary = {
    meta: 0,
    workspace: 0,
    machine: 0,
    session: 0,
    roost: 0,
    other: 0,
  };

  record(url: string, byteLength: number): void {
    if (!Number.isFinite(byteLength) || byteLength <= 0) return;
    const bucket = classifyStreamsIngressUrl(url);
    this.bytes[bucket] += Math.floor(byteLength);
  }

  drain(minBytesPerBucket = 64 * 1024): Array<{
    bucket: NetworkIngressBucket;
    bytes: number;
  }> {
    const out: Array<{ bucket: NetworkIngressBucket; bytes: number }> = [];
    for (const bucket of Object.keys(this.bytes) as NetworkIngressBucket[]) {
      const value = this.bytes[bucket];
      if (value >= minBytesPerBucket) {
        out.push({ bucket, bytes: value });
        this.bytes[bucket] = 0;
      }
    }
    return out;
  }

  snapshot(): NetworkIngressSummary {
    return { ...this.bytes };
  }
}

function resolveFetchUrl(input: RequestInfo | URL): string {
  if (typeof input === 'string') return input;
  if (input instanceof URL) return input.toString();
  return input.url;
}

export function installFetchIngressMeter(
  meter: NetworkIngressMeter,
  streamsOrigins?: ReadonlySet<string>,
): () => void {
  const original = globalThis.fetch;
  if (typeof original !== 'function') return () => {};
  const wrapped: typeof fetch = async (input, init) => {
    const url = resolveFetchUrl(input);
    let target: URL | undefined;
    try {
      target = new URL(url);
    } catch {
      /* Preserve relative fetch behavior. */
    }
    if (
      target &&
      target.protocol === 'https:' &&
      streamsOrigins?.has(target.origin) &&
      target.pathname.includes('/ds/')
    ) {
      const headers = new Headers(
        init?.headers ?? (input instanceof Request ? input.headers : undefined),
      );
      const { dependencies } = manifest;
      const client =
        'v=1;app=lody' +
        release +
        ';runtime=mobile;platform=ios;sdk=js;sdk_version=' +
        dependencies['@loro-dev/streams-client'] +
        ';crdt_version=' +
        dependencies['@loro-dev/streams-crdt'];
      if (/^[A-Za-z0-9=;_.+-]{1,512}$/u.test(client))
        headers.set('X-Loro-Client', client);
      const phase = target.pathname.endsWith('/ds/ws')
        ? 'ws_probe'
        : target.pathname.endsWith('/bootstrap')
          ? 'bootstrap'
          : target.searchParams.has('live')
            ? 'live'
            : target.searchParams.has('offset')
              ? 'catchup'
              : 'initial';
      headers.set(
        'X-Loro-Context',
        'entry=shared;action=sync;phase=' + phase + instanceField(),
      );
      init = {
        ...init,
        headers,
        redirect: init?.redirect === 'manual' ? 'manual' : 'error',
      };
    }
    const response =
      target &&
      target.protocol === 'https:' &&
      streamsOrigins?.has(target.origin) &&
      (typeof input === 'string' || input instanceof URL)
        ? await streamsRoutes.fetch(original, target, input, init)
        : await original(input, init);
    const headerLength = Number(response.headers?.get('content-length') ?? '');
    if (Number.isFinite(headerLength) && headerLength > 0) {
      meter.record(url, headerLength);
    }
    return response;
  };
  globalThis.fetch = wrapped;
  return () => {
    if (globalThis.fetch === wrapped) {
      globalThis.fetch = original;
    }
  };
}
