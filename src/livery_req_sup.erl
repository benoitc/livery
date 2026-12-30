-module(livery_req_sup).
-moduledoc """
Per-request worker registry and concurrency cap.

Adapters call `start_request/1` on every inbound request. The worker
is spawned directly in the calling process (so spawning is not
serialized through one process), then a scheduler-local monitor shard
is told to monitor it. Workers are temporary: a crashed request does
not restart, the adapter sees the reset and serves the next stream.

In-flight requests are tracked in a lock-free `counters` array, not
by enumerating processes: `start_request/1` reads the count to
enforce `max_concurrent_requests` (application environment, default
10000) and answers `{error, overload}` past the cap, which the
adapter turns into a `503`. The count is incremented when a worker
is admitted and decremented when its monitor shard sees the worker's
`DOWN`, so a worker that is `kill`ed (which skips any in-process
cleanup) is still accounted for, and high request rates do not back
up a single monitor process. This bounds process and memory growth
under a request flood. Operators should additionally bound the node
with `+P`/`+Q` in `vm.args` (a library cannot impose those
downstream); see `config/vm.args.example`.

The cap is a soft bound: the read-then-increment is not atomic, so a
concurrent burst may admit a few past the cap, the same as the
previous supervisor-count-based check.
""".
-behaviour(gen_server).

-export([
    start_link/0,
    start_request/1,
    try_admit/0,
    spawn_admitted/2,
    in_flight/0,
    set_max_concurrent_requests/1
]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2
]).

-export_type([permit/0]).

-opaque permit() :: {counters:counters_ref(), tuple()}.

%% persistent_term holds `{CounterRef, Max, Shards}` for the admission
%% hot path: the in-flight `counters' reference, the
%% `max_concurrent_requests' cap, and a tuple of per-scheduler monitor
%% processes. All three are read per request, so they live in
%% persistent_term (lock-free, no copy) and `Max' is resolved once at
%% startup rather than via `application:get_env/3' on every request.
-define(ADMISSION_KEY, {?MODULE, admission}).
-define(DEFAULT_MAX, 10000).

-record(state, {
    counter :: counters:counters_ref(),
    shards :: tuple()
}).
-type state() :: #state{}.

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc """
Spawn a new `livery_req_proc` worker, unless the in-flight count is at
the `max_concurrent_requests` cap, in which case return
`{error, overload}` so the adapter can shed load with a `503`.
""".
-spec start_request(livery_req_proc:args()) ->
    {ok, pid()} | {error, term()}.
start_request(Args) ->
    case try_admit() of
        {ok, Permit} -> {ok, spawn_admitted(Permit, Args)};
        {error, _} = Err -> Err
    end.

-doc """
Check the concurrency cap without incrementing the counter yet.

Allows a translator to reject an overloaded request before building
`#livery_req{}` (avoiding per-request metadata lookups on shed traffic).
Pass the returned permit to `spawn_admitted/2` once the request value is
ready; discarding a permit if building raises leaves the counter intact.
""".
-spec try_admit() -> {ok, permit()} | {error, overload}.
try_admit() ->
    {Ref, Max, Shards} = persistent_term:get(?ADMISSION_KEY),
    case counters:get(Ref, 1) >= Max of
        true -> {error, overload};
        false -> {ok, {Ref, Shards}}
    end.

-doc "Commit a `try_admit/0` permit by incrementing the count and spawning the worker.".
-spec spawn_admitted(permit(), livery_req_proc:args()) -> pid().
spawn_admitted({Ref, Shards}, Args) ->
    counters:add(Ref, 1, 1),
    %% Pre-size the worker heap so a short request finishes without
    %% triggering 2-3 birth GCs from the 233-word default.
    Pid = proc_lib:spawn_opt(livery_req_proc, run, [Args], [{min_heap_size, 987}]),
    Shard = element(shard_index(tuple_size(Shards)), Shards),
    Shard ! {monitor, Pid},
    Pid.

-doc "Number of requests currently in flight (0 if the app is down).".
-spec in_flight() -> non_neg_integer().
in_flight() ->
    try persistent_term:get(?ADMISSION_KEY) of
        {Ref, _Max, _Shards} ->
            case counters:get(Ref, 1) of
                N when N > 0 -> N;
                _ -> 0
            end
    catch
        _:_ -> 0
    end.

-doc "Update the in-flight cap at runtime (kept in persistent_term).".
-spec set_max_concurrent_requests(pos_integer()) -> ok.
set_max_concurrent_requests(Max) when is_integer(Max), Max > 0 ->
    {Ref, _Old, Shards} = persistent_term:get(?ADMISSION_KEY),
    persistent_term:put(?ADMISSION_KEY, {Ref, Max, Shards}).

%%====================================================================
%% gen_server
%%====================================================================

-spec init([]) -> {ok, state()}.
init([]) ->
    Ref = counters:new(1, [write_concurrency]),
    Max = application:get_env(livery, max_concurrent_requests, ?DEFAULT_MAX),
    Count = erlang:system_info(schedulers),
    Shards = list_to_tuple([
        spawn_link(fun() -> monitor_loop(Ref) end)
     || _ <- lists:seq(1, Count)
    ]),
    persistent_term:put(?ADMISSION_KEY, {Ref, Max, Shards}),
    {ok, #state{counter = Ref, shards = Shards}}.

-spec handle_call(term(), {pid(), term()}, state()) -> {reply, ok, state()}.
handle_call(_Request, _From, State) ->
    {reply, ok, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info(_Info, State) ->
    {noreply, State}.

%%====================================================================
%% Monitor shards
%%====================================================================

-spec shard_index(pos_integer()) -> pos_integer().
shard_index(Size) ->
    Id = erlang:system_info(scheduler_id),
    case Id =< Size of
        true -> Id;
        false -> ((Id - 1) rem Size) + 1
    end.

%% One linked loop per scheduler: monitors each admitted worker and
%% decrements the write-concurrent counter directly on DOWN (one DOWN
%% per admission increment, so no cross-core counters:get/2 read is
%% needed here).
-spec monitor_loop(counters:counters_ref()) -> no_return().
monitor_loop(Ref) ->
    receive
        {monitor, Pid} ->
            _ = erlang:monitor(process, Pid),
            monitor_loop(Ref);
        {'DOWN', _MRef, process, _Pid, _Reason} ->
            counters:sub(Ref, 1, 1),
            monitor_loop(Ref)
    end.
