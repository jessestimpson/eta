-module(eta_step_limits_sut).
-behaviour(eta_harness).

%% A system for the 2 limits of a step, `step_timeout' and `max_step_events'.
%%
%% Each function below steps one process that computes for some time before it
%% reaches a `receive'. The process writes a marker to an ETS table after the
%% computation.
%%
%% The module is also a harness with 1 worker, for the same options of
%% `eta_run:run/2'. The operation `slow' makes the worker wait in a dirty NIF
%% for the number of milliseconds of the configuration key `wait'.

-export([waits/2, spins/2, suspended/2]).
-export([init/2, processes/1, generate/2, execute/2, check/1, terminate/1]).

%% One step of a process that waits `WaitMs' milliseconds in a dirty NIF, which
%% produces no trace event. Returns the number of time-outs and whether the
%% process wrote its marker during the step.
-spec waits(map(), non_neg_integer()) -> {non_neg_integer(), boolean()}.
waits(Opts, WaitMs) ->
    one_step(Opts, fun() -> ok = erts_debug:dirty_io(wait, WaitMs) end).

%% One step of a process that counts down from `N'. The VM schedules the
%% process out and in each time that it has used its reductions, and each time
%% is a trace event.
-spec spins(map(), non_neg_integer()) -> {non_neg_integer(), boolean()}.
spins(Opts, N) ->
    one_step(Opts, fun() -> 0 = count(N) end).

%% One step of a process that another process suspends for `SuspendMs'
%% milliseconds in the middle of the step. The VM also suspends a process for
%% a short time during some calls.
-spec suspended(map(), non_neg_integer()) -> {non_neg_integer(), boolean()}.
suspended(Opts, SuspendMs) ->
    Resumed = atomics:new(1, []),
    Helper = spawn(fun() ->
        receive
            {suspend, Pid} ->
                true = erlang:suspend_process(Pid),
                timer:sleep(SuspendMs),
                ok = atomics:put(Resumed, 1, 1),
                true = erlang:resume_process(Pid)
        end
    end),
    one_step(Opts, fun() ->
        Helper ! {suspend, self()},
        ok = await_resumed(Resumed)
    end).

%% The function has no `receive', so the step does not end here.
await_resumed(Resumed) ->
    case atomics:get(Resumed, 1) of
        1 -> ok;
        0 -> await_resumed(Resumed)
    end.

count(0) -> 0;
count(N) -> count(N - 1).

one_step(Opts, Work) ->
    Tab = ets:new(?MODULE, [public]),
    Pid = spawn(fun() ->
        receive
            go -> ok
        end,
        Work(),
        true = ets:insert(Tab, {done}),
        idle()
    end),
    Sched = eta_sched:register(eta_sched:new(Opts#{seed => 1}), [Pid]),
    [Id] = [I || {I, P} <- maps:to_list(eta_sched:procs(Sched)), P =:= Pid],
    Pid ! go,
    {_, _} = eta_sched:step(Sched, Id),
    Done = ets:member(Tab, done),
    #{timeouts := Timeouts} = eta_sched:stats(Sched),
    ok = eta_sched:release(Sched),
    exit(Pid, kill),
    true = ets:delete(Tab),
    {Timeouts, Done}.

idle() ->
    receive
        never -> ok
    end.

%% ---------------------------------------------------------------------------
%% eta_harness
%% ---------------------------------------------------------------------------

init(_Seed, Config) ->
    Wait = maps:get(wait, Config, 300),
    Tab = ets:new(?MODULE, [public]),
    Worker = spawn(fun() -> worker(Tab, Wait) end),
    {ok, #{tab => Tab, worker => Worker}}.

worker(Tab, Wait) ->
    receive
        slow ->
            ok = erts_debug:dirty_io(wait, Wait),
            _ = ets:update_counter(Tab, done, 1, {done, 0}),
            worker(Tab, Wait)
    end.

processes(#{worker := Worker}) ->
    [Worker].

generate(_Sut, Rand) ->
    {slow, Rand}.

execute(slow, Sut = #{worker := Worker}) ->
    Worker ! slow,
    Sut.

check(_Sut) ->
    ok.

terminate(#{tab := Tab, worker := Worker}) ->
    exit(Worker, kill),
    true = ets:delete(Tab),
    ok.
