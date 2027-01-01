# MindStone sandbox egress proxy (#220): the sandbox's only way out, to the names on
# sandbox.egress.allow. deploy/docker/compose.yml runs it read-only, as uid 1000, with no capabilities.
# Pinned by digest: node 24.21.0 on Debian bookworm, slim (the sandbox's base too).
FROM node:24.21.0-bookworm-slim@sha256:d6aa754f16b3197301076f047b5def2f02ea1dbbc2ca920407d46d7ec7f87b20
WORKDIR /app
COPY sandbox/egress/proxy.mjs /app/proxy.mjs
# The allow-list volume's mount point, owned by uid 1000 (the gateway's node user): a fresh volume
# takes this folder's owner whichever container mounts it first, so the gateway can always write it.
RUN mkdir -p /run/mindstone-egress && chown 1000:1000 /run/mindstone-egress && chmod 755 /run/mindstone-egress \
  && install -d -o 10402 -g 10402 -m 0755 /run/mindstone-egress-map
USER 1000:1000
EXPOSE 3128
CMD ["node", "/app/proxy.mjs"]
