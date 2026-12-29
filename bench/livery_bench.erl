-module(livery_bench).
-moduledoc """
Latency/throughput benchmark harness for Livery.

Drives keep-alive load against a reference handler served by
`livery_h1`, `livery_h2` (h2c), or `livery_h3`, and reports request
count, throughput, and p50/p90/p99/max latency. `compare/2`
implements the >10% p99 regression gate from the rewrite plan.

Run it from a shell (interactively, not via `halt/0`, so the
listener tears down cleanly):

```
rebar3 as bench shell
1> livery_bench:run().                          %% H1, defaults
2> livery_bench:run(#{protocol => h2}).
3> livery_bench:run_all(#{connections => 100, duration_ms => 5000}).
```

`run/0,1` returns a metrics map; `run_all/0,1` returns
`[{Protocol, Metrics}]`. Persist a metrics map as a baseline and
pass it to `compare/2` to gate future runs.
""".

-export([run/0, run/1, run_all/0, run_all/1, compare/2, report/1]).
-export([profile/2, sweep/3, compare_servers/0, compare_servers/1]).
-export([compare_servers_to_file/2, serve/3]).

-define(RAW_REQUEST, <<"GET / HTTP/1.1\r\nHost: bench\r\n\r\n">>).

%% @doc Run H1 with defaults: 50 connections for 3 seconds.
run() ->
    run(#{}).

%% @doc Run the benchmark for one protocol. Options: `protocol'
%% (`h1' | `h2' | `h3', default `h1'), `server' (`livery' | `cowboy' |
%% `roadrunner', default `livery'), `workload' (`tiny' | `bytes1k' |
%% `bytes10k' | `bytes100k' | `echo' | `form' | `gzip' | `post1m',
%% default `tiny'), `connections', `duration_ms', `warmup_ms', `port'.
run(Opts) ->
    Protocol = maps:get(protocol, Opts, h1),
    Server = maps:get(server, Opts, livery),
    Workload = maps:get(workload, Opts, tiny),
    Conns = maps:get(connections, Opts, 50),
    Duration = maps:get(duration_ms, Opts, 3000),
    Warmup = maps:get(warmup_ms, Opts, 500),
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = ensure_started(Server, Protocol),
    {ok, Listener} = start_listener(Server, Protocol, Opts),
    try
        Port = listener_port(Server, Protocol, Listener),
        ReqSpec = build_req_spec(Workload),
        %% warmup, discarded
        _ = drive(Protocol, Port, ReqSpec, Conns, Warmup),
        {Lats, Count, Reconns} = drive(Protocol, Port, ReqSpec, Conns, Duration),
        Metrics0 = metrics(Protocol, Lats, Count, Reconns, Duration, Conns),
        Metrics = Metrics0#{server => Server, workload => Workload},
        report(Metrics),
        Metrics
    after
        stop_listener(Server, Protocol, Listener)
    end.

%% @doc Profile one protocol with fprof over `NReqs' sequential
%% requests on a single connection. Traces all processes (so the
%% wire library's own processes are included) and writes an fprof
%% report sorted by own time to `/tmp/livery_<protocol>.fprof'.
%% Returns the report path.
profile(Protocol, NReqs) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = ensure_started(livery, Protocol),
    {ok, Listener} = start_listener(livery, Protocol, #{}),
    try
        Port = listener_port(livery, Protocol, Listener),
        {ok, Handle} = connect(Protocol, Port),
        Dest = "/tmp/livery_" ++ atom_to_list(Protocol) ++ ".fprof",
        ReqSpec = build_req_spec(tiny),
        fprof:trace([start, {procs, all}]),
        _ = [do_request(Protocol, Handle, ReqSpec) || _ <- lists:seq(1, NReqs)],
        fprof:trace(stop),
        fprof:profile(),
        fprof:analyse([{dest, Dest}, {sort, own}, {cols, 120}, {totals, true}]),
        close(Protocol, Handle),
        {ok, Dest}
    after
        stop_listener(livery, Protocol, Listener)
    end.

%% @doc Concurrency sweep: run `Protocol' at each connection count in
%% `ConnsList' for `DurationMs' and return
%% `[{Conns, ThroughputRps, P50Us, P99Us}]'. Use it to see whether
%% throughput scales with concurrency (CPU-bound) or plateaus early
%% (serialization bottleneck).
sweep(Protocol, ConnsList, DurationMs) ->
    [
        begin
            M = run(#{
                protocol => Protocol,
                connections => C,
                duration_ms => DurationMs,
                warmup_ms => 300
            }),
            {C, round(maps:get(throughput_rps, M)), maps:get(p50_us, M), maps:get(p99_us, M)}
        end
     || C <- ConnsList
    ].

%% @doc Run the benchmark across H1, H2, and H3.
run_all() ->
    run_all(#{}).

run_all(Opts) ->
    [{P, run(Opts#{protocol => P})} || P <- [h1, h2, h3]].

%% @doc Compare Livery against Cowboy on HTTP/1.1 and HTTP/2 (h2c)
%% with the same load driver and an identical JSON handler. Prints a
%% side-by-side table and returns the raw metrics maps.
compare_servers() ->
    compare_servers(#{}).

%% @doc Non-interactive entry point for `rebar3 ... --eval'. Runs the
%% comparison, writes the result (or any crash) to `File', and halts.
compare_servers_to_file(File, Opts) ->
    {ok, _} = application:ensure_all_started(livery),
    Out =
        try compare_servers(Opts) of
            R -> io_lib:format("~p~n", [R])
        catch
            C:E:S -> io_lib:format("CRASH ~p:~p~n~p~n", [C, E, S])
        end,
    ok = file:write_file(File, Out),
    ok.

compare_servers(Opts) ->
    Servers = maps:get(servers, Opts, [livery, cowboy, roadrunner]),
    Runs = [
        {Server, Protocol}
     || Protocol <- [h1, h2], Server <- Servers
    ],
    Results = [
        {Server, Protocol, run(Opts#{server => Server, protocol => Protocol})}
     || {Server, Protocol} <- Runs
    ],
    report_comparison(Results),
    Results.

report_comparison(Results) ->
    io:format(
        "~n=== server comparison ===~n"
        "~-12s ~-8s ~12s ~10s ~10s ~10s~n",
        ["server", "proto", "req/s", "p50 ms", "p90 ms", "p99 ms"]
    ),
    lists:foreach(
        fun({Server, Protocol, M}) ->
            io:format(
                "~-12s ~-8s ~12w ~10.3f ~10.3f ~10.3f~n",
                [
                    atom_to_list(Server),
                    atom_to_list(Protocol),
                    round(maps:get(throughput_rps, M)),
                    maps:get(p50_us, M) / 1000,
                    maps:get(p90_us, M) / 1000,
                    maps:get(p99_us, M) / 1000
                ]
            )
        end,
        Results
    ),
    io:nl().

%% @doc Compare a current run against a baseline. Fails when p99
%% regresses by more than 10%.
compare(Baseline, Current) ->
    B = maps:get(p99_us, Baseline),
    C = maps:get(p99_us, Current),
    Threshold = B * 1.10,
    case C =< Threshold of
        true ->
            {ok, #{baseline_p99_us => B, current_p99_us => C}};
        false ->
            {regressed, #{
                baseline_p99_us => B,
                current_p99_us => C,
                threshold_us => round(Threshold)
            }}
    end.

%% @doc Print a metrics map.
report(M) ->
    io:format(
        "~n=== livery_bench (~p / ~p / ~p) ===~n"
        "connections : ~p~n"
        "duration    : ~p ms~n"
        "requests    : ~p (~p reconnects)~n"
        "throughput  : ~.1f req/s~n"
        "latency p50 : ~.3f ms~n"
        "latency p90 : ~.3f ms~n"
        "latency p99 : ~.3f ms~n"
        "latency max : ~.3f ms~n~n",
        [
            maps:get(server, M, livery),
            maps:get(protocol, M),
            maps:get(workload, M, tiny),
            maps:get(connections, M),
            maps:get(duration_ms, M),
            maps:get(requests, M),
            maps:get(reconnects, M),
            maps:get(throughput_rps, M),
            maps:get(p50_us, M) / 1000,
            maps:get(p90_us, M) / 1000,
            maps:get(p99_us, M) / 1000,
            maps:get(max_us, M) / 1000
        ]
    ).

%% @doc Start a reference listener on a fixed port and block forever, so
%% an external load tool (wrk) can drive it out of process. `Server' is
%% `livery' or `cowboy'. Launch it under its own BEAM and kill that BEAM
%% to stop; this never returns. Used by `bench/compare.sh'.
serve(Server, Protocol, Port) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = ensure_started(Server, Protocol),
    {ok, _Listener} = start_listener(Server, Protocol, #{port => Port}),
    io:format("READY ~p ~p ~p~n", [Server, Protocol, Port]),
    receive
        stop -> ok
    end.

%%====================================================================
%% Listener lifecycle per protocol
%%====================================================================

ensure_started(livery, h1) ->
    application:ensure_all_started(h1);
ensure_started(livery, h2) ->
    application:ensure_all_started(h2);
ensure_started(livery, h2tls) ->
    {ok, _} = application:ensure_all_started(ssl),
    application:ensure_all_started(h2);
ensure_started(livery, h3) ->
    application:ensure_all_started(quic);
ensure_started(cowboy, _Protocol) ->
    application:ensure_all_started(cowboy);
ensure_started(roadrunner, h2tls) ->
    {ok, _} = application:ensure_all_started(ssl),
    application:ensure_all_started(roadrunner);
ensure_started(roadrunner, _Protocol) ->
    application:ensure_all_started(roadrunner).

%% The reference handler covers six workloads so the benchmark can
%% exercise more than a static GET: a tiny JSON GET (`/`), a sized
%% response (`GET /bytes/<n>`), a JSON echo (`POST /echo`), a 4 KiB
%% URL-encoded form decode (`POST /form` via `livery_ext:read_form/1`),
%% a 4 KiB gzip-compressed JSON response (`GET /gzip` through
%% `{livery_compress, #{}}`), and a 1 MiB streaming POST (`POST /post1m`
%% read chunk by chunk via `livery_body:read/2`).
ref_handler() ->
    GzipHandler = livery_middleware:compile(
        [{livery_compress, #{}}],
        fun ref_gzip_handler/1
    ),
    fun(Req) ->
        case {livery_req:method(Req), livery_req:path(Req)} of
            {<<"POST">>, <<"/echo">>} ->
                livery_resp:json(200, ref_read_body(Req));
            {<<"POST">>, <<"/form">>} ->
                ref_form_handler(Req);
            {<<"POST">>, <<"/post1m">>} ->
                ref_stream_post_handler(Req);
            {<<"GET">>, <<"/gzip">>} ->
                GzipHandler(Req);
            {<<"GET">>, <<"/bytes/", N/binary>>} ->
                livery_resp:text(200, ref_payload(binary_to_integer(N)));
            _ ->
                livery_resp:json(200, <<"{\"ok\":true}">>)
        end
    end.

ref_stream_post_handler(Req) ->
    Bytes = ref_count_body(Req),
    livery_resp:json(200, [<<"{\"bytes\":">>, integer_to_binary(Bytes), <<"}">>]).

ref_count_body(Req) ->
    case livery_req:body(Req) of
        {stream, Reader} -> ref_count_chunks(Reader, 0);
        {buffered, IoData} -> iolist_size(IoData);
        empty -> 0
    end.

ref_count_chunks(Reader, Acc) ->
    case livery_body:read(Reader, 10000) of
        {ok, Chunk, Reader1} ->
            ref_count_chunks(Reader1, Acc + iolist_size(Chunk));
        {done, _Reader1} ->
            Acc;
        {error, _, _Reader1} ->
            Acc
    end.

ref_form_handler(Req) ->
    case livery_ext:read_form(Req) of
        {ok, Pairs} ->
            livery_resp:json(200, [
                <<"{\"count\":">>, integer_to_binary(length(Pairs)), <<"}">>
            ]);
        {error, _} ->
            livery_resp:text(400, <<"bad form">>)
    end.

ref_gzip_handler(_Req) ->
    livery_resp:json(200, ref_gzip_payload()).

%% Serve a cached payload of the requested size. Building it once (not per
%% request) keeps the sized-response workloads on the write path instead of
%% measuring binary:copy/GC.
ref_payload(Size) ->
    case persistent_term:get({bench_payload, Size}, undefined) of
        undefined ->
            Payload = binary:copy(<<"x">>, Size),
            persistent_term:put({bench_payload, Size}, Payload),
            Payload;
        Payload ->
            Payload
    end.

%% Cached ~4 KiB compressible JSON payload for `GET /gzip`.
ref_gzip_payload() ->
    case persistent_term:get({bench_payload, gzip_4k}, undefined) of
        undefined ->
            Row =
                <<"{\"id\":1001,\"name\":\"livery-bench\",\"tags\":[\"http1\",\"http2\",\"http3\"],\"active\":true,\"score\":98.5,\"note\":\"compressible-json-row\"},">>,
            Payload = <<"[", (binary:copy(Row, 30))/binary, "{\"id\":1031,\"name\":\"last\"}]">>,
            persistent_term:put({bench_payload, gzip_4k}, Payload),
            Payload;
        Payload ->
            Payload
    end.

%% Cached ~4 KiB application/x-www-form-urlencoded payload for `POST /form`.
ref_form_body() ->
    case persistent_term:get({bench_payload, form_4k}, undefined) of
        undefined ->
            Pairs = [
                iolist_to_binary([
                    <<"field_">>,
                    integer_to_binary(I),
                    <<"=hello+world%21+item%2F">>,
                    integer_to_binary(I),
                    <<"%20bench+value+">>,
                    integer_to_binary(I * 17)
                ])
             || I <- lists:seq(1, 90)
            ],
            Body = iolist_to_binary(lists:join(<<"&">>, Pairs)),
            persistent_term:put({bench_payload, form_4k}, Body),
            Body;
        Body ->
            Body
    end.

ref_read_body(Req) ->
    case livery_req:body(Req) of
        {stream, Reader} ->
            {ok, Bin, _} = livery_body:read_all(Reader),
            Bin;
        {buffered, IoData} ->
            iolist_to_binary(IoData);
        empty ->
            <<>>
    end.

start_listener(livery, h1, Opts) ->
    livery_h1:start(#{
        port => maps:get(port, Opts, 0),
        stack => [],
        handler => ref_handler()
    });
start_listener(livery, h2, Opts) ->
    livery_h2:start(#{
        port => maps:get(port, Opts, 0),
        transport => tcp,
        stack => [],
        handler => ref_handler()
    });
start_listener(livery, h2tls, Opts) ->
    {CertFile, KeyFile} = certfiles(),
    livery_h2:start(#{
        port => maps:get(port, Opts, 0),
        transport => ssl,
        cert => CertFile,
        key => KeyFile,
        stack => [],
        handler => ref_handler()
    });
start_listener(livery, h3, Opts) ->
    {Cert, Key} = load_certs(),
    livery_h3:start(#{
        port => maps:get(port, Opts, 0),
        cert => Cert,
        key => Key,
        stack => [],
        handler => ref_handler(),
        pool_size => maps:get(pool_size, Opts, 1)
    });
%% Cowboy serves the same handler over a cleartext listener. The clear
%% listener speaks HTTP/1.1 and h2c (prior knowledge), so one listener
%% covers the h1 and h2 clients; restrict `protocols' so each run
%% exercises exactly the protocol under test.
start_listener(cowboy, Protocol, Opts) when Protocol =:= h1; Protocol =:= h2 ->
    Ref = cowboy_ref(Protocol),
    Dispatch = cowboy_router:compile([{'_', [{"/[...]", bench_cowboy_h, []}]}]),
    Protocols =
        case Protocol of
            h1 -> [http];
            h2 -> [http2]
        end,
    {ok, _} = cowboy:start_clear(
        Ref,
        [{port, maps:get(port, Opts, 0)}],
        #{env => #{dispatch => Dispatch}, protocols => Protocols}
    ),
    {ok, Ref};
%% Cowboy over TLS with ALPN-negotiated HTTP/2: the realistic h2 path.
start_listener(cowboy, h2tls, Opts) ->
    Ref = bench_cowboy_h2tls,
    {CertFile, KeyFile} = certfiles(),
    Dispatch = cowboy_router:compile([{'_', [{"/[...]", bench_cowboy_h, []}]}]),
    {ok, _} = cowboy:start_tls(
        Ref,
        [{port, maps:get(port, Opts, 0)}, {certfile, CertFile}, {keyfile, KeyFile}],
        #{env => #{dispatch => Dispatch}, protocols => [http2]}
    ),
    {ok, Ref};
start_listener(roadrunner, Protocol, Opts) when Protocol =:= h1; Protocol =:= h2 ->
    Ref = roadrunner_ref(Protocol),
    Proto =
        case Protocol of
            h1 -> http1;
            h2 -> http2
        end,
    {ok, _} = roadrunner:start_listener(Ref, #{
        port => maps:get(port, Opts, 0),
        protocols => [Proto],
        routes => bench_roadrunner_h:routes()
    }),
    {ok, Ref};
start_listener(roadrunner, h2tls, Opts) ->
    Ref = bench_roadrunner_h2tls,
    {CertFile, KeyFile} = certfiles(),
    {ok, _} = roadrunner:start_listener(Ref, #{
        port => maps:get(port, Opts, 0),
        protocols => [http2],
        tls => [{certfile, CertFile}, {keyfile, KeyFile}],
        routes => bench_roadrunner_h:routes()
    }),
    {ok, Ref}.

listener_port(livery, h1, L) ->
    h1:server_port(L);
listener_port(livery, h2, L) ->
    h2:server_port(L);
listener_port(livery, h2tls, L) ->
    h2:server_port(L);
listener_port(livery, h3, L) ->
    {ok, P} = quic:get_server_port(L),
    P;
listener_port(cowboy, _Protocol, Ref) ->
    ranch:get_port(Ref);
listener_port(roadrunner, _Protocol, Ref) ->
    roadrunner_listener:port(Ref).

stop_listener(livery, h1, L) -> livery_h1:stop(L);
stop_listener(livery, h2, L) -> livery_h2:stop(L);
stop_listener(livery, h2tls, L) -> livery_h2:stop(L);
stop_listener(livery, h3, L) -> livery_h3:stop(L);
stop_listener(cowboy, _Protocol, Ref) -> cowboy:stop_listener(Ref);
stop_listener(roadrunner, _Protocol, Ref) -> roadrunner:stop_listener(Ref).

cowboy_ref(h1) -> bench_cowboy_h1;
cowboy_ref(h2) -> bench_cowboy_h2.

roadrunner_ref(h1) -> bench_roadrunner_h1;
roadrunner_ref(h2) -> bench_roadrunner_h2.

%% Self-signed test cert/key file paths (shared with the test suites).
certfiles() ->
    Base = code:lib_dir(livery),
    Dir = filename:join([Base, "..", "..", "..", "..", "test", "certs"]),
    {filename:join(Dir, "cert.pem"), filename:join(Dir, "key.pem")}.

%% Reuse the vendored self-signed test certs for the H3 listener.
load_certs() ->
    Base = code:lib_dir(livery),
    Dir = filename:join([Base, "..", "..", "..", "..", "test", "certs"]),
    {ok, CertPem} = file:read_file(filename:join(Dir, "cert.pem")),
    {ok, KeyPem} = file:read_file(filename:join(Dir, "key.pem")),
    [{'Certificate', CertDer, _}] = public_key:pem_decode(CertPem),
    [{KeyType, KeyDer, _} | _] = public_key:pem_decode(KeyPem),
    {CertDer, public_key:der_decode(KeyType, KeyDer)}.

%%====================================================================
%% Load driver
%%====================================================================

build_req_spec(tiny) ->
    make_req_spec(<<"GET">>, <<"/">>, [], <<>>);
build_req_spec(bytes1k) ->
    make_req_spec(<<"GET">>, <<"/bytes/1024">>, [], <<>>);
build_req_spec(bytes10k) ->
    make_req_spec(<<"GET">>, <<"/bytes/10240">>, [], <<>>);
build_req_spec(bytes100k) ->
    make_req_spec(<<"GET">>, <<"/bytes/102400">>, [], <<>>);
build_req_spec(echo) ->
    Body = <<"{\"name\":\"ada\",\"tags\":[\"one\",\"two\",\"three\"],\"n\":42,\"ok\":true}">>,
    make_req_spec(<<"POST">>, <<"/echo">>, [{<<"content-type">>, <<"application/json">>}], Body);
build_req_spec(form) ->
    Body = ref_form_body(),
    make_req_spec(
        <<"POST">>,
        <<"/form">>,
        [{<<"content-type">>, <<"application/x-www-form-urlencoded">>}],
        Body
    );
build_req_spec(gzip) ->
    make_req_spec(<<"GET">>, <<"/gzip">>, [{<<"accept-encoding">>, <<"gzip">>}], <<>>);
build_req_spec(post1m) ->
    Body = ref_payload(1048576),
    make_req_spec(
        <<"POST">>,
        <<"/post1m">>,
        [{<<"content-type">>, <<"application/octet-stream">>}],
        Body
    ).

make_req_spec(<<"GET">>, <<"/">>, [], <<>>) ->
    #{
        method => <<"GET">>,
        path => <<"/">>,
        headers => [{<<"host">>, <<"bench">>}],
        body => <<>>,
        raw_h1 => ?RAW_REQUEST
    };
make_req_spec(Method, Path, ExtraHeaders, Body) ->
    CLHeader =
        case byte_size(Body) of
            0 -> [];
            N -> [{<<"content-length">>, integer_to_binary(N)}]
        end,
    Headers = [{<<"host">>, <<"bench">>} | ExtraHeaders ++ CLHeader],
    HeaderLines = [[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Headers],
    RawH1 = iolist_to_binary([
        Method, <<" ">>, Path, <<" HTTP/1.1\r\n">>, HeaderLines, <<"\r\n">>, Body
    ]),
    #{
        method => Method,
        path => Path,
        headers => Headers,
        body => Body,
        raw_h1 => RawH1
    }.

drive(Protocol, Port, ReqSpec, Conns, Duration) ->
    Parent = self(),
    Deadline = erlang:monotonic_time(millisecond) + Duration,
    Pids = [
        spawn_link(fun() -> worker(Parent, Protocol, Port, ReqSpec, Deadline) end)
     || _ <- lists:seq(1, Conns)
    ],
    collect(Pids, [], 0, 0).

collect([], Lats, Count, Reconns) ->
    {Lats, Count, Reconns};
collect([Pid | Rest], Lats, Count, Reconns) ->
    receive
        {done, Pid, Acc} ->
            collect(
                Rest,
                maps:get(lats, Acc) ++ Lats,
                Count + maps:get(count, Acc),
                Reconns + maps:get(reconns, Acc)
            )
    end.

worker(Parent, Protocol, Port, ReqSpec, Deadline) ->
    case connect(Protocol, Port) of
        {ok, Handle} ->
            Acc = loop(
                Protocol,
                Port,
                Handle,
                ReqSpec,
                Deadline,
                #{lats => [], count => 0, reconns => 0}
            ),
            Parent ! {done, self(), Acc};
        {error, _} ->
            Parent ! {done, self(), #{lats => [], count => 0, reconns => 1}}
    end.

%% On a request error (e.g. an HTTP/2 connection hitting its
%% per-connection stream limit) reconnect and keep going; count the
%% reconnect separately rather than aborting the worker.
loop(Protocol, Port, Handle, ReqSpec, Deadline, Acc) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            close(Protocol, Handle),
            Acc;
        false ->
            Start = erlang:monotonic_time(microsecond),
            case do_request(Protocol, Handle, ReqSpec) of
                ok ->
                    Lat = erlang:monotonic_time(microsecond) - Start,
                    loop(Protocol, Port, Handle, ReqSpec, Deadline, Acc#{
                        lats := [Lat | maps:get(lats, Acc)],
                        count := maps:get(count, Acc) + 1
                    });
                {error, _} ->
                    close(Protocol, Handle),
                    Acc1 = Acc#{reconns := maps:get(reconns, Acc) + 1},
                    case connect(Protocol, Port) of
                        {ok, Handle2} ->
                            loop(Protocol, Port, Handle2, ReqSpec, Deadline, Acc1);
                        {error, _} ->
                            Acc1
                    end
            end
    end.

%%====================================================================
%% Per-protocol client
%%====================================================================

connect(h1, Port) ->
    gen_tcp:connect(
        "127.0.0.1",
        Port,
        [binary, {active, false}, {packet, raw}, {nodelay, true}],
        5000
    );
connect(h2, Port) ->
    h2:connect("127.0.0.1", Port, #{transport => tcp});
connect(h3, Port) ->
    quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}).

close(h1, Sock) ->
    gen_tcp:close(Sock);
close(h2, Conn) ->
    catch h2:close(Conn),
    ok;
close(h3, Conn) ->
    catch quic_h3:close(Conn),
    ok.

do_request(h1, Sock, #{raw_h1 := RawReq}) ->
    case gen_tcp:send(Sock, RawReq) of
        ok -> read_response(Sock, <<>>);
        Error -> Error
    end;
do_request(h2, Conn, #{method := Method, path := Path, headers := Headers, body := Body}) ->
    try
        case byte_size(Body) of
            0 -> h2:request(Conn, Method, Path, Headers);
            _ -> h2:request(Conn, Method, Path, Headers, Body)
        end
    of
        {ok, StreamId} -> await_h2(Conn, StreamId);
        Error -> Error
    catch
        exit:{Reason, {gen_statem, call, _}} -> {error, Reason}
    end;
do_request(h3, Conn, #{method := Method, path := Path, headers := Headers, body := Body}) ->
    Extra = [KV || {K, _} = KV <- Headers, K =/= <<"host">>],
    Pseudo = [
        {<<":method">>, Method},
        {<<":path">>, Path},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
        | Extra
    ],
    case byte_size(Body) of
        0 ->
            case quic_h3:request(Conn, Pseudo, #{end_stream => true}) of
                {ok, StreamId} -> await_h3(Conn, StreamId);
                Error -> Error
            end;
        _ ->
            case quic_h3:request(Conn, Pseudo, #{end_stream => false}) of
                {ok, StreamId} ->
                    case quic_h3:send_data(Conn, StreamId, Body, true) of
                        ok -> await_h3(Conn, StreamId);
                        Error -> Error
                    end;
                Error ->
                    Error
            end
    end.

await_h2(Conn, StreamId) ->
    receive
        {h2, Conn, {data, StreamId, _, true}} -> ok;
        {h2, Conn, {trailers, StreamId, _}} -> ok;
        {h2, Conn, {data, StreamId, _, false}} -> await_h2(Conn, StreamId);
        {h2, Conn, {response, StreamId, _, _}} -> await_h2(Conn, StreamId);
        {h2, Conn, {closed, Reason}} -> {error, Reason};
        {h2, Conn, _Other} -> await_h2(Conn, StreamId)
    after 5000 ->
        {error, timeout}
    end.

await_h3(Conn, StreamId) ->
    receive
        {quic_h3, Conn, {data, StreamId, _, true}} -> ok;
        {quic_h3, Conn, {stream_end, StreamId}} -> ok;
        {quic_h3, Conn, {trailers, StreamId, _}} -> ok;
        {quic_h3, Conn, {data, StreamId, _, false}} -> await_h3(Conn, StreamId);
        {quic_h3, Conn, {response, StreamId, _, _}} -> await_h3(Conn, StreamId);
        {quic_h3, Conn, _Other} -> await_h3(Conn, StreamId)
    after 5000 ->
        {error, timeout}
    end.

%% H1: read one full response and keep the connection alive. The body is
%% framed either by Content-Length or by chunked transfer-encoding (livery
%% chunk-frames full bodies over H1); handle both so the next keep-alive
%% request starts from a clean buffer.
read_response(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n\r\n">>) of
        [Headers, Rest] ->
            case is_chunked(Headers) of
                true -> read_chunked(Sock, Rest);
                false -> read_body(Sock, Rest, content_length(Headers))
            end;
        [_] ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> read_response(Sock, <<Buf/binary, Data/binary>>);
                {error, _} = E -> E
            end
    end.

read_body(_Sock, Body, Len) when byte_size(Body) >= Len ->
    ok;
read_body(Sock, Body, Len) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> read_body(Sock, <<Body/binary, Data/binary>>, Len);
        {error, _} = E -> E
    end.

%% Read chunks until the terminating zero-length chunk ("0\r\n\r\n").
read_chunked(Sock, Buf) ->
    case binary:match(Buf, <<"0\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> read_chunked(Sock, <<Buf/binary, Data/binary>>);
                {error, _} = E -> E
            end;
        _ ->
            ok
    end.

is_chunked(Headers) ->
    binary:match(string:lowercase(Headers), <<"transfer-encoding: chunked">>) =/= nomatch.

content_length(Headers) ->
    Lower = string:lowercase(Headers),
    case binary:match(Lower, <<"content-length:">>) of
        nomatch ->
            0;
        {Start, MLen} ->
            Tail = binary:part(
                Lower,
                Start + MLen,
                byte_size(Lower) - Start - MLen
            ),
            [Val | _] = binary:split(Tail, <<"\r\n">>),
            binary_to_integer(string:trim(Val))
    end.

%%====================================================================
%% Metrics
%%====================================================================

metrics(Protocol, Lats, Count, Reconns, Duration, Conns) ->
    Sorted = lists:sort(Lats),
    #{
        protocol => Protocol,
        connections => Conns,
        duration_ms => Duration,
        requests => Count,
        reconnects => Reconns,
        throughput_rps => Count * 1000 / Duration,
        p50_us => percentile(Sorted, 50),
        p90_us => percentile(Sorted, 90),
        p99_us => percentile(Sorted, 99),
        max_us =>
            case Sorted of
                [] -> 0;
                _ -> lists:last(Sorted)
            end
    }.

percentile([], _P) ->
    0;
percentile(Sorted, P) ->
    N = length(Sorted),
    Idx = max(1, min(N, round(P / 100 * N))),
    lists:nth(Idx, Sorted).
