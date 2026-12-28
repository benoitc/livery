-module(livery_security_headers).
-moduledoc """
Security-headers middleware.

Decorates responses with baseline hardening headers. Configure it as a
stack entry `{livery_security_headers, Config}` where every `Config`
key is optional and a value of `false` disables that header:

- `content_type_options`: `true` (default) sends
  `X-Content-Type-Options: nosniff`.
- `frame_options`: header value, default `<<"DENY">>`.
- `referrer_policy`: header value, default `<<"no-referrer">>`.
- `csp`: `Content-Security-Policy` value, default `false` (off): a
  wrong policy breaks apps, so it is opt-in.
- `hsts`: `#{max_age => Secs, include_subdomains => boolean(),
  preload => boolean()}` (defaults `31536000`, `true`, `false`), or
  `false`. `Strict-Transport-Security` is only emitted on secure
  (HTTPS / TLS) requests; on plain HTTP it is meaningless and skipped.

Each header is set only when the handler did not already set it, so a
handler can override any of them per response.
""".
-behaviour(livery_middleware).

-export([call/3]).

-define(DEFAULT_HSTS_HEADER, <<"max-age=31536000; includeSubDomains">>).

-doc "Add the configured security headers to the downstream response.".
-spec call(livery_req:req(), livery_middleware:next(), map() | undefined) ->
    livery_resp:resp().
call(Req, Next, State) ->
    Resp0 = Next(Req),
    Resp1 = maybe_set(<<"x-content-type-options">>, content_type_value(State), Resp0),
    Resp2 = maybe_set(<<"x-frame-options">>, opt(frame_options, State, <<"DENY">>), Resp1),
    Resp3 = maybe_set(<<"referrer-policy">>, opt(referrer_policy, State, <<"no-referrer">>), Resp2),
    Resp4 = maybe_set(<<"content-security-policy">>, opt(csp, State, false), Resp3),
    maybe_set(<<"strict-transport-security">>, hsts_value(Req, State), Resp4).

%%====================================================================
%% Header application
%%====================================================================

-spec maybe_set(binary(), false | binary(), livery_resp:resp()) ->
    livery_resp:resp().
maybe_set(_Name, false, Resp) ->
    Resp;
maybe_set(Name, Value, Resp) when is_binary(Value) ->
    case lists:keymember(Name, 1, livery_resp:headers(Resp)) of
        true -> Resp;
        false -> livery_resp:with_header(Name, Value, Resp)
    end.

-spec content_type_value(map() | undefined) -> false | binary().
content_type_value(#{content_type_options := false}) -> false;
content_type_value(_) -> <<"nosniff">>.

-spec opt(atom(), map() | undefined, term()) -> term().
opt(Key, State, Default) when is_map(State) ->
    maps:get(Key, State, Default);
opt(_Key, _State, Default) ->
    Default.

-spec hsts_value(livery_req:req(), map() | undefined) -> false | binary().
hsts_value(_Req, #{hsts := false}) ->
    false;
hsts_value(Req, State) ->
    case secure(Req) of
        false ->
            false;
        true ->
            case State of
                #{hsts := Opts} when is_map(Opts), map_size(Opts) > 0 ->
                    build_hsts(Opts);
                _ ->
                    ?DEFAULT_HSTS_HEADER
            end
    end.

-spec secure(livery_req:req()) -> boolean().
secure(Req) ->
    livery_req:scheme(Req) =:= <<"https">> orelse
        livery_req:tls(Req) =/= undefined.

-spec build_hsts(map()) -> binary().
build_hsts(Opts) ->
    Max = maps:get(max_age, Opts, 31536000),
    Base = <<"max-age=", (integer_to_binary(Max))/binary>>,
    WithSub =
        case maps:get(include_subdomains, Opts, true) of
            true -> <<Base/binary, "; includeSubDomains">>;
            false -> Base
        end,
    case maps:get(preload, Opts, false) of
        true -> <<WithSub/binary, "; preload">>;
        false -> WithSub
    end.
