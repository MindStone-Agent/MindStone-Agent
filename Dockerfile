FROM node:24-bookworm-slim

RUN apt-get update \
  && apt-get install -y --no-install-recommends bash ca-certificates curl git ripgrep \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace/MindStone-Agent

COPY vendor/pi ./vendor/pi
COPY scripts ./scripts
COPY docs ./docs
COPY packages ./packages
COPY README.md TASK_STATUS.md package.json package-lock.json tsconfig.json tsconfig.base.json .gitignore ./

ENV PI_CODING_AGENT_DIR=/home/node/.pi/agent \
    PI_CODING_AGENT_SESSION_DIR=/home/node/.pi-sessions \
    PI_PACKAGE_DIR=/workspace/MindStone-Agent/vendor/pi/packages/coding-agent \
    MINDSTONE_AGENT_RUNTIME_DIR=/home/node/.mindstone-agent/runtime \
    MINDSTONE_AGENT_DATA_DIR=/home/node/.mindstone-agent/data \
    MINDSTONE_AGENT_GATEWAY_HOST=0.0.0.0 \
    MINDSTONE_AGENT_GATEWAY_PORT=19789 \
    PI_SKIP_VERSION_CHECK=1 \
    PI_OFFLINE=1

# .mindstone-sandbox holds the sandbox's token (#218); the stack mounts a volume there, which takes
# this folder's owner (node, uid 1000, the sandbox's uid too) on first use.
RUN mkdir -p /home/node/.pi/agent /home/node/.pi-sessions /home/node/.mindstone-agent /home/node/.mindstone-sandbox \
  && chown -R node:node /workspace/MindStone-Agent /home/node/.pi /home/node/.pi-sessions /home/node/.mindstone-agent /home/node/.mindstone-sandbox \
  && chmod 700 /home/node/.mindstone-sandbox
USER node

RUN cd vendor/pi && npm install && npm run build
RUN npm ci && npm run build:mindstone

ENTRYPOINT ["./scripts/pi-agent"]
