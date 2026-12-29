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
| The gateway's environment | **None.** A command gets a fixed environment, not the gateway's or the exec server's: `PATH` (with the install folders first, see [Installing packages](#installing-packages)), `HOME=/workspace`, `LANG`, `TERM`, `TMPDIR`, `PIP_BREAK_SYSTEM_PACKAGES=1` and `NPM_CONFIG_PREFIX=/workspace/.npm-global`, and with the egress proxy `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` (each also in lower case). With a [project folder](#project-folder), `HOME` and the install folders are under `/scratch` instead, and `GIT_OPTIONAL_LOCKS=0` is set. |
| Writable paths | `/workspace` (1 GB, `MINDSTONE_SANDBOX_WORKSPACE_SIZE`) and `/tmp` (512 MB). Both are in memory, counted against the sandbox's memory limit, so a command can't fill the disk the rest of the stack writes to. The root is read-only, and so is `/skills`. Both are `nosuid` and `nodev`. Programs can run from `/workspace`, which is where installs go; `/tmp` is `noexec` (#309). With a [project folder](#project-folder), that folder at `/workspace/project` (its `.git` read-only) is the one host path the sandbox can write, and `/scratch` (1 GB, `MINDSTONE_SANDBOX_SCRATCH_SIZE`, in memory, `nosuid`, `nodev`) holds the home folder and installs. |
| Privileges | uid 1000, or the project folder's owner with a [project folder](#project-folder) (never 0: the exec server refuses to start as root), `cap_drop: ALL`, `no-new-privileges`, never privileged. No container in the stack mounts the Docker socket. |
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

- **The mount.** The gateway writes the `skill-files` volume (at `/home/node/.mindstone-skill-files`, `MINDSTONE_SKILL_FILES_DIR`) and the sandbox mounts it read-only at `/skills`. No other service mounts it. Every write, `chmod`, `rm`, `mv` or `ln` under `/skills` fails with "Read-only file system", as uid 1000 (which owns the files) and as root. The gateway and the sandbox both run as uid 1000 (without a project folder), so the files' owner is the sandbox's own user: the `:ro` on the mount is the only thing that keeps the sandbox from changing them, and it must stay. With a project folder the sandbox runs as the folder's owner and reads the files through their 0644 and 0755 modes. Both images give the volume's mount point to uid 1000, because Docker fills a volume from a container's image each time one mounts it while it is still empty, so until the gateway has written to it either image can decide its owner; `npm run smoke:skill-files-volume` checks a new volume both ways. The files are mode 0644 with no exec bit and folders 0755, so a script runs through its interpreter (`python3 /skills/<id>/scripts/x.py`), not directly.
- **What is there.** Installed skills that load, have files and are not disabled. A disabled skill's files are taken out, and put back when it is enabled. If the list of disabled skills can't be read, none are there (fail closed, as for the prompt).
- **How fast changes arrive.** At once from the admin API: install, uninstall, disable and enable update `/skills` before they answer. Within about 3 seconds from the CLI on the gateway host, and after a hand edit. At gateway start every skill's files are read and copied again.
- **Checked on the way.** Before a skill is copied, its installed files are read again and must match its manifest. One that doesn't (a file changed on the host after install) is taken out of `/skills` and the reason logged; it is never left as an old copy beside a new `SKILL.md`.
- **The folder is the gateway's.** It comes from the environment only, never the config, because the gateway removes anything in it that isn't a published skill (a link is removed, never followed). It manages the folder only when it is an absolute path, not the data or skills directory, not inside either and not holding either, and either empty (it then writes a `.mindstone-skill-files` marker) or holding that marker. Otherwise the gateway logs why, copies nothing, and `mindstone doctor` fails `skills.files`.
- **A brief gap during a replace.** A new version is written beside the old one and renamed into place, so `/skills/<id>` is missing for a moment between the two renames; a read then gets "No such file" and can be tried again.

## Files

- Each conversation works in its own folder, `/workspace/<conversation>-<hash>`, created on first use. Relative paths and `bash`'s working directory are that folder. With a [project folder](#project-folder), every conversation works in `/workspace/project` instead, and the rest of this list applies to `/scratch`.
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

## Project folder

The agent can work in a folder on the host: a developer's own clone, where its edits land and where the developer's edits are what it sees on its next turn (#613). Godot, an editor or the developer's own tools open the same files.

**Approving, changing and removing it.** On the host, as the person who installs the stack:

```bash
install-stack.sh --dir <install folder> --project ~/games/space
```

- The installer checks the folder first (below) and refuses, naming the reason and writing nothing, one the sandbox shouldn't have. It resolves links and `..` first, and takes each part's real name from the disk (on macOS a path typed in another case names the same folder): the resolved path is what is checked, kept and mounted.
- `.env` keeps it as `MINDSTONE_PROJECT_DIR`, with the owner's ids (`MINDSTONE_SANDBOX_UID`, `MINDSTONE_SANDBOX_GID`) and what the folder was at approval (`MINDSTONE_PROJECT_ID`: the engine's class, the folder's device and inode). A re-run without `--project`, the host updater's included, keeps it and checks it again.
- Docker finds the folder again by its path at every start: a restart, a reboot, or a `docker compose up` by hand. If the folder at that path is replaced (by a link, or another folder), the new one is mounted without a check. On native Linux, `mindstone doctor` then says "The project folder changed since it was approved"; a VM's file sharing shows its own device and inode numbers, so there doctor can't compare them. Re-run the installer to check the folder again.
- Run with another path to change it: the sandbox is recreated with the new folder. `--no-project` removes the approval, and so does `--uninstall`; a reinstall then needs `--project` again.
- The installer never creates or changes anything in the folder and runs nothing from it (through the sealed git below it reads only the folder's git index, `HEAD` and configuration), and a removal leaves it as it was. It also reads the folder without git, and runs nothing it finds there: it lists the folder, outside its own `.git` (links not followed), for another git repository, reads `.gitmodules` and `.git/config` as text for submodules, reads the start (64 KiB) of each hook in the hooks folder git uses and checks which hook managers' files are there, to name the hooks it won't run, and follows each path git's settings name, to see whether it leads into the folder.
- Only this flag on the host approves a folder. No config key, admin route or Console control sets it, and the gateway reads it from its environment only, as it does the sandbox's address and token. `GET /admin/tools/shell` shows it read-only (`project: { folder, mounted }`). `MINDSTONE_PROJECT` is the Docker Compose project name, not the folder.
- On Windows, `install-stack.ps1 -Project` is refused: "A project folder isn't supported on Windows yet; it needs its Windows test first." So is a `MINDSTONE_PROJECT_DIR` already in its `.env`, and `install-stack.sh --project` run in WSL, with the same words.

**What is mounted.** The installer writes `compose.project.yml` beside `compose.yml`, and starts the stack with `compose.yml`, then `compose.override.yml` if you have one, then `compose.project.yml`. It adds to the sandbox, and nothing else:

- the folder, read-write, at `/workspace/project`;
- the folder's `.git`, read-only, over it at `/workspace/project/.git`;
- `/scratch`, in memory (1 GB, `MINDSTONE_SANDBOX_SCRATCH_SIZE`), for everything of ours: the home folder, pip and npm installs, caches and long outputs' logs. Nothing of ours lands in the repository.

On a case-insensitive folder (the macOS default), `/workspace/project/.GIT` would reach the real `.git` through the read-write mount, so the installer also writes `compose.project-caseless.yml`, which mounts `.git` read-only under its seven other ASCII spellings. Those eight mounts sit on one mount point, and the sandbox's mount table names it by whichever spelling was looked up last (`/workspace/project/.GIT` after an `ls .GIT`). So the exec server takes a mount-table entry at any spelling of `.git` as `.git`'s mount when that spelling is the same folder as `.git` (the same device and inode, which only a case-insensitive folder has), and every such entry must be read-only. On a case-sensitive folder only `.git` counts. Both files use Compose's long bind syntax with `create_host_path: false`: a folder that was moved or deleted makes `up` fail, naming it, instead of Docker creating an empty one.

To start or recreate the stack by hand, use the installer's files, in this order, in the install folder:

```bash
docker compose -f compose.yml [-f compose.override.yml] -f compose.project.yml [-f compose.project-caseless.yml] up -d
```

A plain `docker compose up -d` starts a sandbox without the folder. The gateway still expects it, so the agent's writes there are refused ("no project folder is mounted in the sandbox"), and `mindstone doctor` fails `sandbox.project`. Re-running the installer puts it right.

**On macOS, the folder must be shared with the Docker engine's VM.** The engine runs in a Linux VM and can mount only the folders that VM shares from the Mac: Docker Desktop's file sharing list (Settings, Resources, File sharing), or colima's `mounts` (in its `colima.yaml`, or `colima start --mount`). The installer doesn't check this yet. With a folder outside them, the stack doesn't start: `up` fails with Docker's own error, `bind source path does not exist`, and the folder's path. Share the folder (or a folder above it) with the VM, restart the engine, and run the installer again.

**What the agent can write.** From the sandbox, the folder is the only host path that can be written. The root stays read-only; `/scratch`, `/tmp` and `/workspace` are in memory and gone on a restart.
- The file tools (`write`, `edit`) and the exec server check every write, folder creation, check for writing and command's working folder. The path's real location, its links followed from the deepest part that exists, must be in `/workspace/project`, `/scratch` or `/tmp`.
- They also refuse anything inside a `.git`, at any depth in the project and in any spelling: case-insensitively, with the characters HFS+ ignores taken out, NTFS's trailing dots and short name included.
- A refusal starts "sandbox confinement:" and names where the path resolves. If the folder or its read-only `.git` isn't mounted as the installer mounts it, writes and commands answer that instead.
- `.git` is read-only, so the agent can't commit, or plant hooks or config there: it leaves its changes uncommitted, and the developer reviews and commits them. `git status` and `git diff` work in the sandbox (git takes no optional locks there, and trusts the folder whatever its owner).
- **Submodules aren't supported.** The agent's `bash` could change what a submodule points to, and the developer's own `git status` in the folder would then run its code. So the installer refuses a repository with a submodule (an entry in `.gitmodules`, a submodule in the index, a `[submodule]` section in `.git/config`, or a `.git/modules` folder). The exec server checks for the same marks before every write and command, and while it finds one, it refuses them all (reads still work): a submodule added after approval stops the agent too. It reads the index through git itself (sealed: see "Git on the host"), so a split index or a SHA-256 repository is read as git reads it; when git can't answer, it refuses.
- **Nested repositories aren't supported either.** Another repository below the folder's own `.git` takes one of two forms:
  - a `.git` (a folder, a file or a link, in any spelling, at any depth): git you run in that subfolder reads its configuration and hooks, and `git add -A` at the top makes it a submodule, after which your top-level `git status` can run its configured commands;
  - a folder git would use as a repository without any `.git`: one holding `HEAD` together with `refs`, `objects` or `commondir`, names compared as the file system compares them (`head`, `OBJECTS`, and on APFS `objectſ` with a long s, count). The exec server folds each name itself (NFKC, then lower case), which covers what APFS folds and more: it also refuses names APFS doesn't fold, such as fullwidth `ｒｅｆｓ`, which the installer, asking the disk, accepts. Git run in that folder, or below it, uses it as the repository and reads its configuration. Its own `.gitignore` can keep it out of your top-level `git status`.

  The installer refuses a folder that holds either, naming it. The tools refuse to write a `.git` anywhere, but `bash` can still make either form. The exec server looks for both before every write and command, and while one is there it refuses them all (reads still work); `mindstone doctor` names it. **Never `git add` a repository the agent made inside the folder:** remove it first (its `.git`, or the folder of the second form). For the first form, git warns "adding embedded git repository" when you are about to.
- **We recommend `git config --global safe.bareRepository explicit`** (git 2.38 and later) on the host. With it, your git doesn't use a folder of the second form unless you name it with `--git-dir`, whatever the folder holds.
- **Git on the host.** Your git configuration can name programs and files, and the folder is one the agent writes. Two things are separate here: what MindStone guarantees about the git it runs, and what the approval check reads in yours.

  **What is sealed.** Every git command the installers and the exec server run goes through one sealed helper per side (`install.sh`'s update of its own checkout, below, is outside this guarantee): `sgit` in `install-stack.sh` (and the same line in `install.sh`, the native installer), `Invoke-Git` in `install-stack.ps1`, and `sandbox/git-sealed.mjs` for the exec server, which runs git in the sandbox on the mounted folder. Two other programs run your git on the host, outside the seal: Pi, when it runs natively, uses git for packages from git and its footer; and Docker's engine on native Linux fetches a build context given as a git URL with the host's git (going by BuildKit's source, which runs it reading no system or user configuration; not run here). Sealed means: no system or user configuration and none passed through the environment, none of git's repository-location variables (`GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_COMMON_DIR`, `GIT_NAMESPACE`, `GIT_CEILING_DIRECTORIES`) and not git's own folder (`GIT_EXEC_PATH`), no template folder, no hooks from a hooks folder (hooks set in configuration, `hook.<name>.command`, aren't turned off by the seal: it reads no system, user or environment configuration, and no command it runs fires one in a repository whose configuration someone else writes), no fsmonitor, no credential helper, no SSH command, no password program, no pager, no `ext::` transport, and no fetch of a partial clone's missing objects (`GIT_NO_LAZY_FETCH`); the installers' helpers also start git outside any repository, so a command that names none reads none. The seal doesn't set `GIT_PROTOCOL_FROM_USER=0`, which would also turn off `file://`. Other transports a setting could name (a `<name>::` URL runs `git-remote-<name>`) are closed by test instead: the smoke below shows that no git command `install-stack.sh`, `install.sh` (other than that update) or the exec server runs reaches one. `install-stack.ps1`'s commands take only the installer's own `https://` URLs, and the smoke doesn't run them (it needs PowerShell). `install.sh`, the native installer, also updates its own checkout (it restores the files an earlier install rewrote, even with `--no-update`; without `--no-update` it then fetches, checks out the branch and fast-forwards), and that update is outside this guarantee: git there reads that checkout's own git configuration, and a setting there can name a program that git runs, or one on your `PATH`. Keep that checkout's configuration, and the folders on your `PATH`, free of anything in the agent's folder. The installers' description of a `--source` checkout names the commit it is at, and nothing about changes in it: telling a changed file from the committed one can make git compare their contents through the clean filter a setting names, so the installers don't ask. `scripts/check-git-sink.mjs` (`npm run check:git-sink`) fails on the ways of spawning git it knows, listed in the script, in the three installers, `sandbox/`, `deploy/`, the packages' `src/` folders and the `.sh`, `.mjs`, `.js` and `.ts` files in `scripts/` that aren't tests (not `vendor/`, and not the extension-less `scripts/mindstone` and `scripts/pi-agent`); it is a guard against the common forms, not a proof that no other exists. `scripts/smoke-git-seal.sh` (`npm run smoke:git-seal`) is the evidence: it puts each kind of setting it carries that runs a program (templates, hooks and hooks folders, fsmonitor, credential helpers, SSH commands, password programs, proxies and transports, filters of every kind, a diff driver's textconv and an external diff, configured hooks, signing programs, editors, pagers, includes, conditional includes, a partial clone's fetch program, git's own folder) in each place git reads it from (the system's file, yours, a conditional include in yours, the repository's configuration and a file it includes, its hooks folder, your environment), shows plain git running the agent's program for every one, and then runs every git command `install-stack.sh`, `install.sh` and the exec server run, sealed, with none of them running (`install-stack.ps1`'s `Invoke-Git` has the same settings, but the smoke doesn't run it). What it shows is for those settings and those places.

  **What the approval check covers.** Separately, the installer reads your configuration at approval and refuses a folder whose git setup would make your own git, run by you, run or read something in the folder. It is advice made strict, over these settings only:
  - the configuration files git reads (the repository's `.git/config` and `.git/config.worktree`, yours, including a stowed `~/.gitconfig` or a linked `~/.config/git/config`, the system's, and every file they include), whether or not they are there yet;
  - `include.path`, `includeIf.<condition>.path` and `core.hooksPath`;
  - the hooks folder git uses (`core.hooksPath`, else `.git/hooks`) and each hook in it, as a path: a hook that is a link to a file in the folder, or a hooks folder that is a link to a folder there;
  - these command settings: `core.fsmonitor`, `core.sshCommand`, `core.gitProxy`, `core.askPass`, `core.editor`, `core.pager`, `core.alternateRefsCommand`, `sequence.editor`, `diff.external`, `gpg.program`, `gpg.<format>.program`, `gpg.ssh.defaultKeyCommand`, `credential.helper`, `credential.<url>.helper`, `uploadpack.packObjectsHook`, `diff.<driver>.command`, `diff.<driver>.textconv`, `merge.<driver>.driver`, `filter.<driver>.clean`, `.smudge` and `.process`, `difftool.<tool>.cmd` and `.path`, `mergetool.<tool>.cmd` and `.path`, `hook.<name>.command`, `interactive.diffFilter`, `trailer.<key>.cmd` and `.command`, `pager.<command>`, `remote.<name>.uploadpack` and `.receivepack`, and `alias.<name>` (in the repository's own configuration only).

  One rule decides whether a path leads into the folder: it is followed a part at a time as the system follows it, every link followed (the last part's included), and a part that doesn't exist yet is kept as written. It leads in when any step is in the folder (by identity, so another case or another path to the folder counts) and isn't the folder's own `.git`.

  In every scope (the repository's, yours and the system's, and every file they include), it refuses a configuration file, an include or a hooks folder that leads into the folder (husky's `.husky/_` is one).

  In the repository's own configuration (the local and worktree scopes, and what they include), it also refuses:
  - one of those command settings in which a word leads into the folder, or whose program the shell would look for there on `PATH` (git's own folder first, then `PATH`; a relative entry, such as `.` or a `~/x` written without its home, is taken in the repository). Words are split as the shell splits them, a quoted run part of its word (`'/Applications/Sublime Text.app/.../subl'` is one word), with quotes and a leading `!` taken out. A word is a path when it starts with `/`, `~`, `./` or `../`, when its first part names something at the folder's top, or when it holds a `/` with no `=` before it; an option such as `ControlPath=~/.ssh/cm-%r@%h:%p` is read by its value. A relative path is taken from the repository's top;
  - such a command that uses shell syntax beyond one simple command with plain words, whose words therefore can't be checked: `;`, `&`, `|`, `<`, `>`, parentheses, a backquote, a backslash, a newline, `*`, `?`, `[`, `]`, a brace other than in `${NAME}`, a leading `NAME=value`, a `$'...'` or `$"..."` quote, or a word the shell would build by expansion, one that holds a `$` without being a single parameter (`sh${IFS}p.sh`, `${X}p.sh`). A parameter that is a whole word (`"$LOCAL"`, `${REMOTE}`, `$@`, `${1}`) and git's `%f` are plain words;
  - any alias that starts with `!`: git runs it through the shell at the top of the folder (an alias without `!` runs git itself, and is fine).

  In yours and the system's (the global and system scopes), it refuses one of those command settings (aliases aren't among them) that leads into the folder by a word or by its program on `PATH`, or whose shell syntax can't be checked. A pipeline there, such as `diff-so-fancy | less --tabs=4 -RFX`, is read a part at a time, each part held to those rules; an empty part can't be checked. Your own aliases aren't refused: a `!` alias runs only when you type it.

  Each refusal names the setting, its scope, the file it is set in, and what to change. The exec server checks the repository's own configuration (`.git/config`, `.git/config.worktree` when `extensions.worktreeConfig` is on, and what they include) and `.git/hooks` the same way before every write and command, by the folder's path in the sandbox and on the host (a host path is compared once `//`, `/./` and `..` are folded, and `~/` against the folder's host path), and refuses them while one is there. It can't see your own or the system's configuration, your `PATH`, your home, the host's `core.hooksPath`, or links outside the folder; the installer checks those at approval. Settings that point elsewhere, such as git-lfs's filters, are fine.

  **What the approval check doesn't stop.** Your own git, run by you in or near the folder, can still run what the agent wrote through settings beyond that list, or forms of them the check doesn't read:
  - `init.templateDir` (your git copies its hooks and configuration into every repository you create or clone), and `GIT_TEMPLATE_DIR` in your shell;
  - a credential helper named with a `/` (git looks for it from the folder you run git in);
  - an include whose condition doesn't hold at approval and holds later (`includeIf "onbranch:..."`): its settings are read only when git would read them at approval;
  - a word that is a bare file name not made yet (an `ssh -F` or `-u` file, say), which isn't read as a path until it exists;
  - a word that is the folder itself, or a program that reads files there on its own: an interpreter given the folder, `make` reading a `Makefile`, `npm run` reading `package.json`, a hook's `#!` interpreter;
  - `~name/` paths (another account's home), which aren't expanded;
  - hooks set through `hook.<name>.command`: refused when a word names the folder, but not named in the hook notices, and neither is a hook that runs a file in the folder by its full path;
  - anything you run yourself in the folder: your editor, your build, your own git aliases, and tools like direnv.

  And two limits of the seal itself. `install.sh`'s update of its own checkout (above), with `--no-update` too, reads that checkout's own configuration. And some git releases ignore `GIT_NO_LAZY_FETCH`. git 2.45.0 and later honour it, and so do 2.39.4, 2.40.2, 2.41.1, 2.42.2, 2.43.4 and 2.44.1 and later releases in their series; any other release (2.40.0 and 2.44.0 among them) ignores it. On such a git, a git command the installer runs in a checkout that is a partial clone can fetch the objects it lacks, running the fetch program the checkout's configuration names. The installers warn about such a git when they describe a checkout; update git, or give a full clone.

  **In practice:** don't point your own git or ssh settings into the agent's folder (hooks folders, templates, includes, helpers, keys and config files), keep them in your home or a folder of their own, and set `git config --global safe.bareRepository explicit`.
- **A command already running when one of these appears is stopped.** While a command runs, the exec server checks the folder again every 2 seconds. Once a check finds a submodule, another repository, a git setting that points into the folder, or the mounts changed, every running command gets SIGTERM, then SIGKILL 2 seconds later, and its call answers "the command was stopped". A command can therefore run for about 2 seconds, plus the time one check takes, plus that 2-second grace, after the folder stops being usable.

**Ownership.** The sandbox runs as the folder's owner (its uid and gid) on every engine, so the developer edits and deletes the agent's files without `sudo`. It also joins the gateway's group (gid 1000) to read its token, which the gateway keeps at mode 640 in a 750 folder, put right on every start; on native Linux that also gives it that group's permissions on files in the project, which is usually the first person account's group. When the folder's group is shared (`users`, say), the agent's files belong to that group too. It never runs as root: the installer refuses a root-owned folder, and the exec server refuses to start as uid or gid 0.

The installer classifies the engine from `docker info`, against this host:
- **Native Linux:** the host's own kernel and host name. The owner's uid must also be between `UID_MIN` and `UID_MAX` in `/etc/login.defs` (1000 and 60000 when unset): a person's account.
- **VM-backed:** Docker Desktop, colima, OrbStack.
- **Refused:** rootless Docker ("rootless Docker isn't supported with a project folder yet"), user-namespace remapping, an engine on another machine, Windows containers, and an engine that can't be described.

**What is refused.** The installer refuses, in this order:
1. a path that doesn't exist, isn't a folder, or can't be read by the installing user;
2. characters `.env` can't hold (anything but letters, digits, spaces and `. _ / @ + -`), and a part of the path that starts or ends with a space (Compose drops a value's trailing spaces when it reads `.env`, so it would mount another folder);
3. `/`;
4. a system folder or anything inside one (`/etc`, `/usr`, `/var`, `/opt`, `/bin`, `/sbin`, `/lib*`, `/boot`, `/proc`, `/sys`, `/dev`, `/run`, `/System`, `/Library`, `/Applications`, and macOS's `/private/etc`, `/private/var`, `/private/tmp`), compared without case;
5. the home folder of the installing user and of the folder's owner, and a folder that contains one;
6. anything inside a folder directly under one of those homes whose name starts with `.` (`~/.ssh`, `~/.config`);
7. on macOS, `~/Library`;
8. the install folder, anything inside it, or a folder that contains it. Strictly inside the install folder's own `data/workspaces/` is allowed, in its hidden folder too, as the default install folder is `~/.mindstone-stack`;
9. a file system that hasn't been measured for other names that reach `.git` (below);
10. a folder owned by root, or whose group is root's;
11. a folder whose owner has no account on this host, and on native Linux one whose owner is below `UID_MIN` or above `UID_MAX`;
12. a folder whose `.git` is missing ("run git init there first"), a file (a worktree checkout or a submodule: use a full clone) or a link;
13. a repository with a submodule;
14. a folder that holds another git repository (a `.git` below its own, any case, any depth, or a folder git would use as a repository without one), or a part of it that can't be read to check;
15. a git setting that runs or reads something in the folder (above), or a git configuration that can't be read (git older than 2.26, which can't name where each setting comes from, is named);
16. last, a hook that is itself in the folder, or a hooks folder git can't name.

Folders 5 to 8 are compared by identity, not as text: another case, a link, or another path to the same folder (such as `/Volumes/<boot disk>/Users/...` on a Mac) is the same folder. Every refusal names what to do instead.

**File systems.** A project folder is accepted only on a file system measured for the names that reach `.git`, because only those names can be mounted read-only:
- **APFS** (macOS): on a case-insensitive volume only the seven other ASCII spellings of `.git` reach it, which the installer mounts read-only; on a case-sensitive one, none. Measured over 571,200 names.
- **ext4, xfs and btrfs** (Linux): case-sensitive, so no other name reaches `.git`. ext4 only without casefold: a folder with casefold on it or on a folder above it (`chattr +F`, which `lsattr -d` shows as `F`) compares names without case, so it is refused, and so is an ext4 folder whose attributes can't be read (`lsattr` comes with e2fsprogs).
- The type is read from `findmnt` on Linux; on macOS, from `df` and the line of `mount`'s table whose mount point is exactly that one. No such line, or more than one, is an unreadable type.
- **Refused:** HFS+ (Mac OS Extended) and exFAT, where dozens of other names reach `.git` (characters HFS+ ignores, a byte-order mark, macOS's private-use stand-ins for reserved characters); FAT and NTFS (including a Windows drive in WSL), which haven't been measured; network file systems (NFS, SMB, AFP); and any other or unreadable type. The message says which one, and to use a folder on an APFS volume (macOS) or an ext4, xfs or btrfs file system (Linux).

The list is a denylist. The Admin's approval is the control: approve a folder made for the agent's work.

**One tree, shared.** Every conversation, and the reviewer a turn delegates to, works in the one folder at the same time, with no lock. Two turns that change the same file at once can overwrite each other's change.

**Resetting and re-cloning.** Reset the folder in place, as its owner: `git checkout -- . && git clean -fdx`. Never delete and re-create the folder or its `.git` while the stack runs: the mounts hold the old ones, and the agent would go on working in a folder that is gone. To re-clone, stop the stack (`docker compose stop`, or `--uninstall`), re-clone, then run the installer again.

**Checking it.** `docker compose exec gateway ./scripts/mindstone doctor`:
- `sandbox.project` passes when the folder is mounted with a read-only `.git`, and names the ids the sandbox runs as;
- it fails when a folder is set but not mounted, or mounted otherwise than the installer mounts it (a submodule in it, another repository inside it or a git setting that points into it included, each named), and on native Linux when the folder mounted isn't the one approved ("The project folder changed since it was approved");
- it warns when a mounted folder can't be used because shell tools don't run in the sandbox;
- `sandbox.project.hooks` warns once for each hook in the folder's `.git/hooks` that runs files the agent can edit, naming it and what it runs, and warns when `.git/hooks` can't be read. The gateway gives the same notices in `GET /admin/tools/shell` (`project.hookManagers`).

**What it doesn't stop.** Each of these is a known limit:
- **The sealed git has stated exceptions.** `install.sh`'s update of its own checkout and Pi run git outside the seal, and a git release that ignores `GIT_NO_LAZY_FETCH` loosens it (see "Git on the host").
- **What the agent writes in the folder is code and configuration the host may run later.** Godot runs the game's scripts when it opens the project. Git reads configuration and hooks from another repository it finds in a subfolder you work in, a `.git` or a folder it uses as one (the agent stops while one is there, but it stays until you remove it), editors run task and settings files, and tools like direnv load an `.envrc`. Review the agent's changes before you run or open them on the host, as you would a colleague's.
- **Hooks run files the agent can edit.** Hook managers install a hook that runs the commands listed in a file in the folder: pre-commit (`.pre-commit-config.yaml`), lefthook (`lefthook.yml`), husky (`.husky/<hook>`, or `package.json`'s `"husky"` section), lint-staged, npm's pre-commit package and yorkie (`package.json`), CaptainHook (`captainhook.json`) and hk (`hk.pkl`). Other hooks run a script in the folder themselves (`exec ./scripts/pre-commit`, `. ./scripts/hooks.sh`), or `npm test` or `make check`, which run what `package.json` or the `Makefile` lists. So `git commit` there runs what the agent wrote. These aren't refused: the installer warns at approval for every hook in the hooks folder git uses ("git commit in this folder runs the commands listed in .pre-commit-config.yaml, which the agent can edit"; "git commit in this folder runs scripts/pre-commit, which the agent can edit"), naming the hook and what it runs, and a hook whose words name nothing it can recognise as "a hook that can run files the agent can edit". git-lfs's own hooks aren't named. `mindstone doctor` warns the same for `.git/hooks`. Read the agent's changes before you run that git command. What a hook runs is read from its words: a program that reads the folder on its own isn't named by its file.
- **Your own and the system's git configuration, your `PATH` and the hooks folder git uses on the host are checked at approval only.** The sandbox can't see them; a setting, link or `PATH` entry you add later that leads into the folder isn't caught until the installer runs again. The repository's own configuration and `.git/hooks` are checked on every write and command.
- **Your shell's git variables aren't read.** From your shell the check reads only where your configuration files are (`GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM`, `XDG_CONFIG_HOME`, `HOME`) and `PATH`. Settings in `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>`, or `git -c`, and programs or folders named in `GIT_EXEC_PATH`, `GIT_SSH`, `GIT_SSH_COMMAND`, `GIT_ASKPASS`, `SSH_ASKPASS`, `GIT_EDITOR`, `GIT_PAGER` or `GIT_EXTERNAL_DIFF` aren't checked; git's own folder is taken as git reports it without `GIT_EXEC_PATH`. A relative `PATH` entry makes every program your shell looks for there one the agent can place in the folder; the check reads `PATH` only for the programs git's configuration names.
- **The tools' check doesn't bind `bash`.** A command writes wherever the mounts let it: the folder, `/scratch`, `/tmp`. It can also race a tool's check, but gains nothing it couldn't already do with `bash`. The boundary for commands is the mount layout: the read-only root, the folder as the one host-visible writable path, and `.git` read-only.
- **A case-insensitive folder has other names for `.git`.** On APFS those are its ASCII spellings, which are mounted read-only; the file systems with more (HFS+, exFAT) are refused. The tools also refuse other spellings by name. The Windows host isn't supported yet.
- **Rolling back to a release from before project folders** runs that release's installer, which doesn't know `compose.project.yml`. The folder is no longer mounted, and that release's gateway doesn't know it should be, so the agent works in memory again. Nothing is exposed; run a current installer to mount it again.
- **A stored folder that was moved or deleted refuses every installer run**, the host updater's included. An update then stops before it changes anything, but its rollback stops the same way, so the updater records `rollback_failed` while the stack keeps running. Put the folder back, or run the installer with `--no-project`.

Smokes: `npm run smoke:project-folder` (the installer, stubbed), `npm run smoke:sandbox-confinement` (the exec server and the gateway's tools, without Docker), `npm run smoke:git-seal` (the sealed git sink) and `scripts/smoke-project-folder-mutation.sh`, which shows each refusal above and the confinement able to fail. The exceptions: the refusal on a macOS without `realpath` (older than macOS 13), which a machine that has it can't stand in for, and the case-only checks, which run only on a case-insensitive disk. On a Linux host with a native engine, `scripts/smoke-project-folder-stack.sh` and its mutation check cover the running stack.

## When something is wrong, nothing runs on the gateway

- **No token, or a short or unreadable one:** the turn is refused before the model is asked. The conversation's transcript records why, and `mindstone doctor` fails `sandbox.token`.
- **The gateway only connects to the sandbox on its own networks.** Before each call it resolves the sandbox's address, and every address must be on one of the gateway's own stack networks: a network it is attached to that isn't its default route, and not the network's gateway address or the gateway's own; the call then goes to that checked address. Otherwise the call fails ("the sandbox address resolves off the stack network: refusing"), the gateway logs that line, and `mindstone doctor` fails `sandbox.address`. A sandbox that is stopped and doesn't resolve fails the call too, and the doctor warns.
- **The sandbox can't be reached:** each tool call fails with "the sandbox can't be reached", and the model sees that error. A sandbox that stops answering (frozen) fails a call after 60 seconds of silence: a running command sends a heartbeat every 15.
- **A wrong token:** each call fails with `unauthorized`.
- **Stopping a turn** (Stop in the Console, a closed connection) aborts the tool call, and the sandbox kills the command's whole process group.
- **When a command ends, background jobs end with it.** The call doesn't wait for a background job that keeps the output open. Whatever else a command left running is stopped too, in a session of its own (`setsid`) or not: after each command, the sandbox stops every process except the ones it keeps. It keeps:
  - PID 1 (the container's init);
  - the commands still running, and everything in their sessions (each command runs in a session of its own), so what a running command moves into a group of its own, as `timeout` and a shell with job control (`set -m`) do, stays while the command runs;
  - the exec server and its own helpers (its process group, which a command can't join, since a process can only join a group in its own session);
  - anything descended from a process that started before the exec server, or from a `docker exec` process (the health check, an admin's shell, and everything they start). The container's init doesn't count here: everything a command leaves behind ends up its child.

  It looks again until it finds nothing, up to five times; if something is still there after that, it logs how many, and tries again when the next command ends.
  - **What this doesn't cover.** A background job an admin's shell leaves running in the container (still running after the shell has exited) is stopped when the next command ends: run long admin jobs outside the sandbox container. A process the sandbox's user can't stop (a background job a `docker exec -u 0` shell left running after the shell exited) stays, and is logged at each command's end. A `docker exec -u 0` process itself is kept, like any `docker exec` process. A process that a running command moved into a session of its own (`setsid`) is stopped when another command ends. A process that keeps starting new ones faster than the sandbox looks can outlive its command and later ones. What the sandbox keeps is decided by where a process came from. A command that takes control of a process the sandbox keeps and that runs as the sandbox's own user (the health check, or an admin's `docker exec` shell without `-u 0`) can leave processes running that are kept. Outside the container (the exec server run directly on a Linux host, as its tests do), a process that started after the exec server, and that descends from nothing older than it, is stopped when a command ends. Where something older than the exec server adopts orphans (a desktop session under `systemd --user`), what a command leaves behind in a session of its own is kept.

**How the tools are guarded:**
- The sandbox's tools are handed to Pi as SDK tools. Pi registers those after its built-ins and after every extension's tools, so no extension can replace them.
- Every built-in name not carried by the sandbox is excluded.
- On every turn the gateway checks that each tool with a built-in name is exactly the sandbox's tool object. If not (a built-in the gateway would run itself, an extension's tool of the same name, or a Pi update that changed the order), the turn is refused.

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
