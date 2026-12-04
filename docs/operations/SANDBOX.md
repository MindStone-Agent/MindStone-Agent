# Sandboxed shell

With the sandbox on, the agent's shell and file tools (Pi's `bash`, `read`, `write` and `edit`) run in a separate container, not in the gateway (#218). That container has no secrets, no network, a read-only root, no Linux capabilities and limits on memory, CPU and processes. It ships in the Docker stack (`deploy/docker/compose.yml`) and is **off until an admin turns it on**.

Without it, enabling built-in tools on gateway turns (`routing.pi.gatewayBuiltinTools`) runs them inside the gateway container. That container holds the Pi provider logins, MindStone's stored secrets and its config, and the commands inherit its environment.

## Turning it on

1. Run the Docker stack from this version or later. A re-run of `install-stack.sh` (or `install-stack.ps1`) adds the `sandbox` service, its network and its two volumes.
2. In the Console, open Settings and set this in the gateway's config. It needs the advanced-settings permission, like every `sandbox.*` and `routing.pi.*` change:

   ```json
   { "sandbox": { "enabled": true } }
   ```

3. Check it with `docker compose exec gateway ./scripts/mindstone doctor`:
   - `sandbox.token` should pass;
   - `sandbox.address` should pass: the sandbox's address is on the gateway's own network;
   - `sandbox.tools` lists the tools that run there.

## Who gets it, and which tools

- **The owner's turns through the gateway** get the sandbox: the Console as a signed-in admin, WebChat, the OpenAI-compatible API, and owner turns on channels.
- **The tools** are the names in `routing.pi.gatewayBuiltinTools`, or all four (`read`, `bash`, `edit`, `write`) when that setting is unset. Set it to `["bash"]`, for example, to offer only the shell, or to `[]` for none.
- **Every other gateway turn** gets no built-in tools while the sandbox is on: other senders, a channel's `toolSenders` and App Engine runs. The sandbox's folders belong to the owner.
- **The terminal chat** (`mindstone chat`, the TUI) is not affected. It keeps `routing.pi.builtinTools`, which runs on the machine it runs on.

## What the sandbox can and can't reach

| | |
|---|---|
| Network | **Nothing outside the stack, and no other container but the gateway.** It sits only on the stack's `sandbox` network, which is `internal: true`: no route to the internet, the host or the Console and databases. Commands like `curl`, `git clone`, `pip install` and outside DNS lookups fail. The gateway is on that network too, so a command can reach the gateway's port. There it gets `/health` (`ok`, the service name and the version, nothing about the host) and WebChat's page without a token; everything else needs the gateway token, which the sandbox doesn't have. Use Docker Engine 26.0, 25.0.5 or 23.0.11 or newer: older engines forward outside DNS queries from internal networks (CVE-2024-29018). |
| The gateway's files | **None.** Provider logins, stored secrets, config, memory and transcripts are in the gateway's volumes, which the sandbox doesn't mount. |
| The gateway's environment | **None.** A command gets a fixed environment (`PATH`, `HOME=/workspace`, `LANG`, `TERM`, `TMPDIR`), not the gateway's or the exec server's. |
| Writable paths | `/workspace` (1 GB, `MINDSTONE_SANDBOX_WORKSPACE_SIZE`) and `/tmp` (512 MB). Both are in memory, counted against the sandbox's memory limit, so a command can't fill the disk the rest of the stack writes to. The root is read-only. |
| Privileges | uid 1000, `cap_drop: ALL`, `no-new-privileges`, never privileged. No container in the stack mounts the Docker socket. |
| Limits | 512 processes, 2 GB of memory, 2 CPUs (`MINDSTONE_SANDBOX_PIDS`, `MINDSTONE_SANDBOX_MEMORY`, `MINDSTONE_SANDBOX_CPUS` in the stack's `.env`). A command times out after `sandbox.commandTimeoutSeconds` (default 300) unless the model asks for another value; the sandbox caps it at 1800. |
| Image | `sandbox/Dockerfile`, based on `node:24.21.0-bookworm-slim` pinned by digest, with bash, coreutils, curl, git, jq, python3, ripgrep and zip tools. |

The gateway reaches the sandbox's exec server (`sandbox/server.mjs`) at `http://sandbox:8080`. It authenticates with a token the gateway's entrypoint generates once into the `sandbox-token` volume, which the sandbox mounts read-only.
- **Where these settings come from:** the address and the token file are read from the gateway's environment only (`MINDSTONE_SANDBOX_URL`, `MINDSTONE_SANDBOX_TOKEN_FILE`; the stack sets both), never from the config. A config setting could otherwise send any file the gateway can read to any address, as the token.
- **What the token protects:** it keeps other containers out. The container itself is the isolation boundary. Commands run as the same user as the exec server, so a command can read the token, but all it opens is that same server.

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

## Limits and what comes next

- **Egress allowlist** (#220): a proxy with a domain allowlist, edited through approvals, so package installs can work.
- **Files don't survive a restart of the sandbox.** A persistent, size-limited workspace needs a volume with a quota on the host. That's a follow-up; an unlimited volume would let one command fill the stack's disk.
- **One sandbox per install, shared across the owner's conversations.** Per-conversation containers need something that can create containers. That will be a separate broker, never the gateway (#223, with the Azure Container Apps and AKS backends).
- **Native installs** have no sandbox service. `MINDSTONE_SANDBOX_URL` and `MINDSTONE_SANDBOX_TOKEN_FILE` in the gateway's environment can point at a sandbox container you run yourself, but the stack is the supported setup. The address must be plain `http` to a host on a network the gateway's machine is attached to, other than its default route (`http://127.0.0.1:8080` for one on the same machine; `localhost` works too).
- **Pi's `read` tool checks whether a path exists on the gateway's own disk** before reading it from the sandbox. It uses that check only to pick between macOS file-name spellings (screenshot names, NFD forms). It's an existence check only: nothing on the gateway is read or sent.

Smoke: `scripts/smoke-sandbox.sh` (needs Docker with Compose).
