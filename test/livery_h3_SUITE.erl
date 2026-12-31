%% @doc CT suite for the H3 adapter.
%%
%% Starts a `livery_h3' listener with self-signed certs and drives
%% real QUIC requests through the `quic' library's own H3 client.
-module(livery_h3_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

%% 8 MiB: far more than either stream window.
-define(SLOW_BODY, 8388608).

-define(BIG_CHUNK, 1048576).
-define(BIG_CHUNKS, 48).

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
    ipv4_ip_with_inet6_flag/1,
    emit_reset_no_disconnect/1,
    large_body_backpressure/1,
    json_response/1,
    empty_response/1,
    streaming_chunked_response/1,
    sse_response/1,
    echo_buffered_body/1,
    error_500_on_crash/1,
    sse_crash_resets_stream/1,
    response_with_trailers/1,
    cancel_on_connection_close/1,
    cancelled_requests_leave_no_worker/1,
    slow_reader_holds_client_back/1,
    send_to_gone_client_is_closed/1,
    peer_on_request/1,
    scheme_and_authority_on_request/1,
    named_restart_creates_no_atom/1,
    early_hints_interim/1,
    body_too_large_no_disconnect/1,
    oversize_upload_delivers_413/1,
    oversize_open_upload_delivers_413/1,
    bodyless_get_reads_eof/1,
    large_full_response/1,
    full_response_send_piece_boundaries/1,
    custom_connection_handler_preserves_peer/1,
    peer_updates_after_migration/1,
    custom_owner_receives_requests_and_events_in_order/1,
    custom_owner_death_closes_connection/1,
    custom_handler_override_preserves_default_request_shape/1,
    client_stop_sending_cancels_response_stream/1,
    client_stop_sending_preserves_open_request_body/1,
    body_read_infinity_unblocks_on_connection_close/1
]).

%%====================================================================
%% Suite plumbing
%%====================================================================

all() ->
    [
        text_response,
        ipv4_ip_with_inet6_flag,
        plain_connect_target,
        emit_reset_no_disconnect,
        large_body_backpressure,
        json_response,
        empty_response,
        streaming_chunked_response,
        sse_response,
        echo_buffered_body,
        error_500_on_crash,
        sse_crash_resets_stream,
        response_with_trailers,
        cancel_on_connection_close,
        cancelled_requests_leave_no_worker,
        slow_reader_holds_client_back,
        send_to_gone_client_is_closed,
        peer_on_request,
        scheme_and_authority_on_request,
        named_restart_creates_no_atom,
        early_hints_interim,
        body_too_large_no_disconnect,
        oversize_upload_delivers_413,
        oversize_open_upload_delivers_413,
        bodyless_get_reads_eof,
        large_full_response,
        full_response_send_piece_boundaries,
        custom_connection_handler_preserves_peer,
        peer_updates_after_migration,
        custom_owner_receives_requests_and_events_in_order,
        custom_owner_death_closes_connection,
        custom_handler_override_preserves_default_request_shape,
        client_stop_sending_cancels_response_stream,
        client_stop_sending_preserves_open_request_body,
        body_read_infinity_unblocks_on_connection_close
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = application:ensure_all_started(quic),
    {ok, CertDer, KeyDer} = livery_test_certs:load(),
    [{cert, CertDer}, {key, KeyDer} | Config].

end_per_suite(_Config) ->
    _ = application:stop(quic),
    _ = application:stop(livery),
    ok.

init_per_testcase(TC, Config) ->
    Cert = ?config(cert, Config),
    Key = ?config(key, Config),
    {ok, Listener} = livery_h3:start(
        maps:merge(opts_for(TC), #{
            port => 0,
            cert => Cert,
            key => Key,
            stack => stack_for(TC),
            handler => handler_for(TC)
        })
    ),
    {ok, Port} = quic:get_server_port(Listener),
    [{listener, Listener}, {port, Port} | Config].

end_per_testcase(_TC, Config) ->
    Listener = ?config(listener, Config),
    livery_h3:stop(Listener),
    ok.

%%====================================================================
%% Cases
%%====================================================================

%% Regression: livery_req:peer/1 carries the client address on plain
%% HTTP/3 requests (it used to be undefined).
peer_on_request(Config) ->
    {Status, _Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"peer-ok">>, Body).

%% Regression: H3 requests carry the client's `:scheme' and
%% `:authority'. The scheme used to read `http', so WebTransport refused
%% every session and HSTS was never sent over HTTP/3.
scheme_and_authority_on_request(Config) ->
    {Status, _Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"https localhost">>, Body).

%% Regression: start/1 used to mint a fresh atom on every call, even
%% when the caller passed a stable `name'.
named_restart_creates_no_atom(Config) ->
    Opts = #{
        name => livery_h3_named_restart,
        port => 0,
        cert => ?config(cert, Config),
        key => ?config(key, Config),
        stack => [],
        handler => fun(_) -> livery_resp:text(200, <<"ok">>) end
    },
    Cycle = fun() ->
        {ok, Name} = livery_h3:start(Opts),
        livery_h3:stop(Name)
    end,
    Cycle(),
    Before = erlang:system_info(atom_count),
    [Cycle() || _ <- lists:seq(1, 5)],
    ?assertEqual(Before, erlang:system_info(atom_count)).

%% A 103 reaches the client ahead of the final response on the same
%% stream; quic_h3 reports each HEADERS block as a response event.
early_hints_interim(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"GET">>),
    try
        {103, Hints} = receive_response(Conn, StreamId),
        ?assertEqual(<<"</app.css>; rel=preload; as=style">>, header(<<"link">>, Hints)),
        {Status, _Headers, Body, _} = collect_response(
            Conn, StreamId, undefined, [], [], undefined
        ),
        ?assertEqual(200, Status),
        ?assertEqual(<<"hinted">>, Body)
    after
        catch quic_h3:close(Conn)
    end.

%% A handler that does not read yet holds the client back to the stream
%% window, then still gets the whole body once it reads.
slow_reader_holds_client_back(Config) ->
    {ok, Conn} = quic_h3:connect(
        <<"localhost">>, ?config(port, Config), #{verify => verify_none, sync => true}
    ),
    Headers = [
        {<<":method">>, <<"POST">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
    ],
    {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => false}),
    Piece = binary:copy(<<"x">>, 65536),
    Pieces = ?SLOW_BODY div 65536,
    _ = spawn_link(fun() ->
        [send_piece(Conn, StreamId, Piece, N =:= Pieces) || N <- lists:seq(1, Pieces)]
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
    catch quic_h3:close(Conn).

%% quic refuses a write while its send queue is full; try again shortly.
send_piece(Conn, StreamId, Piece, Fin) ->
    case quic_h3:send_data(Conn, StreamId, Piece, Fin) of
        ok ->
            ok;
        {error, send_queue_full} ->
            timer:sleep(5),
            send_piece(Conn, StreamId, Piece, Fin)
    end.

%% Streams the client cancels right after their HEADERS must not leave
%% a request worker behind, whether the cancel lands before or after
%% the stream is registered.
cancelled_requests_leave_no_worker(Config) ->
    Before = livery_req_sup:in_flight(),
    {ok, Conn} = quic_h3:connect(
        <<"localhost">>, ?config(port, Config), #{verify => verify_none, sync => true}
    ),
    Headers = [
        {<<":method">>, <<"POST">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
    ],
    [
        begin
            {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => false}),
            _ = quic_h3:cancel(Conn, StreamId)
        end
     || _ <- lists:seq(1, 50)
    ],
    await_in_flight(Before, 2000),
    catch quic_h3:close(Conn).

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

text_response(Config) ->
    {Status, Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"hello">>, Body),
    ?assertEqual(
        <<"text/plain; charset=utf-8">>,
        header(<<"content-type">>, Headers)
    ).

%% An explicit IPv4 address decides the family even with `inet6 => true',
%% as on the other listeners: the listener starts and serves.
ipv4_ip_with_inet6_flag(Config) ->
    {Status, _Headers, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"hello">>, Body).

%% A plain CONNECT carries its target in `:authority' and has no `:path'
%% (RFC 9114 section 4.4). quic 3.4 passes it to the server without the
%% extended CONNECT setting; the handler sees the target as the path, as
%% over HTTP/1.1 and HTTP/2.
plain_connect_target(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    try
        {ok, StreamId} = quic_h3:request(
            Conn,
            [{<<":method">>, <<"CONNECT">>}, {<<":authority">>, <<"example.com:443">>}],
            #{end_stream => false}
        ),
        ?assertEqual(
            {200, <<"CONNECT example.com:443">>},
            connect_response(Conn, StreamId, undefined, <<>>)
        )
    after
        catch quic_h3:close(Conn)
    end.

connect_response(Conn, StreamId, Status, Acc) ->
    receive
        {quic_h3, Conn, {response, StreamId, S, _}} ->
            connect_response(Conn, StreamId, S, Acc);
        {quic_h3, Conn, {data, StreamId, Bin, true}} ->
            {Status, <<Acc/binary, Bin/binary>>};
        {quic_h3, Conn, {data, StreamId, Bin, false}} ->
            connect_response(Conn, StreamId, Status, <<Acc/binary, Bin/binary>>);
        {quic_h3, Conn, {stream_reset, StreamId, Reason}} ->
            {reset, Reason}
    after 5000 -> {timeout, Status, Acc}
    end.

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

error_500_on_crash(Config) ->
    {Status, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(500, Status),
    ?assertEqual(<<"internal server error">>, Body).

response_with_trailers(Config) ->
    {200, _, Body, Trailers} = get(Config, <<"/">>),
    ?assertEqual(<<"hello">>, Body),
    ?assertEqual([{<<"x-checksum">>, <<"abc">>}], Trailers).

%% A body over `max_body' is not a client disconnect, so it must not
%% fire `on_disconnect' (same as H2).
body_too_large_no_disconnect(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"POST">>),
    ok = quic_h3:send_data(Conn, StreamId, binary:copy(<<"x">>, 64), true),
    receive
        {read, Result} -> ?assertMatch({error, body_too_large, _}, Result)
    after 10000 -> ct:fail(no_body_read)
    end,
    assert_no_cancel(),
    catch quic_h3:close(Conn).

%% A body over `max_body' gets the handler's 413, not a stream reset.
oversize_upload_delivers_413(Config) ->
    {Status, _, Body, _} = post(Config, <<"/">>, binary:copy(<<"x">>, 64)),
    ?assertEqual(413, Status),
    ?assertEqual(<<"{\"error\":\"too_big\"}">>, Body).

%% The client is still sending when the 413 goes out: it reads the
%% response, then STOP_SENDING(H3_NO_ERROR) tells it to stop.
oversize_open_upload_delivers_413(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"POST">>),
    try
        ok = quic_h3:send_data(Conn, StreamId, binary:copy(<<"x">>, 64), false),
        {Status, _, Body, _} = collect_response(Conn, StreamId, undefined, [], [], undefined),
        ?assertEqual(413, Status),
        ?assertEqual(<<"{\"error\":\"too_big\"}">>, Body),
        receive
            {quic_h3, Conn, {stop_sending, StreamId, Code}} -> ?assertEqual(16#100, Code)
        after 5000 -> ct:fail(no_stop_sending)
        end
    after
        catch quic_h3:close(Conn)
    end.

%% A request that ends with its headers reaches end of body, so a
%% handler reading it does not wait forever.
bodyless_get_reads_eof(Config) ->
    {Status, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"eof">>, Body).

%% A full response larger than a single H3 send piece (64 KiB) goes
%% through send_full/5's multi-piece path and arrives intact.
large_full_response(Config) ->
    {Status, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(binary:copy(<<"z">>, 131072), Body).

%% Exact ?SEND_PIECE (65536) boundary: 65535 and 65536 take the coalesced
%% quic_h3:respond/5 path, while 65537 takes the multi-piece path.
full_response_send_piece_boundaries(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    try
        lists:foreach(
            fun(Size) ->
                Path = <<"/", (integer_to_binary(Size))/binary>>,
                {200, _, Body, _} = get_on_conn(Conn, Path),
                Expected = boundary_payload(Size),
                ?assertEqual(Size, byte_size(Body)),
                ?assertEqual(crypto:hash(sha256, Expected), crypto:hash(sha256, Body))
            end,
            [65535, 65536, 65537]
        )
    after
        catch quic_h3:close(Conn)
    end.

boundary_payload(Size) ->
    iolist_to_binary([<<(I rem 251):8>> || I <- lists:seq(1, Size)]).

%% A caller-supplied connection_handler still runs while livery_h3 keeps
%% caching peer metadata for requests.
custom_connection_handler_preserves_peer(Config) ->
    {Status, _, Body, _} = get(Config, <<"/">>),
    ?assertEqual(200, Status),
    ?assertEqual(<<"peer-ok">>, Body),
    receive
        {custom_conn_handler, QuicConn} when is_pid(QuicConn) -> ok
    after 2000 -> ct:fail(custom_connection_handler_not_called)
    end.

%% RFC 9000 Section 9: after a QUIC connection migrates to a new client
%% address/port on the same connection, livery_req:peer/1 on subsequent
%% requests must reflect the migrated peer address, not the initial one.
peer_updates_after_migration(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    try
        QuicConn = quic_h3:get_quic_conn(Conn),
        {ok, {_, ClientPortBefore}} = quic:sockname(QuicConn),
        Self = self(),
        erlang:trace(all, true, [call, {tracer, Self}]),
        erlang:trace_pattern({quic_connection, peername, 1}, true, [local]),
        try
            {200, _, BodyBefore, _} = get_on_conn(Conn, <<"/before">>),
            PortBefore = binary_to_integer(BodyBefore),
            ?assertEqual(ClientPortBefore, PortBefore),
            ok = migrate_when_ready(QuicConn, 40),
            {ok, {_, ClientPortAfter}} = quic:sockname(QuicConn),
            ?assertNotEqual(ClientPortBefore, ClientPortAfter),
            {200, _, BodyAfter, _} = get_on_conn(Conn, <<"/after">>),
            PortAfter = binary_to_integer(BodyAfter),
            ?assertEqual(ClientPortAfter, PortAfter)
        after
            erlang:trace(all, false, [call, {tracer, Self}]),
            erlang:trace_pattern({quic_connection, peername, 1}, false, [local])
        end,
        ?assertEqual(0, count_peername_calls(0))
    after
        catch quic_h3:close(Conn)
    end.

count_peername_calls(N) ->
    receive
        {trace, _, call, {quic_connection, peername, _}} ->
            count_peername_calls(N + 1)
    after 0 ->
        N
    end.

migrate_when_ready(_QuicConn, 0) ->
    ct:fail(migration_never_got_spare_cid);
migrate_when_ready(QuicConn, Tries) ->
    case quic:migrate(QuicConn) of
        ok ->
            ok;
        {error, no_available_connection_id} ->
            timer:sleep(25),
            migrate_when_ready(QuicConn, Tries - 1);
        Other ->
            ct:fail({migrate_failed, Other})
    end.

get_on_conn(Conn, Path) ->
    Headers = [
        {<<":method">>, <<"GET">>},
        {<<":path">>, Path},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
    ],
    {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => true}),
    collect_response(Conn, StreamId, undefined, [], [], undefined).

%% A connection_handler returning #{owner => Pid} receives connection events
%% and 5-tuple request notifications in arrival order without receiving HTTP
%% request bodies (including for POSTs whose handler returns early).
custom_owner_receives_requests_and_events_in_order(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    Owner =
        receive
            {custom_owner, Pid} -> Pid
        after 3000 -> ct:fail(no_custom_owner_started)
        end,
    try
        ?assertMatch({200, _, <<"/r1">>, _}, get_on_conn(Conn, <<"/r1">>)),
        ?assertMatch({200, _, <<"/r2">>, _}, get_on_conn(Conn, <<"/r2">>)),
        ?assertMatch({200, _, <<"/r3">>, _}, get_on_conn(Conn, <<"/r3">>)),
        ?assertMatch({200, _, <<"post-body">>, _}, post_on_conn(Conn, <<"/p1">>, <<"post-body">>)),
        %% Handler returns early without reading the body on /early.
        ?assertMatch({200, _, <<"early">>, _}, post_on_conn(Conn, <<"/early">>, <<"ignored-body">>))
    after
        catch quic_h3:close(Conn)
    end,
    Events = await_owner_closed(Owner, 5000),
    ?assert(lists:member(connected, Events)),
    Requests = [E || E <- Events, is_tuple(E), element(1, E) =:= request],
    ?assertEqual(5, length(Requests)),
    %% Exact 5-tuple shape ({request, StreamId, Method, Path, Headers}).
    ?assertEqual(
        [
            {<<"GET">>, <<"/r1">>},
            {<<"GET">>, <<"/r2">>},
            {<<"GET">>, <<"/r3">>},
            {<<"POST">>, <<"/p1">>},
            {<<"POST">>, <<"/early">>}
        ],
        [{M, P} || {request, _Sid, M, P, _Hs} <- Requests]
    ),
    %% HTTP request bodies must never leak to the custom owner.
    DataEvents = [E || E <- Events, is_tuple(E), element(1, E) =:= data],
    ?assertEqual([], DataEvents),
    %% connected must precede the first request, and closed must follow the last.
    ?assertMatch({connected, {request, _, _, <<"/r1">>, _}}, {hd(Events), hd(Requests)}),
    ?assertMatch({closed, _}, lists:last(Events)),
    Owner ! stop.

%% When a custom owner returned by connection_handler dies, the HTTP/3
%% connection closes promptly (matching quic_h3's own owner_monitor contract).
custom_owner_death_closes_connection(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    Owner =
        receive
            {custom_owner, Pid} -> Pid
        after 3000 -> ct:fail(no_custom_owner_started)
        end,
    try
        ?assertMatch({200, _, <<"ok">>, _}, get_on_conn(Conn, <<"/alive">>)),
        exit(Owner, kill),
        await_h3_closed(Conn, 5000)
    after
        catch quic_h3:close(Conn)
    end.

%% A connection_handler returning #{handler => Fun, owner => Pid} takes over
%% dispatch completely and keeps quic_h3's default 5-tuple request shape.
custom_handler_override_preserves_default_request_shape(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    Owner =
        receive
            {custom_owner, Pid} -> Pid
        after 3000 -> ct:fail(no_custom_owner_started)
        end,
    try
        ?assertMatch({200, _, <<"custom-handler">>, _}, get_on_conn(Conn, <<"/override">>))
    after
        catch quic_h3:close(Conn)
    end,
    Events = await_owner_closed(Owner, 5000),
    Requests = [E || E <- Events, is_tuple(E), element(1, E) =:= request],
    ?assertMatch([{request, _, <<"GET">>, <<"/override">>, _}], Requests),
    Owner ! stop.

post_on_conn(Conn, Path, Body) ->
    Headers = [
        {<<":method">>, <<"POST">>},
        {<<":path">>, Path},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>},
        {<<"content-length">>, integer_to_binary(byte_size(Body))}
    ],
    {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => false}),
    ok = quic_h3:send_data(Conn, StreamId, Body, true),
    collect_response(Conn, StreamId, undefined, [], [], undefined).

spawn_event_owner(Test) ->
    spawn(fun() -> event_owner_loop(Test, []) end).

event_owner_loop(Test, Acc) ->
    receive
        {quic_h3, _Conn, {closed, _} = Ev} ->
            Acc1 = [Ev | Acc],
            Test ! {owner_closed, self(), lists:reverse(Acc1)},
            event_owner_loop(Test, Acc1);
        {quic_h3, _Conn, Ev} ->
            event_owner_loop(Test, [Ev | Acc]);
        {get_events, From} ->
            From ! {owner_events, self(), lists:reverse(Acc)},
            event_owner_loop(Test, Acc);
        stop ->
            ok
    end.

await_owner_closed(Owner, Timeout) ->
    receive
        {owner_closed, Owner, Events} -> Events
    after Timeout ->
        Owner ! {get_events, self()},
        Got =
            receive
                {owner_events, Owner, Evs} -> Evs
            after 500 -> []
            end,
        ct:fail({owner_did_not_receive_closed, Got})
    end.

await_h3_closed(Conn, Timeout) ->
    receive
        {quic_h3, Conn, {closed, _}} -> ok;
        {quic_h3, Conn, _Other} -> await_h3_closed(Conn, Timeout)
    after Timeout ->
        ct:fail(h3_connection_did_not_close_on_owner_death)
    end.

%% RFC 9114 Section 4.1.1: a client cancelling a completed-send GET stream
%% sends QUIC STOP_SENDING (with no RESET_STREAM). The server worker must
%% receive {livery_disconnect, _, {stop_sending, Code}} and run on_disconnect.
client_stop_sending_cancels_response_stream(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"GET">>),
    try
        receive
            handler_ready -> ok
        after 5000 -> ct:fail(handler_did_not_start)
        end,
        ok = quic:stop_sending(quic_h3:get_quic_conn(Conn), StreamId, 16#10c),
        receive
            {disc_msg, {stop_sending, 16#10c}} -> ok
        after 5000 -> ct:fail(no_stop_sending_disconnect_msg)
        end,
        receive
            cancelled -> ok
        after 5000 -> ct:fail(no_stop_sending_callback)
        end
    after
        catch quic_h3:close(Conn)
    end.

%% RFC 9114 Section 4.1.1: STOP_SENDING cancels only the response direction.
%% An open incoming request body on the same stream must still be readable.
client_stop_sending_preserves_open_request_body(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"POST">>),
    try
        receive
            handler_ready -> ok
        after 5000 -> ct:fail(handler_did_not_start)
        end,
        ok = quic:stop_sending(quic_h3:get_quic_conn(Conn), StreamId, 16#10c),
        receive
            {disc_msg, {stop_sending, 16#10c}} -> ok
        after 5000 -> ct:fail(no_stop_sending_disconnect_msg)
        end,
        ok = quic_h3:send_data(Conn, StreamId, <<"after-stop-sending">>, true),
        receive
            {body_read, {ok, <<"after-stop-sending">>, _}} -> ok;
            {body_read, Other} -> ct:fail({unexpected_body_read, Other})
        after 5000 -> ct:fail(no_body_read_after_stop_sending)
        end
    after
        catch quic_h3:close(Conn)
    end.

%% A handler blocked in livery_body:read(Reader, infinity) behind
%% livery_timeout unblocks promptly when the H3 connection closes mid-body.
body_read_infinity_unblocks_on_connection_close(Config) ->
    Before = livery_req_sup:in_flight(),
    {ok, Conn, _StreamId} = open_request(Config, <<"POST">>),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    catch quic_h3:close(Conn),
    receive
        {body_result, {error, {client_reset, {connection_closed, _}}, _}} -> ok;
        {body_result, Other} -> ct:fail({unexpected_body_result, Other})
    after 3000 -> ct:fail(body_read_infinity_hung_on_h3_close)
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

%% The handler crashes after its first event. The response has started,
%% so it cannot become a 500: the stream is reset (RFC 9114 section
%% 4.1.1) and no second response is written on it.
sse_crash_resets_stream(Config) ->
    {ok, Conn, StreamId} = open_request(Config, <<"GET">>),
    try
        Events = stream_events(Conn, StreamId, []),
        ?assertMatch([{response, StreamId, 200, _} | _], Events),
        ?assertMatch({stream_reset, StreamId, _}, lists:last(Events)),
        ?assertEqual([200], [S || {response, _, S, _} <- Events]),
        Body = iolist_to_binary([D || {data, _, D, _} <- Events]),
        ?assertEqual(<<"event: tick\ndata: 1\n\n">>, Body)
    after
        catch quic_h3:close(Conn)
    end.

%% Every event of one stream, up to the one that ends it.
stream_events(Conn, StreamId, Acc) ->
    receive
        {quic_h3, Conn, {stream_reset, StreamId, _} = E} ->
            lists:reverse([E | Acc]);
        {quic_h3, Conn, {data, StreamId, _, true} = E} ->
            lists:reverse([E | Acc]);
        {quic_h3, Conn, {trailers, StreamId, _} = E} ->
            lists:reverse([E | Acc]);
        {quic_h3, Conn, {stream_end, StreamId} = E} ->
            lists:reverse([E | Acc]);
        {quic_h3, Conn, E} when element(2, E) =:= StreamId ->
            stream_events(Conn, StreamId, [E | Acc]);
        {quic_h3, Conn, _Other} ->
            stream_events(Conn, StreamId, Acc)
    after 10000 -> lists:reverse([timeout | Acc])
    end.

assert_no_cancel() ->
    receive
        cancelled -> ct:fail(on_disconnect_fired_on_local_reset)
    after 1000 -> ok
    end.

%%====================================================================
%% Handlers
%%====================================================================

opts_for(body_too_large_no_disconnect) ->
    #{max_body => 8};
opts_for(oversize_upload_delivers_413) ->
    #{max_body => 8};
opts_for(oversize_open_upload_delivers_413) ->
    #{max_body => 8};
opts_for(ipv4_ip_with_inet6_flag) ->
    #{ip => {127, 0, 0, 1}, inet6 => true};
opts_for(custom_connection_handler_preserves_peer) ->
    Test = self(),
    #{
        connection_handler => fun(QuicConn) ->
            Test ! {custom_conn_handler, QuicConn},
            #{}
        end
    };
opts_for(TC) when
    TC =:= custom_owner_receives_requests_and_events_in_order;
    TC =:= custom_owner_death_closes_connection
->
    Test = self(),
    #{
        connection_handler => fun(_QuicConn) ->
            Owner = spawn_event_owner(Test),
            Test ! {custom_owner, Owner},
            #{owner => Owner}
        end
    };
opts_for(custom_handler_override_preserves_default_request_shape) ->
    Test = self(),
    #{
        connection_handler => fun(_QuicConn) ->
            Owner = spawn_event_owner(Test),
            Test ! {custom_owner, Owner},
            #{
                owner => Owner,
                handler => fun(Conn, StreamId, _M, _P, _Hs) ->
                    ok = quic_h3:respond(
                        Conn,
                        StreamId,
                        200,
                        [{<<"content-type">>, <<"text/plain">>}],
                        <<"custom-handler">>
                    )
                end
            }
        end
    };
opts_for(_TC) ->
    #{}.

stack_for(body_read_infinity_unblocks_on_connection_close) ->
    [{livery_timeout, #{after_ms => 10000}}];
stack_for(_TC) ->
    [].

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
handler_for(bodyless_get_reads_eof) ->
    fun(R) ->
        {stream, Reader} = livery_req:body(R),
        case livery_body:read_all(Reader, 3000) of
            {ok, Bytes, _} when Bytes =:= <<>>; Bytes =:= [] -> livery_resp:text(200, <<"eof">>);
            Other -> livery_resp:text(500, iolist_to_binary(io_lib:format("~p", [Other])))
        end
    end;
handler_for(named_restart_creates_no_atom) ->
    fun(_) -> livery_resp:text(200, <<"ok">>) end;
handler_for(scheme_and_authority_on_request) ->
    fun(R) ->
        livery_resp:text(200, [livery_req:scheme(R), <<" ">>, livery_req:authority(R)])
    end;
handler_for(TC) when
    TC =:= peer_on_request; TC =:= custom_connection_handler_preserves_peer
->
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
handler_for(body_read_infinity_unblocks_on_connection_close) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        Test ! handler_ready,
        {stream, Reader} = livery_req:body(R),
        Test ! {body_result, livery_body:read(Reader, infinity)},
        livery_resp:empty(499)
    end;
handler_for(client_stop_sending_cancels_response_stream) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        livery_resp:stream(200, [], fun(Emit) ->
            _ = Emit(<<"start">>),
            Test ! handler_ready,
            Tag = livery_req:disconnect_tag(),
            receive
                {Tag, _, Reason} -> Test ! {disc_msg, Reason}
            after 10000 -> ok
            end
        end)
    end;
handler_for(client_stop_sending_preserves_open_request_body) ->
    Test = self(),
    fun(R) ->
        Test ! handler_ready,
        Tag = livery_req:disconnect_tag(),
        receive
            {Tag, _, Reason} -> Test ! {disc_msg, Reason}
        after 10000 -> Test ! disc_timeout
        end,
        {stream, Reader} = livery_req:body(R),
        Test ! {body_read, livery_body:read_all(Reader, 5000)},
        livery_resp:empty(204)
    end;
handler_for(custom_owner_receives_requests_and_events_in_order) ->
    fun(R) ->
        case livery_req:path(R) of
            <<"/p1">> ->
                {stream, Reader} = livery_req:body(R),
                {ok, Body, _} = livery_body:read_all(Reader, 5000),
                livery_resp:text(200, Body);
            <<"/early">> ->
                livery_resp:text(200, <<"early">>);
            Path ->
                livery_resp:text(200, Path)
        end
    end;
handler_for(TC) when
    TC =:= custom_owner_death_closes_connection;
    TC =:= custom_handler_override_preserves_default_request_shape
->
    fun(_) -> livery_resp:text(200, <<"ok">>) end;
handler_for(peer_updates_after_migration) ->
    fun(R) ->
        {_IP, PeerPort} = livery_req:peer(R),
        livery_resp:text(200, integer_to_binary(PeerPort))
    end;
handler_for(large_full_response) ->
    Body = binary:copy(<<"z">>, 131072),
    fun(_R) -> livery_resp:text(200, Body) end;
handler_for(full_response_send_piece_boundaries) ->
    fun(R) ->
        <<"/", SizeBin/binary>> = livery_req:path(R),
        livery_resp:text(200, boundary_payload(binary_to_integer(SizeBin)))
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
handler_for(TC) when TC =:= text_response; TC =:= ipv4_ip_with_inet6_flag ->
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
handler_for(response_with_trailers) ->
    fun(_R) ->
        Resp = livery_resp:text(200, <<"hello">>),
        livery_resp:with_trailers([{<<"x-checksum">>, <<"abc">>}], Resp)
    end;
handler_for(body_too_large_no_disconnect) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        {stream, Reader} = livery_req:body(R),
        Test ! {read, livery_body:read_all(Reader, 5000)},
        receive
            {livery_disconnect, _, _} -> Test ! cancelled
        after 2000 -> ok
        end,
        livery_resp:empty(413)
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
handler_for(large_body_backpressure) ->
    Producer = fun(Emit) ->
        [ok = Emit(big_chunk(I)) || I <- lists:seq(1, ?BIG_CHUNKS)],
        ok
    end,
    fun(_R) -> livery_resp:stream(200, [], Producer) end;
handler_for(cancel_on_connection_close) ->
    Test = self(),
    fun(R) ->
        ok = livery_req:on_disconnect(R, fun() -> Test ! cancelled end),
        livery_resp:stream(200, [], fun(Emit) ->
            Emit(<<"start">>),
            Test ! handler_ready,
            receive
                {livery_disconnect, _, _} -> ok
            after 15000 -> ok
            end
        end)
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
    Stream = {Dead, 1},
    ?assertEqual(
        {error, closed}, livery_h3:send_data(Stream, <<"body">>, #{end_stream => true})
    ),
    ?assertEqual(
        {error, closed}, livery_h3:send_headers(Stream, 200, [], #{end_stream => true})
    ),
    ?assertEqual(
        {error, closed}, livery_h3:send_full(Stream, 200, [], <<"body">>, #{end_stream => true})
    ),
    ?assertEqual({error, closed}, livery_h3:send_trailers(Stream, [{<<"x">>, <<"y">>}])).

%% A reset livery issues itself (here emit failing on a file response)
%% is not a client disconnect: on_disconnect callbacks must not run.
emit_reset_no_disconnect(Config) ->
    {ok, Conn, _StreamId} = open_request(Config, <<"GET">>),
    receive
        handler_ready -> ok
    after 5000 -> ct:fail(handler_did_not_start)
    end,
    receive
        cancelled -> ct:fail(on_disconnect_fired_on_local_reset)
    after 1000 -> ok
    end,
    catch quic_h3:close(Conn).

%% While the client's QUIC connection is paused the server gets no ACKs
%% and no credit, so quic's send queue fills and refuses sends. The
%% adapter waits for it to drain: once the client resumes, the body
%% arrives complete, and the server connection shows the refusals.
large_body_backpressure(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(<<"localhost">>, Port, #{verify => verify_none, sync => true}),
    try
        Headers = [
            {<<":method">>, <<"GET">>},
            {<<":path">>, <<"/">>},
            {<<":scheme">>, <<"https">>},
            {<<":authority">>, <<"localhost">>}
        ],
        {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => true}),
        RespHeaders =
            receive
                {quic_h3, Conn, {response, StreamId, 200, Hs}} -> Hs
            after 10000 -> ct:fail(no_response)
            end,
        QuicConn = quic_h3:get_quic_conn(Conn),
        ok = sys:suspend(QuicConn),
        try
            wait_refusals(?config(listener, Config), 100)
        after
            sys:resume(QuicConn)
        end,
        {200, _, Body, _} = collect_response(Conn, StreamId, 200, RespHeaders, [], undefined),
        ?assertEqual(?BIG_CHUNKS * ?BIG_CHUNK, byte_size(Body)),
        ?assertEqual(crypto:hash(sha256, big_body()), crypto:hash(sha256, Body))
    after
        catch quic_h3:close(Conn)
    end.

%% Poll the server connection until quic has refused at least one send.
wait_refusals(_Listener, 0) ->
    ct:fail(send_queue_never_filled);
wait_refusals(Listener, Tries) ->
    case server_refusals(Listener) of
        0 ->
            timer:sleep(50),
            wait_refusals(Listener, Tries - 1);
        _ ->
            ok
    end.

server_refusals(Listener) ->
    {ok, Conns} = quic:get_server_connections(Listener),
    lists:sum([
        maps:get(send_queue_full_refusals, Stats, 0)
     || C <- Conns, {ok, Stats} <- [quic:get_stats(C)]
    ]).

big_body() ->
    iolist_to_binary([big_chunk(I) || I <- lists:seq(1, ?BIG_CHUNKS)]).

big_chunk(I) ->
    binary:copy(<<I:8>>, ?BIG_CHUNK).

cancel_on_connection_close(Config) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(
        <<"localhost">>, Port, #{verify => verify_none, sync => true}
    ),
    Headers = [
        {<<":method">>, <<"GET">>},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
    ],
    {ok, _StreamId} = quic_h3:request(Conn, Headers, #{end_stream => true}),
    receive
        handler_ready -> ok
    after 10000 -> ct:fail(handler_did_not_start)
    end,
    %% Closing the QUIC connection terminates the server-side quic_h3
    %% connection process, which the translator monitors -> fire.
    catch quic_h3:close(Conn),
    receive
        cancelled -> ok
    after 10000 -> ct:fail(cancel_callback_not_run)
    end.

%%====================================================================
%% HTTP/3 client helpers
%%====================================================================

-define(REQUEST_TIMEOUT, 10000).

get(Config, Path) ->
    request(<<"GET">>, Config, Path, <<>>).

open_request(Config, Method) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(
        <<"localhost">>, Port, #{verify => verify_none, sync => true}
    ),
    Headers = [
        {<<":method">>, Method},
        {<<":path">>, <<"/">>},
        {<<":scheme">>, <<"https">>},
        {<<":authority">>, <<"localhost">>}
    ],
    {ok, StreamId} = quic_h3:request(Conn, Headers, #{end_stream => Method =:= <<"GET">>}),
    {ok, Conn, StreamId}.

post(Config, Path, Body) ->
    request(<<"POST">>, Config, Path, Body).

request(Method, Config, Path, Body) ->
    Port = ?config(port, Config),
    {ok, Conn} = quic_h3:connect(
        <<"localhost">>,
        Port,
        #{verify => verify_none, sync => true}
    ),
    try
        Headers = [
            {<<":method">>, Method},
            {<<":path">>, Path},
            {<<":scheme">>, <<"https">>},
            {<<":authority">>, <<"localhost">>}
        ],
        case byte_size(Body) of
            0 ->
                {ok, StreamId} = quic_h3:request(
                    Conn,
                    Headers,
                    #{end_stream => true}
                ),
                collect_response(Conn, StreamId, undefined, [], [], undefined);
            _ ->
                Hs = Headers ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))}],
                {ok, StreamId} = quic_h3:request(
                    Conn,
                    Hs,
                    #{end_stream => false}
                ),
                ok = quic_h3:send_data(Conn, StreamId, Body, true),
                collect_response(Conn, StreamId, undefined, [], [], undefined)
        end
    after
        catch quic_h3:close(Conn)
    end.
receive_response(Conn, StreamId) ->
    receive
        {quic_h3, Conn, {response, StreamId, S, Hs}} -> {S, Hs}
    after ?REQUEST_TIMEOUT -> {error, timeout}
    end.

collect_response(Conn, StreamId, Status, Headers, BodyAcc, Trailers) ->
    receive
        {quic_h3, Conn, {response, StreamId, S, Hs}} ->
            collect_response(Conn, StreamId, S, Hs, BodyAcc, Trailers);
        {quic_h3, Conn, {data, StreamId, Chunk, false}} ->
            collect_response(
                Conn,
                StreamId,
                Status,
                Headers,
                [Chunk | BodyAcc],
                Trailers
            );
        {quic_h3, Conn, {data, StreamId, Chunk, true}} ->
            {Status, Headers, iolist_to_binary(lists:reverse([Chunk | BodyAcc])), Trailers};
        {quic_h3, Conn, {trailers, StreamId, T}} ->
            {Status, Headers, iolist_to_binary(lists:reverse(BodyAcc)), T};
        {quic_h3, Conn, {stream_end, StreamId}} ->
            {Status, Headers, iolist_to_binary(lists:reverse(BodyAcc)), Trailers};
        {quic_h3, Conn, _Other} ->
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
