-module(livery_send_retry_tests).

-include_lib("eunit/include/eunit.hrl").

deadline(Ms) ->
    erlang:monotonic_time(millisecond) + Ms.

%% Returns send_queue_full N times, then ok.
flaky(N) ->
    Counter = counters:new(1, []),
    Send = fun() ->
        case counters:get(Counter, 1) < N of
            true ->
                counters:add(Counter, 1, 1),
                {error, send_queue_full};
            false ->
                ok
        end
    end,
    {Send, Counter}.

succeeds_after_backpressure_test() ->
    {Send, Counter} = flaky(5),
    ?assertEqual(ok, livery_send_retry:run(Send, deadline(5000))),
    ?assertEqual(5, counters:get(Counter, 1)).

times_out_test() ->
    Send = fun() -> {error, send_queue_full} end,
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual({error, send_timeout}, livery_send_retry:run(Send, deadline(100))),
    ?assert(erlang:monotonic_time(millisecond) - T0 >= 100).

other_error_not_retried_test() ->
    Counter = counters:new(1, []),
    Send = fun() ->
        counters:add(Counter, 1, 1),
        {error, closed}
    end,
    ?assertEqual({error, closed}, livery_send_retry:run(Send, deadline(5000))),
    ?assertEqual(1, counters:get(Counter, 1)).

%% Coalesced H3 send_full/5 where quic_h3:respond/5 buffered headers before
%% hitting send_queue_full: retries flush via quic_h3:send_data/4 until ok.
h3_send_full_retries_pending_headers_after_send_queue_full_test() ->
    Self = self(),
    FakeConn = spawn_link(fun() ->
        scripted_h3_conn(Self, [
            {{respond, 0, 200, [{<<"x-a">>, <<"1">>}], <<"body">>}, {error, send_queue_full}},
            {{send_data, 0, <<"body">>, true}, {error, send_queue_full}},
            {{send_data, 0, <<"body">>, true}, ok}
        ])
    end),
    ?assertEqual(
        ok,
        livery_h3:send_full({FakeConn, 0}, 200, [{<<"x-a">>, <<"1">>}], <<"body">>, #{})
    ),
    receive
        {script_done, FakeConn} -> ok
    after 1000 -> error(script_incomplete)
    end.

%% Coalesced H3 send_full/5 where quic_h3:respond/5 refused before committing
%% headers: send_data/4 replies {error, no_final_response}, and retry_respond
%% falls back to send_response/4 + send_data/4 with retry on each step.
h3_send_full_falls_back_on_no_final_response_test() ->
    Self = self(),
    FakeConn = spawn_link(fun() ->
        scripted_h3_conn(Self, [
            {{respond, 4, 200, [{<<"x-b">>, <<"2">>}], <<"payload">>}, {error, send_queue_full}},
            {{send_data, 4, <<"payload">>, true}, {error, no_final_response}},
            {{send_response, 4, 200, [{<<"x-b">>, <<"2">>}]}, {error, send_queue_full}},
            {{send_response, 4, 200, [{<<"x-b">>, <<"2">>}]}, ok},
            {{send_data, 4, <<"payload">>, true}, ok}
        ])
    end),
    ?assertEqual(
        ok,
        livery_h3:send_full({FakeConn, 4}, 200, [{<<"x-b">>, <<"2">>}], <<"payload">>, #{})
    ),
    receive
        {script_done, FakeConn} -> ok
    after 1000 -> error(script_incomplete)
    end.

%% Non-retrying send_full/5 (retry => false) cancels the stream immediately
%% on send_queue_full without sleeping.
h3_send_full_no_retry_cancels_on_send_queue_full_test() ->
    Self = self(),
    FakeConn = spawn_link(fun() ->
        scripted_h3_conn(Self, [
            {{respond, 8, 503, [], <<>>}, {error, send_queue_full}},
            {cast_cancel, 8}
        ])
    end),
    ?assertEqual(
        {error, send_queue_full},
        livery_h3:send_full({FakeConn, 8}, 503, [], <<>>, #{retry => false})
    ),
    receive
        {script_done, FakeConn} -> ok
    after 1000 -> error(script_incomplete)
    end.

scripted_h3_conn(Owner, []) ->
    Owner ! {script_done, self()};
scripted_h3_conn(Owner, [{cast_cancel, Sid} | Rest]) ->
    receive
        {'$gen_cast', {cancel_stream, Sid, _Code}} ->
            scripted_h3_conn(Owner, Rest)
    after 2000 -> error({expected_cancel, Sid})
    end;
scripted_h3_conn(Owner, [{ExpectedCall, Reply} | Rest]) ->
    receive
        {'$gen_call', From, ExpectedCall} ->
            gen_statem:reply(From, Reply),
            scripted_h3_conn(Owner, Rest);
        {'$gen_call', _From, Other} ->
            error({unexpected_call, Other, expected, ExpectedCall})
    after 2000 -> error({expected_call_timeout, ExpectedCall})
    end.
