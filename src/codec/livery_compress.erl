-module(livery_compress).
-moduledoc """
Response-compression middleware.

Negotiates the client's `Accept-Encoding` against the registered
`livery_codec` codecs and compresses eligible responses, setting
`Content-Encoding` and a cache-correct `Vary: Accept-Encoding`. gzip and
deflate are built in (OTP `zlib`); brotli/zstd become available when
their apps register a codec. Configure as a stack entry
`{livery_compress, Config}` where every key is optional:

- `codecs`: list of codec modules in server-preference order
  (default `livery_codec:registered()`); restricts/overrides the set.
- `min_size`: minimum `{full, _}` body size to compress (default 1024).
- `types`: compressible `Content-Type` prefixes (default text and the
  common structured types).

## Negotiation (RFC 9110 section 12.5.3)

Each coding gets the q-value of its own `Accept-Encoding` entry, or of
`*`, or 0. The codec with the highest q above 0 wins; the `codecs` order
only breaks ties. Unencoded content (`identity`) is acceptable unless
`identity;q=0`, or `*;q=0` with no `identity` entry, refuses it. When
the client names it (or `*`), it wins if its q is higher than every
codec's; when it does not, it is used only if no codec is acceptable. When no codec is
acceptable and identity is refused, the response is `406 Not
Acceptable`. A malformed q-value makes Livery ignore that entry. An
absent or empty `Accept-Encoding` gets unencoded content.

## Scope

Only `{full, _}` (>= `min_size`) and `{chunked, _}` bodies with a
compressible `Content-Type` and no existing `Content-Encoding` are
eligible. SSE, file, empty, and upgrade bodies pass through unchanged.

## Validators (RFC 9110 section 8.8.1)

A content coding changes the bytes of the representation, so a strong
`ETag` cannot cover both the coded and the unencoded response. When a
response is compressed, a strong `ETag` becomes weak (`"v1"` becomes
`W/"v1"`); a weak one is kept. `If-None-Match` compares weakly, so
revalidation keeps working. Put `livery_etag` outside this middleware
to get a strong tag computed over the bytes actually sent.
""".
-behaviour(livery_middleware).

-include("livery.hrl").

-export([call/3]).

-define(DEFAULT_MIN_SIZE, 1024).

-doc "Compress the downstream response when the client accepts a codec.".
-spec call(livery_req:req(), livery_middleware:next(), map() | undefined) ->
    livery_resp:resp().
call(Req, Next, State) ->
    Resp = Next(Req),
    case inspect_response(Resp, State) of
        ineligible ->
            Resp;
        {ok, HasVary, HasStrongEtag, HasCL} ->
            Accept = find_accept_encoding(Req#livery_req.headers),
            case choose(Accept, codecs(State)) of
                identity ->
                    maybe_add_vary(HasVary, Resp);
                {ok, Codec} ->
                    apply_codec(Codec, HasVary, HasStrongEtag, HasCL, Resp);
                not_acceptable ->
                    #livery_resp{
                        status = 406,
                        headers = [
                            {<<"vary">>, <<"Accept-Encoding">>},
                            {<<"content-type">>, <<"text/plain; charset=utf-8">>}
                        ],
                        body = {full, <<"not acceptable">>}
                    }
            end
    end.

-spec find_accept_encoding([{binary(), binary()}]) -> binary().
find_accept_encoding(Headers) ->
    case lists:keyfind(<<"accept-encoding">>, 1, Headers) of
        {_, Value} -> Value;
        false -> <<>>
    end.

%%====================================================================
%% Eligibility
%%====================================================================

-spec inspect_response(livery_resp:resp(), map() | undefined) ->
    ineligible | {ok, boolean(), boolean(), boolean()}.
inspect_response(#livery_resp{body = Body, headers = Hs}, State) ->
    case body_eligible(Body, State) of
        false ->
            ineligible;
        true ->
            scan_headers(Hs, State, undefined, false, false, false)
    end.

-spec scan_headers(
    [{binary(), binary()}],
    map() | undefined,
    binary() | undefined,
    boolean(),
    boolean(),
    boolean()
) -> ineligible | {ok, boolean(), boolean(), boolean()}.
scan_headers([], _State, undefined, _HasVary, _HasStrongEtag, _HasCL) ->
    ineligible;
scan_headers([], State, ContentType, HasVary, HasStrongEtag, HasCL) ->
    case type_compressible(ContentType, State) of
        true -> {ok, HasVary, HasStrongEtag, HasCL};
        false -> ineligible
    end;
scan_headers([{<<"content-encoding">>, _} | _Rest], _State, _CT, _HasVary, _HasStrong, _HasCL) ->
    ineligible;
scan_headers([{<<"content-type">>, Value} | Rest], State, undefined, HasVary, HasStrong, HasCL) ->
    scan_headers(Rest, State, Value, HasVary, HasStrong, HasCL);
scan_headers([{<<"vary">>, Value} | Rest], State, CT, false, HasStrong, HasCL) ->
    HasVary = lists:member(<<"accept-encoding">>, split_tokens(Value)),
    scan_headers(Rest, State, CT, HasVary, HasStrong, HasCL);
scan_headers([{<<"etag">>, Value} | Rest], State, CT, HasVary, false, HasCL) ->
    scan_headers(Rest, State, CT, HasVary, is_strong_etag(Value), HasCL);
scan_headers([{<<"content-length">>, _} | Rest], State, CT, HasVary, HasStrong, _HasCL) ->
    scan_headers(Rest, State, CT, HasVary, HasStrong, true);
scan_headers([_ | Rest], State, CT, HasVary, HasStrong, HasCL) ->
    scan_headers(Rest, State, CT, HasVary, HasStrong, HasCL).

-spec is_strong_etag(binary()) -> boolean().
is_strong_etag(<<$", _/binary>>) -> true;
is_strong_etag(_) -> false.

-spec body_eligible(livery_resp:body(), map() | undefined) -> boolean().
body_eligible({full, Body}, State) when is_binary(Body) ->
    byte_size(Body) >= min_size(State);
body_eligible({full, Body}, State) ->
    iolist_size(Body) >= min_size(State);
body_eligible({chunked, _Producer}, _State) ->
    true;
body_eligible(_Other, _State) ->
    false.

-spec type_compressible(binary(), map() | undefined) -> boolean().
type_compressible(Value, #{types := Types}) ->
    Norm = livery_ascii:media_type(Value),
    lists:any(fun(Prefix) -> is_prefix(Prefix, Norm) end, Types);
type_compressible(Value, _State) ->
    is_default_compressible(livery_ascii:media_type(Value)).

-spec is_default_compressible(binary()) -> boolean().
is_default_compressible(<<"text/", _/binary>>) -> true;
is_default_compressible(<<"application/json", _/binary>>) -> true;
is_default_compressible(<<"application/javascript", _/binary>>) -> true;
is_default_compressible(<<"application/xml", _/binary>>) -> true;
is_default_compressible(<<"application/xhtml+xml", _/binary>>) -> true;
is_default_compressible(<<"image/svg+xml", _/binary>>) -> true;
is_default_compressible(<<"application/wasm", _/binary>>) -> true;
is_default_compressible(<<"application/x-ndjson", _/binary>>) -> true;
is_default_compressible(_) -> false.

-spec is_prefix(binary(), binary()) -> boolean().
is_prefix(Prefix, Bin) when byte_size(Bin) >= byte_size(Prefix) ->
    PrefixSize = byte_size(Prefix),
    <<Head:PrefixSize/binary, _/binary>> = Bin,
    Head =:= Prefix;
is_prefix(_Prefix, _Bin) ->
    false.

%%====================================================================
%% Negotiation
%%====================================================================

-spec choose(binary(), [module()]) -> {ok, module()} | identity | not_acceptable.
choose(<<>>, _Codecs) ->
    identity;
choose(Accept, Codecs) ->
    case binary:match(Accept, <<";">>) of
        nomatch ->
            case binary:match(Accept, <<",">>) of
                nomatch -> choose_single(livery_ascii:normalize_token(Accept), Codecs);
                _ -> choose_tokens(split_tokens(Accept), Codecs)
            end;
        _ ->
            choose_q(Accept, Codecs)
    end.

%% Fast path for a single coding token with no q-value (e.g. `gzip', `*').
-spec choose_single(binary(), [module()]) -> {ok, module()} | identity.
choose_single(<<>>, _Codecs) ->
    identity;
choose_single(<<"identity">>, _Codecs) ->
    identity;
choose_single(<<"*">>, [Codec | _]) ->
    {ok, Codec};
choose_single(<<"*">>, []) ->
    identity;
choose_single(Token, Codecs) ->
    find_codec(Token, Codecs).

%% Fast path for comma-separated codings with no `;' q-values: every
%% entry has q = 1.0, so server preference order decides.
-spec choose_tokens([binary()], [module()]) -> {ok, module()} | identity.
choose_tokens(_Tokens, []) ->
    identity;
choose_tokens(Tokens, [First | _] = Codecs) ->
    case lists:member(<<"*">>, Tokens) of
        true -> {ok, First};
        false -> first_matching_codec(Codecs, Tokens)
    end.

-spec first_matching_codec([module()], [binary()]) -> {ok, module()} | identity.
first_matching_codec([], _Tokens) ->
    identity;
first_matching_codec([Codec | Rest], Tokens) ->
    case lists:member(livery_ascii:normalize_token(Codec:name()), Tokens) of
        true -> {ok, Codec};
        false -> first_matching_codec(Rest, Tokens)
    end.

-spec find_codec(binary(), [module()]) -> {ok, module()} | identity.
find_codec(_Token, []) ->
    identity;
find_codec(Token, [Codec | Rest]) ->
    case livery_ascii:normalize_token(Codec:name()) =:= Token of
        true -> {ok, Codec};
        false -> find_codec(Token, Rest)
    end.

-spec choose_q(binary(), [module()]) -> {ok, module()} | identity | not_acceptable.
choose_q(Accept, Codecs) ->
    Accepted = parse_accept_encoding(Accept),
    Ranked = [
        {Q, -I, Codec}
     || {I, Codec} <- lists:enumerate(Codecs),
        Q <- [q(livery_ascii:normalize_token(Codec:name()), Accepted, 0.0)],
        Q > 0
    ],
    case {lists:reverse(lists:sort(Ranked)), identity_q(Accepted)} of
        {[{_, _, Codec} | _], fallback} -> {ok, Codec};
        {[{Q, _, Codec} | _], IdQ} when Q >= IdQ -> {ok, Codec};
        {_, fallback} -> identity;
        {_, IdQ} when IdQ > 0 -> identity;
        _ -> not_acceptable
    end.

%% A coding's own entry, else `*', else `Default'.
q(Name, Accepted, Default) ->
    case maps:find(Name, Accepted) of
        {ok, Q} -> Q;
        error -> maps:get(<<"*">>, Accepted, Default)
    end.

%% Rule 2: unencoded is acceptable unless `identity' or `*' says q=0. Not
%% named at all, it is only the fallback when no coding is acceptable;
%% named, its q competes with the codings'.
identity_q(Accepted) ->
    case q(<<"identity">>, Accepted, fallback) of
        fallback -> fallback;
        Q -> Q
    end.

-spec parse_accept_encoding(binary()) -> #{binary() => float()}.
parse_accept_encoding(Bin) ->
    lists:foldl(
        fun parse_entry/2, #{}, binary:split(Bin, <<",">>, [global])
    ).

-spec parse_entry(binary(), #{binary() => float()}) -> #{binary() => float()}.
parse_entry(Part, Acc) ->
    case livery_ascii:trim(Part) of
        <<>> ->
            Acc;
        Trimmed ->
            case split_q(Trimmed) of
                {Coding, Q} -> maps:put(livery_ascii:normalize_token(Coding), Q, Acc);
                error -> Acc
            end
    end.

-spec split_q(binary()) -> {binary(), float()} | error.
split_q(Entry) ->
    case binary:split(Entry, <<";">>) of
        [Coding] -> {Coding, 1.0};
        [Coding, Params] -> with_q(Coding, find_q(binary:split(Params, <<";">>, [global])))
    end.

with_q(Coding, {ok, Q}) -> {Coding, Q};
with_q(_Coding, error) -> error.

find_q([]) ->
    {ok, 1.0};
find_q([Token | Rest]) ->
    case livery_ascii:normalize_token(Token) of
        <<"q=", Value/binary>> -> qvalue(Value);
        _Other -> find_q(Rest)
    end.

%% RFC 9110 12.4.2: qvalue = ( "0" [ "." 0*3DIGIT ] ) / ( "1" [ "." 0*3("0") ] )
qvalue(<<"1">>) -> {ok, 1.0};
qvalue(<<"1.", Zeros/binary>>) when byte_size(Zeros) =< 3 -> all_zeros(Zeros);
qvalue(<<"0">>) -> {ok, 0.0};
qvalue(<<"0.", Digits/binary>>) when byte_size(Digits) =< 3 -> fraction(Digits);
qvalue(_) -> error.

all_zeros(Zeros) ->
    case [C || <<C>> <= Zeros, C =/= $0] of
        [] -> {ok, 1.0};
        _ -> error
    end.

fraction(<<>>) ->
    {ok, 0.0};
fraction(Digits) ->
    case [C || <<C>> <= Digits, C < $0 orelse C > $9] of
        [] -> {ok, binary_to_integer(Digits) / math:pow(10, byte_size(Digits))};
        _ -> error
    end.

%%====================================================================
%% Apply
%%====================================================================

-spec apply_codec(module(), boolean(), boolean(), boolean(), livery_resp:resp()) ->
    livery_resp:resp().
apply_codec(Codec, HasVary, HasStrong, HasCL, #livery_resp{body = {full, Body}} = Resp) ->
    apply_full(Codec, Body, HasVary, HasStrong, HasCL, Resp);
apply_codec(Codec, HasVary, HasStrong, HasCL, #livery_resp{body = {chunked, Producer}} = Resp) ->
    apply_chunked(Codec, Producer, HasVary, HasStrong, HasCL, Resp).

-spec apply_full(
    module(), iodata(), boolean(), boolean(), boolean(), livery_resp:resp()
) -> livery_resp:resp().
apply_full(
    Codec,
    Body,
    HasVary,
    HasStrongEtag,
    HasCL,
    #livery_resp{headers = Hs0, trailers = Trailers} = Resp
) ->
    Comp = to_binary(Codec:compress(Body)),
    Hs1 = coded_headers(Codec, Hs0, HasVary, HasStrongEtag, HasCL),
    Hs2 =
        case Trailers of
            undefined -> [{<<"content-length">>, integer_to_binary(byte_size(Comp))} | Hs1];
            _ -> Hs1
        end,
    Resp#livery_resp{headers = Hs2, body = {full, Comp}}.

-spec to_binary(iodata()) -> binary().
to_binary(B) when is_binary(B) -> B;
to_binary(Io) -> iolist_to_binary(Io).

-spec apply_chunked(
    module(),
    fun((term()) -> ok | {error, term()}),
    boolean(),
    boolean(),
    boolean(),
    livery_resp:resp()
) -> livery_resp:resp().
apply_chunked(Codec, Producer, HasVary, HasStrongEtag, HasCL, #livery_resp{headers = Hs0} = Resp) ->
    Wrapped = fun(Emit) -> stream(Codec, Producer, Emit) end,
    Hs1 = coded_headers(Codec, Hs0, HasVary, HasStrongEtag, HasCL),
    Resp#livery_resp{headers = Hs1, body = {chunked, Wrapped}}.

-spec coded_headers(module(), [{binary(), binary()}], boolean(), boolean(), boolean()) ->
    [{binary(), binary()}].
coded_headers(Codec, Hs0, HasVary, HasStrongEtag, HasCL) ->
    Hs1 = rewrite_headers(Hs0, HasStrongEtag, HasCL),
    add_vary_header(HasVary, [{<<"content-encoding">>, Codec:name()} | Hs1]).

%% RFC 9110 8.8.1: a strong validator changes with the representation
%% data, which the coding just changed. Drop any old Content-Length so
%% the compressed length replaces it cleanly.
-spec rewrite_headers([{binary(), binary()}], boolean(), boolean()) -> [{binary(), binary()}].
rewrite_headers(Hs, false, false) ->
    Hs;
rewrite_headers(Hs, HasStrongEtag, HasCL) ->
    rewrite_headers_loop(Hs, HasStrongEtag, HasCL).

-spec rewrite_headers_loop([{binary(), binary()}], boolean(), boolean()) ->
    [{binary(), binary()}].
rewrite_headers_loop([], _HasStrong, _HasCL) ->
    [];
rewrite_headers_loop([{<<"content-length">>, _} | Rest], HasStrong, true) ->
    rewrite_headers_loop(Rest, HasStrong, true);
rewrite_headers_loop([{<<"etag">>, V} | Rest], true, HasCL) ->
    case to_binary(V) of
        <<$", _/binary>> = Strong ->
            [{<<"etag">>, <<"W/", Strong/binary>>} | rewrite_headers_loop(Rest, true, HasCL)];
        _ ->
            [{<<"etag">>, V} | rewrite_headers_loop(Rest, true, HasCL)]
    end;
rewrite_headers_loop([H | Rest], HasStrong, HasCL) ->
    [H | rewrite_headers_loop(Rest, HasStrong, HasCL)].

-spec maybe_add_vary(boolean(), livery_resp:resp()) -> livery_resp:resp().
maybe_add_vary(true, Resp) ->
    Resp;
maybe_add_vary(false, #livery_resp{headers = Hs} = Resp) ->
    Resp#livery_resp{headers = [{<<"vary">>, <<"Accept-Encoding">>} | Hs]}.

-spec add_vary_header(boolean(), [{binary(), binary()}]) -> [{binary(), binary()}].
add_vary_header(true, Hs) -> Hs;
add_vary_header(false, Hs) -> [{<<"vary">>, <<"Accept-Encoding">>} | Hs].

-spec stream(
    module(),
    fun((term()) -> ok | {error, term()}),
    fun((term()) -> ok | {error, term()})
) -> ok | {error, term()}.
stream(Codec, Producer, Emit) ->
    Ctx = Codec:stream_init(),
    EmitC = fun(Chunk) -> emit_compressed(Codec:stream_update(Ctx, Chunk), Emit) end,
    try Producer(EmitC) of
        {error, _} = Err -> Err;
        _Ok -> emit_compressed(Codec:stream_finish(Ctx), Emit)
    after
        Codec:stream_close(Ctx)
    end.

-spec emit_compressed(iodata(), fun((term()) -> ok | {error, term()})) ->
    ok | {error, term()}.
emit_compressed(Out, Emit) ->
    case iolist_size(Out) of
        0 -> ok;
        _ -> Emit(Out)
    end.

%%====================================================================
%% Vary
%%====================================================================

-spec split_tokens(binary()) -> [binary()].
split_tokens(Value) ->
    [livery_ascii:normalize_token(P) || P <- binary:split(Value, <<",">>, [global])].

%%====================================================================
%% Config helpers
%%====================================================================

-spec codecs(map() | undefined) -> [module()].
codecs(#{codecs := Codecs}) -> Codecs;
codecs(_) -> livery_codec:registered().

-spec min_size(map() | undefined) -> non_neg_integer().
min_size(#{min_size := Min}) -> Min;
min_size(_) -> ?DEFAULT_MIN_SIZE.
