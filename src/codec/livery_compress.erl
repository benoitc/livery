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

-export([call/3]).

-define(DEFAULT_MIN_SIZE, 1024).
-define(DEFAULT_TYPES, [
    <<"text/">>,
    <<"application/json">>,
    <<"application/javascript">>,
    <<"application/xml">>,
    <<"application/xhtml+xml">>,
    <<"image/svg+xml">>,
    <<"application/wasm">>,
    <<"application/x-ndjson">>
]).

-doc "Compress the downstream response when the client accepts a codec.".
-spec call(livery_req:req(), livery_middleware:next(), map() | undefined) ->
    livery_resp:resp().
call(Req, Next, State) ->
    Resp = Next(Req),
    case eligible(Resp, State) of
        false ->
            Resp;
        true ->
            Resp1 = append_vary(<<"Accept-Encoding">>, <<"accept-encoding">>, Resp),
            Accept = livery_req:header(<<"accept-encoding">>, Req, <<>>),
            case choose(Accept, codecs(State)) of
                identity ->
                    Resp1;
                {ok, Codec} ->
                    apply_codec(Codec, Resp1);
                not_acceptable ->
                    append_vary(
                        <<"Accept-Encoding">>,
                        <<"accept-encoding">>,
                        livery_resp:text(406, <<"not acceptable">>)
                    )
            end
    end.

%%====================================================================
%% Eligibility
%%====================================================================

-spec eligible(livery_resp:resp(), map() | undefined) -> boolean().
eligible(Resp, State) ->
    not has_content_encoding(Resp) andalso
        body_eligible(livery_resp:body(Resp), State) andalso
        type_compressible(Resp, State).

-spec has_content_encoding(livery_resp:resp()) -> boolean().
has_content_encoding(Resp) ->
    lists:keymember(<<"content-encoding">>, 1, livery_resp:headers(Resp)).

-spec body_eligible(livery_resp:body(), map() | undefined) -> boolean().
body_eligible({full, Body}, State) ->
    iolist_size(Body) >= min_size(State);
body_eligible({chunked, _Producer}, _State) ->
    true;
body_eligible(_Other, _State) ->
    false.

-spec type_compressible(livery_resp:resp(), map() | undefined) -> boolean().
type_compressible(Resp, State) ->
    case content_type(Resp) of
        undefined ->
            false;
        Value ->
            Norm = livery_ascii:media_type(Value),
            lists:any(
                fun(Prefix) -> is_prefix(Prefix, Norm) end,
                types(State)
            )
    end.

-spec content_type(livery_resp:resp()) -> binary() | undefined.
content_type(Resp) ->
    case lists:keyfind(<<"content-type">>, 1, livery_resp:headers(Resp)) of
        {_, Value} -> Value;
        false -> undefined
    end.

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
    case binary:match(Accept, [<<",">>, <<";">>]) of
        nomatch -> choose_single(livery_ascii:normalize_token(Accept), Codecs);
        _ -> choose_q(Accept, Codecs)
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

-spec apply_codec(module(), livery_resp:resp()) -> livery_resp:resp().
apply_codec(Codec, Resp) ->
    case livery_resp:body(Resp) of
        {full, Body} -> apply_full(Codec, Body, Resp);
        {chunked, Producer} -> apply_chunked(Codec, Producer, Resp)
    end.

-spec apply_full(module(), iodata(), livery_resp:resp()) -> livery_resp:resp().
apply_full(Codec, Body, Resp) ->
    Comp = to_binary(Codec:compress(Body)),
    R1 = livery_resp:with_body({full, Comp}, weaken_etag(Resp)),
    R2 = livery_resp:with_header(<<"content-encoding">>, Codec:name(), R1),
    case livery_resp:trailers(Resp) of
        undefined ->
            livery_resp:with_header(
                <<"content-length">>, integer_to_binary(byte_size(Comp)), R2
            );
        _Trailers ->
            livery_resp:delete_header(<<"content-length">>, R2)
    end.

-spec to_binary(iodata()) -> binary().
to_binary(B) when is_binary(B) -> B;
to_binary(Io) -> iolist_to_binary(Io).

-spec apply_chunked(
    module(), fun((term()) -> ok | {error, term()}), livery_resp:resp()
) -> livery_resp:resp().
apply_chunked(Codec, Producer, Resp) ->
    Wrapped = fun(Emit) -> stream(Codec, Producer, Emit) end,
    R1 = livery_resp:with_body({chunked, Wrapped}, weaken_etag(Resp)),
    R2 = livery_resp:with_header(<<"content-encoding">>, Codec:name(), R1),
    livery_resp:delete_header(<<"content-length">>, R2).

%% RFC 9110 8.8.1: a strong validator changes with the representation
%% data, which the coding just changed.
-spec weaken_etag(livery_resp:resp()) -> livery_resp:resp().
weaken_etag(Resp) ->
    case [iolist_to_binary(V) || {<<"etag">>, V} <- livery_resp:headers(Resp)] of
        [<<$", _/binary>> = Strong] ->
            livery_resp:with_header(<<"etag">>, <<"W/", Strong/binary>>, Resp);
        _ ->
            Resp
    end.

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

-spec append_vary(binary(), binary(), livery_resp:resp()) -> livery_resp:resp().
append_vary(Token, LToken, Resp) ->
    case vary_present(LToken, livery_resp:headers(Resp)) of
        true -> Resp;
        false -> livery_resp:append_header(<<"vary">>, Token, Resp)
    end.

-spec vary_present(binary(), [{binary(), binary()}]) -> boolean().
vary_present(_LToken, []) ->
    false;
vary_present(LToken, [{<<"vary">>, Value} | Rest]) ->
    lists:member(LToken, split_tokens(Value)) orelse vary_present(LToken, Rest);
vary_present(LToken, [_ | Rest]) ->
    vary_present(LToken, Rest).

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

-spec types(map() | undefined) -> [binary()].
types(#{types := Types}) -> Types;
types(_) -> ?DEFAULT_TYPES.
