-module(livery_router).
-moduledoc """
Radix-style path-segment router.

Routes are compiled into an immutable trie. Each segment of a
pattern is one of:

- static, e.g. `users` in `/users/new`;
- parameter, prefixed with `:`, e.g. `:id` in `/users/:id`;
- wildcard, prefixed with `*`, e.g. `*path` in `/files/*path`,
  matching all remaining segments joined back with `/`.

`match/3` returns `{ok, Handler, Bindings, Meta}` on a
method-aware hit, `{error, {method_not_allowed, Methods}}` when
the path matches but no route is registered for the requested
method, or `{error, not_found}` otherwise.

Routers compose: `merge/2` stitches two together, `nest/3` mounts a
sub-router under a path prefix, `layer/2` wraps one in a middleware
stack, and `routes/1` reconstructs the flat route list from any router.
""".

-export([
    new/0,
    add/5,
    compile/1,
    match/3,
    routes/1,
    merge/1,
    merge/2,
    nest/2,
    nest/3,
    layer/2
]).

-export_type([router/0, handler/0, pattern/0, method/0, meta/0, route/0]).

-type method() :: binary() | '_'.
-type pattern() :: binary().
-type handler() :: term().
-type meta() :: term().
-type bindings() :: #{binary() => binary()}.
-type route() ::
    {method(), pattern(), handler()}
    | {method(), pattern(), handler(), meta()}.

-record(node, {
    static = #{} :: #{binary() => #node{}},
    param = undefined :: undefined | {binary(), #node{}},
    wildcard = undefined :: undefined | {binary(), handlers()},
    handlers = #{} :: handlers(),
    %% Root-only exact lookup table for pure-static paths (no `:param' or
    %% `*wildcard' segments). Lets `match/3' resolve static routes in one
    %% map lookup without splitting the path or walking the trie.
    exact = #{} :: #{binary() => handlers()}
}).

-type handlers() :: #{method() => {handler(), meta()}}.

-opaque router() :: #node{}.

%%====================================================================
%% Public API
%%====================================================================

-doc "Empty router with no routes.".
-spec new() -> router().
new() -> #node{}.

-doc """
Insert one route.

Method may be `'_'` to match any HTTP method. Later additions with
the same Method+Pattern replace the previous entry.
""".
-spec add(method(), pattern(), handler(), meta(), router()) -> router().
add(Method, Pattern, Handler, Meta, Router) ->
    Segments = split(Pattern),
    Router1 = insert(Segments, Method, Handler, Meta, Router),
    add_exact(Segments, Method, Handler, Meta, Router1).

-doc "Build a router from a list of routes in one shot.".
-spec compile([
    {method(), pattern(), handler()}
    | {method(), pattern(), handler(), meta()}
]) -> router().
compile(Routes) ->
    lists:foldl(
        fun
            ({Method, Pattern, Handler}, Acc) ->
                add(Method, Pattern, Handler, undefined, Acc);
            ({Method, Pattern, Handler, Meta}, Acc) ->
                add(Method, Pattern, Handler, Meta, Acc)
        end,
        new(),
        Routes
    ).

-doc "Look up a route by method and path.".
-spec match(method(), binary(), router()) ->
    {ok, handler(), bindings(), meta()}
    | {error, not_found}
    | {error, {method_not_allowed, [method()]}}.
match(Method, Path, #node{exact = Exact} = Router) ->
    case maps:find(Path, Exact) of
        {ok, Handlers} ->
            pick_handler(Method, Handlers, #{});
        error ->
            case walk_path(strip_leading_slashes(Path), Router) of
                {match, Handlers, Bindings} ->
                    pick_handler(Method, Handlers, Bindings);
                nomatch ->
                    {error, not_found}
            end
    end.

%%====================================================================
%% Composition
%%====================================================================

-doc """
Reconstruct the route list a router was built from.

Returns one `{Method, Pattern, Handler, Meta}` per registered handler.
The inverse of `compile/1`: `compile(routes(R))` matches the same paths
as `R`. Handy for feeding a router (including a composed one) to
`livery_openapi:build/1`, which takes a route list.
""".
-spec routes(router()) -> [{method(), pattern(), handler(), meta()}].
routes(Router) ->
    lists:reverse(collect(Router, [], [])).

-doc "Combine routers into one. On a duplicate Method+Pattern, the later router wins.".
-spec merge([router()]) -> router().
merge(Routers) when is_list(Routers) ->
    compile(lists:append([routes(R) || R <- Routers])).

-doc "Merge two routers. `R2` wins on a duplicate Method+Pattern.".
-spec merge(router(), router()) -> router().
merge(R1, R2) ->
    merge([R1, R2]).

-doc """
Mount a sub-router under a path prefix.

Every route of `Sub` is re-registered with `Prefix` prepended to its
pattern. A wildcard sub-route stays last under the prefix, so mounting a
static router keeps `*path` valid.
""".
-spec nest(pattern(), router()) -> router().
nest(Prefix, Sub) ->
    compile([{M, join_prefix(Prefix, P), H, Meta} || {M, P, H, Meta} <- routes(Sub)]).

-doc "Mount `Sub` under `Prefix` into `Parent` (`merge(Parent, nest(Prefix, Sub))`).".
-spec nest(pattern(), router(), router()) -> router().
nest(Prefix, Sub, Parent) ->
    merge(Parent, nest(Prefix, Sub)).

-doc """
Wrap every route of a router with a middleware stack.

`Stack` is prepended to each route's `Meta`'s `middleware` (so it runs
outside the route's own middleware). Use it to put one stack, say auth,
over a whole mounted subtree: `nest(Prefix, layer(Stack, Sub), Parent)`.
""".
-spec layer(livery_middleware:stack(), router()) -> router().
layer(Stack, Router) ->
    compile([{M, P, H, add_middleware(Stack, Meta)} || {M, P, H, Meta} <- routes(Router)]).

%%====================================================================
%% Insertion
%%====================================================================

-spec insert([binary()], method(), handler(), meta(), #node{}) -> #node{}.
insert([], Method, Handler, Meta, Node = #node{handlers = Hs}) ->
    Node#node{handlers = maps:put(Method, {Handler, Meta}, Hs)};
insert([Segment | Rest], Method, Handler, Meta, Node) ->
    case classify(Segment) of
        {static, S} ->
            Children = Node#node.static,
            Child = maps:get(S, Children, #node{}),
            Child1 = insert(Rest, Method, Handler, Meta, Child),
            Node#node{static = maps:put(S, Child1, Children)};
        {param, Name} ->
            Existing =
                case Node#node.param of
                    undefined ->
                        {Name, #node{}};
                    {PrevName, _} when PrevName =/= Name ->
                        error({conflicting_param, PrevName, Name});
                    Other ->
                        Other
                end,
            {N, ChildNode} = Existing,
            ChildNode1 = insert(Rest, Method, Handler, Meta, ChildNode),
            Node#node{param = {N, ChildNode1}};
        {wildcard, Name} ->
            [] =:= Rest orelse error({wildcard_must_be_last, Segment}),
            Hs0 =
                case Node#node.wildcard of
                    undefined ->
                        #{};
                    {PrevName, _} when PrevName =/= Name ->
                        error({conflicting_wildcard, PrevName, Name});
                    {_, M} ->
                        M
                end,
            Node#node{wildcard = {Name, maps:put(Method, {Handler, Meta}, Hs0)}}
    end.

%%====================================================================
%% Matching
%%====================================================================

-spec strip_leading_slashes(binary()) -> binary().
strip_leading_slashes(<<$/, Rest/binary>>) ->
    strip_leading_slashes(Rest);
strip_leading_slashes(Bin) ->
    Bin.

-spec strip_query(binary()) -> binary().
strip_query(Bin) ->
    strip_query(Bin, Bin, 0).

-spec strip_query(binary(), binary(), non_neg_integer()) -> binary().
strip_query(<<$?, _/binary>>, Bin, Pos) ->
    binary:part(Bin, 0, Pos);
strip_query(<<_, Rest/binary>>, Bin, Pos) ->
    strip_query(Rest, Bin, Pos + 1);
strip_query(<<>>, Bin, _Pos) ->
    Bin.

%% Walk a path binary directly in a single pass, stopping at `/' and `?'
%% without splitting into a segment list or re-joining wildcard tails.
-spec walk_path(binary(), #node{}) ->
    {match, handlers(), bindings()} | nomatch.
walk_path(<<>>, Node) ->
    walk_end(Node, #{});
walk_path(<<$?, _/binary>>, Node) ->
    walk_end(Node, #{});
walk_path(Bin, Node) ->
    walk_nonempty(Bin, Node, #{}).

-spec walk_end(#node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
walk_end(#node{handlers = Hs}, Bindings) when map_size(Hs) > 0 ->
    {match, Hs, Bindings};
walk_end(#node{wildcard = {Name, Hs}}, Bindings) when map_size(Hs) > 0 ->
    {match, Hs, maps:put(Name, <<>>, Bindings)};
walk_end(_Node, _Bindings) ->
    nomatch.

-spec walk_nonempty(binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
walk_nonempty(Bin, Node, Bindings) ->
    case scan_seg(Bin, 0) of
        {more, Pos, Tail} ->
            walk_more(binary:part(Bin, 0, Pos), Tail, Bin, Node, Bindings);
        {last_q, Pos} ->
            walk_last(binary:part(Bin, 0, Pos), Node, Bindings);
        last ->
            walk_last(Bin, Node, Bindings)
    end.

-spec scan_seg(binary(), non_neg_integer()) ->
    {more, non_neg_integer(), binary()} | {last_q, non_neg_integer()} | last.
scan_seg(<<$/, Rest/binary>>, Pos) ->
    {more, Pos, Rest};
scan_seg(<<$?, _/binary>>, Pos) ->
    {last_q, Pos};
scan_seg(<<_, Rest/binary>>, Pos) ->
    scan_seg(Rest, Pos + 1);
scan_seg(<<>>, _Pos) ->
    last.

-spec walk_more(binary(), binary(), binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
walk_more(Seg, Tail, Whole, #node{static = Children} = Node, Bindings) ->
    case try_static_more(Seg, Tail, Children, Bindings) of
        {match, _, _} = M ->
            M;
        nomatch ->
            case try_param_more(Seg, Tail, Node, Bindings) of
                {match, _, _} = M -> M;
                nomatch -> try_wildcard_bin(Whole, Node, Bindings)
            end
    end.

-spec walk_last(binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
walk_last(Seg, #node{static = Children} = Node, Bindings) ->
    case try_static_last(Seg, Children, Bindings) of
        {match, _, _} = M ->
            M;
        nomatch ->
            case try_param_last(Seg, Node, Bindings) of
                {match, _, _} = M -> M;
                nomatch -> try_wildcard_bin(Seg, Node, Bindings)
            end
    end.

-spec try_static_more(binary(), binary(), #{binary() => #node{}}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
try_static_more(Seg, Tail, Children, Bindings) when map_size(Children) > 0 ->
    case maps:find(Seg, Children) of
        {ok, Child} -> walk_nonempty(Tail, Child, Bindings);
        error -> nomatch
    end;
try_static_more(_Seg, _Tail, _Children, _Bindings) ->
    nomatch.

-spec try_static_last(binary(), #{binary() => #node{}}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
try_static_last(Seg, Children, Bindings) when map_size(Children) > 0 ->
    case maps:find(Seg, Children) of
        {ok, Child} -> walk_end(Child, Bindings);
        error -> nomatch
    end;
try_static_last(_Seg, _Children, _Bindings) ->
    nomatch.

-spec try_param_more(binary(), binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
try_param_more(_Seg, _Tail, #node{param = undefined}, _Bindings) ->
    nomatch;
try_param_more(Seg, Tail, #node{param = {Name, Child}}, Bindings) ->
    walk_nonempty(Tail, Child, maps:put(Name, Seg, Bindings)).

-spec try_param_last(binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
try_param_last(_Seg, #node{param = undefined}, _Bindings) ->
    nomatch;
try_param_last(Seg, #node{param = {Name, Child}}, Bindings) ->
    walk_end(Child, maps:put(Name, Seg, Bindings)).

-spec try_wildcard_bin(binary(), #node{}, bindings()) ->
    {match, handlers(), bindings()} | nomatch.
try_wildcard_bin(_Rest, #node{wildcard = undefined}, _Bindings) ->
    nomatch;
try_wildcard_bin(Rest, #node{wildcard = {Name, Hs}}, Bindings) ->
    {match, Hs, maps:put(Name, strip_query(Rest), Bindings)}.

-spec pick_handler(method(), handlers(), bindings()) ->
    {ok, handler(), bindings(), meta()}
    | {error, {method_not_allowed, [method()]}}.
pick_handler(Method, Handlers, Bindings) ->
    case maps:find(Method, Handlers) of
        {ok, {H, Meta}} ->
            {ok, H, Bindings, Meta};
        error ->
            case maps:find('_', Handlers) of
                {ok, {H, Meta}} ->
                    {ok, H, Bindings, Meta};
                error ->
                    {error, {method_not_allowed, lists:sort(maps:keys(Handlers))}}
            end
    end.

%%====================================================================
%% Helpers
%%====================================================================

-spec split(binary()) -> [binary()].
split(<<$/, Rest/binary>>) ->
    split(Rest);
split(Path) when is_binary(Path) ->
    %% Drop query fragment if present (router only sees the path).
    Path1 =
        case binary:split(Path, <<"?">>) of
            [P, _] -> P;
            [P] -> P
        end,
    case Path1 of
        <<>> -> [];
        _ -> binary:split(Path1, <<"/">>, [global])
    end.

-spec join([binary(), ...]) -> binary().
join([S]) -> S;
join(Segs) -> iolist_to_binary(lists:join(<<"/">>, Segs)).

-spec add_exact([binary()], method(), handler(), meta(), #node{}) -> #node{}.
add_exact(Segments, Method, Handler, Meta, #node{exact = Exact} = Router) ->
    case is_static_segments(Segments) of
        true ->
            Path = route_pattern(lists:reverse(Segments)),
            Hs0 = maps:get(Path, Exact, #{}),
            Router#node{exact = maps:put(Path, maps:put(Method, {Handler, Meta}, Hs0), Exact)};
        false ->
            Router
    end.

-spec is_static_segments([binary()]) -> boolean().
is_static_segments([]) ->
    true;
is_static_segments([Seg | Rest]) ->
    case classify(Seg) of
        {static, _} -> is_static_segments(Rest);
        _ -> false
    end.

-spec classify(binary()) -> {static, binary()} | {param, binary()} | {wildcard, binary()}.
classify(<<$:, Name/binary>>) when byte_size(Name) > 0 -> {param, Name};
classify(<<$*, Name/binary>>) when byte_size(Name) > 0 -> {wildcard, Name};
classify(Seg) -> {static, Seg}.

%% Depth-first walk that rebuilds the route list. `RevSegs` holds the
%% pattern segments from the root to this node, reversed; `*'/':' are
%% restored so the patterns round-trip through `compile/1'.
-spec collect(#node{}, [binary()], [route()]) -> [route()].
collect(#node{static = Static, param = Param, wildcard = Wild, handlers = Hs}, RevSegs, Acc0) ->
    Acc1 = emit_handlers(Hs, RevSegs, Acc0),
    Acc2 = maps:fold(
        fun(Seg, Child, A) -> collect(Child, [Seg | RevSegs], A) end,
        Acc1,
        Static
    ),
    Acc3 =
        case Param of
            undefined -> Acc2;
            {Name, Child} -> collect(Child, [<<$:, Name/binary>> | RevSegs], Acc2)
        end,
    case Wild of
        undefined -> Acc3;
        {WName, WHs} -> emit_handlers(WHs, [<<$*, WName/binary>> | RevSegs], Acc3)
    end.

-spec emit_handlers(handlers(), [binary()], [route()]) -> [route()].
emit_handlers(Hs, RevSegs, Acc) ->
    Pattern = route_pattern(RevSegs),
    maps:fold(
        fun(Method, {Handler, Meta}, A) -> [{Method, Pattern, Handler, Meta} | A] end,
        Acc,
        Hs
    ).

-spec route_pattern([binary()]) -> pattern().
route_pattern([]) -> <<"/">>;
route_pattern(RevSegs) -> <<"/", (join(lists:reverse(RevSegs)))/binary>>.

%% Prepend `Prefix' to `Pattern', collapsing surrounding slashes so the
%% result has exactly one leading slash and single internal separators.
-spec join_prefix(pattern(), pattern()) -> pattern().
join_prefix(Prefix, Pattern) ->
    P = trim_slashes(Prefix),
    Q = trim_slashes(Pattern),
    Joined =
        case {P, Q} of
            {<<>>, _} -> Q;
            {_, <<>>} -> P;
            _ -> <<P/binary, $/, Q/binary>>
        end,
    <<$/, Joined/binary>>.

-spec trim_slashes(binary()) -> binary().
trim_slashes(<<$/, Rest/binary>>) ->
    trim_slashes(Rest);
trim_slashes(B) ->
    case B of
        <<>> ->
            <<>>;
        _ ->
            case binary:last(B) of
                $/ -> trim_slashes(binary:part(B, 0, byte_size(B) - 1));
                _ -> B
            end
    end.

%% Prepend `Stack' to a route's existing `Meta.middleware', normalising a
%% missing or non-map `Meta' to a map.
-spec add_middleware(livery_middleware:stack(), meta()) -> map().
add_middleware(Stack, Meta) when is_map(Meta) ->
    Meta#{middleware => Stack ++ maps:get(middleware, Meta, [])};
add_middleware(Stack, _Meta) ->
    #{middleware => Stack}.
