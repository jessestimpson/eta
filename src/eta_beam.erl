-module(eta_beam).

-define(DOCATTRS, ?OTP_RELEASE >= 27).

-if(?DOCATTRS).
-moduledoc """
Applies `eta_transform` to compiled modules: one beam file at a time, or a
loaded module in memory.

An Erlang module that the project compiles gets the transform from the
compiler, through `eta.hrl`. This module is for the code that does not:

- **A dependency, or a module of OTP.** A system also runs on code that its
  build does not compile with the transform: the modules of a dependency, and
  `supervisor`, `pg` and other modules of OTP. That code spawns and waits where
  the transform of the modules of the project has no effect. The scheduler
  adopts a process that is spawned there but never releases it, because the
  process has no message traffic that makes it runnable. `instrument/1` applies
  the transform to those modules in memory.
- **An Elixir module.** Elixir has no `parse_transform` hook of its own, and the
  hook that it inherits from the Erlang compiler is deprecated. The transform
  therefore runs after compilation. `transform/1` and `transform_path/1` rewrite
  the beam files that the Elixir compiler wrote. `mix compile.eta` calls them
  through `Eta.Beam`, which is a wrapper of this module.

## Steps

Both paths do the same three things:

1. They read the Erlang abstract format from the `debug_info` chunk of the
   beam. They use the stable protocol that Dialyzer uses. The result has the
   same form as the input that `eta_transform:parse_transform/2` receives from
   `erlc`.
2. They run the transform on the abstract format, without changes to the
   transform.
3. They compile the rewritten forms. `transform/1` writes the beam to its
   original path. `instrument/1` loads the beam with `code:load_binary/3`, and
   changes no file.

The abstract format of an Elixir module is produced after macro expansion. The
transform therefore covers the code that `use GenServer` injects.

## Opt-in and stamp

`transform/1` rewrites a beam only when the module opted in with the persisted
attribute `eta` set to `true`, which `use Eta` sets. `instrument/1` needs no
opt-in: the caller names the modules.

Each rewrite stamps its output with `-eta_transformed(true)`. A stamped beam,
and a loaded module with the stamp, is skipped. The passes that wrap callbacks
are not idempotent, so the stamp makes a second transform of the same code
impossible. When the build compiles a module again, the new beam has no stamp,
and `transform/1` rewrites it again.

A module that `erlc` compiled with the transform, through `eta.hrl`, has no
stamp. Do not name such a module in a call to `instrument/1`.

## Limitations

- The rewritten beam is compiled from forms, so the chunks that are specific to
  Elixir (`Docs`, `ExCk`) are dropped.
- A beam that was compiled without `debug_info` cannot be rewritten. The result
  names the reason, so that code on the real clock does not enter a simulation
  unreported.
- `instrument/1` changes the code of the running VM. Call it once, before the
  first run. The rewritten calls delegate to the original functions outside a
  run, so the rest of the VM, which shares the modules, is not affected.

*This documentation is LLM-generated. See the AI disclosure in `README.md`.*
""".
-endif.

-export([transform_path/1, transform/1, instrument/1]).

-export_type([outcome/0, instrumented/0]).

-define(MARKER, eta).
-define(STAMP, eta_transformed).

-type outcome() :: transformed | not_opted_in | already_transformed | {error, term()}.
%% What `transform/1` did to one beam.

-type instrumented() :: instrumented | already_transformed | {error, term()}.
%% What `instrument/1` did to one module.

%% ---------------------------------------------------------------------------
%% Beam files
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Transforms every `.beam` file in `Dir` that opted in.

Returns one `{Path, Outcome}` tuple per beam file. The order of the list is not
specified. See `transform/1` for the outcomes.
""".
-endif.
-spec transform_path(file:name_all()) -> [{file:filename(), outcome()}].
transform_path(Dir) ->
    Pattern = filename:join(to_list(Dir), "*.beam"),
    [{Path, transform(Path)} || Path <- filelib:wildcard(Pattern)].

-if(?DOCATTRS).
-doc """
Transforms one beam file in place, if the module opted in and the beam is not
stamped.

| Outcome | Meaning |
|---|---|
| `transformed` | The beam was rewritten on disk. If the module was loaded, the new code was loaded too. |
| `not_opted_in` | The module has no `eta` attribute with the value `true`. |
| `already_transformed` | The beam has the stamp. |
| `{error, Reason}` | The beam could not be read, has no debug information, or could not be transformed or compiled. |
""".
-endif.
-spec transform(file:name_all()) -> outcome().
transform(Path) ->
    File = to_list(Path),
    case attributes(File) of
        {ok, Attrs} ->
            case status(Attrs) of
                opted_in -> rewrite_file(File);
                Other -> Other
            end;
        {error, _} = Error ->
            Error
    end.

rewrite_file(File) ->
    case rewrite(File) of
        {ok, Mod, Bin} ->
            ok = file:write_file(File, Bin),
            ok = reload(Mod, File, Bin),
            transformed;
        {error, _} = Error ->
            Error
    end.

%% The stamp is checked before the marker. A transformed beam still has the
%% marker, and the stamp is what says that the work is done.
status(Attrs) ->
    case {lists:keymember(?STAMP, 1, Attrs), proplists:get_value(?MARKER, Attrs)} of
        {true, _} -> already_transformed;
        %% The chunk holds every attribute value as a list.
        {false, [true]} -> opted_in;
        {false, _} -> not_opted_in
    end.

%% The Elixir compiler loads many modules into its own VM as it compiles, and
%% `mix test` runs in that VM. A beam that is rewritten only on disk can
%% therefore be shadowed by its untransformed code for the whole run. Nothing
%% of the application is running at compile time, so the purge is safe.
reload(Mod, File, Bin) ->
    case erlang:module_loaded(Mod) of
        true ->
            _ = code:purge(Mod),
            {module, Mod} = code:load_binary(Mod, File, Bin),
            ok;
        false ->
            ok
    end.

%% ---------------------------------------------------------------------------
%% Loaded modules
%% ---------------------------------------------------------------------------

-if(?DOCATTRS).
-doc """
Rewrites modules that the project does not own, in memory, for this VM only.

For each module, `instrument/1` does the following:

1. It reads the code of the module from the code path.
2. It transforms the code.
3. It loads the result with `code:load_binary/3`.

No file on disk changes, so the source and the compiled beams of a dependency
stay as they were.

Call `instrument/1` once, before the first run. It returns one
`{Module, Outcome}` tuple per module, in the order of `Modules`. The outcome is
`instrumented`, `already_transformed`, or `{error, Reason}`.

```erlang
[{supervisor, instrumented}, {gen_batch_server, instrumented}] =
    eta_beam:instrument([supervisor, gen_batch_server]).
```

Name every module of a dependency that the system runs on, not only the
modules that start processes. A module that reads the clock, such as the module
of a failure detector that timestamps heartbeats, reads the real clock until it
is rewritten, and a seed then does not reproduce a run.
`application:get_key(App, modules)` lists the modules of a loaded application.
""".
-endif.
-spec instrument([module()]) -> [{module(), instrumented()}].
instrument(Modules) when is_list(Modules) ->
    Results = [{Mod, instrument_one(Mod)} || Mod <- Modules],
    ok = eta_sched:instrumented([Mod || {Mod, instrumented} <- Results]),
    Results.

instrument_one(Mod) ->
    case loaded_stamped(Mod) of
        true ->
            already_transformed;
        false ->
            case code:get_object_code(Mod) of
                {Mod, Bin, File} -> instrument_code(Mod, Bin, File);
                error -> {error, {no_object_code, Mod}}
            end
    end.

instrument_code(Mod, Bin, File) ->
    case attributes(Bin) of
        {ok, Attrs} ->
            case lists:keymember(?STAMP, 1, Attrs) of
                true -> already_transformed;
                false -> load(Mod, Bin, File)
            end;
        {error, _} = Error ->
            Error
    end.

load(Mod, Bin, File) ->
    case rewrite(Bin) of
        {ok, Mod, Out} ->
            %% `kernel` and `stdlib` are in sticky directories, which refuse a
            %% load.
            _ = code:unstick_mod(Mod),
            _ = code:purge(Mod),
            {module, Mod} = code:load_binary(Mod, File, Out),
            instrumented;
        {error, _} = Error ->
            Error
    end.

%% Both copies count. The rewrite of `instrument/1` never reaches the disk, so a
%% module that it rewrote is stamped only once loaded. A module that
%% `transform/1` rewrote is stamped on disk, loaded or not.
loaded_stamped(Mod) ->
    erlang:module_loaded(Mod) andalso lists:keymember(?STAMP, 1, Mod:module_info(attributes)).

%% ---------------------------------------------------------------------------
%% The rewrite
%% ---------------------------------------------------------------------------

%% Reads the abstract format of a beam, runs the transform on it and compiles
%% the result. `Beam` is the name of a beam file or the beam itself.
-spec rewrite(file:filename() | binary()) -> {ok, module(), binary()} | {error, term()}.
rewrite(Beam) ->
    case abstract_code(Beam) of
        {ok, Mod, Forms} ->
            case run_transform(Mod, Forms) of
                {ok, Rewritten} -> compile_forms(stamp(Rewritten));
                {error, _} = Error -> Error
            end;
        {error, _} = Error ->
            Error
    end.

%% The attributes chunk says whether a beam is to be rewritten, without
%% decompressing the debug information. Most beams in a compile path are not.
attributes(Beam) ->
    case beam_lib:chunks(Beam, [attributes], [allow_missing_chunks]) of
        {ok, {_Mod, [{attributes, Attrs}]}} when is_list(Attrs) -> {ok, Attrs};
        %% `beam_lib:strip/1` removes the whole chunk. A stripped beam has no
        %% marker, which reads as "did not opt in", not as damage.
        {ok, {_Mod, [{attributes, missing_chunk}]}} -> {ok, []};
        {error, beam_lib, Why} -> {error, {unreadable, Why}}
    end.

abstract_code(Beam) ->
    case beam_lib:chunks(Beam, [debug_info]) of
        %% `debug_info` was off at compile time. The chunk exists and holds
        %% `none`.
        {ok, {_Mod, [{debug_info, {debug_info_v1, _Backend, none}}]}} ->
            {error, debug_info_missing};
        {ok, {Mod, [{debug_info, {debug_info_v1, Backend, Data}}]}} ->
            case Backend:debug_info(erlang_v1, Mod, Data, []) of
                {ok, Forms} -> {ok, Mod, Forms};
                {error, Why} -> {error, {no_abstract_code, Why}}
            end;
        {ok, {_Mod, [{debug_info, none}]}} ->
            {error, debug_info_missing};
        {error, beam_lib, Why} ->
            {error, {unreadable, Why}}
    end.

%% The transform refuses some modules by raising, such as a module that
%% declares `-behaviour(gen_event)`. The raise becomes a value, so that the
%% caller can report it for the module.
run_transform(Mod, Forms) ->
    try
        {ok, eta_transform:parse_transform(Forms, [])}
    catch
        error:Reason -> {error, {transform, Mod, Reason}}
    end.

%% An attribute cannot follow a function definition, so the stamp goes directly
%% after `-module(...)`, which every list of forms has exactly once.
stamp(Forms) ->
    lists:flatmap(
        fun
            ({attribute, Anno, module, _} = Module) -> [Module, {attribute, Anno, ?STAMP, true}];
            (Form) -> [Form]
        end,
        Forms
    ).

%% `debug_info` again, so that `beam_lib` can still read a rewritten beam. The
%% stamp, not the presence of the debug information, marks a beam as done.
compile_forms(Forms) ->
    case compile:forms(Forms, [debug_info, return_errors, return_warnings]) of
        {ok, Mod, Bin, _Warnings} -> {ok, Mod, Bin};
        {error, Errors, _Warnings} -> {error, {compile_forms, Errors}}
    end.

to_list(Name) when is_binary(Name) -> unicode:characters_to_list(Name);
to_list(Name) when is_list(Name) -> filename:flatten(Name).
