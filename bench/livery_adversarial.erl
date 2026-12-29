-module(livery_adversarial).
-moduledoc """
Adversarial workload and resource-bounds benchmark harness for Livery.

Measures how Livery behaves when steady, well-behaved client traffic runs
concurrently alongside pathological or boundary-testing traffic: slow
headers, slow uploads, oversized bodies, stalled readers, rapid
disconnects, malformed/flood frames, noisy/crashing neighbors, and
concurrency spikes.

Runs a quiet baseline first, then runs each scenario concurrently with
steady good-client traffic and reports:

- Good-client `requests`, `errors` (must be 0), `rps`, `p50_us`, `p99_us`,
  and `p99_ratio` against the quiet baseline.
- Server resource bounds: `peak_memory_mb`, `peak_binary_mb`,
  `peak_processes`, optional OS `peak_rss_mb`, post-drain `in_flight`
  (`livery_drain:in_flight/0`, must return to 0), and `leaked_processes`.
- `verdict` (`pass | fail`) and `reasons`.

Supports both in-VM runs (`run/0,1`, `run_all/0,1`) and out-of-process
runs (`serve/3` + `run_external/1`, driven by `bench/adversarial.sh` with
OS RSS sampling via `ps`). Persist structured stats with `save/2` and
check regressions against a saved baseline with `compare/2`.
""".

-export([
    run/0,
    run/1,
    run_all/0,
    run_all/1,
    report/1,
    save/2,
    load/1,
    compare/2,
    serve/3,
    run_external/1,
    merge_files/2
]).

-define(OVERSIZED_CAP, 65536).
-define(OVERSIZED_BODY_SIZE, 524288).
-define(SLOW_UPLOAD_TOTAL, 4194304).
-define(SLOW_UPLOAD_CHUNK, 65536).
-define(SLOW_UPLOAD_STEP_BYTES, 16384).
-define(SLOW_UPLOAD_STEP_MS, 20).
-define(SHED_LIMIT, 16).
-define(DEFAULT_DURATION_MS, 3000).
-define(DEFAULT_GOOD_CONNS, 16).
-define(DEFAULT_DRAIN_TIMEOUT_MS, 5000).

%% Atomics indices for server-side telemetry counters.
-define(CNT_CANCELS, 1).
-define(CNT_MAX_MAILBOX, 2).

%% HTTP/2 raw wire constants (RFC 9113).
-define(H2_PREFACE, <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n">>).
-define(H2_FRAME_HEADERS, 1).
-define(H2_FRAME_RST_STREAM, 3).
-define(H2_FRAME_SETTINGS, 4).
-define(H2_FRAME_PING, 6).
-define(H2_FRAME_GOAWAY, 7).
-define(H2_FRAME_CONTINUATION, 9).
-define(H2_FLAG_END_STREAM, 1).
-define(H2_FLAG_ACK, 1).
-define(H2_FLAG_END_HEADERS, 4).
-define(H2_ERR_CANCEL, 8).
-define(H2_ERR_ENHANCE_YOUR_CALM, 11).

%%====================================================================
%% Public API
%%====================================================================

-doc "Run all adversarial scenarios on HTTP/1.1 with default options.".
run() ->
    run(#{}).

-doc """
Run adversarial scenarios in-VM for a single protocol.

Options:
- `protocol`: `h1` (default) | `h2` | `h2tls`
- `scenario`: `all` (default) or one scenario atom
- `scenarios`: explicit list of scenario atoms
- `duration_ms`: per-scenario duration (default 3000)
- `baseline_ms`: quiet baseline duration (default `min(duration_ms, 1500)`)
- `warmup_ms`: warmup duration (default 300)
- `good_connections`: steady good-client worker count (default 16)
- `drain_timeout_ms`: max wait for `in_flight` to return to 0 (default 5000)
- `quiet`: suppress printed table when `true` (default `false`)
- `out`: optional file path (`.json` or `.term`) to save structured stats
""".
run(Opts) when is_map(Opts) ->
    Protocol = maps:get(protocol, Opts, h1),
    run_protocols([Protocol], Opts).

-doc "Run all adversarial scenarios across HTTP/1.1 and HTTP/2 (h2c).".
run_all() ->
    run_all(#{}).

-doc "Run all adversarial scenarios across `protocols` (default `[h1, h2]`).".
run_all(Opts) when is_map(Opts) ->
    Protocols = maps:get(protocols, Opts, [h1, h2]),
    run_protocols(Protocols, Opts).

-doc """
Start an adversarial server listener and telemetry control channel, then
block until `stop` is received. Used by `bench/adversarial.sh` to isolate
the server in its own BEAM VM.

`PortOrOpts` may be an integer `ControlPort` or an options map with
`control_port`, `max_body`, `shed_limit`, `request_timeout`, `idle_timeout`.
""".
serve(Protocol, Port, ControlPort) when is_integer(ControlPort) ->
    serve(Protocol, Port, #{control_port => ControlPort});
serve(Protocol, Port, Opts) when is_map(Opts) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = ensure_proto_started(Protocol),
    OldLevel = silence_handler_crash_logs(),
    try
        Counters = new_counters(),
        {ok, Listener} = start_listener(Protocol, Port, Counters, Opts),
        ActualPort = listener_port(Protocol, Listener),
        ControlPort = maps:get(control_port, Opts, 0),
        {ok, CtrlPid, ActualCtrlPort} = start_control_server(ControlPort, Counters),
        OsPid = os:getpid(),
        io:format(
            "READY ~p ~p ~p ~s~n",
            [Protocol, ActualPort, ActualCtrlPort, OsPid]
        ),
        receive
            stop -> ok
        end,
        stop_control_server(CtrlPid),
        stop_listener(Protocol, Listener),
        ok
    after
        restore_logger_level(OldLevel)
    end.

-doc """
Drive adversarial scenarios against an externally running server.

Required option: `port`. Optional: `host` (default `"127.0.0.1"`),
`protocol` (`h1` | `h2` | `h2tls`, default `h1`), `control_port`
(for BEAM-internal memory/process/in-flight telemetry), `server_os_pid`
(for OS RSS sampling via `ps`), `scenario`, `scenarios`, `duration_ms`,
`baseline_ms`, `warmup_ms`, `good_connections`, `drain_timeout_ms`,
`quiet`, `out`.
""".
run_external(Opts) when is_map(Opts) ->
    Protocol = maps:get(protocol, Opts, h1),
    Host = maps:get(host, Opts, "127.0.0.1"),
    Port = maps:get(port, Opts),
    CtrlPort = maps:get(control_port, Opts, undefined),
    ServerOsPid = maps:get(server_os_pid, Opts, undefined),
    {ok, _} = ensure_client_started(Protocol),
    Scenarios = resolve_scenarios(Protocol, Opts),
    Target = #{
        mode => external,
        protocol => Protocol,
        host => Host,
        port => Port,
        control_port => CtrlPort,
        server_os_pid => normalize_os_pid(ServerOsPid, Host, CtrlPort)
    },
    {Baseline, ScenarioResults} = run_protocol_target(Target, Scenarios, Opts),
    Result = build_result(external, Opts, #{Protocol => Baseline}, ScenarioResults),
    maybe_report(Result, Opts),
    maybe_save(Result, Opts),
    Result.

-doc """
Save a structured result map to `Path`.

Paths ending in `.json` are written as JSON; all other paths are written
as an Erlang term readable by `file:consult/1` and `load/1`.
""".
save(Path, Result) when is_map(Result) ->
    PathStr = to_string(Path),
    ok = filelib:ensure_dir(PathStr),
    Content =
        case is_json_path(PathStr) of
            true -> encode_json(Result);
            false -> io_lib:format("~tp.~n", [Result])
        end,
    case file:write_file(PathStr, Content) of
        ok -> {ok, PathStr};
        {error, _} = Err -> Err
    end.

-doc "Load a saved result map from a `.json` or Erlang term file.".
load(Path) ->
    PathStr = to_string(Path),
    case is_json_path(PathStr) of
        true ->
            case file:read_file(PathStr) of
                {ok, Bin} -> {ok, normalize_decoded_json(json:decode(Bin))};
                {error, _} = Err -> Err
            end;
        false ->
            case file:consult(PathStr) of
                {ok, [Term | _]} -> {ok, Term};
                {ok, []} -> {error, empty_file};
                {error, _} = Err -> Err
            end
    end.

-doc """
Merge multiple saved result files into a single combined result file.
Used by `bench/adversarial.sh` when combining separate per-protocol runs.
""".
merge_files(InputPaths, OutPath) ->
    Loaded = [
        begin
            {ok, R} = load(P),
            R
        end
     || P <- InputPaths
    ],
    Merged = merge_results(Loaded),
    {ok, _} = save(OutPath, Merged),
    {ok, Merged}.

-doc """
Compare a current run against a saved baseline (maps or file paths).

Returns `{ok, Detail}` when no regression is detected, or
`{regressed, Detail}` when any scenario fails, regresses in p99 latency
(>25% and >500 us), drops in throughput (>20%), or grows significantly in
peak memory (>50% and >16 MB).
""".
compare(BaselineInput, CurrentInput) ->
    Baseline = resolve_result(BaselineInput),
    Current = resolve_result(CurrentInput),
    BaseIndex = index_scenarios(maps:get(scenarios, Baseline, [])),
    CurrList = maps:get(scenarios, Current, []),
    {Rows, Regressions} = lists:foldr(
        fun(CurrScen, {RowAcc, RegAcc}) ->
            Key = {maps:get(protocol, CurrScen), maps:get(scenario, CurrScen)},
            case maps:find(Key, BaseIndex) of
                error ->
                    Row = #{
                        protocol => maps:get(protocol, CurrScen),
                        scenario => maps:get(scenario, CurrScen),
                        status => new_scenario,
                        current_verdict => maps:get(verdict, CurrScen)
                    },
                    RegAcc1 =
                        case maps:get(verdict, CurrScen) of
                            fail -> [{Key, scenario_failed} | RegAcc];
                            pass -> RegAcc
                        end,
                    {[Row | RowAcc], RegAcc1};
                {ok, BaseScen} ->
                    {Row, ScenRegs} = compare_scenario(BaseScen, CurrScen),
                    {[Row | RowAcc], ScenRegs ++ RegAcc}
            end
        end,
        {[], []},
        CurrList
    ),
    Detail = #{
        baseline_timestamp => maps:get(timestamp, Baseline, <<"unknown">>),
        baseline_git_sha => maps:get(git_sha, Baseline, <<"unknown">>),
        current_timestamp => maps:get(timestamp, Current, <<"unknown">>),
        current_git_sha => maps:get(git_sha, Current, <<"unknown">>),
        scenarios => Rows,
        regressions => Regressions
    },
    case Regressions of
        [] -> {ok, Detail};
        _ -> {regressed, Detail}
    end.

-doc "Print a summary table for a run result or a comparison result.".
report({Status, #{scenarios := Rows, regressions := Regs} = Detail}) when
    Status =:= ok; Status =:= regressed
->
    io:format(
        "~n=== livery_adversarial comparison (~s @ ~s vs ~s @ ~s) ===~n"
        "~-6s ~-25s ~-7s ~10s ~10s ~9s ~9s~n",
        [
            maps:get(baseline_git_sha, Detail),
            maps:get(baseline_timestamp, Detail),
            maps:get(current_git_sha, Detail),
            maps:get(current_timestamp, Detail),
            "proto",
            "scenario",
            "verdict",
            "p99 delta",
            "rps delta",
            "mem MB",
            "bin MB"
        ]
    ),
    lists:foreach(
        fun(Row) ->
            case maps:get(status, Row, compared) of
                new_scenario ->
                    io:format(
                        "~-6s ~-25s ~-7s ~10s ~10s ~9s ~9s~n",
                        [
                            to_string(maps:get(protocol, Row)),
                            to_string(maps:get(scenario, Row)),
                            to_string(maps:get(current_verdict, Row)),
                            "new",
                            "new",
                            "-",
                            "-"
                        ]
                    );
                compared ->
                    io:format(
                        "~-6s ~-25s ~-7s ~9.1f% ~9.1f% ~9s ~9s~n",
                        [
                            to_string(maps:get(protocol, Row)),
                            to_string(maps:get(scenario, Row)),
                            to_string(maps:get(current_verdict, Row)),
                            float(maps:get(p99_change_pct, Row)),
                            float(maps:get(rps_change_pct, Row)),
                            fmt_signed_float(maps:get(memory_delta_mb, Row)),
                            fmt_signed_float(maps:get(binary_delta_mb, Row))
                        ]
                    )
            end
        end,
        Rows
    ),
    case Regs of
        [] ->
            io:format("Comparison: OK (no regressions)~n~n");
        _ ->
            io:format("Comparison: REGRESSED (~p issue(s)): ~p~n~n", [length(Regs), Regs])
    end,
    ok;
report(#{scenarios := Scenarios, baselines := Baselines, summary := Summary} = Result) ->
    io:format(
        "~n=== livery_adversarial (~s, OTP ~s, git ~s, ~s) ===~n",
        [
            to_string(maps:get(mode, Result, in_vm)),
            maps:get(otp_release, Result, <<"?">>),
            maps:get(git_sha, Result, <<"?">>),
            maps:get(timestamp, Result, <<"?">>)
        ]
    ),
    io:format("Quiet baselines:~n"),
    lists:foreach(
        fun({Proto, B}) ->
            io:format(
                "  ~-6s reqs=~-8w err=~-3w rps=~9.1f p50=~6.3f ms p99=~6.3f ms~n",
                [
                    to_string(Proto),
                    maps:get(requests, B),
                    maps:get(errors, B),
                    maps:get(rps, B),
                    maps:get(p50_us, B) / 1000.0,
                    maps:get(p99_us, B) / 1000.0
                ]
            )
        end,
        lists:sort(maps:to_list(Baselines))
    ),
    io:format(
        "~n~-6s ~-25s ~-5s ~8s ~4s ~9s ~8s ~8s ~6s ~7s ~7s ~7s ~6s ~4s ~4s~n",
        [
            "proto",
            "scenario",
            "ok",
            "reqs",
            "err",
            "req/s",
            "p50 ms",
            "p99 ms",
            "ratio",
            "memMB",
            "binMB",
            "rssMB",
            "procs",
            "inf",
            "leak"
        ]
    ),
    lists:foreach(fun report_scenario_row/1, Scenarios),
    lists:foreach(
        fun(S) ->
            case maps:get(reasons, S, []) of
                [] ->
                    ok;
                Reasons ->
                    io:format(
                        "  FAIL ~p/~p: ~p~n",
                        [maps:get(protocol, S), maps:get(scenario, S), Reasons]
                    )
            end
        end,
        Scenarios
    ),
    io:format(
        "~nSummary: ~s (~p/~p passed)~n~n",
        [
            string:uppercase(to_string(maps:get(verdict, Summary))),
            maps:get(passed, Summary),
            maps:get(total, Summary)
        ]
    ),
    ok.

report_scenario_row(S) ->
    Good = maps:get(good, S),
    Srv = maps:get(server, S),
    io:format(
        "~-6s ~-25s ~-5s ~8w ~4w ~9.1f ~8.3f ~8.3f ~5.2fx ~7s ~7s ~7s ~6s ~4s ~4s~n",
        [
            to_string(maps:get(protocol, S)),
            to_string(maps:get(scenario, S)),
            to_string(maps:get(verdict, S)),
            maps:get(requests, Good),
            maps:get(errors, Good),
            maps:get(rps, Good),
            maps:get(p50_us, Good) / 1000.0,
            maps:get(p99_us, Good) / 1000.0,
            maps:get(p99_ratio, Good),
            fmt_opt_float(maps:get(peak_memory_mb, Srv, undefined)),
            fmt_opt_float(maps:get(peak_binary_mb, Srv, undefined)),
            fmt_opt_float(maps:get(peak_rss_mb, Srv, undefined)),
            fmt_opt_int(maps:get(peak_processes, Srv, undefined)),
            fmt_opt_int(maps:get(in_flight, Srv, undefined)),
            fmt_opt_int(maps:get(leaked_processes, Srv, undefined))
        ]
    ).

%%====================================================================
%% Execution orchestration
%%====================================================================

run_protocols(Protocols, Opts) ->
    {ok, _} = application:ensure_all_started(livery),
    OldLevel = silence_handler_crash_logs(),
    try
        {Baselines, Scenarios} = lists:foldl(
            fun(Proto, {BaseAcc, ScenAcc}) ->
                {ok, _} = ensure_proto_started(Proto),
                ScenList = resolve_scenarios(Proto, Opts),
                {Base, Res} = run_protocol_in_vm(Proto, ScenList, Opts),
                {BaseAcc#{Proto => Base}, ScenAcc ++ Res}
            end,
            {#{}, []},
            Protocols
        ),
        Result = build_result(in_vm, Opts, Baselines, Scenarios),
        maybe_report(Result, Opts),
        maybe_save(Result, Opts),
        Result
    after
        restore_logger_level(OldLevel)
    end.

run_protocol_in_vm(Protocol, Scenarios, Opts) ->
    Counters = new_counters(),
    {ok, Listener} = start_listener(Protocol, maps:get(port, Opts, 0), Counters, Opts),
    try
        Port = listener_port(Protocol, Listener),
        Target = #{
            mode => in_vm,
            protocol => Protocol,
            host => "127.0.0.1",
            port => Port,
            counters => Counters,
            server_os_pid => os:getpid()
        },
        run_protocol_target(Target, Scenarios, Opts)
    after
        stop_listener(Protocol, Listener),
        _ = livery_drain:await(#{timeout => 3000, poll_interval => 25})
    end.

run_protocol_target(Target, Scenarios, Opts) ->
    DurationMs = maps:get(duration_ms, Opts, ?DEFAULT_DURATION_MS),
    BaselineMs = maps:get(baseline_ms, Opts, min(DurationMs, 1500)),
    WarmupMs = maps:get(warmup_ms, Opts, 300),
    GoodConns = maps:get(good_connections, Opts, ?DEFAULT_GOOD_CONNS),
    %% Warm up JIT, pools, and acceptors before baseline measurement.
    _ = run_good_load(Target, GoodConns, WarmupMs, undefined),
    ok = settle_before_run(Target),
    Baseline = run_good_load(Target, GoodConns, BaselineMs, undefined),
    Results = [
        run_one_scenario(Target, Scenario, Baseline, Opts)
     || Scenario <- Scenarios
    ],
    {Baseline, Results}.

run_one_scenario(Target, Scenario, Baseline, Opts) ->
    DurationMs = maps:get(duration_ms, Opts, ?DEFAULT_DURATION_MS),
    GoodConns = maps:get(good_connections, Opts, ?DEFAULT_GOOD_CONNS),
    DrainTimeout = maps:get(drain_timeout_ms, Opts, ?DEFAULT_DRAIN_TIMEOUT_MS),
    Protocol = maps:get(protocol, Target),
    ok = settle_before_run(Target),
    SampleHandle = sample_start(Target),
    RssHandle = start_rss_sampler(maps:get(server_os_pid, Target, undefined)),
    StartMs = erlang:monotonic_time(millisecond),
    DeadlineMs = StartMs + DurationMs,
    SplitAtMs =
        case Scenario of
            overload_shedding -> StartMs + round(DurationMs * 0.60);
            _ -> undefined
        end,
    HostileDeadlineMs =
        case Scenario of
            overload_shedding -> SplitAtMs;
            _ -> DeadlineMs
        end,
    Parent = self(),
    GoodPid = spawn(fun() ->
        GoodStats = run_good_load_until(Target, GoodConns, DeadlineMs, StartMs, SplitAtMs),
        Parent ! {good_done, self(), GoodStats}
    end),
    GoodMon = erlang:monitor(process, GoodPid),
    HostilePid = spawn(fun() ->
        HostileStats = run_hostile(Scenario, Target, HostileDeadlineMs),
        Parent ! {hostile_done, self(), HostileStats}
    end),
    HostileMon = erlang:monitor(process, HostilePid),
    HostileStats = await_worker_result(hostile_done, HostilePid, HostileMon, DurationMs + 15000),
    GoodStats0 = await_worker_result(good_done, GoodPid, GoodMon, DurationMs + 15000),
    %% Both good and hostile drivers have now closed all their sockets.
    PeakRssMb = stop_rss_sampler(RssHandle),
    ServerStats0 = sample_stop(Target, SampleHandle, DrainTimeout),
    ServerStats = ServerStats0#{peak_rss_mb => PeakRssMb},
    BaseP99 = max(1, maps:get(p99_us, Baseline, 1)),
    GoodP99 = maps:get(p99_us, GoodStats0, 0),
    GoodStats1 = GoodStats0#{p99_ratio => round_float(GoodP99 / BaseP99, 2)},
    GoodStats = add_recovery_ratio(GoodStats1, BaseP99),
    HostileStats1 = enrich_hostile_stats(Scenario, HostileStats, ServerStats),
    {Verdict, Reasons} = evaluate_scenario(
        Scenario, Protocol, Baseline, GoodStats, HostileStats1, ServerStats
    ),
    #{
        scenario => Scenario,
        protocol => Protocol,
        verdict => Verdict,
        reasons => Reasons,
        good => GoodStats,
        hostile => HostileStats1,
        server => ServerStats
    }.

await_worker_result(Tag, Pid, Mon, Timeout) ->
    receive
        {Tag, Pid, Stats} ->
            erlang:demonitor(Mon, [flush]),
            Stats;
        {'DOWN', Mon, process, Pid, Reason} ->
            #{driver_crash => Reason}
    after Timeout ->
        exit(Pid, kill),
        receive
            {'DOWN', Mon, process, Pid, _} -> ok
        after 1000 -> ok
        end,
        #{driver_timeout => true}
    end.

add_recovery_ratio(#{recovery_p99_us := RecP99} = Good, BaseP99) when is_integer(RecP99) ->
    Good#{recovery_p99_ratio => round_float(RecP99 / BaseP99, 2)};
add_recovery_ratio(Good, _BaseP99) ->
    Good.

enrich_hostile_stats(disconnect_churn, Hostile, Server) ->
    Hostile#{cancels => maps:get(cancels, Server, 0)};
enrich_hostile_stats(slow_upload_backpressure, Hostile, Server) ->
    MaxBox = maps:get(max_mailbox_bytes, Server, 0),
    Hostile#{max_mailbox_kb => round_float(MaxBox / 1024.0, 1)};
enrich_hostile_stats(_Scenario, Hostile, _Server) ->
    Hostile.

%%====================================================================
%% Verdict evaluation
%%====================================================================

evaluate_scenario(Scenario, Protocol, Baseline, Good, Hostile, Server) ->
    Reasons0 = [],
    Reasons1 = check_common(Baseline, Good, Server, Reasons0),
    Reasons2 = check_scenario_specific(
        Scenario, Protocol, Baseline, Good, Hostile, Server, Reasons1
    ),
    case lists:reverse(Reasons2) of
        [] -> {pass, []};
        Reasons -> {fail, Reasons}
    end.

check_common(Baseline, Good, Server, Acc0) ->
    Acc1 =
        case maps:get(errors, Good, 0) of
            0 -> Acc0;
            E -> [fmt_bin("good client errors=~p (expected 0)", [E]) | Acc0]
        end,
    Acc2 =
        case maps:get(requests, Good, 0) of
            R when R > 0 -> Acc1;
            _ -> [<<"good client completed 0 requests">> | Acc1]
        end,
    Acc3 =
        case maps:get(in_flight, Server, undefined) of
            undefined -> Acc2;
            0 -> Acc2;
            Inf -> [fmt_bin("post-drain in_flight=~p (expected 0)", [Inf]) | Acc2]
        end,
    Acc4 =
        case maps:get(leaked_processes, Server, undefined) of
            undefined -> Acc3;
            L when L =< 20 -> Acc3;
            L -> [fmt_bin("leaked_processes=~p (> 20)", [L]) | Acc3]
        end,
    BaseP99 = max(1000, maps:get(p99_us, Baseline, 1000)),
    MaxP99 = max(500000, BaseP99 * 100),
    case maps:get(p99_us, Good, 0) of
        P99 when P99 > MaxP99 ->
            [fmt_bin("good p99_us=~p exceeded ceiling ~p", [P99, MaxP99]) | Acc4];
        _ ->
            Acc4
    end.

check_scenario_specific(slowloris, _Proto, _Base, _Good, Hostile, Server, Acc0) ->
    Acc1 =
        case maps:get(server_closed, Hostile, 0) of
            N when N > 0 -> Acc0;
            _ -> [<<"slowloris: server closed 0 stalled/dripping connections">> | Acc0]
        end,
    check_proc_delta(Server, 500, Acc1);
check_scenario_specific(slow_upload_backpressure, _Proto, _Base, _Good, Hostile, Server, Acc0) ->
    Acc1 = check_binary_delta(Server, 12.0, Acc0),
    Acc2 =
        case maps:get(max_mailbox_bytes, Server, undefined) of
            undefined -> Acc1;
            B when B =< 2 * 1024 * 1024 -> Acc1;
            B -> [fmt_bin("slow_upload mailbox grew to ~p bytes (> 2 MiB)", [B]) | Acc1]
        end,
    case maps:get(bytes_sent, Hostile, 0) of
        S when S > 0 -> Acc2;
        _ -> [<<"slow_upload: hostile uploaders sent 0 bytes">> | Acc2]
    end;
check_scenario_specific(oversized_body_flood, _Proto, _Base, _Good, Hostile, Server, Acc0) ->
    Acc1 =
        case maps:get(status_413, Hostile, 0) of
            N when N > 0 -> Acc0;
            _ -> [<<"oversized_body_flood: received 0 clean 413 responses">> | Acc0]
        end,
    check_binary_delta(Server, 64.0, Acc1);
check_scenario_specific(slow_reader, _Proto, _Base, _Good, Hostile, Server, Acc0) ->
    Acc1 =
        case maps:get(opened, Hostile, 0) of
            N when N > 0 -> Acc0;
            _ -> [<<"slow_reader: opened 0 slow-reader connections">> | Acc0]
        end,
    check_binary_delta(Server, 64.0, Acc1);
check_scenario_specific(disconnect_churn, _Proto, _Base, _Good, Hostile, Server, Acc0) ->
    Acc1 =
        case maps:get(aborts, Hostile, 0) of
            N when N > 0 -> Acc0;
            _ -> [<<"disconnect_churn: sent 0 aborts">> | Acc0]
        end,
    case maps:get(cancels, Server, undefined) of
        undefined -> Acc1;
        C when C > 0 -> Acc1;
        _ -> [<<"disconnect_churn: server on_disconnect fired 0 times">> | Acc1]
    end;
check_scenario_specific(malformed_flood, h1, _Base, _Good, Hostile, _Server, Acc0) ->
    case maps:get(rejected, Hostile, 0) of
        N when N > 0 -> Acc0;
        _ -> [<<"malformed_flood (h1): 0 malformed requests rejected">> | Acc0]
    end;
check_scenario_specific(malformed_flood, _H2, _Base, _Good, Hostile, _Server, Acc0) ->
    case maps:get(goaways, Hostile, 0) of
        N when N > 0 -> Acc0;
        _ -> [<<"malformed_flood (h2): server sent 0 GOAWAY frames">> | Acc0]
    end;
check_scenario_specific(noisy_neighbor_crash, _Proto, _Base, _Good, Hostile, _Server, Acc0) ->
    case maps:get(status_500, Hostile, 0) of
        N when N > 0 -> Acc0;
        _ -> [<<"noisy_neighbor_crash: received 0 clean 500 responses">> | Acc0]
    end;
check_scenario_specific(overload_shedding, _Proto, Baseline, Good, Hostile, Server, Acc0) ->
    Acc1 =
        case maps:get(status_503, Hostile, 0) of
            N when N > 0 -> Acc0;
            _ -> [<<"overload_shedding: received 0 clean 503 responses">> | Acc0]
        end,
    Acc2 = check_proc_delta(Server, 1000, Acc1),
    BaseP99 = max(1000, maps:get(p99_us, Baseline, 1000)),
    MaxRecP99 = max(50000, BaseP99 * 15),
    case maps:get(recovery_p99_us, Good, undefined) of
        undefined ->
            Acc2;
        RecP99 when RecP99 > MaxRecP99 ->
            [fmt_bin("overload_shedding recovery_p99_us=~p (> ~p)", [RecP99, MaxRecP99]) | Acc2];
        _ ->
            Acc2
    end;
check_scenario_specific(_Scenario, _Proto, _Base, _Good, _Hostile, _Server, Acc) ->
    Acc.

check_binary_delta(Server, MaxDeltaMb, Acc) ->
    case
        {
            maps:get(baseline_binary_mb, Server, undefined),
            maps:get(peak_binary_mb, Server, undefined)
        }
    of
        {Base, Peak} when is_number(Base), is_number(Peak) ->
            Delta = Peak - Base,
            case Delta > MaxDeltaMb of
                true ->
                    [
                        fmt_bin(
                            "peak binary delta=~.2f MB (> ~.1f MB)",
                            [Delta, MaxDeltaMb]
                        )
                        | Acc
                    ];
                false ->
                    Acc
            end;
        _ ->
            Acc
    end.

check_proc_delta(Server, MaxDelta, Acc) ->
    case
        {
            maps:get(baseline_processes, Server, undefined),
            maps:get(peak_processes, Server, undefined)
        }
    of
        {Base, Peak} when is_integer(Base), is_integer(Peak) ->
            case Peak - Base > MaxDelta of
                true ->
                    [
                        fmt_bin(
                            "peak process delta=~p (> ~p)",
                            [Peak - Base, MaxDelta]
                        )
                        | Acc
                    ];
                false ->
                    Acc
            end;
        _ ->
            Acc
    end.

%%====================================================================
%% Server routes, listener, and telemetry control channel
%%====================================================================

new_counters() ->
    atomics:new(2, [{signed, false}]).

reset_counters(Counters) ->
    atomics:put(Counters, ?CNT_CANCELS, 0),
    atomics:put(Counters, ?CNT_MAX_MAILBOX, 0),
    ok.

build_handler(Counters, Opts) ->
    ShedLimit = maps:get(shed_limit, Opts, ?SHED_LIMIT),
    Router = livery_router:compile([
        {<<"GET">>, <<"/">>, fun handle_ok/1},
        {<<"POST">>, <<"/slow_upload">>, fun(Req) -> handle_slow_upload(Req, Counters) end},
        {<<"POST">>, <<"/oversized">>, fun handle_oversized/1, #{
            middleware => [{livery_body_limit, #{max => ?OVERSIZED_CAP}}]
        }},
        {<<"GET">>, <<"/bytes/65536">>, fun handle_bytes_64k/1},
        {<<"GET">>, <<"/stream_large">>, fun handle_stream_large/1},
        {<<"GET">>, <<"/slow_sse">>, fun(Req) -> handle_slow_sse(Req, Counters) end},
        {<<"GET">>, <<"/slow">>, fun handle_slow/1},
        {<<"GET">>, <<"/crash">>, fun handle_crash/1},
        {<<"GET">>, <<"/shed">>, fun handle_shed/1, #{
            middleware => [
                {livery_concurrency, livery_concurrency:limiter(ShedLimit, #{retry_after => 1})}
            ]
        }}
    ]),
    livery:router_handler(Router).

handle_ok(_Req) ->
    livery_resp:json(200, <<"{\"ok\":true}">>).

handle_slow_upload(Req, Counters) ->
    case livery_req:body(Req) of
        {stream, Reader} ->
            case slow_upload_read(Reader, Counters, 0, 0) of
                {ok, Total} ->
                    livery_resp:json(200, [
                        <<"{\"bytes\":">>, integer_to_binary(Total), <<"}">>
                    ]);
                {error, body_too_large} ->
                    livery_resp:text(413, <<"payload too large">>);
                {error, _} ->
                    livery_resp:text(408, <<"upload aborted">>)
            end;
        _ ->
            livery_resp:json(200, <<"{\"bytes\":0}">>)
    end.

slow_upload_read(Reader, Counters, Total, SinceSleep) ->
    record_max_atomic(Counters, ?CNT_MAX_MAILBOX, queued_body_bytes()),
    case livery_body:read(Reader, 10000) of
        {ok, Chunk, Reader1} ->
            Sz = iolist_size(Chunk),
            Total1 = Total + Sz,
            Since1 = SinceSleep + Sz,
            case Since1 >= ?SLOW_UPLOAD_STEP_BYTES of
                true ->
                    Steps = max(1, Since1 div ?SLOW_UPLOAD_STEP_BYTES),
                    SleepMs = min(100, Steps * ?SLOW_UPLOAD_STEP_MS),
                    case interruptible_sleep(SleepMs) of
                        disconnected ->
                            {error, disconnected};
                        ok ->
                            record_max_atomic(Counters, ?CNT_MAX_MAILBOX, queued_body_bytes()),
                            slow_upload_read(
                                Reader1,
                                Counters,
                                Total1,
                                Since1 rem ?SLOW_UPLOAD_STEP_BYTES
                            )
                    end;
                false ->
                    slow_upload_read(Reader1, Counters, Total1, Since1)
            end;
        {done, _Reader1} ->
            {ok, Total};
        {error, Reason, _Reader1} ->
            {error, Reason}
    end.

handle_oversized(Req) ->
    case livery_req:body(Req) of
        {stream, Reader} ->
            case livery_body:read_all(Reader, 5000, ?OVERSIZED_CAP) of
                {ok, Bin, _} ->
                    livery_resp:json(200, [
                        <<"{\"bytes\":">>, integer_to_binary(byte_size(Bin)), <<"}">>
                    ]);
                {error, body_too_large, _} ->
                    livery_resp:text(413, <<"payload too large">>);
                {error, {limit, max_size}, _} ->
                    livery_resp:text(413, <<"payload too large">>);
                {error, _, _} ->
                    livery_resp:text(400, <<"bad request">>)
            end;
        {buffered, Io} ->
            case iolist_size(Io) > ?OVERSIZED_CAP of
                true -> livery_resp:text(413, <<"payload too large">>);
                false -> livery_resp:json(200, <<"{\"ok\":true}">>)
            end;
        empty ->
            livery_resp:json(200, <<"{\"bytes\":0}">>)
    end.

handle_bytes_64k(_Req) ->
    livery_resp:text(200, cached_bytes(65536)).

handle_stream_large(_Req) ->
    Chunk = cached_bytes(65536),
    Producer = fun(Emit) -> stream_chunks(Emit, Chunk, 32) end,
    livery_resp:stream(
        200,
        [{<<"content-type">>, <<"application/octet-stream">>}],
        Producer
    ).

stream_chunks(_Emit, _Chunk, 0) ->
    ok;
stream_chunks(Emit, Chunk, N) ->
    receive
        {livery_disconnect, _, _} -> ok
    after 0 ->
        case Emit(Chunk) of
            ok -> stream_chunks(Emit, Chunk, N - 1);
            {error, _} = Err -> Err
        end
    end.

handle_slow_sse(Req, Counters) ->
    ok = livery_req:on_disconnect(Req, fun() ->
        atomics:add(Counters, ?CNT_CANCELS, 1)
    end),
    Producer = fun(Emit) ->
        case Emit(#{event => <<"tick">>, data => <<"0">>}) of
            ok -> sse_ticks(Emit, 1, 4);
            {error, _} = Err -> Err
        end
    end,
    livery_resp:sse(200, Producer).

sse_ticks(_Emit, I, Max) when I > Max ->
    ok;
sse_ticks(Emit, I, Max) ->
    case interruptible_sleep(50) of
        disconnected ->
            ok;
        ok ->
            case Emit(#{event => <<"tick">>, data => integer_to_binary(I)}) of
                ok -> sse_ticks(Emit, I + 1, Max);
                {error, _} = Err -> Err
            end
    end.

handle_slow(_Req) ->
    DelayMs = 50 + (erlang:unique_integer([positive]) rem 51),
    _ = interruptible_sleep(DelayMs),
    livery_resp:text(200, <<"slow">>).

handle_crash(_Req) ->
    error(boom).

handle_shed(_Req) ->
    _ = interruptible_sleep(30),
    livery_resp:text(200, <<"admitted">>).

interruptible_sleep(Ms) ->
    receive
        {livery_disconnect, _, _} -> disconnected
    after Ms ->
        ok
    end.

queued_body_bytes() ->
    case process_info(self(), messages) of
        {messages, Msgs} ->
            lists:sum([iolist_size(D) || {livery_body, _, {data, D}} <- Msgs]);
        undefined ->
            0
    end.

record_max_atomic(Counters, Idx, Value) ->
    Old = atomics:get(Counters, Idx),
    case Value > Old of
        true ->
            case atomics:compare_exchange(Counters, Idx, Old, Value) of
                ok -> ok;
                _ -> record_max_atomic(Counters, Idx, Value)
            end;
        false ->
            ok
    end.

start_listener(h1, Port, Counters, Opts) ->
    livery_h1:start(#{
        port => Port,
        stack => [],
        handler => build_handler(Counters, Opts),
        max_body => maps:get(max_body, Opts, 16 * 1024 * 1024),
        request_timeout => maps:get(request_timeout, Opts, 500),
        idle_timeout => maps:get(idle_timeout, Opts, 700),
        early_response_drain => maps:get(early_response_drain, Opts, {1048576, 1500}),
        max_keepalive_requests => infinity,
        max_request_line_size => 2048,
        max_header_block_size => 65536,
        max_headers => 64,
        max_line_length => 8192
    });
start_listener(h2, Port, Counters, Opts) ->
    livery_h2:start(#{
        port => Port,
        transport => tcp,
        stack => [],
        handler => build_handler(Counters, Opts),
        max_body => maps:get(max_body, Opts, 16 * 1024 * 1024),
        settings => #{
            max_concurrent_streams => 100,
            max_header_list_size => 16384
        }
    });
start_listener(h2tls, Port, Counters, Opts) ->
    {CertFile, KeyFile} = certfiles(),
    livery_h2:start(#{
        port => Port,
        transport => ssl,
        cert => CertFile,
        key => KeyFile,
        stack => [],
        handler => build_handler(Counters, Opts),
        max_body => maps:get(max_body, Opts, 16 * 1024 * 1024),
        settings => #{
            max_concurrent_streams => 100,
            max_header_list_size => 16384
        }
    }).

listener_port(h1, L) -> h1:server_port(L);
listener_port(h2, L) -> h2:server_port(L);
listener_port(h2tls, L) -> h2:server_port(L).

stop_listener(h1, L) -> livery_h1:stop(L);
stop_listener(h2, L) -> livery_h2:stop(L);
stop_listener(h2tls, L) -> livery_h2:stop(L).

ensure_proto_started(h1) ->
    application:ensure_all_started(h1);
ensure_proto_started(h2) ->
    application:ensure_all_started(h2);
ensure_proto_started(h2tls) ->
    {ok, _} = application:ensure_all_started(ssl),
    application:ensure_all_started(h2).

ensure_client_started(h1) ->
    {ok, []};
ensure_client_started(h2) ->
    application:ensure_all_started(h2);
ensure_client_started(h2tls) ->
    {ok, _} = application:ensure_all_started(ssl),
    application:ensure_all_started(h2).

certfiles() ->
    Base = code:lib_dir(livery),
    Dir = filename:join([Base, "..", "..", "..", "..", "test", "certs"]),
    {filename:join(Dir, "cert.pem"), filename:join(Dir, "key.pem")}.

%%====================================================================
%% Out-of-process control channel (for serve/3 and run_external/1)
%%====================================================================

start_control_server(Port, Counters) ->
    {ok, LSock} = gen_tcp:listen(Port, [
        binary,
        {ip, {127, 0, 0, 1}},
        {packet, 4},
        {active, false},
        {reuseaddr, true}
    ]),
    {ok, ActualPort} = inet:port(LSock),
    Pid = spawn_link(fun() -> control_accept_loop(LSock, Counters, undefined) end),
    {ok, Pid, ActualPort}.

stop_control_server(Pid) ->
    exit(Pid, shutdown),
    ok.

control_accept_loop(LSock, Counters, ActiveSampler) ->
    case gen_tcp:accept(LSock, 1000) of
        {ok, Sock} ->
            ActiveSampler1 = control_handle_sock(Sock, Counters, ActiveSampler),
            gen_tcp:close(Sock),
            control_accept_loop(LSock, Counters, ActiveSampler1);
        {error, timeout} ->
            control_accept_loop(LSock, Counters, ActiveSampler);
        {error, closed} ->
            ok
    end.

control_handle_sock(Sock, Counters, ActiveSampler) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Bin} ->
            {Reply, ActiveSampler1} = control_dispatch(
                binary_to_term(Bin), Counters, ActiveSampler
            ),
            _ = gen_tcp:send(Sock, term_to_binary(Reply)),
            ActiveSampler1;
        {error, _} ->
            ActiveSampler
    end.

control_dispatch(os_pid, _Counters, Active) ->
    {{ok, os:getpid()}, Active};
control_dispatch(settle, _Counters, Active) ->
    _ = livery_drain:await(#{timeout => 3000, poll_interval => 20}),
    gc_sweep(),
    timer:sleep(50),
    {ok, Active};
control_dispatch(sample_start, Counters, Active) ->
    case Active of
        undefined -> ok;
        Old -> _ = local_sample_stop(Old, Counters, 100)
    end,
    NewHandle = local_sample_start(Counters),
    {ok, NewHandle};
control_dispatch({sample_stop, DrainTimeout}, Counters, Active) ->
    Stats =
        case Active of
            undefined ->
                #{};
            Handle ->
                local_sample_stop(Handle, Counters, DrainTimeout)
        end,
    {{ok, Stats}, undefined};
control_dispatch(_Other, _Counters, Active) ->
    {{error, unknown_cmd}, Active}.

control_call(Host, CtrlPort, Cmd) ->
    case gen_tcp:connect(Host, CtrlPort, [binary, {packet, 4}, {active, false}], 5000) of
        {ok, Sock} ->
            try
                ok = gen_tcp:send(Sock, term_to_binary(Cmd)),
                case gen_tcp:recv(Sock, 0, 15000) of
                    {ok, Bin} -> binary_to_term(Bin);
                    {error, _} = E -> E
                end
            after
                gen_tcp:close(Sock)
            end;
        {error, _} = E ->
            E
    end.

normalize_os_pid(Pid, _Host, _CtrlPort) when is_integer(Pid) ->
    integer_to_list(Pid);
normalize_os_pid(Pid, _Host, _CtrlPort) when is_list(Pid), Pid =/= "" ->
    Pid;
normalize_os_pid(Pid, _Host, _CtrlPort) when is_binary(Pid), Pid =/= <<>> ->
    binary_to_list(Pid);
normalize_os_pid(_Undef, Host, CtrlPort) when is_integer(CtrlPort) ->
    case control_call(Host, CtrlPort, os_pid) of
        {ok, OsPid} -> OsPid;
        _ -> undefined
    end;
normalize_os_pid(_, _, _) ->
    undefined.

%%====================================================================
%% Resource samplers (BEAM telemetry + OS RSS via ps)
%%====================================================================

settle_before_run(#{mode := in_vm}) ->
    _ = livery_drain:await(#{timeout => 3000, poll_interval => 20}),
    gc_sweep(),
    timer:sleep(50),
    ok;
settle_before_run(#{mode := external, host := Host, control_port := CtrlPort}) when
    is_integer(CtrlPort)
->
    _ = control_call(Host, CtrlPort, settle),
    ok;
settle_before_run(_) ->
    timer:sleep(50),
    ok.

sample_start(#{mode := in_vm, counters := Counters}) ->
    local_sample_start(Counters);
sample_start(#{mode := external, host := Host, control_port := CtrlPort}) when
    is_integer(CtrlPort)
->
    _ = control_call(Host, CtrlPort, sample_start),
    remote;
sample_start(_) ->
    none.

sample_stop(#{mode := in_vm, counters := Counters}, Handle, DrainTimeout) ->
    local_sample_stop(Handle, Counters, DrainTimeout);
sample_stop(
    #{mode := external, host := Host, control_port := CtrlPort}, remote, DrainTimeout
) when is_integer(CtrlPort) ->
    case control_call(Host, CtrlPort, {sample_stop, DrainTimeout}) of
        {ok, Stats} -> Stats;
        _ -> #{}
    end;
sample_stop(_, _, _) ->
    #{}.

local_sample_start(Counters) ->
    reset_counters(Counters),
    gc_sweep(),
    BaseMem = erlang:memory(total),
    BaseBin = erlang:memory(binary),
    BaseProcs = erlang:system_info(process_count),
    Parent = self(),
    Ref = make_ref(),
    Sampler = spawn(fun() ->
        sampler_loop(Ref, BaseMem, BaseBin, BaseProcs, livery_drain:in_flight())
    end),
    #{
        ref => Ref,
        pid => Sampler,
        base_mem => BaseMem,
        base_bin => BaseBin,
        base_procs => BaseProcs,
        parent => Parent
    }.

sampler_loop(Ref, PeakMem, PeakBin, PeakProcs, PeakInf) ->
    receive
        {stop, Ref, From} ->
            From ! {sampled, Ref, PeakMem, PeakBin, PeakProcs, PeakInf}
    after 25 ->
        Mem = erlang:memory(total),
        Bin = erlang:memory(binary),
        Procs = erlang:system_info(process_count),
        Inf = livery_drain:in_flight(),
        sampler_loop(
            Ref,
            max(PeakMem, Mem),
            max(PeakBin, Bin),
            max(PeakProcs, Procs),
            max(PeakInf, Inf)
        )
    end.

local_sample_stop(
    #{ref := Ref, pid := Pid, base_mem := BaseMem, base_bin := BaseBin, base_procs := BaseProcs},
    Counters,
    DrainTimeout
) ->
    Pid ! {stop, Ref, self()},
    {PeakMem, PeakBin, PeakProcs, PeakInf} =
        receive
            {sampled, Ref, PM, PB, PP, PI} -> {PM, PB, PP, PI}
        after 2000 ->
            exit(Pid, kill),
            {erlang:memory(total), erlang:memory(binary), erlang:system_info(process_count), 0}
        end,
    _ = livery_drain:await(#{timeout => DrainTimeout, poll_interval => 20}),
    %% Wait for closed TCP/TLS connection processes (e.g. OTP ssl
    %% tls_connection/tls_sender teardown) to settle before measuring leaks.
    wait_procs_settle(BaseProcs + 20, 1000),
    gc_sweep(),
    PostProcs = erlang:system_info(process_count),
    InFlight = livery_drain:in_flight(),
    %% Exclude the sampler process itself (already exited) from baseline delta.
    Leaked = max(0, PostProcs - BaseProcs),
    #{
        baseline_memory_mb => bytes_to_mb(BaseMem),
        peak_memory_mb => bytes_to_mb(PeakMem),
        baseline_binary_mb => bytes_to_mb(BaseBin),
        peak_binary_mb => bytes_to_mb(PeakBin),
        baseline_processes => BaseProcs,
        peak_processes => PeakProcs,
        post_processes => PostProcs,
        peak_in_flight => PeakInf,
        in_flight => InFlight,
        leaked_processes => Leaked,
        cancels => atomics:get(Counters, ?CNT_CANCELS),
        max_mailbox_bytes => atomics:get(Counters, ?CNT_MAX_MAILBOX)
    }.

start_rss_sampler(undefined) ->
    none;
start_rss_sampler(OsPid) ->
    Ref = make_ref(),
    InitRss = read_os_rss_kb(OsPid),
    Pid = spawn(fun() -> rss_loop(Ref, OsPid, InitRss) end),
    {Ref, Pid}.

rss_loop(Ref, OsPid, PeakKb) ->
    receive
        {stop, Ref, From} ->
            From ! {rss_sampled, Ref, PeakKb}
    after 150 ->
        Curr = read_os_rss_kb(OsPid),
        rss_loop(Ref, OsPid, max_opt(PeakKb, Curr))
    end.

stop_rss_sampler(none) ->
    undefined;
stop_rss_sampler({Ref, Pid}) ->
    Pid ! {stop, Ref, self()},
    PeakKb =
        receive
            {rss_sampled, Ref, V} -> V
        after 2000 ->
            exit(Pid, kill),
            undefined
        end,
    case PeakKb of
        undefined -> undefined;
        Kb -> round_float(Kb / 1024.0, 2)
    end.

read_os_rss_kb(OsPid) ->
    Cmd = "ps -o rss= -p " ++ OsPid ++ " 2>/dev/null",
    Out = string:trim(os:cmd(Cmd)),
    case string:to_integer(Out) of
        {Kb, _} when is_integer(Kb), Kb > 0 -> Kb;
        _ -> undefined
    end.

max_opt(undefined, B) -> B;
max_opt(A, undefined) -> A;
max_opt(A, B) -> max(A, B).

gc_sweep() ->
    lists:foreach(
        fun(P) ->
            try erlang:garbage_collect(P) of
                _ -> ok
            catch
                _:_ -> ok
            end
        end,
        erlang:processes()
    ),
    ok.

wait_procs_settle(Target, RemMs) when RemMs =< 0 ->
    _ = Target,
    ok;
wait_procs_settle(Target, RemMs) ->
    case erlang:system_info(process_count) =< Target of
        true ->
            ok;
        false ->
            Step = min(50, RemMs),
            timer:sleep(Step),
            wait_procs_settle(Target, RemMs - Step)
    end.

%%====================================================================
%% Good-client steady load driver
%%====================================================================

run_good_load(Target, Conns, DurationMs, SplitAtMs) ->
    StartMs = erlang:monotonic_time(millisecond),
    run_good_load_until(Target, Conns, StartMs + DurationMs, StartMs, SplitAtMs).

run_good_load_until(Target, Conns, DeadlineMs, StartMs, SplitAtMs) ->
    Parent = self(),
    Pids = [
        spawn_link(fun() ->
            Acc = good_worker(Target, DeadlineMs, SplitAtMs),
            Parent ! {good_worker, self(), Acc}
        end)
     || _ <- lists:seq(1, Conns)
    ],
    {Lats, SpikeLats, RecLats, Reqs, Errs} = collect_good(Pids, [], [], [], 0, 0),
    ActualMs = max(1, erlang:monotonic_time(millisecond) - StartMs),
    Sorted = lists:sort(Lats),
    Base = #{
        requests => Reqs,
        errors => Errs,
        duration_ms => ActualMs,
        rps => round_float(Reqs * 1000.0 / ActualMs, 1),
        p50_us => percentile(Sorted, 50),
        p90_us => percentile(Sorted, 90),
        p99_us => percentile(Sorted, 99),
        max_us => max_list(Sorted)
    },
    case SplitAtMs of
        undefined ->
            Base;
        _ ->
            SSorted = lists:sort(SpikeLats),
            RSorted = lists:sort(RecLats),
            Base#{
                spike_p99_us => percentile(SSorted, 99),
                recovery_p99_us => percentile(RSorted, 99),
                recovery_requests => length(RSorted)
            }
    end.

collect_good([], Lats, Spike, Rec, Reqs, Errs) ->
    {Lats, Spike, Rec, Reqs, Errs};
collect_good([Pid | Rest], Lats, Spike, Rec, Reqs, Errs) ->
    receive
        {good_worker, Pid, #{
            lats := L, spike := S, recovery := R, reqs := C, errs := E
        }} ->
            collect_good(Rest, L ++ Lats, S ++ Spike, R ++ Rec, Reqs + C, Errs + E)
    end.

good_worker(Target, DeadlineMs, SplitAtMs) ->
    Init = #{lats => [], spike => [], recovery => [], reqs => 0, errs => 0},
    case good_connect(Target) of
        {ok, Handle} ->
            try
                good_loop(Target, Handle, DeadlineMs, SplitAtMs, Init)
            after
                ok
            end;
        {error, _} ->
            Init#{errs => 1}
    end.

good_loop(Target, Handle, DeadlineMs, SplitAtMs, Acc) ->
    NowMs = erlang:monotonic_time(millisecond),
    case NowMs >= DeadlineMs of
        true ->
            good_close(Target, Handle),
            Acc;
        false ->
            T0 = erlang:monotonic_time(microsecond),
            case good_request(Target, Handle) of
                {ok, keep_alive} ->
                    Lat = erlang:monotonic_time(microsecond) - T0,
                    Acc1 = record_good_lat(Lat, NowMs, SplitAtMs, Acc),
                    good_loop(Target, Handle, DeadlineMs, SplitAtMs, Acc1);
                {ok, close} ->
                    Lat = erlang:monotonic_time(microsecond) - T0,
                    good_close(Target, Handle),
                    Acc1 = record_good_lat(Lat, NowMs, SplitAtMs, Acc),
                    case good_connect(Target) of
                        {ok, Handle2} ->
                            good_loop(Target, Handle2, DeadlineMs, SplitAtMs, Acc1);
                        {error, _} ->
                            Acc1#{errs := maps:get(errs, Acc1) + 1}
                    end;
                {error, _} ->
                    good_close(Target, Handle),
                    Acc1 = Acc#{errs := maps:get(errs, Acc) + 1},
                    case erlang:monotonic_time(millisecond) >= DeadlineMs of
                        true ->
                            Acc1;
                        false ->
                            case good_connect(Target) of
                                {ok, Handle2} ->
                                    good_loop(Target, Handle2, DeadlineMs, SplitAtMs, Acc1);
                                {error, _} ->
                                    Acc1
                            end
                    end
            end
    end.

record_good_lat(Lat, _NowMs, undefined, Acc) ->
    Acc#{
        lats := [Lat | maps:get(lats, Acc)],
        reqs := maps:get(reqs, Acc) + 1
    };
record_good_lat(Lat, NowMs, SplitAtMs, Acc) when NowMs < SplitAtMs ->
    Acc#{
        lats := [Lat | maps:get(lats, Acc)],
        spike := [Lat | maps:get(spike, Acc)],
        reqs := maps:get(reqs, Acc) + 1
    };
record_good_lat(Lat, _NowMs, _SplitAtMs, Acc) ->
    Acc#{
        lats := [Lat | maps:get(lats, Acc)],
        recovery := [Lat | maps:get(recovery, Acc)],
        reqs := maps:get(reqs, Acc) + 1
    }.

good_connect(#{protocol := h1, host := Host, port := Port}) ->
    gen_tcp:connect(
        Host,
        Port,
        [binary, {active, false}, {packet, raw}, {nodelay, true}],
        5000
    );
good_connect(#{protocol := h2, host := Host, port := Port}) ->
    h2:connect(Host, Port, #{transport => tcp});
good_connect(#{protocol := h2tls, host := Host, port := Port}) ->
    h2:connect(Host, Port, #{transport => ssl, verify => verify_none}).

good_close(#{protocol := h1}, Sock) ->
    _ = gen_tcp:close(Sock),
    ok;
good_close(#{protocol := _}, Conn) ->
    catch h2:close(Conn),
    ok.

good_request(#{protocol := h1}, Sock) ->
    Req = <<"GET / HTTP/1.1\r\nHost: adv\r\n\r\n">>,
    case gen_tcp:send(Sock, Req) of
        ok ->
            case h1_read_response(Sock, <<>>, 5000) of
                {ok, 200, KeepAlive} -> {ok, KeepAlive};
                {ok, Status, _} -> {error, {bad_status, Status}};
                {error, _} = E -> E
            end;
        Error ->
            Error
    end;
good_request(#{protocol := _}, Conn) ->
    try h2:request(Conn, <<"GET">>, <<"/">>, [{<<"host">>, <<"adv">>}]) of
        {ok, StreamId} ->
            case h2_await_status(Conn, StreamId, undefined, 5000) of
                {ok, 200} -> {ok, keep_alive};
                {ok, Status} -> {error, {bad_status, Status}};
                {error, _} = E -> E
            end;
        Error ->
            Error
    catch
        exit:{Reason, _} -> {error, Reason}
    end.

%%====================================================================
%% Hostile scenario drivers
%%====================================================================

run_hostile(slowloris, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [
            {stalled, 12},
            {idle, 6},
            {drip, 6}
        ],
        fun(Kind) -> slowloris_worker(Kind, Target, DeadlineMs) end
    );
run_hostile(slow_upload_backpressure, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{upload, 4}],
        fun(_) -> slow_upload_worker(Target, DeadlineMs) end
    );
run_hostile(oversized_body_flood, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{oversized, 8}],
        fun(_) -> oversized_worker(Target, DeadlineMs) end
    );
run_hostile(slow_reader, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{stream_large, 8}, {bytes_64k, 4}],
        fun(Kind) -> slow_reader_worker(Kind, Target, DeadlineMs) end
    );
run_hostile(disconnect_churn, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{churn, 12}],
        fun(_) -> disconnect_churn_worker(Target, DeadlineMs) end
    );
run_hostile(malformed_flood, #{protocol := h1} = Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [
            {oversized_line, 2},
            {huge_header, 2},
            {cl_te_conflict, 2},
            {invalid_chunk, 2}
        ],
        fun(Kind) -> malformed_h1_worker(Kind, Target, DeadlineMs) end
    );
run_hostile(malformed_flood, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [
            {rapid_reset, 2},
            {ping_flood, 2},
            {settings_flood, 2},
            {continuation_flood, 2}
        ],
        fun(Kind) -> malformed_h2_worker(Kind, Target, DeadlineMs) end
    );
run_hostile(noisy_neighbor_crash, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{slow, 6}, {crash, 4}, {conn_churn, 4}],
        fun(Kind) -> noisy_neighbor_worker(Kind, Target, DeadlineMs) end
    );
run_hostile(overload_shedding, Target, DeadlineMs) ->
    run_hostile_pool(
        DeadlineMs,
        [{shed, 48}],
        fun(_) -> overload_worker(Target, DeadlineMs) end
    ).

run_hostile_pool(_DeadlineMs, Specs, WorkerFun) ->
    Parent = self(),
    Items = lists:flatmap(
        fun({Kind, Count}) -> lists:duplicate(Count, Kind) end,
        Specs
    ),
    Pids = [
        spawn_link(fun() ->
            Map = WorkerFun(Kind),
            Parent ! {hostile_worker, self(), Map}
        end)
     || Kind <- Items
    ],
    collect_hostile(Pids, #{}).

collect_hostile([], Acc) ->
    Acc;
collect_hostile([Pid | Rest], Acc) ->
    receive
        {hostile_worker, Pid, M} ->
            collect_hostile(Rest, merge_count_maps(Acc, M))
    end.

merge_count_maps(A, B) ->
    maps:fold(
        fun
            (K, V, Acc) when is_integer(V) ->
                maps:update_with(K, fun(Old) -> Old + V end, V, Acc);
            (K, V, Acc) ->
                maps:put(K, V, Acc)
        end,
        A,
        B
    ).

%%--------------------------------------------------------------------
%% 1. Slowloris (H1)
%%--------------------------------------------------------------------

slowloris_worker(Kind, #{host := Host, port := Port}, DeadlineMs) ->
    slowloris_loop(Kind, Host, Port, DeadlineMs, #{
        opened => 0, server_closed => 0, rejected_4xx => 0
    }).

slowloris_loop(Kind, Host, Port, DeadlineMs, Acc) ->
    Rem = DeadlineMs - erlang:monotonic_time(millisecond),
    case Rem =< 50 of
        true ->
            Acc;
        false ->
            case
                gen_tcp:connect(
                    Host, Port, [binary, {active, false}, {packet, raw}], min(1000, Rem)
                )
            of
                {ok, Sock} ->
                    Acc1 = Acc#{opened := maps:get(opened, Acc) + 1},
                    Acc2 =
                        try
                            run_slowloris_conn(Kind, Sock, DeadlineMs, Acc1)
                        after
                            _ = gen_tcp:close(Sock)
                        end,
                    slowloris_loop(Kind, Host, Port, DeadlineMs, Acc2);
                {error, _} ->
                    timer:sleep(20),
                    slowloris_loop(Kind, Host, Port, DeadlineMs, Acc)
            end
    end.

run_slowloris_conn(stalled, Sock, DeadlineMs, Acc) ->
    _ = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: slow\r\nX-Stall: partial">>),
    await_server_close(Sock, DeadlineMs, Acc);
run_slowloris_conn(idle, Sock, DeadlineMs, Acc) ->
    await_server_close(Sock, DeadlineMs, Acc);
run_slowloris_conn(drip, Sock, DeadlineMs, Acc) ->
    _ = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: slow\r\n">>),
    drip_headers(Sock, 1, DeadlineMs, Acc).

await_server_close(Sock, DeadlineMs, Acc) ->
    Rem = max(0, DeadlineMs - erlang:monotonic_time(millisecond)),
    case gen_tcp:recv(Sock, 0, Rem) of
        {error, closed} ->
            Acc#{server_closed := maps:get(server_closed, Acc) + 1};
        {error, timeout} ->
            Acc;
        {ok, Data} ->
            Acc1 = classify_slowloris_resp(Data, Acc),
            await_server_close(Sock, DeadlineMs, Acc1);
        {error, _} ->
            Acc#{server_closed := maps:get(server_closed, Acc) + 1}
    end.

drip_headers(Sock, N, DeadlineMs, Acc) ->
    Rem = DeadlineMs - erlang:monotonic_time(millisecond),
    case Rem =< 20 of
        true ->
            Acc;
        false ->
            Line = iolist_to_binary([
                <<"X-Drip-">>,
                integer_to_binary(N),
                <<": ">>,
                binary:copy(<<"v">>, 200),
                <<"\r\n">>
            ]),
            case gen_tcp:send(Sock, Line) of
                ok ->
                    case gen_tcp:recv(Sock, 0, min(40, Rem)) of
                        {error, timeout} ->
                            drip_headers(Sock, N + 1, DeadlineMs, Acc);
                        {error, _} ->
                            Acc#{server_closed := maps:get(server_closed, Acc) + 1};
                        {ok, Data} ->
                            Acc1 = classify_slowloris_resp(Data, Acc),
                            Acc1#{server_closed := maps:get(server_closed, Acc1) + 1}
                    end;
                {error, _} ->
                    Acc#{server_closed := maps:get(server_closed, Acc) + 1}
            end
    end.

classify_slowloris_resp(<<"HTTP/1.1 4", _/binary>>, Acc) ->
    Acc#{rejected_4xx := maps:get(rejected_4xx, Acc) + 1};
classify_slowloris_resp(_, Acc) ->
    Acc.

%%--------------------------------------------------------------------
%% 2. Slow-upload backpressure (H1, H2)
%%--------------------------------------------------------------------

slow_upload_worker(#{protocol := h1, host := Host, port := Port}, DeadlineMs) ->
    Chunk = cached_bytes(?SLOW_UPLOAD_CHUNK),
    Acc0 = #{uploaders => 1, bytes_sent => 0, backpressure_waits => 0, completed => 0},
    case
        gen_tcp:connect(
            Host,
            Port,
            [
                binary,
                {active, false},
                {packet, raw},
                {sndbuf, 65536},
                {send_timeout, 150},
                {send_timeout_close, false}
            ],
            5000
        )
    of
        {ok, Sock} ->
            try
                Head = iolist_to_binary([
                    <<"POST /slow_upload HTTP/1.1\r\nHost: adv\r\nContent-Length: ">>,
                    integer_to_binary(?SLOW_UPLOAD_TOTAL),
                    <<"\r\n\r\n">>
                ]),
                case gen_tcp:send(Sock, Head) of
                    ok ->
                        slow_upload_h1_loop(Sock, Chunk, ?SLOW_UPLOAD_TOTAL, DeadlineMs, Acc0);
                    {error, _} ->
                        Acc0
                end
            after
                _ = gen_tcp:close(Sock)
            end;
        {error, _} ->
            Acc0
    end;
slow_upload_worker(Target, DeadlineMs) ->
    Chunk = cached_bytes(?SLOW_UPLOAD_CHUNK),
    Acc0 = #{uploaders => 1, bytes_sent => 0, backpressure_waits => 0, completed => 0},
    case good_connect(Target) of
        {ok, Conn} ->
            Headers = [
                {<<":method">>, <<"POST">>},
                {<<":path">>, <<"/slow_upload">>},
                {<<":scheme">>, h2_scheme(Target)},
                {<<":authority">>, <<"adv">>},
                {<<"content-length">>, integer_to_binary(?SLOW_UPLOAD_TOTAL)}
            ],
            try h2:request(Conn, Headers, #{end_stream => false}) of
                {ok, StreamId} ->
                    Acc1 = slow_upload_h2_loop(
                        Conn, StreamId, Chunk, ?SLOW_UPLOAD_TOTAL, DeadlineMs, Acc0
                    ),
                    catch h2:cancel(Conn, StreamId),
                    catch h2:close(Conn),
                    Acc1;
                _ ->
                    catch h2:close(Conn),
                    Acc0
            catch
                _:_ ->
                    catch h2:close(Conn),
                    Acc0
            end;
        {error, _} ->
            Acc0
    end.

slow_upload_h1_loop(Sock, _Chunk, RemBytes, _DeadlineMs, Acc) when RemBytes =< 0 ->
    _ = h1_read_response(Sock, <<>>, 1000),
    Acc#{completed := maps:get(completed, Acc) + 1};
slow_upload_h1_loop(Sock, Chunk, RemBytes, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            ToSend =
                case RemBytes >= byte_size(Chunk) of
                    true -> Chunk;
                    false -> binary:part(Chunk, 0, RemBytes)
                end,
            case gen_tcp:send(Sock, ToSend) of
                ok ->
                    Acc1 = Acc#{bytes_sent := maps:get(bytes_sent, Acc) + byte_size(ToSend)},
                    slow_upload_h1_loop(
                        Sock, Chunk, RemBytes - byte_size(ToSend), DeadlineMs, Acc1
                    );
                {error, timeout} ->
                    Acc1 = Acc#{
                        backpressure_waits := maps:get(backpressure_waits, Acc) + 1
                    },
                    slow_upload_h1_loop(Sock, Chunk, RemBytes, DeadlineMs, Acc1);
                {error, _} ->
                    Acc
            end
    end.

slow_upload_h2_loop(Conn, StreamId, _Chunk, RemBytes, _DeadlineMs, Acc) when RemBytes =< 0 ->
    _ = h2_await_status(Conn, StreamId, undefined, 1000),
    Acc#{completed := maps:get(completed, Acc) + 1};
slow_upload_h2_loop(Conn, StreamId, Chunk, RemBytes, DeadlineMs, Acc) ->
    RemMs = DeadlineMs - erlang:monotonic_time(millisecond),
    case RemMs =< 20 of
        true ->
            Acc;
        false ->
            Sz = min(byte_size(Chunk), RemBytes),
            ToSend =
                case Sz =:= byte_size(Chunk) of
                    true -> Chunk;
                    false -> binary:part(Chunk, 0, Sz)
                end,
            IsLast = RemBytes =:= Sz,
            try h2:send_data(Conn, StreamId, ToSend, IsLast, #{block => RemMs}) of
                ok ->
                    Acc1 = Acc#{bytes_sent := maps:get(bytes_sent, Acc) + Sz},
                    slow_upload_h2_loop(Conn, StreamId, Chunk, RemBytes - Sz, DeadlineMs, Acc1);
                {error, timeout} ->
                    Acc#{backpressure_waits := maps:get(backpressure_waits, Acc) + 1};
                {error, _} ->
                    Acc
            catch
                exit:_ -> Acc
            end
    end.

%%--------------------------------------------------------------------
%% 3. Oversized body flood (H1, H2)
%%--------------------------------------------------------------------

oversized_worker(Target, DeadlineMs) ->
    Chunk = cached_bytes(65536),
    oversized_loop(
        Target,
        Chunk,
        0,
        DeadlineMs,
        #{attempted => 0, status_413 => 0, other_status => 0, resets => 0}
    ).

oversized_loop(#{protocol := h1} = Target, Chunk, Iter, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            Mode =
                case Iter rem 2 of
                    0 -> content_length;
                    1 -> chunked
                end,
            Acc1 = send_oversized_h1(Target, Chunk, Mode, Acc),
            oversized_loop(Target, Chunk, Iter + 1, DeadlineMs, Acc1)
    end;
oversized_loop(Target, Chunk, Iter, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            Acc1 =
                case good_connect(Target) of
                    {ok, Conn} ->
                        try
                            oversized_h2_conn(Target, Conn, Chunk, Iter, DeadlineMs, Acc, 0)
                        after
                            catch h2:close(Conn)
                        end;
                    {error, _} ->
                        timer:sleep(10),
                        Acc
                end,
            oversized_loop(Target, Chunk, Iter + 1, DeadlineMs, Acc1)
    end.

send_oversized_h1(#{host := Host, port := Port}, Chunk, Mode, Acc) ->
    Acc1 = Acc#{attempted := maps:get(attempted, Acc) + 1},
    case
        gen_tcp:connect(
            Host,
            Port,
            [binary, {active, false}, {packet, raw}, {send_timeout, 500}],
            2000
        )
    of
        {ok, Sock} ->
            try
                case Mode of
                    content_length ->
                        Head = iolist_to_binary([
                            <<"POST /oversized HTTP/1.1\r\nHost: adv\r\nContent-Length: ">>,
                            integer_to_binary(?OVERSIZED_BODY_SIZE),
                            <<"\r\n\r\n">>
                        ]),
                        _ = gen_tcp:send(Sock, Head),
                        send_n_chunks(Sock, Chunk, ?OVERSIZED_BODY_SIZE div byte_size(Chunk));
                    chunked ->
                        Head =
                            <<"POST /oversized HTTP/1.1\r\nHost: adv\r\nTransfer-Encoding: chunked\r\n\r\n">>,
                        _ = gen_tcp:send(Sock, Head),
                        ChunkFrame = [
                            integer_to_binary(byte_size(Chunk), 16),
                            <<"\r\n">>,
                            Chunk,
                            <<"\r\n">>
                        ],
                        _ = send_n_chunks(
                            Sock, ChunkFrame, ?OVERSIZED_BODY_SIZE div byte_size(Chunk)
                        ),
                        _ = gen_tcp:send(Sock, <<"0\r\n\r\n">>)
                end,
                case h1_read_status(Sock, <<>>, 1500) of
                    {ok, 413} -> Acc1#{status_413 := maps:get(status_413, Acc1) + 1};
                    {ok, _Other} -> Acc1#{other_status := maps:get(other_status, Acc1) + 1};
                    {error, _} -> Acc1#{resets := maps:get(resets, Acc1) + 1}
                end
            after
                _ = gen_tcp:close(Sock)
            end;
        {error, _} ->
            Acc1
    end.

send_n_chunks(_Sock, _Data, 0) ->
    ok;
send_n_chunks(Sock, Data, N) ->
    case gen_tcp:send(Sock, Data) of
        ok -> send_n_chunks(Sock, Data, N - 1);
        {error, _} = E -> E
    end.

oversized_h2_conn(_Target, _Conn, _Chunk, _Iter, _DeadlineMs, Acc, Count) when Count >= 16 ->
    Acc;
oversized_h2_conn(Target, Conn, Chunk, Iter, DeadlineMs, Acc, Count) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            Acc1 = Acc#{attempted := maps:get(attempted, Acc) + 1},
            WithCL = ((Iter + Count) rem 2) =:= 0,
            BaseHs = [
                {<<":method">>, <<"POST">>},
                {<<":path">>, <<"/oversized">>},
                {<<":scheme">>, h2_scheme(Target)},
                {<<":authority">>, <<"adv">>}
            ],
            Hs =
                case WithCL of
                    true ->
                        BaseHs ++
                            [{<<"content-length">>, integer_to_binary(?OVERSIZED_BODY_SIZE)}];
                    false ->
                        BaseHs
                end,
            try h2:request(Conn, Hs, #{end_stream => false}) of
                {ok, StreamId} ->
                    EarlyStatus = send_h2_oversized_chunks(
                        Conn,
                        StreamId,
                        Chunk,
                        ?OVERSIZED_BODY_SIZE div byte_size(Chunk),
                        undefined
                    ),
                    case h2_await_status_or_reset(Conn, StreamId, EarlyStatus, 1500) of
                        {ok, 413} ->
                            Acc2 = Acc1#{status_413 := maps:get(status_413, Acc1) + 1},
                            oversized_h2_conn(
                                Target, Conn, Chunk, Iter, DeadlineMs, Acc2, Count + 1
                            );
                        {ok, _} ->
                            Acc2 = Acc1#{other_status := maps:get(other_status, Acc1) + 1},
                            oversized_h2_conn(
                                Target, Conn, Chunk, Iter, DeadlineMs, Acc2, Count + 1
                            );
                        {error, _} ->
                            Acc1#{resets := maps:get(resets, Acc1) + 1}
                    end;
                _ ->
                    Acc1#{resets := maps:get(resets, Acc1) + 1}
            catch
                exit:_ -> Acc1#{resets := maps:get(resets, Acc1) + 1}
            end
    end.

send_h2_oversized_chunks(_Conn, _StreamId, _Chunk, 0, Status) ->
    Status;
send_h2_oversized_chunks(Conn, StreamId, Chunk, N, Status0) ->
    case poll_h2_early_reply(Conn, StreamId, Status0) of
        {done, S} ->
            S;
        {continue, Status1} ->
            IsLast = N =:= 1,
            try h2:send_data(Conn, StreamId, Chunk, IsLast, #{block => 100}) of
                ok -> send_h2_oversized_chunks(Conn, StreamId, Chunk, N - 1, Status1);
                {error, _} -> Status1
            catch
                exit:_ -> Status1
            end
    end.

poll_h2_early_reply(Conn, StreamId, Status) ->
    receive
        {h2, Conn, {response, StreamId, S, _}} ->
            poll_h2_early_reply(Conn, StreamId, S);
        {h2, Conn, {data, StreamId, _, true}} when is_integer(Status) ->
            {done, Status};
        {h2, Conn, {stream_reset, StreamId, _}} ->
            {done, Status};
        {h2, Conn, {closed, _}} ->
            {done, Status}
    after 0 ->
        {continue, Status}
    end.

%%--------------------------------------------------------------------
%% 4. Slow reader (H1, H2)
%%--------------------------------------------------------------------

slow_reader_worker(Kind, #{protocol := h1, host := Host, port := Port}, DeadlineMs) ->
    Path = slow_reader_path(Kind),
    Req = iolist_to_binary([<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: adv\r\n\r\n">>]),
    case
        gen_tcp:connect(
            Host, Port, [binary, {active, false}, {packet, raw}, {recbuf, 4096}], 2000
        )
    of
        {ok, Sock} ->
            try
                _ = gen_tcp:send(Sock, Req),
                %% Intentionally stop reading until deadline so outbound backpressure holds.
                sleep_until(DeadlineMs),
                #{opened => 1}
            after
                _ = gen_tcp:close(Sock)
            end;
        {error, _} ->
            #{opened => 0}
    end;
slow_reader_worker(Kind, Target, DeadlineMs) ->
    Path = slow_reader_path(Kind),
    case raw_connect(Target, [{recbuf, 4096}]) of
        {ok, Trans, Sock} ->
            try
                %% Advertise a tiny 1024-byte stream window and never send WINDOW_UPDATE.
                Settings = h2_settings_frame([{4, 1024}]),
                ok = raw_send(Trans, Sock, [?H2_PREFACE, Settings, h2_settings_ack_frame()]),
                HeaderBlock = hpack_get_path(Path),
                HeadersFrame = h2_headers_frame(1, HeaderBlock, true, true),
                ok = raw_send(Trans, Sock, HeadersFrame),
                %% Stop reading and never send WINDOW_UPDATE until deadline.
                sleep_until(DeadlineMs),
                #{opened => 1}
            catch
                _:_ -> #{opened => 0}
            after
                raw_close(Trans, Sock)
            end;
        {error, _} ->
            #{opened => 0}
    end.

slow_reader_path(stream_large) -> <<"/stream_large">>;
slow_reader_path(bytes_64k) -> <<"/bytes/65536">>.

%%--------------------------------------------------------------------
%% 5. Disconnect churn (H1, H2)
%%--------------------------------------------------------------------

disconnect_churn_worker(#{protocol := h1, host := Host, port := Port}, DeadlineMs) ->
    Req = <<"GET /slow_sse HTTP/1.1\r\nHost: adv\r\n\r\n">>,
    churn_h1_loop(Host, Port, Req, DeadlineMs, #{aborts => 0});
disconnect_churn_worker(Target, DeadlineMs) ->
    churn_h2_loop(Target, DeadlineMs, #{aborts => 0}).

churn_h1_loop(Host, Port, Req, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, raw}], 2000) of
                {ok, Sock} ->
                    _ = gen_tcp:send(Sock, Req),
                    timer:sleep(5),
                    _ = gen_tcp:close(Sock),
                    churn_h1_loop(Host, Port, Req, DeadlineMs, Acc#{
                        aborts := maps:get(aborts, Acc) + 1
                    });
                {error, _} ->
                    timer:sleep(10),
                    churn_h1_loop(Host, Port, Req, DeadlineMs, Acc)
            end
    end.

churn_h2_loop(Target, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case good_connect(Target) of
                {ok, Conn} ->
                    Acc1 =
                        try
                            churn_h2_streams(Conn, DeadlineMs, 20, Acc)
                        after
                            catch h2:close(Conn)
                        end,
                    churn_h2_loop(Target, DeadlineMs, Acc1);
                {error, _} ->
                    timer:sleep(10),
                    churn_h2_loop(Target, DeadlineMs, Acc)
            end
    end.

churn_h2_streams(_Conn, _DeadlineMs, 0, Acc) ->
    Acc;
churn_h2_streams(Conn, DeadlineMs, Left, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            try h2:request(Conn, <<"GET">>, <<"/slow_sse">>, [{<<"host">>, <<"adv">>}]) of
                {ok, StreamId} ->
                    timer:sleep(5),
                    _ = catch h2:cancel(Conn, StreamId),
                    drain_h2_mailbox(Conn),
                    churn_h2_streams(Conn, DeadlineMs, Left - 1, Acc#{
                        aborts := maps:get(aborts, Acc) + 1
                    });
                _ ->
                    Acc
            catch
                exit:_ -> Acc
            end
    end.

drain_h2_mailbox(Conn) ->
    receive
        {h2, Conn, _} -> drain_h2_mailbox(Conn)
    after 0 ->
        ok
    end.

%%--------------------------------------------------------------------
%% 6. Malformed & flood frames (H1, H2)
%%--------------------------------------------------------------------

malformed_h1_worker(Kind, #{host := Host, port := Port}, DeadlineMs) ->
    Payload = malformed_h1_payload(Kind),
    malformed_h1_loop(Host, Port, Payload, DeadlineMs, #{
        sent => 0, rejected => 0, status_400 => 0, status_414 => 0, status_431 => 0, closed => 0
    }).

malformed_h1_payload(oversized_line) ->
    <<"GET /", (binary:copy(<<"a">>, 4096))/binary, " HTTP/1.1\r\nHost: adv\r\n\r\n">>;
malformed_h1_payload(huge_header) ->
    <<"GET / HTTP/1.1\r\nHost: adv\r\nX-Huge: ", (binary:copy(<<"b">>, 70000))/binary, "\r\n\r\n">>;
malformed_h1_payload(cl_te_conflict) ->
    <<"POST / HTTP/1.1\r\nHost: adv\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n">>;
malformed_h1_payload(invalid_chunk) ->
    <<"POST / HTTP/1.1\r\nHost: adv\r\nTransfer-Encoding: chunked\r\n\r\nZZZZ\r\nhello\r\n0\r\n\r\n">>.

malformed_h1_loop(Host, Port, Payload, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, raw}], 2000) of
                {ok, Sock} ->
                    Acc1 =
                        try
                            _ = gen_tcp:send(Sock, Payload),
                            AccS = Acc#{sent := maps:get(sent, Acc) + 1},
                            case h1_read_status(Sock, <<>>, 1000) of
                                {ok, 400} ->
                                    AccS#{
                                        rejected := maps:get(rejected, AccS) + 1,
                                        status_400 := maps:get(status_400, AccS) + 1
                                    };
                                {ok, 414} ->
                                    AccS#{
                                        rejected := maps:get(rejected, AccS) + 1,
                                        status_414 := maps:get(status_414, AccS) + 1
                                    };
                                {ok, 431} ->
                                    AccS#{
                                        rejected := maps:get(rejected, AccS) + 1,
                                        status_431 := maps:get(status_431, AccS) + 1
                                    };
                                {ok, S} when S >= 400, S < 500 ->
                                    AccS#{rejected := maps:get(rejected, AccS) + 1};
                                {error, closed} ->
                                    AccS#{
                                        rejected := maps:get(rejected, AccS) + 1,
                                        closed := maps:get(closed, AccS) + 1
                                    };
                                _ ->
                                    AccS
                            end
                        after
                            close_no_timewait(gen_tcp, Sock)
                        end,
                    malformed_h1_loop(Host, Port, Payload, DeadlineMs, Acc1);
                {error, _} ->
                    timer:sleep(10),
                    malformed_h1_loop(Host, Port, Payload, DeadlineMs, Acc)
            end
    end.

malformed_h2_worker(Kind, Target, DeadlineMs) ->
    malformed_h2_loop(
        Kind,
        Target,
        DeadlineMs,
        #{attempts => 0, goaways => 0, enhance_your_calm => 0, closed => 0}
    ).

malformed_h2_loop(Kind, Target, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case raw_connect(Target, []) of
                {ok, Trans, Sock} ->
                    Acc1 =
                        try
                            send_h2_flood(Kind, Trans, Sock),
                            AccA = Acc#{attempts := maps:get(attempts, Acc) + 1},
                            case read_h2_goaway(Trans, Sock, <<>>, 400) of
                                {goaway, ?H2_ERR_ENHANCE_YOUR_CALM} ->
                                    AccA#{
                                        goaways := maps:get(goaways, AccA) + 1,
                                        enhance_your_calm := maps:get(enhance_your_calm, AccA) + 1
                                    };
                                {goaway, _Code} ->
                                    AccA#{goaways := maps:get(goaways, AccA) + 1};
                                closed ->
                                    AccA#{closed := maps:get(closed, AccA) + 1};
                                timeout ->
                                    AccA
                            end
                        catch
                            _:_ -> Acc#{closed := maps:get(closed, Acc) + 1}
                        after
                            close_no_timewait(Trans, Sock)
                        end,
                    malformed_h2_loop(Kind, Target, DeadlineMs, Acc1);
                {error, _} ->
                    timer:sleep(10),
                    malformed_h2_loop(Kind, Target, DeadlineMs, Acc)
            end
    end.

send_h2_flood(rapid_reset, Trans, Sock) ->
    Hdr = hpack_get_path(<<"/">>),
    Frames = [
        [h2_headers_frame(S, Hdr, true, true), h2_rst_stream_frame(S, ?H2_ERR_CANCEL)]
     || S <- lists:seq(1, 279, 2)
    ],
    _ = raw_send(Trans, Sock, [?H2_PREFACE, h2_settings_frame([]), Frames]);
send_h2_flood(ping_flood, Trans, Sock) ->
    Pings = [h2_ping_frame(<<N:64>>) || N <- lists:seq(1, 35)],
    _ = raw_send(Trans, Sock, [?H2_PREFACE, h2_settings_frame([]), Pings]);
send_h2_flood(settings_flood, Trans, Sock) ->
    Settings = [h2_settings_frame([]) || _ <- lists:seq(1, 35)],
    _ = raw_send(Trans, Sock, [?H2_PREFACE, Settings]);
send_h2_flood(continuation_flood, Trans, Sock) ->
    InitHdr = hpack_get_path(<<"/">>),
    PadBlock = cached_hpack_pad_block(),
    First = h2_headers_frame(1, InitHdr, true, false),
    Conts = [h2_continuation_frame(1, PadBlock, false) || _ <- lists:seq(1, 20)],
    _ = raw_send(Trans, Sock, [?H2_PREFACE, h2_settings_frame([]), First, Conts]).

read_h2_goaway(Trans, Sock, Buf, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    read_h2_goaway_loop(Trans, Sock, Buf, Deadline).

read_h2_goaway_loop(Trans, Sock, Buf, Deadline) ->
    case scan_h2_frames(Buf) of
        {goaway, ErrCode} ->
            {goaway, ErrCode};
        {more, Rest} ->
            Rem = Deadline - erlang:monotonic_time(millisecond),
            case Rem =< 0 of
                true ->
                    timeout;
                false ->
                    case raw_recv(Trans, Sock, min(100, Rem)) of
                        {ok, Data} ->
                            read_h2_goaway_loop(
                                Trans, Sock, <<Rest/binary, Data/binary>>, Deadline
                            );
                        {error, timeout} ->
                            read_h2_goaway_loop(Trans, Sock, Rest, Deadline);
                        {error, _} ->
                            closed
                    end
            end
    end.

scan_h2_frames(<<Len:24, Type:8, _Flags:8, _R:1, _StreamId:31, Rest/binary>>) when
    byte_size(Rest) >= Len
->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    case Type of
        ?H2_FRAME_GOAWAY when Len >= 8 ->
            <<_:32, ErrCode:32, _/binary>> = Payload,
            {goaway, ErrCode};
        _ ->
            scan_h2_frames(Tail)
    end;
scan_h2_frames(Buf) ->
    {more, Buf}.

%%--------------------------------------------------------------------
%% 7. Noisy neighbor + handler crashes + connection churn (H1, H2)
%%--------------------------------------------------------------------

noisy_neighbor_worker(slow, Target, DeadlineMs) ->
    path_loop(
        Target, <<"/slow">>, 0, DeadlineMs, #{slow_ok => 0, slow_err => 0}, slow_ok, slow_err
    );
noisy_neighbor_worker(crash, Target, DeadlineMs) ->
    crash_loop(Target, DeadlineMs, #{status_500 => 0, crash_other => 0});
noisy_neighbor_worker(conn_churn, Target, DeadlineMs) ->
    conn_churn_loop(Target, DeadlineMs, #{churn_ok => 0, churn_err => 0}).

path_loop(Target, Path, SleepMs, DeadlineMs, Acc, OkKey, ErrKey) ->
    case good_connect(Target) of
        {ok, Handle} ->
            try
                path_loop_conn(Target, Handle, Path, SleepMs, DeadlineMs, Acc, OkKey, ErrKey)
            after
                good_close(Target, Handle)
            end;
        {error, _} ->
            Acc
    end.

path_loop_conn(Target, Handle, Path, SleepMs, DeadlineMs, Acc, OkKey, ErrKey) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case simple_get(Target, Handle, Path) of
                {ok, 200, keep_alive} ->
                    maybe_sleep(SleepMs),
                    path_loop_conn(
                        Target,
                        Handle,
                        Path,
                        SleepMs,
                        DeadlineMs,
                        Acc#{OkKey := maps:get(OkKey, Acc) + 1},
                        OkKey,
                        ErrKey
                    );
                {ok, 200, close} ->
                    good_close(Target, Handle),
                    maybe_sleep(SleepMs),
                    path_loop(
                        Target,
                        Path,
                        SleepMs,
                        DeadlineMs,
                        Acc#{OkKey := maps:get(OkKey, Acc) + 1},
                        OkKey,
                        ErrKey
                    );
                _ ->
                    good_close(Target, Handle),
                    Acc#{ErrKey := maps:get(ErrKey, Acc) + 1}
            end
    end.

crash_loop(Target, DeadlineMs, Acc) ->
    case good_connect(Target) of
        {ok, Handle} ->
            try
                crash_loop_conn(Target, Handle, DeadlineMs, Acc)
            after
                good_close(Target, Handle)
            end;
        {error, _} ->
            Acc
    end.

crash_loop_conn(Target, Handle, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case simple_get(Target, Handle, <<"/crash">>) of
                {ok, 500, keep_alive} ->
                    timer:sleep(5),
                    crash_loop_conn(Target, Handle, DeadlineMs, Acc#{
                        status_500 := maps:get(status_500, Acc) + 1
                    });
                {ok, 500, close} ->
                    good_close(Target, Handle),
                    timer:sleep(5),
                    crash_loop(Target, DeadlineMs, Acc#{
                        status_500 := maps:get(status_500, Acc) + 1
                    });
                _ ->
                    good_close(Target, Handle),
                    timer:sleep(5),
                    crash_loop(Target, DeadlineMs, Acc#{
                        crash_other := maps:get(crash_other, Acc) + 1
                    })
            end
    end.

conn_churn_loop(Target, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case good_connect(Target) of
                {ok, Handle} ->
                    Res = simple_get(Target, Handle, <<"/">>),
                    good_close(Target, Handle),
                    Acc1 =
                        case Res of
                            {ok, 200, _} -> Acc#{churn_ok := maps:get(churn_ok, Acc) + 1};
                            _ -> Acc#{churn_err := maps:get(churn_err, Acc) + 1}
                        end,
                    %% Pace tight connect/close churn so loopback runs do not
                    %% exhaust macOS's 16k ephemeral TIME_WAIT pool before the
                    %% following scenario starts.
                    timer:sleep(2),
                    conn_churn_loop(Target, DeadlineMs, Acc1);
                {error, _} ->
                    timer:sleep(5),
                    conn_churn_loop(Target, DeadlineMs, Acc#{
                        churn_err := maps:get(churn_err, Acc) + 1
                    })
            end
    end.

%%--------------------------------------------------------------------
%% 8. Overload shedding (H1, H2)
%%--------------------------------------------------------------------

overload_worker(Target, DeadlineMs) ->
    Acc0 = #{requests => 0, status_200 => 0, status_503 => 0, errors => 0},
    case good_connect(Target) of
        {ok, Handle} ->
            try
                overload_loop(Target, Handle, DeadlineMs, Acc0)
            after
                good_close(Target, Handle)
            end;
        {error, _} ->
            Acc0#{errors => 1}
    end.

overload_loop(Target, Handle, DeadlineMs, Acc) ->
    case erlang:monotonic_time(millisecond) >= DeadlineMs of
        true ->
            Acc;
        false ->
            case simple_get(Target, Handle, <<"/shed">>) of
                {ok, 200, keep_alive} ->
                    overload_loop(Target, Handle, DeadlineMs, Acc#{
                        requests := maps:get(requests, Acc) + 1,
                        status_200 := maps:get(status_200, Acc) + 1
                    });
                {ok, 503, keep_alive} ->
                    overload_loop(Target, Handle, DeadlineMs, Acc#{
                        requests := maps:get(requests, Acc) + 1,
                        status_503 := maps:get(status_503, Acc) + 1
                    });
                {ok, Status, close} when Status =:= 200; Status =:= 503 ->
                    good_close(Target, Handle),
                    Key =
                        case Status of
                            200 -> status_200;
                            503 -> status_503
                        end,
                    Acc1 = Acc#{
                        requests := maps:get(requests, Acc) + 1,
                        Key := maps:get(Key, Acc) + 1
                    },
                    case good_connect(Target) of
                        {ok, Handle2} -> overload_loop(Target, Handle2, DeadlineMs, Acc1);
                        {error, _} -> Acc1
                    end;
                _ ->
                    good_close(Target, Handle),
                    Acc1 = Acc#{errors := maps:get(errors, Acc) + 1},
                    case good_connect(Target) of
                        {ok, Handle2} -> overload_loop(Target, Handle2, DeadlineMs, Acc1);
                        {error, _} -> Acc1
                    end
            end
    end.

%%====================================================================
%% Wire helpers (H1 / H2 / raw TLS)
%%====================================================================

simple_get(#{protocol := h1}, Sock, Path) ->
    Req = iolist_to_binary([<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: adv\r\n\r\n">>]),
    case gen_tcp:send(Sock, Req) of
        ok -> h1_read_response(Sock, <<>>, 5000);
        Error -> Error
    end;
simple_get(#{protocol := _}, Conn, Path) ->
    try h2:request(Conn, <<"GET">>, Path, [{<<"host">>, <<"adv">>}]) of
        {ok, StreamId} ->
            case h2_await_status(Conn, StreamId, undefined, 5000) of
                {ok, Status} -> {ok, Status, keep_alive};
                {error, _} = E -> E
            end;
        Error ->
            Error
    catch
        exit:{Reason, _} -> {error, Reason}
    end.

h1_read_response(Sock, Buf, Timeout) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [Headers, Rest] ->
            Status = parse_h1_status(Headers),
            KeepAlive =
                case has_connection_close(Headers) of
                    true -> close;
                    false -> keep_alive
                end,
            BodyRes =
                case is_chunked(Headers) of
                    true -> h1_read_chunked(Sock, Rest, Timeout);
                    false -> h1_read_body(Sock, Rest, content_length(Headers), Timeout)
                end,
            case BodyRes of
                ok -> {ok, Status, KeepAlive};
                {error, _} = E -> E
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} -> h1_read_response(Sock, <<Buf/binary, Data/binary>>, Timeout);
                {error, _} = E -> E
            end
    end.

h1_read_status(Sock, Buf, Timeout) ->
    case binary:split(Buf, <<"\r\n">>) of
        [StatusLine, _Rest] ->
            {ok, parse_h1_status(StatusLine)};
        [_] ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} -> h1_read_status(Sock, <<Buf/binary, Data/binary>>, Timeout);
                {error, _} = E -> E
            end
    end.

parse_h1_status(Headers) ->
    case binary:split(Headers, <<"\r\n">>) of
        [StatusLine | _] ->
            case binary:split(StatusLine, <<" ">>, [global]) of
                [_, CodeBin | _] ->
                    try binary_to_integer(CodeBin) of
                        Code -> Code
                    catch
                        _:_ -> 0
                    end;
                _ ->
                    0
            end;
        _ ->
            0
    end.

h1_read_body(_Sock, Body, Len, _Timeout) when byte_size(Body) >= Len ->
    ok;
h1_read_body(Sock, Body, Len, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, Data} -> h1_read_body(Sock, <<Body/binary, Data/binary>>, Len, Timeout);
        {error, _} = E -> E
    end.

h1_read_chunked(Sock, Buf, Timeout) ->
    case binary:match(Buf, <<"0\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, Timeout) of
                {ok, Data} -> h1_read_chunked(Sock, <<Buf/binary, Data/binary>>, Timeout);
                {error, _} = E -> E
            end;
        _ ->
            ok
    end.

is_chunked(Headers) ->
    binary:match(string:lowercase(Headers), <<"transfer-encoding: chunked">>) =/= nomatch.

has_connection_close(Headers) ->
    binary:match(string:lowercase(Headers), <<"connection: close">>) =/= nomatch.

content_length(Headers) ->
    Lower = string:lowercase(Headers),
    case binary:match(Lower, <<"content-length:">>) of
        nomatch ->
            0;
        {Start, MLen} ->
            Tail = binary:part(Lower, Start + MLen, byte_size(Lower) - Start - MLen),
            [Val | _] = binary:split(Tail, <<"\r\n">>),
            binary_to_integer(string:trim(Val))
    end.

h2_await_status(Conn, StreamId, Status, Timeout) ->
    receive
        {h2, Conn, {response, StreamId, S, _}} ->
            h2_await_status(Conn, StreamId, S, Timeout);
        {h2, Conn, {data, StreamId, _, true}} ->
            {ok, Status};
        {h2, Conn, {trailers, StreamId, _}} ->
            {ok, Status};
        {h2, Conn, {data, StreamId, _, false}} ->
            h2_await_status(Conn, StreamId, Status, Timeout);
        {h2, Conn, {stream_reset, StreamId, Reason}} ->
            {error, {stream_reset, Reason}};
        {h2, Conn, {closed, Reason}} ->
            {error, {closed, Reason}};
        {h2, Conn, _Other} ->
            h2_await_status(Conn, StreamId, Status, Timeout)
    after Timeout ->
        {error, timeout}
    end.

%% Like h2_await_status, but if a 413 response arrived before RST_STREAM(NO_ERROR)
%% (RFC 9113 s8.1 early response), treat the captured status as success.
h2_await_status_or_reset(Conn, StreamId, Status, Timeout) ->
    receive
        {h2, Conn, {response, StreamId, S, _}} ->
            h2_await_status_or_reset(Conn, StreamId, S, Timeout);
        {h2, Conn, {data, StreamId, _, true}} when is_integer(Status) ->
            {ok, Status};
        {h2, Conn, {stream_reset, StreamId, _Reason}} when is_integer(Status) ->
            {ok, Status};
        {h2, Conn, {stream_reset, StreamId, Reason}} ->
            {error, {stream_reset, Reason}};
        {h2, Conn, {data, StreamId, _, false}} ->
            h2_await_status_or_reset(Conn, StreamId, Status, Timeout);
        {h2, Conn, {closed, _Reason}} when is_integer(Status) ->
            {ok, Status};
        {h2, Conn, {closed, Reason}} ->
            {error, {closed, Reason}};
        {h2, Conn, _Other} ->
            h2_await_status_or_reset(Conn, StreamId, Status, Timeout)
    after Timeout ->
        case is_integer(Status) of
            true -> {ok, Status};
            false -> {error, timeout}
        end
    end.

raw_connect(#{protocol := h2tls, host := Host, port := Port}, ExtraOpts) ->
    SslOpts =
        [
            binary,
            {active, false},
            {packet, raw},
            {verify, verify_none},
            {alpn_advertised_protocols, [<<"h2">>]}
        ] ++ ExtraOpts,
    case ssl:connect(Host, Port, SslOpts, 3000) of
        {ok, Sock} -> {ok, ssl, Sock};
        {error, _} = E -> E
    end;
raw_connect(#{host := Host, port := Port}, ExtraOpts) ->
    TcpOpts = [binary, {active, false}, {packet, raw}, {nodelay, true}] ++ ExtraOpts,
    case gen_tcp:connect(Host, Port, TcpOpts, 3000) of
        {ok, Sock} -> {ok, gen_tcp, Sock};
        {error, _} = E -> E
    end.

raw_send(gen_tcp, Sock, Data) -> gen_tcp:send(Sock, Data);
raw_send(ssl, Sock, Data) -> ssl:send(Sock, Data).

raw_recv(gen_tcp, Sock, Timeout) -> gen_tcp:recv(Sock, 0, Timeout);
raw_recv(ssl, Sock, Timeout) -> ssl:recv(Sock, 0, Timeout).

raw_close(gen_tcp, Sock) ->
    _ = gen_tcp:close(Sock),
    ok;
raw_close(ssl, Sock) ->
    _ = ssl:close(Sock),
    ok.

%% Release client-side ephemeral ports immediately on high-churn hostile
%% teardown so loopback suites do not exhaust macOS's 16k TIME_WAIT pool.
close_no_timewait(gen_tcp, Sock) ->
    _ = inet:setopts(Sock, [{linger, {true, 0}}]),
    _ = gen_tcp:close(Sock),
    ok;
close_no_timewait(ssl, Sock) ->
    _ = ssl:close(Sock),
    ok.

h2_scheme(#{protocol := h2tls}) -> <<"https">>;
h2_scheme(_) -> <<"http">>.

%%====================================================================
%% Raw HTTP/2 frame & minimal HPACK encoders (RFC 9113 / RFC 7541)
%%====================================================================

h2_settings_frame(Pairs) ->
    Payload = iolist_to_binary([<<Id:16, Val:32>> || {Id, Val} <- Pairs]),
    Len = byte_size(Payload),
    <<Len:24, ?H2_FRAME_SETTINGS:8, 0:8, 0:1, 0:31, Payload/binary>>.

h2_settings_ack_frame() ->
    <<0:24, ?H2_FRAME_SETTINGS:8, ?H2_FLAG_ACK:8, 0:1, 0:31>>.

h2_headers_frame(StreamId, Block, EndStream, EndHeaders) ->
    Flags =
        (case EndStream of
            true -> ?H2_FLAG_END_STREAM;
            false -> 0
        end) bor
            (case EndHeaders of
                true -> ?H2_FLAG_END_HEADERS;
                false -> 0
            end),
    Len = byte_size(Block),
    <<Len:24, ?H2_FRAME_HEADERS:8, Flags:8, 0:1, StreamId:31, Block/binary>>.

h2_continuation_frame(StreamId, Block, EndHeaders) ->
    Flags =
        case EndHeaders of
            true -> ?H2_FLAG_END_HEADERS;
            false -> 0
        end,
    Len = byte_size(Block),
    <<Len:24, ?H2_FRAME_CONTINUATION:8, Flags:8, 0:1, StreamId:31, Block/binary>>.

h2_rst_stream_frame(StreamId, ErrCode) ->
    <<4:24, ?H2_FRAME_RST_STREAM:8, 0:8, 0:1, StreamId:31, ErrCode:32>>.

h2_ping_frame(<<Data:8/binary>>) ->
    <<8:24, ?H2_FRAME_PING:8, 0:8, 0:1, 0:31, Data/binary>>.

%% RFC 7541 static table:
%%   0x82 = :method GET (index 2)
%%   0x84 = :path / (index 4)
%%   0x86 = :scheme http (index 6)
%%   0x04 <len> <path> = literal without indexing, name index 4 (:path)
%%   0x01 <len> <auth> = literal without indexing, name index 1 (:authority)
hpack_get_path(<<"/">>) ->
    <<16#82, 16#84, 16#86, 16#01, 3, "adv">>;
hpack_get_path(Path) when byte_size(Path) < 127 ->
    PLen = byte_size(Path),
    <<16#82, 16#04, PLen:8, Path/binary, 16#86, 16#01, 3, "adv">>.

%% ~16 KiB HPACK literal-without-indexing block for CONTINUATION flood.
cached_hpack_pad_block() ->
    case persistent_term:get({?MODULE, hpack_pad_block}, undefined) of
        undefined ->
            %% Literal without indexing, new name: 0x00 <name_len> <name> <val_len> <val>
            Field = <<0, 5, "x-pad", 120, (binary:copy(<<"p">>, 120))/binary>>,
            Block = binary:copy(Field, 128),
            persistent_term:put({?MODULE, hpack_pad_block}, Block),
            Block;
        Block ->
            Block
    end.

cached_bytes(Size) ->
    case persistent_term:get({?MODULE, bytes, Size}, undefined) of
        undefined ->
            Bin = binary:copy(<<"a">>, Size),
            persistent_term:put({?MODULE, bytes, Size}, Bin),
            Bin;
        Bin ->
            Bin
    end.

%%====================================================================
%% Result assembly, persistence, and comparison
%%====================================================================

resolve_scenarios(Protocol, Opts) ->
    Supported = scenarios_for(Protocol),
    case maps:find(scenarios, Opts) of
        {ok, List} when is_list(List) ->
            [S || S <- List, lists:member(S, Supported)];
        error ->
            case maps:get(scenario, Opts, all) of
                all -> Supported;
                S when is_atom(S) -> [S || lists:member(S, Supported)]
            end
    end.

scenarios_for(h1) ->
    [
        slowloris,
        slow_upload_backpressure,
        oversized_body_flood,
        slow_reader,
        disconnect_churn,
        malformed_flood,
        noisy_neighbor_crash,
        overload_shedding
    ];
scenarios_for(_H2) ->
    [
        slow_upload_backpressure,
        oversized_body_flood,
        slow_reader,
        disconnect_churn,
        malformed_flood,
        noisy_neighbor_crash,
        overload_shedding
    ].

build_result(Mode, Opts, Baselines, Scenarios) ->
    Passed = length([S || #{verdict := pass} = S <- Scenarios]),
    Total = length(Scenarios),
    Failed = Total - Passed,
    OverallVerdict =
        case Failed of
            0 -> pass;
            _ -> fail
        end,
    #{
        schema_version => 1,
        timestamp => iso8601_now(),
        otp_release => list_to_binary(erlang:system_info(otp_release)),
        erts_version => list_to_binary(erlang:system_info(version)),
        git_sha => git_cmd("git rev-parse --short HEAD"),
        git_branch => git_cmd("git rev-parse --abbrev-ref HEAD"),
        mode => Mode,
        opts => #{
            duration_ms => maps:get(duration_ms, Opts, ?DEFAULT_DURATION_MS),
            good_connections => maps:get(good_connections, Opts, ?DEFAULT_GOOD_CONNS)
        },
        baselines => Baselines,
        scenarios => Scenarios,
        summary => #{
            total => Total,
            passed => Passed,
            failed => Failed,
            verdict => OverallVerdict
        }
    }.

merge_results([First | _] = Results) ->
    Baselines = lists:foldl(
        fun(R, Acc) -> maps:merge(Acc, maps:get(baselines, R, #{})) end,
        #{},
        Results
    ),
    Scenarios = lists:flatmap(fun(R) -> maps:get(scenarios, R, []) end, Results),
    Passed = length([S || #{verdict := pass} = S <- Scenarios]),
    Total = length(Scenarios),
    Failed = Total - Passed,
    First#{
        timestamp => iso8601_now(),
        baselines => Baselines,
        scenarios => Scenarios,
        summary => #{
            total => Total,
            passed => Passed,
            failed => Failed,
            verdict =>
                case Failed of
                    0 -> pass;
                    _ -> fail
                end
        }
    }.

resolve_result(Map) when is_map(Map) ->
    Map;
resolve_result(Path) ->
    {ok, Map} = load(Path),
    Map.

index_scenarios(Scenarios) ->
    maps:from_list([
        {{maps:get(protocol, S), maps:get(scenario, S)}, S}
     || S <- Scenarios
    ]).

compare_scenario(Base, Curr) ->
    Key = {maps:get(protocol, Curr), maps:get(scenario, Curr)},
    BaseV = maps:get(verdict, Base),
    CurrV = maps:get(verdict, Curr),
    BaseGood = maps:get(good, Base),
    CurrGood = maps:get(good, Curr),
    BaseSrv = maps:get(server, Base),
    CurrSrv = maps:get(server, Curr),
    BaseP99 = max(1, maps:get(p99_us, BaseGood, 1)),
    CurrP99 = maps:get(p99_us, CurrGood, 0),
    P99Pct = round_float((CurrP99 - BaseP99) * 100.0 / BaseP99, 1),
    BaseRps = maps:get(rps, BaseGood, 0.0),
    CurrRps = maps:get(rps, CurrGood, 0.0),
    RpsPct =
        case BaseRps > 0.0 of
            true -> round_float((CurrRps - BaseRps) * 100.0 / BaseRps, 1);
            false -> 0.0
        end,
    BaseMem = num_or_zero(maps:get(peak_memory_mb, BaseSrv, 0.0)),
    CurrMem = num_or_zero(maps:get(peak_memory_mb, CurrSrv, 0.0)),
    MemDelta = round_float(CurrMem - BaseMem, 2),
    BaseBin = num_or_zero(maps:get(peak_binary_mb, BaseSrv, 0.0)),
    CurrBin = num_or_zero(maps:get(peak_binary_mb, CurrSrv, 0.0)),
    BinDelta = round_float(CurrBin - BaseBin, 2),
    Regs0 = [],
    Regs1 =
        case CurrV of
            fail -> [{Key, {verdict, BaseV, fail}} | Regs0];
            pass -> Regs0
        end,
    Regs2 =
        case CurrP99 > BaseP99 * 1.25 andalso (CurrP99 - BaseP99) > 500 of
            true -> [{Key, {p99_regressed, BaseP99, CurrP99}} | Regs1];
            false -> Regs1
        end,
    Regs3 =
        case BaseRps > 0.0 andalso CurrRps < BaseRps * 0.80 of
            true -> [{Key, {rps_regressed, BaseRps, CurrRps}} | Regs2];
            false -> Regs2
        end,
    Regs4 =
        case BaseMem > 0.0 andalso CurrMem > BaseMem * 1.50 andalso MemDelta > 16.0 of
            true -> [{Key, {memory_regressed, BaseMem, CurrMem}} | Regs3];
            false -> Regs3
        end,
    Row = #{
        protocol => maps:get(protocol, Curr),
        scenario => maps:get(scenario, Curr),
        status => compared,
        baseline_verdict => BaseV,
        current_verdict => CurrV,
        baseline_p99_us => BaseP99,
        current_p99_us => CurrP99,
        p99_change_pct => P99Pct,
        baseline_rps => BaseRps,
        current_rps => CurrRps,
        rps_change_pct => RpsPct,
        baseline_peak_memory_mb => BaseMem,
        current_peak_memory_mb => CurrMem,
        memory_delta_mb => MemDelta,
        baseline_peak_binary_mb => BaseBin,
        current_peak_binary_mb => CurrBin,
        binary_delta_mb => BinDelta
    },
    {Row, lists:reverse(Regs4)}.

encode_json(Term) ->
    Clean = to_json_term(Term),
    case erlang:function_exported(json, format, 1) of
        true -> json:format(Clean);
        false -> [json:encode(Clean), <<"\n">>]
    end.

to_json_term(undefined) ->
    null;
to_json_term(B) when is_boolean(B) ->
    B;
to_json_term(A) when is_atom(A) ->
    atom_to_binary(A, utf8);
to_json_term(N) when is_integer(N); is_float(N) ->
    N;
to_json_term(Bin) when is_binary(Bin) ->
    Bin;
to_json_term(Map) when is_map(Map) ->
    maps:fold(
        fun(K, V, Acc) ->
            Acc#{to_json_key(K) => to_json_term(V)}
        end,
        #{},
        Map
    );
to_json_term(List) when is_list(List) ->
    [to_json_term(E) || E <- List];
to_json_term(Other) ->
    iolist_to_binary(io_lib:format("~tp", [Other])).

to_json_key(K) when is_binary(K) -> K;
to_json_key(K) when is_atom(K) -> atom_to_binary(K, utf8);
to_json_key(K) -> iolist_to_binary(io_lib:format("~tp", [K])).

normalize_decoded_json(Map) when is_map(Map) ->
    #{
        schema_version => maps:get(<<"schema_version">>, Map, 1),
        timestamp => maps:get(<<"timestamp">>, Map, <<"unknown">>),
        otp_release => maps:get(<<"otp_release">>, Map, <<"unknown">>),
        erts_version => maps:get(<<"erts_version">>, Map, <<"unknown">>),
        git_sha => maps:get(<<"git_sha">>, Map, <<"unknown">>),
        git_branch => maps:get(<<"git_branch">>, Map, <<"unknown">>),
        mode => bin_to_known_atom(maps:get(<<"mode">>, Map, <<"in_vm">>)),
        opts => atomize_shallow_map(maps:get(<<"opts">>, Map, #{})),
        baselines => maps:fold(
            fun(K, V, Acc) -> Acc#{bin_to_known_atom(K) => atomize_shallow_map(V)} end,
            #{},
            maps:get(<<"baselines">>, Map, #{})
        ),
        scenarios => [normalize_json_scenario(S) || S <- maps:get(<<"scenarios">>, Map, [])],
        summary => normalize_json_summary(maps:get(<<"summary">>, Map, #{}))
    }.

normalize_json_scenario(S) ->
    #{
        scenario => bin_to_known_atom(maps:get(<<"scenario">>, S)),
        protocol => bin_to_known_atom(maps:get(<<"protocol">>, S)),
        verdict => bin_to_known_atom(maps:get(<<"verdict">>, S)),
        reasons => maps:get(<<"reasons">>, S, []),
        good => atomize_shallow_map(maps:get(<<"good">>, S, #{})),
        hostile => atomize_shallow_map(maps:get(<<"hostile">>, S, #{})),
        server => atomize_shallow_map(maps:get(<<"server">>, S, #{}))
    }.

normalize_json_summary(M) ->
    #{
        total => maps:get(<<"total">>, M, 0),
        passed => maps:get(<<"passed">>, M, 0),
        failed => maps:get(<<"failed">>, M, 0),
        verdict => bin_to_known_atom(maps:get(<<"verdict">>, M, <<"fail">>))
    }.

atomize_shallow_map(M) when is_map(M) ->
    maps:fold(
        fun(K, V, Acc) ->
            Val =
                case V of
                    null -> undefined;
                    _ -> V
                end,
            Acc#{bin_to_known_atom(K) => Val}
        end,
        #{},
        M
    ).

bin_to_known_atom(B) when is_binary(B) ->
    try binary_to_existing_atom(B, utf8) of
        A -> A
    catch
        error:badarg -> B
    end;
bin_to_known_atom(A) ->
    A.

%%====================================================================
%% Small helpers
%%====================================================================

maybe_report(Result, Opts) ->
    case maps:get(quiet, Opts, false) of
        true -> ok;
        false -> report(Result)
    end.

maybe_save(Result, Opts) ->
    case maps:get(out, Opts, undefined) of
        undefined ->
            ok;
        Path ->
            {ok, _} = save(Path, Result),
            ok
    end.

silence_handler_crash_logs() ->
    #{level := OldLevel} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, critical),
    OldLevel.

restore_logger_level(OldLevel) ->
    _ = logger:set_primary_config(level, OldLevel),
    ok.

iso8601_now() ->
    list_to_binary(
        calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}])
    ).

git_cmd(Cmd) ->
    case string:trim(os:cmd(Cmd ++ " 2>/dev/null")) of
        "" -> <<"unknown">>;
        S -> list_to_binary(S)
    end.

sleep_until(DeadlineMs) ->
    Rem = DeadlineMs - erlang:monotonic_time(millisecond),
    case Rem > 0 of
        true -> timer:sleep(Rem);
        false -> ok
    end.

maybe_sleep(0) -> ok;
maybe_sleep(Ms) -> timer:sleep(Ms).

bytes_to_mb(Bytes) ->
    round_float(Bytes / (1024.0 * 1024.0), 2).

round_float(Val, Decimals) ->
    Scale = math:pow(10, Decimals),
    round(Val * Scale) / Scale.

percentile([], _P) ->
    0;
percentile(Sorted, P) ->
    N = length(Sorted),
    Idx = max(1, min(N, round(P / 100 * N))),
    lists:nth(Idx, Sorted).

max_list([]) -> 0;
max_list(L) -> lists:last(L).

num_or_zero(N) when is_number(N) -> N;
num_or_zero(_) -> 0.0.

is_json_path(Path) ->
    lists:suffix(".json", string:lowercase(Path)).

to_string(A) when is_atom(A) -> atom_to_list(A);
to_string(B) when is_binary(B) -> binary_to_list(B);
to_string(L) when is_list(L) -> L.

fmt_bin(Fmt, Args) ->
    iolist_to_binary(io_lib:format(Fmt, Args)).

fmt_opt_float(undefined) -> "-";
fmt_opt_float(V) -> lists:flatten(io_lib:format("~.1f", [float(V)])).

fmt_signed_float(V) when V >= 0 ->
    lists:flatten(io_lib:format("+~.1f", [float(V)]));
fmt_signed_float(V) ->
    lists:flatten(io_lib:format("~.1f", [float(V)])).

fmt_opt_int(undefined) -> "-";
fmt_opt_int(V) -> integer_to_list(V).
