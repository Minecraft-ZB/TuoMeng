import { test } from 'node:test';
import assert from 'node:assert/strict';
import { runInNewContext, Script } from 'node:vm';
import { monitorPage } from '../monitor-page.js';

const page = monitorPage();
const script = page.match(/<script>([\s\S]+)<\/script>/)?.[1] ?? '';
const ids = [...page.matchAll(/\bid="([^"]+)"/g)].map(match => match[1]!);

test('monitor is standalone and leaves all script and style execution to the server nonce', () => {
  assert.ok(script);
  assert.doesNotThrow(() => new Script(script));
  assert.equal(page.split('<script>').length, 2);
  assert.equal(page.split('<style>').length, 2);
  assert.doesNotMatch(page, /\b(?:href|src|on\w+|style)\s*=\s*["']|innerHTML|outerHTML|document\.write|localStorage/i);
  assert.equal(new Set(ids).size, ids.length);
  for (const [,id] of script.matchAll(/\$\('([^']+)'\)/g)) assert.ok(ids.includes(id!), id);
});

// Run the real inline controller without a browser dependency or a network listener.
class Element {
  value = '';
  textContent = '';
  hidden = false;
  checked = true;
  disabled = false;
  open = false;
  children: Element[] = [];
  handlers: Record<string, () => void> = {};
  addEventListener(event: string, fn: () => void) { this.handlers[event] = fn; }
  append(...children: Element[]) { this.children.push(...children); }
  replaceChildren(...children: Element[]) { this.children = children; this.textContent = ''; }
  removeAttribute() {}
  scrollIntoView() {}
  focus() {}
}

function controller() {
  const url = '/test/api/v1/monitor';
  const elements = new Map(ids.map(id => [id, new Element()]));
  const get = (id: string) => elements.get(id)!;
  get('period').value = '60';
  get('metric').value = 'rttMs';
  const timeline: string[] = [];
  const sessions = new Map<string,string>();
  const now = Date.UTC(2026, 11, 31, 9, 13);
  const data = { now, from: now - 3600000, to: now, current: { at: now, mediaOk: null, apiOk: true },
    series: [{ at: now, rttMs: null }], incidents: [], events: [], devices: [],
    stats: { errors: 0, warnings: 0, incidents: 0, events: 0 } };
  let response = 200;
  let tick = () => {};
  const context = {
    document: { getElementById: get, createElement: () => new Element(), addEventListener() {} },
    location: { pathname: url + '/', hash: '#code=' + 'a'.repeat(32) },
    history: { replaceState(_state: unknown, _title: string, path: string) { timeline.push(path); } },
    Option: Element, window: new Element(), URLSearchParams, AbortController, setTimeout, clearTimeout,
    setInterval(fn: () => void, ms: number) { assert.equal(ms, 10000); tick = fn; },
    sessionStorage: {
      getItem: (key: string) => sessions.get(key),
      setItem: (key: string, value: string) => sessions.set(key, value),
      removeItem: (key: string) => sessions.delete(key)
    },
    async fetch(path: string, init: { method: string; body: string; headers: Record<string,string> }) {
      timeline.push(path);
      if (path.endsWith('/session')) {
        assert.equal(init.method, 'POST');
        assert.equal(JSON.parse(init.body).code, 'a'.repeat(32));
        return { ok: true, json: () => ({ token: 'simulation' }) };
      }
      assert.equal(init.headers.Authorization, 'Bearer simulation');
      return { ok: response === 200, status: response, json: () => data };
    }
  };
  runInNewContext(script, context);
  return { timeline, sessions, get, url, tick, respond: (status: number) => { response = status; } };
}

const settle = () => new Promise<void>(resolve => setImmediate(resolve));

test('monitor removes login fragment before exchange, shows missing samples, and clears expired sessions', async () => {
  const { timeline, sessions, get, url, tick, respond } = controller();
  await settle();
  assert.deepEqual(timeline, [url+'/',url+'/session',url+'/data?minutes=60']);
  assert.equal(sessions.size, 1);
  assert.equal(get('dashboard').hidden, false);
  assert.equal(get('connection').textContent, '监控已连接');
  assert.match(get('clock').textContent, /12-31 17:13:00/);
  assert.equal(get('reading').textContent, '—');
  assert.equal(get('chartEmpty').hidden, false);
  assert.equal(get('metrics').children[0]!.children[1]!.textContent, '检测中');

  get('detail').open = true;
  tick();
  get('detail').open = false;
  get('auto').checked = false;
  tick();
  assert.equal(timeline.length, 3);
  get('auto').checked = true;
  get('level').value = 'warn';
  get('device').value = 'abc00009';
  respond(503);
  tick();
  await settle();
  assert.equal(timeline[3], url+'/data?minutes=60&device=abc00009&level=warn');
  assert.equal(get('notice').hidden, false);
  assert.match(get('notice').textContent, /快照/);
  respond(401);
  tick();
  await settle();
  assert.equal(sessions.size, 0);
  assert.equal(get('login').hidden, false);
  assert.equal(get('dashboard').hidden, true);
  assert.equal(get('metrics').children.length, 0);
  assert.equal(get('resources').children.length, 0);
  assert.match(get('loginError').textContent, /过期/);
});

test('monitor logout revokes the session then stops polling', async () => {
  const { timeline, sessions, get, url, tick } = controller();
  await settle();
  get('logout').handlers.click!();
  tick();
  await settle();
  assert.equal(timeline.at(-1), url+'/logout');
  assert.equal(sessions.size, 0);
});
