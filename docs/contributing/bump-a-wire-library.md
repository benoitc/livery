# Bump a wire library

Livery depends on separate libraries for the protocols (`h1`, `h2`,
`quic`, `ws` from erlang_ws, `webtransport`), for outbound HTTP
(`hackney`) and for telemetry (`instrument`). Read this page when one of
them has a release you want: a bump looks like a one-line change, and
most of the work is making sure the tests really ran against the new
version.

## Read the changelog first

For each version between the one Livery uses and the new one, note:

- what changes behaviour a Livery user can see (a request now refused, a
  limit, a new default), which goes in Livery's CHANGELOG;
- what changes an API Livery calls, which the adapter or `livery_client`
  must follow;
- what fixes something Livery worked around, so the workaround can go.

Search `src/` for the functions the release changed before you decide it
needs nothing.

## Bump and refresh every profile

Change the requirement in `rebar.config`, then refresh the lock for
every profile that has its own dependencies:

```bash
rebar3 upgrade --all
rebar3 as test upgrade --all
rebar3 as check upgrade --all
rebar3 as bench upgrade --all
```

`rebar3 upgrade --all` alone refreshes only the default profile, and the
suites would keep running against the old version and pass. Check the
version that was really built:

```bash
grep vsn _build/default/lib/hackney/ebin/hackney.app _build/test/lib/hackney/ebin/hackney.app
```

If `instrument` fails to compile with "CMake Error: Generator: build
tool execution failed", its CMake cache is stale: delete
`_build/default/lib/instrument/_build/cmake` and compile again.

## Run the suites that catch a change

All of them, as for any change, with these first because they cross the
protocols:

| Library | Suites |
|---|---|
| `h1`, `h2`, `quic` | the protocol's own suite, `livery_parity_SUITE`, `livery_e2e_SUITE` (the H3, H2, H1 chain together) |
| `ws`, `webtransport` | `livery_ws_SUITE`, `livery_wt_SUITE` |
| `hackney` | `livery_client_SUITE`, `livery_auth_outbound_SUITE` |
| `instrument` | `livery_instrument_tests`, `livery_metrics_tests` |

## Notes

- The CHANGELOG entry says which versions Livery now uses and what that
  means for a user, in plain words; no internal function names.
- The lock file is not committed; only `rebar.config` is.
- To work on a library and Livery together, link its checkout under
  `_checkouts/` (see "Set up" in [CONTRIBUTING.md](https://github.com/benoitc/livery/blob/main/CONTRIBUTING.md)).
- A behaviour change found in the library is reported there, not
  worked around in an adapter.
