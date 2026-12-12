# Follow-ups

Work we know about and have not scheduled yet. What is done is in the
[CHANGELOG](../CHANGELOG.md), under the release that shipped it; a problem
that belongs to a wire library goes to that library's tracker.

## Benchmarking: H3 needs an external client

The bench harness runs inside the VM and makes H3 look slower than it
is. What we found (loopback, 14 schedulers):

- H3 throughput tops out at ~18k req/s by 16 connections and stays
  flat up to 200 connections; only latency grows (throughput =
  concurrency / latency). H1 goes up to ~74k.
- CPU is not the limit: the schedulers are busy ~32% of the time
  overall (about 10 of 14 cores idle) during the H3 run.
- Nor is the server's pool of UDP listeners: `pool_size` 1 through 8
  makes no difference to the in-VM number.

The limit is the QUIC round trip inside the VM: the harness runs the
QUIC client and server in the same BEAM VM, so the client's own work
adds to every request. To measure H3 server throughput, drive Livery
from an external native QUIC client (quiche-client, h2load with
HTTP/3, or curl --http3) on a separate process or host. Profiling
already showed Livery's H3 adapter is not the bottleneck.

`livery_h3:start/1` now accepts `pool_size` (forwarded to
`quic_h3`); `>1` enables SO_REUSEPORT so production H3 can use more
than one UDP reader process. It does not change the in-VM benchmark,
but helps real external traffic spread across cores.

## OpenID Connect Front-Channel Logout

Not started. Back-Channel Logout 1.0 is supported (`livery_auth_backchannel`,
on top of the session store). Front-Channel Logout 1.0, where the provider
loads a page of the application in a hidden frame to sign the user out, is
not: it relies on third-party cookies, which many browsers block, so
back-channel logout is the one to use. Revisit if a provider without
back-channel support needs it.
