# Follow a request through the system

When a request does not get the answer you expect, it helps to know the
stops it makes and what you can turn on at each one. Read this page when
you are chasing a bug across layers: a handler that never sees its body,
a response that differs by protocol, a stream that ends early.

## The stops

| Stop | Where | What tells you what happened |
|---|---|---|
| The listener and wire library | `h1`, `h2`, `quic_h3` | the library's own logs; for HTTP/3, quic's qlog traces |
| The adapter | `livery_h1`, `livery_h2`, `livery_h3` | the `#livery_req{}` it builds, and `peer_info/1` |
| The translator | `livery_translator` (H1), `livery_conn_translator` (H2/H3) | body events, `max_body`, flow-control credit, disconnects and closure |
| The worker | `livery_req_proc` | `livery_handler_crash` at error level, `livery_response_abandoned` and `livery_request_peer_closed` at debug level |
| Middleware and handler | your stack | `livery_access_log`, `livery_request_id`, `livery_instrument_trace` |
| Writing the response | `livery:emit/3`, then the adapter's `send_*` | what the client receives |

## Turn on what you need

Log every request with its id and status, and give each request an id
you can find in every log line:

```erlang
Middleware = [
    {livery_request_id, undefined},
    {livery_access_log, #{level => info}}
].
```

See the worker's debug events, when a response is abandoned or the peer
goes away mid-response:

```erlang
logger:set_module_level(livery_req_proc, debug).
```

For a span per request with the W3C `traceparent` passed on, and the
trace id in every log line, add `livery_instrument_trace` (see
[How to log every request](../guides/log-requests.md)).

For an HTTP/3 connection, write quic's qlog traces and open them in
qvis:

```bash
printf '[{quic, [{qlog, #{enabled => true, dir => "/tmp/qlog"}}]}].\n' > /tmp/qlog.config
rebar3 ct --suite=test/livery_h3_SUITE --sys_config=/tmp/qlog.config
```

## Make it a test

Once you know where it goes wrong, reproduce it at the lowest stop that
shows it:

- `livery_test_adapter:run/3` for anything above the adapter: no
  sockets, the same worker.
- A case in `livery_parity_SUITE` when the answer differs by protocol.
- The protocol's own suite (`livery_h1_SUITE`, `livery_h2_SUITE`,
  `livery_h3_SUITE`) for flow control, resets and connection reuse.

## Notes

- A crash in the handler becomes a 500 only until the first byte is
  sent; after that the stream is reset. The crash is logged either way.
- If the wire library is at fault (framing, flow control, TLS), the fix
  goes upstream; see "Where to report" in
  [CONTRIBUTING.md](https://github.com/benoitc/livery/blob/main/CONTRIBUTING.md).
