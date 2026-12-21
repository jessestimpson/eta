%% Two simulated nodes, a and b. One operation: a process on a runs
%% `eta_spawn_mfa:Form(b)`, and the final check requires that a sees b.
-module(eta_spawn_mfa_sut).
-behaviour(eta_harness).

-export([init/2, processes/1, generate/2, execute/2, check/1, terminate/1, check_final/2]).

init(_Seed, #{form := Form}) ->
    {ok, #{form => Form, tab => ets:new(result, [public]), pids => []}}.

processes(#{pids := Pids}) -> Pids.

generate(_S, Rand) -> {connect, Rand}.

execute(connect, #{form := Form, tab := Tab} = S) ->
    B = eta_run:spawn_op(fun() ->
        receive
            stop -> ok
        end
    end),
    ok = eta_net:place(b, [B]),
    A = eta_run:spawn_op(fun() -> true = ets:insert(Tab, {result, eta_spawn_mfa:Form(b)}) end),
    ok = eta_net:place(a, [A]),
    S#{pids := [A, B]}.

check(_S) -> ok.

check_final(_Results, #{tab := Tab}) ->
    case ets:lookup(Tab, result) of
        [{result, true}] -> ok;
        Other -> {violation, #{connected => Other}}
    end.

terminate(_S) -> ok.
