%% @doc Property-based tests (PropEr) for the router and extractors.
-module(livery_prop_tests).
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% EUnit wrapper so the properties run under `rebar3 eunit'.
%%====================================================================

proper_test_() ->
    Props = [
        prop_static_route_roundtrip(),
        prop_param_route_captures_segment(),
        prop_unknown_method_not_allowed(),
        prop_router_matches_reference(),
        prop_url_decode_plain_identity(),
        prop_middleware_threads_request()
    ],
    {timeout, 120, [
        ?_assert(proper:quickcheck(P, [{numtests, 200}, {to_file, user}]))
     || P <- Props
    ]}.

%%====================================================================
%% Router properties
%%====================================================================

%% A compiled static route matches its own path and returns its handler.
prop_static_route_roundtrip() ->
    ?FORALL(
        {Segments, Handler},
        {non_empty(list(seg())), term()},
        begin
            Path = <<"/", (join(Segments))/binary>>,
            Router = livery_router:compile([{<<"GET">>, Path, Handler}]),
            case livery_router:match(<<"GET">>, Path, Router) of
                {ok, H, _Bindings, _Meta} -> H =:= Handler;
                _ -> false
            end
        end
    ).

%% A `:param' route captures the supplied segment under the param name.
prop_param_route_captures_segment() ->
    ?FORALL(
        {Name, Value},
        {seg(), seg()},
        begin
            Pattern = <<"/users/:", Name/binary>>,
            Path = <<"/users/", Value/binary>>,
            Router = livery_router:compile([{<<"GET">>, Pattern, h}]),
            case livery_router:match(<<"GET">>, Path, Router) of
                {ok, h, Bindings, _} ->
                    maps:get(Name, Bindings, undefined) =:= Value;
                _ ->
                    false
            end
        end
    ).

%% A path that exists but for a different method yields method_not_allowed.
prop_unknown_method_not_allowed() ->
    ?FORALL(
        Segments,
        non_empty(list(seg())),
        begin
            Path = <<"/", (join(Segments))/binary>>,
            Router = livery_router:compile([{<<"GET">>, Path, h}]),
            case livery_router:match(<<"DELETE">>, Path, Router) of
                {error, {method_not_allowed, Methods}} ->
                    lists:member(<<"GET">>, Methods);
                _ ->
                    false
            end
        end
    ).

%% The single-pass binary router matches a reference segment-list matcher
%% across static, parameterized, multi-param, and wildcard routes, including
%% empty segments, trailing slashes, double slashes, and query strings.
prop_router_matches_reference() ->
    Specs = [
        {<<"GET">>, <<"/">>, root, #{id => root}},
        {<<"GET">>, <<"/users/new">>, users_new, undefined},
        {<<"POST">>, <<"/users/new">>, users_new_post, undefined},
        {<<"GET">>, <<"/users/:id">>, user_show, #{id => show}},
        {<<"GET">>, <<"/users/:id/posts/:pid">>, post_show, undefined},
        {<<"GET">>, <<"/files/*path">>, file_serve, #{id => files}},
        {'_', <<"/any/:k/tail">>, any_tail, undefined}
    ],
    Router = livery_router:compile(Specs),
    ?FORALL(
        {Method, Path},
        {route_method(), route_path()},
        normalize_match(livery_router:match(Method, Path, Router)) =:=
            normalize_match(ref_match(Method, Path, Specs))
    ).

route_method() ->
    oneof([<<"GET">>, <<"POST">>, <<"DELETE">>]).

route_path() ->
    oneof([
        <<"/">>,
        <<"/?a=1">>,
        <<"///">>,
        <<"/users/new">>,
        <<"/users/new?x=1">>,
        <<"/users/new/">>,
        ?LET(Id, seg(), <<"/users/", Id/binary>>),
        ?LET(Id, seg(), <<"/users/", Id/binary, "/">>),
        ?LET(Id, seg(), <<"/users/", Id/binary, "?q=1">>),
        ?LET({U, P}, {seg(), seg()}, <<"/users/", U/binary, "/posts/", P/binary>>),
        ?LET({U, P}, {seg(), seg()}, <<"/users/", U/binary, "/posts/", P/binary, "/">>),
        <<"/files">>,
        <<"/files/">>,
        ?LET(Ps, non_empty(list(oneof([<<>>, seg()]))), <<"/files/", (join(Ps))/binary>>),
        ?LET(Ps, non_empty(list(seg())), <<"/files/", (join(Ps))/binary, "?k=v">>),
        ?LET(K, seg(), <<"/any/", K/binary, "/tail">>),
        ?LET(Ps, non_empty(list(seg())), <<"/", (join(Ps))/binary>>)
    ]).

normalize_match({error, {method_not_allowed, Ms}}) ->
    {error, {method_not_allowed, lists:sort(Ms)}};
normalize_match(Other) ->
    Other.

%% Simple reference matcher built on binary:split to cross-check the JIT scanner.
ref_match(Method, RawPath, Specs) ->
    PathOnly = hd(binary:split(RawPath, <<"?">>)),
    Segs = ref_split_path(PathOnly),
    Matches = [
        {ref_priority(PatSegs), M, H, Bindings, Meta}
     || {M, Pat, H, Meta} <- Specs,
        PatSegs <- [ref_parse_pattern(Pat)],
        {ok, Bindings} <- [ref_match_segs(PatSegs, Segs, #{})]
    ],
    case Matches of
        [] ->
            {error, not_found};
        _ ->
            BestPrio = lists:min([P || {P, _, _, _, _} <- Matches]),
            Best = [T || {P, _, _, _, _} = T <- Matches, P =:= BestPrio],
            case [T || {_, M, _, _, _} = T <- Best, M =:= Method] of
                [{_, _, H, B, Meta} | _] ->
                    {ok, H, B, Meta};
                [] ->
                    case [T || {_, '_', _, _, _} = T <- Best] of
                        [{_, _, H, B, Meta} | _] ->
                            {ok, H, B, Meta};
                        [] ->
                            {error, {method_not_allowed, [M || {_, M, _, _, _} <- Best]}}
                    end
            end
    end.

ref_split_path(<<"/", Rest/binary>>) ->
    case Rest of
        <<>> -> [];
        _ -> ref_strip_leading_slashes(Rest)
    end;
ref_split_path(<<>>) ->
    [];
ref_split_path(Other) ->
    binary:split(Other, <<"/">>, [global]).

ref_strip_leading_slashes(<<"/", Rest/binary>>) ->
    ref_strip_leading_slashes(Rest);
ref_strip_leading_slashes(<<>>) ->
    [];
ref_strip_leading_slashes(Bin) ->
    binary:split(Bin, <<"/">>, [global]).

ref_parse_pattern(<<"/">>) ->
    [];
ref_parse_pattern(<<"/", Rest/binary>>) ->
    [ref_seg_kind(S) || S <- binary:split(Rest, <<"/">>, [global]), S =/= <<>>].

ref_seg_kind(<<":", Name/binary>>) -> {param, Name};
ref_seg_kind(<<"*", Name/binary>>) -> {wild, Name};
ref_seg_kind(Lit) -> {static, Lit}.

ref_match_segs([], [], Acc) ->
    {ok, Acc};
ref_match_segs([{wild, Name}], Rest, Acc) ->
    {ok, Acc#{Name => join(Rest)}};
ref_match_segs([{static, S} | Ps], [S | Ss], Acc) ->
    ref_match_segs(Ps, Ss, Acc);
ref_match_segs([{param, Name} | Ps], [S | Ss], Acc) when S =/= <<>> ->
    ref_match_segs(Ps, Ss, Acc#{Name => S});
ref_match_segs(_, _, _) ->
    nomatch.

ref_priority(PatSegs) ->
    [
        case K of
            {static, _} -> 0;
            {param, _} -> 1;
            {wild, _} -> 2
        end
     || K <- PatSegs
    ].

%%====================================================================
%% Extractor properties
%%====================================================================

%% A query value with no percent/plus encoding round-trips unchanged.
prop_url_decode_plain_identity() ->
    ?FORALL(
        {K, V},
        {seg(), plain_value()},
        begin
            Raw = <<K/binary, "=", V/binary>>,
            Req = livery_req:new(#{raw_query => Raw}),
            livery_ext:query(K, Req) =:= V
        end
    ).

%%====================================================================
%% Middleware property
%%====================================================================

%% A stack of N request-tagging middlewares all run before the handler,
%% in order, regardless of N.
prop_middleware_threads_request() ->
    ?FORALL(
        N,
        range(0, 12),
        begin
            Stack = [tag_mw(I) || I <- lists:seq(1, N)],
            Handler = fun(R) ->
                Order = livery_req:meta(order, R, []),
                livery_resp:text(200, io_lib:format("~w", [Order]))
            end,
            Resp = livery:dispatch(Stack, Handler, livery_req:new(#{})),
            {full, Body} = livery_resp:body(Resp),
            Got = iolist_to_binary(Body),
            Want = iolist_to_binary(io_lib:format("~w", [lists:seq(1, N)])),
            Got =:= Want
        end
    ).

tag_mw(I) ->
    fun(Req, Next) ->
        Prior = livery_req:meta(order, Req, []),
        Next(livery_req:set_meta(order, Prior ++ [I], Req))
    end.

%%====================================================================
%% Generators
%%====================================================================

%% A non-empty URL path/query segment of unreserved ASCII chars.
seg() ->
    ?LET(Cs, non_empty(list(seg_char())), list_to_binary(Cs)).

seg_char() ->
    oneof(
        lists:seq($a, $z) ++ lists:seq($A, $Z) ++ lists:seq($0, $9) ++
            [$-, $_, $.]
    ).

%% A query value that contains no `%', `+', `&', or `=' (so decoding
%% is the identity).
plain_value() ->
    ?LET(Cs, list(seg_char()), list_to_binary(Cs)).

%%====================================================================
%% Helpers
%%====================================================================

join(Segments) ->
    iolist_to_binary(lists:join(<<"/">>, Segments)).
