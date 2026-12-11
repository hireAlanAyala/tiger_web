# Auth Through the Pipeline

**Superseded (2026-12-11) by `decision-sessions.md`.** The cookie now
holds a visitor and a user; it is resolved once per request in
`try_dispatch` (`resolve_identity`), kept on the connection, and every
CALL carries both ids; a handle answers a sign-in or sign-out
(`SessionAction`: `none`, `sign_in`, `sign_out`) and the server sets the
cookie after the commit. What follows is the record of the earlier
design, kept for its reasoning.

## Decision

Auth resolution moved from server.zig into the state machine's
prefetch/execute pipeline. The server passes raw credentials on the
message. The state machine resolves identity during prefetch and
produces session actions during execute. The server never imports
auth.zig or knows what auth strategy is in use.

## Why

**Auth is domain logic.** Login, logout, session management, permission
checks are operations the application defines, not transport mechanics.
The framework exposes the seam; the user owns the strategy.

**Prefetch/execute handles the hard cases.** Cookie verification is a
fast HMAC check. But remote auth (JWT JWKS refresh, API key validation,
OAuth token introspection) requires storage reads and possibly network
calls. The pipeline already handles storage reads with back-pressure
(returns null = retry next tick). Auth benefits from the same mechanism.

**Single responsibility.** Server.zig becomes pure plumbing: accept,
recv, tick, send, close. No cookie parsing, no session logic, no
secret_key field.

## Implementation

`resolve_credential()` in state_machine.zig, called by the server's
route step (`commit_route`) with the request's cookie value, where the
request's bytes are; the message carries no cookie:
- Verifies cookie HMAC via auth.zig
- The server keeps the resolved identity on the slot (`slot.identity`)
- If no credential or invalid: mints anonymous visitor ID

`apply_auth_response()` post-execute:
- Translates `session_action` (.set_authenticated, .clear, .none)
  into cookie header bytes on the response

## Alternatives explored

**Separate auth middleware step before pipeline.** Rejected — creates
a special case. Auth would be the only thing that runs outside the
prefetch/execute model. The pipeline already does what auth needs.

**Auth in server.zig (original).** Worked for cookies. Breaks for any
auth strategy requiring storage reads. The server shouldn't know what
auth strategy is in use.
