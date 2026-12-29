#!/usr/bin/env bash
set -euo pipefail

# Connector start retry smoke (issue #486): a connector whose start fails for a
# transient reason must come up by itself, without a restart, while a
# configuration failure must not be retried at all.
#   (a) Telegram start hits HTTP 503 twice, then succeeds: retrying -> running
#   (b) Teams token endpoint fails 503, 429, 408, then answers: the same
#   (c) a bad token (401), a 403 and Teams `invalid_client` are tried exactly
#       once, are logged `not retried`, and are never retried
#   (d) a retrying connector blocks neither /health nor another connector
#   (e) a stop cancels a pending retry: after the gateway process stops, and (in
#       a process that stays up) after the stop itself, past the retry's due time
#   (f) a start error that quotes the credential is logged and stored redacted, and
#       a credential that crosses the 300-character cap is redacted before the cap
#   (g) doctor and `mindstone status` show a retrying connector as retrying, and
#       the doctor does not put it in its troubled list
#   (h) a status write that fails when a retry fires neither kills the gateway
#       (an unhandled rejection here is fatal) nor stalls the retry loop
#   (i) a start failure for a configuration reason (a missing secret) fails fast:
#       one attempt, `state: error`, logged `not retried: config`
#   (j) saving a setting while a retry is pending (turning the connector off
#       through /admin/config, or a hand edit of the same section) stands the
#       retry down and leaves the connector stopped, saying it was turned off;
#       a changed setting on a connector left enabled says it starts again at
#       the next restart
#   (k) a failed Slack or Discord start leaks no socket: the socket fires error
#       then close, as a real one does, and nothing reconnects behind the
#       gateway's back, so a gateway retry is the only session
#   (l) a start the stop interrupts mid-await leaves no handle running, no
#       poll after the stop (a restart in one process included), and the stop
#       cancels every timer it armed, which is unref'd so it never holds the
#       process open
#   (m) turning the connector off stands down a retry attempt already in flight,
#       not only one still waiting
#   (n) a Teams start a stop and start cut off registers nothing: one live
#       session, and /api/messages stays with the boot that owns it; a connector
#       whose route path comes from its settings keeps the live boot's route when
#       the cut-off start returns
#   (o) a cut-off start that fails after a stop and start leaves the later boot's
#       status, retry timer and log alone
#   (p) a failure that isn't retried carries its cause and says so in the status
#       file and in the doctor's line for the connector (a TLS-coded fetch error)
#   Binds gateway port base+83, Telegram stub base+84, Teams stub base+85:
#   serialize per smoke protocol. The back-off is shortened here only: the
#   gateway's own defaults stay 5s/15s/1m/5m.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-connector-retry-smoke.XXXXXX")"
TEMP_LOGS="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-connector-retry-logs.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 83))"
TELEGRAM_STUB_PORT="$((SMOKE_PORT_BASE + 84))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 85))"
TELEGRAM_STUB_URL="http://127.0.0.1:${TELEGRAM_STUB_PORT}"
TEAMS_STUB_URL="http://127.0.0.1:${TEAMS_STUB_PORT}"
GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  for pid in "${telegram_stub_pid:-}" "${teams_stub_pid:-}"; do
    [[ -n "${pid}" ]] && kill "${pid}" >/dev/null 2>&1 || true
  done
  rm -rf "${TEMP_RUNTIME}" "${TEMP_LOGS}"
}
# A `set -u` abort leaves $? as 0 inside the EXIT trap on macOS bash 3.2, so a run
# that stopped early would report success: the end marker below says otherwise.
trap 'status=$?; cleanup; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "Connector start retry smoke stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
# The leg that saves a setting through /admin/config needs the gateway's own
# auth, its admin credential and the env vars they name (#486 review).
export SMOKE_GATEWAY_TOKEN="smoke-gateway-token"
export SMOKE_ADMIN_TOKEN="smoke-admin-token"
# A loopback stand-in for the services may only serve with this flag in the gateway's own environment.
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
export MINDSTONE_TEAMS_ALLOW_STUB=1
export STUB_TELEGRAM_PORT="${TELEGRAM_STUB_PORT}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export TELEGRAM_SMOKE_TOKEN="stub-token"
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="stub-app-password"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
# The stub only issues a token for the credentials it was started with.
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
# Shortened back-off, so the smoke doesn't wait minutes. Only the smoke sets this.
export MINDSTONE_CONNECTOR_START_RETRY_MS="1200,1200,1200"

cd "${PROJECT_ROOT}"

echo "== Connector start retry smoke test (#486) =="

npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_LOGS}/init.log"

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
SPOOL_DIR="${RUNTIME_DATA}/connectors/loopback"

# --- 1. The classification and the schedule are facts about the error, not about its text ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import {
  CONNECTOR_START_RETRY_MS,
  ConnectorConfigError,
  ConnectorHttpError,
  ConnectorTransientError,
  classifyConnectorStartFailure,
  connectorStartRetryDelayMs,
  formatConnectorRetryWait,
} from "./packages/mindstone-gateway/src/connectors/start-retry.ts";

const netError = (code: string) => new TypeError("fetch failed", { cause: Object.assign(new Error(`connect ${code}`), { code }) });

// Transient: a network gap, a timeout, and the statuses a service under load returns.
for (const code of ["ECONNREFUSED", "ENOTFOUND", "EAI_AGAIN", "ETIMEDOUT", "ECONNRESET", "EPIPE", "UND_ERR_SOCKET"]) {
  const failure = classifyConnectorStartFailure(netError(code));
  assert.equal(failure.retry, true, `${code} must be retried`);
  assert.equal(failure.label, "network", `${code} should be labeled network, got ${failure.label}`);
}
for (const status of [500, 502, 503, 504, 429, 408]) {
  const failure = classifyConnectorStartFailure(new ConnectorHttpError(status, `HTTP ${status}`));
  assert.equal(failure.retry, true, `HTTP ${status} must be retried`);
  assert.equal(failure.label, `http ${status}`);
}
const abort = new Error("This operation was aborted");
abort.name = "AbortError";
assert.equal(classifyConnectorStartFailure(abort).retry, true, "an aborted request is transient");
const timeout = new Error("timed out");
timeout.name = "TimeoutError";
assert.equal(classifyConnectorStartFailure(timeout).retry, true, "a timeout is transient");
// A wrapper that keeps the network error as its cause, the shape undici's fetch throws.
assert.equal(classifyConnectorStartFailure(new Error("outer", { cause: netError("ECONNREFUSED") })).retry, true);

// Never retried: a refusal the service means, a configuration problem, and anything
// unrecognized.
for (const status of [400, 401, 403, 404, 422]) {
  const failure = classifyConnectorStartFailure(new ConnectorHttpError(status, `HTTP ${status}`));
  assert.equal(failure.retry, false, `HTTP ${status} must not be retried`);
  assert.equal(failure.label, `http ${status}`);
}
const config = classifyConnectorStartFailure(new ConnectorConfigError("token is not resolved"));
assert.equal(config.retry, false);
assert.equal(config.label, "config");
// A WebSocket the platform refused has no HTTP status to read: the connector says so itself.
const refusedSocket = classifyConnectorStartFailure(new ConnectorTransientError("Slack Socket Mode connection failed"));
assert.equal(refusedSocket.retry, true, "a refused WebSocket is transient");
assert.equal(refusedSocket.label, "network");
assert.equal(refusedSocket.reason, "Slack Socket Mode connection failed");
const unknown = classifyConnectorStartFailure(new Error("something else entirely"));
assert.equal(unknown.retry, false);
assert.equal(unknown.label, "unclassified");
// A TypeError whose cause is some other Error is not a network gap (#486 review):
// these three are what undici throws, and retrying them every 5 minutes fixes nothing.
const selfSigned = classifyConnectorStartFailure(
  new TypeError("fetch failed", { cause: Object.assign(new Error("self-signed certificate"), { code: "DEPTH_ZERO_SELF_SIGNED_CERT" }) }),
);
assert.equal(selfSigned.retry, false, "a self-signed certificate is a configuration verdict, not a network gap");
assert.equal(selfSigned.label, "config");
const refusedRedirect = classifyConnectorStartFailure(
  new TypeError("fetch failed", { cause: Object.assign(new Error("unexpected redirect"), { code: "ERR_INVALID_REDIRECT" }) }),
);
assert.equal(refusedRedirect.retry, false, "a redirect the request refused is not a network gap");
assert.equal(refusedRedirect.label, "unclassified");
const badUrl = classifyConnectorStartFailure(new TypeError("Failed to parse URL from not-a-url", { cause: new TypeError("Invalid URL") }));
assert.equal(badUrl.retry, false, "an invalid URL is not a network gap");
assert.equal(badUrl.label, "unclassified");
// The other TLS codes take the same config verdict.
for (const code of ["UNABLE_TO_VERIFY_LEAF_SIGNATURE", "ERR_TLS_CERT_ALTNAME_INVALID", "CERT_HAS_EXPIRED", "SELF_SIGNED_CERT_IN_CHAIN", "ERR_SSL_WRONG_VERSION_NUMBER"]) {
  const failure = classifyConnectorStartFailure(new TypeError("fetch failed", { cause: Object.assign(new Error(code), { code }) }));
  assert.equal(failure.retry, false, `${code} must not be retried`);
  assert.equal(failure.label, "config", `${code} should be labeled config, got ${failure.label}`);
}
// The message is passed through untouched: the caller redacts it, and a reason may quote a path.
const quoted = classifyConnectorStartFailure(new ConnectorHttpError(401, "Telegram getMe failed: HTTP 401 — Unauthorized: /bot***/getMe"));
assert.equal(quoted.reason, "Telegram getMe failed: HTTP 401 — Unauthorized: /bot***/getMe");
assert.equal(classifyConnectorStartFailure("a string was thrown").reason, "a string was thrown");

// Back-off: 5s, 15s, 1min, then every 5min.
assert.deepEqual(CONNECTOR_START_RETRY_MS, [5_000, 15_000, 60_000, 300_000]);
assert.deepEqual([1, 2, 3, 4, 5, 99].map((n) => connectorStartRetryDelayMs(n, "")), [5_000, 15_000, 60_000, 300_000, 300_000, 300_000]);
const shortened = { MINDSTONE_CONNECTOR_START_RETRY_MS: "1000,2000" };
assert.equal(connectorStartRetryDelayMs(1, shortened), 1_000, "the env override exists for the smoke only");
assert.equal(connectorStartRetryDelayMs(3, shortened), 2_000, "the last configured wait repeats");
// Anything that isn't a list of whole milliseconds from 100 to 600000 is ignored: a
// fractional or huge value would otherwise fire about every millisecond, or never (#486 review).
for (const rejected of ["0", "99", ".5", "1e9", "600001", "1000,,2000", "1000 , later", "-1000", "1000.5", ","]) {
  assert.deepEqual(
    [1, 2, 3, 4].map((n) => connectorStartRetryDelayMs(n, { MINDSTONE_CONNECTOR_START_RETRY_MS: rejected })),
    [5_000, 15_000, 60_000, 300_000],
    `MINDSTONE_CONNECTOR_START_RETRY_MS=${rejected} should fall back to the defaults`,
  );
}
assert.equal(connectorStartRetryDelayMs(1, { MINDSTONE_CONNECTOR_START_RETRY_MS: "100" }), 100, "the shortest accepted wait");
assert.equal(connectorStartRetryDelayMs(1, { MINDSTONE_CONNECTOR_START_RETRY_MS: "600000" }), 600_000, "the longest accepted wait");
assert.deepEqual([300, 5_000, 15_000, 60_000, 300_000].map(formatConnectorRetryWait), ["300ms", "5s", "15s", "1m", "5m"]);
console.log("start-retry classification + schedule assertions passed");
TS

# --- 1b. Each connector's own start path, in process: the same rule holds for
# Slack and Discord (whose start is a WebSocket, so there is no HTTP status to
# read) and for email and calendar (whose start is an OAuth token exchange).
# fetch and WebSocket are replaced, so no port is bound and no packet is sent.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { CALENDAR_CONNECTOR } from "./packages/mindstone-gateway/src/connectors/calendar.ts";
import { DISCORD_CONNECTOR } from "./packages/mindstone-gateway/src/connectors/discord.ts";
import { EMAIL_CONNECTOR } from "./packages/mindstone-gateway/src/connectors/email.ts";
import { SLACK_CONNECTOR } from "./packages/mindstone-gateway/src/connectors/slack.ts";
import { classifyConnectorStartFailure } from "./packages/mindstone-gateway/src/connectors/start-retry.ts";

process.env.SMOKE_OAUTH_CLIENT_ID = "smoke-client-id";
process.env.SMOKE_OAUTH_CLIENT_SECRET = "smoke-client-secret";
process.env.SMOKE_SLACK_APP_TOKEN = "xapp-smoke";

type Reply = { status?: number; body?: unknown };
let route: (url: URL, method: string) => Reply = () => ({ status: 200, body: {} });
let socketBehavior: "open" | "error" | "error-only" | "silent" = "error";
const reached: string[] = [];
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

globalThis.fetch = (async (input: unknown, init: { method?: string } = {}) => {
  const url = new URL(String(input), "https://stub.invalid");
  const method = (init.method ?? "GET").toUpperCase();
  reached.push(`${method} ${url.host}${url.pathname}`);
  const reply = route(url, method);
  return new Response(JSON.stringify(reply.body ?? {}), { status: reply.status ?? 200, headers: { "content-type": "application/json" } });
}) as typeof fetch;

class FakeSocket extends EventTarget {
  onopen: unknown;
  onclose: unknown;
  onmessage: unknown;
  onerror: unknown;
  url: string;
  opened = false;
  closed = false;
  constructor(url: string) {
    super();
    this.url = url;
    sockets.push(this);
    // A real socket answers on the next tick, and one that fails fires error and
    // then close: the close is what a reconnect loop listens for (#486 review).
    // `error-only` fires the error and no close, so nothing but the start itself
    // closes that socket; `silent` never speaks, and the start's own timeout
    // decides (10 s), which is the fail timer's close.
    queueMicrotask(() => {
      if (socketBehavior === "silent") return;
      if (socketBehavior === "open") {
        this.opened = true;
        this.dispatchEvent(new Event("open"));
        return;
      }
      this.dispatchEvent(new Event("error"));
      if (socketBehavior === "error-only") return;
      queueMicrotask(() => {
        this.closed = true;
        this.dispatchEvent(new Event("close"));
      });
    });
  }
  // A real WebSocket calls its `on<type>` property as well as the listeners; the
  // connectors use both, and Node's EventTarget alone does not.
  dispatchEvent(event: Event) {
    const handler = (this as unknown as Record<string, unknown>)[`on${event.type}`];
    if (typeof handler === "function") (handler as (e: Event) => void).call(this, event);
    return super.dispatchEvent(event);
  }
  send() {}
  close() {
    // A real close answers asynchronously, after the caller has set its own flag.
    if (this.closed) return;
    queueMicrotask(() => {
      this.closed = true;
      this.dispatchEvent(new Event("close"));
    });
  }
}
const sockets: FakeSocket[] = [];
(globalThis as unknown as { WebSocket: unknown }).WebSocket = FakeSocket;

const ctxFor = (channelConfig: Record<string, unknown>, credential: string) =>
  ({ config: undefined, channelConfig, credential, registerSecret: () => undefined }) as never;

const failureOf = async (start: () => Promise<unknown>) => {
  try {
    await start();
  } catch (error) {
    return classifyConnectorStartFailure(error);
  }
  throw new Error("the connector start should have failed");
};

// --- Slack: the bot token checks out, the Socket Mode gateway refuses ---
route = (url) => {
  if (url.pathname.endsWith("/auth.test")) return { body: { ok: true, user_id: "UBOT" } };
  if (url.pathname.endsWith("/apps.connections.open")) return { body: { ok: true, url: "wss://stub.invalid/link" } };
  return { status: 404, body: {} };
};
reached.length = 0;
const slackCtx = () => ctxFor({ appTokenEnv: "SMOKE_SLACK_APP_TOKEN" }, "xoxb-smoke");
let failure = await failureOf(() => SLACK_CONNECTOR.startInbound(slackCtx(), async () => undefined));
assert.ok(reached.some((entry) => entry.endsWith("/auth.test")), `the Slack start should check the token first: ${reached.join(", ")}`);
assert.equal(failure.retry, true, `a refused Slack socket must be retried, got ${failure.label}: ${failure.reason}`);
assert.equal(failure.label, "network");
// The failed start must leave no reconnect loop behind: the socket fired error then
// close, and a loop still running would open a second, untracked session (#486 review).
assert.equal(sockets.length, 1, `a failed Slack start should open one socket, got ${sockets.length}`);
await sleep(3_400);
assert.equal(sockets.length, 1, `a failed Slack start must not reconnect on its own, got ${sockets.length} sockets`);
// ... and the retry the gateway makes is then the only session.
socketBehavior = "open";
const slackHandle = await SLACK_CONNECTOR.startInbound(slackCtx(), async () => undefined);
assert.equal(sockets.length, 2, `the retried Slack start should open one more socket, got ${sockets.length}`);
assert.equal(sockets.filter((socket) => socket.opened).length, 1, "exactly one Slack socket should be open after the retry");
await slackHandle.stop();

// A failed socket start closes the socket it opened, and here nothing else can: this
// socket fires `error` and never `close`, so only slack.ts's own close marks it shut (#486 review).
socketBehavior = "error-only";
let slackSocketsBefore = sockets.length;
failure = await failureOf(() => SLACK_CONNECTOR.startInbound(slackCtx(), async () => undefined));
assert.equal(failure.retry, true, `a Slack socket that fires only error must be retried, got ${failure.label}: ${failure.reason}`);
assert.equal(sockets.length, slackSocketsBefore + 1, `an error-only Slack start should open one socket, got ${sockets.length - slackSocketsBefore}`);
await sleep(50);
assert.ok(sockets.at(-1)!.closed, "a failed Slack start must close the socket it opened, even when that socket never fires close");

// The fail timer's close: a socket that neither opens nor fails is closed when the
// start gives up on it, and the reconnect that close would arm is cleared (#486 review).
socketBehavior = "silent";
slackSocketsBefore = sockets.length;
failure = await failureOf(() => SLACK_CONNECTOR.startInbound(slackCtx(), async () => undefined));
assert.equal(failure.retry, true, `a Slack socket that never opened must be retried, got ${failure.label}: ${failure.reason}`);
assert.equal(failure.label, "network");
assert.equal(sockets.length, slackSocketsBefore + 1, `a silent Slack start should open one socket, got ${sockets.length - slackSocketsBefore}`);
await sleep(50);
assert.ok(sockets.at(-1)!.closed, "a Slack socket that never opened must be closed when the start gives up on it");
await sleep(3_400);
assert.equal(sockets.length, slackSocketsBefore + 1, `a socket the fail timer closed must not reconnect on its own, got ${sockets.length - slackSocketsBefore} sockets`);

// --- Discord: the same shape on its own gateway ---
route = (url) => {
  if (url.pathname.endsWith("/users/@me")) return { body: { id: "bot-1", username: "bot" } };
  if (url.pathname.endsWith("/gateway/bot")) return { body: { url: "wss://stub.invalid/gw" } };
  return { status: 404, body: {} };
};
socketBehavior = "error";
const discordCtx = () => ctxFor({}, "smoke-bot-token");
const socketsBeforeDiscord = sockets.length;
failure = await failureOf(() => DISCORD_CONNECTOR.startInbound(discordCtx(), async () => undefined));
assert.equal(failure.retry, true, `a refused Discord socket must be retried, got ${failure.label}: ${failure.reason}`);
assert.equal(failure.label, "network");
assert.equal(sockets.length, socketsBeforeDiscord + 1, `a failed Discord start should open one socket, got ${sockets.length - socketsBeforeDiscord}`);
await sleep(3_400);
assert.equal(sockets.length, socketsBeforeDiscord + 1, `a failed Discord start must not reconnect on its own, got ${sockets.length - socketsBeforeDiscord} sockets`);
socketBehavior = "open";
const discordHandle = await DISCORD_CONNECTOR.startInbound(discordCtx(), async () => undefined);
assert.equal(sockets.length, socketsBeforeDiscord + 2, `the retried Discord start should open one more socket, got ${sockets.length - socketsBeforeDiscord}`);
assert.equal(sockets.slice(socketsBeforeDiscord).filter((socket) => socket.opened).length, 1, "exactly one Discord socket should be open after the retry");
await discordHandle.stop();

// Discord's own catch closes the socket too, and this one fires only `error` (#486 review).
socketBehavior = "error-only";
const discordSocketsBefore = sockets.length;
failure = await failureOf(() => DISCORD_CONNECTOR.startInbound(discordCtx(), async () => undefined));
assert.equal(failure.retry, true, `a Discord socket that fires only error must be retried, got ${failure.label}: ${failure.reason}`);
assert.equal(sockets.length, discordSocketsBefore + 1, `an error-only Discord start should open one socket, got ${sockets.length - discordSocketsBefore}`);
await sleep(50);
assert.ok(sockets.at(-1)!.closed, "a failed Discord start must close the socket it opened, even when that socket never fires close");

// --- email and calendar: the start's network call is the OAuth token exchange ---
const googleCtx = () => ctxFor({ clientIdEnv: "SMOKE_OAUTH_CLIENT_ID", clientSecretEnv: "SMOKE_OAUTH_CLIENT_SECRET" }, "smoke-refresh-token");
for (const [name, start] of [
  ["email", () => EMAIL_CONNECTOR.startInbound(googleCtx(), async () => undefined)],
  ["calendar", () => CALENDAR_CONNECTOR.startInbound(googleCtx())],
] as const) {
  for (const [status, retry] of [[503, true], [429, true], [500, true], [401, false], [403, false]] as const) {
    route = () => ({ status, body: { error: { message: `HTTP ${status}` } } });
    failure = await failureOf(start);
    assert.equal(failure.retry, retry, `${name}: HTTP ${status} should ${retry ? "" : "not "}be retried, got ${failure.label}: ${failure.reason}`);
  }
  // A gap before the token endpoint answers at all is transient.
  route = () => {
    throw new TypeError("fetch failed", { cause: Object.assign(new Error("connect ECONNREFUSED"), { code: "ECONNREFUSED" }) });
  };
  failure = await failureOf(start);
  assert.equal(failure.retry, true, `${name}: a network gap must be retried, got ${failure.label}: ${failure.reason}`);
  assert.equal(failure.label, "network");
  // A refused grant is a configuration failure: retrying cannot fix it.
  route = () => ({ status: 400, body: { error: "invalid_grant", error_description: "Token has been expired or revoked." } });
  failure = await failureOf(start);
  assert.equal(failure.retry, false, `${name}: invalid_grant must not be retried`);
  assert.equal(failure.label, "http 400");
}

// Slack and Discord's REST validation is a plain HTTP answer: a 401 stays down.
route = () => ({ status: 401, body: {} });
for (const [name, start] of [
  ["slack", () => SLACK_CONNECTOR.startInbound(slackCtx(), async () => undefined)],
  ["discord", () => DISCORD_CONNECTOR.startInbound(discordCtx(), async () => undefined)],
] as const) {
  failure = await failureOf(start);
  assert.equal(failure.retry, false, `${name}: a 401 must not be retried`);
  assert.equal(failure.label, "http 401");
}

console.log("slack/discord/email/calendar start classification assertions passed");
TS

# --- 2. Both stubs ---
node scripts/stub-telegram-server.mjs >"${TEMP_LOGS}/telegram-stub.log" 2>&1 &
telegram_stub_pid=$!
node scripts/stub-teams-server.mjs >"${TEMP_LOGS}/teams-stub.log" 2>&1 &
teams_stub_pid=$!
for _ in $(seq 1 40); do
  curl -s "${TELEGRAM_STUB_URL}/_test/sent" >/dev/null 2>&1 && curl -s "${TEAMS_STUB_URL}/_test/sent" >/dev/null 2>&1 && break
  sleep 0.25
done

# --- config + runtime helpers ---
write_config() { # $1 = telegram|teams|both|loopback-only
  CONNECTOR_SET="$1" node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.session = { mode: "per_surface" };
const telegram = {
  enabled: true,
  tokenEnv: "TELEGRAM_SMOKE_TOKEN",
  apiBaseUrl: `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`,
  pollIntervalMs: 100,
  queueDrainMs: 250,
  allowedSenders: ["777"],
};
const teams = {
  enabled: true,
  appIdEnv: "TEAMS_SMOKE_APP_ID",
  tokenEnv: "TEAMS_SMOKE_APP_PASSWORD",
  tenantIdEnv: "TEAMS_SMOKE_TENANT_ID",
  tokenUrl: `http://127.0.0.1:${process.env.STUB_TEAMS_PORT}/tenant/oauth2/v2.0/token`,
  openIdMetadataUrl: `http://127.0.0.1:${process.env.STUB_TEAMS_PORT}/v1/.well-known/openidconfiguration`,
  allowedServiceUrls: [`http://127.0.0.1:${process.env.STUB_TEAMS_PORT}/teams/`],
  allowedSenders: ["0f0f0f0f-1111-2222-3333-444444444444"],
  queueDrainMs: 250,
};
const loopback = { enabled: true, allowedSenders: ["clint"], triggerPrefix: "!ms", pollMs: 100, queueDrainMs: 250 };
const sets = {
  telegram: { telegram },
  teams: { teams },
  both: { telegram, teams },
  "loopback-only": { loopback },
  "telegram+loopback": { telegram, loopback },
};
config.channels = sets[process.env.CONNECTOR_SET];
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
}

status_file() {
  echo "${RUNTIME_DATA}/connectors/$1/status.json"
}

# Poll the connector's status file until a JS predicate on it holds. Never assert
# on a fixed sleep: the runtime writes status asynchronously.
wait_for_status_json() { # connector, expression, [tries]
  local connector="$1" expression="$2" tries="${3:-200}" file
  file="$(status_file "${connector}")"
  for _ in $(seq 1 "${tries}"); do
    if node -e '
      const fs = require("node:fs");
      let status;
      try { status = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); } catch { process.exit(1); }
      process.exit(new Function("s", `return (${process.argv[2]});`)(status) ? 0 : 1);
    ' "${file}" "${expression}" 2>/dev/null; then
      return 0
    fi
    sleep 0.05
  done
  echo "status never matched: ${expression}" >&2
  echo "actual status ($(status_file "${connector}")): $(cat "${file}" 2>/dev/null || echo '<missing>')" >&2
  return 1
}

start_gateway() { # log name, [extra env assignments...]; sets GATEWAY_LOG
  GATEWAY_LOG="${TEMP_LOGS}/$1"; shift
  env "$@" ./scripts/start-gateway.sh >"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do
    curl -s -o /dev/null "${GATEWAY_URL}/health" && break
    sleep 0.1
  done
}

stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
    unset gateway_pid
  fi
}

fail_telegram_starts() { # count, status
  curl -s -X POST "${TELEGRAM_STUB_URL}/_test/fail-starts" -H "Content-Type: application/json" -d "{\"count\":$1,\"status\":$2}" >/dev/null
}

fail_teams_tokens() { # statuses, as a JSON array
  curl -s -X POST "${TEAMS_STUB_URL}/_test/fail-tokens" -H "Content-Type: application/json" -d "{\"statuses\":$1}" >/dev/null
}

telegram_calls() { # method
  curl -s "${TELEGRAM_STUB_URL}/_test/stats" | node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>console.log((JSON.parse(d).calls||{})[process.argv[1]]||0))" "$1"
}

teams_stat() { # name
  curl -s "${TEAMS_STUB_URL}/_test/stats" | node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>console.log(JSON.parse(d)[process.argv[1]]||0))" "$1"
}

telegram_stat() { # calls.<method> | held
  curl -s "${TELEGRAM_STUB_URL}/_test/stats" | node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{const s=JSON.parse(d);const key=process.argv[1];console.log(key.startsWith('calls.')?((s.calls||{})[key.slice(6)]||0):(s[key]||0));})" "$1"
}

# --- 3. (a) Telegram: two transient 503s at start, then it comes up ---
write_config telegram
fail_telegram_starts 2 503
start_gateway gateway-a.log

# The retrying state is visible while it waits, with the attempt and the next try.
wait_for_status_json telegram 's.state === "retrying" && s.retryAttempt === 1 && typeof s.nextRetryAt === "string"' || {
  echo "(a) a transient start failure should leave the connector retrying" >&2
  exit 1
}
# ... and it comes up by itself: no restart between the failure and the start.
wait_for_status_json telegram 's.state === "running"' 400 || {
  echo "(a) the connector never started after its transient failures" >&2
  exit 1
}
# Still the same gateway process that saw the failure.
kill -0 "${gateway_pid}"
grep -q 'connector telegram: start failed (attempt 1): .*HTTP 503.*retrying in 1.2s' "${GATEWAY_LOG}" || {
  echo "(a) the retried failure should be logged with its wait: $(cat "${GATEWAY_LOG}" | cut -c1-400)" >&2
  exit 1
}
grep -q 'connector telegram: start failed (attempt 2): ' "${GATEWAY_LOG}" || {
  echo "(a) the second attempt should be logged" >&2
  exit 1
}
grep -q 'connector telegram: started after 2 failed attempt(s)' "${GATEWAY_LOG}" || {
  echo "(a) the start after retries should be logged" >&2
  exit 1
}
stop_gateway

# --- 4. (b) Teams: the token endpoint refuses transiently (503, 429, 408), then answers ---
write_config teams
fail_teams_tokens '[503,429,408]'
start_gateway gateway-b.log
wait_for_status_json teams 's.state === "retrying"' || {
  echo "(b) a transient token failure should leave the connector retrying" >&2
  exit 1
}
wait_for_status_json teams 's.state === "running"' 400 || {
  echo "(b) the Teams connector never started after its token endpoint recovered" >&2
  exit 1
}
grep -q 'connector teams: start failed (attempt 1): .*HTTP 503' "${GATEWAY_LOG}" || { echo "(b) attempt 1 (503) should be retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'connector teams: start failed (attempt 2): .*HTTP 429' "${GATEWAY_LOG}" || { echo "(b) attempt 2 (429) should be retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'connector teams: start failed (attempt 3): .*HTTP 408' "${GATEWAY_LOG}" || { echo "(b) attempt 3 (408) should be retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'connector teams: started after 3 failed attempt(s)' "${GATEWAY_LOG}" || { echo "(b) the start after retries should be logged" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
stop_gateway

# --- 5. (c) + (f) A bad token: exactly one attempt, never retried, redacted ---
write_config telegram
rm -f "$(status_file telegram)"
TELEGRAM_SMOKE_TOKEN="123456:SENTINEL-START-RETRY-486"
export TELEGRAM_SMOKE_TOKEN
get_me_before="$(telegram_calls getMe)"
start_gateway gateway-c1.log
wait_for_status_json telegram 's.state === "error"' || { echo "(c) a bad token should leave the connector in error" >&2; exit 1; }
sleep 2.5   # longer than two shortened back-offs (1.2 s each): a retry would have shown by now
get_me_calls="$(( $(telegram_calls getMe) - get_me_before ))"
test "${get_me_calls}" = "1" || { echo "(c) a 401 start must be tried exactly once, saw ${get_me_calls} getMe call(s)" >&2; exit 1; }
grep -q 'connector telegram: start failed (not retried: http 401): ' "${GATEWAY_LOG}" || { echo "(c) a 401 should be logged as not retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'HTTP 401' "$(status_file telegram)" || { echo "(c) the 401 reason should be in the status" >&2; exit 1; }
# (f) The stub quotes the path it was asked for, which holds the token: neither the log nor
# the status may keep it.
for kept in "${GATEWAY_LOG}" "$(status_file telegram)"; do
  if grep -q 'SENTINEL-START-RETRY-486' "${kept}"; then
    echo "(f) the token was kept in ${kept}: $(grep -m1 'SENTINEL-START-RETRY-486' "${kept}" | cut -c1-300)" >&2
    exit 1
  fi
done
grep -q 'bot\*\*\*' "$(status_file telegram)" || { echo "(f) the reason should keep the redacted path" >&2; exit 1; }
stop_gateway

# --- 5b. (f) A transient failure that quotes the token is redacted in the retry path too ---
# The not-retried path is above. This is the other log line, `start failed (attempt
# N)`, which is written before the attempt that succeeds: it must be redacted as well.
write_config telegram
rm -f "$(status_file telegram)"
TELEGRAM_SMOKE_TOKEN="654321:SENTINEL-RETRY-PATH-486"
export TELEGRAM_SMOKE_TOKEN
# The stub accepts this token, so the refusal is a 503 like a provider's (a 401 would
# mean the token was unknown), and it quotes the path, which holds the token.
curl -s -X POST "${TELEGRAM_STUB_URL}/_test/accept-token" -H "Content-Type: application/json" -d '{"token":"654321:SENTINEL-RETRY-PATH-486"}' >/dev/null
curl -s -X POST "${TELEGRAM_STUB_URL}/_test/fail-starts" -H "Content-Type: application/json" -d '{"count":1,"status":503,"echoPath":true}' >/dev/null
start_gateway gateway-f2.log
for _ in $(seq 1 200); do
  grep -q 'connector telegram: start failed (attempt 1)' "${GATEWAY_LOG}" && break
  sleep 0.05
done
RETRY_LINE="$(grep -m1 'connector telegram: start failed (attempt 1)' "${GATEWAY_LOG}" || true)"
test -n "${RETRY_LINE}" || { echo "(f) the retried failure should be logged: $(cut -c1-400 "${GATEWAY_LOG}")" >&2; exit 1; }
case "${RETRY_LINE}" in
  *SENTINEL-RETRY-PATH-486*) echo "(f) the retried failure kept the token: ${RETRY_LINE}" >&2; exit 1 ;;
esac
case "${RETRY_LINE}" in
  *'bot***'*) ;;
  *) echo "(f) the retried failure should keep the redacted path: ${RETRY_LINE}" >&2; exit 1 ;;
esac
wait_for_status_json telegram 's.state === "running"' 400 || { echo "(f) the connector should come up after its transient failure" >&2; exit 1; }
grep -q 'connector telegram: started after 1 failed attempt(s)' "${GATEWAY_LOG}" || { echo "(f) the start after the retry should be logged" >&2; exit 1; }
if grep -q 'SENTINEL-RETRY-PATH-486' "${GATEWAY_LOG}"; then
  echo "(f) the token was kept in ${GATEWAY_LOG}: $(grep -m1 'SENTINEL-RETRY-PATH-486' "${GATEWAY_LOG}" | cut -c1-300)" >&2
  exit 1
fi
stop_gateway
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN

# --- 5c. (f) A reason is redacted before it is capped (#486 review) ---
# The log and the status file keep the first 300 characters of a reason, and redaction
# matches whole credentials: a cap applied first keeps whatever part of a credential
# crossed the cut, so the reason has to be redacted first. Here the token starts at
# character 290 of the reason and ten of its characters would survive a cap first.
write_config telegram
TELEGRAM_SMOKE_TOKEN="12345:CAP-SENTINEL-486-ABCDEFGH"
export TELEGRAM_SMOKE_TOKEN
rm -rf "$(status_file telegram)"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" MINDSTONE_CONNECTOR_START_RETRY_MS=60000 npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { startConfiguredConnectors, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";

const token = "12345:CAP-SENTINEL-486-ABCDEFGH";
// `fetch failed: ENOTFOUND ` is exactly what describe() puts before the cause's
// message, so the padding puts the credential at character 290 of the reason.
const lead = "fetch failed: ENOTFOUND ".length;
const causeMessage = `${'x'.repeat(290 - lead)}${token} and then some more text`;
(globalThis as unknown as { fetch: unknown }).fetch = async () => {
  throw new TypeError("fetch failed", { cause: Object.assign(new Error(causeMessage), { code: "ENOTFOUND" }) });
};
const log: string[] = [];
const realWrite = process.stderr.write.bind(process.stderr);
(process.stderr as unknown as { write: unknown }).write = (chunk: unknown, ...rest: unknown[]) => {
  log.push(String(chunk));
  return (realWrite as (...args: unknown[]) => boolean)(chunk, ...rest);
};

await startConfiguredConnectors();
const statusText = readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/telegram/status.json`, "utf8");
const status = JSON.parse(statusText) as Record<string, unknown>;
await stopConfiguredConnectors();
assert.equal(status.state, "retrying", `(f) a network failure should be retried: ${statusText}`);
// A cap applied before redaction leaves roughly the first ten characters of the token here.
for (let i = 0; i + 8 <= token.length; i += 1) {
  const slice = token.slice(i, i + 8);
  assert.ok(!statusText.includes(slice), `(f) the status kept ${JSON.stringify(slice)} of the token: ${statusText}`);
  assert.ok(!log.join("").includes(slice), `(f) the log kept ${JSON.stringify(slice)} of the token: ${log.join("")}`);
}
assert.ok(statusText.includes("***"), `(f) the reason should keep the redacted token: ${statusText}`);
assert.ok(String(status.lastError ?? "").length <= 300, `(f) the reason should still be capped: ${String(status.lastError ?? "").length} characters`);
console.log("(f) the reason is redacted before it is capped");
TS
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN

# --- 6. (c) A 403 is a refusal too: one attempt, no retry ---
write_config telegram
rm -f "$(status_file telegram)"
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN
fail_telegram_starts 1000 403
get_me_before="$(telegram_calls getMe)"
start_gateway gateway-c2.log
wait_for_status_json telegram 's.state === "error"' || { echo "(c) a 403 should leave the connector in error" >&2; exit 1; }
sleep 2.5
get_me_calls="$(( $(telegram_calls getMe) - get_me_before ))"
test "${get_me_calls}" = "1" || { echo "(c) a 403 start must be tried exactly once, saw ${get_me_calls} getMe call(s)" >&2; exit 1; }
grep -q 'connector telegram: start failed (not retried: http 403): ' "${GATEWAY_LOG}" || { echo "(c) a 403 should be logged as not retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
stop_gateway

# --- 7. (c) Teams `invalid_client`: one attempt, no retry ---
write_config teams
rm -f "$(status_file teams)"
TEAMS_SMOKE_APP_PASSWORD="wrong-password"
export TEAMS_SMOKE_APP_PASSWORD
tokens_before="$(teams_stat tokenRequests)"; refusals_before="$(teams_stat tokenRefusals)"
start_gateway gateway-c3.log
wait_for_status_json teams 's.state === "error"' || { echo "(c) invalid_client should leave the connector in error" >&2; exit 1; }
sleep 2.5
tokens_after="$(teams_stat tokenRequests)"; refusals_after="$(teams_stat tokenRefusals)"
test "$((tokens_after - tokens_before))" -eq 1 || { echo "(c) invalid_client must be tried exactly once, saw $((tokens_after - tokens_before)) token requests" >&2; exit 1; }
test "$((refusals_after - refusals_before))" -eq 1 || { echo "(c) the stub should have refused exactly one token request" >&2; exit 1; }
grep -q 'connector teams: start failed (not retried: http 401): ' "${GATEWAY_LOG}" || { echo "(c) invalid_client should be logged as not retried" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'invalid_client' "$(status_file teams)" || { echo "(c) the reason should say invalid_client" >&2; cat "$(status_file teams)" >&2; exit 1; }
stop_gateway

# --- 7b. (i) A configuration failure fails fast at the gateway too: a missing secret ---
# The retry rule has to be right at boot, not only in the classifier: one attempt,
# `error` in the status, and the log says why it is not retried (#486 review).
write_config telegram
rm -f "$(status_file telegram)"
# The connector's token setting names an env var this gateway was not given.
CONNECTOR_SET=telegram node -e '
  const { readFileSync, writeFileSync } = require("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const config = JSON.parse(readFileSync(path, "utf8"));
  config.channels.telegram.tokenEnv = "TELEGRAM_ABSENT_SECRET_486";
  writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
'
get_me_before="$(telegram_calls getMe)"
start_gateway gateway-i.log
wait_for_status_json telegram 's.state === "error"' || { echo "(i) a missing secret should leave the connector in error" >&2; exit 1; }
sleep 2.5   # longer than two shortened back-offs: a retry would have shown by now
test "$(( $(telegram_calls getMe) - get_me_before ))" = "0" || { echo "(i) a start that never reached the network should make no getMe call" >&2; exit 1; }
grep -q 'connector telegram: start failed (not retried: config): .*credential' "${GATEWAY_LOG}" || { echo "(i) a missing secret should be logged as not retried for a configuration reason" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
grep -q 'credential' "$(status_file telegram)" || { echo "(i) the status should say which credential was unresolved" >&2; cat "$(status_file telegram)" >&2; exit 1; }
test "$(grep -c 'connector telegram: start failed' "${GATEWAY_LOG}")" = "1" || { echo "(i) a configuration failure must be tried exactly once: $(grep -c 'connector telegram: start failed' "${GATEWAY_LOG}") attempts" >&2; cat "${GATEWAY_LOG}" >&2; exit 1; }
stop_gateway

# --- 8. (d) A retrying connector blocks neither /health nor another connector ---
TEAMS_SMOKE_APP_PASSWORD="stub-app-password"
export TEAMS_SMOKE_APP_PASSWORD
write_config telegram+loopback
mkdir -p "${SPOOL_DIR}"
rm -f "$(status_file telegram)"
fail_telegram_starts 1000 503
start_gateway gateway-d.log
wait_for_status_json telegram 's.state === "retrying"' || { echo "(d) the telegram connector should be retrying" >&2; exit 1; }
health_seconds="$(curl -s -o /dev/null -w '%{time_total}' "${GATEWAY_URL}/health")"
node -e "process.exit(Number(process.argv[1]) < 1 ? 0 : 1)" "${health_seconds}" || {
  echo "(d) /health waited ${health_seconds}s while a connector was retrying" >&2
  exit 1
}
# The other connector of the same boot runs and serves.
wait_for_status_json loopback 's.state === "running"' || { echo "(d) a retrying connector held the next one back" >&2; exit 1; }
printf '%s\n' '{"messageId":"r1","text":"!ms still working","senderId":"clint","chatId":"dm-clint","chatType":"direct"}' >> "${SPOOL_DIR}/inbox.jsonl"
outbox_ok=0
for _ in $(seq 1 80); do
  if [[ -f "${SPOOL_DIR}/outbox.jsonl" ]] && grep -q '"inReplyToMessageId":"r1"' "${SPOOL_DIR}/outbox.jsonl"; then outbox_ok=1; break; fi
  sleep 0.25
done
test "${outbox_ok}" = "1" || { echo "(d) the loopback connector never answered while telegram retried" >&2; cat "${SPOOL_DIR}/outbox.jsonl" 2>/dev/null >&2 || true; exit 1; }
# The retry that failed again is still retrying, not error.
wait_for_status_json telegram 's.state === "retrying" && s.retryAttempt >= 2' 400 || { echo "(d) the retry should keep going and keep counting" >&2; exit 1; }

# --- 9. (g) doctor and `mindstone status` show retrying as retrying, not as failure ---
wait_for_status_json telegram 's.state === "retrying"' || { echo "(g) telegram should be retrying for the doctor" >&2; exit 1; }
DOCTOR_OUT="$(./scripts/mindstone doctor 2>&1 || true)"
grep -q "connectors.catalog" <<<"${DOCTOR_OUT}" || { echo "(g) doctor should report the connector check" >&2; echo "${DOCTOR_OUT}" >&2; exit 1; }
grep -q "retrying (not a failure): telegram" <<<"${DOCTOR_OUT}" || { echo "(g) doctor should say the connector is retrying, not failed" >&2; echo "${DOCTOR_OUT}" >&2; exit 1; }
# What the doctor prints for a connector it counts as troubled is
# `troubled: <id> (<reason>)`, in the connectors.catalog detail. So the negative
# check reads that line, not the word "error": the reason here is
# "Telegram getMe failed: HTTP 503 …", which never holds it, so a `grep -qi
# "telegram.*error"` would pass with the connector counted as troubled too.
CATALOG_LINE="$(grep -m1 'connectors.catalog' <<<"${DOCTOR_OUT}")"
CATALOG_DETAIL="$(grep -A1 -m1 'connectors.catalog' <<<"${DOCTOR_OUT}" | tail -n 1)"
grep -q '^! \[warn\] connectors.catalog:' <<<"${CATALOG_LINE}" || {
  echo "(g) the connector check should be a warning, not a failure: ${CATALOG_LINE}" >&2
  echo "${DOCTOR_OUT}" >&2
  exit 1
}
grep -q 'retrying (not a failure): telegram (attempt ' <<<"${CATALOG_DETAIL}" || {
  echo "(g) the connector detail should say telegram is retrying: ${CATALOG_DETAIL}" >&2
  echo "${DOCTOR_OUT}" >&2
  exit 1
}
if grep -q 'troubled:' <<<"${CATALOG_DETAIL}"; then
  echo "(g) doctor counted the retrying connector as troubled: ${CATALOG_DETAIL}" >&2
  echo "${DOCTOR_OUT}" >&2
  exit 1
fi
if grep -qi "telegram.*error" <<<"${DOCTOR_OUT}"; then
  echo "(g) doctor should not report the retrying connector as an error" >&2
  echo "${DOCTOR_OUT}" >&2
  exit 1
fi
STATUS_OUT="$(./scripts/mindstone status 2>&1 || true)"
grep -q "Connector telegram: retrying (attempt " <<<"${STATUS_OUT}" || { echo "(g) status should show the connector retrying" >&2; echo "${STATUS_OUT}" >&2; exit 1; }
grep -q "next retry at " <<<"${STATUS_OUT}" || { echo "(g) status should say when it retries" >&2; echo "${STATUS_OUT}" >&2; exit 1; }
STATUS_JSON="$(./scripts/mindstone status --json 2>&1)"
grep -q '"state": "retrying"' <<<"${STATUS_JSON}" || { echo "(g) status --json should carry the retrying state" >&2; exit 1; }
grep -q '"nextRetryAt"' <<<"${STATUS_JSON}" || { echo "(g) status --json should carry the next retry time" >&2; exit 1; }
stop_gateway

# --- 10. (e) A stop cancels a pending retry ---
write_config telegram
rm -f "$(status_file telegram)"
fail_telegram_starts 1000 503
# A long wait, so a pending retry is still pending when the gateway stops.
start_gateway gateway-e.log MINDSTONE_CONNECTOR_START_RETRY_MS=60000
wait_for_status_json telegram 's.state === "retrying"' || { echo "(e) telegram should be retrying before the stop" >&2; exit 1; }
calls_before="$(telegram_calls getMe)"
stop_gateway
test "$(telegram_calls getMe)" = "${calls_before}" || { echo "(e) a retry ran after the gateway stopped" >&2; exit 1; }
wait_for_status_json telegram 's.state === "stopped"' || { echo "(e) the stopped connector should say so" >&2; cat "$(status_file telegram)" >&2; exit 1; }
node -e '
  const status = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  if (status.retryAttempt !== undefined || status.nextRetryAt !== undefined) {
    console.error("(e) a stopped connector must not keep a pending retry", status);
    process.exit(1);
  }
' "$(status_file telegram)"
# Nothing attempts again after the stop, and the stopped status keeps no retry to show.
sleep 3
test "$(telegram_calls getMe)" = "${calls_before}" || { echo "(e) a retry ran after the gateway stopped" >&2; exit 1; }

# --- 10a. (j) A saved setting cancels the pending retry, and the retry re-reads the settings ---
# A retry fires with nobody watching, and a saved setting applies at the next boot:
# a connector turned off (or re-configured) while it waited must stand down instead
# of coming up with the settings it was armed with (#486 review).
write_config telegram
node -e '
  const fs = require("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const config = JSON.parse(fs.readFileSync(path, "utf8"));
  // The gateway host auth, so /admin/config answers this smoke at all.
  config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "SMOKE_GATEWAY_TOKEN" }, admin: { tokenEnv: "SMOKE_ADMIN_TOKEN" } };
  fs.writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
'
rm -rf "$(status_file telegram)"
fail_telegram_starts 1000 503
# A long wait, so the retry is still pending when the setting is saved.
start_gateway gateway-j.log MINDSTONE_CONNECTOR_START_RETRY_MS=60000
wait_for_status_json telegram 's.state === "retrying"' || { echo "(j) telegram should be retrying before the save" >&2; exit 1; }
ADMIN=(-H "Authorization: Bearer ${SMOKE_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
PATCH_CODE="$(curl -s -o "${TEMP_LOGS}/j-patch.json" -w '%{http_code}' -X PATCH "${ADMIN[@]}" --data '{"telegram":{"enabled":false}}' "${GATEWAY_URL}/admin/config/channels")"
test "${PATCH_CODE}" = "200" || { echo "(j) turning the connector off should be saved: HTTP ${PATCH_CODE} $(cut -c1-300 "${TEMP_LOGS}/j-patch.json")" >&2; exit 1; }
grep -q '"channels.telegram.enabled"' "${TEMP_LOGS}/j-patch.json" || { echo "(j) the save should report the changed setting: $(cat "${TEMP_LOGS}/j-patch.json")" >&2; exit 1; }
# The pending retry is gone, not merely harmless: the connector says it stopped, and why.
wait_for_status_json telegram 's.state === "stopped" && s.lastError === "turned off while a start retry was waiting or under way"' || {
  echo "(j) a saved setting should stand the pending retry down and say the connector was turned off: $(cat "$(status_file telegram)")" >&2
  exit 1
}
calls_before="$(telegram_calls getMe)"
sleep 2.5
test "$(telegram_calls getMe)" = "${calls_before}" || { echo "(j) a retry ran after the connector was turned off" >&2; exit 1; }
node -e '
  const status = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  if (status.retryAttempt !== undefined || status.nextRetryAt !== undefined) { console.error("(j) a canceled retry left a retry to show", status); process.exit(1); }
  if (String(status.lastError ?? "").includes("restarts")) { console.error("(j) a connector turned off should not say it starts again", status); process.exit(1); }
' "$(status_file telegram)"
stop_gateway

# --- 10a2. (j) A hand-edited setting stands the retry down too, when it fires ---
# The save above never reaches the timer (the handler cancels it). A config edited on
# the gateway host, or written by anything else, only meets the retry's own re-read.
write_config telegram
rm -rf "$(status_file telegram)"
fail_telegram_starts 1000 503
start_gateway gateway-j2.log MINDSTONE_CONNECTOR_START_RETRY_MS=1500
wait_for_status_json telegram 's.state === "retrying"' || { echo "(j) telegram should be retrying before the hand edit" >&2; exit 1; }
calls_before="$(telegram_calls getMe)"
node -e '
  const fs = require("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const config = JSON.parse(fs.readFileSync(path, "utf8"));
  config.channels.telegram.enabled = false;
  fs.writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
'
wait_for_status_json telegram 's.state === "stopped" && s.lastError === "turned off while a start retry was waiting or under way"' 200 || {
  echo "(j) a retry should re-read the settings and stand down: $(cat "$(status_file telegram)")" >&2
  exit 1
}
test "$(telegram_calls getMe)" = "${calls_before}" || { echo "(j) a retry ran on settings the save had already replaced" >&2; exit 1; }
stop_gateway

# --- 10a3. (j) A changed setting on a connector left enabled says when it comes back ---
# The two legs above end on a connector that is no longer enabled, and the status they
# leave must not promise a return. This one keeps `enabled: true` and changes a setting:
# the same stand-down has to say the connector starts again when the gateway restarts
# with the new settings (#486 review).
write_config telegram
rm -rf "$(status_file telegram)"
fail_telegram_starts 1000 503
start_gateway gateway-j3.log MINDSTONE_CONNECTOR_START_RETRY_MS=1500
wait_for_status_json telegram 's.state === "retrying"' || { echo "(j) telegram should be retrying before the setting changes" >&2; exit 1; }
calls_before="$(telegram_calls getMe)"
node -e '
  const fs = require("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const config = JSON.parse(fs.readFileSync(path, "utf8"));
  config.channels.telegram.pollIntervalMs = 400;
  fs.writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
'
wait_for_status_json telegram 's.state === "stopped" && s.lastError === "settings changed while a start retry was waiting or under way; it starts again when the gateway restarts with the new settings"' 200 || {
  echo "(j) a changed setting on an enabled connector should say it comes back after a restart: $(cat "$(status_file telegram)")" >&2
  exit 1
}
test "$(telegram_calls getMe)" = "${calls_before}" || { echo "(j) a retry ran on settings that had already changed" >&2; exit 1; }
stop_gateway

# --- 10b. (e) The stop itself cancels the pending retry, not the process exit ---
# A process that exits takes its timers with it, so section 10 would pass even if
# stopConfiguredConnectors() left the retry pending. Here the gateway's own start
# and stop run in this one process, which then stays alive past the retry's due
# time: only the cancellation can keep the second attempt from happening.
write_config telegram
rm -f "$(status_file telegram)"
fail_telegram_starts 1000 503
get_me_before="$(telegram_calls getMe)"
# The stub counts every leg's calls: this one compares against that starting point.
SMOKE_GETME_BEFORE="${get_me_before}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" MINDSTONE_CONNECTOR_START_RETRY_MS=700 npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { startConfiguredConnectors, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";

const stub = `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`;
const statusPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/telegram/status.json`;
const readStatus = (): Record<string, unknown> => {
  try {
    return JSON.parse(readFileSync(statusPath, "utf8")) as Record<string, unknown>;
  } catch {
    // No status file yet: the connector never got far enough to write one.
    return {};
  }
};
const getMeCalls = async (): Promise<number> => {
  const stats = (await (await fetch(`${stub}/_test/stats`)).json()) as { calls?: Record<string, number> };
  return stats.calls?.getMe ?? 0;
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const baseline = Number(process.env.SMOKE_GETME_BEFORE ?? 0);
const attempts = async () => (await getMeCalls()) - baseline;

await startConfiguredConnectors();
assert.equal(readStatus().state, "retrying", "the stub still answers 503: the start should be retrying");
assert.equal(await attempts(), 1, "the boot start should have made exactly one getMe call");

// The stop happens here, with the retry 700 ms away, and this process stays up.
await stopConfiguredConnectors();
assert.equal(readStatus().state, "stopped", "a stopped connector should say so");

// Past the retry's due time several times over: a pending timer would have fired.
await sleep(2_600);
assert.equal(await attempts(), 1, "(e) a retry ran after the in-process stop: the stop left the timer pending");
const status = readStatus();
assert.equal(status.state, "stopped", `(e) a fired retry rewrote the stopped status: ${JSON.stringify(status)}`);
assert.equal(status.retryAttempt, undefined, "a stopped connector keeps no retry attempt");
assert.equal(status.nextRetryAt, undefined, "a stopped connector keeps no next retry time");
console.log("(e) an in-process stop canceled the pending retry");
TS
test "$(telegram_calls getMe)" = "$(( get_me_before + 1 ))" || { echo "(e) the in-process boot should have made exactly one getMe call, saw $(( $(telegram_calls getMe) - get_me_before ))" >&2; exit 1; }

# --- 10c. (l) A stop that lands while a start is still awaiting (#486 review) ---
# A start is an await: the stop has no handle to take down yet, so this leg holds the
# stub's getMe across a stop and then releases it. Without the guard, the attempt
# finishes, registers itself and polls behind a stopped gateway's back.
write_config telegram
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN
rm -rf "$(status_file telegram)"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { startConfiguredConnectors, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";

const stub = `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`;
const statusPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/telegram/status.json`;
const readStatus = (): Record<string, unknown> => {
  try {
    return JSON.parse(readFileSync(statusPath, "utf8")) as Record<string, unknown>;
  } catch {
    // No status file yet: the connector never got far enough to write one.
    return {};
  }
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

// The stub's counters, and the two controls this leg needs on its start.
const counts = async (): Promise<Record<string, number>> => {
  const stats = (await (await fetch(`${stub}/_test/stats`)).json()) as { calls?: Record<string, number> };
  return stats.calls ?? {};
};
const post = async (path: string, body: unknown) => {
  await fetch(`${stub}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
};
const failStarts = (count: number, status = 503) => post("/_test/fail-starts", { count, status });
const holdStarts = (count: number) => post("/_test/hold-starts", { count });
const releaseStarts = () => post("/_test/release", {});
const polls = async () => (await counts()).getUpdates ?? 0;
const attempts = async () => (await counts()).getMe ?? 0;

// A pending retry is an unref'd timer: it keeps nothing alive and shows in no handle
// list, so the guard that cancels it is checked by counting the timers the gateway
// arms itself. Each entry is removed when its timer fires or is cleared.
const armed: Array<{ timer: unknown; delay: number }> = [];
const dropArmed = (timer: unknown) => {
  const at = armed.findIndex((entry) => entry.timer === timer);
  if (at >= 0) armed.splice(at, 1);
};
const realSetTimeout = globalThis.setTimeout.bind(globalThis);
const realClearTimeout = globalThis.clearTimeout.bind(globalThis);
(globalThis as unknown as { setTimeout: unknown }).setTimeout = (fn: (...args: unknown[]) => void, delay?: number, ...args: unknown[]) => {
  let timer: unknown;
  timer = realSetTimeout(
    (...fired: unknown[]) => {
      dropArmed(timer);
      fn(...fired);
    },
    delay,
    ...args,
  );
  armed.push({ timer, delay: Number(delay ?? 0) });
  return timer;
};
(globalThis as unknown as { clearTimeout: unknown }).clearTimeout = (timer: unknown) => {
  dropArmed(timer);
  return realClearTimeout(timer as never);
};
const pendingWithDelay = (delay: number) => armed.filter((entry) => entry.delay === delay).length;

// (l1) A stop while the start is awaiting: the connector stays down, and never polls.
await failStarts(0);
await releaseStarts();
await holdStarts(1);
const heldBoot = startConfiguredConnectors();
await sleep(300);   // the boot is now waiting on the held getMe
await stopConfiguredConnectors();
assert.equal(readStatus().state, "stopped", "(l) a stop during a start should leave the connector stopped");
await releaseStarts();
await heldBoot;
assert.equal(readStatus().state, "stopped", "(l) a start that finished after the stop wrote running");
const pollsAtStop = await polls();
await sleep(600);   // several poll intervals of the connector that just "started"
assert.equal(await polls(), pollsAtStop, "(l) a connector the stop caught went on polling");
assert.equal(readStatus().state, "stopped", "(l) a polling connector rewrote the stopped status");

// (l2) The same in one process that restarts: start, stop mid-start, start, stop
// mid-start. Nothing from either boot may poll after the last stop.
await holdStarts(1);
const firstBoot = startConfiguredConnectors();
await sleep(300);
await stopConfiguredConnectors();
await releaseStarts();
await firstBoot;
await holdStarts(1);
const secondBoot = startConfiguredConnectors();
await sleep(300);
await stopConfiguredConnectors();
await releaseStarts();
await secondBoot;
const pollsAfterRestart = await polls();
await sleep(600);
assert.equal(await polls(), pollsAfterRestart, "(l) an instance from before the restart polled after the last stop");
assert.equal(readStatus().state, "stopped", "(l) the restarted connector should be stopped");

// (l3) The stop cancels the pending retry timer rather than leaving it to fire.
await failStarts(1000);
process.env.MINDSTONE_CONNECTOR_START_RETRY_MS = "1100";
await startConfiguredConnectors();
assert.equal(readStatus().state, "retrying", "the stub still answers 503: the start should be retrying");
assert.equal(pendingWithDelay(1100), 1, "the retry should be armed with its wait");
// The timer is unref'd: a pending retry never keeps the gateway's process alive by itself.
const retryTimer = armed.find((entry) => entry.delay === 1100)!.timer as { hasRef?: () => boolean };
assert.equal(typeof retryTimer.hasRef, "function", "the retry should be armed with a real Node timer");
assert.equal(retryTimer.hasRef!(), false, "(l) a pending retry should be unref'd, so it never holds the process open");
await stopConfiguredConnectors();
assert.equal(pendingWithDelay(1100), 0, "(l) the stop left the pending retry timer armed");

// (l4) A retry armed by an earlier boot stands down on its own timer's check: it is
// not cleared, and this process stays up past its due time.
await failStarts(1000);
process.env.MINDSTONE_CONNECTOR_START_RETRY_MS = "4000";
await startConfiguredConnectors();
assert.equal(readStatus().state, "retrying", "the first boot's start should be retrying");
process.env.MINDSTONE_CONNECTOR_START_RETRY_MS = "60000";
await startConfiguredConnectors();
assert.equal(readStatus().state, "retrying", "the second boot's start should be retrying");
const attemptsAfterBoots = await attempts();
assert.equal(pendingWithDelay(4000) + pendingWithDelay(60000), 2, "both boots should have left a retry pending");
await sleep(5000);   // past the first boot's wait
assert.equal(await attempts(), attemptsAfterBoots, "(l) a retry armed by an earlier boot ran anyway");
assert.equal(readStatus().state, "retrying", "(l) the second boot's retry should still be pending");
await stopConfiguredConnectors();
assert.equal(pendingWithDelay(60000), 0, "(l) the stop left the second boot's retry armed");
console.log("(l) a stop during a start leaves nothing running, and cancels every timer it armed");
TS

# --- 11. (h) A status write that fails when a retry fires: no crash, no stall ---
# The dangerous moment is a *retry*, not the boot: it runs with no caller to catch
# anything, so a throw from the status write is an unhandled rejection (fatal on
# this Node), or, before this was handled, a connector left in `retrying` with no
# pending timer, i.e. stuck for good. So the boot attempt writes its status into a
# working directory, and the path is turned into a directory before the retry
# fires: every write then fails (EISDIR), the way a full or read-only runtime dir
# would.
write_config telegram
TELEGRAM_SMOKE_TOKEN="stub-token"
TEAMS_SMOKE_APP_PASSWORD="stub-app-password"
export TELEGRAM_SMOKE_TOKEN TEAMS_SMOKE_APP_PASSWORD
rm -rf "$(status_file telegram)"
fail_telegram_starts 3 503
start_gateway gateway-h.log
for _ in $(seq 1 200); do
  grep -q 'connector telegram: start failed (attempt 1)' "${GATEWAY_LOG}" && break
  sleep 0.05
done
grep -q 'connector telegram: start failed (attempt 1)' "${GATEWAY_LOG}" || {
  echo "(h) the first attempt should be logged: $(cut -c1-400 "${GATEWAY_LOG}")" >&2
  exit 1
}
# Now break the status path, before the retry (1.2s away) fires.
rm -rf "$(status_file telegram)"
mkdir -p "$(status_file telegram)"
for _ in $(seq 1 200); do
  grep -q 'connector telegram: start failed (attempt 2)' "${GATEWAY_LOG}" && break
  sleep 0.05
done
grep -q 'connector telegram: start failed (attempt 2)' "${GATEWAY_LOG}" || {
  echo "(h) the retry should have fired: $(cut -c1-600 "${GATEWAY_LOG}")" >&2
  exit 1
}
reported=0
for _ in $(seq 1 200); do
  reported="$(grep -c 'connector telegram: could not record its status' "${GATEWAY_LOG}" || true)"
  [[ "${reported}" -ge 1 ]] && break
  sleep 0.05
done
[[ "${reported}" -ge 1 ]] || {
  echo "(h) an unwritable status at retry time should be reported, not thrown: $(cut -c1-600 "${GATEWAY_LOG}")" >&2
  exit 1
}
kill -0 "${gateway_pid}" || { echo "(h) a failed status write at retry time killed the gateway: $(cut -c1-600 "${GATEWAY_LOG}")" >&2; exit 1; }
# The retry loop still runs: with the status writable again, the connector comes up.
rm -rf "$(status_file telegram)"
wait_for_status_json telegram 's.state === "running"' 400 || {
  echo "(h) the retry loop stalled after a failed status write: $(cut -c1-600 "${GATEWAY_LOG}")" >&2
  exit 1
}
grep -q 'connector telegram: started after 3 failed attempt(s)' "${GATEWAY_LOG}" || {
  echo "(h) the retries should have continued past the failing status write" >&2
  exit 1
}
if grep -Eq 'nhandled|retry attempt ended unexpectedly' "${GATEWAY_LOG}"; then
  echo "(h) the gateway log shows an unhandled rejection: $(grep -m1 -E 'nhandled|retry attempt ended unexpectedly' "${GATEWAY_LOG}")" >&2
  exit 1
fi
stop_gateway

# --- 12. (m) Turning the connector off stands down a retry already in flight ---
# A retry fires with nobody awaiting it. The admin save and the timer's own re-read
# only cover a retry still waiting, so this leg lets the retry fire, holds the getMe
# it is waiting on, saves `enabled: false` while it hangs and only then releases it:
# the attempt must stand down instead of registering a running connector that polls.
write_config telegram
node -e '
  const fs = require("node:fs");
  const path = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
  const config = JSON.parse(fs.readFileSync(path, "utf8"));
  // The gateway host auth, so /admin/config answers this smoke at all.
  config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "SMOKE_GATEWAY_TOKEN" }, admin: { tokenEnv: "SMOKE_ADMIN_TOKEN" } };
  fs.writeFileSync(path, `${JSON.stringify(config, null, 2)}\n`);
'
rm -rf "$(status_file telegram)"
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN
# The boot's getMe is failed, and the hold is left for the retry's own getMe: the
# stub checks the failure count first, so the order here is what puts the call in
# flight when the setting is saved.
fail_telegram_starts 1 503
curl -s -X POST "${TELEGRAM_STUB_URL}/_test/hold-starts" -H 'Content-Type: application/json' -d '{"count":1}' >/dev/null
start_gateway gateway-m.log MINDSTONE_CONNECTOR_START_RETRY_MS=900
wait_for_status_json telegram 's.state === "retrying" && s.retryAttempt === 1' || {
  echo "(m) telegram should be retrying before the retry fires" >&2
  exit 1
}
held_now=0
for _ in $(seq 1 200); do
  held_now="$(telegram_stat held)"
  [[ "${held_now}" -ge 1 ]] && break
  sleep 0.05
done
[[ "${held_now}" -ge 1 ]] || { echo "(m) the retry's getMe should be in flight: $(cat "${GATEWAY_LOG}" | cut -c1-600)" >&2; exit 1; }
ADMIN=(-H "Authorization: Bearer ${SMOKE_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
PATCH_CODE="$(curl -s -o "${TEMP_LOGS}/m-patch.json" -w '%{http_code}' -X PATCH "${ADMIN[@]}" --data '{"telegram":{"enabled":false}}' "${GATEWAY_URL}/admin/config/channels")"
test "${PATCH_CODE}" = "200" || { echo "(m) turning the connector off should be saved: HTTP ${PATCH_CODE} $(cut -c1-300 "${TEMP_LOGS}/m-patch.json")" >&2; exit 1; }
# The retry is in flight, not waiting: its timer already fired, so only the attempt's
# own check can stand it down.
wait_for_status_json telegram 's.state === "retrying"' 20 || { echo "(m) the in-flight retry should not have changed the status yet: $(cat "$(status_file telegram)")" >&2; exit 1; }
curl -s -X POST "${TELEGRAM_STUB_URL}/_test/release" -H 'Content-Type: application/json' -d '{}' >/dev/null
wait_for_status_json telegram 's.state === "stopped" && s.lastError === "turned off while a start retry was waiting or under way"' || {
  echo "(m) an attempt in flight when the connector was turned off came up anyway: $(cat "$(status_file telegram)")" >&2
  cat "${GATEWAY_LOG}" >&2
  exit 1
}
polls_before="$(telegram_calls getUpdates)"
sleep 1.2
test "$(telegram_calls getUpdates)" = "${polls_before}" || { echo "(m) a connector turned off while its retry was in flight went on polling" >&2; exit 1; }
if grep -q 'connector telegram: started after 1 failed attempt(s)' "${GATEWAY_LOG}"; then
  echo "(m) an attempt stood down should not be logged as a start" >&2
  exit 1
fi
stop_gateway
echo "(m) turning the connector off stood down a retry that was already in flight"

# --- 13. (n) A Teams start a stop and start cut off leaves one live session ---
# Two boots in one process, both waiting on the same held token request: the connector
# shares one token request per app between starts, so the held call is both boots' await.
# The cut-off boot's continuation registers /api/messages first; without the guard the
# live boot then fails with it "already served", an unclassified error it never retries,
# and Teams stays down. Here the cut-off start registers nothing and the live boot owns
# the path.
write_config teams
TEAMS_SMOKE_APP_PASSWORD="stub-app-password"
export TEAMS_SMOKE_APP_PASSWORD
rm -rf "$(status_file teams)"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  connectorHttpRouteOwner,
  startConfiguredConnectors,
  stopConfiguredConnectors,
} from "./packages/mindstone-gateway/src/index.ts";

const stub = `http://127.0.0.1:${process.env.STUB_TEAMS_PORT}`;
const statusPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/teams/status.json`;
const readStatus = (): Record<string, unknown> => {
  try {
    return JSON.parse(readFileSync(statusPath, "utf8")) as Record<string, unknown>;
  } catch {
    return {};
  }
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const post = async (path: string, body: unknown) => {
  await fetch(`${stub}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
};
const heldTokens = async (): Promise<number> => {
  const stats = (await (await fetch(`${stub}/_test/stats`)).json()) as { heldTokens?: number };
  return stats.heldTokens ?? 0;
};

await post("/_test/hold-tokens", { count: 1 });
const cutOffBoot = startConfiguredConnectors();
for (let i = 0; i < 100 && (await heldTokens()) < 1; i += 1) await sleep(50);
assert.equal(await heldTokens(), 1, "(n) the first boot's token request should be held");

await stopConfiguredConnectors();
assert.equal(readStatus().state, "stopped", `(n) the stop should leave teams stopped: ${JSON.stringify(readStatus())}`);

// The live boot: it joins the same held token request, so it is mid-start too when the
// token arrives. Its continuation is queued behind the cut-off boot's.
const liveBoot = startConfiguredConnectors();
await sleep(200);
assert.equal(readStatus().state, "stopped", `(n) the live boot should still be starting: ${JSON.stringify(readStatus())}`);

// The token arrives for both. Only the live boot may register the route.
await post("/_test/release", {});
await Promise.all([cutOffBoot, liveBoot]);
await sleep(200);
assert.equal(readStatus().state, "running", `(n) the live boot should bring teams up: ${JSON.stringify(readStatus())}`);
assert.equal(connectorHttpRouteOwner("/api/messages"), "teams", "(n) the live boot should serve /api/messages");

await stopConfiguredConnectors();
console.log("(n) a Teams start cut off by a stop and start left the live boot's session alone");
TS

# --- 14. (n) A cut-off start removes only its own routes, never the live boot's ---
# Same shape with a route path that comes from the connector's settings, so the two
# boots register different paths: the cut-off start takes down its own path and
# leaves the live boot's alone. It fails if the removal deletes every route with the
# connector's id.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { registerConnector } from "@mindstone-agent/core";
import {
  connectorHttpRouteOwner,
  startConfiguredConnectors,
  stopConfiguredConnectors,
} from "./packages/mindstone-gateway/src/index.ts";

const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const setRoutePath = (routePath: string) => {
  const config = JSON.parse(readFileSync(configPath, "utf8"));
  config.channels = { smokeroute: { enabled: true, routePath } };
  writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
};
const readStatus = (): Record<string, unknown> => {
  try {
    return JSON.parse(readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/smokeroute/status.json`, "utf8")) as Record<string, unknown>;
  } catch {
    return {};
  }
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

// A minimal connector whose only job is to register the route path its settings name,
// and to be held after registering it, so a stop and a second boot can land mid-start.
let releaseStart: (() => void) | undefined;
let heldGate: Promise<void> | undefined;
registerConnector({
  id: "smokeroute",
  meta: { id: "smokeroute", label: "Smoke route connector" },
  capabilities: {},
  async startInbound(ctx) {
    const routePath = String(ctx.channelConfig.routePath ?? "/api/smoke");
    const unregister = ctx.registerHttpRoute!({ method: "POST", path: routePath, handle: async () => ({ status: 200, body: { ok: true } }) });
    if (heldGate) {
      const gate = heldGate;
      heldGate = undefined;
      await gate;
    }
    return { stop: () => unregister() };
  },
  async sendOutbound() {
    // Nothing is delivered in this leg.
  },
});

setRoutePath("/api/smoke-a");
heldGate = new Promise<void>((resolve) => (releaseStart = resolve));
const cutOffBoot = startConfiguredConnectors();
await sleep(300);
assert.equal(connectorHttpRouteOwner("/api/smoke-a"), "smokeroute", "the first boot should register its own path");

await stopConfiguredConnectors();
// The saved setting comes into effect at the next boot, which registers another path.
setRoutePath("/api/smoke-b");
await startConfiguredConnectors();
assert.equal(readStatus().state, "running", `the live boot should be running: ${JSON.stringify(readStatus())}`);
assert.equal(connectorHttpRouteOwner("/api/smoke-b"), "smokeroute", "the live boot should serve its own path");

releaseStart!();
await cutOffBoot;
assert.equal(connectorHttpRouteOwner("/api/smoke-a"), undefined, "(n) the cut-off start should take its own path down");
assert.equal(connectorHttpRouteOwner("/api/smoke-b"), "smokeroute", "(n) the cut-off start removed the live boot's route");
assert.equal(readStatus().state, "running", `(n) the cut-off start overwrote the live boot's status: ${JSON.stringify(readStatus())}`);

await stopConfiguredConnectors();
console.log("(n) a cut-off start removed only its own route");
TS

# --- 15. (o) A cut-off start that fails leaves the later boot's status and timers alone ---
# The catch of a start attempt checks the generation too. Without that, a start cut
# off by a stop and start, whose held call then fails, would write `retrying` over the
# live boot's `running`, arm a retry of its own and log a failure that isn't happening.
write_config telegram
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN
rm -rf "$(status_file telegram)"
# A long wait, so a retry armed by the cut-off attempt would still be pending at the end.
MINDSTONE_CONNECTOR_START_RETRY_MS=60000 MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { startConfiguredConnectors, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";

const stub = `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`;
const statusPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/telegram/status.json`;
const readStatus = (): Record<string, unknown> => {
  try {
    return JSON.parse(readFileSync(statusPath, "utf8")) as Record<string, unknown>;
  } catch {
    return {};
  }
};
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const post = async (path: string, body: unknown) => {
  await fetch(`${stub}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
};
const stats = async (): Promise<{ calls?: Record<string, number>; held?: number }> => (await (await fetch(`${stub}/_test/stats`)).json()) as { calls?: Record<string, number>; held?: number };
const polls = async () => (await stats()).calls?.getUpdates ?? 0;

// The retry timer the gateway arms, counted through the process's own setTimeout.
const armed: Array<{ timer: unknown; delay: number }> = [];
const dropArmed = (timer: unknown) => {
  const at = armed.findIndex((entry) => entry.timer === timer);
  if (at >= 0) armed.splice(at, 1);
};
const realSetTimeout = globalThis.setTimeout.bind(globalThis);
const realClearTimeout = globalThis.clearTimeout.bind(globalThis);
(globalThis as unknown as { setTimeout: unknown }).setTimeout = (fn: (...args: unknown[]) => void, delay?: number, ...args: unknown[]) => {
  let timer: unknown;
  timer = realSetTimeout(
    (...fired: unknown[]) => {
      dropArmed(timer);
      fn(...fired);
    },
    delay,
    ...args,
  );
  armed.push({ timer, delay: Number(delay ?? 0) });
  return timer;
};
(globalThis as unknown as { clearTimeout: unknown }).clearTimeout = (timer: unknown) => {
  dropArmed(timer);
  return realClearTimeout(timer as never);
};
const pendingWithDelay = (delay: number) => armed.filter((entry) => entry.delay === delay).length;

// Every reason the gateway writes to its log, so a line from the cut-off start is seen.
const logged: string[] = [];
const realStderrWrite = process.stderr.write.bind(process.stderr);
(process.stderr as unknown as { write: unknown }).write = (chunk: unknown, ...rest: unknown[]) => {
  logged.push(String(chunk));
  return (realStderrWrite as (...args: unknown[]) => boolean)(chunk, ...rest);
};

await post("/_test/fail-starts", { count: 0 });
await post("/_test/hold-starts", { count: 1 });

// The first boot waits on a held getMe; the stop cuts it off and the second boot
// starts for real.
const cutOffBoot = startConfiguredConnectors();
for (let i = 0; i < 100 && ((await stats()).held ?? 0) < 1; i += 1) await sleep(50);
assert.equal((await stats()).held, 1, "the first boot's getMe should be held");
await stopConfiguredConnectors();
await startConfiguredConnectors();
assert.equal(readStatus().state, "running", `the live boot should be running: ${JSON.stringify(readStatus())}`);
const pollsAtStart = await polls();

// The held call now fails transiently, hours after the stop in the real case.
await post("/_test/release", { status: 503 });
await cutOffBoot;
await sleep(300);
assert.equal(readStatus().state, "running", `(o) a cut-off start that failed overwrote the live boot's status: ${JSON.stringify(readStatus())}`);
assert.equal(readStatus().retryAttempt, undefined, "(o) a cut-off start that failed armed a retry on the live boot");
assert.equal(pendingWithDelay(60_000), 0, "(o) a cut-off start that failed left a retry timer pending");
assert.equal(
  logged.filter((line) => line.includes("connector telegram: start failed")).length,
  0,
  `(o) a cut-off start that failed logged a failure of the live connector: ${logged.filter((line) => line.includes("connector telegram")).join(" | ")}`,
);
await sleep(300);
assert.ok((await polls()) > pollsAtStart, "(o) the live boot's polling should have gone on");
assert.equal(readStatus().state, "running", "(o) the live boot's status should still be running");

await stopConfiguredConnectors();
console.log("(o) a cut-off start that failed left the live boot's status, timer and log alone");
TS

# --- 16. (p) A failure that isn't retried says why, and so does the doctor ---
# A failed fetch says only `fetch failed`; the cause's code is what an operator needs.
# A certificate the gateway won't accept is a configuration verdict, so this is also
# the case that must never retry, and the status and the doctor both have to say so.
write_config telegram
TELEGRAM_SMOKE_TOKEN="stub-token"
export TELEGRAM_SMOKE_TOKEN
rm -rf "$(status_file telegram)"
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { startConfiguredConnectors, stopConfiguredConnectors } from "./packages/mindstone-gateway/src/index.ts";

// The shape undici throws for a certificate it won't accept: the message is
// `fetch failed` and everything useful is on the cause.
(globalThis as unknown as { fetch: unknown }).fetch = async () => {
  throw new TypeError("fetch failed", { cause: Object.assign(new Error("self-signed certificate"), { code: "DEPTH_ZERO_SELF_SIGNED_CERT" }) });
};

await startConfiguredConnectors();
const status = JSON.parse(readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/connectors/telegram/status.json`, "utf8")) as Record<string, unknown>;
const reason = String(status.lastError ?? "");
assert.equal(status.state, "error", `(p) a certificate failure should not be retried: ${JSON.stringify(status)}`);
assert.ok(reason.includes("DEPTH_ZERO_SELF_SIGNED_CERT"), `(p) the status should carry the cause's code: ${reason}`);
assert.ok(reason.includes("not retried"), `(p) the status should say it will not be retried: ${reason}`);
await stopConfiguredConnectors();
console.log("(p) a failure that isn't retried carries its cause and says so in the status");
TS
DOCTOR_OUT="$(./scripts/mindstone doctor 2>&1 || true)"
grep -q 'DEPTH_ZERO_SELF_SIGNED_CERT' <<<"${DOCTOR_OUT}" || { echo "(p) the doctor should carry the cause's code" >&2; echo "${DOCTOR_OUT}" >&2; exit 1; }
grep -q 'not retried' <<<"${DOCTOR_OUT}" || { echo "(p) the doctor should say the failure is not retried" >&2; echo "${DOCTOR_OUT}" >&2; exit 1; }

SMOKE_REACHED_END=1
echo "Connector start retry smoke test passed."
