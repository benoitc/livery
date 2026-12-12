# Design

This page holds what Livery is built on: the rules every change is
checked against, what it deliberately leaves out, and what it still needs
before 1.0. Read it before you propose a change to how Livery works, or
when you want to know why it is shaped the way it is. The reasons behind
specific choices (one process per request, the translator, the admission
counter) are in
[Design decisions](concepts/architecture.md#design-decisions).

## What Livery is

Livery is an Erlang web framework in the spirit of Rust's Axum, Tower and
Hyper. You define routes, handlers and a middleware stack once, and
Livery serves them over HTTP/1.1, HTTP/2 and HTTP/3 from one service,
with WebSocket, WebTransport, Server-Sent Events, MCP and A2A on the same
listeners. It does not implement the protocols: the wire libraries
(`h1`, `h2`, `quic`, `ws`, `webtransport`) do, and Livery is the part you
write code against. `livery_client` gives the calls your service makes
the same middleware model.

## Design principles

Livery was announced with five rules. Every change is checked against
them (the `livery-foundations` skill in `.agents/skills/` does it for
you):

1. **Values, not handles.** `Req` and `Resp` are plain records, never a
   shared mutable handle, so they are easy to pass between processes and
   to test.
2. **Middleware is a continuation.** `call(Req, Next, State) -> Resp`.
   `Next` is the rest of the pipeline as a function, so wrapping it in a
   try/catch, a timeout or a span is just calling it inside your own
   code.
3. **Protocol neutrality.** A handler never knows whether it is on H1,
   H2 or H3. The request and response values are the same everywhere;
   differences show up only through capabilities and optional adapter
   callbacks.
4. **Thin adapters.** Framing, header compression, flow control, QUIC
   and TLS live in the wire libraries. An adapter translates between a
   library and Livery's values, nothing more, and a wire problem is
   fixed in its library.
5. **The same model outbound.** `livery_client` is the middleware model
   turned around: layers around an adapter.

What follows from them:

- **H3 first, then H2, then H1.** A service runs all three on the
  same host, with one router and one middleware stack for all of them,
  and advertises H3 with Alt-Svc so clients can move up to it. A client
  that speaks H3 goes straight to UDP; one that arrives over H2 or H1
  learns from `Alt-Svc` that H3 is there, and one that cannot use H3
  stays where it is and is served the same way.
- **Backpressure by default.** A handler reads its body at its own
  pace: each chunk it reads gives flow-control credit back to the wire
  library, so a slow handler holds the client back instead of buffering
  the body. On the way out, a full window makes `Emit` wait or return
  an error.
- **Features you add when you need them.** Auth, MCP, A2A, OpenAPI,
  WebTransport and instrumentation are modules in the same application,
  and do nothing until you mount or configure them. They all use the
  same adapters and the same middleware pipeline.

## Performance principles

- Bodies stay iodata from the handler to the wire library; Livery does
  not flatten or re-encode them along the way.
- Header names are lowercased once, when the request comes in, so
  later lookups compare them as they are.
- Each request runs in a short-lived process with a small heap, and no
  shared server process sits in the way of a small request.
- A body is read as the handler asks for it: the client stays one flow
  window ahead of what the handler has read, and a body over
  `max_body` is answered `413`.
- `bench/` (`rebar3 as bench shell`, `livery_bench`) measures latency
  percentiles and throughput on a sample handler over H1, H2 and H3,
  and can fail a run whose p99 is more than 10 percent worse than a
  saved baseline. CI does not run it yet.

## Out of scope

- HTTP/2 server push (PUSH_PROMISE): deprecated, and browsers have
  turned it off.
- The HTTP/2 priority tree: replaced by RFC 9218, and if it is ever
  supported, it belongs in `h2`.
- An HTTP/1.1 parser, HPACK, QPACK or QUIC of its own: these belong to
  the wire libraries.
- HTML templates, view helpers, an ORM: use the libraries you like
  alongside Livery.
- Its own JSON codec. Encode with OTP's `json` module, `thoas`, `jsx`
  or any other; `livery_resp:json/2,3` takes the encoded iodata.

## Toward 1.0

Livery reaches 1.0 when all of these are true. Where each one stands:

1. **Done.** `livery:start_service/1` brings up H1, H2, and H3 on
   ports 443 and 80, all serving one set of handlers.
2. **Done.** `test/livery_parity_SUITE.erl` runs the same handler
   matrix against `livery_test_adapter`, `livery_h1`, `livery_h2` and
   `livery_h3`, and `livery_e2e_SUITE` runs a full journey over the
   H3, H2 and H1 chain.
3. **Not yet.** `h2spec`, QUIC interop (quiche-client, ngtcp2-client)
   and Autobahn suites passing in CI. The wire libraries run their own
   conformance suites; Livery's CI does not run these yet.
4. **In pieces.** A Keycloak-protected route, an `/openapi.json`, an
   MCP tool over Inspector, a WebSocket echo, an SSE feed and a
   WebTransport echo session each work and are tested on their own; one
   service showing them all together is not in this repository yet.
5. **In part.** `livery_instrument_trace` sets the HTTP semantic
   attributes and passes on `traceparent`; nothing here checks that the
   traces show up in Jaeger.
6. **Not yet.** The bench harness can fail a run whose p99 is 10
   percent worse than a baseline, but it does not run in CI.
7. **Done.** `rebar3 as check dialyzer` and `rebar3 as check xref`
   are clean, and CI enforces both.
8. **Outside this repository.** `erllama_server` runs against
   `livery:start_service/1` over the full H3, H2 and H1 chain: its CT
   suite passes over each protocol with the same handlers, NDJSON
   streaming on `/api/pull` and `/api/chat` works on each, and clients
   move up to H3 through Alt-Svc. That shows Livery can replace Cowboy
   in a real service.

## Where the rest lives

The rest of the picture has pages of its own:

- Why Livery exists and who it is for: [What is Livery](what-is-livery.md)
  and [Overview](overview.md).
- How the pieces fit: [Architecture](concepts/architecture.md).
- How a request flows: [Request lifecycle](concepts/request-lifecycle.md).
- What Livery can do: "What is in the box" in [Overview](overview.md).
- How to write handlers, services and streams: the
  [Quickstart](quickstart.md), the tutorials and the guides listed in the
  [docs index](README.md).
