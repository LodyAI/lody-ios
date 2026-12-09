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
): () => void {
  const original = globalThis.fetch;
  if (typeof original !== 'function') return () => {};
  const wrapped: typeof fetch = async (input, init) => {
    const response = await original(input, init);
    const url = resolveFetchUrl(input);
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
