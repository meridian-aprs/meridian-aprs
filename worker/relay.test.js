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
        vars: { APRS_IS_SERVER: `127.0.0.1:${aprsIs.address().port}` },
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

test('passes bytes both ways unchanged', async () => {
  const { ws, tcp } = await open();
  ws.send(new TextEncoder().encode('user N0CALL pass -1\r\n'));
  assert.equal((await once(tcp, 'data'))[0].toString(), 'user N0CALL pass -1\r\n');

  tcp.write(Buffer.from([0x41, 0xff, 0x0d, 0x0a])); // Not valid UTF-8.
  const [{ data }] = await once(ws, 'message');
  assert.deepEqual([...new Uint8Array(data)], [0x41, 0xff, 0x0d, 0x0a]);
  ws.close();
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
