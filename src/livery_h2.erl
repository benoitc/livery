-module(livery_h2).
-moduledoc """
HTTP/2 adapter on top of the `h2` library.

Starts an `h2` server bound to a Livery middleware stack and
handler. Each accepted connection runs `livery_conn_translator` inside
`h2`'s connection owner process (`connection_handler`, with
`flow_control => manual` and `request_end_stream => true`), which:

1. Caches the connection's peer address and TLS client-certificate
   metadata once per connection.
2. Builds a `#livery_req{}` and spawns one `livery_req_proc` worker for
   each inbound request (skipping body messages when `END_STREAM` was
   set on `HEADERS`).
3. Routes `{h2, Conn, {data | trailers | stream_reset, StreamId, ...}}`
   into `{livery_body, Ref, _}` messages for each active stream's
   worker, enforces `max_body`, and batches `h2:consume_async/3`
   flow-control credit.

Response emission goes through `livery:emit/3` and lands on the
adapter callbacks (`send_headers/4`, `send_full/5`, `send_data/3`,
`send_trailers/2`, `reset/2`), which call into
`h2:send_response/4`, `h2:respond/5`, `h2:respond_async/5`,
`h2:send_data/3,4`, and `h2:send_trailers/3`. `extended_connect` is
reported as supported in `capabilities/1`.
""".

-behaviour(livery_adapter).

-include("livery.hrl").

%% Default request-body ceiling (16 MiB); override with `max_body'
%% (`infinity' disables it). See livery_h1 for the rationale.
-define(DEFAULT_MAX_BODY, 16 * 1024 * 1024).

%% Per-connection options: exactly the set h2 selects into its connection
%% opts, so the listener and the serve-an-accepted-socket path forward the
%% same ones.
-define(CONN_KEYS, [settings, enable_connect_protocol, connection_window_size]).

%% Default H2 connection-level receive window (1 MiB, shared across
%% concurrent streams on one connection; individual streams remain
%% bounded to their 64 KiB manual window).
-define(DEFAULT_CONN_WINDOW, 1048576).

-compile({inline, [closed_guard/1, to_bin/1]}).

-export([start/1, accept_ws/4, accept_wt/4, serve_opts/2]).

-export([
    start/3,
    stop/1,
    send_headers/4,
    send_data/3,
    send_full/5,
    send_trailers/2,
    send_informational/3,
    reset/2,
    peer_info/1,
    capabilities/1
]).

-export_type([listen_opts/0, listener/0, stream/0]).

-type listener() :: h2:server_ref().
%% The third element is the protocol ALPN settled on for this connection
%% (`undefined' for cleartext h2c). Only the process that handshaked the
%% socket ever knows it, so it rides along rather than being looked up.
-type stream() :: {h2:connection(), h2:stream_id(), binary() | undefined}.

-type listen_opts() :: #{
    port => inet:port_number(),
    %% Bind address. An IPv6 8-tuple selects the inet6 family.
    ip => inet:ip_address(),
    %% Bind the IPv6 wildcard (`::') when no explicit `ip' is given.
    inet6 => boolean(),
    transport => tcp | ssl,
    cert => binary() | string(),
    key => binary() | string(),
    cacerts => [binary()],
    %% Client-certificate policy. `verify_peer' asks for (and requires) a
    %% client certificate and needs `cacerts'; h2 rejects the pair otherwise
    %% rather than listening with authentication silently off.
    verify => verify_none | verify_peer,
    ssl_opts => [ssl:tls_server_option()],
    acceptors => pos_integer(),
    settings => map(),
    connection_window_size => 65535..2147483647,
    enable_connect_protocol => boolean(),
    max_body => non_neg_integer() | infinity,
    %% Shared service config, readable in handlers via livery_req:config/1.
    config => term(),
    stack := livery_middleware:stack(),
    handler := livery_middleware:handler()
}.

%%====================================================================
%% Public API
%%====================================================================

-doc """
Start a listener with the given options.

`Opts` must include `stack` and `handler`. `port` defaults to 0
(random port). `transport` defaults to `tcp` for h2c; pass `ssl`
plus `cert` and `key` to serve over TLS with ALPN-negotiated h2.
""".
-spec start(listen_opts()) -> {ok, listener()} | {error, term()}.
start(Opts) when is_map(Opts) ->
    start(undefined, Opts, #{}).

%%====================================================================
%% livery_adapter callbacks
%%====================================================================

-spec start(atom() | undefined, listen_opts(), map()) ->
    {ok, listener()} | {error, term()}.
start(_Name, Opts, _StartOpts) ->
    case livery_tls:check_listen_opts(Opts) of
        ok ->
            H2Opts = build_h2_opts(Opts, maps:get(stack, Opts), maps:get(handler, Opts)),
            h2:start_server(maps:get(port, Opts, 0), require_peer_cert(H2Opts));
        {error, _} = E ->
            E
    end.

%% h2 asks for a client certificate with `verify_peer' but does not
%% require one; make a missing certificate fail the handshake, as the
%% HTTP/1.1 and ALPN listeners do.
require_peer_cert(#{verify := verify_peer} = H2Opts) ->
    H2Opts#{ssl_opts => [{fail_if_no_peer_cert, true} | maps:get(ssl_opts, H2Opts, [])]};
require_peer_cert(H2Opts) ->
    H2Opts.

-spec stop(listener()) -> ok.
stop(Listener) ->
    _ = h2:stop_server(Listener),
    ok.

-spec send_headers(
    stream(),
    100..599,
    [{binary(), binary()}],
    livery_adapter:send_opts()
) ->
    livery_adapter:send_result().
send_headers({Conn, StreamId, _Alpn}, Status, Headers, Opts) ->
    case maps:get(end_stream, Opts, false) of
        true when Status >= 200 ->
            %% Single HEADERS(END_STREAM) frame via h2:respond_async/5 so empty
            %% responses (204, 304, HEAD, 503 overload) take one non-blocking
            %% batched cast instead of send_response/4 + send_data(<<>>, true).
            %% Oversized headers and CONNECT streams fall back inside h2.
            h2:respond_async(Conn, StreamId, Status, Headers, <<>>);
        true ->
            closed_guard(fun() ->
                case h2:send_response(Conn, StreamId, Status, Headers) of
                    ok -> h2:send_data(Conn, StreamId, <<>>, true);
                    Other -> Other
                end
            end);
        false ->
            closed_guard(fun() -> h2:send_response(Conn, StreamId, Status, Headers) end)
    end.

-spec send_data(stream(), iodata(), livery_adapter:send_opts()) ->
    livery_adapter:send_result().
send_data({Conn, StreamId, _Alpn}, IoData, Opts) ->
    EndStream = maps:get(end_stream, Opts, false),
    closed_guard(fun() -> h2:send_data(Conn, StreamId, to_bin(IoData), EndStream) end).

%% Coalesced full response: HEADERS + DATA in one h2 call (and one
%% socket write). Keeps synchronous h2:respond/5 so send_buffer_full
%% backpressure propagates to livery:emit/3 and multi-stream bursts
%% coalesce cleanly inside h2 before exiting workers wake the translator.
%% h2:respond/5 falls back to the granular path itself when it cannot
%% coalesce (oversized headers/body or CONNECT streams).
-spec send_full(
    stream(),
    100..599,
    [{binary(), binary()}],
    iodata(),
    livery_adapter:send_opts()
) ->
    livery_adapter:send_result().
send_full({Conn, StreamId, _Alpn}, Status, Headers, IoData, _Opts) ->
    closed_guard(fun() -> h2:respond(Conn, StreamId, Status, Headers, to_bin(IoData)) end).

-spec to_bin(iodata()) -> binary().
to_bin(Bin) when is_binary(Bin) -> Bin;
to_bin(Io) -> iolist_to_binary(Io).

-spec send_trailers(stream(), [{binary(), binary()}]) ->
    livery_adapter:send_result().
send_trailers({Conn, StreamId, _Alpn}, Trailers) ->
    closed_guard(fun() -> h2:send_trailers(Conn, StreamId, Trailers) end).

%% Interim responses ride the normal HEADERS path: a 1xx block carries
%% no END_STREAM (1xx is not body-forbidden) and the final response
%% follows on the same stream. h2 itself rejects 101 (RFC 9113 §8.6).
-spec send_informational(stream(), 100..199, [{binary(), binary()}]) ->
    livery_adapter:send_result().
send_informational({Conn, StreamId, _Alpn}, Status, Headers) ->
    closed_guard(fun() -> h2:send_response(Conn, StreamId, Status, Headers) end).

%% A send to a connection whose client has gone away exits the underlying
%% `gen_statem:call` (e.g. `{{shutdown, {send_failed, closed}}, _}` or
%% `{noproc, _}`). Map that to `{error, closed}`, the way `gen_tcp:send`
%% already reports it on H1, so `livery:emit/3` treats it as a normal
%% disconnect instead of a handler crash. The crash path would log the
%% response body (carried in the stacktrace), which is both a throughput
%% sink on large responses and a log-hygiene leak.
-spec closed_guard(fun(() -> R)) -> R | {error, closed}.
closed_guard(Fun) ->
    try
        Fun()
    catch
        exit:{noproc, _} -> {error, closed};
        exit:{normal, _} -> {error, closed};
        exit:{{shutdown, _}, _} -> {error, closed}
    end.

-spec reset(stream(), term()) -> ok.
reset({Conn, StreamId, _Alpn}, _Reason) ->
    h2:cancel_async(Conn, StreamId).

-spec peer_info(stream()) -> livery_adapter:peer_info().
peer_info({Conn, _StreamId, Alpn}) ->
    #{peer => h2_peer(Conn), tls => undefined, alpn => Alpn}.

-spec capabilities(listener()) -> livery_adapter:capabilities().
capabilities(_Listener) ->
    #{
        trailers => true,
        extended_connect => true,
        datagrams => false,
        capsules => false,
        informational => true
    }.

%%====================================================================
%% WebSocket handoff (RFC 8441 extended CONNECT)
%%====================================================================

-doc """
Accept a WebSocket session on an extended-CONNECT stream.

Validates the RFC 8441 handshake, replies `200` (extended CONNECT
uses 200, not 101), then hands the stream to the `ws` library
driven by the `livery_ws_h2` transport.
""".
-spec accept_ws(stream(), livery_req:req(), module(), term()) ->
    {ok, pid()} | {error, term()}.
accept_ws({Conn, StreamId, _Alpn}, Req, HandlerMod, Opts) ->
    {ValidateOpts, AcceptOpts0} = livery_ws:handshake_opts(Opts),
    Pseudo = connect_pseudo_headers(Req, <<"websocket">>),
    case ws_h2_upgrade:validate_request(Pseudo, ValidateOpts) of
        {ok, Info} ->
            {ExtHeaders, AcceptOpts} = livery_ws:deflate_opts(Info, Opts, AcceptOpts0),
            RespHeaders = drop_status(ws_h2_upgrade:response_headers(Info)) ++ ExtHeaders,
            case h2:send_response(Conn, StreamId, 200, RespHeaders) of
                ok ->
                    ok = hand_off(Conn, StreamId, Req),
                    WsReq = #{
                        method => <<"CONNECT">>,
                        path => livery_req:path(Req),
                        query => livery_req:query(Req),
                        headers => livery_req:headers(Req),
                        peer => h2_peer(Conn)
                    },
                    livery_ws:accept_session(
                        livery_ws_h2,
                        {Conn, StreamId},
                        WsReq,
                        HandlerMod,
                        Opts,
                        AcceptOpts
                    );
                Err ->
                    {error, {send_response_failed, Err}}
            end;
        {error, Reason} ->
            {error, {bad_request, Reason}}
    end.

%% ws_h2_upgrade:response_headers/1 includes a `:status` pseudo; h2
%% sets the status itself, so strip it before send_response.
drop_status(Headers) ->
    [{N, V} || {N, V} <- Headers, N =/= <<":status">>].

%% The h2 request does not carry the peer, but the h2 connection knows
%% it. A connection that is already gone (client disconnected) reads as
%% undefined instead of crashing the caller.
-spec h2_peer(term()) -> {inet:ip_address(), inet:port_number()} | undefined.
h2_peer(Conn) ->
    try h2:peername(Conn) of
        {ok, Peer} -> Peer;
        {error, _} -> undefined
    catch
        exit:_ -> undefined
    end.

%%====================================================================
%% WebTransport handoff (called by livery_wt:upgrade/3)
%%====================================================================

-doc """
Hand an extended-CONNECT stream to the `webtransport` library.

Reconstructs the CONNECT pseudo-headers from the request value
(the adapter delivers method/path out of band, but
`webtransport:accept/4` expects them inline) and calls
`webtransport:accept/4` with `transport => h2`.
""".
-spec accept_wt(stream(), livery_req:req(), module(), term()) ->
    {ok, pid()} | {error, term()}.
accept_wt({Conn, StreamId, _Alpn}, Req, HandlerMod, Opts) ->
    ok = hand_off(Conn, StreamId, Req),
    Headers = connect_pseudo_headers(Req, <<"webtransport">>),
    webtransport:accept(Conn, StreamId, Headers, Opts#{
        transport => h2,
        handler => HandlerMod,
        handler_opts => maps:get(handler_opts, Opts, #{})
    }).

%%====================================================================
%% Internals: per-request dispatch
%%====================================================================

-spec build_h2_opts(
    listen_opts(),
    livery_middleware:stack(),
    livery_middleware:handler()
) -> map().
build_h2_opts(Opts, Stack, Handler) ->
    Transport = maps:get(transport, Opts, tcp),
    Base = conn_base(Opts, Stack, Handler, Transport, listener_alpn(Transport)),
    copy_keys(
        [ip, inet6, cert, key, cacerts, verify, ssl_opts, acceptors] ++ ?CONN_KEYS,
        Opts,
        Base#{transport => Transport}
    ).

%% A dedicated TLS listener advertises `h2' and nothing else, so that is
%% what ALPN settles on; cleartext h2c negotiates nothing. The multiplexed
%% listener knows the real value and passes it to `serve_opts/2' instead.
-spec listener_alpn(tcp | ssl) -> binary() | undefined.
listener_alpn(ssl) -> <<"h2">>;
listener_alpn(tcp) -> undefined.

-doc """
Build the `h2:serve_socket/2` option map for a socket the caller
already accepted and handshaked.

Used by `livery_h1h2` after ALPN settles on `h2`. `Opts` is the
listener's `listen_opts()`; `Alpn` is the protocol actually
negotiated. Listen-time keys (`cert`, `acceptors`, ...) are
dropped: the socket is already up, so only the per-connection
options apply.
""".
-spec serve_opts(listen_opts(), binary() | undefined) -> map().
serve_opts(Opts, Alpn) ->
    Stack = maps:get(stack, Opts),
    Handler = maps:get(handler, Opts),
    copy_keys(?CONN_KEYS, Opts, conn_base(Opts, Stack, Handler, ssl, Alpn)).

-spec conn_base(
    listen_opts(),
    livery_middleware:stack(),
    livery_middleware:handler(),
    tcp | ssl,
    binary() | undefined
) -> map().
conn_base(Opts, Stack, Handler, Transport, Alpn) ->
    MaxBody = maps:get(max_body, Opts, ?DEFAULT_MAX_BODY),
    StreamWin = maps:get(initial_window_size, maps:get(settings, Opts, #{}), 65535),
    #{
        %% Start every accepted stream in manual flow control from byte 0;
        %% `connection_handler' wires `stream_handler => self()' so all
        %% stream events reach the connection loop in arrival order without
        %% a per-request `set_stream_handler/4' call.
        flow_control => manual,
        request_end_stream => true,
        connection_window_size => ?DEFAULT_CONN_WINDOW,
        connection_handler => make_conn_handler(
            Stack,
            Handler,
            MaxBody,
            maps:get(config, Opts, undefined),
            Transport,
            Alpn,
            StreamWin div 2
        )
    }.

-spec copy_keys([atom()], map(), map()) -> map().
copy_keys([], _Src, Dst) ->
    Dst;
copy_keys([K | Rest], Src, Dst) ->
    case maps:find(K, Src) of
        {ok, V} -> copy_keys(Rest, Src, maps:put(K, V, Dst));
        error -> copy_keys(Rest, Src, Dst)
    end.

-spec make_conn_handler(
    livery_middleware:stack(),
    livery_middleware:handler(),
    non_neg_integer() | infinity,
    term(),
    tcp | ssl,
    binary() | undefined,
    non_neg_integer()
) -> fun((h2:connection(), h2:conn_info()) -> ok).
make_conn_handler(Stack, Handler, MaxBody, Config, Transport, Alpn, CreditThreshold) ->
    Compiled = livery_middleware:compile(Stack, Handler),
    Ctx = #{
        stack => [],
        handler => Compiled,
        max_body => MaxBody,
        config => Config,
        transport => Transport,
        alpn => Alpn,
        credit_threshold => CreditThreshold
    },
    fun(Conn, ConnInfo) ->
        serve_connection(Conn, ConnInfo, Ctx)
    end.

%% Runs in the per-connection owner process `h2' spawns for each accepted
%% connection. Caches peer and TLS client-certificate metadata once per
%% connection and drives `livery_conn_translator' for all concurrent
%% streams on this connection.
-spec serve_connection(h2:connection(), h2:conn_info(), map()) -> ok.
serve_connection(Conn, ConnInfo, Ctx) ->
    #{
        stack := Stack,
        handler := Handler,
        max_body := MaxBody,
        config := Config,
        transport := Transport,
        alpn := Alpn,
        credit_threshold := CreditThreshold
    } = Ctx,
    Peer = peer_from_info(maps:get(peer, ConnInfo, {error, closed})),
    Tls = tls_info(maps:get(peercert, ConnInfo, {error, no_peercert}), Transport),
    livery_conn_translator:run(#{
        tag => h2,
        conn => Conn,
        adapter => ?MODULE,
        stack => Stack,
        handler => Handler,
        max_body => MaxBody,
        config => Config,
        credit_threshold => CreditThreshold,
        build_stream => fun(StreamId) -> {Conn, StreamId, Alpn} end,
        build_request => fun(StreamId, Method, Path, Headers) ->
            build_conn_request(Conn, StreamId, Method, Path, Headers, Alpn, Peer, Tls)
        end,
        %% Flow control: the window opens only as the handler reads, batched
        %% to half the stream window and cast asynchronously so the shared
        %% translator never waits on WINDOW_UPDATE socket writes.
        credit => fun(StreamId, Bytes) ->
            h2:consume_async(Conn, StreamId, Bytes)
        end,
        %% The response is out; RST_STREAM(NO_ERROR) tells the client to
        %% stop sending the rest (RFC 9113 Section 8.1).
        on_abandoned => fun(StreamId) ->
            h2:cancel_async(Conn, StreamId, no_error)
        end,
        %% Peer sent GOAWAY: reply with a graceful GOAWAY so in-flight
        %% streams finish before closing (RFC 9113 Section 6.8).
        on_goaway => fun() ->
            closed_guard(fun() -> h2:goaway(Conn) end)
        end
    }).

-spec build_conn_request(
    h2:connection(),
    h2:stream_id(),
    binary(),
    binary(),
    h2:headers(),
    binary() | undefined,
    {inet:ip_address(), inet:port_number()} | undefined,
    undefined | livery_tls:info()
) -> {livery_req:req(), stream(), binary()}.
build_conn_request(Conn, StreamId, Method, Path, Headers, Alpn, Peer, Tls) ->
    {RawPath, RawQuery} = livery_translator:split_query(
        livery_translator:request_target(Method, Path, Headers)
    ),
    Stream = {Conn, StreamId, Alpn},
    {Authority, Scheme, AppHeaders} = split_h2_headers(Headers),
    %% RFC 9113 section 8.2 enforces lowercase header names on the wire.
    Req = #livery_req{
        protocol = h2,
        method = Method,
        scheme = Scheme,
        authority = Authority,
        path = RawPath,
        headers = AppHeaders,
        adapter = ?MODULE,
        stream = Stream,
        engine_pid = Conn,
        peer = Peer,
        tls = Tls
    },
    {Req, Stream, RawQuery}.

%% Register `Pid' as the stream's handler, with `manual' or `auto' flow
%% control. Used when handing off an extended-CONNECT stream to a
%% WebSocket or WebTransport session.
set_stream_handler(Conn, StreamId, Pid, Flow) ->
    closed_guard(fun() ->
        h2:set_stream_handler(Conn, StreamId, Pid, #{drain_buffer => false, flow_control => Flow})
    end).

%% Before a WebSocket or WebTransport session takes the stream: its
%% translator lets it go, and the stream returns to `auto' flow control,
%% since the session reads it without calling h2:consume/3. h2 keeps a
%% stream's mode when the session registers itself.
-spec hand_off(h2:connection(), h2:stream_id(), livery_req:req()) -> ok.
hand_off(Conn, StreamId, #livery_req{notifier_pid = Translator} = Req) ->
    ok = livery_translator:release(Req),
    _ = set_stream_handler(Conn, StreamId, Translator, auto),
    ok.

-spec peer_from_info({ok, {inet:ip_address(), inet:port_number()}} | {error, term()}) ->
    {inet:ip_address(), inet:port_number()} | undefined.
peer_from_info({ok, Peer}) -> Peer;
peer_from_info(_) -> undefined.

%% `undefined' marks an h2c listener.
-spec tls_info({ok, binary()} | {error, term()}, tcp | ssl) -> undefined | livery_tls:info().
tls_info(PeerCert, ssl) -> livery_tls:info(PeerCert);
tls_info(_PeerCert, _) -> undefined.

%% RFC 9113 section 8.3 guarantees all pseudo-headers precede regular
%% headers on the wire, and `h2' validates that before dispatch. Peel the
%% leading pseudo-headers (`:authority', `:scheme', keeping `:protocol'
%% if present) so the regular header tail is shared without copying or
%% reversing the whole list.
-spec split_h2_headers(h2:headers()) -> {binary(), binary(), h2:headers()}.
split_h2_headers(Headers) ->
    split_h2_headers(Headers, <<>>, undefined, []).

-spec split_h2_headers(h2:headers(), binary(), binary() | undefined, h2:headers()) ->
    {binary(), binary(), h2:headers()}.
split_h2_headers([{<<":authority">>, V} | Rest], <<>>, Scheme, Kept) ->
    split_h2_headers(Rest, V, Scheme, Kept);
split_h2_headers([{<<":authority">>, _} | Rest], Authority, Scheme, Kept) ->
    split_h2_headers(Rest, Authority, Scheme, Kept);
split_h2_headers([{<<":scheme">>, V} | Rest], Authority, undefined, Kept) ->
    split_h2_headers(Rest, Authority, V, Kept);
split_h2_headers([{<<":scheme">>, _} | Rest], Authority, Scheme, Kept) ->
    split_h2_headers(Rest, Authority, Scheme, Kept);
split_h2_headers([{<<$:, _/binary>>, _} = H | Rest], Authority, Scheme, Kept) ->
    split_h2_headers(Rest, Authority, Scheme, [H | Kept]);
split_h2_headers(Regular, Authority, Scheme0, Kept) ->
    Scheme =
        case Scheme0 of
            undefined -> <<"http">>;
            _ -> Scheme0
        end,
    WithKept =
        case Kept of
            [] -> Regular;
            _ -> lists:reverse(Kept, Regular)
        end,
    AppHeaders = maybe_add_host(Authority, Regular, WithKept),
    {Authority, Scheme, AppHeaders}.

-spec maybe_add_host(binary(), h2:headers(), h2:headers()) -> h2:headers().
maybe_add_host(<<>>, _Regular, Headers) ->
    Headers;
maybe_add_host(Authority, Regular, Headers) ->
    case lists:keymember(<<"host">>, 1, Regular) of
        true -> Headers;
        false -> [{<<"host">>, Authority} | Headers]
    end.

%% Rebuild the pseudo-header proplist the ws/webtransport handshake
%% validators read. The adapter delivers method/path/scheme/authority
%% out of band, so they are re-injected here.
-spec connect_pseudo_headers(livery_req:req(), binary()) ->
    [{binary(), binary()}].
connect_pseudo_headers(Req, Protocol) ->
    Path =
        case livery_req:query(Req) of
            <<>> -> livery_req:path(Req);
            Query -> <<(livery_req:path(Req))/binary, "?", Query/binary>>
        end,
    [
        {<<":method">>, livery_req:method(Req)},
        {<<":protocol">>, Protocol},
        {<<":scheme">>, livery_req:scheme(Req)},
        {<<":authority">>, livery_req:authority(Req)},
        {<<":path">>, Path}
        | livery_req:headers(Req)
    ].
