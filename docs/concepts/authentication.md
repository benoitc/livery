# Authentication

This page explains how Livery's authentication pieces fit together: which
ones run on every request, which ones you mount as routes, which ones you
call from your own handlers, and where each keeps its state. Read it
before you add authentication to a service, or before you change
anything in `src/auth/`. The how-to guides cover each task; this page is
the map between them.

## Three families

Every module in `src/auth/` belongs to one of three jobs:

```
  verify a caller            sign a user in              call out with credentials
  (on every request)         (browser flows)             (your service as a client)

  livery_auth_bearer         livery_auth_login (OIDC)    livery_auth_token
  livery_auth_introspect     livery_auth_passkey           used by the client layer
         │                   livery_auth_backchannel       livery_client_oauth
         │                   livery_auth_session
         │                          │
         └── helpers: livery_auth, livery_auth_jose, livery_auth_jwks,
             livery_auth_dpop, livery_auth_binding, livery_auth_stepup,
             livery_auth_challenge, livery_auth_resource,
             livery_auth_totp, livery_auth_webauthn
```

**Verify a caller.** An API checks a token on each request.
`livery_auth_bearer` verifies a JWT against the issuer's keys;
`livery_auth_introspect` asks the authorization server about an opaque
token. Both then apply the same checks: the token may have to be bound
to the client (a certificate or a DPoP key, `livery_auth_binding`), the
sign-in may have to be strong or recent enough (`livery_auth_stepup`),
and the token must carry the scopes the route needs.

**Sign a user in.** A web app sends a browser through a sign-in and
remembers it. `livery_auth_login` runs the OpenID Connect code flow,
`livery_auth_passkey` registers and checks passkeys, and both end by
setting a signed session cookie. `livery_auth_session` reads that cookie
on later requests. `livery_auth_backchannel` lets the identity provider
end those sessions when the user signs out there.

**Call out with credentials.** When your service calls another API,
`livery_auth_token` gets tokens from an authorization server, and the
`livery_client_oauth` layer adds them to outgoing requests. See
[The outbound client](outbound-client.md).

## Middleware, routes and helpers

What you do with each module depends on its kind:

| Kind | Modules | What you do |
|---|---|---|
| Middleware | `livery_auth_bearer`, `livery_auth_introspect`, `livery_auth_session` | put it in a stack, for the whole service or one route |
| Routes | `livery_auth_login:routes/1`, `livery_auth_passkey:routes/1`, `livery_auth_backchannel:handler/1`, `livery_auth_resource:handler/1` | add them to your router |
| Helpers | `livery_auth`, `livery_auth_jwks`, `livery_auth_oidc`, `livery_auth_totp`, `livery_auth_webauthn`, `livery_auth_session:sign/2` | call them from your handlers |

The middleware put what they learned on the request, as metadata:
the token's claims under `user` (read them with `livery_ext:user/1`) and
the session data under `session` (read it with `livery_ext:session/1`).

## Where state lives

Most checks need no state: a JWT or a signed cookie carries what is
needed. What does need state is kept like this:

| State | Kept in | In a cluster |
|---|---|---|
| issuers' key sets | `persistent_term`, refreshed after a TTL or when a key is missing | each node fetches its own copy, which is fine |
| used DPoP proofs, passkey challenges, logout token ids | `livery_auth_dpop_store`, an ETS table | per node: pass `dpop_replay` or `challenge_replay` to use a shared store |
| sessions | the signed cookie; with a `store`, also a record per session | `livery_auth_session_ets` is per node: implement `livery_auth_session_store` on shared storage |
| tokens for outbound calls | `livery_client_token_store`, an ETS table | per node, which is fine |

The ETS tables are owned by processes under `livery_sup`, and requests
read them directly. Each place where Livery keeps state per node and a
spec expects more is listed, with its reason, in the
[Known deviations](https://github.com/benoitc/livery/blob/main/AGENTS.md#known-deviations).

## How a refusal looks

The token middleware answer as RFC 6750 says, through
`livery_auth_challenge`:

- no token, or an invalid one: `401` with a `WWW-Authenticate` header
  naming the scheme (`Bearer` or `DPoP`) and the error;
- a valid token without the scopes the route needs: `403` with
  `error="insufficient_scope"`;
- a sign-in that is not strong or recent enough: `401` with
  `error="insufficient_user_authentication"` and the `acr_values` or
  `max_age` to sign in again with (RFC 9470).

`livery_auth_session` answers a tampered, expired or revoked cookie with
`401`.

## Calls Livery makes for you

Fetching key sets, discovering a provider and introspecting a token are
HTTP calls to an authorization server. They go through `livery_client`
with `livery_auth:client/0`, which verifies the server's certificate.
Token requests from `livery_auth_token` go through `livery_client` too.
Each of these takes a `fetch` function or an adapter option, so tests
and unusual deployments can supply their own.

## Specs and security

Every spec Livery implements, and the modules that implement it, is in
the [Specifications](https://github.com/benoitc/livery/blob/main/AGENTS.md#specifications)
table. Where Livery knowingly does something else, the reason is in the
Known deviations table next to it. A request accepted without the
authentication you configured is a security issue: report it as
[SECURITY.md](https://github.com/benoitc/livery/blob/main/SECURITY.md)
says.

## See also

- Verify a caller: [Bearer tokens](../guides/bearer-tokens.md),
  [Verify access tokens](../guides/verify-access-tokens.md),
  [Token introspection](../guides/token-introspection.md),
  [Bind tokens to clients](../guides/bind-tokens-to-clients.md),
  [Require client certificates](../guides/require-client-certificates.md)
- Sign a user in: [Sign in with OpenID Connect](../guides/sign-in-with-openid-connect.md),
  [Sign in with passkeys](../guides/sign-in-with-passkeys.md),
  [Add one-time codes](../guides/add-totp.md),
  [Session cookies](../guides/session-cookies.md),
  [End sessions](../guides/end-sessions.md)
- Call out: [Call an API with OAuth](../guides/call-apis-with-oauth.md)
- [The middleware pipeline](middleware-pipeline.md)
