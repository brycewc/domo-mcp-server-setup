# Domo OAuth and MCP behavior

Notes the setup scripts rely on. Verified against modocorp.domo.com on 2026-12-02 with a dynamically registered
public client.

## Authorization server

- Metadata is public at `https://<host>/.well-known/oauth-authorization-server`. The scripts use it to check that a
  host is a Domo instance before signing in.
- Dynamic client registration at `POST /oauth2/register` accepts a public client
  (`token_endpoint_auth_method: none`) with a `http://127.0.0.1:<port>/callback` redirect URI. The scripts
  register a new client on every run, because a cached client would be tied to one loopback port.
- Registration responses carry `x-ratelimit-remaining` (9 after the first registration in an hour, resetting on the
  hour), so registrations look limited to about 10 per hour.
- The registration response includes `registration_client_uri` and `registration_access_token` (RFC 7592).
  `DELETE` on that URI with the token as a bearer returns 204, and the client is gone (`GET` then returns 404).
  The token is returned only once, so a client whose token was lost cannot be deleted this way. With any other
  bearer, `GET` returns 401 for a client that exists and 404 for one that doesn't.
- `POST /oauth2/revoke` with `token=<refresh token>` and `client_id` (no secret) returns 200 and also invalidates
  the access token right away.
- The scripts revoke the refresh token and delete their client as soon as discovery finishes, and on any earlier
  exit (error, timeout, Ctrl+C), so no client is left behind.
- `/oauth2/authorize` takes PKCE S256, `state`, `scope=ai:read ai:execute`, and `resource=https://<host>/mcp`.
  The callback returns `code` and `state`, or `error` and `error_description`.
- `/oauth2/token` returns `access_token` (a JWT, about 1 hour), `refresh_token`, `scope`, and `token_type`.

## What one token can reach

- The token's `aud` is `https://<host>/mcp`, yet it works for every toolkit under `/mcp/toolkits/<id>` and for
  the AI Library catalog REST API. One sign-in covers discovery.
- A refresh with a different `resource` (a toolkit URL) fails with `invalid_target`. Per-toolkit tokens are not
  needed and not possible this way.

## Catalog

- `POST /api/ai/v1/toolkits/search` with `{"offset":0,"limit":50}`; page until `pageContext.totalCount`.
- Custom toolkits can fill the first pages, so Domo-provided ones (`type: DOMO_PROVIDED`) may only appear later.
- Some live Domo-provided toolkits are not listed (`data_dictionary_toolkit`, `forms_toolkit`,
  `publications_toolkit` on most instances), so the scripts probe every toolkit in `toolkits.json` whether or not
  the catalog lists it. The catalog only supplies display names and custom toolkits.
- `/mcp/toolkits?toolkitIds=a,b,c` serves several toolkits from one MCP server, which is how the grouped servers
  are built. The scripts still probe each toolkit on its own at `/mcp/toolkits/<id>` to decide which IDs to include.

## Proving a toolkit is live

- Unauthenticated calls return 401 for any toolkit ID, real or not.
- With a token, `initialize` returns 200 and a session for any ID. A made-up ID fails only at `tools/list`,
  with JSON-RPC error `-32603`. A live toolkit returns its tools. Responses may be JSON or SSE (`data:` lines).

## Clients

- `code --add-mcp` silently replaces a server with the same name and rewrites `mcp.json` without its comments,
  so the scripts edit `mcp.json` directly instead (with a backup) and check for name clashes first.
- `claude mcp add` has no check for an existing URL under another name, so the scripts read the user-scope
  servers in `.claude.json` first. `claude mcp login <name>` starts a server's OAuth flow from the terminal.
- GitHub Copilot CLI reads `$COPILOT_HOME/mcp-config.json`, falling back to `~/.copilot/mcp-config.json`. The
  GitHub Copilot desktop app uses the same file, so the `copilot-cli` target sets up both. (The separate Copilot
  desktop app, without "GitHub", doesn't support custom MCP servers.)
- Antigravity accepts `url` as well as `serverUrl` for remote servers; the scripts write `url` to match the
  other clients.
