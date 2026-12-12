# Change how a response is written

Every response a handler returns is written by one function,
`livery:emit/3`, whatever the protocol. Read this page when you want to
change what goes on the wire for a kind of response: how a file is sent,
when headers go out for a stream, how trailers end a body, or a new body
variant.

## Find the body variant

A `#livery_resp{}` carries one of these bodies (the `body()` type in
`livery_resp`): `{full, IoData}`, `{chunked, Producer}`,
`{sse, Producer}`, `{file, Path, Range}`, `{deferred, Resolver}`,
`{upgrade, ws | wt, State}`, `empty` and `taken_over`.

`livery:emit/3` reads the status, headers, body and trailers and calls
`emit_body/7`, which has one clause per variant in `src/livery.erl` and
sends the headers itself, when that variant needs them. That clause is
where you make the change. It only talks to the adapter through its
callbacks:

- `send_headers/4`, `send_data/3` and `send_trailers/2`, which every
  adapter has;
- `send_full/5` (headers and body in one write) and
  `send_informational/3` (1xx), which are optional. Check that the
  adapter has one before calling it (`livery_adapter:implements/3`), and
  keep a path for adapters without it.

A response that needs something no callback offers is a change to the
`livery_adapter` behaviour: add an optional callback, implement it in
`livery_h1`, `livery_h2`, `livery_h3` and `livery_test_adapter`, and
keep the protocol work in the wire library.

## Test it

1. Start with `livery_tests` or `livery_resp_tests` if the change is
   in how the response value is built or resolved.
2. Add a case to `test/livery_parity_SUITE.erl`. It runs the same
   handler through the test adapter, H1, H2 and H3 and checks what the
   client receives, so a change cannot behave differently on one
   protocol. Add the case to the `Shared` list in `groups/0`.
3. Run the per-protocol suites, which check what the parity suite
   cannot, such as flow control on a large body:

```bash
rebar3 ct --suite=test/livery_parity_SUITE
rebar3 ct --suite=test/livery_h1_SUITE,test/livery_h2_SUITE,test/livery_h3_SUITE
```

## Notes

- Middleware wraps the handler, so it sees the response value before
  `emit/3` runs. One that rewrites the body decides what to do with each
  variant: `livery_compress` compresses `full` and `chunked` bodies and
  leaves the others as they are.
- Once the first byte is sent, a crash can no longer become a 500.
  `livery_req_proc:response_started/0` marks that point, and a crash
  after it resets the stream instead.
- File responses serve the exact path given; confining a path is the
  caller's job (`livery_static` does it).
