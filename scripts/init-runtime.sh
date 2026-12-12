#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/env.sh"

AGENT_DIR="${MINDSTONE_AGENT_DATA_DIR}/agents/default"
CONFIG_PATH="${MINDSTONE_AGENT_CONFIG:-${MINDSTONE_AGENT_DATA_DIR}/config.json}"

# --if-no-config (used by install-native.sh, so by install.sh): initialize only a
# runtime that has no config.json yet. An existing runtime, onboarded or not, is
# left exactly as it is: re-running the installer is also the update path (#108).
# A symlink counts as existing even when it dangles: its target is never written.
config_exists() { [[ -e "${CONFIG_PATH}" || -L "${CONFIG_PATH}" ]]; }
if [[ "${1:-}" == "--if-no-config" ]]; then
  if config_exists; then
    echo "Runtime config already exists; left unchanged: ${CONFIG_PATH}"
    exit 0
  fi
elif [[ $# -gt 0 ]]; then
  echo "Usage: init-runtime.sh [--if-no-config]" >&2
  exit 2
fi

mkdir -p "${AGENT_DIR}" "$(dirname "${CONFIG_PATH}")" "${MINDSTONE_AGENT_MEMORY_DIR}" "${MINDSTONE_AGENT_JOURNAL_DIR}" "$(dirname "${MINDSTONE_AGENT_LOG_PATH}")" "$(dirname "${MINDSTONE_AGENT_MEMORY_INDEX_PATH}")"

# Pi 0.87 warms the provider cache with extra paid requests unless told not
# to (#129). Seed MindStone's isolated Pi agent dir with it off, only when the
# owner hasn't chosen: a settings.json that already names a mode is left alone.
mkdir -p "${PI_CODING_AGENT_DIR}"
PI_SETTINGS="${PI_CODING_AGENT_DIR}/settings.json" node -e '
const fs = require("fs");
const path = process.env.PI_SETTINGS;
let settings = {};
if (fs.existsSync(path)) {
  // Like Pi: a BOM is stripped, and a file that does not parse (or is not an
  // object) is left alone rather than replaced (#130 review).
  // An empty file is {} (Pi reads it that way).
  try { const raw = fs.readFileSync(path, "utf8").replace(/^\uFEFF/, ""); settings = raw.trim() === "" ? {} : JSON.parse(raw); } catch { process.exit(0); }
  if (!settings || typeof settings !== "object" || Array.isArray(settings)) process.exit(0);
}
if (!["off", "streaming", "idle"].includes(settings.cacheWarming)) {
  settings.cacheWarming = "off";
  fs.writeFileSync(path, JSON.stringify(settings, null, 2) + "\n");
}
'

if [[ ! -f "${AGENT_DIR}/IDENTITY.md" ]]; then
  cat >"${AGENT_DIR}/IDENTITY.md" <<'EOF'
# Default MindStone Agent

This is a placeholder identity for a newly initialized MindStone-Agent runtime.
Replace it during onboarding with the agent's real identity.
EOF
fi

if [[ ! -f "${AGENT_DIR}/USER.md" ]]; then
  cat >"${AGENT_DIR}/USER.md" <<'EOF'
# User Context

This is placeholder user context for a newly initialized MindStone-Agent runtime.
Replace it during onboarding with approved user/project context.
EOF
fi

if [[ ! -f "${MINDSTONE_AGENT_LOG_PATH}" ]]; then
  cat >"${MINDSTONE_AGENT_LOG_PATH}" <<'EOF'
# MindStone LOG

Append checkpoint/session ledger entries here. This is the operational continuity log, not the full memory store.
EOF
fi

if [[ ! -f "${MINDSTONE_AGENT_MEMORY_INDEX_PATH}" ]]; then
  cat >"${MINDSTONE_AGENT_MEMORY_INDEX_PATH}" <<'EOF'
---
name: MEMORY
description: Index of structured MindStone memory files.
type: index
tags: [memory, index]
projects: []
hits: 0
prevented: 0
last_applied: null
created: 2026-06-17
half_life_days: 30
critical: false
evergreen: true
---

# Memory Index

Structured durable memory files live beside this index. Use journals for narrative/experiential continuity and structured memory files for durable facts, decisions, preferences, cases, detections, and references.

## Memory Files

Add entries as memory files are created.
EOF
fi

if [[ ! -f "${MINDSTONE_AGENT_JOURNAL_DIR}/README.md" ]]; then
  cat >"${MINDSTONE_AGENT_JOURNAL_DIR}/README.md" <<'EOF'
# Journals

Narrative/dream-cycle journals live here. They preserve experiential texture and should be vectorized, but they are not the same as structured durable memory files.
EOF
fi

# Written to a temporary file in the same directory, then hard-linked into place:
# link(2) fails if anything (a file, a symlink, a dangling symlink) already holds
# the name, so a config created meanwhile is never overwritten. noclobber makes
# the temporary file with the usual umask mode, as the onboarding wizard does.
write_config_if_missing() {
  local tmp="${CONFIG_PATH}.init.$$"
  config_exists && return 0
  rm -f "${tmp}"
  # The temp file never outlives this call, even if writing it fails or the run is interrupted.
  trap 'rm -f "${tmp}"' EXIT INT TERM HUP
  if ! (set -o noclobber; cat >"${tmp}"); then
    rm -f "${tmp}"
    echo "Could not write ${tmp}" >&2
    return 1
  fi
  # Flushed to disk before it takes the name (best effort: the link below already makes the file appear whole).
  node -e 'const fs = require("node:fs"); const fd = fs.openSync(process.argv[1], "r+"); fs.fsyncSync(fd); fs.closeSync(fd);' "${tmp}" 2>/dev/null || true
  if ! ln "${tmp}" "${CONFIG_PATH}" 2>/dev/null; then
    if ! config_exists; then
      # No hard links on this filesystem: fall back to a rename that refuses to overwrite,
      # so the whole file appears at once and a failed copy can't leave an empty config.
      mv -n "${tmp}" "${CONFIG_PATH}" 2>/dev/null || true
    fi
  fi
  rm -f "${tmp}"
  trap - EXIT INT TERM HUP
  config_exists || { echo "Could not create ${CONFIG_PATH}" >&2; return 1; }
}

if ! config_exists; then
  write_config_if_missing <<'EOF'
{
  "workspace": {
    "root": "."
  },
  "gateway": {
    "host": "127.0.0.1",
    "port": 19789,
    "auth": {
      "mode": "none"
    },
    "http": {
      "chatCompletions": {
        "enabled": false
      },
      "responses": {
        "enabled": false
      }
    }
  },
  "agents": {
    "default": {
      "id": "default",
      "identityPath": "agents/default/IDENTITY.md",
      "userPath": "agents/default/USER.md",
      "defaultModel": "mindstone/default",
      "contextWindowTokens": 128000
    }
  },
  "memory": {
    "autoRecall": true,
    "vectorStore": "sqlite-vec",
    "files": {
      "enabled": true,
      "memoryDir": "memory",
      "journalsDir": "journals",
      "logPath": "LOG.md",
      "indexPath": "memory/MEMORY.md",
      "includeMemoryFiles": true,
      "includeJournals": true,
      "includeLog": true
    }
  },
  "session": {
    "mode": "single",
    "defaultSessionKey": "agent:default:main"
  },
  "routing": {
    "mode": "placeholder",
    "defaultAgentId": "default"
  },
  "contextManagement": {
    "mode": "sliding_window",
    "ceilingPercent": 92,
    "floorPercent": 70,
    "minRecentMessages": 24,
    "preserveTranscript": true
  }
}
EOF
fi

cat <<MSG
Initialized MindStone-Agent runtime if missing.

Config:       ${CONFIG_PATH}
Identity:     ${AGENT_DIR}/IDENTITY.md
User:         ${AGENT_DIR}/USER.md
LOG:          ${MINDSTONE_AGENT_LOG_PATH}
Memory index: ${MINDSTONE_AGENT_MEMORY_INDEX_PATH}
Journals:     ${MINDSTONE_AGENT_JOURNAL_DIR}
MSG
