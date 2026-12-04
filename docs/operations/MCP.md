# MCP servers

The agent can use tools from [Model Context Protocol](https://modelcontextprotocol.io) servers that an admin adds. Nothing is set up by default: a fresh install has no servers and no tools, and a tool is usable only after an admin allows that one tool.

## What it does

- **An admin adds a server** by its https address, with an optional bearer token kept as a stored secret.
- **The admin looks at the server's tools** and allows them one at a time. There is no "allow all".
- **The owner's turns get the allowed tools.** In the Console, the owner is a signed-in admin. A regular Console user's turns, and other people's turns through connectors, get none of them.
- **The agent sees each tool as `mcp_<server>_<tool>`**, with letters, digits, `_` and `-` kept and anything else turned into `_`, at most 64 characters. If two tools would get the same name, the second can't be allowed until the first is removed.

## What is pinned

Allowing a tool records its description and input schema as the server gave them at that moment, with a hash. The agent is given that recorded text, never a fresh listing. If the server later describes the tool differently, the agent still reads the text the admin allowed, and the server's tool list in the admin API marks the tool `changed`. To take the new description, remove the tool and allow it again.

## Limits

| Limit | Value |
|---|---|
| Servers | 10 |
| Allowed tools a server | 30 |
| Tool calls in one agent run (one turn) | 20 |
| Time for one call | 30 seconds |
| Result given to the agent | the first 16,000 characters |
| A tool's pinned description | 1,024 characters |
| A tool's input schema | 16 KiB |
| One answer from a server | 1 MiB |

A tool's result is given to the agent framed as content from an outside system, with the instruction not to follow instructions in it. That lowers the risk from a server that returns text written to steer the agent; it does not remove it. Allow tools only from servers you trust with what the agent can see and do.

## Addresses and tokens

- The address follows the same rules as an enterprise model endpoint: https, a public host, and no credentials, query or fragment in the URL. A server that needs a key in the query string can't be added.
- Private-network servers, and plain http to the gateway's own machine, are allowed only when the gateway host sets `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1` in its own environment. The Console can't turn this on.
- A token is stored first with `POST /admin/secrets/<name>` and named in the server's `secret`. It is sent as `Authorization: Bearer <token>` to that server's address only: a redirect is treated as an error, never followed. The token is not shown by the admin API and is not written to the audit log.
- The address is checked again at each call.

## What is spoken

MCP's Streamable HTTP transport only: `initialize`, `tools/list` and `tools/call`. No stdio servers, no resources, prompts, sampling or elicitation, and no OAuth sign-in to a server.

## Audit

Adding, changing and removing a server, listing its tools, and allowing or removing a tool are written to the admin audit log (`<data dir>/admin/audit.jsonl`); allowing and removing carry the pinned hash. Each tool call by the agent is written too, as `mcp_tool_called` with the server, the tool, how it ended and how long it took. Arguments and results are not logged.

## The admin API

See [the gateway API reference](../gateway/API_REFERENCE.md): `GET /admin/mcp`, `POST /admin/mcp/servers/<id>`, `POST /admin/mcp/servers/<id>/discover`, `POST /admin/mcp/servers/<id>/tools`, `POST /admin/mcp/servers/<id>/tools/remove` and `DELETE /admin/mcp/servers/<id>`. Every write needs the advanced-settings permission.
