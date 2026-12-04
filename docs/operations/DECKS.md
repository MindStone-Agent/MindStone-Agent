# The deck service

An optional service for the Docker stack that lets the agent build PowerPoint decks. It is an MCP
server with one tool, `build_deck`: the agent gives it a title and a list of slides, and gets a
`.pptx` back, built on your slide master when you give it one.

It is off unless you add it. Nothing about the stack changes until you do.

## What it is

- **A container of its own** (`decks/Dockerfile`): Python 3.13 and python-pptx, every package
  pinned by version and hash, the base image pinned by digest.
- **On a network of its own**, internal, with only the gateway on it. The deck service has no
  route to the internet, to the host or to the stack's other services, and makes no outbound
  connection.
- **Locked down like the sandbox:** uid 1000, read-only root, no capabilities, no new privileges,
  limits on memory, CPU and processes. It has no secrets and no Docker socket.
- **No files kept.** A deck is built in memory and returned in the tool's answer. The gateway
  keeps it and gives the person a download link ([FILES.md](FILES.md)).
- **No request log.** The server does not log what a deck says.

## Turning it on

1. In the stack's folder, add the deck service to the stack's own settings. Use one of:
   - **No `compose.override.yml` yet:** copy `deploy/docker/compose.decks.yml` there under the
     name `compose.override.yml`.
   - **You already have a `compose.override.yml`:** do not replace it. Add the `decks` service,
     the `decks` network, and the gateway's `MINDSTONE_DECKS_MCP_URL` and `decks` network entry
     from `compose.decks.yml` to the file you have.
   The installers use `compose.override.yml` and never overwrite it. If you run Compose yourself,
   the file also works as a third file as it is:
   `docker compose -f compose.yml -f compose.override.yml -f compose.decks.yml up -d --build`
   (leave out the middle one if you have none).
2. Run the install command again. It builds the `decks` image and starts the service.
3. In the Console, with advanced settings on, open the MCP page and add a server:
   - address `http://decks:8080/mcp`
   - no token (see "The address" below).
4. List its tools and allow `build_deck`.

From then on the owner's turns can call it. A regular user's turns can't: MCP tools are for the
owner's turns only ([MCP.md](MCP.md)).

To turn it off, remove the server on the MCP page, take the file's entries out of
`compose.override.yml`, and run the install command again.

## The address

The gateway accepts an MCP server only at an `https` address on a public host. The deck service is
plain `http` on a private name, so the stack names it to the gateway in one place: the environment
variable `MINDSTONE_DECKS_MCP_URL`, which `compose.decks.yml` sets to `http://decks:8080/mcp`.

- The gateway accepts a plain-http, private MCP address only when it is that URL exactly: scheme,
  host, port and path. Any other private or plain-http address is refused as before.
- The variable is read from the gateway's environment. It can't be set in the config file or
  through the admin API.
- The server still has to be added by an admin, and its tool allowed with its hash, like any
  other. Nothing is allowed for you.
- Redirects are not followed, as for every MCP server.

The service can require a bearer token (`DECKS_TOKEN_FILE`, a file holding it), but the override
file does not set one: on a network with only the gateway on it, the network is the boundary.

## A brand pack

Without a brand pack the decks are plain: python-pptx's blank presentation at 16:9. To build on
your own slide master, put a folder named `brand` beside `compose.override.yml`, holding:

- your master as a `.pptx` (a `.potx` has to be saved as `.pptx` first);
- `brand.json`:

```json
{
  "template": "master.pptx",
  "layouts": {
    "title": "Title Slide",
    "bullets": "Title and Content",
    "section": "Section Header",
    "two_column": "Two Content",
    "table": "Title Only"
  },
  "font": "Montserrat"
}
```

- `template`: the file's name. It must be in the `brand` folder.
- `layouts`: for each kind of slide, the name of the layout in your master to use. A kind you
  leave out uses the layout of that standard name if the master has one. A name the master does
  not have is an error when a deck asks for that kind.
- `font`: applied to the text the service writes. Leave it out to keep the master's fonts.
- `keep_template_slides`: `true` keeps the slides the master file already holds, ahead of the
  deck's. Left out, they are dropped.

The folder is mounted read-only. The service reads it when it starts: restart the `decks` service
after changing it. A brand pack that is wrong (a template that is not there, a layout kind that
does not exist) stops the service from starting, and its log says why.

## What a deck can hold

| Limit | Value |
|---|---|
| Slides | 40 |
| Lines on a bullets slide, or in a column | 12 |
| A title | 200 characters |
| A line, a subtitle | 600 characters |
| Speaker notes on a slide | 4,000 characters |
| A table | 8 columns by 20 rows, 200 characters a cell |
| The request | 512 KiB |
| The finished file | 12 MB |

Kinds of slide: `title` (title and subtitle), `section` (a divider), `bullets` (title and lines),
`two_column` (title and two lists), `table` (title, column headings, rows). There are no pictures
or charts yet.

A deck past a limit is not built; the agent is told which limit and can try again. One deck is
built at a time.

The gateway's own limits apply on top ([MCP.md](MCP.md), [FILES.md](FILES.md)): a tool call has
30 seconds, its arguments at most 500 values, and a file kept from an answer at most 16 MiB.

## Checking it

`npm run smoke:decks` runs the builder, the server and the gateway's address rule on this machine
(it needs `python3`, and installs python-pptx into `decks/.venv`). It does not build the image.
