// Owned HTTP forwarding and CONNECT + destination TLS. Never print bodies/headers/keys.
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync, readdirSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
if (!process.argv[2] || process.platform !== 'linux') throw Error('Usage: node proxy_mock.mjs <Zig test binary>');
const home = mkdtempSync(join(tmpdir(), 'thin-proxy-'));
const sockets = new Set(), servers = [], counts = new Map(), failures = [];
const warmClose = { connects: 0, tlsTunnels: 0 }, explicit = { connects: 0, tlsTunnels: 0 }, envProxy = { connects: 0, tlsTunnels: 0, forwards: 0 };
let child, watchdog, rejectedProxyRequests = 0, handshakes = 0, interrupted = false;
const marker = join(home, 'delta-observed'), directMarker = join(home, 'direct-delta-observed');
const warmed = new Map();
const aux = { connects: 0, tlsTunnels: 0 }, auxTunnelPorts = new Set();
const cancelMarker = route => join(home, `aux-arrived-${route}`);
const track = s => { sockets.add(s); s.on('error', () => {}); s.once('close', () => sockets.delete(s)); return s; };
const fail = label => { if (failures.length < 16) failures.push(label); };
const kill = () => { if (child?.pid && child.exitCode === null && child.signalCode === null) { try { process.kill(-child.pid, 'SIGKILL'); } catch (e) { if (e.code !== 'ESRCH') throw e; } } };
const interrupt = () => { interrupted = true; kill(); for (const s of sockets) s.destroy(); };
process.on('SIGINT', interrupt); process.on('SIGTERM', interrupt);
async function listen(server) {
  servers.push(server); server.on('connection', track);
  await new Promise((ok, no) => { server.once('error', no); server.listen(0, '127.0.0.1', ok); });
  return server.address().port;
}
const frame = o => `data: ${JSON.stringify(o)}\n\n`;
const chat = (delta, finish_reason = null) => frame({ choices: [{ index: 0, delta, finish_reason }] });
const chatTail = () => chat({}, 'stop') + 'data: [DONE]\n\n';
function stream(protocol) {
  if (protocol === 'responses') return [frame({ type: 'response.output_item.added', output_index: 0, item: { id: 'msg_fixture', type: 'message', role: 'assistant' } }) + frame({ type: 'response.output_text.delta', output_index: 0, item_id: 'msg_fixture', delta: 'ok' }), frame({ type: 'response.completed', response: { status: 'completed', output: [{ id: 'msg_fixture', type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'ok' }] }], usage: { input_tokens: 10, output_tokens: 2 } } })];
  if (protocol === 'anthropic') return [frame({ type: 'message_start', message: { id: 'msg_fixture', type: 'message', role: 'assistant', model: 'raw/id', content: [], stop_reason: null, usage: { input_tokens: 10, output_tokens: 0 } } }) + frame({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }) + frame({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'ok' } }), frame({ type: 'content_block_stop', index: 0 }) + frame({ type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 2 } }) + frame({ type: 'message_stop' })];
  return [chat({ content: 'ok' }), chatTail()];
}
// Count method, route and body at the destination, independent of libcurl's result.
function auxiliary(req, res, bytes) {
  const m = /^\/aux\/(direct|proxy)\/([a-z_]+)(\?.*)?$/.exec(req.url);
  assert(m); const [, route, op, query] = m;
  const id = `aux-${route}-${op}`;
  counts.set(id, (counts.get(id) ?? 0) + 1);
  assert.equal(req.socket.encrypted, true);
  assert.equal(auxTunnelPorts.has(req.socket.remotePort), route === 'proxy');
  assert.equal(query ?? '', op === 'get' ? '?client_id=fixture%2Fid&v=2' : '');
  assert.equal(req.method, op === 'get' ? 'GET' : 'POST');
  if (op === 'get') {
    assert.equal(req.headers.authorization, 'Bearer fixture-aux-token');
    assert.equal(req.headers['chatgpt-account-id'], 'fixture-account');
    assert.equal(req.headers.accept, 'application/json');
    assert.equal(bytes.length, 0);
  } else {
    assert.equal(req.headers['content-type'], 'application/x-www-form-urlencoded');
    assert.equal(bytes.toString(), op === 'empty' ? '' : 'code=fixture%2Bcode&scope=a+b');
  }
  switch (op) {
    case 'get': case 'form': return res.end('\n200'); // exact budget; trailer-like bytes are body
    case 'empty': res.writeHead(204); return res.end();
    case 'redirect': res.writeHead(307, { location: `/aux/${route}/forbidden` }); return res.end('\n200');
    case 'length_over': res.writeHead(200, { 'content-length': 5 }); return res.end('12345');
    case 'chunked_over': res.writeHead(200, { 'transfer-encoding': 'chunked' }); res.write('1234'); return res.end('5');
    case 'incomplete': res.writeHead(200, { 'content-length': 4, connection: 'close' }); return res.end('{}');
    case 'cancel': {
      // The requester is blocked here until we release the cancellation marker.
      // The old CLI transport would still own a live child on its worker thread.
      const tasks = `/proc/${child.pid}/task`;
      for (const tid of readdirSync(tasks)) {
        try { assert.equal(readFileSync(`${tasks}/${tid}/children`, 'utf8').trim(), ''); }
        catch (e) { if (e.code !== 'ENOENT') throw e; } // retiring resolver thread
      }
      writeFileSync(cancelMarker(route), 'arrived'); return; // no response bytes
    }
    default: throw Error('unexpected auxiliary request');
  }
}
function handler(req, res) {
  req.on('error', () => {}); res.on('error', () => {});
  const chunks = []; let size = 0;
  req.on('data', b => { size += b.length; if (size > 65536) { fail('body bound'); req.destroy(); } else chunks.push(b); });
  req.on('end', () => {
    let scenario = 'invalid';
    try {
      if (req.url.startsWith('/aux/')) return auxiliary(req, res, Buffer.concat(chunks));
      const m = /^\/([a-z-]+)\/(chat\/completions|responses|messages)$/.exec(req.url);
      assert(m); scenario = m[1];
      counts.set(scenario, (counts.get(scenario) ?? 0) + 1);
      assert.equal(req.method, 'POST');
      const body = JSON.parse(Buffer.concat(chunks));
      const anthropic = m[2] === 'messages';
      assert.equal(req.headers['content-type'], 'application/json');
      if (anthropic) { assert.equal(req.headers['x-api-key'] === 'fake-proxy-key', true); assert.equal(req.headers['anthropic-version'], '2023-06-01'); }
      else assert.equal(req.headers.authorization === 'Bearer fake-proxy-key', true);
      assert.equal(body.model, 'raw/id');
      assert.equal(Boolean(req.socket.encrypted), !['alias-direct', 'env-http', 'env-bypass'].includes(scenario) && !scenario.includes('-direct-'));
      assert.equal(body.stream, true);
      assert.equal(req.headers.accept, 'text/event-stream');
      assert(Array.isArray(body.tools) && body.tools.length === 1);
      if (scenario.startsWith('limit-')) {
        const [, , type, framing, size] = scenario.split('-');
        const error = type === 'error', chunked = framing === 'chunked', over = size === 'over';
        // Valid completion (or classifiable JSON) followed by ignorable raw bytes.
        const base = error ? '{"error":{"code":"context_length_exceeded"}}' : stream('chat').join('');
        const bytes = Buffer.from(base.padEnd(65536 + Number(over), error ? ' ' : '\n'));
        res.writeHead(error ? 400 : 200, { 'content-type': error ? 'application/json' : 'text/event-stream',
          ...(chunked ? { 'transfer-encoding': 'chunked' } : { 'content-length': bytes.length }) });
        res.write(bytes.subarray(0, 32768));
        return res.end(bytes.subarray(32768));
      }
      if (['chat', 'responses', 'anthropic'].includes(scenario)) {
        if (counts.get(scenario) === 1) warmed.set(scenario, req.socket);
        else assert(req.socket === warmed.get(scenario), 'summary did not reuse healthy tunnel');
      }
      if (scenario.startsWith('warm-')) {
        // On a reused connection the peer can receive the entire next POST and
        // close before sending a single header byte. Internal retries count, too.
        const n = counts.get(scenario);
        if (n === 1) warmed.set(scenario, req.socket);
        else {
          assert.equal(n, 2, 'duplicate admitted POST');
          if (scenario.endsWith('-stale')) assert(req.socket !== warmed.get(scenario), 'closed socket reused');
          else assert(req.socket === warmed.get(scenario), 'expected a warmed socket');
          if (scenario.endsWith('-close')) return req.socket.destroy();
          const status = scenario.endsWith('-rate') ? 429 : scenario.endsWith('-server') ? 503 : 200;
          if (status !== 200) {
            res.writeHead(status, { 'content-type': 'application/json' });
            return res.end('{"error":{"message":"owned rejection"}}');
          }
        }
        if (n === 1 && scenario.endsWith('-stale')) {
          const sock = req.socket;
          // An idle FIN, not a Connection: close header on the first exchange.
          res.once('finish', () => sock.end());
        }
      }
      const protocol = anthropic ? 'anthropic' : m[2] === 'responses' ? 'responses' : 'chat';
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' });
      res.flushHeaders();
      if (scenario === 'disconnect' || scenario === 'timeout') {
        res.write(chat({ tool_calls: [{ index: 0, id: 'call_partial', type: 'function', function: { name: 'lookup', arguments: '{' } }] }));
        if (scenario === 'disconnect') setTimeout(() => res.destroy(), 60).unref();
        return;
      }
      if (scenario.startsWith('reject-')) return res.end(chat({ content: 'ok' }) + chat({ content: 'must not be emitted' }) + chatTail());
      if (scenario === 'cancel') { res.write(chat({ content: 'arrived' })); return; }
      const [first, tail] = stream(protocol);
      res.write(first);
      if ((scenario === 'chat' || scenario === 'stream-direct-chat') && counts.get(scenario) === 1) {
        // Tail is impossible until the *client sink* observed the first delta.
        const start = Date.now();
        const timer = setInterval(() => {
          if (existsSync(scenario === 'chat' ? marker : directMarker)) { clearInterval(timer); ++handshakes; res.end(tail); }
          else if (Date.now() - start > 3000 || res.destroyed) { clearInterval(timer); fail('streaming handshake missing'); res.destroy(); }
        }, 5);
        timer.unref(); res.once('close', () => clearInterval(timer));
      } else res.end(tail);
    } catch { fail(`wire-${scenario}`); res.writeHead(500); res.end(); }
  });
}
try {
  watchdog = setTimeout(() => { fail('watchdog'); interrupt(); }, 90000);
  const httpPort = await listen(http.createServer(handler));
  const cert = join(home, 'ca.pem'), key = join(home, 'key.pem'), wrongCert = join(home, 'wrong.pem');
  for (const [c, k] of [[cert, key], [wrongCert, join(home, 'wrong-key.pem')]]) execFileSync('/usr/bin/openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1', '-keyout', k, '-out', c], { env: { PATH: '/usr/bin:/bin', HOME: home, LANG: 'C' }, stdio: 'ignore', timeout: 10000 });
  const tls = https.createServer({ key: readFileSync(key), cert: readFileSync(cert) }, handler);
  tls.on('tlsClientError', () => {});
  const tlsPort = await listen(tls);
  // Isolate a legitimately reopened tunnel on the internal stale reconnect:
  // that TCP/TLS handshake is allowed, a third origin POST is not.
  const warmTlsPort = await listen(https.createServer({ key: readFileSync(key), cert: readFileSync(cert) }, handler));
  const proxy = http.createServer((req, res) => {
    // HTTP targets use standard absolute-form forwarding, not CONNECT/TLS.
    // This owned negative proves the listed alias reaches the proxy, not origin.
    if (req.url === `http://127.0.0.1:${httpPort}/alias-direct/chat/completions`) ++rejectedProxyRequests;
    else fail('unowned-forward-proxy');
    req.resume(); res.writeHead(403); res.end();
  });
  const connect = baseStats => (req, downstream, head) => {
    const warm = req.url === `127.0.0.1:${warmTlsPort}`;
    if (warm && baseStats !== explicit) { fail('unexpected-env-CONNECT'); downstream.destroy(); return; }
    const stats = warm ? warmClose : baseStats;
    ++stats.connects;
    if (req.headers.authorization || req.headers['proxy-authorization'] || req.headers['chatgpt-account-id']) fail('CONNECT-auth');
    if (req.url === `127.0.0.1:${httpPort}`) { ++rejectedProxyRequests; downstream.end('HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n'); return; }
    if (!warm && req.url !== `127.0.0.1:${tlsPort}` && req.url !== `localhost:${tlsPort}`) { fail('unowned-CONNECT'); downstream.destroy(); return; }
    const upstream = track(net.connect({ host: '127.0.0.1', port: warm ? warmTlsPort : tlsPort }));
    upstream.once('connect', () => {
      if (stats === aux) {
        const port = upstream.localPort;
        auxTunnelPorts.add(port);
        upstream.once('close', () => auxTunnelPorts.delete(port));
      }
      downstream.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      let prefix = Buffer.alloc(0);
      const inspect = b => {
        prefix = Buffer.concat([prefix, b]);
        if (prefix.length < 3) return;
        downstream.off('data', inspect);
        if (prefix[0] !== 0x16 || prefix[1] !== 0x03) { fail('non-TLS-tunnel'); downstream.destroy(); upstream.destroy(); return; }
        ++stats.tlsTunnels; upstream.write(prefix); downstream.pipe(upstream); upstream.pipe(downstream);
      };
      downstream.on('data', inspect); if (head.length) inspect(head);
    });
    downstream.once('close', () => upstream.destroy()); upstream.once('close', () => downstream.destroy());
  };
  proxy.on('connect', connect(explicit));
  const proxyPort = await listen(proxy);
  const auxServer = http.createServer((req, res) => { fail('unexpected-aux-forward'); req.resume(); res.writeHead(403); res.end(); });
  auxServer.on('connect', connect(aux));
  const auxPort = await listen(auxServer);
  let denied = 0;
  const deny = http.createServer((req, res) => { fail('unexpected-denied-forward'); req.resume(); res.end(); });
  deny.on('connect', (req, socket) => {
    ++denied;
    if (req.url !== `127.0.0.1:${tlsPort}` || req.headers.authorization || req.headers['proxy-authorization']) fail('denied-CONNECT-headers');
    socket.end('HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="local"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
  });
  const denyPort = await listen(deny);
  const envServer = http.createServer((req, res) => {
    const path = '/env-http/chat/completions';
    if (req.url !== `http://127.0.0.1:${httpPort}${path}`) {
      fail('unexpected-env-forward'); req.resume(); res.writeHead(403); res.end(); return;
    }
    ++envProxy.forwards;
    // Never resolve or dial a caller-supplied URL, even on a regression.
    const upstream = http.request({ hostname: '127.0.0.1', port: httpPort, path, method: req.method, headers: req.headers, agent: false }, origin => {
      res.writeHead(origin.statusCode, origin.headers); origin.pipe(res);
    });
    upstream.on('error', () => { fail('env-forward-upstream'); res.destroy(); });
    req.pipe(upstream);
  });
  envServer.on('connect', connect(envProxy));
  const envPort = await listen(envServer);
  // Reserve an owned closed port for deterministic connection refusal.
  const down = net.createServer(); await new Promise(ok => down.listen(0, '127.0.0.1', ok));
  const downPort = down.address().port; await new Promise(ok => down.close(ok));
  child = spawn(resolve(process.argv[2]), [], { detached: true, stdio: ['ignore', 'inherit', 'inherit'], env: {
    PATH: '/usr/bin:/bin', LANG: 'C.UTF-8', HOME: home,
    // Distinct from each injected Environ.Map. A missing CURLOPT_PROXY=""
    // on an explicit direct call must not pass by luck in a clean process.
    http_proxy: `http://127.0.0.1:${envPort}`, https_proxy: `http://127.0.0.1:${envPort}`,
    all_proxy: `http://127.0.0.1:${envPort}`, no_proxy: '', NO_PROXY: '',
    THIN_PROXY_HTTP: `http://127.0.0.1:${httpPort}`, THIN_PROXY_HTTPS: `https://127.0.0.1:${tlsPort}`,
    THIN_DENY_PROXY_PORT: String(denyPort),
    THIN_AUX_PROXY: `http://127.0.0.1:${auxPort}`, THIN_AUX_CANCEL_PROXY: cancelMarker('proxy'), THIN_AUX_CANCEL_DIRECT: cancelMarker('direct'),
    THIN_PROXY_WARM_CLOSE: `https://127.0.0.1:${warmTlsPort}`,
    THIN_PROXY_MISMATCH: `https://localhost:${tlsPort}`, THIN_PROXY_PORT: String(proxyPort), THIN_PROXY_DOWN_PORT: String(downPort),
    THIN_ENV_PROXY: `http://127.0.0.1:${envPort}`, THIN_PROXY_CA: cert, THIN_PROXY_WRONG_CA: wrongCert, THIN_PROXY_DELTA_MARKER: marker, THIN_DIRECT_DELTA_MARKER: directMarker,
  } });
  const code = await new Promise((ok, no) => { child.once('error', no); child.once('close', (code, signal) => ok(signal ? 1 : code)); });
  child = undefined; // Already reaped: never signal its cached PID/PGID.
  console.log('proxy fixture counts:', JSON.stringify(Object.fromEntries([...counts].sort())), JSON.stringify({ ...explicit, rejectedProxyRequests, envProxy, handshakes, failures: failures.length }));
  const expected = { 'alias-direct': 1, anthropic: 2, chat: 2, disconnect: 1, responses: 2, timeout: 1, cancel: 1, 'env-http': 1, 'env-https': 1, 'env-bypass': 1 };
  const auxiliaryOps = ['get', 'form', 'empty', 'redirect', 'length_over', 'chunked_over', 'incomplete', 'cancel'];
  for (const route of ['direct', 'proxy']) for (const op of auxiliaryOps) expected[`aux-${route}-${op}`] = 1;
  // A fresh client for each case: also count wrong CA and hostname. Neither
  // negative TLS case may reach origin HTTP, nor may a redirect target or retry.
  assert.deepEqual(aux, { connects: auxiliaryOps.length + 2, tlsTunnels: auxiliaryOps.length + 2 });
  expected['stream-direct-chat'] = 1; expected['tls-ok'] = 1;
  expected['reject-direct-sink'] = 1; expected['reject-proxy-sink'] = 1;
  for (const route of ['direct', 'proxy']) for (const outcome of ['close', 'rate', 'server', 'stale']) expected[`warm-${route}-${outcome}`] = 2;
  for (const route of ['direct', 'proxy']) for (const type of ['sse', 'error'])
    for (const framing of ['length', 'chunked']) for (const size of ['exact', 'over'])
      expected[`limit-${route}-${type}-${framing}-${size}`] = type === 'sse' && framing === 'chunked' && size === 'over' ? 2 : 1;
  assert.deepEqual(Object.fromEntries([...counts].sort()), Object.fromEntries(Object.entries(expected).sort()), 'exact origin counts, negative TLS/down zero HTTP');
  // Chat/Responses/Anthropic now reuse the same tunnel for their summaries;
  // each warm pair uses one tunnel, except the peer-closed stale pair uses two.
  assert.equal(explicit.connects, 20 - 3 + 4 + 1);
  assert(warmClose.connects === 1 || warmClose.connects === 2, 'at most one internal reconnect');
  assert.equal(warmClose.tlsTunnels, warmClose.connects);
  assert.equal(denied, 1, 'CONNECT 407 may not trigger retry');
  assert.equal(rejectedProxyRequests, 1); assert.equal(explicit.tlsTunnels, explicit.connects); assert.equal(handshakes, 2);
  assert.deepEqual(envProxy, { connects: 3, tlsTunnels: 3, forwards: 1 }); // trusted, wrong CA, wrong hostname; bypass never reaches proxy.
  assert.deepEqual(failures, []); assert.equal(interrupted, false); assert.equal(code, 0);
} finally {
  clearTimeout(watchdog); kill();
  for (const s of sockets) s.destroy();
  await Promise.all(servers.map(s => new Promise(ok => s.close(ok))));
  rmSync(home, { recursive: true, force: true });
  process.removeListener('SIGINT', interrupt); process.removeListener('SIGTERM', interrupt);
}
