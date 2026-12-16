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
so its key comes from one of two places only:

- a key entered in setup or the Console, stored as a secret and written to `models.json` as a literal; or
- the provider's own environment variable, `MINDSTONE_LOCAL_<ID>_API_KEY`, where `<ID>` is the provider id
  upper-cased with every character other than a letter or digit as `_`: `MINDSTONE_LOCAL_OLLAMA_API_KEY`,
  `MINDSTONE_LOCAL_LMSTUDIO_API_KEY`, `MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY`.

A local provider's key or header value that reads any other variable (`$NAME` or `${NAME}`) or runs a
command (`!...`) is not used, with or without `MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES`: the provider shows as
needing a key, its Test and turns fail with the rule and the fix, and the doctor names the entry
(`provider.pinnedKeySource.<provider>`). Registration through the admin API refuses any other `env`, and the
model listing at registration sends a key only from one of these two sources. To fix an entry, enter the
key again, or rename the variable to the provider's own.

Ollama Cloud (`ollama-cloud`) has the same kind of rule: its key comes only from a key entered in setup or
the Console (stored as a secret), `OLLAMA_API_KEY` or `MINDSTONE_OLLAMA_CLOUD_API_KEY`. Any other variable or
a command is not used, with or without the flag, and is reported the same way. `OLLAMA_API_KEY` is Ollama
Cloud's (and the embedder's, for `ollama:` embeddings); it is not taken for the local `ollama` provider.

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

1. stores the key as either an env-var reference (`$OLLAMA_API_KEY`, the default, or
   `$MINDSTONE_OLLAMA_CLOUD_API_KEY`; no other variable is taken, see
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
export OLLAMA_API_KEY=...   # from https://ollama.com/settings/keys
mindstone config --section routing   # choose Ollama Cloud, pick a model
mindstone chat --once "hello from MindStone via Ollama Cloud"
```

Expected: a real model answer, an assistant entry in the canonical transcript
(`mindstone status` shows the transcript path), and `mindstone doctor` reporting the
`ollama-cloud` custom provider with `auth: env: OLLAMA_API_KEY`.

## Status and doctor visibility

- `mindstone doctor` reports each custom provider in the isolated `models.json` with
  base URL, model count, and a sanitized auth summary (`models.json key (stored)`,
  `env: OLLAMA_API_KEY`, `command (refused as a key source unless the host allows it)`,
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

## Smoke coverage

```bash
npm run smoke:config-pi-models     # models.json merge/permissions/sanitization + Pi registry pickup
npm run smoke:onboard-model-setup  # onboarding lanes incl. local lane against a live stub endpoint
npm run smoke:local-route          # fresh runtime -> wizard-equivalent registration -> real chat turn
                                   # through pi-session against a local OpenAI-compatible endpoint
npm run smoke:provider-key-sources # refused key and header values, the flag, the doctor lines
npm run smoke:provider-missing-key # a key variable with no value: registered, the turn names the provider
                                   # and variable and sends nothing; set and restarted, it carries the key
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

or set `routing.backgroundDecisionModel` to `ollama/tev1:latest` (or `ollama/nimble:latest`). A decision model
alone turns nothing on: the background decisions (implicit learning and the working note's updates) run only
once `memory.implicitLearning.enabled` is also true. That is opt-in and unmeasured until it passes the labelled
probe set, and turning it on through the admin API needs the advanced-settings permission (the memory section
asks for it after you choose a model). Nothing turns either on by itself. `mindstone doctor` names the
decision model, says whether it answers on `/v1/systemone`, and reports it as "not calibrated" (no
calibration ships yet); with none set it suggests a tev1 tag your Ollama lists. How the decisions are asked
is in `docs/refactor/MEMORY_STRATEGY.md`, "Decision models".

**The recall check** (`memory.recallCheck.enabled`, opt-in and off) also uses the decision model: it asks of each
auto-recalled memory whether it could help the reply, and leaves out the ones the model is sure it couldn't. Measured
on the labelled probe set (47 cases, 88 relevant memories) at 2c52655: no model and wording reached zero relevant
memories wrongly dropped. tev1 can't be both safe and useful at filtering (the wording that drops near misses also
drops relevant memories). nimble with the default `useful` framing is the best measured, 1 of 88 wrongly dropped (about
1.1%) with the near-miss bars met. If you turn the check on, use nimble (`routing.backgroundDecisionModel` set to
`ollama/nimble:latest`). Before trusting another model or tag, run `node scripts/probe-decision.mjs --base <ollama>
--model <tag> --definition recall-relevance --set scripts/probe-sets/recall-relevance.json --framing all`: that run is
the acceptance check. The table and the reasoning: `docs/refactor/MEMORY_STRATEGY.md`, "Recall check".
