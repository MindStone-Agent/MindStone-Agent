#!/usr/bin/env bash
set -euo pipefail

# Setup-incomplete smoke, connectors (#561): a message to Telegram, Slack, Discord, Microsoft Teams, Synapse or email on an
# install with no model or routing set up is answered in the conversation, never with silence and never as a provider
# failure: the owner gets the Admin's line (where to finish setup), anyone else the User's line.
# One gateway with all six connectors on the placeholder route, each against its own local stub.
# MINDSTONE_SMOKE_NO_BUILD=1 skips the build (the mutation harness runs a build it mutated).
# Binds gateway port base+1 and stub ports base+2 to base+7.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-setup-incomplete-conn.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 1))"
STUB_PIDS=()

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  local pid
  for pid in ${STUB_PIDS[@]+"${STUB_PIDS[@]}"}; do
    kill "${pid}" >/dev/null 2>&1 || true
    wait "${pid}" >/dev/null 2>&1 || true
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"
# The local stubs may stand in for the services only with these flags in the gateway's own environment.
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
export MINDSTONE_TEAMS_ALLOW_STUB=1
export STUB_TELEGRAM_PORT="$((SMOKE_PORT_BASE + 2))"
export STUB_SLACK_PORT="$((SMOKE_PORT_BASE + 3))"
export STUB_DISCORD_PORT="$((SMOKE_PORT_BASE + 4))"
export STUB_TEAMS_PORT="$((SMOKE_PORT_BASE + 5))"
export STUB_SYNAPSE_PORT="$((SMOKE_PORT_BASE + 6))"
export STUB_GMAIL_PORT="$((SMOKE_PORT_BASE + 7))"
export EMAIL_SMOKE_REFRESH_TOKEN="stub-refresh-token"
export EMAIL_SMOKE_CLIENT_ID="stub-client-id"
export EMAIL_SMOKE_CLIENT_SECRET="stub-client-secret"
export TELEGRAM_SMOKE_TOKEN="stub-token"
export SLACK_SMOKE_BOT_TOKEN="xoxb-stub"
export SLACK_SMOKE_APP_TOKEN="xapp-stub"
export DISCORD_SMOKE_TOKEN="discord-stub-token"
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-smoke-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export TEAMS_STUB_URL="http://127.0.0.1:${STUB_TEAMS_PORT}"
export TEAMS_SERVICE_URL="${TEAMS_STUB_URL}/teams/"
export TEAMS_BOT_ID="28:${TEAMS_SMOKE_APP_ID}"
export TEAMS_OWNER_AAD="0f0f0f0f-1111-2222-3333-444444444444"
export TEAMS_USER_AAD="9e9e9e9e-5555-6666-7777-888888888888"
export TEAMS_STRANGER_AAD="77777777-8888-9999-aaaa-bbbbbbbbbbbb"
SYNAPSE_TOKEN="smoke-synapse-token-${RAND}"
export STUB_SYNAPSE_TOKEN="${SYNAPSE_TOKEN}"
export STUB_SYNAPSE_HANDLE="assistant"
export STUB_SYNAPSE_CHANNELS="general,owner-private"

cd "${PROJECT_ROOT}"
echo "== Setup-incomplete connectors smoke test =="
if [[ "${MINDSTONE_SMOKE_NO_BUILD:-0}" != 1 ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >/dev/null

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
export DATA_DIR="${RUNTIME_DATA}"
mkdir -p "${RUNTIME_DATA}/secrets"
printf '%s\n' "${SYNAPSE_TOKEN}" >"${RUNTIME_DATA}/secrets/synapse.token"
chmod 600 "${RUNTIME_DATA}/secrets/synapse.token"

for stub in telegram slack discord teams synapse gmail; do
  node "scripts/stub-${stub}-server.mjs" >"${TEMP_RUNTIME}/stub-${stub}.log" 2>&1 &
  STUB_PIDS+=("$!")
done
for pair in "${STUB_TELEGRAM_PORT}:_test/sent" "${STUB_SLACK_PORT}:_test/sent" "${STUB_DISCORD_PORT}:_test/sent" "${STUB_TEAMS_PORT}:_test/sent" "${STUB_SYNAPSE_PORT}:_test/posted" "${STUB_GMAIL_PORT}:_test/sent"; do
  up=""
  for _ in $(seq 1 40); do
    if curl -s "http://127.0.0.1:${pair%%:*}/${pair#*:}" >/dev/null 2>&1; then up=1; break; fi
    sleep 0.25
  done
  [[ -n "${up}" ]] || { echo "SMOKE FAILED: a stub never came up on ${pair%%:*}" >&2; exit 1; }
done

node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const env = process.env;
const configPath = `${env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
// No model or routing set up: the placeholder route.
config.routing = { ...(config.routing ?? {}), mode: "placeholder" };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.session = { mode: "per_surface" };
const stub = (port) => `http://127.0.0.1:${port}`;
config.channels = {
  telegram: { enabled: true, tokenEnv: "TELEGRAM_SMOKE_TOKEN", apiBaseUrl: stub(env.STUB_TELEGRAM_PORT), pollIntervalMs: 100, queueDrainMs: 250, allowedSenders: ["777", "888"], ownerSenders: ["777"] },
  slack: { enabled: true, tokenEnv: "SLACK_SMOKE_BOT_TOKEN", appTokenEnv: "SLACK_SMOKE_APP_TOKEN", apiBaseUrl: `${stub(env.STUB_SLACK_PORT)}/api`, queueDrainMs: 250, allowedSenders: ["U777", "U888"], ownerSenders: ["U777"] },
  discord: { enabled: true, tokenEnv: "DISCORD_SMOKE_TOKEN", apiBaseUrl: `${stub(env.STUB_DISCORD_PORT)}/api/v10`, queueDrainMs: 250, allowedGuilds: ["G1"], allowedSenders: ["U777", "U888"], ownerSenders: ["U777"] },
  teams: {
    enabled: true, appIdEnv: "TEAMS_SMOKE_APP_ID", tokenEnv: "TEAMS_SMOKE_APP_PASSWORD", tenantIdEnv: "TEAMS_SMOKE_TENANT_ID",
    tokenUrl: `${env.TEAMS_STUB_URL}/tenant/oauth2/v2.0/token`, openIdMetadataUrl: `${env.TEAMS_STUB_URL}/v1/.well-known/openidconfiguration`,
    allowedServiceUrls: [env.TEAMS_SERVICE_URL], allowedSenders: [env.TEAMS_OWNER_AAD, env.TEAMS_USER_AAD], ownerSenders: [env.TEAMS_OWNER_AAD], queueDrainMs: 250,
  },
  synapse: {
    enabled: true, baseUrl: stub(env.STUB_SYNAPSE_PORT), tokenFile: "secrets/synapse.token", handle: "assistant", channels: ["general", "owner-private"],
    mentionsOnly: false, allowedSenders: ["owner", "alice"], ownerSenders: ["owner"], ownerChannels: ["#Owner-Private"], mentionSenderInReply: false,
    pollMs: 100, queueDrainMs: 250, httpTimeoutMs: 2000, contextMessages: 0,
  },
  email: {
    enabled: true, tokenEnv: "EMAIL_SMOKE_REFRESH_TOKEN", clientIdEnv: "EMAIL_SMOKE_CLIENT_ID", clientSecretEnv: "EMAIL_SMOKE_CLIENT_SECRET",
    apiBaseUrl: stub(env.STUB_GMAIL_PORT), tokenUrl: `${stub(env.STUB_GMAIL_PORT)}/token`, query: "is:unread newer_than:7d", pollIntervalMs: 150, queueDrainMs: 250,
    allowedSenders: ["owner@example.com", "other@example.com"], ownerSenders: ["owner@example.com"], sendPolicy: "auto",
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
up=""
for _ in $(seq 1 60); do
  if curl -s "${GATEWAY_URL}/health" >/dev/null 2>&1; then up=1; break; fi
  sleep 0.5
done
[[ -n "${up}" ]] || { echo "SMOKE FAILED: the gateway never came up on ${GATEWAY_PORT}" >&2; cat "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
# Every connector is running before the first message goes in.
for connector in telegram slack discord teams synapse email; do
  ready=""
  for _ in $(seq 1 60); do
    if grep -q '"state": "running"' "${RUNTIME_DATA}/connectors/${connector}/status.json" 2>/dev/null; then ready=1; break; fi
    sleep 0.25
  done
  [[ -n "${ready}" ]] || { echo "SMOKE FAILED: connector ${connector} never reached running: $(cat "${RUNTIME_DATA}/connectors/${connector}/status.json" 2>/dev/null || echo '<missing>')" >&2; exit 1; }
done

failed=0
run_checks() { # run_checks <phase label> <expected count> <env...>
  local label="$1" expected="$2" out rc=0
  shift 2
  out="$(env "$@" node scripts/smoke-setup-incomplete-connectors-checks.mjs 2>&1)" || rc=$?
  printf '%s\n' "${out}"
  if ! grep -q "^CHECKS_DONE .* count=${expected} " <<<"${out}"; then
    echo "SMOKE FAILED: ${label}: the checks did not finish with ${expected} checks" >&2
    failed=1
  elif [[ "${rc}" != 0 ]]; then
    echo "SMOKE FAILED: ${label}" >&2
    failed=1
  fi
}
run_checks "connectors (email on the auto send policy)" 25 PHASE=connectors
# The gateway's log line for each connector's setup answer (#593): it names the connector, never the sender. Every such
# line must be exactly the template (C_LOG_EXACT): anything added to it, a sender, a session key or the message, fails.
for connector in telegram slack discord teams synapse email; do
  if ! grep -qF "[mindstone] setup_incomplete: a connector ${connector} turn was answered with the setup line" "${TEMP_RUNTIME}/gateway.log"; then
    echo "FAIL[C_LOG]: the gateway logged no setup_incomplete line for the ${connector} connector" >&2
    failed=1
  fi
done
# The connector path's own line before #593 named the platform message id; the setup_incomplete line replaced it (C_LOG_OLD).
if grep -qF "was answered with the setup-incomplete line" "${TEMP_RUNTIME}/gateway.log"; then
  echo "FAIL[C_LOG_OLD]: a connector setup answer was also logged the old way, with its message id: $(grep -F 'was answered with the setup-incomplete line' "${TEMP_RUNTIME}/gateway.log" | head -n 1 | cut -c1-200)" >&2
  failed=1
fi
# One line per answer (C_LOG_COUNT): each connector's lines equal its setup_incomplete events in the transcripts.
# A helper that fails, or finds nothing, fails the check: it never skips it.
if ! log_counts="$(node scripts/smoke-setup-incomplete-log-counts.mjs "${TEMP_RUNTIME}" "${TEMP_RUNTIME}/gateway.log")"; then
  echo "FAIL[C_LOG_COUNT]: the log-count helper failed, so the line counts were not checked" >&2
  failed=1
  log_counts=""
elif [[ -z "${log_counts}" ]]; then
  echo "FAIL[C_LOG_COUNT]: the log-count helper found no setup_incomplete events and no lines" >&2
  failed=1
fi
while IFS=$'\t' read -r surface events lines; do
  [[ -n "${surface}" ]] || continue
  if [[ "${events}" != "${lines}" ]]; then
    echo "FAIL[C_LOG_COUNT]: ${surface} has ${events} setup_incomplete event(s) but ${lines} log line(s); each answer is one line" >&2
    failed=1
  fi
done <<<"${log_counts}"
odd="$(grep -F '[mindstone] setup_incomplete: a ' "${TEMP_RUNTIME}/gateway.log" | grep -vE '^\[mindstone\] setup_incomplete: a connector (telegram|slack|discord|teams|synapse|email) turn was answered with the setup line, not a model reply: no model or routing is set up\. Fix: Open MindStone settings in the Console and choose Set up MindStone\.$' | head -n 1 || true)"
if [[ -n "${odd}" ]]; then
  echo "FAIL[C_LOG_EXACT]: a setup_incomplete log line is not exactly the template (it may name a sender, a session or the message): ${odd:0:200}" >&2
  failed=1
fi

# Email again, on the DEFAULT send policy (approval_required): the setup line is a draft in Approvals, not a send. A verified owner
# (the stub passes an Authentication-Results header) gets the Admin line, another admitted sender the User line, a stranger nothing.
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
unset gateway_pid
node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
const email = config.channels.email;
delete email.sendPolicy;
email.allowedSenders = ["owner2@example.com", "other2@example.com"];
email.ownerSenders = ["owner2@example.com"];
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
rm -f "${RUNTIME_DATA}/connectors/email/status.json"
./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway2.log" 2>&1 &
gateway_pid=$!
ready=""
for _ in $(seq 1 120); do
  if grep -q '"state": "running"' "${RUNTIME_DATA}/connectors/email/status.json" 2>/dev/null; then ready=1; break; fi
  sleep 0.25
done
[[ -n "${ready}" ]] || { echo "SMOKE FAILED: email never reached running on the default policy" >&2; exit 1; }
run_checks "email on the default (approval) policy" 4 PHASE=email-approval

if [[ "${failed}" != 0 ]]; then
  echo "SETUP-INCOMPLETE CONNECTORS SMOKE FAILED" >&2
  exit 1
fi
echo "Setup-incomplete connectors smoke test passed. SETUP_INCOMPLETE_CONNECTORS_SMOKE_DONE"
