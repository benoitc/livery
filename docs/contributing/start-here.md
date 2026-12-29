# Start here to change Livery

This page is for you if you want to change Livery itself: fix a bug, add
a middleware, support a new kind of request. It tells you what to read
first, where to find the code for what you want to change, and how to
check your change before you open a pull request. If you only want to
use Livery, the [docs index](../README.md) is the better door.

## Read these first

You do not need to read the whole repository. Read, in this order:

1. [Design](../design.md), for the five rules every change is checked
   against. Most review comments come back to one of them.
2. [Architecture](../concepts/architecture.md), for how a request
   travels from a listener to your handler and back, and why the
   translator and the worker are kept separate.
3. The [code map](code-map.md), for where each part lives and which
   tests cover it.

## If you want to...

- [Add a middleware](add-a-middleware.md)
- [Change how a response is written](change-response-writing.md)
- [Add an adapter](add-an-adapter.md)
- [Add an authentication method](add-an-auth-method.md)
- [Add an outbound client layer](add-a-client-layer.md)
- [Follow a request through the system](debug-a-request.md)
- [Bump a wire library](bump-a-wire-library.md)

A problem in framing, header compression, flow control, QUIC or TLS is
not Livery's: it belongs to the wire library, and the fix goes there
(see "Where to report" in [CONTRIBUTING.md](https://github.com/benoitc/livery/blob/main/CONTRIBUTING.md)).

## Check your change

Run what CI runs:

```bash
rebar3 fmt
rebar3 compile
rebar3 lint
rebar3 as check xref
rebar3 as check dialyzer
rebar3 eunit
rebar3 ct
```

Then run the foundations check on what you changed. It looks for the
usual ways a change drifts from the five rules, such as a direct hackney
call outside `src/client/` or a clause for one adapter outside the
adapters:

```bash
.agents/skills/livery-foundations/scripts/check.sh main
```

Each line it prints is a lead, not a verdict: read the code it points to.

## Notes

- Every bug fix and feature comes with a test that fails without it.
- A change to how Livery answers requests is checked against the spec
  section it cites; the specs Livery implements are listed in
  [AGENTS.md](https://github.com/benoitc/livery/blob/main/AGENTS.md#specifications).
- Docs and the CHANGELOG entry go in the same pull request as the code.
