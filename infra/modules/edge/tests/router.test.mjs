// Unit tests for the front door's router function (router.js.tftpl), run with Node's built-in test runner:
//   node --test infra/modules/edge/tests/        (CI: infra.yml; locally: make test-edge, in Docker)
//
// The template is rendered the way Terraform renders it, and CloudFront's `cf` module is replaced by a stub with
// an in-memory KeyValueStore, so the real function code runs. The CloudFront runtime itself is checked in AWS with
// `aws cloudfront test-function`; one of its rules (no await inside call arguments) is also checked here.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const TEMPLATE = readFileSync(fileURLToPath(new URL('../router.js.tftpl', import.meta.url)), 'utf8');

function render(newOriginEnabled, legacyOriginEnabled = true) {
  return TEMPLATE.replaceAll('${kvs_id}', 'test-kvs').replaceAll('${new_origin_enabled}', String(newOriginEnabled))
    .replaceAll('${legacy_origin_enabled}', String(legacyOriginEnabled));
}

// Builds the function with a stub `cf`; returns a call helper and what the function did.
function load({ store = {}, newOriginEnabled = false, legacyOriginEnabled = true } = {}) {
  const reads = [];
  let selected = null;
  const cf = {
    kvs: (id) => {
      assert.equal(id, 'test-kvs');
      return {
        get: async (key) => {
          reads.push(key);
          if (Object.prototype.hasOwnProperty.call(store, key)) return store[key];
          throw new Error(`key not found: ${key}`);
        },
      };
    },
    selectRequestOriginById: (id) => { selected = id; },
  };
  const code = render(newOriginEnabled, legacyOriginEnabled).replace("import cf from 'cloudfront';", '');
  const { handler, bucket } = new Function('cf', `${code}\nreturn { handler, bucket };`)(cf);

  async function call(method, uri, headers = {}, ip = '203.0.113.7') {
    selected = null;
    reads.length = 0;
    const event = {
      request: {
        method,
        uri,
        headers: Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), { value: v }])),
      },
      viewer: { ip },
    };
    const result = await handler(event);
    return { result, selected, reads: [...reads], isResponse: result && result.statusCode !== undefined };
  }
  return { call, bucket };
}

// make shift and make rollback predict the router's choice with a copy of its hash in bash (scripts/lib.sh). Both are
// pinned to the same table, BUCKET_PINS in that file, so a change to either hash fails here or there.
const LIB = readFileSync(fileURLToPath(new URL('../../../../scripts/lib.sh', import.meta.url)), 'utf8');

test('every route goes to legacy while weights are 0', async () => {
  const { call } = load({ store: { 'weight:GET:/api/suppliers': '0' } });
  const r = await call('GET', '/api/suppliers', { 'X-Client-Id': 'c-1' });
  assert.equal(r.selected, 'legacy');
  assert.equal(r.isResponse, false);
});

test('a missing or malformed weight counts as 0', async () => {
  const missing = await load().call('GET', '/api/suppliers');
  assert.equal(missing.selected, 'legacy');
  const malformed = await load({ store: { 'weight:GET:/api/suppliers': 'abc' }, newOriginEnabled: true })
    .call('GET', '/api/suppliers');
  assert.equal(malformed.selected, 'legacy');
});

test('numeric ids are normalised; case and trailing slashes do not matter', async () => {
  const { call } = load();
  assert.deepEqual((await call('GET', '/api/purchase-orders/2001')).reads, ['weight:GET:/api/purchase-orders/{id}']);
  assert.deepEqual((await call('POST', '/api/purchase-orders/14/approve')).reads,
    ['writes-frozen', 'weight:POST:/api/purchase-orders/{id}/approve']);
  assert.deepEqual((await call('GET', '/API/Suppliers/')).reads, ['weight:GET:/api/suppliers']);
});

test('unknown paths go to legacy without reading a weight', async () => {
  const { call } = load({ newOriginEnabled: true });
  for (const [method, uri] of [['GET', '/'], ['GET', '/api/unknown'], ['DELETE', '/api/suppliers/1'], ['GET', '/api/suppliers/abc']]) {
    const r = await call(method, uri);
    assert.equal(r.selected, 'legacy', `${method} ${uri}`);
    assert.equal(r.reads.filter((k) => k.startsWith('weight:')).length, 0, `${method} ${uri}`);
  }
});

test('weight 100 sends everyone to new, but only once the new origin exists', async () => {
  const store = { 'weight:GET:/api/suppliers': '100' };
  assert.equal((await load({ store, newOriginEnabled: true }).call('GET', '/api/suppliers')).selected, 'new');
  assert.equal((await load({ store, newOriginEnabled: false }).call('GET', '/api/suppliers')).selected, 'legacy');
});

test('a 50% weight splits clients roughly in half, and each client always lands on the same side', async () => {
  const { call } = load({ store: { 'weight:GET:/api/suppliers': '50' }, newOriginEnabled: true });
  let toNew = 0;
  for (let i = 0; i < 200; i++) {
    const id = `c-${i}`;
    const first = (await call('GET', '/api/suppliers', { 'X-Client-Id': id })).selected;
    const again = (await call('GET', '/api/suppliers', { 'X-Client-Id': id })).selected;
    assert.equal(again, first, `client ${id} moved`);
    if (first === 'new') toNew++;
  }
  assert.ok(toNew >= 70 && toNew <= 130, `${toNew} of 200 went to new`);
});

test('raising a weight only ever moves clients from legacy to new, never back', async () => {
  const sides = {};
  for (const weight of ['10', '50', '90']) {
    const { call } = load({ store: { 'weight:GET:/api/suppliers': weight }, newOriginEnabled: true });
    for (let i = 0; i < 100; i++) {
      const side = (await call('GET', '/api/suppliers', { 'X-Client-Id': `c-${i}` })).selected;
      if (sides[i] === 'new') assert.equal(side, 'new', `client c-${i} went back at weight ${weight}`);
      sides[i] = side;
    }
  }
});

test('without X-Client-Id the viewer IP decides', async () => {
  const { call } = load({ store: { 'weight:GET:/api/suppliers': '50' }, newOriginEnabled: true });
  const a = (await call('GET', '/api/suppliers', {}, '198.51.100.1')).selected;
  assert.equal((await call('GET', '/api/suppliers', {}, '198.51.100.1')).selected, a);
});

test('writes-frozen answers writes with 503 and Retry-After, and lets reads through', async () => {
  const { call } = load({ store: { 'writes-frozen': 'true' } });
  const write = await call('POST', '/api/purchase-orders');
  assert.equal(write.isResponse, true);
  assert.equal(write.result.statusCode, 503);
  assert.equal(write.result.headers['retry-after'].value, '30');
  assert.equal(write.selected, null);
  const read = await call('GET', '/api/purchase-orders');
  assert.equal(read.isResponse, false);
  assert.equal(read.selected, 'legacy');
});

test('writes flow normally when the flag is false or absent', async () => {
  assert.equal((await load({ store: { 'writes-frozen': 'false' } }).call('POST', '/api/purchase-orders')).selected, 'legacy');
  assert.equal((await load().call('POST', '/api/purchase-orders')).selected, 'legacy');
});

test('the override forces a side only with the right token, and is off without one', async () => {
  const store = { 'override-token': 's3cret', 'weight:GET:/api/suppliers': '0' };
  const on = load({ store, newOriginEnabled: true });
  assert.equal((await on.call('GET', '/api/suppliers', { 'X-Force-Origin': 'new', 'X-Override-Token': 's3cret' })).selected, 'new');
  assert.equal((await on.call('GET', '/api/suppliers', { 'X-Force-Origin': 'new', 'X-Override-Token': 'wrong' })).selected, 'legacy');
  assert.equal((await on.call('GET', '/api/suppliers', { 'X-Force-Origin': 'new' })).selected, 'legacy');
  const noToken = load({ store: { 'weight:GET:/api/suppliers': '0' }, newOriginEnabled: true });
  assert.equal((await noToken.call('GET', '/api/suppliers', { 'X-Force-Origin': 'new', 'X-Override-Token': '' })).selected, 'legacy');
});

test('the override headers never reach an origin, whether the token is right or not', async () => {
  const { call } = load({ store: { 'override-token': 's3cret', 'weight:GET:/api/suppliers': '0' }, newOriginEnabled: true });
  for (const token of ['s3cret', 'wrong']) {
    const r = await call('GET', '/api/suppliers', { 'X-Force-Origin': 'new', 'X-Override-Token': token, 'X-Api-Key': 'k' });
    assert.equal(r.result.headers['x-override-token'], undefined);
    assert.equal(r.result.headers['x-force-origin'], undefined);
    assert.equal(r.result.headers['x-api-key'].value, 'k', 'other headers pass through');
  }
});

test('the override cannot reach the new origin before it exists', async () => {
  const { call } = load({ store: { 'override-token': 's3cret' }, newOriginEnabled: false });
  assert.equal((await call('GET', '/api/suppliers', { 'X-Force-Origin': 'new', 'X-Override-Token': 's3cret' })).selected, 'legacy');
});

test('without the legacy origin every request goes to new, whatever the weight, path or override', async () => {
  const store = { 'override-token': 's3cret', 'weight:GET:/api/suppliers': '0', 'weight:POST:/api/purchase-orders': '0' };
  const { call } = load({ store, newOriginEnabled: true, legacyOriginEnabled: false });
  for (const [method, uri, headers] of [
    ['GET', '/api/suppliers', { 'X-Client-Id': 'c-1' }],
    ['POST', '/api/purchase-orders', {}],
    ['GET', '/api/unknown', {}],
    ['GET', '/api/suppliers', { 'X-Force-Origin': 'legacy', 'X-Override-Token': 's3cret' }],
  ]) {
    const r = await call(method, uri, headers);
    assert.equal(r.selected, 'new', `${method} ${uri}`);
    assert.equal(r.reads.filter((k) => k.startsWith('weight:')).length, 0, `${method} ${uri}: no weight read`);
  }
});

test('without the legacy origin the write freeze still answers writes 503', async () => {
  const { call } = load({ store: { 'writes-frozen': 'true' }, newOriginEnabled: true, legacyOriginEnabled: false });
  const write = await call('POST', '/api/purchase-orders');
  assert.equal(write.result.statusCode, 503);
  assert.equal((await call('GET', '/api/suppliers')).selected, 'new');
});

test('the code obeys the CloudFront runtime rules checked here', () => {
  const code = render(false);
  // Phase 0.5: the runtime rejects "await in arguments not supported".
  assert.doesNotMatch(code, /[(,]\s*await\b/, 'await inside call arguments');
  // CloudFront Functions are limited to 10 KB of code.
  assert.ok(Buffer.byteLength(code) < 10 * 1024, `${Buffer.byteLength(code)} bytes`);
  assert.equal((code.match(/^import /gm) || []).length, 1, 'only the cloudfront module may be imported');
});

test('the hash agrees with the copy make shift uses (BUCKET_PINS in scripts/lib.sh)', () => {
  const line = LIB.match(/^BUCKET_PINS="([^"]+)"$/m);
  assert.ok(line, 'BUCKET_PINS not found in scripts/lib.sh');
  const pins = line[1].split(' ').map((pin) => pin.split('='));
  assert.ok(pins.length >= 5);
  const { bucket } = load();
  for (const [id, expected] of pins) {
    assert.equal(bucket(id), Number(expected), id);
  }
});
