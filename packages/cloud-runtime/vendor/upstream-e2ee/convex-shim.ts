const FUNCTION_NAME = Symbol.for('functionName');

export function makeFunctionReference(name: string): { [FUNCTION_NAME]: string } {
  return { [FUNCTION_NAME]: name };
}

export function getFunctionName(ref: unknown): string {
  if (typeof ref === 'string') return ref;
  if (ref && typeof ref === 'object' && FUNCTION_NAME in ref) {
    const value = (ref as Record<symbol, unknown>)[FUNCTION_NAME];
    if (typeof value === 'string') return value;
  }
  throw new Error('Invalid Convex function reference');
}

function makeApiProxy(parts: string[]): unknown {
  return new Proxy(
    {},
    {
      get(_target, prop) {
        if (prop === FUNCTION_NAME) {
          if (parts.length < 2) return parts.join(':');
          return `${parts.slice(0, -1).join('/')}:${parts[parts.length - 1]}`;
        }
        if (typeof prop !== 'string') return undefined;
        return makeApiProxy([...parts, prop]);
      },
    },
  );
}

export const anyApi: unknown = makeApiProxy([]);

export class ConvexError<T = unknown> extends Error {
  readonly data: T;
  constructor(data: T) {
    super(typeof data === 'string' ? data : JSON.stringify(data));
    this.name = 'ConvexError';
    this.data = data;
  }
}
