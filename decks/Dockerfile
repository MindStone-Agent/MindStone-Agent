# MindStone deck service: an MCP server with one tool that builds a .pptx (decks/server.py).
# No secrets, no MindStone code, no network but the gateway's: deploy/docker/compose.decks.yml, an
# override file that is off unless added, puts it on an internal network of its own.
# Pinned by digest: python 3.13 on Debian bookworm, slim, as the tag stood on 2026-12-04.
FROM python:3.13-slim-bookworm@sha256:f0fa218d5b06f9b9235024fa061cde2cb141f726de52134471053d2d9b5324a3

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

# Every package by exact version and hash; wheels only, so nothing is compiled or run at install.
COPY decks/requirements.txt /opt/mindstone-decks/requirements.txt
RUN pip install --require-hashes --only-binary=:all: -r /opt/mindstone-decks/requirements.txt

COPY decks/deck.py decks/server.py /opt/mindstone-decks/

# uid/gid 1000, as the stack's other services. /brand is where a brand pack is mounted, read-only.
RUN groupadd --gid 1000 decks && useradd --uid 1000 --gid 1000 --no-create-home --shell /usr/sbin/nologin decks \
  && mkdir -p /brand

ENV DECKS_PORT=8080 \
    DECKS_BRAND_DIR=/brand

USER 1000:1000
WORKDIR /opt/mindstone-decks
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=6 \
  CMD ["python", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=2).status == 200 else 1)"]
CMD ["python", "/opt/mindstone-decks/server.py"]
