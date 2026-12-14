// k6 load test through the PurchaseDesk front door (run by scripts/load-test.sh: make load).
//
// One script for three uses in the plan: the legacy baseline (Phase 4.5), the read shift (Phase 7, latency per side
// and zero failed requests) and the write cutover (Phase 8, where the freeze shows up as 503s).
//
// Environment (set by scripts/load-test.sh):
//   BASE_URL      https://<id>.cloudfront.net
//   KEY_FILE      a private file holding "X-Api-Key: <key>" (never an environment variable or command line)
//   TOKEN_FILE    optional: a private file holding "Authorization: Bearer <token>" for the new side (Phase 7);
//                 every request carries both credentials, as clients do during the migration
//   PROFILE       baseline | step | steady
//   RATE          requests started per second for the steady profile (default 10)
//   DURATION      how long the steady profile runs (default 5m)
//   SUMMARY_FILE  where to write the JSON summary
//   NOTES         the Notes of every order it creates (default "k6 load test"), so a run's orders can be counted
//   CUTOVER       "1" during make cutover-load: a write refused by legacy with 500 (the cutover denies legacy its
//                 writing procedures) is counted as writes_refused_legacy, not as a failed check; make cutover-load
//                 then checks that each one fell inside the freeze
//   WRITE_LOG     "1": one console line per write, "WRITE ms=<epoch ms> kind=create|approve|reject status=<code>
//                 side=<side> id=<id or -> number=<order number or ->", for make cutover-load's count (load-test.sh
//                 sends the console to its own file)
//
// Every response is tagged with its route template and with the side that served it (the X-Served-By header), so
// results read per route and "legacy vs new". A 503 with Retry-After is the router's write freeze: counted as
// "frozen", not as a failure.
//
// Each request comes from one of CLIENTS client IDs, picked at random. The front door keeps a client on one side
// (a hash of X-Client-Id against the route's weight), so with many clients the share of requests on new follows the
// weight; with one ID per virtual user, k6 reuses the same few at low rates and a 10% step might not split.
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Trend } from 'k6/metrics';
import exec from 'k6/execution';

const BASE_URL = __ENV.BASE_URL;
const KEY_LINE = open(__ENV.KEY_FILE).trim();
const API_KEY = KEY_LINE.substring(KEY_LINE.indexOf(':') + 1).trim();
const TOKEN_LINE = __ENV.TOKEN_FILE ? open(__ENV.TOKEN_FILE).trim() : '';
const AUTHORIZATION = TOKEN_LINE.substring(TOKEN_LINE.indexOf(':') + 1).trim();
const CLIENTS = 100;
const PROFILE = __ENV.PROFILE || 'baseline';
const RATE = parseInt(__ENV.RATE || '10', 10);
const DURATION = __ENV.DURATION || '5m';
const NOTES = __ENV.NOTES || 'k6 load test';
const CUTOVER = __ENV.CUTOVER === '1';
const WRITE_LOG = __ENV.WRITE_LOG === '1';

// Seed data (legacy/database/seed-expected.txt): 50 suppliers, 2,000 orders.
const SUPPLIERS = 50;
const ORDERS = 2000;
const STATUSES = ['Pending', 'Approved', 'Rejected'];

const latencyBySide = {
  legacy: new Trend('latency_legacy', true),
  new: new Trend('latency_new', true),
  unknown: new Trend('latency_unknown', true),
};
const requestsBySide = {
  legacy: new Counter('requests_legacy'),
  new: new Counter('requests_new'),
  unknown: new Counter('requests_unknown'),
};
const frozen = new Counter('writes_frozen_503');
const refusedByLegacy = new Counter('writes_refused_legacy');

// Route tags use :id, not {id}: braces would break k6's tag selectors below.
const ROUTES = [
  'GET /api/purchase-orders/:id', 'GET /api/purchase-orders', 'GET /api/suppliers/:id', 'GET /api/suppliers',
  'POST /api/purchase-orders', 'POST /api/purchase-orders/:id/approve', 'POST /api/purchase-orders/:id/reject',
];

// k6 reports percentiles for a tag combination only when a threshold names it: one always-true threshold per side,
// and per side and route, makes them appear in the summary.
const reportOnly = {};
for (const side of ['legacy', 'new']) {
  reportOnly[`latency_${side}{phase:measure}`] = ['p(95)>=0'];
  for (const route of ROUTES) reportOnly[`latency_${side}{route:${route},phase:measure}`] = ['p(95)>=0'];
}

// The measured part of each profile carries the tag phase=measure; warm-up does not, and the thresholds and the
// report use only measured requests.
const PROFILES = {
  baseline: {
    warmup: { executor: 'constant-arrival-rate', rate: 2, timeUnit: '1s', duration: '1m',
              preAllocatedVUs: 5, maxVUs: 20, tags: { phase: 'warmup' } },
    measure: { executor: 'constant-arrival-rate', rate: 10, timeUnit: '1s', duration: '5m', startTime: '1m',
               preAllocatedVUs: 20, maxVUs: 100, tags: { phase: 'measure' } },
  },
  step: {
    warmup: { executor: 'constant-arrival-rate', rate: 2, timeUnit: '1s', duration: '30s',
              preAllocatedVUs: 5, maxVUs: 20, tags: { phase: 'warmup' } },
    measure: { executor: 'ramping-arrival-rate', startRate: 10, timeUnit: '1s', startTime: '30s',
               preAllocatedVUs: 50, maxVUs: 400, tags: { phase: 'measure' },
               stages: [
                 { target: 10, duration: '1m' }, { target: 20, duration: '1m' }, { target: 30, duration: '1m' },
                 { target: 40, duration: '1m' }, { target: 50, duration: '1m' }, { target: 60, duration: '1m' },
               ] },
  },
  steady: {
    measure: { executor: 'constant-arrival-rate', rate: RATE, timeUnit: '1s', duration: DURATION,
               preAllocatedVUs: Math.max(10, RATE * 2), maxVUs: Math.max(50, RATE * 10), tags: { phase: 'measure' } },
  },
};

export const options = {
  scenarios: PROFILES[PROFILE],
  // Failed = not 2xx/4xx-as-designed and not the write freeze (see expectedStatuses below).
  thresholds: Object.assign({
    'http_req_failed{phase:measure}': ['rate<0.01'],
    'checks{phase:measure}': ['rate>0.99'],
  }, reportOnly),
  summaryTrendStats: ['min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max', 'count'],
  discardResponseBodies: false,
};

// 2xx are expected everywhere; 503 is the write freeze; the approve/reject of a just-created order may also meet 409
// (changed by someone else) if a retry ever repeats it.
http.setResponseCallback(http.expectedStatuses({ min: 200, max: 299 }, 409, 503));

function headers(clientId, json) {
  const h = { 'X-Api-Key': API_KEY, 'X-Client-Id': clientId };
  if (AUTHORIZATION) h.Authorization = AUTHORIZATION;
  if (json) h['Content-Type'] = 'application/json';
  return h;
}

function sideOf(res) { return (res.headers['X-Served-By'] || res.headers['x-served-by'] || 'unknown').toLowerCase(); }

function record(res, route) {
  const side = sideOf(res);
  const bucket = latencyBySide[side] ? side : 'unknown';
  const phase = exec.scenario.name === 'measure' ? 'measure' : 'warmup';
  latencyBySide[bucket].add(res.timings.duration, { route, phase });
  requestsBySide[bucket].add(1, { route, phase });
  const isFrozen = res.status === 503 && res.headers['Retry-After'] !== undefined;
  if (isFrozen) frozen.add(1, { route, phase });
  const isRefused = CUTOVER && res.status === 500 && side === 'legacy' && route.startsWith('POST ');
  if (isRefused) refusedByLegacy.add(1, { route, phase });
  check(res, {
    'expected status': (r) => (r.status >= 200 && r.status < 300) || isFrozen || isRefused || r.status === 409,
  }, { route, phase });
  return res;
}

function get(path, route, clientId) {
  return record(http.get(`${BASE_URL}${path}`, { headers: headers(clientId, false), tags: { name: route } }), route);
}

function post(path, body, route, clientId) {
  return record(http.post(`${BASE_URL}${path}`, JSON.stringify(body),
    { headers: headers(clientId, true), tags: { name: route } }), route);
}

// One line per write for make cutover-load: when it happened, what it was, how it was answered, and the order.
function logWrite(res, kind, id, number) {
  if (!WRITE_LOG) return;
  const at = Math.round(res.timings ? Date.now() - res.timings.duration / 2 : Date.now());
  console.log(`WRITE ms=${at} kind=${kind} status=${res.status} side=${sideOf(res)} id=${id || '-'} number=${number || '-'}`);
}

function pick(n) { return 1 + Math.floor(Math.random() * n); }

// Orders can only be created for active suppliers (the procedure answers 404 "Supplier not found or inactive"
// otherwise; 4 of the 50 seeded suppliers are inactive). The supplier list returns only active ones, so the test asks
// once at the start rather than hard-coding ids, which also holds for the new system.
export function setup() {
  const res = http.get(`${BASE_URL}/api/suppliers`, { headers: headers('c-setup', false), tags: { name: 'setup' } });
  if (res.status !== 200) throw new Error(`GET /api/suppliers answered ${res.status} during setup`);
  const active = res.json().map((s) => s.Id);
  if (active.length === 0) throw new Error('no active suppliers');
  return { activeSuppliers: active };
}

// One action per iteration, in these shares: 35% get order, 25% search, 15% get supplier, 10% list suppliers,
// 15% write (create, then approve or reject with the Version the create returned).
export default function (data) {
  const clientId = `c-${pick(CLIENTS)}`;
  const roll = Math.random();
  if (roll < 0.35) {
    get(`/api/purchase-orders/${pick(ORDERS)}`, 'GET /api/purchase-orders/:id', clientId);
  } else if (roll < 0.60) {
    const params = [`status=${STATUSES[pick(STATUSES.length) - 1]}`, `page=${pick(5)}`];
    if (Math.random() < 0.5) params.push(`supplierId=${pick(SUPPLIERS)}`);
    get(`/api/purchase-orders?${params.join('&')}`, 'GET /api/purchase-orders', clientId);
  } else if (roll < 0.75) {
    get(`/api/suppliers/${pick(SUPPLIERS)}`, 'GET /api/suppliers/:id', clientId);
  } else if (roll < 0.85) {
    get('/api/suppliers', 'GET /api/suppliers', clientId);
  } else {
    const created = post('/api/purchase-orders', {
      SupplierId: data.activeSuppliers[pick(data.activeSuppliers.length) - 1],
      CreatedBy: 'load.test',
      Notes: NOTES,
      Lines: [
        { Sku: `LOAD-${pick(999)}`, Description: 'Load test line', Quantity: pick(5), UnitPrice: 2.345, DiscountPercent: 0 },
      ],
    }, 'POST /api/purchase-orders', clientId);
    if (created.status === 201) {
      const order = created.json();
      logWrite(created, 'create', order.Id, order.OrderNumber);
      const decision = Math.random() < 0.7 ? 'approve' : 'reject';
      const decided = post(`/api/purchase-orders/${order.Id}/${decision}`,
        { DecidedBy: 'load.approver', Version: order.Version }, `POST /api/purchase-orders/:id/${decision}`, clientId);
      logWrite(decided, decision, order.Id, order.OrderNumber);
    } else {
      logWrite(created, 'create', null, null);
    }
  }
}

// The JSON summary for scripts/load-test.sh, plus k6's usual text summary.
export function handleSummary(data) {
  const out = { stdout: textSummary(data) };
  if (__ENV.SUMMARY_FILE) out[__ENV.SUMMARY_FILE] = JSON.stringify(data, null, 2);
  return out;
}

function textSummary(data) {
  const m = data.metrics;
  const line = (name, label) => {
    const v = m[name] && m[name].values;
    if (!v || !v.count) return '';
    return `  ${label.padEnd(40)} n=${String(v.count).padStart(5)}  p50=${v.med.toFixed(0).padStart(4)} ms`
      + `  p95=${v['p(95)'].toFixed(0).padStart(4)} ms  p99=${v['p(99)'].toFixed(0).padStart(4)} ms\n`;
  };
  let text = `\nPurchaseDesk load test (${PROFILE}), measured phase:\n`;
  for (const side of ['legacy', 'new']) {
    const all = line(`latency_${side}{phase:measure}`, `${side}: all routes`);
    if (!all) continue;
    text += all;
    for (const route of ROUTES) text += line(`latency_${side}{route:${route},phase:measure}`, `  ${route}`);
  }
  const failed = m['http_req_failed{phase:measure}'] ? m['http_req_failed{phase:measure}'].values.rate : 0;
  const frozenCount = m.writes_frozen_503 ? m.writes_frozen_503.values.count : 0;
  const refusedCount = m.writes_refused_legacy ? m.writes_refused_legacy.values.count : 0;
  return text + `  failed requests: ${(failed * 100).toFixed(2)}%   write-freeze 503s: ${frozenCount}`
    + `   writes refused by legacy: ${refusedCount}\n`;
}
