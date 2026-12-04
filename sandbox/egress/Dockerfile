# MindStone sandbox egress proxy (#220): the sandbox's only way out, to the names on
# sandbox.egress.allow. deploy/docker/compose.yml runs it read-only, as uid 1000, with no capabilities.
# Pinned by digest: node 24.21.0 on Debian bookworm, slim (the sandbox's base too).
FROM node:24.21.0-bookworm-slim@sha256:d6aa754f16b3197301076f047b5def2f02ea1dbbc2ca920407d46d7ec7f87b20
WORKDIR /app
COPY sandbox/egress/proxy.mjs /app/proxy.mjs
USER 1000:1000
EXPOSE 3128
CMD ["node", "/app/proxy.mjs"]
