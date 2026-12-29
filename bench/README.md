# Livery benchmarks

`livery_bench` drives keep-alive load against a reference handler
served by `livery_h1`, `livery_h2` (h2c), or `livery_h3`, and
reports latency percentiles and throughput. It also implements the
>10% p99 regression gate from the rewrite plan.

## Run

```
rebar3 as bench shell
1> livery_bench:run().                       %% H1, defaults
2> livery_bench:run(#{protocol => h3}).
3> livery_bench:run_all(#{connections => 100, duration_ms => 5000}).
```

Run it interactively (the example above) rather than with
`halt/0`: `run/1` stops the listener cleanly in its `after` clause,
whereas halting the VM mid-teardown logs spurious connection
crashes.

Options: `protocol` (`h1` | `h2` | `h3`, default `h1`),
`server` (`livery` | `cowboy` | `roadrunner`, default `livery`),
`workload` (`tiny` | `bytes1k` | `bytes10k` | `bytes100k` | `echo` |
`form` | `gzip` | `post1m`, default `tiny`), `connections` (default 50),
`duration_ms` (3000), `warmup_ms` (500), `port` (0 = ephemeral).
`run_all/0,1` runs all three protocols and returns `[{Protocol, Metrics}]`.

Examples for the `form` and `gzip` workloads:

```erlang
livery_bench:run(#{protocol => h1, workload => form}).
livery_bench:run(#{protocol => h2, workload => gzip}).
```

`run/0,1` prints a report and returns a metrics map:

```erlang
#{protocol => h1, workload => tiny, connections => 50, duration_ms => 3000,
  requests => N, reconnects => R, throughput_rps => F,
  p50_us => _, p90_us => _, p99_us => _, max_us => _}
```

`reconnects` counts connections re-established mid-run. All three
protocols keep one connection per worker and report 0 under steady
load; a non-zero count means requests were failing and the worker had
to reconnect.

## Indicative numbers (loopback, 100 conns, 5 s)

| Protocol | req/s | p50 | p99 |
|---|---|---|---|
| H1       | ~79k  | 1.0 ms | 4.7 ms |
| H2 (h2c) | ~75k  | 1.3 ms | 2.8 ms |
| H3       | ~16k  | 5.8 ms | 6.6 ms |

Loopback, single host (Apple silicon); absolute numbers are
host-specific. Use them only as a same-host before/after baseline,
not as cross-environment targets.

## Cross-server comparison (livery vs cowboy vs roadrunner vs bandit)

`bench/compare.sh` benchmarks **livery**, **cowboy**, **roadrunner**,
and **bandit** over HTTP/1.1 (cleartext) and HTTP/2 (over TLS,
ALPN-negotiated - the way h2 is actually deployed), across a few
realistic workloads rather than one static GET:

| Workload | request | what it stresses |
|---|---|---|
| `tiny` | `GET /` | accept + framing overhead |
| `bytes1k`/`10k`/`100k` | `GET /bytes/<n>` | response write path at 1/10/100 KiB |
| `echo` | `POST /echo` | body read + decode + encode (the common API path) |
| `form` | `POST /form` | 4 KiB `application/x-www-form-urlencoded` body decoded with `livery_ext:read_form/1` |
| `gzip` | `GET /gzip` | 4 KiB JSON payload compressed through `{livery_compress, #{}}` |
| `post1m` | `POST /post1m` | 1 MiB streaming POST body read chunk by chunk |

The sized payloads are built once and served from a cache (not rebuilt per
request), so the `bytes*` rows measure the response/write path rather than
`binary:copy`/GC.

Each server runs out of process on its own port and is driven by an
external client ([`wrk`](https://github.com/wg/wrk) for H1,
[`h2load`](https://nghttp2.org/documentation/h2load-howto.html) for H2),
so all four are treated identically and the load generator never shares a
VM with the server. Livery, cowboy, and roadrunner boot under one BEAM
(via `livery_bench:serve/3`); bandit boots under Elixir, pulling itself
in with `Mix.install` on first run (needs network and a one-time
compile). TLS uses the vendored self-signed test certs. The script prints
a per-run line and a summary table per protocol.

```
bench/compare.sh                                   # full matrix, 4t/64c/10s
SERVERS="livery cowboy roadrunner" DUR=5 bench/compare.sh
DUR=20 CONN=128 bench/compare.sh
SWEEP=1 bench/compare.sh                           # also a concurrency sweep (16/64/256/1024)
```

Requires `wrk`, `h2load`, `elixir`, `rebar3`, and `curl` on the PATH.

Indicative numbers (loopback, Apple silicon, 4t / 64c, req/s):

**HTTP/1.1 (cleartext, wrk)**

| Server | tiny | 1 KiB | 10 KiB | 100 KiB | echo |
|---|---|---|---|---|---|
| livery | ~119k | ~113k | ~105k | ~57k | ~106k |
| cowboy | ~133k | ~137k | ~132k | ~61k | ~130k |
| bandit | ~145k | ~144k | ~139k | ~57k | ~139k |

**HTTP/2 over TLS (h2load, 32 streams/conn)**

| Server | tiny | 1 KiB | 10 KiB | 100 KiB | echo |
|---|---|---|---|---|---|
| livery | ~121k | ~122k | ~116k | ~29k | ~110k |
| cowboy | ~80k | ~80k | ~80k | ~80k | ~40k |
| bandit | ~120k | ~107k | ~103k | ~61k | ~104k |

**HTTP/3 (livery only, in-VM quic_h3)**: ~15k req/s. Cowboy and bandit do
not speak HTTP/3, and external h3 load tools (`h2load` QUIC) do not
interoperate with the self-signed QUIC listener here, so H3 uses livery's
own in-VM `quic_h3` driver and is not comparable to the external H1/H2
figures (different load path; QUIC over loopback is bounded by the round
trip - measure off-box with a native client for absolute numbers).

Same-host, single runs; absolute numbers are host-specific and vary run to
run (cowboy's HTTP/2 in particular swings under `h2load`'s churn). What
holds across runs:

- **H1 large bodies: livery is competitive.** At 100 KiB the three are
  within noise (~57-61k), with livery on par - its `send_full/5`
  coalescing puts the full response in one `content-length` write.
- **H1 tiny GET: a ~10-15% gap** that traces to livery's worker process
  per request (the `cowboy_loop` analogue, traded for the ability to
  block/`receive` in a handler).
- **H2 large bodies: livery is slower** (~29k @ 100 KiB vs bandit ~61k),
  a real cost in the H2 body-send path (DATA-frame chunking / flow control
  / TLS writes), not allocation and not disconnect handling - a known
  lead to chase upstream.
- **livery's HTTP/2 `echo` beats cowboy's** (~110k vs ~40k): cowboy's h2
  POST path is its weak spot here.

## p99 regression gate

Capture a baseline on your benchmark host and compare future runs:

```erlang
Baseline = livery_bench:run(#{connections => 100, duration_ms => 10000}),
%% ... later, on the same host ...
Current  = livery_bench:run(#{connections => 100, duration_ms => 10000}),
{ok, _} = livery_bench:compare(Baseline, Current).
```

`compare/2` returns `{ok, _}` when the current p99 is within 110% of
the baseline p99, or `{regressed, Detail}` otherwise. Percentile
numbers are host-specific, so generate the baseline where the gate
runs rather than committing fixed numbers.

## Adversarial and resource-bounds benchmark

`livery_adversarial` and `bench/adversarial.sh` verify that Livery's RFC
limits, flow control, per-request worker isolation, and load shedding
hold under pathological traffic while steady well-behaved client traffic
runs concurrently.

Each run captures a quiet good-client baseline first, then runs each
scenario alongside steady `GET /` good-client traffic and measures:

- Good-client `requests`, `errors` (must be 0), `rps`, `p50_us`,
  `p99_us`, and `p99_ratio` against the quiet baseline.
- Server resource bounds: `peak_memory_mb`, `peak_binary_mb`,
  `peak_processes`, OS `peak_rss_mb` (sampled via `ps`), post-drain
  `in_flight` (`livery_drain:in_flight/0`, must return to 0), and
  `leaked_processes`.
- A `pass` / `fail` verdict with reasons for every scenario.

### Scenarios

| Scenario | Protocols | What it exercises |
|---|---|---|
| `slowloris` | H1 | Stalled partial requests, idle connections, and slow header drips against `request_timeout`, `idle_timeout`, and header size limits |
| `slow_upload_backpressure` | H1, H2 | Fast multi-MiB uploads into a slow-reading handler (16 KiB per 20 ms), checking that manual receive flow control bounds binary memory and worker mailbox size |
| `oversized_body_flood` | H1, H2 | 512 KiB POST bodies (declared `Content-Length` and streamed/chunked) against a 64 KiB body cap, checking clean `413` responses and bounded memory |
| `slow_reader` | H1, H2 | Stalled clients requesting 64 KiB and streamed responses without reading (no TCP `recv` on H1, tiny window and no `WINDOW_UPDATE` on H2), checking bounded outbound memory |
| `disconnect_churn` | H1, H2 | Rapid TCP closes and HTTP/2 `RST_STREAM` cancels 5 ms into a 200 ms SSE handler using `livery_req:on_disconnect/2`, checking prompt cancellation and zero leaked workers |
| `malformed_flood` | H1, H2 | Oversized request lines, oversized headers, `Content-Length` + `Transfer-Encoding` conflicts, and invalid chunks on H1; raw HTTP/2 frames for Rapid Reset, `PING` flood, `SETTINGS` flood, and oversized `CONTINUATION` blocks (RFC 9113 section 10.5) on H2, checking clean rejections / `GOAWAY` frames |
| `noisy_neighbor_crash` | H1, H2 | Mixes steady `GET /` with slow 50-100 ms handlers, crashing handlers (`error(boom)` returning `500`), and short-lived connection churn to verify per-request isolation |
| `overload_shedding` | H1, H2 | Spikes concurrent requests past a `livery_concurrency` cap, checking clean `503` shedding, bounded processes, and latency recovery once the spike ends |

### Out-of-process run (recommended)

`bench/adversarial.sh` starts `livery_adversarial:serve/3` in one BEAM
VM, samples its OS RSS with `ps`, drives the scenarios from a second
BEAM VM via `livery_adversarial:run_external/1`, prints a summary table,
saves structured JSON stats (default `/tmp/livery_adversarial_<ts>.json`
so the git working tree stays clean), and exits non-zero if any scenario
fails.

```bash
bench/adversarial.sh                                    # H1 + H2, 3s per scenario
PROTO=h1 DUR=2 bench/adversarial.sh                     # H1 only, 2s per scenario
PROTO=h2 SCENARIO=malformed_flood bench/adversarial.sh  # Single scenario
PROTO=h2tls DUR=2 bench/adversarial.sh                  # HTTP/2 over TLS
OUT=/tmp/adv_baseline.json bench/adversarial.sh         # Save baseline stats
BASELINE=/tmp/adv_baseline.json bench/adversarial.sh    # Compare against baseline
```

### In-VM run and stat persistence

```erlang
rebar3 as bench shell
1> R = livery_adversarial:run_all(#{duration_ms => 1500}).
2> livery_adversarial:save("/tmp/adv_baseline.json", R).
%% ... later ...
3> R2 = livery_adversarial:run_all(#{duration_ms => 1500}).
4> Cmp = livery_adversarial:compare("/tmp/adv_baseline.json", R2).
5> livery_adversarial:report(Cmp).
```

`save/2` writes JSON when the path ends in `.json` (including OTP
release, ERTS version, git SHA, timestamp, baselines, and all scenario
metrics) and an Erlang term file otherwise. `compare/2` accepts maps or
file paths and flags verdict failures, p99 latency regressions,
throughput drops, or peak memory growth.

## Stress vs. benchmark

This harness measures throughput and latency under load. Stability
under concurrency is checked separately by
`test/livery_stress_SUITE.erl`, a bounded Common Test suite that
hammers the H1 adapter (sustained keep-alive load and connection
churn) and asserts the invariants that matter: zero errors, the
per-request workers drain back to zero (`livery_drain:in_flight/0`,
i.e. no leak), and the service stays responsive. It runs in CI; use
this `bench` harness for heavy, long-running soak testing.
