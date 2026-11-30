#!/usr/bin/env node
// Local stub of the Synapse REST API for smoke tests. Implements the
// connector's call surface with the real server's shapes:
//   GET  /v1/auth/me                                   -> { handle, kind, account_id, display_name }
//   GET  /v1/messages?channel&since&mentions_me&limit&order
//        -> { messages, next_cursor, head_cursor }; cursor = base64url("<created_at>|<id>"),
//           strict (created_at, id) ordering, 400 on an unknown cursor, limit+1 has-more check
//   POST /v1/messages {channel, body, body_format, thread_id?, reply_to?} -> 201 message
// Test control endpoints:
//   POST /_test/push   {channel, sender_handle, sender_kind?, body, thread_id?, reply_to?} -> message
//   GET  /_test/posted                     -> messages posted through POST /v1/messages
//   GET  /_test/requests                   -> [{ t, method, path, query, status }] for /v1/* calls
//   POST /_test/fail   {status, count}     -> the next <count> /v1/* calls answer <status>
//   POST /_test/drop   {count}             -> the next <count> /v1/* calls get their socket destroyed
//   POST /_test/token  {token}             -> change the accepted bearer token
// A rejected token gets 401 with a detail that ECHOES the presented token, so
// the smoke proves the connector redacts a server that leaks it back.

import { createServer } from "node:http";
import { randomUUID } from "node:crypto";

const PORT = Number(process.env.STUB_SYNAPSE_PORT ?? "19841");
let token = process.env.STUB_SYNAPSE_TOKEN ?? "stub-synapse-token";
const HANDLE = process.env.STUB_SYNAPSE_HANDLE ?? "assistant";
const CHANNELS = (process.env.STUB_SYNAPSE_CHANNELS ?? "general,ops").split(",").filter(Boolean);
const FORBIDDEN = (process.env.STUB_SYNAPSE_FORBIDDEN ?? "").split(",").filter(Boolean);

const messages = []; // all channels, in creation order
const posted = [];
const requests = [];
let failNext = { status: 0, count: 0 };
let dropNext = 0;
let seq = 0;
const BASE_TIME = Date.parse("2026-01-01T00:00:00.000Z");

function json(res, status, body) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify(body));
}

async function readBody(req) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const raw = Buffer.concat(chunks).toString("utf-8");
  return raw ? JSON.parse(raw) : {};
}

function mentionsIn(body) {
  return [...new Set([...String(body).matchAll(/@([a-z0-9][a-z0-9._-]{0,63})/gi)].map((match) => match[1].toLowerCase()))];
}

function createMessage({ channel, sender_handle, sender_kind, body, thread_id, reply_to }) {
  seq += 1;
  const message = {
    id: randomUUID(),
    channel,
    thread_id: thread_id ?? null,
    reply_to: reply_to ?? null,
    sender_handle,
    sender_kind: sender_kind ?? "human",
    body,
    body_format: "markdown",
    created_at: new Date(BASE_TIME + seq).toISOString(),
    edited_at: null,
    mentioned_handles: mentionsIn(body),
    _seq: seq,
  };
  messages.push(message);
  return message;
}

const publicMessage = ({ _seq, ...rest }) => rest;
const encodeCursor = (m) => Buffer.from(`${m.created_at}|${m.id}`, "utf-8").toString("base64url");
function decodeCursor(cursor) {
  const raw = Buffer.from(cursor, "base64url").toString("utf-8");
  const [, id] = raw.split("|");
  const found = messages.find((m) => m.id === id);
  if (!found) throw new Error("invalid cursor");
  return found._seq;
}

const server = createServer(async (req, res) => {
  try {
    const url = new URL(req.url ?? "/", "http://localhost");

    if (url.pathname.startsWith("/_test/")) {
      if (req.method === "POST" && url.pathname === "/_test/push") {
        const body = await readBody(req);
        return json(res, 200, publicMessage(createMessage(body)));
      }
      if (req.method === "GET" && url.pathname === "/_test/posted") return json(res, 200, { posted });
      if (req.method === "GET" && url.pathname === "/_test/requests") return json(res, 200, { requests });
      if (req.method === "POST" && url.pathname === "/_test/fail") {
        const body = await readBody(req);
        failNext = { status: Number(body.status ?? 500), count: Number(body.count ?? 1) };
        return json(res, 200, { ok: true });
      }
      if (req.method === "POST" && url.pathname === "/_test/drop") {
        const body = await readBody(req);
        dropNext = Number(body.count ?? 1);
        return json(res, 200, { ok: true });
      }
      if (req.method === "POST" && url.pathname === "/_test/token") {
        const body = await readBody(req);
        token = String(body.token);
        return json(res, 200, { ok: true });
      }
      return json(res, 404, { detail: "Not Found" });
    }

    const record = { t: Date.now(), method: req.method, path: url.pathname, query: Object.fromEntries(url.searchParams), status: 0 };
    requests.push(record);
    const reply = (status, body) => {
      record.status = status;
      json(res, status, body);
    };

    if (dropNext > 0) {
      dropNext -= 1;
      record.status = -1;
      req.socket.destroy();
      return;
    }
    if (failNext.count > 0) {
      failNext.count -= 1;
      return reply(failNext.status, { detail: `stub failure ${failNext.status}` });
    }

    const auth = req.headers.authorization ?? "";
    const presented = auth.startsWith("Bearer ") ? auth.slice("Bearer ".length) : "";
    if (presented !== token) return reply(401, { detail: `Invalid token: ${presented}` });

    if (req.method === "GET" && url.pathname === "/v1/auth/me") {
      return reply(200, { handle: HANDLE, kind: "agent", account_id: "acct-stub", display_name: "Stub Assistant" });
    }

    if (req.method === "GET" && url.pathname === "/v1/messages") {
      const channel = url.searchParams.get("channel") ?? "";
      if (FORBIDDEN.includes(channel)) return reply(403, { detail: "Not a member of this channel" });
      if (!CHANNELS.includes(channel)) return reply(404, { detail: "Channel not found" });
      const limit = Math.min(200, Math.max(1, Number(url.searchParams.get("limit") ?? "50")));
      const order = url.searchParams.get("order") ?? "asc";
      let rows = messages.filter((m) => m.channel === channel);
      const since = url.searchParams.get("since");
      if (since) {
        let after;
        try {
          after = decodeCursor(since);
        } catch {
          return reply(400, { detail: "Invalid `since` cursor" });
        }
        rows = rows.filter((m) => m._seq > after);
      }
      if (url.searchParams.get("mentions_me") === "true") rows = rows.filter((m) => m.mentioned_handles.includes(HANDLE));
      rows = order === "desc" ? [...rows].reverse() : rows;
      const hasMore = rows.length > limit;
      const page = rows.slice(0, limit);
      const newest = page.reduce((best, m) => (!best || m._seq > best._seq ? m : best), undefined);
      return reply(200, {
        messages: page.map(publicMessage),
        next_cursor: hasMore && page.length ? encodeCursor(page[page.length - 1]) : null,
        head_cursor: newest ? encodeCursor(newest) : null,
      });
    }

    if (req.method === "POST" && url.pathname === "/v1/messages") {
      const body = await readBody(req);
      if (!CHANNELS.includes(body.channel) || FORBIDDEN.includes(body.channel)) return reply(403, { detail: "Cannot post to this channel" });
      if (typeof body.body !== "string" || body.body.length < 1 || body.body.length > 16000) return reply(422, { detail: "body length" });
      const message = createMessage({ channel: body.channel, sender_handle: HANDLE, sender_kind: "agent", body: body.body, thread_id: body.thread_id, reply_to: body.reply_to });
      const out = publicMessage(message);
      posted.push({ ...out, request: body });
      return reply(201, out);
    }

    return reply(404, { detail: "Not Found" });
  } catch (error) {
    json(res, 500, { detail: String(error) });
  }
});

server.listen(PORT, "127.0.0.1", () => {
  process.stdout.write(`stub synapse listening on ${PORT}\n`);
});
