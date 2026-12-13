-module(eta_replay).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
Controls a replay that an operator steps with the functions of `eta`.

The controller replays a trace with `eta_run:replay/3`. The replay waits before
each entry of the trace, with every process of the system suspended, until a
command lets the entry apply. After each pause the controller publishes a
snapshot: the position of the replay, its status, and the recording of the run
so far in the form that the page of `eta_explore` reads.

## Commands

| Command | Effect | Function of `eta` |
|---|---|---|
| `step` | Applies the next entry of the trace. | `eta:step/0` |
| `next_op` | Applies entries until the next entry is an operation. | `eta:next_op/0` |
| `to_end` | Applies every remaining entry. | `eta:to_end/0` |
| `restart` | Stops the replay and starts it again from the first entry. A released system is stopped first. | `eta:restart/0` |
| `release` | Hands the paused system to the real scheduler. See `eta:release/0`. | `eta:release/0` |
| `{to_row, Row}` | Replays the trace from the first entry and pauses after the action of row `Row` of the recording. | `eta:to_row/1` |
| `{goto, N}` | Replays the trace from the first entry and pauses after `N` entries. | `eta:goto/1` |

`command/1` sends a command and returns at once. `run/1` sends a command and
returns the snapshot that the controller publishes next, or the current
snapshot when the command has no effect.

## Options

`replay/3` passes `Opts` to `eta_run:replay/3`, and reads one more key:

| Key | Value |
|---|---|
| `focus` | The processes that an exported page shows when it opens: a list of process names, or a function that takes a process name and returns a boolean. See `eta_explore:focus/2`. |

## Limitations

- One replay at a time. `eta_log` and the scheduler of eta are global to the
  node.
""".
-endif.

-behaviour(gen_server).

-export([start/0, stop/0, replay/3, snapshot/0, command/1, run/1, subscribe/1, export/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(SERVER, ?MODULE).

-type command() ::
    step
    | next_op
    | to_end
    | restart
    | release
    | {to_row, non_neg_integer()}
    | {goto, non_neg_integer()}.
-type mode() :: {entries, non_neg_integer()} | {to, non_neg_integer()} | until_op | to_end.

-export_type([command/0]).

%% `mode' decides what the controller does when the replay pauses:
%% `{entries, N}' lets N more entries apply, `until_op' lets entries apply until
%% the next entry is an operation, `{to, N}' lets entries apply until N entries
%% have applied, and `to_end' lets every entry apply. `restart' is the mode of
%% the replay that starts when the replay that runs has stopped. `callers' wait
%% for the next snapshot. `kinds' are the kinds of the rows of the recording,
%% for `{to_row, Row}'.
-record(state, {
    run = undefined :: undefined | {module(), list(), map()},
    driver = undefined :: undefined | pid(),
    waiting = undefined :: undefined | {pid(), reference()},
    released = false :: boolean(),
    mode = {entries, 0} :: mode(),
    restart = false :: false | mode(),
    snapshot = empty() :: map(),
    recording = undefined :: undefined | map(),
    kinds = {} :: tuple(),
    callers = [] :: [gen_server:from()],
    subscribers = #{} :: #{pid() => reference()}
}).

%% ---------------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc "Starts the controller. Returns `ok` also when the controller runs.".
-endif.
-spec start() -> ok.
start() ->
    case gen_server:start({local, ?SERVER}, ?MODULE, [], []) of
        {ok, _} -> ok;
        {error, {already_started, _}} -> ok
    end.

-if(?DOCATTRS).
-doc "Stops the replay and the controller.".
-endif.
-spec stop() -> ok.
stop() ->
    try gen_server:stop(?SERVER) of
        _ -> ok
    catch
        exit:_ -> ok
    end.

-if(?DOCATTRS).
-doc """
Starts a replay of `Trace` with the harness `Mod` and the options `Opts` of
`eta_run:replay/3`, and starts the controller if it does not run. A replay that
runs is stopped first. The replay waits before the first entry. Returns the
snapshot of that first pause.
""".
-endif.
-spec replay(module(), list(), map()) -> map().
replay(Mod, Trace, Opts) ->
    %% The replay runs in a process of the controller. A run in the calling
    %% process, such as the run that produced `Trace', still owns the log.
    ok = eta_log:release(),
    ok = start(),
    gen_server:call(?SERVER, {replay, Mod, Trace, Opts}, infinity).

-if(?DOCATTRS).
-doc """
Returns the page of the last snapshot as a static HTML page, and a file name
for the page. The page is the page of `eta_explore:html/1` for the rows up to
the position of the replay.

`Shown` chooses the processes that the page shows when it opens:

| Value | Processes shown |
|---|---|
| `default` | The processes of the option `focus`, or every process. |
| A list of process names, as the page writes them | The processes in the list. |

Returns `{error, no_replay}` when no replay has run.
""".
-endif.
-spec export(default | [binary()]) -> {ok, binary(), iodata()} | {error, no_replay}.
export(Shown) ->
    case whereis(?SERVER) of
        undefined -> {error, no_replay};
        _ -> gen_server:call(?SERVER, {export, Shown}, infinity)
    end.

-if(?DOCATTRS).
-doc "Returns the snapshot that the controller published last.".
-endif.
-spec snapshot() -> map().
snapshot() ->
    case whereis(?SERVER) of
        undefined -> empty();
        _ -> gen_server:call(?SERVER, snapshot, infinity)
    end.

-if(?DOCATTRS).
-doc "Sends a command and returns at once. See \"Commands\".".
-endif.
-spec command(command()) -> ok.
command(Command) ->
    gen_server:cast(?SERVER, {command, Command}).

-if(?DOCATTRS).
-doc """
Sends a command and returns the snapshot that the controller publishes next. A
command that has no effect returns the current snapshot. See "Commands".
""".
-endif.
-spec run(command()) -> map().
run(Command) ->
    gen_server:call(?SERVER, {run, Command}, infinity).

-if(?DOCATTRS).
-doc """
Sends each snapshot that the controller publishes to `Pid`, as the message
`{eta_replay, Snapshot}`, until `Pid` exits.
""".
-endif.
-spec subscribe(pid()) -> ok.
subscribe(Pid) ->
    ok = start(),
    gen_server:call(?SERVER, {subscribe, Pid}, infinity).

%% ---------------------------------------------------------------------------
%% gen_server
%% ---------------------------------------------------------------------------

init([]) ->
    process_flag(trap_exit, true),
    {ok, #state{}}.

handle_call({replay, Mod, Trace, Opts}, From, State = #state{driver = undefined}) ->
    ok = stop_released(),
    {noreply, begin_replay({Mod, Trace, Opts}, {entries, 0}, wait_for_snapshot(From, State))};
handle_call({replay, Mod, Trace, Opts}, From, State) ->
    ok = stop_released(),
    State1 = State#state{run = {Mod, Trace, Opts}, restart = {entries, 0}},
    {noreply, stop_driver(wait_for_snapshot(From, State1))};
handle_call(snapshot, _From, State = #state{snapshot = Snapshot}) ->
    {reply, Snapshot, State};
handle_call({export, _Shown}, _From, State = #state{recording = undefined}) ->
    {reply, {error, no_replay}, State};
handle_call(
    {export, Shown}, _From, State = #state{run = {Mod, _, _}, recording = Rec, snapshot = Snapshot}
) ->
    Name = iolist_to_binary(io_lib:format("~ts-entry-~b.html", [Mod, maps:get(index, Snapshot)])),
    {reply, {ok, Name, eta_explore:html(shown(Shown, Rec))}, State};
handle_call({subscribe, Pid}, _From, State = #state{subscribers = Subs}) ->
    {reply, ok, State#state{subscribers = Subs#{Pid => erlang:monitor(process, Pid)}}};
handle_call({run, Command}, From, State = #state{snapshot = Snapshot}) ->
    case takes_effect(Command, State) of
        true -> {noreply, apply_command(Command, wait_for_snapshot(From, State))};
        false -> {reply, Snapshot, State}
    end.

handle_cast({command, Command}, State) ->
    case takes_effect(Command, State) of
        true -> {noreply, apply_command(Command, State)};
        false -> {noreply, State}
    end.

%% The replay asks whether to apply the next entry. The controller answers at
%% once while the mode lets the entry apply. Otherwise the replay waits, and the
%% controller asks the replay for a snapshot. `Asker' is the process in which
%% `eta_run' calls the `before_entry' function.
handle_info(
    {before_entry, Driver, Asker, Ref, _Index, _Entry},
    State = #state{driver = Driver, restart = Mode}
) when
    Mode =/= false
->
    Asker ! {Ref, stop},
    {noreply, State};
handle_info(
    {before_entry, Driver, Asker, Ref, Index, Entry}, State = #state{driver = Driver, mode = Mode}
) ->
    case lets_apply(Mode, Index, Entry) of
        {true, Next} ->
            Asker ! {Ref, continue},
            {noreply, State#state{mode = Next}};
        false ->
            Asker ! {Ref, snapshot},
            {noreply, State#state{waiting = {Asker, Ref}}}
    end;
%% `eta:release/0' released the system.
handle_info({released, Driver}, State = #state{driver = Driver}) ->
    {noreply, published_release(State#state{waiting = undefined})};
handle_info({'DOWN', Mon, process, Pid, _Reason}, State = #state{subscribers = Subs}) when
    map_get(Pid, Subs) =:= Mon
->
    {noreply, State#state{subscribers = maps:remove(Pid, Subs)}};
handle_info({paused, Driver, Snapshot, Kinds}, State = #state{driver = Driver}) ->
    {noreply, publish(Snapshot, State#state{kinds = Kinds})};
handle_info({finished, Driver, Snapshot, Kinds}, State = #state{driver = Driver, restart = false}) ->
    {noreply, publish(Snapshot, State#state{waiting = undefined, released = false, kinds = Kinds})};
handle_info(
    {'EXIT', Driver, _Reason}, State = #state{driver = Driver, restart = Mode, run = Run}
) when
    Mode =/= false
->
    {noreply, begin_replay(Run, Mode, State#state{driver = undefined, restart = false})};
handle_info({'EXIT', Driver, Reason}, State = #state{driver = Driver}) when Reason =/= normal ->
    Snapshot = (State#state.snapshot)#{status => text({crashed, Reason})},
    {noreply,
        publish(Snapshot, State#state{driver = undefined, waiting = undefined, released = false})};
handle_info({'EXIT', Driver, normal}, State = #state{driver = Driver}) ->
    {noreply, State#state{driver = undefined}};
handle_info(_Other, State) ->
    {noreply, State}.

%% The driver is linked to the controller, but an exit with the reason `normal'
%% does not end it. A replay that waits would keep the system, the clock and the
%% seeded `rand' of the VM, so the controller stops the replay before it exits.
terminate(_Reason, State = #state{driver = Driver}) ->
    ok = stop_released(),
    case Driver of
        undefined ->
            ok;
        _ ->
            _ = stop_driver(State),
            await_driver(Driver)
    end.

%% A replay that runs asks before its next entry, and gets `stop'.
await_driver(Driver) ->
    receive
        {before_entry, Driver, Asker, Ref, _Index, _Entry} ->
            Asker ! {Ref, stop},
            await_driver(Driver);
        {'EXIT', Driver, _Reason} ->
            ok
    after 10000 ->
        exit(Driver, kill),
        ok
    end.

%% ---------------------------------------------------------------------------
%% Commands
%% ---------------------------------------------------------------------------

%% A command that has no effect gets no snapshot, so a caller of `run/1' would
%% wait for ever. Such a caller gets the current snapshot at once.
takes_effect(Command, #state{run = Run}) when
    Command =:= restart; element(1, Command) =:= to_row; element(1, Command) =:= goto
->
    Run =/= undefined;
takes_effect(release, #state{waiting = Waiting}) ->
    Waiting =/= undefined;
takes_effect(_Command, #state{driver = Driver, released = Released}) ->
    Driver =/= undefined andalso not Released.

apply_command(restart, State) ->
    restart({entries, 0}, State);
apply_command({goto, N}, State) ->
    restart({to, N}, State);
apply_command({to_row, Row}, State = #state{kinds = Kinds}) ->
    restart({to, entries_to(Row, Kinds)}, State);
apply_command(release, State = #state{waiting = {Asker, Ref}}) ->
    Asker ! {Ref, release},
    State#state{waiting = undefined};
apply_command(Command, State = #state{mode = Mode}) ->
    let_apply(State#state{mode = mode(Command, Mode)}).

%% The number of entries that apply up to the action of row `Row': the action of
%% a row is the last row at or before it that the driver caused, and the rows
%% of a step, an operation or a clock advance are entries.
entries_to(_Row, {}) ->
    0;
entries_to(Row, Kinds) ->
    Last = min(Row, tuple_size(Kinds) - 1),
    Action = last_action(Last, Kinds),
    length([
        K
     || I <- lists:seq(0, Action),
        K <- [element(I + 1, Kinds)],
        K =:= s orelse K =:= o orelse K =:= c
    ]).

last_action(I, _Kinds) when I =< 0 -> 0;
last_action(I, Kinds) ->
    case element(I + 1, Kinds) of
        K when K =:= s; K =:= o; K =:= c; K =:= f -> I;
        _ -> last_action(I - 1, Kinds)
    end.

%% Starts the replay again with the mode `Mode'. A replay that runs is stopped
%% first, so that eta releases the system.
restart(_Mode, State = #state{run = undefined}) ->
    State;
restart(Mode, State = #state{driver = undefined, run = Run}) ->
    ok = stop_released(),
    begin_replay(Run, Mode, State);
restart(Mode, State) ->
    ok = stop_released(),
    stop_driver(State#state{restart = Mode}).

%% The last snapshot, with the status of a released system.
published_release(State = #state{snapshot = Snapshot}) ->
    publish(Snapshot#{status => <<"released (real time)">>, next => <<"none">>}, State#state{
        released = true
    }).

begin_replay(Run = {Mod, Trace, Opts}, Mode, State) ->
    Controller = self(),
    Driver = spawn_link(fun() -> drive(Controller, Mod, Trace, Opts) end),
    State#state{run = Run, driver = Driver, waiting = undefined, released = false, mode = Mode}.

%% Stops a replay that waits: the replay ends with `{error, stopped}', and the
%% driver releases the system on the way out.
stop_driver(State = #state{waiting = {Asker, Ref}}) ->
    Asker ! {Ref, stop},
    State#state{waiting = undefined};
stop_driver(State) ->
    State.

%% The entry that the replay waits before applies now, and counts as one of the
%% entries of `{entries, N}'.
let_apply(State = #state{waiting = {Asker, Ref}, mode = Mode}) ->
    Asker ! {Ref, continue},
    State#state{waiting = undefined, mode = applied(Mode)};
let_apply(State) ->
    State.

%% A step that arrives while earlier steps still apply adds one more entry, so
%% that each press of a key applies one entry.
mode(step, {entries, N}) -> {entries, N + 1};
mode(step, _Mode) -> {entries, 1};
mode(next_op, _Mode) -> until_op;
mode(to_end, _Mode) -> to_end.

applied({entries, N}) when N > 0 -> {entries, N - 1};
applied(Mode) -> Mode.

lets_apply({entries, 0}, _Index, _Entry) ->
    false;
lets_apply({entries, N}, _Index, _Entry) ->
    {true, {entries, N - 1}};
lets_apply({to, N}, Index, _Entry) when Index < N ->
    {true, {to, N}};
lets_apply({to, _N}, _Index, _Entry) ->
    false;
lets_apply(until_op, _Index, Entry) ->
    case element(1, eta_run:action(Entry)) of
        op -> false;
        _ -> {true, until_op}
    end;
lets_apply(to_end, _Index, _Entry) ->
    {true, to_end}.

%% A system that a replay released holds the clock, so a new replay can start
%% only after the system stops.
stop_released() ->
    _ = eta_run:stop_released(),
    ok.

wait_for_snapshot(From, State = #state{callers = Callers}) ->
    State#state{callers = [From | Callers]}.

publish(Snapshot0, State0 = #state{snapshot = #{seq := Seq}}) ->
    %% The recording stays with the controller, for an export.
    {Snapshot1, State} =
        case maps:take(recording, Snapshot0) of
            {Rec, Rest} -> {Rest, State0#state{recording = Rec}};
            error -> {Snapshot0, State0}
        end,
    #state{callers = Callers, subscribers = Subs} = State,
    Snapshot = Snapshot1#{seq => Seq + 1},
    [gen_server:reply(From, Snapshot) || From <- Callers],
    [Pid ! {eta_replay, Snapshot} || Pid := _ <- Subs],
    State#state{snapshot = Snapshot, callers = []}.

%% ---------------------------------------------------------------------------
%% The replay
%% ---------------------------------------------------------------------------

drive(Controller, Mod, Trace, Opts) ->
    Total = length(Trace),
    Driver = self(),
    Before = fun(Paused = #{index := Index, entry := Entry}) ->
        Ref = make_ref(),
        Controller ! {before_entry, Driver, self(), Ref, Index, Entry},
        wait(Controller, Driver, Ref, Mod, Opts, Paused#{total => Total})
    end,
    OnRelease = fun(_Released) -> Controller ! {released, Driver} end,
    RunOpts = Opts#{log => messages, before_entry => Before, on_release => OnRelease},
    Result = eta_run:replay(Mod, Trace, RunOpts),
    {Snapshot, Kinds} = snapshot(Mod, RunOpts, Result, #{
        index => applied(Result, Total), total => Total, next => <<"none">>
    }),
    Controller ! {finished, self(), Snapshot#{status => status(maps:get(outcome, Result))}, Kinds},
    ok.

wait(Controller, Driver, Ref, Mod, Opts, Paused) ->
    receive
        {Ref, continue} ->
            continue;
        {Ref, stop} ->
            stop;
        {Ref, release} ->
            release;
        {Ref, snapshot} ->
            #{index := Index, total := Total, entry := Entry, result := Result} = Paused,
            Next = #{index => Index, total => Total, next => text(eta_run:action(Entry))},
            {Snapshot, Kinds} = snapshot(Mod, Opts, Result, Next),
            Controller ! {paused, Driver, Snapshot#{status => <<"paused">>}, Kinds},
            wait(Controller, Driver, Ref, Mod, Opts, Paused)
    end.

%% A released replay applied the entries before the release. Any other replay
%% that ends has applied every entry.
applied(#{outcome := released, trace := Trace}, _Total) -> length(Trace);
applied(_Result, Total) -> Total.

status(ok) -> <<"finished (ok)">>;
status(released) -> <<"stopped after release">>;
status({violation, _}) -> <<"finished (violation)">>;
status({error, stopped}) -> <<"stopped">>;
status(Other) -> <<"finished (", (text(Other))/binary, ")">>.

%% ---------------------------------------------------------------------------
%% Snapshots
%% ---------------------------------------------------------------------------

empty() ->
    #{
        status => <<"no replay">>,
        index => 0,
        total => 0,
        next => <<"none">>,
        seq => 0,
        data => empty_data()
    }.

empty_data() ->
    eta_explore:data(#{
        meta => #{
            outcome => <<"none">>, seed => 0, steps => 0, ops => 0, clock_ms => 0, violation => null
        },
        cols => [#{name => <<"outside">>, id => <<"">>}],
        rows => []
    }).

%% A snapshot holds the recording of the run so far, in the form that the page
%% of `eta_explore` reads, and the position of the replay. The kinds of the rows
%% go to the controller with the snapshot.
snapshot(Mod, Opts, Result, Position) ->
    Rec = #{rows := Rows} = eta_explore:recording(Mod, Opts, Result),
    Focused =
        case maps:get(focus, Opts, undefined) of
            undefined -> Rec;
            Focus -> eta_explore:focus(Rec, focus_names(Focus, Rec))
        end,
    {
        Position#{data => eta_explore:data(Focused), recording => Focused},
        list_to_tuple([K || #{k := K} <- Rows])
    }.

%% An export shows the named processes. Column 0 is the column for events from
%% outside the system, and the page always shows it.
shown(default, Rec) ->
    Rec;
shown(Names, Rec = #{meta := Meta, cols := Cols}) ->
    Numbered = lists:zip(lists:seq(0, length(Cols) - 1), Cols),
    Rec#{
        meta := Meta#{
            focus => [N || {N, #{name := Name}} <- Numbered, N > 0, lists:member(Name, Names)]
        }
    }.

%% `focus' is a list of process names, or a function that tells whether a
%% process name is in the focus.
focus_names(Pred, #{cols := Cols}) when is_function(Pred, 1) ->
    [Name || #{name := Name} <- Cols, Pred(Name)];
focus_names(Names, _Rec) when is_list(Names) ->
    Names.

text(Term) -> unicode:characters_to_binary(io_lib:format("~0tP", [Term, 20])).
