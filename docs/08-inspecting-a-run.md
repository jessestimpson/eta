# Inspecting a run

eta has two tools for inspecting a run:

1. `eta_explore` writes a run as one HTML file.
2. `eta` has functions for the Erlang shell. The functions start a replay that
   pauses before each trace entry, read the paused system, drive the replay,
   and release the system from the harness.

The examples on this page use a harness `my_harness` and these options:

```erlang
Opts = #{seed => 7, max_ops => 25, preload => [my_app]},
#{trace := Trace} = eta_run:run(my_harness, Opts).
```

## Choosing a trace

The page has one row for each event, so a shorter trace gives a page that is
easier to read.

- **A failing run:** shrink the trace first, and inspect the shrunk trace.
  `eta_shrink` returns `verified := true` only when the shrunk trace still
  fails.

  ```erlang
  #{trace := Minimal, verified := true} = eta_shrink:shrink(my_harness, Trace, Opts).
  ```

- **A passing run:** the shrink keeps only traces that fail, so it does not
  apply. Use a small workload, such as a low `max_ops`.
- **A shrink that keeps most entries:** the shrink replays at most `max_tests`
  candidate traces (default 500). In a run with network faults, removing one
  entry changes the random draws of the later entries, and many candidates no
  longer fail. Raise `max_tests`, or run more seeds and inspect the shortest
  failing trace.

## The HTML file

`eta_explore:record/3` replays a trace and returns a recording.
`eta_explore:write/2` writes the recording as one HTML file:

```erlang
{ok, Rec} = eta_explore:record(my_harness, Trace, Opts),
ok = eta_explore:write("run.html", Rec).
```

The options must be the options of the run that produced the trace. With other
options, the replay can take a different path.

The file holds the recording and the page script. It opens in a browser
without a server.

### Layout

| Part | Content |
|---|---|
| Top bar | The outcome, the seed and counts of the run. Find, navigation buttons, and the Processes and Fields menus. |
| Diagram | One column for each process. One row for each event, in run order, with the clock on the right. |
| State table | Below the diagram. The published state of each process after the selected row. |
| Side panel | The operations of the run. The workload, the legend and the keys when no row is selected. The details of the selected row otherwise. |

Drag the border between two parts to resize the parts.

### Rows

| Row | Meaning |
|---|---|
| ◆ shaded | An operation: input from the harness |
| ● | A step of a process. The rows below it happened during the step. |
| → | A message. A sloped arrow is a delayed message. × marks a message that was not delivered. |
| ■ | A timer |
| ◇ | A change of published state |
| clock | The driver advanced the clock |

A numbered bar left of the columns spans an operation and the processes that
the operation started.

A message row is labelled by the tag of the message. When the message is a
record with exactly one field that holds another record, the label names both
records, for example `peace_msg: prepare`.

### State

A process publishes state with `eta_observe`. A run with the option
`log => messages` records each change of published state as a row. The state
table has one row for each field of the state:

| Published state | Fields |
|---|---|
| A map | One field for each key |
| A record | One field for each record field |
| An Elixir struct | One field for each struct field |
| A map with a record or a struct as the value of a key | One field `Key.field` for each field, such as `core.commit_index` |
| Any other term | One field, `state` |

The Fields menu shows and hides fields. A state row is shown only when a shown
field changed in that row. The page keeps the hidden fields for each harness in
the storage of the browser, so a later page of the same harness opens with the
same fields.

Click a cell of the state table to list every change of that field.

The option `log_view` takes a function that reduces the state to a smaller term
before the log records it. The page then needs less space, because each state
row holds the whole state.

### Terms

The side panel pretty prints each term. A tuple that matches a record
definition of a loaded module prints as that record. An Elixir struct prints as
`%Name{field: value}`, with its fields in alphabetical order. A binary that is not text
prints as its size and its first bytes in hexadecimal. Hover a binary to copy
it as Erlang or as hexadecimal. The Raw binaries checkbox shows binaries in the
decimal form that Erlang prints.

### Source

The detail of a row shows the file and the line of the row, and the source
lines around that line, with the line of the row marked. The page colours
Erlang (`.erl`, `.hrl`) and Elixir (`.ex`, `.exs`) source by token: comments,
strings, atoms, variables, keywords, macros and attributes, modules and records,
and numbers.

| Row | Location |
|---|---|
| Message | The call that sent the message |
| Log | The `?ETA_LOG` call |
| Step | The line where the process stopped after the step |

The location is the innermost frame of the stack that is in neither eta nor an
OTP behaviour module. A step of a process that waits inside an OTP behaviour,
such as a `gen_server` between calls, has no location. The page keeps only the
source lines that rows refer to, so a static page and an export contain them.

### Processes

The Processes menu shows and hides columns. `eta_explore:focus/2` sets the
columns that the page shows when it opens:

```erlang
ok = eta_explore:write("run.html", eta_explore:focus(Rec, [<<"server-1">>, <<"server-2">>])).
```

### Descriptions from the harness

Two optional callbacks of `eta_harness` add text to the page:

| Callback | Text on the page |
|---|---|
| `describe/1` | A title, a description of the workload, and a table of facts. The page shows them when no row is selected. |
| `describe_op/1` | One line for each operation, in the operations list and on the operation rows. |

### Keys

| Key | Action |
|---|---|
| ↑ ↓ or k j | Previous or next row |
| { } | Previous or next operation |
| [ ] | Previous or next driver action |
| Esc | Clear the selection |
| ↵ and ⇧+↵ in Find | Next or previous match |

## A replay in the shell

`eta:replay/3` starts a replay that pauses before each trace entry, and prints
its status:

```erlang
eta:replay(my_harness, Trace, Opts).
```

```
paused  entry 0/120  next {op,boot}
```

These functions drive the replay. Each one prints the status after the command.

| Function | Effect |
|---|---|
| `eta:step()` | Apply the next entry. |
| `eta:next_op()` | Apply entries until the next entry is an operation. |
| `eta:to_end()` | Apply every remaining entry. |
| `eta:restart()` | Start the replay again from entry 0. |
| `eta:goto(N)` | Replay from entry 0 and pause after N entries. |
| `eta:to_row(N)` | Replay from entry 0 and pause after the step or operation that contains row N of the page. |
| `eta:release()` | Release the system from the harness. See "Release". |
| `eta:export(File)` | Write the page of the rows up to the current entry as an HTML file. |

The replay options take one more key, `focus`: a list of process names, or a
function from a process name to a boolean. `eta:export/1` shows those processes
when the page opens. `eta:export/2` takes a list of process names.

| Status | Meaning |
|---|---|
| `paused` | The replay waits before an entry. |
| `finished (ok)` | The replay applied every entry, and the run passed. |
| `finished (violation)` | The replay applied every entry, and an invariant failed. |
| `released (real time)` | The system runs without the harness. |
| `stopped after release` | `eta:stop()` stopped the released system. |

## Shell functions

The functions of `eta` read a paused system without sending a message to any
of its processes. Call them from a shell on the node of the replay.

| Function | Result |
|---|---|
| `eta:i()` | Prints the run, the workload and the callbacks of the harness. |
| `eta:procs()` | Prints one line for each process. |
| `eta:i(P)` | Prints the details, stack, queue and state of one process. |
| `eta:pid(P)` | Returns the pid of a process. |
| `eta:state(P)` | Returns the state that a process published. |
| `eta:mailbox(P)` | Returns the messages in the queue of a process. |
| `eta:stack(P)` | Returns the stack of a process. |
| `eta:where(P)` | Prints the file, the line and the source lines where a process is now. |
| `eta:harness()` | Returns the harness state. |
| `eta:next()` | Returns the next trace entry. |
| `eta:status()` | Prints the status of the replay. |

`P` is the scheduler id of a process, its pid, its label from the `labels/1`
callback (as a term or as text), or its registered name.

Example output of `eta:i()` for a peace run, cut short:

```
Run
  Harness     peace_dst
  Seed        1
  State       paused
  Entry       40/120
  Next        {step,3}
  Steps       38
  Operations  2
  Clock       0 ms
  Processes   10 alive, 1 runnable, 0 exited

Callbacks  peace_dst
  Callback       Kind      Exported  Purpose
  init/2         required  yes       Start the system
  generate/2     required  yes       Draw the next operation
  ...
```

## Release

`eta:release()` ends the simulation at the paused entry:

1. The clock switches to real time. It continues from its simulated value.
2. Each pending timer becomes an Erlang timer with the time that it had left.
   This includes messages that the network delayed.
3. The network keeps running, without faults.
4. The scheduler resumes every process.

The system then runs in real time. Call the system's own API to act on it.
The `eta` functions keep working, and each result is a reading of a running
system.

`eta:stop()` calls `terminate/1` of the harness and stops the clock and the
network. `eta:restart()` stops a released system before it starts the replay again.

## Limitations

- One replay per VM. `eta_replay` drives one replay at a time.
- `eta:export/1` writes only the rows up to the current entry of the replay.
- A row has a source location only in a run that records messages, and only
  for code compiled with `eta.hrl` under `-D DST` or transformed by `Eta.Beam`.
- The page colours each source line on its own. A line inside a string that
  spans lines, such as an Elixir heredoc, can be coloured as code.
- The source lines come from the path in the compile information of the module.
  A build that moved the sources has locations and no source lines.
