-module(eta_2pc).
-behaviour(eta_harness).

%% Two-phase commit as a `eta_harness` — the framework's second system under test.
%%
%% It exists to answer one question: is `eta_run` a framework, or is it
%% one system's simulation with the names changed? So it deliberately shares
%% nothing with the registry the framework grew out of — no leader, no replication, no durable backend, a
%% different failure mode and a different invariant.
%%
%% It also carries a planted defect, selectable by config, because a framework
%% that has only ever been pointed at correct systems has not been shown to find
%% anything. `mode => first_vote_wins` makes the coordinator decide on the first
%% vote to arrive; whether that is a violation depends entirely on the
%% interleaving, which is exactly the kind of bug the scheduler exists to reach.
%%
%% What it exercises, beyond the obvious:
%%
%% - **Operations that block.** Each transaction is a client process making a
%%   synchronous `gen_server:call`, so the client sits in the selective receive on
%%   a monitor ref that `eta_sched` was built to handle, and the driver never
%%   waits on a suspended process.
%% - **Virtual time on the critical path.** A `stall` participant never votes, so
%%   only the coordinator's prepare timeout can resolve the transaction. Under a
%%   frozen clock the run would deadlock; it is the idle callback that unblocks it.

-export([init/2, processes/1, generate/2, execute/2, check/1, terminate/1, labels/1, describe/1, describe_op/1]).

-define(PARTICIPANTS, 3).

%% ---------------------------------------------------------------------------
%% eta_harness
%% ---------------------------------------------------------------------------

%% The topology, when a run asked for a network. Two-phase commit is a
%% distributed protocol, so its peers belong on separate nodes: the coordinator
%% on one, each participant on its own, and the `prepare`/`vote`/`decision`
%% traffic between them crossing links that can be broken.
%%
%% Clients are deliberately left off it. A client is a caller, not a peer — its
%% `gen_server:call` to the coordinator is a local API call rather than a network
%% round trip, and `eta_net:call/3` refuses a synchronous call *across a link*
%% because it cannot own the reply leg. Leaving clients unplaced says exactly
%% that, and it is also what happens by default: they are spawned by the driver,
%% which is on no node, and placement is inherited.
%%
%% Inert when no network is running, which is every run that does not ask for one.
place(Coordinator, Participants) ->
    case eta_net:running() of
        false ->
            ok;
        true ->
            ok = eta_net:place(coordinator, [Coordinator]),
            lists:foreach(
                fun({Index, Pid}) ->
                    ok = eta_net:place(list_to_atom("participant_" ++ integer_to_list(Index)), [
                        Pid
                    ])
                end,
                Participants
            )
    end.

init(Seed, Config) ->
    Tab = ets:new(eta_2pc, [public, set]),
    N = maps:get(participants, Config, ?PARTICIPANTS),
    Mode = maps:get(mode, Config, correct),

    Participants = [
        begin
            {ok, Pid} = eta_2pc_participant:start_link(Tab, Index),
            {Index, Pid}
        end
     || Index <- lists:seq(1, N)
    ],
    {ok, Coordinator} = eta_2pc_coordinator:start_link(Tab, Participants, Mode),
    ok = place(Coordinator, Participants),

    {ok, #{
        tab => Tab,
        coordinator => Coordinator,
        participants => Participants,
        clients => [],
        next_tx => 1,
        seed => Seed,
        %% A fixed vote plan, if the caller wants one. Pinning the workload is how
        %% a test isolates the schedule as the only variable: same votes, different
        %% seed, and any change in outcome is the interleaving and nothing else.
        plan => maps:get(plan, Config, random),
        %% Off by default. When set, a client reaches for a module the run has
        %% not loaded yet, which is what `modules_loaded` exists to catch. See
        %% `eta_2pc_lazy`.
        lazy => maps:get(lazy, Config, false)
    }}.

%% The workload for `eta_explore`. It reads the same config keys as `init/2`.
describe(Config) ->
    N = maps:get(participants, Config, ?PARTICIPANTS),
    Mode = maps:get(mode, Config, correct),
    Plan = maps:get(plan, Config, random),
    Sentences = [
        io_lib:format("A coordinator and ~b participants run two-phase commit.", [N]),
        "Each operation starts a client that submits one transaction to the coordinator.",
        plan_sentence(Plan),
        mode_sentence(Mode),
        "Invariant: all participants reach the same decision for a transaction."
    ],
    #{
        title => title(Mode),
        text => iolist_to_binary(lists:join(" ", [S || S <- Sentences, S =/= ""])),
        facts => #{participants => N, mode => Mode, plan => Plan}
    }.

title(correct) -> <<"Two-phase commit">>;
title(Mode) -> <<"Planted bug: ", (atom_to_binary(Mode))/binary>>.

plan_sentence(random) -> "Votes are random: 70% yes, 20% no, 10% no vote (the coordinator times out).";
plan_sentence(Plan) -> io_lib:format("Votes are fixed: ~p.", [Plan]).

%% One line for an operation. It names only the votes that are not yes, because
%% those votes decide the outcome of the transaction.
describe_op({run_tx, TxId, Plan}) ->
    case [vote_text(Index, Vote) || {Index, Vote} <- Plan, Vote =/= yes] of
        [] -> io_lib:format("Transaction ~b: all participants vote yes", [TxId]);
        Others -> io_lib:format("Transaction ~b: ~s", [TxId, lists:join(", ", Others)])
    end.

vote_text(Index, no) -> io_lib:format("participant ~b votes no", [Index]);
vote_text(Index, stall) -> io_lib:format("participant ~b does not vote", [Index]).

mode_sentence(correct) -> "";
mode_sentence(first_vote_wins) -> "The coordinator decides on the first vote, so the invariant can fail.";
mode_sentence(Mode) -> io_lib:format("Mode: ~p.", [Mode]).

processes(#{coordinator := Coordinator, participants := Participants, clients := Clients}) ->
    [Coordinator | [P || {_Index, P} <- Participants]] ++ Clients.

%% Optional, and worth the six lines. Without it `eta_log:analyze/0` reports
%% `p0` through `p5`; with it, `coordinator`, `participant-2`, `client-3`.
%%
%% Called once, at teardown, with the whole state — which is why building the
%% map forwards is a comprehension rather than a reverse lookup per pid.
labels(#{coordinator := Coordinator, participants := Participants, clients := Clients}) ->
    maps:from_list(
        [{Coordinator, coordinator}] ++
            [{Pid, {participant, Index}} || {Index, Pid} <- Participants] ++
            %% Clients are prepended as they are created, so the oldest is last.
            [
                {Pid, {client, N}}
             || {N, Pid} <- lists:enumerate(lists:reverse(Clients))
            ]
    ).

%% A transaction, plus what each participant will do when asked to prepare it.
%% Drawn entirely from the supplied rand state, so the workload replays.
generate(#{participants := Participants, next_tx := TxId, plan := Fixed}, Rand0) when
    Fixed =/= random
->
    {{run_tx, TxId, lists:zip([I || {I, _} <- Participants], Fixed)}, Rand0};
generate(#{participants := Participants, next_tx := TxId}, Rand0) ->
    {Plan, Rand} = lists:foldl(
        fun({Index, _Pid}, {Acc, R0}) ->
            {Roll, R1} = rand:uniform_s(R0),
            Vote = vote_for(Roll),
            {[{Index, Vote} | Acc], R1}
        end,
        {[], Rand0},
        Participants
    ),
    {{run_tx, TxId, lists:reverse(Plan)}, Rand}.

%% Mostly yes, so transactions usually commit and the interesting cases are rare
%% enough to need the scheduler to find them rather than falling out of every run.
vote_for(Roll) when Roll < 0.70 -> yes;
vote_for(Roll) when Roll < 0.90 -> no;
vote_for(_Roll) -> stall.

execute({run_tx, TxId, Plan}, Sut = #{tab := Tab, coordinator := Coordinator, lazy := Lazy}) ->
    [ets:insert(Tab, {{plan, TxId, Index}, Vote}) || {Index, Vote} <- Plan],

    %% Spawned, not called: the coordinator is suspended, so a synchronous call
    %% from here would never be answered. The client becomes another process for
    %% the scheduler to interleave, which is the point.
    %%
    %% `eta_run:spawn_op/1` rather than `spawn/1` — a plain spawn lets the client
    %% run before the scheduler owns it, and two of those race each other to the
    %% coordinator's mailbox. That produced two different traces from one seed.
    _ = maybe_touch_lazy(Lazy, TxId),

    Client = eta_run:spawn_op(fun() ->
        Result = eta_2pc_coordinator:run_tx(Coordinator, TxId),
        ets:insert(Tab, {{client, TxId}, Result})
    end),

    Sut#{clients := [Client | maps:get(clients, Sut)], next_tx := TxId + 1}.

%% A demand-load inside the window `modules_loaded` measures. Off unless a test
%% asks for it, and on the first transaction only.
%%
%% Called from `execute/2`, which runs in the *driver* process, and that
%% placement is deliberate rather than convenient. The version that actually
%% bites a real system is a demand-load from inside a **scheduled** process, and
%% provoking that one here would be a race rather than a test: a process waiting
%% on `code_server` looks to `eta_sched` exactly like one blocked in a receive,
%% so it is not runnable, and whether the code server answers before the run
%% reaches quiescence is a question about real time. Measured while it was
%% wired that way: 2 failures in 14 runs, and once a whole run ending after 5
%% steps with `outcome => ok`.
%%
%% So the test here covers the mechanism `modules_loaded` reports. The scheduled
%% one is covered by `eta_sched`'s `cold_code`, whose test removes the race
%% instead of running it — see the "cold code" describe in `eta_sched_test`,
%% which suspends the code server so the park is a state rather than a moment.
maybe_touch_lazy(false, _TxId) -> ok;
maybe_touch_lazy(true, 1) -> eta_2pc_lazy:touch();
maybe_touch_lazy(true, _TxId) -> ok.

%% Atomicity: no two participants may reach opposite conclusions about the same
%% transaction. Read entirely from ETS — nothing here sends a message or waits.
check(#{tab := Tab, next_tx := Next}) ->
    first_violation(lists:seq(1, Next - 1), Tab, eta_2pc_participant:decisions(Tab)).

terminate(Sut = #{coordinator := Coordinator, participants := Participants, tab := Tab}) ->
    %% Clients first, and by killing rather than asking. `eta_run` has already
    %% released the scheduler by this point, so anything still in flight is running
    %% again — and a client that reaches its `ets:insert` after the table is gone
    %% crashes with a badarg that has nothing to do with the run.
    [exit(C, kill) || C <- maps:get(clients, Sut)],
    [stop(P) || {_Index, P} <- Participants],
    stop(Coordinator),
    try
        ets:delete(Tab)
    catch
        _:_ -> ok
    end,
    ok.

%% ---------------------------------------------------------------------------
%% Internals
%% ---------------------------------------------------------------------------

first_violation([], _Tab, _Decisions) ->
    ok;
first_violation([TxId | Rest], Tab, Decisions) ->
    case lists:usort(maps:get(TxId, Decisions, [])) of
        Mixed when length(Mixed) > 1 ->
            {violation, #{
                property => atomicity,
                detail => <<"participants disagreed about a transaction">>,
                tx => TxId,
                decision => coordinator_decision(Tab, TxId),
                participants => [
                    {Index, eta_2pc_participant:state(Tab, TxId, Index)}
                 || Index <- participant_indexes(Tab, TxId)
                ]
            }};
        _ ->
            first_violation(Rest, Tab, Decisions)
    end.

coordinator_decision(Tab, TxId) ->
    case ets:lookup(Tab, {tx, TxId}) of
        [{_, D}] -> D;
        [] -> undecided
    end.

participant_indexes(Tab, TxId) ->
    lists:usort([Index || {{state, T, Index}, _} <- ets:tab2list(Tab), T =:= TxId]).

stop(Pid) ->
    try
        gen_server:stop(Pid)
    catch
        _:_ -> ok
    end,
    ok.
