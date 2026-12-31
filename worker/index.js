// Serves the web app (the static files, set up in wrangler.jsonc) and relays its
// connection to APRS-IS, which browsers can't open themselves (ADR-004).
//
// Callsigns, passcodes and messages pass through here. Never log them.

import { connect } from 'cloudflare:sockets';

const CONNECT_TIMEOUT_MS = 10_000;

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    if (url.pathname !== '/aprs-is') return refuse(404, 'Not found');
    if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
      return refuse(426, 'Expected a WebSocket');
    }
    // Browsers always send this, so other sites can't use the relay.
    if (request.headers.get('Origin') !== url.origin) {
      return refuse(403, 'Only for the Meridian web app');
    }
    const key = request.headers.get('CF-Connecting-IP') ?? 'local';
    if (!(await env.NEW_CONNECTIONS.limit({ key })).success) {
      return refuse(429, 'Too many connections');
    }

    // Never take the server from the request: that would make this a way to
    // connect to anything.
    const tcp = connect(env.APRS_IS_SERVER);
    try {
      await within(CONNECT_TIMEOUT_MS, tcp.opened);
    } catch {
      tcp.close().catch(() => {});
      return refuse(502, 'APRS-IS did not answer');
    }

    const { 0: client, 1: browser } = new WebSocketPair();
    browser.binaryType = 'arraybuffer';
    browser.accept();
    ctx.waitUntil(relay(browser, tcp));
    return new Response(null, { status: 101, webSocket: client });
  },
};

/** Passes bytes both ways until either side closes, then closes the other. */
async function relay(browser, tcp) {
  const writer = tcp.writable.getWriter();
  const hangUp = () => tcp.close().catch(() => {});
  browser.addEventListener('message', ({ data }) => {
    const bytes =
      typeof data === 'string' ? new TextEncoder().encode(data) : new Uint8Array(data);
    writer.write(bytes).catch(hangUp);
  });
  browser.addEventListener('close', hangUp);
  browser.addEventListener('error', hangUp);

  try {
    for await (const chunk of tcp.readable) browser.send(chunk);
  } catch {
    // Dropped by either side.
  }
  hangUp();
  try {
    browser.close(1000);
  } catch {
    // Already closed.
  }
}

function within(ms, promise) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('timeout')), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

const refuse = (status, text) => new Response(text, { status });
