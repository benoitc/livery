# Add an outbound client layer

`livery_client` is the middleware model turned around: a request goes
through a stack of layers, then to a transport adapter. A layer is
`call(Request, Next, State) -> {ok, Response} | {error, Reason}`, the
same shape as server middleware, with errors as values. Read this page
when you want to add a layer to the ones Livery ships (timeout, retry,
circuit breaker, concurrency, load balancing, OAuth).
[The outbound client](../concepts/outbound-client.md) explains how they
fit.

## Write the layer

Layers live in `src/client/`. `livery_client_timeout` is the smallest
one to copy:

```erlang
-module(livery_client_tag).
-export([call/3]).

call(Req = #{headers := Hs}, Next, Value) ->
    Next(Req#{headers := [{<<"x-client-tag">>, Value} | Hs]}).
```

Give it a constructor in `livery_client`, as `timeout/1` returns
`{livery_client_timeout, Ms}`, so users add it to `stack` without naming
the module.

A layer that keeps state across requests (the circuit breaker, the load
balancer) keeps it in an ETS store owned by `livery_sup`, read without a
round trip through a process: see `livery_client_circuit_store`.

## Know what runs after every layer

When the stack has run, the private `send/3` in `livery_client` does two things before
the adapter is called: it checks that credentials a layer added are only
sent to the origins listed in `meta`, and it signs the DPoP proof, which
names the final URL. They stay last on purpose, so a layer that rewrites
the URL cannot send a token to another host. Do not move them into a
layer.

## Test it

Add cases to `test/livery_client_SUITE.erl`. Its test adapters answer
from a fun, so a layer can be tested without a server:
`livery_client_fun_adapter` takes a `handler` fun that returns
`{Status, Headers, Body}`.

```bash
rebar3 ct --suite=test/livery_client_SUITE
```

## Notes

- Outbound HTTP anywhere in Livery goes through `livery_client`. A
  direct `hackney:` call outside `src/client/` is flagged by the
  foundations check.
- A layer that sends a request again must only do it for idempotent
  methods unless the user asks otherwise, as `livery_client_retry` does
  with `retry_non_idempotent`.
- Document the layer in [Make outbound HTTP requests](../guides/make-http-requests.md)
  and in the "HTTP client" group of the sidebar.
