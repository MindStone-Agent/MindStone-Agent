// A fetch guard for the memory embedding smokes (#411), loaded with `node --import` or imported first.
//
// - Nothing on Ollama's default port answers: every request to port 11434, on any host, fails as a refused
//   connection does. A developer's own Ollama there can't make a wrong address look right, and no request
//   ever reaches a real model.
// - OLLAMA_GUARD_ROUTE="<host:port>=<host:port>,…" delivers requests for an address no machine has (a
//   private-network address the provider is registered at) to the smoke's stub, so the gateway sees the
//   registered address and the stub receives the request. Nothing else is changed.
// - OLLAMA_GUARD_LOG, when set, gets one line per request: "blocked <url>", "routed <url> -> <url>" or
//   "passed <url>".
import { appendFileSync } from "node:fs";

const realFetch = globalThis.fetch;
const routes = new Map(
  (process.env.OLLAMA_GUARD_ROUTE ?? "")
    .split(",")
    .map((pair) => pair.trim())
    .filter(Boolean)
    .map((pair) => pair.split("=").map((side) => side.trim())),
);
const log = (line) => {
  if (process.env.OLLAMA_GUARD_LOG) appendFileSync(process.env.OLLAMA_GUARD_LOG, `${line}\n`);
};

globalThis.fetch = async function guardedFetch(input, init) {
  const original = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  let url;
  try {
    url = new URL(original);
  } catch {
    return realFetch(input, init);
  }
  if (url.port === "11434") {
    log(`blocked ${original}`);
    throw new TypeError("fetch failed", {
      cause: Object.assign(new Error(`connect ECONNREFUSED ${url.host} (nothing on Ollama's default port in this smoke)`), { code: "ECONNREFUSED" }),
    });
  }
  const target = routes.get(url.host);
  if (target) {
    const routed = new URL(original);
    routed.host = target;
    log(`routed ${original} -> ${routed.href}`);
    if (typeof input === "string" || input instanceof URL) return realFetch(routed.href, init);
    return realFetch(new Request(routed.href, input), init);
  }
  log(`passed ${original}`);
  return realFetch(input, init);
};
