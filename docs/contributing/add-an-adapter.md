# Add an adapter

An adapter connects one wire library to Livery: it turns the library's
requests into `#livery_req{}` values and writes `#livery_resp{}` values
back through the library. Read this page when you want Livery to serve
over a new transport, or when you are changing one of the three that
ship. [Adapters](../concepts/adapters.md) explains the behaviour; this
page is about the work in the repository.

## Start from the smallest one

Read these, in order:

1. `livery_adapter`, the behaviour: `start/3`, `stop/1`,
   `send_headers/4`, `send_data/3`, `send_trailers/2`, `reset/2`,
   `peer_info/1`, `capabilities/1`, and the optional `send_full/5`,
   `send_informational/3`, `accept_ws/4` and `accept_wt/4`.
2. `examples/livery_example_adapter.erl`, an adapter you can read in one
   sitting: it captures responses in ETS instead of a socket but starts a
   real request worker.
3. `livery_test_adapter`, the in-memory adapter the parity suite uses.
4. `livery_h1`, to see how a real one hands a request over.

## Hand each request to the translator

In the handler fun your wire library calls for each request, build the
`#livery_req{}` and call `livery_translator:serve/2`. The translator
starts the worker, enforces `max_body`, and reports a disconnect. You
tell it about your library through the `wire` options: which
`{Tag, Key, Event}` messages belong to this request, a `classify` fun
that turns each event into data, trailers or a reset, and an optional
`credit` fun to give flow-control credit back as the handler reads. Its
module doc lists them; `livery_h1`, `livery_h2` and `livery_h3` each
show one set.

## Prove it behaves like the others

Add a group for your adapter to `test/livery_parity_SUITE.erl`, running
the `Shared` cases, and a `test/<adapter>_SUITE.erl` for what only it
does. The parity suite is the acceptance test: an adapter that passes it
answers like H1, H2 and H3 do.

```bash
rebar3 ct --suite=test/livery_parity_SUITE
```

## Notes

- Keep it thin. Framing, header compression, flow control and TLS
  belong to the wire library; a problem there is fixed upstream, never
  worked around in the adapter.
- A difference the handler must know about goes through
  `capabilities/1` or an optional callback, never through a check for
  one adapter's name elsewhere in `src/`. The foundations check flags
  those.
- Register the module in the "Adapters" group of the sidebar in
  `rebar.config`.
