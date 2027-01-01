-module(livery_codec_zlib).
-moduledoc """
Shared OTP `zlib` backend for the gzip and deflate codecs.

Both one-shot (`compress/2`) and streaming (`stream_init/1`,
`stream_update/2`, `stream_finish/1`, `stream_close/1`) operations live
here once. One-shot compression sizes `windowBits` (11..15) and
`memLevel` (`windowBits - 7`) to the payload length because DEFLATE
cannot reference bytes further back than the input plus zlib's 262-byte
lookahead (RFC 1950 section 2.2, RFC 1951, RFC 1952); bodies of 16 KiB
or more use OTP's full-window `zlib:gzip/1` / `zlib:compress/1`.
Streaming contexts use a full 32 KiB window and sync-flush each chunk so
producers emit immediately.
""".

-export([compress/2, stream_init/1, stream_update/2, stream_finish/1, stream_close/1]).

-define(MIN_LOOKAHEAD, 262).
-define(GZIP_OFFSET, 16).
-define(MAX_WINDOW_BITS, 15).
-define(MEM_LEVEL_OFFSET, 7).

-doc "One-shot compression of a complete body with window sized to the input.".
-spec compress(gzip | deflate, iodata()) -> binary().
compress(Format, Data) ->
    case window_bits(data_size(Data)) of
        ?MAX_WINDOW_BITS ->
            compress_full(Format, Data);
        Bits ->
            compress_sized(Format, Bits, Data)
    end.

-doc "Open a deflate stream with the given zlib WindowBits.".
-spec stream_init(integer()) -> zlib:zstream().
stream_init(WindowBits) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, default, deflated, WindowBits, 8, default),
    Z.

-doc "Compress a chunk and flush, returning the bytes emittable now.".
-spec stream_update(zlib:zstream(), iodata()) -> iodata().
stream_update(Z, Data) ->
    zlib:deflate(Z, Data, sync).

-doc "Return the trailing bytes that finalize the stream.".
-spec stream_finish(zlib:zstream()) -> iodata().
stream_finish(Z) ->
    zlib:deflate(Z, <<>>, finish).

-doc "Release the stream. Frees the underlying zlib resource.".
-spec stream_close(zlib:zstream()) -> ok.
stream_close(Z) ->
    zlib:close(Z),
    ok.

-spec compress_full(gzip | deflate, iodata()) -> binary().
compress_full(gzip, Data) -> zlib:gzip(Data);
compress_full(deflate, Data) -> zlib:compress(Data).

-spec compress_sized(gzip | deflate, 11..14, iodata()) -> binary().
compress_sized(Format, Bits, Data) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(
            Z, default, deflated, wrapper_bits(Format, Bits), Bits - ?MEM_LEVEL_OFFSET, default
        ),
        iolist_to_binary(zlib:deflate(Z, Data, finish))
    after
        zlib:close(Z)
    end.

-spec wrapper_bits(gzip | deflate, 11..14) -> integer().
wrapper_bits(gzip, Bits) -> ?GZIP_OFFSET + Bits;
wrapper_bits(deflate, Bits) -> Bits.

-spec window_bits(non_neg_integer()) -> 11..15.
window_bits(Size) when Size + ?MIN_LOOKAHEAD =< 2048 -> 11;
window_bits(Size) when Size + ?MIN_LOOKAHEAD =< 4096 -> 12;
window_bits(Size) when Size + ?MIN_LOOKAHEAD =< 8192 -> 13;
window_bits(Size) when Size + ?MIN_LOOKAHEAD =< 16384 -> 14;
window_bits(_Size) -> ?MAX_WINDOW_BITS.

-spec data_size(iodata()) -> non_neg_integer().
data_size(Bin) when is_binary(Bin) -> byte_size(Bin);
data_size(Io) -> iolist_size(Io).
