// Serves the web app (the static files, set up in wrangler.jsonc) and relays its
// connection to APRS-IS, which browsers can't open themselves (ADR-004).
//
// Callsigns, passcodes and messages pass through here. Never log them.

import { connect } from 'cloudflare:sockets';

const CONNECT_TIMEOUT_MS = 10_000;
const MAX_LINE_BYTES = 1024;

// What the app sends first: `user W1ABC-7 pass 12345 vers meridian-aprs 1.0.0`.
const LOGIN = /^user ([A-Z0-9]{1,9})(-[A-Z0-9]{1,2})? pass -?\d+ vers /i;

// What APRS-IS servers answer themselves. The app knows it and retries slowly.
const REFUSAL = new TextEncoder().encode('# Login by user not allowed\r\n');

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
    ctx.waitUntil(relay(browser, tcp, env));
    return new Response(null, { status: 101, webSocket: client });
  },
};

/**
 * Passes bytes both ways until either side closes, then closes the other.
 * Ends the connection if the callsign it logs in with is blocked.
 */
async function relay(browser, tcp, env) {
  const writer = tcp.writable.getWriter();
  const hangUp = () => tcp.close().catch(() => {});
  const takeLines = lineSplitter();
  let callsign;
  let nextCheck = 0;

  /** Whether to go on. APRS-IS servers can block too, so errors let it pass. */
  async function allowed() {
    nextCheck = Date.now() + env.BLOCK_CHECK_SECONDS * 1000;
    return (await env.BLOCKED_CALLSIGNS.get(callsign).catch(() => null)) === null;
  }

  function refuseLogin() {
    try {
      browser.send(REFUSAL);
    } catch {
      // Already closed.
    }
    hangUp();
  }

  async function toAprsIs(data) {
    const bytes =
      typeof data === 'string' ? new TextEncoder().encode(data) : new Uint8Array(data);
    for (const line of takeLines(bytes)) {
      const text = new TextDecoder().decode(line);
      if (callsign === undefined) {
        callsign = LOGIN.exec(text)?.[1].toUpperCase();
        if (callsign === undefined || !(await allowed())) return refuseLogin();
      } else if (/^\s*user\s/i.test(text)) {
        // Some servers would accept a second login, with another callsign.
        return refuseLogin();
      }
      await writer.write(line);
    }
  }

  // One at a time, so that nothing overtakes the login while it is checked.
  let sending = Promise.resolve();
  browser.addEventListener('message', ({ data }) => {
    sending = sending.then(() => toAprsIs(data)).catch(hangUp);
  });
  browser.addEventListener('close', hangUp);
  browser.addEventListener('error', hangUp);

  try {
    for await (const chunk of tcp.readable) {
      // Servers send something every 20 seconds or so, so this needs no timer.
      if (callsign !== undefined && Date.now() >= nextCheck && !(await allowed())) {
        refuseLogin();
        break;
      }
      browser.send(chunk);
    }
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

/** Returns a function that takes bytes and gives back the lines completed. */
function lineSplitter() {
  let rest = new Uint8Array();
  return (bytes) => {
    const all = new Uint8Array(rest.length + bytes.length);
    all.set(rest);
    all.set(bytes, rest.length);
    const lines = [];
    let start = 0;
    all.forEach((byte, i) => {
      // Servers take either as the end of a line.
      if (byte !== 0x0a && byte !== 0x0d) return;
      lines.push(all.subarray(start, i + 1));
      start = i + 1;
    });
    rest = all.slice(start);
    if (rest.length > MAX_LINE_BYTES) throw new Error('line too long');
    return lines;
  };
}

function within(ms, promise) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('timeout')), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

const refuse = (status, text) => new Response(text, { status });
