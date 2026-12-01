%% @doc Cross-adapter parity SUITE.
%%
%% Runs a shared handler matrix against every Livery adapter and
%% asserts externally observable behaviour (status, normalized
%% headers, body, trailers, streaming cadence) is identical.
%%
%% Phase 1 wired `livery_test_adapter'. Phase 2 adds `livery_h1'
%% driven over a real TCP socket via hackney. Phase 3 adds
%% `livery_h2' driven over h2c using the `h2' library's own client.
%% Phase 4 adds `livery_h3' driven over QUIC + TLS using vendored
%% self-signed certs and the `quic_h3' library's own client.
-module(livery_parity_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([
    all/0,
    groups/0,
    init_per_suite/1,
    end_per_suite/1,
    init_per_group/2,
    end_per_group/2,
    init_per_testcase/2,
    end_per_testcase/2
]).

-export([
    text_response/1,
    json_response/1,
    empty_response/1,
    echo_buffered_body/1,
    json_extractor_reads_body/1,
    timeout_reads_request_body/1,
    query_with_body/1,
    streaming_chunked_response/1,
    sse_response/1,
    sse_comment/1,
    ndjson_response/1,
    file_response/1,
    response_with_trailers/1,
    handler_crash_returns_500/1,
    middleware_short_circuit/1,
    middleware_after_response/1,
    full_pipeline_with_builtins/1,
    gzip_negotiation/1,
    gzip_with_trailers/1,
    gzip_weakens_strong_etag/1,
    multipart_echo/1,
    concurrency_shed/1,
    rate_limit_shed/1,
    conditional_get/1,
    static_file/1,
    health_live/1,
    metrics_export/1,
    oidc_backchannel_logout/1,
    mcp_scoped_tools/1,
    ipv6_loopback/1
]).

%%====================================================================
%% Suite plumbing
%%====================================================================

all() ->
    [ipv6_loopback, {group, test_adapter}, {group, h1}, {group, h2}, {group, h3}].

groups() ->
    Shared = [
        text_response,
        json_response,
        empty_response,
        echo_buffered_body,
        json_extractor_reads_body,
        timeout_reads_request_body,
        query_with_body,
        streaming_chunked_response,
        sse_response,
        sse_comment,
        ndjson_response,
        file_response,
        handler_crash_returns_500,
        middleware_short_circuit,
        middleware_after_response,
        full_pipeline_with_builtins,
        gzip_negotiation,
        gzip_with_trailers,
        gzip_weakens_strong_etag,
        multipart_echo,
        concurrency_shed,
        rate_limit_shed,
        conditional_get,
        static_file,
        health_live,
        metrics_export,
        oidc_backchannel_logout,
        mcp_scoped_tools
    ],
    [
        {test_adapter, [parallel], Shared ++ [response_with_trailers]},
        %% hackney does not surface trailers; trailers stay test-only
        %% in the h1 group.
        {h1, [], Shared},
        %% h2's own client exposes trailers, so the h2 group includes
        %% them.
        {h2, [], Shared ++ [response_with_trailers]},
        %% h3 also exposes trailers.
        {h3, [], Shared ++ [response_with_trailers]}
    ].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(livery),
    {ok, _} = application:ensure_all_started(h1),
    {ok, _} = application:ensure_all_started(h2),
    {ok, _} = application:ensure_all_started(quic),
    {ok, _} = application:ensure_all_started(hackney),
    {ok, CertDer, KeyDer} = livery_test_certs:load(),
    [{cert, CertDer}, {key, KeyDer} | Config].

end_per_suite(_Config) ->
    _ = application:stop(hackney),
    _ = application:stop(quic),
    _ = application:stop(h2),
    _ = application:stop(h1),
    _ = application:stop(livery),
    ok.

init_per_group(test_adapter, Config) ->
    [{driver, fun drive_test_adapter/3} | Config];
init_per_group(h1, Config) ->
    [{driver, fun drive_h1/3} | Config];
init_per_group(h2, Config) ->
    [{driver, fun drive_h2/3} | Config];
init_per_group(h3, Config) ->
    Cert = ?config(cert, Config),
    Key = ?config(key, Config),
    [
        {driver, fun(S, H, Spec) -> drive_h3(Cert, Key, S, H, Spec) end}
        | Config
    ];
init_per_group(_, Config) ->
    Config.

end_per_group(_, _Config) ->
    ok.

init_per_testcase(_TC, Config) ->
    Config.

end_per_testcase(_TC, _Config) ->
    ok.

%%====================================================================
%% Cases
%%====================================================================

text_response(Config) ->
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:text(200, <<"hello">>)
        end,
        #{}
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"hello">>, body(Resp)),
    ?assertEqual(
        <<"text/plain; charset=utf-8">>,
        header(<<"content-type">>, Resp)
    ).

json_response(Config) ->
    Body = <<"{\"ok\":true}">>,
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:json(200, Body)
        end,
        #{}
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(Body, body(Resp)),
    ?assertEqual(
        <<"application/json">>,
        header(<<"content-type">>, Resp)
    ).

empty_response(Config) ->
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:empty(204)
        end,
        #{}
    ),
    ?assertEqual(204, status(Resp)),
    ?assertEqual(<<>>, body(Resp)).

echo_buffered_body(Config) ->
    Handler = fun(R) ->
        case livery_req:body(R) of
            {buffered, IoData} ->
                livery_resp:text(200, IoData);
            {stream, Reader} ->
                {ok, Bytes, _} = livery_body:read_all(Reader, 5000),
                livery_resp:text(200, Bytes)
        end
    end,
    Resp = drive(
        Config,
        [],
        Handler,
        #{
            method => <<"POST">>,
            body => {buffered, <<"echo me">>}
        }
    ),
    ?assertEqual(<<"echo me">>, body(Resp)).

%% livery_ext:json/1 decodes the body whatever form the adapter hands it
%% in (a stream on H1, H2 and H3).
json_extractor_reads_body(Config) ->
    Handler = fun(R) ->
        {ok, #{<<"name">> := Name}} = livery_ext:json(R),
        livery_resp:text(200, Name)
    end,
    Resp = drive(
        Config,
        [],
        Handler,
        #{
            method => <<"POST">>,
            headers => [{<<"content-type">>, <<"application/json">>}],
            body => {buffered, <<"{\"name\":\"saw\"}">>}
        }
    ),
    ?assertEqual(<<"saw">>, body(Resp)).

%% A handler behind livery_timeout runs in another process; the
%% request body must still reach it.
timeout_reads_request_body(Config) ->
    Handler = fun(R) ->
        case livery_req:body(R) of
            {buffered, IoData} ->
                livery_resp:text(200, IoData);
            {stream, Reader} ->
                {ok, Bytes, _} = livery_body:read_all(Reader, 2000),
                livery_resp:text(200, Bytes)
        end
    end,
    Resp = drive(
        Config,
        [{livery_timeout, #{after_ms => 5000}}],
        Handler,
        #{method => <<"POST">>, body => {buffered, <<"behind a deadline">>}}
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"behind a deadline">>, body(Resp)).

%% QUERY (RFC 10008) is a safe method that carries a request body;
%% it must dispatch and deliver its body exactly like POST.
query_with_body(Config) ->
    Handler = fun(R) ->
        <<"QUERY">> = livery_req:method(R),
        case livery_req:body(R) of
            {buffered, IoData} ->
                livery_resp:json(200, IoData);
            {stream, Reader} ->
                {ok, Bytes, _} = livery_body:read_all(Reader, 5000),
                livery_resp:json(200, Bytes)
        end
    end,
    Resp = drive(
        Config,
        [],
        Handler,
        #{
            method => <<"QUERY">>,
            body => {buffered, <<"{\"q\":\"boots\"}">>}
        }
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"{\"q\":\"boots\"}">>, body(Resp)).

streaming_chunked_response(Config) ->
    Producer = fun(Emit) ->
        [Emit(integer_to_binary(N)) || N <- lists:seq(1, 5)],
        ok
    end,
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:stream(200, [], Producer)
        end,
        #{}
    ),
    ?assertEqual(<<"12345">>, body(Resp)).

sse_response(Config) ->
    Producer = fun(Emit) ->
        Emit(#{event => <<"tick">>, data => <<"1">>}),
        Emit(#{event => <<"tick">>, data => <<"2">>}),
        ok
    end,
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:sse(200, Producer)
        end,
        #{}
    ),
    ?assertEqual(
        <<"text/event-stream">>,
        header(<<"content-type">>, Resp)
    ),
    ?assertEqual(
        <<"event: tick\ndata: 1\n\nevent: tick\ndata: 2\n\n">>,
        body(Resp)
    ).

%% A comment line starts with a colon; clients ignore it, so it keeps an
%% idle connection open without sending an event (HTML, section 9.2.6).
sse_comment(Config) ->
    Producer = fun(Emit) ->
        ok = Emit({comment, <<"keep\nalive">>}),
        Emit(#{event => <<"tick">>, data => <<"1">>}),
        ok
    end,
    Resp = drive(Config, [], fun(_R) -> livery_resp:sse(200, Producer) end, #{}),
    ?assertEqual(
        <<": keep\n: alive\nevent: tick\ndata: 1\n\n">>,
        body(Resp)
    ).

ndjson_response(Config) ->
    Producer = fun(Emit) ->
        Emit(#{<<"n">> => 1}),
        Emit(#{<<"n">> => 2}),
        Emit(#{<<"n">> => 3}),
        ok
    end,
    Resp = drive(
        Config,
        [],
        fun(_R) ->
            livery_resp:ndjson(200, Producer)
        end,
        #{}
    ),
    ?assertEqual(
        <<"application/x-ndjson">>,
        header(<<"content-type">>, Resp)
    ),
    ?assertEqual(<<"{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n">>, body(Resp)).

file_response(Config) ->
    Body = <<"file body served from disk">>,
    Path = filename:join(
        temp_dir(),
        "livery_parity_file_" ++
            integer_to_list(erlang:unique_integer([positive])) ++ ".bin"
    ),
    ok = file:write_file(Path, Body),
    try
        Resp = drive(
            Config,
            [],
            fun(_R) ->
                livery_resp:file(200, Path)
            end,
            #{}
        ),
        ?assertEqual(200, status(Resp)),
        ?assertEqual(Body, body(Resp)),
        ?assertEqual(
            integer_to_binary(byte_size(Body)),
            header(<<"content-length">>, Resp)
        )
    after
        file:delete(Path)
    end.

response_with_trailers(Config) ->
    Handler = fun(_R) ->
        Resp0 = livery_resp:text(200, <<"hello">>),
        livery_resp:with_trailers([{<<"x-checksum">>, <<"abc">>}], Resp0)
    end,
    Cap = drive(Config, [], Handler, #{}),
    ?assertEqual([{<<"x-checksum">>, <<"abc">>}], trailers(Cap)).

handler_crash_returns_500(Config) ->
    Resp = drive(Config, [], fun(_R) -> error(boom) end, #{}),
    ?assertEqual(500, status(Resp)).

middleware_short_circuit(Config) ->
    Stack = [fun(_R, _N) -> livery_resp:text(401, <<"nope">>) end],
    Resp = drive(
        Config,
        Stack,
        fun(_R) -> error(must_not_be_called) end,
        #{}
    ),
    ?assertEqual(401, status(Resp)),
    ?assertEqual(<<"nope">>, body(Resp)).

middleware_after_response(Config) ->
    Stack = [
        livery_middleware:after_response(
            fun(R) -> livery_resp:with_header(<<"X-After">>, <<"1">>, R) end
        )
    ],
    Resp = drive(
        Config,
        Stack,
        fun(_R) -> livery_resp:text(200, <<"ok">>) end,
        #{}
    ),
    ?assertEqual(<<"1">>, header(<<"x-after">>, Resp)).

full_pipeline_with_builtins(Config) ->
    Stack = [
        {livery_request_id, undefined},
        {livery_body_limit, #{max => 1024}}
    ],
    Resp = drive(
        Config,
        Stack,
        fun(_R) -> livery_resp:text(200, <<"ok">>) end,
        #{body => {buffered, <<"small">>}}
    ),
    ?assertEqual(200, status(Resp)),
    Id = header(<<"x-request-id">>, Resp),
    ?assert(is_binary(Id)),
    ?assertEqual(32, byte_size(Id)).

gzip_negotiation(Config) ->
    Body = <<"{\"message\":\"compress me across every adapter\",\"items\":[1,2,3,4,5]}">>,
    Stack = [{livery_compress, #{min_size => 0}}],
    Resp = drive(
        Config,
        Stack,
        fun(_R) -> livery_resp:json(200, Body) end,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"gzip">>, header(<<"content-encoding">>, Resp)),
    %% Decode the wire bytes with an independent zlib call: identical on
    %% test_adapter, h1, h2, h3.
    ?assertEqual(Body, zlib:gunzip(body(Resp))).

%% RFC 9110 8.8.1: the gzip representation cannot share the strong ETag
%% of the identity one.
gzip_weakens_strong_etag(Config) ->
    Body = <<"{\"message\":\"compress me with my validator\",\"items\":[1,2,3]}">>,
    Resp = drive(
        Config,
        [{livery_compress, #{min_size => 0}}],
        fun(_R) -> livery_resp:with_etag(<<"v1">>, livery_resp:json(200, Body)) end,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(<<"gzip">>, header(<<"content-encoding">>, Resp)),
    ?assertEqual(<<"W/\"v1\"">>, header(<<"etag">>, Resp)).

gzip_with_trailers(Config) ->
    Body = <<"{\"k\":\"trailer body that is gzip compressed on the wire\"}">>,
    Stack = [{livery_compress, #{min_size => 0}}],
    Handler = fun(_R) ->
        Resp0 = livery_resp:json(200, Body),
        livery_resp:with_trailers([{<<"x-checksum">>, <<"abc">>}], Resp0)
    end,
    Resp = drive(
        Config,
        Stack,
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(<<"gzip">>, header(<<"content-encoding">>, Resp)),
    %% No Content-Length: H1 must stay chunked so send_trailers works;
    %% H2/H3 send trailers as a HEADERS frame. The body must still gunzip
    %% (a broken send_trailers would truncate/reset the stream).
    ?assertEqual(undefined, header(<<"content-length">>, Resp)),
    ?assertEqual(Body, zlib:gunzip(body(Resp))),
    %% Drivers that surface trailers (test_adapter/h2/h3) also check them;
    %% the h1 driver returns undefined trailers (hackney drops them).
    case trailers(Resp) of
        undefined -> ok;
        T -> ?assertEqual([{<<"x-checksum">>, <<"abc">>}], T)
    end.

multipart_echo(Config) ->
    Body = <<
        "--PARITYBOUNDARY\r\n"
        "Content-Disposition: form-data; name=\"a\"\r\n\r\n"
        "hello\r\n"
        "--PARITYBOUNDARY\r\n"
        "Content-Disposition: form-data; name=\"b\"; filename=\"f.txt\"\r\n"
        "Content-Type: text/plain\r\n\r\n"
        "xy\r\n"
        "--PARITYBOUNDARY--\r\n"
    >>,
    Handler = fun(R) ->
        {ok, Parts} = livery_multipart:read_all(R),
        Summary = lists:join(
            <<",">>,
            [
                [maps:get(name, P), <<":">>, integer_to_binary(byte_size(maps:get(body, P)))]
             || P <- Parts
            ]
        ),
        livery_resp:text(200, iolist_to_binary(Summary))
    end,
    Resp = drive(
        Config,
        [],
        Handler,
        #{
            method => <<"POST">>,
            body => {buffered, Body},
            headers => [
                {<<"content-type">>, <<"multipart/form-data; boundary=PARITYBOUNDARY">>}
            ]
        }
    ),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"a:5,b:2">>, body(Resp)).

concurrency_shed(Config) ->
    %% limiter(0) rejects every request: deterministic 503 on all adapters.
    Stack = [{livery_concurrency, livery_concurrency:limiter(0)}],
    Resp = drive(
        Config,
        Stack,
        fun(_R) -> livery_resp:text(200, <<"ok">>) end,
        #{}
    ),
    ?assertEqual(503, status(Resp)),
    ?assertEqual(<<"service unavailable">>, body(Resp)).

rate_limit_shed(Config) ->
    %% capacity 1, no refill, fixed key: 1st request 200, 2nd 429.
    Limiter = livery_ratelimit:limiter(1, 0, #{key => fun(_R) -> <<"parity">> end}),
    Stack = [{livery_ratelimit, Limiter}],
    H = fun(_R) -> livery_resp:text(200, <<"ok">>) end,
    ?assertEqual(200, status(drive(Config, Stack, H, #{}))),
    ?assertEqual(429, status(drive(Config, Stack, H, #{}))).

conditional_get(Config) ->
    Stack = [{livery_etag, #{}}],
    H = fun(_R) -> livery_resp:json(200, <<"{\"v\":1}">>) end,
    R1 = drive(Config, Stack, H, #{}),
    ?assertEqual(200, status(R1)),
    ETag = header(<<"etag">>, R1),
    ?assert(is_binary(ETag)),
    R2 = drive(Config, Stack, H, #{headers => [{<<"if-none-match">>, ETag}]}),
    ?assertEqual(304, status(R2)),
    ?assertEqual(<<>>, body(R2)).

static_file(Config) ->
    %% Parity requests target `/`, so serve the directory index.
    Dir = filename:join(
        temp_dir(),
        "livery_parity_static_" ++ integer_to_list(erlang:unique_integer([positive]))
    ),
    ok = filelib:ensure_path(Dir),
    Body = <<"<h1>static</h1>">>,
    ok = file:write_file(filename:join(Dir, "index.html"), Body),
    try
        H = livery_static:handler(Dir, #{prefix => <<"/">>}),
        R1 = drive(Config, [], H, #{}),
        ?assertEqual(200, status(R1)),
        ?assertEqual(Body, body(R1)),
        ?assertEqual(<<"text/html; charset=utf-8">>, header(<<"content-type">>, R1)),
        ETag = header(<<"etag">>, R1),
        ?assert(is_binary(ETag)),
        R2 = drive(Config, [], H, #{headers => [{<<"if-none-match">>, ETag}]}),
        ?assertEqual(304, status(R2))
    after
        _ = file:del_dir_r(Dir)
    end.

health_live(Config) ->
    Resp = drive(Config, [], livery_health:live(), #{}),
    ?assertEqual(200, status(Resp)),
    ?assertEqual(<<"{\"status\":\"ok\"}">>, body(Resp)).

metrics_export(Config) ->
    %% init_per_suite starts livery, so the instrument registry is up.
    Resp = drive(Config, [], livery_metrics:handler(), #{}),
    ?assertEqual(200, status(Resp)),
    ?assertMatch(
        <<"text/plain; version=0.0.4", _/binary>>,
        header(<<"content-type">>, Resp)
    ).

%%====================================================================
%% Uniform driver API: returns a `response()' tuple
%%====================================================================

-record(response, {
    status :: 100..599,
    headers = [] :: [{binary(), binary()}],
    body = <<>> :: binary(),
    trailers :: undefined | [{binary(), binary()}]
}).

drive(Config, Stack, Handler, Spec) ->
    Driver = ?config(driver, Config),
    Driver(Stack, Handler, Spec).

%% Bind each adapter on the IPv6 loopback and round-trip a request,
%% proving the `ip'/`inet6' listen option reaches all three wire libs.
%% Skips on a host without an IPv6 loopback (e.g. CI with IPv6 disabled).
-define(V6_LOOPBACK, {0, 0, 0, 0, 0, 0, 0, 1}).

ipv6_loopback(Config) ->
    case ipv6_loopback_available() of
        false ->
            {skip, no_ipv6_loopback};
        true ->
            ok = ipv6_h1(),
            ok = ipv6_h2(),
            ok = ipv6_h3(?config(cert, Config), ?config(key, Config))
    end.

ipv6_loopback_available() ->
    case gen_tcp:listen(0, [inet6, {ip, ?V6_LOOPBACK}]) of
        {ok, S} ->
            ok = gen_tcp:close(S),
            true;
        {error, _} ->
            false
    end.

ipv6_h1() ->
    Handler = fun(_R) -> livery_resp:text(200, <<"v6">>) end,
    {ok, L} = livery_h1:start(#{
        port => 0, ip => ?V6_LOOPBACK, stack => [], handler => Handler
    }),
    try
        Port = h1:server_port(L),
        Url = iolist_to_binary([
            <<"http://[::1]:">>, integer_to_binary(Port), <<"/">>
        ]),
        {ok, 200, _, Body} = hackney:request(
            get, Url, [], <<>>, [with_body, {recv_timeout, 5000}, {connect_options, [inet6]}]
        ),
        ?assertEqual(<<"v6">>, Body),
        ok
    after
        livery_h1:stop(L)
    end.

ipv6_h2() ->
    Handler = fun(_R) -> livery_resp:text(200, <<"v6">>) end,
    {ok, L} = livery_h2:start(#{
        port => 0, transport => tcp, ip => ?V6_LOOPBACK, stack => [], handler => Handler
    }),
    try
        Port = h2:server_port(L),
        {ok, Conn} = h2:connect(?V6_LOOPBACK, Port, #{transport => tcp}),
        try
            {ok, StreamId} = h2:request(Conn, <<"GET">>, <<"/">>, [{<<"host">>, <<"::1">>}]),
            Resp = collect_h2(Conn, StreamId, undefined, [], [], undefined),
            ?assertEqual(200, Resp#response.status),
            ?assertEqual(<<"v6">>, Resp#response.body),
            ok
        after
            h2:close(Conn)
        end
    after
        livery_h2:stop(L)
    end.

ipv6_h3(Cert, Key) ->
    Handler = fun(_R) -> livery_resp:text(200, <<"v6">>) end,
    {ok, L} = livery_h3:start(#{
        port => 0, ip => ?V6_LOOPBACK, cert => Cert, key => Key, stack => [], handler => Handler
    }),
    try
        {ok, Port} = quic:get_server_port(L),
        {ok, Conn} = quic_h3:connect(
            <<"::1">>, Port, #{verify => verify_none, sync => true}
        ),
        try
            {ok, StreamId} = quic_h3:request(
                Conn,
                [
                    {<<":method">>, <<"GET">>},
                    {<<":path">>, <<"/">>},
                    {<<":scheme">>, <<"https">>},
                    {<<":authority">>, <<"[::1]">>}
                ],
                #{end_stream => true}
            ),
            Resp = collect_h3(Conn, StreamId, undefined, [], [], undefined),
            ?assertEqual(200, Resp#response.status),
            ?assertEqual(<<"v6">>, Resp#response.body),
            ok
        after
            catch quic_h3:close(Conn)
        end
    after
        livery_h3:stop(L)
    end.

%%====================================================================
%% Sign in with OpenID Connect, then the provider logs the user out
%% (OpenID Connect Back-Channel Logout 1.0): the session ends.
%%====================================================================

-define(OP, <<"https://id.example">>).
-define(OP_CLIENT, <<"my-app">>).

oidc_backchannel_logout(Config) ->
    {Key, Jwk} = livery_auth_jwt:keypair(<<"RS256">>, <<"op-key">>),
    Sid = base64:encode(crypto:strong_rand_bytes(9)),
    Session = #{
        secret => <<"a long session secret">>,
        max_age => 600,
        secure => false,
        store => livery_auth_session_ets
    },
    Provider = #{
        <<"issuer">> => ?OP,
        <<"authorization_endpoint">> => <<?OP/binary, "/authorize">>,
        <<"token_endpoint">> => <<?OP/binary, "/token">>,
        <<"id_token_signing_alg_values_supported">> => [<<"RS256">>]
    },
    Login = fun(IdToken) ->
        #{
            provider => Provider,
            client_id => ?OP_CLIENT,
            client_secret => <<"cs">>,
            redirect_uri => <<"https://app.example/auth/callback">>,
            session => Session,
            keys => [Jwk],
            backchannel_logout_path => <<"/auth/backchannel-logout">>,
            adapter => livery_client_fun_adapter,
            adapter_opts => #{
                handler => fun(_Req) ->
                    {200, [],
                        json:encode(#{
                            <<"access_token">> => <<"at">>,
                            <<"token_type">> => <<"Bearer">>,
                            <<"id_token">> => IdToken
                        })}
                end
            }
        }
    end,
    Now = os:system_time(second),
    Mint = fun(Claims) ->
        livery_auth_jwt:mint_raw(
            Key, #{<<"alg">> => <<"RS256">>, <<"kid">> => <<"op-key">>}, Claims
        )
    end,

    %% 1. Start the sign-in.
    Started = drive(Config, [], livery_auth_login:login(Login(<<>>)), #{}),
    ?assertEqual(302, status(Started)),
    #{query := Q} = uri_string:parse(header(<<"location">>, Started)),
    #{<<"state">> := State, <<"nonce">> := Nonce} = maps:from_list(uri_string:dissect_query(Q)),
    [StateCookie] = [cookie_pair(C) || C <- set_cookies(Started)],

    %% 2. The provider sends the browser back; the session is recorded.
    IdToken = Mint(#{
        <<"iss">> => ?OP,
        <<"sub">> => <<"alice">>,
        <<"aud">> => ?OP_CLIENT,
        <<"exp">> => Now + 300,
        <<"iat">> => Now,
        <<"nonce">> => Nonce,
        <<"sid">> => Sid
    }),
    Query = uri_string:compose_query([
        {<<"state">>, State}, {<<"code">>, <<"c">>}, {<<"iss">>, ?OP}
    ]),
    Back = drive(Config, [], livery_auth_login:callback(Login(IdToken)), #{
        path => iolist_to_binary([<<"/auth/callback?">>, Query]),
        headers => [{<<"cookie">>, StateCookie}]
    }),
    ?assertEqual(302, status(Back)),
    [SessionCookie] = [
        cookie_pair(C)
     || <<"session=", _/binary>> = C <- set_cookies(Back),
        binary:match(C, <<"session=;">>) =:= nomatch
    ],

    %% 3. The session works.
    Me = fun() ->
        drive(
            Config,
            [{livery_auth_session, Session}],
            fun(R) -> livery_resp:text(200, maps:get(<<"sub">>, livery_ext:session(R))) end,
            #{headers => [{<<"cookie">>, SessionCookie}]}
        )
    end,
    Before = Me(),
    ?assertEqual({200, <<"alice">>}, {status(Before), body(Before)}),

    %% 4. The provider logs the user out over the back channel.
    [{_, _, Backchannel, #{middleware := Stack}}] = [
        R
     || {<<"POST">>, <<"/auth/backchannel-logout">>, _, _} = R <-
            livery_auth_login:routes(Login(<<>>))
    ],
    LogoutToken = Mint(#{
        <<"iss">> => ?OP,
        <<"aud">> => ?OP_CLIENT,
        <<"iat">> => Now,
        <<"exp">> => Now + 120,
        <<"jti">> => base64:encode(crypto:strong_rand_bytes(12)),
        <<"events">> => #{<<"http://schemas.openid.net/event/backchannel-logout">> => #{}},
        <<"sid">> => Sid
    }),
    Logout = drive(Config, Stack, Backchannel, #{
        method => <<"POST">>,
        path => <<"/auth/backchannel-logout">>,
        headers => [{<<"content-type">>, <<"application/x-www-form-urlencoded">>}],
        body => {buffered, uri_string:compose_query([{<<"logout_token">>, LogoutToken}])}
    }),
    ?assertEqual(200, status(Logout)),
    ?assertEqual(<<"no-store">>, header(<<"cache-control">>, Logout)),

    %% 5. The session is over.
    After = Me(),
    ?assertEqual(401, status(After)),
    ?assertEqual([<<"session=; Path=/; Max-Age=0">>], set_cookies(After)).

mcp_scoped_tools(Config) ->
    Name = <<"parity_echo">>,
    ScopedName = {parity, Name},
    ok = barrel_mcp_registry:wait_for_ready(),
    ok = barrel_mcp:reg_tool(ScopedName, livery_mcp_SUITE, echo_tool, #{owner => self()}),
    try
        Handler = livery_mcp:handler(#{scope => parity, session_enabled => false}),
        Resp = drive(Config, [], Handler, #{
            method => <<"POST">>,
            path => <<"/mcp">>,
            headers => [
                {<<"content-type">>, <<"application/json">>},
                {<<"accept">>, <<"application/json, text/event-stream">>}
            ],
            body =>
                {buffered,
                    iolist_to_binary(
                        json:encode(#{
                            <<"jsonrpc">> => <<"2.0">>,
                            <<"id">> => 1,
                            <<"method">> => <<"tools/list">>
                        })
                    )}
        }),
        ?assertEqual(200, status(Resp)),
        #{<<"result">> := #{<<"tools">> := Tools}} = json:decode(body(Resp)),
        ?assert(lists:any(fun(#{<<"name">> := N}) -> N =:= Name end, Tools))
    after
        barrel_mcp:unreg_tool(ScopedName, self())
    end.

set_cookies(#response{headers = Hs}) ->
    [V || {<<"set-cookie">>, V} <- Hs].

cookie_pair(SetCookie) ->
    hd(binary:split(SetCookie, <<";">>)).

status(#response{status = S}) -> S.
body(#response{body = B}) -> B.
trailers(#response{trailers = T}) -> T.

header(Name, #response{headers = Hs}) ->
    case lists:keyfind(Name, 1, Hs) of
        {_, V} -> V;
        false -> undefined
    end.

%%====================================================================
%% Driver: test_adapter
%%====================================================================

drive_test_adapter(Stack, Handler, Spec0) ->
    Spec =
        case maps:take(path, Spec0) of
            error ->
                Spec0;
            {Path, Rest} ->
                case binary:split(Path, <<"?">>) of
                    [P, Q] -> Rest#{path => P, raw_query => Q};
                    [P] -> Rest#{path => P}
                end
        end,
    Cap = livery_test_adapter:run(Stack, Handler, Spec),
    %% Crashes don't surface through run/3; for the crash test case
    %% we drive via the per-request worker so the 500 mapping kicks
    %% in. The dispatcher knows it's a crash by looking at the
    %% handler — but we keep this synchronous to match h1.
    #response{
        status = livery_test_adapter:status(Cap),
        headers = livery_test_adapter:headers(Cap),
        body = livery_test_adapter:body(Cap),
        trailers = livery_test_adapter:trailers(Cap)
    }.

%%====================================================================
%% Driver: h1
%%====================================================================

drive_h1(Stack, Handler, Spec) ->
    %% Wrap the handler with a wrap-middleware so crashes map to 500
    %% under livery_test_adapter:run/3 semantics; h1's livery_req_proc
    %% does the same mapping natively.
    Method = maps:get(method, Spec, <<"GET">>),
    Body = body_bytes(maps:get(body, Spec, empty)),
    {ok, Listener} = livery_h1:start(#{
        port => 0,
        stack => Stack,
        handler => Handler
    }),
    try
        Port = h1:server_port(Listener),
        Url = iolist_to_binary([
            <<"http://127.0.0.1:">>,
            integer_to_binary(Port),
            maps:get(path, Spec, <<"/">>)
        ]),
        Base =
            case byte_size(Body) of
                0 -> [];
                _ -> [{<<"content-length">>, integer_to_binary(byte_size(Body))}]
            end,
        Headers = Base ++ maps:get(headers, Spec, []),
        {ok, Status, RespHeaders, RespBody} =
            hackney:request(
                Method,
                Url,
                Headers,
                Body,
                [with_body, {recv_timeout, 5000}]
            ),
        #response{
            status = Status,
            headers = normalize_headers(RespHeaders),
            body = RespBody,
            trailers = undefined
        }
    after
        livery_h1:stop(Listener)
    end.

%%====================================================================
%% Driver: h2
%%====================================================================

drive_h2(Stack, Handler, Spec) ->
    Method = maps:get(method, Spec, <<"GET">>),
    Body = body_bytes(maps:get(body, Spec, empty)),
    {ok, Listener} = livery_h2:start(#{
        port => 0,
        transport => tcp,
        stack => Stack,
        handler => Handler
    }),
    try
        Port = h2:server_port(Listener),
        {ok, Conn} = h2:connect("127.0.0.1", Port, #{transport => tcp}),
        try
            Headers =
                [{<<"host">>, <<"127.0.0.1">>}] ++ maps:get(headers, Spec, []),
            HasBody = byte_size(Body) > 0,
            {ok, StreamId} =
                case HasBody of
                    false ->
                        h2:request(Conn, Method, maps:get(path, Spec, <<"/">>), Headers);
                    true ->
                        h2:request(
                            Conn,
                            Method,
                            maps:get(path, Spec, <<"/">>),
                            Headers ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))}],
                            Body
                        )
                end,
            collect_h2(Conn, StreamId, undefined, [], [], undefined)
        after
            h2:close(Conn)
        end
    after
        livery_h2:stop(Listener)
    end.

collect_h2(Conn, StreamId, Status, Headers, BodyAcc, Trailers) ->
    receive
        {h2, Conn, {response, StreamId, S, Hs}} ->
            collect_h2(Conn, StreamId, S, Hs, BodyAcc, Trailers);
        {h2, Conn, {data, StreamId, Chunk, false}} ->
            collect_h2(
                Conn,
                StreamId,
                Status,
                Headers,
                [Chunk | BodyAcc],
                Trailers
            );
        {h2, Conn, {data, StreamId, Chunk, true}} ->
            #response{
                status = Status,
                headers = normalize_headers(Headers),
                body = iolist_to_binary(lists:reverse([Chunk | BodyAcc])),
                trailers = Trailers
            };
        {h2, Conn, {trailers, StreamId, T}} ->
            #response{
                status = Status,
                headers = normalize_headers(Headers),
                body = iolist_to_binary(lists:reverse(BodyAcc)),
                trailers = normalize_headers(T)
            };
        {h2, Conn, _Other} ->
            collect_h2(Conn, StreamId, Status, Headers, BodyAcc, Trailers)
    after 5000 ->
        error({h2_response_timeout, StreamId})
    end.

%%====================================================================
%% Driver: h3
%%====================================================================

drive_h3(Cert, Key, Stack, Handler, Spec) ->
    Method = maps:get(method, Spec, <<"GET">>),
    Body = body_bytes(maps:get(body, Spec, empty)),
    {ok, Listener} = livery_h3:start(#{
        port => 0,
        cert => Cert,
        key => Key,
        stack => Stack,
        handler => Handler
    }),
    try
        {ok, Port} = quic:get_server_port(Listener),
        {ok, Conn} = quic_h3:connect(
            <<"localhost">>,
            Port,
            #{verify => verify_none, sync => true}
        ),
        try
            Headers =
                [
                    {<<":method">>, Method},
                    {<<":path">>, maps:get(path, Spec, <<"/">>)},
                    {<<":scheme">>, <<"https">>},
                    {<<":authority">>, <<"localhost">>}
                ] ++ maps:get(headers, Spec, []),
            HasBody = byte_size(Body) > 0,
            StreamId =
                case HasBody of
                    false ->
                        {ok, SId} = quic_h3:request(
                            Conn,
                            Headers,
                            #{end_stream => true}
                        ),
                        SId;
                    true ->
                        Hs =
                            Headers ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))}],
                        {ok, SId} = quic_h3:request(
                            Conn,
                            Hs,
                            #{end_stream => false}
                        ),
                        ok = quic_h3:send_data(Conn, SId, Body, true),
                        SId
                end,
            collect_h3(Conn, StreamId, undefined, [], [], undefined)
        after
            catch quic_h3:close(Conn)
        end
    after
        livery_h3:stop(Listener)
    end.

collect_h3(Conn, StreamId, Status, Headers, BodyAcc, Trailers) ->
    receive
        {quic_h3, Conn, {response, StreamId, S, Hs}} ->
            collect_h3(Conn, StreamId, S, Hs, BodyAcc, Trailers);
        {quic_h3, Conn, {data, StreamId, Chunk, false}} ->
            collect_h3(
                Conn,
                StreamId,
                Status,
                Headers,
                [Chunk | BodyAcc],
                Trailers
            );
        {quic_h3, Conn, {data, StreamId, Chunk, true}} ->
            #response{
                status = Status,
                headers = normalize_headers(Headers),
                body = iolist_to_binary(lists:reverse([Chunk | BodyAcc])),
                trailers = Trailers
            };
        {quic_h3, Conn, {trailers, StreamId, T}} ->
            #response{
                status = Status,
                headers = normalize_headers(Headers),
                body = iolist_to_binary(lists:reverse(BodyAcc)),
                trailers = normalize_headers(T)
            };
        {quic_h3, Conn, {stream_end, StreamId}} ->
            #response{
                status = Status,
                headers = normalize_headers(Headers),
                body = iolist_to_binary(lists:reverse(BodyAcc)),
                trailers = Trailers
            };
        {quic_h3, Conn, _Other} ->
            collect_h3(Conn, StreamId, Status, Headers, BodyAcc, Trailers)
    after 10000 ->
        error({h3_response_timeout, StreamId})
    end.

%%====================================================================
%% Helpers
%%====================================================================

body_bytes({buffered, IoData}) -> iolist_to_binary(IoData);
body_bytes(empty) -> <<>>;
body_bytes(_) -> <<>>.

temp_dir() ->
    case os:getenv("TMPDIR") of
        false -> "/tmp";
        Dir -> Dir
    end.

normalize_headers(Hs) ->
    [{normalize_header_name(N), to_binary(V)} || {N, V} <- Hs].

normalize_header_name(N) when is_binary(N) -> string:lowercase(N);
normalize_header_name(N) when is_list(N) -> string:lowercase(list_to_binary(N)).

to_binary(B) when is_binary(B) -> B;
to_binary(L) when is_list(L) -> list_to_binary(L).
