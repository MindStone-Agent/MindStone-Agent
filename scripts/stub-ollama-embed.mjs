// A fake Ollama for scripts/smoke-memory-embed-native.sh (#411): no model, loopback only.
// STUB_PORT: the port. STUB_LOG: one line per request ("request <METHOD> <path> <model>").
// STUB_LOG_AUTH=1 adds " auth=present" or " auth=none" to each line: whether an Authorization header came, never its value.
// STUB_REQUIRE_AUTH=1: an embed request with no Authorization header is answered HTTP 401 {"error":{"message":"missing API key"}}.
// STUB_MISSING: comma-separated embedding models it doesn't have until /api/pull downloads them.
// STUB_PULL_REDIRECT: models whose /api/pull answers with a redirect (to /moved/api/pull, which it logs).
// It lists two chat models and two embedding models, says which is which on /api/show, embeds with
// 8 dimensions, and streams a download on /api/pull as Ollama does.
import { appendFileSync } from "node:fs";
import http from "node:http";

const port = Number(process.env.STUB_PORT);
const missing = new Set((process.env.STUB_MISSING ?? "").split(",").map((name) => name.trim()).filter(Boolean));
const models = ["llama3.2:3b", "qwen3:8b", "nomic-embed-text:latest", "mxbai-embed-large:latest"];
const bare = (name) => String(name ?? "").replace(/:latest$/, "");

const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    let parsed = {};
    try {
      parsed = body ? JSON.parse(body) : {};
    } catch {
      // Not JSON: logged without a model.
    }
    const model = parsed.model ?? parsed.name ?? "";
    const auth = process.env.STUB_LOG_AUTH === "1" ? (req.headers.authorization === undefined ? " auth=none" : " auth=present") : "";
    if (process.env.STUB_LOG) appendFileSync(process.env.STUB_LOG, `request ${req.method} ${req.url} ${model}${auth}\n`);
    const json = (status, value) => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify(value));
    };
    if (req.method === "GET" && req.url === "/v1/models") return json(200, { object: "list", data: models.map((id) => ({ id, object: "model" })) });
    if (req.method === "GET" && req.url === "/api/tags") return json(200, { models: models.map((name) => ({ name })) });
    if (req.method === "POST" && req.url === "/api/show") return json(200, { capabilities: /embed/.test(model) ? ["embedding"] : ["completion"] });
    if (req.method === "POST" && req.url === "/v1/embeddings") {
      if (process.env.STUB_REQUIRE_AUTH === "1" && req.headers.authorization === undefined) return json(401, { error: { message: "missing API key" } });
      if (missing.has(bare(model))) return json(404, { error: { message: `model "${bare(model)}" not found, try pulling it first` } });
      const inputs = Array.isArray(parsed.input) ? parsed.input : [parsed.input];
      return json(200, {
        object: "list",
        data: inputs.map((_, index) => ({ index, embedding: Array.from({ length: 8 }, (__, i) => Math.sin(i + index + 1)) })),
        usage: { prompt_tokens: 4, total_tokens: 4 },
      });
    }
    if (req.method === "POST" && req.url === "/api/pull" && (process.env.STUB_PULL_REDIRECT ?? "").split(",").includes(bare(model))) {
      res.writeHead(307, { location: `http://127.0.0.1:${port}/moved/api/pull` });
      return res.end();
    }
    if (req.method === "POST" && req.url === "/api/pull") {
      missing.delete(bare(model));
      res.writeHead(200, { "content-type": "application/x-ndjson" });
      res.write(`${JSON.stringify({ status: "pulling manifest" })}\n`);
      return res.end(`${JSON.stringify({ status: "success" })}\n`);
    }
    json(404, { error: { message: `stub: no route ${req.method} ${req.url}` } });
  });
});
server.listen(port, "127.0.0.1", () => console.log(`stub ollama listening on 127.0.0.1:${port}`));
