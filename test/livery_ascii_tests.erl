-module(livery_ascii_tests).

-include_lib("eunit/include/eunit.hrl").

lowercase_already_lower_test() ->
    Bin = <<"content-type">>,
    ?assertEqual(Bin, livery_ascii:lowercase(Bin)),
    ?assertEqual(<<>>, livery_ascii:lowercase(<<>>)).

lowercase_mixed_ascii_test() ->
    ?assertEqual(<<"accept-encoding">>, livery_ascii:lowercase(<<"Accept-Encoding">>)),
    ?assertEqual(<<"application/json">>, livery_ascii:lowercase(<<"APPLICATION/JSON">>)),
    ?assertEqual(<<"x-123_test">>, livery_ascii:lowercase(<<"X-123_TEST">>)).

lowercase_preserves_non_ascii_bytes_test() ->
    Bin = <<"caf", 195, 169>>,
    ?assertEqual(Bin, livery_ascii:lowercase(Bin)).

trim_whitespace_test() ->
    ?assertEqual(<<>>, livery_ascii:trim(<<>>)),
    ?assertEqual(<<>>, livery_ascii:trim(<<" \t\r\n ">>)),
    ?assertEqual(<<"gzip">>, livery_ascii:trim(<<"gzip">>)),
    ?assertEqual(<<"gzip">>, livery_ascii:trim(<<"  \tgzip\r\n ">>)),
    ?assertEqual(<<"a b">>, livery_ascii:trim(<<" a b ">>)).

normalize_token_test() ->
    ?assertEqual(<<"accept-encoding">>, livery_ascii:normalize_token(<<"  Accept-Encoding \t">>)),
    ?assertEqual(<<"gzip">>, livery_ascii:normalize_token(<<"gzip">>)).

media_type_test() ->
    ?assertEqual(
        <<"application/json">>,
        livery_ascii:media_type(<<"Application/JSON; charset=utf-8">>)
    ),
    ?assertEqual(
        <<"text/plain">>,
        livery_ascii:media_type(<<"  text/plain ; charset=UTF-8">>)
    ),
    ?assertEqual(
        <<"application/x-www-form-urlencoded">>,
        livery_ascii:media_type(<<"application/x-www-form-urlencoded">>)
    ).
