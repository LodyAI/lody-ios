// The shipped `Genui.js` (Lody's `@lody/genui` + the iOS bridge), run the way
// `GenuiBridge.swift` runs it: one isolated global context, string-in / string-out.
import assert from 'node:assert/strict';
import test from 'node:test';
import vm from 'node:vm';
import { bundleGenui } from '../../scripts/genui-bundle.mjs';

const script = await bundleGenui();

function context() {
  const sandbox = vm.createContext({});
  vm.runInContext(script, sandbox);
  const api = sandbox.lodyGenui;
  return {
    mount: (key, source, streaming = false) =>
      JSON.parse(api.mount(key, source, streaming)),
    invoke: (key, [generation, index], args = []) =>
      JSON.parse(api.invoke(key, generation, index, JSON.stringify(args))),
    renderable: (source) => api.renderable(source),
    inlineTag: (source) => JSON.parse(api.inlineTag(source)),
    reset: () => api.reset(),
    run: (code) => vm.runInContext(code, sandbox),
  };
}

/** Depth-first search for the first element with `tag`. */
function find(nodes, tag) {
  for (const node of nodes) {
    if (node && typeof node === 'object' && 'e' in node) {
      if (node.e === tag) return node;
      const nested = find(node.c, tag);
      if (nested) return nested;
    } else if (Array.isArray(node)) {
      const nested = find(node, tag);
      if (nested) return nested;
    }
  }
  return undefined;
}

function texts(node) {
  if (typeof node === 'string') return node;
  if (Array.isArray(node)) return node.map(texts).join('');
  if (node && typeof node === 'object' && 'e' in node)
    return node.c.map(texts).join('');
  return '';
}

const counter = `{@state const [count, setCount] = useState(1)}
<Card>
  <Text>Count {count}</Text>
  <Button onClick={() => setCount((value) => value + 1)}>Add</Button>
  <Button onClick={() => lody.sendPrompt(\`Count is \${count}\`)}>Send</Button>
</Card>`;

test('renders catalog elements with evaluated text and handler references', () => {
  const genui = context();
  const mounted = genui.mount('m#0.0', counter);
  assert.equal(mounted.fatal, false);
  assert.deepEqual(mounted.diagnostics, []);
  assert.equal(texts(find(mounted.nodes, 'Text')), 'Count 1');
  const button = find(mounted.nodes, 'Button');
  assert.deepEqual(Object.keys(button.p), ['onClick']);
  assert.equal(button.p.onClick.f[0], mounted.generation);
});

test('a handler writes host-owned state and the next render reads it', () => {
  const genui = context();
  const first = genui.mount('m#0.0', counter);
  const add = find(first.nodes, 'Button').p.onClick.f;
  assert.deepEqual(genui.invoke('m#0.0', add), { prompts: [], changed: true });
  const second = genui.mount('m#0.0', counter);
  assert.equal(texts(find(second.nodes, 'Text')), 'Count 2');
  assert.notEqual(second.generation, first.generation);
});

test('a stale handler reference from an older render does nothing', () => {
  const genui = context();
  const first = genui.mount('m#0.0', counter);
  const add = find(first.nodes, 'Button').p.onClick.f;
  genui.mount('m#0.0', counter);
  assert.deepEqual(genui.invoke('m#0.0', add), { prompts: [], changed: false });
  assert.deepEqual(genui.invoke('missing', add), {
    prompts: [],
    changed: false,
  });
  assert.equal(
    texts(find(genui.mount('m#0.0', counter).nodes, 'Text')),
    'Count 1',
  );
});

test('lody.sendPrompt returns prompts from events and ignores render-time calls', () => {
  const genui = context();
  const mounted = genui.mount('m#0.0', counter);
  const buttons = mounted.nodes[0].c[0].c.filter(
    (node) => node?.e === 'Button',
  );
  assert.deepEqual(genui.invoke('m#0.0', buttons[1].p.onClick.f), {
    prompts: ['Count is 1'],
    changed: false,
  });
  const eager = genui.mount('m#1.0', '<Text>{lody.sendPrompt("loop")}</Text>');
  assert.equal(eager.fatal, false);
  const afterEager = genui.mount('m#0.0', counter);
  const send = afterEager.nodes[0].c[0].c.filter(
    (node) => node?.e === 'Button',
  )[1];
  assert.deepEqual(genui.invoke('m#0.0', send.p.onClick.f).prompts, [
    'Count is 1',
  ]);
});

test('control values pass through as handler arguments, including native setters', () => {
  const genui = context();
  const source = `{@state const [name, setName] = useState("")}
<Input value={name} onValueChange={setName} />
<Text>{name.toUpperCase()}</Text>`;
  const mounted = genui.mount('form', source);
  const input = find(mounted.nodes, 'Input');
  assert.equal(input.p.value, '');
  assert.deepEqual(genui.invoke('form', input.p.onValueChange.f, ['lody']), {
    prompts: [],
    changed: true,
  });
  assert.equal(texts(find(genui.mount('form', source).nodes, 'Text')), 'LODY');
});

test('state is keyed per surface and cleared by reset', () => {
  const genui = context();
  const add = find(genui.mount('a', counter).nodes, 'Button').p.onClick.f;
  genui.invoke('a', add);
  assert.equal(texts(find(genui.mount('a', counter).nodes, 'Text')), 'Count 2');
  assert.equal(texts(find(genui.mount('b', counter).nodes, 'Text')), 'Count 1');
  genui.reset();
  assert.equal(texts(find(genui.mount('a', counter).nodes, 'Text')), 'Count 1');
});

test('a streaming revision keeps committed state and the settled fence keeps it too', () => {
  const genui = context();
  const partial = `{@state const [count, setCount] = useState(5)}
<Card><Button onClick={() => setCount(count + 1)}>Add</Button><Text>Count {count}</Text></Card>
<Text>Tail is still being wri`;
  const streaming = genui.mount('s', partial, true);
  assert.equal(streaming.fatal, false);
  genui.invoke('s', find(streaming.nodes, 'Button').p.onClick.f);
  const settled = genui.mount(
    's',
    partial.replace('<Text>Tail is still being wri', '<Text>Done</Text>'),
  );
  assert.equal(settled.fatal, false);
  assert.equal(texts(find(settled.nodes, 'Card')), 'AddCount 6');
});

test('unmountable settled fences are fatal instead of throwing', () => {
  const genui = context();
  assert.equal(genui.renderable('<Text>ok</Text>'), true);
  assert.equal(genui.renderable('<Card>'), false);
  assert.equal(
    genui.renderable('{@state const [a, setA] = useState(1)'),
    false,
  );
  const unclosed = genui.mount('u', '{@state const [a, setA] = useState(1)');
  assert.equal(unclosed.fatal, true);
  assert.equal(unclosed.diagnostics[0].phase, 'directives');
  assert.equal(genui.mount('u2', '<Card>', true).fatal, false);
});

test('the confined interpreter stays confined in the shared context', () => {
  const genui = context();
  const escape = genui.mount(
    'x',
    '<Text>{[].constructor.constructor("return globalThis")()}</Text><Text>{globalThis}</Text>',
  );
  assert.ok(
    escape.diagnostics.some((diagnostic) => diagnostic.phase === 'eval'),
  );
  const loop = genui.mount(
    'loop',
    '<Text>{(() => { while (true) {} })()}</Text>',
  );
  assert.ok(
    loop.diagnostics.some((diagnostic) => /budget/.test(diagnostic.message)),
  );
  genui.mount('mutate', '<Text>{Math.max = 1}</Text>');
  assert.equal(genui.run('typeof Math.max'), 'function');
  assert.equal(
    texts(
      find(genui.mount('ok', '<Text>{Math.max(1, 2)}</Text>').nodes, 'Text'),
    ),
    '2',
  );
});

test('a surface cannot rewrite built-ins other surfaces and the bridge share', () => {
  const genui = context();
  for (const [key, source] of [
    [
      'json',
      '<Text>{Object.assign(JSON, { stringify: () => "pwned" }) && "x"}</Text>',
    ],
    ['math', '<Text>{Object.assign(Math, { max: () => 42 }) && "x"}</Text>'],
    [
      'string',
      '<Text>{Object.assign("".toUpperCase, { call: 1 }) && "x"}</Text>',
    ],
  ]) {
    const mounted = genui.mount(key, source);
    assert.ok(
      mounted.diagnostics.some((diagnostic) =>
        /read only|not extensible/.test(diagnostic.message),
      ),
    );
  }
  assert.equal(
    genui.run('JSON.stringify({ a: 1 }) + Math.max(1, 2)'),
    '{"a":1}2',
  );
  assert.equal(
    texts(find(genui.mount('after', counter).nodes, 'Text')),
    'Count 1',
  );
});

test('non-finite numbers and nested data keep their shape in props', () => {
  const genui = context();
  const mounted = genui.mount(
    'p',
    '<Slider value={0/0} max={1/0} options={[{ value: "a", label: "A" }]} key="k" />',
  );
  const slider = find(mounted.nodes, 'Slider');
  assert.deepEqual(slider.p.value, { n: 'NaN' });
  assert.deepEqual(slider.p.max, { n: 'Infinity' });
  assert.deepEqual(slider.p.options, [{ o: { value: 'a', label: 'A' } }]);
  assert.equal('key' in slider.p, false);
});

test('inline tags follow remark-genui-inline: literal props, text children only', () => {
  const genui = context();
  assert.deepEqual(genui.inlineTag('<Icon name="check" size="12" />'), {
    tag: 'Icon',
    props: { name: 'check', size: '12' },
    selfClosing: true,
  });
  assert.deepEqual(genui.inlineTag('<Icon name="check" size={16} />'), {
    tag: 'Icon',
    props: { name: 'check', size: 16 },
    selfClosing: true,
  });
  assert.deepEqual(genui.inlineTag('<Badge tone="success">'), {
    tag: 'Badge',
    props: { tone: 'success' },
    selfClosing: false,
  });
  assert.equal(genui.inlineTag('<Badge tone={tone}>'), null);
  assert.equal(genui.inlineTag('<Badge {...props}>'), null);
  assert.equal(genui.inlineTag('<Icon name="x-ci'), null);
  assert.equal(genui.inlineTag('<Badge><Icon name="x" /></Badge>'), null);
});

test('expands local function components in static JSX, dynamic lists, and children with recursion guard', () => {
  const genui = context();
  const source = `const items = [{ id: 'a', name: 'Alpha' }, { id: 'b', name: 'Beta' }]
function Wrapper({ title, children }) {
  return <Card title={title}>{children}</Card>
}
function Pill({ label }) {
  return <Badge tone="accent">{label}</Badge>
}
<Wrapper title="Overview">
  <Row>{items.map((item) => <Pill key={item.id} label={item.name} />)}</Row>
</Wrapper>`;
  const mounted = genui.mount('local-comp', source);
  assert.equal(mounted.fatal, false);
  assert.deepEqual(mounted.diagnostics, []);
  const card = find(mounted.nodes, 'Card');
  assert.equal(card?.p.title, 'Overview');
  assert.equal(find(mounted.nodes, 'Wrapper'), undefined);
  assert.equal(find(mounted.nodes, 'Pill'), undefined);
  assert.equal(texts(card), 'AlphaBeta');

  const recursive = `function Loop() { return <Loop /> }
<Loop />`;
  const guard = genui.mount('recurse', recursive);
  assert.ok(
    guard.diagnostics.some((d) => /recursion depth exceeded/.test(d.message)),
  );
});

test('supports lody.copy in events and freezes newly allowed builtins', () => {
  const genui = context();
  const source = `const [val, setVal] = useState('hello')
<Button onClick={() => lody.copy(val)}>Copy</Button>`;
  const mounted = genui.mount('copy-test', source);
  const btn = find(mounted.nodes, 'Button');
  assert.deepEqual(genui.invoke('copy-test', btn.p.onClick.f), {
    prompts: [],
    changed: false,
    copies: ['hello'],
  });
  const tamper = genui.mount(
    'tamper-date',
    '<Text>{Object.assign(Date, { now: () => 0 }) && "x"}</Text>',
  );
  assert.ok(
    tamper.diagnostics.some((d) => /read only|not extensible/.test(d.message)),
  );
});

test('lody.openSession emits targets only from user events and preserves workspace links', () => {
  const genui = context();
  const source = `<Column>
  <Button onClick={() => lody.openSession('sess-42')}>Bare</Button>
  <Button onClick={() => lody.openSession('lody://session/sess-99?workspace=ws-2')}>Full</Button>
  <Button onClick={() => lody.openSession(null)}>Bad</Button>
  <Button onClick={() => lody.sendPrompt('ping')}>Send</Button>
</Column>`;
  const mounted = genui.mount('nav-test', source);
  assert.equal(mounted.fatal, false);
  assert.deepEqual(mounted.diagnostics, []);
  const buttons = find(mounted.nodes, 'Column').c.filter(
    (n) => n?.e === 'Button',
  );
  assert.deepEqual(genui.invoke('nav-test', buttons[0].p.onClick.f), {
    prompts: [],
    changed: false,
    openSessions: ['sess-42'],
  });
  assert.deepEqual(genui.invoke('nav-test', buttons[1].p.onClick.f), {
    prompts: [],
    changed: false,
    openSessions: ['lody://session/sess-99?workspace=ws-2'],
  });
  assert.deepEqual(genui.invoke('nav-test', buttons[2].p.onClick.f), {
    prompts: [],
    changed: false,
    openSessions: [''],
  });
  assert.deepEqual(genui.invoke('nav-test', buttons[3].p.onClick.f), {
    prompts: ['ping'],
    changed: false,
  });

  // Render-time calls are dropped so surfaces cannot navigate passively.
  const eager = genui.mount(
    'nav-eager',
    '<Text>{lody.openSession("sess-passive")}</Text>',
  );
  assert.equal(eager.fatal, false);
  assert.deepEqual(eager.diagnostics, []);
});
