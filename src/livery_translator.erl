-module(livery_translator).
-moduledoc """
The per-request translator shared by the HTTP adapters.

Every wire library (`h1`, `h2`, `quic_h3`) runs Livery's handler fun in
a process of its own for each request, and sends that request's body,
trailers and resets to it in the library's own message format. This
module turns that process into the request's translator:

- it starts the request worker (`livery_req_proc`), which runs the
  middleware and the handler;
- it turns the library's events into the `{livery_body, Ref, _}`
  messages `livery_body` reads in the worker, so neither the body reader
  nor the handler ever sees a protocol-specific message;
- it enforces the listener's `max_body` before the bytes reach the
  worker's mailbox;
- it notices a disconnect (stream reset or connection gone) while the
  worker is busy in user code, and tells it (`livery_disconnect`).

It runs until the worker exits. An adapter builds the request,
registers the stream with its library if the library needs that, and
calls `serve/2` with:

- `tag` and `key`: the first two elements of the library's
  `{Tag, Key, Event}` messages for this request (`h1_stream` and the
  stream id on H1; `h2` or `quic_h3` and the connection on H2 and H3);
- `classify`: turns `Event` into `{data, Chunk, Fin}`,
  `{trailers, Headers}`, `{reset, Reason}` or `ignore`;
- `conn`: the connection process, watched for a disconnect;
- `credit`: optional, called with the number of body bytes the handler
  has just read (`livery_body:read/2` reports them), so the adapter can
  return that credit to its wire library's flow control. Without it the
  library's own window management applies;
- `on_abandoned`: what to tell the client when the worker finishes while
  the body is still coming (unread, or over `max_body`), or `none`.

An adapter that hands the stream to another process (a WebSocket or
WebTransport session) calls `release/1` first, so the translator lets
the stream go instead of telling the client to stop.

You do not call it directly.
""".

-include("livery.hrl").

-export([serve/2, translate/2, release/1, split_query/1, request_target/3]).

-export_type([event/0, opts/0, wire/0]).

-type event() ::
    {data, binary(), boolean()}
    | {trailers, [{binary(), binary()}]}
    | {reset, term()}
    | {stop_sending, term()}
    | ignore.

-type wire() :: #{
    tag := atom(),
    key := term(),
    classify => fun((term()) -> event()),
    stream_id => term(),
    conn := pid(),
    credit => none | fun((non_neg_integer()) -> term()),
    credit_threshold => non_neg_integer(),
    on_abandoned := none | fun(() -> term())
}.

-type opts() :: #{
    adapter := module(),
    stream := livery_adapter:stream(),
    stack := livery_middleware:stack(),
    handler := livery_middleware:handler(),
    max_body := non_neg_integer() | infinity,
    config := term(),
    raw_query := binary(),
    wire := wire(),
    %% Anything else an adapter keeps in its context is ignored.
    atom() => term()
}.

%% `body': under the limit and still coming, the bytes forwarded so far;
%% `finished' once it has ended (or reset, or the stream was handed off);
%% `dropping' once the limit is crossed while the client is still
%% sending; `dropped' once the client has finished too.
-record(t, {
    worker :: pid(),
    wmref :: reference(),
    cmref :: reference(),
    body_ref :: reference(),
    disc_ref :: reference(),
    max :: non_neg_integer() | infinity,
    body = {accepting, 0} ::
        {accepting, non_neg_integer()} | finished | dropping | dropped,
    credit_pending = 0 :: non_neg_integer(),
    credit_threshold = 0 :: non_neg_integer(),
    callbacks = [] :: [fun(() -> term())],
    fired = false :: boolean(),
    wire :: wire()
}).

-type state() :: #t{}.

-doc """
Start the worker for `Req` and translate until it exits. Answers `503`
through the adapter when the request limit refuses it.
""".
-spec serve(livery_req:req(), opts()) -> ok.
serve(Req, #{adapter := Adapter, stream := Stream, wire := Wire} = Opts) ->
    Ref = make_ref(),
    Req1 = Req#livery_req{
        body = {stream, livery_body:new(Ref, self())},
        raw_query = maps:get(raw_query, Opts),
        notifier_pid = self(),
        disc_ref = Ref,
        started_at = erlang:monotonic_time(),
        config = maps:get(config, Opts)
    },
    Started = livery_req_sup:start_request(#{
        adapter => Adapter,
        stream => Stream,
        req => Req1,
        stack => maps:get(stack, Opts),
        handler => maps:get(handler, Opts)
    }),
    case Started of
        {ok, Worker} ->
            translate(Worker, #{
                body_ref => Ref,
                disc_ref => Ref,
                max_body => maps:get(max_body, Opts),
                wire => Wire
            });
        {error, _} ->
            overloaded(Adapter, Stream)
    end.

-doc """
Translate for `Worker` until it exits. `serve/2` calls it once the worker
is started; it is exported for the unit tests.
""".
-spec translate(pid(), #{
    body_ref := reference(),
    disc_ref := reference(),
    max_body := non_neg_integer() | infinity,
    wire := wire()
}) -> ok.
translate(Worker, #{body_ref := BodyRef, disc_ref := DiscRef, max_body := Max, wire := Wire}) ->
    T = #t{
        worker = Worker,
        wmref = erlang:monitor(process, Worker),
        cmref = erlang:monitor(process, maps:get(conn, Wire)),
        body_ref = BodyRef,
        disc_ref = DiscRef,
        max = Max,
        credit_threshold = maps:get(credit_threshold, Wire, 0),
        wire = Wire
    },
    case Wire of
        #{stream_id := StreamId, tag := Tag, key := Key, conn := Conn} ->
            loop_stream(T, StreamId, Tag, Key, Conn);
        #{} ->
            loop(T)
    end.

-doc """
Called from the request worker by an adapter about to hand the stream
to another process (`accept_ws/4`, `accept_wt/4`): the translator stops
treating the body as unfinished, so it does not tell the client to stop
when the worker exits.
""".
-spec release(livery_req:req()) -> ok.
release(#livery_req{notifier_pid = Pid, disc_ref = DiscRef}) when is_pid(Pid) ->
    Pid ! {livery_released, DiscRef},
    ok;
release(#livery_req{}) ->
    ok.

-doc """
The request target an HTTP/2 or HTTP/3 request carries.

A plain CONNECT (one without `:protocol`) has no `:path`: its target is
`:authority`, the host and port to connect to (RFC 9113 section 8.5,
RFC 9114 section 4.4). That is what HTTP/1.1 carries as the
authority-form target, so the handler sees the same path on every
protocol. Any other request keeps its `:path`.
""".
-spec request_target(binary(), binary() | undefined, [{binary(), binary()}]) -> binary().
request_target(<<"CONNECT">>, Path, Headers) ->
    case proplists:is_defined(<<":protocol">>, Headers) of
        true -> Path;
        false -> proplists:get_value(<<":authority">>, Headers, <<>>)
    end;
request_target(_Method, Path, _Headers) ->
    Path.

-doc "Split a request target into its path and its query string.".
-spec split_query(binary()) -> {binary(), binary()}.
split_query(Path) ->
    case binary:split(Path, <<"?">>) of
        [P, Q] -> {P, Q};
        [P] -> {P, <<>>}
    end.

%%====================================================================
%% Loop
%%====================================================================

-spec loop(state()) -> ok.
loop(
    #t{
        worker = Worker,
        wmref = WMRef,
        cmref = CMRef,
        body_ref = BodyRef,
        disc_ref = DiscRef,
        wire = #{tag := Tag, key := Key, classify := Classify, conn := Conn}
    } = T
) ->
    receive
        {Tag, Key, Event} ->
            loop(event(Classify(Event), T));
        {'DOWN', CMRef, process, Conn, Reason} ->
            %% Connection gone: unblock any unfinished body reader and keep
            %% looping, to serve callbacks registered late, until the worker exits.
            loop(conn_down(T, Reason));
        {livery_local_reset, DiscRef} ->
            %% The worker is resetting the stream itself (see
            %% livery_disconnect:local_reset/0); its echo is not a disconnect.
            loop(T#t{fired = true});
        {livery_on_disconnect, DiscRef, Fun} ->
            loop(register_disconnect(T, Fun));
        {livery_body_demand, BodyRef, Bytes} ->
            loop(credit(T, Bytes));
        {livery_released, DiscRef} ->
            loop(T#t{body = finished});
        {'DOWN', WMRef, process, Worker, _Reason} ->
            finish(T)
    end.

%% Selective stream loop used when the translator runs inside a
%% long-lived connection process (such as `h1_server' in inline mode)
%% or on wire libraries whose per-stream events all carry `StreamId'.
%% Matches only this stream's data, trailers, and reset messages so
%% connection-wide signals (`closed', `upgraded', `connected', pipelined
%% `request', and linked `EXIT' messages) stay untouched in the mailbox.
-spec loop_stream(state(), term(), atom(), term(), pid()) -> ok.
loop_stream(T, StreamId, Tag, Key, Conn) ->
    #t{worker = Worker, wmref = WMRef, cmref = CMRef, body_ref = BodyRef, disc_ref = DiscRef} = T,
    receive
        {Tag, Key, {data, StreamId, Chunk, Fin}} ->
            loop_stream(event({data, Chunk, Fin}, T), StreamId, Tag, Key, Conn);
        {Tag, Key, {trailers, StreamId, Trailers}} ->
            loop_stream(event({trailers, Trailers}, T), StreamId, Tag, Key, Conn);
        {Tag, Key, {stream_reset, StreamId, Reason}} ->
            loop_stream(event({reset, Reason}, T), StreamId, Tag, Key, Conn);
        {Tag, Key, {stop_sending, StreamId, ErrorCode}} ->
            loop_stream(event({stop_sending, ErrorCode}, T), StreamId, Tag, Key, Conn);
        {'DOWN', CMRef, process, Conn, Reason} ->
            loop_stream(conn_down(T, Reason), StreamId, Tag, Key, Conn);
        {livery_local_reset, DiscRef} ->
            loop_stream(T#t{fired = true}, StreamId, Tag, Key, Conn);
        {livery_on_disconnect, DiscRef, Fun} ->
            loop_stream(register_disconnect(T, Fun), StreamId, Tag, Key, Conn);
        {livery_body_demand, BodyRef, Bytes} ->
            loop_stream(credit(T, Bytes), StreamId, Tag, Key, Conn);
        {livery_released, DiscRef} ->
            loop_stream(T#t{body = finished}, StreamId, Tag, Key, Conn);
        {'DOWN', WMRef, process, Worker, _Reason} ->
            finish(T)
    end.

-spec register_disconnect(state(), fun(() -> term())) -> state().
register_disconnect(#t{fired = Fired, callbacks = Cbs} = T, Fun) ->
    T#t{callbacks = livery_disconnect:register(Fired, Fun, Cbs)}.

-spec finish(state()) -> ok.
finish(#t{cmref = CMRef} = T) ->
    erlang:demonitor(CMRef, [flush]),
    abandoned(T).

-spec event(event(), state()) -> state().
event({data, _Chunk, Fin}, #t{body = dropping} = T) ->
    T#t{body = dropped_after(Fin)};
event({data, _Chunk, _Fin}, #t{body = Done} = T) when Done =:= dropped; Done =:= finished ->
    T;
event({data, <<>>, true}, T) ->
    send(T, eof),
    T#t{body = finished};
event({data, Chunk, Fin}, #t{body = {accepting, Bytes}, max = Max} = T) ->
    case livery_body:account(Bytes, Chunk, Max) of
        {ok, _Bytes1} when Fin ->
            send(T, {data_eof, Chunk}),
            T#t{body = finished};
        {ok, Bytes1} ->
            send(T, {data, Chunk}),
            T#t{body = {accepting, Bytes1}};
        over ->
            %% The stream is not reset here, so the handler's 413 reaches
            %% the client; the rest of the body is dropped.
            send(T, {error, body_too_large}),
            T#t{body = dropped_after(Fin)}
    end;
event({trailers, Headers}, T) ->
    send(T, {trailers, Headers}),
    T#t{body = finished};
event({reset, Reason}, T) ->
    send(T, {reset, Reason}),
    fire(T#t{body = finished}, Reason);
event({stop_sending, Reason}, T) ->
    fire(T, {stop_sending, Reason});
event(ignore, T) ->
    T.

-spec dropped_after(boolean()) -> dropping | dropped.
dropped_after(true) -> dropped;
dropped_after(false) -> dropping.

-spec send(state(), term()) -> true.
send(#t{worker = Worker, body_ref = BodyRef}, Msg) ->
    Worker ! {livery_body, BodyRef, Msg},
    true.

-spec fire(state(), term()) -> state().
fire(#t{fired = Fired, worker = Worker, disc_ref = DiscRef, callbacks = Cbs} = T, Reason) ->
    T#t{fired = livery_disconnect:fire_once(Fired, Worker, DiscRef, Reason, Cbs)}.

-spec conn_down(state(), term()) -> state().
conn_down(#t{body = {accepting, _}} = T, Reason) ->
    Notice = {connection_closed, Reason},
    send(T, {reset, Notice}),
    fire(T#t{body = finished}, Notice);
conn_down(T, Reason) ->
    fire(T, {connection_closed, Reason}).

%% The handler read `Bytes' of body: return that credit to the wire
%% library once accumulated demand reaches `credit_threshold' (half the
%% transport's receive window, or 0 for immediate flushing). Batching
%% avoids a synchronous consume/WINDOW_UPDATE per small socket read while
%% never stalling a stream whose window is at least twice the threshold.
%% Over the limit, no more credit: the client stops after one window
%% while the handler's 413 goes out.
-spec credit(state(), non_neg_integer()) -> state().
credit(
    #t{
        body = {accepting, _},
        credit_pending = Pending,
        credit_threshold = Threshold,
        wire = #{credit := Credit}
    } = T,
    Bytes
) when
    is_function(Credit, 1)
->
    Total = Pending + Bytes,
    case Total >= Threshold of
        true ->
            _ = Credit(Total),
            T#t{credit_pending = 0};
        false ->
            T#t{credit_pending = Total}
    end;
credit(T, _Bytes) ->
    T.

%% The worker is done while the body is still coming (unread, or over
%% the limit): the adapter tells the client to stop sending it.
-spec abandoned(state()) -> ok.
abandoned(#t{body = {accepting, _}} = T) ->
    stop_client(T);
abandoned(#t{body = dropping} = T) ->
    stop_client(T);
abandoned(#t{}) ->
    ok.

-spec stop_client(state()) -> ok.
stop_client(#t{wire = #{on_abandoned := OnAbandoned}}) when is_function(OnAbandoned, 0) ->
    _ = OnAbandoned(),
    ok;
stop_client(#t{}) ->
    ok.

%% No worker slot available (the request limit is reached).
-spec overloaded(module(), livery_adapter:stream()) -> ok.
overloaded(Adapter, Stream) ->
    _ = Adapter:send_headers(
        Stream,
        503,
        [{<<"content-type">>, <<"text/plain; charset=utf-8">>}],
        #{end_stream => true, retry => false}
    ),
    ok.
