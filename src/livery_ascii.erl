-module(livery_ascii).
-moduledoc """
Internal ASCII string helpers for HTTP tokens, header names, and values.

HTTP field names, media types, content codings, and whitespace around
tokens (RFC 9110 sections 5.1, 5.6.2, and 5.6.3) are ASCII. Using
byte-level checks avoids OTP's Unicode grapheme cluster traversal in
`string:trim/1` and `string:lowercase/1`, and returns the input binary
unchanged when it is already normalized.

You do not call this module directly.
""".

-export([
    lowercase/1,
    trim/1,
    normalize_token/1,
    media_type/1
]).

-doc "ASCII-lowercase a binary, returning it unchanged when already lowercase.".
-spec lowercase(binary()) -> binary().
lowercase(Bin) when is_binary(Bin) ->
    case has_upper(Bin) of
        false -> Bin;
        true -> <<<<(lower_byte(C))>> || <<C>> <= Bin>>
    end.

-doc "Strip leading and trailing ASCII whitespace (SP, HTAB, CR, LF).".
-spec trim(binary()) -> binary().
trim(Bin) when is_binary(Bin) ->
    trim_trailing(trim_leading(Bin)).

-doc "Trim ASCII whitespace and ASCII-lowercase a token.".
-spec normalize_token(binary()) -> binary().
normalize_token(Bin) when is_binary(Bin) ->
    lowercase(trim(Bin)).

-doc """
Extract the normalized media type from a `Content-Type` header value.

Drops any `; params` suffix before trimming and lowercasing, so the
parameter tail is not scanned.
""".
-spec media_type(binary()) -> binary().
media_type(Value) when is_binary(Value) ->
    Main =
        case binary:split(Value, <<";">>) of
            [M, _] -> M;
            [M] -> M
        end,
    lowercase(trim(Main)).

%%====================================================================
%% Internals
%%====================================================================

-spec has_upper(binary()) -> boolean().
has_upper(<<>>) -> false;
has_upper(<<C, _Rest/binary>>) when C >= $A, C =< $Z -> true;
has_upper(<<_, Rest/binary>>) -> has_upper(Rest).

-spec lower_byte(byte()) -> byte().
lower_byte(C) when C >= $A, C =< $Z -> C + 32;
lower_byte(C) -> C.

-spec trim_leading(binary()) -> binary().
trim_leading(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
    trim_leading(Rest);
trim_leading(Bin) ->
    Bin.

-spec trim_trailing(binary()) -> binary().
trim_trailing(<<>>) ->
    <<>>;
trim_trailing(Bin) ->
    trim_trailing(Bin, byte_size(Bin)).

-spec trim_trailing(binary(), non_neg_integer()) -> binary().
trim_trailing(_Bin, 0) ->
    <<>>;
trim_trailing(Bin, Len) ->
    case binary:at(Bin, Len - 1) of
        C when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n ->
            trim_trailing(Bin, Len - 1);
        _ when Len =:= byte_size(Bin) ->
            Bin;
        _ ->
            binary:part(Bin, 0, Len)
    end.
