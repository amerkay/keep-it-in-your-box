# The credential broker

A host-side sidecar holds each real credential and adds it to requests on their way out. `~/.keep-it-in-your-box/`, where credentials and route definitions live, is not mounted here, so a session can't change its own brokering.

## Adding a service

Hand the user one command for a **host terminal**. Never write a definition, pick a port or ask for the secret: the command prompts for it, hidden, and prints the route's URL. A new route works only once every session for this project is closed and `kib` is run again.

```bash
kib broker add linear --url https://mcp.linear.app/sse --header "Authorization: Bearer" --mcp-name linear
```

- `--url` includes the endpoint's path (`/sse`, `/mcp`).
- Bare `kib broker add` asks the questions instead.
- `--oauth [--scope <scope>]` replaces `--header` for a service that only issues expiring OAuth 2.0 tokens; the broker mints and renews them.
- `--allow-path <prefix>`, repeatable: suggest one per path set the service needs. With none, the route may reach every path on that host.
- `--mcp-name <name>` only for a real MCP server. Without it the route is REST: call it with curl.
- `kib broker status` lists every route.

## Entries already in the config

A brokered MCP is a URL with no header: `http://kib-broker:8100/mcp/<name>…`. A locally-run MCP server can't be brokered. kib rewrites entries marked `_kibBroker` whenever it creates the container. Never add a header or token to one, or point it at the real upstream.

## Remote Control (`/rc`)

It needs `kib --rc`, run by the user in a host terminal, and starts once the container is recreated. The project then has its own unbrokered claude.ai login (`/login` once in the box), marked by `KIB_REMOTE_CONTROL=1`. Never make `/rc` work another way: not by unsetting `ANTHROPIC_BASE_URL`, not by changing the placeholder, not with `/login` in a brokered box.
