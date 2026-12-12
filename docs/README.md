# Livery Documentation

Livery is an Erlang web framework that serves one set of handlers
over HTTP/1.1, HTTP/2, and HTTP/3 from a single service. The
protocols themselves (h1, h2, quic, ws) live in separate libraries;
Livery is the part you write code against: router, middleware,
handlers, extractors, observability.

These docs follow the [Diátaxis](https://diataxis.fr/) split:
**tutorials** teach, **how-to guides** solve a specific task,
**concepts** explain how things fit together, **reference** is the
exact API.

## Start here

| If you ... | Read |
|---|---|
| Want to know what Livery is, without code | [What is Livery](what-is-livery.md) |
| Want a one-paragraph summary | [Overview](overview.md) |
| Want a hello-world service in 5 minutes | [Quickstart](quickstart.md) |
| Want to learn Livery from scratch | [Tutorials](#tutorials) |
| Have a specific task in mind | [How-to guides](#how-to-guides) |
| Want to understand the model | [Concepts](#concepts) |
| Want the exact API | [Reference](#reference) |

## Tutorials

Step by step, to learn Livery.

- [Your first service](tutorials/your-first-service.md)
- [Compose a middleware stack](tutorials/middleware-stack.md)
- [Stream a response](tutorials/streaming-responses.md)
- [Test your handlers](tutorials/testing-handlers.md)
- [Call another service](tutorials/call-a-service.md)
- [Build a complete service](tutorials/build-a-complete-service.md)

## How-to guides

Recipes. Each guide takes one task and shows how to do it.

**Reading requests**
- [Parse a JSON body](guides/parse-json-bodies.md)
- [Read query string parameters](guides/read-query-strings.md)
- [Parse form bodies](guides/parse-form-bodies.md)
- [Handle file uploads](guides/handle-file-uploads.md)
- [Read headers](guides/read-headers.md)
- [Read a streaming request body](guides/read-streaming-body.md)

**Writing responses**
- [Return a streaming response](guides/stream-chunked.md)
- [Return Server-Sent Events](guides/server-sent-events.md)
- [Return trailers](guides/return-trailers.md)
- [Send Early Hints](guides/early-hints.md)
- [Serve a file](guides/serve-a-file.md)
- [Serve static files](guides/serve-static-files.md)
- [Send an empty or redirect response](guides/empty-and-redirects.md)
- [Compress responses](guides/compress-responses.md)
- [Add HTTP caching](guides/http-caching.md)

**Routing & middleware**
- [Mount a router on a service](guides/mount-a-router.md)
- [Handle QUERY requests](guides/query-method.md)
- [Write a custom middleware](guides/custom-middleware.md)
- [Share config across handlers](guides/share-config.md)
- [Cap request body size](guides/cap-body-size.md)
- [Add per-request deadlines](guides/add-deadlines.md)
- [Limit concurrency](guides/limit-concurrency.md)
- [Rate-limit requests](guides/rate-limit-requests.md)
- [Log every request](guides/log-requests.md)
- [Propagate request IDs](guides/propagate-request-ids.md)
- [Catch handler errors](guides/handler-errors.md)
- [Cancel work when the client disconnects](guides/cancel-on-disconnect.md)
- [Enable CORS](guides/enable-cors.md)
- [Set security headers](guides/set-security-headers.md)
- [Generate OpenAPI docs and validate requests](guides/openapi-and-validation.md)

**Authentication and sessions**
- [Extract a bearer token](guides/bearer-tokens.md)
- [Verify JWT access tokens](guides/verify-access-tokens.md)
- [Verify opaque tokens with introspection](guides/token-introspection.md)
- [Bind access tokens to their clients](guides/bind-tokens-to-clients.md)
- [Require client certificates (mutual TLS)](guides/require-client-certificates.md)
- [Use signed session cookies](guides/session-cookies.md)
- [End sessions from the server](guides/end-sessions.md)
- [Sign users in with OpenID Connect](guides/sign-in-with-openid-connect.md)
- [Sign in with passkeys](guides/sign-in-with-passkeys.md)
- [Add one-time codes as a second factor](guides/add-totp.md)

**MCP, A2A, WebSocket and WebTransport**
- [Serve MCP tools](guides/serve-mcp-tools.md)
- [Serve A2A agents](guides/serve-a2a-agents.md)
- [Serve WebSockets](guides/serve-websockets.md)
- [Serve WebTransport](guides/serve-webtransport.md)

**Calling out**
- [Make outbound HTTP requests](guides/make-http-requests.md)
- [Load-balance outbound requests](guides/load-balance-requests.md)
- [Use a cookie jar](guides/use-a-cookie-jar.md)
- [Call an API with OAuth](guides/call-apis-with-oauth.md)

**Listeners and operations**
- [Bind to an address or IPv6](guides/bind-listen-address.md)
- [Serve several certificates by hostname (SNI)](guides/serve-multiple-certs-sni.md)
- [Shut down gracefully](guides/graceful-shutdown.md)
- [Health and readiness checks](guides/health-checks.md)
- [Export Prometheus metrics](guides/export-metrics.md)

**Testing and migration**
- [Test handlers without a socket](guides/test-handlers.md)
- [Migrate from Cowboy](guides/migrate-from-cowboy.md)

## Concepts

Explanations. Read these to understand why Livery works the way it
does.

- [Architecture](concepts/architecture.md)
- [Request and response model](concepts/request-and-response.md)
- [The middleware pipeline](concepts/middleware-pipeline.md)
- [Routing](concepts/routing.md)
- [Request lifecycle](concepts/request-lifecycle.md)
- [Adapters](concepts/adapters.md)
- [Streaming and backpressure](concepts/streaming-and-backpressure.md)
- [Authentication](concepts/authentication.md)
- [The outbound client](concepts/outbound-client.md)

The rules Livery is built on, what it leaves out and what 1.0 needs are
in [Design](design.md).

## Changing Livery

For contributors. Start with [Start here](contributing/start-here.md),
then use the [code map](contributing/code-map.md) to find where a part
lives and which tests cover it. If you want to:

- [Add a middleware](contributing/add-a-middleware.md)
- [Change how a response is written](contributing/change-response-writing.md)
- [Add an adapter](contributing/add-an-adapter.md)
- [Add an authentication method](contributing/add-an-auth-method.md)
- [Add an outbound client layer](contributing/add-a-client-layer.md)
- [Follow a request through the system](contributing/debug-a-request.md)
- [Bump a wire library](contributing/bump-a-wire-library.md)

## Reference

For looking things up. [ex_doc](https://hexdocs.pm/ex_doc) generates
the exact API of each module from the source. The "Modules" section of
the sidebar groups them by what they do: the public API (`livery`,
`livery_service`, `livery_drain`), request and response, routing and
middleware, the built-in middleware, OpenAPI, compression,
authentication, the HTTP client, MCP, A2A, health and metrics,
WebSocket and WebTransport, the adapters, the body reader, and the
runtime.

## Ecosystem

Companion libraries built on Livery, each in its own repo:

- [livery_grpc](https://github.com/benoitc/livery_grpc): gRPC server and
  client on top of Livery's HTTP/2 support. All four call types, deadlines, gRPC-Web,
  server reflection, and the standard health service.
- [livery_s3](https://github.com/benoitc/livery_s3): S3-compatible object
  storage client on the Livery HTTP client. AWS SigV4 signing, multipart
  uploads, presigned URLs; works with AWS S3, Garage, MinIO, Ceph, and Wasabi.
- [livery_stripe](https://github.com/benoitc/livery_stripe): Stripe API
  client on the Livery HTTP client. Customers, subscriptions, Checkout, the
  Billing Portal, and webhook verification.

## Project state

The API, the H1, H2 and H3 adapters, and `livery:start_service/1`
are all in place and tested end to end (the parity suite runs the same
handlers through every adapter and compares what comes back).
See "Toward 1.0" in [Design](design.md) for what remains before 1.0.
