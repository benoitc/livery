%% @doc Cowboy reference handler for the livery_bench comparison.
%% Mirrors livery_bench:ref_handler/0: a tiny JSON GET on `/', a sized
%% response on `GET /bytes/<n>', a JSON echo on `POST /echo', a 4 KiB
%% form decode on `POST /form', and a 4 KiB gzipped JSON response on
%% `GET /gzip'.
-module(bench_cowboy_h).
-behaviour(cowboy_handler).

-export([init/2]).

init(Req0, State) ->
    Req = route(cowboy_req:method(Req0), cowboy_req:path(Req0), Req0),
    {ok, Req, State}.

route(<<"POST">>, <<"/echo">>, Req0) ->
    {Body, Req1} = read_body(Req0, <<>>),
    cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Body, Req1);
route(<<"POST">>, <<"/form">>, Req0) ->
    {ok, Pairs, Req1} = cowboy_req:read_urlencoded_body(Req0),
    cowboy_req:reply(
        200,
        #{<<"content-type">> => <<"application/json">>},
        [<<"{\"count\":">>, integer_to_binary(length(Pairs)), <<"}">>],
        Req1
    );
route(<<"POST">>, <<"/post1m">>, Req0) ->
    {Bytes, Req1} = count_body(Req0, 0),
    cowboy_req:reply(
        200,
        #{<<"content-type">> => <<"application/json">>},
        [<<"{\"bytes\":">>, integer_to_binary(Bytes), <<"}">>],
        Req1
    );
route(<<"GET">>, <<"/gzip">>, Req0) ->
    Payload = gzip_payload(),
    case accepts_gzip(Req0) of
        true ->
            cowboy_req:reply(
                200,
                #{
                    <<"content-type">> => <<"application/json">>,
                    <<"content-encoding">> => <<"gzip">>,
                    <<"vary">> => <<"Accept-Encoding">>
                },
                zlib:gzip(Payload),
                Req0
            );
        false ->
            cowboy_req:reply(
                200,
                #{
                    <<"content-type">> => <<"application/json">>,
                    <<"vary">> => <<"Accept-Encoding">>
                },
                Payload,
                Req0
            )
    end;
route(<<"GET">>, <<"/bytes/", N/binary>>, Req0) ->
    Payload = payload(binary_to_integer(N)),
    cowboy_req:reply(200, #{<<"content-type">> => <<"text/plain">>}, Payload, Req0);
route(_Method, _Path, Req0) ->
    cowboy_req:reply(
        200, #{<<"content-type">> => <<"application/json">>}, <<"{\"ok\":true}">>, Req0
    ).

read_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0) of
        {ok, Data, Req1} -> {<<Acc/binary, Data/binary>>, Req1};
        {more, Data, Req1} -> read_body(Req1, <<Acc/binary, Data/binary>>)
    end.

count_body(Req0, Acc) ->
    case cowboy_req:read_body(Req0) of
        {ok, Data, Req1} -> {Acc + byte_size(Data), Req1};
        {more, Data, Req1} -> count_body(Req1, Acc + byte_size(Data))
    end.

accepts_gzip(Req) ->
    try cowboy_req:parse_header(<<"accept-encoding">>, Req) of
        undefined ->
            false;
        Encodings ->
            lists:any(
                fun
                    ({<<"gzip">>, Q}) when Q =/= 0 -> true;
                    ({<<"*">>, Q}) when Q =/= 0 -> true;
                    (_) -> false
                end,
                Encodings
            )
    catch
        _:_ -> false
    end.

%% Cached sized payload (built once), matching livery_bench:ref_payload/1.
payload(Size) ->
    case persistent_term:get({bench_payload, Size}, undefined) of
        undefined ->
            Payload = binary:copy(<<"x">>, Size),
            persistent_term:put({bench_payload, Size}, Payload),
            Payload;
        Payload ->
            Payload
    end.

%% Cached ~4 KiB compressible JSON payload, matching livery_bench:ref_gzip_payload/0.
gzip_payload() ->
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
