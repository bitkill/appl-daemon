# Raw MCP calls against appl-daemon

The daemon's MCP layer is plain HTTP — any machine that can reach the endpoint
can drive the tools with curl, no client library needed. Use this when the
agent-side tool path is unavailable (server installed mid-session, tools not in
the session's deferred catalog, circuit-breaker cooldown) or when a scripted
client is wanted for auth tests.

## Where to run it

Run on the Mac itself (Hermes `terminal` with `device="user"`) against
`http://127.0.0.1:<port>/mcp` — that keeps the token off the network. Port:
`lsof -nP -iTCP -sTCP:LISTEN | grep -i appl`. Token:
`defaults read com.rui.appl-daemon server.token`. The HTTPS tailnet endpoint
(`https://appl-daemon.<tailnet>.ts.net/mcp`) works from anywhere that can
reach the tailnet; Hermes installs it with the token as a secret env var
(`${APPL_TOKEN}` in `~/.hermes/config.yaml`).

## The handshake (streamable HTTP requires a session)

1. POST `initialize` with `Accept: application/json, text/event-stream` and
   grab `Mcp-Session-Id` from the **response headers** (not the body):

       SID=$(curl -s -D - -o /dev/null \
         -H "Authorization: Bearer $TOKEN" \
         -H 'Content-Type: application/json' \
         -H 'Accept: application/json, text/event-stream' \
         -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"hermes","version":"1.0"}}}' \
         "$URL" | tr -d '\r' | awk -F': ' 'tolower($1)=="mcp-session-id"{print $2}')

   Without the session id the next call fails with `Missing Mcp-Session-Id;
   send initialize first`.
2. POST `notifications/initialized` with the session header (swallow the 202).
3. POST `tools/call` (or `tools/list`) with `Mcp-Session-Id: $SID` plus the
   bearer header.

## Reading the reply

The response is SSE: the JSON-RPC result sits in `data: {...}` lines. Filter
with `grep '^data: '` and parse **every** matching line with python/jq — do not
json-parse the raw stream. Long tool output can span several events. Do not
grep for a `^data: {"id` prefix to pick the reply: success results start
`{"id":...}` but **error replies start `"error" first** (`{"error":{...},"id":...}`),
so a prefix grep silently swallows the failure and the caller sees an empty
string. Grep `data: {.*`, strip the prefix, then select by the JSON-RPC id.

Apple ids are not UUIDs: Notes note/folder ids are `x-coredata://…` URLs and
Calendar event ids can be opaque Google-sync strings — never write an
id-extraction regex assuming hex-UUID shape, or every subsequent call goes out
with an empty id.

## Exercising new write tools on real data

When write paths land untested, drive them against the live daemon on scratch
items, not real ones, and clean up after:

1. **Create** a clearly-named scratch item (`…test scratch…`) in a real list/
   calendar/folder — ids come back from the create call.
2. **Mutate every field** the tool exposes, one call per field, reading the
   returned item each time — the update tools return the new state; verify it
   matches (start-only calendar move must keep the event's length; all-day
   toggle must normalize start/end).
3. **Hit the error paths**: the "nothing to update" (no fields passed) and
   bad-id / no-match / bad-folder cases. Each must fail cleanly, change nothing,
   and say exactly what was wrong.
4. **Delete and verify gone** with the list call on that container.

Mail is stateful on real messages: toggle `read`/`flagged` and restore the
   original state, verifying each flip via `mail_unread`. Skip `mail_move` and
   `mail_delete` unless there is a disposable message — they touch real mail.

## Auth test matrix

- initialize with the token → 200 + session header; without → 401.
- `404 page not found` from a tailnet hostname means no serve/tsnet mapping
  exists at that path yet, not an auth problem.
