// ```genui surfaces on iOS run Lody's own runtime (`@lody/genui`: acorn + acorn-jsx
// parsing, the confined budgeted interpreter and host-owned state) inside one isolated
// JavaScriptCore context (`GenuiBridge.swift`). Model code is never executed as
// JavaScript: it is parsed into an AST and interpreted with a fresh scope and budget per
// call, so every surface can share this context. The walk below mirrors web's
// `genui-surface.tsx` (`renderUiNode` / `renderDynamicValue`) but emits a JSON tree that
// the native catalog renders instead of React nodes.
//
// Wire format (all calls take and return strings or primitives):
//   value  := null | boolean | number | string | value[]
//           | {"o": {key: value}}                     plain object
//           | {"e": tag, "p": {key: value}, "c": value[]}  catalog element
//           | {"f": [generation, index]}              callable prop (handler reference)
//           | {"n": "NaN" | "Infinity" | "-Infinity"}  non-finite number
// `undefined` encodes as null and is omitted from objects.
import {
  callValue,
  compileSurface,
  compileSurfacePartial,
  createSurface,
  diagnosticOf,
  evaluate,
  isEvaluatedElement,
  isInterpretedFunction,
  parseView,
  SurfaceState,
  surfaceScope,
  type GenuiDiagnostic,
  type Surface,
  type SurfaceProgram,
  type UiElement,
  type UiNode,
  type UiValue,
} from '@lody/genui';

/** Compiled programs kept warm; state outlives eviction until `reset`. */
const LIVE_LIMIT = 48;
/** Upper bound on encoded nodes per render, so one surface cannot flood the bridge. */
const ENCODE_LIMIT = 20_000;
const ENCODE_DEPTH = 64;
const MAX_LOCAL_COMPONENT_DEPTH = 16;

/** Built-in catalog tags (mirrors Web `GENUI_CATALOG`); anything else may resolve to a local function component. */
const CATALOG_TAGS = new Set<string>([
  '#fragment',
  'Card',
  'Grid',
  'Box',
  'Row',
  'Column',
  'Divider',
  'Spacer',
  'Text',
  'Span',
  'List',
  'List:Item',
  'Code',
  'CodeBlock',
  'Diff',
  'Link',
  'Heading',
  'Badge',
  'Progress',
  'Alert',
  'Tabs',
  'Tabs:Panel',
  'Accordion',
  'Accordion:Item',
  'Table',
  'Table:Row',
  'Table:Cell',
  'Stat',
  'Chart',
  'BarChart',
  'Timeline',
  'Flow',
  'Flow:Node',
  'Flow:Arrow',
  'Flow:Split',
  'Icon',
  'Button',
  'Input',
  'NumberField',
  'Textarea',
  'Checkbox',
  'Switch',
  'Select',
  'SegmentedControl',
  'RadioGroup',
  'Radio',
  'Slider',
  'Mock',
  'Mock:Col',
  'Mock:Row',
  'Mock:Cell',
  'Mock:Box',
  'Mock:Lines',
  'svg',
  'defs',
  'linearGradient',
  'radialGradient',
  'stop',
  'clipPath',
  'marker',
  'g',
  'rect',
  'circle',
  'ellipse',
  'line',
  'polyline',
  'polygon',
  'path',
  'svg:text',
  'svg:tspan',
]);

interface Live {
  source: string;
  streaming: boolean;
  surface: Surface;
  generation: number;
  handlers: unknown[];
  eventDiagnostics: GenuiDiagnostic[];
}

const states = new Map<string, SurfaceState>();
const live = new Map<string, Live>();
let generations = 0;
/** Prompts `lody.sendPrompt` collected during the current `invoke`; null outside one. */
let prompts: string[] | null = null;
/** Clipboard texts `lody.copy` collected during the current `invoke`; null outside one. */
let copies: string[] | null = null;
/** Session navigation targets `lody.openSession` collected during the current `invoke`; null outside one. */
let openSessions: string[] | null = null;

const lody = Object.freeze({
  sendPrompt(text: unknown) {
    // Only a user-initiated event may send: a call during render would resend on
    // every state write, so it is dropped.
    if (prompts) prompts.push(String(text ?? ''));
  },
  copy(text: unknown) {
    if (copies) copies.push(String(text ?? ''));
  },
  openSession(target: unknown) {
    if (openSessions)
      openSessions.push(typeof target === 'string' ? target : '');
  },
});

function stateFor(key: string): SurfaceState {
  let state = states.get(key);
  if (!state) {
    state = new SurfaceState(key);
    states.set(key, state);
  }
  return state;
}

function compile(source: string, streaming: boolean): SurfaceProgram {
  try {
    return streaming ? compileSurfacePartial(source) : compileSurface(source);
  } catch (error) {
    // `splitDirectives` throws on an unclosed directive in a settled fence.
    return {
      declarations: [],
      derived: [],
      intervals: [],
      view: { kind: 'text', parts: [] },
      diagnostics: [diagnosticOf(error, 'directives')],
    };
  }
}

function isEmpty(view: UiNode): boolean {
  if (view.kind === 'text') return (view.parts?.length ?? 0) === 0;
  return view.children.length === 0;
}

function touch(key: string, entry: Live) {
  live.delete(key);
  live.set(key, entry);
  while (live.size > LIVE_LIMIT) {
    const oldest = live.keys().next().value as string;
    live.delete(oldest);
  }
}

// MARK: - Render walk (web `genui-surface.tsx`)

interface Walk {
  scope: Record<string, unknown>;
  diagnostics: GenuiDiagnostic[];
}

/** A rendered child: plain text, or an evaluated value the encoder serializes. */
type Child = { text: string } | { value: unknown };

function evalUiValue(value: UiValue, walk: Walk): unknown {
  if (value.kind === 'literal') return value.value;
  try {
    return evaluate(value.node, walk.scope);
  } catch (error) {
    walk.diagnostics.push({
      phase: 'eval',
      message: error instanceof Error ? error.message : String(error),
    });
    return undefined;
  }
}

function containsEvaluatedElement(value: unknown): boolean {
  if (isEvaluatedElement(value)) return true;
  if (Array.isArray(value)) return value.some(containsEvaluatedElement);
  return false;
}

function stringifyTextPart(value: unknown): string {
  if (value === undefined || value === null || typeof value === 'boolean')
    return '';
  if (Array.isArray(value)) return value.map(stringifyTextPart).join('');
  return String(value);
}

function walkNode(node: UiNode, walk: Walk): Child[] {
  if (node.kind === 'text') {
    const evaluated = node.parts.map((part) =>
      typeof part === 'string' ? part : evalUiValue(part, walk),
    );
    if (!evaluated.some(containsEvaluatedElement)) {
      return [{ text: evaluated.map(stringifyTextPart).join('') }];
    }
    return evaluated.map((value) => ({ value }));
  }
  return [{ value: walkElement(node, walk) }];
}

function walkElement(node: UiElement, walk: Walk): unknown {
  const props: Record<string, unknown> = {};
  for (const prop of node.props) {
    const value = evalUiValue(prop.value, walk);
    if (prop.spread) {
      if (typeof value === 'object' && value !== null)
        Object.assign(props, value);
      continue;
    }
    props[prop.name] = value;
  }
  const children = node.children.flatMap((child) => walkNode(child, walk));
  return { kind: 'walked-element', tag: node.tag, props, children };
}

// MARK: - Encoding

class Encoder {
  count = 0;
  readonly handlers: unknown[] = [];
  constructor(
    readonly generation: number,
    readonly walk: Walk,
  ) {}

  child(child: Child, depth = 0, componentDepth = 0): unknown {
    if ('text' in child) return child.text;
    return this.dynamic(child.value, depth, componentDepth);
  }

  /** A value in child position (web `renderDynamicValue`). */
  dynamic(value: unknown, depth: number, componentDepth = 0): unknown {
    if (++this.count > ENCODE_LIMIT || depth > ENCODE_DEPTH) return null;
    if (value === undefined || value === null || typeof value === 'boolean')
      return null;
    if (typeof value === 'string') return value;
    if (typeof value === 'number') return String(value);
    if (Array.isArray(value))
      return value.map((item) => this.dynamic(item, depth + 1, componentDepth));
    if (isWalked(value)) {
      return this.resolveElement(
        value.tag,
        value.props,
        value.children.map((child) =>
          'text' in child ? child.text : child.value,
        ),
        depth,
        componentDepth,
      );
    }
    if (isEvaluatedElement(value)) {
      return this.resolveElement(
        value.tag,
        value.props,
        value.children,
        depth,
        componentDepth,
      );
    }
    return String(value);
  }

  private resolveElement(
    tag: string,
    props: Record<string, unknown>,
    rawChildren: unknown[],
    depth: number,
    componentDepth: number,
  ): unknown {
    if (!CATALOG_TAGS.has(tag)) {
      const localComponent = this.walk.scope[tag];
      if (isInterpretedFunction(localComponent)) {
        if (componentDepth >= MAX_LOCAL_COMPONENT_DEPTH) {
          this.walk.diagnostics.push({
            phase: 'eval',
            message: `component recursion depth exceeded for '${tag}'`,
          });
          return null;
        }
        const componentProps: Record<string, unknown> = {};
        for (const [name, val] of Object.entries(props)) {
          if (name === 'key') continue;
          componentProps[name] = val;
        }
        if (rawChildren.length === 1) componentProps.children = rawChildren[0];
        else if (rawChildren.length > 1) componentProps.children = rawChildren;
        try {
          const rendered = callValue(localComponent, undefined, [
            componentProps,
          ]);
          return this.dynamic(rendered, depth + 1, componentDepth + 1);
        } catch (error) {
          this.walk.diagnostics.push({
            phase: 'eval',
            message: error instanceof Error ? error.message : String(error),
          });
          return null;
        }
      }
    }
    return this.element(
      tag,
      props,
      rawChildren.map((child) =>
        this.dynamic(child, depth + 1, componentDepth),
      ),
      depth,
      componentDepth,
    );
  }

  element(
    tag: string,
    props: Record<string, unknown>,
    children: unknown[],
    depth: number,
    componentDepth = 0,
  ) {
    const encoded: Record<string, unknown> = {};
    for (const [name, value] of Object.entries(props)) {
      if (name === 'key' || value === undefined) continue;
      encoded[name] = this.prop(value, depth + 1, componentDepth);
    }
    return { e: tag, p: encoded, c: children };
  }

  /** A prop value: data keeps its JSON shape, callables become handler references. */
  prop(value: unknown, depth: number, componentDepth = 0): unknown {
    if (++this.count > ENCODE_LIMIT || depth > ENCODE_DEPTH) return null;
    if (value === undefined || value === null) return null;
    if (typeof value === 'boolean' || typeof value === 'string') return value;
    if (typeof value === 'number') {
      return Number.isFinite(value) ? value : { n: String(value) };
    }
    if (typeof value === 'function' || isInterpretedFunction(value)) {
      this.handlers.push(value);
      return { f: [this.generation, this.handlers.length - 1] };
    }
    if (Array.isArray(value))
      return value.map((item) => this.prop(item, depth + 1, componentDepth));
    if (isWalked(value)) {
      return this.resolveElement(
        value.tag,
        value.props,
        value.children.map((child) =>
          'text' in child ? child.text : child.value,
        ),
        depth,
        componentDepth,
      );
    }
    if (isEvaluatedElement(value)) {
      return this.resolveElement(
        value.tag,
        value.props,
        value.children,
        depth,
        componentDepth,
      );
    }
    if (typeof value === 'object') {
      const fields: Record<string, unknown> = {};
      for (const [name, field] of Object.entries(
        value as Record<string, unknown>,
      )) {
        if (field !== undefined)
          fields[name] = this.prop(field, depth + 1, componentDepth);
      }
      return { o: fields };
    }
    return String(value);
  }
}

interface Walked {
  kind: 'walked-element';
  tag: string;
  props: Record<string, unknown>;
  children: Child[];
}

function isWalked(value: unknown): value is Walked {
  return (
    typeof value === 'object' &&
    value !== null &&
    (value as Walked).kind === 'walked-element'
  );
}

// MARK: - Bridge

function mount(key: string, source: string, streaming: boolean): string {
  let entry = live.get(key);
  if (!entry || entry.source !== source || entry.streaming !== streaming) {
    const program = compile(source, streaming);
    entry = {
      source,
      streaming,
      surface: createSurface(key, program, { state: stateFor(key) }),
      generation: 0,
      handlers: [],
      eventDiagnostics: entry?.eventDiagnostics ?? [],
    };
  }
  touch(key, entry);
  const derivedDiagnostics: GenuiDiagnostic[] = [];
  const walk: Walk = {
    scope: surfaceScope(entry.surface, { lody }, derivedDiagnostics),
    diagnostics: derivedDiagnostics,
  };
  const children = walkNode(entry.surface.program.view, walk);
  const encoder = new Encoder(++generations, walk);
  const nodes = children.map((child) => encoder.child(child));
  entry.generation = encoder.generation;
  entry.handlers = encoder.handlers;
  const fatal = isEmpty(entry.surface.program.view) && !streaming;
  const diagnostics = [
    ...entry.surface.diagnostics,
    ...walk.diagnostics,
    ...entry.eventDiagnostics,
  ].map(({ phase, message, offset }) => ({ phase, message, offset }));
  return JSON.stringify({
    generation: entry.generation,
    fatal,
    nodes,
    diagnostics,
  });
}

function invoke(
  key: string,
  generation: number,
  index: number,
  args: string,
): string {
  const entry = live.get(key);
  // A reference from an older render may point at a different callback now.
  if (
    !entry ||
    entry.generation !== generation ||
    index < 0 ||
    index >= entry.handlers.length
  ) {
    return JSON.stringify({ prompts: [], changed: false });
  }
  const handler = entry.handlers[index];
  const version = entry.surface.state.version;
  const values = parseArguments(args);
  prompts = [];
  copies = [];
  openSessions = [];
  try {
    if (isInterpretedFunction(handler)) {
      callValue(handler, undefined, values);
    } else if (typeof handler === 'function') {
      handler(...values);
    }
  } catch (error) {
    entry.eventDiagnostics.push({
      phase: 'eval',
      message: error instanceof Error ? error.message : String(error),
    });
  }
  const sent = prompts;
  const copied = copies;
  const opened = openSessions;
  prompts = null;
  copies = null;
  openSessions = null;
  const payload: Record<string, unknown> = {
    prompts: sent,
    changed: entry.surface.state.version !== version,
  };
  if (copied.length > 0) payload.copies = copied;
  if (opened.length > 0) payload.openSessions = opened;
  return JSON.stringify(payload);
}

function parseArguments(args: string): unknown[] {
  try {
    const parsed: unknown = JSON.parse(args);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

/** Whether a settled fence mounts at all; otherwise the host keeps its code block. */
function renderable(source: string): boolean {
  return !isEmpty(compile(source, false).view);
}

// Inline catalog tags in ordinary Markdown (web `remark-genui-inline.ts` `tryParse`):
// one element, literal props only, no element children.
function inlineElement(source: string): UiElement | undefined {
  let node: UiNode;
  try {
    node = parseView(source);
  } catch {
    return undefined;
  }
  if (node.kind !== 'element' || node.tag !== '#fragment') return undefined;
  const elements = node.children.filter((child) => child.kind === 'element');
  if (elements.length !== 1) return undefined;
  const only = elements[0];
  if (
    only.kind !== 'element' ||
    only.children.some((child) => child.kind === 'element')
  ) {
    return undefined;
  }
  return only;
}

function extractStaticLiteral(
  value: UiValue,
): { ok: true; value: unknown } | { ok: false } {
  if (value.kind === 'literal') return { ok: true, value: value.value };
  const ast = value.node as {
    type?: string;
    value?: unknown;
    operator?: string;
    argument?: { type?: string; value?: unknown };
  };
  if (
    ast.type === 'Literal' &&
    (typeof ast.value === 'string' ||
      typeof ast.value === 'number' ||
      typeof ast.value === 'boolean' ||
      ast.value === null)
  ) {
    return { ok: true, value: ast.value };
  }
  if (
    ast.type === 'UnaryExpression' &&
    ast.operator === '-' &&
    ast.argument?.type === 'Literal' &&
    typeof ast.argument.value === 'number'
  ) {
    return { ok: true, value: -ast.argument.value };
  }
  return { ok: false };
}

function inlineTag(source: string): string | null {
  let selfClosing = true;
  let element = inlineElement(source);
  if (!element && !source.includes('/>')) {
    selfClosing = false;
    element = inlineElement(source.replace(/>\s*$/, '/>'));
  }
  if (!element) return null;
  const props: Record<string, unknown> = {};
  for (const prop of element.props) {
    if (prop.spread) return null;
    const extracted = extractStaticLiteral(prop.value);
    if (!extracted.ok) return null;
    const value = extracted.value;
    if (typeof value === 'number' && !Number.isFinite(value)) return null;
    props[prop.name] = value;
  }
  return JSON.stringify({ tag: element.tag, props, selfClosing });
}

function reset() {
  states.clear();
  live.clear();
}

// `@lody/genui` hands programs the real `Math`, `JSON`, `Array`, … together with
// `Object.assign`, so `Object.assign(JSON, { stringify })` would otherwise rewrite a
// built-in every surface in this shared context (and this bridge) depends on. Freeze
// everything a program can reach once the bundle has initialised.
function lockdown() {
  const seen = new Set<unknown>();
  const freeze = (value: unknown) => {
    if (
      (typeof value !== 'object' && typeof value !== 'function') ||
      value === null
    )
      return;
    if (seen.has(value)) return;
    seen.add(value);
    Object.freeze(value);
    for (const key of Reflect.ownKeys(value)) {
      const descriptor = Object.getOwnPropertyDescriptor(value, key);
      if (!descriptor) continue;
      freeze(descriptor.value);
      freeze(descriptor.get);
      freeze(descriptor.set);
    }
  };
  const roots: unknown[] = [
    Math,
    JSON,
    Object,
    Array,
    String,
    Number,
    Boolean,
    Date,
    RegExp,
    Map,
    Set,
    isNaN,
    isFinite,
    parseFloat,
    parseInt,
    encodeURIComponent,
    decodeURIComponent,
    Object.prototype,
    Array.prototype,
    String.prototype,
    Number.prototype,
    Boolean.prototype,
    Date.prototype,
    RegExp.prototype,
    Map.prototype,
    Set.prototype,
    Function.prototype,
  ];
  if (typeof globalThis.URLSearchParams === 'function') {
    roots.push(
      globalThis.URLSearchParams,
      globalThis.URLSearchParams.prototype,
    );
  }
  if (typeof globalThis.Intl === 'object' && globalThis.Intl !== null) {
    roots.push(globalThis.Intl);
  }
  for (const root of roots) {
    try {
      freeze(root);
    } catch {
      // Some host runtimes expose non-freezable exotic globals.
    }
  }
}

lockdown();

(globalThis as { lodyGenui?: unknown }).lodyGenui = Object.freeze({
  mount,
  invoke,
  renderable,
  inlineTag,
  reset,
});
