-module(livery_adapter).
-moduledoc """
Behaviour implemented by `livery_h1`, `livery_h2`, `livery_h3`, and
`livery_test_adapter`. An adapter written outside Livery implements it
the same way.

Adapters translate engine events into `#livery_req{}` values and
drive the response back onto the wire. They own no state machines;
framing, header compression, flow control, and TLS belong upstream
in `h1`, `h2`, `quic`, and `ws`.

Each adapter spawns a `livery_req_proc` for every incoming request
and routes body/trailers/eof messages to that pid. Once the
handler returns a `#livery_resp{}`, the core walks the body
variant and calls back into the adapter via the callbacks defined
here.

## Callbacks

- `start(Name, ListenSpec, Opts) -> {ok, Listener} | {error, _}`:
  start a listener for this adapter.
- `stop(Listener) -> ok`: stop a listener cleanly.
- `send_headers(Stream, Status, Headers, SendOpts) -> SendResult`:
  emit response headers. `SendOpts` may carry
  `end_stream => true` when the response has no body.
- `send_data(Stream, IoData, SendOpts) -> SendResult`: emit body
  bytes. `end_stream => true` closes the send half;
  `flush => true` hints the adapter to push immediately rather
  than batch.
- `send_trailers(Stream, Trailers) -> SendResult`: emit trailers
  (and implicitly close the send half).
- `send_informational(Stream, Status, Headers) -> SendResult`:
  optional: emit an interim (1xx) response, e.g. 103 Early Hints,
  ahead of the final response. May be called several times per
  stream. Adapters that cannot (or do not) implement it are
  reported as `informational => false` in `capabilities/1`, and
  `livery_req:inform/3` returns `{error, unsupported}`.
- `accept_ws(Stream, Req, HandlerMod, Opts) -> {ok, Pid} | {error, _}`:
  optional: hand the stream to a WebSocket session. Start it with
  `livery_ws:accept_session/6` once the handshake response is sent, so
  a session that fails to start is not answered twice.
  `livery_ws:upgrade/3` answers `501` on an adapter that does not
  implement it.
- `accept_wt(Stream, Req, HandlerMod, Opts) -> {ok, Pid} | {error, _}`:
  optional: hand the stream to a WebTransport session.
  `livery_wt:upgrade/3` answers `501` on an adapter that does not
  implement it.
- `reset(Stream, Reason) -> ok`: reset a stream with a
  protocol-specific reason.
- `peer_info(Stream) -> peer_info()`: return peer/TLS info for a
  stream.
- `capabilities(Listener) -> capabilities()`: return the
  capability bitmap of a listener.
""".

-export([implements/3]).

-export_type([
    listener/0,
    listen_spec/0,
    opts/0,
    stream/0,
    send_opts/0,
    capabilities/0,
    peer_info/0,
    reset_reason/0,
    send_result/0
]).

-type listener() :: term().
-type listen_spec() :: term().
-type opts() :: map().
-type stream() :: term().

-type send_opts() :: #{
    end_stream => boolean(),
    flush => boolean(),
    %% Whether an adapter should wait and retry on temporary transport
    %% backpressure (such as HTTP/3 `send_queue_full'). Defaults to `true';
    %% `false' asks for a single non-blocking attempt (used for overload
    %% shedding so one refused stream cannot stall a multiplexed connection).
    retry => boolean(),
    %% Per-response early-response inbound-drain budget. Honored by the
    %% HTTP/1.1 adapter on the stream-terminating call; ignored by
    %% adapters that read only `end_stream'.
    early_response_drain => livery_resp:drain()
}.

-type capabilities() :: #{
    trailers => boolean(),
    extended_connect => boolean(),
    datagrams => boolean(),
    capsules => boolean(),
    informational => boolean()
}.

-type peer_info() :: #{
    peer => {inet:ip_address(), inet:port_number()} | undefined,
    tls => undefined | map(),
    alpn => binary() | undefined
}.

-type reset_reason() :: term().

%% `send_buffer_full' (H2) and `send_timeout' (H3) mean the peer's flow
%% window stayed full; retry the same chunk or give up.
-type send_result() :: ok | {error, closed | send_buffer_full | send_timeout | term()}.

-callback start(Name :: atom(), listen_spec(), opts()) ->
    {ok, listener()} | {error, term()}.

-callback stop(listener()) -> ok.

-callback send_headers(
    stream(),
    100..599,
    [{binary(), binary()}],
    send_opts()
) ->
    send_result().

-callback send_data(stream(), iodata(), send_opts()) -> send_result().

-callback send_trailers(stream(), [{binary(), binary()}]) -> send_result().

-callback reset(stream(), reset_reason()) -> ok.

-callback peer_info(stream()) -> peer_info().

-callback capabilities(listener()) -> capabilities().

%% Optional: emit a complete response (status, headers and body) in one
%% call so the adapter can coalesce it into a single write instead of a
%% separate `send_headers' + `send_data'. `emit/3' uses it for a `full'
%% body with no trailers when the adapter exports it, and otherwise
%% falls back to the granular callbacks.
-callback send_full(
    stream(),
    100..599,
    [{binary(), binary()}],
    iodata(),
    send_opts()
) ->
    send_result().

%% Optional: emit an interim (1xx) response before the final one.
%% `livery_req:inform/3' calls it when exported and returns
%% `{error, unsupported}' otherwise.
-callback send_informational(
    stream(),
    100..199,
    [{binary(), binary()}]
) ->
    send_result().

%% Optional: hand the stream to a WebSocket session (`livery_ws:upgrade/3').
-callback accept_ws(stream(), livery_req:req(), module(), term()) ->
    {ok, pid()} | {error, term()}.

%% Optional: hand the stream to a WebTransport session
%% (`livery_wt:upgrade/3').
-callback accept_wt(stream(), livery_req:req(), module(), term()) ->
    {ok, pid()} | {error, term()}.

-optional_callbacks([send_full/5, send_informational/3, accept_ws/4, accept_wt/4]).

-doc """
Whether `Adapter` implements the optional callback `Fun/Arity`.

Optional features (`send_full/5`, `send_informational/3`, `accept_ws/4`,
`accept_wt/4`) are offered by implementing the callback; callers check
here instead of keeping a list of adapters.
""".
-spec implements(module() | undefined, atom(), arity()) -> boolean().
implements(undefined, _Fun, _Arity) ->
    false;
implements(Adapter, Fun, Arity) when is_atom(Adapter) ->
    _ = code:ensure_loaded(Adapter),
    erlang:function_exported(Adapter, Fun, Arity).
