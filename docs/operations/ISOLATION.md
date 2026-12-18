# MindStone-Agent Isolation Model

**Project:** MindStone-Agent  
**Date:** 2026-06-16  
**Status:** Initial operational rule

## Goal

MindStone-Agent must not share runtime state with your normal Pi install, any other Pi-based agent, or any other account-level Pi state.

Do not run bare `pi` for this project. Use the project wrapper:

```bash
./scripts/pi-agent
```

## Native isolation paths

The wrapper exports:

```bash
PI_CODING_AGENT_DIR="$PROJECT_ROOT/.runtime/pi-agent"
PI_CODING_AGENT_SESSION_DIR="$PROJECT_ROOT/.runtime/pi-sessions"
PI_PACKAGE_DIR="$PROJECT_ROOT/vendor/pi/packages/coding-agent"
MINDSTONE_AGENT_GATEWAY_HOST="127.0.0.1"
MINDSTONE_AGENT_GATEWAY_PORT="19789"
```

Port `19789` is intentionally separate from common existing MindStone/Pi gateway defaults such as `18789`.

This means MindStone-Agent does **not** use:

```text
~/.pi/agent/settings.json
~/.pi/agent/auth.json
~/.pi/agent/models.json
~/.pi/agent/extensions/
~/.pi/agent/npm/
~/.pi/agent/git/
~/.pi/agent/sessions/
```

Instead it uses:

```text
.runtime/
  pi-agent/
    settings.json
    auth.json
    models.json
    extensions/
    npm/
    git/
    trust.json
  pi-sessions/
  mindstone/
    tokens/
    vectors/
    transcripts/
```

## Environment credentials

Filesystem isolation does not automatically isolate inherited environment variables. To reduce accidental credential sharing, `scripts/env.sh` unsets common provider credential variables unless this is explicitly set:

```bash
export MSA_ALLOW_HOST_PROVIDER_ENV=1
```

Preferred project-local credentials file:

```text
.runtime/env.local
```

Example:

```bash
export OPENAI_API_KEY="..."
export ANTHROPIC_API_KEY="..."
```

`.runtime/` is gitignored.

### How env.local is read

Two loaders read `env.local`, and they don't follow the same rules (#641). Write every line so both read it the same way.

**Start every line with `export`.** A correct line:

```bash
export MINDSTONE_LOCAL_OLLAMA_API_KEY="..."
```

A line without `export` (`MINDSTONE_LOCAL_OLLAMA_API_KEY="..."`) never reaches a gateway started through `scripts/env.sh`: `npm run mindstone -- gateway start`, `scripts/start-gateway.sh`, `scripts/dev-gateway.sh` and the Docker entrypoint. `scripts/env.sh` sources the file with bash, and bash passes on only exported variables. The same line does reach a gateway started by the bare `mindstone` command (`mindstone gateway start`, `mindstone gateway run`) or by the launchd service `mindstone gateway install` sets up: both run `packages/mindstone-cli/bin/mindstone.js`, which loads every assignment. So a key can work under one start and be missing under another. `mindstone doctor` names each assignment in `env.local` without `export` (`runtime.envLocal`, a warning), by name only, and passes when every assignment is exported. With no `env.local` it shows no line.

**Which value wins.** Under the launchd service and the bare `mindstone` command, a value the gateway's environment already has wins over `env.local`: the five variables the launchd service sets itself (`MINDSTONE_AGENT_ROOT`, `MINDSTONE_AGENT_RUNTIME_DIR`, `MINDSTONE_AGENT_SUPERVISOR`, `PI_SKIP_VERSION_CHECK`, `PI_OFFLINE`), and anything set in the terminal that ran `mindstone`. A name set twice in `env.local` keeps its first value there. Through `scripts/env.sh`, `env.local` is sourced last, so its value wins, and a name set twice keeps its last value.

**Write plain values.** The bare `mindstone` command reads each value as written: it trims spaces at the ends and removes one pair of quotes around the whole value, and nothing else, so `$HOME` stays the text `$HOME`, and a `# comment` after a value becomes part of it. Bash expands `$HOME` and drops the comment. A value in double quotes, with no `$`, backtick, backslash or `"` inside and nothing after the closing quote, reads the same under both.

## Provider key sources (`MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES`)

By default the gateway refuses certain provider `apiKey` and header values in `models.json` (provider, model and `modelOverrides` headers) and certain stored keys in `auth.json` as key sources. Keys the gateway stores itself, and references such as `$OPENAI_API_KEY`, work as before.

A provider with a refused value is not usable: a turn or a provider Test on it fails with an error naming the provider and the field ("... isn't allowed as a key source"), never the value. It is also left out of the available models, except in three cases that stay listed and fail their turns: a provider signed in with OAuth, a provider whose only refused values are model or `modelOverrides` headers, and a built-in provider refused for its stored key while the gateway's environment has a key for it.

The doctor lists refused providers: the Console's doctor fails a line for each refused value, and `mindstone doctor` does too for the values it can check from the terminal. Change or remove the value on the gateway host, or set the flag below.

To allow these values, the host operator starts the gateway with:

```bash
export MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1   # exactly 1
```

in the gateway's environment (`.runtime/env.local` for a native gateway, as an `export` line: see [How env.local is read](#how-envlocal-is-read); the gateway service's environment in Docker). It is host-only: the gateway reads it once when it starts, and no admin API route or config section can set it. **Set it only if you control `models.json` and `auth.json` on the gateway host and trust every value in them: with it on, the gateway uses those values without these checks.** While it is on, the doctor shows a warning, "Provider key sources the gateway would otherwise refuse are allowed (MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1)". `mindstone doctor` reports the flag as set in its own environment, the terminal it runs in; the Console's doctor reports the gateway's own.

A local provider's key (`ollama`, `lmstudio`, `local-openai`) has its own rule, which the flag doesn't change: it comes only from a stored key or the provider's own `MINDSTONE_LOCAL_<ID>_API_KEY`, and Ollama Cloud's only from a stored key, `OLLAMA_API_KEY` or `MINDSTONE_OLLAMA_CLOUD_API_KEY` ([LOCAL_MODELS.md](LOCAL_MODELS.md#local-provider-keys)). Pi tells the policy which provider each value belongs to.

The gateway needs a Pi base built with this release (`npm run build:pi`; Docker images build it). With an older build it starts, logs why at start, and every model call fails with that reason until the Pi base is rebuilt.

## Docker isolation

Docker must use MindStone-Agent-specific named volumes. Do not mount host `~/.pi/agent`.

Recommended volumes:

```text
mindstone-agent-pi-agent-state:/home/node/.pi/agent
mindstone-agent-pi-session-state:/home/node/.pi-sessions
mindstone-agent-runtime-state:/home/node/.mindstone-agent
```

The MindStone-Agent data volume is mounted under the `node` user's home directory so the non-root container process can create runtime, token, vector, and transcript directories without host/global state. The image pre-creates and chowns all three mountpoints before switching to the non-root `node` user.

Mounting host `~/.pi/agent` into a container would expose host auth, settings, sessions, and extensions to the container. Do not do that.

Verified Docker smoke checks:

```bash
docker compose build
docker compose run --rm mindstone-agent-pi --version
docker compose run --rm --entrypoint bash mindstone-agent-pi -lc './scripts/start-gateway.sh >/tmp/gateway.log 2>&1 & pid=$!; sleep 1; node -e "const r=await fetch(\"http://127.0.0.1:19789/health\"); if(!r.ok) process.exit(1); console.log(await r.text())"; kill $pid'
```

The Pi adapter package can be registered and discovered inside Docker with:

```bash
docker compose run --rm mindstone-agent-pi install ./packages/mindstone-pi-adapter
docker compose run --rm --entrypoint bash mindstone-agent-pi -lc 'printf "%s\n" "{\"id\":\"1\",\"type\":\"get_commands\"}" | ./scripts/pi-agent --mode rpc --no-session --no-context-files'
```

## Package isolation

Do not use global `pi install` for MindStone-Agent packages.

Use project-local package settings under `.runtime/pi-agent` or project `.pi/` only when intentionally testing project-package behavior. MindStone's own turns ignore a project `.pi/` folder: the gateway always, and the terminal chat unless `routing.pi.trustProjectResources` is `true` (#49). The standalone `./scripts/pi-agent` is Pi's own CLI and follows Pi's rules. The normal development path uses the vendored Pi base in:

```text
vendor/pi
```

## Update isolation

Upstream Pi updates are performed with git subtree:

```bash
git subtree pull --prefix vendor/pi https://github.com/earendil-works/pi main --squash
```

This updates source under `vendor/pi`; it does not mutate the global Pi installation.

## Operational rule

If a command would touch `~/.pi/agent`, `~/.synapse`, global npm, global pnpm, global gh auth, or any shared credential store, stop and get explicit approval before running it.
