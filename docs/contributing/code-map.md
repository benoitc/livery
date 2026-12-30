# Code map

This page maps each part of Livery to its modules and its tests. Use it
when you know what you want to change but not where it lives, or when
you have changed a module and want to know which tests to run. Each
section says where execution enters and what to read before you change
anything.

All of `src/` is one OTP application. The core runtime sits at the top of
`src/`; four subsystems have their own directory: `src/middleware/`,
`src/auth/`, `src/client/` and `src/codec/`.

## Finding a module's tests

Look for `test/<module>_tests.erl` (EUnit) or `test/<module>_SUITE.erl`
(Common Test) first. Many modules have neither and are covered by the
tests of their subsystem; the tables below name them. Four suites cross
every area:

| Test | What it holds |
|---|---|
| `livery_parity_SUITE` | the same requests through the test adapter, H1, H2 and H3, compared |
| `livery_e2e_SUITE` | a full journey over the H3, H2 and H1 chain |
| `livery_docs_SUITE` | every Erlang snippet in `docs/` compiles, every `livery_*` call it shows exists |
| `livery_prop_tests` | property tests on the router, the extractors and the middleware chain |

## The service and its listeners

Starts the three protocols together, advertises HTTP/3, drains on stop.
Execution enters at `livery:start_service/1`. Read
[Graceful shutdown](../guides/graceful-shutdown.md) before changing
drain.

| Modules | Tests |
|---|---|
| `livery` (the facade), `livery_service`, `livery_service_guard`, `livery_drain`, `livery_tls`, `livery_inet`, `livery_app`, `livery_sup` | `livery_service_SUITE`, `livery_drain_tests`, `livery_tls_tests`, `livery_inet_tests`, `livery_alpn_SUITE`, `livery_e2e_SUITE` |

## Adapters

Each adapter translates between one wire library and Livery's values; it
never runs the protocol itself. Execution enters in the handler fun each
adapter gives its wire library at `start/3`. Read
[Adapters](../concepts/adapters.md) first.

| Modules | Tests |
|---|---|
| `livery_adapter` (the behaviour), `livery_h1`, `livery_h2`, `livery_h3`, `livery_h1h2` (HTTP/1.1 and HTTP/2 on one TLS port), `livery_test_adapter` (in memory) | `livery_h1_SUITE`, `livery_h2_SUITE`, `livery_h3_SUITE`, `livery_mtls_SUITE`, `livery_test_adapter_tests`, `livery_parity_SUITE` |

## The request worker

Two roles per request: the translator (`livery_translator` inline in
`h1_server` on HTTP/1.1, and the per-connection `livery_conn_translator`
on HTTP/2 and HTTP/3) turns wire events into body messages and enforces
`max_body`; the worker runs middleware and the handler. Read
[Request lifecycle](../concepts/request-lifecycle.md) and "Design
decisions" in [Architecture](../concepts/architecture.md).

| Modules | Tests |
|---|---|
| `livery_translator`, `livery_conn_translator`, `livery_req_proc`, `livery_req_sup` (an admission counter, not a supervisor), `livery_body`, `livery_disconnect`, `livery_send_retry` | one `_tests` file per module, plus `livery_parity_SUITE` |

## Request and response values

Plain records and the functions that read and build them.

| Modules | Tests |
|---|---|
| `livery_req`, `livery_resp`, `livery_ext` (extractors), `livery_multipart`, `livery_ascii` (ASCII header/token helpers) | `livery_req_tests`, `livery_resp_tests`, `livery_ext_tests`, `livery_multipart_tests`, `livery_ascii_tests` |

## Routing and middleware

The router turns a method and a path into a handler; middleware wraps it
as `call(Req, Next, State)`. Read [Routing](../concepts/routing.md) and
[The middleware pipeline](../concepts/middleware-pipeline.md).

| Modules | Tests |
|---|---|
| `livery_router` | `livery_router_tests`, `livery_prop_tests` |
| `src/middleware/`: `livery_middleware` (the pipeline) and the built-ins (`livery_timeout`, `livery_cors`, `livery_etag`, `livery_ratelimit`, `livery_concurrency`, `livery_access_log`, `livery_request_id`, `livery_security_headers`, `livery_body_limit`, `livery_alt_svc`, `livery_openapi_validate`, `livery_instrument_trace`, `livery_instrument_metrics`) | `livery_middleware_tests`, `livery_builtin_middleware_tests`, `livery_ratelimit_tests`, `livery_openapi_validate_tests`, `livery_instrument_tests`, `livery_service_SUITE` (Alt-Svc) |

## Writing the response

`livery:emit/3` walks the response body (full, chunked, SSE, file,
deferred, empty) and calls the adapter's `send_*` callbacks.

| Modules | Tests |
|---|---|
| `livery` (dispatch and emit), `livery_static`, `src/codec/` (`livery_compress` and the gzip, deflate and zlib codecs) | `livery_tests`, `livery_file_tests`, `livery_static_tests`, `livery_compress_tests`, `livery_parity_SUITE` |

## WebSocket and WebTransport

The adapter answers the handshake, then hands the stream to the `ws` or
`webtransport` library and returns `taken_over`.

| Modules | Tests |
|---|---|
| `livery_ws`, `livery_ws_h2`, `livery_ws_h3` (stream transports for the `ws` library), `livery_wt` | `livery_ws_SUITE`, `livery_wt_SUITE`, `livery_wt_tests`, `livery_upgrade_tests` |

## MCP and A2A

Livery mounts the protocol engines of `barrel_mcp` and `barrel_a2a` on
its routes. `livery_engine_bridge` is the one place both read the body
and write the stream, so they share limits and error answers.

| Modules | Tests |
|---|---|
| `livery_mcp`, `livery_a2a`, `livery_engine_bridge` | `livery_mcp_SUITE`, `livery_a2a_SUITE`, `livery_a2a_tests` |

## OpenAPI, health and metrics

| Modules | Tests |
|---|---|
| `livery_openapi`, `livery_health`, `livery_metrics` | `livery_openapi_tests`, `livery_health_tests`, `livery_metrics_tests` |

## Authentication

`src/auth/` holds three families, explained in
[Authentication](../concepts/authentication.md). Read the spec table and the Known
deviations in [AGENTS.md](https://github.com/benoitc/livery/blob/main/AGENTS.md#specifications) before
changing any of them, and [SECURITY.md](https://github.com/benoitc/livery/blob/main/SECURITY.md) for what is a
security issue.

| Family | Modules | Tests |
|---|---|---|
| Verify a caller | `livery_auth` (JWT), `livery_auth_jose`, `livery_auth_jwks`, `livery_auth_bearer`, `livery_auth_introspect`, `livery_auth_dpop`, `livery_auth_dpop_store`, `livery_auth_binding`, `livery_auth_challenge`, `livery_auth_resource`, `livery_auth_stepup` | `livery_auth_tests`, `livery_auth_conformance_tests`, `livery_auth_introspect_tests`, `livery_auth_dpop_tests`, `livery_auth_resource_tests`, `livery_mtls_SUITE` |
| Sign a user in | `livery_auth_login`, `livery_auth_oidc`, `livery_auth_session`, `livery_auth_session_store`, `livery_auth_session_ets`, `livery_auth_backchannel`, `livery_auth_passkey`, `livery_auth_webauthn`, `livery_auth_webauthn_attest`, `livery_auth_cose`, `livery_cbor`, `livery_auth_totp` | `livery_auth_login_tests`, `livery_auth_oidc_tests`, `livery_auth_session_tests`, `livery_auth_session_ets_tests`, `livery_auth_backchannel_tests`, `livery_auth_passkey_tests`, `livery_auth_webauthn_tests`, `livery_cbor_tests`, `livery_auth_totp_tests` |
| Get tokens to call out | `livery_auth_token` | `livery_auth_token_tests`, `livery_auth_outbound_SUITE` |

## The outbound client

The middleware model turned around: layers around an adapter. Execution
enters at `livery_client:request/4`. Read
[The outbound client](../concepts/outbound-client.md).

| Modules | Tests |
|---|---|
| `livery_client` (API and the final step), `livery_client_adapter` and `livery_client_hackney` (the transport) | `livery_client_SUITE` |
| Layers: `livery_client_timeout`, `livery_client_retry`, `livery_client_circuit` (and its store), `livery_client_concurrency`, `livery_client_balance` (and its store), `livery_client_discover` and `livery_client_discover_static` | `livery_client_SUITE`, `livery_client_balance_SUITE` |
| Credentials and state: `livery_client_oauth`, `livery_client_token_store`, `livery_client_dpop`, `livery_client_cookie`, `livery_client_cookie_store`, `livery_client_cookie_store_ets` | `livery_client_oauth_tests`, `livery_client_dpop_tests`, `livery_client_cookie_tests`, `livery_client_cookie_SUITE` |

## Outside `src/`

| Directory | What it is |
|---|---|
| `test/` | EUnit (`*_tests`) and Common Test (`*_SUITE`), plus handlers and fake adapters the tests use |
| `examples/` | runnable apps (`rebar3 as examples shell`); most have a `livery_example_*_tests` file, and `livery_e2e_SUITE` runs the complete one |
| `bench/` | the load, latency, and adversarial harnesses (`rebar3 as bench shell`, `bench/compare.sh`, `bench/adversarial.sh`) |
| `.agents/skills/` | the foundations check, also run by agents |
