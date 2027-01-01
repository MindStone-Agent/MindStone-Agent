# Files out

The agent can hand the user a file it made (#219). The gateway keeps the file for a while and puts a download link in the reply. Two things can store a file:

- **The sandbox's `share_file` tool.** On the owner's turns in sandbox mode ([SANDBOX.md](SANDBOX.md)), the agent calls `share_file` with a path in the sandbox. The file is streamed into the store, up to 50 MB.
- **An allowed MCP tool's result.** A tool an admin allowed ([MCP.md](MCP.md)) can return a file as an embedded resource. The deck builder uses this. The file is stored if it is 16 MiB or smaller.

Nothing else writes to the store, and there is no upload route.

## What the model sees

The gateway, not the source, writes one line per file:

```
[quarterly-update.pptx](/api/mindstone/files/<id>/quarterly-update.pptx) (1.2 MB; downloaded from the MindStone Console; expires …)
```

The model is told to copy that Markdown link into its reply as written, not inside code. A model that wraps a bare file path in inline code anyway still gets a clickable link: the Console turns an inline-code span that is exactly such a path into the same download link. The bytes never reach the model. For an MCP tool, the gateway's lines come first, under "MindStone kept these files from the result (written by MindStone, not by the server)", and the server's own text follows in the usual outside-content frame. So the server's text can't push the gateway's lines out of view (the frame is cut to a size), and a look-alike line inside the frame is the server's, not MindStone's.

## Downloading

- **Who can download:** for now, only signed-in Console admins (`access:admin` and `read:configs`, the same as reading the gateway config).
- **How:** clicking the link in a chat reply downloads the file with the signed-in session (the Console authenticates with a token a plain link can't carry). The link is a Console path. The Console fetches the file from the gateway's admin API (`GET /admin/files/<id>`, which needs the admin credential) and sends it as a download. It is never shown inline:
  - `Content-Disposition: attachment` with the name;
  - a type from the allow-list below;
  - `X-Content-Type-Options: nosniff`;
  - `Content-Security-Policy: sandbox`;
  - no caching.
- **Expiry:** an unknown or expired id gets 404.
- **Channels:** a link in a channel reply (Telegram, Slack, Discord, Synapse) doesn't work there, because it's a Console path. The line tells the model the file is downloaded from the Console. Rewriting the link in connector replies is a follow-up.

## Names and types

A file's name and type come from outside: a command in the sandbox, or an MCP server. So only a cleaned name is kept, and the type is never taken from the source:

- **Name:** the last path segment only, with no separators, control characters or half-characters (lone surrogates), cut to 120 characters on whole characters. An MCP resource's `name` is used if it has one, otherwise its `uri`'s last segment. The `uri` itself is never fetched.
- **Extension:** one of `pptx`, `docx`, `xlsx`, `pdf`, `png`, `jpg`, `jpeg`, `csv`, `txt`, `md`, `json`, `zip` or `html`. Anything else gets `.bin` added (`report.htm` becomes `report.htm.bin`, `a.json.exe` becomes `a.json.exe.bin`).
- **A page the agent built (`.html`, #902)** keeps its name only when it comes from the sandbox (`share_file`); an MCP server's `.html` resource gets `.bin`. The gateway serves it as `text/html`, as an attachment with `nosniff` and the sandbox CSP like every other file. What keeps it from opening in the Console is the Console's side: its proxy passes any type outside its list, `text/html` included, on as `application/octet-stream`, and the chat's download link fetches the file and saves it through a link with the `download` attribute, so the browser saves a `.html` file instead of showing it. The person opens it from their own disk. See [AGENT_DEFAULTS.md](AGENT_DEFAULTS.md).
- **Type:** the one that extension maps to, otherwise `application/octet-stream`. The `mimeType` an MCP server sends is recorded but never served. Text types (`csv`, `txt`, `md`, `json`) are safe on this list because every download is an attachment with nosniff and a sandbox CSP: the browser saves the file and never renders or runs it. The Console checks the type against its own list as well; a Console whose list doesn't have `application/json` yet sends a `.json` file as `application/octet-stream`, still saved under its `.json` name.

## Lifetime, limits and the record

| | |
|---|---|
| Lifetime | 24 hours (`files.ttlHours`, at most 720). Checked on every read; expired files are removed on the next write. |
| Size | MCP: 16 MiB per file. Answers over 8 MiB are read one at a time across the gateway: one is decoded at a time, and each answer waiting its turn holds at most the 8 MiB it has read so far. The answer holding the turn must finish within 10 seconds, and a call stopped while it waits stops at once. `share_file`: 50 MiB, streamed to disk. |
| Per turn | At most 3 files from MCP tools: every file the turn tries to store counts, kept or not. More are named in one line. At most 10 files are read from one result. A tool error keeps nothing. `share_file`: 5 calls a turn. |
| All files | 2 GiB in total; the oldest go first. |
| Where | `<dataDir>/files/<id>/` (`blob` and `meta.json`). Ids are 128 random bits. |
| Meta | Name, served type, size, sha256, created and expiry times, and the source: the sandbox path, or the MCP server, tool and declared type. Also the session key and audience of the turn that stored it, so per-user access can be added later without a migration. A Console session key names the signed-in user. |
| Audit | `admin/audit.jsonl` gets `file_stored` and `file_downloaded` entries with id, name, size and sha256, never the bytes. |

## For an MCP server that returns a file

Return the file as one content part, plus a short text part:

```json
{ "type": "resource", "resource": { "uri": "file:///quarterly-update.pptx", "name": "quarterly-update.pptx", "mimeType": "application/vnd.openxmlformats-officedocument.presentationml.presentation", "blob": "<base64>" } }
```

Don't return a URL or a path to fetch: the gateway never fetches what a server names. Note that a command in the sandbox can read the sandbox's own token file, so `share_file` can store it, as `bash` could already show it. The token only opens the sandbox's exec server, on its internal network. The answer as a whole may be up to 24 MiB on the wire. Check the store with `scripts/smoke-files.sh`.
