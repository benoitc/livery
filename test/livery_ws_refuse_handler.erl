%% @doc Server-side `ws_handler' used by livery_ws_SUITE.
%%
%% Refuses every connection from `init/2' with `{stop, refused, State}'
%% and reports its terminate reason to the pid given as `notify'.
-module(livery_ws_refuse_handler).
-behaviour(ws_handler).

-export([init/2, handle_in/2, handle_info/2, terminate/2]).

init(_Req, #{notify := Parent} = Opts) when is_pid(Parent) ->
    {stop, refused, Opts}.

handle_in(_Frame, State) ->
    {ok, State}.

handle_info(_Msg, State) ->
    {ok, State}.

terminate(Reason, #{notify := Parent}) ->
    Parent ! {ws_server_terminate, Reason},
    ok.
