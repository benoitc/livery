%% @doc How the `ip' and `inet6' listen options become socket options.
-module(livery_inet_tests).

-include_lib("eunit/include/eunit.hrl").

no_address_test() ->
    ?assertEqual([], livery_inet:socket_addr_opts(#{})).

inet6_wildcard_test() ->
    ?assertEqual([inet6], livery_inet:socket_addr_opts(#{inet6 => true})).

ipv4_address_test() ->
    ?assertEqual(
        [{ip, {127, 0, 0, 1}}],
        livery_inet:socket_addr_opts(#{ip => {127, 0, 0, 1}})
    ).

ipv6_address_test() ->
    Loopback = {0, 0, 0, 0, 0, 0, 0, 1},
    ?assertEqual(
        [inet6, {ip, Loopback}],
        livery_inet:socket_addr_opts(#{ip => Loopback})
    ).

%% An explicit address decides the family: `inet6 => true' only picks
%% the IPv6 wildcard when no address is given.
ipv4_address_wins_over_inet6_test() ->
    ?assertEqual(
        [{ip, {127, 0, 0, 1}}],
        livery_inet:socket_addr_opts(#{ip => {127, 0, 0, 1}, inet6 => true})
    ).
