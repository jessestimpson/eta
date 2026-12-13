-module(eta_explore).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
Writes one run as an HTML page that a person can step through.

The page shows each process of the run as a column and each event of the run
as a row. A message is an arrow from the column of the sender to the column of
the destination. The page is one file. It needs no server and no network.

## Example

```erlang
#{outcome := {violation, _}, shrunk := #{trace := Trace}} = eta_run:sweep(my_harness, Seeds, Opts),
{ok, Recording} = eta_explore:record(my_harness, Trace, Opts),
ok = eta_explore:write("failure.html", Recording).
```

## How a recording is made

`record/3` replays a trace with the option `log => messages`. With that
option, `eta_log` also records:

- each message that a process sends through `eta_net`, with the decision of the
  network: delivered, delayed, dropped, or sent to a process that had exited
- each timer of `eta_time` that fires
- the state that a process published with `eta_observe`, after each step in
  which the state changed

A replay makes no scheduling choice, and the recording draws no random number.
The recorded run is therefore the run of the trace.

`recording/1` builds a recording from a run that the caller made with
`log => messages`. It reads the log of `eta_log`, so the caller must call it
before the next run starts.

## Contents of the page

| Row | Meaning |
|---|---|
| step | The driver stepped a process. The rows below, up to the next action of the driver, happened in that step. |
| op | The driver injected an operation. |
| clock | The driver advanced the clock. |
| message | A process sent a message. A delayed message has a second row, at the time of its arrival. |
| timer | A timer that is not a delayed message fired. |
| state | The state that a process published changed in the step. |
| log | The system or the harness called `eta_log:log/1`. |

The page lists the operations of the run, and has a control that moves to the
previous and to the next operation. Each row shows the clock at that row.

An operation has a span: the rows from the operation to the last step of a
process that the operation created. A bar left of the columns shows each span,
so that operations that overlap in the run overlap on the page. The list of
operations gives the span of each operation in rows and in milliseconds.

## Descriptions

A harness can describe its workload and its operations with the optional
callbacks `c:eta_harness:describe/1` and `c:eta_harness:describe_op/1`.
`record/3` and `recording/3` call them. The page then has the title and the text
of the workload, and a sentence for each operation in place of its term.
`recording/1` does not know the harness and gives no descriptions.

## Source locations

A row can have a source location: a module and a line.

| Row | Location |
|---|---|
| message | The call that sent the message. |
| log | The `?ETA_LOG` call. |
| step | The line where the process stopped after the step. A process that waits inside an OTP behaviour, such as a `gen_server` between calls, has no location. |

The location is the innermost frame of the stack that is in neither eta nor an
OTP behaviour module. See `eta_log:src/1`. The recording keeps the source
lines around each location, read from the path in the compile information of
the module. The page shows the file, the line and those source lines in the
detail of the row.

## Records

The page prints a tuple as a record, such as `#lease{holder = n1, until = 40}`,
when the first element and the size of the tuple match a record definition.
`recording/3` reads the definitions from the `abstract_code` chunk of each
module, so the module must be compiled with `debug_info`. The run option
`records` chooses the modules:

| Value | Modules |
|---|---|
| `loaded` (the default) | every loaded module outside the OTP library directory |
| a list of modules | the modules in the list |
| `none` | no module: every tuple prints as a tuple |

A record name and size that two modules define with different fields prints as
a tuple.

An Elixir struct prints as `%Name{field: value}`, such as
`%Peace.Msg{body: %Peace.Vote{yes: true}, from: n1}`. A struct needs no
definition, so the option `records` does not apply to it. The fields are in
alphabetical order. The other terms keep the Erlang syntax.

The label of a message row is the tag of the message. When the message is a
record, and exactly one field of the record holds another record, the label
also names the inner record. A message `#envelope{to = n2, body = #vote{}}`
therefore has the label `envelope: vote`. A record with no field that holds a
record, or with two or more such fields, has only its tag as the label. For a
`gen_server` cast or call, the rule applies to the request.

A message that is an Elixir struct has the name of the struct as its label. The
rule for an inner record applies to structs too: a message
`%Peace.Msg{body: %Peace.Vote{}}` has the label `Peace.Msg: Peace.Vote`.

## State

A module publishes its state with the attribute `-eta_observe`. See
`eta_observe`. The page has a table with the state of each such process after
the selected row. The table marks the keys that changed in the selected action
of the driver. A click on a cell lists every change of that key.

The table has one row for each field of the state. A map gives one field for
each key. A record gives one field for each record field. A record that is the
value of a key of a map gives one field `Key.field` for each record field. The
reader shows and hides fields with the control "Fields", and the page shows a
state row only when a shown field changed.

The run option `log_view` takes a function of 1 argument. The recording has
the result of the function on the published state. Use it to record a smaller
term for a large state:

```erlang
Opts#{log_view => fun(#{core := Core}) -> #{role => role(Core), epoch => epoch(Core)} end}
```

## Focus

`focus/2` names the processes that matter for a run. The page then opens with
the columns of those processes only. The reader can show the other columns
with the control "Processes".

A column has the label of its process. See `eta_log:label/1` and
`c:eta_harness:labels/1`. A process without a label has its registered name or
its initial call, if the process was alive at the end of the run.

## Limitations

- A message is recorded only in a run with the option `net`. Without a network,
  `eta_net` does not route a send.
- A message that a process sends to a process on the same simulated node with
  the `!` operator of a module without `eta_transform` is not recorded.
- The page shows when a message arrives in the mailbox. It does not show when
  the destination receives the message.
- The page shows the state of a process only for a module with the attribute
  `-eta_observe`. The state is the state after a step. A state that a process
  had during a step and changed again in the same step is not recorded.
- The page shows no source code.
- A term is printed to a depth of 40 and cut at 2000 characters.
- A tuple prints as a record when its first element and its size match a record
  definition. A tuple that only looks like a record also prints as one.
- Every process has a column. A run with many short-lived processes has many
  columns.

*This documentation is LLM-generated. See the AI disclosure in `README.md`.*
""".
-endif.

-export([record/3, recording/1, recording/3, focus/2, html/1, write/2]).
-export([label/3, data/1, record_defs/1, print_structs/3]).

-export_type([recording/0]).

-define(DRIVER, '$eta').
-define(DEPTH, 40).
-define(CHARS, 2000).
%% The key in the process dictionary of the record definitions that text/1 uses
%% while recording/3 runs.
-define(RECORDS, '$eta_explore_records').

-type recording() :: #{
    meta := map(),
    cols := [map()],
    rows := [map()],
    src => map()
}.

-if(?DOCATTRS).
-doc """
Replays `Trace` with the harness `Mod` and returns a recording of the replay.

`Opts` are the options of `eta_run:replay/3`. Give the options of the run that
produced the trace. The function sets `log` to `messages`.

If the outcome of the replay is `{error, Reason}`, the trace does not apply to
the harness and the options, and the function returns `{error, Reason}`.
""".
-endif.
-spec record(module(), [eta_run:entry()], map()) -> {ok, recording()} | {error, term()}.
record(Mod, Trace, Opts) ->
    case eta_run:replay(Mod, Trace, Opts#{log => messages}) of
        #{outcome := {error, Reason}} -> {error, Reason};
        Result = #{outcome := _} -> {ok, recording(Mod, Opts, Result)}
    end.

-if(?DOCATTRS).
-doc """
Returns a recording of the last run. `Result` is the result of that run. The
run must have had the option `log => messages`.
""".
-endif.
-spec recording(map()) -> recording().
recording(Result) ->
    recording(undefined, #{}, Result).

-if(?DOCATTRS).
-doc """
Returns a recording of the last run, as `recording/1` does. `Mod` is the harness
of the run and `Opts` are the options of the run. The recording has the
descriptions of `c:eta_harness:describe/1` and `c:eta_harness:describe_op/1`, if
`Mod` exports them.
""".
-endif.
-spec recording(module() | undefined, map(), map()) -> recording().
recording(Mod, Opts, Result) ->
    eta_log:messages() orelse error({eta_explore, {no_messages, <<"run with log => messages">>}}),
    put(?RECORDS, record_defs(maps:get(records, Opts, loaded))),
    try
        build(Mod, Opts, Result)
    after
        erase(?RECORDS)
    end.

build(Mod, Opts, Result) ->
    Procs = eta_log:procs(),
    Ids = lists:sort(maps:keys(Procs)),
    Index = maps:from_list(lists:zip(Ids, lists:seq(1, length(Ids)))),
    ByPid = maps:from_list([{Pid, maps:get(Id, Index)} || {Id, Pid} <- maps:to_list(Procs)]),
    Entries = clock_first([E || E = #{simulated := true} <- eta_log:profile(), keep(E)], []),
    #{
        meta => (meta(Result))#{
            workload => workload(Mod, maps:get(config, Opts, #{})), harness => harness(Mod)
        },
        cols => [
            #{name => <<"outside">>, id => <<"the driver, or a process outside the run">>}
            | cols(Ids)
        ],
        rows => describe_ops(
            Mod, with_created(rows(Entries, Index, ByPid), op_created(Result, Index))
        ),
        src => sources([Where || #{src := Where = {_, _}} <- Entries])
    }.

%% The source lines around each location that a row refers to, by module. A
%% page shows them in the detail of the row. Only those lines are kept, so a
%% page stays small. A module whose source file cannot be read has a name and no
%% lines.
-define(CONTEXT, 3).

sources(Locations) ->
    ByMod = maps:groups_from_list(fun({Mod, _}) -> Mod end, fun({_, Line}) -> Line end, Locations),
    maps:from_list([
        {atom_to_binary(Mod), source(Mod, lists:usort(Lines))}
     || {Mod, Lines} <- maps:to_list(ByMod)
    ]).

source(Mod, Lines) ->
    Path = source_path(Mod),
    Text =
        case Path of
            undefined -> [];
            _ -> read_lines(Path)
        end,
    Count = length(Text),
    Wanted = lists:usort([
        N
     || L <- Lines, N <- lists:seq(L - ?CONTEXT, L + ?CONTEXT), N >= 1, N =< Count
    ]),
    Numbered = maps:from_list(lists:zip(lists:seq(1, Count), Text)),
    #{
        file => file_name(Mod, Path),
        path => path_text(Path),
        lines => maps:from_list([{integer_to_binary(N), maps:get(N, Numbered)} || N <- Wanted])
    }.

source_path(Mod) ->
    try proplists:get_value(source, Mod:module_info(compile)) of
        undefined -> undefined;
        Source -> Source
    catch
        _:_ -> undefined
    end.

read_lines(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]);
        {error, _} -> []
    end.

file_name(Mod, undefined) -> <<(atom_to_binary(Mod))/binary, ".erl">>;
file_name(_Mod, Path) -> unicode:characters_to_binary(filename:basename(Path)).

path_text(undefined) -> null;
path_text(Path) -> unicode:characters_to_binary(Path).

%% The description of the workload, or `null`. See `c:eta_harness:describe/1`.
workload(Mod, Config) ->
    case optional(Mod, describe, [Config]) of
        #{title := Title, text := Text} = Map ->
            Facts = maps:get(facts, Map, #{}),
            #{
                title => chardata(Title),
                text => chardata(Text),
                facts => [[chardata(K), chardata(V)] || {K, V} <- lists:sort(maps:to_list(Facts))]
            };
        _ ->
            null
    end.

%% Adds the key `d`, the description of `c:eta_harness:describe_op/1`, to each
%% row of an operation that has a description.
describe_ops(Mod, Rows) ->
    [describe_op(Mod, Row) || Row <- Rows].

describe_op(Mod, Row = #{k := o, op := Op}) ->
    Plain = maps:remove(op, Row),
    case optional(Mod, describe_op, [Op]) of
        undefined -> Plain;
        Text -> Plain#{d => chardata(Text)}
    end;
describe_op(_Mod, Row) ->
    Row.

%% The result of an optional callback, or `undefined` if the harness does not
%% export the callback, or if the callback raises.
optional(undefined, _Fun, _Args) ->
    undefined;
optional(Mod, Fun, Args) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, Fun, length(Args)) of
        true ->
            try
                apply(Mod, Fun, Args)
            catch
                _:_ -> undefined
            end;
        false ->
            undefined
    end.

%% Text for the page. A binary or a string is the text. Any other term is
%% printed.
chardata(Bin) when is_binary(Bin) ->
    Bin;
chardata(Atom) when is_atom(Atom) ->
    atom_to_binary(Atom, utf8);
chardata(Term) ->
    try unicode:characters_to_binary(Term) of
        Bin when is_binary(Bin) -> Bin;
        _ -> text(Term)
    catch
        error:badarg -> text(Term)
    end.

-if(?DOCATTRS).
-doc """
Returns the recording with a focus on the processes that `Names` names. The
page then opens with only the columns of those processes, and with only the
rows that concern those processes. The reader can show the other columns.

A name is the text in the header of a column, as a binary, or a label as
`eta_log:label/1` takes it.
""".
-endif.
-spec focus(recording(), [term()]) -> recording().
focus(Recording = #{meta := Meta, cols := Cols}, Names) ->
    Wanted = [eta_log:format(Name) || Name <- Names],
    Numbered = lists:zip(lists:seq(0, length(Cols) - 1), Cols),
    Focus = [N || {N, #{name := Name}} <- Numbered, lists:member(Name, Wanted)],
    Recording#{meta := Meta#{focus => Focus}}.

meta(Result) ->
    #{
        outcome => outcome(maps:get(outcome, Result)),
        violation => violation(maps:get(outcome, Result)),
        seed => text(maps:get(seed, Result, undefined)),
        steps => maps:get(steps, Result, 0),
        ops => maps:get(ops, Result, 0),
        clock_ms => maps:get(clock_ms, Result, 0),
        focus => []
    }.

outcome(ok) -> <<"ok">>;
outcome({violation, _}) -> <<"violation">>;
outcome(Other) -> text(Other).

violation({violation, Violation}) -> text(Violation);
violation(_) -> null.

%% ---------------------------------------------------------------------------
%% Columns
%% ---------------------------------------------------------------------------

cols(Ids) ->
    Labels = eta_log:labels(),
    Hints = eta_log:hints(),
    [#{name => col_name(Id, Labels, Hints), id => id_text(Id)} || Id <- Ids].

col_name(Id, Labels, Hints) ->
    case {maps:find(Id, Labels), maps:get(Id, Hints, undefined)} of
        {{ok, Label}, _} -> Label;
        {error, undefined} -> id_text(Id);
        {error, Name} when is_atom(Name) -> atom_to_binary(Name, utf8);
        {error, {M, F, A}} -> iolist_to_binary(io_lib:format("~ts:~ts/~b", [M, F, A]))
    end.

id_text(Id) when is_integer(Id) -> <<"p", (integer_to_binary(Id))/binary>>;
id_text({fresh, N}) -> <<"p?", (integer_to_binary(N))/binary>>.

%% ---------------------------------------------------------------------------
%% Rows
%% ---------------------------------------------------------------------------

%% The network logs a drop and a delay as a `net` event too. The `message` event
%% of the same send says more, so the `net` event is left out.
keep(#{what := {net, dropped, _, _}}) -> false;
keep(#{what := {net, {delayed, _}, _, _}}) -> false;
keep(_) -> true.

%% The clock fires the timers of an advance before the driver logs the advance.
%% The page shows the advance first, and then the timers that the advance fired.
clock_first([], Done) ->
    lists:reverse(Done);
clock_first([Entry = #{what := {fired, _}} | Rest], Done) ->
    {Fired, After} = lists:splitwith(fun is_fired/1, Rest),
    case After of
        [Clock = #{label := ?DRIVER, what := {clock, _}} | Tail] ->
            clock_first(Tail, lists:reverse([Clock, Entry | Fired], Done));
        _ ->
            clock_first(After, lists:reverse([Entry | Fired], Done))
    end;
clock_first([Entry | Rest], Done) ->
    clock_first(Rest, [Entry | Done]).

is_fired(#{what := {fired, _}}) -> true;
is_fired(_) -> false.

rows(Entries, Index, ByPid) ->
    Numbered = lists:zip(lists:seq(0, length(Entries) - 1), Entries),
    Sent = maps:from_list([
        {Ref, N}
     || {N, #{what := {message, #{fate := {delayed, _, Ref}}}}} <- Numbered
    ]),
    Arrived = maps:from_list([
        {Ref, N}
     || {N, #{what := {fired, #{ref := Ref}}}} <- Numbered, is_map_key(Ref, Sent)
    ]),
    Ctx = #{index => Index, by_pid => ByPid, sent => Sent, arrived => Arrived},
    rows(Entries, 0, Ctx, []).

%% `Stepped` is the column of the process that the driver stepped last, or 0
%% after another action of the driver.
rows([], _Stepped, _Ctx, Rows) ->
    lists:reverse(Rows);
rows([Entry = #{seq := Seq} | Rest], Stepped0, Ctx, Rows) ->
    {Row, Stepped} = row(Entry, Stepped0, Ctx),
    rows(Rest, Stepped, Ctx, [with_src(Row#{q => Seq}, Entry) | Rows]).

%% `x` is the location of the row: the module, as a key of `src`, and the line.
with_src(Row, #{src := {Mod, Line}}) -> Row#{x => [atom_to_binary(Mod), Line]};
with_src(Row, _Entry) -> Row.

row(#{label := ?DRIVER, what := {step, Id}}, _Stepped, #{index := Index}) ->
    Col = maps:get(Id, Index, 0),
    {#{k => s, p => Col}, Col};
row(#{label := ?DRIVER, what := {op, Op}}, _Stepped, _Ctx) ->
    {#{k => o, t => text(Op), op => Op}, 0};
row(#{label := ?DRIVER, what := {clock, Ms}}, _Stepped, _Ctx) ->
    {#{k => c, ms => Ms}, 0};
row(#{label := ?DRIVER, what := {final, Settled}}, _Stepped, _Ctx) ->
    {#{k => f, t => text(Settled)}, 0};
row(#{label := ?DRIVER, what := {state, Id, State}}, Stepped, #{index := Index}) ->
    {#{k => v, p => maps:get(Id, Index, 0), s => state(State)}, Stepped};
row(#{what := {message, Info}}, Stepped, Ctx) ->
    {message_row(Info, Ctx), Stepped};
row(#{what := {fired, Info}}, Stepped, Ctx) ->
    {fired_row(Info, Ctx), Stepped};
row(#{name := Name, what := What}, Stepped, _Ctx) ->
    {#{k => l, p => Stepped, n => Name, t => text(What)}, Stepped}.

%% The columns of the processes that each operation created, in the order of the
%% operations. A trace entry of an operation lists the ids of those processes.
op_created(Result, Index) ->
    [
        [maps:get(Id, Index) || Id <- eta_run:created(Entry), is_map_key(Id, Index)]
     || Entry <- maps:get(trace, Result, []), element(1, eta_run:action(Entry)) =:= op
    ].

%% Adds the key `c`, the columns that the operation created, to each row of an
%% operation. The rows and the trace have the operations in the same order.
with_created(Rows, Created) ->
    with_created(Rows, Created, []).

with_created([], _Created, Done) ->
    lists:reverse(Done);
with_created([Row = #{k := o} | Rows], [Cols | Created], Done) ->
    with_created(Rows, Created, [Row#{c => Cols} | Done]);
with_created([Row = #{k := o} | Rows], [], Done) ->
    with_created(Rows, [], [Row#{c => []} | Done]);
with_created([Row | Rows], Created, Done) ->
    with_created(Rows, Created, [Row | Done]).

harness(Mod) when is_atom(Mod), Mod =/= undefined -> atom_to_binary(Mod);
harness(_Mod) -> null.

%% A state is a list of pairs of a key and a value. A map gives one pair for each
%% key, in the order of the keys. A record gives one pair for each field. A value
%% of a map that is a record gives one pair for each field, with the key
%% `Key.field`. Any other term gives one pair.
state(State = #{'__struct__' := Name}) when is_atom(Name) ->
    {ok, Fields} = record_fields(State),
    [[atom_to_binary(Field), text(Value)] || {Field, Value} <- Fields];
state(State) when is_map(State) ->
    lists:append([fields(text(Key), Value) || {Key, Value} <- lists:sort(maps:to_list(State))]);
state(State) ->
    case record_fields(State) of
        {ok, Fields} -> [[atom_to_binary(Field), text(Value)] || {Field, Value} <- Fields];
        error -> [[<<"state">>, text(State)]]
    end.

fields(Key, Value) ->
    case record_fields(Value) of
        {ok, Fields} ->
            [
                [<<Key/binary, ".", (atom_to_binary(Field))/binary>>, text(V)]
             || {Field, V} <- Fields
            ];
        error ->
            [[Key, text(Value)]]
    end.

%% The fields of a tuple that matches a record definition, in the order of the
%% definition.
record_fields(Term = #{'__struct__' := Name}) when is_atom(Name) ->
    {ok, lists:sort(maps:to_list(maps:remove('__struct__', Term)))};
record_fields(Term) when is_tuple(Term), tuple_size(Term) > 1, is_atom(element(1, Term)) ->
    Key = {element(1, Term), tuple_size(Term) - 1},
    case get(?RECORDS) of
        #{Key := Names} -> {ok, lists:zip(Names, tl(tuple_to_list(Term)))};
        _ -> error
    end;
record_fields(_Term) ->
    error.

message_row(#{from := From, to := To, tag := Tag, msg := Msg, fate := Fate}, Ctx) ->
    Row = #{k => m, a => col(From, Ctx), b => col(To, Ctx), g => label(Tag, Msg), t => text(Msg)},
    case Fate of
        delivered ->
            Row#{f => ok};
        dropped ->
            Row#{f => drop};
        dead ->
            Row#{f => dead};
        {delayed, Ms, Ref} ->
            Row#{f => delay, d => Ms, r => maps:get(Ref, maps:get(arrived, Ctx), null)}
    end.

fired_row(#{ref := Ref, to := To, msg := Msg}, Ctx = #{sent := Sent}) ->
    case maps:find(Ref, Sent) of
        {ok, SentRow} -> #{k => a, m => SentRow, b => col(To, Ctx)};
        error -> #{k => t, b => col(To, Ctx), t => text(Msg)}
    end.

col(Pid, #{by_pid := ByPid}) ->
    maps:get(Pid, ByPid, 0).

text(Term) ->
    Bin = unicode:characters_to_binary(print(Term)),
    case is_binary(Bin) andalso string:length(Bin) =< ?CHARS of
        true -> Bin;
        false when is_binary(Bin) -> <<(string:slice(Bin, 0, ?CHARS))/binary, " ..."/utf8>>;
        false -> iolist_to_binary(io_lib:format("~0P", [Term, ?DEPTH]))
    end.

%% The label of a message is its tag, or the name of the struct when the payload
%% is an Elixir struct. When the payload is a record or a struct, and exactly one
%% field holds another record or struct, the label also names that record or
%% struct, as in `peace_msg: propose`. The payload of a
%% `gen_server` cast or call is the request that it carries.
label(Tag, Msg) ->
    case get(?RECORDS) of
        Defs when is_map(Defs) -> label(Tag, Msg, Defs);
        _ -> label(Tag, Msg, #{})
    end.

%% `Defs' maps the name and the number of fields of each record to its fields.
-doc false.
-spec label(term(), term(), #{{atom(), non_neg_integer()} => [atom()]}) -> binary().
label(Tag, Msg, Defs) ->
    Payload = payload(Msg),
    Outer =
        case Payload of
            #{'__struct__' := Name} when is_atom(Name) -> struct_name(Name);
            _ -> text(Tag)
        end,
    case inner_record(Payload, Defs) of
        {ok, Inner} -> <<Outer/binary, ": ", Inner/binary>>;
        none -> Outer
    end.

payload({'$gen_cast', Request}) -> Request;
payload({'$gen_call', _From, Request}) -> Request;
payload(Msg) -> Msg.

%% The name of the one record or struct in the fields of a record or a struct.
inner_record(Term, Defs) ->
    case fields_of(Term, Defs) of
        {ok, Values} ->
            case [Name || V <- Values, {ok, Name} <- [named(V, Defs)]] of
                [Inner] -> {ok, Inner};
                _ -> none
            end;
        none ->
            none
    end.

fields_of(Term = #{'__struct__' := Name}, _Defs) when is_atom(Name) ->
    {ok, maps:values(maps:remove('__struct__', Term))};
fields_of(Term, Defs) ->
    case is_record_term(Term, Defs) of
        true -> {ok, tl(tuple_to_list(Term))};
        false -> none
    end.

named(#{'__struct__' := Name}, _Defs) when is_atom(Name) -> {ok, struct_name(Name)};
named(Term, Defs) ->
    case is_record_term(Term, Defs) of
        true -> {ok, atom_to_binary(element(1, Term))};
        false -> none
    end.

is_record_term(Term, Defs) when is_tuple(Term), tuple_size(Term) > 1, is_atom(element(1, Term)) ->
    is_map_key({element(1, Term), tuple_size(Term) - 1}, Defs);
is_record_term(_Term, _Defs) ->
    false.

%% Prints a term on one line. A tuple whose first element and size match a known
%% record prints as that record. An Elixir struct prints as `%Name{field: value}`.
print(Term) ->
    print_structs(Term, fun print_plain/1, fun print_plain/1).

print_plain(Term) ->
    case get(?RECORDS) of
        Defs when is_map(Defs), map_size(Defs) > 0 ->
            Fun = fun(Name, Arity) -> maps:get({Name, Arity}, Defs, no) end,
            io_lib_pretty:print(Term, [
                {column, 1},
                {line_length, 1 bsl 30},
                {depth, ?DEPTH},
                {encoding, unicode},
                {record_print_fun, Fun}
            ]);
        _ ->
            io_lib:format("~0tP", [Term, ?DEPTH])
    end.

%% Prints `Term` with `Print`, with each Elixir struct printed as
%% `%Name{field: value}`. `io_lib_pretty` prints a struct as a map, so each struct
%% is replaced by a new reference before the print, and the printed reference is
%% replaced by the struct text after it. `Line` prints the values of the fields
%% of a struct, on one line. `eta` prints with this function too.
-if(?DOCATTRS).
-doc false.
-endif.
-spec print_structs(term(), fun((term()) -> iodata()), fun((term()) -> iodata())) ->
    unicode:chardata().
print_structs(Term, Print, Line) ->
    case hide_structs(Term, []) of
        {_, []} ->
            Print(Term);
        {Plain, Hidden} ->
            Text = unicode:characters_to_binary(Print(Plain)),
            lists:foldl(
                fun({Ref, Struct}, Acc) ->
                    string:replace(Acc, ref_to_list(Ref), struct_text(Struct, Line), all)
                end,
                Text,
                Hidden
            )
    end.

%% Replaces each struct that is not inside another struct with a new reference.
%% The structs inside a struct are printed with the struct.
hide_structs(Term = #{'__struct__' := Name}, Hidden) when is_atom(Name) ->
    Ref = make_ref(),
    {Ref, [{Ref, Term} | Hidden]};
hide_structs([H | T], Hidden0) ->
    {H1, Hidden1} = hide_structs(H, Hidden0),
    {T1, Hidden2} = hide_structs(T, Hidden1),
    {[H1 | T1], Hidden2};
hide_structs(Term, Hidden0) when is_tuple(Term) ->
    {List, Hidden} = hide_structs(tuple_to_list(Term), Hidden0),
    {list_to_tuple(List), Hidden};
hide_structs(Term, Hidden0) when is_map(Term) ->
    {Pairs, Hidden} = hide_structs(maps:to_list(Term), Hidden0),
    {maps:from_list(Pairs), Hidden};
hide_structs(Term, Hidden) ->
    {Term, Hidden}.

struct_text(Struct = #{'__struct__' := Name}, Line) ->
    Fields = [
        [atom_to_binary(Field), ": ", print_structs(Value, Line, Line)]
     || {Field, Value} <- lists:sort(maps:to_list(maps:remove('__struct__', Struct))),
        is_atom(Field)
    ],
    ["%", struct_name(Name), "{", lists:join(", ", Fields), "}"].

%% The name of a struct as Elixir writes it: `Peace.Msg` for the module
%% `'Elixir.Peace.Msg'`, and `:name` for an Erlang module.
struct_name(Name) ->
    case atom_to_binary(Name) of
        <<"Elixir.", Short/binary>> -> Short;
        Other -> <<":", Other/binary>>
    end.

%% The record definitions of the modules, as a map from {Name, number of fields}
%% to the field names. io_lib_pretty asks for a record by its number of fields. `loaded` means every loaded module outside the OTP library directory. A
%% name and arity that two modules define with different fields is left out,
%% because a tuple of that shape cannot be named. `eta' prints with them too.
-if(?DOCATTRS).
-doc false.
-endif.
-spec record_defs(none | loaded | [module()]) -> #{{atom(), non_neg_integer()} => [atom()]}.
record_defs(none) ->
    #{};
record_defs(loaded) ->
    Lib = code:lib_dir(),
    record_defs([M || {M, File} <- code:all_loaded(), is_list(File), not lists:prefix(Lib, File)]);
record_defs(Mods) when is_list(Mods) ->
    All = lists:usort(lists:append([module_records(M) || M <- Mods])),
    Groups = maps:groups_from_list(fun({Key, _}) -> Key end, fun({_, Fields}) -> Fields end, All),
    maps:from_list([{Key, Fields} || {Key, [Fields]} <- maps:to_list(Groups)]).

module_records(Mod) ->
    case code:which(Mod) of
        File when is_list(File) ->
            case beam_lib:chunks(File, [abstract_code]) of
                {ok, {_, [{abstract_code, {raw_abstract_v1, Forms}}]}} ->
                    [
                        {{Name, length(Fields)}, [field_name(F) || F <- Fields]}
                     || {attribute, _, record, {Name, Fields}} <- Forms
                    ];
                _ ->
                    []
            end;
        _ ->
            []
    end.

field_name({typed_record_field, Field, _Type}) -> field_name(Field);
field_name({record_field, _, {atom, _, Name}}) -> Name;
field_name({record_field, _, {atom, _, Name}, _Default}) -> Name.

%% ---------------------------------------------------------------------------
%% The page
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc "Returns the HTML page of a recording.".
-endif.
-spec html(recording()) -> iodata().
html(Recording) ->
    {ok, Page} = file:read_file(filename:join(code:priv_dir(eta), "eta_explore.html")),
    [Before, After] = binary:split(Page, <<"/*DATA*/">>),
    [Before, json(Recording), After].

-if(?DOCATTRS).
-doc "Writes the HTML page of a recording to `File`.".
-endif.
-spec write(file:name_all(), recording()) -> ok | {error, file:posix()}.
write(File, Recording) ->
    file:write_file(File, html(Recording)).

%% The JSON text that the page reads.
-if(?DOCATTRS).
-doc false.
-endif.
-spec data(recording()) -> binary().
data(Recording) ->
    iolist_to_binary(json(Recording)).

%% The data is inside a `script` element, so `<` is written as an escape. The
%% text `</script>` can then not occur in the data.
json(true) ->
    <<"true">>;
json(false) ->
    <<"false">>;
json(null) ->
    <<"null">>;
json(N) when is_integer(N) ->
    integer_to_binary(N);
json(A) when is_atom(A) ->
    json(atom_to_binary(A, utf8));
json(B) when is_binary(B) ->
    [$", json_chars(B, <<>>), $"];
json(L) when is_list(L) ->
    [$[, lists:join($,, [json(E) || E <- L]), $]];
json(M) when is_map(M) ->
    Members = [[json(K), $:, json(V)] || {K, V} <- lists:sort(maps:to_list(M))],
    [${, lists:join($,, Members), $}].

json_chars(<<>>, Acc) ->
    Acc;
json_chars(<<$", Rest/binary>>, Acc) ->
    json_chars(Rest, <<Acc/binary, "\\\"">>);
json_chars(<<$\\, Rest/binary>>, Acc) ->
    json_chars(Rest, <<Acc/binary, "\\\\">>);
json_chars(<<C/utf8, Rest/binary>>, Acc) when C < 16#20; C =:= $<; C =:= 16#2028; C =:= 16#2029 ->
    json_chars(Rest, <<Acc/binary, (escape(C))/binary>>);
json_chars(<<C/utf8, Rest/binary>>, Acc) ->
    json_chars(Rest, <<Acc/binary, C/utf8>>);
json_chars(<<Byte, Rest/binary>>, Acc) ->
    json_chars(Rest, <<Acc/binary, (escape(Byte))/binary>>).

escape(C) ->
    iolist_to_binary(io_lib:format("\\u~4.16.0b", [C])).
