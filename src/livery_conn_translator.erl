-module(livery_conn_translator).
-moduledoc """
Per-connection multiplexed request translator for HTTP/2 and HTTP/3.

Runs as the single owner process of one multiplexed connection (`h2` or
`quic_h3`). Instead of spawning a separate translator process and
registering a per-stream handler for every request, one loop per
connection tracks all active streams in a map and:

- spawns one `livery_req_proc` worker per inbound request (answering
  `503` when `livery_req_sup` refuses admission);
- translates `{Tag, Conn, {data | trailers | stream_reset, StreamId, ...}}`
  events into `{livery_body, Ref, _}` messages for each stream's worker;
- enforces `max_body` per stream before bytes reach the worker mailbox;
- batches receive flow-control credit per stream up to `credit_threshold`;
- notifies affected workers via `livery_disconnect` on per-stream resets
  or when the connection closes, and tells the peer to stop sending when
  a worker exits while its request body is still arriving.

You do not call it directly.
""".

-include("livery.hrl").

-export([run/1, await_and_run/3]).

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
    credit => none | fun((term(), non_neg_integer()) -> term()),
    on_abandoned := none | fun((term()) -> term()),
    on_goaway => none | fun(() -> term()),
    %% Optional process to receive connection events not owned by an active
    %% HTTP request stream (for example `webtransport_h3_router' receiving
    %% datagrams and WebTransport extension streams).
    forward_other => pid() | undefined,
    %% Optional first wire event already received before `run/1' started
    %% (used by `await_and_run/3' so arrival order is preserved).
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
    credit :: none | fun((term(), non_neg_integer()) -> term()),
    on_abandoned :: none | fun((term()) -> term()),
    on_goaway :: none | fun(() -> term()),
    forward_other :: pid() | undefined,
    closed = false :: boolean(),
    streams = #{} :: #{term() => #s{}},
    workers = #{} :: #{reference() => term()},
    refs = #{} :: #{reference() => term()}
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
init_state(
    #{
        tag := Tag,
        conn := Conn,
        adapter := Adapter,
        stack := Stack,
        handler := Handler,
        max_body := Max,
        config := Config,
        credit_threshold := Threshold,
        build_request := BuildRequest,
        on_abandoned := OnAbandoned
    } = Opts
) ->
    #c{
        tag = Tag,
        conn = Conn,
        cmref = erlang:monitor(process, Conn),
        adapter = Adapter,
        stack = Stack,
        handler = Handler,
        max = Max,
        config = Config,
        credit_threshold = Threshold,
        build_request = BuildRequest,
        credit = maps:get(credit, Opts, none),
        on_abandoned = OnAbandoned,
        on_goaway = maps:get(on_goaway, Opts, none),
        forward_other = maps:get(forward_other, Opts, undefined)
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
await_and_run(Tag, GuardPid, BuildOpts) when is_atom(Tag), is_pid(GuardPid) ->
    GRef = erlang:monitor(process, GuardPid),
    receive
        {Tag, Conn, FirstEvent} when is_pid(Conn) ->
            erlang:demonitor(GRef, [flush]),
            Opts = BuildOpts(Conn),
            run(Opts#{initial_event => {some, FirstEvent}});
        {'DOWN', GRef, process, GuardPid, _Reason} ->
            ok
    end.

%%====================================================================
%% Main loop
%%====================================================================

-spec loop(state()) -> ok.
loop(#c{closed = true, streams = Streams, cmref = CMRef}) when map_size(Streams) =:= 0 ->
    erlang:demonitor(CMRef, [flush]),
    ok;
loop(#c{tag = Tag, conn = Conn, cmref = CMRef} = C) ->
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
        {'DOWN', CMRef, process, Conn, Reason} ->
            loop(conn_closed(Reason, C));
        {'EXIT', Conn, Reason} ->
            loop(conn_closed(Reason, C));
        {'EXIT', _From, normal} ->
            loop(C);
        {'EXIT', _From, Reason} ->
            _ = conn_closed(Reason, C),
            exit(Reason)
    end.

-spec handle_wire(term(), state()) -> state().
handle_wire({request, StreamId, Method, Path, Headers, EndStream}, C) ->
    start_stream(StreamId, Method, Path, Headers, EndStream, C);
handle_wire({request, StreamId, Method, Path, Headers}, C) ->
    start_stream(StreamId, Method, Path, Headers, false, C);
handle_wire({data, StreamId, Chunk, Fin}, C) ->
    on_data(StreamId, Chunk, Fin, C);
handle_wire({trailers, StreamId, Trailers}, C) ->
    on_trailers(StreamId, Trailers, C);
handle_wire({stream_reset, StreamId, Reason}, C) ->
    on_reset(StreamId, Reason, C);
handle_wire({goaway, _LastStreamId, _ErrorCode} = Event, C) ->
    call_goaway(C#c.on_goaway),
    forward(Event, C),
    C;
handle_wire({goaway, _Id} = Event, C) ->
    call_goaway(C#c.on_goaway),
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

-spec start_stream(term(), binary(), binary(), [{binary(), binary()}], boolean(), state()) ->
    state().
start_stream(StreamId, Method, Path, Headers, EndStream, #c{build_request = BuildRequest} = C) ->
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
    admit_stream(StreamId, Stream, Ref, BodyState, EndStream, Req, C).

-spec admit_stream(
    term(),
    livery_adapter:stream(),
    reference(),
    {accepting, non_neg_integer()} | finished,
    boolean(),
    livery_req:req(),
    state()
) -> state().
admit_stream(
    StreamId,
    Stream,
    Ref,
    BodyState,
    EndStream,
    Req,
    #c{adapter = Adapter, stack = Stack, handler = Handler} = C
) ->
    Args = #{
        adapter => Adapter,
        stream => Stream,
        req => Req,
        stack => Stack,
        handler => Handler
    },
    case livery_req_sup:start_request(Args) of
        {ok, Worker} ->
            register_worker(StreamId, Worker, Ref, BodyState, C);
        {error, _} ->
            overloaded(Adapter, Stream),
            not EndStream andalso stop_client(StreamId, C#c.on_abandoned),
            C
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
            abandoned(StreamId, Body, C#c.on_abandoned),
            C#c{
                streams = Streams1,
                workers = Workers1,
                refs = maps:remove(Ref, Refs)
            };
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
            forward({data, StreamId, Chunk, Fin}, C),
            C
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
            forward({trailers, StreamId, Trailers}, C),
            C
    end.

-spec on_reset(term(), term(), state()) -> state().
on_reset(StreamId, Reason, #c{streams = Streams} = C) ->
    case maps:find(StreamId, Streams) of
        {ok, S} ->
            send(S, {reset, Reason}),
            S1 = fire_stream(S#s{body = finished}, Reason),
            C#c{streams = Streams#{StreamId := S1}};
        error ->
            forward({stream_reset, StreamId, Reason}, C),
            C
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

-spec on_released(reference(), state()) -> state().
on_released(Ref, C) ->
    update_by_ref(Ref, fun(S) -> S#s{body = finished} end, C).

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

-spec conn_closed(term(), state()) -> state().
conn_closed(_Reason, #c{closed = true} = C) ->
    C;
conn_closed(Reason, #c{streams = Streams} = C) ->
    Notice = {connection_closed, Reason},
    Streams1 = maps:map(fun(_Id, S) -> fire_stream(S, Notice) end, Streams),
    C#c{closed = true, streams = Streams1}.

%%====================================================================
%% Helpers
%%====================================================================

-spec dropped_after(boolean()) -> dropping | dropped.
dropped_after(true) -> dropped;
dropped_after(false) -> dropping.

-spec send(stream_state(), term()) -> true.
send(#s{worker = Worker, ref = Ref}, Msg) ->
    Worker ! {livery_body, Ref, Msg},
    true.

-spec fire_stream(stream_state(), term()) -> stream_state().
fire_stream(#s{fired = Fired, worker = Worker, ref = Ref, callbacks = Cbs} = S, Reason) ->
    S#s{fired = livery_disconnect:fire_once(Fired, Worker, Ref, Reason, Cbs)}.

-spec abandoned(term(), {accepting, non_neg_integer()} | finished | dropping | dropped, term()) ->
    ok.
abandoned(StreamId, {accepting, _}, OnAbandoned) ->
    stop_client(StreamId, OnAbandoned);
abandoned(StreamId, dropping, OnAbandoned) ->
    stop_client(StreamId, OnAbandoned);
abandoned(_StreamId, _Body, _OnAbandoned) ->
    ok.

-spec stop_client(term(), none | fun((term()) -> term())) -> ok.
stop_client(StreamId, OnAbandoned) when is_function(OnAbandoned, 1) ->
    _ = OnAbandoned(StreamId),
    ok;
stop_client(_StreamId, _OnAbandoned) ->
    ok.

-spec call_goaway(none | fun(() -> term())) -> ok.
call_goaway(Fun) when is_function(Fun, 0) ->
    _ = Fun(),
    ok;
call_goaway(_) ->
    ok.

-spec forward(term(), state()) -> ok.
forward(_Event, #c{forward_other = undefined}) ->
    ok;
forward(Event, #c{forward_other = Pid, tag = Tag, conn = Conn}) ->
    Pid ! {Tag, Conn, Event},
    ok.

-spec overloaded(module(), livery_adapter:stream()) -> ok.
overloaded(Adapter, Stream) ->
    _ = Adapter:send_headers(
        Stream,
        503,
        [{<<"content-type">>, <<"text/plain; charset=utf-8">>}],
        #{end_stream => true, retry => false}
    ),
    ok.
