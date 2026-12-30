-module(livery_conn_translator).
-moduledoc """
Per-connection multiplexed request translator for HTTP/2 and HTTP/3.

Runs as the single owner process of one multiplexed connection (`h2` or
`quic_h3`). Instead of spawning a separate translator process and
registering a per-stream handler for every request, one loop per
connection tracks all active streams in a map and:

- spawns one `livery_req_proc` worker per inbound request (answering
  `503` with `retry => false` when `livery_req_sup` refuses admission
  so overload shedding never blocks admitted streams);
- translates `{Tag, Conn, {data | trailers | stream_reset, StreamId, ...}}`
  events into `{livery_body, Ref, _}` messages (collapsing final chunks
  into `{data_eof, IoData}` and skipping body messages when `END_STREAM`
  arrived with headers);
- enforces `max_body` per stream before bytes reach the worker mailbox
  and batches receive flow-control credit per stream up to
  `credit_threshold`;
- notifies affected workers via `livery_disconnect` on stream resets,
  HTTP/3 `stop_sending` (leaving open request bodies readable), and
  connection closure (delivering `{reset, {connection_closed, Reason}}`
  to unblock unfinished body readers), and tells the peer to stop
  sending when a worker exits while its body is still arriving;
- when `forward_other` is set (custom HTTP/3 connection owners and
  WebTransport), forwards request notifications and non-HTTP events in
  order, drops trailing chunks from closed HTTP streams, releases taken-over
  streams immediately, and invokes `on_owner_down` if that owner exits.

You do not call it directly.
""".

-include("livery.hrl").

%% Upper bound on remembered non-released HTTP stream IDs whose trailing
%% body events should be dropped instead of forwarded to `forward_other'.
-define(MAX_DRAINING, 256).

-export([run/1, await_and_run/3, await_and_run/4]).

-export_type([opts/0]).

-type build_request_fun() :: fun(
    (term(), binary(), binary(), [{binary(), binary()}]) -> {
        livery_req:req(), livery_adapter:stream(), binary()
    }
).

-type opts() :: #{
    tag := atom(),
    conn := pid(),
    adapter := module(),
    stack := livery_middleware:stack(),
    handler := livery_middleware:handler(),
    max_body := non_neg_integer() | infinity,
    config := term(),
    credit_threshold := non_neg_integer(),
    build_request := build_request_fun(),
    %% Optional lightweight stream-handle builder used when admission refuses
    %% a request so overload shedding skips `build_request' (and per-request
    %% metadata calls such as `quic_connection:peername/1').
    build_stream => fun((term()) -> livery_adapter:stream()),
    credit => none | fun((term(), non_neg_integer()) -> term()),
    on_abandoned := none | fun((term()) -> term()),
    on_goaway => none | fun(() -> term()),
    %% Optional process to receive connection events and request
    %% notifications not owned by an active HTTP request stream (for example
    %% `webtransport_h3_router' or a caller-supplied H3 connection owner).
    forward_other => pid() | undefined,
    %% Whether forwarded `{request, ...}' notifications carry the trailing
    %% `EndStream' flag (6-tuple) instead of `quic_h3''s default 5-tuple.
    forward_request_end_stream => boolean(),
    %% Optional callback invoked if `forward_other' exits, so the adapter
    %% can close the underlying connection.
    on_owner_down => none | fun(() -> term()),
    %% Optional first wire event already received before `run/1' started
    %% (used by `await_and_run/3,4' so arrival order is preserved).
    initial_event => {some, term()}
}.

-record(s, {
    stream_id :: term(),
    worker :: pid(),
    wmref :: reference(),
    ref :: reference(),
    body :: {accepting, non_neg_integer()} | finished | dropping | dropped,
    credit_pending = 0 :: non_neg_integer(),
    callbacks = [] :: [fun(() -> term())],
    fired = false :: boolean()
}).

-record(c, {
    tag :: atom(),
    conn :: pid(),
    cmref :: reference(),
    adapter :: module(),
    stack :: livery_middleware:stack(),
    handler :: livery_middleware:handler(),
    max :: non_neg_integer() | infinity,
    config :: term(),
    credit_threshold :: non_neg_integer(),
    build_request :: build_request_fun(),
    build_stream :: undefined | fun((term()) -> livery_adapter:stream()),
    credit :: none | fun((term(), non_neg_integer()) -> term()),
    on_abandoned :: none | fun((term()) -> term()),
    on_goaway :: none | fun(() -> term()),
    forward_other :: pid() | undefined,
    forward_mref :: reference() | undefined,
    forward_req_end = false :: boolean(),
    on_owner_down :: none | fun(() -> term()),
    closed = false :: boolean(),
    streams = #{} :: #{term() => #s{}},
    workers = #{} :: #{reference() => term()},
    refs = #{} :: #{reference() => term()},
    draining = #{} :: #{term() => true},
    draining_order = queue:new() :: queue:queue(term()),
    draining_qlen = 0 :: non_neg_integer()
}).

-type stream_state() :: #s{}.
-type state() :: #c{}.

-doc """
Run the per-connection translator loop until the connection closes and
all in-flight request workers have exited.
""".
-spec run(opts()) -> ok.
run(Opts) ->
    C = init_state(Opts),
    loop(maybe_initial_event(Opts, C)).

-spec init_state(opts()) -> state().
init_state(#{tag := Tag, conn := Conn} = Opts) ->
    ForwardOther = maps:get(forward_other, Opts, undefined),
    #c{
        tag = Tag,
        conn = Conn,
        cmref = erlang:monitor(process, Conn),
        adapter = maps:get(adapter, Opts),
        stack = maps:get(stack, Opts),
        handler = maps:get(handler, Opts),
        max = maps:get(max_body, Opts),
        config = maps:get(config, Opts),
        credit_threshold = maps:get(credit_threshold, Opts),
        build_request = maps:get(build_request, Opts),
        build_stream = maps:get(build_stream, Opts, undefined),
        credit = maps:get(credit, Opts, none),
        on_abandoned = maps:get(on_abandoned, Opts),
        on_goaway = maps:get(on_goaway, Opts, none),
        forward_other = ForwardOther,
        forward_mref = maybe_monitor(ForwardOther),
        forward_req_end = maps:get(forward_request_end_stream, Opts, false),
        on_owner_down = maps:get(on_owner_down, Opts, none)
    }.

-spec maybe_initial_event(opts(), state()) -> state().
maybe_initial_event(#{initial_event := {some, Event}}, C) ->
    handle_wire(Event, C);
maybe_initial_event(_Opts, C) ->
    C.

-doc """
Wait for the first `{Tag, Conn, Event}` from a connection whose pid is
created after this owner process starts (as in `quic_h3`'s
`connection_handler`), then run the translator with that first event
processed in arrival order. Exits cleanly if `GuardPid` dies before any
event arrives.
""".
-spec await_and_run(atom(), pid(), fun((pid()) -> opts())) -> ok.
await_and_run(Tag, GuardPid, BuildOpts) ->
    await_and_run(Tag, GuardPid, undefined, BuildOpts).

-doc """
Like `await_and_run/3`, also watching an optional custom connection owner
pid so the translator exits (letting the wire library close the
connection) if that owner dies before the first event arrives.
""".
-spec await_and_run(atom(), pid(), pid() | undefined, fun((pid()) -> opts())) -> ok.
await_and_run(Tag, GuardPid, OwnerPid, BuildOpts) when is_atom(Tag), is_pid(GuardPid) ->
    GRef = erlang:monitor(process, GuardPid),
    ORef = maybe_monitor(OwnerPid),
    receive
        {Tag, Conn, FirstEvent} when is_pid(Conn) ->
            erlang:demonitor(GRef, [flush]),
            maybe_demonitor(ORef),
            Opts = BuildOpts(Conn),
            run(Opts#{initial_event => {some, FirstEvent}});
        {'DOWN', GRef, process, GuardPid, _Reason} ->
            maybe_demonitor(ORef),
            ok;
        {'DOWN', ORef, process, OwnerPid, _Reason} when is_reference(ORef) ->
            erlang:demonitor(GRef, [flush]),
            ok
    end.

%%====================================================================
%% Main loop
%%====================================================================

-spec loop(state()) -> ok.
loop(#c{closed = true, streams = Streams, cmref = CMRef, forward_mref = FMRef}) when
    map_size(Streams) =:= 0
->
    erlang:demonitor(CMRef, [flush]),
    maybe_demonitor(FMRef),
    ok;
loop(#c{tag = Tag, conn = Conn, cmref = CMRef, forward_mref = FMRef} = C) ->
    receive
        {Tag, Conn, Event} ->
            loop(handle_wire(Event, C));
        {livery_body_demand, Ref, Bytes} ->
            loop(on_demand(Ref, Bytes, C));
        {livery_on_disconnect, Ref, Fun} ->
            loop(on_register_disconnect(Ref, Fun, C));
        {livery_local_reset, Ref} ->
            loop(on_local_reset(Ref, C));
        {livery_released, Ref} ->
            loop(on_released(Ref, C));
        {'DOWN', WMRef, process, _Worker, _Reason} when is_map_key(WMRef, C#c.workers) ->
            loop(on_worker_down(WMRef, C));
        {'DOWN', FMRef, process, _Owner, _Reason} when is_reference(FMRef) ->
            loop(owner_down(C));
        {'DOWN', CMRef, process, Conn, Reason} ->
            loop(conn_closed(Reason, C));
        {'EXIT', From, Reason} ->
            loop(handle_exit(From, Reason, C))
    end.

-spec handle_exit(pid(), term(), state()) -> state().
handle_exit(Conn, Reason, #c{conn = Conn} = C) ->
    conn_closed(Reason, C);
handle_exit(_From, normal, C) ->
    C;
handle_exit(_From, Reason, C) ->
    _ = conn_closed(Reason, C),
    exit(Reason).

-spec handle_wire(term(), state()) -> state().
handle_wire({request, StreamId, Method, Path, Headers, EndStream}, C) ->
    forward_request(StreamId, Method, Path, Headers, EndStream, C),
    start_stream(StreamId, Method, Path, Headers, EndStream, C);
handle_wire({request, StreamId, Method, Path, Headers}, C) ->
    forward_request(StreamId, Method, Path, Headers, false, C),
    start_stream(StreamId, Method, Path, Headers, false, C);
handle_wire({data, StreamId, Chunk, Fin}, C) ->
    on_data(StreamId, Chunk, Fin, C);
handle_wire({trailers, StreamId, Trailers}, C) ->
    on_trailers(StreamId, Trailers, C);
handle_wire({stream_reset, StreamId, Reason}, C) ->
    on_reset(StreamId, Reason, C);
handle_wire({stop_sending, StreamId, ErrorCode}, C) ->
    on_stop_sending(StreamId, ErrorCode, C);
handle_wire({goaway, _LastStreamId, _ErrorCode} = Event, C) ->
    call_zero(C#c.on_goaway),
    forward(Event, C),
    C;
handle_wire({goaway, _Id} = Event, C) ->
    call_zero(C#c.on_goaway),
    forward(Event, C),
    C;
handle_wire({closed, Reason} = Event, C) ->
    forward(Event, C),
    conn_closed(Reason, C);
handle_wire(Other, C) ->
    forward(Other, C),
    C.

%%====================================================================
%% Stream admission and teardown
%%====================================================================

start_stream(StreamId, Method, Path, Headers, EndStream, #c{build_stream = BuildStream} = C) when
    is_function(BuildStream, 1)
->
    case livery_req_sup:try_admit() of
        {ok, Permit} ->
            {Args, Ref, BodyState} = prepare_request(StreamId, Method, Path, Headers, EndStream, C),
            Worker = livery_req_sup:spawn_admitted(Permit, Args),
            register_worker(StreamId, Worker, Ref, BodyState, C);
        {error, _} ->
            shed_stream(StreamId, BuildStream(StreamId), EndStream, C)
    end;
start_stream(StreamId, Method, Path, Headers, EndStream, C) ->
    {#{stream := Stream} = Args, Ref, BodyState} =
        prepare_request(StreamId, Method, Path, Headers, EndStream, C),
    case livery_req_sup:start_request(Args) of
        {ok, Worker} -> register_worker(StreamId, Worker, Ref, BodyState, C);
        {error, _} -> shed_stream(StreamId, Stream, EndStream, C)
    end.

prepare_request(StreamId, Method, Path, Headers, EndStream, #c{build_request = BuildRequest} = C) ->
    {Req0, Stream, RawQuery} = BuildRequest(StreamId, Method, Path, Headers),
    Ref = make_ref(),
    {Reader, BodyState} = initial_body(EndStream, Ref),
    Req = Req0#livery_req{
        body = {stream, Reader},
        raw_query = RawQuery,
        notifier_pid = self(),
        disc_ref = Ref,
        started_at = erlang:monotonic_time(),
        config = C#c.config
    },
    Args = #{
        adapter => C#c.adapter,
        stream => Stream,
        req => Req,
        stack => C#c.stack,
        handler => C#c.handler
    },
    {Args, Ref, BodyState}.

shed_stream(StreamId, Stream, EndStream, C) ->
    overloaded(C#c.adapter, Stream),
    case EndStream of
        true -> C;
        false -> abandon_stream(StreamId, C)
    end.

-spec register_worker(
    term(), pid(), reference(), {accepting, non_neg_integer()} | finished, state()
) -> state().
register_worker(
    StreamId, Worker, Ref, BodyState, #c{streams = Streams, workers = Workers, refs = Refs} = C
) ->
    WMRef = erlang:monitor(process, Worker),
    S = #s{
        stream_id = StreamId,
        worker = Worker,
        wmref = WMRef,
        ref = Ref,
        body = BodyState
    },
    C#c{
        streams = Streams#{StreamId => S},
        workers = Workers#{WMRef => StreamId},
        refs = Refs#{Ref => StreamId}
    }.

-spec initial_body(boolean(), reference()) ->
    {livery_body:reader(), {accepting, non_neg_integer()} | finished}.
initial_body(true, Ref) ->
    {livery_body:new_ended(Ref), finished};
initial_body(false, Ref) ->
    {livery_body:new(Ref, self()), {accepting, 0}}.

-spec on_worker_down(reference(), state()) -> state().
on_worker_down(WMRef, #c{streams = Streams, workers = Workers, refs = Refs} = C) ->
    {StreamId, Workers1} = maps:take(WMRef, Workers),
    case maps:take(StreamId, Streams) of
        {#s{ref = Ref, body = Body}, Streams1} ->
            C1 = C#c{
                streams = Streams1,
                workers = Workers1,
                refs = maps:remove(Ref, Refs)
            },
            abandoned(StreamId, Body, C1);
        error ->
            C#c{workers = Workers1}
    end.

%%====================================================================
%% Stream events
%%====================================================================

-spec on_data(term(), binary(), boolean(), state()) -> state().
on_data(StreamId, Chunk, Fin, #c{streams = Streams, max = Max} = C) ->
    case maps:find(StreamId, Streams) of
        {ok, S} ->
            S1 = handle_data(Chunk, Fin, Max, S),
            C#c{streams = Streams#{StreamId := S1}};
        error ->
            forward_or_drop(StreamId, {data, StreamId, Chunk, Fin}, Fin, C)
    end.

-spec handle_data(binary(), boolean(), non_neg_integer() | infinity, stream_state()) ->
    stream_state().
handle_data(_Chunk, Fin, _Max, #s{body = dropping} = S) ->
    S#s{body = dropped_after(Fin)};
handle_data(_Chunk, _Fin, _Max, #s{body = Done} = S) when
    Done =:= dropped; Done =:= finished
->
    S;
handle_data(<<>>, true, _Max, S) ->
    send(S, eof),
    S#s{body = finished};
handle_data(Chunk, Fin, Max, #s{body = {accepting, Bytes}} = S) ->
    case livery_body:account(Bytes, Chunk, Max) of
        {ok, _Bytes1} when Fin ->
            send(S, {data_eof, Chunk}),
            S#s{body = finished};
        {ok, Bytes1} ->
            send(S, {data, Chunk}),
            S#s{body = {accepting, Bytes1}};
        over ->
            send(S, {error, body_too_large}),
            S#s{body = dropped_after(Fin)}
    end.

-spec on_trailers(term(), [{binary(), binary()}], state()) -> state().
on_trailers(StreamId, Trailers, #c{streams = Streams} = C) ->
    case maps:find(StreamId, Streams) of
        {ok, S} ->
            send(S, {trailers, Trailers}),
            C#c{streams = Streams#{StreamId := S#s{body = finished}}};
        error ->
            forward_or_drop(StreamId, {trailers, StreamId, Trailers}, true, C)
    end.

-spec on_reset(term(), term(), state()) -> state().
on_reset(StreamId, Reason, #c{streams = Streams} = C) ->
    case maps:find(StreamId, Streams) of
        {ok, S} ->
            send(S, {reset, Reason}),
            S1 = fire_stream(S#s{body = finished}, Reason),
            C#c{streams = Streams#{StreamId := S1}};
        error ->
            forward_or_drop(StreamId, {stream_reset, StreamId, Reason}, true, C)
    end.

%% RFC 9114 Section 4.1.1: a client's STOP_SENDING cancels only the response
%% direction. Fire disconnect notifications for the worker, but leave the
%% incoming request body open so any remaining chunks still arrive normally.
-spec on_stop_sending(term(), term(), state()) -> state().
on_stop_sending(StreamId, ErrorCode, #c{streams = Streams} = C) ->
    case maps:find(StreamId, Streams) of
        {ok, S} ->
            S1 = fire_stream(S, {stop_sending, ErrorCode}),
            C#c{streams = Streams#{StreamId := S1}};
        error ->
            forward_or_drop(StreamId, {stop_sending, StreamId, ErrorCode}, false, C)
    end.

%%====================================================================
%% Worker signals
%%====================================================================

-spec on_demand(reference(), non_neg_integer(), state()) -> state().
on_demand(Ref, Bytes, #c{credit = Credit, credit_threshold = Threshold} = C) when
    is_function(Credit, 2)
->
    update_by_ref(
        Ref,
        fun
            (#s{body = {accepting, _}, stream_id = StreamId, credit_pending = Pending} = S) ->
                Total = Pending + Bytes,
                case Total >= Threshold of
                    true ->
                        _ = Credit(StreamId, Total),
                        S#s{credit_pending = 0};
                    false ->
                        S#s{credit_pending = Total}
                end;
            (S) ->
                S
        end,
        C
    );
on_demand(_Ref, _Bytes, C) ->
    C.

-spec on_register_disconnect(reference(), fun(() -> term()), state()) -> state().
on_register_disconnect(Ref, Fun, C) ->
    update_by_ref(
        Ref,
        fun(#s{fired = Fired, callbacks = Cbs} = S) ->
            S#s{callbacks = livery_disconnect:register(Fired, Fun, Cbs)}
        end,
        C
    ).

-spec on_local_reset(reference(), state()) -> state().
on_local_reset(Ref, C) ->
    update_by_ref(Ref, fun(S) -> S#s{fired = true} end, C).

%% Stream handed off (WebSocket / WebTransport): stop owning it immediately
%% so any subsequent wire events on this stream reach `forward_other'
%% instead of being swallowed before the exiting worker's DOWN arrives.
-spec on_released(reference(), state()) -> state().
on_released(Ref, #c{refs = Refs, streams = Streams, workers = Workers} = C) ->
    case maps:take(Ref, Refs) of
        {StreamId, Refs1} ->
            case maps:take(StreamId, Streams) of
                {#s{wmref = WMRef}, Streams1} ->
                    erlang:demonitor(WMRef, [flush]),
                    C#c{
                        streams = Streams1,
                        workers = maps:remove(WMRef, Workers),
                        refs = Refs1
                    };
                error ->
                    C#c{refs = Refs1}
            end;
        error ->
            C
    end.

-spec update_by_ref(reference(), fun((stream_state()) -> stream_state()), state()) -> state().
update_by_ref(Ref, Fun, #c{refs = Refs, streams = Streams} = C) ->
    case maps:find(Ref, Refs) of
        {ok, StreamId} ->
            case maps:find(StreamId, Streams) of
                {ok, S} -> C#c{streams = Streams#{StreamId := Fun(S)}};
                error -> C
            end;
        error ->
            C
    end.

%%====================================================================
%% Connection teardown
%%====================================================================

owner_down(#c{on_owner_down = OnOwnerDown} = C) ->
    call_zero(OnOwnerDown),
    conn_closed(owner_down, C#c{forward_other = undefined, forward_mref = undefined}).

conn_closed(_Reason, #c{closed = true} = C) ->
    C;
conn_closed(Reason, #c{streams = Streams} = C) ->
    Notice = {connection_closed, Reason},
    Streams1 = maps:map(fun(_Id, S) -> close_stream(S, Notice) end, Streams),
    C#c{closed = true, streams = Streams1}.

close_stream(#s{body = {accepting, _}} = S, Notice) ->
    send(S, {reset, Notice}),
    fire_stream(S#s{body = finished}, Notice);
close_stream(S, Notice) ->
    fire_stream(S, Notice).

%%====================================================================
%% Helpers
%%====================================================================

maybe_monitor(Pid) when is_pid(Pid) -> erlang:monitor(process, Pid);
maybe_monitor(_) -> undefined.

maybe_demonitor(Ref) when is_reference(Ref) ->
    erlang:demonitor(Ref, [flush]),
    ok;
maybe_demonitor(_) ->
    ok.

dropped_after(true) -> dropped;
dropped_after(false) -> dropping.

send(#s{worker = Worker, ref = Ref}, Msg) ->
    Worker ! {livery_body, Ref, Msg},
    true.

fire_stream(#s{fired = Fired, worker = Worker, ref = Ref, callbacks = Cbs} = S, Reason) ->
    S#s{fired = livery_disconnect:fire_once(Fired, Worker, Ref, Reason, Cbs)}.

abandoned(StreamId, Body, C) when Body =:= dropping; is_tuple(Body) ->
    abandon_stream(StreamId, C);
abandoned(_StreamId, _Body, C) ->
    C.

abandon_stream(StreamId, C) ->
    stop_client(StreamId, C#c.on_abandoned),
    track_draining(StreamId, C).

%% Remember a non-released HTTP stream whose body has not finished yet so
%% trailing wire chunks are dropped rather than forwarded to `forward_other'.
%% Bounded to `?MAX_DRAINING' entries so memory never grows without limit.
track_draining(_StreamId, #c{forward_other = undefined} = C) ->
    C;
track_draining(StreamId, #c{draining = Draining} = C) when is_map_key(StreamId, Draining) ->
    C;
track_draining(
    StreamId, #c{draining = Draining, draining_order = Order0, draining_qlen = QLen0} = C
) ->
    {Order1, QLen1} = compact_draining(Draining, Order0, QLen0),
    {Draining1, Order2, QLen2} = evict_draining(Draining, Order1, QLen1),
    C#c{
        draining = Draining1#{StreamId => true},
        draining_order = queue:in(StreamId, Order2),
        draining_qlen = QLen2 + 1
    }.

%% Drop stale finished stream IDs from `draining_order' once it reaches
%% `2 * ?MAX_DRAINING', bounding queue memory even when one stream stays
%% open indefinitely while others finish.
compact_draining(Draining, Order, QLen) when QLen >= 2 * ?MAX_DRAINING ->
    Live = [Id || Id <- queue:to_list(Order), is_map_key(Id, Draining)],
    {queue:from_list(Live), length(Live)};
compact_draining(_Draining, Order, QLen) ->
    {Order, QLen}.

evict_draining(Draining, Order, QLen) when map_size(Draining) < ?MAX_DRAINING ->
    {Draining, Order, QLen};
evict_draining(Draining, Order, QLen) ->
    case queue:out(Order) of
        {{value, OldId}, Order1} ->
            evict_draining(maps:remove(OldId, Draining), Order1, max(0, QLen - 1));
        {empty, Order1} ->
            {Draining, Order1, 0}
    end.

forward_or_drop(StreamId, _Event, true, #c{draining = Draining} = C) when
    is_map_key(StreamId, Draining)
->
    case maps:remove(StreamId, Draining) of
        Empty when map_size(Empty) =:= 0 ->
            C#c{draining = Empty, draining_order = queue:new(), draining_qlen = 0};
        Draining1 ->
            C#c{draining = Draining1}
    end;
forward_or_drop(StreamId, _Event, false, #c{draining = Draining} = C) when
    is_map_key(StreamId, Draining)
->
    C;
forward_or_drop(_StreamId, Event, _Done, C) ->
    forward(Event, C),
    C.

stop_client(StreamId, OnAbandoned) when is_function(OnAbandoned, 1) ->
    _ = OnAbandoned(StreamId),
    ok;
stop_client(_StreamId, _OnAbandoned) ->
    ok.

call_zero(Fun) when is_function(Fun, 0) ->
    _ = Fun(),
    ok;
call_zero(_) ->
    ok.

forward_request(_StreamId, _Method, _Path, _Headers, _EndStream, #c{forward_other = undefined}) ->
    ok;
forward_request(StreamId, Method, Path, Headers, EndStream, #c{forward_req_end = true} = C) ->
    forward({request, StreamId, Method, Path, Headers, EndStream}, C);
forward_request(StreamId, Method, Path, Headers, _EndStream, C) ->
    forward({request, StreamId, Method, Path, Headers}, C).

forward(_Event, #c{forward_other = undefined}) ->
    ok;
forward(Event, #c{forward_other = Pid, tag = Tag, conn = Conn}) ->
    Pid ! {Tag, Conn, Event},
    ok.

overloaded(Adapter, Stream) ->
    _ = Adapter:send_headers(
        Stream,
        503,
        [{<<"content-type">>, <<"text/plain; charset=utf-8">>}],
        #{end_stream => true, retry => false}
    ),
    ok.
