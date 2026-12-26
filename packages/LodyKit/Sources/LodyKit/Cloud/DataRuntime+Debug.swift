import LodyCore
import Foundation

extension DataRuntime {
  // Synthetic server boundary, exercising the production WebView owner and background allowance.
  static var backgroundProbeHTML: String {
    let methods = (try? JSONEncoder().encode(RuntimeContract.runtimeMethods)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    return #"""
  <script>
  const post = value => webkit.messageHandlers.dataRuntime.postMessage(value);
  const v = \#(RuntimeContract.version);
  let work, gen = 0;
  const envelope = message => post({type: 'envelope', envelope: JSON.stringify({v, gen, ...message})});
  const event = (method, payload) => envelope({kind: 'event', method, payload});
  const progress = state => event('sessionCache', {sessionId: 'background-fixture', backgroundWork: {id: work, state}});
  globalThis.dataRuntime = {
    receive(text) {
      const message = JSON.parse(text);
      if (message.kind !== 'request') return;
      if (message.method === 'hello') gen = message.payload.gen;
      if (message.gen !== gen) return;
      if (message.method === 'start') event('synced', {revision: 0, streams: 1});
      let payload = {};
      if (message.method === 'hello') payload = {protocol: message.payload.protocol, methods: \#(methods)};
      if (message.method === 'sendTurn') {
        work = message.payload.backgroundTaskId;
        payload = {state: 'accepted', id: 'fixture-turn'};
      }
      envelope({kind: 'result', id: message.id, method: message.method, payload});
    }
  };
  globalThis.backgroundProbe = {
    complete() {
      if (work) progress('completed');
      work = undefined;
    }
  };
  setInterval(() => {
    if (work) progress('receiving');
    post({type: 'backgroundProbe'});
  }, 1000);
  post({type: 'ready'});
  </script>
  """#
  }
  func debugHang() {
    guard backendKind == .webview else { return }
    webView?.evaluateJavaScript("while (true) {}", completionHandler: nil)
  }
  func debugRestart() { recover("debug_process_loss") }
}

#if DEBUG
extension DataRuntime {
  static let traceRoost = CommandLine.arguments.contains("--trace-roost")
  static let historyEvents: Set<String> = [
    "machine_fold",
    "boot", "probe_input", "open", "ensure", "warm", "restore", "reserve", "current", "target_loro", "target_roost",
    "archived_roost", "retry_archived", "prefetch_loro", "prefetch_roost", "prepare_window", "window_ready", "prefetch_release",
    "reader", "share", "acquire_prefetch", "acquire", "metadata", "wake", "checkpoint",
    "open_roost", "open_other", "roost_read", "roost_write", "other_tx", "fetch_sh", "backward_sh", "backward_other",
  ]

  func traceHistoryEvent(_ event: String, _ id: String?, _ value: Int? = nil, _ lines: [Int]? = nil) {
    let key = id.flatMap { $0.isEmpty ? nil : DiagnosticsStore.correlation($0) } ?? "-"
    let frames = (lines ?? []).prefix(10).filter { (1...500000).contains($0) }.map(String.init).joined(separator: ",")
    print("RH live \(Int(Date().timeIntervalSince1970 * 1000)) \(generation) \(event) \(key) \(value ?? 0) \(frames)")
  }

  // Record only line numbers from the bundled runtime. Never emit a URL or an error string.
  static let historyProbe = #"""
  (() => {
    const send = (event, session = '', value = 0) => {
      try {
        const lines = Array.from((new Error().stack || '').matchAll(/:(\d+):\d+$/gm), m => +m[1]).slice(1,11);
        webkit.messageHandlers.dataRuntime.postMessage({ type:'historyProbe', event, session, value, lines });
      } catch {}
    };
    globalThis.__lodyTraceHistory = send;
    send('boot');
    const roost = name => typeof name === 'string' && name.startsWith('lody-roost-replica-v2:');
    const open = IDBFactory.prototype.open;
    IDBFactory.prototype.open = function(...args) {
      send(roost(args[0]) ? 'open_roost' : 'open_other');
      return Reflect.apply(open, this, args);
    };
    const tx = IDBDatabase.prototype.transaction, counts = {};
    IDBDatabase.prototype.transaction = function(...args) {
      const result = Reflect.apply(tx, this, args);
      let kind = 'other_tx';
      if (roost(this.name)) kind = result.mode === 'readonly' ? 'roost_read' : 'roost_write';
      const count = counts[kind] = (counts[kind] || 0) + 1;
      if (count <= 5 || count % 100 === 0) send(kind, '', count);
      return result;
    };
    const fetch = globalThis.fetch;
    globalThis.fetch = function(...args) {
      try {
        const url = new URL(args[0]?.url ?? args[0]);
        const path = decodeURIComponent(url.pathname);
        const match = path.match(/:sh:([a-f0-9-]{36})(?:\/|$)/i);
        if (url.searchParams.get('direction') === 'backward') {
          send(match ? 'backward_sh' : 'backward_other', match?.[1]);
        } else if (match) send('fetch_sh', match[1]);
      } catch {}
      return Reflect.apply(fetch, this, args);
    };
  })();
  """#
}
#endif
