%% The same connection, spawned two ways. Each function then answers whether
%% the node of the caller sees `Node`.
-module(eta_spawn_mfa).

-include_lib("eta/include/eta.hrl").

-export([via_mfa/1, via_fun/1]).

via_mfa(Node) ->
    {_, Mon} = spawn_monitor(net_kernel, connect_node, [Node]),
    receive
        {'DOWN', Mon, process, _, _} -> ok
    end,
    lists:member(Node, nodes()).

via_fun(Node) ->
    {_, Mon} = spawn_monitor(fun() -> net_kernel:connect_node(Node) end),
    receive
        {'DOWN', Mon, process, _, _} -> ok
    end,
    lists:member(Node, nodes()).
