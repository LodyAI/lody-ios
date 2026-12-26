// Only the opt-in Debug host installs this callback. Keep wire payloads and
// stream URLs out of the trace. Native code correlates the session before logging.
export function traceHistory(event: string, sessionId: string) {
  const host = globalThis as typeof globalThis & {
    __lodyTraceHistory?: (event: string, sessionId: string) => void;
  };
  host.__lodyTraceHistory?.(event, sessionId);
}
