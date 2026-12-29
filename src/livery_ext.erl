-module(livery_ext).
-moduledoc """
Request extractors.

Axum-style helpers that pull typed values out of a request. Each
extractor either returns the value directly or a
`{ok, _} | {error, _}` result. `json/1,2` and `read_form/1,2` read a
streamed body to the end (bounded in size and time) before decoding it;
`form/1` decodes only a body that is already buffered.
""".

-include("livery.hrl").

-compile({inline, [step_percent/5, unhex/2, hex/1, prepend_span/4, finish_part/4]}).

-export([
    json/1,
    json/2,
    form/1,
    read_form/1,
    read_form/2,
    path_param/2,
    query/2,
    header/2,
    bearer_token/1,
    auth_token/1,
    cookie/2,
    user/1,
    user/2,
    session/1,
    session/2
]).

-export_type([json_error/0, form_error/0, read_form_error/0, read_error/0]).

-type json_error() :: no_body | invalid_json | read_error().
-type form_error() :: no_body | not_buffered.
-type read_form_error() :: not_form | no_body | read_error().
-type read_error() :: {limit, max_size} | {client_reset, term()} | timeout.

%%====================================================================
%% Body extractors
%%====================================================================

-doc """
Decode the request body as JSON using the OTP `json` module.

A streamed body, which is what the H1, H2 and H3 adapters hand over, is
read to the end first: at most `max_size` bytes (default 1 MiB), waiting
at most `timeout` ms (default 5000) for each chunk. Use `json/2` to
change either.
""".
-spec json(livery_req:req()) -> {ok, term()} | {error, json_error()}.
json(Req) ->
    json(Req, #{}).

-doc "`json/1` with `#{max_size => Bytes, timeout => Ms}` options.".
-spec json(livery_req:req(), map()) -> {ok, term()} | {error, json_error()}.
json(Req, Opts) ->
    MaxSize = maps:get(max_size, Opts, 1048576),
    Timeout = maps:get(timeout, Opts, 5000),
    case read_body(livery_req:body(Req), MaxSize, Timeout) of
        {ok, <<>>} -> {error, no_body};
        {ok, Bin} -> decode_json(Bin);
        {error, Reason} -> {error, Reason}
    end.

-spec decode_json(binary()) -> {ok, term()} | {error, invalid_json}.
decode_json(Bin) ->
    try
        {ok, json:decode(Bin)}
    catch
        _:_ -> {error, invalid_json}
    end.

-doc """
Decode an `application/x-www-form-urlencoded` body into a list of
key/value pairs.
""".
-spec form(livery_req:req()) ->
    {ok, [{binary(), binary()}]} | {error, form_error()}.
form(#livery_req{body = empty}) ->
    {error, no_body};
form(#livery_req{body = {buffered, IoData}}) ->
    {ok, decode_form(iolist_to_binary(IoData))};
form(#livery_req{body = {stream, _}}) ->
    {error, not_buffered}.

-doc """
Decode an `application/x-www-form-urlencoded` body, draining the stream.

Unlike `form/1` (which requires an already-buffered body), this reads a
streaming body to completion (bounded by `max_size`, default 1 MiB) and
decodes it. A buffered body is decoded directly. The Content-Type check
is case-insensitive and parameter-tolerant. Malformed percent escapes
are preserved verbatim (same decoder as `form/1`).
""".
-spec read_form(livery_req:req()) ->
    {ok, [{binary(), binary()}]} | {error, read_form_error()}.
read_form(Req) ->
    read_form(Req, #{}).

-doc "`read_form/1` with `#{max_size => Bytes, timeout => Ms}` options.".
-spec read_form(livery_req:req(), map()) ->
    {ok, [{binary(), binary()}]} | {error, read_form_error()}.
read_form(Req, Opts) ->
    case is_urlencoded(Req) of
        false ->
            {error, not_form};
        true ->
            MaxSize = maps:get(max_size, Opts, 1048576),
            Timeout = maps:get(timeout, Opts, 5000),
            read_form_body(livery_req:body(Req), MaxSize, Timeout)
    end.

-spec read_form_body(
    empty | {buffered, iodata()} | {stream, term()},
    pos_integer(),
    timeout()
) -> {ok, [{binary(), binary()}]} | {error, read_form_error()}.
read_form_body(empty, _MaxSize, _Timeout) ->
    {error, no_body};
read_form_body(Body, MaxSize, Timeout) ->
    case read_body(Body, MaxSize, Timeout) of
        {ok, Bin} -> {ok, decode_form(Bin)};
        {error, Reason} -> {error, Reason}
    end.

%% The whole body as one binary, within `MaxSize' bytes.
-spec read_body(
    empty | {buffered, iodata()} | {stream, term()},
    pos_integer(),
    timeout()
) -> {ok, binary()} | {error, read_error()}.
read_body(empty, _MaxSize, _Timeout) ->
    {ok, <<>>};
read_body({buffered, IoData}, MaxSize, _Timeout) ->
    Bin = iolist_to_binary(IoData),
    case byte_size(Bin) > MaxSize of
        true -> {error, {limit, max_size}};
        false -> {ok, Bin}
    end;
read_body({stream, Reader}, MaxSize, Timeout) ->
    drain(Reader, Timeout, MaxSize, 0, []).

-spec is_urlencoded(livery_req:req()) -> boolean().
is_urlencoded(Req) ->
    case livery_req:header(<<"content-type">>, Req) of
        undefined -> false;
        Value -> livery_ascii:media_type(Value) =:= <<"application/x-www-form-urlencoded">>
    end.

-spec drain(
    livery_body:reader(), timeout(), pos_integer(), non_neg_integer(), [iodata()]
) -> {ok, binary()} | {error, read_error()}.
drain(Reader, Timeout, MaxSize, Seen, Acc) ->
    case livery_body:read(Reader, Timeout) of
        {ok, Chunk, Reader1} ->
            Seen1 = Seen + chunk_size(Chunk),
            case Seen1 > MaxSize of
                true ->
                    {error, {limit, max_size}};
                false ->
                    case livery_body:ended(Reader1) of
                        true -> {ok, assemble([Chunk | Acc])};
                        false -> drain(Reader1, Timeout, MaxSize, Seen1, [Chunk | Acc])
                    end
            end;
        {done, _Reader1} ->
            {ok, assemble(Acc)};
        {error, body_too_large, _Reader1} ->
            {error, {limit, max_size}};
        {error, Reason, _Reader1} ->
            {error, Reason}
    end.

-spec chunk_size(iodata()) -> non_neg_integer().
chunk_size(Bin) when is_binary(Bin) -> byte_size(Bin);
chunk_size(Io) -> iolist_size(Io).

-spec assemble([iodata()]) -> binary().
assemble([]) -> <<>>;
assemble([Bin]) when is_binary(Bin) -> Bin;
assemble(Acc) -> iolist_to_binary(lists:reverse(Acc)).

%%====================================================================
%% Path, query, header, auth
%%====================================================================

-doc "Look up a path parameter (e.g. `:name` in `/users/:name`).".
-spec path_param(binary(), livery_req:req()) -> binary() | undefined.
path_param(Name, Req) ->
    livery_req:binding(Name, Req).

-doc """
Look up a single query string parameter.

Returns the first value if the key appears more than once.
""".
-spec query(binary(), livery_req:req()) -> binary() | undefined.
query(Name, Req) ->
    Raw = livery_req:query(Req),
    case lists:keyfind(Name, 1, decode_form(Raw)) of
        {_, V} -> V;
        false -> undefined
    end.

-doc "Look up a header by name. Names are matched case-insensitively.".
-spec header(binary(), livery_req:req()) -> binary() | undefined.
header(Name, Req) ->
    livery_req:header(Name, Req).

-doc """
Extract a bearer token from the `Authorization` header.

The scheme name is matched in any case (`Bearer`, `bearer`, `bEaReR`),
as RFC 9110 section 11.1 says. Returns `undefined` for no header,
another scheme, or an empty token.
""".
-spec bearer_token(livery_req:req()) -> binary() | undefined.
bearer_token(Req) ->
    case auth_token(Req) of
        {bearer, Token} -> Token;
        _ -> undefined
    end.

-doc """
Return the access token from the `Authorization` header with the scheme
it was sent under: `{bearer, Token}` (RFC 6750) or `{dpop, Token}`
(RFC 9449). The scheme name is matched without case (RFC 9110 11.1).
Returns `undefined` for no header, another scheme, or an empty token.
""".
-spec auth_token(livery_req:req()) -> {bearer | dpop, binary()} | undefined.
auth_token(Req) ->
    case livery_req:header(<<"authorization">>, Req) of
        undefined ->
            undefined;
        Value ->
            case binary:split(Value, <<" ">>) of
                [Scheme, Token0] ->
                    case {livery_ascii:lowercase(Scheme), livery_ascii:trim(Token0)} of
                        {_, <<>>} -> undefined;
                        {<<"bearer">>, Token} -> {bearer, Token};
                        {<<"dpop">>, Token} -> {dpop, Token};
                        _ -> undefined
                    end;
                _ ->
                    undefined
            end
    end.

-doc """
Return the value of a request cookie by name.

Parses the `Cookie` header (RFC 6265 `name=value` pairs separated
by `; `). Returns `undefined` when the header or the named cookie
is absent.
""".
-spec cookie(binary(), livery_req:req()) -> binary() | undefined.
cookie(Name, Req) ->
    case livery_req:header(<<"cookie">>, Req) of
        undefined -> undefined;
        Value -> find_cookie(Name, Value)
    end.

-spec find_cookie(binary(), binary()) -> binary() | undefined.
find_cookie(Name, Header) ->
    find_cookie_pair(Name, binary:split(Header, <<";">>, [global])).

-spec find_cookie_pair(binary(), [binary()]) -> binary() | undefined.
find_cookie_pair(_Name, []) ->
    undefined;
find_cookie_pair(Name, [Pair | Rest]) ->
    case binary:split(livery_ascii:trim(Pair), <<"=">>) of
        [Name, Value] -> Value;
        _ -> find_cookie_pair(Name, Rest)
    end.

-doc """
Return the authenticated principal stored on the request.

`livery_auth_bearer` (and other auth middlewares) place the
verified claims under `meta(user, _)`. Returns `undefined` when no
auth middleware ran or authentication was optional and absent.
""".
-spec user(livery_req:req()) -> term() | undefined.
user(Req) ->
    livery_req:meta(user, Req).

-doc "`user/1` with a fallback default.".
-spec user(livery_req:req(), Default) -> term() | Default.
user(Req, Default) ->
    livery_req:meta(user, Req, Default).

-doc """
Return the session map stored on the request.

`livery_auth_session` places the verified session payload under
`meta(session, _)`. Returns `undefined` when no session middleware
ran or no valid session cookie was present.
""".
-spec session(livery_req:req()) -> term() | undefined.
session(Req) ->
    livery_req:meta(session, Req).

-doc "`session/1` with a fallback default.".
-spec session(livery_req:req(), Default) -> term() | Default.
session(Req, Default) ->
    livery_req:meta(session, Req, Default).

%%====================================================================
%% URL-encoded form decoding
%%====================================================================

-spec decode_form(binary()) -> [{binary(), binary()}].
decode_form(<<>>) ->
    [];
decode_form(Bin) ->
    case has_escape(Bin) of
        false ->
            [split_pair_raw(P) || P <- binary:split(Bin, <<"&">>, [global]), P =/= <<>>];
        true ->
            scan(Bin, Bin, 0, 0, key, [], [])
    end.

%% Single-byte binary:match/2 runs C memchr; when neither `%' nor `+'
%% appears in the body, every key and value is a zero-copy sub-binary.
-spec has_escape(binary()) -> boolean().
has_escape(Bin) ->
    binary:match(Bin, <<"%">>) =/= nomatch orelse binary:match(Bin, <<"+">>) =/= nomatch.

-spec split_pair_raw(binary()) -> {binary(), binary()}.
split_pair_raw(P) ->
    case binary:split(P, <<"=">>) of
        [K, V] -> {K, V};
        [K] -> {K, <<>>}
    end.

-spec scan(
    binary(),
    binary(),
    non_neg_integer(),
    non_neg_integer(),
    key | {val, binary()},
    [binary()],
    [{binary(), binary()}]
) -> [{binary(), binary()}].
scan(<<>>, Bin, Start, Pos, key, Acc, Pairs) ->
    case finish_part(Bin, Start, Pos, Acc) of
        <<>> -> lists:reverse(Pairs);
        K -> lists:reverse([{K, <<>>} | Pairs])
    end;
scan(<<>>, Bin, Start, Pos, {val, K}, Acc, Pairs) ->
    lists:reverse([{K, finish_part(Bin, Start, Pos, Acc)} | Pairs]);
scan(<<$&, Rest/binary>>, Bin, Start, Pos, key, Acc, Pairs) ->
    NextPairs =
        case finish_part(Bin, Start, Pos, Acc) of
            <<>> -> Pairs;
            K -> [{K, <<>>} | Pairs]
        end,
    scan(Rest, Bin, Pos + 1, Pos + 1, key, [], NextPairs);
scan(<<$&, Rest/binary>>, Bin, Start, Pos, {val, K}, Acc, Pairs) ->
    V = finish_part(Bin, Start, Pos, Acc),
    scan(Rest, Bin, Pos + 1, Pos + 1, key, [], [{K, V} | Pairs]);
scan(<<$=, Rest/binary>>, Bin, Start, Pos, key, Acc, Pairs) ->
    K = finish_part(Bin, Start, Pos, Acc),
    scan(Rest, Bin, Pos + 1, Pos + 1, {val, K}, [], Pairs);
scan(<<$+, Rest/binary>>, Bin, Start, Pos, Mode, Acc, Pairs) ->
    Acc1 = [<<" ">> | prepend_span(Bin, Start, Pos, Acc)],
    scan(Rest, Bin, Pos + 1, Pos + 1, Mode, Acc1, Pairs);
scan(<<$%, Rest/binary>>, Bin, Start, Pos, Mode, Acc, Pairs) ->
    {NextRest, NextStart, NextPos, NextAcc} = step_percent(Rest, Bin, Start, Pos, Acc),
    scan(NextRest, Bin, NextStart, NextPos, Mode, NextAcc, Pairs);
scan(<<_, Rest/binary>>, Bin, Start, Pos, Mode, Acc, Pairs) ->
    scan(Rest, Bin, Start, Pos + 1, Mode, Acc, Pairs).

-spec step_percent(
    binary(), binary(), non_neg_integer(), non_neg_integer(), [binary()]
) -> {binary(), non_neg_integer(), non_neg_integer(), [binary()]}.
step_percent(<<H1, H2, Rest2/binary>> = Rest, Bin, Start, Pos, Acc) ->
    case unhex(H1, H2) of
        {ok, C} ->
            {Rest2, Pos + 3, Pos + 3, [<<C>> | prepend_span(Bin, Start, Pos, Acc)]};
        error ->
            {Rest, Start, Pos + 1, Acc}
    end;
step_percent(Rest, _Bin, Start, Pos, Acc) ->
    {Rest, Start, Pos + 1, Acc}.

-spec prepend_span(binary(), non_neg_integer(), non_neg_integer(), [binary()]) -> [binary()].
prepend_span(_Bin, Start, Pos, Acc) when Pos =< Start ->
    Acc;
prepend_span(Bin, Start, Pos, Acc) ->
    [binary:part(Bin, Start, Pos - Start) | Acc].

-spec finish_part(binary(), non_neg_integer(), non_neg_integer(), [binary()]) -> binary().
finish_part(_Bin, Start, Pos, []) when Pos =:= Start ->
    <<>>;
finish_part(Bin, Start, Pos, []) ->
    binary:part(Bin, Start, Pos - Start);
finish_part(Bin, Start, Pos, Acc) ->
    iolist_to_binary(lists:reverse(prepend_span(Bin, Start, Pos, Acc))).

-spec unhex(byte(), byte()) -> {ok, byte()} | error.
unhex(H1, H2) ->
    case hex(H1) of
        error ->
            error;
        X ->
            case hex(H2) of
                error -> error;
                Y -> {ok, (X bsl 4) bor Y}
            end
    end.

-spec hex(byte()) -> 0..15 | error.
hex(C) when C >= $0, C =< $9 -> C - $0;
hex(C) when C >= $a, C =< $f -> C - $a + 10;
hex(C) when C >= $A, C =< $F -> C - $A + 10;
hex(_) -> error.
