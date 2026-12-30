# Architecture

This page explains the overall shape of Livery: how the pieces fit
together and why they are split the way they are. Read it when you
want a picture of where your code runs before you look at any single
part. Livery is one OTP application on top of external wire libraries
(three for HTTP, plus `ws` for WebSocket), with one API for you to
write against, so you write your
handlers once and they serve every protocol.

```
                 ┌─────────────────────┐
                 │       livery        │
                 │  service runtime    │
                 └──────────┬──────────┘
                            │
        ┌───────────────────┼───────────────────┐
        │                   │                   │
   livery_h1           livery_h2           livery_h3
    over h1            over h2           over quic_h3
        │                   │                   │
        └───────────────────┼───────────────────┘
                            │
                     router + middleware
                (auth: bearer, introspection,
                  sessions, sign-in routes)
                            │
        ┌───────────────────┼───────────────────┐
        │                   │                   │
      REST               MCP, A2A         streaming/SSE
    OpenAPI          Streamable HTTP       WebSocket, WT
        │                   │                   │
        └───────────────────┼───────────────────┘
                            │  calls to other services
                            ▼
                      livery_client
              layers around a transport adapter
             (hackney, on the same h2 and quic)
```

## The two layers

**Wire layer.** `h1`, `h2`, `quic`, `ws` are independent hex
packages. They handle framing, HPACK, QPACK, QUIC state, TLS, flow
control, and the WebSocket codec. Livery does not reimplement any
of this.

**Developer layer.** Livery provides the request value, response
value, router, middleware, extractors, body reader, per-request
process, service runtime, observability, auth, OpenAPI, MCP, and
WebTransport integration. Authentication is middleware and routes in
the same stack as everything else (see
[Authentication](authentication.md)), and `livery_client` takes the same
model outbound for the calls your handlers make (see
[The outbound client](outbound-client.md)).

## One app, three adapters

`livery:start_service/1` brings up H3 on UDP, H2 on TLS,
and H1 on TCP together, under one `livery_service` process. All three
feed into the same router and the same middleware stack. Responses on H1 and H2 carry
`Alt-Svc: h3=":443"` so clients can switch to H3 on their next
request.

Adapters only translate between Livery and the wire library:

| Adapter callback | Job |
|---|---|
| `start/3` | hand a listener spec to the wire library |
| `send_headers/4` | send status and headers (with an `end_stream` hint) |
| `send_data/3` | send body bytes |
| `send_trailers/2` | send trailers and close the sending side of the stream |
| `reset/2` | abort a stream with a protocol-specific reason |
| `peer_info/1` | report peer address, TLS info, ALPN |
| `capabilities/1` | report `trailers`, `extended_connect`, `datagrams`, `capsules`, `informational` |

No state machine, no buffering, no framing. The adapter answers one
question: how do I make this library send headers?

## Per-request process

Every admitted inbound request runs your middleware and handler in a
short-lived `livery_req_proc` worker started through
`livery_req_sup:start_request/1` (one worker process per request on
every protocol). A translator sits between the wire library and the
worker, turning the wire library's body, trailer, and reset events into
messages for the worker until it exits:

- On HTTP/1.1, which serves one request at a time per connection,
  `h1_server` runs `livery_translator:serve/2` inline inside the
  connection loop (`handler_mode => inline`), so only the worker is
  spawned.
- On HTTP/2 and HTTP/3, a single per-connection `livery_conn_translator`
  loop owns all active streams on that connection (`h2`'s
  `connection_handler` and `quic_h3` with `handler => none`), spawning
  one `livery_req_proc` worker per admitted request.

The worker:

1. Owns the body reference and receives `{livery_body, Ref, _}`
   messages from the translator (or starts with an already-ended reader
   when `END_STREAM` arrived with the headers).
2. Runs the middleware stack and handler via `livery:dispatch/3`.
3. Passes the response to `livery:emit/3`, which sends it through
   the adapter's `send_*` callbacks according to its body type.
4. Exits when done.

The listener process is never blocked on a slow handler: it handed the
request to its own worker and moved on. A crash becomes a `500` and
the worker exits normally. The [request lifecycle](request-lifecycle.md)
page follows this path step by step.

## What this enables

- Handlers see one request value regardless of protocol.
- Fixes to framing or congestion control go into `h1`/`h2`/`quic`;
  Livery picks them up by updating the dependency, not by patching
  its own code.
- A future protocol needs only a new adapter implementing the same
  callbacks; the router, middleware, and handlers do not change.

## Design decisions

Livery was announced, with 0.2.0, around five rules:

1. **Values, not handles.** `Req` and `Resp` are plain records, easy to
   pass between processes and to test.
2. **Middleware is a continuation.** `call(Req, Next, State) -> Resp`,
   where `Next` is the rest of the pipeline. To wrap it in a
   try/catch, a timeout or a span, you call it inside your own code.
3. **Protocol neutrality.** A handler never knows whether it is on H1,
   H2 or H3; differences show up only through capabilities.
4. **Thin adapters.** The wire libraries own the protocols.
5. **The same model outbound.** The client is the middleware model
   turned around.

The choices below follow from them.

**One process per request.** Your handler may block, `receive`, or
crash: it runs in its own worker, so a slow handler never stalls the
listener and a crash becomes a `500` without touching anything else.

**The translator.** `livery_translator` (inline in the connection loop on
HTTP/1.1) and `livery_conn_translator` (one multiplexed loop per
connection on HTTP/2 and HTTP/3) sit between the wire library and the
worker. They turn the library's events into the `{livery_body, Ref, _}`
messages the body reader understands (collapsing a final non-empty chunk
into `{data_eof, IoData}` and skipping body messages when `END_STREAM`
arrived with headers), so neither your handler nor `livery_body` ever
sees a protocol-specific message (rule 3). They enforce `max_body`
before the bytes reach the worker's mailbox, batch flow-control credit
back to the library as the handler reads (rule 4), unblock unfinished
body readers when the connection closes, and notice stream resets and
HTTP/3 `STOP_SENDING` while the handler is busy in your code. On HTTP/3,
when a caller passes a custom `connection_handler` returning an `owner`
pid, the connection translator forwards request notifications and
non-HTTP extension events (such as WebTransport streams and datagrams)
to that owner in order and closes the connection if the owner exits.
Keeping all of that out of the worker also means a handler free to
`receive` cannot swallow a wire message by accident. Sharing this
translation layer across the three adapters keeps body limits and
disconnects consistent everywhere.

**An admission counter, not a supervisor.** `livery_req_sup` owns the
lock-free counter of requests in flight and a pool of per-scheduler
monitor shards. Workers are started in the calling process with
`proc_lib:spawn_opt`, so starting one never waits behind a single
process, and each shard decrements the counter on the worker's `DOWN`,
so even a killed worker is accounted for without serializing high
request rates through one process.

**Who owns what.** Listeners belong to the wire libraries, under their
own supervisors. A service belongs to the application that starts it:
put `livery:start_service/1` in your supervision tree. Since the
listeners do not die with the service, each service has a guard that
stops them when the service dies without doing it itself, and a
restarted service waits for that before it binds the same ports.
`livery_sup` only holds what the whole node shares: the admission
counter, the stores below, and the table of addresses the guards hold.

**Optional features are optional callbacks.** An adapter offers
`send_full/5`, `send_informational/3`, `accept_ws/4` or `accept_wt/4` by
implementing it; Livery checks with `livery_adapter:implements/3`, never
with a list of adapters, so an adapter written outside Livery gets Early
Hints, WebSocket and WebTransport the same way (rule 3). An upgrade
answers status `101` on every protocol, Livery's way of saying "this
stream is now a WebSocket" whatever the protocol, even though HTTP/2 and HTTP/3 send
`200` to the extended CONNECT.

**What the test adapter proves.** `livery_test_adapter` runs your stack
in the calling process and captures the response value (rule 1). The
parity suite compares those values across every adapter; the runtime
limits (`max_body`, disconnects, the worker itself) are tested in each
adapter's own suite.

**The client.** `livery_client` is a stack of layers around an adapter
(rule 5). One step is fixed at the end, outside the layers: the check
that credentials only go to the origins they are for, and the DPoP
proof, both of which must see the final URL whatever order you stack
the layers in. hackney is the outbound wire library; it sits on the
same `h2` and `quic` libraries as the server.

**Shared stores.** Rate limits, circuit breakers, load-balancing state,
token caches and single-use values live in ETS tables, each owned by a
process under `livery_sup` and read directly by the request that needs
them, so no single process sits on the request path.

## See also

- [Adapters](adapters.md) - the behaviour in detail
- [Request lifecycle](request-lifecycle.md) - message flow
- [Authentication](authentication.md) - how the auth pieces fit
- [The outbound client](outbound-client.md) - layers around a transport
- Tutorial: [Build a complete service](../tutorials/build-a-complete-service.md)
- Design rules, scope and road to 1.0: [Design](../design.md)
