# Signed forwarded identity (#394)

**Status:** the contract between the MindStone Console (the signer) and the gateway (the verifier). The gateway's
verification, the installer's key provisioning and the Console's signing each land in their own pull request and
follow this document. The test vectors are `scripts/fixtures/identity-signature-vectors.json`.

The Console forwards who a request is for in five headers: `x-mindstone-user-id`, `x-mindstone-user-role`,
`x-mindstone-conversation-id`, `x-mindstone-history` and `x-mindstone-parent-message-id`. Today the gateway trusts
them from any holder of the service token. With this contract, the Console signs them with a key only it holds, and the
gateway, where enforcement is on, accepts them only with a valid signature.

## 1. Keys and key ids

- **Algorithm:** Ed25519 (RFC 8032, pure), through Node's `node:crypto`. The gateway holds only public keys, so
  reading the gateway's config, environment, backups or logs yields nothing that can sign.
- **Private key (Console):** `ed25519-priv:<base64 of the 32-byte seed>`, in the Console's environment as
  `MINDSTONE_IDENTITY_SIGNING_KEY`. The same format as the pack signing helper (`core/packs/signing.ts`).
- **Public keys (gateway):** `gateway.consoleIdentity.publicKeys` in `config.json`, one or two
  `ed25519:<base64 of the 32-byte public key>` strings. The gateway never needs a private key. The admin API masks any
  string holding `ed25519-priv:` (any case) in its config view, under any name; the doctor fails on such a string
  anywhere under `gateway.consoleIdentity`, and on an entry in `publicKeys` that isn't a public key, naming its place,
  never its value. A private key written in another form (a bare seed, PEM) can't be told from other data and isn't
  recognised, so put only public keys there. The key ids of the keys that verify are returned in
  `consoleIdentity.keyIds` beside the config, not inside it. Two are accepted at once so a key can be rotated. This setting
  is set on the gateway host only: an admin config write can't add, change or remove it.
- **Key id (`kid`):** the first 8 bytes of SHA-256 over the raw 32-byte public key, as 16 lowercase hex characters.
  The doctor and logs name keys by id, never by value.

## 2. The canonical message

The signature is over the UTF-8 bytes of `JSON.stringify` of this array, in this order:

| # | Field | `chat` scope | `request` scope |
|---|---|---|---|
| 0 | version | `"mindstone-identity-v1"` | same |
| 1 | `kid` | the signing key's id | same |
| 2 | `ts` | integer Unix seconds, the signer's clock (a JSON number) | same |
| 3 | `scope` | `"chat"` | `"request"` |
| 4 | `nonce` | `null` | 22 base64url characters (16 random bytes), new for every request |
| 5 | `method` | `null` | the HTTP method, upper case |
| 6 | `target` | `null` | the path and query the gateway receives (`req.url`), exactly as sent |
| 7 | `bodySha256` | `null` | lowercase hex SHA-256 of the exact body bytes; `null` when the body has zero bytes |
| 8 | `model` | the model the call names, or `null` (the model list) | `null` |
| 9-13 | the five headers | each header's value exactly as the gateway receives it; `null` when the header is absent | same |

Rules:

- **Absent and empty differ.** An absent header is `null`; a header sent empty is `""`. A blank role is a User and an
  absent role is the install caller, so a signature over one never verifies the other.
- **The model is never `""`.** A missing or empty model is `null` on both sides.
- **Values are signed exactly.** No trimming, case folding or normalising. A value the transport changes (leading or
  trailing whitespace, which HTTP drops; two headers of one name, which Node joins with a comma) fails verification.
  A signer sends no value with leading or trailing whitespace.
- **The target** is the request target in origin form: the path and query of the full URL the signer fetches,
  serialised by `new URL(...)` (`url.pathname + url.search`), relative to the gateway's root. A proxy that rewrites
  the path in between breaks verification.
- **Only values the gateway acts on unchanged are accepted.** The gateway trims every forwarded value before it uses
  it. Where it checks whether a session key a caller names, or a model name, falls in a namespace kept for Users'
  agents (`user:`, `ua-`), it folds it first (NFKC, whitespace, control and format characters taken out, case
  ignored). A signature covers the bytes as sent, so the verifier refuses a signed request whose values would change
  under those steps, rather than verifying one form and acting on another (a superset of what the gateway changes):
  - every one of the five values equals itself trimmed (`String.prototype.trim`, which removes Unicode spaces such as
    U+00A0 and U+3000 as well as ASCII ones);
  - the user id and the role also equal their NFKC normalisation and contain no whitespace, control (`\p{Cc}`) or
    format (`\p{Cf}`) character.

  Such a request is `identity_signature_invalid`, so a signed id with a trailing no-break space, or in full-width or
  other compatibility forms, never authenticates as the plain id.
- **A signed user id comes with a role.** A request without a role header is the install caller, so a signed request
  that names a user (`x-mindstone-user-id` present) and sends no `x-mindstone-user-role` is `identity_signature_invalid`,
  never the install caller acting for that user. A role sent empty is a User, as before.
- The array form can't be field-shifted: no value can move into a neighbouring field.

## 3. The header

```
x-mindstone-identity-signature: v1;kid=<kid>;ts=<ts>;scope=<chat|request>;nonce=<nonce or empty>;model=<model or empty>;sig=<signature>
```

- The seven fields appear exactly once, in this order, separated by `;`, with no whitespace.
- `kid`: 16 lowercase hex characters.
- `ts`: decimal digits, no leading zero, at most 12 digits.
- `nonce`: empty for `chat`; exactly 22 characters of `A-Z a-z 0-9 - _` for `request`.
- `model`: empty for `null`; otherwise `encodeURIComponent` of the model. The verifier decodes it with
  `decodeURIComponent`, and refuses a value that doesn't decode or that `encodeURIComponent` wouldn't produce
  (a different spelling of the same text). Always empty for `request`.
- `sig`: the 64-byte Ed25519 signature, base64url without padding (86 characters), in its canonical spelling (the
  unused low bits of the last character are zero).
- Anything else (another version, a missing, repeated or reordered field, padding, whitespace) is
  `identity_signature_invalid`. A gateway older than this contract ignores the header.

## 4. Scopes

| Scope | Signed by | Accepted on | Window |
|---|---|---|---|
| `chat` | the Console's final header resolution for its model calls (chat, titles, activity labels, summaries, the model menu) | `POST /v1/chat/completions`, `POST /v1/responses`, `GET /v1/models` | `now - 300 <= ts <= now + 30` |
| `request` | the Console's own server routes to the gateway (admin pages, usage, plan, model names) and the journey harness | every route behind the service token except `POST /v1/chat/completions` and `POST /v1/responses` | `now - 30 <= ts <= now + 2` |

`now` is the gateway's clock in whole seconds (`Math.floor(Date.now() / 1000)`). A signature of the wrong scope for its
route is refused with 403 `identity_signature_scope`.

**One `chat` signature per run.** The Console resolves a run's headers once and reuses them for every model call in the
run, so a `chat` signature carries no nonce and is accepted for any number of calls inside its window.

**The model rule (`chat`).** On `POST`, the signed model must equal the body's `model`. The exception is the gateway's
own title and summary requests (the built-in title and summary models, when no configured agent has that id): there the
signed model isn't compared. A `null` signed model is accepted only on `GET /v1/models` and on those title and summary
requests. A mismatch is `identity_signature_invalid`.

**Body metadata.** On a signed request, the gateway ignores the body's `metadata.agentId` and `metadata.sessionKey`, for
every role: the signed model and conversation decide the agent and the session.

**`request` binds the whole request.** The method, the path and query, and the body bytes are in the message, so a
captured signature can't be moved to another route, query or body. The gateway reads the body (at most 12 MiB; a larger
one is refused with 413) before it verifies, and the route reads the same bytes after, under its own limit.

**A purpose tag in the body (#786).** A request the Console sends as itself, not for a person, names what it is for in a
signed body field, `purpose`, and the route checks it: the Teams Admin list (`POST /admin/teams/admins`) carries
`purpose: "mindstone.teams.admins.v1"` and the reserved user id `mindstone-console`, which no person's id can equal.
Because `request` binds the route and the body's hash, no other signed request can pass as one, and the header's
format is unchanged.

**The list's order (#786).** The gateway keeps a list only with a sequence above the one it holds. The Console takes the
sequence from a MongoDB counter before it reads the list, and reads the list from the primary with majority read
concern, never a secondary. So a list read after a change always carries a higher sequence than any list read before
it, and any Console server may send one right after a change (the send every 60 seconds is the cluster leader's). This
assumes the Console's writes use majority write concern, MongoDB's default since 5.0.

## 5. Replay

- **`chat`:** no nonce, by design (one signature per run). Inside the window, a replay with the same headers and model
  is accepted. Section 9 states what that allows.
- **`request`: single use.** The gateway keeps the `(kid, nonce)` of every fully verified `request` signature until
  `now > ts + 32`. A repeat is refused with 401 `identity_signature_replayed`. The set holds at most 200,000 entries;
  when it is full, a new `request` signature is refused with 503 `identity_replay_cache_full` and nothing is evicted
  (eviction would allow a replay). Only signatures that passed every other check are recorded.
- **After a restart.** The set lives in the gateway's process. A `request` signature with
  `ts <= Math.floor(processStart / 1000) + 2` is refused with 401 `identity_signature_before_restart`, so a signature
  accepted by the previous process (or made in the restart's own second, or up to 2 s ahead) can't be used again. A
  request in those first seconds is simply sent again. The gateway runs as one process; a gateway with several
  processes would have to share the set. The rule assumes the gateway host's clock doesn't step backwards across a
  restart, and that the old process has exited before the new one starts (the managed restart and a container
  recreate both do).

## 6. When the gateway enforces

Enforcement is **on** when `gateway.consoleIdentity` is present in any form other than an empty key list
(`{ "publicKeys": [] }`), `null` included, **or** `multiUser.enabled` is true. A setting the gateway can't read as keys
(`null`, a string, a misspelled field, a malformed or third key) has no usable key, so it refuses every
identity-bearing request; it never turns enforcement off. With no usable key, the doctor fails and the start log says
so. The doctor also fails on any stored entry that isn't a public key (naming its place, never its value), and warns
about a key under `gateway` (other than `consoleIdentity`) or at the top level whose name starts with `console` or
contains `identity`, any case, since a block under a misspelled name is not read. A request is **identity-bearing** when it carries any of the five headers or the signature header.

| | Enforcement off | Enforcement on |
|---|---|---|
| Not identity-bearing | the install caller, as today | the install caller (the bare service token): Admin agents only |
| Identity-bearing, no signature | trusted as today | 401 `identity_signature_required`, never the install caller |
| A valid signature | the signature isn't read | the signed identity |
| A bad, unknown-key, expired, replayed or wrong-scope signature | the signature isn't read | 401 or 403 with the code; 503 when the replay set is full |
| No usable key (`multiUser.enabled` on with no key, or a key setting that can't be read as keys) | n/a | every identity-bearing request is refused (nothing can verify it); the doctor fails |

Every place in the gateway that reads who a request is for reads the verified result of this check, never the raw
headers: the chat turn's caller, the model list, the admin gate's role, the usage report, the plan route, usage
attribution and WebSocket upgrades. The check runs once per request, right after the service-token check.

Admin surfaces must not serve Users' chats; #394 removes the paths that do. Where enforcement is on, the session routes
that act as the install caller (`/chat/*`, the RPC methods over HTTP and WebSocket, `POST /agents/<id>/runs`, and a
chat completion's owner metadata) don't name, list or continue a User's Console conversation, and
`session.defaultSessionKey` can't be set to one.

A script that sends role or user headers with the service token gets 401 once enforcement is on. Outside the admin API
(`/v1/*`, `/chat/*`, the RPC methods, `POST /agents/<id>/runs`, `/status`) it keeps working by dropping them, as the
install caller. A turn sent that way is not an Admin's Console turn, so it is not offered the agent's save tools.
The admin API (`/admin/*`) needs a signed role, and admin writes also need a signed user id. Without them the admin API
refuses the call: most routes answer 403 ("the admin API needs the admin role"), and the per-user ones (the usage report
and a conversation's plan) answer 400 for the missing user id. Sending the headers unsigned gets 401. Where enforcement
is on, the admin API is the Console's surface; on the gateway, use the CLI (on the Docker stack,
`docker compose exec gateway ./scripts/mindstone`).

## 7. Errors

The shape is the service-token check's, with a code: `{ "ok": false, "error": "<readable text>", "code": "<code>" }`.

| Status | Code | When |
|---|---|---|
| 401 | `identity_signature_required` | enforcement on, identity headers, no signature header |
| 401 | `identity_signature_invalid` | a malformed header, an unknown key id, a signature that doesn't verify, a signed value the gateway would change (section 2), a model that breaks the model rule |
| 401 | `identity_signature_expired` | outside the scope's window; the text says to check both clocks and send again |
| 401 | `identity_signature_replayed` | a `request` signature already used |
| 401 | `identity_signature_before_restart` | a `request` signature from before this gateway process started (section 5); the text says to send it again |
| 403 | `identity_signature_scope` | a signature of the wrong scope for its route |
| 413 | `request_too_large` | a `request`-scope body over 12 MiB, refused before its signature is verified |
| 503 | `identity_replay_cache_full` | the replay set is full |

A response never echoes the signature, the message, or which field failed. The gateway logs each refusal reason at
most once a minute with a count of the ones it held back: the code, the method, the path without its query, the key id,
and the first 8 hex characters of SHA-256 over the claimed user id. Never the signature, a key, the message or a header
value.
The `[identity] refused` line's `user=` field is that privacy hash, sha256(userId) cut to its first 8 hex characters
(`-` when the request names no user), never the user id itself.

## 8. Signer requirements (the Console)

- Sign after the header values are final (after tenant placeholders are substituted), and send exactly what was signed.
- Replace any incoming `x-mindstone-identity-signature`; a browser can't supply one.
- Sign only values in the form section 2 accepts (a user id or role with any whitespace, control or format character,
  or not in NFKC form, or any value with leading or trailing whitespace, is refused).
- A signer that sends `x-mindstone-user-id` always sends `x-mindstone-user-role` too (section 2).
- Sign only a header map that forwards identity (it has `x-mindstone-user-id` or `x-mindstone-user-role`); other
  endpoints get no signature.
- A `request` signature gets a fresh nonce from a cryptographic random source, and is made right before the request
  is sent.
- `chat` signatures are made once per run's header resolution. The run's calls must fit the 300 s window: the Console
  doesn't retry a call to the gateway.
- Read the private key once at start and keep it out of child processes and logs.

## 9. Clocks, residual risk and what this doesn't cover

**Clocks.** In the stack, the Console and the gateway share the host's clock. On two hosts, the Console's clock must be
within 30 s behind and 2 s ahead of the gateway's for `request` scope (Admin pages, usage, plan, model names), and
within 300 s behind and 30 s ahead for `chat`. Run NTP on both.

**What this doesn't protect against.**
- The service token without identity headers is the install caller, the owner of Admin agents, by design. With an
  Admin agent's on-server shell tools that is host control.
- Replay of a `chat` signature inside its window: a holder of the service token and a captured `chat` signature can
  send any message to that User's agent in that conversation, and read the answer, for up to five minutes.
- Anyone with the Console's private key or control of the Console server.
- Host access to either side.
- Installs with enforcement off: unsigned identity is trusted, as before this contract.
- Plain-text transport on the stack's internal networks.

## 10. Markers

- **Gateway:** `deploy/markers/signed-identity-v1` in this repository, from the release that verifies. The installer
  checks a gateway ref for it before installing an older ref while `multiUser.enabled` is on.
- **Console:** `packages/api/markers/signed-identity-signer-v1` in the Console repository, which is
  `/app/packages/api/markers/signed-identity-signer-v1` in its image, from the release that signs. The installer configures the gateway's public
  key only when the built Console image carries it, so a gateway never enforces against a Console that can't sign.

## 11. Test vectors

`scripts/fixtures/identity-signature-vectors.json`, written by `scripts/gen-identity-signature-vectors.mjs` with
core's Ed25519 helper. Check that the committed file is current with:

```bash
npm run build:mindstone
node scripts/gen-identity-signature-vectors.mjs --check
```

- `keys`: three test key pairs from public seeds (the seed is SHA-256 of `seedLabel`). `accepted` lists the two a
  verifier is configured with; `unknown` is never configured. Never put these keys on an install.
- `vectors`: for each, the signer's `input`, the `bodySha256`, the exact `message`, the `signature` and the full
  `header`. A signer must produce `message` and `header` byte for byte from `input`; a verifier must accept `header`
  for that request at `now = input.ts`.
- `acceptedAtWindowEdges`: a vector that must still verify at the given `now`.
- `negatives`: a request as the gateway sees it (`header`, `method`, `target`, `bodyBase64`, the five headers, `now`)
  and the code a verifier must return. They cover the format, the signature, the windows, and values the gateway would
  change: those (`of: null`, named `signed-...`) carry a signature that is valid over the bytes as sent, so only the
  value rule refuses them. Route scope, the replay
  set and the restart rule are gateway state, tested by the gateway's own checks.

The Console and its journey harness keep byte-equal copies of the vectors file; a change here is made in both
repositories together.
