%% @doc CT suite for the H2 adapter.
%%
%% Starts a `livery_h2' listener (h2c, no TLS), drives real requests
%% through the `h2' library's own client API, and asserts on status,
%% headers, body, and streaming behaviour.
-module(livery_h2_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

%% 8 MiB: far more than either stream window.
-define(SLOW_BODY, 8388608).
-define(REQUEST_TIMEOUT, 5000).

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
    end_stream_headers_coalesced/1,
    full_response_uses_sync_respond/1,
    oversized_response_headers_async/1,
    streaming_chunked_response/1,
    sse_response/1,
    echo_buffered_body/1,
    authority_request/1,
    error_500_on_crash/1,
    sse_crash_resets_stream/1,
    response_with_trailers/1,
    cancel_on_connection_close/1,
    body_read_infinity_unblocks_on_connection_close/1,
    concurrent_uploads_with_one_stream_reset/1,
    cancelled_requests_leave_no_worker/1,
    slow_reader_holds_client_back/1,
    send_to_gone_client_is_closed/1,
    peer_on_request/1,
    early_hints_interim/1,
    oversize_upload_delivers_413/1,
    oversize_open_upload_delivers_413/1
]).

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
        end_stream_headers_coalesced,
        full_response_uses_sync_respond,
        oversized_response_headers_async,
        streaming_chunked_response,
        sse_response,
        echo_buffered_body,
        authority_request,
        error_500_on_crash,
        sse_crash_resets_stream,
        response_with_trailers,
        cancel_on_connection_close,
        body_read_infinity_unblocks_on_connection_close,
        concurrent_uploads_with_one_stream_reset,
        cancelled_requests_leave_no_worker,
        slow_reader_holds_client_back,
        send_to_gone_client_is_closed,
        peer_on_request,
        early_hints_interim,
        oversize_upload_delivers_413,
        oversize_open_upload_delivers_413
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = application:ensure_all_started(h2),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(h2),
    _ = application:stop(livery),
    ok.

init_per_testcase(TC, Config) ->
    {ok, Listener} = livery_h2:start(
        maps:merge(opts_for(TC), #{
            port => 0,
            transport => tcp,
            stack => stack_for(TC),
            handler => handler_for(TC)
        })
    ),
    Port = h2:server_port(Listener),
    [{listener, Listener}, {port, Port} | Config].

end_per_testcase(_TC, Config) ->
    Listener = ?config(listener, Config),
    livery_h2:stop(Listener),
    ok.

%%====================================================================
%% Cases
%%====================================================================

text_response(Config) ->
    {Status, Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"hello">>, Body),
    ?assertEqual(
        <<"text/plain; charset=utf-8">>,
        header(<<"content-type">>, Headers)
    ).

json_response(Config) ->
    {Status, Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"{\"ok\":true}">>, Body),
    ?assertEqual(
        <<"application/json">>,
        header(<<"content-type">>, Headers)
    ).

empty_response(Config) ->
    {Status, _Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(204, Status),
    ?assertEqual(<<>>, Body).

%% Headers-only terminating responses (204, empty full body, and
%% admission-overload 503) must coalesce through h2:respond_async/5 in a
%% single non-blocking cast instead of send_response/4 + send_data(<<>>, true).
%% A HEAD handler returning a non-empty full response still coalesces via
%% h2:respond/5 without calling send_data/4.
end_stream_headers_coalesced(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    Self = self(),
    erlang:trace(all, true, [call, {tracer, Self}]),
    erlang:trace_pattern({h2, respond_async, 5}, true, [local]),
    erlang:trace_pattern({h2, respond, 5}, true, [local]),
    erlang:trace_pattern({h2, send_data, 4}, true, [local]),
    try
        {ok, S1} = h2:request(Conn, <<"GET">>, <<"/empty">>, base_headers(<<"GET">>, <<"/empty">>)),
        {204, _, <<>>, _} = collect_response(Conn, S1, undefined, [], [], undefined),
        {ok, S2} = h2:request(Conn, <<"GET">>, <<"/zero">>, base_headers(<<"GET">>, <<"/zero">>)),
        {200, _, <<>>, _} = collect_response(Conn, S2, undefined, [], [], undefined),
        {ok, S3} = h2:request(
            Conn, <<"HEAD">>, <<"/head">>, base_headers(<<"HEAD">>, <<"/head">>)
        ),
        {200, _, <<>>, _} = collect_response(Conn, S3, undefined, [], [], undefined),
        %% Trigger an admission-overload 503 while one request occupies the cap.
        livery_req_sup:set_max_concurrent_requests(1),
        try
            {ok, S4} = h2:request(
                Conn, <<"GET">>, <<"/hold">>, base_headers(<<"GET">>, <<"/hold">>)
            ),
            receive
                {holding, HoldPid} ->
                    {ok, S5} = h2:request(
                        Conn, <<"GET">>, <<"/empty">>, base_headers(<<"GET">>, <<"/empty">>)
                    ),
                    {503, _, <<>>, _} = collect_response(Conn, S5, undefined, [], [], undefined),
                    HoldPid ! release
            after 2000 -> ct:fail(hold_never_started)
            end,
            {204, _, <<>>, _} = collect_response(Conn, S4, undefined, [], [], undefined)
        after
            livery_req_sup:set_max_concurrent_requests(10000)
        end
    after
        erlang:trace(all, false, [call, {tracer, Self}]),
        erlang:trace_pattern({h2, respond_async, 5}, false, [local]),
        erlang:trace_pattern({h2, respond, 5}, false, [local]),
        erlang:trace_pattern({h2, send_data, 4}, false, [local]),
        h2:close(Conn)
    end,
    {AsyncCalls, SyncCalls, SendDataCalls} = drain_h2_trace(0, 0, 0),
    ?assertEqual(0, SendDataCalls),
    ?assertEqual(1, SyncCalls),
    ?assertEqual(4, AsyncCalls).

%% Full responses with bodies stay on synchronous h2:respond/5 so
%% backpressure and multi-stream coalescing hold across body sizes.
full_response_uses_sync_respond(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{
        transport => tcp,
        connection_window_size => 1048576,
        settings => #{initial_window_size => 262144}
    }),
    Self = self(),
    erlang:trace(all, true, [call, {tracer, Self}]),
    erlang:trace_pattern({h2, respond_async, 5}, true, [local]),
    erlang:trace_pattern({h2, respond, 5}, true, [local]),
    try
        {ok, S1} = h2:request(Conn, <<"GET">>, <<"/small">>, base_headers(<<"GET">>, <<"/small">>)),
        {200, _, B1, _} = collect_response(Conn, S1, undefined, [], [], undefined),
        ?assertEqual(<<"hello">>, B1),
        {ok, S2} = h2:request(
            Conn, <<"GET">>, <<"/64k1">>, base_headers(<<"GET">>, <<"/64k1">>)
        ),
        {200, _, B2, _} = collect_response(Conn, S2, undefined, [], [], undefined),
        ?assertEqual(binary:copy(<<"b">>, 65537), B2)
    after
        erlang:trace(all, false, [call, {tracer, Self}]),
        erlang:trace_pattern({h2, respond_async, 5}, false, [local]),
        erlang:trace_pattern({h2, respond, 5}, false, [local]),
        h2:close(Conn)
    end,
    {AsyncCalls, SyncCalls, _} = drain_h2_trace(0, 0, 0),
    ?assertEqual(0, AsyncCalls),
    ?assertEqual(2, SyncCalls).

%% Oversized response headers (> 16 KiB default max frame size) on a
%% headers-only terminating response (204) still arrive intact via
%% h2:respond_async/5's internal CONTINUATION fallback.
oversized_response_headers_async(Config) ->
    {Status, Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(204, Status),
    ?assertEqual(<<>>, Body),
    ?assertEqual(binary:copy(<<"v">>, 20000), header(<<"x-big">>, Headers)).

drain_h2_trace(A, R, D) ->
    receive
        {trace, _, call, {h2, respond_async, _}} -> drain_h2_trace(A + 1, R, D);
        {trace, _, call, {h2, respond, _}} -> drain_h2_trace(A, R + 1, D);
        {trace, _, call, {h2, send_data, _}} -> drain_h2_trace(A, R, D + 1)
    after 0 ->
        {A, R, D}
    end.

streaming_chunked_response(Config) ->
    {200, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(<<"12345">>, Body).

sse_response(Config) ->
    {200, Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(
        <<"text/event-stream">>,
        header(<<"content-type">>, Headers)
    ),
    ?assertEqual(<<"event: tick\ndata: 1\n\nevent: tick\ndata: 2\n\n">>, Body).

echo_buffered_body(Config) ->
    {200, _, Body, _} = post(Config, <<"/">>, <<"echo me">>),
    ?assertEqual(<<"echo me">>, Body).

%% h2 0.10.2 keeps `:authority'/`:scheme' in the handler header list. The
%% adapter exposes them via livery_req:authority/1 and scheme/1, synthesizes
%% a `host' header from the authority when the client omits one, and strips
%% the pseudo-headers from the application-visible headers.
authority_request(Config) ->
    {200, _, Body, _} = get_authority(Config, <<"example.localhost">>),
    ?assertEqual(<<"example.localhost|example.localhost|http|none|none">>, Body).

error_500_on_crash(Config) ->
    {Status, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(500, Status),
    ?assertEqual(<<"internal server error">>, Body).

response_with_trailers(Config) ->
    {200, _, Body, Trailers} = get(Config, <<"/">>),
    ?assertEqual(<<"hello">>, Body),
    ?assertEqual([{<<"x-checksum">>, <<"abc">>}], Trailers).

%% A body over `max_body' gets the handler's 413, not a stream reset.
oversize_upload_delivers_413(Config) ->
    {Status, _, Body, _} = post(Config, <<"/">>, binary:copy(<<"x">>, 64)),
    ?assertEqual(413, Status),
    ?assertEqual(<<"{\"error\":\"too_big\"}">>, Body).

%% The client is still sending when the 413 goes out: it reads the
%% response, then RST_STREAM(NO_ERROR) tells it to stop.
oversize_open_upload_delivers_413(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, StreamId} = h2:request(
        Conn,
        [
            {<<":method">>, <<"POST">>},
            {<<":path">>, <<"/">>},
            {<<":scheme">>, <<"http">>},
            {<<":authority">>, <<"127.0.0.1">>}
        ],
        #{end_stream => false}
    ),
    ok = h2:send_data(Conn, StreamId, binary:copy(<<"x">>, 64), false),
    {Status, _, Body, _} = collect_response(Conn, StreamId, undefined, [], [], undefined),
    ?assertEqual(413, Status),
    ?assertEqual(<<"{\"error\":\"too_big\"}">>, Body),
    receive
        {h2, Conn, {stream_reset, StreamId, Reason}} -> ?assertEqual(no_error, Reason)
    after 5000 -> ct:fail(no_stream_reset)
    end,
    h2:close(Conn).

%%====================================================================
%% Handlers
%%====================================================================

opts_for(oversize_upload_delivers_413) -> #{max_body => 8};
opts_for(oversize_open_upload_delivers_413) -> #{max_body => 8};
opts_for(_TC) -> #{}.

stack_for(body_read_infinity_unblocks_on_connection_close) ->
    [{livery_timeout, #{after_ms => 10000}}];
stack_for(_TC) ->
    [].

handler_for(full_response_uses_sync_respond) ->
    fun(R) ->
        case livery_req:path(R) of
            <<"/small">> -> livery_resp:text(200, <<"hello">>);
            <<"/64k1">> -> livery_resp:text(200, binary:copy(<<"b">>, 65537))
        end
    end;
handler_for(oversized_response_headers_async) ->
    fun(_R) ->
        Resp = livery_resp:empty(204),
        livery_resp:with_header(<<"x-big">>, binary:copy(<<"v">>, 20000), Resp)
    end;
handler_for(end_stream_headers_coalesced) ->
    Parent = self(),
    fun(R) ->
        case livery_req:path(R) of
            <<"/empty">> ->
                livery_resp:empty(204);
            <<"/zero">> ->
                livery_resp:text(200, <<>>);
            <<"/head">> ->
                livery_resp:text(200, <<"ignored">>);
            <<"/hold">> ->
                Parent ! {holding, self()},
                receive
                    release -> livery_resp:empty(204)
                after 5000 -> livery_resp:empty(500)
                end
        end
    end;
handler_for(TC) when
    TC =:= oversize_upload_delivers_413; TC =:= oversize_open_upload_delivers_413
->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        case livery_body:read_all(Reader, 5000) of
            {ok, Bytes, _} -> livery_resp:text(200, Bytes);
            {error, body_too_large, _} -> livery_resp:json(413, <<"{\"error\":\"too_big\"}">>)
        end
    end;
handler_for(peer_on_request) ->
    fun(R) ->
        Body =
            case livery_req:peer(R) of
                {{127, 0, 0, 1}, Port} when is_integer(Port), Port > 0 ->
                    <<"peer-ok">>;
                Other ->
                    iolist_to_binary(io_lib:format("~p", [Other]))
            end,
        livery_resp:text(200, Body)
    end;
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
handler_for(cancelled_requests_leave_no_worker) ->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        _ = livery_body:read_all(Reader, 5000),
        livery_resp:text(200, <<"read">>)
    end;
handler_for(early_hints_interim) ->
    fun(R) ->
        ok = livery_req:inform(
            103, [{<<"link">>, <<"</app.css>; rel=preload; as=style">>}], R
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
handler_for(authority_request) ->
    fun(R) ->
        Fields = [
            livery_req:authority(R),
            livery_req:header(<<"host">>, R, <<"none">>),
            livery_req:scheme(R),
            livery_req:header(<<":authority">>, R, <<"none">>),
            livery_req:header(<<":scheme">>, R, <<"none">>)
        ],
        livery_resp:text(200, lists:join(<<"|">>, Fields))
    end;
handler_for(sse_crash_resets_stream) ->
    Producer = fun(Emit) ->
        Emit(#{event => <<"tick">>, data => <<"1">>}),
        error(boom)
    end,
    fun(_R) -> livery_resp:sse(200, Producer) end;
handler_for(error_500_on_crash) ->
    fun(_R) -> error(boom) end;
handler_for(response_with_trailers) ->
    fun(_R) ->
        Resp = livery_resp:text(200, <<"hello">>),
        livery_resp:with_trailers([{<<"x-checksum">>, <<"abc">>}], Resp)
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
handler_for(cancel_on_connection_close) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        livery_resp:stream(200, [], fun(Emit) ->
            Emit(<<"start">>),
            Test ! handler_ready,
            receive
                {livery_disconnect, _, _} -> ok
            after 10000 -> ok
            end
        end)
    end;
handler_for(body_read_infinity_unblocks_on_connection_close) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        Test ! handler_ready,
        {stream, Reader} = livery_req:body(R),
        Test ! {body_result, livery_body:read(Reader, infinity)},
        livery_resp:empty(499)
    end;
handler_for(concurrent_uploads_with_one_stream_reset) ->
    Test = self(),
    fun(R) ->
        Path = livery_req:path(R),
        Test ! {ready, Path},
        {stream, Reader} = livery_req:body(R),
        case livery_body:read_all(Reader, 5000) of
            {ok, Bytes, _} ->
                livery_resp:text(200, Bytes);
            {error, Reason, _} ->
                Test ! {upload_reset, Path, Reason},
                livery_resp:empty(499)
        end
    end;
%% Cases that exercise the adapter directly (no listener traffic).
handler_for(_TC) ->
    fun(_R) -> livery_resp:text(200, <<"ok">>) end.

%% A plain CONNECT carries its target in `:authority' and has no `:path'
%% (RFC 9113 section 8.5). The handler sees that target as the path, as
%% it sees the authority-form target over HTTP/1.1.
plain_connect_target(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    try
        {ok, StreamId} = h2:request(
            Conn,
            [{<<":method">>, <<"CONNECT">>}, {<<":authority">>, <<"example.com:443">>}],
            #{}
        ),
        ?assertEqual(
            {200, <<"CONNECT example.com:443">>},
            connect_response(h2, Conn, StreamId, undefined, <<>>)
        )
    after
        h2:close(Conn)
    end.

connect_response(Tag, Conn, StreamId, Status, Acc) ->
    receive
        {Tag, Conn, {response, StreamId, S, _}} ->
            connect_response(Tag, Conn, StreamId, S, Acc);
        {Tag, Conn, {data, StreamId, Bin, true}} ->
            {Status, <<Acc/binary, Bin/binary>>};
        {Tag, Conn, {data, StreamId, Bin, false}} ->
            connect_response(Tag, Conn, StreamId, Status, <<Acc/binary, Bin/binary>>);
        {Tag, Conn, {stream_reset, StreamId, Reason}} ->
            {reset, Reason}
    after 5000 -> {timeout, Status, Acc}
    end.

%% The handler crashes after its first event. The response has started,
%% so it cannot become a 500: the stream is reset (RFC 9113 section
%% 6.4) and no second response is written on it.
sse_crash_resets_stream(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, StreamId} = h2:request(Conn, <<"GET">>, <<"/">>, [{<<"host">>, <<"127.0.0.1">>}]),
    Events = stream_events(Conn, StreamId, []),
    h2:close(Conn),
    ?assertMatch([{response, StreamId, 200, _} | _], Events),
    ?assertMatch({stream_reset, StreamId, _}, lists:last(Events)),
    ?assertEqual([200], [S || {response, _, S, _} <- Events]),
    Body = iolist_to_binary([D || {data, _, D, _} <- Events]),
    ?assertEqual(<<"event: tick\ndata: 1\n\n">>, Body).

%% Every event of one stream, up to the one that ends it.
stream_events(Conn, StreamId, Acc) ->
    receive
        {h2, Conn, {stream_reset, StreamId, _} = E} -> lists:reverse([E | Acc]);
        {h2, Conn, {data, StreamId, _, true} = E} -> lists:reverse([E | Acc]);
        {h2, Conn, {trailers, StreamId, _} = E} -> lists:reverse([E | Acc]);
        {h2, Conn, E} when element(2, E) =:= StreamId -> stream_events(Conn, StreamId, [E | Acc]);
        {h2, Conn, _Other} -> stream_events(Conn, StreamId, Acc)
    after ?REQUEST_TIMEOUT -> lists:reverse([timeout | Acc])
    end.

%% A reset livery issues itself (here emit failing on a file response)
%% is not a client disconnect: on_disconnect callbacks must not run.
emit_reset_no_disconnect(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, _StreamId} = h2:request(Conn, <<"GET">>, <<"/">>, [{<<"host">>, <<"127.0.0.1">>}]),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    receive
        cancelled -> ct:fail(on_disconnect_fired_on_local_reset)
    after 1000 -> ok
    end,
    h2:close(Conn).

cancel_on_connection_close(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, _StreamId} = h2:request(Conn, <<"GET">>, <<"/">>, [
        {<<"host">>, <<"127.0.0.1">>}
    ]),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    %% Closing the client connection terminates the server-side h2
    %% connection process, which the translator monitors -> fire.
    h2:close(Conn),
    receive
        cancelled -> ok
    after 5000 -> ct:fail(cancel_callback_not_run)
    end.

%% A handler blocked in livery_body:read(Reader, infinity) behind
%% livery_timeout unblocks promptly when the H2 connection closes mid-body.
body_read_infinity_unblocks_on_connection_close(Config) ->
    Before = livery_req_sup:in_flight(),
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, _StreamId} = h2:request(Conn, post_headers(), #{end_stream => false}),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    h2:close(Conn),
    receive
        {body_result, {error, {client_reset, {connection_closed, _}}, _}} -> ok;
        {body_result, Other} -> ct:fail({unexpected_body_result, Other})
    after 3000 -> ct:fail(body_read_infinity_hung_on_h2_close)
    end,
    receive
        cancelled -> ok
    after 3000 -> ct:fail(cancel_callback_not_run)
    end,
    receive
        cancelled -> ct:fail(duplicate_cancel_callback)
    after 100 -> ok
    end,
    await_in_flight(Before, 2000).

%% Two concurrent H2 uploads on the same connection: resetting one stream
%% mid-body must not disturb the sibling upload.
concurrent_uploads_with_one_stream_reset(Config) ->
    Before = livery_req_sup:in_flight(),
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    try
        H1 = [
            {<<":method">>, <<"POST">>},
            {<<":path">>, <<"/drop">>},
            {<<":scheme">>, <<"http">>},
            {<<":authority">>, <<"127.0.0.1">>}
        ],
        H2 = [
            {<<":method">>, <<"POST">>},
            {<<":path">>, <<"/keep">>},
            {<<":scheme">>, <<"http">>},
            {<<":authority">>, <<"127.0.0.1">>}
        ],
        {ok, S1} = h2:request(Conn, H1, #{end_stream => false}),
        {ok, S2} = h2:request(Conn, H2, #{end_stream => false}),
        receive
            {ready, <<"/drop">>} -> ok
        after 5000 -> ct:fail(drop_not_ready)
        end,
        receive
            {ready, <<"/keep">>} -> ok
        after 5000 -> ct:fail(keep_not_ready)
        end,
        ok = h2:send_data(Conn, S1, <<"partial-">>, false),
        ok = h2:send_data(Conn, S2, <<"part1-">>, false),
        ok = h2:cancel(Conn, S1),
        ok = h2:send_data(Conn, S2, <<"part2">>, true),
        {200, _, Body, _} = collect_response(Conn, S2, undefined, [], [], undefined),
        ?assertEqual(<<"part1-part2">>, Body),
        receive
            {upload_reset, <<"/drop">>, {client_reset, _}} -> ok
        after 5000 -> ct:fail(drop_did_not_reset)
        end
    after
        h2:close(Conn)
    end,
    await_in_flight(Before, 2000).

%% A handler that does not read yet holds the client back to the stream
%% window, then still gets the whole body once it reads.
slow_reader_holds_client_back(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, StreamId} = h2:request(Conn, post_headers(), #{end_stream => false}),
    Piece = binary:copy(<<"x">>, 65536),
    Pieces = ?SLOW_BODY div 65536,
    _ = spawn_link(fun() ->
        [
            ok = h2:send_data(Conn, StreamId, Piece, N =:= Pieces, #{block => 30000})
         || N <- lists:seq(1, Pieces)
        ]
    end),
    {Status, _, Body, _} = collect_response(Conn, StreamId, undefined, [], [], undefined),
    ?assertEqual(200, Status),
    [Early, Late, Read] = [binary_to_integer(B) || B <- binary:split(Body, <<" ">>, [global])],
    ?assertEqual(?SLOW_BODY, Read),
    %% Held back, the client sends nothing more while the handler does not
    %% read, and never the whole body. Without flow control the count is
    %% still growing, or the whole body is already in.
    ?assertEqual(Early, Late),
    ?assert(Late < ?SLOW_BODY),
    h2:close(Conn).

post_headers() ->
    [
        {<<":method">>, <<"POST">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"http">>},
        {<<":authority">>, <<"127.0.0.1">>}
    ].

%% Streams the client cancels right after their HEADERS must not leave
%% a request worker behind, whether the cancel lands before or after
%% the stream is registered.
cancelled_requests_leave_no_worker(Config) ->
    Before = livery_req_sup:in_flight(),
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    Headers = [
        {<<":method">>, <<"POST">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"http">>},
        {<<":authority">>, <<"127.0.0.1">>}
    ],
    [
        begin
            {ok, StreamId} = h2:request(Conn, Headers, #{end_stream => false}),
            _ = h2:cancel(Conn, StreamId)
        end
     || _ <- lists:seq(1, 50)
    ],
    await_in_flight(Before, 2000),
    h2:close(Conn).

%% Wait until no request worker is left, or fail after Ms.
await_in_flight(Expected, Ms) when Ms =< 0 ->
    ?assertEqual(Expected, livery_req_sup:in_flight());
await_in_flight(Expected, Ms) ->
    case livery_req_sup:in_flight() of
        Expected ->
            ok;
        _ ->
            timer:sleep(20),
            await_in_flight(Expected, Ms - 20)
    end.

%% A send to a connection whose client has gone away must report
%% `{error, closed}` (like gen_tcp:send on H1), not crash the worker.
%% The crash path would error-log the response body carried in the
%% stacktrace, a throughput sink on large responses. A dead connection
%% process makes the underlying gen_statem:call exit with `{noproc, _}`,
%% the same shape as a real mid-response disconnect.
send_to_gone_client_is_closed(_Config) ->
    Dead = spawn(fun() -> ok end),
    Ref = monitor(process, Dead),
    receive
        {'DOWN', Ref, process, Dead, _} -> ok
    after 5000 -> ct:fail(proc_not_dead)
    end,
    Stream = {Dead, 1, <<"h2">>},
    ?assertEqual({error, closed}, livery_h2:send_full(Stream, 200, [], <<"body">>, #{})),
    ?assertEqual(
        {error, closed},
        livery_h2:send_full(Stream, 200, [], binary:copy(<<"x">>, 65537), #{})
    ),
    ?assertEqual(
        {error, closed}, livery_h2:send_data(Stream, <<"body">>, #{end_stream => true})
    ),
    ?assertEqual(
        {error, closed}, livery_h2:send_headers(Stream, 200, [], #{end_stream => true})
    ),
    ?assertEqual({error, closed}, livery_h2:send_trailers(Stream, [{<<"x">>, <<"y">>}])),
    ?assertEqual(ok, livery_h2:reset(Stream, closed)).

%% Regression: livery_req:peer/1 carries the client address on plain
%% HTTP/2 requests (it used to be undefined).
peer_on_request(Config) ->
    {Status, _Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"peer-ok">>, Body).

%% A 103 interim HEADERS block reaches the client ahead of the final
%% response on the same stream.
early_hints_interim(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, StreamId} = h2:request(Conn, <<"GET">>, <<"/">>, [
        {<<"host">>, <<"127.0.0.1">>}
    ]),
    {Infos, {Status, _Headers, Body, _}} = collect_with_informational(Conn, StreamId),
    ?assertMatch([{103, _}], Infos),
    [{103, Hs}] = Infos,
    ?assertEqual(
        <<"</app.css>; rel=preload; as=style">>,
        header(<<"link">>, Hs)
    ),
    ?assertEqual(200, Status),
    ?assertEqual(<<"hinted">>, Body),
    h2:close(Conn).

collect_with_informational(Conn, StreamId) ->
    collect_with_informational(Conn, StreamId, []).

%% Interim events strictly precede the final response HEADERS; once
%% that arrives, hand off to the shared collector for body/trailers.
collect_with_informational(Conn, StreamId, Infos) ->
    receive
        {h2, Conn, {informational, StreamId, S, Hs}} ->
            collect_with_informational(Conn, StreamId, [{S, Hs} | Infos]);
        {h2, Conn, {response, StreamId, S, Hs}} ->
            Result = collect_response(Conn, StreamId, S, Hs, [], undefined),
            {lists:reverse(Infos), Result}
    after ?REQUEST_TIMEOUT ->
        {lists:reverse(Infos), {error, timeout}}
    end.

%%====================================================================
%% HTTP/2 client helpers
%%====================================================================

get(Config, Path) ->
    request(<<"GET">>, Config, Path, <<>>).

%% Send an explicit `:authority' and no `host' header, so the test can
%% assert the adapter populates the authority and synthesizes `host'.
get_authority(Config, Authority) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    {ok, StreamId} = h2:request(Conn, [
        {<<":method">>, <<"GET">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"http">>},
        {<<":authority">>, Authority}
    ]),
    Result = collect_response(Conn, StreamId, undefined, [], [], undefined),
    h2:close(Conn),
    Result.

post(Config, Path, Body) ->
    request(<<"POST">>, Config, Path, Body).

request(Method, Config, Path, Body) ->
    Port = ?config(port, Config),
    {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
    Headers = base_headers(Method, Path),
    {ok, StreamId} =
        case byte_size(Body) of
            0 ->
                h2:request(Conn, Method, Path, Headers);
            _ ->
                h2:request(
                    Conn,
                    Method,
                    Path,
                    Headers ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))}],
                    Body
                )
        end,
    Result = collect_response(Conn, StreamId, undefined, [], [], undefined),
    h2:close(Conn),
    Result.

base_headers(_Method, _Path) ->
    %% Pseudo-headers are injected by h2:send_request. Use a regular
    %% `host' header for :authority derivation.
    [{<<"host">>, <<"127.0.0.1">>}].

collect_response(Conn, StreamId, Status, Headers, BodyAcc, Trailers) ->
    receive
        {h2, Conn, {response, StreamId, S, Hs}} ->
            collect_response(Conn, StreamId, S, Hs, BodyAcc, Trailers);
        {h2, Conn, {data, StreamId, Chunk, false}} ->
            collect_response(
                Conn,
                StreamId,
                Status,
                Headers,
                [Chunk | BodyAcc],
                Trailers
            );
        {h2, Conn, {data, StreamId, Chunk, true}} ->
            {Status, Headers, iolist_to_binary(lists:reverse([Chunk | BodyAcc])), Trailers};
        {h2, Conn, {trailers, StreamId, T}} ->
            {Status, Headers, iolist_to_binary(lists:reverse(BodyAcc)), T};
        {h2, Conn, {stream_reset, StreamId, R}} ->
            {error, R};
        {h2, Conn, _Other} ->
            collect_response(Conn, StreamId, Status, Headers, BodyAcc, Trailers)
    after ?REQUEST_TIMEOUT ->
        {error, timeout}
    end.

header(Name, Headers) ->
    LName = string:lowercase(Name),
    case lists:keyfind(LName, 1, normalize(Headers)) of
        {_, V} -> V;
        false -> undefined
    end.

normalize(Hs) ->
    [{string:lowercase(N), V} || {N, V} <- Hs].

%% Body bytes already in this mailbox, not yet read.
queued_body_bytes() ->
    {messages, Msgs} = process_info(self(), messages),
    lists:sum([iolist_size(D) || {livery_body, _, {data, D}} <- Msgs]).
