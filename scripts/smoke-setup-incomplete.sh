#!/usr/bin/env bash
set -euo pipefail

# Setup-incomplete smoke (#561): an install with no model or routing set up answers every chat entry point
# with a readable setup line, never a model provider failure.
#   - chat completions, Responses, RPC chat.send, REST /chat/send and REST agent runs, for a direct caller
#     (503 setup_incomplete) and, on chat completions, the Console's chat (200, the line as the assistant's reply,
#     streamed or not; an Admin's text names where setup is, a User's never does)
#   - the doctor fails "No model configured", with the fix
#   - the detection and texts, read from the built core, and the detection against the gateway's own resolveProvider
#   - the control: a configured install (mock routing) is never told setup isn't finished
# MINDSTONE_SMOKE_SHOW_ONLY=1 prints what each entry point answers and checks nothing: for a run on a base without the fix.
# MINDSTONE_SMOKE_NO_BUILD=1 skips the build (the mutation harness runs a build it mutated).
# Binds gateway port base+1.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-setup-incomplete.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 1))"
SHOW_ONLY="${MINDSTONE_SMOKE_SHOW_ONLY:-0}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"
export ROOT="${PROJECT_ROOT}"
export DATA_DIR="${TEMP_RUNTIME}/mindstone"
export GATEWAY_SRC="${PROJECT_ROOT}/packages/mindstone-gateway/src/index.ts"
LOG="${TEMP_RUNTIME}/smoke.log"
: >"${LOG}"
failed=0

cd "${PROJECT_ROOT}"
echo "== Setup-incomplete smoke test =="
if [[ "${MINDSTONE_SMOKE_NO_BUILD:-0}" != 1 ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >/dev/null

# expect_run <label> <expected count> <env...>: runs the checks, echoes them, and fails on a failed check, a missing last line or a wrong count.
expect_run() {
  local label="$1" expected="$2" out rc=0
  shift 2
  out="$(env "$@" node scripts/smoke-setup-incomplete-checks.mjs 2>&1)" || rc=$?
  printf '%s\n' "${out}" | tee -a "${LOG}"
  if [[ "${SHOW_ONLY}" == 1 ]]; then return 0; fi
  if ! grep -q "^CHECKS_DONE .* count=${expected} " <<<"${out}"; then
    echo "SMOKE FAILED: ${label}: the checks did not finish with ${expected} checks" >&2
    failed=1
  elif [[ "${rc}" != 0 ]]; then
    echo "SMOKE FAILED: ${label}" >&2
    failed=1
  fi
}

write_config() { # write_config <placeholder|unset|bogus|mock>
  MODE="$1" node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.gateway.http = { ...(config.gateway.http ?? {}), chatCompletions: { enabled: true }, responses: { enabled: true } };
config.session = { mode: "single" };
config.routing = { ...(config.routing ?? {}) };
if (process.env.MODE === "bogus") {
  config.routing.mode = "bogus";
} else if (process.env.MODE === "mock") {
  Object.assign(config.routing, { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } });
} else if (process.env.MODE === "unset") {
  delete config.routing.mode;
} else {
  config.routing.mode = "placeholder";
}
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
}

start_gateway() {
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  local up=""
  for _ in $(seq 1 60); do
    if curl -s "${GATEWAY_URL}/health" >/dev/null 2>&1; then up=1; break; fi
    sleep 0.5
  done
  [[ -n "${up}" ]] || { echo "SMOKE FAILED: the gateway never came up on ${GATEWAY_PORT}" >&2; cat "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
}
stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}

run_doctor() { # run_doctor <unconfigured|configured> <expected count>
  local rc=0
  ./scripts/mindstone doctor >"${TEMP_RUNTIME}/doctor.out" 2>&1 || rc=$?
  if [[ "${SHOW_ONLY}" == 1 ]]; then
    echo "OBSERVED doctor: exit ${rc}: $(grep -E 'routing\.mode' "${TEMP_RUNTIME}/doctor.out" | head -n 2 | tr '\n' ' ')" | tee -a "${LOG}"
    return 0
  fi
  expect_run "doctor ${1}" "$2" PHASE=doctor MODE="$1" DOCTOR_OUT="${TEMP_RUNTIME}/doctor.out" DOCTOR_RC="${rc}"
}

# expect_log_lines <label> <present|absent>: the gateway's log line for a chat answered with the setup line (#593),
# one per surface the checks drive, or none on a configured install. Every such line must be exactly the template
# (L_LOG_EXACT): anything added to it, a user, a session key or the message, fails.
LOGGED_SURFACES=(openai-chat-completions openai-responses gateway-rpc gateway-rest gateway-app-engine)
SETUP_LOG_PREFIX='[mindstone] setup_incomplete: a '
SETUP_LOG_EXACT='^\[mindstone\] setup_incomplete: a (openai-chat-completions|openai-responses|gateway-rpc|gateway-rest|gateway-app-engine) turn was answered with the setup line, not a model reply: no model or routing is set up\. Fix: Open MindStone settings in the Console and choose Set up MindStone\.$'
expect_log_lines() {
  local label="$1" want="$2" surface found odd
  for surface in "${LOGGED_SURFACES[@]}"; do
    found="$(grep -cF "${SETUP_LOG_PREFIX}${surface} turn was answered with the setup line" "${TEMP_RUNTIME}/gateway.log" || true)"
    if [[ "${SHOW_ONLY}" == 1 ]]; then
      echo "OBSERVED log ${label}: ${surface}: ${found} line(s)" | tee -a "${LOG}"
    elif [[ "${want}" == present && "${found}" -lt 1 ]]; then
      echo "FAIL[L_LOG]: ${label}: the gateway logged no setup_incomplete line for ${surface}" >&2
      failed=1
    elif [[ "${want}" == absent && "${found}" -ne 0 ]]; then
      echo "FAIL[L_LOG_ABSENT]: ${label}: a configured install logged a setup_incomplete line for ${surface}" >&2
      failed=1
    fi
  done
  # One line per answer (L_LOG_COUNT): each surface's lines equal its setup_incomplete events in the transcripts.
  # A helper that fails, or finds nothing where answers were logged, fails the check: it never skips it.
  local counts surf events lines
  if ! counts="$(node scripts/smoke-setup-incomplete-log-counts.mjs "${TEMP_RUNTIME}" "${TEMP_RUNTIME}/gateway.log")"; then
    echo "FAIL[L_LOG_COUNT]: ${label}: the log-count helper failed, so the line counts were not checked" >&2
    failed=1
    counts=""
  elif [[ "${want}" == present && -z "${counts}" ]]; then
    echo "FAIL[L_LOG_COUNT]: ${label}: the log-count helper found no setup_incomplete events and no lines" >&2
    failed=1
  fi
  while IFS=$'\t' read -r surf events lines; do
    [[ -n "${surf}" ]] || continue
    if [[ "${SHOW_ONLY}" == 1 ]]; then
      echo "OBSERVED log count ${label}: ${surf}: ${events} event(s), ${lines} line(s)" | tee -a "${LOG}"
    elif [[ "${events}" != "${lines}" ]]; then
      echo "FAIL[L_LOG_COUNT]: ${label}: ${surf} has ${events} setup_incomplete event(s) but ${lines} log line(s); each answer is one line" >&2
      failed=1
    fi
  done <<<"${counts}"
  odd="$(grep -F "${SETUP_LOG_PREFIX}" "${TEMP_RUNTIME}/gateway.log" | grep -vE "${SETUP_LOG_EXACT}" | head -n 1 || true)"
  if [[ "${SHOW_ONLY}" != 1 && -n "${odd}" ]]; then
    echo "FAIL[L_LOG_EXACT]: ${label}: a setup_incomplete log line is not exactly the template (it may name a user, a session or the message): ${odd:0:200}" >&2
    failed=1
  fi
}

if [[ "${SHOW_ONLY}" != 1 ]]; then
  expect_run "detection, texts, status and memory" 15 PHASE=unit
fi

for mode in placeholder unset; do
  echo "-- routing.mode ${mode} (no model or routing set up)"
  write_config "${mode}"
  start_gateway
  expect_run "unconfigured (${mode})" 22 PHASE=unconfigured
  stop_gateway
  expect_log_lines "unconfigured (${mode})" present
  run_doctor unconfigured 3
  # The state each phase starts from: a fresh runtime, so one phase's transcript is not the next's.
  rm -rf "${TEMP_RUNTIME}/mindstone/sessions" "${TEMP_RUNTIME}/mindstone/transcripts" 2>/dev/null || true
  if [[ "${SHOW_ONLY}" == 1 ]]; then break; fi
done

if [[ "${SHOW_ONLY}" != 1 ]]; then
  echo "-- routing.mode bogus (a hand-edited value that is not a routing mode: the doctor only)"
  write_config bogus
  run_doctor bogus 2
fi

if [[ "${SHOW_ONLY}" != 1 ]]; then
  echo "-- routing.mode mock (a configured install: the control)"
  write_config mock
  start_gateway
  expect_run "configured (mock)" 8 PHASE=configured
  stop_gateway
  expect_log_lines "configured (mock)" absent
  run_doctor configured 1
fi

if [[ "${SHOW_ONLY}" == 1 ]]; then
  echo "Setup-incomplete smoke: observed only."
  exit 0
fi
if [[ "${failed}" != 0 ]]; then
  echo "SETUP-INCOMPLETE SMOKE FAILED" >&2
  exit 1
fi
echo "Setup-incomplete smoke test passed. SETUP_INCOMPLETE_SMOKE_DONE"
