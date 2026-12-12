// A fetch router for smoke:ollama-cloud-vision (#498), loaded into the gateway with `node --import`.
//
// - https://ollama.com/... goes to the smoke's stub at http://127.0.0.1:<ROUTE_OLLAMA_CLOUD_PORT>/...,
//   so the gateway uses Ollama Cloud's real, fixed address and the stub receives the request.
// - Any other address that isn't loopback fails as a refused connection: nothing leaves the machine
//   and no request reaches a real model.
// ROUTE_LOG, when set, gets "loaded" when this module is imported (so a smoke can see it is in place),
// then one line per request: "routed <path>", "blocked <host>" or "passed <host>" (never a query, header
// or body).
import { appendFileSync } from "node:fs";

const realFetch = globalThis.fetch;
const port = process.env.ROUTE_OLLAMA_CLOUD_PORT;
const log = (line) => {
  if (process.env.ROUTE_LOG) appendFileSync(process.env.ROUTE_LOG, `${line}\n`);
};
const LOOPBACK = new Set(["127.0.0.1", "localhost", "[::1]", "::1"]);
log("loaded");

globalThis.fetch = async function routedFetch(input, init) {
  const original = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  let url;
  try {
    url = new URL(original);
  } catch {
    return realFetch(input, init);
  }
  if (url.hostname === "ollama.com" && url.protocol === "https:" && port) {
    const routed = new URL(`http://127.0.0.1:${port}${url.pathname}${url.search}`);
    log(`routed ${url.pathname}`);
    if (typeof input === "string" || input instanceof URL) return realFetch(routed.href, init);
    return realFetch(new Request(routed.href, input), init);
  }
  if (!LOOPBACK.has(url.hostname)) {
    log(`blocked ${url.hostname}`);
    throw new TypeError("fetch failed", { cause: Object.assign(new Error(`connect ECONNREFUSED ${url.host} (blocked in this smoke)`), { code: "ECONNREFUSED" }) });
  }
  log(`passed ${url.hostname}`);
  return realFetch(input, init);
};
