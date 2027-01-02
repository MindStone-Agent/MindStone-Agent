#!/usr/bin/env bash
# Agent sandbox compose smoke (#396, S5a): the per-agent stack overlay, deploy/docker/compose.agent-sandboxes.yml, as
# `docker compose config --format json` resolves it with compose.yml (and with compose.override.yml and the project
# overlays), against plan v2.2's G1, G4, G7 to G9, G12, G13 and 2.23's S5a points; text checks of the images' volume
# roots and of the gateway entrypoint's manager token. Needs the Docker Compose v2 CLI and node; no engine, no network,
# no build, no ports. The checks are scripts/smoke-agent-sandbox-compose.mjs; scripts/smoke-agent-sandbox-compose-mutation.sh
# shows each rule can fail. Exit 0: every row passed; 1: a row failed, or no Docker Compose v2 here (G11's and G9K's
# ruled rows need it); 2: skipped, with no Docker Compose v2 and SMOKE_ALLOW_NO_COMPOSE=1.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
echo "== Agent sandbox compose smoke test =="
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  if [[ -n "${SMOKE_ALLOW_NO_COMPOSE:-}" ]]; then
    echo "SKIP: Docker Compose v2 (docker compose) is not installed here; nothing was checked (SMOKE_ALLOW_NO_COMPOSE=1). It needs only the CLI, not an engine." >&2
    exit 2
  fi
  echo "Agent sandbox compose smoke test failed: no real docker compose: G11's and G9K's ruled rows can't run. It needs only the CLI, not an engine; SMOKE_ALLOW_NO_COMPOSE=1 skips instead."
  exit 1
fi
if ! command -v node >/dev/null 2>&1; then
  echo "Agent sandbox compose smoke test failed: node is needed."
  exit 1
fi
rc=0
out="$(node scripts/smoke-agent-sandbox-compose.mjs 2>&1)" || rc=$?
printf '%s\n' "${out}"
if [[ ${rc} -ne 0 ]]; then
  echo "Agent sandbox compose smoke test failed (exit ${rc})."
  exit 1
fi
# The pass line is printed only when every row passed; an exit code of 0 without it is a failure too.
if ! grep -qF "PASS: the per-agent stack overlay keeps the guard's socket to the guard and the manager, the Docker socket to the guard, and the images and the entrypoint make what it mounts (#396 S5a)" <<<"${out}"; then
  echo "Agent sandbox compose smoke test failed: no pass line."
  exit 1
fi
if grep -q '^FAIL' <<<"${out}"; then
  echo "Agent sandbox compose smoke test failed: a FAIL row with a pass line."
  exit 1
fi
echo "Agent sandbox compose smoke test passed."
