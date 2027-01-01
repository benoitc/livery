-module(livery_ws_h2).
-moduledoc """
`ws_transport` implementation over an HTTP/2 stream.

After an extended-CONNECT WebSocket handshake (RFC 8441), the WS
session exchanges frames as HTTP/2 DATA on the same stream. This
module maps the `ws_transport` callbacks onto the `h2` library:

- `send/2`   -> `h2:send_data/5` (no end_stream; frames keep flowing).
  It waits for the peer's flow window, up to 30 seconds, as
  `livery_ws_h3` waits for quic's send queue, so a message larger than
  h2's send buffer still goes out.
- `controlling_process/2` -> registers the session via
  `h2:set_stream_handler/4` (switching the stream back to automatic flow
  control) and then emits the `200` handshake response so frames the
  peer sends right after seeing `200` can never race ahead of
  registration and be dropped.
- `classify/2` turns `{h2, Conn, {data, ...}}` into `{ws_data, ...}`
  and stream resets into `{ws_closed, ...}`.

The handle is `{Conn, StreamId}` or a deferred-handshake handle built
by `new_handle/3`.
""".
-behaviour(ws_transport).

-export([
    new_handle/3,
    handshake_sent/1,
    send/2,
    activate/1,
    close/1,
    controlling_process/2,
    classify/2,
    peername/1
]).

-type handshake() :: {atomics:atomics_ref(), [{binary(), binary()}]}.
-type handle() ::
    {h2:connection(), h2:stream_id()}
    | {h2:connection(), h2:stream_id(), handshake()}.

%% How long a send may wait for the peer's flow window, as in livery_ws_h3.
-define(SEND_TIMEOUT, 30000).

-doc """
Build a transport handle whose `200` extended-CONNECT response is sent
only after the `ws_session` process owns the HTTP/2 stream.
""".
-spec new_handle(h2:connection(), h2:stream_id(), [{binary(), binary()}]) -> handle().
new_handle(Conn, StreamId, RespHeaders) ->
    {Conn, StreamId, {atomics:new(1, []), RespHeaders}}.

-doc """
Return `true` once the deferred `200` response (or failure on that
stream) has been attempted.
""".
-spec handshake_sent(handle()) -> boolean().
handshake_sent({_Conn, _StreamId, {Flag, _Headers}}) ->
    atomics:get(Flag, 1) =:= 1;
handshake_sent({_Conn, _StreamId}) ->
    true.

-spec send(handle(), iodata()) -> ok | {error, term()}.
send({Conn, StreamId, {Flag, Headers}}, IoData) ->
    case atomics:get(Flag, 1) of
        1 ->
            send_frame(Conn, StreamId, IoData);
        0 ->
            %% Handler returned `{reply, Frames, State}' from `init/2':
            %% `self()' is the session process, so claim the stream first
            %% and send `200' before writing the initial WebSocket frame.
            case ensure_open(Conn, StreamId, Flag, Headers, self()) of
                ok -> send_frame(Conn, StreamId, IoData);
                {error, _} = Err -> Err
            end
    end;
send({Conn, StreamId}, IoData) ->
    send_frame(Conn, StreamId, IoData).

-spec activate(handle()) -> ok.
activate(_Handle) ->
    %% h2 delivers DATA to whichever pid is the registered stream
    %% handler; there is no per-batch pull to arm.
    ok.

-spec close(handle()) -> ok.
close({Conn, StreamId, {Flag, Headers}}) ->
    _ =
        case atomics:compare_exchange(Flag, 1, 0, 1) of
            ok ->
                %% Handler refused the session from `init/2' before `200'
                %% went out: emit `200' then end the stream so the peer
                %% sees a clean close instead of a hanging CONNECT stream.
                case send_200(Conn, StreamId, Headers) of
                    ok -> end_stream(Conn, StreamId);
                    {error, _} -> ok
                end;
            1 ->
                end_stream(Conn, StreamId)
        end,
    ok;
close({Conn, StreamId}) ->
    end_stream(Conn, StreamId).

-spec controlling_process(handle(), pid()) -> ok | {error, term()}.
controlling_process({Conn, StreamId, {Flag, Headers}}, Pid) ->
    ensure_open(Conn, StreamId, Flag, Headers, Pid);
controlling_process({Conn, StreamId}, Pid) ->
    register_handler(Conn, StreamId, Pid, #{}).

-spec classify(term(), handle()) ->
    {ws_data, handle(), binary()}
    | {ws_closed, handle()}
    | {ws_error, handle(), term()}
    | ignore.
classify({h2, Conn, Event}, Handle) ->
    case stream_of(Handle) of
        {Conn, StreamId} -> classify_event(Event, StreamId, Handle);
        _ -> ignore
    end;
classify(_Msg, _Handle) ->
    ignore.

-spec peername(handle()) -> {error, not_supported}.
peername(_Handle) ->
    {error, not_supported}.

%%====================================================================
%% Internals
%%====================================================================

-spec ensure_open(
    h2:connection(),
    h2:stream_id(),
    atomics:atomics_ref(),
    [{binary(), binary()}],
    pid()
) -> ok | {error, term()}.
ensure_open(Conn, StreamId, Flag, Headers, Pid) ->
    case atomics:compare_exchange(Flag, 1, 0, 1) of
        ok ->
            case register_handler(Conn, StreamId, Pid, #{flow_control => auto}) of
                ok -> send_200(Conn, StreamId, Headers);
                {error, _} = Err -> Err
            end;
        1 ->
            ok
    end.

-spec register_handler(h2:connection(), h2:stream_id(), pid(), map()) ->
    ok | {error, term()}.
register_handler(Conn, StreamId, Pid, ExtraOpts) ->
    Opts = ExtraOpts#{drain_buffer => false},
    case closed_guard(fun() -> h2:set_stream_handler(Conn, StreamId, Pid, Opts) end) of
        ok -> ok;
        {ok, _} -> ok;
        {error, _} = E -> E
    end.

-spec send_200(h2:connection(), h2:stream_id(), [{binary(), binary()}]) ->
    ok | {error, term()}.
send_200(Conn, StreamId, Headers) ->
    case closed_guard(fun() -> h2:send_response(Conn, StreamId, 200, Headers) end) of
        ok -> ok;
        Err -> {error, {send_response_failed, Err}}
    end.

-spec send_frame(h2:connection(), h2:stream_id(), iodata()) -> ok | {error, term()}.
send_frame(Conn, StreamId, IoData) ->
    Bin = iolist_to_binary(IoData),
    case h2:send_data(Conn, StreamId, Bin, false, #{block => ?SEND_TIMEOUT}) of
        {error, timeout} -> {error, send_timeout};
        Other -> Other
    end.

-spec end_stream(h2:connection(), h2:stream_id()) -> ok.
end_stream(Conn, StreamId) ->
    _ =
        try
            h2:send_data(Conn, StreamId, <<>>, true)
        catch
            _:_ -> ok
        end,
    ok.

-spec stream_of(handle()) -> {h2:connection(), h2:stream_id()}.
stream_of({Conn, StreamId, _}) -> {Conn, StreamId};
stream_of({Conn, StreamId}) -> {Conn, StreamId}.

-spec classify_event(term(), h2:stream_id(), handle()) ->
    {ws_data, handle(), binary()}
    | {ws_closed, handle()}
    | {ws_error, handle(), term()}
    | ignore.
classify_event({data, StreamId, Bin, _Fin}, StreamId, H) ->
    {ws_data, H, Bin};
classify_event({stream_reset, StreamId, Reason}, StreamId, H) ->
    {ws_error, H, Reason};
classify_event({trailers, StreamId, _}, StreamId, H) ->
    {ws_closed, H};
classify_event({closed, _}, _StreamId, H) ->
    {ws_closed, H};
classify_event(_Other, _StreamId, _H) ->
    ignore.

-spec closed_guard(fun(() -> R)) -> R | {error, closed}.
closed_guard(Fun) ->
    try
        Fun()
    catch
        exit:{noproc, _} -> {error, closed};
        exit:{normal, _} -> {error, closed};
        exit:{{shutdown, _}, _} -> {error, closed}
    end.
