%% One operation: a client on node a calls a server on node b, which stops
%% around the call. The final check requires an empty mailbox after the call.
-module(eta_call_down_sut).
-behaviour(eta_harness).

-export([init/2, processes/1, generate/2, execute/2, check/1, terminate/1, check_final/2]).

init(_Seed, #{request := Request}) ->
    {ok, Server} = eta_call_down:start(),
    ok = eta_net:place(b, [Server]),
    {ok, #{request => Request, server => Server, tab => ets:new(result, [public]), pids => [Server]}}.

processes(#{pids := Pids}) -> Pids.

generate(_S, Rand) -> {call, Rand}.

execute(call, #{request := Request, server := Server, tab := Tab, pids := Pids} = S) ->
    Client = eta_run:spawn_op(fun() ->
        true = ets:insert(Tab, {result, eta_call_down:client(Server, Request)})
    end),
    ok = eta_net:place(a, [Client]),
    S#{pids := [Client | Pids]}.

check(_S) -> ok.

check_final(_Results, #{tab := Tab}) ->
    case ets:lookup(Tab, result) of
        [{result, {_Result, []}}] -> ok;
        Other -> {violation, #{left => Other}}
    end.

terminate(_S) -> ok.
