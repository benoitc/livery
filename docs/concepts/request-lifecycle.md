# Request lifecycle

This page follows one request from the moment it lands on a listener to
the moment its response is on the wire. Read it when you want to know
where your code runs, or when something about timing or crashes
surprises you. Following it explains two things that puzzle people
coming from other frameworks: why a handler may block freely, and why a
handler crash never takes the server down.

The short version: **every request gets its own process.** The adapter
spawns a worker, the worker runs your middleware and handler, and it
writes the response back through the adapter. The listener process is
never the one running your code, so a slow or crashing handler cannot
stall it or bring it down.

## Sequence

```
client                  adapter                 worker              handler
  │                        │                       │                  │
  │── headers + body ───→ │                       │                  │
  │                        │── start_request ─────→│  (proc_lib:spawn)│
  │                        │   (adapter, stream,   │                  │
  │                        │    req, stack, fun)   │                  │
  │── body chunk ───────→ │                       │                  │
  │                        │── {livery_body, ...} →│                  │
  │                        │                       │── dispatch ─────→│
  │                        │                       │   middleware →   │
  │                        │                       │   handler        │
  │                        │                       │←── #livery_resp{}│
  │                        │←── send_headers ──────│ via livery:emit  │
  │                        │←── send_data ─────────│                  │
  │                        │←── send_trailers ─────│                  │
  │←── response ──────────│                       │                  │
  │                        │                       │── exit normal ───│
```

## Steps in detail

1. The wire library decodes a request and hands it to the connection's
   translator (inline in `h1_server` via `livery_translator:serve/2` on
   HTTP/1.1, or the per-connection `livery_conn_translator` loop on
   HTTP/2 and HTTP/3) with the method, path, headers, and a stream
   handle.
2. The adapter builds an initial request value and the translator calls
   `livery_req_sup:start_request/1` with the adapter, stream, request,
   middleware stack, and handler. When admission is refused, the
   translator answers `503` without waiting on retries (on HTTP/3 it
   attempts the response once and cancels the stream if the send queue
   is full, so admitted streams on the same connection keep running).
3. `start_request/1` admits the request against the concurrency cap and,
   if there is room, spawns one `livery_req_proc` worker directly with
   `proc_lib:spawn_opt` (not a supervised child; see the note below). If
   `END_STREAM` already arrived with the headers, the worker starts with
   an already-ended reader and no body messages are sent; otherwise the
   translator delivers chunks as `{livery_body, Ref, _}` messages (using
   `{data_eof, IoData}` when a non-empty chunk ends the body) and
   returns batched flow-control credit as the worker reads.
4. The worker runs `livery:dispatch/3`: the middleware stack, then the
   handler.
5. The handler returns a `#livery_resp{}` value.
6. The worker walks that response with `livery:emit/3`, which calls the
   adapter's `send_headers`, `send_data`, and `send_trailers` in turn.
7. The worker exits normally. If anything in step 4 to 6 crashed, the
   worker maps it to a `500` when nothing was sent yet, or resets the
   stream when the response had started, and still exits normally, so
   the failure stays contained.

The worker doing the dispatch is `livery_req_proc`; the entry point is
`run/1`. Without the error handling and the emit hooks around it, it
does this:

```erlang
Resp = livery:dispatch(Stack, Handler, Req),
livery:emit(Adapter, Stream, Resp)
```

## Body messages

The body reaches the worker's mailbox as these messages:

```text
{livery_body, Ref, {data, IoData}}
{livery_body, Ref, {data_eof, IoData}}
{livery_body, Ref, {trailers, [{Name, Value}]}}
{livery_body, Ref, eof}
{livery_body, Ref, {reset, Reason}}
```

You do not match these by hand. The request carries a reader, and
`livery_body:read/2` (one chunk) or `livery_body:read_all/1` (the whole
body) reads them for you. Messages with other tags are left alone, which
is why a streaming handler can `receive` its own
application messages in the same loop. See
[Streaming and backpressure](streaming-and-backpressure.md).

## Why you can block in a handler

Because the handler owns its process, you may call `receive`, sleep, wait
on a `gen_server`, or loop for as long as the request lives, with no
callback to register and nothing to yield to. This is what makes the streaming producer
in the previous page a plain recursive function. The listener keeps
accepting new connections the whole time; it handed your request to its
own worker and moved on.

## Cancellation and connection closure

When the client cancels a stream or drops the connection, the wire
library tells the adapter and the translator notifies the worker. Two
signals cover handlers in any state: a `{livery_disconnect, Ref, Reason}`
message (match it with `livery_req:disconnect_tag/0`) wakes a handler
parked in a `receive`, and any callbacks registered with
`livery_req:on_disconnect/2` are spawned once. A handler mid-`send_data`
also sees `{error, closed}` from the next write.

The three failure events behave consistently across protocols:

- **Stream reset:** delivers `{livery_body, Ref, {reset, Reason}}` so an
  active `livery_body:read/2` returns `{error, {client_reset, Reason}, _}`,
  and fires disconnect notifications once.
- **HTTP/3 `STOP_SENDING` (RFC 9114 section 4.1.1):** cancels only the
  response direction. The translator fires `{livery_disconnect, Ref,
  {stop_sending, ErrorCode}}` and `on_disconnect` callbacks once, while
  leaving an open request body readable until the client finishes or
  resets it.
- **Connection closure:** when the connection closes before a request
  body has finished, the translator delivers `{livery_body, Ref,
  {reset, {connection_closed, Reason}}}` so even a worker blocked in
  `livery_body:read(Reader, infinity)` unblocks promptly with
  `{error, {client_reset, {connection_closed, Reason}}, _}`, while
  firing disconnect notifications once. Already-completed bodies,
  trailers, and oversized-body errors stay intact.

## Graceful shutdown

`livery_req_sup` keeps a lock-free count of in-flight requests in a
`counters` array: it adds one when a worker is admitted and a
per-scheduler monitor shard takes one off when the worker exits (even
when a worker is killed). `livery_drain:in_flight/0` reads that count.

Draining uses it: stop the listeners from accepting new connections, wait
for the in-flight count to reach zero within a time limit, then stop
the service. See [Shut down gracefully](../guides/graceful-shutdown.md).

> **Note:** earlier versions ran each worker as a supervised child and
> counted in-flight requests as the supervisor's active children. Every
> request then had to go through that one supervisor, one at a time, so
> the worker is now spawned directly and the count lives in a `counters`
> ref. What you can see from outside (drain, the `500` on a crash) is
> unchanged.

## See also

- Concept: [Architecture](architecture.md)
- Concept: [Streaming and backpressure](streaming-and-backpressure.md)
- Guide: [Shut down gracefully](../guides/graceful-shutdown.md)
- Tutorial: [Build a complete service](../tutorials/build-a-complete-service.md)
- Reference: `livery_req_proc`, `livery_drain`
