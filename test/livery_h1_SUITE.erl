%% @doc CT suite for the H1 adapter.
%%
%% Starts a `livery_h1' listener on an ephemeral port, drives real
%% TCP requests through hackney, and asserts on status, headers,
%% body, and streaming behaviour.
-module(livery_h1_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    init_per_testcase/2,
    end_per_testcase/2
]).

-export([
    text_response/1,
    plain_connect_target/1,
    emit_reset_no_disconnect/1,
    json_response/1,
    empty_response/1,
    binding_via_routed_handler/1,
    read_query_string/1,
    streaming_chunked_response/1,
    sse_response/1,
    echo_buffered_body/1,
    body_ceiling_rejects_oversize/1,
    oversize_upload_delivers_413/1,
    early_response_no_read_delivers_413/1,
    slow_reader_holds_client_back/1,
    error_500_on_crash/1,
    sse_crash_resets_stream/1,
    cancel_on_client_disconnect/1,
    body_read_infinity_unblocks_on_connection_close/1,
    send_to_gone_client_is_closed/1,
    disconnect_mid_response_is_quiet/1,
    peer_on_request_tcp/1,
    peer_on_request_tls/1,
    scheme_and_authority_tcp/1,
    scheme_and_authority_tls/1,
    early_hints_before_response/1
]).

%% logger handler callback (used by disconnect_mid_response_is_quiet).
-export([log/2]).

%%====================================================================
%% Suite plumbing
%%====================================================================

all() ->
    [
        text_response,
        plain_connect_target,
        emit_reset_no_disconnect,
        json_response,
        empty_response,
        binding_via_routed_handler,
        read_query_string,
        streaming_chunked_response,
        sse_response,
        echo_buffered_body,
        body_ceiling_rejects_oversize,
        oversize_upload_delivers_413,
        early_response_no_read_delivers_413,
        slow_reader_holds_client_back,
        error_500_on_crash,
        sse_crash_resets_stream,
        cancel_on_client_disconnect,
        body_read_infinity_unblocks_on_connection_close,
        send_to_gone_client_is_closed,
        disconnect_mid_response_is_quiet,
        peer_on_request_tcp,
        peer_on_request_tls,
        scheme_and_authority_tcp,
        scheme_and_authority_tls,
        early_hints_before_response
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = application:ensure_all_started(h1),
    {ok, _} = application:ensure_all_started(hackney),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(hackney),
    _ = application:stop(h1),
    _ = application:stop(livery),
    ok.

init_per_testcase(TC, Config) ->
    Stack = stack_for(TC),
    Handler = handler_for(TC),
    {ok, Listener} = livery_h1:start(#{
        port => 0,
        stack => Stack,
        handler => Handler,
        max_body => max_body_for(TC)
    }),
    Port = h1:server_port(Listener),
    [{listener, Listener}, {port, Port} | Config].

end_per_testcase(_TC, Config) ->
    Listener = ?config(listener, Config),
    livery_h1:stop(Listener),
    ok.

%%====================================================================
%% Cases
%%====================================================================

text_response(Config) ->
    {ok, Status, Headers, Body} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"hello">>, Body),
    ?assertEqual(
        <<"text/plain; charset=utf-8">>,
        header(<<"content-type">>, Headers)
    ).

json_response(Config) ->
    {ok, Status, Headers, Body} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"{\"ok\":true}">>, Body),
    ?assertEqual(
        <<"application/json">>,
        header(<<"content-type">>, Headers)
    ).

empty_response(Config) ->
    {ok, Status, _Headers, Body} = get(Config, <<"/">>),
    ?assertEqual(204, Status),
    ?assertEqual(<<>>, Body).

binding_via_routed_handler(Config) ->
    %% No router yet; emulate by reading the path inside the handler.
    {ok, 200, _, Body} = get(Config, <<"/hi/alice">>),
    ?assertEqual(<<"hello, alice">>, Body).

%% The query string survives the H1 transport: livery_ext:query/2 reads
%% the values (URL-decoded) the handler asked for.
read_query_string(Config) ->
    {ok, 200, _, Body} = get(Config, <<"/search?q=hello%20world&page=2">>),
    ?assertEqual(<<"hello world|2">>, Body).

streaming_chunked_response(Config) ->
    {ok, 200, _, Body} = get(Config, <<"/">>),
    ?assertEqual(<<"12345">>, Body).

sse_response(Config) ->
    {ok, 200, Headers, Body} = get(Config, <<"/">>),
    ?assertEqual(
        <<"text/event-stream">>,
        header(<<"content-type">>, Headers)
    ),
    ?assertEqual(
        <<"event: tick\ndata: 1\n\nevent: tick\ndata: 2\n\n">>,
        Body
    ).

echo_buffered_body(Config) ->
    {ok, 200, _, Body} = post(Config, <<"/">>, <<"echo me">>),
    ?assertEqual(<<"echo me">>, Body).

body_ceiling_rejects_oversize(Config) ->
    %% max_body is 64 for this case (see max_body_for/1).
    {ok, 200, _, _} = post(Config, <<"/">>, binary:copy(<<"x">>, 32)),
    {ok, Over, _, _} = post(Config, <<"/">>, binary:copy(<<"x">>, 256)),
    ?assertEqual(413, Over).

%% A large upload past the listener's `max_body' cap must still deliver the
%% handler's 413: the cap aborts the body read, the handler responds, and
%% h1's early-response drain reads the rest before closing so the client
%% reads the response instead of a reset. Looped to shake the race.
oversize_upload_delivers_413(Config) ->
    %% max_body is 1 MiB for this case; the body is 2 MiB.
    Body = binary:copy(<<"x">>, 2 * 1024 * 1024),
    lists:foreach(
        fun(_) ->
            {ok, Status, _, RBody} = post_no_pool(Config, <<"/">>, Body),
            ?assertEqual(413, Status),
            ?assertEqual(<<"{\"error\":\"too_big\"}">>, RBody)
        end,
        lists:seq(1, 25)
    ).

%% A handler that commits a 413 without reading the (large, in-flight) body
%% must still deliver it. h1 drains the leftover inbound body before closing.
early_response_no_read_delivers_413(Config) ->
    Body = binary:copy(<<"x">>, 2 * 1024 * 1024),
    lists:foreach(
        fun(_) ->
            ?assertMatch({ok, 413, _, _}, post_no_pool(Config, <<"/">>, Body))
        end,
        lists:seq(1, 25)
    ).

%% A handler that does not read yet holds the client back: h1 stops
%% reading the socket once its receive window is full, so TCP pushes
%% back. The whole body still arrives once the handler reads.
slow_reader_holds_client_back(Config) ->
    Body = binary:copy(<<"x">>, 8 * 1024 * 1024),
    {ok, 200, _, Reply} = post_no_pool(Config, <<"/">>, Body),
    [Early, Late, Read] = [binary_to_integer(B) || B <- binary:split(Reply, <<" ">>, [global])],
    ?assertEqual(byte_size(Body), Read),
    %% Held back, the client sends nothing more while the handler does not
    %% read, and never the whole body. Without flow control the count is
    %% still growing, or the whole body is already in.
    ?assertEqual(Early, Late),
    ?assert(Late < byte_size(Body)).

error_500_on_crash(Config) ->
    {ok, Status, _Headers, Body} = get(Config, <<"/">>),
    ?assertEqual(500, Status),
    ?assertEqual(<<"internal server error">>, Body).

%% The handler crashes after its first event. The response has started,
%% so it cannot become a 500: the connection is closed with the chunked
%% body unfinished, which is how HTTP/1.1 reports an incomplete response
%% (RFC 9112 section 8), and nothing more is written into it.
sse_crash_resets_stream(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: x\r\n\r\n">>),
    {closed, Bytes} = recv_until_closed(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Bytes),
    ?assertNotEqual(nomatch, binary:match(Bytes, <<"data: 1">>)),
    ?assertEqual(nomatch, binary:match(Bytes, <<"500">>)),
    ?assertEqual(nomatch, binary:match(Bytes, <<"internal server error">>)),
    ?assertEqual(nomatch, binary:match(Bytes, <<"\r\n0\r\n\r\n">>)).

%% A plain CONNECT names its target in authority form (RFC 9112 section
%% 3.2.3). The handler sees it as the path, as it sees `:authority' over
%% HTTP/2 and HTTP/3.
plain_connect_target(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(
        Sock, <<"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n">>
    ),
    {closed, Bytes} = recv_until_closed(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    ?assertMatch(<<"HTTP/1.1 200 ", _/binary>>, Bytes),
    [_Head, Body] = binary:split(Bytes, <<"\r\n\r\n">>),
    ?assertEqual(<<"CONNECT example.com:443">>, Body).

%% A reset livery issues itself (here emit failing on a file response)
%% is not a client disconnect: on_disconnect callbacks must not run.
emit_reset_no_disconnect(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: x\r\n\r\n">>),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    receive
        cancelled -> ct:fail(on_disconnect_fired_on_local_reset)
    after 1000 -> ok
    end,
    gen_tcp:close(Sock).

cancel_on_client_disconnect(Config) ->
    %% Raw socket so we control the close. The handler registers an
    %% on_disconnect callback and then reads the request body; HTTP/1.1
    %% is half-duplex, so the disconnect is detected while the server
    %% is reading the (incomplete) body. The client promises a large
    %% body, sends a few bytes, then closes.
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect(
        "127.0.0.1", Port, [binary, {active, false}], 5000
    ),
    ok = gen_tcp:send(Sock, <<
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\nhi"
    >>),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    ok = gen_tcp:close(Sock),
    receive
        cancelled -> ok
    after 5000 -> ct:fail(cancel_callback_not_run)
    end.

%% A handler blocked in livery_body:read(Reader, infinity) behind
%% livery_timeout unblocks promptly when the TCP client closes mid-body.
body_read_infinity_unblocks_on_connection_close(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(Sock, <<
        "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\n"
    >>),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    ok = gen_tcp:close(Sock),
    receive
        {body_result, {error, {client_reset, _}, _}} -> ok;
        {body_result, Other} -> ct:fail({unexpected_body_result, Other})
    after 3000 -> ct:fail(body_read_infinity_hung_on_h1_close)
    end,
    receive
        cancelled -> ok
    after 3000 -> ct:fail(cancel_callback_not_run)
    end,
    receive
        cancelled -> ct:fail(duplicate_cancel_callback)
    after 100 -> ok
    end.

%% A send to a connection whose process has died returns {error, closed}
%% rather than letting the gen_statem:call noproc exit propagate.
send_to_gone_client_is_closed(_Config) ->
    Dead = spawn(fun() -> ok end),
    Ref = monitor(process, Dead),
    receive
        {'DOWN', Ref, process, Dead, _} -> ok
    after 5000 -> ct:fail(proc_not_dead)
    end,
    Stream = {Dead, 1, <<"http/1.1">>},
    ?assertEqual({error, closed}, livery_h1:send_full(Stream, 200, [], <<"body">>, #{})),
    ?assertEqual(
        {error, closed}, livery_h1:send_data(Stream, <<"body">>, #{end_stream => true})
    ),
    ?assertEqual(
        {error, closed}, livery_h1:send_headers(Stream, 200, [], #{end_stream => true})
    ),
    ?assertEqual({error, closed}, livery_h1:send_trailers(Stream, [{<<"x">>, <<"y">>}])).

%% The client closes before the slow handler writes its response. The
%% worker emits into the now-dead connection: that must end the request
%% quietly (no ERROR/CRASH log), and the server must stay healthy for the
%% next request.
disconnect_mid_response_is_quiet(Config) ->
    Port = ?config(port, Config),
    HandlerId = h1_disconnect_log,
    ok = logger:add_handler(HandlerId, ?MODULE, #{config => self(), level => all}),
    try
        {ok, Sock} = gen_tcp:connect(
            "127.0.0.1", Port, [binary, {active, false}], 5000
        ),
        ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: x\r\n\r\n">>),
        receive
            handler_ready -> ok
        after 5000 -> ct:fail(handler_did_not_start)
        end,
        ok = gen_tcp:close(Sock),
        %% Let the handler wake and emit into the dead connection.
        timer:sleep(400),
        ok = assert_no_error_logged(),
        %% Server is still healthy: a fresh request returns 200.
        ?assertMatch({ok, 200, _, <<"awake">>}, get(Config, <<"/">>))
    after
        logger:remove_handler(HandlerId)
    end.

%% Regression: livery_req:peer/1 carries the client address on plain
%% HTTP requests (it used to be undefined on the H1 adapter).
peer_on_request_tcp(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect(
        "127.0.0.1", Port, [binary, {active, false}, {packet, raw}]
    ),
    ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n">>),
    {ok, {IP, LPort}} = inet:sockname(Sock),
    Resp = recv_all(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    ?assertMatch({_, _}, binary:match(Resp, peer_bin({IP, LPort}))).

peer_on_request_tls(_Config) ->
    %% The default per-testcase listener is TCP; run a dedicated TLS
    %% listener for this case.
    {CertFile, KeyFile} = livery_test_certs:paths(),
    {ok, Listener} = livery_h1:start(#{
        port => 0,
        transport => ssl,
        cert => CertFile,
        key => KeyFile,
        stack => [],
        handler => handler_for(peer_on_request_tls)
    }),
    try
        Port = h1:server_port(Listener),
        {ok, Sock} = ssl:connect(
            "127.0.0.1",
            Port,
            [binary, {active, false}, {packet, raw}, {verify, verify_none}],
            5000
        ),
        ok = ssl:send(Sock, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n">>),
        {ok, {IP, LPort}} = ssl:sockname(Sock),
        Resp = ssl_recv_all(Sock, <<>>),
        _ = ssl:close(Sock),
        ?assertMatch({_, _}, binary:match(Resp, peer_bin({IP, LPort})))
    after
        livery_h1:stop(Listener)
    end.

%% Regression: H1 requests carry the scheme of the listener and the
%% authority from `Host'. They used to read `http' and empty over TLS.
scheme_and_authority_tcp(Config) ->
    {ok, Sock} = gen_tcp:connect(
        "127.0.0.1", ?config(port, Config), [binary, {active, false}, {packet, raw}]
    ),
    ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: api.example:8080\r\n\r\n">>),
    Resp = recv_all(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    ?assertMatch({_, _}, binary:match(Resp, <<"http api.example:8080">>)).

scheme_and_authority_tls(_Config) ->
    {CertFile, KeyFile} = livery_test_certs:paths(),
    {ok, Listener} = livery_h1:start(#{
        port => 0,
        transport => ssl,
        cert => CertFile,
        key => KeyFile,
        stack => [],
        handler => handler_for(scheme_and_authority_tls)
    }),
    try
        {ok, Sock} = ssl:connect(
            "127.0.0.1",
            h1:server_port(Listener),
            [binary, {active, false}, {packet, raw}, {verify, verify_none}],
            5000
        ),
        ok = ssl:send(Sock, <<"GET / HTTP/1.1\r\nHost: api.example\r\n\r\n">>),
        Resp = ssl_recv_all(Sock, <<>>),
        _ = ssl:close(Sock),
        ?assertMatch({_, _}, binary:match(Resp, <<"https api.example">>))
    after
        livery_h1:stop(Listener)
    end.

%% Two 103 Early Hints go out ahead of the final 200 on the wire.
early_hints_before_response(Config) ->
    Port = ?config(port, Config),
    {ok, Sock} = gen_tcp:connect(
        "127.0.0.1", Port, [binary, {active, false}, {packet, raw}]
    ),
    ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nhost: x\r\n\r\n">>),
    Resp = recv_all(Sock, <<>>),
    ok = gen_tcp:close(Sock),
    [First, Second, Final | _] = binary:split(Resp, <<"HTTP/1.1 ">>, [global, trim_all]),
    ?assertMatch(<<"103 ", _/binary>>, First),
    ?assertMatch(
        {_, _}, binary:match(First, <<"link: </style.css>; rel=preload; as=style">>)
    ),
    ?assertMatch(<<"103 ", _/binary>>, Second),
    ?assertMatch(<<"200 ", _/binary>>, Final),
    ?assertMatch({_, _}, binary:match(Final, <<"hinted">>)).

%%====================================================================
%% Handlers
%%====================================================================

stack_for(body_read_infinity_unblocks_on_connection_close) ->
    [{livery_timeout, #{after_ms => 10000}}];
stack_for(_TC) ->
    [].

%% Small ceiling for the over-size case; default for everything else.
max_body_for(body_ceiling_rejects_oversize) -> 64;
max_body_for(oversize_upload_delivers_413) -> 1024 * 1024;
max_body_for(_TC) -> 16 * 1024 * 1024.

handler_for(peer_on_request_tcp) ->
    fun(R) -> livery_resp:text(200, peer_bin(livery_req:peer(R))) end;
handler_for(Case) when Case =:= scheme_and_authority_tcp; Case =:= scheme_and_authority_tls ->
    fun(R) -> livery_resp:text(200, [livery_req:scheme(R), <<" ">>, livery_req:authority(R)]) end;
handler_for(peer_on_request_tls) ->
    fun(R) -> livery_resp:text(200, peer_bin(livery_req:peer(R))) end;
handler_for(slow_reader_holds_client_back) ->
    fun(R) ->
        %% Count what reached this mailbox twice, without reading. Held
        %% back by flow control, the client is stuck at its limit, so the
        %% count stops growing, below the whole body.
        timer:sleep(600),
        Early = queued_body_bytes(),
        timer:sleep(600),
        Late = queued_body_bytes(),
        {stream, Reader} = livery_req:body(R),
        {ok, Bytes, _} = livery_body:read_all(Reader, 20000),
        livery_resp:text(200, [
            integer_to_binary(Early),
            <<" ">>,
            integer_to_binary(Late),
            <<" ">>,
            integer_to_binary(byte_size(Bytes))
        ])
    end;
handler_for(early_hints_before_response) ->
    fun(R) ->
        ok = livery_req:inform(
            103, [{<<"link">>, <<"</style.css>; rel=preload; as=style">>}], R
        ),
        ok = livery_req:inform(
            103, [{<<"link">>, <<"</app.js>; rel=preload; as=script">>}], R
        ),
        livery_resp:text(200, <<"hinted">>)
    end;
handler_for(plain_connect_target) ->
    fun(R) ->
        livery_resp:text(200, [livery_req:method(R), <<" ">>, livery_req:path(R)])
    end;
handler_for(text_response) ->
    fun(_R) -> livery_resp:text(200, <<"hello">>) end;
handler_for(json_response) ->
    fun(_R) -> livery_resp:json(200, <<"{\"ok\":true}">>) end;
handler_for(empty_response) ->
    fun(_R) -> livery_resp:empty(204) end;
handler_for(binding_via_routed_handler) ->
    fun(R) ->
        case livery_req:path(R) of
            <<"/hi/", Name/binary>> ->
                livery_resp:text(200, [<<"hello, ">>, Name]);
            _ ->
                livery_resp:text(404, <<>>)
        end
    end;
handler_for(read_query_string) ->
    fun(R) ->
        Q = livery_ext:query(<<"q">>, R),
        Page = livery_ext:query(<<"page">>, R),
        livery_resp:text(200, [Q, <<"|">>, Page])
    end;
handler_for(streaming_chunked_response) ->
    Producer = fun(Emit) ->
        [Emit(integer_to_binary(N)) || N <- lists:seq(1, 5)],
        ok
    end,
    fun(_R) -> livery_resp:stream(200, [], Producer) end;
handler_for(sse_response) ->
    Producer = fun(Emit) ->
        Emit(#{event => <<"tick">>, data => <<"1">>}),
        Emit(#{event => <<"tick">>, data => <<"2">>}),
        ok
    end,
    fun(_R) -> livery_resp:sse(200, Producer) end;
handler_for(echo_buffered_body) ->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        {ok, Bytes, _} = livery_body:read_all(Reader, 5000),
        livery_resp:text(200, Bytes)
    end;
handler_for(body_ceiling_rejects_oversize) ->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        case livery_body:read_all(Reader, 5000) of
            {ok, Bytes, _} -> livery_resp:text(200, Bytes);
            {error, body_too_large, _} -> livery_resp:text(413, <<"too large">>)
        end
    end;
handler_for(oversize_upload_delivers_413) ->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        case livery_body:read_all(Reader, 5000) of
            {ok, Bytes, _} -> livery_resp:text(200, Bytes);
            {error, body_too_large, _} -> livery_resp:json(413, <<"{\"error\":\"too_big\"}">>)
        end
    end;
handler_for(early_response_no_read_delivers_413) ->
    %% Commit a 413 without reading the body at all.
    fun(_R) -> livery_resp:json(413, <<"{\"error\":\"too_big\"}">>) end;
handler_for(sse_crash_resets_stream) ->
    Producer = fun(Emit) ->
        Emit(#{event => <<"tick">>, data => <<"1">>}),
        error(boom)
    end,
    fun(_R) -> livery_resp:sse(200, Producer) end;
handler_for(error_500_on_crash) ->
    fun(_R) -> error(boom) end;
handler_for(send_to_gone_client_is_closed) ->
    fun(_R) -> livery_resp:text(200, <<"unused">>) end;
handler_for(disconnect_mid_response_is_quiet) ->
    Test = self(),
    fun(_R) ->
        Test ! handler_ready,
        timer:sleep(200),
        livery_resp:text(200, <<"awake">>)
    end;
handler_for(emit_reset_no_disconnect) ->
    %% A directory is not a regular file, so emit resets the stream.
    Test = self(),
    Dir = filename:dirname(code:which(?MODULE)),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        Test ! handler_ready,
        livery_resp:file(200, Dir)
    end;
handler_for(cancel_on_client_disconnect) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        Test ! handler_ready,
        {stream, Reader} = livery_req:body(R),
        _ = livery_body:read_all(Reader, 10000),
        livery_resp:text(200, <<"done">>)
    end;
handler_for(body_read_infinity_unblocks_on_connection_close) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        Test ! handler_ready,
        {stream, Reader} = livery_req:body(R),
        Test ! {body_result, livery_body:read(Reader, infinity)},
        livery_resp:empty(499)
    end.

%%====================================================================
%% HTTP helpers (hackney)
%%====================================================================

-define(REQUEST_TIMEOUT, 5000).

get(Config, Path) ->
    request(<<"GET">>, Config, Path, <<>>).

post(Config, Path, Body) ->
    request(<<"POST">>, Config, Path, Body).

request(Method, Config, Path, Body) ->
    Port = ?config(port, Config),
    Url = iolist_to_binary([<<"http://127.0.0.1:">>, integer_to_binary(Port), Path]),
    Headers =
        case byte_size(Body) of
            0 -> [];
            _ -> [{<<"Content-Length">>, integer_to_binary(byte_size(Body))}]
        end,
    {ok, Status, RespHeaders, RespBody} =
        hackney:request(
            Method,
            Url,
            Headers,
            Body,
            [with_body, {recv_timeout, ?REQUEST_TIMEOUT}]
        ),
    {ok, Status, normalize(RespHeaders), RespBody}.

%% POST without hackney's connection pool so each request rides a fresh
%% socket. Used by the early-response cases, where the server closes the
%% connection after delivering the response. Returns hackney's error tuple
%% verbatim so a lost response (the bug) fails the assertion clearly.
post_no_pool(Config, Path, Body) ->
    Port = ?config(port, Config),
    Url = iolist_to_binary([<<"http://127.0.0.1:">>, integer_to_binary(Port), Path]),
    Headers = [{<<"Content-Length">>, integer_to_binary(byte_size(Body))}],
    case
        hackney:request(
            <<"POST">>,
            Url,
            Headers,
            Body,
            [with_body, {pool, false}, {recv_timeout, ?REQUEST_TIMEOUT}]
        )
    of
        {ok, Status, RespHeaders, RespBody} ->
            {ok, Status, normalize(RespHeaders), RespBody};
        {error, _} = Error ->
            Error
    end.

normalize(Headers) ->
    [{string:lowercase(N), V} || {N, V} <- Headers].

%%====================================================================
%% Log capture (for disconnect_mid_response_is_quiet)
%%====================================================================

log(Event, #{config := Pid}) ->
    Pid ! {log_event, Event},
    ok.

assert_no_error_logged() ->
    receive
        {log_event, #{level := error} = Event} ->
            ct:fail({unexpected_error_log, Event});
        {log_event, _Other} ->
            assert_no_error_logged()
    after 200 -> ok
    end.

header(Name, Headers) ->
    LName = string:lowercase(Name),
    case lists:keyfind(LName, 1, Headers) of
        {_, V} when is_binary(V) -> V;
        {_, V} when is_list(V) -> list_to_binary(V);
        false -> undefined
    end.

%%====================================================================
%% Raw-socket helpers (peer + early-hints cases)
%%====================================================================

peer_bin({IP, Port}) ->
    iolist_to_binary([inet:ntoa(IP), $:, integer_to_binary(Port)]);
peer_bin(undefined) ->
    <<"undefined">>.

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 500) of
        {ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Data} -> recv_until_closed(Sock, <<Acc/binary, Data/binary>>);
        {error, Reason} -> {Reason, Acc}
    end.

ssl_recv_all(Sock, Acc) ->
    case ssl:recv(Sock, 0, 500) of
        {ok, Data} -> ssl_recv_all(Sock, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

%% Body bytes already in this mailbox, not yet read.
queued_body_bytes() ->
    {messages, Msgs} = process_info(self(), messages),
    lists:sum([iolist_size(D) || {livery_body, _, {data, D}} <- Msgs]).
