# Local MCP on your own tailnet

Poki's app can answer MCP on this iPhone without a relay, over the tailnet you already have.
`Settings › External Connections › Local MCP (Tailscale)` turns it on and shows two things:

- **Address**: `http://<tailnet address>:47830/mcp`
- **Token**: a connector secret, sent as `Authorization: Bearer <token>`

Add that address as an HTTP MCP server in the client, with the token as a Bearer header. Nothing
else is needed: no Cloudflare account, no Worker, no relay address.

## What it is

The listener speaks Streamable HTTP with JSON answers (`POST /mcp`; `GET` is 405, `DELETE` ends the
session). Every request is handed to the same `PokiCore.handle` the relay forwards to, so `look`,
`do`, approvals, receipts and sessions behave exactly as they do through a relay. `GET /health`
answers `{"ok":true,...}` without a token.

It is the owner's own door, not a second product:

- **Tailnet only.** A connection whose address is not `100.64.0.0/10`, the phone's loopback, or
  Tailscale's `fd7a:115c:a1e0::/48` is dropped before its request is read. The phone's Wi-Fi
  network cannot reach the port.
- **A token, not a URL secret.** The token is generated on the phone and kept in the Keychain as a
  connector secret, so it appears in Agents as `Local MCP` and `Revoke` ends it at once; `New Token`
  replaces it. It never enters a URL, a log line or a screenshot.
- **No OAuth.** The client sends the Bearer header itself. There is no authorization server here.
- **JSON only.** No SSE stream: a client that insists on `text/event-stream` alone will not work;
  the relay path remains for those clients.
- **Foreground life.** Like the relay, the listener lives only while Poki is on. iOS suspends the
  app in the background unless Poki's keeper is running; the address is dead when the phone is
  asleep.

## Test from a computer on the tailnet

```sh
curl -s http://100.x.y.z:47830/health
curl -s http://100.x.y.z:47830/mcp \
  -H "Authorization: Bearer $POKI_LOCAL_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"curl","version":"1"}}}'
```

The initialize answer carries `mcp-session-id`; send it on the next calls:

```sh
curl -s http://100.x.y.z:47830/mcp \
  -H "Authorization: Bearer $POKI_LOCAL_TOKEN" \
  -H "Content-Type: application/json" \
  -H "mcp-session-id: <id>" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

## Port

47830, chosen away from the daemon's 47825 and WDA's 8100. It is a constant, not a setting: one
address per phone, and nothing to drift.

## When to use it, and when not

Use it on a tailnet you control, for a client that can send a Bearer header and accept JSON answers.
Do not expose it through a router, a port forward or a public reverse proxy: the token is the only
boundary once a packet reaches the listener. If a client needs OAuth or HTTPS, the relay path (a
Cloudflare Worker you deploy) is the supported one.
