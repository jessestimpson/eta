-module(eta_transform).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
A `parse_transform` that points a module's timer and clock calls at `eta_time`
(design: `docs/design.md`).

Nothing else about the module changes, and the rewrite is a pure call-target
substitution: `erlang:send_after(T, D, M)` becomes `eta_time:send_after(T, D, M)`,
and so on for the table below.

## Passes

A module never names more than one `parse_transform`. The extra passes are
controlled by attributes rather than by naming another transform:

1. **Timer and clock rewriting** — the table below, applied always.
2. **Message sending** — points `!` and the `cast`/`reply` functions at
   `eta_net`, so a simulated network can drop, delay or cut them. Applied unless
   the module declares `-eta_net(false)`; see below.
3. **Receive timeouts** — puts `receive ... after T` on the virtual clock.
   Applied unless the module declares `-eta_after(false)`; see below.
4. **State observability** — applied only to a module declaring
   `-eta_observe(all)` or `-eta_observe({Record, Fields})`, which republishes the
   state on every `gen_server` or `gen_statem` callback return so a simulation can
   read it while the process is suspended. See `eta_observe`.
5. **`gen_statem` state time-outs** — takes `{state_timeout, ...}` out of a
   callback's returned action list and arms a virtual deadline instead, and
   prepends the clause that delivers it. Applied to every module declaring
   `-behaviour(gen_statem)`. See `eta_statem`.
6. **`gen_fsm` time-outs** — takes the `Timeout` off a callback's return and
   arms a virtual deadline instead; `gen_fsm` delivers it itself. Applied to
   every module declaring `-behaviour(gen_fsm)`. See `eta_fsm`.
7. **Preemption points** — puts a call of `eta_sched:preempt/0` before each
   call that the module names in `-eta_preempt(...)`. Applied only to a module
   that declares the attribute. See "Preemption points" below.

They live here rather than in modules of their own for a build reason, and it is
worth recording because it cost a broken CI run to find. **Mix does not reliably
order a module after more than one `parse_transform`.** With two attributes on
one module, an incremental build where both the transform and that module
changed failed with `undefined parse transform` roughly two times in three —
nondeterministically, so it looked intermittent before it was pinned down. One
attribute is ordered correctly; two are not.

Delegating from here to a separate module does not reliably help either. Mix
must compile a transform before anything that uses it and does not track a
runtime call as a dependency, so within this project the hazard just moves down
a level. Merging is what removes it.

So: **never give a module two parse transforms.** If a module needs another
pass, add it here and gate it on an attribute.

## Virtualising `receive ... after`

On by default. The rewrite turns

```erlang
receive Pat -> Body after T -> Timeout end
```

into a receive whose timeout is an ordinary message clause, armed through
`eta_time:arm_after/2`. Under `eta_sched` the waiting process is correctly
unrunnable until the virtual clock delivers it, so a 60-second timeout costs
microseconds instead of a minute — and, more importantly, fires at a point the
schedule chose.

`after 0` is left alone. It is a mailbox poll rather than a wait, never blocks,
and never consults a clock; routing it through the timer wheel would turn a
non-blocking poll into a blocking one.

**Why it is on by default.** `after` is the one real-time dependence a system
can hold without naming a function, so leaving it to an attribute means a module
compiled with this transform can still wake on the wall clock with nothing
reporting it. The call-rewriting pass is unconditional for the same reason;
there is no principled line that puts `erlang:send_after/3` on one side of it
and `after` on the other.

**`-eta_after(false).` opts out**, for a module where the cost is measurable. It
is a ref, an `update_counter` and two inserts to arm, and a `take` to cancel.
No mailbox scan: `eta_time:disarm_after/2` skips its flush when the cancel
succeeded, because a timer removed before it fired never sent anything. Worth
knowing about before putting it on a hot receive loop, and not worth thinking
about otherwise.

### Why the timeout being an ordinary clause does not change the semantics

Worth stating, because it looks as though it should. Native `after` is a
*fallback*: it fires only when no queued message matches. The rewrite makes the
timeout an ordinary clause, and a `receive` takes the first message matching
*any* clause — so it appears to compete on arrival order rather than deferring.

It does not diverge, because arrival order and time order are the same order.
The `{'$eta_after', Ref}` message is appended *at* the deadline, so any message
that would have satisfied native `after` before it elapsed is necessarily older
in the mailbox and is scanned first. A message arriving after the deadline sits
behind a timeout that native would already have fired. Stale timeouts from an
earlier receive cannot match, because of the ref guard, and `disarm_after/2`
flushes one that fired just as a real message landed.

A two-stage rewrite — poll with `after 0` first, arm only on a miss — would make
that structural rather than emergent, and would skip arming when a message is
already waiting. It is deliberately not done. The poll still walks the whole
mailbox before failing, so a miss scans twice, and a miss is the deep selective
receive `gen_server:call/3` produces. It also duplicates every clause body into
both receives. With the flush gone from the hit path there is little left to
win.

## Preemption points

A step of `eta_sched` runs a process until the process blocks in a `receive`.
The code of one callback is therefore atomic in a run, and it is not atomic on
the BEAM. A module that shares state with another process outside of messages
declares which calls are preemption points:

```erlang
-eta_preempt([ets, atomics]).
```

The value is a list. Each element is a module, or `{Module, Function, Arity}`:

| Element | Calls that become preemption points |
|---|---|
| `ets` | Every qualified call of a function of `ets` in this module. |
| `{ets, insert, 2}` | Every qualified call of `ets:insert/2` in this module. |

A qualified call can have a variable in the place of the function, for example
`ets:Step(T, Key)`. The pass cannot know the function of such a call:

- With the element `ets`, the call is a preemption point.
- With the element `{ets, insert, 2}`, the call is a preemption point if it has
  2 arguments, because the function can be `insert`.

The pass turns `ets:insert(T, Row)` into
`begin eta_sched:preempt(), ets:insert(T, Row) end`. The pass runs first, so the
other passes still rewrite the call. `eta_sched:preempt/0` yields with the
probability of the `preempt` option of `eta_run:run/2`, which is 0.0 by
default. A module with the attribute therefore behaves as before until a run
sets the option.

- The attribute names the calls in the module that declares it. A call in
  another module, or in OTP, is not a preemption point.
- `fun ets:insert/2` and `apply(ets, insert, Args)` are not calls of the form
  `ets:insert(...)`, and the pass does not change them. The pass also does not
  change a call with a variable in the place of the module, such as
  `Mod:insert(T, Row)`.
- A module without the transform ignores the attribute.
- Any other value of the attribute is a compile error.

## Enabling it

Include the header, which carries the attribute behind the `DST` define:

```erlang
-include_lib("eta/include/eta.hrl").
```

and compile the simulation build with `{d, 'DST'}`. Per-module and opt-in, so
there is no way to ship it by accident and no runtime cost when it is off. The
same header defines `?ETA_LOG` and `?ETA_LABEL`; see `eta_log`.

Even when it *is* on, `eta_time` delegates to `erlang` unless a virtual clock is
running — so a module built with the transform behaves normally outside a
simulation.

## What is rewritten

| From | To |
|---|---|
| `erlang:send_after/3,4` | `eta_time:send_after/3,4` |
| `erlang:start_timer/3,4` | `eta_time:start_timer/3,4` |
| `erlang:cancel_timer/1,2` | `eta_time:cancel_timer/1,2` |
| `erlang:read_timer/1` | `eta_time:read_timer/1` |
| `erlang:monotonic_time/0,1` | `eta_time:monotonic_time/0,1` |
| `erlang:system_time/0,1` | `eta_time:system_time/0,1` |
| `erlang:timestamp/0` | `eta_time:timestamp/0` |
| `os:system_time/0,1` | `eta_time:system_time/0,1` |
| `os:timestamp/0` | `eta_time:timestamp/0` |
| `timer:sleep/1` | `eta_time:sleep/1` |
| `calendar:universal_time/0` | `eta_time:universal_time/0` |
| `rand:uniform/0,1`, `uniform_real/0`, `normal/0,2`, `bytes/1`, `seed/1,2` | `eta_rand:*` |
| `crypto:strong_rand_bytes/1` | `eta_rand:strong_rand_bytes/1` |
| `erlang:is_process_alive/1` | `eta_sched:is_alive/1` |
| `proc_lib:start/3,4,5`, `start_link/3,4,5`, `start_monitor/3,4,5` | `eta_sched:plib_start*` |
| `gen:start/5,6` | `eta_sched:gen_start/5,6` |
| `application:start/1,2`, `ensure_all_started/1,2,3` | `eta_app:*` |
| `file:read_file/1`, `write_file/2,3`, `make_dir/1`, `del_dir/1`, `delete/1`, `rename/2`, `list_dir/1`, `read_file_info/1,2`, `read_link_info/1,2`, `get_cwd/0` | `eta_file:*` |
| `write_file/2`, `delete/1` and `rename/2` of `prim_file` | `eta_file:*` |
| `filelib:ensure_dir/1`, `is_file/1`, `is_dir/1`, `is_regular/1`, `file_size/1`, `last_modified/1` | `eta_file:*` |
| `file:open/2`, `write/2`, `pwrite/3`, `truncate/1`, `sync/1`, `datasync/1`, `close/1` | `eta_disk:*` |
| `dets:open_file/2`, `close/1`, `sync/1`, `lookup/2`, `member/2`, `insert/2`, `delete/2`, `delete_object/2`, `delete_all_objects/1`, `select/2`, `select_delete/2`, `foldl/3`, `to_ets/2`, `info/2` | `eta_dets:*` |

Each of the last group is a call that waits on a process the scheduler doesn't
own, or a process that never runs:

- **`is_process_alive/1`** on another process is a signal the target answers when
  it next runs, and under a run it is suspended.
- **`proc_lib`'s starts and `gen:start`** spawn inside OTP, so the child is adopted
  with nothing in its mailbox and never runs. `gen:start` is the start every
  `gen`-based behaviour goes through, a library's own included.
- **`application` starts, `file_server`'s `file` functions and `dets`** are calls
  into VM services: `application_controller`, `file_server_2`, and a DETS table's
  own process.

## Sending

The network pass rewrites, unless the module declares `-eta_net(false)`:

| From | To |
|---|---|
| `Dest ! Msg` | `eta_net:send(Dest, Msg)` |
| `erlang:send/2,3` | `eta_net:send/2,3` |
| `gen_server:cast/2` | `eta_net:cast/2` |
| `gen_statem:cast/2` | `eta_net:cast/2` |
| `gen_fsm:send_event/2`, `send_all_state_event/2` | `eta_net:send_event/2`, `send_all_state_event/2` |
| `gen_server:reply/2` | `eta_net:reply/2` |
| `gen_statem:reply/1,2` | `eta_net:reply/1,2` |
| `gen_fsm:reply/2` | `eta_net:reply/2` |
| `erlang:monitor/2,3` | `eta_net:monitor/2,3` |
| `erlang:demonitor/1,2` | `eta_net:demonitor/1,2` |
| `erlang:node/0,1`, `nodes/0,1`, `is_alive/0`, `disconnect_node/1`, `monitor_node/2,3` | `eta_net`, same names |
| `erlang:send_nosuspend/2,3` | `eta_net:send_nosuspend/2,3` |
| `net_kernel:monitor_nodes/1,2`, `connect_node/1` | `eta_net`, same names |
| `net_kernel:disconnect(Node)` | `eta_net:disconnect_node/1` |
| `net_adm:ping/1` | `eta_net:ping/1` |
| Elixir's `Node.self/0`, `list/0,1`, `connect/1`, `disconnect/1`, `ping/1`, `alive?/0` | `eta_net`'s equivalents |

`!` is the one rewrite that is not a call.

**Namespaces and `rpc`.** The same pass gives each simulated node its own
registered names, named ETS tables and `persistent_term` keys, and runs `rpc` and
`erpc` on the node they name:

| From | To |
|---|---|
| `erlang:register/2`, `unregister/1`, `whereis/1`, `registered/0`, `process_info/2` | `eta_ns`, same names |
| `ets:new/2` | `eta_ns:ets_new/2` |
| `ets:F(Tab, ...)`, for every function that takes a table | the same call, with `eta_ns:tab(Tab)` |
| `persistent_term:get/1,2`, `put/2`, `erase/1` | `eta_ns:pt_get/1,2`, `pt_put/2`, `pt_erase/1` |
| a name passed to `gen:call`, `sys`, `supervisor`, a `stop`, or a timer | the same call, with `eta_ns:dest(Name)` |
| `rpc:call/4,5`, `rpc:cast/4` | `eta_rpc`, same names |
| `erpc:call/2,3,4,5`, `erpc:cast/2,4` | `eta_rpc:erpc_call`, `erpc_cast` |

`process_info/2` asking for anything but `registered_name` is left alone. See
`eta_ns` and `eta_rpc`.

**Why node identity is in this pass.** Every simulated node is the same real
node, so a system asking `node()` gets one answer for the whole cluster, and one
asking `node(Pid) == node()` thinks every process is local. `eta_net` answers from
its topology instead — see "Node identity" there. The bare auto-imported forms
are rewritten on the same terms as `monitor/2`.

**`node()` in a guard** cannot be a call to `eta_net`, so the clauses around it
are rewritten first: the node is read just before the clauses are tried and the
guard compares against that. **`node(X)` in a guard is refused at compile time**,
with the line, because `X` is usually bound by the clause's own pattern and there
is nowhere to read it first. Move that test into the body.

**Why monitors are in this pass.** A link failure fires every monitor held across
it, and a monitor is made by a BIF inside the system under test — so a simulated
network can only know one exists by being what creates it. Without the rewrite a
partition is invisible to the code that detects peers, which is most of the code
that matters. `eta_net:monitor/2` simulates only a monitor whose ends are placed
on different simulated nodes and leaves every other one a plain `erlang:monitor`,
so the rewrite changes nothing for a module that is not part of a topology.

The monitor BIFs are auto-imported, so a bare `monitor(process, Pid)` is rewritten
too — on the same terms as the bare spawns below: only when the module does not
define that name itself. `eta_net:send/2` returns `Msg`, which
is what `!` evaluates to, so the substitution is value-preserving.

`eta_net` delegates to `erlang:send/2` unless a network is running, so this pass
changes nothing about a run that does not start one. What it *does* change is who
can be faulted later: routing has to be uniform per channel, because a direct
send can overtake a delayed one, and module-granular rewriting is what makes that
safe. See `eta_net`.

`gen_server:call/2,3` and `gen_statem:call/2,3` are both rewritten to
`eta_net:call/2,3`, which routes the request. The **reply** leg is reached from
the other end, and how depends on the behaviour:

- In a module declaring `-behaviour(gen_server)`, every `handle_call/3` clause is
  wrapped so a `{reply, R, S}` return becomes a routed `eta_net:reply(From, R)`
  and a `{noreply, S}`.
- In a module declaring `-behaviour(gen_statem)`, every state callback is wrapped
  so a `{reply, From, R}` action in the returned action list is sent through
  `eta_net:reply/2` and removed from the list. See `eta_net:statem_return/1`.

Both legs are then ordinary network traffic and can be faulted independently —
which is what makes "the work happened, the caller never learned it did" a
reachable state. See `eta_net:call/3`.

`gen_statem`'s starts are gated like `gen_server`'s, through
`eta_sched:statem_start_link/3` and friends; `gen_fsm`'s through
`eta_sched:fsm_start_link/3` and friends, and its `send_event_after/2`,
`start_timer/2` and `cancel_timer/1` go to `eta_fsm`.

**State time-outs are virtualised**, by the fifth pass and `eta_statem`. That is
a `gen_statem`-shaped hole the other passes cannot reach, because the timer is
armed inside `gen_statem` rather than by anything this transform rewrites, and
the answer is to take the action out of the callback's return before OTP sees it.

`gen_server:send_request/2,4` and `gen_statem:send_request/2,4` are rewritten to
`eta_net:send_request/2,4`, and the `wait_response`, `receive_response` and
`check_response` functions of both behaviours to the `eta_net` functions of the
same name. The request is routed as the request of a call is, and the reply
comes back through the same two passes. See `eta_net:send_request/2`.

**What `gen_statem` support still does not include.** `hibernate`; and the *other* two kinds
of time-out — event time-outs and generic (`{timeout, Name}`) ones — which raise
while a clock is running rather than staying quietly on the real one. See
`eta_statem` for why they cannot simply be left alone. `init/1` returning
something other than `{ok, State, Data}` or `{ok, State, Data, Actions}` is
refused by `eta_sched:statem_start_link/3` rather than guessed at.

## What raises rather than being rewritten

Everything `eta_net` cannot yet put on the network raises, so the boundary is
discoverable by using it instead of by reading a table.

| | when |
|---|---|
| `gen_server:abcast`, `multi_call` | at run time, while a network is running |
| `gen_fsm`'s `sync_send_event`/`sync_send_all_state_event` | the same |
| every client-side function of `gen_event` | the same |
| `erlang:nodes/2`, Elixir's `Node.monitor/2,3` | the same |
| a module declaring `-behaviour(gen_event)` | at **compile** time |
| `node(X)` in a guard | at **compile** time |

The last one is a property of the module rather than of a code path: a handler's
reply is produced inside the event manager, which is neither the module this
transform rewrote nor a process it can reach — so every call answered by such a
module would come around the network, in every run. `-eta_net(false).` opts the
module out of this pass and keeps the rest.

The runtime ones are runtime because a module may hold one on a path no
simulation reaches, and refusing to compile it would block adoption over code the
run never executes. Both are inert without a network.

## Only *qualified* calls are rewritten

`erlang:monotonic_time()` is rewritten; a bare `monotonic_time()` is not. None of
these are auto-imported, so an unqualified call is a call to a function the module
defines itself — rewriting it would break the module. Code that wants to be
simulated must therefore qualify its time calls, which is the prevailing style
anyway.

`timer:sleep/1` **is** rewritten, to `eta_time:sleep/1`. It went unrewritten for
a while on the argument that code under simulation should not sleep and a hang
would surface the smell — but the hang is not reliably loud (a sleeper is simply
never runnable, so a run can end at what looks like quiescence), and a sleep is
`receive after T -> ok end` one module away, the exact dependence the `after`
pass exists to virtualise. A sleep in an *untransformed* module still hangs.

## Elixir

This transform runs unchanged on Elixir modules — `Eta.Beam` feeds it the
abstract format the Elixir compiler produced — and most of the coverage comes
free: Elixir inlines `send/2`, `spawn/1`, `Process.monitor/1` and friends down
to the exact `erlang` calls the tables above match (`Process.send_after/3,4` up
to Elixir 1.19 only; from 1.20 a table entry reorders its arguments onto
`eta_time:send_after/3,4`), and `receive do ... after` compiles to the form the
`after` pass rewrites. The `'Elixir.*'` entries in the tables cover what does *not*
inline: `GenServer`'s clients share `eta_net`'s targets (same wire protocol),
its starts go through `Eta.GenServer` (which reproduces the `name:` option
translation `GenServer.do_start/4` performs out of reach), its broadcasts raise
as unsupported, and `-behaviour('Elixir.GenServer')` — what `use GenServer`
declares — gates the reply pass exactly as `gen_server` does. The clock reads
that do not inline — `Process.sleep/1`, the unit-argument `System` forms, and
the calendar constructors (`DateTime.utc_now` and kin) — land on `eta_time`,
`Eta.System` and `Eta.Calendar`. `Task` and `Agent` are the named gap: their
spawns and waits happen inside the Elixir stdlib where nothing can gate them,
so every entry point is rewritten to `eta_sched:unsupported/2`, which raises
while a scheduler is active and calls the original otherwise.

*This documentation is LLM-generated. See the AI disclosure in `README.md`.*
""".
-endif.

-export([parse_transform/2]).

%% `{Module, Function, Arity} => Target`, where `Target` is either a module (the
%% function name is kept) or `{Module, Function}` (both are replaced).
%%
%% The distributed forms — `spawn(Node, Fun)` and friends — are rewritten too.
%% Between simulated nodes they spawn on the named node, as `eta_rpc` does for an
%% `rpc`; anywhere else they **raise while a run is active**, because there is no
%% honest local rewrite: running the child here puts it on the wrong node, and
%% letting it through puts it outside the schedule. See `eta_sched:dist/5`.
-define(REWRITES, #{
    {erlang, send_after, 3} => eta_time,
    {erlang, send_after, 4} => eta_time,
    {erlang, start_timer, 3} => eta_time,
    {erlang, start_timer, 4} => eta_time,
    {erlang, cancel_timer, 1} => eta_time,
    {erlang, cancel_timer, 2} => eta_time,
    {erlang, read_timer, 1} => eta_time,
    {erlang, monotonic_time, 0} => eta_time,
    {erlang, monotonic_time, 1} => eta_time,
    {erlang, system_time, 0} => eta_time,
    {erlang, system_time, 1} => eta_time,
    {erlang, timestamp, 0} => eta_time,
    {os, system_time, 0} => eta_time,
    {os, system_time, 1} => eta_time,
    {os, timestamp, 0} => eta_time,
    %% A sleep is `receive after T -> ok end` inside OTP's `timer` module, where
    %% no transform of user code reaches — so the call site is rewritten instead.
    %% See `eta_time:sleep/1`, including why it must not run on the driver.
    {timer, sleep, 1} => eta_time,
    %% A wall-clock read by another name. See `eta_time:universal_time/0`.
    {calendar, universal_time, 0} => eta_time,
    %% `rand`'s process-local state is seeded lazily by OTP from real entropy,
    %% inside the `rand` module — so a system that picks a peer at random has a
    %% schedule that is not a function of the seed, and nothing reports it. See
    %% `eta_rand`.
    {rand, uniform, 0} => eta_rand,
    {rand, uniform, 1} => eta_rand,
    {rand, uniform_real, 0} => eta_rand,
    {rand, normal, 0} => eta_rand,
    {rand, normal, 2} => eta_rand,
    {rand, bytes, 1} => eta_rand,
    %% Random bytes that name something are compared and sorted like any other
    %% term, so they have to be a function of the seed too.
    {crypto, strong_rand_bytes, 1} => eta_rand,
    {rand, seed, 1} => eta_rand,
    {rand, seed, 2} => eta_rand,
    %% A hash-based table iterates in an order that depends on the bits of its keys,
    %% and a reference or a pid has different bits in every VM. See `eta_ets`.
    {ets, tab2list, 1} => eta_ets,
    {ets, select, 2} => eta_ets,
    {ets, match, 2} => eta_ets,
    {ets, match_object, 2} => eta_ets,
    {ets, foldl, 3} => eta_ets,
    %% OTP writes and reads a table file through `disk_log`, which runs each log
    %% in a process that the scheduler does not own. See `eta_ets`.
    {ets, tab2file, 2} => eta_ets,
    {ets, tab2file, 3} => eta_ets,
    {ets, file2tab, 1} => eta_ets,
    {ets, file2tab, 2} => eta_ets,
    %% Spawning. A child spawned plainly runs on the real scheduler until
    %% `set_on_spawn` adoption catches it; `eta_sched:spawn/1` starts it blocked
    %% instead, so there is no window. See `eta_sched:spawn/1`.
    {erlang, spawn, 1} => eta_sched,
    {erlang, spawn, 3} => eta_sched,
    {erlang, spawn_link, 1} => eta_sched,
    {erlang, spawn_link, 3} => eta_sched,
    {erlang, spawn_monitor, 1} => eta_sched,
    {erlang, spawn_monitor, 3} => eta_sched,
    {erlang, spawn_opt, 2} => eta_sched,
    {erlang, spawn_opt, 4} => eta_sched,
    %% `proc_lib`'s spawns additionally give the child `$ancestors` and
    %% `$initial_call`, so they get their own targets rather than sharing the
    %% plain ones — see `eta_sched:plib_spawn/1`.
    {proc_lib, spawn, 1} => {eta_sched, plib_spawn},
    {proc_lib, spawn, 3} => {eta_sched, plib_spawn},
    {proc_lib, spawn_link, 1} => {eta_sched, plib_spawn_link},
    {proc_lib, spawn_link, 3} => {eta_sched, plib_spawn_link},
    {proc_lib, spawn_opt, 2} => {eta_sched, plib_spawn_opt},
    {proc_lib, spawn_opt, 4} => {eta_sched, plib_spawn_opt},
    %% `proc_lib`'s starts spawn inside OTP too, so the child would be adopted
    %% with an empty mailbox and never run. See `eta_sched:plib_start/5`.
    {proc_lib, start, 3} => {eta_sched, plib_start},
    {proc_lib, start, 4} => {eta_sched, plib_start},
    {proc_lib, start, 5} => {eta_sched, plib_start},
    {proc_lib, start_link, 3} => {eta_sched, plib_start_link},
    {proc_lib, start_link, 4} => {eta_sched, plib_start_link},
    {proc_lib, start_link, 5} => {eta_sched, plib_start_link},
    {proc_lib, start_monitor, 3} => {eta_sched, plib_start_monitor},
    {proc_lib, start_monitor, 4} => {eta_sched, plib_start_monitor},
    {proc_lib, start_monitor, 5} => {eta_sched, plib_start_monitor},
    %% The start every `gen`-based behaviour goes through. See
    %% `eta_sched:gen_start/6`.
    {gen, start, 5} => {eta_sched, gen_start},
    {gen, start, 6} => {eta_sched, gen_start},
    %% `gen_server` starts its child inside OTP, where no transform reaches — the
    %% chain is gen:do_spawn/5 -> proc_lib:start_monitor/5 -> erlang:spawn_opt.
    %% `eta_sched` builds an equivalent child instead, gated from birth. See
    %% `eta_sched:start_monitor/3` for why not a shadowed `proc_lib`.
    %% The distributed forms. Rewritten to raise rather than to run, see above.
    {erlang, spawn, 2} => eta_sched,
    {erlang, spawn, 4} => eta_sched,
    {erlang, spawn_link, 2} => eta_sched,
    {erlang, spawn_link, 4} => eta_sched,
    {erlang, spawn_monitor, 2} => eta_sched,
    {erlang, spawn_monitor, 4} => eta_sched,
    {erlang, spawn_opt, 3} => eta_sched,
    {erlang, spawn_opt, 5} => eta_sched,
    {proc_lib, spawn, 2} => {eta_sched, plib_spawn},
    {proc_lib, spawn, 4} => {eta_sched, plib_spawn},
    {proc_lib, spawn_link, 2} => {eta_sched, plib_spawn_link},
    {proc_lib, spawn_link, 4} => {eta_sched, plib_spawn_link},
    {proc_lib, spawn_opt, 3} => {eta_sched, plib_spawn_opt},
    {proc_lib, spawn_opt, 5} => {eta_sched, plib_spawn_opt},
    %% A DETS table is a process of its own under `kernel`, and every call a
    %% message to it. See `eta_dets`.
    {dets, open_file, 2} => eta_dets,
    {dets, close, 1} => eta_dets,
    {dets, sync, 1} => eta_dets,
    {dets, lookup, 2} => eta_dets,
    {dets, member, 2} => eta_dets,
    {dets, insert, 2} => eta_dets,
    {dets, delete, 2} => eta_dets,
    {dets, delete_object, 2} => eta_dets,
    {dets, delete_all_objects, 1} => eta_dets,
    {dets, select, 2} => eta_dets,
    {dets, select_delete, 2} => eta_dets,
    {dets, foldl, 3} => eta_dets,
    {dets, to_ets, 2} => eta_dets,
    {dets, info, 2} => eta_dets,
    %% These ask `file_server`, which the scheduler doesn't own. `prim_file`
    %% does the same work in the calling process. See `eta_file`.
    {file, read_file, 1} => eta_file,
    {file, write_file, 2} => eta_file,
    {file, write_file, 3} => eta_file,
    {file, make_dir, 1} => eta_file,
    {file, del_dir, 1} => eta_file,
    {file, delete, 1} => eta_file,
    {file, rename, 2} => eta_file,
    {file, list_dir, 1} => eta_file,
    {file, read_file_info, 1} => eta_file,
    {file, read_file_info, 2} => eta_file,
    {file, read_link_info, 1} => eta_file,
    {file, read_link_info, 2} => eta_file,
    {file, get_cwd, 0} => eta_file,
    {filelib, ensure_dir, 1} => eta_file,
    {filelib, is_file, 1} => eta_file,
    {filelib, is_dir, 1} => eta_file,
    {filelib, is_regular, 1} => eta_file,
    {filelib, file_size, 1} => eta_file,
    {filelib, last_modified, 1} => eta_file,
    {filelib, ensure_path, 1} => eta_file,
    {file, del_dir_r, 1} => eta_file,
    {file, consult, 1} => eta_file,
    {filelib, safe_relative_path, 2} => eta_file,
    %% `prim_file:write_file/2` runs in the calling process already. It goes
    %% through `eta_file` so that a running simulated disk tracks the write, as
    %% it tracks `file:write_file/2`. See `eta_disk`.
    {prim_file, write_file, 2} => eta_file,
    %% The same for a delete and a rename. A system that creates one file
    %% with `file` and deletes another with `prim_file`, as ra does for a
    %% segment and the write-ahead log file that the segment replaces, would
    %% otherwise have a delete that a crash cannot undo next to a create that
    %% a crash can undo.
    {prim_file, delete, 1} => eta_file,
    {prim_file, rename, 2} => eta_file,
    %% A raw handle works in the calling process already. These go to the
    %% simulated disk, which decides what a crash loses. With no disk
    %% running, each one delegates to `file`. See `eta_disk`.
    {file, open, 2} => eta_disk,
    {file, write, 2} => eta_disk,
    {file, pwrite, 3} => eta_disk,
    {file, truncate, 1} => eta_disk,
    {file, sync, 1} => eta_disk,
    {file, datasync, 1} => eta_disk,
    {file, close, 1} => eta_disk,
    %% Asking whether another process is alive waits for that process to run,
    %% and under a run it is suspended. See `eta_sched:is_alive/1`.
    {erlang, is_process_alive, 1} => {eta_sched, is_alive},
    %% Starting an application is a call into `application_controller`, which
    %% the scheduler does not own. See `eta_app`.
    {application, start, 1} => eta_app,
    {application, start, 2} => eta_app,
    {application, ensure_all_started, 1} => eta_app,
    {application, ensure_all_started, 2} => eta_app,
    {application, ensure_all_started, 3} => eta_app,
    %% `logger` hands every event to a handler process the scheduler does not own,
    %% and under load that handoff turns synchronous. See `eta_logger`.
    {logger, emergency, 1} => eta_logger,
    {logger, emergency, 2} => eta_logger,
    {logger, emergency, 3} => eta_logger,
    {logger, alert, 1} => eta_logger,
    {logger, alert, 2} => eta_logger,
    {logger, alert, 3} => eta_logger,
    {logger, critical, 1} => eta_logger,
    {logger, critical, 2} => eta_logger,
    {logger, critical, 3} => eta_logger,
    {logger, error, 1} => eta_logger,
    {logger, error, 2} => eta_logger,
    {logger, error, 3} => eta_logger,
    {logger, warning, 1} => eta_logger,
    {logger, warning, 2} => eta_logger,
    {logger, warning, 3} => eta_logger,
    {logger, notice, 1} => eta_logger,
    {logger, notice, 2} => eta_logger,
    {logger, notice, 3} => eta_logger,
    {logger, info, 1} => eta_logger,
    {logger, info, 2} => eta_logger,
    {logger, info, 3} => eta_logger,
    {logger, debug, 1} => eta_logger,
    {logger, debug, 2} => eta_logger,
    {logger, debug, 3} => eta_logger,
    {logger, log, 2} => eta_logger,
    {logger, log, 3} => eta_logger,
    {logger, log, 4} => eta_logger,
    %% The `?LOG_*` macros in kernel's logger.hrl expand to
    %% `erlang:apply(logger, macro_log, [Location, Level | Args])`, which the
    %% call rewrite below reaches through its `erlang:apply/3` clause.
    {logger, macro_log, 3} => eta_logger,
    {logger, macro_log, 4} => eta_logger,
    {logger, macro_log, 5} => eta_logger,
    {gen_server, start_monitor, 3} => eta_sched,
    {gen_server, start_monitor, 4} => eta_sched,
    {gen_server, start_link, 3} => eta_sched,
    {gen_server, start_link, 4} => eta_sched,
    {gen_server, start, 3} => eta_sched,
    {gen_server, start, 4} => eta_sched,
    %% `gen_statem` starts its child through the same `gen:do_spawn/5`, so it
    %% needs the same treatment. Separate targets rather than shared ones,
    %% because the gated child has to run the right `init/1` shape and enter the
    %% right loop. See `eta_sched:statem_start_link/3`.
    {gen_statem, start_monitor, 3} => {eta_sched, statem_start_monitor},
    {gen_statem, start_monitor, 4} => {eta_sched, statem_start_monitor},
    {gen_statem, start_link, 3} => {eta_sched, statem_start_link},
    {gen_statem, start_link, 4} => {eta_sched, statem_start_link},
    {gen_statem, start, 3} => {eta_sched, statem_start},
    {gen_statem, start, 4} => {eta_sched, statem_start},
    %% And `gen_fsm`, which has no `start_monitor`. See `eta_sched:fsm_start_link/3`.
    {gen_fsm, start_link, 3} => {eta_sched, fsm_start_link},
    {gen_fsm, start_link, 4} => {eta_sched, fsm_start_link},
    {gen_fsm, start, 3} => {eta_sched, fsm_start},
    {gen_fsm, start, 4} => {eta_sched, fsm_start},
    %% `gen_fsm`'s own timers are `erlang:start_timer/3` inside OTP, where the
    %% rewrite above does not reach. See `eta_fsm`.
    {gen_fsm, send_event_after, 2} => {eta_fsm, send_event_after},
    {gen_fsm, start_timer, 2} => {eta_fsm, start_timer},
    {gen_fsm, cancel_timer, 1} => {eta_fsm, cancel_timer},
    %% Elixir's `GenServer` starts. Its `do_start/4` pops the `name` option out
    %% of the options list and builds the `gen`-style server name *inside* the
    %% Elixir stdlib, where no transform reaches — so the call site is rewritten
    %% to a shim that reproduces that translation ahead of `eta_sched`'s gated
    %% starts. See `Eta.GenServer` (lib/eta/gen_server.ex). Elixir has no
    %% `GenServer.start_monitor`.
    {'Elixir.GenServer', start_link, 2} => {'Elixir.Eta.GenServer', start_link},
    {'Elixir.GenServer', start_link, 3} => {'Elixir.Eta.GenServer', start_link},
    {'Elixir.GenServer', start, 2} => {'Elixir.Eta.GenServer', start},
    {'Elixir.GenServer', start, 3} => {'Elixir.Eta.GenServer', start},
    %% Elixir's clock reads that do not inline. (`System.system_time/0`,
    %% `System.os_time/0`, `Process.cancel_timer/1,2` and friends need no
    %% entry: the Elixir compiler lowers them to the `erlang`/`os` calls above.)
    %% `Process.send_after/3,4` was inlined the same way up to Elixir 1.19;
    %% from 1.20 it is a remote call into `Process`. Its target takes the
    %% arguments in `erlang:send_after/3,4` order, so the entry carries the
    %% argument order as well: `Process.send_after(Dest, Msg, Time)` becomes
    %% `eta_time:send_after(Time, Dest, Msg)`, the call the inlined form was.
    {'Elixir.Process', send_after, 3} => {eta_time, send_after, [3, 1, 2]},
    {'Elixir.Process', send_after, 4} => {eta_time, send_after, [3, 1, 2, 4]},
    %% `Process.sleep/1` is `eta_time:sleep/1`'s exact contract, `infinity`
    %% included. The unit-argument `System` forms go through `Eta.System`,
    %% which reproduces the legacy-plural unit normalisation `System` performs
    %% out of reach. The calendar constructors read `os:system_time` *inside*
    %% their own modules — a clock dependence that does not even look like one
    %% at the call site — so they are rebuilt from the virtual clock by
    %% `Eta.Calendar`.
    {'Elixir.Process', sleep, 1} => eta_time,
    {'Elixir.System', monotonic_time, 1} => {'Elixir.Eta.System', monotonic_time},
    {'Elixir.System', system_time, 1} => {'Elixir.Eta.System', system_time},
    {'Elixir.System', os_time, 1} => {'Elixir.Eta.System', os_time},
    {'Elixir.DateTime', utc_now, 0} => {'Elixir.Eta.Calendar', datetime_utc_now},
    {'Elixir.DateTime', utc_now, 1} => {'Elixir.Eta.Calendar', datetime_utc_now},
    {'Elixir.DateTime', utc_now, 2} => {'Elixir.Eta.Calendar', datetime_utc_now},
    {'Elixir.NaiveDateTime', utc_now, 0} => {'Elixir.Eta.Calendar', naive_utc_now},
    {'Elixir.NaiveDateTime', utc_now, 1} => {'Elixir.Eta.Calendar', naive_utc_now},
    {'Elixir.NaiveDateTime', utc_now, 2} => {'Elixir.Eta.Calendar', naive_utc_now},
    {'Elixir.Time', utc_now, 0} => {'Elixir.Eta.Calendar', time_utc_now},
    {'Elixir.Time', utc_now, 1} => {'Elixir.Eta.Calendar', time_utc_now},
    {'Elixir.Time', utc_now, 2} => {'Elixir.Eta.Calendar', time_utc_now},
    {'Elixir.Date', utc_today, 0} => {'Elixir.Eta.Calendar', date_utc_today},
    {'Elixir.Date', utc_today, 1} => {'Elixir.Eta.Calendar', date_utc_today}
}).

%% Elixir client functions eta cannot gate unless their own module has been
%% rewritten by `Eta.Beam.instrument/1`. They raise **while a scheduler is active**
%% and delegate otherwise — `eta_sched:unsupported/2`.
%%
%% `Task` spawns inside the Elixir stdlib (so the child would run outside the
%% schedule) and `Task.await/2` is a `receive ... after` in a module no
%% transform touched (so the wait would sit on the real clock). `Agent` is a
%% GenServer whose start and whole client API delegate the same way. This
%% list rides the *unconditional* pass rather than `?NET_UNSUPPORTED` because
%% the hazard is the scheduler's, not the network's: a run without a network
%% still cannot afford an ungated spawn. What is left alone is as deliberate
%% as what is here: `Task.completed/1`, `Task.ignore/1` and `Task.find/2`
%% operate on a task value without spawning or waiting, and a supervisor
%% start is not gated on the Erlang side either.
-define(SCHED_UNSUPPORTED, [
    {'Elixir.Task', async, 1},
    {'Elixir.Task', async, 3},
    {'Elixir.Task', async_stream, 2},
    {'Elixir.Task', async_stream, 3},
    {'Elixir.Task', async_stream, 4},
    {'Elixir.Task', async_stream, 5},
    {'Elixir.Task', await, 1},
    {'Elixir.Task', await, 2},
    {'Elixir.Task', await_many, 1},
    {'Elixir.Task', await_many, 2},
    {'Elixir.Task', yield, 1},
    {'Elixir.Task', yield, 2},
    {'Elixir.Task', yield_many, 1},
    {'Elixir.Task', yield_many, 2},
    {'Elixir.Task', shutdown, 1},
    {'Elixir.Task', shutdown, 2},
    {'Elixir.Task', start, 1},
    {'Elixir.Task', start, 3},
    {'Elixir.Task', start_link, 1},
    {'Elixir.Task', start_link, 3},
    {'Elixir.Task.Supervisor', async, 2},
    {'Elixir.Task.Supervisor', async, 3},
    {'Elixir.Task.Supervisor', async, 4},
    {'Elixir.Task.Supervisor', async, 5},
    {'Elixir.Task.Supervisor', async_nolink, 2},
    {'Elixir.Task.Supervisor', async_nolink, 3},
    {'Elixir.Task.Supervisor', async_nolink, 4},
    {'Elixir.Task.Supervisor', async_nolink, 5},
    {'Elixir.Task.Supervisor', async_stream, 3},
    {'Elixir.Task.Supervisor', async_stream, 4},
    {'Elixir.Task.Supervisor', async_stream, 5},
    {'Elixir.Task.Supervisor', async_stream, 6},
    {'Elixir.Task.Supervisor', async_stream_nolink, 3},
    {'Elixir.Task.Supervisor', async_stream_nolink, 4},
    {'Elixir.Task.Supervisor', async_stream_nolink, 5},
    {'Elixir.Task.Supervisor', async_stream_nolink, 6},
    {'Elixir.Task.Supervisor', start_child, 2},
    {'Elixir.Task.Supervisor', start_child, 3},
    {'Elixir.Task.Supervisor', start_child, 4},
    {'Elixir.Task.Supervisor', start_child, 5},
    {'Elixir.Agent', start, 1},
    {'Elixir.Agent', start, 2},
    {'Elixir.Agent', start, 3},
    {'Elixir.Agent', start, 4},
    {'Elixir.Agent', start_link, 1},
    {'Elixir.Agent', start_link, 2},
    {'Elixir.Agent', start_link, 3},
    {'Elixir.Agent', start_link, 4},
    {'Elixir.Agent', get, 2},
    {'Elixir.Agent', get, 3},
    {'Elixir.Agent', get, 4},
    {'Elixir.Agent', get, 5},
    {'Elixir.Agent', get_and_update, 2},
    {'Elixir.Agent', get_and_update, 3},
    {'Elixir.Agent', get_and_update, 4},
    {'Elixir.Agent', get_and_update, 5},
    {'Elixir.Agent', update, 2},
    {'Elixir.Agent', update, 3},
    {'Elixir.Agent', update, 4},
    {'Elixir.Agent', update, 5},
    {'Elixir.Agent', cast, 2},
    {'Elixir.Agent', cast, 4},
    {'Elixir.Agent', stop, 1},
    {'Elixir.Agent', stop, 2},
    {'Elixir.Agent', stop, 3}
]).

-if(?DOCATTRS).
-doc "The `parse_transform` entry point. See the module doc.".
-endif.
-spec parse_transform(Forms, list()) -> Forms when Forms :: [erl_parse:abstract_form()].
parse_transform(Forms0, _Options) ->
    %% The preemption pass runs first: it matches the calls as the module wrote
    %% them, and the passes below still rewrite the calls that it wraps.
    Forms = preempt_pass(Forms0),
    Locals = local_functions(Forms),
    Rewritten = [walk(Form, Locals) || Form <- Forms],
    %% The state-time-out pass runs **last**, and that is not arbitrary. It
    %% prepends a clause rather than only wrapping one, and a prepended clause
    %% must not be wrapped by the passes before it: it is generated complete, it
    %% publishes no state and returns no reply, and putting it through
    %% `$eta_observe` or `eta_net:statem_return/1` would only cost calls. Wrapping
    %% last also means its own wrapper sits outermost, which is the right order —
    %% the state is published and the replies are sent before the action list is
    %% read for time-outs.
    spec_pass(
        fsm_timeout_pass(
            statem_timeout_pass(
                gen_server_timeout_pass(
                    observe_pass(after_pass(net_pass(supervisor_pass(Rewritten), Locals)))
                )
            )
        ),
        Locals
    ).

%% Puts a call of `eta_sched:preempt/0` before each call that the attribute
%% `-eta_preempt(...)` names. See "Preemption points" in the module doc.
preempt_pass(Forms) ->
    case [Spec || {attribute, _, eta_preempt, Spec} <- Forms] of
        [] ->
            Forms;
        Specs ->
            Points = lists:flatmap(fun preempt_points/1, Specs),
            [preempt_form(Form, Points) || Form <- Forms]
    end.

preempt_points(Spec) when is_list(Spec) ->
    lists:map(
        fun
            (Mod) when is_atom(Mod) ->
                Mod;
            ({Mod, Fun, Arity}) when is_atom(Mod), is_atom(Fun), is_integer(Arity), Arity >= 0 ->
                {Mod, Fun, Arity};
            (Other) ->
                error(
                    {eta_preempt,
                        {bad_point, Other, <<"expected Module or {Module, Function, Arity}">>}}
                )
        end,
        Spec
    );
preempt_points(Spec) ->
    error({eta_preempt, {bad_spec, Spec, <<"expected a list">>}}).

%% Only the bodies of functions have calls to wrap. A call cannot occur in a
%% pattern or in a guard with the modules that a system shares state through,
%% so the walk does not need to know where it is.
preempt_form({function, _, _, _, _} = Form, Points) -> preempt_walk(Form, Points);
preempt_form(Form, _Points) -> Form.

preempt_walk({call, Anno, {remote, _, {atom, _, Mod}, {atom, _, Fun}} = Callee, Args0}, Points) ->
    Args = preempt_walk(Args0, Points),
    Call = {call, Anno, Callee, Args},
    case lists:member(Mod, Points) orelse lists:member({Mod, Fun, length(Args)}, Points) of
        true -> preempt_before(Call);
        false -> Call
    end;
%% A call with an expression in the place of the function, such as
%% `ets:Step(T, Key)`. The function is not known here, so the call is a
%% preemption point if any function of the module with this arity can be one.
preempt_walk({call, Anno, {remote, RemoteAnno, ModExpr, FunExpr0}, Args0}, Points) when
    element(1, ModExpr) =:= atom
->
    {atom, _, Mod} = ModExpr,
    FunExpr = preempt_walk(FunExpr0, Points),
    Args = preempt_walk(Args0, Points),
    Call = {call, Anno, {remote, RemoteAnno, ModExpr, FunExpr}, Args},
    Arity = length(Args),
    case lists:member(Mod, Points) orelse lists:keymember(Arity, 3, mfa_points(Mod, Points)) of
        true -> preempt_before(Call);
        false -> Call
    end;
preempt_walk(Node, Points) when is_tuple(Node) ->
    list_to_tuple(preempt_walk(tuple_to_list(Node), Points));
preempt_walk(Nodes, Points) when is_list(Nodes) ->
    [preempt_walk(Node, Points) || Node <- Nodes];
preempt_walk(Node, _Points) ->
    Node.

mfa_points(Mod, Points) ->
    [Point || {PointMod, _Fun, _Arity} = Point <- Points, PointMod =:= Mod].

preempt_before({call, Anno, _Callee, _Args} = Call) ->
    Preempt = {call, Anno, {remote, Anno, {atom, Anno, eta_sched}, {atom, Anno, preempt}}, []},
    {block, Anno, [Preempt, Call]}.

%% Routes the return value of every `gen_server` callback that can carry a
%% time-out through `eta_sched:timeout_return/1`, which yields on a time-out of
%% 0. See `eta_sched:yield/0`.
%%
%% The pass runs after the reply pass and the observability pass, so its wrapper
%% is outermost: a reply has been sent and the state has been published before
%% the process yields.
gen_server_timeout_pass(Forms) ->
    case is_gen_server(Forms) of
        false ->
            Forms;
        true ->
            Exported = exported(Forms),
            Callbacks = [
                {handle_call, 3}, {handle_cast, 2}, {handle_info, 2}, {handle_continue, 2}
            ],
            [gen_server_timeout_form(F, Exported, Callbacks) || F <- Forms]
    end.

gen_server_timeout_form({function, Anno, Name, Arity, Clauses} = Form, Exported, Callbacks) ->
    case lists:member({Name, Arity}, Callbacks) andalso sets:is_element({Name, Arity}, Exported) of
        true ->
            {function, Anno, Name, Arity, [gen_server_timeout_clause(C) || C <- Clauses]};
        false ->
            Form
    end;
gen_server_timeout_form(Form, _Exported, _Callbacks) ->
    Form.

gen_server_timeout_clause({clause, Anno, Pats, Guards, Body}) ->
    Call =
        {call, Anno, {remote, Anno, {atom, Anno, eta_sched}, {atom, Anno, timeout_return}}, [
            {block, Anno, Body}
        ]},
    {clause, Anno, Pats, Guards, [Call]}.

%% Gives every function that the passes generated a `-spec` of `term()`
%% arguments and a `term()` result. A module compiled with
%% `warn_missing_spec_all` and `warnings_as_errors` otherwise fails to compile,
%% because the compiler reports the generated functions as missing a spec. A
%% generated function is a function that the original module did not define.
spec_pass(Forms, Locals) ->
    Specced = sets:from_list([FA || {attribute, _, spec, {FA, _}} <- Forms]),
    Anno = erl_anno:new(0),
    Term = {type, Anno, term, []},
    Specs = [
        {attribute, Anno, spec,
            {{N, A}, [
                {type, Anno, 'fun', [{type, Anno, product, lists:duplicate(A, Term)}, Term]}
            ]}}
     || {function, _, N, A, _} <- Forms,
        not sets:is_element({N, A}, Locals),
        not sets:is_element({N, A}, Specced)
    ],
    case Specs of
        [] -> Forms;
        _ -> insert_before_eof(Forms, Specs)
    end.

%% OTP 28's `supervisor` hibernates after a second without a message: every
%% callback it returns carries `{timeout, 1000, {hibernate, Tag}}`, which
%% `gen_server` arms with a real `erlang:start_timer/3`. When it fires is up to
%% the wall clock, so a supervisor that took a call becomes runnable a second of
%% *real* time later, wherever the run has got to by then, and the run doesn't
%% replay. Hibernating changes how the supervisor waits and nothing about what it
%% does, so the instrumented `supervisor` never asks: the action is `infinity`.
supervisor_pass(Forms) ->
    case lists:keyfind(module, 3, [F || {attribute, _, module, _} = F <- Forms]) of
        {attribute, _, module, supervisor} ->
            [never_hibernate(F) || F <- Forms];
        _ ->
            Forms
    end.

never_hibernate({function, Anno, hibernate_after_action, 1, _}) ->
    {function, Anno, hibernate_after_action, 1, [
        {clause, Anno, [{var, Anno, '_'}], [], [{atom, Anno, infinity}]}
    ]};
never_hibernate(Form) ->
    Form.

%% Every `{Name, Arity}` the module defines itself. Needed to decide whether an
%% unqualified `spawn(F)` is the auto-imported BIF or the module's own function.
local_functions(Forms) ->
    sets:from_list([{N, A} || {function, _, N, A, _} <- Forms]).

%% A generic structural walk. The Erlang abstract format is nested tuples and
%% lists, so rewriting a call node needs no understanding of the surrounding
%% syntax — only the shape of the node itself. Rewriting bottom-up (children
%% first) means arguments are already transformed when the call is considered,
%% which matters for nested calls like
%% `erlang:send_after(erlang:monotonic_time(), P, M)`.
walk(Node, Locals) when is_tuple(Node) ->
    Call = rewrite(list_to_tuple([walk(E, Locals) || E <- tuple_to_list(Node)]), Locals),
    spawn_mfa(Call, fun(C) -> rewrite(C, Locals) end);
walk(Nodes, Locals) when is_list(Nodes) ->
    [walk(E, Locals) || E <- Nodes];
walk(Node, _Locals) ->
    Node.

%% The auto-imported spawns. These are the one place the "only qualified calls"
%% rule does not apply, and the reason is specific rather than a matter of taste:
%% that rule exists because `monotonic_time` and the rest are *not* auto-imported,
%% so a bare call must be to a function the module defines and rewriting it would
%% break the module. `spawn/1,3` and `spawn_link/1,3` **are** auto-imported, so a
%% bare `spawn(Fun)` is `erlang:spawn(Fun)` — and leaving it alone means a system
%% under simulation keeps spawning ungated children. The registry this was built
%% against writes every one of its five spawns unqualified, so this is not a corner
%% case.
%%
%% Guarded on the module not defining the name itself, which is the condition the
%% original rule was really protecting.
%% Auto-imported BIFs other than the spawns that the unconditional pass rewrites
%% when written bare, on the same terms: the module must not define the name.
-define(AUTO_BIFS, #{{is_process_alive, 1} => {eta_sched, is_alive}}).

%%
%% The distributed forms are auto-imported too, and the same argument applies:
%% a bare `spawn(Node, M, F, A)` left alone runs ungated. `locks` writes its
%% watcher spawn that way.
-define(AUTO_SPAWNS, [
    {spawn, 1},
    {spawn, 2},
    {spawn, 3},
    {spawn, 4},
    {spawn_link, 1},
    {spawn_link, 2},
    {spawn_link, 3},
    {spawn_link, 4},
    {spawn_monitor, 1},
    {spawn_monitor, 2},
    {spawn_monitor, 3},
    {spawn_monitor, 4},
    {spawn_opt, 2},
    {spawn_opt, 3},
    {spawn_opt, 4},
    {spawn_opt, 5}
]).

%% `erlang:apply(M, F, Args)` with literal `M` and `F` — the shape kernel's
%% `?LOG_*` macros expand to — is rewritten by module when any arity of `{M, F}`
%% is in the table, since the arity is inside the list. Only targets that keep
%% the function name qualify, which every `logger` entry does.
rewrite(
    {call, Anno, {remote, RAnno, {atom, EAnno, erlang}, {atom, AAnno, apply}}, [
        {atom, MAnno, Mod}, {atom, _, Fun} = F, Args
    ]},
    _Locals
) ->
    Targets = lists:usort([
        T
     || {{M, Fn, _A}, T} <- maps:to_list(?REWRITES), M =:= Mod, Fn =:= Fun, is_atom(T)
    ]),
    Mod1 =
        case Targets of
            [Target] -> Target;
            _ -> Mod
        end,
    {call, Anno, {remote, RAnno, {atom, EAnno, erlang}, {atom, AAnno, apply}}, [
        {atom, MAnno, Mod1}, F, Args
    ]};
%% A remote call whose target is in the rewrite table has its module replaced.
%% Arity is taken from the argument list, so a rewrite only applies to the exact
%% arities declared. A `{Module, Function, Order}` target also reorders the
%% arguments: argument `I` of the new call is argument `lists:nth(I, Order)` of
%% the original.
rewrite(
    {call, Anno, {remote, RAnno, {atom, MAnno, Mod}, {atom, FAnno, Fun}}, Args}, _Locals
) ->
    MFA = {Mod, Fun, length(Args)},
    case lists:member(MFA, ?SCHED_UNSUPPORTED) of
        true ->
            unsupported_call(Anno, eta_sched, MFA, Args);
        false ->
            case maps:find(MFA, ?REWRITES) of
                {ok, {Target, TargetFun, Order}} ->
                    {call, Anno, {remote, RAnno, {atom, MAnno, Target}, {atom, FAnno, TargetFun}}, [
                            lists:nth(I, Args)
                         || I <- Order
                        ]};
                {ok, {Target, TargetFun}} ->
                    {call, Anno, {remote, RAnno, {atom, MAnno, Target}, {atom, FAnno, TargetFun}},
                        Args};
                {ok, Target} ->
                    {call, Anno, {remote, RAnno, {atom, MAnno, Target}, {atom, FAnno, Fun}}, Args};
                error ->
                    {call, Anno, {remote, RAnno, {atom, MAnno, Mod}, {atom, FAnno, Fun}}, Args}
            end
    end;
rewrite({call, Anno, {atom, FAnno, Fun}, Args}, Locals) ->
    Key = {Fun, length(Args)},
    case lists:member(Key, ?AUTO_SPAWNS) andalso not sets:is_element(Key, Locals) of
        true ->
            {call, Anno, {remote, Anno, {atom, Anno, eta_sched}, {atom, FAnno, Fun}}, Args};
        false ->
            case maps:find(Key, ?AUTO_BIFS) of
                {ok, {M, F}} ->
                    case sets:is_element(Key, Locals) of
                        false ->
                            {call, Anno, {remote, Anno, {atom, Anno, M}, {atom, FAnno, F}}, Args};
                        true ->
                            {call, Anno, {atom, FAnno, Fun}, Args}
                    end;
                error ->
                    {call, Anno, {atom, FAnno, Fun}, Args}
            end
    end;
rewrite(Node, _Locals) ->
    Node.

%% `spawn(M, F, Args)` and the other spawns that name a function. The child
%% calls `M:F`, and that call is not written in the module, so no rewrite reaches
%% it: `spawn_monitor(net_kernel, connect_node, [N])` connected the real node
%% while `spawn_monitor(fun() -> net_kernel:connect_node(N) end)` connected the
%% simulated one. With `M` and `F` literal and `Args` a literal list, the call
%% `M:F(A1, ..., An)` goes through the rewrite of the pass, and the spawn names
%% the function that the rewrite gives. A rewrite that changes an argument, and
%% not only the order of the arguments, is not taken: the parent evaluates
%% `Args`, and the changed argument would be evaluated in the parent.
%%
%% The key is the spawn after the rewrite of the spawn itself, so both passes
%% see `eta_sched`. The value is the position of `M` in the arguments.
-define(MFA_SPAWNS, #{
    {spawn, 3} => 1,
    {spawn, 4} => 2,
    {spawn_link, 3} => 1,
    {spawn_link, 4} => 2,
    {spawn_monitor, 3} => 1,
    {spawn_monitor, 4} => 2,
    {spawn_opt, 4} => 1,
    {spawn_opt, 5} => 2,
    {plib_spawn, 3} => 1,
    {plib_spawn, 4} => 2,
    {plib_spawn_link, 3} => 1,
    {plib_spawn_link, 4} => 2,
    {plib_spawn_opt, 4} => 1,
    {plib_spawn_opt, 5} => 2
}).

spawn_mfa(
    {call, Anno, {remote, _, {atom, _, eta_sched}, {atom, _, Fun}} = Callee, Args} = Call, Rewrite
) ->
    case maps:find({Fun, length(Args)}, ?MFA_SPAWNS) of
        {ok, Pos} ->
            case lists:split(Pos - 1, Args) of
                {Before, [{atom, MAnno, _} = M, {atom, _, _} = F, List | After]} ->
                    case list_elements(List, []) of
                        {ok, Elements} ->
                            case Rewrite({call, MAnno, {remote, MAnno, M, F}, Elements}) of
                                {call, _, {remote, _, M, F}, Elements} ->
                                    Call;
                                {call, _, {remote, _, {atom, _, _} = M2, {atom, _, _} = F2},
                                    Elements2} ->
                                    case
                                        lists:all(
                                            fun(E) -> lists:member(E, Elements) end, Elements2
                                        )
                                    of
                                        true ->
                                            List2 = lists:foldr(
                                                fun(E, T) -> {cons, MAnno, E, T} end,
                                                {nil, MAnno},
                                                Elements2
                                            ),
                                            {call, Anno, Callee, Before ++ [M2, F2, List2 | After]};
                                        false ->
                                            Call
                                    end;
                                _ ->
                                    Call
                            end;
                        error ->
                            Call
                    end;
                _ ->
                    Call
            end;
        error ->
            Call
    end;
spawn_mfa(Node, _Rewrite) ->
    Node.

list_elements({nil, _}, Acc) -> {ok, lists:reverse(Acc)};
list_elements({cons, _, H, T}, Acc) -> list_elements(T, [H | Acc]);
list_elements(_, _) -> error.

%% ---------------------------------------------------------------------------
%% Network pass — points sends at `eta_net`, unless `-eta_net(false)`
%% ---------------------------------------------------------------------------

%% The sends that name a function, and so can be rewritten the ordinary way.
%%
%% `gen_server:call/2,3` is deliberately absent. Its request could be rewritten
%% here, but the reply is sent by `gen:reply/2` from inside OTP where no transform
%% reaches — so routing one leg and not the other would produce a channel that
%% carries some of a conversation and not the rest, which is exactly the
%% mixed-routing hazard `eta_net`'s moduledoc warns about. `gen_server:reply/2` is
%% rewritten instead, which covers the reply a callback defers rather than returns.
%% Name of the generated helper that routes a `handle_call` reply.
-define(REPLY_FUN, '$eta_net_reply').

-define(NET_REWRITES, #{
    {erlang, send, 2} => eta_net,
    {erlang, send, 3} => eta_net,
    {gen_server, cast, 2} => {eta_net, cast},
    {gen_statem, cast, 2} => {eta_net, cast},
    %% `gen_fsm`'s asynchronous events, which are casts under another envelope.
    {gen_fsm, send_event, 2} => {eta_net, send_event},
    {gen_fsm, send_all_state_event, 2} => {eta_net, send_all_state_event},
    %% `gen_fsm:reply/2` is `gen_server:reply/2` under another name.
    {gen_fsm, reply, 2} => {eta_net, reply},
    {gen_server, reply, 2} => {eta_net, reply},
    %% `gen_statem:reply/2` is `gen_server:reply/2` under another name.
    %% `reply/1` is the list-or-single form, and gets its own target.
    {gen_statem, reply, 1} => {eta_net, reply},
    {gen_statem, reply, 2} => {eta_net, reply},
    %% Monitors. A partition has to fire the `noconnection` DOWNs real
    %% distribution would, and a monitor is created by a BIF inside the system
    %% under test — so the only way this module can know one exists is to be the
    %% thing that creates it. Same seam as the sends, and it belongs to the *net*
    %% pass rather than the unconditional one for the same reason: a module that
    %% takes no part in the network should keep its monitors exactly as they are.
    %% `eta_net` leaves everything but a monitor across a declared link as a plain
    %% `erlang:monitor`. See `eta_net:monitor/2`.
    {erlang, monitor, 2} => eta_net,
    {erlang, monitor, 3} => eta_net,
    {erlang, demonitor, 1} => eta_net,
    {erlang, demonitor, 2} => eta_net,
    %% The request leg. The reply leg is brought onto the network from the other
    %% end, by `handle_call_pass/1` below — routing only one of them would leave
    %% the pair half-covered, and a reply that goes around the network can
    %% overtake a message that went through it. See `eta_net:call/3`.
    {gen_server, call, 2} => {eta_net, call},
    {gen_server, call, 3} => {eta_net, call},
    %% The same request on the wire, so the same target. The reply leg comes back
    %% through `statem_return_pass/1` below rather than through
    %% `handle_call_pass/1`.
    {gen_statem, call, 2} => {eta_net, call},
    {gen_statem, call, 3} => {eta_net, call},
    %% The asynchronous request and response interface. The request is the
    %% request of a call, and the reply comes back through the same passes. See
    %% `eta_net:send_request/2`.
    {gen_server, send_request, 2} => {eta_net, send_request},
    {gen_server, send_request, 4} => {eta_net, send_request},
    {gen_server, wait_response, 2} => {eta_net, wait_response},
    {gen_server, wait_response, 3} => {eta_net, wait_response},
    {gen_server, receive_response, 2} => {eta_net, receive_response},
    {gen_server, receive_response, 3} => {eta_net, receive_response},
    {gen_server, check_response, 2} => {eta_net, check_response},
    {gen_server, check_response, 3} => {eta_net, check_response},
    {gen_statem, send_request, 2} => {eta_net, send_request},
    {gen_statem, send_request, 4} => {eta_net, send_request},
    {gen_statem, wait_response, 1} => {eta_net, wait_response},
    {gen_statem, wait_response, 2} => {eta_net, wait_response},
    {gen_statem, wait_response, 3} => {eta_net, wait_response},
    {gen_statem, receive_response, 1} => {eta_net, receive_response},
    {gen_statem, receive_response, 2} => {eta_net, receive_response},
    {gen_statem, receive_response, 3} => {eta_net, receive_response},
    {gen_statem, check_response, 2} => {eta_net, check_response},
    {gen_statem, check_response, 3} => {eta_net, check_response},
    %% Elixir's `GenServer` clients speak `gen_server`'s wire protocol — the
    %% requests and replies are byte-identical — so they share `eta_net`'s
    %% targets, and the reply leg comes from `handle_call_pass/1` exactly as it
    %% does for `gen_server`. What the substitution changes is only the exit
    %% reason's second element on a failed call: `{gen_server, call, ...}`
    %% where Elixir's own wrapper would have said `{GenServer, :call, ...}`.
    {'Elixir.GenServer', call, 2} => {eta_net, call},
    {'Elixir.GenServer', call, 3} => {eta_net, call},
    {'Elixir.GenServer', cast, 2} => {eta_net, cast},
    {'Elixir.GenServer', reply, 2} => {eta_net, reply},
    %% Node identity and membership. In one VM every process is on the same real
    %% node, so a system that asks which node it is on, or which pid is local,
    %% gets one answer for the whole cluster. `eta_net` answers from its topology
    %% instead, and inert without one. See "Node identity" in `eta_net`.
    %% `node/0,1` are guard BIFs as well, which a call to `eta_net` cannot be:
    %% `node_guard_pass/1` handles those before this table is applied.
    {erlang, node, 0} => eta_net,
    {erlang, node, 1} => eta_net,
    {erlang, nodes, 0} => eta_net,
    {erlang, nodes, 1} => eta_net,
    {erlang, is_alive, 0} => eta_net,
    {erlang, disconnect_node, 1} => eta_net,
    {erlang, monitor_node, 2} => eta_net,
    {erlang, monitor_node, 3} => eta_net,
    {erlang, send_nosuspend, 2} => eta_net,
    {erlang, send_nosuspend, 3} => eta_net,
    {net_kernel, monitor_nodes, 1} => eta_net,
    {net_kernel, monitor_nodes, 2} => eta_net,
    {net_kernel, connect_node, 1} => eta_net,
    {net_kernel, disconnect, 1} => {eta_net, disconnect_node},
    {net_adm, ping, 1} => eta_net,
    %% Elixir inlines `node/0,1` and `Node.list/0,1` to the `erlang` calls
    %% above. The rest of `Node` are remote calls into a module no transform
    %% reaches.
    {'Elixir.Node', self, 0} => {eta_net, node},
    {'Elixir.Node', list, 0} => {eta_net, nodes},
    {'Elixir.Node', list, 1} => {eta_net, nodes},
    {'Elixir.Node', connect, 1} => {eta_net, connect_node},
    {'Elixir.Node', disconnect, 1} => {eta_net, disconnect_node},
    {'Elixir.Node', ping, 1} => {eta_net, ping},
    {'Elixir.Node', 'alive?', 0} => {eta_net, is_alive},
    %% A namespace per simulated node: one VM has one registry, one ETS namespace
    %% and one `persistent_term`, so a system that runs on every node collides
    %% with itself. See `eta_ns`. ETS calls that name a table keep their target
    %% and have the table argument wrapped instead; see `?NET_WRAP`.
    {erlang, register, 2} => eta_ns,
    {erlang, unregister, 1} => eta_ns,
    {erlang, whereis, 1} => eta_ns,
    {erlang, registered, 0} => eta_ns,
    {erlang, process_info, 2} => eta_ns,
    {ets, new, 2} => {eta_ns, ets_new},
    {persistent_term, get, 1} => {eta_ns, pt_get},
    {persistent_term, get, 2} => {eta_ns, pt_get},
    {persistent_term, put, 2} => {eta_ns, pt_put},
    {persistent_term, erase, 1} => {eta_ns, pt_erase},
    %% `rpc` and `erpc` to a simulated node run on it, over the network. See
    %% `eta_rpc`.
    {rpc, call, 4} => eta_rpc,
    {rpc, call, 5} => eta_rpc,
    {rpc, cast, 4} => eta_rpc,
    {erpc, call, 2} => {eta_rpc, erpc_call},
    {erpc, call, 3} => {eta_rpc, erpc_call},
    {erpc, call, 4} => {eta_rpc, erpc_call},
    {erpc, call, 5} => {eta_rpc, erpc_call},
    {erpc, cast, 2} => {eta_rpc, erpc_cast},
    {erpc, cast, 4} => {eta_rpc, erpc_cast}
}).

%% Calls that keep their target but have one argument resolved in the caller's
%% namespace first: `{Position, Resolver}`, where the resolver is an `eta_ns`
%% function. `tab` for an ETS table, `dest` for a process a call sends to without
%% going through `eta_net`, and `name` for a name being registered.
%%
%% Wrapping rather than retargeting, because these are many functions with one
%% thing in common: a name that means something different on each simulated node.
-define(ETS_TABLE_FIRST, [
    {delete, 1},
    {delete, 2},
    {delete_all_objects, 1},
    {delete_object, 2},
    {first, 1},
    {first_lookup, 1},
    {give_away, 3},
    {info, 1},
    {info, 2},
    {insert, 2},
    {insert_new, 2},
    {last, 1},
    {last_lookup, 1},
    {lookup, 2},
    {lookup_element, 3},
    {lookup_element, 4},
    {match, 2},
    {match, 3},
    {match_delete, 2},
    {match_object, 2},
    {match_object, 3},
    {member, 2},
    {next, 2},
    {next_lookup, 2},
    {prev, 2},
    {prev_lookup, 2},
    {rename, 2},
    {safe_fixtable, 2},
    {select, 2},
    {select, 3},
    {select_count, 2},
    {select_delete, 2},
    {select_replace, 2},
    {select_reverse, 2},
    {select_reverse, 3},
    {setopts, 2},
    {slot, 2},
    {tab2file, 2},
    {tab2file, 3},
    {tab2list, 1},
    {take, 2},
    {update_counter, 3},
    {update_counter, 4},
    {update_element, 3},
    {update_element, 4},
    {whereis, 1}
]).

-define(SYS_FIRST, [
    {get_state, 1},
    {get_state, 2},
    {get_status, 1},
    {get_status, 2},
    {replace_state, 2},
    {replace_state, 3},
    {suspend, 1},
    {suspend, 2},
    {resume, 1},
    {resume, 2},
    {terminate, 2},
    {terminate, 3},
    {trace, 2},
    {statistics, 2}
]).

-define(SUP_FIRST, [
    {start_child, 2},
    {restart_child, 2},
    {delete_child, 2},
    {terminate_child, 2},
    {which_children, 1},
    {count_children, 1},
    {get_childspec, 2}
]).

net_wrap() ->
    maps:from_list(
        [{{ets, F, A}, {1, tab}} || {F, A} <- ?ETS_TABLE_FIRST] ++
            [
                {{ets, foldl, 3}, {3, tab}},
                {{ets, foldr, 3}, {3, tab}},
                %% The ETS reads `?REWRITES` already pointed at `eta_ets`.
                {{eta_ets, tab2list, 1}, {1, tab}},
                {{eta_ets, select, 2}, {1, tab}},
                {{eta_ets, match, 2}, {1, tab}},
                {{eta_ets, match_object, 2}, {1, tab}},
                {{eta_ets, foldl, 3}, {3, tab}},
                {{eta_ets, tab2file, 2}, {1, tab}},
                {{eta_ets, tab2file, 3}, {1, tab}},
                %% Timers, already `eta_time`'s by the time this pass runs, keep
                %% a name a name, so it is resolved when the timer fires.
                {{eta_time, send_after, 3}, {2, dest}},
                {{eta_time, send_after, 4}, {2, dest}},
                {{eta_time, start_timer, 3}, {2, dest}},
                {{eta_time, start_timer, 4}, {2, dest}},
                {{gen, call, 3}, {1, dest}},
                {{gen, call, 4}, {1, dest}},
                {{gen_server, stop, 1}, {1, dest}},
                {{gen_server, stop, 3}, {1, dest}},
                {{gen_statem, stop, 1}, {1, dest}},
                {{gen_statem, stop, 3}, {1, dest}},
                {{proc_lib, stop, 1}, {1, dest}},
                {{proc_lib, stop, 3}, {1, dest}},
                {{'Elixir.GenServer', stop, 1}, {1, dest}},
                {{'Elixir.GenServer', stop, 2}, {1, dest}},
                {{'Elixir.GenServer', stop, 3}, {1, dest}},
                {{'Elixir.GenServer', whereis, 1}, {1, dest}},
                {{'Elixir.Process', whereis, 1}, {1, dest}},
                {{'Elixir.Process', register, 2}, {2, name}}
            ] ++
            [{{sys, F, A}, {1, dest}} || {F, A} <- ?SYS_FIRST] ++
            [{{supervisor, F, A}, {1, dest}} || {F, A} <- ?SUP_FIRST] ++
            [{{'Elixir.Supervisor', F, A}, {1, dest}} || {F, A} <- ?SUP_FIRST]
    ).

%% Client-side messaging `eta_net` does not implement yet.
%%
%% Each is rewritten to `eta_net:unsupported/2`, which raises **while a network is
%% running** and otherwise calls the original. Same position `eta_sched` takes on
%% a distributed spawn it cannot place on a simulated node, and for the same
%% reason: there is no honest local rewrite, and silently letting the call through would mean a run states a fault
%% model that quietly does not cover a channel.
%%
%% Raising at runtime rather than at compile time is deliberate. A module may hold
%% one of these on a path no simulation ever reaches, and refusing to compile it
%% would block adoption over code the run never executes.
%%
%% What is *not* here is as much of a statement as what is: `call/2,3`, `cast/2`,
%% `reply/1,2` and the asynchronous request and response interface are supported
%% on both `gen_server` and `gen_statem`. Everything else in these three
%% interfaces is a gap with a name.
-define(NET_UNSUPPORTED, [
    %% Broadcasts and multi-node calls: distribution, which `eta` does not
    %% simulate at all.
    {gen_server, abcast, 2},
    {gen_server, abcast, 3},
    {gen_server, multi_call, 2},
    {gen_server, multi_call, 3},
    {gen_server, multi_call, 4},
    %% `gen_fsm`'s synchronous events carry a `'$gen_sync_event'` label rather
    %% than a `'$gen_call'`, and their reply leg is not brought onto the network
    %% by any pass. Refused until they are.
    {gen_fsm, sync_send_event, 2},
    {gen_fsm, sync_send_event, 3},
    {gen_fsm, sync_send_all_state_event, 2},
    {gen_fsm, sync_send_all_state_event, 3},
    %% Elixir's `GenServer` broadcasts: distribution again. Its asynchronous
    %% interface is not here because Elixir does not wrap it — an Elixir module
    %% wanting `send_request` writes `:gen_server.send_request(...)`, which
    %% `?NET_REWRITES' routes.
    {'Elixir.GenServer', abcast, 2},
    {'Elixir.GenServer', abcast, 3},
    {'Elixir.GenServer', multi_call, 2},
    {'Elixir.GenServer', multi_call, 3},
    {'Elixir.GenServer', multi_call, 4},
    %% `gen_event` the same: a handler's reply is produced inside the event
    %% manager, out of reach.
    {gen_event, notify, 2},
    {gen_event, sync_notify, 2},
    {gen_event, call, 3},
    {gen_event, call, 4},
    {gen_event, send_request, 3},
    {gen_event, send_request, 5},
    {gen_event, wait_response, 2},
    {gen_event, wait_response, 3},
    {gen_event, receive_response, 2},
    {gen_event, receive_response, 3},
    {gen_event, check_response, 2},
    {gen_event, check_response, 3},
    %% `rpc` and `erpc` beyond a single call or cast. See `eta_rpc`.
    {rpc, multicall, 3},
    {rpc, multicall, 4},
    {rpc, multicall, 5},
    {rpc, block_call, 4},
    {rpc, block_call, 5},
    {rpc, async_call, 4},
    {rpc, abcast, 2},
    {rpc, abcast, 3},
    {rpc, sbcast, 2},
    {rpc, sbcast, 3},
    {erpc, multicall, 2},
    {erpc, multicall, 3},
    {erpc, multicall, 4},
    {erpc, multicall, 5},
    {erpc, send_request, 2},
    {erpc, send_request, 4},
    %% `nodes/2`'s info lists and Elixir's `Node.monitor/2,3`: membership `eta_net`
    %% does not model yet.
    {erlang, nodes, 2},
    {'Elixir.Node', monitor, 2},
    {'Elixir.Node', monitor, 3}
]).

%% On unless a module says otherwise, for the same reason the `after` pass is:
%% a knob you have to know about is a silent hole waiting to happen. A module
%% built for simulation whose sends bypass the network makes the network *look*
%% installed while a channel it should own goes unrouted — and a half-routed
%% channel can reorder, which manufactures findings.
net_pass(Forms, Locals) ->
    case net_enabled(Forms) of
        false ->
            Forms;
        true ->
            ok = behaviour_unsupported(Forms),
            Guarded = node_guard_pass(Forms),
            statem_return_pass(handle_call_pass(net_walk(Guarded, Locals)))
    end.

%% A `gen_event` module cannot have its replies put on the network, so it is
%% refused at **compile time** rather than at run time.
%%
%% The difference from `?NET_UNSUPPORTED` is that this is a property of the module
%% rather than of a code path. A handler's reply to `gen_event:call/3` is produced
%% inside the event manager — a process this transform never sees, running a
%% module it never rewrites — so *every* call answered by this module would come
%% around the network, and there is no run in which that is not true. A runtime
%% raise would report it once per call site instead of once, and only for the
%% paths a run happened to take.
%%
%% `gen_statem` used to be refused here too, on the grounds that it replies from
%% inside its own action handling rather than from a `handle_call` return. That
%% is true and it is not an obstacle: the action naming the caller is in the value
%% the callback *returns*, so `statem_return_pass/1` can take it out and route it
%% before `gen_statem` ever sees it. A `gen_event` handler has no such seam.
%%
%% `-eta_net(false).` is the opt-out, and it is a real one: the module keeps timer,
%% clock and spawn rewriting and simply takes no part in the network. That is the
%% right answer for an event manager that is not a peer.
behaviour_unsupported(Forms) ->
    case lists:member(gen_event, behaviours(Forms)) of
        false ->
            ok;
        true ->
            error(
                {eta_net,
                    {behaviour_unsupported, gen_event, <<
                        "eta_net cannot route this behaviour's replies: they are sent "
                        "from inside the event manager rather than from anything this "
                        "transform rewrites, so a call answered here would always come "
                        "around the network. Add `-eta_net(false).` to keep this module "
                        "out of the network pass (timer, clock and spawn rewriting are "
                        "unaffected)"
                    >>}}
            )
    end.

behaviours(Forms) ->
    [B || {attribute, _, A, B} <- Forms, A =:= behaviour orelse A =:= behavior].

%% Puts the *reply* leg of a `gen_server:call` on the network.
%%
%% `gen_server:call/3`'s request is an ordinary send this transform can point at
%% `eta_net`. Its reply is not: `gen:reply/2` runs inside OTP and every one of its
%% clauses ends in a raw send from the server process, so no rewrite at the call
%% site can reach it. Routing one leg and not the other is worse than routing
%% neither — the request is then subject to the network's ordering clamp and the
%% reply is not, so a reply can be delivered ahead of a message sent before it.
%%
%% The answer is to rewrite the *callee*. A `handle_call/3` clause body is wrapped
%% so that its return passes through a generated helper:
%%
%%     handle_call(Req, From, S) -> '$eta_net_reply'(From, begin OriginalBody end).
%%
%% and the helper turns a reply-carrying return into a routed reply plus a
%% `noreply`:
%%
%%     {reply, R, S}        ->  eta_net:reply(From, R), {noreply, S}
%%     {reply, R, S, X}     ->  eta_net:reply(From, R), {noreply, S, X}
%%     {stop, Reason, R, S} ->  eta_net:reply(From, R), {stop, Reason, S}
%%
%% Matching on the value at runtime rather than on `{reply, ...}` literals in the
%% source is deliberate, and it is the same choice `-eta_observe`'s pass makes: a
%% callback that builds its return in a helper function has no literal here to
%% rewrite, and a pass that only caught the literals would cover most of a module
%% and quietly miss the rest.
%%
%% Only for a module that declares `-behaviour(gen_server)`. `handle_call/3` is a
%% name anyone may use, and these three shapes mean something specific only in
%% that contract.
handle_call_pass(Forms) ->
    case is_gen_server(Forms) andalso lists:any(fun is_handle_call/1, Forms) of
        false ->
            Forms;
        true ->
            Anno = erl_anno:new(0),
            insert_before_eof([wrap_handle_call(F) || F <- Forms], [reply_fun(Anno)])
    end.

%% `'Elixir.GenServer'` is what `use GenServer` declares, and it is the same
%% contract: Elixir's GenServer is a veneer over `gen`, and its callbacks return
%% the same three reply-carrying shapes `reply_fun/1` matches.
is_gen_server([{attribute, _, behaviour, gen_server} | _]) -> true;
is_gen_server([{attribute, _, behavior, gen_server} | _]) -> true;
is_gen_server([{attribute, _, behaviour, 'Elixir.GenServer'} | _]) -> true;
is_gen_server([{attribute, _, behavior, 'Elixir.GenServer'} | _]) -> true;
is_gen_server([_ | Rest]) -> is_gen_server(Rest);
is_gen_server([]) -> false.

is_handle_call({function, _, handle_call, 3, _}) -> true;
is_handle_call(_) -> false.

wrap_handle_call({function, Anno, handle_call, 3, Clauses}) ->
    {function, Anno, handle_call, 3, [wrap_handle_call_clause(C) || C <- Clauses]};
wrap_handle_call(Form) ->
    Form.

%% The `From` argument is whatever the clause called it, and it may be a pattern
%% rather than a variable — `handle_call(Req, {Pid, _} = From, S)` is ordinary, and
%% so is a clause that ignores it. A fresh variable is bound to it instead, which
%% works whatever the original pattern was and cannot collide with the clause's
%% own names.
wrap_handle_call_clause({clause, Anno, [Req, From, State], Guards, Body}) ->
    V = {var, Anno, '$eta_net_from'},
    {clause, Anno, [Req, {match, Anno, V, From}, State], Guards, [
        {call, Anno, {atom, Anno, ?REPLY_FUN}, [V, {block, Anno, Body}]}
    ]};
wrap_handle_call_clause(Clause) ->
    Clause.

%% '$eta_net_reply'(From, Ret) -> case Ret of ... end.
reply_fun(Anno) ->
    From = {var, Anno, 'From'},
    Ret = {var, Anno, 'Ret'},
    R = {var, Anno, 'R'},
    S = {var, Anno, 'S'},
    X = {var, Anno, 'X'},
    Reason = {var, Anno, 'Reason'},
    Send = {call, Anno, {remote, Anno, {atom, Anno, eta_net}, {atom, Anno, reply}}, [From, R]},
    Tup = fun(Es) -> {tuple, Anno, Es} end,
    A = fun(Name) -> {atom, Anno, Name} end,
    Clauses = [
        {clause, Anno, [Tup([A(reply), R, S])], [], [Send, Tup([A(noreply), S])]},
        {clause, Anno, [Tup([A(reply), R, S, X])], [], [Send, Tup([A(noreply), S, X])]},
        {clause, Anno, [Tup([A(stop), Reason, R, S])], [], [
            Send, Tup([A(stop), Reason, S])
        ]},
        {clause, Anno, [Ret], [], [Ret]}
    ],
    {function, Anno, ?REPLY_FUN, 2, [
        {clause, Anno, [From, Ret], [], [{'case', Anno, Ret, Clauses}]}
    ]}.

%% ---------------------------------------------------------------------------
%% The `gen_statem` reply pass
%% ---------------------------------------------------------------------------

%% The `gen_statem` counterpart of `handle_call_pass/1`, and the same job: get the
%% reply leg of a call onto the network so it can be faulted apart from the
%% request.
%%
%% Where a `gen_server` returns `{reply, R, S}` and leaves OTP to work out who
%% asked, a `gen_statem` says so itself — the reply is a `{reply, From, Msg}`
%% action in the value the callback returns. That makes the rewrite simpler than
%% the `gen_server` one rather than harder: nothing from the clause head is
%% needed, so there is no generated per-module helper. The body is passed to
%% `eta_net:statem_return/1`, which sends each reply action and takes it out of
%% the list:
%%
%%     handle_event(T, C, S, D) -> eta_net:statem_return(begin OriginalBody end).
%%
%% Inspecting the value at runtime rather than the `{reply, ...}` literals in the
%% source is the same choice `handle_call_pass/1` and the observability pass make,
%% for the same reason: a callback that builds its actions in a helper has no
%% literal here to rewrite.
%%
%% ## Which functions are wrapped
%%
%% Whichever ones `gen_statem` will call, which depends on the callback mode:
%% `handle_event/4` in `handle_event_function` mode, and every state function in
%% `state_functions` mode. A state function is named by the state, so there is no
%% fixed list — but `gen_statem` invokes it as `Module:StateName/3`, so it must be
%% **exported**, and that is the filter used. `terminate/3` is the one exported
%% arity-3 name that is a callback and not a state, so it is excluded by name.
%%
%% The mode is read from a literal `callback_mode/0`, which is how essentially
%% every module writes it. A module that computes it gets both sets wrapped,
%% which is the safe direction: `eta_net:statem_return/1` returns anything it does
%% not recognise untouched, and it is idempotent, so wrapping a function that
%% turns out not to be a callback costs a function call.
statem_return_pass(Forms) ->
    case lists:member(gen_statem, behaviours(Forms)) of
        false ->
            Forms;
        true ->
            Callbacks = statem_callbacks(Forms),
            [wrap_statem(F, Callbacks) || F <- Forms]
    end.

wrap_statem({function, Anno, Name, Arity, Clauses}, Callbacks) ->
    case sets:is_element({Name, Arity}, Callbacks) of
        true -> {function, Anno, Name, Arity, [wrap_statem_clause(C) || C <- Clauses]};
        false -> {function, Anno, Name, Arity, Clauses}
    end;
wrap_statem(Form, _Callbacks) ->
    Form.

wrap_statem_clause({clause, Anno, Pats, Guards, Body}) ->
    Call =
        {call, Anno, {remote, Anno, {atom, Anno, eta_net}, {atom, Anno, statem_return}}, [
            {block, Anno, Body}
        ]},
    {clause, Anno, Pats, Guards, [Call]}.

%% Every `{Name, Arity}` `gen_statem` may call as a state callback. Shared with
%% the observability pass, which needs the same set for the same reason.
statem_callbacks(Forms) ->
    Exported = exported(Forms),
    HandleEvent = sets:from_list([{handle_event, 4}]),
    States = sets:from_list([
        {N, 3}
     || {N, 3} <- sets:to_list(Exported), N =/= terminate
    ]),
    case statem_callback_mode(Forms) of
        handle_event_function -> sets:intersection(Exported, HandleEvent);
        state_functions -> States;
        unknown -> sets:union(States, sets:intersection(Exported, HandleEvent))
    end.

%% Only a literal is read. `callback_mode() -> state_functions.` and
%% `callback_mode() -> [handle_event_function, state_enter].` both resolve;
%% anything computed is `unknown`.
statem_callback_mode(Forms) ->
    case [Cs || {function, _, callback_mode, 0, Cs} <- Forms] of
        [[{clause, _, [], [], [Body]}]] -> mode_of(Body);
        _ -> unknown
    end.

mode_of({atom, _, state_functions}) ->
    state_functions;
mode_of({atom, _, handle_event_function}) ->
    handle_event_function;
mode_of({cons, _, H, T}) ->
    case mode_of(H) of
        unknown -> mode_of(T);
        Mode -> Mode
    end;
mode_of(_) ->
    unknown.

exported(Forms) ->
    case lists:any(fun is_export_all/1, Forms) of
        true -> local_functions(Forms);
        false -> sets:from_list(lists:append([FAs || {attribute, _, export, FAs} <- Forms]))
    end.

is_export_all({attribute, _, compile, export_all}) -> true;
is_export_all({attribute, _, compile, Opts}) when is_list(Opts) -> lists:member(export_all, Opts);
is_export_all(_) -> false.

net_enabled([{attribute, _, eta_net, false} | _]) -> false;
net_enabled([_ | Rest]) -> net_enabled(Rest);
net_enabled([]) -> true.

%% The same bottom-up structural walk `walk/2` uses. Kept separate rather than
%% folded into `?REWRITES` because that table is unconditional and this pass is
%% not: `-eta_net(false)` has to be able to turn it off without taking the timer
%% and spawn rewriting with it.
net_walk(Node, Locals) when is_tuple(Node) ->
    Call = net_rewrite(list_to_tuple([net_walk(E, Locals) || E <- tuple_to_list(Node)]), Locals),
    spawn_mfa(Call, fun(C) -> net_rewrite(C, Locals) end);
net_walk(Nodes, Locals) when is_list(Nodes) ->
    [net_walk(E, Locals) || E <- Nodes];
net_walk(Node, _Locals) ->
    Node.

%% The auto-imported monitor BIFs, handled the same way and for the same reason
%% as `?AUTO_SPAWNS`: `monitor(process, Pid)` written bare is `erlang:monitor/2`,
%% and leaving it alone means a monitor this module cannot see — which is a
%% partition that silently fails to fire it. Guarded on the module not defining
%% the name itself, since `monitor/2` is a name anyone may use.
-define(NET_AUTO, [
    {monitor, 2},
    {monitor, 3},
    {demonitor, 1},
    {demonitor, 2},
    {node, 0},
    {node, 1},
    {nodes, 0},
    {nodes, 1},
    {is_alive, 0},
    {disconnect_node, 1},
    {monitor_node, 2},
    {monitor_node, 3},
    {register, 2},
    {unregister, 1},
    {whereis, 1},
    {registered, 0},
    {process_info, 2}
]).

%% `Dest ! Msg` is `{op, Anno, '!', Dest, Msg}` — the one rewrite here that is not
%% a call, and the one that matters most, because a raw send is how most Erlang
%% protocol code talks to a peer. `eta_net:send/2` returns `Msg`, which is what
%% `!` evaluates to, so the substitution is value-preserving and safe in any
%% expression position.
net_rewrite({op, Anno, '!', Dest, Msg}, _Locals) ->
    {call, Anno, {remote, Anno, {atom, Anno, eta_net}, {atom, Anno, send}}, [Dest, Msg]};
net_rewrite({call, Anno, {remote, RAnno, {atom, MAnno, Mod}, {atom, FAnno, Fun}}, Args}, _Locals) ->
    MFA = {Mod, Fun, length(Args)},
    case lists:member(MFA, ?NET_UNSUPPORTED) of
        true -> unsupported_call(Anno, eta_net, MFA, Args);
        false -> net_rewrite_known(Anno, RAnno, MAnno, FAnno, Mod, Fun, Args)
    end;
net_rewrite({call, Anno, {atom, FAnno, Fun}, Args}, Locals) ->
    Key = {Fun, length(Args)},
    case lists:member(Key, ?NET_AUTO) andalso not sets:is_element(Key, Locals) of
        true ->
            %% A bare BIF is the `erlang` one, so it goes wherever that would.
            net_rewrite_known(Anno, Anno, Anno, FAnno, erlang, Fun, Args);
        false ->
            {call, Anno, {atom, FAnno, Fun}, Args}
    end;
net_rewrite(Node, _Locals) ->
    Node.

%% ---------------------------------------------------------------------------
%% `node()` in a guard
%% ---------------------------------------------------------------------------

%% `node/0` and `node/1` are guard BIFs, and a guard cannot call `eta_net`. Left
%% alone, a guard would compare against the real node while the body compared
%% against the simulated one, and a clause like `when Origin == node()` would
%% quietly never match. So before the network rewrites run:
%%
%% - **`node()` in a guard** is evaluated just before the clauses are tried and
%%   bound to a variable the guard reads instead. The node a process is on does
%%   not change between the two, so the clause selection is the same one the
%%   original made.
%%
%%       case X of P when Y == node() -> B end
%%   becomes
%%       begin N = erlang:node(), case X of P when Y == N -> B end end
%%
%%   and `net_walk/2` then points that `erlang:node()` at `eta_net`. A
%%   function's clauses move into a helper that takes the node as one more
%%   argument; an anonymous function's into an inner one called with it.
%%
%% - **`node(X)` in a guard is refused**, at compile time. `X` is usually bound
%%   by the clause's own pattern, so there is nowhere to evaluate it first, and
%%   no rewrite keeps the clause order without re-implementing pattern matching.
%%   Move the test into the body.
node_guard_pass(Forms) ->
    put('$eta_node_var', 0),
    try
        lists:flatmap(fun node_guard_form/1, Forms)
    after
        erase('$eta_node_var')
    end.

node_guard_form({function, Anno, Name, Arity, Clauses0}) ->
    Clauses = ng_walk(Clauses0),
    case clauses_use_node(Clauses) of
        false ->
            [{function, Anno, Name, Arity, Clauses}];
        true ->
            Helper = list_to_atom(
                "-eta_node-" ++ atom_to_list(Name) ++ "/" ++ integer_to_list(Arity)
            ),
            Var = fresh_node_var(),
            Args = [{var, Anno, arg_var(I)} || I <- lists:seq(1, Arity)],
            Wrapper =
                {function, Anno, Name, Arity, [
                    {clause, Anno, Args, [], [
                        {call, Anno, {atom, Anno, Helper}, Args ++ [node_call(Anno)]}
                    ]}
                ]},
            Inner = [
                {clause, CA, Pats ++ [{var, CA, Var}], subst_guards(Gs, Var), Body}
             || {clause, CA, Pats, Gs, Body} <- Clauses
            ],
            [Wrapper, {function, Anno, Helper, Arity + 1, Inner}]
    end;
node_guard_form(Form) ->
    [Form].

%% Bottom-up, so a construct nested inside another is rewritten first and its
%% guards are already free of `node()` by the time the outer one is looked at.
ng_walk(Node) when is_tuple(Node) ->
    ng_rewrite(list_to_tuple([ng_walk(E) || E <- tuple_to_list(Node)]));
ng_walk(Nodes) when is_list(Nodes) ->
    [ng_walk(E) || E <- Nodes];
ng_walk(Node) ->
    Node.

ng_rewrite({'case', A, E, Cs} = X) ->
    bind_node(A, Cs, X, fun(V) -> {'case', A, E, subst_clauses(Cs, V)} end);
ng_rewrite({'receive', A, Cs} = X) ->
    bind_node(A, Cs, X, fun(V) -> {'receive', A, subst_clauses(Cs, V)} end);
ng_rewrite({'receive', A, Cs, T, B} = X) ->
    bind_node(A, Cs, X, fun(V) -> {'receive', A, subst_clauses(Cs, V), T, B} end);
ng_rewrite({'if', A, Cs} = X) ->
    bind_node(A, Cs, X, fun(V) -> {'if', A, subst_clauses(Cs, V)} end);
ng_rewrite({'try', A, Body, Cs, Catch, After} = X) ->
    bind_node(A, Cs ++ Catch, X, fun(V) ->
        {'try', A, Body, subst_clauses(Cs, V), subst_clauses(Catch, V), After}
    end);
ng_rewrite({'maybe', A, Body, {'else', EA, Cs}} = X) ->
    bind_node(A, Cs, X, fun(V) -> {'maybe', A, Body, {'else', EA, subst_clauses(Cs, V)}} end);
ng_rewrite({'fun', A, {clauses, Cs}} = X) ->
    case clauses_use_node(Cs) of
        false -> X;
        true -> {'fun', A, {clauses, [fun_shell(A, Cs)]}}
    end;
ng_rewrite({named_fun, A, Name, Cs} = X) ->
    case clauses_use_node(Cs) of
        false -> X;
        true -> {named_fun, A, Name, [fun_shell(A, Cs)]}
    end;
ng_rewrite(X) ->
    X.

bind_node(A, Clauses, Orig, Build) ->
    case clauses_use_node(Clauses) of
        false ->
            Orig;
        true ->
            V = fresh_node_var(),
            {block, A, [{match, A, {var, A, V}, node_call(A)}, Build(V)]}
    end.

%% `fun(Pats) when G -> B end` becomes
%% `fun(A1..An) -> V = node(), (fun(Pats) when G' -> B end)(A1..An) end`,
%% so the node is read when the function is called, by the process calling it.
fun_shell(A, [{clause, _, Pats, _, _} | _] = Cs) ->
    V = fresh_node_var(),
    Args = [{var, A, arg_var(I)} || I <- lists:seq(1, length(Pats))],
    {clause, A, Args, [], [
        {match, A, {var, A, V}, node_call(A)},
        {call, A, {'fun', A, {clauses, subst_clauses(Cs, V)}}, Args}
    ]}.

clauses_use_node(Clauses) ->
    lists:any(fun({clause, _, _, Gs, _}) -> guards_use_node(Gs) end, Clauses).

guards_use_node(Guards) ->
    ng_any(Guards).

ng_any({call, A, F, Args} = Call) ->
    case node_bif(Call) of
        0 -> true;
        1 -> node1_in_guard(A);
        false -> ng_any(F) orelse ng_any(Args)
    end;
ng_any(T) when is_tuple(T) -> ng_any(tuple_to_list(T));
ng_any(L) when is_list(L) -> lists:any(fun ng_any/1, L);
ng_any(_) ->
    false.

node_bif({call, _, {remote, _, {atom, _, erlang}, {atom, _, node}}, Args}) when length(Args) =< 1 ->
    length(Args);
node_bif({call, _, {atom, _, node}, Args}) when length(Args) =< 1 ->
    length(Args);
node_bif(_) ->
    false.

node1_in_guard(Anno) ->
    error(
        {eta_net,
            {node_in_guard, erl_anno:line(Anno), <<
                "node(X) in a guard cannot be simulated: the guard would ask the "
                "real node, which is the same for every simulated node. Move the "
                "test into the clause body, or add `-eta_net(false).` to keep this "
                "module out of the network pass"
            >>}}
    ).

subst_clauses(Clauses, V) ->
    [{clause, A, P, subst_guards(Gs, V), B} || {clause, A, P, Gs, B} <- Clauses].

subst_guards(Guards, V) ->
    subst_node(Guards, V).

subst_node({call, A, _, []} = Call, V) ->
    case node_bif(Call) of
        0 -> {var, A, V};
        false -> Call
    end;
subst_node(T, V) when is_tuple(T) -> list_to_tuple([subst_node(E, V) || E <- tuple_to_list(T)]);
subst_node(L, V) when is_list(L) -> [subst_node(E, V) || E <- L];
subst_node(X, _V) ->
    X.

node_call(A) ->
    {call, A, {remote, A, {atom, A, erlang}, {atom, A, node}}, []}.

fresh_node_var() ->
    N = get('$eta_node_var') + 1,
    put('$eta_node_var', N),
    list_to_atom("_eta_node" ++ integer_to_list(N)).

arg_var(I) ->
    list_to_atom("_eta_arg" ++ integer_to_list(I)).

%% `M:F(A, B)` becomes `Target:unsupported({M, F, 2}, [A, B])` — `eta_net` for
%% the network pass, `eta_sched` for `?SCHED_UNSUPPORTED`.
%%
%% One target function for every arity of every unsupported call, because it
%% carries the original MFA rather than encoding it in the target's name —
%% which is also what lets it call the original when nothing is running.
unsupported_call(Anno, Target, {M, F, A}, Args) ->
    MFA =
        {tuple, Anno, [
            {atom, Anno, M},
            {atom, Anno, F},
            {integer, Anno, A}
        ]},
    List = lists:foldr(
        fun(Arg, Acc) -> {cons, Anno, Arg, Acc} end,
        {nil, Anno},
        Args
    ),
    {call, Anno, {remote, Anno, {atom, Anno, Target}, {atom, Anno, unsupported}}, [MFA, List]}.

%% `process_info/2` only has a namespace to answer for when it is asked for
%% `registered_name`, so a call naming any other item stays the BIF — which is what
%% lets a module measure its own stack without a frame of ours in the way.
net_rewrite_known(Anno, RAnno, MAnno, FAnno, erlang, process_info, [_, {atom, _, Item}] = Args) when
    Item =/= registered_name
->
    {call, Anno, {remote, RAnno, {atom, MAnno, erlang}, {atom, FAnno, process_info}}, Args};
net_rewrite_known(Anno, RAnno, MAnno, FAnno, Mod, Fun, Args0) ->
    Args =
        case maps:find({Mod, Fun, length(Args0)}, net_wrap()) of
            {ok, {Pos, Resolver}} -> wrap_arg(Anno, Pos, Resolver, Args0);
            error -> Args0
        end,
    case maps:find({Mod, Fun, length(Args)}, ?NET_REWRITES) of
        {ok, {Target, TargetFun}} ->
            {call, Anno, {remote, RAnno, {atom, MAnno, Target}, {atom, FAnno, TargetFun}}, Args};
        {ok, Target} ->
            {call, Anno, {remote, RAnno, {atom, MAnno, Target}, {atom, FAnno, Fun}}, Args};
        error ->
            {call, Anno, {remote, RAnno, {atom, MAnno, Mod}, {atom, FAnno, Fun}}, Args}
    end.

wrap_arg(Anno, Pos, Resolver, Args) ->
    {Before, [Arg | After]} = lists:split(Pos - 1, Args),
    Wrapped = {call, Anno, {remote, Anno, {atom, Anno, eta_ns}, {atom, Anno, Resolver}}, [Arg]},
    Before ++ [Wrapped | After].

%% ---------------------------------------------------------------------------
%% Receive-timeout pass — applied only to a module declaring `-eta_after(true)`
%% ---------------------------------------------------------------------------

%% `receive Cs after T -> B end` is the five-element abstract form
%% `{'receive', Anno, Cs, T, B}`, so it is fully visible to a transform and can
%% be rewritten into a form with no real-time dependence at all:
%%
%%     begin
%%         Ref  = make_ref(),
%%         TRef = eta_time:arm_after(T, Ref),
%%         receive
%%             Pat1 -> eta_time:disarm_after(TRef, Ref), Body1;
%%             ...
%%             {'$eta_after', G} when G =:= Ref -> B
%%         end
%%     end
%%
%% The `after` block becomes an ordinary clause, so the wait is on a message and
%% the virtual clock can deliver it. Under `eta_sched` the waiting process is
%% correctly unrunnable until then, and a 60-second timeout costs microseconds.
after_pass(Forms) ->
    case after_enabled(Forms) of
        false ->
            Forms;
        true ->
            {Forms1, _Counter} = after_walk(Forms, 0),
            Forms1
    end.

%% On unless a module says otherwise. A knob you have to know about is a silent
%% determinism leak waiting to happen: without this, a module compiled with the
%% transform and holding one `receive ... after 5000` gets a real-clock timeout
%% under simulation, and nothing reports it. Opting out is for someone who has
%% measured a problem, not something to get right in advance.
after_enabled([{attribute, _, eta_after, false} | _]) -> false;
after_enabled([_ | Rest]) -> after_enabled(Rest);
after_enabled([]) -> true.

%% Postorder walk threading a counter, so the variables introduced for each
%% rewritten receive are unique within the module.
after_walk({'receive', Anno, Clauses, {integer, _, 0} = Zero, AfterBody}, N) ->
    %% An optimisation, not a correctness guard — `eta_time:arm_after/2` handles a
    %% zero timeout correctly however it arrives. Skipping the rewrite when the
    %% zero is visible at compile time just saves a ref, a send and a flush on
    %% every poll, and `after 0` tends to sit on hot paths.
    {Clauses1, N1} = after_walk(Clauses, N),
    {AfterBody1, N2} = after_walk(AfterBody, N1),
    {{'receive', Anno, Clauses1, Zero, AfterBody1}, N2};
after_walk({'receive', Anno, Clauses, Timeout, AfterBody}, N) ->
    {Clauses1, N1} = after_walk(Clauses, N),
    {Timeout1, N2} = after_walk(Timeout, N1),
    {AfterBody1, N3} = after_walk(AfterBody, N2),
    {after_expand(Anno, Clauses1, Timeout1, AfterBody1, N3), N3 + 1};
after_walk(Tuple, N) when is_tuple(Tuple) ->
    {List, N1} = after_walk(tuple_to_list(Tuple), N),
    {list_to_tuple(List), N1};
after_walk(List, N) when is_list(List) ->
    lists:mapfoldl(fun after_walk/2, N, List);
after_walk(Other, N) ->
    {Other, N}.

after_expand(Anno, Clauses, Timeout, AfterBody, N) ->
    RefV = after_var(Anno, "__DstAfterRef", N),
    TRefV = after_var(Anno, "__DstAfterTRef", N),
    GotV = after_var(Anno, "__DstAfterGot", N),

    %% A fresh variable compared in a guard, rather than matching the bound
    %% `Ref` directly. Matching it is correct and emits "variable is already
    %% bound" on every rewritten receive, which breaks `--warnings-as-errors`.
    TimeoutClause =
        {clause, Anno, [{tuple, Anno, [{atom, Anno, '$eta_after'}, GotV]}],
            [[{op, Anno, '=:=', GotV, RefV}]], AfterBody},

    %% The disarm goes at the head of each clause rather than after the receive.
    %% Saving the receive's value to disarm afterwards forces a block whose last
    %% expression is that saved value, which takes the receive out of tail
    %% position — for `loop() -> receive ... -> loop() end` that turns constant
    %% stack into unbounded growth. It also makes the disarm exception-safe for
    %% free, since it has already run before any body that might throw.
    Disarm = remote_call(Anno, eta_time, disarm_after, [TRefV, RefV]),
    Clauses1 = [after_prepend(Disarm, C) || C <- Clauses],

    {block, Anno, [
        {match, Anno, RefV, remote_call(Anno, erlang, make_ref, [])},
        {match, Anno, TRefV, remote_call(Anno, eta_time, arm_after, [Timeout, RefV])},
        {'receive', Anno, Clauses1 ++ [TimeoutClause]}
    ]}.

after_prepend(Expr, {clause, Anno, Pats, Guards, Body}) ->
    {clause, Anno, Pats, Guards, [Expr | Body]}.

after_var(Anno, Prefix, N) ->
    {var, Anno, list_to_atom(Prefix ++ integer_to_list(N))}.

remote_call(Anno, Mod, Fun, Args) ->
    {call, Anno, {remote, Anno, {atom, Anno, Mod}, {atom, Anno, Fun}}, Args}.

%% ---------------------------------------------------------------------------
%% State-time-out pass — applied to every `gen_statem`
%% ---------------------------------------------------------------------------

%% Puts a `gen_statem`'s state time-outs on the virtual clock. See `eta_statem`
%% for what the generated code does and why it takes three pieces; this is only
%% the code generation.
%%
%% Two edits per state callback, and the second is the unusual one:
%%
%%     StateName(info, {'$eta_statem', Ref}, _) ->      %% prepended
%%         eta_statem:fire(Ref);
%%     StateName(T = Type, Content, Data) ->            %% original, wrapped
%%         eta_statem:return(T, state_name, begin OriginalBody end).
%%
%% **Prepended, not appended.** The delivery message arrives as an ordinary
%% `info` event, and clause selection happens before any wrapper can run — so a
%% module whose own clauses do not have a catch-all would die of `function_clause`
%% on the very event that is supposed to be its time-out. Going first also means
%% the module cannot accidentally match it.
%%
%% The state handed to `return/3` differs by callback mode, which is the whole
%% reason the two are told apart here. In `handle_event_function` mode it is the
%% third argument, bound to a fresh variable because the clause may have written
%% any pattern there — or ignored it. In `state_functions` mode the state *is*
%% the function's name, which this pass knows statically and can write as a
%% literal.
%%
%% The **event type** is bound the same way, from the first argument, and is
%% needed for a narrower reason: a `state_timeout` event means the time-out that
%% produced it has stopped running, and `eta_statem` has to know that before it
%% reads the return. See `eta_statem:return/3`.
%%
%% Unconditional, for the same reason the `after` pass is: a state time-out is a
%% real-clock dependence a machine can hold, and one that does not even leave a
%% stray timer behind to report it. There is no attribute to turn it off, because
%% a `gen_statem` that wants none simply sets none.
statem_timeout_pass(Forms) ->
    case lists:member(gen_statem, behaviours(Forms)) of
        false ->
            Forms;
        true ->
            Callbacks = statem_callbacks(Forms),
            [statem_timeout_form(F, Callbacks) || F <- Forms]
    end.

%% `init/1` gets the wrapper and no prepended clause. It can carry actions, and
%% `eta_sched:statem_start_link/3` hands them to `gen_statem:enter_loop/6`, so a
%% time-out set there would be armed by OTP before the machine saw an event. It
%% is not a state callback, so no time-out is ever delivered *to* it.
statem_timeout_form({function, Anno, init, 1, Clauses}, _Callbacks) ->
    {function, Anno, init, 1, [statem_init_clause(C) || C <- Clauses]};
statem_timeout_form({function, Anno, Name, Arity, Clauses}, Callbacks) ->
    case sets:is_element({Name, Arity}, Callbacks) of
        true ->
            Wrapped = [statem_timeout_clause(C, Name, Arity) || C <- Clauses],
            {function, Anno, Name, Arity, [statem_fire_clause(Anno, Arity) | Wrapped]};
        false ->
            {function, Anno, Name, Arity, Clauses}
    end;
statem_timeout_form(Form, _Callbacks) ->
    Form.

statem_init_clause({clause, Anno, Pats, Guards, Body}) ->
    {clause, Anno, Pats, Guards, [
        remote_call(Anno, eta_statem, init_return, [{block, Anno, Body}])
    ]}.

%% `handle_event/4` — the state is the third argument. Fresh variables are bound
%% to whatever patterns the clause used, the same device `wrap_handle_call_clause/1`
%% needs for `From` and for the same reason: a pattern may be a match, a
%% destructuring, or `_`.
statem_timeout_clause({clause, Anno, [Type, Content, State, Data], Guards, Body}, handle_event, 4) ->
    T = {var, Anno, '$eta_statem_event'},
    V = {var, Anno, '$eta_statem_state'},
    Pats = [{match, Anno, T, Type}, Content, {match, Anno, V, State}, Data],
    {clause, Anno, Pats, Guards, [
        remote_call(Anno, eta_statem, return, [T, V, {block, Anno, Body}])
    ]};
%% A state function — the state is its name, so only the event type is bound.
statem_timeout_clause({clause, Anno, [Type, Content, Data], Guards, Body}, Name, 3) ->
    T = {var, Anno, '$eta_statem_event'},
    {clause, Anno, [{match, Anno, T, Type}, Content, Data], Guards, [
        remote_call(Anno, eta_statem, return, [T, {atom, Anno, Name}, {block, Anno, Body}])
    ]};
statem_timeout_clause(Clause, _Name, _Arity) ->
    Clause.

%% `F(info, {'$eta_statem', Ref}, _, _) -> eta_statem:fire(Ref).`, at the arity
%% the callback mode implies. The tag comes from `eta_statem:tag/0` rather than
%% being written here, so the pattern that catches the message and the code that
%% sends it cannot drift apart.
statem_fire_clause(Anno, Arity) ->
    Ref = {var, Anno, '$eta_statem_ref'},
    U = {var, Anno, '_'},
    Msg = {tuple, Anno, [{atom, Anno, eta_statem:tag()}, Ref]},
    Ignored = lists:duplicate(Arity - 2, U),
    {clause, Anno, [{atom, Anno, info}, Msg | Ignored], [], [
        remote_call(Anno, eta_statem, fire, [Ref])
    ]}.

%% ---------------------------------------------------------------------------
%% gen_fsm time-out pass — applied to every `gen_fsm`
%% ---------------------------------------------------------------------------

%% Puts a `gen_fsm`'s time-outs on the virtual clock. See `eta_fsm` for what the
%% generated code does; this is only the code generation, and it is one edit
%% per callback:
%%
%%     StateName(Event, Data) ->
%%         eta_fsm:return(eta_fsm:enter(), begin OriginalBody end).
%%
%% Arguments are evaluated left to right, so `enter/0` reads the pending
%% time-out before the body runs and `return/2` compares against it after — the
%% device that lets a state function call another one directly without the
%% outer return cancelling what the inner one armed.
%%
%% No clause is prepended: `gen_fsm` dispatches the deadline's message to the
%% state function itself. See `eta_fsm:message/1`.
%%
%% ## Which functions are wrapped
%%
%% A `gen_fsm`'s state functions are named by its states, so as with
%% `gen_statem` there is no fixed list: every exported function of arity 2 or 3
%% is a candidate, less `terminate/3`, plus `handle_sync_event/4` and `init/1`.
%% That takes in the module's API — `start/3` is exported at arity 3 — which is
%% harmless: `eta_fsm:return/2` leaves any value that is not a `gen_fsm` return
%% alone, and `enter/0` has no side effects.
fsm_timeout_pass(Forms) ->
    case lists:member(gen_fsm, behaviours(Forms)) of
        false ->
            Forms;
        true ->
            Callbacks = fsm_callbacks(Forms),
            [fsm_timeout_form(F, Callbacks) || F <- Forms]
    end.

fsm_callbacks(Forms) ->
    Exported = exported(Forms),
    Fixed = sets:from_list([{init, 1}, {handle_sync_event, 4}]),
    States = sets:from_list([
        {N, A}
     || {N, A} <- sets:to_list(Exported), A =:= 2 orelse A =:= 3, {N, A} =/= {terminate, 3}
    ]),
    sets:union(States, sets:intersection(Exported, Fixed)).

fsm_timeout_form({function, Anno, Name, Arity, Clauses}, Callbacks) ->
    case sets:is_element({Name, Arity}, Callbacks) of
        true -> {function, Anno, Name, Arity, [fsm_timeout_clause(C) || C <- Clauses]};
        false -> {function, Anno, Name, Arity, Clauses}
    end;
fsm_timeout_form(Form, _Callbacks) ->
    Form.

fsm_timeout_clause({clause, Anno, Pats, Guards, Body}) ->
    {clause, Anno, Pats, Guards, [
        remote_call(Anno, eta_fsm, return, [
            remote_call(Anno, eta_fsm, enter, []),
            {block, Anno, Body}
        ])
    ]}.

%% ---------------------------------------------------------------------------
%% Observability pass — applied only to a module declaring `-eta_observe(...)`
%% ---------------------------------------------------------------------------

%% The `gen_server` callbacks whose return value carries the state.
-define(WRAPPED, [
    {init, 1},
    {handle_call, 3},
    {handle_cast, 2},
    {handle_info, 2},
    {handle_continue, 2},
    {code_change, 3}
]).

-define(PUBLISH_FUN, '$eta_observe').
-define(PUT_FUN, '$eta_observe_put').

%% Applied only when the module declares `-eta_observe(...)`; otherwise the forms
%% pass through untouched.
observe_pass(Forms) ->
    case spec(Forms) of
        none ->
            Forms;
        Spec ->
            {Record, Fields} = resolve(Spec, records(Forms)),
            Anno = erl_anno:new(0),
            {Callbacks, Shapes} = observe_target(Forms),
            Wrapped = [wrap(F, Callbacks) || F <- Forms],
            insert_before_eof(Wrapped, helpers(Anno, Shapes, Record, Fields))
    end.

%% Which callbacks to republish from, and which return shapes carry the state.
%%
%% For a `gen_statem` the observed term is the **data**, not the state name: the
%% state name is one atom a run can read off the trace, and the data is what an
%% invariant is actually about. The callbacks are the same set the reply pass
%% wraps, plus `init/1` — a machine that publishes nothing until its first event
%% is one an invariant cannot check at step zero.
observe_target(Forms) ->
    case lists:member(gen_statem, behaviours(Forms)) of
        true -> {sets:add_element({init, 1}, statem_callbacks(Forms)), statem};
        false -> {sets:from_list(?WRAPPED), server}
    end.

%% ---------------------------------------------------------------------------
%% Reading the declaration
%% ---------------------------------------------------------------------------

spec([{attribute, _, eta_observe, Spec} | _]) -> Spec;
spec([_ | Rest]) -> spec(Rest);
spec([]) -> none.

records(Forms) ->
    maps:from_list([
        {Name, [field_name(F) || F <- FieldDecls]}
     || {attribute, _, record, {Name, FieldDecls}} <- Forms
    ]).

field_name({record_field, _, {atom, _, Name}}) -> Name;
field_name({record_field, _, {atom, _, Name}, _Default}) -> Name;
field_name({typed_record_field, Inner, _Type}) -> field_name(Inner).

%% Two forms, and neither of them guesses a record name.
%%
%% `all` publishes whatever state the callback returned, whatever its shape.
%% `{Record, Fields}` publishes named fields, and is guarded on the record tag so
%% a callback returning something else publishes nothing rather than a wrong
%% `element/2` offset.
%%
%% There used to be a third form, a bare field list, which assumed the record was
%% called `state`. It is gone: a module whose record is `#st{}` got a compile
%% error naming a record it had never declared, and the reader has to know the
%% convention to understand why.
resolve(all, _Records) ->
    {any, all};
resolve({Record, Fields}, Records) when is_atom(Record), is_list(Fields) ->
    {Record, positions(Record, Fields, Records)};
resolve(Spec, _Records) ->
    error({eta_observe, {bad_spec, Spec, <<"expected all or {RecordName, [Field]}">>}}).

positions(Record, Fields, Records) ->
    Declared =
        case maps:find(Record, Records) of
            {ok, D} ->
                D;
            error ->
                error({eta_observe, {no_such_record, Record}})
        end,
    [{F, position(F, Record, Declared)} || F <- Fields].

%% A field that does not exist is a compile-time error rather than a silently
%% wrong `element/2` offset.
position(Field, Record, Declared) ->
    case index_of(Field, Declared, 2) of
        none -> error({eta_observe, {no_such_field, Record, Field, Declared}});
        N -> N
    end.

index_of(_F, [], _N) -> none;
index_of(F, [F | _], N) -> N;
index_of(F, [_ | Rest], N) -> index_of(F, Rest, N + 1).

%% ---------------------------------------------------------------------------
%% Rewriting
%% ---------------------------------------------------------------------------

wrap({function, Anno, Name, Arity, Clauses}, Callbacks) ->
    case sets:is_element({Name, Arity}, Callbacks) of
        true -> {function, Anno, Name, Arity, [wrap_clause(C) || C <- Clauses]};
        false -> {function, Anno, Name, Arity, Clauses}
    end;
wrap(Form, _Callbacks) ->
    Form.

wrap_clause({clause, Anno, Pats, Guards, Body}) ->
    Call = {call, Anno, {atom, Anno, ?PUBLISH_FUN}, [{block, Anno, Body}]},
    {clause, Anno, Pats, Guards, [Call]}.

insert_before_eof([{eof, _} = Eof | Rest], Helpers) ->
    Helpers ++ [Eof | Rest];
insert_before_eof([Form | Rest], Helpers) ->
    [Form | insert_before_eof(Rest, Helpers)];
insert_before_eof([], Helpers) ->
    Helpers.

%% ---------------------------------------------------------------------------
%% Generated code
%% ---------------------------------------------------------------------------

helpers(Anno, Shapes, Record, Fields) ->
    [publish_fun(Anno, Shapes), put_fun(Anno, Record, Fields)].

%% '$eta_observe'(Ret) -> _ = case Ret of ... end, Ret.
%%
%% Every gen_server return shape carries its state in a position the leading tag
%% disambiguates: {reply,_,S} against {stop,_,S} at arity three, {reply,_,S,_}
%% against {stop,_,_,S} at arity four.
%%
%% The gen_statem shapes are read the same way, with the **data** in the observed
%% position. `keep_state_and_data` and `repeat_state_and_data` carry nothing new
%% and fall through to the catch-all, which is right: they say the data is
%% unchanged, so the last publish still stands.
publish_fun(Anno, Shapes) ->
    Ret = {var, Anno, 'Ret'},
    S = {var, Anno, 'S'},
    Put = fun(Pats) ->
        {clause, Anno, [{tuple, Anno, Pats}], [], [
            {call, Anno, {atom, Anno, ?PUT_FUN}, [S]}
        ]}
    end,
    U = {var, Anno, '_'},
    A = fun(Name) -> {atom, Anno, Name} end,
    Clauses =
        case Shapes of
            server ->
                [
                    Put([A(reply), U, S]),
                    Put([A(reply), U, S, U]),
                    Put([A(noreply), S]),
                    Put([A(noreply), S, U]),
                    Put([A(stop), U, S]),
                    Put([A(stop), U, U, S]),
                    Put([A(ok), S]),
                    Put([A(ok), S, U])
                ];
            statem ->
                [
                    Put([A(next_state), U, S]),
                    Put([A(next_state), U, S, U]),
                    Put([A(keep_state), S]),
                    Put([A(keep_state), S, U]),
                    Put([A(repeat_state), S]),
                    Put([A(repeat_state), S, U]),
                    Put([A(stop), U, S]),
                    Put([A(stop_and_reply), U, U, S]),
                    %% init/1.
                    Put([A(ok), U, S]),
                    Put([A(ok), U, S, U])
                ]
        end,
    Body = [
        {match, Anno, U, {'case', Anno, Ret, Clauses ++ [{clause, Anno, [U], [], [A(ok)]}]}},
        Ret
    ],
    {function, Anno, ?PUBLISH_FUN, 1, [{clause, Anno, [Ret], [], Body}]}.

%% For `all`, one unguarded clause:
%%
%%     '$eta_observe_put'(S) -> put(Key, S), ok.
%%
%% For named fields, guarded on the record tag, with a fallback that publishes
%% nothing:
%%
%%     '$eta_observe_put'(S) when element(1, S) =:= Record -> put(Key, #{...}), ok;
%%     '$eta_observe_put'(_) -> ok.
put_fun(Anno, _Record, all) ->
    S = {var, Anno, 'S'},
    {function, Anno, ?PUT_FUN, 1, [
        {clause, Anno, [S], [], [put_call(Anno, S), {atom, Anno, ok}]}
    ]};
put_fun(Anno, Record, Fields) ->
    S = {var, Anno, 'S'},
    Guard = [
        [
            {call, Anno, {atom, Anno, is_tuple}, [S]},
            {op, Anno, '=:=', {call, Anno, {atom, Anno, element}, [{integer, Anno, 1}, S]},
                {atom, Anno, Record}}
        ]
    ],
    Observed =
        {map, Anno, [
            {map_field_assoc, Anno, {atom, Anno, F},
                {call, Anno, {atom, Anno, element}, [{integer, Anno, N}, S]}}
         || {F, N} <- Fields
        ]},
    {function, Anno, ?PUT_FUN, 1, [
        {clause, Anno, [S], Guard, [put_call(Anno, Observed), {atom, Anno, ok}]},
        {clause, Anno, [{var, Anno, '_'}], [], [{atom, Anno, ok}]}
    ]}.

put_call(Anno, Term) ->
    {call, Anno, {remote, Anno, {atom, Anno, erlang}, {atom, Anno, put}}, [
        {atom, Anno, eta_observe:key()}, Term
    ]}.
