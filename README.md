<img src="assets/eta.svg" alt="" width="112" align="right">

# eta

Deterministic simulation testing for the BEAM.

(Said like the Greek letter η, **AY-tuh** or **EE-tuh**.)

When your project's tests run, `eta` transforms your code via an Erlang
`parse_transform` so that it can be driven by a special deterministic scheduler
and a virtual clock. You define a meaningful workload to exercise your system,
and `eta` will help you inject faults to reach interesting behavior. When
pathology is found, `eta` gives you a perfectly reproducible trace to debug.
This all happens at test time; the code that gets deployed to prod is untouched.

## What it does

- **Serializes scheduling.** `eta_sched` suspends every process it owns and
  resumes exactly one at a time, letting it run until it blocks. The next
  process to run is decided by the seed.
- **Virtualizes time.** `eta_time` is a clock that only moves when the driver
  moves it, which it does when nothing is runnable, jumping straight to the
  next deadline. A 30 second timeout costs nothing.
- **Records and replays.** `eta_run` records every decision it made, and
  `replay/3` follows that trace back exactly.
- **Shrinks failures.** `eta_shrink` delta-debugs a failing trace down to the
  decisions that matter, then verifies the result still reproduces.
- **Explains failures.** A trace says which process ran, not what it did.
  `eta_log` records both on one timeline, with your processes named, so a
  counterexample reads as a story instead of a column of integers.
- **Renders to an interactive HTML file.** `eta_explore` replays a trace and
  writes one HTML file. Each process is a column. Each step, message, timer and
  state change is a row. The file opens in a browser without a server.
- **Shows where each event comes from.** In the HTML file, a message, a log
  line and a step have the file and line of the code that produced them, with
  the source lines around it.
- **Steps through a replay in the shell.** `eta:replay/3` pauses a replay before
  each trace entry. `eta:step()` and `eta:next_op()` move it forward, and
  `eta:i()`, `eta:state/1` and `eta:where/1` inspect the paused system.
- **Releases a paused system.** `eta:release()` ends the simulation at the
  current entry. The clock switches to real time, and the pending timers become
  Erlang timers. The system then runs without the harness, and an operator can
  call the system's own API.
- **Reads frozen state.** `eta_observe` gets a suspended process's state out
  without asking it anything, which is the only way an invariant can inspect a
  system the scheduler has stopped.
- **Injects network faults.** `eta_net` can be configured to automatically inject
  faults in message delivery on simulated Erlang nodes, and to deliver the
  events a real link or node failure produces: `nodedown`/`nodeup` signals,
  `noconnection` DOWNs for every monitor held across the break, and node death as
  a single operation.

## Getting Started

<!-- tabs-open -->

### Erlang

An Erlang module opts in to DST by including the header file. This configures the `parse_transform`
to operate on that module. We encourage using a wrapper to keep build dependencies clean.

```erlang
-module(my_server).
-behaviour(gen_server).

%% your wrapper: includes eta.hrl in the DST build, nothing anywhere else
-include("myapp_eta.hrl").
-eta_observe(all).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

init(_) ->
    _ = erlang:send_after(50, self(), tick),   % rewritten to the virtual clock
    {ok, #{count => 0}}.

handle_call(_Req, _From, State) -> {reply, ok, State}.
handle_cast(_Msg, State) -> {noreply, State}.

handle_info(tick, State = #{count := N}) ->
    _ = erlang:send_after(50, self(), tick),
    {noreply, State#{count := N + 1}}.
```

### Elixir

Elixir is supported via an addition mix compiler step. The eta compiler operates on
the BEAM files on disk and applies the same transformations as the `parse_transform`.
A module opts in to DST with `use Eta`, via a wrapper module.

```elixir
defmodule MyServer do
  # your wrapper: `use Eta, observe: :all` in the :dst build, nothing anywhere else
  use MyApp.Eta, observe: :all
  use GenServer

  def init(_) do
    _ = Process.send_after(self(), :tick, 50)   # rewritten to the virtual clock
    {:ok, %{count: 0}}
  end

  def handle_info(:tick, state) do
    _ = Process.send_after(self(), :tick, 50)
    {:noreply, %{state | count: state.count + 1}}
  end
end
```

<!-- tabs-close -->

See [Setting up a project](docs/02-setting-up.md) for the Erlang and Elixir build
configurations.

A system under test provides some **strictly deterministic** callbacks (see `eta_harness`), and a run is one
call, with a seed. In this example the seed is `7`:

```erlang
#{outcome := Outcome, trace := Trace} =
    eta_run:run(my_harness, #{seed => 7, max_ops => 25, max_steps => 20000, preload => [my_app]}).
```

When a run fails, shrink it:

```erlang
#{trace := Minimal, verified := true} =
    eta_shrink:shrink(my_harness, Trace, #{seed => 7, max_ops => 25, preload => [my_app]}).
```

The seed produces the same trace each time, and the shrink reduces the size of that trace.

To run many seeds, use `eta_run:sweep/3`. The sweep stops at the first seed that fails and shrinks the trace of that run:

```erlang
#{outcome := ok} =
    eta_run:sweep(my_harness, lists:seq(1, 200), #{max_ops => 25, preload => [my_app]}).
```

### Inspecting a run

For a failing run, inspect the shrunk trace. Write a page for the trace:

```erlang
{ok, Rec} = eta_explore:record(my_harness, Minimal, #{seed => 7, max_ops => 25, preload => [my_app]}),
ok = eta_explore:write("run.html", Rec).
```

The options must be the options of the run and of the shrink.

#### Example: a healthy run and a violation

The two-phase commit example in `test/support` has a planted bug. Two pages of
one transaction, one healthy and one with the bug, show how a violation differs
from a healthy run.

Start a shell at the root of this repository:

```bash
rebar3 shell
```

Compile the example, then record and write both runs:

```erlang
[{ok, _} = c("test/support/" ++ M, [{d, 'DST'}, {outdir, "_build"}])
 || M <- ["eta_2pc", "eta_2pc_coordinator", "eta_2pc_participant", "eta_2pc_lazy"]],
Happy = #{seed => 1, max_ops => 1, net => true, config => #{plan => [yes, yes, yes]}, preload => [eta]},
#{outcome := ok, trace := HappyTrace} = eta_run:run(eta_2pc, Happy),
{ok, HappyRec} = eta_explore:record(eta_2pc, HappyTrace, Happy),
ok = eta_explore:write("happy.html", HappyRec),
Bug = #{seed => 3, max_ops => 1, net => true,
        config => #{mode => first_vote_wins, plan => [yes, no, yes]}, preload => [eta]},
#{outcome := {violation, _}, trace := BugTrace} = eta_run:run(eta_2pc, Bug),
{ok, BugRec} = eta_explore:record(eta_2pc, BugTrace, Bug),
ok = eta_explore:write("violation.html", BugRec).
```

The options of the two runs:

| Option | Healthy run | Violation |
|---|---|---|
| `plan` | All 3 participants vote yes. | Participant 2 votes no. |
| `mode` | `correct` (the default): the coordinator waits for all votes. | `first_vote_wins`, the planted bug: the coordinator decides on the first vote that arrives. |
| `seed` | 1 | 3. With this seed, a yes vote arrives before the no vote. |
| `net => true` | Starts `eta_net` with no faults. The page shows only messages that pass through `eta_net`. | The same |
| `{d, 'DST'}` | Turns on `eta_transform` and the `?ETA_LOG` macros in the example. | The same |

Open both files in a browser and compare them:

1. **The operation.** The operations list gives the workload of each run:
   "Transaction 1: all participants vote yes", and "Transaction 1: participant
   2 votes no".
2. **The coordinator's step after the votes.** In the healthy run, the
   coordinator logs `vote_received` 3 times, then `{decided,1,commit}`. In the
   violation, it logs one `vote_received` from participant 3, then
   `{decided,1,commit}`, then `late_vote` for participants 2 and 1. The `no` vote
   arrives after the decision and is ignored.
3. **The source.** Select the `decision` message or the `decided` log line. The
   detail shows `eta_2pc_coordinator.erl` and the line that decides.
4. **The outcome.** The violation page shows `violation` in the top bar. The last
   row shows the invariant that failed: the participants disagreed about the
   transaction.

![The violation page with the late no vote of participant 2 selected](assets/explore.png)

[Inspecting a run](docs/08-inspecting-a-run.md) describes the page, the `eta`
functions for the shell and the release of a paused system.

### Prompting an LLM

Modern LLMs are effective at building the DST harness and interpretting the results. An initial prompt like the one below has been shown to yield high quality findings for projects that are conducive to deterministic testing, such as implementations of Raft distributed consensus. All findings should be independently confirmed.

```
Using deterministic simulation testing library eta in path
../eta, create a comprehensive DST suite for this project,
where applicable. Start simple and progress to more intense
fault injection scenarios. Stop when you find a verifiable
bug. Minimal changes to the project and to the eta project
are desirable, but if workarounds increase dramatically in
complexity, then stop and propose changes to one or the
other. Put findings in dst/FINDINGS.md
```

## Examples

`eta` includes some simple distributed systems in order to illustrate DST:

1. A [two-phase commit implementation](test/support/eta_2pc.erl), which is used in `eta`'s own tests.
2. An [ABD Qurom Register in Erlang](docs/06-a-journey-through-dst.md) and [in Elixir](docs/07-a-journey-through-dst-elixir.md), that is written as an end-to-end walkthrough.
3. A [leader election by heartbeat lease](test/support/eta_elect.erl), for which correctness relies heavily on the clock, unlike the first two examples.

## Documentation

1. [What DST is](docs/01-what-dst-is.md). Discusses the kinds of bugs we're
   looking for, how the technique works, and how your project implementation
   needs to change to use it.
2. [Setting up a project](docs/02-setting-up.md). Includes build configuration,
   some first steps to remove nondeterminism, and getting the system running
   for the first time.
3. [A worked example](docs/03-two-phase-commit.md). A simple two-phase commit
   implementation, with an included bug for demonstration.
4. [Writing a system under test](docs/04-writing-a-system-under-test.md). The
   behaviour callbacks and the practices around them.
5. [Hazards](docs/05-gotchas.md). Nondeterminism can leak in from
   many sources. This page details some common pain points.
6. [A journey through DST](docs/06-a-journey-through-dst.md). The whole thing
   end to end: an empty directory becomes a quorum register with a
   planted bug, and the bug becomes a minimized, replayable failure that
   explains itself.
7. [A journey through DST, in Elixir](docs/07-a-journey-through-dst-elixir.md).
   The same walkthrough with the register built in Elixir.
8. [Inspecting a run](docs/08-inspecting-a-run.md). The HTML page of a run,
   the `eta` functions for the shell, and the release of a paused system.

[docs/design.md](docs/design.md) describes the design of eta for people who
change eta: the components, the reason for each significant decision, the
limitations, the open problems and the planned work.

## Installation

We suggest setting up a separate build profile called `dst`.

```elixir
def deps do
  [{:eta, "~> 0.1", only: :dst}]
end
```

and in rebar3, a `dst` profile can run as `rebar3 as dst eunit`.

Your modules don't include `eta.hrl` directly. They include a wrapper of your
own, `include/myapp_eta.hrl`, which is what keeps `eta` out of every other
build:

```erlang
-ifdef(DST).
-include_lib("eta/include/eta.hrl").
-else.
-define(ETA_LABEL(Label), ok).
-define(ETA_LOG(Event), 0).
-endif.
```

[Setting up a project](docs/02-setting-up.md) has the whole configuration for
both build tools, and the reasons for the design choices.

## Status

Early and under development.

### Known gaps, roughly by size

- **Interleavings that depend on preemption or yielding.** eta cannot reproduce
  interleavings that depend on reduction-based preemption and/or process
  yielding, since a process yields only when it blocks in a receive or exits.
  Another process cannot act between two sends, or between two ETS writes, in
  one step.
- **Elixir's `Task` and `Agent` are not simulated by default.** Both spawn and
  wait inside the Elixir standard library, where the scheduler cannot gate them,
  so under a run their entry points raise by name rather than quietly running
  outside the schedule. `Eta.Beam.instrument/1` lifts that for a module by
  rewriting it in memory, along with whatever else the system runs on that it
  does not own. `GenServer`, `:gen_statem`, timers, clock reads
  (`DateTime.utc_now/0` included), `receive ... after`, spawns and monitors
  are all covered; see the Elixir section of `eta_transform`'s docs for the
  boundary.
- **One simulation per VM.** `eta_time` and `eta_log` keep state in named ETS
  tables, so runs must be serial. Keep the tests `async: false`. This is one of
  the reasons we suggest running simulations from their own build profile, so
  the constraint stays off your ordinary suite.

## AI full disclosure

 - This software is developed with strong assistance from LLMs and with humans 
   leading the ideas, testing, and debugging. We say this openly because it shaped
   how the project was built. If you are not happy with AI-developed code, this
   software is not for you. This disclosure was adopted from [antirez/ds4](https://github.com/antirez/ds4).
 - We strive to write and edit the documentation for human consumption. LLM-speak
   will eventually be rooted out in favor of imperfect human writing. Documentation
   generated wholly by LLMs must be annotated as such.

## Etymology

The name is short for [**étalon**](https://en.wikipedia.org/wiki/Standard_(metrology)).
You may also think of it as the **E**rlang **T**race [**A**ugur](https://en.wikipedia.org/wiki/Augur).

---

The eta in the logo is outlined from [STIX](https://www.stixfonts.org) General
Italic, used under the SIL Open Font License.
