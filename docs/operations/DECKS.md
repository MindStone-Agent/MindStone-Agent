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
- **No files kept.** A deck is built in memory and returned in the tool's answer, at most 16 MiB.
  The gateway keeps it and gives the person a download link ([FILES.md](FILES.md)).
- **No request log.** The server does not log what a deck says.

## Turning it on

1. In the stack's folder, add the deck service to the stack's own settings. Use one of:
   - **No `compose.override.yml` yet:** copy `deploy/docker/compose.decks.yml` there under the
     name `compose.override.yml`.
   - **You already have a `compose.override.yml`:** do not replace it. Add the `decks` service,
     the `decks` network, and the gateway's three entries (`MINDSTONE_DECKS_MCP_URL`, the `decks`
     network and `dns_search: ["."]`) from `compose.decks.yml` to the file you have. If yours
     already sets `dns_search` for the gateway, replace that with `["."]`: Compose adds the two
     lists together (see "The address").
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
- The deck service is one stack MCP address. Other add-ons that ship an MCP container the same way
  are listed in `MINDSTONE_STACK_MCP_URLS`, under the same exact-match rule; the deck service's
  variable works with or without that list. See [MCP.md](MCP.md#stack-mcp-add-ons).
- The gateway only connects to the deck service on its own networks: before each call to that
  address it resolves it, and every address must be on one of the gateway's own stack networks (a
  network it is attached to that isn't its default route, and not that network's gateway address
  or the gateway's own); the call goes to that checked address. Otherwise the call is refused, the gateway logs "the deck
  service address resolves off the stack network: refusing", and `mindstone doctor` fails
  `decks.address`.
- The file pins the gateway's DNS search domain (`dns_search: ["."]`), so the host's search
  domain is never added to the stack's service names. One effect: a model or MCP address the gateway
  reaches by a bare short name that only your host's search domain completes no longer resolves;
  use the fully qualified name.

The service can require a bearer token (`DECKS_TOKEN_FILE`, a file holding it), but the override
file does not set one. With none, anything that runs in the gateway's container can call the deck
service without a token, as the gateway does; nothing else on the stack can reach it. If anything
untrusted runs in the gateway's container, set a token: put it in a file the service can read,
point `DECKS_TOKEN_FILE` at it, and store the same value as the server's secret on the MCP page.

## A brand pack

Without a brand pack the decks are plain: python-pptx's blank presentation at 16:9. To build on
your own slide master, put a folder named `brand` beside `compose.override.yml`, holding:

- your master as a `.pptx` (a `.potx` has to be saved as `.pptx` first);
- files the service can read: it runs as uid 1000, so make the folder and files readable by that
  user or by all. A folder it can't read stops the start, and so does a `brand.json` that is a
  link to a file outside the folder (only the folder is mounted), so put the files themselves there;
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
- `layouts`: for each kind of slide, the name of the layout in your master to use (with no
  `template`, one of python-pptx's own: Title Slide, Title and Content, Section Header, Two
  Content, Title Only). A kind you
  leave out uses the layout of that standard name if the master has one, and otherwise the
  master's first layout that has a title. A name the master does not have is an error when a deck
  asks for that kind. Layouts are found on every slide master in the file, in order: when two slide masters have a
  layout of the same name, the first slide master's is used (within one slide master, the later
  layout of a name is used, as before). So a file with title layouts on one slide master and content layouts on another
  works.
- `font`: applied to the text the service writes. Leave it out to keep the master's fonts.
- `keep_template_slides`: `true` keeps the slides the master file already holds, ahead of the
  deck's, and the deck's slides join the master's last section if it has sections. Left out,
  they are dropped, with everything that points at them: custom shows (and a slide show set to
  one), sections, outline-view entries, and jump-to-slide links on the master or its layouts.

The master must be a plain presentation: a macro-enabled file, a show or a template under a
`.pptx` name is refused. So is one that links to a picture or object at an outside address, which
PowerPoint would fetch when a deck is opened; embed it instead. Ordinary web links are fine.

A deck's file properties are its own: author and last editor "MindStone", the deck's title, and
the time it was built. The master's author, dates, preview picture, company, slide titles, custom
properties and sensitivity labels, change and revision history, and the list of people who edited
or commented on it do not carry over. With `keep_template_slides`, comments on the kept slides
stay, and when there are any, so does the master's list of comment authors. If the master's notes page has no text area, speaker notes have nowhere to go and
are left out.

The folder is mounted read-only. The service checks it when it starts, by building a test deck of
every kind on it, so restart the `decks` service after changing it. A brand pack that is wrong (a
template that is not there or can't be opened, a layout name the template does not have, a
template refused above, a folder the service can't read) stops the service from starting, and its
log says why.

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
| The finished file | 16 MiB |

Kinds of slide: `title` (title and subtitle), `section` (a divider), `bullets` (title and lines),
`two_column` (title and two lists), `table` (title, column headings, rows). There are no pictures
or charts yet.

A deck past a limit is not built; the agent is told which limit and can try again. One deck is
built at a time. The service takes one request a connection and at most 32 connections at once,
and closes any connection after 60 seconds. Text a slide can't hold (control characters, and the code points XML forbids) is
dropped.

The gateway's own limits apply on top ([MCP.md](MCP.md), [FILES.md](FILES.md)): a tool call has
30 seconds, and its arguments at most 500 values and 256 KiB. Every slide, field, list, line and
cell counts as a value, so a single call can't fill every limit in the table: a long deck needs
short slides. The tool's description tells the agent so. A file kept from an answer is at most
16 MiB.

If the service itself fails while building, the agent is told the deck was not built and to have an
admin check the service's log, which names the kind of failure and nothing of what the deck said.

## Checking it

`npm run smoke:decks` runs the builder, the server, the gateway's address rule and an owner turn's
call through it on this machine (it needs `python3`, and installs python-pptx into `decks/.venv`).
It does not build the image.

Changing the tool's description or schema in `decks/server.py` changes the hash an admin allowed:
after such an update, list the server's tools again on the MCP page and allow `build_deck` anew.
