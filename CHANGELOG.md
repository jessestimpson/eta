# Changelog

## 0.2.2 (TBD)

### Enhancements

- `eta_disk` has the policy key `failed_sync`. With `failed_sync => drop`, a
  failed sync drops the data that was not durable, and the next sync returns
  `ok` without that data. `fsync(2)` can behave in this way on Linux. The
  default, `keep`, is the behaviour of before. `eta_disk:stats/0` has the new
  counters `syncs_dropped` and `syncs_incomplete`.

### Bug fixes

- `eta_net:call/3` no longer leaves a `DOWN` message in the mailbox of the
  caller when the server exits after its reply, or at the time of the
  time-out. The exit was reported twice, and the call removed one message.
- A spawn that names a function, such as
  `spawn_monitor(net_kernel, connect_node, [N])`, runs the function that the
  transform gives for the call. The child called the real
  `net_kernel:connect_node/1`, and the fun form called
  `eta_net:connect_node/1`. The module, the function and the argument list
  must be literal.
- A step no longer ends in a time-out after 5 ms when the process of the step
  has the status `suspended`. The VM suspends a process for a short time during
  some calls. The scheduler now waits until `step_timeout`.
  ([#41](https://github.com/jessestimpson/eta/issues/41))

### Known issues

- A run can crash the VM because of a defect of Erlang/OTP. The VM stops with
  `no next heap size found` and a size near 2^64, or with a segmentation fault
  or a bus error. The crash can occur when the scheduler of the VM switches a
  process out while `binary_to_term/1` decodes a map with more than 32 keys,
  and the process has the trace flag `running`. `eta_sched` sets this flag for
  each process that it schedules. A program without eta reproduces the crash on
  Erlang/OTP 28.3, 28.5.0.11 and 29.1.2, and on the branch `master` of
  2026-12-28. eta has no workaround. Run the seed again in a new VM. A process
  without the trace flag does not have this defect.
- Erlang/OTP 28 before 28.5.0.6 has a similar defect that does not need a trace
  flag ([GH-11404](https://github.com/erlang/otp/issues/11404)).

## 0.2.1 (2026-12-19)

### Enhancements

- `eta_beam` holds the rewrite of compiled modules: `instrument/1`,
  `transform/1` and `transform_path/1`. An Erlang project can call
  `eta_beam:instrument/1`. `Eta.Beam` is a wrapper of it.
- `eta_disk` tracks `prim_file:delete/1` and `prim_file:rename/2`.
- `eta_time:send_after/4` and `eta_time:start_timer/4` accept `{abs, true}`.
- `eta_rpc` runs `erlang:whereis/1`, `registered/0`, `register/2`,
  `unregister/1`, `node/0`, `nodes/0` and `persistent_term:get/1,2`, `put/2`,
  `erase/1` in the namespace of the node of the call.

### Bug fixes

- `eta_net:kill_node/2` erases the `persistent_term` keys of the node that it
  kills, and `eta_net:stop/0` erases the keys of every node. A node that
  booted again read the keys of its previous run.
- The timer faults `skew_ms` and `drop_p` no longer apply to the delivery of a
  delayed message. With `skew_ms`, a later message of a channel arrived
  before an earlier one. `eta_net` arms the delivery with the new function
  `eta_time:deliver_after/3`.

## 0.2.0 (2026-12-19)

### Enhancements

- Elixir support: `use Eta` and the `mix compile.eta` compiler.
- Preemption points. The attribute `-eta_preempt(...)` names the calls before
  which a process can yield. The run option `preempt` sets the probability of
  a yield, from 0.0 to 1.0. The default is 0.0, which keeps the behaviour of
  0.1. New functions: `eta_sched:preempt/0` and `eta_sched:preempted/1`. New
  `sched` counters: `preempt_points` and `preemptions`.
- The statistic `outside_calls` counts the steps in which a process makes a
  `gen_server` call to a live process that the scheduler does not own.
  `eta_run:audit/1` reports a run with a count above 0.
- The step limits are options of `eta_sched:new/1` and `eta_run:run/2`:
  `step_timeout` (default 1000 ms) and `max_step_events` (default 100000).
  Both accept `infinity`.
- `eta_explore` writes one run as an HTML page, with a column for each process
  and a row for each event. See `docs/08-inspecting-a-run.md`. The page uses
  the new run options `log => messages` and `log_view`, and the new optional
  callbacks `c:eta_harness:describe/1` and `c:eta_harness:describe_op/1`.
- Source locations. With `log => messages`, `eta_log` records the module and
  the line of each message, each `?ETA_LOG` call and each step. `?ETA_LOG`
  now calls `eta_log:log/2`.
- The module `eta` has functions for the Erlang shell that step through a
  replay and read the paused system, such as `eta:replay/3`, `eta:step/0` and
  `eta:state/1`. `eta:release/0` hands a paused system to the real scheduler.
  `eta_run:replay/3` has the new option `before_entry`.
- `eta_run:sweep/3` runs a list of seeds, stops at the first run that does not
  pass, and shrinks the trace of the violation.
- `eta_shrink:shrink/3` replaces an operation with a smaller one when the
  harness exports the new optional callback `shrink_op/1`.
- `Eta.Beam.instrument/1` rewrites dependency and stdlib modules in memory.
- `eta_disk`: a simulated disk that loses unsynced writes on `kill_node/2`.
- `eta_disk` policy `sync => barrier` models `F_BARRIERFSYNC` on macOS, and
  `eta_disk:flush/0` models `F_FULLFSYNC`. The default is `sync => durable`.
- `eta_disk` tracks `prim_file:write_file/2`.
- `eta_ns`: per-node registered names, named ETS tables and `persistent_term` keys.
- `eta_rpc`: `rpc` and `erpc` between simulated nodes.
- `eta_app`, `eta_file`, `eta_dets`: `application`, `file`, `filelib` and `dets`
  without VM service processes.
- `eta_ets`: stable iteration order for hash-based ETS tables.
- `eta_ets`: `ets:tab2file/2,3` and `ets:file2tab/1,2` without `disk_log`.
- `eta_file`: `filelib:ensure_path/1`, `filelib:safe_relative_path/2`,
  `file:del_dir_r/1` and `file:consult/1` without `file_server`.
- The statistic `pid_reuse` counts the processes whose pid compares below the
  pid of an earlier process.
- `eta_sched:yield/0` ends the step of the calling process and leaves the
  process runnable. A `gen_server` time-out of 0 yields.
- `eta_net` answers node identity and membership calls from its topology.
- `eta_net` simulates distributed spawns, `monitor_node/2,3` and
  `monitor_nodes/1,2` events.
- `eta_net` policy: busy-link fault (`busy_p`, `busy_ms`).
- `eta_net:register_name/3` accepts `{local, Name}` and `{Name, Node}`.
- `eta_net:with_node/2`.
- `eta_net` routes `send_request/2,4`, `wait_response`, `receive_response` and
  `check_response` of `gen_server` and `gen_statem`.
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
  step stays runnable. The new statistic `ran_on` counts these cases, and
  `eta_run:audit/1` reports them.
- A process that is suspended in a step time-out with an empty message queue
  stays runnable.
- `eta_transform` rewrites `filelib:file_size/1` and `filelib:last_modified/1`,
  which called `file_server_2`.
- `eta_transform` rewrites `dets:delete_object/2`, which raised `badarg`.
- `gen_server` runs the first `handle_continue/2` of a gated start. The
  scheduler ran the callback and handled some return values incorrectly.
- A step no longer ends while a process waits for an answer of the VM, as in
  `erlang:process_info/2` of another process.
- The scheduler settles a death that happens outside a step of the dead
  process, such as a linked exit or the target of `erlang:exit/2`. Two runs of
  one seed could have different schedules.
- `eta_sched:release/1` no longer fails when the `exit` trace event of a
  process arrives during the release.
- `eta_run:run/2` and `eta_run:replay/3` report `sched.cold_code`, which was
  always `[]`.
- A step no longer ends at an `out` trace event from the middle of the step,
  as in `gen_server:check_response/3`.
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
  of the caller. `eta_sched:is_alive/1` answers from the record of the
  scheduler.
- A delayed message to a process that has already exited arms no timer, and
  is not reported as a stray timer.
- `eta_net` accepts any term as a node name.
- `eta_net` no longer queries a suspended process during a send.
- A cast, send or `gen_fsm` event to an unregistered `{Name, Node}` is dropped.
- `rebar.config` has a `test` profile that defines `DST` and compiles
  `test/support`, which the two-phase commit example in the README needs.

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
