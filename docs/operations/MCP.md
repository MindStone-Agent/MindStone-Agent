# MCP servers

The agent can use tools from [Model Context Protocol](https://modelcontextprotocol.io) servers that an admin adds. Nothing is set up by default: a fresh install has no servers and no tools, and a tool is usable only after an admin allows that one tool.

In the Console: **MindStone**, **MCP servers**. Anyone with admin access can see the page; adding or removing a server, listing a server's tools, and allowing or removing a tool need advanced settings turned on first (MindStone settings, **Advanced settings**).

## What it does

- **An admin adds a server** by its https address, with an optional bearer token kept as a stored secret.
- **The admin looks at the server's tools** and allows them one at a time. There is no "allow all". The listing shows, for each tool, the description and input schema that allowing it would record.
- **The owner's turns get the allowed tools.** That means turns the gateway runs for the owner in `pi-session` routing mode: in the Console, a signed-in admin's chats; a call to the gateway's chat-completions or Responses API with no user-role header; the gateway's own `POST /chat/send` and `chat.send` RPC, whatever headers they carry; the owner's verified direct messages and owner channels on a connector; and an App Engine run with no app, tenant or user scope. A regular Console user's turns, other people's turns through connectors, and scoped App Engine runs get none of them. `mindstone chat` and the terminal UI run the agent without the gateway and get none either.
- **`routing.pi.noExtensions: true` switches the tools off**, along with discovered extensions. Extensions named in `routing.pi.additionalExtensionPaths` still load.
- **The agent sees each tool as `mcp_<server>_<tool>`**, with letters, digits, `_` and `-` kept and anything else turned into `_`, at most 64 characters. If two tools would get the same name, the second can't be allowed until the first is removed.

## What is pinned

Allowing a tool records its description and input schema, with a sha256 hash over both. The agent is given that recorded text, never a fresh listing.

- **What is recorded is what the admin was shown.** The listing gives each tool a `schemaHash`, and allowing a tool sends that hash back. The gateway asks the server again; if the server describes the tool differently by then, the tool is not allowed and the admin is told to list the tools again.
- **The text is cleaned before it is shown or recorded.** Characters that don't show on the page are removed from the description and from every string and field name in the schema: control and format characters (zero-width, bidirectional overrides, Unicode tag characters), private-use and unassigned characters, variation selectors and blank letters. Look-alike letters and misleading visible text are not caught: read what you allow. The description is cut to 1,024 characters and each string inside the schema to 300. The schema's top level must be an object schema (`"type": "object"`), at most 16 KiB and 12 levels deep, with no two field names that become the same once cleaned, and no field named `__proto__`, `constructor` or `prototype`; a tool that doesn't fit is listed as unusable, with the reason, and can't be allowed.
- **Only known parts of a schema are kept, and its references are written out.** The agent runtime checks each call's arguments against the recorded schema inside the gateway, so the schema is rebuilt before it is shown or recorded, and what you are shown is what is recorded.
  - Only the JSON Schema keywords the gateway knows are kept (types, `properties`, `required`, `items`, `enum`, `const`, the number and count limits, `anyOf`/`oneOf`/`allOf`/`not`, `if`/`then`/`else`, `additionalProperties`, descriptions and the like). Everything else is left out. Left out in particular: `pattern` and `patternProperties` (a server's regular expression could hold the whole gateway up on one short argument); `format`, `minLength` and `maxLength` (each reads the whole of a string argument, some formats many times over, at every place that carries one); and `uniqueItems`. (A field that is itself named "pattern" stays.) One `anyOf`, `oneOf`, `allOf` or `prefixItems` may list 100 alternatives at most; a schema with more is unusable. Where a schema is just `true` or `false` in such a list or under a field name, it is recorded as `{}` or `{"not": {}}`, which mean the same. One `enum` may list 1,000 values.
  - A `$ref` is replaced by what it points at, and `$defs`/`definitions` are then left out, so the recorded schema has no references. A `$ref` must point at a schema inside the same schema (`#/$defs/<name>`, `#/definitions/<name>`, `#/properties/<name>` and the like). The size and nesting limits apply to the schema with its references written out.
  - Listed as unusable, with the reason: a schema that refers to itself (a tree of the same shape at every level, say); a `$ref` that points outside the schema, at something that isn't there, or at something that isn't a schema; an entry under `properties` or a definition that isn't itself a schema.
  - **The arguments of one call are limited too:** 500 values (objects, lists and what is in them) and 256 KiB. A call with more is not sent; the agent is told why and can send less. With the keywords above left out, the check inside the gateway costs about the schema's size times the number of values in the arguments, and both are limited; a long string is also read once for each number type the schema offers it. The worst cases independent reviews could build inside these limits took under one second on a laptop. That is a measurement, not a proof; the server still applies its own rules to what it is sent.
  - A tool allowed before this, whose recorded schema holds anything that is now left out, written out or refused, is no longer given to the agent: list the server's tools and allow it again.
- **A later change doesn't reach the agent.** If the server describes the tool differently afterwards, the agent still reads the recorded text, and the listing marks the tool `changed`. To take the new text, allow the tool again from a fresh listing.
- **A hand-edited list is checked.** When a turn starts, each tool's name and hash are recomputed from the recorded text. A tool that doesn't match is left out of that turn.

## Limits

| Limit | Value |
|---|---|
| Servers | 10 |
| Allowed tools a server | 30 |
| Tool calls in one agent run (one turn) | 20 |
| Time for one call | 30 seconds |
| Result given to the agent | the first 16,000 characters |
| A tool's pinned description | 1,024 characters |
| A string inside a tool's input schema | 300 characters |
| A tool's input schema | 256 KiB as the server sends it, and 4 MiB over all the tools of one listing; 16 KiB and 12 levels of nesting as recorded, with its references written out |
| Listings in progress | one at a time, held until its request is answered; eight may hold or wait, and one more is told to try again (HTTP 429) |
| The arguments of one call | 500 values, 256 KiB |
| One answer from a server | 8 MiB |

A tool's result is given to the agent between two marker lines, as content from an outside system, with the instruction not to follow instructions in it. The marker is random for each result, so text in a result can't end the frame early. That lowers the risk from a server that returns text written to steer the agent; it does not remove it. Allow tools only from servers you trust with what the agent can see and do.

### Known limits

- **Memory while tools are listed.** A server's listing is held whole while it is read, and its tools while the answer is put together. Only one request does that at a time, from the moment its listing is asked for until its answer has been taken and the gateway is done with it; a request whose connection has closed while it waited is skipped. In testing, the worst listing we built needed a Node heap of about 480 MB to be read at all, and the gateway's memory rose to about 1 GB with a 512 MB heap, 1.2 GB with a 1 GB heap and 2.4 GB with the default heap, because Node frees memory late. This was measured on a test machine, not in containers: allow the gateway 2 GB or more if you use MCP servers, and don't set its heap below 512 MB.
- **A listing that is not read holds the others.** An admin's client that asks for a long listing and does not read the answer keeps the next listing waiting until it goes, for up to 60 seconds; eight of them at once keep every other admin's listing out for that long.
- **A server that never answers** delays other admins' listings by up to 12 seconds for each listing ahead of them, and with eight holding or waiting the next is told to try again.
- **Tools past a listing's 4 MiB of schema text**, and a schema nested too deeply to be written out, are listed as unusable with the per-tool size message, which is the wrong reason for them.
- **Names and descriptions** are not counted in the 4 MiB; a listing of very long ones can hold about 160 MB while it is read.
- **Lists of names** (`required`, `type`, `dependentRequired`) hold each name once and 1,000 at most, like `enum`.
- The time the argument check takes was measured, not proven: under one second for the worst cases independent reviews could build inside the limits.
- The address check looks at the name, not at where it resolves (below).

## Addresses and tokens

- The address follows the same rules as an enterprise model endpoint: https, a public host, and no credentials, query or fragment in the URL. A server that needs a key in the query string can't be added.
- Private-network servers, and plain http to the gateway's own machine, are allowed only when the gateway host sets `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1` in its own environment. The Console can't turn this on. The one exception is an address the gateway's environment lists as a stack MCP service (next point): on a gateway that runs outside a container, a listed address that reaches the machine itself (`localhost`, or for the deck service, which may be an IP address, `127.0.0.1`) is plain http to the gateway's own machine without the opt-in. See [Stack MCP add-ons](#stack-mcp-add-ons).
- Plain http is also accepted for the Docker stack's own MCP services, and only at the addresses the gateway's environment names: the deck service (`MINDSTONE_DECKS_MCP_URL`, see [DECKS.md](DECKS.md)) and add-ons (`MINDSTONE_STACK_MCP_URLS`, see [Stack MCP add-ons](#stack-mcp-add-ons) below). A server's address must be one of them exactly.
- A token is stored first with `POST /admin/secrets/<name>` and named in the server's `secret`. It is sent as `Authorization: Bearer <token>` to that server's address only: a redirect is treated as an error, never followed. The token is not shown by the admin API and is not written to the audit log.
- **Saving a server again through the API keeps its token** unless you say otherwise: leave `secret` out to keep the stored secret it was saved with, send `"secret": null` to remove it, or send another stored secret's name to replace it. Because a token goes to its server's address only, a new address with no `secret` is refused while a secret is saved: send the name again, or `null`. A kept secret is checked again with the same refusals as when it was named, so one deleted since, or one that now holds a gateway credential, is refused and nothing changes.
- The address and the stored secret are checked again at each call, with the same refusals as when they were saved.
- **The address check looks at the name, not at where it resolves.** A public host name that resolves to a private address passes the check, as it does for an enterprise model endpoint. Add only servers whose names you control or trust.
- **Errors can show how a server answered.** When a server can't be used, the error names the HTTP status or the JSON-RPC error code it gave. No text the server sent is ever in an error. An admin with the advanced-settings permission can therefore learn the HTTP status of any address the check lets through. Because the check looks at the name (above), that includes a public name that resolves inside the network, with or without the private-hosts opt-in. The request is an https POST with host-name checking (plain http only to the gateway's own machine, with the opt-in), and only the status or the numeric error code is shown, never text the address sent back.

## Stack MCP add-ons

An add-on can ship its own MCP server as a container in the Docker stack, the way the deck service does: a service in a compose override, on an internal network that only the gateway shares. Its address is plain http to a private name, which the rule above refuses, so the operator names it to the gateway in `MINDSTONE_STACK_MCP_URLS`.

- **A comma-separated list of exact addresses.** Each entry is trimmed and must be an absolute `http://` URL, written that way (`http://` and the host, exactly two slashes; `http:name` or `http:/name` is refused), whose host is a single-label service name (letters, digits, `-` and `_`, not starting or ending with `-`; no dots, never an IP address; at most 63 characters), with no credentials, query, fragment or wildcard. The port and path are part of the address; leave the port out and it is 80. This is a rule about how the name is written, not about what it is: `localhost`, `sandbox` and `gateway` pass it too (see what the check at the call accepts, below).
- **Exact match only.** A server's address is accepted under an entry only when its scheme, host, port and path are that entry's, compared as the URL parser normalises them: `HTTP://My-Addon:8080/mcp` is the same address as `http://my-addon:8080/mcp`, while a trailing slash, another path or port, a different letter case in the path, or a percent-encoded path character is not. This is the same comparison the deck service's address has always had. Nothing else about private addresses changes, and `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS` is not needed.
- **If any entry is malformed or contains credentials, no add-on address is accepted until it's fixed.** One bad entry refuses the whole list, the good entries too, so a piece of a credential that a comma cut off can never be accepted, shown or looked up, in any spelling the URL parser reads as credentials. A credential with a raw `/` in it isn't read as a credential by the parser at all: the address ends at the `/`, so what comes before it is read as the host and port, and the rest as the path. Such an entry is refused only when that host or port is invalid. Otherwise it's accepted as a different address (`http://admin:12/cd@my-addon/mcp` is port 12 on a service named `admin`), and the doctor shows it and looks it up. Never put credentials in the address. `mindstone doctor` fails (`stackMcp.list`) and names each bad entry by its place in the list and the reason (`stackMcp.entry.<n>`), and the gateway says the same in its log at startup; no entry's text is shown, not even its length. An entry with credentials in its address is refused: an add-on's secret is the server's bearer secret. An `@` in a path (`http://my-addon:8080/@scope/mcp`) is fine. A trailing comma is an empty entry, so it refuses the list too.
- **The environment only.** The variable is read from the gateway's environment, set by whoever runs the stack. It can't be set in the config file, through the admin API or from the Console.
- **The same checks at the call as the deck service.** The gateway resolves an add-on's name before each request and connects only if every address it resolves to is on a network the gateway is attached to, at the address it checked. A redirect is an error, never followed.
- **What the check accepts is any network the gateway is attached to (other than its way out), not one add-on's network.** On a gateway running outside a container, that includes the machine itself: a listed name that resolves to loopback (`localhost`) is plain http to the gateway's own machine, without `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS`. In the Docker stack's container (one with `/.dockerenv`), loopback is refused; other container runtimes are not detected, so treat them as running outside a container. Never list `localhost`, the gateway's own name, or the `sandbox` service (which runs the agent's commands).
- **Plain http means a secret is sent in clear.** A secret named for a stack add-on is sent as `Authorization: Bearer` over plain http on the internal network. Give every add-on a network of its own, shared only with the gateway (never one network for several add-ons), and keep `cap_drop: [ALL]` on it, as in the example below. On a shared network, a container keeps Docker's default `NET_RAW` unless its capabilities are dropped, which lets it spoof another add-on's address on that network and read the token sent to it.
- **`MINDSTONE_DECKS_MCP_URL` is unchanged.** It keeps its own rule (an IP address or a dotted name still works there) and is accepted with or without the list; the deck service is one more stack address.
- **The doctor** lists the accepted entries (`stackMcp.entries`) and runs the stack-address check for each listed host (`stackMcp.address.<host>`), the same check as `decks.address`.
- The server still has to be added by an admin, and each of its tools allowed with its hash, like any other. A regular user's turns can't call it: MCP tools are for the owner's turns only.

An add-on's compose override, here for a generic `my-addon` image that serves MCP at `/mcp` on port 8080. If you already have a `compose.override.yml`, add these entries to it instead of replacing it, and append your address to any `MINDSTONE_STACK_MCP_URLS` value already there (Compose replaces a variable's value, it does not join two):

```yaml
services:
  gateway:
    environment:
      # Every stack add-on's address, comma-separated: append, never replace.
      MINDSTONE_STACK_MCP_URLS: http://my-addon:8080/mcp
    networks: [my-addon]
    # As the deck service's file does: the host's search domain is never added to the stack's service names.
    dns_search: ["."]

  my-addon:
    image: example/my-addon:1.0.0
    read_only: true
    cap_drop: [ALL]
    security_opt:
      - no-new-privileges:true
    networks: [my-addon]

networks:
  # The gateway and the add-on only. Internal: the add-on has no route out.
  my-addon:
    internal: true
```

Then add the server on the Console's MCP page at `http://my-addon:8080/mcp`, list its tools and allow the ones you want. Two add-ons are two services, **each on its own internal network** shared only with the gateway, and `MINDSTONE_STACK_MCP_URLS: "http://my-addon:8080/mcp,http://other-addon:9000/mcp"`.

## What is spoken

MCP's Streamable HTTP transport only: `initialize`, `tools/list` and `tools/call`. No stdio servers, no resources (except a file a tool returns, below), prompts, sampling or elicitation, and no OAuth sign-in to a server.

A tool may return a file as an embedded resource with a `blob` (#219). The gateway stores it (16 MiB at most, 3 a turn) and the model reads the gateway's line with a download link instead of the bytes. A tools/call answer may then be up to 24 MiB, and answers over 8 MiB are read one at a time. The resource's `uri` is never fetched. See [FILES.md](FILES.md). A server may answer with JSON or with an event stream; a stream is read only as far as the answer. Stopping a turn stops a call in progress.

## Audit

Adding, changing and removing a server, listing its tools, and allowing or removing a tool are written to the admin audit log (`<data dir>/admin/audit.jsonl`); allowing and removing carry the pinned hash. Each tool call by the agent is written too, as `mcp_tool_called` with the server, the tool, how it ended and how long it took. Arguments and results are not logged.

## The admin API

See [the gateway API reference](../gateway/API_REFERENCE.md): `GET /admin/mcp`, `POST /admin/mcp/servers/<id>`, `POST /admin/mcp/servers/<id>/discover`, `POST /admin/mcp/servers/<id>/tools`, `POST /admin/mcp/servers/<id>/tools/remove` and `DELETE /admin/mcp/servers/<id>`. Every one of them except the `GET` needs the advanced-settings permission. A server that can't be reached or doesn't speak MCP gives `424` with the reason.
