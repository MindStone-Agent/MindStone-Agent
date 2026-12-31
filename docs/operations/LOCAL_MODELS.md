# Local models and Ollama Cloud

MindStone-Agent supports three model-source lanes. All of them store state only in
this project's isolated runtime (`.runtime/pi-agent/`) — never in global Pi state.

| Lane | How | Claim status |
|------|-----|--------------|
| Cloud/subscription provider (ChatGPT Plus/Pro sign-in, API keys) | isolated Pi `auth.json` via `mindstone auth login openai-codex` or the wizard; subscription sign-in is offered for ChatGPT Plus/Pro only (#497) | implemented, smoke-tested (`smoke:onboard-model-setup`, `smoke:config-pi-models`); live chat validated only per-account |
| Local model (Ollama / LM Studio / OpenAI-compatible) | provider entry in isolated `models.json` via onboarding or `mindstone config --section routing` | implemented, smoke-tested end-to-end against a live local endpoint (`smoke:local-route`, `smoke:onboard-model-setup`) |
| Ollama Cloud | provider entry in isolated `models.json` + ollama.com API key | implemented, smoke-tested at the config/registry layer (`smoke:config-pi-models`); **live chat validated 2026-08-05** on aarch64 via CLI, gateway REST, and the streamed `smoke:pi-session-live` leg; wizard path not yet driven live — see below |

## How it works

Pi's `ModelRegistry` merges custom providers from `<agentDir>/models.json` with its
built-in catalog. MindStone writes provider entries there (`.runtime/pi-agent/models.json`,
mode 0600) and routes through the normal `pi-session` path — there is no separate
"local model client". A provider becomes *available* once it has an `apiKey` value in
`models.json` or an entry in the isolated `auth.json`; keyless local servers get a
placeholder key (for example `ollama`), which local servers ignore.

A key pasted in a CLI setup step (local model, Ollama Cloud, or provider auth) is
stored escaped in `models.json` or `auth.json`, so Pi reads it as literal text: a
leading `!` does not run as a command, and `$NAME`, `${NAME}` and `$$` are not
expanded or folded. Choosing an environment variable still stores a plain `$NAME`
reference.

### Provider key and header values

The gateway refuses certain provider key and header values in `models.json` and `auth.json` as key
sources, unless the host operator starts it with `MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1` (see
[ISOLATION.md](ISOLATION.md#provider-key-sources-mindstone_allow_provider_key_sources)). A provider with a
refused value is not usable: turns and provider Tests on it fail with an error naming the provider and
the field, and the doctor lists it.

### Local provider keys

A local provider (`ollama`, `lmstudio`, `local-openai`) runs at an address chosen when it is registered,
so its key comes from a few places only. The gateway states the rule in these words in every refusal and
in the doctor, with `<id>`, `<preset>` and `<VARIABLE>` filled in from the table below:

> a local provider's key comes only from a key entered with mindstone config, a stored secret it owns (<id>.key), or the variable <VARIABLE>

| Provider (`<id>`) | Preset (`<preset>`) | Its variable (`<VARIABLE>`) |
|---|---|---|
| `ollama` | `ollama` | `MINDSTONE_LOCAL_OLLAMA_API_KEY` |
| `lmstudio` | `lmstudio` | `MINDSTONE_LOCAL_LMSTUDIO_API_KEY` |
| `local-openai` | `openai-compatible` | `MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY` |
| `ollama-cloud` | `ollama-cloud` | `OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY` |

A local provider's variable is `MINDSTONE_LOCAL_<ID>_API_KEY`, where `<ID>` is the provider id upper-cased with
every character other than a letter or digit as `_`. A key entered with `mindstone config` is written to
`models.json` as a literal; a stored secret is used only by what stored it (the stored secret ownership rule:
`POST /admin/secrets` in [API_REFERENCE.md](../gateway/API_REFERENCE.md)).

On a native gateway, set the variable in `.runtime/env.local` as an `export` line, then restart the gateway:

```bash
export MINDSTONE_LOCAL_OLLAMA_API_KEY="..."
```

Without `export`, a gateway started through `scripts/env.sh` (`npm run mindstone`, `scripts/start-gateway.sh`, the
Docker entrypoint) sees it only if the name is already in its environment, while the launchd service and the bare
`mindstone` command always do; `mindstone doctor` reports such a line by its number (`runtime.envLocal`). See
[How env.local is read](ISOLATION.md#how-envlocal-is-read).

`scripts/env.sh` runs `env.local` in its own bash (#686). Only exported names, and names starting with `MINDSTONE_`,
`MSA_` or `PI_`, reach the start. Functions, arrays, `cd`, `umask` and shell options set in the file stay inside it. An `exit`
in it stops the start with a fixed line. Nothing it prints is shown, and it sees no terminal.

A local provider's key or header value that reads any other variable (`$NAME` or `${NAME}`) or runs a
command (`!...`) is not used, with or without `MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES`: the provider shows as
needing a key, its Test and turns fail with the rule and the fix, and the doctor names the entry
(`provider.pinnedKeySource.<provider>`). Registration through the admin API refuses any other `env`, and the
model listing at registration sends a key only from one of these sources. The fix, in the words the doctor and
every refusal use:

> register it again: run mindstone config --section routing on the gateway host and enter the key, or call POST /admin/providers/<preset> with "secret" naming <id>.key (stored first with POST /admin/secrets/<id>.key) or with "env" naming <VARIABLE> (set in the gateway's environment, then restart the gateway, which reads it only at start). Renaming the variable alone isn't enough: models.json keeps the old name until the provider is registered again. The Console has no key field for a local provider

The gateway's environment is `.runtime/env.local` for a gateway started with `mindstone gateway start` (restart
it with `mindstone gateway restart`), and `~/.mindstone-stack/gateway.env` in the Docker stack (then run
`cd ~/.mindstone-stack && docker compose up -d gateway`). A hand-edited `models.json` can name any variable for
a custom provider, and only the host operator can do that.

Ollama Cloud (`ollama-cloud`) has the same kind of rule, and is reported the same way:

> Ollama Cloud's key comes only from a key entered in the Console or with mindstone config, a stored secret it owns (<id>.key), or the variables <VARIABLE>

> register it again: in the Console's model setup choose Ollama Cloud and paste the key, or run mindstone config --section routing on the gateway host, or call POST /admin/providers/<preset> with "env" naming <VARIABLE> (set in the gateway's environment, then restart the gateway, which reads it only at start). Renaming the variable alone isn't enough: models.json keeps the old name until the provider is registered again

Any other variable or a command is not used, with or without the flag. `OLLAMA_API_KEY` is one of Ollama Cloud's
two variables. It is not taken for the local `ollama` provider, and memory's `ollama:` embedder doesn't read it:
the embedder's key, for an Ollama that needs one, is `EMBEDDER_API_KEY`, sent only to an address the gateway's
host set (a variable, or the default), never to a saved provider address.

### Stored secrets: owner and address

Every reader of a stored secret applies one rule, in these words:

> a stored secret is used only by what stored it, and sent only to the address it was entered for (the stored secret ownership rule)

**Owner.** The owner recorded when the secret was stored (`POST /admin/secrets/<name>`, optionally with
`"owner"`) wins; without a record, the name gives it: `provider-<id>.key` and `<id>.key` are that provider's,
`enterprise-<kind>.secret`, `.bearerTokenSecret`, `.serviceAccountSecret` and `.header-<name>` are that enterprise
endpoint's, `mcp-<server>.token` is that MCP server's, `web-search-brave` is the web search tool's, and a
connector's token names are that connector's. Any other name (`<name>.secret`) has no owner and is used by
nothing. Names are matched exactly, case included. A literal value in `models.json` or `auth.json` (a key, a
header, a stored env value, the Vertex service account file) that is a copy of a stored secret is matched by
value, in memory, and treated as that secret.

**Address.** A secret is bound to the address it was entered for. For a URL that is the scheme, the lower-cased
host and the effective port (`https://llm.example.com:443`); a change of path or query on the same origin is the
same address. A provider's address is where Pi sends its requests, worked out as Pi does for each model:

- the model's own `baseUrl` over the provider's;
- Azure's API: `AZURE_OPENAI_BASE_URL`, else `https://<AZURE_OPENAI_RESOURCE_NAME>.openai.azure.com`, else the
  `baseUrl` (on any other API these variables are not read);
- Vertex's API: the `baseUrl` unless it holds `{location}`, then Google's Vertex host: the global one with an API
  key or with `GOOGLE_CLOUD_LOCATION` unset or `global`, else the location's (a `{location}` template on another API
  is sent as written). The key is read as Pi reads it: from the provider's `auth.json` entry when it has one, else
  `models.json`'s `apiKey`, so a service account registration (`<gcp-service-account>` in `auth.json`) is at the
  location's host;
- Bedrock's API: the `baseUrl`, unless it is a standard Bedrock runtime host and a region is set (the model id's
  ARN, `AWS_REGION` or `AWS_DEFAULT_REGION`), then that region's runtime host; a proxy named in the provider's own
  env (`HTTP_PROXY`, `HTTPS_PROXY` or `ALL_PROXY`, either case) is one more address (`proxy:<id>`), so a key bound to
  the endpoint alone isn't sent through it;
- a sign-in (OAuth) entry in `auth.json` (GitHub Copilot, Radius): its tokens go to an address the sign-in carries
  (an enterprise domain, a gateway URL), written `sign-in:<id>`, so a stored secret copied into one is refused;
- a hosted provider at Pi's built-in address: `default:<id>`;
- for an enterprise endpoint, where memory embedding sends as well.

A provider whose requests go to more than one address passes only when one secret it owns is bound to all of them.
The web search key is bound to Brave Search (`https://api.search.brave.com:443`) when it is stored.

- A registration or edit binds the secret it names under the admin write lock, before anything is sent (the model
  listing included) or written: a local provider, an enterprise endpoint, a hosted provider's key, an MCP server,
  the web search settings. Of two registrations at once naming a key not yet bound, the one to another address is
  refused before its listing; one to the same address goes ahead. One that would send a bound secret to another
  address is refused with `422` (`"reason": "secret_address"` in the audit log, with the address and whether a
  listing ran) and the fix. A local provider or enterprise endpoint registration that doesn't complete, however it
  ends (its listing fails, the permission is gone, `models.json` or `auth.json` can't be read or written, the
  provider has settings or a sign-in made on the gateway host, or one of its secrets is bound elsewhere by then),
  takes back the bindings it made, under the admin write lock, whether it was refused or failed with an error. It
  takes back only a binding no other registration has used since, even one that then failed (each registration
  stamps the binding it relies on). A gateway that stops partway through a registration leaves the binding; storing
  the secret again clears it. A hosted
  provider whose requests go to more than one address,
  or a re-registration over a model's own address set on the gateway host, is refused with `409`.
- Storing a secret again clears its address: entering the key again and registering again binds it to the new
  address. Deleting a provider or MCP server and adding it again under the same id at another address is refused
  the same way, since the secret stays bound; a rename (another id naming the secret) is another owner, refused by
  the owner rule.
- Every use checks it: the provider Test, chat turns (and Pi's key resolver), `/admin/models` (a provider refused
  under the rule lists as unavailable), memory embedding with an enterprise endpoint, an MCP server's discover and
  tool calls, web search and the doctor's web search probe, and Synapse (at the `baseUrl` it started with). Outside a
  registration, a secret with no address isn't sent; a `models.json` or `auth.json` edited by hand doesn't bind
  anything.

**At the network.** The gateway refuses to send a stored secret, as is or in the encodings its own clients produce (listed here), anywhere except the address it was entered for.
The checks above predict where a provider sends; the outbound guard checks every request the gateway's HTTP
clients send as it leaves, wherever its client took the address from: `fetch` and its redirects, a WebSocket's handshake
and messages, `http`/`https` requests (with the proxy an agent names, and a request through a forward proxy), and
`http2`. A request whose URL, headers (an `Authorization: Basic` token decoded) or body (up to 64 MiB) holds a
stored value, as is, percent-encoded (`encodeURIComponent`), form-encoded (as `URLSearchParams` writes it, and as the
AWS SDK's query protocol writes it), JSON-escaped or base64 (alone, as `value:`, base64url, and inside a longer base64
or base64url text, as the Gmail reply's whole message is sent); the URL is
also matched decoded (those are the encodings the gateway's and Pi's own clients use): such a request goes only to that
secret's address (a hosted key: Pi's built-in addresses for its provider; a connector's token: its pinned service);
through a proxy, the proxy must be that address too. Anything else is refused before any of it is sent, and the gateway
logs the secret's name and the address, never the value. A request it can't check (a larger body, a body of a kind
it can't read, an address that doesn't parse) is refused. A provider refused there
lists as unavailable in `/admin/models`, with the reason, until the stored secrets or their records change.

What can't be read is handled per secret. A stored secret whose file the gateway can't read holds back only the
settings that use it: its owner's provider values, all of them, since the gateway can't tell which of the owner's
values is that file's (refused at the Test, in a chat turn and in `/admin/models`, naming the secret and the owner),
and a connector, MCP server or web search key that reads the file can't read it. Every other
provider, connector and tool keeps sending, and the guard keeps matching every value it can read. A value the
gateway read before stays matched by the outbound guard for the life of the process, in memory only, whatever its
file is called since (renamed, re-linked or removed), with where it could go when it was last read. A deleted
secret's value stays limited to the address it was last bound to until the gateway restarts: restart the gateway
after deleting a secret. A
secrets folder that can't be listed: the values read before stay matched under their names. A value read through a
recorded name, when this process never listed it, is matched under no owner, so it isn't sent, by its owner either,
until the folder can be listed again (`secrets.folder`). The doctor fails each
by name: `secrets.unreadable.<name>` for a secret (with its owner) and `secrets.folder` for the folder. A stored
secret the gateway can't read isn't recognized in another owner's settings until it can be read. While the owner
records file can't be read, a request that carries a stored value is refused (where it may go isn't known) and a
request that carries none still goes; the doctor fails `secrets.ownership`, naming the file.

What it doesn't see: a child process (an MCP server run over stdio, a shell tool, a Pi subprocess) is bound when it
starts, by its command and arguments, not watched at the network; a raw `net`/`tls` socket opened outside these
clients; messages on a WebSocket made with the `ws` library after its handshake; the `undici` package's own
request functions given a dispatcher of their own; a value derived from a secret rather than the secret (a request
signature, as Bedrock's AWS signing makes); a stored value shorter than 8 characters; where a host name
resolves (DNS); an encoding the gateway's and Pi's clients don't use (a value encoded twice, a body encoded
with `+` for a space by code other than ours, a compressed body, a value enciphered by the sender, a `FormData` string
part, whose line breaks are rewritten; our code sends only file parts, which go as is); a short value (under about 12
characters) inside a longer base64 text; and, used by no gateway or Pi code today, a method called on the global dispatcher
itself, undici's `query` dispatch option, HTTP/2 trailers, and a `createConnection` given to a request or set on an
agent instance. A global dispatcher set after the guard is guarded the next time `fetch` or a WebSocket goes
through it. Whoever can write the gateway host's files (its config, `models.json`, `auth.json`, the records) can
change where things are sent.

**Connectors.** A connector reads a credential file (any `…File` setting) that is a stored secret, a file in
`<dataDir>/secrets`, matched by file identity so a link or another path to it counts, only when it belongs to that
connector: its own name (the Console's cards store `telegram-bot.token`, `slack-bot.token`, `slack-app.token`,
`discord-bot.token`, `teams-app.secret`), or a secret recorded with `"owner": "connector:<id>"`. Gmail and Google
Calendar may share one. Otherwise the connector doesn't start, with the rule and the fix. A file outside the secrets
folder isn't a stored secret and is read as before. A file stored under several names (hard links) is used only
when every name it has is the connector's; when the secrets folder can't be listed, a path inside it is still that
secret. Synapse, the one connector whose address isn't pinned, binds its token to its `baseUrl` at its start and
reads it only there; storing the token again clears that. At the first start with this rule, a token file with no
owner that a connector's settings name is given to that connector, once (`secrets.adoptedAtUpgrade.<name>` in the
doctor), unless another name of the same file has an owner.

**When you upgrade.** At its first start with this rule, the gateway binds each stored secret its owner is using
then to the address it is sent to then (`boundBy: "upgrade"` in `<dataDir>/admin/secret-owners.json`), once: the
marker `<dataDir>/admin/secret-bindings-migrated` records that it ran. A provider whose requests go to more than
one address is left unbound. The doctor warns about each one (`secrets.boundAtUpgrade.<name>`); if that isn't the
address the key was entered for, enter it again in its owner's own setting. One correction runs at every start:
0.3.14-beta's step bound a Vertex service account provider's key to Google's global host, so a binding the step made
there moves to the location's own Vertex host when that is the one host the provider sends to now (logged as
`stored secrets moved to the address their Vertex provider sends to`).

**The fix, by kind**, in the words every refusal and the doctor use (local providers and Ollama Cloud use the
texts above):

> enter the key again under Hosted providers (API key) on the Console's Model providers page, which stores it as provider-<id>.key and sets it for <id>, or store it with POST /admin/secrets/provider-<id>.key and call POST /admin/auth/<id>

> enter the key again in the Enterprise endpoints form on the Console's Model providers page, which stores it as <name> and registers <id> again, or store it with POST /admin/secrets/<name> and call POST /admin/providers/enterprise/<kind>

> remove <server> on the Console's MCP servers page and add it again with its token, which stores it as mcp-<server>.token, or store it with POST /admin/secrets/mcp-<server>.token and save the server with POST /admin/mcp/servers/<server>

> enter the Brave key again in the Console's settings (Web search and pages), which stores it as web-search-brave, or store it with POST /admin/secrets/web-search-brave

The owner records file (`<dataDir>/admin/secret-owners.json`) is never overwritten when it can't be read or has
the wrong shape: storing or deleting a secret is refused with `409`, the file is kept as it is (with a `.bak`
copy), and the doctor fails `secrets.ownership` until it is fixed.

A provider can be registered with its variable before the variable is set: registration answers `200`, and
the gateway log warns, naming the provider and the variable (never a value), that its turns fail until the
variable is set and the gateway restarts. Until then, a turn on it sends nothing to the provider, in `pi` and
`pi-session` routing alike, and the owner is told which provider and variable it is:
`provider "local-openai" has no API key because MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY is unset or empty in the
gateway's environment. Set it and restart the gateway`. A value of only whitespace counts as unset, as Pi reads
it, and so does a stored key's `$NAME` whose variable holds only whitespace. Set the variable where the
gateway's own process sees it (`.runtime/env.local`, or the container's environment for the gateway process)
and restart the gateway.

## Local model setup (Ollama / LM Studio / OpenAI-compatible)

During onboarding choose **"Use a local model (Ollama / LM Studio / OpenAI-compatible)"**,
or later run:

```bash
mindstone config --section routing
```

and pick **"Local model (Ollama / LM Studio / OpenAI-compatible)"** in the provider list.

The wizard:

1. asks which server you run — Ollama (`http://localhost:11434/v1`), LM Studio
   (`http://localhost:1234/v1`), or any OpenAI-compatible base URL;
2. probes `GET <baseUrl>/models` and lists the models actually installed;
3. registers the provider + models in the isolated `models.json` (a typed API key
   is stored escaped, so Pi uses it as typed);
4. sets `routing.mode = "pi-session"` with your selected model as default.

If the endpoint is down, you can still register it with a manually entered model id —
it just needs to be running by chat time.

**Saving what the owner says (#342 PR B).** How well the agent saves depends on the configured chat model. On the 47-case agent-saves set (2026-12-06), `memory_save` scored precision and recall 1.00 on `glm-5.3:cloud`, `deepseek-v4.1-flash:1017-cloud` and `qwen4:35b-a3b`. On the earlier 44-case set, deepseek-v4.1-flash scored 95.5% and gemma4:26b 75% (it missed some saves outright), so weaker local models may miss saves. Check yours with `npm run eval:tool-use -- --base-url <url> --model <model> --set scripts/eval-sets/agent-saves.json`.

## Ollama Cloud setup

During onboarding choose **"Use Ollama Cloud"**, or the **"Ollama Cloud"** entry in the
config-wizard provider list. You need an ollama.com account and an API key from
<https://ollama.com/settings/keys>.

The wizard:

1. stores the key as either an env-var reference (`$MINDSTONE_OLLAMA_CLOUD_API_KEY`, the default, or
   `$OLLAMA_API_KEY`; no other variable is taken, see
   [Local provider keys](#local-provider-keys)) or a literal value in the isolated `models.json` (0600), escaped so Pi uses it as typed;
2. probes `https://ollama.com/v1/models` (this endpoint lists models even without a key;
   chat calls require one);
3. registers the provider and sets the selected cloud model as routing default.

### In the Console (the Docker stack, or a native gateway with the Console)

The Console's setup offers the same provider as
**Ollama Cloud**. Choose **Paste an API key** (the gateway stores it as a secret and never
shows it again) or name an environment variable on the gateway host that holds it:
`OLLAMA_API_KEY` or `MINDSTONE_OLLAMA_CLOUD_API_KEY`, no other. The gateway lists the models from
`https://ollama.com/v1/models` and registers them under the names that list uses, which
have no `:cloud` suffix: for example `glm-5.3`, not `glm-5.3:cloud` (see the note on model
ids below). Models registered this way are not recorded as reading images; to have images
read, choose a vision model on the Console's **Models** page.

The other way is through a local Ollama that is signed in to ollama.com
(`ollama signin`, then `ollama pull glm-5.3:cloud`): choose **Ollama (local)**, and the
gateway lists the models that Ollama lists. The signing in and the `:cloud` names are
Ollama's own; this way has not been tested with MindStone. In the Docker stack the gateway
reaches the host's Ollama at `http://host.docker.internal:11434/v1` (README, path A4).

Ollama Cloud models need an Ollama account and key; some models need a paid plan (check ollama.com).

Ollama Cloud is not one of the memory step's embedding choices, so setup still needs an
embedding source for memory: Ollama (local), OpenAI, an OpenAI-compatible endpoint, or a
registered enterprise endpoint.

Plans limit how many requests run at once (one on the free plan as of September 2026, see
`OLLAMA_CLOUD_QWEN3.5.md` at the repository root). Delegation can run several children at
once, so on such a plan a child can wait behind the others, time out or be refused (`docs/operations/DELEGATION.md`).

### Live validation status (honest claim)

`https://ollama.com/v1/models` was verified live on 2026-07-01 (model listing responds).

A live **chat** turn through Ollama Cloud was validated on **2026-08-05** with a real
ollama.com key. A second live validation on **2026-09-09** (macOS, Node 24) ran
`qwen3.5:397b` through the same path; the one-model walkthrough is `OLLAMA_CLOUD_QWEN3.5.md`
at the repository root. Every expectation this section previously predicted held, including the
`doctor` auth summary.

**Environment:** an aarch64 single-board computer (961 MB RAM), Debian 11 (bullseye), Node 24.19.0.
**Model:** `ollama-cloud/deepseek-v4-pro:cloud`, `routing.mode = "pi-session"`.

What was exercised:

| Path | Result |
|------|--------|
| Provider registration in isolated `models.json` | `doctor` reports `https://ollama.com/v1 · 18 models · auth: env: OLLAMA_API_KEY` |
| `mindstone chat --once` | real model answer in 8.8 s, including tool use (the model read the host's own hardware details) |
| Canonical transcript | assistant entry persisted to `agent:default:main` |
| Gateway REST (`POST /chat/send` → `GET /chat/history`) | real answer on the same session key as the CLI turn |
| Restart survival | answered again after a full reboot under a systemd unit, no intervention |
| `smoke:pi-session-live` (issue #7) | exit 0, `ok: true`, **25 stream events, 24 persisted** |
| `smoke:pi-session-live` + `_COMPACT=1` (issue #8) | exit 0, real `AgentSession.compact()` summary, `tokensBefore: 2243` |

The last two rows close issues #7 and #8, which were never blocked on code. They were
blocked on nobody having connected an authenticated provider.

What this does **not** yet cover, so the claim stays bounded:

- **the interactive wizard path.** The provider entry and routing config were written
  directly, matching the shape `finishCustomProviderRegistration` produces.
  `mindstone config --section routing` was not driven end to end against a live key.
  This document does not record a live run of the Console's Ollama Cloud setup either.
- **compaction summary quality.** The #8 probe compacted a 4-entry session, so it proves
  the mechanism runs and returns a real summary, not that summaries are good on a long
  conversation.
- **models other than `deepseek-v4-pro:cloud`.** The other 17 registered models are
  listed by the provider, not tested.
- **embeddings / `autoRecall`.** The embedding provider was unset for this run.

Note on model ids: both `deepseek-v4-pro` and `deepseek-v4-pro:cloud` resolve at
`https://ollama.com/v1/chat/completions`. The plain id is what `/v1/models` lists; the
`:cloud` suffix is accepted as an alias.

To reproduce:

```bash
export MINDSTONE_OLLAMA_CLOUD_API_KEY=...   # from https://ollama.com/settings/keys
mindstone config --section routing   # choose Ollama Cloud, pick a model
mindstone chat --once "hello from MindStone via Ollama Cloud"
```

Expected: a real model answer, an assistant entry in the canonical transcript
(`mindstone status` shows the transcript path), and `mindstone doctor` reporting the
`ollama-cloud` custom provider with `auth: env: MINDSTONE_OLLAMA_CLOUD_API_KEY`.

## Status and doctor visibility

- `mindstone doctor` reports each custom provider in the isolated `models.json` with
  base URL, model count, and a sanitized auth summary (`models.json key (stored)`,
  `env: MINDSTONE_OLLAMA_CLOUD_API_KEY`, `command (refused as a key source unless the host allows it)`,
  or `none`). Key material is never printed.
- A malformed `models.json` is reported as a warning and is never overwritten by setup
  flows.
- A provider key or header value the gateway refuses (see above) is a failed doctor check
  (`provider.keySource.<provider>`) naming the provider, the field and the file, never the value.
  The Console's doctor flags every one; `mindstone doctor` flags those it can check from the terminal.
  With `MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1` the doctor shows a warning that the flag is on instead.
- A local provider's key or header value from anywhere but a stored key or the provider's own
  `MINDSTONE_LOCAL_<ID>_API_KEY`, or Ollama Cloud's from anywhere but a stored key, `OLLAMA_API_KEY` or
  `MINDSTONE_OLLAMA_CLOUD_API_KEY` (see [Local provider keys](#local-provider-keys)), is a failed doctor check
  (`provider.pinnedKeySource.<provider>`) naming the provider, the field, the variable it reads and the file,
  with the fix. The flag doesn't change it.
- A provider key, header or stored env value that is a copy of a stored secret the provider doesn't own is a
  failed doctor check (`provider.secretOwner.<provider>`) naming the provider, the field, the secret's name and
  the file, never the value, with the fix; one the provider owns but would send to another address than the one it
  was entered for is the same line, naming both addresses. An MCP server's token and the web search key are
  checked the same way (`mcp.secretOwner.<server>`, `tools.webSearch.secretOwner`), and so is each connector
  setting it refuses (`connector.secretOwner.<id>.<setting>`). A secret the upgrade step bound, or gave to a
  connector, is a warning (`secrets.boundAtUpgrade.<name>`, `secrets.adoptedAtUpgrade.<name>`), and so is a stored
  secret whose name differs from its owner's only in case, or in letters this filesystem folds (`secrets.caseVariant.<name>`): it isn't used; where this filesystem folds the two names, nothing is stored or removed under the owner's name while it is there (`409`, `reason: "name_folded"`). While the stored secrets folder can't be listed or searched, nothing is stored or removed under any name (`409`, `reason: "folder_unlisted"`). The `secrets.ownership` line fails when the
  doctor couldn't check (a stored secret, `models.json`, `auth.json` or the owner records it can't read, a secrets
  folder it can't list, or records of the wrong shape) and never reports that as clean; each stored secret it
  can't read is also its own failed line (`secrets.unreadable.<name>`), and so is a folder it can't list
  (`secrets.folder`).

### Provider registrations in the audit log

Each registration, refusal and failed listing is written to `<dataDir>/admin/audit.jsonl` with the key's source,
never its value. Lines worth reviewing:

- `"action":"provider_registered"` whose `keySource` is `env:<NAME>` (the key comes from that variable in the
  gateway's environment) or `secret:<name>` naming a secret another setting owns (`provider-<id>.key` of another
  provider, `mcp-<server>.token`, `web-search-brave`, a connector's token). An enterprise endpoint lists its
  secrets as `keySources`. A registration made after the stored secret ownership rule names only the provider's own
  secrets; an older line naming another owner's secret is the entry the doctor reports as
  `provider.secretOwner.<provider>`.
- A `provider_registered` or `mcp_server_added` line for an existing id with a different `baseUrl` or host (an
  enterprise endpoint logs `host`; an MCP server saved again over an existing one logs `mcp_server_changed`, also
  with `host`): the provider or server was pointed at another address. A registration made after the address
  binding refuses that for a bound secret; an earlier one is where to check which address the key was entered for.
- `"action":"refused"` with `"reason":"secret_owner"` (a registration, an MCP server or the web search key naming a
  secret it doesn't own), `"reason":"secret_address"` (one that would send a stored secret to another address than
  the one it was entered for) or any other `reason`, with the provider and the secret's name.
- `"action":"refused"` with `"reason":"probe_failed"`: the model listing at registration failed. The listing asks
  the address given, with the key, so check that address.

## Smoke coverage

```bash
npm run smoke:config-pi-models     # models.json merge/permissions/sanitization + Pi registry pickup
npm run smoke:onboard-model-setup  # onboarding lanes incl. local lane against a live stub endpoint
npm run smoke:local-route          # fresh runtime -> wizard-equivalent registration -> real chat turn
                                   # through pi-session against a local OpenAI-compatible endpoint
npm run smoke:provider-key-sources # refused key and header values, the flag, the doctor lines
npm run smoke:provider-missing-key # a key variable with no value: registered, the turn names the provider
                                   # and variable and sends nothing; set and restarted, it carries the key
npm run smoke:local-provider-keys  # a local provider's and Ollama Cloud's key sources, at every layer
npm run smoke:stored-secret-owner  # a stored secret used only by its owner, at every reader and in the doctor
npm run smoke:vertex-service-account  # Vertex registered through the admin API, turns and Tests through Pi
                                      # (Google stubbed), and the move of bindings 0.3.14-beta's upgrade made
OLD_TREE=<built v0.3.14-beta> PRE_TREE=<built v0.3.13-beta> npm run smoke:vertex-upgrade
                                      # opt-in: a real upgrade from those trees to this one, on one runtime dir
```

## Decision models (tev1, nimble)

Learning from conversations and the working note (#317) need a **decision model**: a model that answers
typed questions with probabilities over Ollama's `POST /v1/systemone`. A chat model can't sit in this slot
(it is refused), and neither can a cloud or remote model. The writer that words a memory stays your chat
model.

- **Source:** Ollama's public library (registry.ollama.ai/library). Pull them on the Ollama host, before
  going offline if the host runs offline:

  ```bash
  ollama pull tev1:latest
  ollama pull nimble:latest
  ```

- **Ollama version:** 0.35.0 or later serves `/v1/systemone`. An older server is refused with that fix.
- **Sizes for planning:** tev1 about 4.6 GB, nimble about 9.5 GB. tev1 is the suggested default.
- **License and where they run:** both are Apache-2.0 per their model files, and run locally only.
- **Check the ID:** `:latest` can move upstream, so after pulling, confirm the ID with `ollama list`. The IDs
  verified with another deployment are tev1:latest `7954dce22bc6` and nimble:latest `6aa3fde96874`. Those
  are the ones verified, not required.

Then set it, named under your Ollama provider (the setup registers that provider as `ollama`):

```bash
mindstone config --section memory   # offers ollama/tev1:latest first, the default when Ollama lists it
```

or set `routing.backgroundDecisionModel` to `ollama/tev1:latest` (or `ollama/nimble:latest`). The learning
decisions (implicit learning and the working note's updates) run only once `memory.implicitLearning.enabled` is
also true. That is opt-in and unmeasured until it passes the labeled probe set, and turning it on through the admin
API needs the advanced-settings permission (the memory section asks for it after you choose a model). The decision
model alone turns on one thing: the automatic use check (`memory.experientialWeighting.enabled` absent or `"default"`), and only
when the model's digest, as your Ollama lists it in `/api/tags`, is one its labeled probe sets passed on. It then
sends the decision model, after each owner turn that showed the agent a memory, the owner's typed words, the reply
and those memories, and counts a memory as used only when the model is sure the reply used it and depended on it.
To know, the gateway asks your Ollama for the digest (`GET /api/tags`) as each such turn's check starts; that
request carries nothing from the turn. The digests that passed are listed in the shared table of measured digests
(`MEASURED_DIGESTS` in `packages/mindstone-core/src/decision/measured-digests.ts`), with the Definition and the
values they were measured with; its one entry is tev1 `7954dce22bc6` (2026-12-30), so with `ollama/tev1:latest` on
that digest the use check is on by default. nimble `6aa3fde96874` did not pass (it called
some memories used that the reply didn't depend on), so on nimble, or on any other digest, including a tev1 tag
pulled again to different weights, it stays off unless turned on by hand (`enabled` true, the advanced-settings
permission). `memory.experientialWeighting.enabled` false keeps it off, and so does any value other than true, false
or `"default"`, or a `memory` or `memory.experientialWeighting` that isn't an object (doctor warns about each). `mindstone doctor` names
the decision model, says whether it answers on `/v1/systemone`, reports it as "not calibrated", and says whether the
use check runs on its digest and why, in the shared table's words: `digest 7954dce22bc6 passed the use check's
measurement (tev1:latest, measured 2026-12-30 at commit 030c0f265d76)`, `digest 6aa3fde96874 has not passed the use
check's measurement (measured: tev1:latest 7954dce22bc6)`, or `the digest couldn't be read (<reason>), so it counts
as not measured for the use check`. With no decision model set it suggests a tev1 tag your Ollama lists. How the decisions are
asked is in `docs/refactor/MEMORY_STRATEGY.md`, "Decision models" and "Experiential weighting".

**The recall check** (`memory.recallCheck.enabled`, opt-in and off) also uses the decision model: it asks of each
memory Ranked Recall puts in the prompt whether it could help the reply, and leaves out the ones the model is sure it
couldn't. Measured on the labeled probe set (47 cases, 88 relevant memories) on today's tags (tev1 `7954dce22bc6`,
nimble `6aa3fde96874`) and on earlier ones: no model and framing reached zero relevant memories wrongly dropped with
the near-miss bars met, so no model is recommended for it. Before trusting another model or tag, run
`node scripts/probe-decision.mjs --base <ollama> --model <tag> --definition recall-relevance --set
scripts/probe-sets/recall-relevance.json --framing all`: that run is the acceptance check. The tables and the
reasoning: `docs/refactor/MEMORY_STRATEGY.md`, "Recall check".
