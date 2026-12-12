# Add a middleware

A middleware is a module with `call(Req, Next, State) -> Resp`: it can
change the request before calling `Next`, change the response after, or
answer without calling `Next` at all. Read this page when you want to
add one to Livery's built-ins in `src/middleware/`. To write one for your
own application, the guide
[How to write a custom middleware](../guides/custom-middleware.md) is enough.

## Write the module

Built-ins live in `src/middleware/` and take their options as `State`:

```erlang
-module(livery_powered_by).
-behaviour(livery_middleware).
-export([call/3]).

call(Req, Next, #{value := Value}) ->
    Resp = Next(Req),
    livery_resp:with_header(<<"x-powered-by">>, Value, Resp).
```

A stack entry is either `{Module, State}` or a fun `fun((Req, Next) ->
Resp)`; built-ins use the first. If yours needs to run `Next` in another
process (a deadline, an isolation boundary), copy what `livery_timeout`
does: it hands the worker's context to that process and passes body and
disconnect messages on, so the handler cannot tell the difference.

## Test it

Add cases to `test/livery_builtin_middleware_tests.erl`, or a file of its
own when it has many. `livery_test_adapter:run/3` runs a stack and a
handler in memory and captures the response:

```erlang
powered_by_sets_header_test() ->
    Cap = livery_test_adapter:run(
        [{livery_powered_by, #{value => <<"livery">>}}],
        fun(_Req) -> livery_resp:text(200, <<"ok">>) end,
        #{}
    ),
    <<"livery">> = livery_test_adapter:header(<<"x-powered-by">>, Cap).
```

If what a client sees could differ by protocol (headers on a streamed
response, trailers, a body it reads), add a case to
`livery_parity_SUITE` so H1, H2 and H3 are held to the same answer.

## Document it

- A moduledoc that says what it does and its options.
- A guide in `docs/guides/`, registered in the ex_doc extras and its
  group in `rebar.config`, and listed in `docs/README.md`.
- The module in the "Built-in middleware" group of the sidebar
  (`groups_for_modules` in `rebar.config`).
- A CHANGELOG entry under `[Unreleased]`.

## Notes

- `Req` and `Resp` are values: return a new one, never keep state about
  a request in a process or a table keyed by it.
- A middleware that implements a spec (caching, CORS, security headers)
  cites the section, and any knowing deviation goes in the Known
  deviations table of `AGENTS.md` and in the moduledoc.
- Never spawn from a middleware other than to run `Next` elsewhere; the
  foundations check flags `spawn` in `src/middleware/`.
