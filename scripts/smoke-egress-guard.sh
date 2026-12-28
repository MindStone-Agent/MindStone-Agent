#!/usr/bin/env bash
# Outbound guard smoke: the stored secret ownership rule at the network, in process. Every client the gateway sends
# with (fetch and its own dispatchers, http/https request and get, http2, the global WebSocket and the ws library) is
# used against two recording servers on loopback, and each form a stored value travels in (as is, percent-encoded,
# form-encoded, JSON-escaped, base64, base64 of `value:`, base64url, Basic user:value) reaches the address it was
# entered for and nothing of it reaches another. A request the guard can't check is refused. Synthetic values only.
# The checks are scripts/smoke-egress-guard.mjs; scripts/smoke-egress-guard-mutation.sh shows each can fail.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-egress-guard.XXXXXX")"
cleanup() { chmod -R u+rwx "${TEMP_RUNTIME}" 2>/dev/null || true; rm -rf "${TEMP_RUNTIME}"; }
trap cleanup EXIT

echo "== Outbound guard smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
if [[ ! -f vendor/pi/packages/coding-agent/package.json ]]; then echo "build the Pi base first: npm run build:pi" >&2; exit 1; fi
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${TEMP_RUNTIME}/key.pem" -out "${TEMP_RUNTIME}/cert.pem" -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1

export PROJECT_ROOT MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_DATA_DIR="${TEMP_RUNTIME}/mindstone"
export EGRESS_KEY="${TEMP_RUNTIME}/key.pem" EGRESS_CERT="${TEMP_RUNTIME}/cert.pem"
export EGRESS_PORTS="{\"httpA\":$((SMOKE_PORT_BASE + 68)),\"httpB\":$((SMOKE_PORT_BASE + 69)),\"httpsA\":$((SMOKE_PORT_BASE + 70)),\"httpsB\":$((SMOKE_PORT_BASE + 71)),\"h2A\":$((SMOKE_PORT_BASE + 72)),\"h2B\":$((SMOKE_PORT_BASE + 73))}"
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy NO_PROXY no_proxy

# The checks are bounded in time: a request the guard leaves hanging is a failure, not a stalled run.
out="$(perl -e 'alarm shift; exec @ARGV' 180 node scripts/smoke-egress-guard.mjs 2>&1)" || true
printf '%s\n' "${out}"
if ! grep -q "^EGRESS_DONE count=[0-9]* failures=0$" <<<"${out}"; then
  echo "== Outbound guard smoke test: failing ==" >&2
  exit 1
fi
echo "== Outbound guard smoke test passed =="
