-module(livery_compress_tests).
-compile([export_all, nowarn_export_all]).

-include_lib("eunit/include/eunit.hrl").

-define(JSON, <<"{\"hello\":\"world\",\"n\":12345,\"list\":[1,2,3,4,5]}">>).

%%====================================================================
%% Full-body negotiation
%%====================================================================

gzip_full_roundtrip_test() ->
    Cap = run_full(#{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"gzip">>}]),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)),
    Body = livery_test_adapter:body(Cap),
    ?assertEqual(integer_to_binary(byte_size(Body)), h(<<"content-length">>, Cap)),
    ?assertEqual(?JSON, zlib:gunzip(Body)).

deflate_full_roundtrip_test() ->
    Cap = run_full(#{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"deflate">>}]),
    ?assertEqual(<<"deflate">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(?JSON, zlib:uncompress(livery_test_adapter:body(Cap))).

server_preference_wins_test() ->
    %% Client lists deflate first, but server order is [gzip, deflate].
    Cap = run_full(
        #{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"deflate, gzip">>}]
    ),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)).

no_accept_encoding_passes_through_with_vary_test() ->
    Cap = run_full(#{min_size => 0}, ?JSON, []),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)),
    ?assertEqual(?JSON, livery_test_adapter:body(Cap)).

q_zero_rejects_gzip_test() ->
    Cap = run_full(
        #{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"gzip;q=0">>}]
    ),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)).

wildcard_accept_encoding_test() ->
    Cap = run_full(#{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"*">>}]),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)).

empty_codec_list_sends_identity_with_vary_test() ->
    Cap = run_full(
        #{min_size => 0, codecs => []},
        ?JSON,
        [{<<"accept-encoding">>, <<"gzip">>}]
    ),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)),
    ?assertEqual(?JSON, livery_test_adapter:body(Cap)).

%%====================================================================
%% Eligibility
%%====================================================================

already_encoded_passes_through_test() ->
    Handler = fun(_R) ->
        livery_resp:with_header(
            <<"content-encoding">>, <<"gzip">>, livery_resp:json(200, ?JSON)
        )
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    %% unchanged: still the original (already-tagged) body, no Vary added
    ?assertEqual(?JSON, livery_test_adapter:body(Cap)),
    ?assertEqual([], vary_tokens(Cap)).

below_min_size_passes_through_test() ->
    Small = <<"hi">>,
    Cap = run_full(#{}, Small, [{<<"accept-encoding">>, <<"gzip">>}]),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assertEqual([], vary_tokens(Cap)),
    ?assertEqual(Small, livery_test_adapter:body(Cap)).

non_compressible_type_passes_through_test() ->
    Handler = fun(_R) ->
        livery_resp:new(
            200,
            [{<<"content-type">>, <<"image/png">>}],
            {full, binary:copy(<<"x">>, 2000)}
        )
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assertEqual([], vary_tokens(Cap)).

content_type_with_params_is_compressible_test() ->
    Handler = fun(_R) ->
        livery_resp:new(
            200,
            [{<<"content-type">>, <<"Application/JSON; charset=utf-8">>}],
            {full, ?JSON}
        )
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(?JSON, zlib:gunzip(livery_test_adapter:body(Cap))).

sse_passes_through_test() ->
    Producer = fun(Emit) ->
        Emit(#{data => <<"1">>}),
        ok
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        fun(_R) -> livery_resp:sse(200, Producer) end,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assertEqual([], vary_tokens(Cap)).

empty_passes_through_test() ->
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        fun(_R) -> livery_resp:empty(204) end,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(204, livery_test_adapter:status(Cap)),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assertEqual([], vary_tokens(Cap)).

%%====================================================================
%% Chunked streaming
%%====================================================================

chunked_roundtrip_test() ->
    Producer = fun(Emit) ->
        Emit(<<"chunk-one-">>),
        Emit(<<"chunk-two-">>),
        Emit(<<"chunk-three">>),
        ok
    end,
    Handler = fun(_R) ->
        livery_resp:stream(
            200, [{<<"content-type">>, <<"application/json">>}], Producer
        )
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{}}],
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(undefined, h(<<"content-length">>, Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)),
    ?assertEqual(
        <<"chunk-one-chunk-two-chunk-three">>,
        zlib:gunzip(livery_test_adapter:body(Cap))
    ).

%%====================================================================
%% Trailers
%%====================================================================

full_with_trailers_drops_content_length_test() ->
    Handler = fun(_R) ->
        Resp = livery_resp:json(200, ?JSON),
        livery_resp:with_trailers([{<<"x-checksum">>, <<"abc">>}], Resp)
    end,
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}],
        Handler,
        #{headers => [{<<"accept-encoding">>, <<"gzip">>}]}
    ),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(undefined, h(<<"content-length">>, Cap)),
    ?assertEqual([{<<"x-checksum">>, <<"abc">>}], livery_test_adapter:trailers(Cap)),
    ?assertEqual(?JSON, zlib:gunzip(livery_test_adapter:body(Cap))).

%%====================================================================
%% Registry
%%====================================================================

codec_registry_default_test() ->
    ?assertEqual(
        [livery_codec_gzip, livery_codec_deflate], livery_codec:registered()
    ).

codec_registry_append_test() ->
    try
        ok = livery_codec:register(fake_codec_xyz),
        R = livery_codec:registered(),
        ?assertEqual(
            [livery_codec_gzip, livery_codec_deflate, fake_codec_xyz], R
        ),
        %% idempotent
        ok = livery_codec:register(fake_codec_xyz),
        ?assertEqual(R, livery_codec:registered()),
        %% built-ins cannot be displaced
        ok = livery_codec:register(livery_codec_gzip),
        ?assertEqual(R, livery_codec:registered())
    after
        persistent_term:erase({livery_codec, extras})
    end.

%%====================================================================
%% Helpers
%%====================================================================

%%====================================================================
%% RFC 9110 8.8.1: a content coding changes the representation, so a
%% strong ETag cannot cover both
%%====================================================================

etag_handler(Tag) ->
    fun(_R) -> livery_resp:with_etag(Tag, livery_resp:json(200, ?JSON)) end.

gzip(Extra) ->
    #{headers => [{<<"accept-encoding">>, <<"gzip">>} | Extra]}.

gzip_weakens_strong_etag_test() ->
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}], etag_handler(<<"v1">>), gzip([])
    ),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(<<"W/\"v1\"">>, h(<<"etag">>, Cap)).

chunked_gzip_weakens_strong_etag_test() ->
    Handler = fun(_R) ->
        Resp = livery_resp:stream(
            200, [{<<"content-type">>, <<"application/json">>}], fun(Emit) -> Emit(?JSON) end
        ),
        livery_resp:with_etag(<<"v1">>, Resp)
    end,
    Cap = livery_test_adapter:run([{livery_compress, #{min_size => 0}}], Handler, gzip([])),
    ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
    ?assertEqual(<<"W/\"v1\"">>, h(<<"etag">>, Cap)).

identity_keeps_strong_etag_test() ->
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}], etag_handler(<<"v1">>), #{}
    ),
    ?assertEqual(undefined, h(<<"content-encoding">>, Cap)),
    ?assertEqual(<<"\"v1\"">>, h(<<"etag">>, Cap)).

weak_etag_left_alone_test() ->
    Cap = livery_test_adapter:run(
        [{livery_compress, #{min_size => 0}}], etag_handler(<<"W/\"v1\"">>), gzip([])
    ),
    ?assertEqual(<<"W/\"v1\"">>, h(<<"etag">>, Cap)).

%% With livery_etag outside livery_compress (the documented placement),
%% a revalidation gets a 304 carrying the ETag and Vary of the 200.
etag_outside_compress_304_matches_200_test() ->
    Stack = [{livery_etag, #{}}, {livery_compress, #{min_size => 0}}],
    Ok = livery_test_adapter:run(Stack, etag_handler(<<"v1">>), gzip([])),
    ?assertEqual(200, livery_test_adapter:status(Ok)),
    Tag = h(<<"etag">>, Ok),
    ?assertEqual(<<"W/\"v1\"">>, Tag),
    NotModified = livery_test_adapter:run(
        Stack, etag_handler(<<"v1">>), gzip([{<<"if-none-match">>, Tag}])
    ),
    ?assertEqual(304, livery_test_adapter:status(NotModified)),
    ?assertEqual(Tag, h(<<"etag">>, NotModified)),
    ?assert(has_vary(<<"accept-encoding">>, NotModified)).

run_full(Cfg, Body, ReqHeaders) ->
    Handler = fun(_R) -> livery_resp:json(200, Body) end,
    livery_test_adapter:run(
        [{livery_compress, Cfg}], Handler, #{headers => ReqHeaders}
    ).

h(Name, Cap) ->
    livery_test_adapter:header(Name, Cap).

vary_tokens(Cap) ->
    Values = [V || {<<"vary">>, V} <- livery_test_adapter:headers(Cap)],
    lists:flatmap(
        fun(V) ->
            [normalize_token(T) || T <- binary:split(V, <<",">>, [global])]
        end,
        Values
    ).

has_vary(Token, Cap) ->
    lists:member(normalize_token(Token), vary_tokens(Cap)).

normalize_token(Token) ->
    iolist_to_binary(string:trim(string:lowercase(Token))).

%%====================================================================
%% RFC 9110 12.5.3: the client's q-values decide
%%====================================================================

encoding(AcceptEncoding) ->
    Cap = run_full(#{min_size => 0}, ?JSON, [{<<"accept-encoding">>, AcceptEncoding}]),
    {livery_test_adapter:status(Cap), h(<<"content-encoding">>, Cap)}.

client_q_values_test_() ->
    [
        {"higher q wins over server order",
            ?_assertEqual({200, <<"deflate">>}, encoding(<<"gzip;q=0.5, deflate;q=1">>))},
        {"equal q, server order",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"deflate;q=0.8, gzip;q=0.8">>))},
        {"wildcard, own entry refuses",
            ?_assertEqual({200, <<"deflate">>}, encoding(<<"*;q=0.5, gzip;q=0">>))},
        {"identity preferred",
            ?_assertEqual({200, undefined}, encoding(<<"identity;q=1, gzip;q=0.1">>))},
        {"identity refused, nothing known",
            ?_assertEqual({406, undefined}, encoding(<<"br, identity;q=0">>))},
        {"star refuses identity", ?_assertEqual({406, undefined}, encoding(<<"br, *;q=0">>))},
        {"star refuses, identity allowed",
            ?_assertEqual({200, undefined}, encoding(<<"*;q=0, identity">>))},
        {"q above 1 ignored",
            ?_assertEqual({200, <<"deflate">>}, encoding(<<"gzip;q=2, deflate;q=0.5">>))},
        {"four decimals ignored",
            ?_assertEqual({200, <<"deflate">>}, encoding(<<"gzip;q=0.1234, deflate;q=0.1">>))},
        {"non-numeric q ignored", ?_assertEqual({200, undefined}, encoding(<<"gzip;q=abc">>))},
        {"1.000 is valid", ?_assertEqual({200, <<"gzip">>}, encoding(<<"gzip;q=1.000">>))},
        {"empty header", ?_assertEqual({200, undefined}, encoding(<<>>))}
    ].

not_acceptable_carries_vary_test() ->
    Cap = run_full(#{min_size => 0}, ?JSON, [{<<"accept-encoding">>, <<"identity;q=0">>}]),
    ?assertEqual(406, livery_test_adapter:status(Cap)),
    ?assert(has_vary(<<"accept-encoding">>, Cap)).

%% Verify fast-path (no `;') and q-value slow-path negotiation agree across
%% wildcards, identity, mixed case, whitespace, and empty comma entries.
fast_and_q_negotiation_equivalence_test_() ->
    [
        {"mixed case and whitespace",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"  , Deflate , GZIP , ">>))},
        {"identity and gzip without q prefers gzip (tie broken by server order)",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"identity, gzip">>))},
        {"identity;q=1 and gzip;q=1 matches fast path",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"identity;q=1, gzip;q=1">>))},
        {"identity;q=0.5 and gzip;q=0.5 prefers gzip",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"identity;q=0.5, gzip;q=0.5">>))},
        {"unknown coding with wildcard picks server preferred codec",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"br, *">>))},
        {"gzip refused with bare wildcard selects deflate",
            ?_assertEqual({200, <<"deflate">>}, encoding(<<"gzip;q=0, *">>))},
        {"wildcard with identity refused still compresses with gzip",
            ?_assertEqual({200, <<"gzip">>}, encoding(<<"*, identity;q=0">>))},
        {"wildcard alone with empty codecs falls back to identity",
            ?_assertEqual(
                undefined,
                h(
                    <<"content-encoding">>,
                    run_full(#{min_size => 0, codecs => []}, ?JSON, [
                        {<<"accept-encoding">>, <<"*">>}
                    ])
                )
            )},
        {"identity only without q passes through",
            ?_assertEqual({200, undefined}, encoding(<<"identity">>))}
    ].

%% Header rewriting: Vary deduplication, strong/weak ETag, Content-Length
%% replacement/removal, and trailers across full and chunked responses.
header_rewriting_vary_etag_cl_trailers_test_() ->
    [
        {"existing Vary: Origin keeps Origin and adds Accept-Encoding", fun() ->
            Handler = fun(_R) ->
                livery_resp:with_header(<<"vary">>, <<"Origin">>, livery_resp:json(200, ?JSON))
            end,
            Cap = livery_test_adapter:run(
                [{livery_compress, #{min_size => 0}}], Handler, gzip([])
            ),
            ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
            ?assert(has_vary(<<"origin">>, Cap)),
            ?assert(has_vary(<<"accept-encoding">>, Cap))
        end},
        {"existing Vary with Accept-Encoding is not duplicated", fun() ->
            Handler = fun(_R) ->
                livery_resp:with_header(
                    <<"vary">>, <<"Origin, Accept-Encoding">>, livery_resp:json(200, ?JSON)
                )
            end,
            Cap = livery_test_adapter:run(
                [{livery_compress, #{min_size => 0}}], Handler, gzip([])
            ),
            VaryHeaders = [V || {<<"vary">>, V} <- livery_test_adapter:headers(Cap)],
            ?assertEqual([<<"Origin, Accept-Encoding">>], VaryHeaders)
        end},
        {"existing Content-Length on full response is replaced without duplicates", fun() ->
            Handler = fun(_R) ->
                R0 = livery_resp:json(200, ?JSON),
                R1 = livery_resp:with_header(
                    <<"content-length">>, integer_to_binary(byte_size(?JSON)), R0
                ),
                livery_resp:with_etag(<<"v2">>, R1)
            end,
            Cap = livery_test_adapter:run(
                [{livery_compress, #{min_size => 0}}], Handler, gzip([])
            ),
            Body = livery_test_adapter:body(Cap),
            CLs = [V || {<<"content-length">>, V} <- livery_test_adapter:headers(Cap)],
            ?assertEqual([integer_to_binary(byte_size(Body))], CLs),
            ?assertEqual(<<"W/\"v2\"">>, h(<<"etag">>, Cap)),
            ?assertEqual(?JSON, zlib:gunzip(Body))
        end},
        {"existing Content-Length on full response with trailers is dropped", fun() ->
            Handler = fun(_R) ->
                R0 = livery_resp:json(200, ?JSON),
                R1 = livery_resp:with_header(
                    <<"content-length">>, integer_to_binary(byte_size(?JSON)), R0
                ),
                R2 = livery_resp:with_etag(<<"v3">>, R1),
                livery_resp:with_trailers([{<<"x-sig">>, <<"ok">>}], R2)
            end,
            Cap = livery_test_adapter:run(
                [{livery_compress, #{min_size => 0}}], Handler, gzip([])
            ),
            ?assertEqual(undefined, h(<<"content-length">>, Cap)),
            ?assertEqual(<<"W/\"v3\"">>, h(<<"etag">>, Cap)),
            ?assertEqual([{<<"x-sig">>, <<"ok">>}], livery_test_adapter:trailers(Cap)),
            ?assertEqual(?JSON, zlib:gunzip(livery_test_adapter:body(Cap)))
        end},
        {"existing Content-Length on chunked response is dropped", fun() ->
            Handler = fun(_R) ->
                livery_resp:stream(
                    200,
                    [
                        {<<"content-type">>, <<"application/json">>},
                        {<<"content-length">>, <<"999">>}
                    ],
                    fun(Emit) -> Emit(?JSON) end
                )
            end,
            Cap = livery_test_adapter:run(
                [{livery_compress, #{min_size => 0}}], Handler, gzip([])
            ),
            ?assertEqual(undefined, h(<<"content-length">>, Cap)),
            ?assertEqual(<<"gzip">>, h(<<"content-encoding">>, Cap)),
            ?assertEqual(?JSON, zlib:gunzip(livery_test_adapter:body(Cap)))
        end}
    ].

%%====================================================================
%% Body-sized zlib windowBits / memLevel (RFC 1950 section 2.2, RFC 1952)
%%====================================================================

body_sized_window_boundaries_test_() ->
    %% Boundary sizes for Size + 262 (zlib MIN_LOOKAHEAD) against
    %% 2^11, 2^12, 2^13, 2^14, and full 2^15.
    Cases = [
        {0, 11},
        {1, 11},
        {1786, 11},
        {1787, 12},
        {3834, 12},
        {3835, 13},
        {7930, 13},
        {7931, 14},
        {16122, 14},
        {16123, 15},
        {32768, 15},
        {65536, 15}
    ],
    [
        {
            lists:flatten(io_lib:format("size ~B uses windowBits ~B", [Size, ExpectedBits])),
            fun() ->
                Pattern = <<"{\"k\":\"value-1234567890\",\"n\":42},">>,
                Raw = binary:part(
                    binary:copy(Pattern, (Size div byte_size(Pattern)) + 2), 0, Size
                ),
                %% Gzip (RFC 1952 header magic + roundtrip)
                Gz = iolist_to_binary(livery_codec_gzip:compress(Raw)),
                ?assertMatch(<<16#1f, 16#8b, 8, _/binary>>, Gz),
                ?assertEqual(Raw, zlib:gunzip(Gz)),
                %% Deflate (RFC 1950 CMF byte encodes CINFO = windowBits - 8)
                Df = iolist_to_binary(livery_codec_deflate:compress(Raw)),
                <<CInfo:4, 8:4, _/binary>> = Df,
                ?assertEqual(ExpectedBits, CInfo + 8),
                ?assertEqual(Raw, zlib:uncompress(Df))
            end
        }
     || {Size, ExpectedBits} <- Cases
    ].

body_sized_iolist_roundtrip_test() ->
    Io = [<<"prefix-">>, [binary:copy(<<"abcde">>, 200), <<"-middle-">>], <<"suffix">>],
    Expected = iolist_to_binary(Io),
    Gz = iolist_to_binary(livery_codec_gzip:compress(Io)),
    Df = iolist_to_binary(livery_codec_deflate:compress(Io)),
    ?assertEqual(Expected, zlib:gunzip(Gz)),
    ?assertEqual(Expected, zlib:uncompress(Df)).
