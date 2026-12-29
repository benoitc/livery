-module(livery).
-moduledoc """
Public Livery facade.

Holds the user-visible API for service lifecycle plus the shared
response-emission walker that every adapter calls back into.
""".

-include("livery.hrl").

-export([
    start_listener/2,
    stop_listener/1,
    start_service/1,
    stop_service/1,
    drain/1,
    drain/2,
    which_listeners/1,
    router_handler/1,
    router_handler/2,
    dispatch/3,
    emit/3
]).

%%====================================================================
%% Service lifecycle
%%====================================================================

-doc """
Start a single-protocol listener. Useful for serving over just
one wire; for multi-protocol services with Alt-Svc, use
`start_service/1`.

`Name` selects the adapter (`livery_h1`, `livery_h2`, or
`livery_h3`), or `livery_h1h2` for one TLS port serving HTTP/2 and
HTTP/1.1 by ALPN. `Opts` is that module's `listen_opts()` map.
""".
-spec start_listener(atom(), map()) -> {ok, term()} | {error, term()}.
start_listener(livery_h1, Opts) -> livery_h1:start(Opts);
start_listener(livery_h2, Opts) -> livery_h2:start(Opts);
start_listener(livery_h3, Opts) -> livery_h3:start(Opts);
start_listener(livery_h1h2, Opts) -> livery_h1h2:start(Opts);
start_listener(_Name, _Opts) -> {error, unknown_adapter}.

-doc "Stop a single-protocol listener by adapter and handle.".
-spec stop_listener(
    {livery_h1, livery_h1:listener()}
    | {livery_h2, livery_h2:listener()}
    | {livery_h3, livery_h3:listener()}
    | {livery_h1h2, livery_h1h2:listener()}
    | term()
) -> ok | {error, term()}.
stop_listener({livery_h1, Ref}) -> livery_h1:stop(Ref);
stop_listener({livery_h2, Ref}) -> livery_h2:stop(Ref);
stop_listener({livery_h3, Ref}) -> livery_h3:stop(Ref);
stop_listener({livery_h1h2, Ref}) -> livery_h1h2:stop(Ref);
stop_listener(_) -> {error, unknown_listener}.

-doc """
Start the full service: H3 on UDP, H2 on TLS, H1 on TCP, sharing
one middleware stack and handler, optionally advertising Alt-Svc
on H1 and H2 responses.

See `livery_service:start_link/1` for the opts shape.
""".
-spec start_service(livery_service:service_opts()) ->
    {ok, pid()} | {error, term()}.
start_service(Opts) ->
    livery_service:start_link(Opts).

-doc "Stop a running service by pid (immediate; cuts off in-flight).".
-spec stop_service(pid()) -> ok.
stop_service(Pid) when is_pid(Pid) ->
    livery_service:stop(Pid).

-doc "Gracefully drain and stop a service. See `livery_drain:drain/1`.".
-spec drain(pid()) -> ok | {error, timeout}.
drain(Pid) when is_pid(Pid) ->
    livery_drain:drain(Pid).

-doc """
Gracefully drain and stop a service: stop accepting new
connections, wait up to the timeout for in-flight requests to
finish, then stop. See `livery_drain:drain/2`.
""".
-spec drain(pid(), livery_drain:opts()) -> ok | {error, timeout}.
drain(Pid, Opts) when is_pid(Pid) ->
    livery_drain:drain(Pid, Opts).

-doc """
List the bound ports of a running service, keyed by protocol.

Returns a map containing only the protocols that were configured.
""".
-spec which_listeners(pid()) -> #{h1 | h2 | h3 => [inet:port_number()]}.
which_listeners(Pid) when is_pid(Pid) ->
    livery_service:which_listeners(Pid).

%%====================================================================
%% Router dispatch
%%====================================================================

-doc """
Turn a compiled router into a request handler.

Returns a `fun((livery_req:req()) -> livery_resp:resp())` that
matches the request's method and path against `Router`, sets the
captured path parameters as bindings, and invokes the matched
route handler. Unmatched paths get `404`; a path that exists for a
different method gets `405` with an `Allow` header.

Pass the result as the `handler` for a listener, or give the
router directly to `start_service/1` (which calls this for you).
""".
-spec router_handler(livery_router:router()) ->
    fun((livery_req:req()) -> livery_resp:resp()).
router_handler(Router) ->
    router_handler(Router, #{}).

-doc """
`router_handler/1` with fallbacks.

`Opts` may set `not_found => fun((Req) -> Resp)` and
`method_not_allowed => fun((Req, [Method]) -> Resp)` to override the
default `404`/`405` responses.
""".
-spec router_handler(livery_router:router(), map()) ->
    fun((livery_req:req()) -> livery_resp:resp()).
router_handler(Router, Opts) ->
    CompiledRouter = compile_route_middleware(Router),
    NotFound = maps:get(not_found, Opts, fun default_not_found/1),
    NotAllowed = maps:get(
        method_not_allowed,
        Opts,
        fun default_method_not_allowed/2
    ),
    fun(Req) ->
        Method = livery_req:method(Req),
        Path = livery_req:path(Req),
        case livery_router:match(Method, Path, CompiledRouter) of
            {ok, Handler, Bindings, undefined} ->
                call_route_handler(Handler, maybe_set_bindings(Bindings, Req));
            {ok, Handler, Bindings, Meta} ->
                Req1 = maybe_set_bindings(Bindings, Req),
                %% A route may carry its own middleware stack under
                %% `Meta`'s `middleware' key; it runs inside any
                %% service-level stack, just for this route.
                dispatch(route_stack(Meta), Handler, Req1);
            {error, not_found} ->
                NotFound(Req);
            {error, {method_not_allowed, Methods}} ->
                NotAllowed(Req, Methods)
        end
    end.

-spec compile_route_middleware(livery_router:router()) -> livery_router:router().
compile_route_middleware(Router) ->
    Routes = livery_router:routes(Router),
    case lists:any(fun route_has_middleware/1, Routes) of
        false ->
            Router;
        true ->
            livery_router:compile([precompile_route(R) || R <- Routes])
    end.

-spec route_has_middleware(livery_router:route()) -> boolean().
route_has_middleware({_Method, _Pattern, _Handler, #{middleware := [_ | _]}}) ->
    true;
route_has_middleware(_) ->
    false.

-spec precompile_route(livery_router:route()) -> livery_router:route().
precompile_route({Method, Pattern, Handler, #{middleware := [_ | _] = Stack}}) ->
    {Method, Pattern, livery_middleware:compile(Stack, Handler), undefined};
precompile_route({Method, Pattern, Handler, _Meta}) ->
    {Method, Pattern, Handler, undefined}.

-spec call_route_handler(livery_middleware:handler(), livery_req:req()) -> livery_resp:resp().
call_route_handler(Fun, Req) when is_function(Fun, 1) ->
    Fun(Req);
call_route_handler({Mod, Fun}, Req) ->
    Mod:Fun(Req).

-spec maybe_set_bindings(#{binary() => binary()}, livery_req:req()) -> livery_req:req().
maybe_set_bindings(Bindings, #livery_req{bindings = Existing} = Req) when
    map_size(Bindings) =:= 0, map_size(Existing) =:= 0
->
    Req;
maybe_set_bindings(Bindings, Req) ->
    livery_req:set_bindings(Bindings, Req).

-spec route_stack(term()) -> livery_middleware:stack().
route_stack(undefined) ->
    [];
route_stack(Meta) when is_map(Meta) ->
    maps:get(middleware, Meta, []);
route_stack(_Meta) ->
    [].

-spec default_not_found(livery_req:req()) -> livery_resp:resp().
default_not_found(_Req) ->
    livery_resp:text(404, <<"not found">>).

-spec default_method_not_allowed(
    livery_req:req(),
    [binary() | '_']
) -> livery_resp:resp().
default_method_not_allowed(_Req, Methods) ->
    Allow = [M || M <- Methods, M =/= '_'],
    Resp = livery_resp:text(405, <<"method not allowed">>),
    livery_resp:with_header(
        <<"allow">>,
        iolist_to_binary(lists:join(<<", ">>, Allow)),
        Resp
    ).

%%====================================================================
%% Dispatch and emit
%%====================================================================

-doc """
Run a middleware stack and handler against a request value.

Pure dispatch: returns the `#livery_resp{}` value produced by the
pipeline. Adapters generally invoke this from a per-request process
and then call `emit/3` to write the response back to the wire.
""".
-spec dispatch(
    livery_middleware:stack(),
    livery_middleware:handler(),
    livery_req:req()
) -> livery_resp:resp().
dispatch(Stack, Handler, Req) ->
    livery_middleware:run(Stack, Handler, Req).

-doc """
Walk a response body variant and drive the adapter callbacks.

Called once a handler has returned. The walker emits status and
headers, then iterates the body variant (`full`, `chunked`, `sse`,
`file`, `empty`, or `upgrade`) into `Adapter:send_headers/4`,
`Adapter:send_data/3`, and `Adapter:send_trailers/2`. Errors from
the adapter are propagated by stopping the walk and returning the
error tuple.

A `{file, Path, Range}` body is streamed from the filesystem in
64 KiB chunks. `Content-Length` is set from the resolved segment
(unless the handler already set it); a byte range adds a
`Content-Range` header. A missing file emits `404`, an
unsatisfiable range emits `416`.
""".
-spec emit(module(), livery_adapter:stream(), livery_resp:resp()) ->
    ok | {error, term()}.
emit(Adapter, Stream, #livery_resp{
    status = Status,
    headers = Headers,
    body = Body,
    trailers = Trailers,
    early_response_drain = Drain
}) ->
    emit_body(Adapter, Stream, Status, Headers, Body, Trailers, drain_opts(Drain)).

%% Stream-terminating send-opts carrying any per-response early-response
%% drain budget. `default' returns a literal map (no allocation on the
%% common path).
drain_opts(default) -> #{end_stream => true};
drain_opts(Drain) -> #{end_stream => true, early_response_drain => Drain}.

emit_body(_Adapter, _Stream, _Status, _Hs, taken_over, _Trailers, _EndOpts) ->
    %% Stream/socket was handed off (e.g. via livery_ws:upgrade/3).
    %% The adapter no longer owns it; nothing more to emit.
    ok;
emit_body(Adapter, Stream, Status, Hs, empty, _Trailers, EndOpts) ->
    send_headers(Adapter, Stream, Status, Hs, EndOpts);
emit_body(Adapter, Stream, Status, Hs, {full, <<>>}, Trailers, EndOpts) ->
    send_empty(Adapter, Stream, Status, Hs, Trailers, EndOpts);
emit_body(Adapter, Stream, Status, Hs, {full, IoData}, Trailers, EndOpts) when
    is_binary(IoData)
->
    emit_full_nonempty(Adapter, Stream, Status, Hs, IoData, Trailers, EndOpts);
emit_body(Adapter, Stream, Status, Hs, {full, IoData}, Trailers, EndOpts) ->
    case iolist_size(IoData) of
        0 ->
            send_empty(Adapter, Stream, Status, Hs, Trailers, EndOpts);
        _ ->
            emit_full_nonempty(Adapter, Stream, Status, Hs, IoData, Trailers, EndOpts)
    end;
emit_body(Adapter, Stream, Status, Hs, {chunked, Producer}, Trailers, _EndOpts) ->
    case send_headers(Adapter, Stream, Status, Hs, #{end_stream => false}) of
        ok ->
            Emit = fun(Chunk) ->
                Adapter:send_data(Stream, Chunk, #{end_stream => false})
            end,
            finish_stream(Adapter, Stream, Producer(Emit), Trailers);
        Other ->
            Other
    end;
emit_body(Adapter, Stream, Status, Hs, {sse, Producer}, Trailers, _EndOpts) ->
    case send_headers(Adapter, Stream, Status, Hs, #{end_stream => false}) of
        ok ->
            Emit = fun(Event) ->
                Adapter:send_data(
                    Stream,
                    sse_frame(Event),
                    #{end_stream => false}
                )
            end,
            finish_stream(Adapter, Stream, Producer(Emit), Trailers);
        Other ->
            Other
    end;
emit_body(Adapter, Stream, _Status, Hs, {deferred, Resolver}, _Trailers, _EndOpts) ->
    %% The resolver runs here, in the worker, before any header write,
    %% so it can still choose the status and body shape. The outer Hs
    %% carries any headers added by wrapping middleware; the decision
    %% wins on a name conflict.
    Resolved = livery_resp:resolve_deferred(Hs, Resolver()),
    emit(Adapter, Stream, Resolved);
emit_body(Adapter, Stream, Status, Hs, {file, Path, Range}, Trailers, _EndOpts) ->
    emit_file(Adapter, Stream, Status, Hs, Path, Range, Trailers);
emit_body(Adapter, Stream, _Status, _Hs, {upgrade, _Kind, _State}, _Trailers, _EndOpts) ->
    %% Upgrades are handled at the adapter level (livery_ws, livery_wt).
    reset(Adapter, Stream, upgrade_not_handled_at_emit),
    {error, not_implemented}.

%% A non-empty full response: coalesce into one adapter call when the
%% adapter supports `send_full/5' and no trailers follow.
emit_full_nonempty(Adapter, Stream, Status, Hs, IoData, undefined, EndOpts) ->
    case erlang:function_exported(Adapter, send_full, 5) of
        true ->
            send_full(Adapter, Stream, Status, Hs, IoData, EndOpts);
        false ->
            emit_full_granular(Adapter, Stream, Status, Hs, IoData, undefined)
    end;
emit_full_nonempty(Adapter, Stream, Status, Hs, IoData, Trailers, _EndOpts) ->
    emit_full_granular(Adapter, Stream, Status, Hs, IoData, Trailers).

%% A response without body bytes: the headers end the stream, unless
%% trailers follow them.
send_empty(Adapter, Stream, Status, Hs, undefined, EndOpts) ->
    send_headers(Adapter, Stream, Status, Hs, EndOpts);
send_empty(Adapter, Stream, Status, Hs, Trailers, _EndOpts) ->
    case send_headers(Adapter, Stream, Status, Hs, #{end_stream => false}) of
        ok -> emit_trailers(Adapter, Stream, Trailers);
        Other -> Other
    end.

%% A file response: the part of the file the range asks for, or 404, 416,
%% or a reset when the file cannot be read.
emit_file(Adapter, Stream, Status, Hs, Path, Range, Trailers) ->
    case file_segment(Path, Range) of
        {error, enoent} ->
            send_headers(Adapter, Stream, 404, [], #{end_stream => true});
        {error, {range_not_satisfiable, Size}} ->
            range_not_satisfiable(Adapter, Stream, Size);
        {error, Reason} ->
            reset(Adapter, Stream, Reason),
            {error, Reason};
        {ok, Offset, 0, FileSize} ->
            {Status1, Hs1} = file_headers(Status, Hs, Offset, 0, FileSize, Range),
            send_empty(Adapter, Stream, Status1, Hs1, Trailers, #{end_stream => true});
        {ok, Offset, Length, FileSize} ->
            {Status1, Hs1} = file_headers(Status, Hs, Offset, Length, FileSize, Range),
            case send_headers(Adapter, Stream, Status1, Hs1, #{end_stream => false}) of
                ok -> stream_file(Adapter, Stream, Path, Offset, Length, Trailers);
                Other -> Other
            end
    end.

%% The first write of a response. The worker notes it, so a crash from
%% here on resets the stream instead of answering 500 inside it.
send_headers(Adapter, Stream, Status, Hs, Opts) ->
    ok = livery_req_proc:response_started(),
    Adapter:send_headers(Stream, Status, Hs, Opts).

send_full(Adapter, Stream, Status, Hs, IoData, Opts) ->
    ok = livery_req_proc:response_started(),
    Adapter:send_full(Stream, Status, Hs, IoData, Opts).

-spec reset(module(), livery_adapter:stream(), term()) -> ok.
reset(Adapter, Stream, Reason) ->
    ok = livery_disconnect:local_reset(),
    _ = Adapter:reset(Stream, Reason),
    ok.

%% Granular full-body emit: separate headers then body, closing the
%% stream after the body unless trailers follow. Used when the adapter
%% does not export the coalesced `send_full/5'.
emit_full_granular(Adapter, Stream, Status, Hs, IoData, Trailers) ->
    case send_headers(Adapter, Stream, Status, Hs, #{end_stream => false}) of
        ok ->
            EndStream = Trailers =:= undefined,
            case Adapter:send_data(Stream, IoData, #{end_stream => EndStream}) of
                ok -> emit_trailers(Adapter, Stream, Trailers);
                Other -> Other
            end;
        Other ->
            Other
    end.

emit_trailers(_Adapter, _Stream, undefined) ->
    ok;
emit_trailers(Adapter, Stream, Trailers) when is_list(Trailers) ->
    Adapter:send_trailers(Stream, Trailers);
emit_trailers(Adapter, Stream, Fun) when is_function(Fun, 0) ->
    Adapter:send_trailers(Stream, Fun()).

%% Close a chunked/SSE stream once its producer returns. A producer
%% that reports a failed send (the client is gone) short-circuits the
%% terminal write and surfaces the error.
finish_stream(_Adapter, _Stream, {error, _} = Err, _Trailers) ->
    Err;
finish_stream(Adapter, Stream, _ProducerResult, Trailers) ->
    close_stream(Adapter, Stream, Trailers).

close_stream(Adapter, Stream, undefined) ->
    Adapter:send_data(Stream, <<>>, #{end_stream => true});
close_stream(Adapter, Stream, Trailers) ->
    emit_trailers(Adapter, Stream, Trailers).

%%====================================================================
%% File emission
%%====================================================================

-define(FILE_CHUNK_SIZE, 65536).

-type trailers() ::
    undefined
    | [{binary(), binary()}]
    | fun(() -> [{binary(), binary()}]).

%% RFC 9110 14.4: a 416 tells the client how long the file is.
range_not_satisfiable(Adapter, Stream, Size) ->
    Hs = [
        {<<"content-range">>, [<<"bytes */">>, integer_to_binary(Size)]},
        {<<"content-length">>, <<"0">>}
    ],
    send_headers(Adapter, Stream, 416, Hs, #{end_stream => true}).

-spec file_segment(
    file:name_all(),
    undefined | {non_neg_integer(), non_neg_integer() | eof}
) ->
    {ok, non_neg_integer(), non_neg_integer(), non_neg_integer()}
    | {error, enoent | not_a_regular_file | {range_not_satisfiable, non_neg_integer()}}.
file_segment(Path, Range) ->
    case filelib:is_regular(Path) of
        true ->
            resolve_range(Range, filelib:file_size(Path));
        false ->
            case filelib:is_file(Path) of
                true -> {error, not_a_regular_file};
                false -> {error, enoent}
            end
    end.

-spec resolve_range(
    undefined | {non_neg_integer(), non_neg_integer() | eof},
    non_neg_integer()
) ->
    {ok, non_neg_integer(), non_neg_integer(), non_neg_integer()}
    | {error, {range_not_satisfiable, non_neg_integer()}}.
resolve_range(undefined, Size) ->
    {ok, 0, Size, Size};
%% RFC 9110 14.1.2: a range is satisfiable only if it starts inside the
%% file, so never on an empty one.
resolve_range({Offset, eof}, Size) when
    is_integer(Offset), Offset >= 0, Offset < Size
->
    {ok, Offset, Size - Offset, Size};
resolve_range({Offset, Length}, Size) when
    is_integer(Offset),
    is_integer(Length),
    Offset >= 0,
    Length > 0,
    Offset < Size
->
    {ok, Offset, min(Length, Size - Offset), Size};
resolve_range(_Range, Size) ->
    {error, {range_not_satisfiable, Size}}.

-spec file_headers(
    100..599,
    [{binary(), iodata()}],
    non_neg_integer(),
    non_neg_integer(),
    non_neg_integer(),
    undefined | {non_neg_integer(), non_neg_integer() | eof}
) ->
    {100..599, [{binary(), iodata()}]}.
file_headers(Status, Hs, _Offset, Length, _FileSize, undefined) ->
    {Status, set_content_length(Hs, Length)};
file_headers(Status, Hs, _Offset, 0, _FileSize, _Range) ->
    {Status, set_content_length(Hs, 0)};
file_headers(Status, Hs, Offset, Length, FileSize, _Range) ->
    Hs1 = set_content_length(Hs, Length),
    Last = Offset + Length - 1,
    CR = iolist_to_binary([
        <<"bytes ">>,
        integer_to_binary(Offset),
        <<"-">>,
        integer_to_binary(Last),
        <<"/">>,
        integer_to_binary(FileSize)
    ]),
    {Status, [{<<"content-range">>, CR} | Hs1]}.

-spec set_content_length([{binary(), iodata()}], non_neg_integer()) ->
    [{binary(), iodata()}].
set_content_length(Hs, Length) ->
    case has_header(<<"content-length">>, Hs) of
        true -> Hs;
        false -> [{<<"content-length">>, integer_to_binary(Length)} | Hs]
    end.

-spec has_header(binary(), [{binary(), iodata()}]) -> boolean().
has_header(Name, Hs) ->
    Lower = livery_ascii:lowercase(Name),
    lists:any(fun({K, _}) -> livery_ascii:lowercase(K) =:= Lower end, Hs).

-spec stream_file(
    module(),
    livery_adapter:stream(),
    file:name_all(),
    non_neg_integer(),
    non_neg_integer(),
    trailers()
) -> ok | {error, term()}.
stream_file(Adapter, Stream, Path, Offset, Length, Trailers) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try
                {ok, _} = file:position(Fd, Offset),
                send_file_chunks(Adapter, Stream, Fd, Length, Trailers)
            after
                file:close(Fd)
            end;
        {error, Reason} ->
            reset(Adapter, Stream, Reason),
            {error, Reason}
    end.

-spec send_file_chunks(
    module(),
    livery_adapter:stream(),
    file:io_device(),
    non_neg_integer(),
    trailers()
) ->
    ok | {error, term()}.
send_file_chunks(Adapter, Stream, Fd, Remaining, Trailers) ->
    HasTrailers = Trailers =/= undefined,
    case file:read(Fd, min(Remaining, ?FILE_CHUNK_SIZE)) of
        eof ->
            close_stream(Adapter, Stream, Trailers);
        {ok, Data} ->
            Rest = Remaining - byte_size(Data),
            Last = Rest =< 0,
            EndStream = Last andalso not HasTrailers,
            case Adapter:send_data(Stream, Data, #{end_stream => EndStream}) of
                ok when Last andalso HasTrailers ->
                    emit_trailers(Adapter, Stream, Trailers);
                ok when Last ->
                    ok;
                ok ->
                    send_file_chunks(Adapter, Stream, Fd, Rest, Trailers);
                Other ->
                    Other
            end;
        {error, Reason} ->
            reset(Adapter, Stream, Reason),
            {error, Reason}
    end.

%%====================================================================
%% SSE framing (RFC text/event-stream)
%%====================================================================

-spec sse_frame(map() | {comment, iodata()} | iodata()) -> iodata().
sse_frame({comment, Text}) ->
    [[<<": ">>, L, <<"\n">>] || L <- lines(Text)];
sse_frame(#{data := Data} = E) ->
    [
        field(<<"event">>, single_line(maps:get(event, E, undefined))),
        field(<<"id">>, id(maps:get(id, E, undefined))),
        field(<<"retry">>, retry(maps:get(retry, E, undefined))),
        data_lines(Data),
        <<"\n">>
    ];
sse_frame(IoData) ->
    [data_lines(IoData), <<"\n">>].

field(_, undefined) -> [];
field(Name, Value) -> [Name, <<": ">>, Value, <<"\n">>].

%% Every line of `data' gets its own `data:' field: the client joins them
%% back with line feeds. CR LF, CR and LF all end a line in the format.
data_lines(Data) ->
    [[<<"data: ">>, L, <<"\n">>] || L <- lines(Data)].

lines(Data) ->
    binary:split(iolist_to_binary(to_iodata(Data)), [<<"\r\n">>, <<"\r">>, <<"\n">>], [global]).

%% A line break in `event' or `id' would start another field; drop them.
single_line(undefined) ->
    undefined;
single_line(V) ->
    binary:replace(iolist_to_binary(to_iodata(V)), [<<"\r">>, <<"\n">>], <<>>, [global]).

%% Clients ignore an `id' containing NUL; drop it with the line breaks.
id(undefined) -> undefined;
id(V) -> binary:replace(single_line(V), <<0>>, <<>>, [global]).

%% `retry' is a number of milliseconds; anything else is left out.
retry(N) when is_integer(N), N >= 0 ->
    integer_to_binary(N);
retry(B) when is_binary(B), B =/= <<>> ->
    case [C || <<C>> <= B, C < $0 orelse C > $9] of
        [] -> B;
        _ -> undefined
    end;
retry(_) ->
    undefined.

to_iodata(B) when is_binary(B) -> B;
to_iodata(L) when is_list(L) -> L;
to_iodata(A) when is_atom(A) -> atom_to_binary(A);
to_iodata(I) when is_integer(I) -> integer_to_binary(I).
