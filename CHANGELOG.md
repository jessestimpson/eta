# Changelog

## v0.2.0 (TBD)

### Enhancements

- Elixir support: `use Eta` and the `mix compile.eta` compiler.
- Preemption points. The attribute `-eta_preempt([Module | {Module, Function,
  Arity}])` of a transformed module names calls, for example the calls of `ets`
  and `atomics`. With the new run option `preempt`, a probability from 0.0 to
  1.0, a process yields before such a call as the seed decides, so that another
  process can run between 2 calls of one callback, as on the BEAM. The default
  is 0.0, which is the behaviour of before. `eta_sched:preempt/0` is the
  function behind the attribute. `eta_sched:preempted/1` tells a harness whether
  a process waits at a preemption point. The `sched` statistics have the new
  counters `preempt_points` and `preemptions`. A call with a variable in the
  place of the function, such as `ets:Step(T, Key)`, is a preemption point if
  the attribute names the module, or names a function of the module with the
  arity of the call.
- `eta_sched` counts each step in which the stepped process makes a
  `gen_server` call to a live process that the scheduler does not own, in the
  new statistic `outside_calls`. The answer of such a process arrives at a
  time that the real clock decides. `eta_run:audit/1` reports a run with a
  count above 0, and a warning names the destination and the request. The
  count does not depend on the time of the answer, so every run of the code
  path reports it.
- The 2 limits of a step are options: `step_timeout` (default 1000 ms) and
  `max_step_events` (default 100000), for `eta_sched:new/1` and
  `eta_run:run/2`. Each one also takes `infinity`. Both were constants. A
  system in which a process computes for longer than 1 second between 2
  `receive` expressions, such as an interpreter that runs a guest program,
  had a step time-out in each run.
- `eta_explore` writes one run as an HTML page. The page shows each process as
  a column and each event as a row: steps, operations, clock advances,
  messages, timers and log events. A message is an arrow, and a delayed message
  is a sloped arrow to the row of its arrival. `eta_explore:record/3` replays a
  trace and returns a recording, and `eta_explore:write/2` writes the page. The
  page lists the operations of the run. For a process that publishes its state
  with `eta_observe`, the page shows the state after each row, and lists every
  change of a key. `eta_explore:focus/2` names the processes whose columns the
  page shows first. With the new value
  `messages` of the run option `log`, `eta_log` records each message that
  `eta_net` routes, each timer that fires and each change of a published
  state. The new run option `log_view` takes a function that reduces a
  published state to the term that the log records. The new optional
  callbacks `c:eta_harness:describe/1` and `c:eta_harness:describe_op/1`
  describe the workload and each operation in words on the page. The state
  table has one row for each key of a map and for each field of a record,
  including a record that is the value of a key, such as `core.commit_index`.
  The Fields menu hides fields, and the page hides a state row in which no
  shown field changed. An Elixir struct prints as `%Name{field: value}` on the
  page and in the `eta` shell functions. A message that is a struct has the name
  of the struct as its label, and the state table has one row for each field of
  a struct. The page prints a
  tuple that matches a record definition as that record, with the field names.
  A message that is a record with one field that holds another record has a
  label that names both records, such as `envelope: vote`.
- Source locations. In a run with `log => messages`, `eta_log` records a
  module and a line for each message (the call that sent it), each `?ETA_LOG`
  call and each step (where the process stopped). `?ETA_LOG` now calls the new
  `eta_log:log/2` with `{?MODULE, ?LINE}`. The page of `eta_explore` shows the
  file, the line and the source lines around it, coloured for Erlang and
  Elixir, in the detail of a row.
- The module `eta` has functions for an operator in the Erlang shell.
  `eta:replay/3` starts a replay that pauses before each trace entry, and
  `eta:step/0`, `eta:next_op/0`, `eta:to_end/0`, `eta:restart/0`,
  `eta:goto/1` and `eta:to_row/1` drive it. `eta:i/0,1`, `eta:procs/0`,
  `eta:state/1`, `eta:mailbox/1`, `eta:stack/1` and `eta:where/1` read the
  paused system without sending it a message. `eta:export/1,2` writes the page
  of the current position. `eta_replay` is the controller behind these
  functions. The new run option `before_entry` of `eta_run:replay/3` pauses a
  replay before each entry.
- `eta:release/0` hands a paused system to the real scheduler. The clock
  switches to real time, and each pending timer becomes an Erlang timer with
  the time that it had left. `eta:stop/0` stops the released system.
- `eta_run:sweep/3` runs a list of seeds, stops at the first run that does not
  pass, and shrinks the trace of a violation. With the option `audit`, a run
  that passes its invariants and fails `eta_run:audit/1` does not pass.
- `eta_shrink:shrink/3` replaces an operation with a smaller operation when the
  harness exports the new optional callback `shrink_op/1`. The result has the
  new key `ops_shrunk`.
- `Eta.Beam.instrument/1` rewrites dependency and stdlib modules in memory.
- `eta_disk`: a simulated disk that loses unsynced writes on `kill_node/2`.
- `eta_ns`: per-node registered names, named ETS tables and `persistent_term` keys.
- `eta_rpc`: `rpc` and `erpc` between simulated nodes.
- `eta_app`, `eta_file`, `eta_dets`: `application`, `file`, `filelib` and `dets`
  without VM service processes.
- `eta_ets`: stable iteration order for hash-based ETS tables.
- `eta_ets`: `ets:tab2file/2,3` and `ets:file2tab/1,2` without `disk_log`.
- `eta_file`: `filelib:ensure_path/1`, `filelib:safe_relative_path/2`,
  `file:del_dir_r/1` and `file:consult/1` without `file_server`.
- `eta_disk` tracks `prim_file:write_file/2`.
- `eta_disk` policy: `sync => barrier`. A sync of a file records the contents of
  the file and makes nothing durable, as `fcntl(F_BARRIERFSYNC)` does for
  `file:sync/1` on macOS. The new function `eta_disk:flush/0` makes the recorded
  contents of the node durable, as `fcntl(F_FULLFSYNC)` does. A crash keeps a
  prefix of the syncs that are not flushed. The default, `sync => durable`, is
  the behaviour of before. `eta_disk:stats/0` has the new counters `flushes`,
  `barriers_kept` and `barriers_undone`.
- `eta_sched:stats/1` and the run result report `pid_reuse`: the number of
  processes whose pid compares below the pid of an earlier process. The VM
  reuses pid values after it has created about as many processes as its
  process limit, and code that depends on the order of pids then does not
  reproduce a run.
- `eta_sched:yield/0` ends the step of the calling process and leaves it
  runnable. A `gen_server` that returns a time-out of 0 from `init/1` or from a
  callback yields before its `timeout`, so other processes can run in between.
- `eta_net` answers node identity and membership calls from its topology.
- `eta_net` simulates distributed spawns, `monitor_node/2,3` and
  `monitor_nodes/1,2` events.
- `eta_net` policy: busy-link fault (`busy_p`, `busy_ms`).
- `eta_net:register_name/3` accepts `{local, Name}` and `{Name, Node}`.
- `eta_net:with_node/2`.
- `eta_net` routes the asynchronous request and response interface of
  `gen_server` and `gen_statem`: `send_request/2,4`, `wait_response`,
  `receive_response` and `check_response`.
- A one-sided partition delivers its events to the other side when it heals.
- `gen_statem` generic time-outs on the virtual clock.
- Gated starts for `proc_lib:start*` and `gen:start/5,6`.
- `rand:bytes/1` and `crypto:strong_rand_bytes/1` are seeded.
- Harness callback `settle_done/1`.
- Run options `busy_steps` and `check_timeout`.
- Faster scheduler steps. A seed can produce a different schedule than in 0.1,
  and a trace recorded with 0.1 may not replay.

### Bug fixes

- A process that a process outside the schedule wakes after the end of its
  step is no longer idle for the rest of the run. An example is a process
  that waits for an answer of `file_server_2`. The answer can arrive while
  the scheduler confirms the block. The process then runs on, and the
  scheduler suspends it outside a `receive`. The scheduler now finds this
  case in the trace events of the process, keeps the process runnable, logs a
  warning that names the receiver of the last message of the process, and
  adds 1 to the new statistic `ran_on`. `eta_run:audit/1` reports a run with
  a `ran_on` above 0.
- A process that the scheduler suspends in a step time-out stays runnable
  when its message queue is empty. `eta_sched` reported such a process as
  idle and did not step it again.
- `eta_transform` rewrites `filelib:file_size/1` and `filelib:last_modified/1`
  to the new functions `eta_file:file_size/1` and `eta_file:last_modified/1`.
  Both functions of `filelib` ask `file_server_2`.
- `eta_transform` rewrites `dets:delete_object/2` to the new function
  `eta_dets:delete_object/2`. The call reached the real `dets`, which has no
  table that `eta_dets:open_file/2` opened, and raised `badarg`.
- The first `handle_continue/2` of a `gen_server` that is started during a run
  is run by `gen_server`. The scheduler ran the callback and accepted 3 returns.
  `{noreply, State, hibernate}` and `{noreply, State, Timeout}` ended the server
  with `case_clause`. `{stop, Reason, State}` and an exception did not call
  `terminate/2`. A throw ended the server with `{nocatch, Value}`.
- A step no longer ends while the process waits for an answer of the VM
  inside a function of the `erlang` module. `erlang:garbage_collect/1`,
  `erlang:check_process_code/2` and `erlang:process_info/2` of another process
  wait in a `receive` of their own, and the answer arrives at a time that the
  VM chooses. The step ended inside the call in 53 to 200 of 200 trials. A
  step with no answer within 1 second ends as a time-out and counts in
  `timeouts`.
- The scheduler settles a death that happens outside a step of the dead
  process: the death of a process that is linked to a process that exits, and
  the death of the target of `erlang:exit/2`. The links and monitors of the
  dead process fired at a time that the VM chose, so two runs of one seed could
  have different schedules. A process that calls `erlang:exit/2` and waits for
  the `DOWN` message takes the message in the same step. See "Deaths outside a
  step" in `eta_sched`.
- `eta_sched:release/1` no longer fails when the `exit` trace event of a
  process arrives during the release.
- `eta_run:run/2` and `eta_run:replay/3` report `sched.cold_code`. The check
  ran only in `eta_sched:run/3`, which `eta_run` does not call, so
  `sched.cold_code` was always `[]` and `audit/1` could not report
  `cold_code`. `eta_sched:check_cold_code/1` makes the check on request.
- A step no longer ends at an `out` trace event from the middle of the step.
  `erlang:demonitor(Ref, [flush])` after a reply through a `reply_demonitor`
  alias schedules the process out and in again, and
  `gen_server:check_response/3` makes that call. A process that sent a message
  to itself later in such a step stayed runnable, and two runs of one seed
  could have different schedules.
- A process that kills a scheduled process no longer waits out its receive
  time-out for the `DOWN`.
- `Process.send_after/3,4` is on the virtual clock under Elixir 1.20.
- `monitor(process, {Name, Node})` to an unregistered name on a simulated node.
- Bare distributed spawns are gated.
- `erlang:is_process_alive/1` no longer hangs a run.
- A start from a process the scheduler does not own goes to OTP.
- An instrumented OTP 28 `supervisor` arms no real hibernate timer.
- A gated `supervisor` starts on OTP 28.
- A gated `gen_server` whose `init/1` returns `{ok, State, hibernate}` starts.
- A gated `gen_server` whose `init/1` returns `{ok, State, 0}` starts.
- The functions that the transform generates have a spec, so a module that is
  compiled with `warn_missing_spec_all` and `warnings_as_errors` compiles.
- A gated start returns `{error, Reason}` when the child dies before it
  acknowledges.
- Messages on one node-to-node link keep their order across senders.
- `eta_net:send/3` honours `noconnect` and `nosuspend`.
- `eta_net:call/3` to a callee that has already exited fails with `noproc`
  without a VM monitor.
- `eta_net:kill_node/2` waits until the `DOWN` messages of VM monitors on the
  killed processes have reached the suspended processes that hold them.
- `erlang:is_process_alive/1` on a suspended process no longer ends the step
  of the caller at a time that the VM decides. `eta_sched:is_alive/1` answers
  from the record of the scheduler.
- A delayed message to a process that has already exited arms no timer, and
  is not reported as a stray timer.
- `eta_net` accepts any term as a node name.
- `eta_net` no longer queries a suspended process during a send.
- A cast, send or `gen_fsm` event to an unregistered `{Name, Node}` is dropped.

## 0.1.1 (2026-09-04)

### Enhancements

- Added `eta_rand`, a seeded stand-in for the process-local `rand` state.
- `gen_fsm` support
- A `gen_server` or `gen_statem` that is started outside the scheduler
  can be detected in certain cases. In those cases, an error is raised:
  `{eta_sched, {start_outside_schedule, _, _}}`
- `eta_sched:release/1` no longer sends a second gate token to a child that
  already received one.
- The simulated wall clock is a function of the seed.
- The `?LOG_*` macros are routed into the run's log. They expand to
  `erlang:apply(logger, macro_log, [Location, Level | Args])` rather than a
  level call, so the transform now rewrites an `erlang:apply/3` with literal
  module and function when the pair is in its table, and `eta_logger` gained
  `macro_log/3,4,5`.
- Added `eta_time:forget/1`, which cancels every timer addressed to a pid, and
  `eta_net:kill_node/2` now calls it for each process it kills.
- Added `eta_time:universal_time/0`, which the parse_transform uses in place of
  `calendar:universal_time/0`.

## 0.1.0 (2026-08-26)

Initial release. `eta` was extracted from the project that motivated it, a
durable process registry, and developed against 2 example systems that ship in
the test suite: a two-phase commit and an ABD quorum register.

### Added

- `eta_sched`, a deterministic scheduler. Suspends every process it owns and
  resumes exactly one at a time, chosen from the seeded RNG. Spawns are gated
  so a new process cannot run before the scheduler owns it, and the run result
  accounts for anything that escaped (`adopted_late`, `timeouts`,
  `cold_code`).
- `eta_time`, a virtual clock. Timers and clock reads move only when the
  driver advances the clock, so a 30 second timeout costs nothing. Includes
  timer fault injection (`skew_ms`, `drop_p`) and stray-timer detection.
- `eta_transform`, the parse transform that points a module at both of the
  above. Rewrites qualified timer, clock, sleep, and spawn calls; puts
  `receive ... after` and `gen_statem`'s `state_timeout` on the virtual
  clock; routes `logger` calls into the run's log; publishes state fields
  declared with `-eta_observe(...)`. A module opts in by including one
  header, and every rewrite is inert outside a simulation.
- `eta_run`, the driver. Turns a seed into a run against an `eta_harness`
  implementation, records every decision as a trace, and replays a trace
  strictly. `audit/1` checks the accounting that determinism depends on,
  `summary/1` renders a result at shell-friendly size, `preload` keeps the
  code server out of the schedule, and `save_fixture`/`replay_fixture` pin a
  reproduction to disk.
- `eta_harness`, the behaviour a system under test implements: 6 required
  callbacks and 2 optional ones (`labels/1`, `check_final/2`).
- `eta_log`, the narrative log. Records what the system did on the same
  timeline as the scheduler's decisions, with processes named, so a
  counterexample reads as a story instead of a column of integers.
- `eta_observe`, for reading a suspended process's state without message
  passing, which is the only way an invariant can inspect a frozen system.
- `eta_net`, a simulated network between simulated nodes. Injects
  message-delivery faults and delivers the events a real link or node failure
  produces: `nodedown`/`nodeup`, `noconnection` DOWNs for monitors held
  across the break, and node death as a single operation.
- `eta_shrink`, which delta-debugs a failing trace down to the decisions that
  matter and verifies the result still reproduces before handing it back.
- A documentation walkthrough, `docs/01` through `docs/06`: what DST is, how
  to set up a project, a worked two-phase commit example, how to write a
  system under test, the gotchas, and an end-to-end journey building the
  quorum register from an empty directory.
