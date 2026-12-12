# Deploying the stack for other people

`install-stack.sh` sets up the whole stack (the gateway, the MindStone Console and MongoDB) on one Docker host, as described in the README's [path A](../../README.md#a-the-whole-stack-in-docker). This page covers what changes when other people use it over the network: which code to install, HTTPS, accounts, branding and a cloud model provider.

## 1. Choose the code

**From GitHub, pinned.** Give both versions explicitly so a later re-run doesn't move to a newer `main`:

```bash
curl -fsSL https://raw.githubusercontent.com/MindStone-Agent/MindStone-Agent/main/install-stack.sh | \
  bash -s -- --ref <tag or commit> --console-ref <tag or commit> --admin-email <admin email>
```

**From a fork or a private copy.** Clone both repositories with your own git credentials, then run the installer from your MindStone-Agent checkout and point it at both:

```bash
git clone <your MindStone-Agent repository> MindStone-Agent
git clone <your mindstone-console repository> mindstone-console
cd MindStone-Agent
./install-stack.sh --source . --console-source ../mindstone-console --admin-email <admin email>
```

With `--source` and `--console-source` the images are built from the checkouts as they are (uncommitted changes included), and the compose file and the Console's config come from them too, not from GitHub. The installer prints each checkout's commit. It keeps both paths in `<install dir>/.env`, so updating is `git pull` in each checkout followed by `./install-stack.sh` again. `--from-github` goes back to building from GitHub. A checkout's path may hold only letters, digits and `. _ / @ + -`.

On Windows, the PowerShell installer takes the same choices as `-Source`, `-ConsoleSource` and `-FromGitHub` (Docker Desktop and Git for Windows installed; see the README's [path A6](../../README.md#a6-windows-powershell)):

```powershell
git clone <your MindStone-Agent repository> MindStone-Agent
git clone <your mindstone-console repository> mindstone-console
Set-Location MindStone-Agent
powershell -ExecutionPolicy Bypass -File .\install-stack.ps1 -Source . -ConsoleSource ..\mindstone-console -AdminEmail <admin email>
```

A single private repository with MindStone-Agent at its root and the Console in a `console` folder installs with `-Source . -ConsoleSource .\console`. On Windows a checkout's path may also hold spaces, and a MindStone-Agent checkout with CRLF line endings is refused with the commands that fix it.

Run from a checkout without `--source` (or `-Source`), the installer still installs from GitHub: its log names the repository it builds (`github.com/MindStone-Agent/MindStone-Agent at main`) and warns that this checkout isn't it.

## 2. Install without prompts

`--admin-email` creates the Console admin without asking anything. The password is generated into `<install dir>/admin-password` (mode 600) and never printed. Sign in, change it if you like, and delete the file. The install folder is `~/.mindstone-stack` unless `--dir` says otherwise.

## 3. Serve it over HTTPS

Both ports are published on `127.0.0.1` only: the Console on 3080 and the gateway on 19789 by default (the installer's summary, and `CONSOLE_PORT` and `MINDSTONE_GATEWAY_PORT` in `<install dir>/.env`, say which ports this install uses; use the Console's in place of 3080 below). Put a reverse proxy with TLS on the same host in front of the Console, and leave the gateway port unexposed. The Console reaches the gateway over the stack's own network, and the host port is only there for the CLI and checks.

**HTTPS is needed to sign in.** The Console runs in production mode, so its session cookies are marked `Secure` unless `DOMAIN_SERVER` is a localhost address. Browsers drop `Secure` cookies on plain HTTP at any address other than localhost, so sign-in fails without an error message. For a short plain-HTTP trial on a private network only, set `SESSION_COOKIE_SECURE=false` in `console.env`.

Set the public address in `<install dir>/console.env`:

```bash
DOMAIN_CLIENT=https://console.example.com
DOMAIN_SERVER=https://console.example.com
```

The Console uses these for links and redirects, and `DOMAIN_CLIENT` sets the base path when it is served under a sub-path. `TRUST_PROXY` defaults to `1`, which trusts one proxy hop; raise it if more proxies sit in front.

Caddy obtains the certificate itself:

```
console.example.com {
    reverse_proxy 127.0.0.1:3080
}
```

With nginx, turn buffering off, or replies stop streaming and arrive all at once (the Console also sends `X-Accel-Buffering: no` on its streams):

```nginx
location / {
    proxy_pass http://127.0.0.1:3080;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_buffering off;
    proxy_read_timeout 600s;
    client_max_body_size 50m;
}
```

After editing `console.env`, apply it with `cd <install dir> && docker compose up -d`. Compose recreates the Console with the new settings, and a plain restart doesn't pick them up.

## 4. Accounts

There is no sign-up page: an Admin makes every account. The installer creates the first Admin.

**On the Users page** (MindStone > Users, with MindStone Console 0.2.3-beta or later), an Admin:
- adds a person as an Admin or a User, with a temporary password shown once or a password the Admin types; either way they choose their own at their first sign-in, so no Admin keeps a way into their account;
- edits a name, email, username or role, and resets a password (not for an account that signs in with single sign-on: its password stays with that provider);
- disables an account, which signs it out everywhere at once, blocks sign-in, its agent API keys and its shared links, and holds its scheduled chats until it is enabled again;
- deletes an account and everything it owns, after typing its email.

Disabling is the usual way to remove someone: it keeps what they made, and it can be undone. Every change is listed on the page with who made it.

Nobody deletes their own account: the installers set `ALLOW_ACCOUNT_DELETION=false` in `console.env` (when it isn't set already), for Admins too, so Settings shows no Delete account. An Admin removes accounts on the Users page.

**From the command line**, for scripts:

```bash
cd <install dir> && docker compose exec console npm run create-user
```

It asks for the email, name, username and password. Or give them as arguments: `npm run create-user -- <email> "<name>" <username> --email-verified=true`, and it asks only for the password. The account is a User (only the very first account is an Admin), and it appears in the Users page's list of changes like the others.

The Console refuses its register API whatever `ALLOW_REGISTRATION` says, so leave it `false`. Leave `ALLOW_ACCOUNT_DELETION=false` too.

## 5. Branding

The Console reads its brand from its environment at runtime, so a stock image takes a brand with no rebuild. Put these in `<install dir>/console.env`, then run `docker compose up -d`:

| Setting | What it does |
|---|---|
| `APP_TITLE` | The product name: the page title and the sign-in page |
| `CUSTOM_FOOTER` | The footer text (Markdown links allowed) |
| `BRAND_LOGO_URL` | The logo on the sign-in pages: an `https://` URL, or a path on the Console's own server starting with `/` (a path needs the file in the image or a mounted volume, so a stock image usually takes a URL) |
| `BRAND_FAVICON_URL` | The favicon, with the same rules |
| `REACT_APP_THEME_<TOKEN>` | A color as three numbers from 0 to 255, such as `REACT_APP_THEME_ACCENT_PRIMARY="16 94 140"` |

The color tokens that matter most are `ACCENT_PRIMARY` and `ACCENT_PRIMARY_HOVER` (accents), `LINK` (links) and `SURFACE_SUBMIT` and `SURFACE_SUBMIT_HOVER` (buttons). Any token the Console's theme defines can be set the same way (the list is in `packages/client/src/theme/types` in mindstone-console). The same colors apply in light and dark mode, so set accent tokens: a surface or text color would also apply in dark mode. Each person's own light or dark choice is kept. A value that isn't three numbers, or a logo URL that isn't `https://` or same-origin, is ignored, with a warning in the Console's log (`docker compose logs console`). Remove a setting and run `docker compose up -d` to go back to the default.

In `console.env` the installer fills in empty secrets and sets only the gateway's address and token; it never replaces other values, so the brand survives updates.

## 6. A cloud model provider

Guided setup's provider step offers the enterprise endpoints as well as Ollama. The same endpoints can be added later under **Model providers**, which needs **Advanced settings** turned on from the settings page. For Azure, choose **Azure OpenAI in Microsoft Foundry** and fill in:

- **Endpoint:** `https://<resource>.openai.azure.com`, or a Microsoft Foundry or API Management address ending in `/openai/v1`;
- **Deployment names:** your model deployments, one per line or separated by commas;
- **API version:** empty for the v1 API;
- **API key:** stored on the gateway and sent only to the endpoint.

Memory needs an embedding model. With an Azure endpoint, an embedding deployment (such as `text-embedding-3-small`) can serve it, so no Ollama is needed. Without one, run Ollama in the stack with `--with-ollama` and let guided setup download the embedding model.

If you use MCP servers ([MCP.md](MCP.md)) and cap the gateway container's memory, leave it 2 GB or more: listing a server's tools holds the answer in memory while it is read. The stock compose file sets no limit.

## 7. Web search and other tools (MCP)

**Built in:** the owner's turns can read a public page with `web_fetch` from a fresh install, and search with `web_search` once a search provider (SearXNG or a Brave key) is set. Settings has the switch to turn them off. See [WEB_TOOLS.md](WEB_TOOLS.md).

The agent gets other outside tools from MCP servers the admin adds. Nothing is set up on a fresh install. Only the owner's turns get these tools, which in the Console means a signed-in admin's chats; regular users' chats get none. The full guide is [MCP.md](MCP.md).

Web search through an MCP server instead, with no key needed:
1. Turn on **Advanced settings** on the settings page.
2. Open **MCP servers** (`/mindstone/mcp`). Add a server named `exa` at `https://mcp.exa.ai/mcp`, and leave **Token (optional)** empty.
3. Its tools are listed under it. Allow **web_search_exa** (and **web_fetch_exa** to read a page).
4. In a new chat, ask something current. The agent searches and cites its sources.

Exa's keyless use has a free rate limit. With your own Exa key, Exa expects an `x-api-key` header, which the MCP page doesn't set yet, so keyless is the supported path for now. Tavily (`https://mcp.tavily.com/mcp/`) accepts its key in the `Authorization` header, which is how the page's Token field sends it (as a bearer token).

The server is reached from the gateway's host, so the host needs outbound HTTPS to it. Inside a network that blocks it, use an internal MCP server instead. Private addresses need `MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1` on the gateway; see MCP.md.

Give an internal server, or an internal model endpoint, by its fully qualified name (`mcp.corp.example.com`, not `mcp`). The gateway's DNS search domain is pinned, so the host's search domain is never added to a name the gateway looks up: a bare short name that only that search domain would complete is no longer completed by the gateway's resolver. The stack's own names (`sandbox`, `ollama` with `--with-ollama`, `decks` with the deck service) and `host.docker.internal` work as before. The same goes for `--ollama-url`: an Ollama on another machine is given by its fully qualified name or its address. If your `compose.override.yml` sets `dns_search` for the gateway, Compose adds it to the pinned `["."]`, so leave it out.

## 8. Data and backups

Everything the stack keeps is in the install folder (secrets in `gateway.env`, `console.env` and `search.env`, the Console's database, uploads and logs in `data/`, and `console-src`, the Console's source at its ref, which the next run fetches again) and in the Docker volumes named `<project>_*` (the gateway's config, memory and transcripts). Back up both. `--uninstall` stops the stack and keeps all of it. The README's [Docker](../../README.md#docker) section lists each volume.

**Signed identity.** `console.env` holds the Console's signing key (`MINDSTONE_IDENTITY_SIGNING_KEY`), which lets whoever has it act as any user of this install's Console: treat a backup of `console.env` like the admin credential. The gateway holds only its public key (`MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS` in `gateway.env`, set into its config at each start). The installer sets both up only when the Console it builds signs and the gateway verifies; with an older Console it says so, and the gateway trusts forwarded identity as before until the Console is updated. To replace the key (a new host, a leaked backup), delete its line from `console.env` and run the installer again: see the README's [A5](../../README.md#a5-update-restart-stop-and-uninstall). On two hosts (not the stack's layout), keep both clocks on NTP: see [SIGNED_IDENTITY.md](../gateway/SIGNED_IDENTITY.md), section 9.

**Updates.** The host updater is on by default on macOS and Linux (`--without-updater` turns it off, and the choice is remembered). It never acts on its own: it only applies an Admin's request from the Console's Updates card. Before each update it backs up the settings, secrets, the gateway's volumes and the Console's database into `backups/` in the install folder, keeping the newest 5. On Linux it needs lingering to run while its user is logged out: the installer turns it on when it can and says so, or says how. See [UPDATES.md](UPDATES.md).
