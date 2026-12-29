%% @doc Roadrunner reference handler for the livery_bench comparison.
%% Mirrors livery_bench:ref_handler/0: a tiny JSON GET on `/', a sized
%% response on `GET /bytes/<n>', a JSON echo on `POST /echo', a 4 KiB
%% form decode on `POST /form' (using `roadrunner_qs:parse/1'), a 4 KiB
%% gzipped JSON response on `GET /gzip' (through `roadrunner_compress'),
%% and a 1 MiB streaming POST on `POST /post1m'.
-module(bench_roadrunner_h).
-behaviour(roadrunner_handler).

-export([routes/0, handle/1]).

routes() ->
    [
        #{path => <<"/">>, handler => ?MODULE, state => tiny, methods => [<<"GET">>]},
        #{path => <<"/bytes/:n">>, handler => ?MODULE, state => bytes, methods => [<<"GET">>]},
        #{path => <<"/echo">>, handler => ?MODULE, state => echo, methods => [<<"POST">>]},
        #{path => <<"/form">>, handler => ?MODULE, state => form, methods => [<<"POST">>]},
        #{
            path => <<"/gzip">>,
            handler => ?MODULE,
            state => gzip,
            methods => [<<"GET">>],
            middlewares => [roadrunner_compress]
        },
        #{path => <<"/post1m">>, handler => ?MODULE, state => post1m, methods => [<<"POST">>]}
    ].

handle(Req) ->
    dispatch(roadrunner_req:state(Req), Req).

dispatch(tiny, Req) ->
    {{200, [{<<"content-type">>, <<"application/json">>}], <<"{\"ok\":true}">>}, Req};
dispatch(bytes, Req) ->
    #{<<"n">> := NBin} = roadrunner_req:bindings(Req),
    Payload = payload(binary_to_integer(NBin)),
    {{200, [{<<"content-type">>, <<"text/plain">>}], Payload}, Req};
dispatch(echo, Req) ->
    Body = roadrunner_req:body(Req),
    {{200, [{<<"content-type">>, <<"application/json">>}], Body}, Req};
dispatch(form, Req) ->
    Body = iolist_to_binary(roadrunner_req:body(Req)),
    Pairs = roadrunner_qs:parse(Body),
    RespBody = [<<"{\"count\":">>, integer_to_binary(length(Pairs)), <<"}">>],
    {{200, [{<<"content-type">>, <<"application/json">>}], RespBody}, Req};
dispatch(gzip, Req) ->
    {{200, [{<<"content-type">>, <<"application/json">>}], gzip_payload()}, Req};
dispatch(post1m, Req) ->
    {Bytes, Req1} = read_all_bytes(Req, 0),
    RespBody = [<<"{\"bytes\":">>, integer_to_binary(Bytes), <<"}">>],
    {{200, [{<<"content-type">>, <<"application/json">>}], RespBody}, Req1}.

read_all_bytes(Req, Acc) ->
    case roadrunner_req:read_body_chunked(Req) of
        {ok, Chunk, Req1} ->
            {Acc + iolist_size(Chunk), Req1};
        {more, Chunk, Req1} ->
            read_all_bytes(Req1, Acc + iolist_size(Chunk));
        {error, _} ->
            {Acc, Req}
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
