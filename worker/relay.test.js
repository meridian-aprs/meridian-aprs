// Runs the Worker in Cloudflare's own runtime, against a stand-in for APRS-IS.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:net';
import { after, before, test } from 'node:test';
import { createTestHarness } from 'wrangler';

const LIMIT = 20; // As in wrangler.jsonc.
let aprsIs, sockets, worker, origin;

before(async () => {
  sockets = [];
  aprsIs = createServer((s) => {
    s.on('error', () => {});
    sockets.push(s);
    aprsIs.emit('accepted', s);
  }).listen(0, '127.0.0.1');
  await once(aprsIs, 'listening');
  worker = createTestHarness({
    root: import.meta.dirname,
    workers: [
      {
        configPath: 'wrangler.jsonc',
        vars: {
          APRS_IS_SERVER: `127.0.0.1:${aprsIs.address().port}`,
          BLOCK_CHECK_SECONDS: 0,
        },
      },
    ],
  });
  origin = (await worker.listen()).url.origin;
});

after(async () => {
  await worker?.close();
  sockets.forEach((s) => s.destroy());
  aprsIs.close();
});

async function open() {
  const accepted = once(aprsIs, 'accepted');
  const ws = new WebSocket(`${origin.replace('http', 'ws')}/aprs-is`, {
    headers: { origin },
  });
  ws.binaryType = 'arraybuffer';
  await once(ws, 'open');
  return { ws, tcp: (await accepted)[0] };
}

const login = (callsign) => `user ${callsign} pass 12345 vers test 1\r\n`;

const block = async (callsign) =>
  (await worker.getWorker().getEnv()).BLOCKED_CALLSIGNS.put(callsign, 'test');

/** Collects what arrives until [expected] has, or until the other side closes. */
async function received(tcp, expected) {
  let text = '';
  for await (const chunk of tcp.iterator({ destroyOnReturn: false })) {
    text += chunk;
    if (text.length >= expected?.length) break;
  }
  return text;
}

test('passes bytes both ways unchanged', async () => {
  const { ws, tcp } = await open();
  const sent = login('W1ABC-7') + '#filter m/50\r\nW1ABC-7>APRS:>é\r\n';
  const bytes = new TextEncoder().encode(sent);
  ws.send(bytes.slice(0, 10)); // Lines can arrive in pieces.
  ws.send(bytes.slice(10));
  assert.equal(await received(tcp, Buffer.from(sent).toString()), sent);

  tcp.write(Buffer.from([0x41, 0xff, 0x0d, 0x0a])); // Not valid UTF-8.
  const [{ data }] = await once(ws, 'message');
  assert.deepEqual([...new Uint8Array(data)], [0x41, 0xff, 0x0d, 0x0a]);
  ws.close();
});

async function assertRefused(lines, passedOn = '') {
  const { ws, tcp } = await open();
  const answer = once(ws, 'message');
  const closed = once(ws, 'close');
  const reached = received(tcp);
  for (const line of lines) ws.send(line);
  const [{ data }] = await answer;
  // The app recognizes this line, see AprsIsConnection.
  assert.equal(new TextDecoder().decode(data), '# Login by user not allowed\r\n');
  await closed;
  assert.equal(await reached, passedOn);
}

test('refuses a blocked callsign, with any SSID', async () => {
  await block('W1BAD');
  for (const callsign of ['W1BAD', 'W1BAD-7', 'w1bad-10']) {
    await assertRefused([login(callsign), 'W1BAD>APRS:>Hi\r\n']);
  }
  const { ws, tcp } = await open();
  ws.send(login('W1BADX'));
  assert.equal(await received(tcp, login('W1BADX')), login('W1BADX'));
  ws.close();
});

test('ends the connection of someone blocked while connected', async () => {
  const { ws, tcp } = await open();
  ws.send(login('W1NEW-7'));
  await received(tcp, login('W1NEW-7'));
  tcp.write('# before\r\n');
  const [{ data }] = await once(ws, 'message');
  assert.equal(new TextDecoder().decode(data), '# before\r\n');

  await block('W1NEW');
  const closed = once(ws, 'close');
  tcp.write('# after\r\n');
  const [next] = await once(ws, 'message');
  assert.equal(new TextDecoder().decode(next.data), '# Login by user not allowed\r\n');
  await closed;
});

test('refuses anything but one login at the start', async () => {
  await assertRefused(['W1ABC>APRS:>Hi\r\n']);
  await assertRefused([' user W1BAD pass 1 vers test 1\r\n']);
  const first = login('W1ABC');
  await assertRefused([first, login('W1BAD')], first);
  const cr = first.replace('\n', '');
  await assertRefused([cr + login('W1BAD')], cr);
});

test('hangs up on a line that never ends', async () => {
  const { ws, tcp } = await open();
  tcp.resume();
  ws.send('x'.repeat(2000));
  await once(ws, 'close');
});

test('closing the page logs out of APRS-IS', async () => {
  const { ws, tcp } = await open();
  tcp.resume();
  ws.close();
  await once(tcp, 'close');
});

test('APRS-IS hanging up closes the browser side', async () => {
  const { ws, tcp } = await open();
  tcp.end();
  await once(ws, 'close');
});

test('refuses other sites, other paths and plain requests', async () => {
  const count = sockets.length;
  const status = async (path, headers) =>
    (await worker.fetch(origin + path, { headers })).status;
  const upgrade = { Upgrade: 'websocket' };
  assert.equal(await status('/aprs-is', { ...upgrade, Origin: 'https://example.com' }), 403);
  assert.equal(await status('/aprs-is', upgrade), 403);
  assert.equal(await status('/aprs-is', { Origin: origin }), 426);
  assert.equal(await status('/other', { ...upgrade, Origin: origin }), 404);
  assert.equal(sockets.length, count);
});

test('limits new connections from one address', async () => {
  // Twice the limit, since a new minute can start halfway.
  for (let i = 0; i <= 2 * LIMIT; i++) {
    const r = await worker.fetch(`${origin}/aprs-is`, {
      headers: { Upgrade: 'websocket', Origin: origin },
    });
    r.webSocket?.accept();
    r.webSocket?.close();
    if (r.status === 429) return;
  }
  assert.fail('never refused');
});
