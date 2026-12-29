// A stand-in Ollama Cloud for smoke:ollama-cloud-vision (#498), on loopback. Never a real model.
//
// Cloud paths are at the root, where the fetch router sends https://ollama.com. The listing needs the key
// (anything else gets 401); /api/show answers with no key, as Ollama Cloud does, except for needs-key. A
// wrong key gets 401 anywhere.
//   GET  /v1/models    the listing
//   GET  /api/tags     the same models in Ollama's own form
//   POST /api/show     each model's capabilities:
//     needs-key                                  401 with no key; with the key: completion, vision
//     needs-key-403                              403 with no key; with the key: completion, vision
//     needs-key-redirect                         401 with no key; with the key: 302 to /redirected-keyed/api/show
//     bad-key-<n>                                401 with or without the key (a key the service refuses)
//     slow-keyed-<n>                             401 with no key; with the key: completion, after 1.5 seconds
//     plan-403                                   403 with no key (after 0.5 seconds) and 403 with the key
//     late-key-<n>                               401 with no key (after 1 second); with the key: completion
//     slow-<n>                                   completion, after 3 seconds; a request the caller drops first
//                                                logs { event: "slow-cut", model } when it is dropped
//     deepseek-v4.1-flash, race-model, host-set   completion, thinking, tools, vision
//     gpt-oss:120b                               completion, tools, thinking (no vision)
//     fail-500                                   HTTP 500
//     fail-badjson                               200 with a body that isn't JSON
//     fail-redirect                              302 to /redirected/api/show (a lookup refuses redirects)
//   /redirected/api/show and /redirected-keyed/api/show answer completion, vision, so a followed redirect
//   would record something; the smoke asserts they are never reached.
//     fail-hang                                  never answers (held until the caller gives up)
// A local Ollama under /local (no key needed): llava-local reads images, llama-local doesn't, embed-local is
// an embedding model, and cap-<n> can chat.
//
// STUB_LOG gets one JSON line per request: { path, model, auth } where auth is "key" (the expected key),
// "other" (some other Authorization) or null (none); never the header's value. A held request adds
// { event: "hang-open" } and, when the caller drops it, { event: "hang-closed", heldMs }.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const port = Number(process.env.STUB_PORT);
const expected = `Bearer ${process.env.STUB_EXPECTED_KEY}`;
const log = (entry) => appendFileSync(process.env.STUB_LOG, `${JSON.stringify({ at: Date.now(), ...entry })}\n`);
const json = (res, status, body) => {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
};

const CLOUD_MODELS = ["deepseek-v4.1-flash", "gpt-oss:120b", "needs-key", "needs-key-403", "needs-key-redirect", "fail-500", "fail-badjson", "fail-redirect", "fail-hang"];
const VISION = ["completion", "thinking", "tools", "vision"];
const TEXT = ["completion", "tools", "thinking"];

createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    const header = req.headers.authorization;
    const auth = header === undefined ? null : header === expected ? "key" : "other";
    let model;
    try { model = JSON.parse(raw).model; } catch { model = undefined; }
    const path = req.url ?? "";
    log({ path, method: req.method, model: model ?? null, auth });
    if (path === "/redirected/api/show" || path === "/redirected-keyed/api/show") return json(res, 200, { capabilities: VISION });
    const local = path.startsWith("/local/");
    const route = local ? path.slice("/local".length) : path;
    if (!local && (auth === "other" || (auth !== "key" && route !== "/api/show"))) return json(res, 401, { error: "unauthorized" });
    if (route === "/v1/models" && req.method === "GET") {
      return json(res, 200, { object: "list", data: (local ? ["llava-local", "llama-local"] : CLOUD_MODELS).map((id) => ({ id, object: "model" })) });
    }
    if (route === "/api/tags" && req.method === "GET") {
      return json(res, 200, { models: (local ? ["llava-local", "llama-local"] : CLOUD_MODELS).map((name) => ({ name, model: name })) });
    }
    if (route === "/api/show" && req.method === "POST") {
      if (local) {
        if (model === "llava-local") return json(res, 200, { capabilities: ["completion", "vision"] });
        if (model === "llama-local" || /^cap-\d+$/.test(model ?? "")) return json(res, 200, { capabilities: ["completion"] });
        if (model === "embed-local") return json(res, 200, { capabilities: ["embedding"] });
        return json(res, 404, { error: "not found" });
      }
      if (model === "deepseek-v4.1-flash" || model === "race-model" || model === "host-set") return json(res, 200, { capabilities: VISION });
      if (model === "gpt-oss:120b") return json(res, 200, { capabilities: TEXT });
      if (model === "needs-key") return auth === "key" ? json(res, 200, { capabilities: ["completion", "vision"] }) : json(res, 401, { error: "unauthorized" });
      if (model === "needs-key-403") return auth === "key" ? json(res, 200, { capabilities: ["completion", "vision"] }) : json(res, 403, { error: "forbidden" });
      if (/^bad-key-\d+$/.test(model ?? "")) return json(res, 401, { error: "unauthorized" });
      if (/^slow-keyed-\d+$/.test(model ?? "")) {
        if (auth !== "key") return json(res, 401, { error: "unauthorized" });
        setTimeout(() => json(res, 200, { capabilities: TEXT }), 1500);
        return;
      }
      if (model === "plan-403") {
        if (auth === "key") return json(res, 403, { error: "forbidden" });
        setTimeout(() => json(res, 403, { error: "forbidden" }), 500);
        return;
      }
      if (/^late-key-\d+$/.test(model ?? "")) {
        if (auth === "key") return json(res, 200, { capabilities: TEXT });
        setTimeout(() => json(res, 401, { error: "unauthorized" }), 1000);
        return;
      }
      if (model === "needs-key-redirect") {
        if (auth !== "key") return json(res, 401, { error: "unauthorized" });
        res.writeHead(302, { location: `http://127.0.0.1:${port}/redirected-keyed/api/show` }); res.end(); return;
      }
      if (/^slow-\d+$/.test(model ?? "")) {
        let answered = false;
        const timer = setTimeout(() => { answered = true; json(res, 200, { capabilities: TEXT }); }, 3000);
        res.on("close", () => { if (!answered) { clearTimeout(timer); log({ event: "slow-cut", model }); } });
        return;
      }
      if (model === "fail-500") return json(res, 500, { error: "internal" });
      if (model === "fail-badjson") { res.writeHead(200, { "content-type": "application/json" }); res.end("this is not json"); return; }
      if (model === "fail-redirect") { res.writeHead(302, { location: `http://127.0.0.1:${port}/redirected/api/show` }); res.end(); return; }
      if (model === "fail-hang") {
        const opened = Date.now();
        log({ event: "hang-open" });
        res.on("close", () => log({ event: "hang-closed", heldMs: Date.now() - opened }));
        return; // never answered
      }
      return json(res, 404, { error: "not found" });
    }
    json(res, 404, { error: "not found" });
  });
}).listen(port, "127.0.0.1", () => log({ event: "listening" }));
