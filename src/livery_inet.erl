-module(livery_inet).
-moduledoc """
Turns the `ip` and `inet6` listen options into socket options.

Every listener takes the same two options to choose the address it
binds to (see the guide "How to bind to a specific address or IPv6").
An adapter whose wire library wants socket options calls this module to
turn them into the `[inet6 | {ip, Address}]` list that `gen_tcp`, `ssl`
or QUIC take. `livery_h3` and `livery_h1h2` use it, and so can an
adapter you write.
""".

-export([socket_addr_opts/1]).

-doc """
Build inet listen options from the `ip` and `inet6` keys of a listen-opts
map, for `gen_tcp`, `ssl` or quic's `extra_socket_opts`.

An `ip` decides the family: an IPv6 address (an 8-tuple) gives
`[inet6, {ip, Addr}]`, an IPv4 one gives `[{ip, Addr}]`, and `inet6` is
then ignored. Without `ip`, `inet6 => true` gives `[inet6]` (the IPv6
wildcard) and anything else gives `[]`, so the wire library binds its
default address.
""".
-spec socket_addr_opts(map()) -> [inet6 | {ip, inet:ip_address()}].
socket_addr_opts(Opts) ->
    case maps:find(ip, Opts) of
        {ok, IP} when tuple_size(IP) =:= 8 -> [inet6, {ip, IP}];
        {ok, IP} -> [{ip, IP}];
        error -> inet6_opt(maps:get(inet6, Opts, false))
    end.

-spec inet6_opt(boolean()) -> [inet6].
inet6_opt(true) -> [inet6];
inet6_opt(false) -> [].
