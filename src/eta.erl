-module(eta).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
Functions for an operator who inspects a replay that waits before an entry of
its trace, and who can release the system from the harness.

A replay waits while the function of its option `before_entry` runs (see
`eta_run:replay/3`). `eta_replay` pauses a replay this way. During the wait every
process of the system is suspended, so the functions of this module read a
system that does not change. The functions read process information with
`erlang:process_info/2` and published state with `eta_observe`. They send no
message to a process of the system.

`release/0` hands a paused system to the real scheduler. The system then runs in
real time, without faults and without the harness. The functions of this module
keep working on the released system, and each result is a reading of a system
that runs. `stop/0` stops the released system.

Call the functions from a shell on the node of the replay, for example from a
remote shell.

## Example

```erlang
1> eta:i().
2> eta:procs().
3> eta:i(1).
4> eta:state({peace_dst_1, peace_n1}).
```

## Processes

A function that takes a process accepts any of these forms:

| Form | Example |
|---|---|
| The id that the scheduler gave the process | `3` |
| The pid | `<0.245.0>` |
| The label from the `labels/1` callback of the harness, as a term or as text | `{peace_dst_1, peace_n1}` or `"{peace_dst_1,peace_n1}"` |
| A registered name | `restarter` |

## Functions

| Function | Result |
|---|---|
| `i/0` | Prints the run, the workload and the callbacks of the harness. |
| `procs/0` | Prints one line for each process of the system. |
| `i/1` | Prints the details of one process. |
| `pid/1` | Returns the pid of a process. |
| `state/1` | Returns the state that a process published with `eta_observe`. |
| `mailbox/1` | Returns the messages in the queue of a process. |
| `stack/1` | Returns the stack of a process. |
| `where/1` | Prints the file, the line and the source lines where a process is now. |
| `harness/0` | Returns the harness state. |
| `next/0` | Returns the next entry of the trace. |
| `release/0` | Hands the paused system to the real scheduler. |
| `stop/0` | Calls `terminate/1` of the harness on the released system, and stops the clock. |

## Driving a replay

These functions send commands to `eta_replay`, the controller of the replay.
Each function waits for the snapshot that the controller publishes next, prints
its status, and returns `ok`.

| Function | Command |
|---|---|
| `step/0` | Apply the next entry. |
| `next_op/0` | Apply entries until the next entry is an operation. |
| `to_end/0` | Apply every remaining entry. |
| `restart/0` | Start the replay again from entry 0. |
| `release/0` | Release the system from the harness. |
| `to_row/1` | Replay to a row of the recording. |
| `export/1` | Write the page of the current position. |

`replay/3` starts a replay, `goto/1` replays to a number of entries, and
`status/0` prints the status without a command.

A function returns `{error, not_paused}` when no replay waits and no system is
released.

## Example of a release

```erlang
1> eta:release().
2> eta:procs().
3> eta:state({peace_dst_1, peace_n1}).
4> eta:stop().
```
""".
-endif.

-export([i/0, i/1, procs/0, pid/1, state/1, mailbox/1, stack/1, where/1, harness/0, next/0]).
-export([release/0, stop/0]).
-export([replay/3, step/0, next_op/0, to_end/0, restart/0, to_row/1, goto/1, status/0]).
-export([export/1, export/2]).

%% The callbacks of `eta_harness`, in the order of its documentation.
-define(CALLBACKS, [
    {init, 2, <<"Start the system">>},
    {processes, 1, <<"List scheduled processes">>},
    {generate, 2, <<"Draw the next operation">>},
    {execute, 2, <<"Apply an operation">>},
    {check, 1, <<"Check invariants">>},
    {terminate, 1, <<"Stop the system">>},
    {labels, 1, <<"Name processes">>},
    {check_final, 2, <<"Check the settled system">>},
    {settle_done, 1, <<"Report whether the system has settled">>},
    {shrink_op, 1, <<"Propose smaller operations">>},
    {describe, 1, <<"Describe the workload">>},
    {describe_op, 1, <<"Describe an operation">>}
]).

%% ---------------------------------------------------------------------------
%% The run
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Prints the run that waits, the workload that the harness describes, and the
callbacks of the harness: whether each callback is required and whether the
harness exports it.
""".
-endif.
-spec i() -> ok | {error, not_paused}.
i() ->
    with_paused(fun(Paused) ->
        print_run(Paused),
        print_workload(Paused),
        print_callbacks(Paused)
    end).

-if(?DOCATTRS).
-doc "Returns the harness state of the run that waits.".
-endif.
-spec harness() -> term() | {error, not_paused}.
harness() ->
    with_paused(fun(#{sut := Sut}) -> Sut end).

-if(?DOCATTRS).
-doc "Returns the entry of the trace that applies next.".
-endif.
-spec next() -> eta_run:entry() | {error, not_paused}.
next() ->
    with_paused(fun
        (#{mode := paused, entry := Entry}) ->
            Entry;
        (#{mode := released}) ->
            io:format("Released: no next entry.~n"),
            {error, released}
    end).

print_run(Context = #{mode := paused, index := Index, remaining := Remaining, entry := Entry}) ->
    print_run(Context, [
        {<<"State">>, <<"paused">>},
        {<<"Entry">>, io_lib:format("~b/~b", [Index, Index + 1 + Remaining])},
        {<<"Next">>, term(Entry, 60)}
    ]);
print_run(Context = #{mode := released, index := Index, timers := Timers}) ->
    print_run(Context, [
        {<<"State">>, <<"released (real time)">>},
        {<<"Released">>, io_lib:format("at entry ~b", [Index])},
        {<<"Timers">>, io_lib:format("~b moved to real time", [Timers])}
    ]).

print_run(Context = #{mod := Mod, seed := Seed, procs := Procs, runnable := Runnable}, Position) ->
    #{steps := Steps, ops := Ops, clock_ms := Clock} = Context,
    Alive = [Id || Id := Pid <- Procs, is_process_alive(Pid)],
    Exited = map_size(Procs) - length(Alive),
    Count =
        case Runnable of
            none ->
                io_lib:format("~b alive, ~b exited", [length(Alive), Exited]);
            _ ->
                io_lib:format("~b alive, ~b runnable, ~b exited", [
                    length(Alive), length(Runnable), Exited
                ])
        end,
    io:format("Run~n"),
    rows(
        [{<<"Harness">>, Mod}, {<<"Seed">>, Seed}] ++ Position ++
            [
                {<<"Steps">>, Steps},
                {<<"Operations">>, Ops},
                {<<"Clock">>, io_lib:format("~b ms", [Clock])},
                {<<"Processes">>, Count}
            ]
    ).

print_workload(#{mod := Mod, opts := Opts}) ->
    Config = maps:get(config, Opts, #{}),
    case optional(Mod, describe, [Config]) of
        {ok, #{title := Title, text := Text} = Description} ->
            io:format("~nWorkload  ~ts~n", [Title]),
            [io:format("  ~ts~n", [Line]) || Line <- wrap(Text, 96)],
            case maps:get(facts, Description, #{}) of
                Facts when map_size(Facts) > 0 ->
                    rows([{Key, Value} || Key := Value <- maps:iterator(Facts, ordered)]);
                _ ->
                    ok
            end;
        _ ->
            io:format("~nWorkload  (no describe/1)~n")
    end.

print_callbacks(#{mod := Mod}) ->
    _ = code:ensure_loaded(Mod),
    Optional = eta_harness:behaviour_info(optional_callbacks),
    io:format("~nCallbacks  ~ts~n", [atom_to_binary(Mod)]),
    table(
        [<<"Callback">>, <<"Kind">>, <<"Exported">>, <<"Purpose">>],
        [
            [
                io_lib:format("~ts/~b", [Name, Arity]),
                case lists:member({Name, Arity}, Optional) of
                    true -> <<"optional">>;
                    false -> <<"required">>
                end,
                case erlang:function_exported(Mod, Name, Arity) of
                    true -> <<"yes">>;
                    false -> <<"no">>
                end,
                Purpose
            ]
         || {Name, Arity, Purpose} <- ?CALLBACKS
        ]
    ).

%% ---------------------------------------------------------------------------
%% Processes
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Prints one line for each process of the system: its id, label, pid, status,
queue length, whether the scheduler can step it, and its current function.
""".
-endif.
-spec procs() -> ok | {error, not_paused}.
procs() ->
    with_paused(fun(#{procs := Procs, labels := Labels, runnable := Runnable}) ->
        Rows = [
            [
                integer_to_binary(Id),
                label(Id, Pid, Labels),
                term(Pid, 20),
                status(Pid),
                info(Pid, message_queue_len),
                runnable(Id, Runnable),
                term(info(Pid, current_function), 50)
            ]
         || Id := Pid <- maps:iterator(Procs, ordered)
        ],
        table(
            [
                <<"Id">>,
                <<"Label">>,
                <<"Pid">>,
                <<"Status">>,
                <<"Queue">>,
                <<"Runnable">>,
                <<"Function">>
            ],
            Rows
        )
    end).

-if(?DOCATTRS).
-doc """
Prints the details of one process: its id, label, status, queue length, current
function, stack, the first messages in its queue and the state that it
published.
""".
-endif.
-spec i(term()) -> ok | {error, not_paused | not_found}.
i(Who) ->
    with_process(Who, fun(Id, Pid, #{labels := Labels, runnable := Runnable}) ->
        io:format("Process~n"),
        rows([
            {<<"Id">>, Id},
            {<<"Label">>, label(Id, Pid, Labels)},
            {<<"Pid">>, Pid},
            {<<"Status">>, status(Pid)},
            {<<"Runnable">>, runnable(Id, Runnable)},
            {<<"Queue">>, info(Pid, message_queue_len)},
            {<<"Function">>, term(info(Pid, current_function), 80)}
        ]),
        io:format("~nStack~n"),
        [
            io:format("  ~ts~n", [frame(Frame)])
         || Frame <- lists:sublist(listed(info(Pid, current_stacktrace)), 8)
        ],
        Defs = eta_explore:record_defs(loaded),
        Messages = listed(info(Pid, messages)),
        io:format("~nQueue  ~b~n", [length(Messages)]),
        [io:format("  ~ts~n", [pretty(Message, Defs)]) || Message <- lists:sublist(Messages, 5)],
        case length(Messages) > 5 of
            true ->
                io:format("  ... ~b more (eta:mailbox/1)~n", [
                    length(Messages) - 5
                ]);
            false ->
                ok
        end,
        io:format("~nState~n"),
        case eta_observe:read(Pid) of
            undefined -> io:format("  (not published)~n");
            State -> io:format("  ~ts~n", [pretty(State, Defs)])
        end
    end).

-if(?DOCATTRS).
-doc "Returns the pid of a process. See \"Processes\" for the forms of `Who`.".
-endif.
-spec pid(term()) -> pid() | {error, not_paused | not_found}.
pid(Who) ->
    with_process(Who, fun(_Id, Pid, _Paused) -> Pid end).

-if(?DOCATTRS).
-doc """
Returns the state that a process last published with `eta_observe`, or
`undefined`. The state is the term that the process published, without the
function of the option `log_view`.
""".
-endif.
-spec state(term()) -> term() | {error, not_paused | not_found}.
state(Who) ->
    with_process(Who, fun(_Id, Pid, _Paused) -> eta_observe:read(Pid) end).

-if(?DOCATTRS).
-doc "Returns the messages in the queue of a process, oldest first.".
-endif.
-spec mailbox(term()) -> [term()] | {error, not_paused | not_found}.
mailbox(Who) ->
    with_process(Who, fun(_Id, Pid, _Paused) -> listed(info(Pid, messages)) end).

-if(?DOCATTRS).
-doc "Returns the stack of a process, as `erlang:process_info(Pid, current_stacktrace)`.".
-endif.
-spec stack(term()) -> list() | {error, not_paused | not_found}.
stack(Who) ->
    with_process(Who, fun(_Id, Pid, _Paused) -> listed(info(Pid, current_stacktrace)) end).

-if(?DOCATTRS).
-doc """
Prints the file, the line and the source lines where a process is now, and
returns the module and the line. The location is the innermost frame of the
stack of the process that is in neither eta nor an OTP behaviour module. A
process that waits inside an OTP behaviour, such as a `gen_server` between
calls, has no location. See `eta_log:where/1`.
""".
-endif.
-spec where(term()) ->
    {module(), non_neg_integer()} | {error, no_location | not_paused | not_found}.
where(Who) ->
    with_process(Who, fun(_Id, Pid, _Paused) ->
        case eta_log:where(Pid) of
            undefined ->
                io:format("No location. The process waits inside eta or an OTP behaviour.~n"),
                {error, no_location};
            {Mod, Line} ->
                print_source(Mod, Line),
                {Mod, Line}
        end
    end).

print_source(Mod, Line) ->
    Path =
        try proplists:get_value(source, Mod:module_info(compile)) of
            Source -> Source
        catch
            _:_ -> undefined
        end,
    case Path =/= undefined andalso file:read_file(Path) of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
            io:format("~ts:~b~n", [Path, Line]),
            [
                io:format("~s~5b  ~ts~n", [marker(N, Line), N, lists:nth(N, Lines)])
             || N <- lists:seq(max(1, Line - 3), min(length(Lines), Line + 3))
            ],
            ok;
        _ ->
            io:format("~p:~b (source not found)~n", [Mod, Line])
    end.

marker(Line, Line) -> ">";
marker(_N, _Line) -> " ".

%% ---------------------------------------------------------------------------
%% Driving a replay
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Starts a replay of `Trace` with the harness `Mod` and the options `Opts` of
`eta_run:replay/3`, and waits before the first entry. A replay that runs is
stopped first. See `eta_replay:replay/3`.
""".
-endif.
-spec replay(module(), list(), map()) -> ok.
replay(Mod, Trace, Opts) ->
    print_status(eta_replay:replay(Mod, Trace, Opts)).

-if(?DOCATTRS).
-doc "Applies the next entry of the trace.".
-endif.
-spec step() -> ok.
step() ->
    drive(step).

-if(?DOCATTRS).
-doc "Applies entries until the next entry is an operation.".
-endif.
-spec next_op() -> ok.
next_op() ->
    drive(next_op).

-if(?DOCATTRS).
-doc "Applies every remaining entry.".
-endif.
-spec to_end() -> ok.
to_end() ->
    drive(to_end).

-if(?DOCATTRS).
-doc """
Stops the replay and starts it again from the first entry. A released system is
stopped first.
""".
-endif.
-spec restart() -> ok.
restart() ->
    drive(restart).

-if(?DOCATTRS).
-doc """
Replays the trace from the first entry and pauses after the action of row `Row`
of the recording.
""".
-endif.
-spec to_row(non_neg_integer()) -> ok.
to_row(Row) when is_integer(Row), Row >= 0 ->
    drive({to_row, Row}).

-if(?DOCATTRS).
-doc "Replays the trace from the first entry and pauses after `N` entries.".
-endif.
-spec goto(non_neg_integer()) -> ok.
goto(N) when is_integer(N), N >= 0 ->
    drive({goto, N}).

-if(?DOCATTRS).
-doc "Prints the status of the replay that the controller published last.".
-endif.
-spec status() -> ok.
status() ->
    print_status(eta_replay:snapshot()).

-if(?DOCATTRS).
-doc """
Writes the page of the replay at its current position to `File`, as a static
HTML page that opens without a server. The page shows the processes of the
option `focus`. See `export/2`.
""".
-endif.
-spec export(file:name_all()) -> ok | {error, term()}.
export(File) ->
    export(File, default).

-if(?DOCATTRS).
-doc """
Writes the page of the replay at its current position to `File`. `Shown` is
`default` or a list of process names, as the page writes them, such as
`<<"{peace_dst_1,peace_n1}">>`. The page shows those processes when it opens.
""".
-endif.
-spec export(file:name_all(), default | [binary()]) -> ok | {error, term()}.
export(File, Shown) ->
    case eta_replay:export(Shown) of
        {error, no_replay} ->
            io:format("No replay. Start one with eta:replay/3.~n"),
            {error, no_replay};
        {ok, _Name, Page} ->
            case file:write_file(File, Page) of
                ok ->
                    #{index := Index, total := Total} = eta_replay:snapshot(),
                    io:format("Wrote ~ts (~b bytes, entry ~b/~b)~n", [
                        File, iolist_size(Page), Index, Total
                    ]);
                {error, Reason} = Error ->
                    io:format("Write failed: ~ts: ~tp~n", [File, Reason]),
                    Error
            end
    end.

drive(Command) ->
    case whereis(eta_replay) of
        undefined ->
            io:format("No replay. Start one with eta:replay/3.~n"),
            {error, no_replay};
        _ ->
            print_status(eta_replay:run(Command))
    end.

print_status(#{status := Status, index := Index, total := Total, next := Next}) ->
    io:format("~ts  entry ~b/~b  next ~ts~n", [Status, Index, Total, Next]).

%% ---------------------------------------------------------------------------
%% Release
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Hands the paused system to the real scheduler and returns `ok`.

The replay ends with the outcome `released`. The system then runs in real time:

- The clock continues from its simulated value at the speed of the real clock.
- Each pending timer, including each message that the network had delayed,
  fires when the time that it had left has passed.
- The network delivers every message at once. No drop, delay or busy link
  applies. A cut stays.
- No invariant is checked, and no entry is recorded.

See `eta_run:replay/3` for the full list. Call `stop/0` to stop the system.
""".
-endif.
-spec release() -> ok | {error, term()}.
release() ->
    with_paused(fun
        (#{mode := released}) ->
            io:format("Already released.~n"),
            {error, released};
        (#{mode := paused, driver := Driver}) ->
            release_paused(Driver)
    end).

release_paused(Driver) ->
    Ref = monitor(process, Driver),
    Driver ! {'$eta_release', self(), Ref},
    receive
        {Ref, released} ->
            demonitor(Ref, [flush]),
            #{timers := Timers} = eta_run:released(),
            io:format(
                "Released at ~b ms. ~b timers moved to real time. Stop with eta:stop().~n",
                [eta_time:now_ms(), Timers]
            ),
            case whereis(eta_replay) of
                undefined -> ok;
                _ -> print_status(eta_replay:snapshot())
            end;
        {'DOWN', Ref, process, Driver, Reason} ->
            {error, Reason}
    end.

-if(?DOCATTRS).
-doc """
Stops a released system: calls `terminate/1` of the harness, and stops the
clock and the network. Returns `ok`, or `{error, not_released}` when no system is released.
""".
-endif.
-spec stop() -> ok | {error, not_released}.
stop() ->
    case eta_run:stop_released() of
        {error, not_released} ->
            io:format("Not released.~n"),
            {error, not_released};
        Answer ->
            case Answer of
                ok ->
                    io:format("Stopped.~n");
                {error, {terminate, Class, Reason}} ->
                    io:format("Stopped. terminate/1 raised ~tp:~tp~n", [
                        Class, Reason
                    ])
            end,
            %% The process of the replay published its last snapshot before it
            %% exited, so the status below is the status that the page shows.
            case whereis(eta_replay) of
                undefined -> ok;
                _ -> print_status(eta_replay:snapshot())
            end
    end.

%% ---------------------------------------------------------------------------
%% Finding the run and a process
%% ---------------------------------------------------------------------------

with_paused(Fun) ->
    case context() of
        undefined ->
            io:format(
                "No paused replay or released system. Start a replay with eta:replay/3.~n"
            ),
            {error, not_paused};
        Paused ->
            Fun(Paused)
    end.

%% The paused replay or the released system, with the keys that every function
%% reads: `mode', `procs', `labels', `runnable' and `clock_ms'.
context() ->
    case eta_run:paused() of
        undefined ->
            case eta_run:released() of
                undefined ->
                    undefined;
                Released ->
                    Released#{mode => released, runnable => none, clock_ms => eta_time:now_ms()}
            end;
        Paused = #{sched := Sched} ->
            Paused#{
                mode => paused,
                procs => eta_sched:procs(Sched),
                labels => eta_log:labels(),
                runnable => eta_sched:runnable(Sched)
            }
    end.

with_process(Who, Fun) ->
    with_paused(fun(Paused = #{procs := Procs, labels := Labels}) ->
        case find(Who, Procs, Labels) of
            {Id, Pid} ->
                Fun(Id, Pid, Paused);
            not_found ->
                io:format(
                    "No process matches ~tp. List processes with eta:procs().~n", [
                        Who
                    ]
                ),
                {error, not_found}
        end
    end).

find(Id, Procs, _Labels) when is_integer(Id), is_map_key(Id, Procs) ->
    {Id, maps:get(Id, Procs)};
find(Pid, Procs, _Labels) when is_pid(Pid) ->
    first([{Id, P} || Id := P <- Procs, P =:= Pid]);
find(Name, Procs, Labels) ->
    Texts = [label_text(Name), eta_log:format(Name)],
    ByLabel = [
        {Id, maps:get(Id, Procs)}
     || Id := Label <- Labels, lists:member(Label, Texts), is_map_key(Id, Procs)
    ],
    ByName = [
        {Id, P}
     || is_atom(Name),
        Id := P <- Procs,
        erlang:process_info(P, registered_name) =:= {registered_name, Name}
    ],
    first(ByLabel ++ ByName).

first([Found | _]) -> Found;
first([]) -> not_found.

%% `eta_log:labels/0' gives each label as the text of the term.
label_text(Text) when is_binary(Text) -> Text;
label_text(Term) ->
    case io_lib:printable_unicode_list(Term) of
        true -> unicode:characters_to_binary(Term);
        false -> iolist_to_binary(io_lib:format("~0tp", [Term]))
    end.

label(Id, Pid, Labels) ->
    case Labels of
        #{Id := Label} ->
            Label;
        _ ->
            case erlang:process_info(Pid, registered_name) of
                {registered_name, Name} -> atom_to_binary(Name);
                _ -> <<"">>
            end
    end.

%% ---------------------------------------------------------------------------
%% Process information
%% ---------------------------------------------------------------------------

info(Pid, Item) ->
    case erlang:process_info(Pid, Item) of
        {Item, Value} -> Value;
        undefined -> exited
    end.

status(Pid) ->
    case info(Pid, status) of
        exited -> <<"exited">>;
        Status -> atom_to_binary(Status)
    end.

listed(exited) -> [];
listed(List) -> List.

frame({Mod, Fun, Arity, Location}) ->
    Where =
        case {proplists:get_value(file, Location), proplists:get_value(line, Location)} of
            {undefined, _} -> <<"">>;
            {File, undefined} -> io_lib:format(" (~ts)", [filename:basename(File)]);
            {File, Line} -> io_lib:format(" (~ts:~b)", [filename:basename(File), Line])
        end,
    io_lib:format("~ts:~ts/~tp~ts", [Mod, Fun, arity(Arity), Where]).

arity(Args) when is_list(Args) -> length(Args);
arity(Arity) -> Arity.

yes_no(true) -> <<"yes">>;
yes_no(false) -> <<"no">>.

%% A released system has no scheduler, so no process is runnable or not.
runnable(_Id, none) -> <<"-">>;
runnable(Id, Runnable) -> yes_no(lists:member(Id, Runnable)).

%% ---------------------------------------------------------------------------
%% Printing
%% ---------------------------------------------------------------------------

%% A term on one line, cut to `Max' characters.
term(Term, Max) ->
    Text = unicode:characters_to_binary(io_lib:format("~0tP", [Term, 12])),
    case string:length(Text) > Max of
        true -> [string:slice(Text, 0, Max - 3), <<"...">>];
        false -> Text
    end.

text(Value) when is_binary(Value) -> Value;
text(Value) when is_atom(Value) -> atom_to_binary(Value);
text(Value) when is_integer(Value) -> integer_to_binary(Value);
text(Value) when is_pid(Value) -> list_to_binary(pid_to_list(Value));
text(Value) ->
    case io_lib:char_list(Value) of
        true -> unicode:characters_to_binary(Value);
        false -> unicode:characters_to_binary(io_lib:format("~0tp", [Value]))
    end.

%% A term over several lines, indented by 2 spaces. A tuple whose first element
%% and size match a record of a loaded module prints as that record. An Elixir
%% struct prints as `%Name{field: value}`, on one line.
pretty(Term, Defs) ->
    Fun = fun(Name, Arity) -> maps:get({Name, Arity}, Defs, no) end,
    Opts = [{depth, 40}, {encoding, unicode}, {record_print_fun, Fun}],
    eta_explore:print_structs(
        Term,
        fun(T) -> io_lib_pretty:print(T, [{column, 3}, {line_length, 100} | Opts]) end,
        fun(T) -> io_lib_pretty:print(T, [{column, 1}, {line_length, 1 bsl 30} | Opts]) end
    ).

%% Text in lines of at most `Width' characters, broken at spaces.
wrap(Text, Width) ->
    Words = string:lexemes(unicode:characters_to_binary(Text), " "),
    {Lines, Last} = lists:foldl(
        fun
            (Word, {Done, <<>>}) ->
                {Done, Word};
            (Word, {Done, Line}) ->
                case string:length(Line) + 1 + string:length(Word) > Width of
                    true -> {[Line | Done], Word};
                    false -> {Done, <<Line/binary, " ", Word/binary>>}
                end
        end,
        {[], <<>>},
        Words
    ),
    lists:reverse([Last | Lines]).

%% Name and value pairs, with the names in one column.
rows(Pairs) ->
    Width = lists:max([string:length(text(Name)) || {Name, _} <- Pairs]),
    [
        io:format("  ~ts  ~ts~n", [string:pad(text(Name), Width), text(Value)])
     || {Name, Value} <- Pairs
    ],
    ok.

%% A table with a header, each column as wide as its widest cell.
table(Header, Rows) ->
    Cells = [[text(Cell) || Cell <- Row] || Row <- [Header | Rows]],
    Widths = lists:foldl(
        fun(Row, Acc) -> [max(W, string:length(C)) || {W, C} <- lists:zip(Acc, Row)] end,
        [0 || _ <- Header],
        Cells
    ),
    [
        io:format("  ~ts~n", [
            string:trim(
                lists:join(<<"  ">>, [string:pad(C, W) || {C, W} <- lists:zip(Row, Widths)]),
                trailing
            )
        ])
     || Row <- Cells
    ],
    ok.

%% Calls an optional callback of the harness. A callback that is not exported or
%% that raises gives `error'.
optional(Mod, Fun, Args) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, Fun, length(Args)) of
        true ->
            try apply(Mod, Fun, Args) of
                Value -> {ok, Value}
            catch
                _:_ -> error
            end;
        false ->
            error
    end.
