# Sandboxed shell

With the sandbox on, the agent's shell and file tools (Pi's `bash`, `read`, `write` and `edit`) run in a separate container, not in the gateway (#218). That container has no secrets, a read-only root, no Linux capabilities and limits on memory, CPU and processes. Its only network is HTTP and HTTPS, through a proxy, to the domains the owner has approved (#220); with none approved, which is the default, it reaches nothing outside the stack. It ships in the Docker stack (`deploy/docker/compose.yml`) and is **off until an admin turns it on**.

Without it, enabling built-in tools on gateway turns (`routing.pi.gatewayBuiltinTools`) runs them inside the gateway container. That container holds the Pi provider logins, MindStone's stored secrets and its config, and the commands inherit its environment.

## Turning it on

1. Run the Docker stack from this version or later. A re-run of `install-stack.sh` (or `install-stack.ps1`) adds the `sandbox` service, its network and its three volumes (`sandbox-token`, `egress-config` and, since #403, `skill-files`).
2. In the Console, the Admin opens MindStone settings and sets **Shell tools for the agent** to **In the sandbox (recommended)**. It needs the advanced-settings permission. This writes `{ "sandbox": { "enabled": true } }` and removes `routing.pi.gatewayBuiltinTools`, so the Admin's turns get all four tools in the sandbox (the same switch is `PUT /admin/tools/shell` with `{ "mode": "sandbox" }`; see [Shell tools for the agent](#shell-tools-for-the-agent) below).

3. Check it with `docker compose exec gateway ./scripts/mindstone doctor`:
   - `sandbox.token` should pass;
   - `sandbox.address` should pass: the sandbox's address is on the gateway's own network;
   - `sandbox.tools` lists the tools that run there.

## Shell tools for the agent

The Admin chooses where the agent's shell and file tools run, with one setting on the Console's MindStone settings page. Only an Admin sees it, and changing it needs the advanced-settings permission. Each change is recorded in the admin audit log (`shell_tools_changed`, with the setting before and after).

| Setting | What the agent gets | What it writes |
|---|---|---|
| **Off** | No shell or file tools in the Console or on channels. | `sandbox.enabled` false, `routing.pi.gatewayBuiltinTools` `[]` |
| **In the sandbox** (recommended) | `bash`, `read`, `write` and `edit` in the sandbox container. To let it reach a website, approve the domain on the Approvals page. Only on the Docker stack, which includes the sandbox. | `sandbox.enabled` true, `routing.pi.gatewayBuiltinTools` removed |
| **On the server** (unsandboxed) | The same four tools, run on the gateway as the gateway user, with the server's files, network and stored secrets within reach. A channel's `toolSenders` get them too, and a message from a channel can reach them. | `sandbox.enabled` false, `routing.pi.gatewayBuiltinTools` all four |

The change applies from the next message; no restart is needed. A config set by hand to a partial list (for example `["bash"]`) shows as **Custom** until the Admin picks one of the three. The terminal chat's own setting, `routing.pi.builtinTools`, isn't changed.

In the sandbox, shell tools are for the Admin's chats only. On the server, a chat-app channel's `toolSenders` (if any are set) get them too. A User of the Console gets none in any setting; shell tools for each User, each with a sandbox of its own, are part of the multi-user design.

**After updating from 0.1.x or 0.2.x.** Before 0.3, `routing.pi.builtinTools` also gave the Console its shell tools. Since 0.3 it covers the terminal chat only, and the Console reads `routing.pi.gatewayBuiltinTools`. An install that only ever set `builtinTools` has no shell tools in the Console after the update. `mindstone doctor` warns about it (`piSession.localBuiltinTools`) and says how to turn them back on: pick a Shell tools setting in the Console, or set `routing.pi.gatewayBuiltinTools`. Nothing is turned back on automatically.

## Who gets it, and which tools

- **The Admin's turns through the gateway** get the sandbox: the Console as a signed-in Admin, WebChat, the OpenAI-compatible API, and the Admin's turns on channels.
- **The tools** are the names in `routing.pi.gatewayBuiltinTools`, or all four (`read`, `bash`, `edit`, `write`) when that setting is unset. Set it to `["bash"]`, for example, to offer only the shell, or to `[]` for none.
- **Every other gateway turn** gets no built-in tools while the sandbox is on: other senders, a channel's `toolSenders` and App Engine runs. The sandbox's folders belong to the Admin.
- **The terminal chat** (`mindstone chat`, the TUI) is not affected. It keeps `routing.pi.builtinTools`, which runs on the machine it runs on.

## What the sandbox can and can't reach

| | |
|---|---|
| Network | **Only the approved domains, through the egress proxy, and no other container but the gateway and the proxy.** It sits only on the stack's `sandbox` network, which is `internal: true`: no route to the internet, the host or the Console and databases. Its commands are given `HTTP_PROXY` and `HTTPS_PROXY` for the egress proxy, which lets through only the domains in `sandbox.egress.allow` (see [Letting it reach a domain](#letting-it-reach-a-domain)). Anything else, and every outside DNS lookup, fails. The gateway is on that network too, so a command can reach the gateway's port. There it gets `/health` (which shows the gateway's runtime paths) and WebChat's page without a token; everything else needs the gateway token, which the sandbox doesn't have. Use Docker Engine 26.0, 25.0.5 or 23.0.11 or newer: older engines forward outside DNS queries from internal networks (CVE-2024-29018). |
| The gateway's files | **None, except installed skills' files, read-only at `/skills`** (#403, see [Skill files](#skill-files)). Provider logins, stored secrets, config, memory and transcripts are in the gateway's volumes, which the sandbox doesn't mount. |
| The gateway's environment | **None.** A command gets a fixed environment, not the gateway's or the exec server's: `PATH` (with the install folders first, see [Installing packages](#installing-packages)), `HOME=/workspace`, `LANG`, `TERM`, `TMPDIR`, `PIP_BREAK_SYSTEM_PACKAGES=1` and `NPM_CONFIG_PREFIX=/workspace/.npm-global`, and with the egress proxy `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` (each also in lower case). |
| Writable paths | `/workspace` (1 GB, `MINDSTONE_SANDBOX_WORKSPACE_SIZE`) and `/tmp` (512 MB). Both are in memory, counted against the sandbox's memory limit, so a command can't fill the disk the rest of the stack writes to. The root is read-only, and so is `/skills`. Both are `nosuid` and `nodev`. Programs can run from `/workspace`, which is where installs go; `/tmp` is `noexec` (#309). |
| Privileges | uid 1000, `cap_drop: ALL`, `no-new-privileges`, never privileged. No container in the stack mounts the Docker socket. |
| Limits | 512 processes, 2 GB of memory, 2 CPUs (`MINDSTONE_SANDBOX_PIDS`, `MINDSTONE_SANDBOX_MEMORY`, `MINDSTONE_SANDBOX_CPUS` in the stack's `.env`). A command times out after `sandbox.commandTimeoutSeconds` (default 300) unless the model asks for another value; the sandbox caps it at 1800. |
| Image | `sandbox/Dockerfile`, based on `node:24.21.0-bookworm-slim` pinned by digest, with bash, coreutils, curl, git, jq, python3 with pip and venv, ripgrep and zip tools, and Node.js with npm. |

The gateway reaches the sandbox's exec server (`sandbox/server.mjs`) at `http://sandbox:8080`. It authenticates with a token the gateway's entrypoint generates once into the `sandbox-token` volume, which the sandbox mounts read-only.
- **Where these settings come from:** the address and the token file are read from the gateway's environment only (`MINDSTONE_SANDBOX_URL`, `MINDSTONE_SANDBOX_TOKEN_FILE`; the stack sets both), never from the config. A config setting could otherwise send any file the gateway can read to any address, as the token.
- **What the token protects:** it keeps other containers out. The container itself is the isolation boundary. Commands run as the same user as the exec server, so a command can read the token, but all it opens is that same server.

## Installing packages

Once the owner approves a package index (`pypi.org` and `files.pythonhosted.org` for pip, `registry.npmjs.org` for npm), installs work and what they install runs by name (#309):

- `pip install <package>` installs into the user site, `~/.local` under `/workspace`, because the system site is on the read-only root. Debian's "externally managed environment" refusal is lifted for that reason (`PIP_BREAK_SYSTEM_PACKAGES=1`). Its programs are in `~/.local/bin`, which is on `PATH`.
- `python3 -m venv <folder>` works too; use the venv's own `pip` and programs.
- `npm install <package>` in a project folder, then `npx <program>`.
- `npm install -g <package>` installs under `/workspace/.npm-global` (`NPM_CONFIG_PREFIX`), whose `bin` is on `PATH`.

Installs live in memory with the rest of `/workspace`: they count against its size and are gone when the sandbox restarts. They are shared by all the owner's conversations, and delegated agents too, because `HOME` is `/workspace` for every one of them (each conversation has its own working folder; a delegated agent works in its parent's). Their bin folders come before the system's on `PATH`, so a program installed under a system tool's name (`git`, `python3`) is the one every later command runs, in any conversation, until the sandbox restarts. A command that runs a program from `$TMPDIR` (a one-file PyInstaller build, a build tool pip fetches into a temporary build environment) still gets "Permission denied", because `/tmp` is `noexec`.

**Why `/workspace` allows running programs.** Docker mounts a `tmpfs` with `noexec` unless told otherwise, and #218 didn't set otherwise. It blocked every installed program (`npx`, pip's console scripts, a venv's `bin`), but it added little in a sandbox that already runs any code it is given through bash, python3 and node from the read-only root. The boundaries are the ones that matter, and they stay:
- the read-only root;
- no Linux capabilities and no new privileges;
- `nosuid` and `nodev` on every writable path;
- uid 1000;
- the process, memory and CPU limits;
- no network but the egress proxy.

`/tmp` stays `noexec`.

## Letting it reach a domain

The sandbox reaches a domain only once the owner has approved it (#220). Out of the box the list is empty and nothing gets out.

- **The agent asks.** When a task needs a domain it can't reach (a package index, a download), the agent tells the owner which domain and why, and ends its reply with a `mindstone-network-proposal` block. The block becomes a card on the Console's Approvals page. Only the owner's own turns with the sandbox and the egress proxy on can propose one (not App Engine runs), one domain per reply and at most 5 waiting per agent. A wildcard, an address, a single name (`localhost`), a name under `local`, `internal`, `home.arpa`, `localhost` or another local-only suffix, a domain already allowed, and one already waiting are not proposed, and the reply says why.
- **The card** says what approving does, with the name in ASCII first and its Unicode form beside it when they differ, so a lookalike can't pass as the name it imitates: "Lets the sandbox connect to pypi.org over HTTP and HTTPS: only this exact host, not its subdomains." The agent's reason is shown on the card's detail as the agent's own text, never in the summary, the transcript events or the audit log. A web page the agent read can talk it into asking for a domain to send data to. The card is the guard, so read the domain, not only the reason.
- **Approving** needs the advanced-settings permission, as editing `sandbox.*` in the config does. It is checked again at approve time: a domain that isn't a domain name, names a local network, or is already allowed is refused, and the card stays pending to be rejected. The domain is added to `sandbox.egress.allow` in the config and nothing else changes. Approved in the Console, the proxy has it at once. On the gateway host, `mindstone approvals approve <id>` does the same, and the gateway hands it to the proxy within a few seconds. Rejecting adds nothing.
- **Removing a domain**, or adding one by hand, is a change to `sandbox.egress.allow` in the config editor (Settings, `sandbox` section). The proxy follows the change within a few seconds. An entry is an exact name (`pypi.org`) or a wildcard for the names under one (`*.pythonhosted.org`, not the name itself); only an admin can add a wildcard. A wildcard is broad: `*.amazonaws.com`, for example, takes in anyone's storage bucket.

**What the proxy lets through**, and what it doesn't:

- HTTPS tunnels to port 443 and plain HTTP to port 80, for the listed names. No other port, and no address in place of a name.
- It resolves each name itself, refuses it if **any** of its addresses is private, loopback, link-local, carrier-grade NAT, multicast or otherwise reserved (IPv4 and IPv6, IPv4-mapped and NAT64 forms included), and connects to the address it checked. So an approved name that points at the stack, the host, the cloud metadata address or the office network is refused, even when the answer changes between lookups. It doesn't follow redirects: each one is a new request, checked again.
- A refusal names the domain and how to ask for it; it never repeats the request's path or query.
- At most 256 open connections, tunnels and plain HTTP together. Idle connections close after 2 minutes.
- One JSON line per decision on its log: `docker compose logs egress`.
- **Behind an enterprise proxy**, set `MINDSTONE_EGRESS_UPSTREAM=http://host:port` in the stack's `.env`. The egress proxy still resolves each name and refuses private answers. It then asks the enterprise proxy for the **address** it checked (`CONNECT 151.101.0.223:443`; for plain HTTP the address in the request line and the name in `Host`), so a name whose answer changes can't reach the office network through it. An enterprise proxy that only allows names will refuse addresses. For one like that, set `MINDSTONE_EGRESS_UPSTREAM_NAMES=1` as well: it then gets the name and resolves it again itself. That second lookup is outside this proxy's check, so the enterprise proxy must refuse internal addresses itself.
- Names are looked up as given, never with the host's DNS search domain appended.

The list reaches the proxy as a file: the gateway writes `{ "allow": [...] }` to the `egress-config` volume when it starts and whenever the config's list changes, and puts it back if anything else changes it. The proxy mounts it read-only and the sandbox doesn't mount it. A missing, empty or unreadable file lets nothing through.

## Skill files

Installed skills' files (#403) are in the sandbox at `/skills/<id>/`: a copy of the skill's `SKILL.md` and its files, read-only. What a skill with files is, its limits and how to install one: [SKILLS.md, Skills with files](SKILLS.md#skills-with-files).

- **The mount.** The gateway writes the `skill-files` volume (at `/home/node/.mindstone-skill-files`, `MINDSTONE_SKILL_FILES_DIR`) and the sandbox mounts it read-only at `/skills`. No other service mounts it. Every write, `chmod`, `rm`, `mv` or `ln` under `/skills` fails with "Read-only file system", as uid 1000 (which owns the files) and as root. The gateway and the sandbox both run as uid 1000, so the files' owner is the sandbox's own user: the `:ro` on the mount is the only thing that keeps the sandbox from changing them, and it must stay. Both images give the volume's mount point to uid 1000, because Docker fills a volume from a container's image each time one mounts it while it is still empty, so until the gateway has written to it either image can decide its owner; `npm run smoke:skill-files-volume` checks a new volume both ways. The files are mode 0644 with no exec bit and folders 0755, so a script runs through its interpreter (`python3 /skills/<id>/scripts/x.py`), not directly.
- **What is there.** Installed skills that load, have files and are not disabled. A disabled skill's files are taken out, and put back when it is enabled. If the list of disabled skills can't be read, none are there (fail closed, as for the prompt).
- **How fast changes arrive.** At once from the admin API: install, uninstall, disable and enable update `/skills` before they answer. Within about 3 seconds from the CLI on the gateway host, and after a hand edit. At gateway start every skill's files are read and copied again.
- **Checked on the way.** Before a skill is copied, its installed files are read again and must match its manifest. One that doesn't (a file changed on the host after install) is taken out of `/skills` and the reason logged; it is never left as an old copy beside a new `SKILL.md`.
- **The folder is the gateway's.** It comes from the environment only, never the config, because the gateway removes anything in it that isn't a published skill (a link is removed, never followed). It manages the folder only when it is an absolute path, not the data or skills directory, not inside either and not holding either, and either empty (it then writes a `.mindstone-skill-files` marker) or holding that marker. Otherwise the gateway logs why, copies nothing, and `mindstone doctor` fails `skills.files`.
- **A brief gap during a replace.** A new version is written beside the old one and renamed into place, so `/skills/<id>` is missing for a moment between the two renames; a read then gets "No such file" and can be tried again.

## Files

- Each conversation works in its own folder, `/workspace/<conversation>-<hash>`, created on first use. Relative paths and `bash`'s working directory are that folder.
- Files stay there between turns, until the sandbox container restarts. A restart (an update, `docker compose restart sandbox`, a reboot) wipes them all.
- The folders are separate working directories, not separate sandboxes. A command can read another conversation's folder, since all of them are the owner's.
- When a command prints more than about 40 KB or 1,600 lines, the model gets the first and last 20 KB (800 lines each). The full output is written to `/workspace/.mindstone/output/`, and a note between the two parts names that file; the newest 50 logs are kept.
- **Paths:** `~` means `/workspace` in every tool, as it does for `bash`.
- **Images:** a PNG, JPEG, GIF or WebP file reads as an image.

To hand the user a file, the agent calls `share_file` with its path. The file (up to 50 MB) goes into the gateway's file store, and the agent puts the download link in its reply. Signed-in Console admins can download it for 24 hours. See [FILES.md](FILES.md). An admin can also copy a file out directly:

```bash
docker compose cp sandbox:/workspace/<folder>/report.md ./report.md
```

To wipe every conversation's files: `docker compose restart sandbox`.

## When something is wrong, nothing runs on the gateway

- **No token, or a short or unreadable one:** the turn is refused before the model is asked. The conversation's transcript records why, and `mindstone doctor` fails `sandbox.token`.
- **The gateway only connects to the sandbox on its own networks.** Before each call it resolves the sandbox's address, and every address must be on one of the gateway's own stack networks: a network it is attached to that isn't its default route, and not the network's gateway address or the gateway's own; the call then goes to that checked address. Otherwise the call fails ("the sandbox address resolves off the stack network: refusing"), the gateway logs that line, and `mindstone doctor` fails `sandbox.address`. A sandbox that is stopped and doesn't resolve fails the call too, and the doctor warns.
- **The sandbox can't be reached:** each tool call fails with "the sandbox can't be reached", and the model sees that error. A sandbox that stops answering (frozen) fails a call after 60 seconds of silence: a running command sends a heartbeat every 15.
- **A wrong token:** each call fails with `unauthorized`.
- **Stopping a turn** (Stop in the Console, a closed connection) aborts the tool call, and the sandbox kills the command's whole process group.
- **When a command ends, background jobs end with it.** The call doesn't wait for a background job that keeps the output open. Processes that started a session of their own (`setsid`) are killed too: after each command, the sandbox kills every process that isn't in a running command's group.

**How the tools are guarded:**
- The sandbox's tools are handed to Pi as SDK tools. Pi registers those after its built-ins and after every extension's tools, so no extension can replace them.
- Every built-in name not carried by the sandbox is excluded.
- On every turn the gateway checks that each tool with a built-in name is exactly the sandbox's tool object. If not (a built-in the gateway would run itself, an extension's tool of the same name, or a Pi update that changed the order), the turn is refused.

## Godot (optional)

The `godot` built-in skill ([SKILLS.md](SKILLS.md)) works on a Godot 4 (GDScript) project from the sandbox shell. It needs the Godot editor binary in the sandbox image, which is **not there by default**: the image installs it only when it is built with the `GODOT_VERSION` build arg (#443, #449). The installer's `--with-godot` option, the `.env` key and the doctor line that pass that arg are a separate change; until then, build the image yourself with `docker build -f sandbox/Dockerfile --build-arg GODOT_VERSION=4.8 .`. With the arg empty, the image has the same packages, environment, user and command as before, plus two small inert files under `/opt/mindstone-sandbox/godot/`.

- **What gets installed.** The official Linux editor build (not Mono) for the image's architecture, `linux.x86_64` or `linux.arm64`, from `https://github.com/godotengine/godot-builds/releases/download/<version>-stable/`, at `/opt/godot/godot` with a link at `/usr/local/bin/godot`. It is run with `--headless`; there is no display, no audio and no export templates. The version is a stable release number such as `4.8`; any other form (`4.8-rc1`, a path, a space, a leading zero) fails the build before anything is downloaded. Only the versions in `sandbox/godot-sha512.txt` can be built: 4.8 today.
- **How the download is checked.** `sandbox/install-godot.sh` compares the archive's SHA-512 with the line pinned for its name in `sandbox/godot-sha512.txt` before it opens the archive, then reads the one expected file out of the zip, checks that the installed binary reports exactly that version, and checks that its libraries load. Any failure fails the image build and leaves nothing installed. The pins are a reviewed copy of the release's `SHA512-SUMS.txt`, cross-checked against three origins when they were added (the godot-builds and godot releases, and the archives from Godot's download redirect). **What this does not give you:** Godot publishes no signature, so the root of trust is the release assets as they were on 2026-12-15 and the review of this file; building from a git ref whose pin file is wrong builds what that file says. A new Godot version is a small pull request that adds both architectures' lines.
- **The build needs a route to github.com.** A host without one can't build with Godot.
- **GUT.** The skill runs tests with GUT. GUT 9.7.1 (MIT) is vendored in the fixture, `scripts/fixtures/godot-fixture/`; it declares Godot 4.7.999 as its newest supported version. It has been run on Godot 4.8 stable for macOS arm64 (the fixture's test and a probe of the idioms the skill names pass); the same runs inside the sandbox image are the container checks of `scripts/smoke-sandbox-godot.sh`, which need a Docker host and have to be run there.
- **References.** The commands are Godot 4.8's headless command line, https://docs.godotengine.org/en/stable/tutorials/editor/command_line_tutorial.html, and GUT 9.7.1's command line and test-writing documentation, https://gut.readthedocs.io/en/v9.7.1/ (command line: https://gut.readthedocs.io/en/v9.7.1/Command-Line.html).
- **On a host with Java.** Godot's first editor start can run Java's `keytool` (it makes an Android debug keystore) when `JAVA_HOME` is set, and a crash there writes an `hs_err_pid*.log` into the project folder. The sandbox image has no Java; on a developer's host, unset `JAVA_HOME` for the first run.
- **The import trap.** GUT does not run until the project has been imported once (`godot --headless --path . --import`), and again after a new `class_name` script; without it GUT prints "Some GUT class_names have not been imported", runs no tests and exits 0. Godot also exits 0 on a parse error, and a parse error in a test script still ends a GUT run with "All tests passed". The skill therefore judges a run by its output, not its exit code, and so should anything that checks one.
- **Not here.** Exports for any platform, the editor, scripted playthroughs.

Smokes: `scripts/smoke-godot-install.sh` and `scripts/smoke-godot-install-mutation.sh` (the installer and its pin file; no Docker), `scripts/smoke-godot-fixture.sh` (the fixture; `GODOT_BIN` adds a run against a real Godot), `scripts/smoke-godot-skill.sh` and `scripts/smoke-godot-skill-mutation.sh` (the skill), and `scripts/smoke-sandbox-godot.sh` (the image: build, tampered pin, bad versions, the empty-arg image against the base, the fixture's import and GUT run in a hardened container with no network; needs Docker; run it on an arm64 host for the arm64 pin and on an x86_64 host for the x86_64 pin).

## Limits and what comes next

- **The egress proxy carries HTTP and HTTPS only.** `git` over SSH, other ports and raw TCP don't go out. Package managers and `git clone https://...` work through it.
- **A name the proxy lets through can still carry data out** in what is sent to it, as any allowed site can. Approve only domains the work needs.
- **"Only this exact host" is the name the sandbox asks the proxy for.** The proxy doesn't read the TLS handshake. On a CDN that still allows domain fronting, one approved name there can reach other sites on the same CDN.
- **An approval on the gateway host** (`mindstone approvals approve`) writes the config atomically, but not under the gateway's own write lock. A Console settings save at the same moment can write back the config as it was before the approval. The card then says approved but the domain is missing (nothing extra gets out). Check `sandbox.egress.allow` and approve again.
- **Files don't survive a restart of the sandbox.** A persistent, size-limited workspace needs a volume with a quota on the host. That's a follow-up; an unlimited volume would let one command fill the stack's disk.
- **One sandbox per install, shared across the owner's conversations.** Per-conversation containers need something that can create containers. That will be a separate broker, never the gateway (#223, with the Azure Container Apps and AKS backends).
- **One `/skills` for all the owner's turns.** The rule until #396: the `skill-files` volume is mounted only into the owner's sandbox, never into a User's sandbox or a second agent's. Every enabled installed skill with files is there for every owner turn in sandbox mode, whatever the active persona's skill list says: persona lists are not applied to the mount. That is acceptable because the sandbox is the owner's alone. Per-agent sandboxes, where an agent sees only the skills it may use, come with #396.
- **Skill files on native installs** aren't copied anywhere unless `MINDSTONE_SKILL_FILES_DIR` is set. With a sandbox container you run yourself, set it to a folder only the gateway writes and mount that folder read-only at `/skills`; as with the sandbox itself, the stack is the supported setup.
- **Native installs** have no sandbox service. `MINDSTONE_SANDBOX_URL` and `MINDSTONE_SANDBOX_TOKEN_FILE` in the gateway's environment can point at a sandbox container you run yourself, but the stack is the supported setup. The address must be plain `http` to a host on a network the gateway's machine is attached to, other than its default route (`http://127.0.0.1:8080` for one on the same machine; `localhost` works too).
- **Pi's `read` tool checks whether a path exists on the gateway's own disk** before reading it from the sandbox. It uses that check only to pick between macOS file-name spellings (screenshot names, NFD forms). It's an existence check only: nothing on the gateway is read or sent.

Smoke: `scripts/smoke-sandbox.sh` (needs Docker with Compose).
