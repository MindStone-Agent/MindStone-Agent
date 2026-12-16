#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
STUB_PID=""
cleanup() {
  [[ -n "${STUB_PID}" ]] && kill "${STUB_PID}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT
CONFIG="$TMP_DIR/config.json"

cat > "$CONFIG" <<'JSON'
{
  "customTopLevel": {
    "preserve": true
  },
  "gateway": {
    "xPreserveNested": "yes",
    "host": "127.0.0.1",
    "port": 19789,
    "auth": {
      "mode": "none"
    }
  }
}
JSON

cd "$ROOT"
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  npm run build:mindstone > "$TMP_DIR/build.log" 2>&1 || { cat "$TMP_DIR/build.log" >&2; exit 1; }
fi
MINDSTONE_AGENT_ROOT="$ROOT" MINDSTONE_AGENT_CONFIG="$CONFIG" npx tsx <<'TS'
import { readFileSync } from "node:fs";
import { runMindStoneConfigWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";

const texts = [
  "91",
  "70",
  "20",
];
const selects = [
  "keep",
  "local",
  "token",
  "keep",
  "mock",
  "done",
  "sliding_window",
  "custom",
  "sqlite-vec",
  "ollama",
  "nomic-embed-text",
  "tev1",
  "keep",
  "keep",
  "keep",
];
const confirms = [true, false, true, false, true];

const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};

const result = await runMindStoneConfigWizard(prompter, {
  sections: ["workspace", "gateway", "routing", "context", "memory", "identity"],
});
if (!result.wrote) throw new Error("Wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Smoke prompt queues were not fully consumed");

const config = JSON.parse(readFileSync(result.path, "utf-8")) as any;
if (config.customTopLevel?.preserve !== true) throw new Error("Top-level unknown key was not preserved");
if (config.gateway?.xPreserveNested !== "yes") throw new Error("Nested unknown gateway key was not preserved");
if (config.gateway?.auth?.mode !== "token") throw new Error("Gateway auth mode was not written");
if (config.gateway?.auth?.tokenEnv !== "MINDSTONE_GATEWAY_TOKEN") throw new Error("Gateway tokenEnv was not written");
if (config.gateway?.http?.chatCompletions?.enabled !== true) throw new Error("chatCompletions was not enabled");
if (config.gateway?.http?.responses?.enabled !== false) throw new Error("responses should remain disabled");
if (config.routing?.mode !== "mock") throw new Error("Routing mock mode was not written");
if (config.routing?.defaultModel !== "mindstone/mock") throw new Error("Mock default model label was not written");
if (config.contextManagement?.mode !== "sliding_window") throw new Error("Context mode was not written");
if (config.contextManagement?.ceilingPercent !== 91) throw new Error("Context ceiling was not written");
if (config.memory?.autoRecall !== true) throw new Error("Memory autoRecall was not written");
if (config.memory?.implicitLearning?.enabled !== false) throw new Error("Implicit learning should be asked with a decision model and stay off when declined");
if (config.memory?.embeddingProvider !== "ollama:nomic-embed-text") throw new Error("Embedding provider was not written");
if (config.routing?.backgroundDecisionModel !== "ollama/tev1:latest") throw new Error("The decision model chosen in the memory section was not written: " + config.routing?.backgroundDecisionModel);
if (config.agents?.default?.identityPath !== "agents/default/IDENTITY.md") throw new Error("Identity path was not written");

console.log(`config wizard smoke passed: ${result.path}`);
TS

# Pasted API keys must be stored escaped in models.json and auth.json, so Pi reads them literally.
echo "== Pasted secret steps =="
node "$ROOT/scripts/stub-openai-server.mjs" > "$TMP_DIR/stub.json" &
STUB_PID=$!
for _ in $(seq 1 50); do
  [[ -s "$TMP_DIR/stub.json" ]] && break
  sleep 0.1
done
if [[ ! -s "$TMP_DIR/stub.json" ]]; then
  echo "stub model server did not start" >&2
  exit 1
fi
STUB_PORT="$(node -e 'console.log(JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf-8")).port)' "$TMP_DIR/stub.json")"
export STUB_URL="http://127.0.0.1:${STUB_PORT}/v1"
# A value containing a leading "!", a "$NAME" reference and a literal "$$".
export WIZARD_PASTED_KEY="SMOKE-ENV-EXPANSION-SENTINEL"
export WIZARD_PASTED_SECRET='!smoke-paste$WIZARD_PASTED_KEY$$tail'

echo "-- local model provider"
MINDSTONE_AGENT_ROOT="$ROOT" \
MINDSTONE_AGENT_CONFIG="$TMP_DIR/local-config.json" \
MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/local-runtime" \
npx tsx <<'TS'
import { runMindStoneConfigWizard, readIsolatedModelsConfig, getIsolatedModelsStatus, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";
import { resolveConfigValue } from "./vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js";

const pasted = process.env.WIZARD_PASTED_SECRET!;
const texts = [process.env.STUB_URL!, pasted];
const selects = ["pi-session", "local", "openai-compatible", "model:stub-model", "done"];
const confirms = [true];
const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};
const result = await runMindStoneConfigWizard(prompter, {
  configPath: process.env.MINDSTONE_AGENT_CONFIG!,
  sections: ["routing"],
  showHeader: false,
});
if (!result.wrote) throw new Error("Local provider wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Local provider prompt queues were not fully consumed");
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const stored = readIsolatedModelsConfig(agentDir).config?.providers?.["local-openai"]?.apiKey;
const resolved = typeof stored === "string" ? resolveConfigValue(stored, process.env) : undefined;
if (resolved !== pasted) {
  console.error(`FAIL wizard.local.pastedKeyLiteral: stored ${JSON.stringify(stored)} resolved to ${JSON.stringify(resolved)}, expected ${JSON.stringify(pasted)}`);
  process.exit(1);
}
console.log("PASS wizard.local.pastedKeyLiteral");
const summary = getIsolatedModelsStatus(agentDir).providers.find((provider) => provider.providerId === "local-openai")?.auth;
if (summary !== "models.json key (stored)") {
  console.error(`FAIL wizard.local.authSummaryLiteral: summary ${JSON.stringify(summary)}, expected a stored literal key`);
  process.exit(1);
}
console.log("PASS wizard.local.authSummaryLiteral");
TS

echo "-- Ollama Cloud pasted key"
MINDSTONE_AGENT_ROOT="$ROOT" \
MINDSTONE_AGENT_CONFIG="$TMP_DIR/ollama-cloud-config.json" \
MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/ollama-cloud-runtime" \
npx tsx <<'TS'
import { runMindStoneConfigWizard, readIsolatedModelsConfig, getIsolatedModelsStatus, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";
import { resolveConfigValue } from "./vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js";

const pasted = process.env.WIZARD_PASTED_SECRET!;
const texts = [pasted, process.env.STUB_URL!];
const selects = ["pi-session", "ollama_cloud", "api_key", "model:stub-model", "done"];
const confirms = [true];
const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};
const result = await runMindStoneConfigWizard(prompter, {
  configPath: process.env.MINDSTONE_AGENT_CONFIG!,
  sections: ["routing"],
  showHeader: false,
});
if (!result.wrote) throw new Error("Ollama Cloud wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Ollama Cloud prompt queues were not fully consumed");
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const stored = readIsolatedModelsConfig(agentDir).config?.providers?.["ollama-cloud"]?.apiKey;
const resolved = typeof stored === "string" ? resolveConfigValue(stored, process.env) : undefined;
if (resolved !== pasted) {
  console.error(`FAIL wizard.ollamaCloud.pastedKeyLiteral: stored ${JSON.stringify(stored)} resolved to ${JSON.stringify(resolved)}, expected ${JSON.stringify(pasted)}`);
  process.exit(1);
}
console.log("PASS wizard.ollamaCloud.pastedKeyLiteral");
const summary = getIsolatedModelsStatus(agentDir).providers.find((provider) => provider.providerId === "ollama-cloud")?.auth;
if (summary !== "models.json key (stored)") {
  console.error(`FAIL wizard.ollamaCloud.authSummaryLiteral: summary ${JSON.stringify(summary)}, expected a stored literal key`);
  process.exit(1);
}
console.log("PASS wizard.ollamaCloud.authSummaryLiteral");
TS

echo "-- Ollama Cloud environment variable reference"
MINDSTONE_AGENT_ROOT="$ROOT" \
MINDSTONE_AGENT_CONFIG="$TMP_DIR/ollama-cloud-env-config.json" \
MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/ollama-cloud-env-runtime" \
OLLAMA_API_KEY="probe-key" \
npx tsx <<'TS'
import { runMindStoneConfigWizard, readIsolatedModelsConfig, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";

const texts = ["OLLAMA_API_KEY", process.env.STUB_URL!];
const selects = ["pi-session", "ollama_cloud", "env", "model:stub-model", "done"];
const confirms = [true];
const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};
const result = await runMindStoneConfigWizard(prompter, {
  configPath: process.env.MINDSTONE_AGENT_CONFIG!,
  sections: ["routing"],
  showHeader: false,
});
if (!result.wrote) throw new Error("Ollama Cloud env-reference wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Ollama Cloud env-reference prompt queues were not fully consumed");
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const stored = readIsolatedModelsConfig(agentDir).config?.providers?.["ollama-cloud"]?.apiKey;
if (stored !== "$OLLAMA_API_KEY") {
  console.error(`FAIL wizard.ollamaCloud.envReferenceUnchanged: stored ${JSON.stringify(stored)}, expected \"$OLLAMA_API_KEY\"`);
  process.exit(1);
}
console.log("PASS wizard.ollamaCloud.envReferenceUnchanged");
TS

echo "-- provider auth pasted key"
MINDSTONE_AGENT_ROOT="$ROOT" \
MINDSTONE_AGENT_CONFIG="$TMP_DIR/auth-config.json" \
MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/auth-runtime" \
npx tsx <<'TS'
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { runMindStoneConfigWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";
import { setupProviderAuth } from "./packages/mindstone-cli/dist/provider-auth.js";
import { resolveConfigValue } from "./vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js";

const pasted = process.env.WIZARD_PASTED_SECRET!;
const texts = [pasted];
const selects = ["pi-session", "provider:openrouter", "api_key", "model:openrouter/smoke-model", "done"];
const confirms = [true];
const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};
const result = await runMindStoneConfigWizard(prompter, {
  configPath: process.env.MINDSTONE_AGENT_CONFIG!,
  sections: ["routing"],
  showHeader: false,
  availableModels: [{ id: "openrouter/smoke-model", name: "Smoke Model", provider: "openrouter" }],
  availableProviders: [{
    id: "openrouter",
    name: "OpenRouter",
    authStatus: { configured: false, label: "not connected", source: "missing" },
    modelCount: 1,
    availableModelCount: 1,
  }],
  setupProviderAuth: (request) => setupProviderAuth(prompter, request),
});
if (!result.wrote) throw new Error("Provider auth wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Provider auth prompt queues were not fully consumed");
const authPath = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "pi-agent", "auth.json");
const auth = JSON.parse(readFileSync(authPath, "utf-8")) as Record<string, { type?: string; key?: string }>;
const stored = auth.openrouter?.key;
const resolved = typeof stored === "string" ? resolveConfigValue(stored, process.env) : undefined;
if (resolved !== pasted) {
  console.error(`FAIL wizard.auth.pastedKeyLiteral: stored ${JSON.stringify(stored)} resolved to ${JSON.stringify(resolved)}, expected ${JSON.stringify(pasted)}`);
  process.exit(1);
}
console.log("PASS wizard.auth.pastedKeyLiteral");
TS

echo "-- provider auth environment variable reference"
MINDSTONE_AGENT_ROOT="$ROOT" \
MINDSTONE_AGENT_CONFIG="$TMP_DIR/auth-env-config.json" \
MINDSTONE_AGENT_RUNTIME_DIR="$TMP_DIR/auth-env-runtime" \
npx tsx <<'TS'
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { runMindStoneConfigWizard, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";
import { setupProviderAuth } from "./packages/mindstone-cli/dist/provider-auth.js";

const texts: string[] = [];
const selects = ["pi-session", "provider:openrouter", "env", "keep", "model:openrouter/smoke-model", "done"];
const confirms = [true];
const prompter: MindStonePrompter = {
  note: async () => undefined,
  confirm: async () => {
    const next = confirms.shift();
    if (next === undefined) throw new Error("Unexpected confirm prompt");
    return next;
  },
  select: async <T extends string>({ options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    if (next === undefined) throw new Error("Unexpected select prompt");
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available: ${next}`);
    return found.value;
  },
  text: async () => {
    const next = texts.shift();
    if (next === undefined) throw new Error("Unexpected text prompt");
    return next;
  },
};
const result = await runMindStoneConfigWizard(prompter, {
  configPath: process.env.MINDSTONE_AGENT_CONFIG!,
  sections: ["routing"],
  showHeader: false,
  availableModels: [{ id: "openrouter/smoke-model", name: "Smoke Model", provider: "openrouter" }],
  availableProviders: [{
    id: "openrouter",
    name: "OpenRouter",
    authStatus: { configured: false, label: "not connected", source: "missing" },
    modelCount: 1,
    availableModelCount: 1,
  }],
  setupProviderAuth: (request) => setupProviderAuth(prompter, request),
});
if (!result.wrote) throw new Error("Provider auth env-reference wizard did not write config");
if (texts.length || selects.length || confirms.length) throw new Error("Provider auth env-reference prompt queues were not fully consumed");
const authPath = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "pi-agent", "auth.json");
const auth = JSON.parse(readFileSync(authPath, "utf-8")) as Record<string, { type?: string; key?: string }>;
const stored = auth.openrouter?.key;
if (stored !== "$OPENROUTER_API_KEY") {
  console.error(`FAIL wizard.auth.envReferenceUnchanged: stored ${JSON.stringify(stored)}, expected \"$OPENROUTER_API_KEY\"`);
  process.exit(1);
}
console.log("PASS wizard.auth.envReferenceUnchanged");
TS

echo "pasted secret smoke passed"
