// A fetch router for smoke:ollama-cloud-vision (#498), loaded into the gateway with `node --import`.
//
// - https://ollama.com/... goes to the smoke's stub at http://127.0.0.1:<ROUTE_OLLAMA_CLOUD_PORT>/...,
//   so the gateway uses Ollama Cloud's real, fixed address and the stub receives the request.
// - Any other address that isn't loopback fails as a refused connection: nothing leaves the machine
//   and no request reaches a real model.
// The router is the global dispatcher, not a wrapper of fetch. The gateway's outbound guard wraps the global
// dispatcher it finds, so the guard checks each request at the address the gateway sent it to (https://ollama.com,
// as in production) and the router changes the address only after the guard has let it through. Rewriting in fetch
// would hand the guard the stub's loopback address instead, and the guard would refuse a stored key bound to
// https://ollama.com as going somewhere else.
// The dispatcher is set through Pi's undici (the one the guard loads), so it holds both global slots: undici's own
// and the one Node's fetch reads. Loading that undici later keeps it, since its slot is already set.
// A fetch given a dispatcher of its own doesn't use the global one: such a request to an address that isn't
// loopback is refused here, before it is sent.
// ROUTE_LOG, when set, gets "loaded" when this module is imported (so a smoke can see it is in place),
// then one line per request: "routed <path>", "blocked <host>" or "passed <host>" (never a query, header
// or body).
import { appendFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const PROJECT_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const undici = createRequire(join(PROJECT_ROOT, "vendor/pi/packages/coding-agent/package.json"))("undici");
const port = process.env.ROUTE_OLLAMA_CLOUD_PORT;
const log = (line) => {
  if (process.env.ROUTE_LOG) appendFileSync(process.env.ROUTE_LOG, `${line}\n`);
};
const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]", "::1"]);
const refused = (host) => Object.assign(new Error(`connect ECONNREFUSED ${host} (blocked in this smoke)`), { code: "ECONNREFUSED" });

// Fail a request the way undici fails a refused connection, without opening a socket.
function failHandler(handler, error) {
  queueMicrotask(() => {
    if (typeof handler.onError === "function") handler.onError(error);
    else handler.onResponseError?.(undefined, error);
  });
  return true;
}

const agent = new undici.Agent();
const route = (dispatch) => (options, handler) => {
  let origin;
  try {
    origin = new URL(String(options.origin));
  } catch {
    log("blocked (an address that doesn't parse)");
    return failHandler(handler, refused(String(options.origin)));
  }
  if (origin.hostname === "ollama.com" && origin.protocol === "https:" && port) {
    log(`routed ${new URL(String(options.path ?? "/"), origin).pathname}`);
    return dispatch({ ...options, origin: `http://127.0.0.1:${port}` }, handler);
  }
  if (!LOOPBACK.has(origin.hostname)) {
    log(`blocked ${origin.hostname}`);
    return failHandler(handler, refused(origin.host));
  }
  log(`passed ${origin.hostname}`);
  return dispatch(options, handler);
};
undici.setGlobalDispatcher(agent.compose(route));

const realFetch = globalThis.fetch;
globalThis.fetch = async function routedFetch(input, init) {
  if (init?.dispatcher) {
    const original = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    let host;
    try {
      host = new URL(original).hostname;
    } catch {
      return realFetch(input, init);
    }
    if (!LOOPBACK.has(host)) {
      log(`blocked ${host}`);
      throw new TypeError("fetch failed", { cause: refused(host) });
    }
  }
  return realFetch(input, init);
};
log("loaded");
