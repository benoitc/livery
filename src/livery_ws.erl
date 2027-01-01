-module(livery_ws).
-moduledoc """
WebSocket integration on top of the `ws` library.

A handler that wants to upgrade a request to WebSocket calls
`upgrade/3` inside its body. The function performs the
protocol-specific handshake by dispatching to the adapter's
`accept_ws/4` helper. The return value is a sentinel response
(`status = 101`, `body = taken_over`) that tells `livery:emit/3`
no further bytes need to be written: the stream/socket now belongs
to the `ws` session.

```erlang
my_ws_route(Req) ->
    livery_ws:upgrade(Req, my_chat_handler, #{}).
```

`my_chat_handler` is a module implementing the `ws_handler`
behaviour (defined by `erlang_ws`).

WebSocket runs over H1 (plain `Upgrade`), H2 (RFC 8441 extended
CONNECT, via `livery_ws_h2`), and H3 (RFC 9220 extended CONNECT,
via `livery_ws_h3`).
""".

-include("livery.hrl").

-export([upgrade/3, accept_session/6, accept_connect_session/7, handshake_opts/1, deflate_opts/3]).

-export_type([handler_module/0, handler_opts/0]).

-type handler_module() :: module().
-type handler_opts() :: term().

-doc """
Upgrade the current request to a WebSocket session.

`HandlerMod` must implement the `ws_handler` behaviour. `Opts`
is a map forwarded as `HMod:init(Req, Opts)`'s second argument by
the `ws` library. Some keys are also interpreted by the handshake
(and left in `Opts`, so the handler still sees them):

- `subprotocols => [binary()]` drives subprotocol negotiation: the
  first of these the client also offers is echoed in the response
  `Sec-WebSocket-Protocol`, and a client offering none of them is
  rejected. Omit to skip negotiation.
- `idle_timeout => timeout()` overrides the session idle timeout
  (`infinity` never idle-closes). Omit for the `ws` default.
- `max_frame_size => pos_integer()` and
  `max_message_size => pos_integer()` bound a single frame and a
  reassembled fragmented message; a peer exceeding them is closed
  with `1009`. Omit for the `ws` defaults (16 MiB / 64 MiB).
- `compress => true` negotiates permessage-deflate (RFC 7692) when
  the client offers it; the session then runs compressed in both
  directions. Clients not offering it are served uncompressed.

When the session ends because the peer sent a close frame, the
handler's `terminate/2` receives `{remote, Code, Reason}` (or
`remote` for a bare close without a status code).

The handler's `init/2` runs once the handshake response is sent. It
refuses the connection by returning `{stop, Reason, State}`: the
stream is closed and `terminate/2` receives `Reason` and `State`. To
answer with an HTTP status instead, such as `403`, decide before
calling `upgrade/3`.

The handler's `Req` is a map with `method`, `path`, `query`,
`headers` and `peer => {IpAddress, Port}`, the client address from the
socket (H1), the h2 connection (H2), or the QUIC connection (H3).

Returns a `#livery_resp{}` value:

- `status = 101, body = taken_over` once the handshake response is
  sent, including when the handler's `init/2` then refuses the
  connection. The adapter owns nothing further on this stream after
  this point.
- `status = 400` with a textual body when the inbound headers do
  not satisfy RFC 6455.
- `status = 501` when the adapter does not implement `accept_ws/4`
  (H1, H2, and H3 all do; see `livery_adapter`).
""".
-spec upgrade(livery_req:req(), handler_module(), handler_opts()) ->
    livery_resp:resp().
upgrade(Req, HandlerMod, Opts) ->
    Adapter = livery_req:adapter(Req),
    case livery_adapter:implements(Adapter, accept_ws, 4) of
        true ->
            Stream = livery_req:stream(Req),
            upgrade_result(Adapter:accept_ws(Stream, Req, HandlerMod, Opts));
        false ->
            livery_resp:text(
                501,
                <<"WebSocket upgrade not supported on this protocol">>
            )
    end.

-spec upgrade_result({ok, pid()} | {error, term()}) -> livery_resp:resp().
upgrade_result({ok, _SessionPid}) ->
    #livery_resp{status = 101, body = taken_over};
upgrade_result({error, {session, _Reason}}) ->
    %% The handshake response is out and the session closed the stream,
    %% so there is nothing left to answer.
    #livery_resp{status = 101, body = taken_over};
upgrade_result({error, {bad_request, Why}}) ->
    livery_resp:text(
        400,
        iolist_to_binary([<<"bad ws upgrade: ">>, format_reason(Why)])
    );
upgrade_result({error, Reason}) ->
    livery_resp:text(
        500,
        iolist_to_binary([<<"ws upgrade failed: ">>, format_reason(Reason)])
    ).

-doc """
Start the `ws` session on a stream whose handshake response is sent.
Called by the H1/H2/H3 adapters in place of `ws:accept/6`.

A failure is returned as `{error, {session, Reason}}`, for example
when the handler's `init/2` refuses the connection, so `upgrade/3`
knows not to answer on the stream again.
""".
-spec accept_session(module(), term(), map(), handler_module(), handler_opts(), map()) ->
    {ok, pid()} | {error, {session, term()}}.
accept_session(Transport, Handle, WsReq, HandlerMod, Opts, AcceptOpts) ->
    case ws:accept(Transport, Handle, WsReq, HandlerMod, Opts, AcceptOpts) of
        {ok, Pid} -> {ok, Pid};
        {error, Reason} -> {error, {session, Reason}}
    end.

-doc """
Split upgrade `Opts` into the two handshake option maps the adapters
need: `{ValidateOpts, AcceptOpts}`. `ValidateOpts` drives
`ws_hN_upgrade:validate_request/2` (subprotocol negotiation) and
`AcceptOpts` drives `ws:accept/6` (idle timeout). Both are `#{}` when the
respective key is absent, which makes the calls equivalent to the /1 and
/5 forms. Called by the H1/H2/H3 adapters.
""".
-spec handshake_opts(handler_opts()) -> {map(), map()}.
handshake_opts(Opts) when is_map(Opts) ->
    ValidateOpts =
        case maps:get(subprotocols, Opts, undefined) of
            [_ | _] = Subs -> #{required_subprotocols => Subs};
            _ -> #{}
        end,
    AcceptOpts0 =
        case maps:get(idle_timeout, Opts, undefined) of
            undefined -> #{};
            Timeout -> #{idle_timeout => Timeout}
        end,
    AcceptOpts =
        case parser_opts(Opts) of
            Empty when map_size(Empty) =:= 0 -> AcceptOpts0;
            ParserOpts -> AcceptOpts0#{parser_opts => ParserOpts}
        end,
    {ValidateOpts, AcceptOpts};
handshake_opts(_Opts) ->
    {#{}, #{}}.

%% Frame limits forwarded to the ws parser.
-spec parser_opts(map()) -> map().
parser_opts(Opts) ->
    P0 =
        case maps:get(max_frame_size, Opts, undefined) of
            undefined -> #{};
            MaxFrame -> #{max_frame => MaxFrame}
        end,
    case maps:get(max_message_size, Opts, undefined) of
        undefined -> P0;
        MaxMessage -> P0#{max_message => MaxMessage}
    end.

-doc """
Negotiate permessage-deflate for an upgrade when `Opts` carries
`compress => true` and the client offered it.

`Info` is the validated-request info from `ws_h1_upgrade` /
`ws_h2_upgrade` / `ws_h3_upgrade` (its `extensions` key holds the
client's raw offers). Returns extra response headers (the
`sec-websocket-extensions` acceptance, or none) and the accept opts
with `deflate` merged in. Called by the H1/H2/H3 adapters.
""".
-spec deflate_opts(map(), handler_opts(), map()) ->
    {[{binary(), binary()}], map()}.
deflate_opts(Info, Opts, AcceptOpts) when is_map(Opts) ->
    case maps:get(compress, Opts, false) of
        true ->
            case ws_deflate:negotiate(maps:get(extensions, Info, []), #{}) of
                {ok, RespExt, Negotiated} ->
                    {
                        [{<<"sec-websocket-extensions">>, iolist_to_binary(RespExt)}],
                        AcceptOpts#{deflate => Negotiated}
                    };
                ignore ->
                    {[], AcceptOpts}
            end;
        false ->
            {[], AcceptOpts}
    end;
deflate_opts(_Info, _Opts, AcceptOpts) ->
    {[], AcceptOpts}.

-doc """
Start a WebSocket session over an extended-CONNECT stream (RFC 8441 /
RFC 9220) after releasing the stream from the connection translator.

`TransportMod` (`livery_ws_h2` or `livery_ws_h3`) emits the `200`
response only after registering the session as the stream handler. If
the session fails before `200` is sent, the error is unwrapped from
`{session, _}` so `upgrade_result/1` answers `500` instead of leaving
the stream unanswered.
""".
-spec accept_connect_session(
    module(),
    term(),
    livery_req:req(),
    {inet:ip_address(), inet:port_number()} | undefined,
    handler_module(),
    handler_opts(),
    map()
) -> {ok, pid()} | {error, term()}.
accept_connect_session(TransportMod, Handle, Req, Peer, HandlerMod, Opts, AcceptOpts0) ->
    ok = livery_translator:release(Req),
    AcceptOpts = with_early_body(Req, AcceptOpts0),
    WsReq = #{
        method => <<"CONNECT">>,
        path => livery_req:path(Req),
        query => livery_req:query(Req),
        headers => livery_req:headers(Req),
        peer => Peer
    },
    case accept_session(TransportMod, Handle, WsReq, HandlerMod, Opts, AcceptOpts) of
        {ok, Pid} ->
            {ok, Pid};
        {error, {session, Reason}} = Err ->
            case TransportMod:handshake_sent(Handle) of
                true -> Err;
                false -> {error, {ws_session_failed, Reason}}
            end
    end.

-spec with_early_body(livery_req:req(), map()) -> map().
with_early_body(#livery_req{disc_ref = Ref}, AcceptOpts) when is_reference(Ref) ->
    case drain_body_chunks(Ref, []) of
        <<>> -> AcceptOpts;
        Bin -> AcceptOpts#{initial_data => Bin}
    end;
with_early_body(_Req, AcceptOpts) ->
    AcceptOpts.

-spec drain_body_chunks(reference(), [binary()]) -> binary().
drain_body_chunks(Ref, Acc) ->
    receive
        {livery_body, Ref, {data, Chunk}} ->
            drain_body_chunks(Ref, [Chunk | Acc]);
        {livery_body, Ref, {data_eof, Chunk}} ->
            drain_body_chunks(Ref, [Chunk | Acc])
    after 0 ->
        iolist_to_binary(lists:reverse(Acc))
    end.

-spec format_reason(term()) -> iodata().
format_reason(B) when is_binary(B) -> B;
format_reason(A) when is_atom(A) -> atom_to_binary(A);
format_reason(Other) -> io_lib:format("~p", [Other]).
