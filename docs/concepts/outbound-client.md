# The outbound client

This page explains `livery_client`, the client your service uses to call
other services: how it is built, which layers keep state and where, and
why one step always runs after your layers. Read it before you stack
layers for a production client, or before you add a layer to Livery. The
[outbound requests guide](../guides/make-http-requests.md) shows the
calls; this page shows how they fit.

## The same model, turned around

On the server, middleware wraps your handler. On the client, layers wrap
the transport. A layer has the same shape as a middleware, and errors
come back as values instead of exceptions:

| | Server middleware | Client layer |
|---|---|---|
| Shape | `call(Req, Next, State) -> Resp` | `call(Request, Next, State) -> {ok, Response} \| {error, Reason}` |
| Request | `#livery_req{}` record | a map: `method`, `url`, `headers`, `body`, `timeout`, `meta` |
| Wraps | the handler | the transport adapter |
| Entry in a stack | `{Module, State}` or a fun | `{Module, State}`, usually built by a constructor such as `livery_client:retry/1` |

A client is a plain value too: `livery_client:new/1` takes an adapter, a
`base_url`, default `headers` and a `stack`, and you call it from any
process.

```
  your code
     │  livery_client:get(Client, <<"/users/42">>)
     ▼
  layers, outermost first      timeout, retry, circuit breaker, ...
     ▼
  the last step                credentials only to their origins, DPoP proof
     ▼
  livery_client_adapter        livery_client_hackney by default
     ▼
  hackney                      HTTP/1.1, HTTP/2, HTTP/3 (h2 and quic, as the server)
```

## The layers that ship

| Constructor | What it does | State, and where |
|---|---|---|
| `timeout/1` | bounds the whole call, retries included | none |
| `retry/1` | tries again with backoff, idempotent methods only unless asked | none |
| `concurrency/1` | refuses a call with `{error, overloaded}` past a limit in flight | an `atomics` counter, created with the stack and shared by everyone using that client |
| `circuit_breaker/1` | stops calling a failing service for a while | `livery_client_circuit_store`, shared by name |
| `balance/1` | spreads calls across endpoints, ejects failing ones | `livery_client_balance_store`; endpoints from a list or `livery_client_discover` |
| `oauth/1` | adds a token from an authorization server | `livery_client_token_store`, one fetch per key at a time |
| `cookie_jar/0,1` | keeps cookies across calls | an ETS table per jar, owned by the process that built it |

The three stores are ETS tables owned by processes under `livery_sup`,
so every process that uses a client shares them and no request waits on
one process. They are per node.

A good default order is timeout, retry, circuit breaker, concurrency,
outermost first: the deadline covers the retries, a tripped breaker
stops them, and the limit counts only what goes out. The guide explains
each choice in "Ordering, and why".

## The step that always runs last

When your layers have run, `livery_client` does two things before it
hands the request to the adapter:

- a layer that adds credentials (such as `oauth/1`) lists the origins
  they are for, and the request is refused if its final URL is not one
  of them;
- a DPoP proof, which names the method and the final URL, is signed.

Both must see the URL as it will be sent. A layer can rewrite it
(`balance/1` does), so these cannot be layers themselves: wherever you
put them in the stack, a later layer could send a token somewhere else.

## Streaming

- By default the response body is read whole: `{full, Binary}`.
- With `stream => true` the body is `{stream, Reader}`, and you pull it
  with `livery_client:read/2` at your own pace.
- With `stream_to => Pid` the response is pushed to that process as
  `{livery_response, Ref, _}` messages, and `stream_next/1` asks for
  more when you use `flow => manual`. A push stream goes straight to the
  adapter: your layers do not run for it.

See [Streaming and backpressure](streaming-and-backpressure.md) for how
the pace of the reader reaches the server.

## Another transport

The transport is a `livery_client_adapter`: `request/2` for a buffered
call, plus `read/2`, `stream/3`, `stream_next/1`, `stop_stream/1` and
`adopt/2` for streaming. `livery_client_hackney` is the default. Pass
`adapter => YourModule` to `livery_client:new/1` to use another; tests in
Livery do this with an adapter that answers from a fun.

## See also

- [Make outbound HTTP requests](../guides/make-http-requests.md)
- [Load-balance outbound requests](../guides/load-balance-requests.md)
- [Use a cookie jar](../guides/use-a-cookie-jar.md)
- [Call an API with OAuth](../guides/call-apis-with-oauth.md)
- Tutorial: [Call another service](../tutorials/call-a-service.md)
- [Authentication](authentication.md), for the tokens `oauth/1` uses
