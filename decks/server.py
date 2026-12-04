"""MindStone deck service: one MCP tool, `build_deck`, that returns a .pptx.

A small Model Context Protocol server over HTTP (JSON answers), written against
the standard library so the only package it needs is python-pptx. It makes no
outbound connection and writes no file: a deck is built in memory and returned
in the tool's answer as an embedded resource, which the MindStone gateway keeps
and gives the person a download link for.

    DECKS_PORT          port to listen on (8080)
    DECKS_HOST          address to listen on (0.0.0.0: the container's own network)
    DECKS_TOKEN_FILE    a file holding the bearer token callers must send (optional)
    DECKS_BRAND_DIR     a brand pack folder (see deck.py); optional
"""

from __future__ import annotations

import base64
import gc
import hmac
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import deck

SERVER_NAME = "mindstone-decks"
SERVER_VERSION = "0.1.0"
#: The protocol versions this server speaks; the newest is offered when the caller names another.
PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
#: A request body past this is not read: the largest deck description is far smaller.
MAX_BODY_BYTES = 512 * 1024
#: A refused request's body up to this size is read and dropped before the answer, so the caller sees
#: the answer instead of a reset connection. A larger one is not read: the connection is just closed.
MAX_DISCARD_BYTES = 4 * 1024 * 1024
PPTX_TYPE = "application/vnd.openxmlformats-officedocument.presentationml.presentation"

TOOL = {
    "name": "build_deck",
    "description": (
        "Build a PowerPoint deck (.pptx) from a title and a list of slides, on the deployment's slide master when it has one. "
        "The file is returned to the person as a download; you get its name and size. "
        f"Limits: {deck.MAX_SLIDES} slides, {deck.MAX_BULLETS} lines a slide, tables of {deck.MAX_TABLE_COLUMNS} columns by {deck.MAX_TABLE_ROWS} rows. "
        "One call carries at most 500 values in all (every slide, field, list, line and cell counts as one) and 256 KiB, so a long deck needs short slides. "
        "Each slide has a layout: title (title and subtitle), section (a divider), bullets (title and lines), "
        "two_column (title, left lines, right lines) or table (title, columns, rows). Keep lines short; put detail in notes."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "title": {"type": "string", "description": "The deck's title. Also the file's name unless file_name is given."},
            "file_name": {"type": "string", "description": "Name for the file, without folders. .pptx is added."},
            "slides": {
                "type": "array",
                "description": "The slides, in order.",
                "items": {
                    "type": "object",
                    "properties": {
                        "layout": {"type": "string", "enum": list(deck.KINDS), "description": "The kind of slide. bullets when left out."},
                        "title": {"type": "string"},
                        "subtitle": {"type": "string", "description": "For title and section slides."},
                        "bullets": {"type": "array", "items": {"type": "string"}, "description": "For bullets slides: one line each."},
                        "left": {"type": "array", "items": {"type": "string"}, "description": "For two_column slides."},
                        "right": {"type": "array", "items": {"type": "string"}, "description": "For two_column slides."},
                        "table": {
                            "type": "object",
                            "description": "For table slides.",
                            "properties": {
                                "columns": {"type": "array", "items": {"type": "string"}},
                                "rows": {"type": "array", "items": {"type": "array", "items": {"type": "string"}}},
                            },
                            "required": ["columns", "rows"],
                        },
                        "notes": {"type": "string", "description": "Speaker notes."},
                    },
                    "required": ["title"],
                },
            },
        },
        "required": ["title", "slides"],
    },
}

#: Connections open at once, each its own thread: well under the container's 128 processes.
MAX_CONNECTIONS = 32
#: A connection's whole life, in seconds. The socket timeout bounds each read; this bounds a caller
#: that sends a byte at a time. A deck takes well under a second to build.
CONNECTION_SECONDS = 60

#: One deck at a time: building holds the whole file in memory.
_building = threading.Lock()
_brand = deck.Brand()
_token: str | None = None


def call_build_deck(arguments: object) -> dict:
    """The tool's answer: a text part and the file as an embedded resource, or an error the model can act on."""
    if not _building.acquire(timeout=20):
        return {"isError": True, "content": [{"type": "text", "text": "The deck service is busy building another deck. Try again in a moment."}]}
    try:
        data, built = deck.build(arguments, _brand)
    except deck.DeckError as error:
        return {"isError": True, "content": [{"type": "text", "text": f"The deck was not built: {error}."}]}
    except Exception as error:  # A fault in the builder or python-pptx: an answer, never a dropped connection.
        # The type only: the message can carry the deck's text, which is the person's own.
        print(f"build_deck failed: {type(error).__name__}", file=sys.stderr, flush=True)
        return {"isError": True, "content": [{"type": "text", "text": "The deck was not built: the deck service failed. An admin should check its log."}]}
    finally:
        # A built deck leaves cycles of XML objects behind; without this, memory grows deck by deck.
        gc.collect()
        _building.release()
    name = deck.file_name(arguments.get("file_name") if isinstance(arguments, dict) else None, built["title"])
    return {
        "content": [
            {"type": "text", "text": f"Built {name}: {built['slides']} slide(s), {max(1, len(data) // 1024)} KB."},
            {"type": "resource", "resource": {"uri": "file:///" + name.replace(" ", "%20"), "name": name, "mimeType": PPTX_TYPE, "blob": base64.b64encode(data).decode("ascii")}},
        ]
    }


def answer(message: object) -> tuple[int, dict | None]:
    """The HTTP status and JSON-RPC answer for one message (no answer for a notification)."""
    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0" or not isinstance(message.get("method"), str):
        return 400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "not a JSON-RPC 2.0 request"}}
    method, identifier, params = message["method"], message.get("id"), message.get("params")
    if "id" not in message:
        return 202, None
    def result(value: dict) -> tuple[int, dict]:
        return 200, {"jsonrpc": "2.0", "id": identifier, "result": value}
    def error(code: int, text: str) -> tuple[int, dict]:
        return 200, {"jsonrpc": "2.0", "id": identifier, "error": {"code": code, "message": text}}
    if method == "initialize":
        wanted = params.get("protocolVersion") if isinstance(params, dict) else None
        return result({"protocolVersion": wanted if wanted in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0], "capabilities": {"tools": {}}, "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION}})
    if method == "ping":
        return result({})
    if method == "tools/list":
        return result({"tools": [TOOL]})
    if method == "tools/call":
        if not isinstance(params, dict) or params.get("name") != TOOL["name"]:
            return error(-32602, "unknown tool")
        return result(call_build_deck(params.get("arguments")))
    return error(-32601, "method not found")


class Handler(BaseHTTPRequestHandler):
    server_version = SERVER_NAME
    sys_version = ""
    protocol_version = "HTTP/1.1"
    #: Seconds a connection may sit idle mid-request: a caller that stops sending can't hold a thread.
    timeout = 30

    def log_message(self, *_args) -> None:  # No request log: a deck's text is the person's own.
        return

    def _send(self, status: int, body: dict | None = None) -> None:
        """Answers, and closes the connection: one request a connection, so nothing unread can be taken for the next."""
        raw = b"" if body is None else json.dumps(body).encode("utf-8")
        self.close_connection = True
        self.send_response(status)
        if body is not None:
            self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(raw)

    def _refuse(self, status: int, body: dict | None = None) -> None:
        """Refuses a POST whose body was not read: drops a body of a sane size first, then answers."""
        try:
            left = int(self.headers.get("content-length", ""))
        except ValueError:
            left = -1
        if 0 < left <= MAX_DISCARD_BYTES and self.headers.get("transfer-encoding") is None:
            try:
                while left > 0:
                    chunk = self.rfile.read(min(left, 64 * 1024))
                    if not chunk:
                        break
                    left -= len(chunk)
            except OSError:
                return
        self._send(status, body)

    def _allowed(self) -> bool:
        if _token is None:
            return True
        given = self.headers.get("authorization", "")
        return hmac.compare_digest(given.encode("utf-8"), ("Bearer " + _token).encode("utf-8"))

    def do_GET(self) -> None:
        if self.path == "/health":
            self._send(200, {"ok": True})
        else:
            # No event stream is offered: the protocol's answer to GET on the endpoint is 405.
            self._send(405 if self.path == "/mcp" else 404)

    def do_DELETE(self) -> None:
        self._send(405 if self.path == "/mcp" else 404)

    def do_POST(self) -> None:
        if len(self.headers.get_all("content-length") or []) > 1 or self.headers.get("transfer-encoding") is not None:
            # Two lengths, or a length and chunks: which one counts is ambiguous, so neither does, and
            # nothing of the body is read.
            self._send(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "one Content-Length and no Transfer-Encoding, please"}})
            return
        if self.path != "/mcp":
            self._refuse(404)
            return
        if not self._allowed():
            self._refuse(401)
            return
        try:
            length = int(self.headers.get("content-length", ""))
        except ValueError:
            self._send(411)
            return
        if length < 0 or length > MAX_BODY_BYTES:
            self._refuse(413)
            return
        try:
            message = json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError, RecursionError):  # RecursionError: "[[[[..." nested past Python's limit.
            self._send(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "the body is not JSON"}})
            return
        status, body = answer(message)
        self._send(status, body)


class Server(ThreadingHTTPServer):
    """A thread a connection, at most MAX_CONNECTIONS at once, each cut after CONNECTION_SECONDS."""

    daemon_threads = True

    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self._slots = threading.BoundedSemaphore(MAX_CONNECTIONS)
        self._open: dict[socket.socket, float] = {}
        self._open_lock = threading.Lock()
        threading.Thread(target=self._reap, daemon=True).start()

    def process_request(self, request, client_address) -> None:
        if not self._slots.acquire(blocking=False):
            # Full: closed at once, rather than a thread the container may not have.
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._slots.release()
            raise

    def process_request_thread(self, request, client_address) -> None:
        with self._open_lock:
            self._open[request] = time.monotonic() + CONNECTION_SECONDS
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self._open_lock:
                self._open.pop(request, None)
            self._slots.release()

    def handle_error(self, request, client_address) -> None:
        """One line, the kind of failure only; a caller that went away is not worth a line."""
        kind = sys.exc_info()[0]
        if kind is not None and not issubclass(kind, (BrokenPipeError, ConnectionResetError, TimeoutError)):
            print(f"{SERVER_NAME}: a connection failed: {kind.__name__}", file=sys.stderr, flush=True)

    def _reap(self) -> None:
        while True:
            time.sleep(1)
            now = time.monotonic()
            with self._open_lock:
                late = [request for request, deadline in self._open.items() if deadline < now]
            for request in late:
                try:
                    request.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass


def main() -> None:
    global _brand, _token
    try:
        _brand = deck.load_brand(os.environ.get("DECKS_BRAND_DIR"))
        deck.check_brand(_brand)
    except (deck.DeckError, ValueError, OSError) as error:
        raise SystemExit(f"{SERVER_NAME}: the brand pack can't be used: {error}") from None
    token_file = os.environ.get("DECKS_TOKEN_FILE")
    if token_file:
        with open(token_file, "r", encoding="utf-8") as handle:
            _token = handle.read().strip()
        if not _token:
            raise SystemExit("DECKS_TOKEN_FILE is empty")
    host, port = os.environ.get("DECKS_HOST", "0.0.0.0"), int(os.environ.get("DECKS_PORT", "8080"))
    server = Server((host, port), Handler)
    print(f"{SERVER_NAME} {SERVER_VERSION} listening on {host}:{port}" + (" with a brand pack" if _brand.template or _brand.layouts or _brand.font else ""), file=sys.stderr, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
