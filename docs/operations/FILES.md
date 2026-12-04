# Files out

The agent can hand the user a file it made (#219). The gateway keeps the file for a while and puts a download link in the reply. Two things can store a file:

- **The sandbox's `share_file` tool.** On the owner's turns in sandbox mode ([SANDBOX.md](SANDBOX.md)), the agent calls `share_file` with a path in the sandbox. The file is streamed into the store, up to 50 MB.
- **An allowed MCP tool's result.** A tool an admin allowed ([MCP.md](MCP.md)) can return a file as an embedded resource. The deck builder uses this. The file is stored if it is 16 MiB or smaller.

Nothing else writes to the store, and there is no upload route.

## What the model sees

The gateway, not the source, writes one line per file:

```
stored quarterly-update.pptx, 1.2 MB: /api/mindstone/files/<id>/quarterly-update.pptx
```

The model puts that link in its reply. The bytes never reach the model. For an MCP tool, the line sits inside the same outside-content frame as the rest of the tool's result.

## Downloading

- **Who can download:** for now, only signed-in Console admins (`access:admin` and `read:configs`, the same as reading the gateway config).
- **How:** the link is a Console path. The Console fetches the file from the gateway's admin API (`GET /admin/files/<id>`, which needs the admin credential) and sends it as a download. It is never shown inline:
  - `Content-Disposition: attachment` with the name;
  - a type from the allow-list below;
  - `X-Content-Type-Options: nosniff`;
  - `Content-Security-Policy: sandbox`;
  - no caching.
- **Expiry:** an unknown or expired id gets 404.
- **Channels:** a link in a channel reply (Telegram, Slack, Discord, Synapse) doesn't work there, because it's a Console path. The line tells the model the file is downloaded from the Console. Rewriting the link in connector replies is a follow-up.

## Names and types

A file's name and type come from outside: a command in the sandbox, or an MCP server. So only a cleaned name is kept, and the type is never taken from the source:

- **Name:** the last path segment only, with no separators or control characters, cut to 120 characters. An MCP resource's `name` is used if it has one, otherwise its `uri`'s last segment. The `uri` itself is never fetched.
- **Extension:** one of `pptx`, `docx`, `xlsx`, `pdf`, `png`, `jpg`, `jpeg`, `csv`, `txt`, `md` or `zip`. Anything else gets `.bin` added (`report.html` becomes `report.html.bin`).
- **Type:** the one that extension maps to, otherwise `application/octet-stream`. The `mimeType` an MCP server sends is recorded but never served.

## Lifetime, limits and the record

| | |
|---|---|
| Lifetime | 24 hours (`files.ttlHours`, at most 720). Checked on every read; expired files are removed on the next write. |
| Size | MCP: 16 MiB per file. Answers over 8 MiB are read one at a time across the gateway, so only one large answer is in memory at once. `share_file`: 50 MB, streamed to disk. |
| Per turn | At most 3 files from MCP tools. More are listed as not kept. A tool error keeps nothing. |
| All files | 2 GB in total; the oldest go first. |
| Where | `<dataDir>/files/<id>/` (`blob` and `meta.json`). Ids are 128 random bits. |
| Meta | Name, served type, size, sha256, created and expiry times, and the source: the sandbox path, or the MCP server, tool and declared type. Also the session key and audience of the turn that stored it, so per-user access can be added later without a migration. A Console session key names the signed-in user. |
| Audit | `admin/audit.jsonl` gets `file_stored` and `file_downloaded` entries with id, name, size and sha256, never the bytes. |

## For an MCP server that returns a file

Return the file as one content part, plus a short text part:

```json
{ "type": "resource", "resource": { "uri": "file:///quarterly-update.pptx", "name": "quarterly-update.pptx", "mimeType": "application/vnd.openxmlformats-officedocument.presentationml.presentation", "blob": "<base64>" } }
```

Don't return a URL or a path to fetch: the gateway never fetches what a server names. The answer as a whole may be up to 24 MiB on the wire. Check the store with `scripts/smoke-files.sh`.
