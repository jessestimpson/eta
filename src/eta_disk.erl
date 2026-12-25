-module(eta_disk).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
A simulated disk: unsynced writes that a crash loses, and file operations that
fail.

A real file keeps every byte that a process wrote, even when the process is
killed. A system that never calls `file:sync/1` therefore passes a simulation
that kills its processes. This module adds the faults that a machine crash and a
failing disk produce, and makes them a function of the seed.

`eta_transform` points these calls here: `file:open/2`, `write/2`, `pwrite/3`,
`truncate/1`, `sync/1`, `datasync/1` and `close/1`. `eta_file` calls this module
for `write_file/2,3`, `delete/1` and `rename/2`.

With no disk running, every function delegates to `file` or `prim_file`. A disk
runs only when a harness starts one, with `eta_disk:start/1` or the `disk`
option of `eta_run:run/2`.

## The model

Every operation is performed on the real file system at once, so every reader
sees the data that was written. The disk records which data is not yet durable:

- **File contents.** The contents of a file are durable as of the last
  successful `sync/1` or `datasync/1` on a handle of that file. The first change
  after a sync saves the durable contents.
- **Directory entries.** Creating, deleting and renaming a file are durable when
  a handle of the parent directory is synced. A handle of a directory is opened
  with the `directory` mode. A sync of a file does not make the directory entry
  of the file durable.

Only handles opened with the `raw` mode are tracked. A call with any other
handle delegates to `file`.

## A crash

`crash/1` applies a machine crash to the files of one node. A file belongs to
the node of the process that changed it. `eta_net:kill_node/2` calls `crash/1`
for the node that it kills, unless the policy sets `lose_on_kill` to `false`.

A crash does the following, in this order:

1. It closes the tracked handles of the node.
2. It keeps a prefix of the directory operations that are not durable, and
   undoes the rest in reverse order.
3. For each file with contents that are not durable, it decides what remains.
   If the file only grew, a prefix of the new bytes remains. Otherwise either
   the durable contents or the current contents remain.

The seed decides the length of each prefix. A third of the decisions keep
everything, a third keep nothing, and a third keep a part. A part of the new
bytes is a torn write.

## The `barrier` policy

The model above is the `durable` value of the `sync` key of the policy, and it
is the default. It is what `fsync(2)` promises on Linux.

On macOS, `file:sync/1` and `file:datasync/1` of Erlang/OTP 25 and later issue
`fcntl(F_BARRIERFSYNC)`. That call fixes the order of the writes. It does not
wait until the data is on permanent storage. Only `fcntl(F_FULLFSYNC)` does
that, and OTP has no function that issues it on macOS. A loss of power can
therefore lose data that a sync returned for.

With `sync => barrier` in the policy, the disk models that behaviour:

- **A sync of a file** records the contents of the file at the sync, in the
  order of the syncs of the node. The sync makes nothing durable. A sync that
  finds the contents that the previous sync of the file recorded records
  nothing.
- **`flush/0`** is `F_FULLFSYNC` for the node of the calling process. The
  contents that the syncs of that node recorded become durable.
- **A crash** keeps a prefix of the syncs of the node that are not flushed, in
  their order. The seed decides the length of the prefix, as it does for every
  other decision of a crash. Each file with contents that are not durable
  then has exactly the contents of its last kept sync. A file with no kept
  sync has its durable contents. No data that was written after the last kept
  sync of a file remains, and no write is torn.
- **A rename** of a file moves the recorded syncs of the file to the new name
  and drops the recorded syncs of a file that the rename replaces. **A delete**
  drops the recorded syncs of the file.

A sync of a directory is the same under both values of `sync`: it makes the
directory operations in the directory durable.

A system that acknowledges a write after `file:sync/1` loses acknowledged data
under this policy, unless the system or the harness calls `flush/0` before the
acknowledgement.

## Errors

With `error_p` above 0, a tracked `write/2`, `pwrite/3`, `sync/1`,
`datasync/1`, `write_file/2` or `rename/2` fails with that probability.

- A failed write stores a prefix of the data and returns `{error, enospc}`.
- A failed sync returns `{error, eio}`. The contents stay not durable. See also
  "The `drop` policy".
- A failed rename does nothing and returns `{error, eio}`.

## The `drop` policy

The `failed_sync` key of the policy states what happens to the data of a file
after a sync of the file fails. With `keep`, which is the default, the data
stays not durable, and the next successful sync makes it durable.

Some file systems do not behave in that way. On Linux, `fsync(2)` reports a
failed write of a page once and can mark the page as clean. The page stays in
memory, so a reader still sees the data. The next `fsync(2)` has nothing to
write for that page, and reports success. The data is lost when the machine
crashes.

With `failed_sync => drop`, the disk models that behaviour:

- **A failed sync of a file** drops the data that was not durable. Every reader
  still sees the data until a crash.
- **A later sync** makes the other contents of the file durable, and returns
  `ok`. The dropped data stays not durable.
- **A write over dropped bytes** makes those bytes ordinary data again. The next
  successful sync makes them durable. The same is true of data that is written
  to a new file.
- **A crash** loses the dropped data. A dropped byte has the value that it had on
  the disk, or 0 if the file did not hold that byte. Dropped data at the end of
  the file is removed from the file.

A system that is started again after a failed sync, on a machine that did not
crash, can therefore read data that no later sync makes durable. The system must
write the data again.

The policy acts on file contents. A failed sync of a directory leaves the
directory operations not durable, and the next sync of the directory makes them
durable.

## Limits

- A tracked sync does not sync the real file. The simulation decides what is
  durable.
- Creating, deleting and renaming a directory are durable at once.
- `position/2` and `read/2` are not redirected. They work on a tracked handle
  as they do on any handle.
- A file that two nodes change is rolled back by the crash of the node that
  changed it first after the last sync.
- Under the `barrier` policy, a sync of a directory is durable at once, and a
  crash loses every write that no sync recorded. A real drive can keep such a
  write.
- `crash/1` reads the `sync` key of the policy at the time of the crash. Set
  the key before the system writes, and do not change it during a run.
- `eta_transform` does not rewrite a call to `flush/0`. A system that issues
  `F_FULLFSYNC` through a NIF calls `flush/0` next to that call, or the harness
  calls it.
- Under the `drop` policy, data is dropped and written again by the byte. A real
  system does both by the page, so a real write can also store dropped data that
  is in the same page.
- A module that the transform did not rewrite uses real handles. A sync through
  such a handle makes nothing durable in the simulation. Recompile every module
  of the system after the transform changes.
- Elixir's `File` module calls `file` from inside the Elixir standard library,
  which the transform does not rewrite unless the module is instrumented.

*This documentation is LLM-generated. See the AI disclosure in `README.md`.*
""".
-endif.

%% Lifecycle and policy.
-export([
    start/0,
    start/1,
    stop/0,
    running/0,
    set_policy/1,
    policy/0,
    stats/0
]).

%% Faults a harness injects.
-export([crash/1, node_killed/1]).

%% `F_FULLFSYNC`, for the `barrier` policy. See `flush/0`.
-export([flush/0]).

%% What `eta_transform` points a module's `file` calls at.
-export([
    open/2,
    write/2,
    pwrite/3,
    truncate/1,
    sync/1,
    datasync/1,
    close/1
]).

%% What `eta_file` calls while a disk is running.
-export([write_file/2, delete/1, rename/2]).

-export_type([policy/0]).

-type policy() :: #{
    error_p => float(),
    lose_on_kill => boolean(),
    sync => durable | barrier,
    failed_sync => keep | drop
}.

-define(STATE, eta_disk_state).
%% `{Fd, Path, Node, file | dir}` for each tracked handle.
-define(OPEN, eta_disk_open).
%% `{Path, Node, DurableContents}` for each file whose contents are not durable.
-define(DIRTY, eta_disk_dirty).
%% `{Seq, Dir, Node, Op}` for each directory operation that is not durable.
-define(OPS, eta_disk_ops).
%% `{Seq, Node, Path, Contents}` for each sync of a file under the `barrier`
%% policy that is not flushed: the contents of the file at the sync.
-define(BARRIERS, eta_disk_barriers).
%% `{Path, Node, Ranges}` for each file with data that a failed sync dropped.
%% `Ranges` is a sorted list of `{From, To}`, without the byte at `To`.
-define(DROPPED, eta_disk_dropped).

-define(COUNTERS, [
    syncs,
    write_errors,
    sync_errors,
    rename_errors,
    crashes,
    files_kept,
    files_torn,
    files_lost,
    ops_undone,
    flushes,
    barriers_kept,
    barriers_undone,
    syncs_dropped,
    syncs_incomplete
]).

%% ---------------------------------------------------------------------------
%% Lifecycle
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc "Starts a disk with the default policy. See `start/1`.".
-endif.
-spec start() -> ok.
start() ->
    start(#{}).

-if(?DOCATTRS).
-doc """
Starts the disk.

Options:

- `seed` — seeds the fault decisions, so a run replays.
- `policy` — see `set_policy/1`.

One disk per VM, as with `eta_net`, so runs must be serial. Starting over a
running disk resets it.
""".
-endif.
-spec start(#{seed => integer(), policy => policy()}) -> ok.
start(Opts) ->
    stop(),
    ?STATE = ets:new(?STATE, [named_table, public, set]),
    ?OPEN = ets:new(?OPEN, [named_table, public, set]),
    ?DIRTY = ets:new(?DIRTY, [named_table, public, set]),
    ?OPS = ets:new(?OPS, [named_table, public, ordered_set]),
    ?BARRIERS = ets:new(?BARRIERS, [named_table, public, ordered_set]),
    ?DROPPED = ets:new(?DROPPED, [named_table, public, set]),
    Seed = maps:get(seed, Opts, 0),
    ets:insert(?STATE, [
        {rand, rand:seed_s(exsss, {Seed + 5, Seed + 17, Seed + 31})},
        {seq, 0},
        {policy, merge_policy(maps:get(policy, Opts, #{}))}
        | [{C, 0} || C <- ?COUNTERS]
    ]),
    ok.

-if(?DOCATTRS).
-doc """
Stops the disk. Safe to call when none is running.

The files stay as they are. Data that was not durable stays in the files.
""".
-endif.
-spec stop() -> ok.
stop() ->
    lists:foreach(
        fun(Tab) ->
            try
                ets:delete(Tab)
            catch
                error:badarg -> ok
            end
        end,
        [?STATE, ?OPEN, ?DIRTY, ?OPS, ?BARRIERS, ?DROPPED]
    ),
    ok.

-if(?DOCATTRS).
-doc "Whether a disk is running. When false, every function here delegates.".
-endif.
-spec running() -> boolean().
running() ->
    ets:whereis(?STATE) =/= undefined.

-if(?DOCATTRS).
-doc """
Sets the policy.

- `error_p` — the probability that a tracked write, sync or rename fails.
  Defaults to `0.0`.
- `lose_on_kill` — whether `eta_net:kill_node/2` applies `crash/1` to the node
  that it kills. Defaults to `true`.
- `sync` — what a sync of a tracked file does. With `durable`, the contents of
  the file are durable. With `barrier`, the sync records the contents, and the
  contents are durable after the next `flush/0` of the node. Defaults to
  `durable`. See "The `barrier` policy" in the module doc.
- `failed_sync` — what a failed sync of a tracked file does with the data that is
  not durable. With `keep`, the next successful sync makes the data durable. With
  `drop`, no later sync does. Defaults to `keep`. See "The `drop` policy" in the
  module doc.

A key that is absent is set to its default. An unknown key or an unknown value
of `sync` or `failed_sync` raises an error.
""".
-endif.
-spec set_policy(policy()) -> ok.
set_policy(Policy) ->
    ok = require_running(set_policy),
    true = ets:insert(?STATE, {policy, merge_policy(Policy)}),
    ok.

-if(?DOCATTRS).
-doc "The policy in force.".
-endif.
-spec policy() -> policy().
policy() ->
    ets:lookup_element(?STATE, policy, 2).

merge_policy(Policy) ->
    case maps:keys(Policy) -- [error_p, lose_on_kill, sync, failed_sync] of
        [] -> ok;
        Unknown -> error({eta_disk, {unknown_policy_keys, Unknown}})
    end,
    Defaults = #{error_p => 0.0, lose_on_kill => true, sync => durable, failed_sync => keep},
    Merged = #{sync := Sync, failed_sync := FailedSync} = maps:merge(Defaults, Policy),
    _ =
        lists:member(Sync, [durable, barrier]) orelse
            error({eta_disk, {unknown_sync_policy, Sync}}),
    _ =
        lists:member(FailedSync, [keep, drop]) orelse
            error({eta_disk, {unknown_failed_sync_policy, FailedSync}}),
    Merged.

-if(?DOCATTRS).
-doc """
What the disk did.

- `syncs` — successful syncs of a tracked handle.
- `write_errors`, `sync_errors`, `rename_errors` — injected errors.
- `crashes` — calls to `crash/1`.
- `files_kept`, `files_torn`, `files_lost` — for each file with contents that
  were not durable at a crash: whether all, a part, or none of the new contents
  remained.
- `ops_undone` — directory operations that a crash undid.
- `flushes` — calls to `flush/0` while a disk was running.
- `barriers_kept`, `barriers_undone` — under the `barrier` policy, the syncs
  that were not flushed at a crash: the syncs that the crash kept, and the syncs
  that the crash undid. Under that policy, `files_kept` counts the files that a
  crash left unchanged, `files_lost` counts the files that a crash changed, and
  `files_torn` stays 0.
- `syncs_dropped` — under the `drop` policy, failed syncs that dropped data.
- `syncs_incomplete` — successful syncs of a file with dropped data that was not
  written again. Such a sync returned `ok` and did not make every byte that a
  reader sees durable.

A run whose `crashes` is above 0 and whose `files_torn`, `files_lost` and
`ops_undone` are all 0 lost nothing: every crash found only durable data.
""".
-endif.
-spec stats() -> #{atom() => non_neg_integer()}.
stats() ->
    ok = require_running(stats),
    maps:from_list([{C, ets:lookup_element(?STATE, C, 2)} || C <- ?COUNTERS]).

require_running(What) ->
    case running() of
        true -> ok;
        false -> error({eta_disk, {not_running, What}})
    end.

%% ---------------------------------------------------------------------------
%% Crash
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Applies a machine crash to the files of `Node`. See "A crash" in the module doc.

Call this after the processes of the node are dead. A process that is still
running keeps its handles and may write again.
""".
-endif.
-spec crash(term()) -> ok.
crash(Node) ->
    ok = require_running(crash),
    bump(crashes),
    lists:foreach(
        fun([Fd]) ->
            %% The owner of the handle is dead. The close may be refused for
            %% that reason. The VM closes the file when it collects the handle.
            _ =
                try
                    file:close(Fd)
                catch
                    _:_ -> ok
                end,
            true = ets:delete(?OPEN, Fd)
        end,
        lists:sort(ets:match(?OPEN, {'$1', '_', Node, '_'}))
    ),
    Ops = lists:sort(ets:match_object(?OPS, {'_', '_', Node, '_'})),
    {_Kept, Undone} = lists:split(cut(length(Ops)), Ops),
    lists:foreach(
        fun({_Seq, _Dir, _Node, Op}) ->
            bump(ops_undone),
            undo(Op)
        end,
        lists:reverse(Undone)
    ),
    lists:foreach(fun(Op) -> true = ets:delete_object(?OPS, Op) end, Ops),
    Barriers = lists:sort(ets:match_object(?BARRIERS, {'_', Node, '_', '_'})),
    lists:foreach(fun(B) -> true = ets:delete_object(?BARRIERS, B) end, Barriers),
    Dirty = lists:sort(ets:match_object(?DIRTY, {'_', Node, '_'})),
    case maps:get(sync, policy()) of
        durable -> lists:foreach(fun roll_back/1, Dirty);
        barrier -> undo_barriers(Barriers, Dirty)
    end,
    true = ets:match_delete(?DROPPED, {'_', Node, '_'}),
    ok.

%% A crash under the `barrier` policy. The seed keeps a prefix of the syncs of
%% the node that are not flushed. Each file goes to the contents of its last
%% kept sync, or to its durable contents. The directory operations are already
%% undone, and `undo/1` moved the syncs of a file with the file.
undo_barriers(Barriers, Dirty) ->
    {Kept, Undone} = lists:split(cut(length(Barriers)), Barriers),
    lists:foreach(fun(_) -> bump(barriers_kept) end, Kept),
    lists:foreach(fun(_) -> bump(barriers_undone) end, Undone),
    %% A later sync of a path replaces an earlier one in the map.
    Last = maps:from_list([{Path, Contents} || {_Seq, _Node, Path, Contents} <- Kept]),
    lists:foreach(
        fun(Row = {Path, _Node, Durable}) ->
            true = ets:delete_object(?DIRTY, Row),
            Target = maps:get(Path, Last, Durable),
            case prim_file:read_file(Path) of
                {ok, Target} ->
                    bump(files_kept);
                {ok, _Other} ->
                    bump(files_lost),
                    ok = prim_file:write_file(Path, Target);
                {error, _} ->
                    %% The file is gone. A deleted file has no contents to decide.
                    ok
            end
        end,
        Dirty
    ).

-if(?DOCATTRS).
-doc false.
-endif.
%% What `eta_net:kill_node/2` calls. A no-op with no disk, or with a policy
%% that keeps the files of a killed node.
-spec node_killed(term()) -> ok.
node_killed(Node) ->
    case running() andalso maps:get(lose_on_kill, policy()) of
        true -> crash(Node);
        false -> ok
    end.

undo({create, Path}) ->
    _ = prim_file:delete(Path),
    true = ets:delete(?DIRTY, Path),
    true = ets:delete(?DROPPED, Path),
    true = ets:match_delete(?BARRIERS, {'_', '_', Path, '_'}),
    ok;
undo({delete, Path, Contents}) ->
    _ = prim_file:write_file(Path, Contents),
    ok;
undo({rename, From, To, Overwritten}) ->
    _ = prim_file:rename(To, From),
    ok = move_dirty(To, From),
    ok = move_dropped(To, From),
    ok = move_barriers(To, From),
    case Overwritten of
        none -> ok;
        {contents, Contents} -> _ = prim_file:write_file(To, Contents)
    end,
    ok.

%% Decides what remains of a file whose contents are not durable.
roll_back(Row = {Path, _Node, Durable}) ->
    true = ets:delete_object(?DIRTY, Row),
    Size = byte_size(Durable),
    case writable(Path, Durable) of
        {ok, Durable} ->
            %% Nothing changed since the last sync. No decision is made, so no
            %% number is drawn. Dropped data is lost.
            case ets:member(?DROPPED, Path) of
                true ->
                    bump(files_lost),
                    ok = prim_file:write_file(Path, Durable);
                false ->
                    ok
            end;
        {ok, Contents = <<Durable:Size/binary, New/binary>>} ->
            case cut(byte_size(New)) of
                Keep when Keep =:= byte_size(New) ->
                    bump(files_kept),
                    ok = remove_dropped(Path, Contents);
                0 ->
                    bump(files_lost),
                    ok = prim_file:write_file(Path, Durable);
                Keep ->
                    bump(files_torn),
                    ok = prim_file:write_file(Path, [Durable, binary:part(New, 0, Keep)])
            end;
        {ok, Overwritten} ->
            case draw() < 0.5 of
                true ->
                    bump(files_kept),
                    ok = remove_dropped(Path, Overwritten);
                false ->
                    bump(files_lost),
                    ok = prim_file:write_file(Path, Durable)
            end;
        {error, _} ->
            %% The file is gone. A deleted file has no contents to decide.
            ok
    end.

%% A crash keeps the contents of a file that are not durable. The file then has
%% `Contents', which do not include the dropped data.
remove_dropped(Path, Contents) ->
    case ets:member(?DROPPED, Path) of
        true -> prim_file:write_file(Path, Contents);
        false -> ok
    end.

%% How many of `N' items remain after a crash. A third of the answers are all
%% of them, a third are none, and a third are uniform over 0..N. Nothing is
%% drawn when there is nothing to decide.
cut(0) ->
    0;
cut(N) ->
    case draw() of
        P when P < 1 / 3 -> N;
        P when P < 2 / 3 -> 0;
        P -> min(N, trunc((P - 2 / 3) * 3 * (N + 1)))
    end.

%% ---------------------------------------------------------------------------
%% Handles
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
`file:open/2`. A handle opened with the `raw` mode while a disk is running is
tracked. Every other open delegates.
""".
-endif.
-spec open(file:name_all(), [term()]) -> {ok, file:io_device()} | {error, term()}.
open(File, Modes) ->
    case running() andalso is_list(Modes) andalso lists:member(raw, Modes) of
        true -> open_tracked(File, Modes);
        false -> file:open(File, Modes)
    end.

open_tracked(File, Modes) ->
    Path = path(File),
    Node = here(),
    Kind =
        case lists:member(directory, Modes) of
            true -> dir;
            false -> file
        end,
    Existed = exists(Path),
    %% `write' alone empties an existing file as it opens it. The durable
    %% contents are saved before that happens.
    Empties =
        lists:member(write, Modes) andalso
            not lists:member(read, Modes) andalso
            not lists:member(append, Modes),
    _ = Kind =:= file andalso Existed andalso Empties andalso dirty(Path, Node),
    case file:open(File, Modes) of
        {ok, Fd} ->
            _ = Kind =:= file andalso not Existed andalso add_op(Path, Node, {create, Path}),
            _ = Empties andalso ets:delete(?DROPPED, Path),
            true = ets:insert(?OPEN, {Fd, Path, Node, Kind}),
            {ok, Fd};
        Error ->
            Error
    end.

-if(?DOCATTRS).
-doc "`file:write/2`. A write to a tracked handle is not durable until a sync.".
-endif.
-spec write(file:io_device(), iodata()) -> ok | {error, term()}.
write(Fd, Data) ->
    case tracked(Fd) of
        {Path, Node, file} ->
            ok = dirty(Path, Node),
            case fault(write_errors) of
                true ->
                    _ = write_again(Path, Fd, strict_prefix(Data)),
                    {error, enospc};
                false ->
                    write_again(Path, Fd, Data)
            end;
        _ ->
            file:write(Fd, Data)
    end.

-if(?DOCATTRS).
-doc "`file:pwrite/3`. As `write/2`.".
-endif.
-spec pwrite(file:io_device(), term(), iodata()) -> ok | {error, term()}.
pwrite(Fd, Location, Data) ->
    case tracked(Fd) of
        {Path, Node, file} ->
            ok = dirty(Path, Node),
            case fault(write_errors) of
                true ->
                    _ = pwrite_again(Path, Fd, Location, strict_prefix(Data)),
                    {error, enospc};
                false ->
                    pwrite_again(Path, Fd, Location, Data)
            end;
        _ ->
            file:pwrite(Fd, Location, Data)
    end.

%% Writes, and records that the bytes of the write are no longer dropped. The
%% position after the write is the end of the bytes, also for a handle that
%% appends.
write_again(Path, Fd, Data) ->
    Result = file:write(Fd, Data),
    case ets:member(?DROPPED, Path) andalso Result =:= ok of
        true ->
            {ok, To} = file:position(Fd, cur),
            ok = written(Path, To - iolist_size(Data), To);
        false ->
            ok
    end,
    Result.

%% A handle with the `raw' mode accepts only an integer as the location.
pwrite_again(Path, Fd, Location, Data) ->
    Result = file:pwrite(Fd, Location, Data),
    case ets:member(?DROPPED, Path) andalso Result =:= ok of
        true -> ok = written(Path, Location, Location + iolist_size(Data));
        false -> ok
    end,
    Result.

-if(?DOCATTRS).
-doc "`file:truncate/1`. The cut is not durable until a sync.".
-endif.
-spec truncate(file:io_device()) -> ok | {error, term()}.
truncate(Fd) ->
    case tracked(Fd) of
        {Path, Node, file} ->
            ok = dirty(Path, Node),
            Result = file:truncate(Fd),
            ok = shortened(Path),
            Result;
        _ ->
            file:truncate(Fd)
    end.

-if(?DOCATTRS).
-doc """
`file:sync/1`. A sync of a tracked file makes the contents of the file durable.
A sync of a tracked directory makes the directory operations in it durable. The
real file is not synced.

Under the `barrier` policy, a sync of a tracked file records the contents of the
file and makes nothing durable. See "The `barrier` policy" in the module doc.

Under the `drop` policy, a sync does not make data durable that an earlier failed
sync dropped. See "The `drop` policy" in the module doc.
""".
-endif.
-spec sync(file:io_device()) -> ok | {error, term()}.
sync(Fd) ->
    sync(Fd, fun file:sync/1).

-if(?DOCATTRS).
-doc "`file:datasync/1`. As `sync/1`.".
-endif.
-spec datasync(file:io_device()) -> ok | {error, term()}.
datasync(Fd) ->
    sync(Fd, fun file:datasync/1).

sync(Fd, Real) ->
    case tracked(Fd) of
        untracked ->
            Real(Fd);
        {Path, Node, Kind} ->
            case fault(sync_errors) of
                true ->
                    _ = Kind =:= file andalso drop(Path),
                    {error, eio};
                false ->
                    bump(syncs),
                    _ = ets:member(?DROPPED, Path) andalso bump(syncs_incomplete),
                    case {Kind, maps:get(sync, policy())} of
                        {file, durable} ->
                            ok = durable_now(Path),
                            true = ets:match_delete(?BARRIERS, {'_', '_', Path, '_'});
                        {file, barrier} ->
                            ok = barrier(Path, Node);
                        {dir, _} ->
                            true = ets:match_delete(?OPS, {'_', Path, '_', '_'})
                    end,
                    ok
            end
    end.

%% A successful sync under the `durable` policy. A file with dropped data stays
%% in the table of files that are not durable.
durable_now(Path) ->
    case ets:member(?DROPPED, Path) of
        false ->
            true = ets:delete(?DIRTY, Path);
        true ->
            [{_Path, _Node, Durable}] = ets:lookup(?DIRTY, Path),
            {ok, Contents} = writable(Path, Durable),
            true = ets:update_element(?DIRTY, Path, {3, Contents})
    end,
    ok.

%% A sync of a file under the `barrier` policy. The sync records the contents
%% of the file, unless the sync orders nothing new: the file has its durable
%% contents and no recorded sync, or the file has the contents of its last
%% recorded sync.
barrier(Path, Node) ->
    case ets:lookup(?DIRTY, Path) of
        [] ->
            ok;
        [{_Path, _Node, Durable}] ->
            Recorded = synced(Path, Durable),
            {ok, Contents} = writable(Path, Recorded),
            case Contents of
                Recorded ->
                    ok;
                _ ->
                    Seq = ets:update_counter(?STATE, seq, 1),
                    true = ets:insert(?BARRIERS, {Seq, Node, Path, Contents}),
                    ok
            end
    end.

%% The contents of a file as of its last successful sync.
synced(Path, Durable) ->
    case lists:sort(ets:match_object(?BARRIERS, {'_', '_', Path, '_'})) of
        [] -> Durable;
        Barriers -> element(4, lists:last(Barriers))
    end.

-if(?DOCATTRS).
-doc """
`fcntl(F_FULLFSYNC)` for the node of the calling process, under the `barrier`
policy: the contents that the syncs of the node recorded become durable.

- A file that changed after its last sync is durable as of that sync. The
  later change is not durable.
- Under the `durable` policy every sync is durable already. The function counts
  the call in `flushes` and changes nothing.
- With no disk running, the function does nothing and returns `ok`. A system can
  therefore call it in every build.

See "The `barrier` policy" in the module doc.
""".
-endif.
-spec flush() -> ok.
flush() ->
    case running() of
        false ->
            ok;
        true ->
            bump(flushes),
            Barriers = lists:sort(ets:match_object(?BARRIERS, {'_', here(), '_', '_'})),
            lists:foreach(fun(B) -> true = ets:delete_object(?BARRIERS, B) end, Barriers),
            Last = maps:from_list([{Path, Contents} || {_Seq, _Node, Path, Contents} <- Barriers]),
            maps:foreach(fun flushed/2, Last)
    end.

%% `Contents` of `Path` are durable now. The file stays in the table of files
%% that are not durable if it has changed since the sync.
flushed(Path, Contents) ->
    case prim_file:read_file(Path) of
        {ok, Contents} ->
            true = ets:delete(?DIRTY, Path),
            true = ets:delete(?DROPPED, Path);
        _ ->
            _ = ets:update_element(?DIRTY, Path, {3, Contents}),
            true
    end.

-if(?DOCATTRS).
-doc "`file:close/1`. A close does not make anything durable.".
-endif.
-spec close(file:io_device()) -> ok | {error, term()}.
close(Fd) ->
    _ = running() andalso ets:delete(?OPEN, Fd),
    file:close(Fd).

tracked(Fd) ->
    case running() andalso ets:lookup(?OPEN, Fd) of
        [{_Fd, Path, Node, Kind}] -> {Path, Node, Kind};
        _ -> untracked
    end.

%% ---------------------------------------------------------------------------
%% Whole files. `eta_file` calls these while a disk is running.
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc false.
-endif.
-spec write_file(file:name_all(), iodata()) -> ok | {error, term()}.
write_file(Name, Bytes) ->
    Path = path(Name),
    Node = here(),
    Existed = exists(Path),
    ok = dirty(Path, Node),
    Result =
        case fault(write_errors) of
            true ->
                _ = prim_file:write_file(Name, strict_prefix(Bytes)),
                {error, enospc};
            false ->
                prim_file:write_file(Name, Bytes)
        end,
    true = ets:delete(?DROPPED, Path),
    _ = not Existed andalso exists(Path) andalso add_op(Path, Node, {create, Path}),
    Result.

-if(?DOCATTRS).
-doc false.
-endif.
-spec delete(file:name_all()) -> ok | {error, term()}.
delete(Name) ->
    Path = path(Name),
    Durable = durable(Path),
    case prim_file:delete(Name) of
        ok ->
            true = ets:delete(?DIRTY, Path),
            true = ets:delete(?DROPPED, Path),
            true = ets:match_delete(?BARRIERS, {'_', '_', Path, '_'}),
            _ = is_binary(Durable) andalso add_op(Path, here(), {delete, Path, Durable}),
            ok;
        Error ->
            Error
    end.

-if(?DOCATTRS).
-doc false.
-endif.
-spec rename(file:name_all(), file:name_all()) -> ok | {error, term()}.
rename(From0, To0) ->
    From = path(From0),
    To = path(To0),
    case is_regular(From) of
        false ->
            %% A directory. See "Limits" in the module doc.
            prim_file:rename(From0, To0);
        true ->
            case fault(rename_errors) of
                true ->
                    {error, eio};
                false ->
                    Overwritten =
                        case durable(To) of
                            none -> none;
                            Contents -> {contents, Contents}
                        end,
                    case prim_file:rename(From0, To0) of
                        ok ->
                            true = ets:delete(?DIRTY, To),
                            true = ets:delete(?DROPPED, To),
                            true = ets:match_delete(?BARRIERS, {'_', '_', To, '_'}),
                            ok = move_dirty(From, To),
                            ok = move_dropped(From, To),
                            ok = move_barriers(From, To),
                            ok = move_open(From, To),
                            add_op(To, here(), {rename, From, To, Overwritten}),
                            ok;
                        Error ->
                            Error
                    end
            end
    end.

%% ---------------------------------------------------------------------------
%% Internals
%% ---------------------------------------------------------------------------

%% Saves the durable contents of a file before its first change since the
%% last sync. A file that does not exist has the durable contents `<<>>`: if
%% a crash keeps the creation of the file and loses the contents, the file is
%% empty.
dirty(Path, Node) ->
    case ets:member(?DIRTY, Path) of
        true ->
            ok;
        false ->
            Contents =
                case prim_file:read_file(Path) of
                    {ok, Bin} -> Bin;
                    {error, _} -> <<>>
                end,
            true = ets:insert(?DIRTY, {Path, Node, Contents}),
            ok
    end.

%% The durable contents of a file, or `none' if the file does not exist.
durable(Path) ->
    case ets:lookup(?DIRTY, Path) of
        [{_Path, _Node, Contents}] ->
            Contents;
        [] ->
            case is_regular(Path) andalso prim_file:read_file(Path) of
                {ok, Bin} -> Bin;
                _ -> none
            end
    end.

move_dirty(From, To) ->
    case ets:take(?DIRTY, From) of
        [{_From, Node, Contents}] -> true = ets:insert(?DIRTY, {To, Node, Contents});
        [] -> true
    end,
    ok.

move_dropped(From, To) ->
    case ets:take(?DROPPED, From) of
        [{_From, Node, Ranges}] -> true = ets:insert(?DROPPED, {To, Node, Ranges});
        [] -> true
    end,
    ok.

%% ---------------------------------------------------------------------------
%% Dropped data. See "The `drop` policy" in the module doc.
%% ---------------------------------------------------------------------------

%% A sync of a file failed. Under the `drop` policy, every byte that differs
%% from the contents as of the last successful sync is dropped. That includes
%% the bytes that an earlier failed sync dropped.
drop(Path) ->
    case {maps:get(failed_sync, policy()), ets:lookup(?DIRTY, Path)} of
        {drop, [{_Path, Node, Durable}]} ->
            {ok, Contents} = prim_file:read_file(Path),
            case changed(synced(Path, Durable), Contents) of
                [] ->
                    ok;
                Ranges ->
                    bump(syncs_dropped),
                    true = ets:insert(?DROPPED, {Path, Node, Ranges}),
                    ok
            end;
        _ ->
            ok
    end.

%% The range of `Contents' that holds every byte that differs from `Synced'.
%% The range can hold bytes that are equal in both. Such a byte has the same
%% value whether it is dropped or not.
changed(Synced, Contents) ->
    From = binary:longest_common_prefix([Synced, Contents]),
    To =
        case byte_size(Synced) =:= byte_size(Contents) of
            true -> byte_size(Contents) - binary:longest_common_suffix([Synced, Contents]);
            false -> byte_size(Contents)
        end,
    [{From, To} || From < To].

%% The bytes from `From' to `To' were written, so they are not dropped.
written(Path, From, To) ->
    [{_Path, _Node, Ranges}] = ets:lookup(?DROPPED, Path),
    Left = lists:append([
        [{A, B} || {A, B} <- [{F, min(T, From)}, {max(F, To), T}], A < B]
     || {F, T} <- Ranges
    ]),
    keep_dropped(Path, Left).

%% The file was cut. A dropped byte after its end no longer exists.
shortened(Path) ->
    case ets:lookup(?DROPPED, Path) of
        [] ->
            ok;
        [{_Path, _Node, Ranges}] ->
            Size = size_of(Path),
            keep_dropped(Path, [{F, min(T, Size)} || {F, T} <- Ranges, F < Size])
    end.

keep_dropped(Path, []) ->
    true = ets:delete(?DROPPED, Path),
    ok;
keep_dropped(Path, Ranges) ->
    true = ets:update_element(?DROPPED, Path, {3, Ranges}),
    ok.

%% The contents of a file that a sync can make durable: the contents that a
%% reader sees, without the dropped data. A dropped byte has the value that it
%% has in `Synced', or 0 after the end of `Synced'. Dropped data at the end of
%% the file, after the end of `Synced', is absent.
writable(Path, Synced) ->
    case {prim_file:read_file(Path), ets:lookup(?DROPPED, Path)} of
        {{ok, Contents}, [{_Path, _Node, Ranges}]} ->
            {ok, without_dropped(Contents, Ranges, Synced)};
        {Read, _} ->
            Read
    end.

without_dropped(Contents0, Ranges, Synced) ->
    {From, To} = lists:last(Ranges),
    Size = byte_size(Contents0),
    Contents =
        case To =:= Size of
            true -> binary:part(Contents0, 0, max(From, min(Size, byte_size(Synced))));
            false -> Contents0
        end,
    lists:foldl(
        fun({F, T0}, Acc) ->
            T = min(T0, byte_size(Acc)),
            case F < T of
                true ->
                    <<Before:F/binary, _:(T - F)/binary, After/binary>> = Acc,
                    <<Before/binary, (old_bytes(Synced, F, T))/binary, After/binary>>;
                false ->
                    Acc
            end
        end,
        Contents,
        Ranges
    ).

%% The bytes from `F' to `T' of `Synced', with 0 after its end.
old_bytes(Synced, F, T) ->
    Size = byte_size(Synced),
    Old =
        case F < Size of
            true -> binary:part(Synced, F, min(T, Size) - F);
            false -> <<>>
        end,
    Zeros = T - F - byte_size(Old),
    <<Old/binary, 0:Zeros/unit:8>>.

size_of(Path) ->
    {ok, Info} = prim_file:read_file_info(Path),
    element(2, Info).

%% The recorded syncs of a file follow the file through a rename. Each keeps
%% its place in the order of the syncs.
move_barriers(From, To) ->
    lists:foreach(
        fun({Seq, Node, _From, Contents}) ->
            true = ets:insert(?BARRIERS, {Seq, Node, To, Contents})
        end,
        ets:match_object(?BARRIERS, {'_', '_', From, '_'})
    ),
    ok.

%% An open handle follows its file through a rename.
move_open(From, To) ->
    lists:foreach(
        fun({Fd, _Path, Node, Kind}) -> true = ets:insert(?OPEN, {Fd, To, Node, Kind}) end,
        ets:match_object(?OPEN, {'_', From, '_', '_'})
    ),
    ok.

add_op(Path, Node, Op) ->
    Seq = ets:update_counter(?STATE, seq, 1),
    true = ets:insert(?OPS, {Seq, filename:dirname(Path), Node, Op}),
    ok.

%% The key of a file: its absolute name, as a binary. `filename:absname/1`
%% asks `file_server' for the working directory, so the working directory is
%% read with `prim_file'.
path(Name) ->
    {ok, Cwd} = prim_file:get_cwd(),
    unicode:characters_to_binary(filename:absname(filename:flatten(Name), Cwd)).

exists(Path) ->
    case prim_file:read_file_info(Path) of
        {ok, _} -> true;
        {error, _} -> false
    end.

is_regular(Path) ->
    eta_file:is_regular(Path).

%% The node whose files the calling process changes.
here() ->
    case eta_net:running() of
        true -> eta_net:node();
        false -> erlang:node()
    end.

%% Whether this operation fails. The generator advances only when the policy
%% could make the operation fail.
fault(Counter) ->
    case maps:get(error_p, policy()) of
        P when P > 0.0 ->
            case draw() < P of
                true ->
                    bump(Counter),
                    true;
                false ->
                    false
            end;
        _ ->
            false
    end.

%% A prefix of the data that is shorter than the data.
strict_prefix(Data) ->
    Bin = iolist_to_binary(Data),
    binary:part(Bin, 0, trunc(draw() * byte_size(Bin))).

%% Read-modify-write on the generator. This is safe because one process runs
%% at a time under `eta_sched'.
draw() ->
    {P, Next} = rand:uniform_s(ets:lookup_element(?STATE, rand, 2)),
    true = ets:insert(?STATE, {rand, Next}),
    P.

bump(Counter) ->
    _ = ets:update_counter(?STATE, Counter, 1),
    ok.
