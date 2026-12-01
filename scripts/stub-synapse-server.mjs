#!/usr/bin/env node
// Local stub of the Synapse REST API for smoke tests. Implements the
// connector's call surface with the real server's shapes:
//   GET  /v1/auth/me                                   -> { handle, kind, account_id, display_name }
//   GET  /v1/messages?channel&since&before&mentions_me&limit&order
//        -> { messages, next_cursor, head_cursor }; cursor = base64url("<created_at>|<id>"),
//           strict (created_at, id) ordering, limit+1 has-more check. As on the real
//           server, 400 only for a MALFORMED cursor; a well-formed one is a position
//           even when no message has it.
// Mentions follow the real server (api/mentions.py): "@handle" not preceded by a
// word character, a letter then letters/digits/'_'/'-' (1-64), lower-cased, and
// only handles of accounts that exist (STUB_SYNAPSE_HANDLE, STUB_SYNAPSE_ACCOUNTS
// and every sender that has posted) are listed in mentioned_handles.
//   POST /v1/messages {channel, body, body_format, thread_id?, reply_to?} -> 201 message
// Test control endpoints:
//   POST /_test/push   {channel, sender_handle, sender_kind?, body, thread_id?, reply_to?, listed_channel?} -> message
//                      (listed_channel: the channel the message CLAIMS in GET responses, to test a mismatch)
//   GET  /_test/posted                     -> messages posted through POST /v1/messages
//   POST /_test/clear-posted               -> forget the posted list (later checks count from zero)
//   POST /_test/ignore-before {on}         -> act like an older server without `before`: ignore it
//   GET  /_test/requests                   -> [{ t, method, path, query, status }] for /v1/* calls
//   POST /_test/fail   {status, count}     -> the next <count> /v1/* calls answer <status>
//                      (with order: only GET /v1/messages calls with that order, e.g. history fetches)
//   POST /_test/drop   {count}             -> the next <count> /v1/* calls get their socket destroyed
//   POST /_test/token  {token}             -> change the accepted bearer token
//   POST /_test/stuck  {channel, mode}     -> polls (with since) of <channel> misbehave: mode "same" always
//                      answers one fixed page, next_cursor and head_cursor; "rotate" alternates
//                      head_cursor between two messages with a next_cursor every time; "off" stops
// A rejected token gets 401 with a detail that ECHOES the presented token, so
// the smoke proves the connector redacts a server that leaks it back.

import { createServer } from "node:http";
import { randomUUID } from "node:crypto";

const PORT = Number(process.env.STUB_SYNAPSE_PORT ?? "19841");
let token = process.env.STUB_SYNAPSE_TOKEN ?? "stub-synapse-token";
const HANDLE = process.env.STUB_SYNAPSE_HANDLE ?? "assistant";
const CHANNELS = (process.env.STUB_SYNAPSE_CHANNELS ?? "general,ops").split(",").filter(Boolean);
const FORBIDDEN = (process.env.STUB_SYNAPSE_FORBIDDEN ?? "").split(",").filter(Boolean);
const accounts = new Set([HANDLE, ...(process.env.STUB_SYNAPSE_ACCOUNTS ?? "").split(",").filter(Boolean)].map((h) => h.toLowerCase()));

const messages = []; // all channels, in creation order
const posted = [];
const requests = [];
let failNext = { status: 0, count: 0, order: undefined };
let dropNext = 0;
let stuck = { channel: "", mode: "off", flip: 0 };
let ignoreBefore = false;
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

// api/mentions.py: (?<![\w])@([a-zA-Z][a-zA-Z0-9_\-]{0,63}); Python's \w is Unicode-aware.
const MENTION_RE = /(?<![\p{L}\p{N}_])@([a-zA-Z][a-zA-Z0-9_-]{0,63})/gu;
function mentionsIn(body) {
  const handles = [...new Set([...String(body).matchAll(MENTION_RE)].map((match) => match[1].toLowerCase()))];
  return handles.filter((handle) => accounts.has(handle));
}

function createMessage({ channel, sender_handle, sender_kind, body, thread_id, reply_to, listed_channel }) {
  seq += 1;
  if (sender_handle) accounts.add(String(sender_handle).toLowerCase());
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
    _listed: listed_channel ?? channel,
  };
  messages.push(message);
  return message;
}

const publicMessage = ({ _seq, _listed, ...rest }) => ({ ...rest, channel: _listed });
const encodeCursor = (m) => Buffer.from(`${m.created_at}|${m.id}`, "utf-8").toString("base64url");
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** -> [created_at, id]; throws only when the cursor is malformed (the real server's only 400). */
function decodeCursor(cursor) {
  const raw = Buffer.from(cursor, "base64url").toString("utf-8");
  const cut = raw.indexOf("|");
  const ts = raw.slice(0, cut);
  const id = raw.slice(cut + 1).toLowerCase();
  if (cut < 0 || Number.isNaN(Date.parse(ts)) || !UUID_RE.test(id)) throw new Error("invalid cursor");
  return [new Date(ts).toISOString(), id];
}
/** Strictly after the cursor position: (created_at > ts) OR (created_at == ts AND id > mid). */
const after = (m, [ts, id]) => m.created_at > ts || (m.created_at === ts && m.id > id);
const samePosition = (m, [ts, id]) => m.created_at === ts && m.id === id;

const server = createServer(async (req, res) => {
  try {
    const url = new URL(req.url ?? "/", "http://localhost");

    if (url.pathname.startsWith("/_test/")) {
      if (req.method === "POST" && url.pathname === "/_test/push") {
        const body = await readBody(req);
        return json(res, 200, publicMessage(createMessage(body)));
      }
      if (req.method === "GET" && url.pathname === "/_test/posted") return json(res, 200, { posted });
      if (req.method === "POST" && url.pathname === "/_test/ignore-before") {
        const body = await readBody(req);
        ignoreBefore = body.on === true;
        return json(res, 200, { ok: true });
      }
      if (req.method === "POST" && url.pathname === "/_test/clear-posted") {
        posted.length = 0;
        return json(res, 200, { ok: true });
      }
      if (req.method === "GET" && url.pathname === "/_test/requests") return json(res, 200, { requests });
      if (req.method === "POST" && url.pathname === "/_test/fail") {
        const body = await readBody(req);
        // order (optional): fail only GET /v1/messages requests with that order, e.g. "desc" for history fetches.
        failNext = { status: Number(body.status ?? 500), count: Number(body.count ?? 1), order: body.order ? String(body.order) : undefined };
        return json(res, 200, { ok: true });
      }
      if (req.method === "POST" && url.pathname === "/_test/drop") {
        const body = await readBody(req);
        dropNext = Number(body.count ?? 1);
        return json(res, 200, { ok: true });
      }
      if (req.method === "POST" && url.pathname === "/_test/stuck") {
        const body = await readBody(req);
        stuck = { channel: String(body.channel ?? ""), mode: String(body.mode ?? "off"), flip: 0 };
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
    if (failNext.count > 0 && (!failNext.order || url.searchParams.get("order") === failNext.order)) {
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
        let position;
        try {
          position = decodeCursor(since);
        } catch {
          return reply(400, { detail: "Invalid `since` cursor" });
        }
        if (stuck.mode !== "off" && stuck.channel === channel && rows.length >= 2) {
          // A misbehaving server: the page never ends (see /_test/stuck).
          const [a, b] = rows.slice(-2);
          const head = stuck.mode === "rotate" && (stuck.flip++ % 2 === 1) ? b : a;
          return reply(200, { messages: [publicMessage(a)], next_cursor: encodeCursor(a), head_cursor: encodeCursor(head) });
        }
        rows = rows.filter((m) => after(m, position));
      }
      const before = ignoreBefore ? null : url.searchParams.get("before");
      if (before) {
        // Scrollback, as on the real server: strictly older than the cursor.
        let position;
        try {
          position = decodeCursor(before);
        } catch {
          return reply(400, { detail: "Invalid `before` cursor" });
        }
        rows = rows.filter((m) => !after(m, position) && !samePosition(m, position));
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
