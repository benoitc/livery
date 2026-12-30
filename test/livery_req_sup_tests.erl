%% @doc The per-request supervisor caps concurrent workers so a flood
%% cannot exhaust the process table.
-module(livery_req_sup_tests).
-compile([export_all, nowarn_export_all]).

-include("livery.hrl").
-include_lib("eunit/include/eunit.hrl").

overload_rejects_past_cap_test() ->
    {ok, _} = application:ensure_all_started(livery),
    %% The cap is cached in persistent_term at startup, so drive it
    %% through the runtime setter rather than the app env.
    ok = livery_req_sup:set_max_concurrent_requests(1),
    try
        Test = self(),
        Handler = fun(_Req) ->
            Test ! ready,
            receive
                stop -> ok
            end
        end,
        Args = #{
            adapter => livery_test_adapter,
            stream => undefined,
            req => livery_req:new(#{method => <<"GET">>, path => <<"/">>}),
            stack => [],
            handler => Handler
        },
        {ok, W1} = livery_req_sup:start_request(Args),
        receive
            ready -> ok
        after 5000 -> error(worker_never_ran)
        end,
        ?assertEqual({error, overload}, livery_req_sup:start_request(Args)),
        exit(W1, kill),
        wait_in_flight(0, 500)
    after
        livery_req_sup:set_max_concurrent_requests(10000)
    end.

try_admit_and_spawn_admitted_test() ->
    {ok, _} = application:ensure_all_started(livery),
    ok = livery_req_sup:set_max_concurrent_requests(1),
    try
        Test = self(),
        Args = #{
            adapter => livery_test_adapter,
            stream => undefined,
            req => livery_req:new(#{method => <<"GET">>, path => <<"/">>}),
            stack => [],
            handler => fun(_Req) ->
                Test ! ready,
                receive
                    stop -> #livery_resp{status = 200, body = taken_over}
                end
            end
        },
        %% Checking admission does not increment in_flight until spawn_admitted/2.
        {ok, Permit} = livery_req_sup:try_admit(),
        ?assertEqual(0, livery_req_sup:in_flight()),
        W1 = livery_req_sup:spawn_admitted(Permit, Args),
        receive
            ready -> ok
        after 5000 -> error(worker_never_ran)
        end,
        ?assertEqual({error, overload}, livery_req_sup:try_admit()),
        W1 ! stop,
        wait_in_flight(0, 500)
    after
        livery_req_sup:set_max_concurrent_requests(10000)
    end.

%% Concurrent workers spread across monitor shards (both normal exits
%% and external kills) must all decrement the in-flight counter back to 0.
sharded_accounting_returns_to_zero_test() ->
    {ok, _} = application:ensure_all_started(livery),
    Test = self(),
    NormalArgs = #{
        adapter => livery_test_adapter,
        stream => undefined,
        req => livery_req:new(#{method => <<"GET">>, path => <<"/">>}),
        stack => [],
        handler => fun(_Req) -> #livery_resp{status = 200, body = taken_over} end
    },
    BlockingArgs = NormalArgs#{
        handler => fun(_Req) ->
            Test ! {blocked, self()},
            receive
                stop -> #livery_resp{status = 200, body = taken_over}
            end
        end
    },
    NormalPids = [
        begin
            {ok, P} = livery_req_sup:start_request(NormalArgs),
            P
        end
     || _ <- lists:seq(1, 32)
    ],
    KillPids = [
        begin
            {ok, P} = livery_req_sup:start_request(BlockingArgs),
            P
        end
     || _ <- lists:seq(1, 32)
    ],
    ?assertEqual(32, length(NormalPids)),
    lists:foreach(
        fun(_) ->
            receive
                {blocked, P} -> exit(P, kill)
            after 5000 -> error(worker_never_started)
            end
        end,
        KillPids
    ),
    wait_in_flight(0, 2000).

wait_in_flight(Target, TimeoutMs) when TimeoutMs =< 0 ->
    ?assertEqual(Target, livery_req_sup:in_flight());
wait_in_flight(Target, TimeoutMs) ->
    case livery_req_sup:in_flight() of
        Target ->
            ok;
        _ ->
            timer:sleep(5),
            wait_in_flight(Target, TimeoutMs - 5)
    end.
