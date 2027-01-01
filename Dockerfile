FROM node:24-bookworm-slim

RUN apt-get update \
  && apt-get install -y --no-install-recommends bash ca-certificates curl git ripgrep \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace/MindStone-Agent

COPY vendor/pi ./vendor/pi
COPY scripts ./scripts
COPY docs ./docs
COPY packages ./packages
# The egress proxy's rules, which the gateway's web_fetch imports (#342): one module for both.
COPY sandbox/egress/proxy.mjs ./sandbox/egress/proxy.mjs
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

# .mindstone-sandbox holds the sandbox's token (#218), .mindstone-egress the sandbox's egress
# allow-list (#220), and .mindstone-skill-files installed skills' files for the sandbox (#403); the stack
# mounts a volume on each, which takes this folder's owner (node, uid 1000, the sandbox's and the egress
# proxy's uid too) on first use.
RUN mkdir -p /home/node/.pi/agent /home/node/.pi-sessions /home/node/.mindstone-agent /home/node/.mindstone-sandbox /home/node/.mindstone-egress /home/node/.mindstone-skill-files \
  && chown -R node:node /workspace/MindStone-Agent /home/node/.pi /home/node/.pi-sessions /home/node/.mindstone-agent /home/node/.mindstone-sandbox /home/node/.mindstone-egress /home/node/.mindstone-skill-files \
  && chmod 700 /home/node/.mindstone-sandbox \
  && chmod 755 /home/node/.mindstone-egress /home/node/.mindstone-skill-files \
  && install -d -o node -g node -m 0750 /run/mindstone-manager \
  && install -d -o 10402 -g 10402 -m 0755 /run/mindstone-egress-map
USER node

RUN cd vendor/pi && npm install && npm run build
RUN npm ci && npm run build:mindstone

ENTRYPOINT ["./scripts/pi-agent"]
