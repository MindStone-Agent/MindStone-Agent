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

A turn on a provider whose key the gateway's process can't read sends nothing to the provider, and the gateway
log has a line for it. What the owner is told depends on where the key is read from:

- A key in `models.json` or `auth.json` that reads `$NAME`, where the gateway's process lacks `NAME` or has only
  whitespace in it (a variable `scripts/env.sh` removed, or one set in a container's environment but not passed
  to the gateway process), gets the provider and the variable named.
- A built-in provider that reads its key straight from the environment (`anthropic` from `ANTHROPIC_API_KEY`,
  `openai` from `OPENAI_API_KEY`) is told only that it has no credentials the gateway can use.

Either way, set the variable in `.runtime/env.local` (each line starting with `export`, as described below), or for a hosted provider key use
`MSA_ALLOW_HOST_PROVIDER_ENV=1`, then restart the gateway.

### How env.local is read

Two loaders read `env.local`, and they don't follow the same rules (#641). Write every line so both read it the same way.

**Start every line with `export`.** A correct line:

```bash
export MINDSTONE_LOCAL_OLLAMA_API_KEY="..."
```

A gateway is started one of two ways:

- **Through `scripts/env.sh`:** `npm run mindstone -- gateway start`, `scripts/start-gateway.sh`, `scripts/dev-gateway.sh` and the Docker entrypoint. `scripts/env.sh` sources `env.local` with bash. Bash passes on a line without `export` (`MINDSTONE_LOCAL_OLLAMA_API_KEY="..."`) only if that name is already exported: a name in the environment that started it (in Docker, `gateway.env`), or one `scripts/env.sh` exports itself before it reads `env.local` (`MINDSTONE_AGENT_ROOT` and the defaults it sets, lines 8 to 30). Any other name stays a shell variable, and the gateway never sees it.
  - **Hosted provider keys never get through without `export`.** Before it reads `env.local`, `scripts/env.sh` unsets these 23 variables (lines 45 to 69), unless `MSA_ALLOW_HOST_PROVIDER_ENV=1` is set in the environment that runs it: `ANTHROPIC_API_KEY`, `ANTHROPIC_OAUTH_TOKEN`, `ANTHROPIC_AUTH_TOKEN`, `HF_TOKEN`, `OPENAI_API_KEY`, `AZURE_OPENAI_API_KEY`, `AZURE_OPENAI_BASE_URL`, `GEMINI_API_KEY`, `GOOGLE_API_KEY`, `OPENROUTER_API_KEY`, `GROQ_API_KEY`, `XAI_API_KEY`, `TOGETHER_API_KEY`, `FIREWORKS_API_KEY`, `MISTRAL_API_KEY`, `CEREBRAS_API_KEY`, `DEEPSEEK_API_KEY`, `NVIDIA_API_KEY`, `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_BEARER_TOKEN_BEDROCK` and `AWS_SESSION_TOKEN`. Unsetting a variable drops its export flag, so one of these set in `env.local` without `export` never reaches a gateway started through `scripts/env.sh`, even when the terminal that started it exports the same key. These are the keys most often put in `env.local`: always write them with `export`.
- **Through `packages/mindstone-cli/bin/mindstone.js`:** the bare `mindstone` command (`mindstone gateway start`, `mindstone gateway run`) and the launchd service `mindstone gateway install` sets up. It loads every assignment, with or without `export`.

So a key without `export` can work under one start and be missing under another.

**What `mindstone doctor` reports.** The doctor never prints text from `env.local`: no name, no value, no part of a line. It reports line numbers only. The same lines appear in the terminal, in the JSON report and through the gateway's `GET /admin/doctor`. `scripts/env.sh` doesn't print text from the file either (below, #686).

- `runtime.envLocal`: a warning for each line that looks like an assignment without `export` ("env.local line 3 looks like an assignment without export; add export at the start of that line"), or a pass when every assignment it read starts with `export`. With no `env.local` there is no line.
- `runtime.envLocal.unchecked`: the doctor reads only blank lines, comments, `export NAME`, and `NAME=value` or `export NAME=value` with a plain or quoted value. A quoted value may span lines (a PEM key, for example), and its lines are part of the value. It stops at the first line with anything else: a here-document, `$(...)`, a backtick, `${...}` with more than a name, `$'...'`, a backslash at the end of a line, an array, `set -a`, two commands on one line, or a line that starts with `declare`, `typeset` or `local`. There it warns "env.local line N onward not checked: the doctor doesn't read the shell syntax there. Lines before it may also need export; check every assignment in the file by hand." and shows no pass. It then reports no line as unexported, since a later line could export it, so check the lines before the stop too. When the line it stops at starts with `declare`, `typeset` or `local`, the warning gives that reason instead: "env.local line N uses declare, typeset or local, which the launchd service and the bare mindstone command skip; write it as export NAME=value. Lines before it may also need export, and lines after it are not checked." (`declare -x NAME=value` exports the name under bash, but the launchd service and the bare `mindstone` command skip that line, so the doctor never passes it.)
- The doctor doesn't report a line that assigns, without `export`, one of the names `scripts/env.sh` exports itself before it reads `env.local` (`MINDSTONE_AGENT_ROOT` and the defaults it sets, lines 8 to 30): bash keeps their export flag.
- `runtime.envLocal.multiline`: a value that spans lines. Only `scripts/env.sh` reads it whole; the launchd service and the bare `mindstone` command read only its first line (below).
- `runtime.envLocal.crlf`: how many lines of the whole file end in a carriage return (Windows line endings) and, with that carriage return set aside, aren't blank or a comment: "3 lines of env.local end in a carriage return (Windows line endings); under scripts/env.sh a value at the end of such a line ends in a CR" (below). It gives a count, not line numbers. The count doesn't depend on where the doctor stops reading, or whether it does. Each line of a value that spans lines counts as a line of its own, except one that is blank or starts with `#` (after any spaces or tabs): the doctor takes that line for a blank or a comment, though bash keeps its carriage return inside the value. On a line inside a quoted value, the carriage return stays inside the value rather than at its end. A line with a comment after its value counts too, though under bash that comment takes the carriage return and the value doesn't end in one. It counts the same way in a file with mixed line endings or with no line ending after its last line, and says nothing when every line that ends in a carriage return is blank or a comment (a file of comments only, for example).
- `runtime.envLocal.unclosed`: a line that opens a quote never closed. Bash would stop there, so `scripts/env.sh` refuses the file and every start through it fails.
- `runtime.envLocal.spaces`: lines that start with a character bash doesn't treat as a space (below).
- `runtime.envLocal` also warns when `env.local` can't be read as a regular file, or is over 1 MiB, which the doctor doesn't read. A file the gateway's user can't read (mode 000, for example) never reaches the doctor in the terminal: the bare `mindstone` command stops with an uncaught `EACCES` when its loader reads the file (#668), and `scripts/env.sh` stops with "env.local can't be read by this user". A gateway started either way stops the same way before it starts. So the gateway's `GET /admin/doctor` shows that warning only when the file became unreadable after the gateway started.

**How `scripts/env.sh` loads `env.local` (#686).** Nothing bash says while it reads the file reaches the terminal or a log. Bash's own message for a broken line quotes that line, value included, and a bare `declare`, `typeset`, `set`, `env` or `export -p` line, or `set -x`, prints every variable. So `scripts/env.sh`:

1. **Checks the file first,** with the same reading `mindstone doctor` uses. Only fixed words and a line number come back to the shell. If a line has a character bash doesn't treat as a space, or opens a quote that is never closed, the start stops with "scripts/env.sh: env.local line N ..." and nothing from the file is loaded. The check reads only plain assignments, comments and blank lines up to the first line it doesn't read, so bash reaches a line it names unless an earlier line stops it first (an unset variable, for example). The start exits 127 for the first and 2 for the second, the statuses bash gives for most such lines. The check runs with `NODE_OPTIONS` cleared, so a debugger or preload flag meant for the gateway can't hold the start.
2. **Stops on a file it can't read** (exit 1), with a message that holds no text from the file.
3. **Runs the file in a separate bash,** under `set -euo pipefail` as before, with that bash's input and output all on `/dev/null`. That bash starts with `BASH_ENV` empty, so a startup file the caller exported can't put back a hosted key `scripts/env.sh` unset, and the file sees the sourcing shell's `$0`. If bash stops there (a signal included), `scripts/env.sh` says so in one fixed line, and the start exits with bash's status. When `mindstone doctor` doesn't read the shell syntax from some line on, the message names that line too. The line points to the bare doctor (`node packages/mindstone-cli/bin/mindstone.js doctor`), since `npm run mindstone -- doctor` goes through `scripts/env.sh` and would stop the same way.
4. **Takes in what the file left:** the separate bash writes the variables it ends with to a private file in the runtime folder (mode 600, beside `env.local`; when this user can't write to the runtime folder, in the folder `mktemp` uses by default: `TMPDIR` or `/tmp` on Linux, the per-user temporary folder on macOS), which `scripts/env.sh` reads and deletes straight away. That is every exported name, and names starting with `MINDSTONE_`, `MSA_` or `PI_` that aren't exported (the scripts that source `scripts/env.sh` read such names). The list is raw bytes, with no quoting, and nothing in it is evaluated: each value is assigned as it is. Every record is checked before any is taken in, each name against an explicit list of letters, digits and `_` (so the check doesn't depend on the locale); a list that doesn't read cleanly stops the start with a fixed line and a count. Values arrive byte for byte. An `unset` or `export -n` in the file carries over; names bash itself sets or that only mean something in one shell don't (`SHLVL`, `_`, `PWD`, `OLDPWD`, `SHELLOPTS`, `BASHOPTS`, `BASH` and names starting with `BASH_`, `PPID`, `UID`, `EUID`, `IFS`, `PS1`, `PS2`, `PS4`, `OPTIND`, `OPTARG`, `OPTERR`), and neither do arrays (exported or not) or names that aren't plain ASCII letters, digits and `_`. The file can't trace into a `BASH_XTRACEFD` the caller exported, and a `PATH` it sets doesn't break the load. The list is read in the C locale, unless the caller made `LC_ALL` readonly. This step runs with stderr on `/dev/null` and with the caller's own trace off, so the values aren't traced, even for a caller running under `bash -x` with `BASH_XTRACEFD`.

Nothing the file does reaches the shell that sources `scripts/env.sh`: its open files, traps, background jobs, shell options and functions stay as they were. What a gateway sees doesn't change either: only exported names ever reached it.

What changes in how a file behaves:
- Functions, arrays (exported ones, and a non-exported `MINDSTONE_`, `MSA_` or `PI_` array, too), `cd`, `umask` and shell options (`set -a`, `set +e`, `shopt`) set in the file stay inside it, and so does a plain variable without `export` unless its name starts with `MINDSTONE_`, `MSA_` or `PI_`.
- A shell that made `IFS` readonly before sourcing `scripts/env.sh` stops with a fixed line and loads nothing, since the values can't be read back unchanged under a readonly `IFS`.
- An `exit` in the file, with any status, or an `exec`, stops the start with a fixed line: `exit 0` ends the start with 1, and any other status ends it with that status.
- Anything the file prints is no longer shown, and a test of whether it runs in a terminal (`[ -t 1 ]`) sees none. The file reads no input, sees no positional parameters (`$1`), and doesn't see names `scripts/env.sh` sets without exporting them (`SCRIPT_DIR`, for example).
- A background job the file starts keeps running, but the start doesn't wait for it and never reports how it ended.

What this doesn't cover:
- A line that writes to `/dev/tty` reaches the terminal.
- A file that does something deliberate and unusual to `scripts/env.sh` itself, such as making one of its `_msa_env_local_` names readonly, or defining functions named like the commands it runs.
- A `node` that hangs holds the start: the check in step 1 has no time limit.
- Commands the start runs afterwards can print a value the file set (an invalid `LC_ALL`, for example).
- A start killed while the file loads can leave the private load file in the runtime folder (or in that temporary folder).
- A name that is readonly in the shell that sources `scripts/env.sh` keeps that shell's value; the file can't change it there.
- In a caller with a readonly `LC_ALL` set to a multibyte locale, a value that ends in an incomplete character can stop the load with the fixed line.
- A caller's readonly, exported `BASH_ENV` can't be emptied, so its startup file runs in the separate bash too.
- In a caller with `shopt -s nocasematch`, the names that don't cross are matched without regard to case, so a name such as `Pwd` or `bash_x` set in the file doesn't reach the start.

**Which value wins** when a name is both in `env.local` and set some other way:

- **Through `scripts/env.sh`,** `env.local` is sourced last, so its value wins over the environment and over the defaults `scripts/env.sh` sets, when the line has `export` or the name is already exported. For the hosted keys above, that means with `export`, or, with `MSA_ALLOW_HOST_PROVIDER_ENV=1` set, when the environment that runs `scripts/env.sh` already exports the key. A default that `scripts/env.sh` derived from another variable (for example `MINDSTONE_AGENT_TOKEN_DIR` from `MINDSTONE_AGENT_DATA_DIR`) was set before `env.local` was read and doesn't follow it. A name set twice in `env.local` keeps its last value.
- **Through `bin/mindstone.js`,** a value the process already has wins, and `env.local` only fills names that are still unset. Three groups follow from the code:
  - **Names the CLI gives a default first** (`bin/mindstone.js`, `setDefault`, lines 52 to 73): `MINDSTONE_AGENT_ROOT`, `MINDSTONE_AGENT_RUNTIME_DIR`, `PI_CODING_AGENT_DIR`, `PI_CODING_AGENT_SESSION_DIR`, `PI_PACKAGE_DIR`, `PI_SKIP_VERSION_CHECK`, `PI_OFFLINE`, `MINDSTONE_AGENT_DATA_DIR`, `MINDSTONE_AGENT_TOKEN_DIR`, `MINDSTONE_AGENT_VECTOR_DIR`, `MINDSTONE_AGENT_TRANSCRIPT_DIR`, `MINDSTONE_AGENT_MEMORY_DIR`, `MINDSTONE_AGENT_JOURNAL_DIR`, `MINDSTONE_AGENT_LOG_PATH`, `MINDSTONE_AGENT_MEMORY_INDEX_PATH`, `MINDSTONE_AGENT_GATEWAY_HOST` and `MINDSTONE_AGENT_GATEWAY_PORT`. These always have a value before `env.local` is read, so `env.local` can't set them this way. Set them in the environment instead. Under the launchd service, four of the five variables its plist sets are in this group (`MINDSTONE_AGENT_ROOT`, `MINDSTONE_AGENT_RUNTIME_DIR`, `PI_SKIP_VERSION_CHECK`, `PI_OFFLINE`).
  - **Hosted provider keys** (lines 89 to 115: the same 23 names `scripts/env.sh` unsets, listed above). The CLI removes them from its environment before it reads `env.local`, so `env.local`'s value wins over the terminal's, with or without `export`. With `MSA_ALLOW_HOST_PROVIDER_ENV=1` in the environment they aren't removed, and the terminal's value wins.
  - **Every other name:** the environment's value wins: `MINDSTONE_AGENT_SUPERVISOR`, the fifth variable the launchd service sets, and anything set in the terminal that ran `mindstone`.

  A name set twice in `env.local` keeps its first value.

**Use plain spaces.** Separate `export` and the name with a space or a tab only. Bash doesn't treat a byte order mark, a no-break space, a form feed or a carriage return as a space: a line that starts with one, or has one after `export`, is a command bash can't find, and every start through `scripts/env.sh` fails. `bin/mindstone.js` skips those characters, so the same file still works there. `mindstone doctor` reports each such line by its number only (`runtime.envLocal.spaces`, a warning).

**Save it with Unix (LF) line endings.** A line saved with a Windows (CRLF) line ending has a carriage return at its end. Under `scripts/env.sh` the value on such a line ends in a carriage return (`export KEY=123456789` gives a 10-character value). That holds for every such line, in a file saved all with CRLF, in a file with mixed endings, and in a file whose last line has no line ending at all, unless a comment follows the value: the comment runs to the end of the line and takes the carriage return. A blank line with a carriage return is the command "carriage return", which bash can't find, so every start through `scripts/env.sh` fails. `bin/mindstone.js` splits lines on CRLF, so its values have no carriage return. `mindstone doctor` counts the lines that end in one and aren't blank or a comment (`runtime.envLocal.crlf`).

**Keep it a regular file.** If `env.local` is a folder, a FIFO or anything else that isn't a regular file, `scripts/env.sh` skips it, while `bin/mindstone.js` can't start with it: a folder stops it with `EISDIR`, and a FIFO leaves it waiting for a writer. `mindstone doctor` (through `scripts/env.sh`) and the gateway's `GET /admin/doctor` say it can't be read as a file (`runtime.envLocal`, a warning), without reading it or waiting.

**Write plain values.** The bare `mindstone` command reads each value as written: it trims spaces at the ends and removes one pair of quotes around the whole value, and nothing else, so `$HOME` stays the text `$HOME`, and a `# comment` after a value becomes part of it. Bash expands `$HOME` and drops the comment. A value in double quotes, on one line, with no `$`, backtick, backslash or `"` inside and nothing after the closing quote, reads the same under both.

**Keep each value on one line.** A quoted value that spans lines (a PEM key, for example) is read whole only by `scripts/env.sh`. The launchd service and the bare `mindstone` command read `env.local` line by line, so they get only its first line, with the opening quote still on it (a three-line key in double quotes is one line there, starting with `"`), and each later line is read as a line of its own. `mindstone doctor` reports the line such a value starts on (`runtime.envLocal.multiline`, a warning). A line that starts with `declare`, `typeset` or `local` (`declare -x NAME=value`) is another case: the launchd service and the bare `mindstone` command skip it whole and get none of its value, so write `export NAME=value` instead. (Through `scripts/env.sh`, a `local` line is an error, "local: can only be used in a function", and every start fails.) The doctor stops at such a line and says so (`runtime.envLocal.unchecked`, "uses declare, typeset or local"), and doesn't report it as a value that spans lines.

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
