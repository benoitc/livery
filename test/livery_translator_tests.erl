%% livery_translator driven with plain messages: the test process plays
%% the request worker, a dummy process the connection, and the wire
%% events use the {Tag, Key, Event} shape every adapter's library sends.
-module(livery_translator_tests).

-include_lib("eunit/include/eunit.hrl").

-define(TAG, wire).

%% Start a translator for the calling process. Returns what the test
%% needs to drive it and read what it sends.
start(Max) ->
    start(Max, none).

start(Max, OnAbandoned) ->
    start(Max, OnAbandoned, none).

start(Max, OnAbandoned, Credit) ->
    Worker = self(),
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Key = make_ref(),
    BodyRef = make_ref(),
    DiscRef = make_ref(),
    Wire = #{
        tag => ?TAG,
        key => Key,
        classify => fun classify/1,
        conn => Conn,
        credit => Credit,
        on_abandoned => OnAbandoned
    },
    Pid = spawn(fun() ->
        livery_translator:translate(Worker, #{
            body_ref => BodyRef,
            disc_ref => DiscRef,
            max_body => Max,
            wire => Wire
        })
    end),
    #{pid => Pid, conn => Conn, key => Key, body => BodyRef, disc => DiscRef}.

classify({chunk, Chunk, Fin}) -> {data, Chunk, Fin};
classify({trailers, T}) -> {trailers, T};
classify({reset, R}) -> {reset, R};
classify(_) -> ignore.

wire(#{pid := Pid, key := Key}, Event) ->
    Pid ! {?TAG, Key, Event}.

%% Everything the translator sent for the body so far, in order.
body_msgs(#{body := Ref}) ->
    receive
        {livery_body, Ref, Msg} -> [Msg | body_msgs(#{body => Ref})]
    after 100 -> []
    end.

disconnects(#{disc := Ref}) ->
    receive
        {livery_disconnect, Ref, Reason} -> [Reason | disconnects(#{disc => Ref})]
    after 100 -> []
    end.

%% The test process is the worker: ending the translator means exiting,
%% so run the scenario in a throwaway worker when the end matters.
as_worker(Fun) ->
    Parent = self(),
    {Pid, MRef} = spawn_monitor(fun() -> Parent ! {self(), Fun()} end),
    receive
        {Pid, Result} ->
            erlang:demonitor(MRef, [flush]),
            Result;
        {'DOWN', MRef, process, Pid, Reason} ->
            error(Reason)
    end.

forwards_chunks_in_order_then_eof_test() ->
    T = start(infinity),
    wire(T, {chunk, <<"a">>, false}),
    wire(T, {chunk, <<"b">>, false}),
    wire(T, {chunk, <<"c">>, true}),
    ?assertEqual([{data, <<"a">>}, {data, <<"b">>}, {data_eof, <<"c">>}], body_msgs(T)).

empty_final_chunk_is_eof_test() ->
    T = start(infinity),
    wire(T, {chunk, <<"a">>, false}),
    wire(T, {chunk, <<>>, true}),
    ?assertEqual([{data, <<"a">>}, eof], body_msgs(T)).

forwards_trailers_test() ->
    T = start(infinity),
    wire(T, {trailers, [{<<"x">>, <<"1">>}]}),
    ?assertEqual([{trailers, [{<<"x">>, <<"1">>}]}], body_msgs(T)).

reset_reaches_reader_and_fires_once_test() ->
    T = start(infinity),
    wire(T, {reset, cancel}),
    wire(T, {reset, cancel}),
    ?assertEqual([{reset, cancel}, {reset, cancel}], body_msgs(T)),
    ?assertEqual([cancel], disconnects(T)).

connection_down_fires_once_test() ->
    #{conn := Conn} = T = start(infinity),
    Conn ! stop,
    %% `noproc' when the connection is gone before the monitor is set.
    ?assertMatch([{connection_closed, _}], disconnects(T)).

local_reset_is_not_a_disconnect_test() ->
    #{pid := Pid, disc := Disc} = T = start(infinity),
    Pid ! {livery_local_reset, Disc},
    wire(T, {reset, cancel}),
    ?assertEqual([{reset, cancel}], body_msgs(T)),
    ?assertEqual([], disconnects(T)).

late_disconnect_callback_still_runs_test() ->
    #{pid := Pid, disc := Disc} = T = start(infinity),
    wire(T, {reset, cancel}),
    ?assertEqual([cancel], disconnects(T)),
    Self = self(),
    Pid ! {livery_on_disconnect, Disc, fun() -> Self ! late_callback end},
    receive
        late_callback -> ok
    after 1000 -> error(callback_not_run)
    end.

over_limit_reports_once_and_drops_the_rest_test() ->
    T = start(4),
    wire(T, {chunk, <<"abc">>, false}),
    wire(T, {chunk, <<"defg">>, false}),
    wire(T, {chunk, <<"hij">>, false}),
    wire(T, {chunk, <<"klm">>, true}),
    ?assertEqual([{data, <<"abc">>}, {error, body_too_large}], body_msgs(T)).

on_abandoned_runs_while_client_still_sends_test() ->
    Self = self(),
    as_worker(fun() ->
        T = start(4, fun() -> Self ! abandoned end),
        wire(T, {chunk, <<"too long">>, false}),
        body_msgs(T),
        ok
    end),
    receive
        abandoned -> ok
    after 1000 -> error(on_abandoned_not_run)
    end.

on_abandoned_skipped_when_client_finished_test() ->
    Self = self(),
    as_worker(fun() ->
        T = start(4, fun() -> Self ! abandoned end),
        wire(T, {chunk, <<"too long">>, true}),
        body_msgs(T),
        ok
    end),
    receive
        abandoned -> error(on_abandoned_ran)
    after 200 -> ok
    end.

on_abandoned_skipped_after_normal_end_test() ->
    Self = self(),
    as_worker(fun() ->
        T = start(infinity, fun() -> Self ! abandoned end),
        wire(T, {chunk, <<"ok">>, true}),
        body_msgs(T),
        ok
    end),
    receive
        abandoned -> error(on_abandoned_ran)
    after 200 -> ok
    end.

ignored_event_is_consumed_test() ->
    #{pid := Pid} = T = start(infinity),
    wire(T, {goaway, 0}),
    wire(T, {chunk, <<"a">>, true}),
    ?assertEqual([{data_eof, <<"a">>}], body_msgs(T)),
    ?assertEqual({message_queue_len, 0}, process_info(Pid, message_queue_len)).

other_key_stays_in_the_mailbox_test() ->
    #{pid := Pid} = T = start(infinity),
    Pid ! {?TAG, make_ref(), {chunk, <<"not mine">>, true}},
    wire(T, {chunk, <<"mine">>, true}),
    ?assertEqual([{data_eof, <<"mine">>}], body_msgs(T)),
    ?assertEqual({message_queue_len, 1}, process_info(Pid, message_queue_len)).

split_query_test() ->
    ?assertEqual({<<"/a">>, <<"b=1">>}, livery_translator:split_query(<<"/a?b=1">>)),
    ?assertEqual({<<"/a">>, <<>>}, livery_translator:split_query(<<"/a">>)).

%% Demand from the reader becomes credit for the wire library, until the
%% body goes over the limit.
demand_becomes_credit_while_accepting_test() ->
    Self = self(),
    #{pid := Pid, body := Ref} = T = start(4, none, fun(N) -> Self ! {credit, N} end),
    wire(T, {chunk, <<"abc">>, false}),
    Pid ! {livery_body_demand, Ref, 3},
    ?assertEqual(
        3,
        receive
            {credit, N} -> N
        after 500 -> none
        end
    ),
    wire(T, {chunk, <<"defg">>, false}),
    ?assertEqual([{data, <<"abc">>}, {error, body_too_large}], body_msgs(T)),
    Pid ! {livery_body_demand, Ref, 4},
    ?assertEqual(
        none,
        receive
            {credit, _} -> got
        after 200 -> none
        end
    ).

%% With `credit_threshold' set, small demand notices accumulate until
%% reaching the threshold before flushing a single credit call.
demand_batches_credit_until_threshold_test() ->
    Self = self(),
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    BodyRef = make_ref(),
    DiscRef = make_ref(),
    Pid = spawn(fun() ->
        livery_translator:translate(self_worker(), #{
            body_ref => BodyRef,
            disc_ref => DiscRef,
            max_body => infinity,
            wire => #{
                tag => h1,
                key => Conn,
                stream_id => 1,
                conn => Conn,
                credit => fun(N) -> Self ! {credit, N} end,
                credit_threshold => 10,
                on_abandoned => none
            }
        })
    end),
    Pid ! {set_worker, self()},
    Pid ! {livery_body_demand, BodyRef, 4},
    Pid ! {livery_body_demand, BodyRef, 5},
    ?assertEqual(
        none,
        receive
            {credit, _} -> got
        after 100 -> none
        end
    ),
    Pid ! {livery_body_demand, BodyRef, 3},
    ?assertEqual(
        12,
        receive
            {credit, N} -> N
        after 500 -> none
        end
    ),
    Conn ! stop.

%% A body the handler never read to the end: once the worker is done,
%% the client is told to stop sending it.
on_abandoned_runs_for_an_unread_body_test() ->
    Self = self(),
    as_worker(fun() ->
        T = start(infinity, fun() -> Self ! abandoned end),
        wire(T, {chunk, <<"part">>, false}),
        body_msgs(T),
        ok
    end),
    receive
        abandoned -> ok
    after 1000 -> error(on_abandoned_not_run)
    end.

on_abandoned_skipped_after_reset_test() ->
    Self = self(),
    as_worker(fun() ->
        T = start(infinity, fun() -> Self ! abandoned end),
        wire(T, {reset, cancel}),
        body_msgs(T),
        ok
    end),
    receive
        abandoned -> error(on_abandoned_ran)
    after 200 -> ok
    end.

%% A stream handed to a WebSocket or WebTransport session is not the
%% translator's to stop any more.
on_abandoned_skipped_after_release_test() ->
    Self = self(),
    as_worker(fun() ->
        #{pid := Pid, disc := Disc} = start(infinity, fun() -> Self ! abandoned end),
        Pid ! {livery_released, Disc},
        ok
    end),
    receive
        abandoned -> error(on_abandoned_ran)
    after 200 -> ok
    end.

%% Selective `stream_id' mode (used when `livery_translator' runs inline
%% inside `h1_server') forwards only this stream's data, trailers, and
%% reset events, leaving connection-wide signals (`closed', `upgraded',
%% pipelined `request', linked `EXIT') untouched in the mailbox.
stream_id_mode_leaves_conn_signals_untouched_test() ->
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Test = self(),
    BodyRef = make_ref(),
    DiscRef = make_ref(),
    StreamId = 7,
    Wire = #{
        tag => h1,
        key => Conn,
        stream_id => StreamId,
        conn => Conn,
        on_abandoned => none
    },
    InlineProc = spawn(fun() ->
        Worker = spawn(fun() ->
            Test ! {worker_msgs, body_msgs(#{body => BodyRef})}
        end),
        self() ! {h1, Conn, {data, StreamId, <<"hi">>, true}},
        self() ! {h1, Conn, {request, 8, <<"GET">>, <<"/next">>, []}},
        self() ! {h1, Conn, {upgraded, StreamId, websocket, sock, <<>>}},
        self() ! {h1, Conn, {closed, peer_closed}},
        ok = livery_translator:translate(Worker, #{
            body_ref => BodyRef,
            disc_ref => DiscRef,
            max_body => infinity,
            wire => Wire
        }),
        Leftover = drain_all(),
        {monitors, Mons} = process_info(self(), monitors),
        Test ! {inline_done, Leftover, Mons}
    end),
    ?assert(is_pid(InlineProc)),
    receive
        {worker_msgs, Msgs} ->
            ?assertEqual([{data_eof, <<"hi">>}], Msgs)
    after 1000 -> error(no_worker_msgs)
    end,
    receive
        {inline_done, Leftover, Mons} ->
            ?assertEqual(
                [
                    {h1, Conn, {request, 8, <<"GET">>, <<"/next">>, []}},
                    {h1, Conn, {upgraded, StreamId, websocket, sock, <<>>}},
                    {h1, Conn, {closed, peer_closed}}
                ],
                Leftover
            ),
            ?assertEqual([], Mons)
    after 1000 -> error(inline_never_finished)
    end,
    Conn ! stop.

%% Sequential requests running inline in one long-lived connection
%% process must not leak connection monitors across requests.
stream_id_mode_demonitors_conn_across_requests_test() ->
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Test = self(),
    _ = spawn(fun() ->
        lists:foreach(
            fun(Id) ->
                BodyRef = make_ref(),
                DiscRef = make_ref(),
                Worker = spawn(fun() -> ok end),
                ok = livery_translator:translate(Worker, #{
                    body_ref => BodyRef,
                    disc_ref => DiscRef,
                    max_body => infinity,
                    wire => #{
                        tag => h1,
                        key => Conn,
                        stream_id => Id,
                        conn => Conn,
                        on_abandoned => none
                    }
                })
            end,
            lists:seq(1, 10)
        ),
        {monitors, Mons} = process_info(self(), monitors),
        Test ! {monitors, Mons}
    end),
    receive
        {monitors, Mons} -> ?assertEqual([], Mons)
    after 1000 -> error(no_monitors_reply)
    end,
    Conn ! stop.

%% Selective `stream_id' mode handles trailers and stream resets cleanly.
stream_id_mode_trailers_and_reset_test() ->
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    BodyRef = make_ref(),
    DiscRef = make_ref(),
    Pid = spawn(fun() ->
        livery_translator:translate(self_worker(), #{
            body_ref => BodyRef,
            disc_ref => DiscRef,
            max_body => infinity,
            wire => #{
                tag => h2,
                key => Conn,
                stream_id => 3,
                conn => Conn,
                on_abandoned => none
            }
        })
    end),
    Pid ! {set_worker, self()},
    Pid ! {h2, Conn, {trailers, 3, [{<<"x-t">>, <<"1">>}]}},
    Pid ! {h2, Conn, {stream_reset, 3, cancel}},
    ?assertEqual(
        [{trailers, [{<<"x-t">>, <<"1">>}]}, {reset, cancel}],
        body_msgs(#{body => BodyRef})
    ),
    ?assertEqual([cancel], disconnects(#{disc => DiscRef})),
    Conn ! stop.

self_worker() ->
    receive
        {set_worker, W} -> W
    after 1000 -> error(no_worker)
    end.

drain_all() ->
    receive
        Msg -> [Msg | drain_all()]
    after 0 -> []
    end.

connection_down_unblocks_infinity_body_read_and_preserves_terminal_states_test() ->
    %% Unfinished body: connection close unblocks read/2 with infinity timeout
    %% and fires on_disconnect once.
    Self = self(),
    {ReadPid, ReadRef} = spawn_monitor(fun() ->
        #{pid := Pid1, conn := Conn1, body := B1, disc := D1} = start(infinity),
        Pid1 ! {livery_on_disconnect, D1, fun() -> Self ! cb1 end},
        Self ! {conn1, Conn1},
        Self ! {read1, livery_body:read(livery_body:new(B1, Pid1), infinity)}
    end),
    Conn1 =
        receive
            {conn1, C} -> C
        after 1000 -> error(no_conn1)
        end,
    Conn1 ! stop,
    receive
        {read1, {error, {client_reset, {connection_closed, _}}, _}} ->
            ok;
        {read1, Other} ->
            error({unexpected_read1, Other})
    after 1000 ->
        exit(ReadPid, kill),
        error(body_read_infinity_hung_on_conn_close)
    end,
    receive
        {'DOWN', ReadRef, process, ReadPid, normal} -> ok
    after 1000 -> error(reader_did_not_exit)
    end,
    receive
        cb1 -> ok
    after 1000 -> error(no_cb1)
    end,
    ?assertEqual(
        none,
        receive
            cb1 -> dup
        after 50 -> none
        end
    ),

    %% Completed body (data_eof): connection close does not inject a reset.
    #{conn := Conn2, body := B2} = T2 = start(infinity),
    wire(T2, {chunk, <<"done">>, true}),
    Conn2 ! stop,
    ?assertMatch({ok, <<"done">>, _}, livery_body:read_all(livery_body:new(B2), 500)),

    %% Completed body with trailers: trailers preserved after connection close.
    #{conn := Conn3, body := B3} = T3 = start(infinity),
    wire(T3, {chunk, <<"a">>, false}),
    wire(T3, {trailers, [{<<"x-t">>, <<"1">>}]}),
    Conn3 ! stop,
    {ok, <<"a">>, R3} = livery_body:read_all(livery_body:new(B3), 500),
    ?assertEqual([{<<"x-t">>, <<"1">>}], livery_body:trailers(R3)),

    %% Oversized body: body_too_large preserved after connection close.
    #{conn := Conn4, body := B4} = T4 = start(4),
    wire(T4, {chunk, <<"12345">>, false}),
    Conn4 ! stop,
    ?assertMatch({error, body_too_large, _}, livery_body:read_all(livery_body:new(B4), 500)).
