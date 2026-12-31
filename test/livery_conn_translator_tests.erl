-module(livery_conn_translator_tests).

-include_lib("eunit/include/eunit.hrl").
-include("livery.hrl").

%% Minimal in-memory adapter for driving livery_conn_translator without
%% sockets or wire libraries.
-export([send_headers/4, send_data/3, send_trailers/2, reset/2, peer_info/1, capabilities/1]).

-define(TAG, wire_mux).

send_headers({Test, RunRef, StreamId}, Status, Headers, Opts) ->
    Test ! {sent_headers, RunRef, StreamId, Status, Headers, Opts},
    ok.

send_data({Test, RunRef, StreamId}, Data, Opts) ->
    Test ! {sent_data, RunRef, StreamId, iolist_to_binary(Data), Opts},
    ok.

send_trailers({Test, RunRef, StreamId}, Trailers) ->
    Test ! {sent_trailers, RunRef, StreamId, Trailers},
    ok.

reset({Test, RunRef, StreamId}, Reason) ->
    Test ! {sent_reset, RunRef, StreamId, Reason},
    ok.

peer_info(_) ->
    #{peer => undefined, tls => undefined, alpn => undefined}.

capabilities(_) ->
    #{
        trailers => true,
        extended_connect => false,
        datagrams => false,
        capsules => false,
        informational => false
    }.

%%====================================================================
%% Fixture
%%====================================================================

conn_translator_test_() ->
    {foreach,
        fun() ->
            {ok, Pid} = livery_req_sup:start_link(),
            Pid
        end,
        fun(Pid) -> stop_sup(Pid) end, [
            fun multiplexed_streams_interleaved_bodies/0,
            fun request_end_stream_skips_body_messages/0,
            fun max_body_isolated_per_stream/0,
            fun credit_batched_per_stream/0,
            fun abandoned_runs_unless_released/0,
            fun disconnect_fans_out_on_connection_close_and_stream_reset/0,
            fun goaway_callback_and_trailers/0,
            fun overload_answers_503_and_stops_client/0,
            fun h3_overload_send_queue_full_does_not_block_admitted_post/0,
            fun await_and_run_preserves_first_event_and_exits_on_guard_down/0,
            fun forward_other_delivers_non_http_and_unmatched_events/0,
            fun forward_other_request_shape_draining_and_owner_down/0,
            fun stop_sending_fires_disconnect_without_ending_request_body/0,
            fun connection_close_unblocks_infinity_body_read_and_livery_timeout/0,
            fun concurrent_multiplexed_uploads_with_one_stream_reset/0,
            fun admission_refusal_during_active_uploads/0,
            fun draining_order_stays_bounded_under_steady_churn/0,
            fun overload_skips_build_request_when_build_stream_provided/0,
            fun peer_updates_on_peer_address_changed_event/0
        ]}.

stop_sup(Pid) ->
    unlink(Pid),
    Ref = monitor(process, Pid),
    exit(Pid, shutdown),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 1000 -> ok
    end.

%%====================================================================
%% Helpers
%%====================================================================

start_conn(Handler) ->
    start_conn(Handler, #{}).

start_conn(Handler, Extra) ->
    Test = self(),
    RunRef = make_ref(),
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    BuildReq = fun(StreamId, Method, Path, Headers) ->
        {RawPath, RawQuery} = livery_translator:split_query(Path),
        Stream = {Test, RunRef, StreamId},
        Req = #livery_req{
            protocol = h2,
            method = Method,
            scheme = <<"https">>,
            authority = <<"example.test">>,
            path = RawPath,
            headers = Headers,
            adapter = ?MODULE,
            stream = Stream,
            engine_pid = Conn
        },
        {Req, Stream, RawQuery}
    end,
    BaseOpts = #{
        tag => ?TAG,
        conn => Conn,
        adapter => ?MODULE,
        stack => [],
        handler => Handler,
        max_body => infinity,
        config => undefined,
        credit_threshold => 0,
        build_request => BuildReq,
        credit => none,
        on_abandoned => none,
        on_goaway => none
    },
    Opts = maps:merge(BaseOpts, Extra),
    {Pid, MRef} = spawn_monitor(fun() -> livery_conn_translator:run(Opts) end),
    #{pid => Pid, mref => MRef, conn => Conn, run_ref => RunRef}.

wire(#{pid := Pid, conn := Conn}, Event) ->
    Pid ! {?TAG, Conn, Event}.

close_and_wait(#{conn := Conn, mref := MRef, pid := Pid}) ->
    Conn ! stop,
    receive
        {'DOWN', MRef, process, Pid, normal} -> ok
    after 2000 -> error(conn_translator_did_not_exit)
    end.

%%====================================================================
%% Cases
%%====================================================================

multiplexed_streams_interleaved_bodies() ->
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        {ok, Body, _} = livery_body:read_all(Reader, 2000),
        livery_resp:text(200, [livery_req:path(Req), <<":">>, Body])
    end,
    C = start_conn(Handler),
    wire(C, {request, 1, <<"POST">>, <<"/a?k=1">>, []}),
    wire(C, {request, 3, <<"POST">>, <<"/b">>, []}),
    wire(C, {data, 1, <<"one-">>, false}),
    wire(C, {data, 3, <<"two">>, true}),
    wire(C, {data, 1, <<"end">>, true}),
    ?assertEqual(<<"/b:two">>, recv_body(C, 3)),
    ?assertEqual(<<"/a:one-end">>, recv_body(C, 1)),
    close_and_wait(C).

request_end_stream_skips_body_messages() ->
    Test = self(),
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        Test ! {ended_before_read, livery_body:ended(Reader)},
        {done, _} = livery_body:read(Reader, 0),
        livery_resp:text(200, <<"ok">>)
    end,
    C = start_conn(Handler),
    wire(C, {request, 1, <<"GET">>, <<"/hello">>, [], true}),
    ?assertEqual(
        true,
        receive
            {ended_before_read, B} -> B
        after 1000 -> timeout
        end
    ),
    ?assertEqual(<<"ok">>, recv_body(C, 1)),
    close_and_wait(C).

max_body_isolated_per_stream() ->
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        case livery_body:read_all(Reader, 2000) of
            {ok, Body, _} -> livery_resp:text(200, Body);
            {error, body_too_large, _} -> livery_resp:text(413, <<"too big">>)
        end
    end,
    C = start_conn(Handler, #{max_body => 4}),
    wire(C, {request, 1, <<"POST">>, <<"/big">>, []}),
    wire(C, {request, 3, <<"POST">>, <<"/ok">>, []}),
    wire(C, {data, 1, <<"12345">>, true}),
    wire(C, {data, 3, <<"1234">>, true}),
    ?assertEqual(413, recv_status(C, 1)),
    ?assertEqual(200, recv_status(C, 3)),
    ?assertEqual(<<"1234">>, recv_body(C, 3)),
    close_and_wait(C).

credit_batched_per_stream() ->
    Test = self(),
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        {ok, _, _} = livery_body:read_all(Reader, 2000),
        livery_resp:text(200, <<"ok">>)
    end,
    C = start_conn(Handler, #{
        credit_threshold => 8,
        credit => fun(StreamId, N) -> Test ! {credit, StreamId, N} end
    }),
    wire(C, {request, 1, <<"POST">>, <<"/s1">>, []}),
    wire(C, {data, 1, <<"1234">>, false}),
    wire(C, {data, 1, <<"5678">>, false}),
    ?assertEqual(
        {credit, 1, 8},
        receive
            {credit, _, _} = M -> M
        after 1000 -> none
        end
    ),
    wire(C, {data, 1, <<"9">>, true}),
    ?assertEqual(<<"ok">>, recv_body(C, 1)),
    close_and_wait(C).

abandoned_runs_unless_released() ->
    Test = self(),
    Handler = fun(Req) ->
        case livery_req:path(Req) of
            <<"/release">> ->
                ok = livery_translator:release(Req),
                livery_resp:text(200, <<"ok">>);
            <<"/ignore">> ->
                livery_resp:text(200, <<"ok">>)
        end
    end,
    C = start_conn(Handler, #{
        on_abandoned => fun(StreamId) -> Test ! {abandoned, StreamId} end
    }),
    wire(C, {request, 1, <<"POST">>, <<"/ignore">>, []}),
    wire(C, {request, 3, <<"POST">>, <<"/release">>, []}),
    ?assertEqual(<<"ok">>, recv_body(C, 1)),
    ?assertEqual(<<"ok">>, recv_body(C, 3)),
    ?assertEqual(
        {abandoned, 1},
        receive
            {abandoned, _} = M -> M
        after 1000 -> none
        end
    ),
    ?assertEqual(
        none,
        receive
            {abandoned, 3} -> got
        after 150 -> none
        end
    ),
    close_and_wait(C).

disconnect_fans_out_on_connection_close_and_stream_reset() ->
    Test = self(),
    Handler = fun(Req) ->
        Path = livery_req:path(Req),
        ok = livery_req:on_disconnect(Req, fun() -> Test ! {disc_cb, Path} end),
        Test ! {ready, Path},
        Tag = livery_req:disconnect_tag(),
        receive
            {Tag, _, Reason} -> Test ! {disc_msg, Path, Reason}
        after 2000 -> Test ! {disc_timeout, Path}
        end,
        livery_resp:text(200, <<"done">>)
    end,
    C = start_conn(Handler),
    wire(C, {request, 1, <<"GET">>, <<"/reset-me">>, [], true}),
    wire(C, {request, 3, <<"GET">>, <<"/close-me">>, [], true}),
    receive
        {ready, <<"/reset-me">>} -> ok
    after 1000 -> error(not_ready_1)
    end,
    receive
        {ready, <<"/close-me">>} -> ok
    after 1000 -> error(not_ready_3)
    end,
    wire(C, {stream_reset, 1, cancel}),
    receive
        {disc_msg, <<"/reset-me">>, cancel} -> ok
    after 1000 -> error(no_reset_msg)
    end,
    receive
        {disc_cb, <<"/reset-me">>} -> ok
    after 1000 -> error(no_reset_cb)
    end,
    close_and_wait(C),
    receive
        {disc_msg, <<"/close-me">>, {connection_closed, _}} -> ok
    after 1000 -> error(no_close_msg)
    end,
    receive
        {disc_cb, <<"/close-me">>} -> ok
    after 1000 -> error(no_close_cb)
    end.

goaway_callback_and_trailers() ->
    Test = self(),
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        {ok, Body, R1} = livery_body:read_all(Reader, 2000),
        Test ! {got_trailers, livery_body:trailers(R1)},
        livery_resp:text(200, Body)
    end,
    C = start_conn(Handler, #{on_goaway => fun() -> Test ! goaway_called end}),
    wire(C, {goaway, 0, no_error}),
    receive
        goaway_called -> ok
    after 1000 -> error(no_goaway)
    end,
    wire(C, {request, 1, <<"POST">>, <<"/t">>, []}),
    wire(C, {data, 1, <<"abc">>, false}),
    wire(C, {trailers, 1, [{<<"x-t">>, <<"1">>}]}),
    ?assertEqual(<<"abc">>, recv_body(C, 1)),
    receive
        {got_trailers, [{<<"x-t">>, <<"1">>}]} -> ok
    after 1000 -> error(no_trailers)
    end,
    close_and_wait(C).

overload_answers_503_and_stops_client() ->
    Test = self(),
    livery_req_sup:set_max_concurrent_requests(1),
    Handler = fun(_Req) ->
        Test ! holding,
        Tag = livery_req:disconnect_tag(),
        receive
            {Tag, _, _} -> livery_resp:text(200, <<"ok">>)
        after 2000 -> livery_resp:text(500, <<"stuck">>)
        end
    end,
    C = start_conn(Handler, #{
        on_abandoned => fun(StreamId) -> Test ! {abandoned, StreamId} end
    }),
    wire(C, {request, 1, <<"GET">>, <<"/hold">>, [], true}),
    receive
        holding -> ok
    after 1000 -> error(not_holding)
    end,
    wire(C, {request, 3, <<"POST">>, <<"/shed">>, [], false}),
    ?assertEqual(503, recv_status(C, 3)),
    ?assertEqual(
        {abandoned, 3},
        receive
            {abandoned, _} = M -> M
        after 1000 -> none
        end
    ),
    close_and_wait(C).

h3_overload_send_queue_full_does_not_block_admitted_post() ->
    Test = self(),
    livery_req_sup:set_max_concurrent_requests(1),
    FakeConn = spawn_link(fun() -> fake_h3_conn_loop(Test) end),
    Handler = fun(Req) ->
        Test ! {admitted, livery_req:path(Req)},
        {stream, Reader} = livery_req:body(Req),
        {ok, Body, _} = livery_body:read_all(Reader, 2000),
        livery_resp:text(200, Body)
    end,
    BuildReq = fun(StreamId, Method, Path, Headers) ->
        Stream = {FakeConn, StreamId},
        Req = #livery_req{
            protocol = h3,
            method = Method,
            scheme = <<"https">>,
            authority = <<"example.test">>,
            path = Path,
            headers = Headers,
            adapter = livery_h3,
            stream = Stream,
            engine_pid = FakeConn
        },
        {Req, Stream, <<>>}
    end,
    Opts = #{
        tag => quic_h3,
        conn => FakeConn,
        adapter => livery_h3,
        stack => [],
        handler => Handler,
        max_body => infinity,
        config => undefined,
        credit_threshold => 0,
        build_request => BuildReq,
        credit => none,
        on_abandoned => fun(StreamId) -> Test ! {abandoned, StreamId} end,
        on_goaway => none
    },
    {Pid, MRef} = spawn_monitor(fun() -> livery_conn_translator:run(Opts) end),
    Pid ! {quic_h3, FakeConn, {request, 0, <<"POST">>, <<"/upload">>, [], false}},
    receive
        {admitted, <<"/upload">>} -> ok
    after 1000 -> error(admitted_post_did_not_start)
    end,
    %% Stream 4 is refused by admission and encounters send_queue_full on its
    %% 503 response. The translator must not sleep in livery_send_retry while
    %% stream 0 is waiting for its body chunks.
    Pid ! {quic_h3, FakeConn, {request, 4, <<"POST">>, <<"/overload">>, [], false}},
    receive
        {overload_attempted, 4} -> ok
    after 1000 -> error(overload_was_not_attempted)
    end,
    Pid ! {quic_h3, FakeConn, {data, 0, <<"admitted-body">>, true}},
    receive
        {h3_responded, 0, 200, <<"admitted-body">>} -> ok
    after 500 ->
        exit(Pid, kill),
        error(admitted_post_blocked_by_h3_overload_retry)
    end,
    receive
        {h3_cancelled, 4} -> ok
    after 1000 -> error(overloaded_stream_not_cancelled)
    end,
    receive
        {abandoned, 4} -> ok
    after 1000 -> error(overloaded_stream_not_abandoned)
    end,
    FakeConn ! stop,
    receive
        {'DOWN', MRef, process, Pid, normal} -> ok
    after 2000 -> error(conn_translator_did_not_exit)
    end.

fake_h3_conn_loop(Test) ->
    receive
        {'$gen_call', From, {respond, 4, 503, _Hs, _Body}} ->
            Test ! {overload_attempted, 4},
            gen_statem:reply(From, {error, send_queue_full}),
            fake_h3_conn_loop(Test);
        {'$gen_call', From, {send_response, 4, 503, _Hs}} ->
            Test ! {overload_attempted, 4},
            gen_statem:reply(From, {error, send_queue_full}),
            fake_h3_conn_loop(Test);
        {'$gen_call', From, {respond, 0, Status, _Hs, Body}} ->
            Test ! {h3_responded, 0, Status, Body},
            gen_statem:reply(From, ok),
            fake_h3_conn_loop(Test);
        {'$gen_cast', {cancel_stream, Sid, _Code}} ->
            Test ! {h3_cancelled, Sid},
            fake_h3_conn_loop(Test);
        stop ->
            ok
    end.

await_and_run_preserves_first_event_and_exits_on_guard_down() ->
    Test = self(),
    RunRef = make_ref(),
    Guard = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {Owner1, MRef1} = spawn_monitor(fun() ->
        livery_conn_translator:await_and_run(?TAG, Guard, fun(_Conn) -> error(should_not_run) end)
    end),
    Guard ! stop,
    receive
        {'DOWN', MRef1, process, Owner1, normal} -> ok
    after 1000 -> error(owner_did_not_exit_on_guard_down)
    end,

    Guard2 = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Conn = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    Handler = fun(Req) -> livery_resp:text(200, livery_req:path(Req)) end,
    BuildOpts = fun(H3Conn) ->
        #{
            tag => ?TAG,
            conn => H3Conn,
            adapter => ?MODULE,
            stack => [],
            handler => Handler,
            max_body => infinity,
            config => undefined,
            credit_threshold => 0,
            build_request => fun(StreamId, Method, Path, Headers) ->
                Stream = {Test, RunRef, StreamId},
                Req = #livery_req{
                    protocol = h3,
                    method = Method,
                    scheme = <<"https">>,
                    authority = <<"example.test">>,
                    path = Path,
                    headers = Headers,
                    adapter = ?MODULE,
                    stream = Stream,
                    engine_pid = H3Conn
                },
                {Req, Stream, <<>>}
            end,
            credit => none,
            on_abandoned => none,
            on_goaway => none
        }
    end,
    {Owner2, MRef2} = spawn_monitor(fun() ->
        livery_conn_translator:await_and_run(?TAG, Guard2, BuildOpts)
    end),
    %% First message is already a request (e.g. 0-RTT) followed by a second.
    Owner2 ! {?TAG, Conn, {request, 0, <<"GET">>, <<"/first">>, [], true}},
    Owner2 ! {?TAG, Conn, {request, 4, <<"GET">>, <<"/second">>, [], true}},
    ?assertEqual(<<"/first">>, recv_body(#{run_ref => RunRef}, 0)),
    ?assertEqual(<<"/second">>, recv_body(#{run_ref => RunRef}, 4)),
    Conn ! stop,
    Guard2 ! stop,
    receive
        {'DOWN', MRef2, process, Owner2, normal} -> ok
    after 1000 -> error(owner2_did_not_exit)
    end.

forward_other_delivers_non_http_and_unmatched_events() ->
    Test = self(),
    Handler = fun(Req) ->
        {stream, Reader} = livery_req:body(Req),
        {ok, Body, _} = livery_body:read_all(Reader, 2000),
        livery_resp:text(200, Body)
    end,
    C = start_conn(Handler, #{
        forward_other => Test,
        on_goaway => fun() -> Test ! goaway_cb end
    }),
    Conn = maps:get(conn, C),
    wire(C, {request, 0, <<"POST">>, <<"/http">>, []}),
    wire(C, {data, 0, <<"ok">>, true}),
    %% Non-HTTP and unmatched stream events (e.g. WebTransport streams and
    %% datagrams) must be forwarded; active HTTP stream data must not.
    wire(C, {datagram, 0, <<"dg">>}),
    wire(C, {data, 99, <<"wt-data">>, false}),
    wire(C, {trailers, 99, [{<<"x">>, <<"y">>}]}),
    wire(C, {stream_reset, 99, 0}),
    wire(C, {goaway, 4}),
    wire(C, {closed, normal}),
    ?assertEqual(<<"ok">>, recv_body(C, 0)),
    ?assertEqual(ok, expect_forwarded(Conn, {datagram, 0, <<"dg">>})),
    ?assertEqual(ok, expect_forwarded(Conn, {data, 99, <<"wt-data">>, false})),
    ?assertEqual(ok, expect_forwarded(Conn, {trailers, 99, [{<<"x">>, <<"y">>}]})),
    ?assertEqual(ok, expect_forwarded(Conn, {stream_reset, 99, 0})),
    ?assertEqual(ok, expect_forwarded(Conn, {goaway, 4})),
    ?assertEqual(ok, expect_forwarded(Conn, {closed, normal})),
    receive
        goaway_cb -> ok
    after 1000 -> error(no_goaway_cb)
    end,
    ?assertEqual(
        none,
        receive
            {?TAG, Conn, {data, 0, _, _}} -> leaked
        after 50 -> none
        end
    ),
    close_and_wait(C).

expect_forwarded(Conn, Event) ->
    receive
        {?TAG, Conn, Event} -> ok
    after 1000 -> error({not_forwarded, Event})
    end.

forward_other_request_shape_draining_and_owner_down() ->
    Test = self(),
    %% 1. await_and_run/4 exits when OwnerPid dies before the first wire event.
    Guard = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    EarlyOwner = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    {AwPid, AwRef} = spawn_monitor(fun() ->
        livery_conn_translator:await_and_run(?TAG, Guard, EarlyOwner, fun(_) -> error(never) end)
    end),
    EarlyOwner ! stop,
    receive
        {'DOWN', AwRef, process, AwPid, normal} -> ok
    after 1000 -> error(await_and_run_did_not_exit_on_owner_down)
    end,
    Guard ! stop,

    %% 2. Default 5-tuple request forwarding, draining suppression for
    %% abandoned/overloaded POSTs, release forwarding, and owner-down cleanup.
    Owner = spawn(fun() ->
        Relay = fun Loop() ->
            receive
                stop ->
                    ok;
                Msg ->
                    Test ! {owner_got, Msg},
                    Loop()
            end
        end,
        Relay()
    end),
    livery_req_sup:set_max_concurrent_requests(2),
    Handler = fun(Req) ->
        case livery_req:path(Req) of
            <<"/early">> ->
                livery_resp:text(200, <<"early">>);
            <<"/release">> ->
                ok = livery_translator:release(Req),
                livery_resp:text(200, <<"released">>);
            <<"/hold">> ->
                Test ! holding,
                Tag = livery_req:disconnect_tag(),
                receive
                    {Tag, _, Reason} -> Test ! {hold_disc, Reason}
                after 2000 -> Test ! hold_timeout
                end,
                livery_resp:text(200, <<"held">>)
        end
    end,
    C = start_conn(Handler, #{
        forward_other => Owner,
        on_abandoned => fun(Sid) -> Test ! {abandoned, Sid} end,
        on_owner_down => fun() -> Test ! owner_down_called end
    }),
    Conn = maps:get(conn, C),

    %% Abandoned POST: worker responds without reading body; wait for
    %% on_abandoned (deterministic worker-exit sync), then verify late
    %% body data is dropped rather than leaked to Owner.
    wire(C, {request, 0, <<"POST">>, <<"/early">>, [], false}),
    ?assertEqual(<<"early">>, recv_body(C, 0)),
    receive
        {owner_got, {?TAG, Conn, {request, 0, <<"POST">>, <<"/early">>, []}}} -> ok
    after 1000 -> error(no_5tuple_request_0)
    end,
    receive
        {abandoned, 0} -> ok
    after 1000 -> error(no_abandoned_0)
    end,
    wire(C, {data, 0, <<"late-abandoned">>, true}),

    %% Released stream 4 immediately forwards subsequent stream events to Owner.
    wire(C, {request, 4, <<"POST">>, <<"/release">>, [], false}),
    ?assertEqual(<<"released">>, recv_body(C, 4)),
    receive
        {owner_got, {?TAG, Conn, {request, 4, <<"POST">>, <<"/release">>, []}}} -> ok
    after 1000 -> error(no_5tuple_request_4)
    end,
    wire(C, {data, 4, <<"wt-capsule">>, false}),
    receive
        {owner_got, {?TAG, Conn, {data, 4, <<"wt-capsule">>, false}}} -> ok
    after 1000 -> error(released_stream_not_forwarded)
    end,

    %% Hold two workers to saturate admission (cap = 2), then send an
    %% overloaded POST on stream 16 and verify its late data is also dropped.
    ok = await_in_flight(0, 100),
    wire(C, {request, 8, <<"GET">>, <<"/hold">>, [], true}),
    wire(C, {request, 12, <<"GET">>, <<"/hold">>, [], true}),
    receive
        holding -> ok
    after 1000 -> error(no_hold_1)
    end,
    receive
        holding -> ok
    after 1000 -> error(no_hold_2)
    end,
    wire(C, {request, 16, <<"POST">>, <<"/shed">>, [], false}),
    ?assertEqual(503, recv_status(C, 16)),
    wire(C, {data, 16, <<"late-overloaded">>, true}),

    %% Killing Owner triggers on_owner_down and disconnects held workers.
    Owner ! stop,
    receive
        owner_down_called -> ok
    after 1000 -> error(on_owner_down_not_called)
    end,
    receive
        {hold_disc, {connection_closed, owner_down}} -> ok
    after 1000 -> error(no_hold_disc_1)
    end,
    receive
        {hold_disc, {connection_closed, owner_down}} -> ok
    after 1000 -> error(no_hold_disc_2)
    end,
    %% Neither abandoned stream 0 nor overloaded stream 16 leaked data to Owner.
    ?assertEqual(
        none,
        receive
            {owner_got, {?TAG, Conn, {data, Sid, _, _}}} when Sid =:= 0; Sid =:= 16 -> {leaked, Sid}
        after 50 -> none
        end
    ),
    close_and_wait(C),

    %% 3. Opt-in 6-tuple request forwarding.
    C2 = start_conn(fun(_) -> livery_resp:text(200, <<"ok">>) end, #{
        forward_other => Test,
        forward_request_end_stream => true
    }),
    Conn2 = maps:get(conn, C2),
    wire(C2, {request, 0, <<"GET">>, <<"/six">>, [], true}),
    ?assertEqual(<<"ok">>, recv_body(C2, 0)),
    ?assertEqual(ok, expect_forwarded(Conn2, {request, 0, <<"GET">>, <<"/six">>, [], true})),
    close_and_wait(C2).

stop_sending_fires_disconnect_without_ending_request_body() ->
    Test = self(),
    Handler = fun(Req) ->
        Path = livery_req:path(Req),
        ok = livery_req:on_disconnect(Req, fun() -> Test ! {cb, Path} end),
        Test ! {ready, Path},
        Tag = livery_req:disconnect_tag(),
        receive
            {Tag, _, Reason} -> Test ! {disc_msg, Path, Reason}
        after 1000 -> Test ! {disc_timeout, Path}
        end,
        {stream, Reader} = livery_req:body(Req),
        Res = livery_body:read_all(Reader, 1000),
        Test ! {body_result, Path, Res},
        livery_resp:text(200, <<"done">>)
    end,
    C = start_conn(Handler, #{forward_other => Test}),
    Conn = maps:get(conn, C),

    %% Stream 0: STOP_SENDING fires disconnect, but incoming request body
    %% continues arriving and completes normally.
    wire(C, {request, 0, <<"POST">>, <<"/keep-reading">>, [], false}),
    receive
        {ready, <<"/keep-reading">>} -> ok
    after 1000 -> error(not_ready_0)
    end,
    wire(C, {stop_sending, 0, 16#10c}),
    receive
        {disc_msg, <<"/keep-reading">>, {stop_sending, 16#10c}} -> ok
    after 1000 -> error(no_stop_sending_disc_0)
    end,
    receive
        {cb, <<"/keep-reading">>} -> ok
    after 1000 -> error(no_stop_sending_cb_0)
    end,
    wire(C, {data, 0, <<"still-coming">>, true}),
    receive
        {body_result, <<"/keep-reading">>, {ok, <<"still-coming">>, _}} -> ok
    after 1000 -> error(body_not_preserved_after_stop_sending)
    end,

    %% Stream 4: STOP_SENDING followed by stream_reset fires disconnect
    %% callbacks exactly once while stream_reset still terminates the body.
    wire(C, {request, 4, <<"POST">>, <<"/then-reset">>, [], false}),
    receive
        {ready, <<"/then-reset">>} -> ok
    after 1000 -> error(not_ready_4)
    end,
    wire(C, {stop_sending, 4, 16#10c}),
    receive
        {disc_msg, <<"/then-reset">>, {stop_sending, 16#10c}} -> ok
    after 1000 -> error(no_stop_sending_disc_4)
    end,
    receive
        {cb, <<"/then-reset">>} -> ok
    after 1000 -> error(no_stop_sending_cb_4)
    end,
    wire(C, {stream_reset, 4, 16#10c}),
    receive
        {body_result, <<"/then-reset">>, {error, {client_reset, 16#10c}, _}} -> ok
    after 1000 -> error(reset_did_not_end_body)
    end,
    ?assertEqual(
        none,
        receive
            {cb, <<"/then-reset">>} -> duplicate_cb
        after 50 -> none
        end
    ),

    %% Active stream STOP_SENDING is not forwarded to forward_other, while
    %% unmatched stream STOP_SENDING is forwarded.
    wire(C, {stop_sending, 99, 16#10c}),
    ?assertEqual(ok, expect_forwarded(Conn, {stop_sending, 99, 16#10c})),
    ?assertEqual(
        none,
        receive
            {?TAG, Conn, {stop_sending, 0, _}} -> leaked
        after 50 -> none
        end
    ),
    close_and_wait(C).

connection_close_unblocks_infinity_body_read_and_livery_timeout() ->
    Test = self(),
    Handler = fun(Req) ->
        Path = livery_req:path(Req),
        ok = livery_req:on_disconnect(Req, fun() -> Test ! {cb, Path} end),
        {stream, Reader} = livery_req:body(Req),
        case Path of
            <<"/open">> ->
                Test ! open_ready,
                Res = livery_body:read(Reader, infinity),
                Test ! {body_res, Path, Res},
                livery_resp:empty(499);
            <<"/done">> ->
                Test ! {done_ready, self()},
                receive
                    go_done -> ok
                after 2000 -> ok
                end,
                Res = livery_body:read_all(Reader, infinity),
                Test ! {body_res, Path, Res},
                livery_resp:empty(200);
            <<"/over">> ->
                Test ! {over_ready, self()},
                receive
                    go_over -> ok
                after 2000 -> ok
                end,
                Res = livery_body:read_all(Reader, infinity),
                Test ! {body_res, Path, Res},
                livery_resp:empty(413)
        end
    end,
    C = start_conn(Handler, #{
        max_body => 4,
        stack => [{livery_timeout, #{after_ms => 10000}}]
    }),
    wire(C, {request, 1, <<"POST">>, <<"/open">>, [], false}),
    wire(C, {request, 3, <<"POST">>, <<"/done">>, [], false}),
    wire(C, {request, 5, <<"POST">>, <<"/over">>, [], false}),
    receive
        open_ready -> ok
    after 1000 -> error(open_not_ready)
    end,
    DonePid =
        receive
            {done_ready, P3} -> P3
        after 1000 -> error(done_not_ready)
        end,
    OverPid =
        receive
            {over_ready, P5} -> P5
        after 1000 -> error(over_not_ready)
        end,
    wire(C, {data, 3, <<"ok">>, true}),
    wire(C, {data, 5, <<"12345">>, false}),
    %% Close the connection while /open is blocked in read/2 with infinity.
    wire(C, {closed, peer_closed}),
    receive
        {body_res, <<"/open">>, {error, {client_reset, {connection_closed, peer_closed}}, _}} ->
            ok;
        {body_res, <<"/open">>, Other} ->
            error({unexpected_open_res, Other})
    after 1000 ->
        DonePid ! go_done,
        OverPid ! go_over,
        exit(maps:get(pid, C), kill),
        error(open_body_read_infinity_hung_on_conn_close)
    end,
    receive
        {cb, <<"/open">>} -> ok
    after 1000 -> error(no_open_cb)
    end,
    ?assertEqual(
        none,
        receive
            {cb, <<"/open">>} -> dup
        after 50 -> none
        end
    ),
    %% Completed and oversized streams keep their terminal semantics even
    %% after the connection closed.
    DonePid ! go_done,
    OverPid ! go_over,
    receive
        {body_res, <<"/done">>, {ok, <<"ok">>, _}} -> ok;
        {body_res, <<"/done">>, BadDone} -> error({unexpected_done_res, BadDone})
    after 1000 -> error(no_done_res)
    end,
    receive
        {body_res, <<"/over">>, {error, body_too_large, _}} -> ok;
        {body_res, <<"/over">>, BadOver} -> error({unexpected_over_res, BadOver})
    after 1000 -> error(no_over_res)
    end,
    close_and_wait(C).

concurrent_multiplexed_uploads_with_one_stream_reset() ->
    Test = self(),
    Handler = fun(Req) ->
        Path = livery_req:path(Req),
        ok = livery_req:on_disconnect(Req, fun() -> Test ! {disc_cb, Path} end),
        {stream, Reader} = livery_req:body(Req),
        case livery_body:read_all(Reader, 2000) of
            {ok, Body, R1} ->
                Test ! {completed, Path, Body, livery_body:trailers(R1)},
                livery_resp:text(200, Body);
            {error, Reason, _} ->
                Test ! {errored, Path, Reason},
                livery_resp:empty(499)
        end
    end,
    C = start_conn(Handler),
    wire(C, {request, 1, <<"POST">>, <<"/s1">>, [], false}),
    wire(C, {request, 3, <<"POST">>, <<"/s3">>, [], false}),
    wire(C, {request, 5, <<"POST">>, <<"/s5">>, [], false}),
    wire(C, {data, 1, <<"a1-">>, false}),
    wire(C, {data, 3, <<"b1-">>, false}),
    wire(C, {data, 5, <<"c1-">>, false}),
    %% Reset stream 1 mid-upload while streams 3 and 5 continue.
    wire(C, {stream_reset, 1, cancel}),
    wire(C, {data, 3, <<"b2">>, false}),
    wire(C, {trailers, 3, [{<<"x-s3">>, <<"ok">>}]}),
    wire(C, {data, 5, <<"c2">>, true}),
    receive
        {errored, <<"/s1">>, {client_reset, cancel}} -> ok
    after 1000 -> error(s1_not_reset)
    end,
    receive
        {disc_cb, <<"/s1">>} -> ok
    after 1000 -> error(s1_no_disc_cb)
    end,
    receive
        {completed, <<"/s3">>, <<"b1-b2">>, [{<<"x-s3">>, <<"ok">>}]} -> ok
    after 1000 -> error(s3_not_completed)
    end,
    receive
        {completed, <<"/s5">>, <<"c1-c2">>, undefined} -> ok
    after 1000 -> error(s5_not_completed)
    end,
    ?assertEqual(<<"b1-b2">>, recv_body(C, 3)),
    ?assertEqual(<<"c1-c2">>, recv_body(C, 5)),
    ?assertEqual(
        none,
        receive
            {disc_cb, P} when P =:= <<"/s3">>; P =:= <<"/s5">> -> {unexpected_disc, P}
        after 50 -> none
        end
    ),
    close_and_wait(C).

admission_refusal_during_active_uploads() ->
    Test = self(),
    livery_req_sup:set_max_concurrent_requests(2),
    Handler = fun(Req) ->
        Path = livery_req:path(Req),
        Test ! {started, Path},
        {stream, Reader} = livery_req:body(Req),
        {ok, Body, _} = livery_body:read_all(Reader, 2000),
        livery_resp:text(200, Body)
    end,
    C = start_conn(Handler, #{
        credit_threshold => 4,
        credit => fun(Sid, N) -> Test ! {credit, Sid, N} end,
        on_abandoned => fun(Sid) -> Test ! {abandoned, Sid} end
    }),
    wire(C, {request, 1, <<"POST">>, <<"/u1">>, [], false}),
    wire(C, {request, 3, <<"POST">>, <<"/u2">>, [], false}),
    receive
        {started, <<"/u1">>} -> ok
    after 1000 -> error(u1_not_started)
    end,
    receive
        {started, <<"/u2">>} -> ok
    after 1000 -> error(u2_not_started)
    end,
    %% Third upload arrives at the cap: refused with 503 and stopped.
    wire(C, {request, 5, <<"POST">>, <<"/u3">>, [], false}),
    ?assertEqual(503, recv_status(C, 5)),
    receive
        {abandoned, 5} -> ok
    after 1000 -> error(u3_not_abandoned)
    end,
    %% Active uploads keep receiving chunks, returning credit, and finishing.
    wire(C, {data, 1, <<"abcd">>, false}),
    wire(C, {data, 3, <<"wxyz">>, false}),
    receive
        {credit, 1, 4} -> ok
    after 1000 -> error(no_credit_1)
    end,
    receive
        {credit, 3, 4} -> ok
    after 1000 -> error(no_credit_3)
    end,
    wire(C, {data, 1, <<"!">>, true}),
    wire(C, {data, 3, <<"?">>, true}),
    ?assertEqual(<<"abcd!">>, recv_body(C, 1)),
    ?assertEqual(<<"wxyz?">>, recv_body(C, 3)),
    close_and_wait(C).

draining_order_stays_bounded_under_steady_churn() ->
    Test = self(),
    Owner = spawn_link(fun() -> drain_probe_owner(Test, 0) end),
    Handler = fun(_Req) -> livery_resp:text(200, <<"fast">>) end,
    C = start_conn(Handler, #{
        forward_other => Owner,
        on_abandoned => fun(Sid) -> Test ! {abandoned, Sid} end
    }),
    #{pid := Translator} = C,
    %% Phase 1: 2,000 sequential abandoned-then-finished streams. map_size
    %% never exceeds 1, so draining_order must not retain dead entries.
    abandon_and_finish_many(C, 1, 2000),
    Mem1 = sync_and_memory(C, Owner, Translator),
    ?assert(Mem1 < 32768),
    %% Phase 2: pin stream 0 open (never sends FIN), then churn 3,000 more
    %% abandoned-then-finished streams behind it. Compaction must keep the
    %% queue bounded while preserving stream 0 in the draining set.
    wire(C, {request, 0, <<"POST">>, <<"/pin">>, [], false}),
    receive
        {abandoned, 0} -> ok
    after 1000 -> error(pin_not_abandoned)
    end,
    abandon_and_finish_many(C, 2001, 5000),
    Mem2 = sync_and_memory(C, Owner, Translator),
    ?assert(Mem2 < 32768),
    %% Stream 0 is still tracked and drops trailing chunks; unrelated events
    %% still reach Owner.
    wire(C, {data, 0, <<"late">>, true}),
    Owner ! {get_data_leaks, Test},
    receive
        {data_leaks, Leaks} -> ?assertEqual(0, Leaks)
    after 1000 -> error(no_leak_count)
    end,
    close_and_wait(C),
    unlink(Owner),
    exit(Owner, kill).

abandon_and_finish_many(C, From, To) ->
    lists:foreach(
        fun(I) ->
            Sid = I * 4,
            wire(C, {request, Sid, <<"POST">>, <<"/x">>, [], false}),
            receive
                {abandoned, Sid} -> ok
            after 2000 -> error({not_abandoned, Sid})
            end,
            wire(C, {data, Sid, <<"tail">>, true})
        end,
        lists:seq(From, To)
    ).

sync_and_memory(C, _Owner, Translator) ->
    SyncRef = make_ref(),
    wire(C, {sync_probe, SyncRef}),
    receive
        {sync_ack, SyncRef} -> ok
    after 2000 -> error(sync_timeout)
    end,
    erlang:garbage_collect(Translator),
    {memory, Mem} = process_info(Translator, memory),
    Mem.

drain_probe_owner(Test, DataLeaks) ->
    receive
        {?TAG, _, {data, _, _, _}} ->
            drain_probe_owner(Test, DataLeaks + 1);
        {?TAG, _, {sync_probe, Ref}} ->
            Test ! {sync_ack, Ref},
            drain_probe_owner(Test, DataLeaks);
        {get_data_leaks, From} ->
            From ! {data_leaks, DataLeaks},
            drain_probe_owner(Test, DataLeaks);
        _ ->
            drain_probe_owner(Test, DataLeaks)
    end.

overload_skips_build_request_when_build_stream_provided() ->
    Test = self(),
    livery_req_sup:set_max_concurrent_requests(1),
    Handler = fun(_Req) ->
        Test ! {entered, self()},
        receive
            release -> livery_resp:text(200, <<"ok">>)
        after 2000 -> livery_resp:text(500, <<"timeout">>)
        end
    end,
    Built = atomics:new(1, []),
    C = start_conn(Handler, #{
        on_abandoned => fun(Sid) -> Test ! {abandoned, Sid} end,
        build_stream => fun(Sid) -> {Test, override_stream, Sid} end,
        build_request => fun(Sid, Method, Path, Headers) ->
            atomics:add(Built, 1, 1),
            Stream = {Test, override_stream, Sid},
            Req = livery_req:new(#{
                method => Method,
                path => Path,
                headers => Headers,
                adapter => ?MODULE,
                stream => Stream
            }),
            {Req, Stream, <<>>}
        end
    }),
    wire(C, {request, 1, <<"GET">>, <<"/first">>, [], true}),
    Worker =
        receive
            {entered, W} -> W
        after 1000 -> error(first_never_entered)
        end,
    ?assertEqual(1, atomics:get(Built, 1)),
    %% Refused while at capacity: both get 503 via build_stream without
    %% invoking build_request; stream 5 (EndStream=false) is also abandoned.
    wire(C, {request, 3, <<"GET">>, <<"/shed1">>, [], true}),
    wire(C, {request, 5, <<"POST">>, <<"/shed2">>, [], false}),
    receive
        {sent_headers, override_stream, 3, 503, _, #{end_stream := true, retry := false}} -> ok
    after 1000 -> error(no_503_for_3)
    end,
    receive
        {sent_headers, override_stream, 5, 503, _, #{end_stream := true, retry := false}} -> ok
    after 1000 -> error(no_503_for_5)
    end,
    receive
        {abandoned, 5} -> ok
    after 1000 -> error(no_abandoned_5)
    end,
    ?assertEqual(1, atomics:get(Built, 1)),
    Worker ! release,
    receive
        {sent_data, override_stream, 1, <<"ok">>, #{end_stream := true}} -> ok
    after 1000 -> error(no_ok_for_1)
    end,
    close_and_wait(C).

peer_updates_on_peer_address_changed_event() ->
    Test = self(),
    Owner = spawn_link(fun() ->
        Loop = fun F() ->
            receive
                {?TAG, _, {peer_address_changed, _, _} = Ev} ->
                    Test ! {owner_event, Ev},
                    F();
                _ ->
                    F()
            end
        end,
        Loop()
    end),
    Handler = fun(Req) ->
        {_, Port} = livery_req:peer(Req),
        livery_resp:text(200, integer_to_binary(Port))
    end,
    Addr1 = {{127, 0, 0, 1}, 40001},
    Addr2 = {{127, 0, 0, 1}, 40002},
    C = start_conn(Handler, #{peer => Addr1, forward_other => Owner}),
    wire(C, {request, 1, <<"GET">>, <<"/1">>, [], true}),
    ?assertEqual(<<"40001">>, recv_body(C, 1)),
    wire(C, {peer_address_changed, Addr1, Addr2}),
    wire(C, {request, 3, <<"GET">>, <<"/2">>, [], true}),
    ?assertEqual(<<"40002">>, recv_body(C, 3)),
    receive
        {owner_event, {peer_address_changed, Addr1, Addr2}} -> ok
    after 1000 -> error(owner_missed_migration)
    end,
    %% Validation rollback reverts peer back to Addr1.
    wire(C, {peer_address_changed, Addr2, Addr1}),
    wire(C, {request, 5, <<"GET">>, <<"/3">>, [], true}),
    ?assertEqual(<<"40001">>, recv_body(C, 5)),
    close_and_wait(C),
    unlink(Owner),
    exit(Owner, kill).

recv_body(#{run_ref := RunRef}, StreamId) ->
    receive
        {sent_data, RunRef, StreamId, Bin, _} -> Bin
    after 2000 -> error({no_body, StreamId})
    end.

recv_status(#{run_ref := RunRef}, StreamId) ->
    receive
        {sent_headers, RunRef, StreamId, Status, _, _} -> Status
    after 2000 -> error({no_headers, StreamId})
    end.

await_in_flight(Expected, 0) ->
    ?assertEqual(Expected, livery_req_sup:in_flight()),
    ok;
await_in_flight(Expected, Tries) ->
    case livery_req_sup:in_flight() of
        Expected ->
            ok;
        _ ->
            timer:sleep(10),
            await_in_flight(Expected, Tries - 1)
    end.
