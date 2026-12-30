-module(livery_tests).
-compile([export_all, nowarn_export_all]).

-include_lib("eunit/include/eunit.hrl").

%% The deprecated upgrade/2 is still tested until it is removed.
-compile({nowarn_deprecated_function, [{livery_resp, upgrade, 2}]}).
-include("livery.hrl").

%%====================================================================
%% dispatch/3
%%====================================================================

dispatch_runs_handler_when_stack_empty_test() ->
    Req = livery_req:new(#{}),
    Resp = livery:dispatch([], fun(_R) -> livery_resp:text(200, <<"ok">>) end, Req),
    ?assertEqual(200, livery_resp:status(Resp)).

dispatch_threads_request_through_middleware_test() ->
    Stack = [
        livery_middleware:before(
            fun(R) -> livery_req:set_meta(seen, yes, R) end
        )
    ],
    Handler = fun(R) ->
        case livery_req:meta(seen, R) of
            yes -> livery_resp:text(200, <<"tagged">>);
            _ -> livery_resp:text(500, <<>>)
        end
    end,
    Resp = livery:dispatch(Stack, Handler, livery_req:new(#{})),
    ?assertEqual(<<"tagged">>, body(Resp)).

dispatch_short_circuit_skips_handler_test() ->
    Resp = livery:dispatch(
        [fun(_R, _N) -> livery_resp:text(401, <<>>) end],
        fun(_R) -> error(must_not_be_called) end,
        livery_req:new(#{})
    ),
    ?assertEqual(401, livery_resp:status(Resp)).

%%====================================================================
%% emit/3 body variants
%%====================================================================

emit_empty_body_closes_stream_test() ->
    {Cap, _} = emit_through(livery_resp:empty(204)),
    ?assertEqual(204, livery_test_adapter:status(Cap)),
    ?assertEqual(<<>>, livery_test_adapter:body(Cap)),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_full_body_test() ->
    {Cap, _} = emit_through(livery_resp:text(200, <<"hello">>)),
    ?assertEqual(<<"hello">>, livery_test_adapter:body(Cap)),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_full_iolist_body_test() ->
    Resp = livery_resp:new(200, [], {full, [<<"a">>, [<<"b">>, <<"c">>], <<"d">>]}),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(<<"abcd">>, livery_test_adapter:body(Cap)).

emit_full_zero_byte_no_trailers_uses_single_headers_call_test() ->
    Resp = livery_resp:new(200, [], {full, <<>>}),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(<<>>, livery_test_adapter:body(Cap)),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_full_zero_byte_with_trailers_test() ->
    Resp0 = livery_resp:new(200, [], {full, <<>>}),
    Resp = livery_resp:with_trailers([{<<"x-end">>, <<"yes">>}], Resp0),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(
        [{<<"x-end">>, <<"yes">>}],
        livery_test_adapter:trailers(Cap)
    ),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_chunked_test() ->
    Producer = fun(Emit) ->
        Emit(<<"a">>),
        Emit(<<"b">>),
        Emit(<<"c">>),
        ok
    end,
    {Cap, _} = emit_through(livery_resp:stream(200, [], Producer)),
    ?assertEqual(<<"abc">>, livery_test_adapter:body(Cap)),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_chunked_with_trailers_test() ->
    Producer = fun(Emit) ->
        Emit(<<"data">>),
        ok
    end,
    Resp0 = livery_resp:stream(200, [], Producer),
    Resp = livery_resp:with_trailers([{<<"x-fin">>, <<"1">>}], Resp0),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(
        [{<<"x-fin">>, <<"1">>}],
        livery_test_adapter:trailers(Cap)
    ).

emit_sse_default_data_only_test() ->
    Producer = fun(Emit) ->
        Emit(<<"plain">>),
        ok
    end,
    {Cap, _} = emit_through(livery_resp:sse(200, Producer)),
    ?assertEqual(<<"data: plain\n\n">>, livery_test_adapter:body(Cap)).

emit_sse_with_event_id_retry_test() ->
    Producer = fun(Emit) ->
        Emit(#{
            event => <<"tick">>,
            id => <<"42">>,
            retry => 1500,
            data => <<"v">>
        })
    end,
    {Cap, _} = emit_through(livery_resp:sse(200, Producer)),
    Expected = <<"event: tick\nid: 42\nretry: 1500\ndata: v\n\n">>,
    ?assertEqual(Expected, livery_test_adapter:body(Cap)).

emit_sse_iolist_data_test() ->
    Producer = fun(Emit) -> Emit(#{data => [<<"a">>, <<"b">>]}) end,
    {Cap, _} = emit_through(livery_resp:sse(200, Producer)),
    ?assertEqual(<<"data: ab\n\n">>, livery_test_adapter:body(Cap)).

emit_deferred_full_status_overrides_wrapper_test() ->
    Json = <<"{\"error\":\"busy\"}">>,
    Resp = livery_resp:stream_deferred(fun() ->
        {full, 429, [{<<"content-type">>, <<"application/json">>}], Json}
    end),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(429, livery_test_adapter:status(Cap)),
    ?assertEqual(Json, livery_test_adapter:body(Cap)),
    ?assertEqual(
        <<"application/json">>,
        livery_test_adapter:header(<<"content-type">>, Cap)
    ),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_deferred_stream_test() ->
    Resp = livery_resp:stream_deferred(fun() ->
        {stream, 200, [], fun(Emit) ->
            Emit(<<"a">>),
            Emit(<<"b">>),
            Emit(<<"c">>),
            ok
        end}
    end),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(200, livery_test_adapter:status(Cap)),
    ?assertEqual(<<"abc">>, livery_test_adapter:body(Cap)),
    ?assert(livery_test_adapter:end_stream(Cap)).

emit_deferred_sse_test() ->
    Resp = livery_resp:stream_deferred(fun() ->
        {sse, 200, [], fun(Emit) -> Emit(<<"plain">>) end}
    end),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(<<"data: plain\n\n">>, livery_test_adapter:body(Cap)),
    ?assertEqual(
        <<"text/event-stream">>,
        livery_test_adapter:header(<<"content-type">>, Cap)
    ).

emit_deferred_merges_wrapper_headers_test() ->
    %% A header added by wrapping middleware survives; the decision's
    %% own content-type wins over the wrapper's on a name conflict.
    Resp0 = livery_resp:stream_deferred(fun() ->
        {full, 429, [{<<"content-type">>, <<"application/json">>}], <<"{}">>}
    end),
    Resp1 = livery_resp:with_header(<<"x-request-id">>, <<"abc">>, Resp0),
    Resp = livery_resp:with_header(<<"content-type">>, <<"text/plain">>, Resp1),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(429, livery_test_adapter:status(Cap)),
    ?assertEqual(
        <<"abc">>,
        livery_test_adapter:header(<<"x-request-id">>, Cap)
    ),
    ?assertEqual(
        <<"application/json">>,
        livery_test_adapter:header(<<"content-type">>, Cap)
    ).

emit_missing_file_returns_404_test() ->
    Resp = livery_resp:file(200, "/tmp/livery-no-such-file-zzz"),
    {Cap, R} = emit_through(Resp),
    ?assertEqual(ok, R),
    ?assertEqual(404, livery_test_adapter:status(Cap)),
    ?assertEqual(undefined, livery_test_adapter:reset_reason(Cap)).

emit_upgrade_resets_stream_test() ->
    Resp = livery_resp:upgrade(ws, undefined),
    {Cap, R} = emit_through(Resp),
    ?assertEqual({error, not_implemented}, R),
    ?assertEqual(
        upgrade_not_handled_at_emit,
        livery_test_adapter:reset_reason(Cap)
    ).

emit_with_fun_trailers_test() ->
    Trailer = fun() -> [{<<"x-late">>, <<"1">>}] end,
    Resp0 = livery_resp:text(200, <<"body">>),
    Resp = livery_resp:with_trailers(Trailer, Resp0),
    {Cap, _} = emit_through(Resp),
    ?assertEqual(
        [{<<"x-late">>, <<"1">>}],
        livery_test_adapter:trailers(Cap)
    ).

%%====================================================================
%% Service lifecycle stubs (current placeholders)
%%====================================================================

start_listener_rejects_unknown_adapter_test() ->
    ?assertEqual(
        {error, unknown_adapter},
        livery:start_listener(foo, #{})
    ).

stop_listener_rejects_unknown_handle_test() ->
    ?assertEqual(
        {error, unknown_listener},
        livery:stop_listener({foo, bar})
    ).

%%====================================================================
%% router_handler/1,2
%%====================================================================

router_handler_routes_and_binds_test() ->
    Router = livery_router:compile([
        {<<"GET">>, <<"/">>, {?MODULE, rh_index}},
        {<<"GET">>, <<"/hi/:name">>, {?MODULE, rh_greet}}
    ]),
    H = livery:router_handler(Router),
    Cap1 = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/">>}
    ),
    ?assertEqual(<<"index">>, livery_test_adapter:body(Cap1)),
    Cap2 = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/hi/ada">>}
    ),
    ?assertEqual(<<"hello, ada">>, livery_test_adapter:body(Cap2)).

router_handler_fun_route_test() ->
    Router = livery_router:compile([
        {<<"GET">>, <<"/ping">>, fun(_R) -> livery_resp:text(200, <<"pong">>) end}
    ]),
    H = livery:router_handler(Router),
    Cap = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/ping">>}
    ),
    ?assertEqual(<<"pong">>, livery_test_adapter:body(Cap)).

router_handler_not_found_test() ->
    Router = livery_router:compile([{<<"GET">>, <<"/">>, {?MODULE, rh_index}}]),
    H = livery:router_handler(Router),
    Cap = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/missing">>}
    ),
    ?assertEqual(404, livery_test_adapter:status(Cap)).

router_handler_method_not_allowed_sets_allow_test() ->
    Router = livery_router:compile([
        {<<"GET">>, <<"/x">>, {?MODULE, rh_index}},
        {<<"POST">>, <<"/x">>, {?MODULE, rh_index}},
        {<<"QUERY">>, <<"/x">>, {?MODULE, rh_index}}
    ]),
    H = livery:router_handler(Router),
    Cap = livery_test_adapter:run(
        [],
        H,
        #{method => <<"DELETE">>, path => <<"/x">>}
    ),
    ?assertEqual(405, livery_test_adapter:status(Cap)),
    Allow = livery_test_adapter:header(<<"allow">>, Cap),
    ?assertNotEqual(nomatch, binary:match(Allow, <<"GET">>)),
    ?assertNotEqual(nomatch, binary:match(Allow, <<"POST">>)),
    ?assertNotEqual(nomatch, binary:match(Allow, <<"QUERY">>)).

router_handler_custom_fallbacks_test() ->
    Router = livery_router:compile([{<<"GET">>, <<"/">>, {?MODULE, rh_index}}]),
    H = livery:router_handler(Router, #{
        not_found => fun(_R) -> livery_resp:text(404, <<"nope">>) end,
        method_not_allowed => fun(_R, _M) -> livery_resp:text(405, <<"no">>) end
    }),
    Cap = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/missing">>}
    ),
    ?assertEqual(<<"nope">>, livery_test_adapter:body(Cap)).

router_handler_runs_per_route_middleware_test() ->
    AddHeader = livery_middleware:after_response(
        fun(R) -> livery_resp:with_header(<<"x-route">>, <<"1">>, R) end
    ),
    Router = livery_router:compile([
        {<<"GET">>, <<"/plain">>, {?MODULE, rh_index}},
        {<<"GET">>, <<"/wrapped">>, {?MODULE, rh_index}, #{middleware => [AddHeader]}}
    ]),
    H = livery:router_handler(Router),
    Plain = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/plain">>}
    ),
    ?assertEqual(undefined, livery_test_adapter:header(<<"x-route">>, Plain)),
    Wrapped = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/wrapped">>}
    ),
    ?assertEqual(<<"1">>, livery_test_adapter:header(<<"x-route">>, Wrapped)).

router_handler_per_route_short_circuit_test() ->
    Guard = fun(_Req, _Next) -> livery_resp:text(403, <<"blocked">>) end,
    Router = livery_router:compile([
        {<<"GET">>, <<"/guarded">>, fun(_R) -> error(must_not_be_called) end, #{
            middleware => [Guard]
        }}
    ]),
    H = livery:router_handler(Router),
    Cap = livery_test_adapter:run(
        [],
        H,
        #{method => <<"GET">>, path => <<"/guarded">>}
    ),
    ?assertEqual(403, livery_test_adapter:status(Cap)),
    ?assertEqual(<<"blocked">>, livery_test_adapter:body(Cap)).

router_handler_precompiled_nested_middleware_and_meta_test() ->
    Tag = fun(Label) ->
        fun(Req, Next) ->
            Trace = livery_req:meta(trace, Req, []),
            Next(livery_req:set_meta(trace, Trace ++ [Label], Req))
        end
    end,
    BindCheck = fun(Req, Next) ->
        Id = livery_req:binding(<<"id">>, Req, <<"-">>),
        Trace = livery_req:meta(trace, Req, []),
        Next(livery_req:set_meta(trace, Trace ++ [{route_mw, Id}], Req))
    end,
    Echo = fun(Req) ->
        Trace = livery_req:meta(trace, Req, []),
        Id = livery_req:binding(<<"id">>, Req, <<"-">>),
        livery_resp:text(200, io_lib:format("~0p|~s", [Trace, Id]))
    end,
    Sub = livery_router:layer(
        [{?MODULE, sub_layer}],
        livery_router:compile([
            {<<"GET">>, <<"/items/:id">>, Echo, #{
                tag => item,
                middleware => [BindCheck]
            }},
            {<<"GET">>, <<"/meta-only">>, Echo, #{tag => plain_meta}},
            {<<"GET">>, <<"/empty-mw">>, Echo, #{tag => empty_mw, middleware => []}},
            {<<"GET">>, <<"/bare">>, Echo}
        ])
    ),
    Root = livery_router:compile([
        {<<"GET">>, <<"/root">>, Echo, raw_meta},
        {<<"GET">>, <<"/mfa/:name">>, {?MODULE, rh_greet}, #{tag => mfa}}
    ]),
    Merged = livery_router:nest(<<"/api/v1">>, Sub, Root),
    %% Non-middleware route metadata stays intact on the caller's router.
    {ok, _, #{<<"id">> := <<"42">>}, #{tag := item, middleware := [_, _]}} =
        livery_router:match(<<"GET">>, <<"/api/v1/items/42">>, Merged),
    {ok, _, #{}, #{tag := plain_meta, middleware := [_]}} =
        livery_router:match(<<"GET">>, <<"/api/v1/meta-only">>, Merged),
    {ok, _, #{}, raw_meta} = livery_router:match(<<"GET">>, <<"/root">>, Merged),
    H = livery:router_handler(Merged),
    Run = fun(Path) ->
        livery_test_adapter:body(
            livery_test_adapter:run([Tag(outer)], H, #{method => <<"GET">>, path => Path})
        )
    end,
    ?assertEqual(
        <<"[outer,sub_layer,{route_mw,<<\"42\">>}]|42">>,
        Run(<<"/api/v1/items/42">>)
    ),
    ?assertEqual(<<"[outer,sub_layer]|-">>, Run(<<"/api/v1/meta-only">>)),
    ?assertEqual(<<"[outer,sub_layer]|-">>, Run(<<"/api/v1/empty-mw">>)),
    ?assertEqual(<<"[outer,sub_layer]|-">>, Run(<<"/api/v1/bare">>)),
    ?assertEqual(<<"[outer]|-">>, Run(<<"/root">>)),
    ?assertEqual(<<"hello, ada">>, Run(<<"/mfa/ada">>)).

%% Middleware callback used by router_handler_precompiled_nested_middleware_and_meta_test.
call(Req, Next, Label) ->
    Trace = livery_req:meta(trace, Req, []),
    Next(livery_req:set_meta(trace, Trace ++ [Label], Req)).

%% Route handlers used by the router_handler tests.
rh_index(_Req) -> livery_resp:text(200, <<"index">>).
rh_greet(Req) -> livery_resp:text(200, [<<"hello, ">>, livery_req:binding(<<"name">>, Req)]).

%%====================================================================
%% Helpers
%%====================================================================

emit_through(Resp) ->
    Tab = livery_test_adapter:start(),
    try
        Stream = livery_test_adapter:new_stream(Tab),
        R = livery:emit(livery_test_adapter, Stream, Resp),
        {livery_test_adapter:capture(Stream), R}
    after
        livery_test_adapter:stop(Tab)
    end.

body(Resp) ->
    case livery_resp:body(Resp) of
        {full, B} -> iolist_to_binary(B);
        Other -> Other
    end.
