-module(livery_req_proc).
-moduledoc """
Per-request worker.

Spawned by an adapter for every inbound request. Owns the body
reference, runs the middleware stack and handler against the
request value, then drives the response back to the wire through
`livery:emit/3`. If the handler crashes before anything was written,
the process answers 500. If it crashes once the response has started
(a streamed body, an SSE stream), the status line is already out and a
500 can no longer be sent: the stream is reset instead, so the client
sees an incomplete response rather than a second one inside the first.

The proc is plain `proc_lib` rather than `gen_server`: nothing
external commands it during its lifetime except adapter body
messages, which the body reader already drains via the mailbox.
""".

-include("livery.hrl").

-export([
    start_link/1,
    init/2,
    run/1,
    response_started/0
]).

-export_type([args/0]).

-type args() :: #{
    adapter := module(),
    stream := livery_adapter:stream(),
    req := livery_req:req(),
    stack := livery_middleware:stack(),
    handler := livery_middleware:handler()
}.

%% Set in the worker once a response is being written. It has to outlive
%% a crash, which no value does, and nothing outside the worker reads it.
-define(STARTED_KEY, livery_response_started).

-doc "Spawn a per-request worker linked to the caller.".
-spec start_link(args()) -> {ok, pid()}.
start_link(Args) ->
    proc_lib:start_link(?MODULE, init, [self(), Args]).

-doc false.
-spec init(pid(), args()) -> no_return().
init(Parent, Args) ->
    proc_lib:init_ack(Parent, {ok, self()}),
    dispatch(Args),
    exit(normal).

-doc """
Run a request to completion in the calling-spawned process. Used by
`livery_req_sup:start_request/1`, which spawns the worker directly
(no `init_ack` handshake) and monitors it for the in-flight count.
""".
-spec run(args()) -> no_return().
run(Args) ->
    dispatch(Args),
    exit(normal).

-doc """
Record, in the calling request worker, that a response is about to be
written to the stream. `livery:emit/3` and `livery_engine_bridge` call it
before the first write; a handler crash after that resets the stream
instead of answering `500`. An interim (1xx) response does not count.
""".
-spec response_started() -> ok.
response_started() ->
    _ = put(?STARTED_KEY, true),
    ok.

-spec dispatch(args()) -> ok.
dispatch(#{
    adapter := Adapter,
    stream := Stream,
    req := Req0,
    stack := Stack,
    handler := Handler
}) ->
    Req = ensure_started_at(Req0),
    ok = livery_disconnect:set_notifier(Req#livery_req.notifier_pid, Req#livery_req.disc_ref),
    Outer = livery_middleware:enter_emit_hooks(),
    try
        run_request(Adapter, Stream, Req, Stack, Handler)
    after
        livery_middleware:leave_emit_hooks(Outer)
    end.

-spec run_request(
    module(),
    livery_adapter:stream(),
    livery_req:req(),
    livery_middleware:stack(),
    livery_middleware:handler()
) -> ok.
run_request(Adapter, Stream, Req, Stack, Handler) ->
    try
        Resp = livery:dispatch(Stack, Handler, Req),
        case livery:emit(Adapter, Stream, Resp) of
            ok -> ok;
            {error, closed} -> peer_closed();
            {error, EmitError} -> abandon(Adapter, Stream, EmitError)
        end
    catch
        Class:Reason:Stack0 ->
            case disconnect_reason(Class, Reason) of
                true -> peer_closed();
                false -> handle_crash(Adapter, Stream, Class, Reason, Stack0)
            end
    end,
    ok.

%% A disconnect (socket/stream closed, connection process gone) is normal,
%% not a handler fault. Covers the gen_statem:call exits a dead connection
%% raises and the disconnect reason the adapters report.
-spec disconnect_reason(throw | error | exit, term()) -> boolean().
disconnect_reason(exit, {noproc, _}) -> true;
disconnect_reason(exit, {normal, _}) -> true;
disconnect_reason(exit, {{shutdown, _}, _}) -> true;
disconnect_reason(_Class, {connection_closed, _}) -> true;
disconnect_reason(_Class, _Reason) -> false.

%% The response could not be finished (for example an H3 send that stayed
%% refused past its deadline). Reset the stream rather than leave the peer
%% waiting on a response that will never end.
-spec abandon(module(), livery_adapter:stream(), term()) -> ok.
abandon(Adapter, Stream, Reason) ->
    logger:debug(#{msg => "livery_response_abandoned", reason => Reason}),
    ok = livery_disconnect:local_reset(),
    _ = Adapter:reset(Stream, Reason),
    ok.

-spec peer_closed() -> ok.
peer_closed() ->
    logger:debug(#{msg => "livery_request_peer_closed"}),
    ok.

-spec ensure_started_at(livery_req:req()) -> livery_req:req().
ensure_started_at(#livery_req{started_at = undefined} = Req) ->
    Req#livery_req{started_at = erlang:monotonic_time()};
ensure_started_at(Req) ->
    Req.

-spec handle_crash(
    module(),
    livery_adapter:stream(),
    throw | error | exit,
    term(),
    list()
) -> ok.
handle_crash(Adapter, Stream, Class, Reason, Stack) ->
    %% Record the failure server-side (no request body, so no PII leaks
    %% here) while the client only ever sees the generic 500.
    logger:error(#{
        msg => "livery_handler_crash",
        class => Class,
        reason => Reason,
        stacktrace => Stack
    }),
    %% Both go to the connection the handler was using; if the peer is
    %% already gone they must not crash the worker a second time.
    try answer_crash(Adapter, Stream, get(?STARTED_KEY)) of
        _ -> ok
    catch
        _Class:_Reason -> peer_closed()
    end.

%% A response that has started cannot turn into a 500: its status line
%% is out. Resetting it tells the client the response is incomplete
%% (RFC 9112 section 8, RFC 9113 section 6.4, RFC 9114 section 4.1.1).
-spec answer_crash(module(), livery_adapter:stream(), true | undefined) -> term().
answer_crash(Adapter, Stream, true) ->
    abandon(Adapter, Stream, handler_crash);
answer_crash(Adapter, Stream, undefined) ->
    livery:emit(Adapter, Stream, livery_resp:text(500, <<"internal server error">>)).
