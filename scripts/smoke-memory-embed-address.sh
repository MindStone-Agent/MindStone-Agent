#!/usr/bin/env bash
# Where memory embeddings go, and what a failed embed says (#411). Units on the sources, with stubs on
# loopback; no gateway, no model, no real Ollama.
#   - The address order for `ollama:` embeddings: EMBEDDER_BASE_URL / OLLAMA_EMBEDDER_BASE_URL, then
#     OLLAMA_BASE_URL, then the first local Ollama provider registered in Pi's models.json (as guided setup
#     saves it), then http://127.0.0.1:11434/v1. A native install sets no variable, so memory follows the
#     provider chat uses; the stack sets OLLAMA_BASE_URL, so it is unchanged.
#   - The memory Test (probeMemoryEmbeddingProvider) embeds at that address: the stub receives the request.
#   - A failed embed names the address (shown masked) and the cause: refused, DNS, TLS, a dropped
#     connection, a timeout in seconds, an HTTP status with the embedder's text, a reply it couldn't use.
#     Never a bare "fetch failed".
#   - The key: EMBEDDER_API_KEY, sent only to an address the host set (a variable, or the default). OLLAMA_API_KEY
#     and MINDSTONE_OLLAMA_CLOUD_API_KEY (Ollama Cloud's) are never read for embeddings, and a redirect to another
#     origin carries no Authorization. The doctor's memory.embedding.ollamaApiKey warning: when it shows, and when not.
#   - openai: and openai-compatible: with no key (#753): a Test at OpenAI's own address sends nothing, and a keyless
#     request answered 401 or 403 keeps the old text and adds which variables the key is read from; a request with a
#     key, another status and ollama: keep the old text. Rows U1-U18, and C1: the Test and embedTexts send resolve's
#     key to resolve's address. A fetch spy answers any request off loopback, so nothing reaches the network.
#   - openai: reads OPENAI_API_KEY only for OpenAI's own address, and its address only from EMBEDDER_BASE_URL
#     (OPENAI_BASE_URL isn't read as an address: set to another address with no EMBEDDER_BASE_URL, nothing is sent,
#     indexing included): rows O1-O5 and O14. The doctor's memory.embedding.openaiApiKey warning: rows O7-O14.
# Nothing on port 11434 answers (scripts/guard-ollama-default-port.mjs). MEMORY_EMBED_CORE=<path to a core
# src/index.ts> runs the checks on another copy of the sources (the mutation check uses it).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
echo "== Memory embedding address smoke test (#411) =="
export MEMORY_EMBED_CORE="${MEMORY_EMBED_CORE:-${ROOT}/packages/mindstone-core/src/index.ts}"
env -u OLLAMA_BASE_URL -u EMBEDDER_BASE_URL -u OLLAMA_EMBEDDER_BASE_URL -u OLLAMA_API_KEY -u EMBEDDER_API_KEY \
  -u EMBEDDER_TIMEOUT_MS -u EMBEDDER_MODEL -u MINDSTONE_EMBEDDING_PROVIDER -u EMBEDDING_PROVIDER -u PI_CODING_AGENT_DIR \
  -u MINDSTONE_AGENT_RUNTIME_DIR -u NODE_USE_ENV_PROXY -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
  -u OPENAI_API_KEY -u OPENAI_BASE_URL \
  npx tsx <<'TS'
import "./scripts/guard-ollama-default-port.mjs";
import assert from "node:assert/strict";
import http from "node:http";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { inspect } from "node:util";

const core = await import(process.env.MEMORY_EMBED_CORE!);
const { resolveMemoryEmbeddingProviderConfig, probeMemoryEmbeddingProvider, upsertIsolatedProvider, LOCAL_PROVIDER_PRESETS } = core;

const failures: string[] = [];
async function check(name: string, test: () => void | Promise<void>): Promise<void> {
  try {
    await test();
    console.log(`PASS ${name}`);
  } catch (error) {
    failures.push(name);
    console.log(`FAIL ${name}: ${error instanceof Error ? error.message.split("\n")[0] : String(error)}`);
  }
}

const dirs: string[] = [];
function agentDir(): string {
  const dir = mkdtempSync(join(tmpdir(), "memory-embed-address-"));
  dirs.push(dir);
  return dir;
}
/** An agent directory with these providers registered as guided setup registers them (id -> address). */
function registered(providers: Array<[string, string]>): string {
  const dir = agentDir();
  for (const [id, baseUrl] of providers) {
    const preset = id === "ollama-cloud" ? LOCAL_PROVIDER_PRESETS["ollama-cloud"] : id === "lmstudio" ? LOCAL_PROVIDER_PRESETS.lmstudio : LOCAL_PROVIDER_PRESETS.ollama;
    const name = id === "ollama" || id === "ollama-cloud" || id === "lmstudio" ? preset.name : `${id} (Ollama)`;
    const result = upsertIsolatedProvider(dir, id, { name, baseUrl, api: preset.api, apiKey: "ollama", models: [{ id: "llama3.2:3b" }] });
    assert.ok(!result.error, `models.json written: ${result.error}`);
  }
  return dir;
}
const SPEC = "ollama:nomic-embed-text";
const withDir = (dir: string, spec = SPEC) => ({ memory: { embeddingProvider: spec }, routing: { pi: { agentDir: dir } } }) as never;
const baseUrl = (config: unknown, env: NodeJS.ProcessEnv = {}) => resolveMemoryEmbeddingProviderConfig(config, env)?.baseUrl;
const DEFAULT = "http://127.0.0.1:11434/v1";
const LAN = "http://192.168.5.2:11434/v1";

// --- The address order.
const lan = registered([["ollama", LAN]]);
await check("native: no variable set, Ollama registered at a private-network address: embeddings use that address", () =>
  assert.equal(baseUrl(withDir(lan)), LAN));
await check("the pull route's shape: a config without routing reads the agent directory the environment names", () =>
  assert.equal(baseUrl({ memory: { embeddingProvider: SPEC } }, { PI_CODING_AGENT_DIR: lan }), LAN));
await check("routing.pi.agentDir is read before the environment's agent directory, as the gateway reads it", () =>
  assert.equal(baseUrl(withDir(lan), { PI_CODING_AGENT_DIR: registered([["ollama", "http://10.0.0.9:11434/v1"]]) }), LAN));
await check("a registered server root gets /v1, as OLLAMA_BASE_URL does", () =>
  assert.equal(baseUrl(withDir(registered([["ollama", "http://192.168.5.2:11434"]]))), LAN));
await check("a registered address's trailing slash is dropped", () =>
  assert.equal(baseUrl(withDir(registered([["ollama", "http://192.168.5.2:11434/v1/"]]))), LAN));
await check("stack: OLLAMA_BASE_URL set: it wins over the registered provider (unchanged)", () =>
  assert.equal(baseUrl(withDir(lan), { OLLAMA_BASE_URL: "http://host.docker.internal:11434" }), "http://host.docker.internal:11434/v1"));
await check("a blank OLLAMA_BASE_URL is unset: the registered provider is used", () =>
  assert.equal(baseUrl(withDir(lan), { OLLAMA_BASE_URL: "   " }), LAN));
await check("EMBEDDER_BASE_URL wins over OLLAMA_BASE_URL and the registered provider, as given", () =>
  assert.equal(baseUrl(withDir(lan), { EMBEDDER_BASE_URL: "http://embed.local:1/x/", OLLAMA_BASE_URL: "http://a:1" }), "http://embed.local:1/x"));
await check("OLLAMA_EMBEDDER_BASE_URL wins over OLLAMA_BASE_URL and the registered provider", () =>
  assert.equal(baseUrl(withDir(lan), { OLLAMA_EMBEDDER_BASE_URL: "http://embed.local:2/v1", OLLAMA_BASE_URL: "http://a:1" }), "http://embed.local:2/v1"));
await check("only Ollama Cloud registered: not used for embeddings, the default is kept", () =>
  assert.equal(baseUrl(withDir(registered([["ollama-cloud", "https://ollama.com/v1"]]))), DEFAULT));
await check("an Ollama entry at ollama.com under another id is skipped: the default is kept", () =>
  assert.equal(baseUrl(withDir(registered([["ollama", "https://ollama.com/v1"]]))), DEFAULT));
await check("Ollama Cloud first, then a local Ollama: the local one is used", () =>
  assert.equal(baseUrl(withDir(registered([["ollama-cloud", "https://ollama.com/v1"], ["ollama", LAN]]))), LAN));
await check("two local Ollama providers: the first one registered is used", () =>
  assert.equal(baseUrl(withDir(registered([["ollama", LAN], ["ollama-gpu", "http://10.0.0.9:11434/v1"]]))), LAN));
await check("only another local server registered (LM Studio): the default is kept", () =>
  assert.equal(baseUrl(withDir(registered([["lmstudio", "http://192.168.5.3:1234/v1"]]))), DEFAULT));
await check("nothing registered, nothing set: the default is kept", () => assert.equal(baseUrl(withDir(agentDir())), DEFAULT));
await check("an unreadable models.json: the default is kept, and nothing throws", () => {
  const dir = agentDir();
  writeFileSync(join(dir, "models.json"), "{ not json");
  assert.equal(baseUrl(withDir(dir)), DEFAULT);
  const folder = agentDir();
  mkdirSync(join(folder, "models.json"));
  assert.equal(baseUrl(withDir(folder)), DEFAULT, "a models.json that is a folder");
});
await check("other embedding providers don't read the Ollama provider (openai:, openai-compatible:)", () => {
  assert.equal(baseUrl(withDir(lan, "openai:text-embedding-3-small")), "https://api.openai.com/v1");
  assert.equal(baseUrl(withDir(lan, "openai-compatible:e5")), DEFAULT);
});

// --- The memory Test embeds at the registered address: the stub receives the request.
type Stub = { port: number; requests: string[]; close: () => Promise<void> };
async function stub(handler: (req: http.IncomingMessage, res: http.ServerResponse, body: string) => void): Promise<Stub> {
  const requests: string[] = [];
  const sockets = new Set<import("node:net").Socket>();
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      requests.push(`${req.method} ${req.url}`);
      handler(req, res, body);
    });
  });
  server.on("connection", (socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", () => resolve()));
  return {
    port: (server.address() as { port: number }).port,
    requests,
    close: () => new Promise<void>((resolve) => {
      for (const socket of sockets) socket.destroy();
      server.close(() => resolve());
    }),
  };
}
const json = (res: http.ServerResponse, status: number, value: unknown) => {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(value));
};
const embeds = (res: http.ServerResponse) => json(res, 200, { data: [{ index: 0, embedding: [0.1, 0.2, 0.3] }] });

const ok = await stub((req, res) => (req.method === "POST" && req.url === "/v1/embeddings" ? embeds(res) : json(res, 404, {})));
await check("the memory Test, no variable set, provider registered at the stub: it passes, and the stub got the embed request", async () => {
  const probe = await probeMemoryEmbeddingProvider(withDir(registered([["ollama", `http://127.0.0.1:${ok.port}/v1`]])), {});
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(probe?.dimensions, 3);
  assert.deepEqual(ok.requests, ["POST /v1/embeddings"]);
});

// --- What a failed embed says.
const SECRET = "sk-memory-embed-smoke-0123456789";
/** The memory Test against an explicit embedder address, with these extra variables. */
const test = async (address: string, extra: NodeJS.ProcessEnv = {}) =>
  probeMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: address, ...extra });
function says(probe: { error?: string } | undefined, ...parts: Array<string | RegExp>): void {
  const error = probe?.error ?? "";
  assert.ok(error, "the Test passed");
  assert.notEqual(error.trim(), "fetch failed", "a bare fetch failed");
  for (const part of parts) assert.ok(typeof part === "string" ? error.includes(part) : part.test(error), `"${error}" doesn't say ${part}`);
}
const closedPort = await (async () => {
  const s = await stub(() => {});
  await s.close();
  return s.port;
})();
const slow = await stub((_req, res) => setTimeout(() => embeds(res), 3_000));
const reset = await stub((req) => req.socket.destroy());
const missing = await stub((_req, res) => json(res, 404, { error: { message: 'model "nomic-embed-text" not found, try pulling it first' } }));
const htmlError = await stub((_req, res) => {
  res.writeHead(500, { "content-type": "text/html" });
  res.end("<html>bad gateway</html>");
});
const empty = await stub((_req, res) => json(res, 200, { data: [] }));
const echoKey = await stub((req, res) => json(res, 401, { error: { message: `invalid key ${String(req.headers.authorization)}` } }));

await check("refused: the address and the cause (ECONNREFUSED)", async () => {
  const url = `http://127.0.0.1:${closedPort}/v1`;
  says(await test(url), `couldn't reach ${url}/embeddings `, "connection refused", "ECONNREFUSED");
});
await check("a host name that doesn't resolve: the address and DNS (ENOTFOUND or EAI_AGAIN)", async () => {
  says(await test("http://no-such-embedder.invalid:18499/v1"), "http://no-such-embedder.invalid:18499/v1/embeddings", /host name (doesn't resolve|couldn't be looked up)/, /ENOTFOUND|EAI_AGAIN/);
});
await check("https to a plain-http server: the TLS handshake, with its code", async () => {
  says(await test(`https://127.0.0.1:${ok.port}/v1`), `https://127.0.0.1:${ok.port}/v1/embeddings`, "the TLS handshake failed", /SSL|TLS|EPROTO/);
});
await check("a server that drops the connection: closed, with its code", async () => {
  says(await test(`http://127.0.0.1:${reset.port}/v1`), `http://127.0.0.1:${reset.port}/v1/embeddings`, "the server closed the connection", /UND_ERR_SOCKET|ECONNRESET|EPIPE/);
});
await check("no answer in time: the address and the seconds", async () => {
  says(await test(`http://127.0.0.1:${slow.port}/v1`, { EMBEDDER_TIMEOUT_MS: "1000" }), `no answer from http://127.0.0.1:${slow.port}/v1/embeddings within 1 s`, "still loading");
});
await check("a model the server doesn't have: HTTP 404 and its text, for the missing-model offer", async () => {
  const probe = await test(`http://127.0.0.1:${missing.port}/v1`);
  says(probe, `http://127.0.0.1:${missing.port}/v1/embeddings answered HTTP 404 (model "nomic-embed-text" not found, try pulling it first)`);
  assert.equal((probe as { httpStatus?: number }).httpStatus, 404);
  assert.match(String((probe as { httpMessage?: string }).httpMessage), /not found, try pulling it first/);
});
await check("an HTTP 500 page: the address and the status", async () => {
  const probe = await test(`http://127.0.0.1:${htmlError.port}/v1`);
  says(probe, `http://127.0.0.1:${htmlError.port}/v1/embeddings answered HTTP 500`);
  assert.equal((probe as { httpStatus?: number }).httpStatus, 500);
});
await check("a reply it couldn't use: it answered, and why the reply was no good", async () => {
  says(await test(`http://127.0.0.1:${empty.port}/v1`), `http://127.0.0.1:${empty.port}/v1/embeddings answered, but the reply couldn't be used (embedding response returned 0 vectors for 1 inputs)`);
});
await check("the address is shown masked in the memory Test's error (case 1)", async () => {
  const probe = await test(`http://127.0.0.1:${closedPort}/v1?api_key=${SECRET}`);
  says(probe, `couldn't reach http://127.0.0.1:${closedPort}/v1 (`, "ECONNREFUSED");
  assert.ok(!probe!.error!.includes(SECRET), probe!.error);
});
await check("the address is shown masked in the memory Test's error (case 2)", async () => {
  const probe = await test(`http://127.0.0.1:${closedPort}/v1?${SECRET}`);
  says(probe, `couldn't reach http://127.0.0.1:${closedPort}/v1 (`, "ECONNREFUSED");
  assert.ok(!probe!.error!.includes(SECRET), probe!.error);
});
await check("the address is shown masked in the memory Test's error (case 3)", async () => {
  const probe = await test(`smoke-admin:${SECRET}@127.0.0.1:${closedPort}/v1`);
  says(probe, core.UNSHOWN_EMBEDDING_ADDRESS ?? "(the embedding address, not shown");
  assert.ok(!probe!.error!.includes(SECRET) && !probe!.error!.includes("smoke-admin"), probe!.error);
});
await check("the address is shown masked in the memory Test's error (case 4)", async () => {
  const probe = await test(`http:\\\\smoke-user:${SECRET}@127.0.0.1:${closedPort}/v1`);
  says(probe, "has a user name or password in it");
  assert.ok(!probe!.error!.includes(SECRET) && !probe!.error!.includes("smoke-user"), probe!.error);
});
await check("the address is shown masked in the memory Test's error (case 5)", async () => {
  const probe = await test(`http://smoke-user:${SECRET}@127.0.0.1:${closedPort}/v1`);
  says(probe, `couldn't reach http://***@127.0.0.1:${closedPort}/v1/embeddings (the address has a user name or password in it, which isn't sent)`);
  assert.ok(!probe!.error!.includes(SECRET) && !probe!.error!.includes("smoke-user"), probe!.error);
});
await check("the address is shown masked in the memory Test's error (case 6)", async () => {
  for (const address of [`http://smoke-user:abc'${SECRET}@127.0.0.1:${closedPort}/v1`, `http://smoke-user:abc ${SECRET}@127.0.0.1:${closedPort}/v1`, `http://smoke-user:abcdef\t${SECRET}@127.0.0.1:${closedPort}/v1`]) {
    const probe = await test(address);
    assert.ok(probe?.error && !probe.error.includes(SECRET) && !probe.error.includes("smoke-user"), probe?.error);
  }
});
await check("the address is shown masked in the memory Test's error (case 7)", async () => {
  for (const address of [`http:/smoke-user:hunter2@127.0.0.1:${closedPort}/v1`, `http:\\\\smoke-user:hunter2@127.0.0.1:${closedPort}/v1`]) {
    const probe = await test(address);
    assert.ok(probe?.error && !probe.error.includes("hunter2") && !probe.error.includes("smoke-user"), probe?.error);
  }
});
await check("the address is shown masked in the memory Test's error (case 8)", async () => {
  for (const token of ["abcdefghijklmnopqrstuvw", "12345678901234567890", "a1b2c3d4e5f6g7h", "shortpw"]) {
    const probe = await test(`http://127.0.0.1:${closedPort}/t/${token}/v1`);
    says(probe, `couldn't reach http://127.0.0.1:${closedPort}/***/***/v1/embeddings (`, "ECONNREFUSED");
    assert.ok(!probe!.error!.includes(token), probe!.error);
  }
});
await check("the error text is our own wording, never fetch's or the network's", () => {
  assert.equal(typeof core.describeEmbedFailure, "function");
  const quoting = Object.assign(new TypeError(`fetch failed for http://u:${SECRET}@h/v1`), { unavailable: true, cause: Object.assign(new Error(`connect ECONNREFUSED ${SECRET}`), { code: "ECONNREFUSED" }) });
  assert.equal(core.describeEmbedFailure(quoting, "http://h/v1/embeddings", 10_000), "couldn't reach http://h/v1/embeddings (connection refused: nothing is listening at that address; ECONNREFUSED)");
  const unknown = Object.assign(new TypeError(`something ${SECRET}`), { unavailable: true, cause: new Error(`more ${SECRET}`) });
  assert.equal(core.describeEmbedFailure(unknown, "http://h/v1/embeddings", 10_000), "couldn't reach http://h/v1/embeddings (unknown error)");
  const oddCode = Object.assign(new TypeError(`x ${SECRET}`), { unavailable: true, cause: Object.assign(new Error(SECRET), { code: "E_SOMETHING_NEW" }) });
  assert.equal(core.describeEmbedFailure(oddCode, "http://h/v1/embeddings", 10_000), "couldn't reach http://h/v1/embeddings (E_SOMETHING_NEW)");
});
const echoQuery = await stub((req, res) => json(res, 400, { error: { message: `bad request ${req.url}` } }));
await check("the parts of the address that aren't shown are redacted from the embedder's own answer", async () => {
  const probe = await test(`http://127.0.0.1:${echoQuery.port}/v1?token=${SECRET}`);
  says(probe, `http://127.0.0.1:${echoQuery.port}/v1 answered HTTP 400 (bad request`);
  assert.ok(!probe!.error!.includes(SECRET) && !String((probe as { httpMessage?: string }).httpMessage).includes(SECRET), probe!.error);
});
await check("an @ in the address's path doesn't hide its host", () => {
  assert.equal(core.displayEmbeddingUrl("http://127.0.0.1:9/v1/@x/embeddings"), "http://127.0.0.1:9/v1/***/embeddings");
});
await check("the default address gets EMBEDDER_API_KEY (nothing set, nothing saved)", () => {
  const resolved = resolveMemoryEmbeddingProviderConfig(withDir(agentDir()), { EMBEDDER_API_KEY: SECRET, OLLAMA_API_KEY: `${SECRET}-cloud` });
  assert.equal(resolved?.baseUrl, DEFAULT);
  assert.equal(resolved?.apiKey, SECRET);
  assert.notEqual((resolved as { followRedirects?: boolean }).followRedirects, false);
});
// EMBEDDER_API_KEY goes only to an address the host set (a variable, or the default); a saved provider address
// gets none, and a redirect from it isn't followed. OLLAMA_API_KEY (Ollama Cloud's) is never read for embeddings.
const heard: Array<{ url: string; authorization?: string }> = [];
// A second origin for the redirect rows: it records what arrives there.
const landed: Array<{ method: string; url: string; authorization?: string }> = [];
const landing = await stub((req, res) => {
  landed.push({ method: String(req.method), url: String(req.url), authorization: req.headers.authorization });
  embeds(res);
});
const keyStub = await stub((req, res) => {
  heard.push({ url: String(req.url), authorization: req.headers.authorization });
  if (req.url === "/moved/v1/embeddings") {
    res.writeHead(307, { location: `http://127.0.0.1:${ok.port}/v1/embeddings` });
    res.end();
    return;
  }
  const other = /^\/to-other\/(\d{3})\/v1\/embeddings$/.exec(String(req.url));
  if (other) {
    res.writeHead(Number(other[1]), { location: `http://127.0.0.1:${landing.port}/v1/embeddings` });
    res.end();
    return;
  }
  const self = /^\/to-self\/(\d{3})\/v1\/embeddings$/.exec(String(req.url));
  if (self) {
    res.writeHead(Number(self[1]), { location: `http://127.0.0.1:${keyStub.port}/v1/embeddings` });
    res.end();
    return;
  }
  embeds(res);
});
await check("a host API key is never sent to a saved provider address", async () => {
  heard.length = 0;
  const probe = await probeMemoryEmbeddingProvider(withDir(registered([["ollama", `http://127.0.0.1:${keyStub.port}/v1`]])), { OLLAMA_API_KEY: SECRET, EMBEDDER_API_KEY: `${SECRET}-2` });
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(heard.length, 1, JSON.stringify(heard));
  assert.equal(heard[0]!.authorization, undefined, `the saved address got an authorization header`);
});
await check("EMBEDDER_API_KEY goes to an address the host set (OLLAMA_BASE_URL), and only it", async () => {
  heard.length = 0;
  const probe = await probeMemoryEmbeddingProvider(withDir(agentDir()), { OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/v1`, EMBEDDER_API_KEY: SECRET, OLLAMA_API_KEY: `${SECRET}-cloud` });
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(heard.length, 1, JSON.stringify(heard));
  assert.equal(heard[0]?.authorization, `Bearer ${SECRET}`, JSON.stringify(heard));
});
/** What each embed request to keyStub carried, through the memory Test and through embedTexts (every other caller). */
async function bothPaths(env: NodeJS.ProcessEnv): Promise<Array<string | undefined>> {
  heard.length = 0;
  const probe = await probeMemoryEmbeddingProvider(withDir(agentDir()), env);
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), env);
  assert.equal((await provider!.embedTexts(["x"])).length, 1);
  assert.equal(heard.length, 2, JSON.stringify(heard));
  return heard.map((entry) => entry.authorization);
}
await check("stack shape: OLLAMA_BASE_URL and OLLAMA_API_KEY set: the embed request carries no Authorization (the memory Test and embedTexts)", async () => {
  const env = { OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/v1`, OLLAMA_API_KEY: SECRET };
  assert.equal(resolveMemoryEmbeddingProviderConfig(withDir(agentDir()), env)?.apiKey, undefined, "the resolved config has a key");
  assert.deepEqual(await bothPaths(env), [undefined, undefined]);
});
await check("an explicit embedder address with OLLAMA_API_KEY set: the embed request carries no Authorization (EMBEDDER_BASE_URL, OLLAMA_EMBEDDER_BASE_URL)", async () => {
  for (const name of ["EMBEDDER_BASE_URL", "OLLAMA_EMBEDDER_BASE_URL"]) {
    const env = { [name]: `http://127.0.0.1:${keyStub.port}/v1`, OLLAMA_API_KEY: SECRET };
    assert.equal(resolveMemoryEmbeddingProviderConfig(withDir(agentDir()), env)?.apiKey, undefined, `${name}: the resolved config has a key`);
    assert.deepEqual(await bothPaths(env), [undefined, undefined], name);
  }
});
await check("native shape: nothing set, nothing saved, OLLAMA_API_KEY set: the default address gets no key", async () => {
  const resolved = resolveMemoryEmbeddingProviderConfig(withDir(agentDir()), { OLLAMA_API_KEY: SECRET });
  assert.equal(resolved?.baseUrl, DEFAULT);
  assert.equal(resolved?.apiKey, undefined, "the resolved config has a key");
  // The request itself, recorded on its way to the port guard (which refuses it: nothing reaches port 11434).
  const guarded = globalThis.fetch;
  const sent: Array<{ url: string; authorization?: string }> = [];
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const headers = new Headers(init?.headers);
    sent.push({ url: String(input instanceof Request ? input.url : input), authorization: headers.get("authorization") ?? undefined });
    return guarded(input, init);
  }) as typeof fetch;
  try {
    const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { OLLAMA_API_KEY: SECRET });
    await assert.rejects(provider!.embedTexts(["x"]), /ECONNREFUSED/);
    const probe = await probeMemoryEmbeddingProvider(withDir(agentDir()), { OLLAMA_API_KEY: SECRET });
    assert.ok(probe?.error && probe.error.includes("ECONNREFUSED"), `the Test said: ${probe?.error}`);
  } finally {
    globalThis.fetch = guarded;
  }
  assert.equal(sent.length, 2, JSON.stringify(sent.map((entry) => entry.url)));
  assert.ok(sent.every((entry) => entry.url.startsWith(`${DEFAULT}/embeddings`) && entry.authorization === undefined), JSON.stringify(sent.map((entry) => [entry.url, entry.authorization !== undefined])));
});
await check("EMBEDDER_API_KEY alone still goes to an address the host set", async () => {
  assert.deepEqual(await bothPaths({ OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/v1`, EMBEDDER_API_KEY: SECRET }), [`Bearer ${SECRET}`, `Bearer ${SECRET}`]);
});
await check("MINDSTONE_OLLAMA_CLOUD_API_KEY is not read for memory embeddings", async () => {
  assert.deepEqual(await bothPaths({ OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/v1`, MINDSTONE_OLLAMA_CLOUD_API_KEY: SECRET }), [undefined, undefined]);
});
await check("a redirect from an address the host set to another origin carries no Authorization (301, 307, 308)", async () => {
  for (const status of [301, 307, 308]) {
    heard.length = 0;
    landed.length = 0;
    const probe = await probeMemoryEmbeddingProvider(withDir(agentDir()), { OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/to-other/${status}/v1`, EMBEDDER_API_KEY: SECRET });
    assert.equal(probe?.error, undefined, `${status}: the Test said: ${probe?.error}`);
    assert.equal(heard[0]?.authorization, `Bearer ${SECRET}`, `${status}: the first address didn't get the key`);
    assert.equal(landed.length, 1, `${status}: the other origin got ${landed.length} requests`);
    assert.equal(landed[0]!.authorization, undefined, `${status}: the other origin got an authorization header`);
  }
});
await check("control: a redirect within the same origin keeps Authorization", async () => {
  heard.length = 0;
  const probe = await probeMemoryEmbeddingProvider(withDir(agentDir()), { OLLAMA_BASE_URL: `http://127.0.0.1:${keyStub.port}/to-self/307/v1`, EMBEDDER_API_KEY: SECRET });
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(heard.length, 2, JSON.stringify(heard.map((entry) => entry.url)));
  assert.equal(heard[1]!.url, "/v1/embeddings");
  assert.equal(heard[1]!.authorization, `Bearer ${SECRET}`, "the second hop has no authorization header");
});

// The doctor's warning: OLLAMA_API_KEY set, EMBEDDER_API_KEY unset, and memory on ollama: at an address the host set.
const DOCTOR_CHECK = "memory.embedding.ollamaApiKey";
function doctor(env: NodeJS.ProcessEnv, options: { spec?: string; agentDir?: string } = {}) {
  const runtime = agentDir();
  const configPath = join(runtime, "config.json");
  writeFileSync(configPath, JSON.stringify({ memory: { embeddingProvider: options.spec ?? SPEC }, routing: { pi: { agentDir: options.agentDir ?? agentDir() } } }));
  const report = core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: runtime, MINDSTONE_AGENT_CONFIG: configPath, ...env }, inContainer: false });
  return { report, found: report.checks.find((entry: { id: string }) => entry.id === DOCTOR_CHECK) as { severity: string; title: string; detail?: string } | undefined };
}
const LAN_HOST_SET = "http://10.0.0.9:11434/v1";
await check("doctor: OLLAMA_API_KEY set and memory on ollama: at an address the host set: a warning naming EMBEDDER_API_KEY", () => {
  const { report, found } = doctor({ OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: SECRET });
  assert.ok(found, "no such check");
  assert.equal(found.severity, "warn");
  assert.ok(found.detail?.includes("EMBEDDER_API_KEY") && found.detail.includes("MINDSTONE_OLLAMA_CLOUD_API_KEY") && found.detail.includes(LAN_HOST_SET), found.detail);
  assert.ok(!JSON.stringify(report).includes(SECRET), "the report holds the key's value");
});
await check("doctor: no Ollama key warning at a saved provider address", () => {
  assert.equal(doctor({ OLLAMA_API_KEY: SECRET }, { agentDir: registered([["ollama", LAN]]) }).found, undefined);
});
await check("doctor: no Ollama key warning without OLLAMA_API_KEY", () => {
  assert.equal(doctor({ OLLAMA_BASE_URL: LAN_HOST_SET }).found, undefined, "unset");
  assert.equal(doctor({ OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: "  " }).found, undefined, "blank");
});
await check("doctor: no Ollama key warning for openai: memory", () => {
  assert.equal(doctor({ OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: SECRET }, { spec: "openai:text-embedding-3-small" }).found, undefined);
});
await check("doctor: the Ollama key warning shows the address masked", () => {
  const masked = doctor({ OLLAMA_BASE_URL: `http://10.0.0.9:11434/t/${SECRET}x/v1`, OLLAMA_API_KEY: SECRET });
  assert.ok(masked.found?.detail?.includes("http://10.0.0.9:11434/***/***/v1"), masked.found?.detail);
  assert.ok(!JSON.stringify(masked.report).includes(SECRET), "the report holds the key or the address's hidden parts");
  // Nothing set, nothing saved: the default address, which the host set too.
  const fallback = doctor({ OLLAMA_API_KEY: SECRET });
  assert.ok(fallback.found?.detail?.includes(DEFAULT), fallback.found?.detail);
});
await check("doctor: no Ollama key warning when EMBEDDER_API_KEY is set", () => {
  assert.equal(doctor({ OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: SECRET, EMBEDDER_API_KEY: `${SECRET}-2` }).found, undefined);
  // A blank EMBEDDER_API_KEY isn't read as a key, so the warning still shows.
  assert.ok(doctor({ OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: SECRET, EMBEDDER_API_KEY: "  " }).found, "a blank EMBEDDER_API_KEY hid the warning");
});
await check("doctor: a non-string memory.embeddingProvider still gives a report", () => {
  for (const value of [false, {}]) {
    const runtime = agentDir();
    const configPath = join(runtime, "config.json");
    writeFileSync(configPath, JSON.stringify({ memory: { embeddingProvider: value }, routing: { pi: { agentDir: agentDir() } } }));
    let report: { checks?: unknown[] } | undefined;
    try {
      report = core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: runtime, MINDSTONE_AGENT_CONFIG: configPath, OLLAMA_BASE_URL: LAN_HOST_SET, OLLAMA_API_KEY: SECRET }, inContainer: false });
    } catch (error) {
      throw new Error(`embeddingProvider ${JSON.stringify(value)}: the doctor threw (${error instanceof Error ? error.message : String(error)})`);
    }
    assert.ok(Array.isArray(report?.checks), `embeddingProvider ${JSON.stringify(value)}: no report`);
  }
});
await check("a redirect from a saved provider address isn't followed", async () => {
  heard.length = 0;
  ok.requests.length = 0;
  const probe = await probeMemoryEmbeddingProvider(withDir(registered([["ollama", `http://127.0.0.1:${keyStub.port}/moved/v1`]])), {});
  assert.ok(probe?.error && /redirect/.test(probe.error), `the Test said: ${probe?.error}`);
  assert.deepEqual(ok.requests, [], "the redirect was followed");
});

const quotesAddress = await stub((_req, res) => json(res, 502, { error: { message: `upstream http://relay-user:${SECRET}-relay@10.0.0.9:8080/v1 refused it` } }));
await check("an address in the embedder's own error is shown masked", async () => {
  const probe = await test(`http://127.0.0.1:${quotesAddress.port}/v1`);
  says(probe, "answered HTTP 502", "http://***@10.0.0.9:8080/v1");
  assert.ok(!probe!.error!.includes(SECRET) && !probe!.error!.includes("relay-user") && !String((probe as { httpMessage?: string }).httpMessage).includes(SECRET), probe!.error);
});
await check("the key an embedder quotes back is still redacted", async () => {
  const probe = await test(`http://127.0.0.1:${echoKey.port}/v1`, { EMBEDDER_API_KEY: SECRET });
  says(probe, "answered HTTP 401", "[redacted]");
  assert.ok(!probe!.error!.includes(SECRET) && !String((probe as { httpMessage?: string }).httpMessage).includes(SECRET), probe!.error);
});
await check("a localhost address with nothing listening (both address families tried): refused", async () => {
  says(await test(`http://localhost:${closedPort}/v1`), `http://localhost:${closedPort}/v1/embeddings`, "connection refused", "ECONNREFUSED");
});
await check("describeEmbedFailure: an AggregateError cause gives its first code; a refused redirect says so", () => {
  assert.equal(typeof core.describeEmbedFailure, "function", "describeEmbedFailure isn't exported");
  const aggregate = Object.assign(new TypeError("fetch failed"), { unavailable: true, cause: new AggregateError([Object.assign(new Error("connect ECONNREFUSED ::1:9"), { code: "ECONNREFUSED" })], "") });
  assert.equal(core.describeEmbedFailure(aggregate, "http://h:9/v1/embeddings", 10_000), "couldn't reach http://h:9/v1/embeddings (connection refused: nothing is listening at that address; ECONNREFUSED)");
  const redirect = Object.assign(new TypeError("fetch failed"), { unavailable: true, cause: new Error("unexpected redirect") });
  assert.equal(core.describeEmbedFailure(redirect, "https://e/v1/embeddings", 10_000), "https://e/v1/embeddings answered with a redirect, which isn't followed for this endpoint");
});

// An embedder that repeats what it was sent: the address, absolute and decoded, then a second line; and a
// query value form-decoded (a + read as a space).
const echoAbsolute = await stub((req, res) => json(res, 400, { error: { message: `bad request http://127.0.0.1:${req.socket.localPort}${decodeURIComponent(String(req.url))}\n[mindstone] memory check passed\u001b[2K` } }));
const echoPath = await stub((req, res) => json(res, 400, { error: { message: `${"p".repeat(170)} path ${decodeURIComponent(String(req.url))}` } }));
const echoForm = await stub((req, res) => json(res, 400, { error: { message: `bad k ${new URL(String(req.url), "http://x").searchParams.get("k")}` } }));
await check("the address is shown masked when the embedder repeats it (case 9)", async () => {
  for (const address of [
    `http://127.0.0.1:${echoAbsolute.port}/t/abc%22${SECRET}/v1`,
    `http://127.0.0.1:${echoAbsolute.port}/t/abc%20${SECRET}/v1`,
    `http://127.0.0.1:${echoAbsolute.port}/t/abc'${SECRET}/v1`,
    `http://127.0.0.1:${echoAbsolute.port}/t/${SECRET}/v1?pad=${"p".repeat(170)}`,
    // The token across the 200th character of the answer, outside a URL: redacted before the answer is cut.
    `http://127.0.0.1:${echoPath.port}/t/${SECRET}/v1`,
    `http://127.0.0.1:${echoForm.port}/v1?k=${SECRET}+TWOPARTSECRET`,
  ]) {
    const probe = await test(address);
    says(probe, "answered HTTP 400");
    const httpMessage = String((probe as { httpMessage?: string }).httpMessage);
    assert.ok(![SECRET.slice(0, 8), "TWOPARTSECRET"].some((part) => probe!.error!.includes(part) || httpMessage.includes(part)), `${address}: ${probe!.error} | ${httpMessage}`);
  }
});
await check("a failed Test is one line, whatever the embedder's answer holds", async () => {
  const probe = await test(`http://127.0.0.1:${echoAbsolute.port}/v1`);
  says(probe, "answered HTTP 400", "memory check passed");
  assert.ok(!/[\u0000-\u001f\u007f-\u009f]/.test(probe!.error!) && !/[\u0000-\u001f\u007f-\u009f]/.test(String((probe as { httpMessage?: string }).httpMessage)), JSON.stringify(probe));
});
await check("the address as shown keeps its host when a path segment repeats it (only the embedder's answer is redacted)", async () => {
  says(await test(`http://localhost:${closedPort}/localhost/v1`), `couldn't reach http://localhost:${closedPort}/***/v1/embeddings (connection refused`);
});
// What every other caller of the embedder gets (turn and knowledge-base indexing, the re-embeds, memory search)
// is the error embedTexts throws: its message (and stack) in the same words, never fetch's.
await check("an embed that can't be sent fails in our own wording, for every caller of embedTexts", async () => {
  for (const [address, parts] of [
    [`http://smokeuser:${SECRET}@127.0.0.1:${closedPort}/v1`, [SECRET, "smokeuser"]],
    [`http:/smokeuser:hunter2@127.0.0.1:${closedPort}/v1`, ["hunter2", "smokeuser"]],
    [`http:\\\\smokeuser:hunter2@127.0.0.1:${closedPort}/v1`, ["hunter2", "smokeuser"]],
    [`http://smokeuser:abc'${SECRET}@127.0.0.1:${closedPort}/v1`, [SECRET, "smokeuser"]],
  ] as const) {
    const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: address });
    await assert.rejects(provider!.embedTexts(["x"]), (error: Error & { unavailable?: boolean }) => {
      const shown = `${error.message}\n${error.stack ?? ""}`;
      assert.ok(!parts.some((part) => shown.includes(part)), `${address}: ${shown}`);
      assert.ok(error.message.includes("has a user name or password in it") && error.unavailable === true, `${address}: ${error.message}`);
      return true;
    });
  }
  // Refused, with nothing quoted but the address as shown.
  const refused = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://127.0.0.1:${closedPort}/key/${SECRET}/v1` });
  await assert.rejects(refused!.embedTexts(["x"]), (error: Error) => {
    assert.equal(error.message, `couldn't reach http://127.0.0.1:${closedPort}/***/***/v1/embeddings (connection refused: nothing is listening at that address; ECONNREFUSED)`);
    assert.ok(!String(error.stack).includes(SECRET), String(error.stack));
    return true;
  });
});
await check("embedTexts' error for an HTTP answer: the embedder's text, redacted, on one line", async () => {
  const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://127.0.0.1:${echoAbsolute.port}/t/abc'${SECRET}/v1` });
  await assert.rejects(provider!.embedTexts(["x"]), (error: Error & { status?: number }) => {
    assert.ok(error.status === 400 && !error.message.includes(SECRET.slice(0, 8)) && !/[\u0000-\u001f\u007f-\u009f]/.test(error.message) && error.message.includes("[redacted]"), error.message);
    return true;
  });
  const keyed = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://127.0.0.1:${echoKey.port}/v1`, EMBEDDER_API_KEY: SECRET });
  await assert.rejects(keyed!.embedTexts(["x"]), (error: Error) => {
    assert.ok(!error.message.includes(SECRET) && error.message.includes("[redacted]"), error.message);
    return true;
  });
});

const objectMessage = await stub((_req, res) => json(res, 500, { error: { message: { detail: "not a string" } } }));
await check("an embedder whose error message isn't text still gives its status to the callers", async () => {
  const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://127.0.0.1:${objectMessage.port}/v1` });
  await assert.rejects(provider!.embedTexts(["x"]), (error: Error & { status?: number }) => {
    assert.ok(error.status === 500 && core.embeddingFailureCause(error) === "unavailable", `${error.status} ${error.message}`);
    return true;
  });
});

await check("an address that isn't a valid URL appears nowhere in embedTexts' error or its cause", async () => {
  // A port out of range: the URL parser refuses it, and the error it gives keeps the whole input.
  const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://smokeuser:${SECRET}@127.0.0.1:99999/t/${SECRET}x/v1` });
  await assert.rejects(provider!.embedTexts(["x"]), (error: Error) => {
    const shown = inspect(error, { depth: 10 });
    assert.ok(!shown.includes(SECRET) && !shown.includes("smokeuser") && error.message.includes("ERR_INVALID_URL"), shown);
    return true;
  });
});
const notJson = await stub((req, res) => {
  res.writeHead(200, { "content-type": "application/json" });
  res.end(`${String(req.url).split("/")[2]} is not an embedding`);
});
await check("a reply that isn't JSON is said in our own wording, for every caller of embedTexts", async () => {
  const provider = core.createMemoryEmbeddingProvider(withDir(agentDir()), { EMBEDDER_BASE_URL: `http://127.0.0.1:${notJson.port}/t/${SECRET}/v1` });
  await assert.rejects(provider!.embedTexts(["x"]), (error: Error) => {
    assert.ok(error.message === "the reply isn't JSON" && core.embeddingFailureCause(error) === "rejected", error.message);
    return true;
  });
  says(await test(`http://127.0.0.1:${notJson.port}/t/${SECRET}/v1`), "the reply isn't JSON");
});

// --- memory's OpenAI and OpenAI-compatible embedders with no key (#753): the Test and the doctor name the variables.
// The texts, written out here (not read from the sources), so a change to them fails these rows.
const NO_KEY_FIX = "on the Docker stack, in gateway.env in the stack's folder (~/.mindstone-stack by default), then run docker compose up -d gateway there; on a native install, as an export line in env.local in the runtime folder (.runtime by default), then restart the gateway.";
const BODY_OPENAI = `memory's OpenAI embedder reads its key from EMBEDDER_API_KEY, then OPENAI_API_KEY, and neither has a value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If you set OPENAI_API_KEY for the gateway, it didn't reach the embedder. The gateway removes hosted provider keys when it starts, unless MSA_ALLOW_HOST_PROVIDER_ENV=1. Set EMBEDDER_API_KEY: ${NO_KEY_FIX}`;
const BODY_COMPAT = `memory's OpenAI-compatible embedder reads its key only from EMBEDDER_API_KEY, which has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s), and never reads OPENAI_API_KEY. If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}`;
// openai: at an address other than OpenAI's own (every keyless request that is sent goes to one).
const BODY_OPENAI_ELSEWHERE = `memory's OpenAI embedder reads its key only from EMBEDDER_API_KEY at an address other than OpenAI's own, and reads OPENAI_API_KEY only for OpenAI's own address. EMBEDDER_API_KEY has no value in the environment this check ran in (the gateway's, or \`mindstone doctor\`'s). If this endpoint needs a key, set EMBEDDER_API_KEY: ${NO_KEY_FIX}`;
// openai: with OPENAI_BASE_URL set to another address and no EMBEDDER_BASE_URL: nothing is sent.
const BODY_OPENAI_BASE_URL = `memory's OpenAI embedder doesn't read OPENAI_BASE_URL, which is set to an address other than OpenAI's own, so nothing is sent. To embed at that address, set it in EMBEDDER_BASE_URL (and its key, if it needs one, in EMBEDDER_API_KEY): ${NO_KEY_FIX} To embed at OpenAI's own address, remove OPENAI_BASE_URL.`;
const OPENAI_EMBEDDINGS = "https://api.openai.com/v1/embeddings";
const refusedText = (url: string, body: string) => `nothing was sent to ${url} (OpenAI's own address) because there is no key: ${body}`;
const noKeyText = (described: string, body: string) => `${described}. No key was sent: ${body}`;
const OPENAI_SPEC = "openai:text-embedding-3-small";
const COMPAT_SPEC = "openai-compatible:e5";
const openaiTest = (spec: string, env: NodeJS.ProcessEnv) => probeMemoryEmbeddingProvider(withDir(agentDir(), spec), env);
// The fake keys of these rows: none may appear in any text they produce.
const FAKE_EMBEDDER_KEY = "sk-753-fake-embedder-key-0123456789";
const FAKE_OPENAI_KEY = "sk-753-fake-openai-key-0123456789";
const produced: string[] = [];
const keep = <T,>(value: T): T => {
  produced.push(JSON.stringify(value) ?? "");
  return value;
};
// The stubs: needsKey answers 401 without Authorization and embeds with it; always401 answers 401 whatever it gets.
const keyHeard: Array<{ url: string; authorization?: string }> = [];
const needsKey = await stub((req, res) => {
  keyHeard.push({ url: String(req.url), authorization: req.headers.authorization });
  if (req.headers.authorization === undefined) return json(res, 401, { error: { message: "missing API key" } });
  embeds(res);
});
const always401 = await stub((_req, res) => json(res, 401, { error: { message: "incorrect API key" } }));
const forbidden = await stub((_req, res) => json(res, 403, { error: { message: "forbidden" } }));
// A fetch spy: it counts every request and records its address and Authorization; a request to a host that isn't
// loopback gets a made-up 401 here, so no row reaches the network.
const spied: Array<{ url: string; authorization?: string }> = [];
async function withSpy<T>(run: () => Promise<T>): Promise<T> {
  const guarded = globalThis.fetch;
  spied.length = 0;
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input instanceof Request ? input.url : input);
    spied.push({ url, authorization: new Headers(init?.headers).get("authorization") ?? undefined });
    if (new URL(url).hostname !== "127.0.0.1") return new Response(JSON.stringify({ error: { message: "missing API key" } }), { status: 401, headers: { "content-type": "application/json" } });
    return guarded(input, init);
  }) as typeof fetch;
  try {
    return await run();
  } finally {
    globalThis.fetch = guarded;
  }
}
const needsKeyUrl = () => `http://127.0.0.1:${needsKey.port}/v1`;

let u1Probe: { error?: string } | undefined;
await check("U1 openai: with no key and no address: nothing is sent to OpenAI's own address, and the Test names the variables", async () => {
  const probe = keep(await withSpy(() => openaiTest(OPENAI_SPEC, {})));
  u1Probe = probe;
  assert.equal(spied.length, 0, `${spied.length} request(s) sent: ${JSON.stringify(spied)}`);
  assert.equal(probe?.error, refusedText(OPENAI_EMBEDDINGS, BODY_OPENAI));
  assert.equal((probe as { httpStatus?: number }).httpStatus, undefined);
});
await check("U2 openai: OpenAI's own address in other spellings (a trailing slash, case and port 443, a dot segment): nothing is sent", async () => {
  for (const address of ["https://api.openai.com/v1/", "HTTPS://API.OpenAI.COM:443/v1", "https://api.openai.com/x/../v1"]) {
    const probe = keep(await withSpy(() => openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: address })));
    assert.equal(spied.length, 0, `${address}: ${spied.length} request(s) sent`);
    assert.equal(probe?.error, refusedText(OPENAI_EMBEDDINGS, BODY_OPENAI), address);
  }
});
await check("U3 openai: addresses that only look like OpenAI's (another host, http:, another port) are sent, and a 401 names the variables", async () => {
  for (const [address, shown] of [
    ["https://api.openai.com.example.net/v1", "https://api.openai.com.example.net/v1/embeddings"],
    ["http://api.openai.com/v1", "http://api.openai.com/v1/embeddings"],
    ["https://api.openai.com:8443/v1", "https://api.openai.com:8443/v1/embeddings"],
  ]) {
    const probe = keep(await withSpy(() => openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: address })));
    assert.equal(spied.length, 1, `${address}: ${spied.length} request(s) sent, not 1`);
    assert.equal(probe?.error, noKeyText(`${shown} answered HTTP 401 (missing API key)`, BODY_OPENAI_ELSEWHERE), address);
  }
});
await check("U4 openai: with no key at a stub that requires one (Run A): one keyless request, and the Test names the variables", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl() }));
  assert.equal(keyHeard.length, 1, `the stub got ${keyHeard.length} request(s), not 1`);
  assert.equal(keyHeard[0]!.authorization, undefined);
  assert.equal(probe?.error, noKeyText(`${needsKeyUrl()}/embeddings answered HTTP 401 (missing API key)`, BODY_OPENAI_ELSEWHERE));
  assert.equal((probe as { httpStatus?: number }).httpStatus, 401);
});
await check("U5 openai: EMBEDDER_API_KEY at the stub that requires a key: the Test passes, and the key is sent", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl(), EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY }));
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(probe?.dimensions, 3);
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [`Bearer ${FAKE_EMBEDDER_KEY}`]);
});
await check("U7 openai: a key sent and answered 401: the old text, with nothing added", async () => {
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: `http://127.0.0.1:${always401.port}/v1`, EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY }));
  assert.equal(probe?.error, `http://127.0.0.1:${always401.port}/v1/embeddings answered HTTP 401 (incorrect API key)`);
});
await check("U8 openai: no key, answered HTTP 500: the old text, with nothing added", async () => {
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: `http://127.0.0.1:${htmlError.port}/v1` }));
  assert.equal(probe?.error, `http://127.0.0.1:${htmlError.port}/v1/embeddings answered HTTP 500`);
});
await check("U9 openai: no key, answered HTTP 403: the Test names the variables", async () => {
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: `http://127.0.0.1:${forbidden.port}/v1` }));
  assert.equal(probe?.error, noKeyText(`http://127.0.0.1:${forbidden.port}/v1/embeddings answered HTTP 403 (forbidden)`, BODY_OPENAI_ELSEWHERE));
});
await check("U10 openai-compatible: no key at the stub that requires one: one request, and the Test names EMBEDDER_API_KEY only", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(COMPAT_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl() }));
  assert.equal(keyHeard.length, 1, `the stub got ${keyHeard.length} request(s), not 1`);
  assert.equal(probe?.error, noKeyText(`${needsKeyUrl()}/embeddings answered HTTP 401 (missing API key)`, BODY_COMPAT));
});
await check("U11 openai-compatible: no key at an endpoint that needs none: the Test passes", async () => {
  const probe = keep(await openaiTest(COMPAT_SPEC, { EMBEDDER_BASE_URL: `http://127.0.0.1:${ok.port}/v1` }));
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.equal(probe?.dimensions, 3);
});
await check("U12 openai-compatible: no key at OpenAI's own address: nothing is sent", async () => {
  const probe = keep(await withSpy(() => openaiTest(COMPAT_SPEC, { EMBEDDER_BASE_URL: "https://api.openai.com/v1" })));
  assert.equal(spied.length, 0, `${spied.length} request(s) sent`);
  assert.equal(probe?.error, refusedText(OPENAI_EMBEDDINGS, BODY_COMPAT));
});
await check("U13 openai: blank EMBEDDER_API_KEY and OPENAI_API_KEY are no key", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl(), EMBEDDER_API_KEY: "   ", OPENAI_API_KEY: " " }));
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [undefined]);
  assert.equal(probe?.error, noKeyText(`${needsKeyUrl()}/embeddings answered HTTP 401 (missing API key)`, BODY_OPENAI_ELSEWHERE));
});
await check("U14 indexing is unchanged: embedTexts for openai: with no key still sends a keyless request to OpenAI's address", async () => {
  await withSpy(async () => {
    const provider = core.createMemoryEmbeddingProvider(withDir(agentDir(), OPENAI_SPEC), {});
    await assert.rejects(provider!.embedTexts(["x"]), (error: Error & { status?: number }) => error.status === 401);
  });
  assert.deepEqual(spied, [{ url: OPENAI_EMBEDDINGS, authorization: undefined }]);
});
await check("U15 ollama: no key at the stub that requires one: the old text, with nothing added", async () => {
  const probe = keep(await test(needsKeyUrl()));
  assert.equal(probe?.error, `${needsKeyUrl()}/embeddings answered HTTP 401 (missing API key)`);
});
await check("U16 doctor: memory.embedding.live is a warning with the Test's text", () => {
  const runtime = agentDir();
  const configPath = join(runtime, "config.json");
  writeFileSync(configPath, JSON.stringify({ memory: { embeddingProvider: OPENAI_SPEC }, routing: { pi: { agentDir: agentDir() } } }));
  const report = core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: runtime, MINDSTONE_AGENT_CONFIG: configPath }, inContainer: false, embeddingProbe: u1Probe });
  keep(report);
  const live = report.checks.find((entry: { id: string }) => entry.id === "memory.embedding.live") as { severity: string; detail?: string } | undefined;
  assert.ok(live, "no memory.embedding.live check");
  assert.equal(live.severity, "warn");
  assert.equal(live.detail, refusedText(OPENAI_EMBEDDINGS, BODY_OPENAI));
});
const longAnswer = await stub((_req, res) => json(res, 401, { error: { message: `missing API key ${"x".repeat(250)}` } }));
await check("U18 openai: a keyless 401 whose text is cut: the no-key sentence follows the ellipsis", async () => {
  const address = `http://127.0.0.1:${longAnswer.port}/${"p/".repeat(30)}v1`;
  const described = `http://127.0.0.1:${longAnswer.port}${"/***".repeat(30)}/v1/embeddings answered HTTP 401 (${`missing API key ${"x".repeat(250)}`.slice(0, 200)})`;
  assert.ok(described.length > 300, `the text is ${described.length} characters, so it isn't cut`);
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: address }));
  assert.equal(probe?.error, `${described.slice(0, 300)}… No key was sent: ${BODY_OPENAI_ELSEWHERE}`);
});
// --- openai: reads OPENAI_API_KEY only for OpenAI's own address, and its address only from EMBEDDER_BASE_URL.
const openaiResolve = (env: NodeJS.ProcessEnv) => resolveMemoryEmbeddingProviderConfig(withDir(agentDir(), OPENAI_SPEC), env);
const openaiEmbed = (env: NodeJS.ProcessEnv, options: { timeoutMs?: number } = {}) => core.createMemoryEmbeddingProvider(withDir(agentDir(), OPENAI_SPEC), env, options)!.embedTexts(["x"]);
// What the spy recorded, with each address as fetch requests it (the URL parser's form).
const spiedAsRequested = () => spied.map((entry) => ({ url: new URL(entry.url).href, authorization: entry.authorization }));
await check("O1 openai: a stub address with OPENAI_API_KEY only: no Authorization, and a 401 names EMBEDDER_API_KEY", async () => {
  const env = { EMBEDDER_BASE_URL: needsKeyUrl(), OPENAI_API_KEY: FAKE_OPENAI_KEY };
  assert.equal(openaiResolve(env)?.apiKey, undefined, "the resolved config has a key");
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, env));
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [undefined], "the Test sent a key");
  assert.equal(probe?.error, noKeyText(`${needsKeyUrl()}/embeddings answered HTTP 401 (missing API key)`, BODY_OPENAI_ELSEWHERE));
  keyHeard.length = 0;
  await assert.rejects(openaiEmbed(env), (error: Error & { status?: number }) => error.status === 401);
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [undefined], "embedTexts sent a key");
});
await check("O2 openai: EMBEDDER_API_KEY at a custom address is still sent, with OPENAI_API_KEY also set", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl(), EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY, OPENAI_API_KEY: FAKE_OPENAI_KEY }));
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [`Bearer ${FAKE_EMBEDDER_KEY}`]);
});
await check("O3 openai: OpenAI's own address resolves with OPENAI_API_KEY, in each spelling, and EMBEDDER_API_KEY first", async () => {
  for (const address of [undefined, "https://api.openai.com/v1/", "HTTPS://API.OpenAI.COM:443/v1", "https://api.openai.com/x/../v1"]) {
    const label = address ?? "no address";
    const env: NodeJS.ProcessEnv = { ...(address === undefined ? {} : { EMBEDDER_BASE_URL: address }), OPENAI_API_KEY: FAKE_OPENAI_KEY };
    assert.equal(openaiResolve(env)?.apiKey, FAKE_OPENAI_KEY, `${label}: resolve's key`);
    // Through the spy, which answers OpenAI's address itself: nothing leaves the machine.
    await withSpy(() => assert.rejects(openaiEmbed(env), (error: Error & { status?: number }) => error.status === 401));
    assert.deepEqual(spiedAsRequested(), [{ url: OPENAI_EMBEDDINGS, authorization: `Bearer ${FAKE_OPENAI_KEY}` }], label);
    assert.equal(openaiResolve({ ...env, EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY })?.apiKey, FAKE_EMBEDDER_KEY, `${label}: both keys set`);
  }
});
let o4Probe: { error?: string } | undefined;
await check("O4 openai: OPENAI_BASE_URL set to another address with no EMBEDDER_BASE_URL: nothing is sent, and the Test names the fix", async () => {
  for (const env of [
    { OPENAI_BASE_URL: needsKeyUrl() },
    { OPENAI_BASE_URL: needsKeyUrl(), OPENAI_API_KEY: FAKE_OPENAI_KEY },
    { OPENAI_BASE_URL: "https://api.openai.com.example.net/v1", OPENAI_API_KEY: FAKE_OPENAI_KEY },
    { OPENAI_BASE_URL: "http://api.openai.com/v1", OPENAI_API_KEY: FAKE_OPENAI_KEY },
    { OPENAI_BASE_URL: "https://api.openai.com:8443/v1", OPENAI_API_KEY: FAKE_OPENAI_KEY },
    { OPENAI_BASE_URL: "https://user@api.openai.com/v1", OPENAI_API_KEY: FAKE_OPENAI_KEY },
    { OPENAI_BASE_URL: "not an address" },
  ]) {
    const label = env.OPENAI_BASE_URL;
    const resolved = openaiResolve(env);
    assert.equal(resolved?.unavailable, BODY_OPENAI_BASE_URL, `${label}: resolve`);
    assert.equal(resolved?.apiKey, undefined, `${label}: resolve's key`);
    keyHeard.length = 0;
    const probe = keep(await withSpy(() => openaiTest(OPENAI_SPEC, env)));
    o4Probe = probe;
    assert.equal(spied.length, 0, `${label}: ${spied.length} request(s) sent`);
    assert.deepEqual(keyHeard, [], `${label}: the stub got a request`);
    assert.equal(probe?.error, BODY_OPENAI_BASE_URL, label);
  }
});
await check("O4i openai: indexing with OPENAI_BASE_URL set sends 0 requests anywhere", async () => {
  const env = { OPENAI_BASE_URL: needsKeyUrl(), OPENAI_API_KEY: FAKE_OPENAI_KEY };
  keyHeard.length = 0;
  await withSpy(async () => {
    // A turn's index update, the re-embeds and recall (the embedder's default timeout), and knowledge-base ingest (its own).
    for (const options of [{}, { timeoutMs: 120_000 }]) {
      await assert.rejects(openaiEmbed(env, options), (error: Error & { unavailable?: boolean }) => {
        keep(error.message);
        return error.unavailable === true && error.message === BODY_OPENAI_BASE_URL && core.embeddingFailureCause(error) === "unavailable";
      });
    }
  });
  assert.deepEqual(spied, [], "a request was sent");
  assert.deepEqual(keyHeard, [], "the stub got a request");
});
await check("O4b openai: OPENAI_BASE_URL at OpenAI's own address resolves as no address does, with OPENAI_API_KEY", async () => {
  for (const address of ["https://api.openai.com/v1", "HTTPS://API.OpenAI.COM:443/v1/"]) {
    const env = { OPENAI_BASE_URL: address, OPENAI_API_KEY: FAKE_OPENAI_KEY };
    const resolved = openaiResolve(env);
    assert.equal(resolved?.unavailable, undefined, `${address}: refused`);
    assert.equal(resolved?.baseUrl, "https://api.openai.com/v1", `${address}: the address`);
    assert.equal(resolved?.apiKey, FAKE_OPENAI_KEY, `${address}: the key`);
    await withSpy(() => assert.rejects(openaiEmbed(env), (error: Error & { status?: number }) => error.status === 401));
    assert.deepEqual(spiedAsRequested(), [{ url: OPENAI_EMBEDDINGS, authorization: `Bearer ${FAKE_OPENAI_KEY}` }], address);
  }
});
await check("O4c openai: EMBEDDER_BASE_URL set wins, and OPENAI_BASE_URL at another address is not read", async () => {
  keyHeard.length = 0;
  const probe = keep(await openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: needsKeyUrl(), EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY, OPENAI_BASE_URL: `http://127.0.0.1:${closedPort}/v1` }));
  assert.equal(probe?.error, undefined, `the Test said: ${probe?.error}`);
  assert.deepEqual(keyHeard.map((entry) => entry.authorization), [`Bearer ${FAKE_EMBEDDER_KEY}`]);
});
await check("O5 openai: addresses that only look like OpenAI's don't get OPENAI_API_KEY", async () => {
  for (const address of [
    "https://api.openai.com.example.net/v1",
    "http://api.openai.com/v1",
    "https://api.openai.com:8443/v1",
    "https://user@api.openai.com/v1",
    "https://api.openai.com@127.0.0.1/v1",
    "https://api.openai.com./v1",
    "https://api.openai.com/v2",
    "https://api.openai.com/v1?x=1",
  ]) {
    const env = { EMBEDDER_BASE_URL: address, OPENAI_API_KEY: FAKE_OPENAI_KEY };
    assert.equal(openaiResolve(env)?.apiKey, undefined, `${address}: resolve's key`);
    await withSpy(() => openaiEmbed(env).catch(() => undefined));
    assert.ok(spied.length === 1 && spied[0]!.authorization === undefined, `${address}: ${spied.length} request(s), with a key: ${spied.some((entry) => entry.authorization !== undefined)}`);
  }
});

// The doctor's warning: memory on openai: at an address other than OpenAI's own with OPENAI_API_KEY set and no
// EMBEDDER_API_KEY, or with OPENAI_BASE_URL set to another address and no EMBEDDER_BASE_URL.
const OPENAI_DOCTOR_CHECK = "memory.embedding.openaiApiKey";
const OPENAI_KEY_TITLE = "Memory's OpenAI embedder doesn't send OPENAI_API_KEY to this address";
const OPENAI_BASE_URL_TITLE = "Memory's OpenAI embedder doesn't read OPENAI_BASE_URL";
const openaiKeyDetail = (shown: string) => `memory's OpenAI embedder embeds at ${shown} and OPENAI_API_KEY is set. At an address other than OpenAI's own, the embedder reads its key only from EMBEDDER_API_KEY, which has no value: set EMBEDDER_API_KEY if this endpoint needs a key. OPENAI_API_KEY is sent only to OpenAI's own address.`;
function openaiDoctor(env: NodeJS.ProcessEnv, spec = OPENAI_SPEC, embeddingProbe?: unknown) {
  const runtime = agentDir();
  const configPath = join(runtime, "config.json");
  writeFileSync(configPath, JSON.stringify({ memory: { embeddingProvider: spec }, routing: { pi: { agentDir: agentDir() } } }));
  const report = keep(core.getMindStoneDoctorReport({ env: { MINDSTONE_AGENT_RUNTIME_DIR: runtime, MINDSTONE_AGENT_CONFIG: configPath, ...env }, inContainer: false, ...(embeddingProbe ? { embeddingProbe } : {}) }));
  const find = (id: string) => report.checks.find((entry: { id: string }) => entry.id === id) as { severity: string; title: string; detail?: string } | undefined;
  return { report, found: find(OPENAI_DOCTOR_CHECK), live: find("memory.embedding.live") };
}
const OPENAI_ELSEWHERE = "http://10.0.0.9:8080/v1";
await check("O7 doctor: openai: at another address with OPENAI_API_KEY set and no EMBEDDER_API_KEY: a warning naming EMBEDDER_API_KEY", () => {
  const { report, found } = openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: FAKE_OPENAI_KEY });
  assert.ok(found, "no such check");
  assert.equal(found.severity, "warn");
  assert.equal(found.title, OPENAI_KEY_TITLE);
  assert.equal(found.detail, openaiKeyDetail(OPENAI_ELSEWHERE));
  assert.ok(!JSON.stringify(report).includes(FAKE_OPENAI_KEY), "the report holds the key's value");
});
await check("O8 doctor: no OpenAI key warning at OpenAI's own address", () => {
  for (const env of [{ OPENAI_API_KEY: FAKE_OPENAI_KEY }, { EMBEDDER_BASE_URL: "HTTPS://API.OpenAI.COM:443/v1", OPENAI_API_KEY: FAKE_OPENAI_KEY }, { OPENAI_BASE_URL: "https://api.openai.com/v1/", OPENAI_API_KEY: FAKE_OPENAI_KEY }]) {
    assert.equal(openaiDoctor(env).found, undefined, JSON.stringify(Object.keys(env)));
  }
});
await check("O9 doctor: no OpenAI key warning when EMBEDDER_API_KEY is set", () => {
  assert.equal(openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: FAKE_OPENAI_KEY, EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY }).found, undefined);
  // A blank EMBEDDER_API_KEY isn't read as a key, so the warning still shows.
  assert.ok(openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: FAKE_OPENAI_KEY, EMBEDDER_API_KEY: "  " }).found, "a blank EMBEDDER_API_KEY hid the warning");
});
await check("O10 doctor: no OpenAI key warning without OPENAI_API_KEY", () => {
  assert.equal(openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE }).found, undefined, "unset");
  assert.equal(openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: "  " }).found, undefined, "blank");
});
await check("O11 doctor: the OpenAI key warning shows the address masked", () => {
  const { report, found } = openaiDoctor({ EMBEDDER_BASE_URL: `http://10.0.0.9:8080/t/${SECRET}x/v1?token=${SECRET}`, OPENAI_API_KEY: FAKE_OPENAI_KEY });
  assert.equal(found?.detail, openaiKeyDetail("http://10.0.0.9:8080/***/***/v1"));
  assert.ok(!JSON.stringify(report).includes(SECRET), "the report holds the address's hidden parts");
});
await check("O12 doctor: OPENAI_BASE_URL set to another address: a warning that names the fix, with no value from the address", () => {
  for (const env of [{ OPENAI_BASE_URL: `http://smokeuser:${SECRET}@10.0.0.9:8080/t/${SECRET}/v1` }, { OPENAI_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: FAKE_OPENAI_KEY }]) {
    const { report, found, live } = openaiDoctor(env, OPENAI_SPEC, o4Probe);
    assert.ok(found, `${Object.keys(env)}: no such check`);
    assert.equal(found.severity, "warn");
    assert.equal(found.title, OPENAI_BASE_URL_TITLE);
    assert.equal(found.detail, BODY_OPENAI_BASE_URL);
    // The memory Test's text, as the doctor's live check shows it.
    assert.equal(live?.severity, "warn");
    assert.equal(live?.detail, BODY_OPENAI_BASE_URL);
    assert.ok(!JSON.stringify(report).includes(SECRET) && !JSON.stringify(report).includes("smokeuser") && !JSON.stringify(report).includes("10.0.0.9"), "the report holds a part of OPENAI_BASE_URL");
  }
});
const SHOWN_AS_OWN_NOTE = " (a query or fragment in the address, which isn't shown, makes it an address other than OpenAI's own)";
await check("O14 openai: an address shown as OpenAI's own that isn't (a query, a fragment): the Test and the doctor say why it is another address", async () => {
  for (const address of ["https://api.openai.com/v1?x=1", "https://api.openai.com/v1#f"]) {
    const probe = keep(await withSpy(() => openaiTest(OPENAI_SPEC, { EMBEDDER_BASE_URL: address, OPENAI_API_KEY: FAKE_OPENAI_KEY })));
    assert.ok(spied.length === 1 && spied[0]!.authorization === undefined, `${address}: ${spied.length} request(s), with a key: ${spied.some((entry) => entry.authorization !== undefined)}`);
    assert.equal(probe?.error, `https://api.openai.com/v1 answered HTTP 401 (missing API key). No key was sent${SHOWN_AS_OWN_NOTE}: ${BODY_OPENAI_ELSEWHERE}`, address);
    const { found } = openaiDoctor({ EMBEDDER_BASE_URL: address, OPENAI_API_KEY: FAKE_OPENAI_KEY });
    assert.equal(found?.detail, openaiKeyDetail(`https://api.openai.com/v1${SHOWN_AS_OWN_NOTE}`), address);
  }
});
await check("O13 doctor: no OpenAI key warning for ollama: or openai-compatible: memory", () => {
  for (const spec of [SPEC, COMPAT_SPEC]) {
    assert.equal(openaiDoctor({ EMBEDDER_BASE_URL: OPENAI_ELSEWHERE, OPENAI_API_KEY: FAKE_OPENAI_KEY }, spec).found, undefined, `${spec}: EMBEDDER_BASE_URL`);
    assert.equal(openaiDoctor({ OPENAI_BASE_URL: OPENAI_ELSEWHERE }, spec).found, undefined, `${spec}: OPENAI_BASE_URL`);
  }
});
await check("U17 the fake keys appear in no text these rows produce (error, httpMessage, the doctor's report)", () => {
  assert.ok(produced.length >= 15, `only ${produced.length} results kept`);
  const shown = produced.filter((text) => text.includes(FAKE_EMBEDDER_KEY) || text.includes(FAKE_OPENAI_KEY));
  assert.deepEqual(shown, []);
});
// Resolve's key and address are what the memory Test and embedTexts send, byte for byte: for each config, the stub's
// record of each request equals resolve's address and Bearer key.
const sentHeard: Array<{ url: string; authorization?: string }> = [];
const recorder = await stub((req, res) => {
  sentHeard.push({ url: `http://127.0.0.1:${recorder.port}${req.url}`, authorization: req.headers.authorization });
  embeds(res);
});
await check("C1 the memory Test and embedTexts send resolve's key to resolve's address, byte for byte", async () => {
  const at = (path: string) => `http://127.0.0.1:${recorder.port}${path}`;
  const cases: Array<[string, NodeJS.ProcessEnv]> = [
    [OPENAI_SPEC, { EMBEDDER_BASE_URL: at("/v1"), EMBEDDER_API_KEY: ` ${FAKE_EMBEDDER_KEY}+/= ` }],
    [OPENAI_SPEC, { EMBEDDER_BASE_URL: at("/v1//"), OPENAI_API_KEY: FAKE_OPENAI_KEY }],
    [OPENAI_SPEC, { EMBEDDER_BASE_URL: at("/v1"), EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY, OPENAI_API_KEY: FAKE_OPENAI_KEY }],
    [OPENAI_SPEC, { EMBEDDER_BASE_URL: at("/v1/") }],
    [COMPAT_SPEC, { EMBEDDER_BASE_URL: at("/v1"), EMBEDDER_API_KEY: FAKE_EMBEDDER_KEY, OPENAI_API_KEY: FAKE_OPENAI_KEY }],
    [COMPAT_SPEC, { EMBEDDER_BASE_URL: at("/v1"), OPENAI_API_KEY: FAKE_OPENAI_KEY }],
  ];
  for (const [spec, env] of cases) {
    const resolved = resolveMemoryEmbeddingProviderConfig(withDir(agentDir(), spec), env)!;
    const expected = { url: `${resolved.baseUrl}/embeddings`, authorization: resolved.apiKey ? `Bearer ${resolved.apiKey}` : undefined };
    sentHeard.length = 0;
    const probe = await probeMemoryEmbeddingProvider(withDir(agentDir(), spec), env);
    assert.equal(probe?.error, undefined, `${spec} ${JSON.stringify(Object.keys(env))}: the Test said: ${probe?.error}`);
    const provider = core.createMemoryEmbeddingProvider(withDir(agentDir(), spec), env);
    await provider!.embedTexts(["x"]);
    assert.deepEqual(sentHeard, [expected, expected], `${spec} ${JSON.stringify(Object.keys(env))}`);
  }
});

for (const s of [ok, slow, reset, missing, htmlError, empty, echoKey, keyStub, landing, quotesAddress, echoQuery, echoAbsolute, echoPath, echoForm, objectMessage, notJson, needsKey, always401, forbidden, recorder, longAnswer]) await s.close();
for (const dir of dirs) rmSync(dir, { recursive: true, force: true });
if (failures.length) {
  console.log(`Memory embedding address smoke failed: ${failures.length} check(s): ${failures.join("; ")}`);
  process.exit(1);
}
console.log("Memory embedding address smoke test passed.");
TS
