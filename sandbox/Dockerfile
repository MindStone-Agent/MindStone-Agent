# MindStone sandbox (#218): where the agent's shell and file tools run when routing turns through
# the gateway with sandbox.enabled. No secrets, no MindStone code but the exec server, no network
# but the gateway's (deploy/docker/compose.yml puts it on an internal network only).
# Pinned by digest: node 24.21.0 on Debian bookworm, slim.
FROM node:24.21.0-bookworm-slim@sha256:d6aa754f16b3197301076f047b5def2f02ea1dbbc2ca920407d46d7ec7f87b20

# Common tools a coding agent expects, and pip and npm for installs once the owner approves a package
# index (#220, #309): installs land in /workspace (the user's site, npm's prefix, a project's
# node_modules), never on the read-only root.
RUN apt-get update \
  && apt-get install -y --no-install-recommends bash ca-certificates coreutils curl file findutils git jq less procps python3 python3-pip python3-venv ripgrep unzip xz-utils zip \
  && rm -rf /var/lib/apt/lists/*

# Godot (optional, #443, #449, #656): the official editor binary, run with --headless, only when GODOT_VERSION is set
# (install-stack.sh --with-godot, install-stack.ps1 -WithGodot: compose.yml passes it from .env). Empty builds no Godot. The versions and their archives' SHA-512 are pinned in
# sandbox/godot-sha512.txt; sandbox/install-godot.sh checks the download against the pin before opening it and fails the
# build on any mismatch. It runs as root here, before USER, and needs no packages beyond the ones above.
ARG GODOT_VERSION=
COPY sandbox/install-godot.sh sandbox/godot-sha512.txt /opt/mindstone-sandbox/godot/
RUN bash /opt/mindstone-sandbox/godot/install-godot.sh

# uid/gid 1000 (the image's `node` user, renamed): the gateway image's node user owns the shared
# token volume with the same ids, so the token file can stay 600. /skills is where installed skills'
# files are mounted read-only (#403): an explicit mount point on the read-only root. It belongs to
# 1000 too, as /run/mindstone-sandbox does: Docker fills a named volume from a container's image each
# time one mounts it while it is still empty, so the sandbox can decide the skill-files volume's owner
# before the gateway (uid 1000) has written to it. The sandbox's mount stays read-only.
RUN usermod -l sandbox -d /workspace node && groupmod -n sandbox node \
  && mkdir -p /workspace /run/mindstone-sandbox /opt/mindstone-sandbox /skills /scratch \
  && chown 1000:1000 /workspace /run/mindstone-sandbox /skills

# The project folder (#613) may show another owner than the sandbox's uid (a VM's file sharing): git trusts it.
RUN git config --system --add safe.directory /workspace/project

COPY sandbox/server.mjs sandbox/git-sealed.mjs sandbox/reap.mjs /opt/mindstone-sandbox/

ENV SANDBOX_PORT=8080 \
    SANDBOX_TOKEN_FILE=/run/mindstone-sandbox/token \
    SANDBOX_WORKSPACE=/workspace

USER 1000:1000
WORKDIR /workspace
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=6 \
  CMD ["node", "-e", "fetch('http://127.0.0.1:8080/health').then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
# Exec form, no ENTRYPOINT of its own: the server must be PID 1 (no init) or docker-init's child (the stack's
# `init: true`), or its reaper stays off (#848, sandbox/reap.mjs rule 0). A shell in between turns it off.
CMD ["node", "/opt/mindstone-sandbox/server.mjs"]
