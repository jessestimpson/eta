defmodule Eta.Beam do
  @moduledoc """
  Applies `eta_transform` to compiled Elixir modules, one beam file at a time.

  This module is the Elixir interface of `:eta_beam`, which does the work.
  `:eta_beam` describes the steps of the rewrite, the opt-in, the stamp and the
  limitations. This module changes only the types: a path is a binary here and a
  charlist in `:eta_beam`.

  Elixir has no `parse_transform` hook of its own. The hook that Elixir inherits
  from the Erlang compiler is deprecated: "Elixir will no longer support
  Erlang-based transforms in future versions". The transform therefore runs after
  compilation, not during it. `mix compile.eta` calls `transform_path/1` on the
  compile path of the project.

  The transform for Erlang applies to Elixir modules for these reasons:

  - The inliner of the Elixir compiler lowers `send/2`, `spawn/1` and
    `Process.monitor/1` to the `:erlang` calls that the rewrite tables match.
  - Up to Elixir 1.19, the inliner also lowers `Process.send_after/3` to the
    `:erlang` call, with the arguments reordered. From Elixir 1.20, an entry in the
    rewrite tables reorders the arguments.
  - `receive do ... after` compiles to the abstract form that the `after` pass
    expands.
  - The abstract format is produced after macro expansion. The transform therefore
    covers the code that `use GenServer` injects. A rewrite of the source of the
    module would not cover that code.

  A module opts in with the persisted attribute `@eta true`, which `use Eta` sets.

  The `'Elixir.*'` rewrite tables cover `GenServer` and the clock reads. They do
  not cover `Task` and `Agent`. The spawns and waits of `Task` and `Agent` are
  inside the Elixir standard library, where the transform cannot gate them. The
  entry points of `Task` and `Agent` therefore raise while a scheduler is active
  (`eta_sched:unsupported/2`), so that they do not run outside the schedule.
  After `instrument/1` has rewritten the module itself, the entry points no
  longer raise.

  *This documentation is LLM-generated. See the AI disclosure in `README.md`.*
  """

  @typedoc "What `transform/1` did to one beam."
  @type outcome :: :transformed | :not_opted_in | :already_transformed | {:error, term()}

  @doc """
  Transforms every `.beam` file under `dir` that opted in.

  Returns one `{path, outcome}` tuple per beam file. The order of the list is not
  specified. See `:eta_beam.transform_path/1`.
  """
  @spec transform_path(Path.t()) :: [{Path.t(), outcome()}]
  def transform_path(dir) do
    for {path, outcome} <- :eta_beam.transform_path(dir) do
      {List.to_string(path), outcome}
    end
  end

  @doc """
  Transforms one beam file in place, if the module opted in and the beam is not
  stamped.

  Returns one of these outcomes:

  | Outcome | Meaning |
  |---|---|
  | `:transformed` | The beam was rewritten on disk. If the module was loaded, the new code was loaded too. |
  | `:not_opted_in` | The module has no `@eta true` attribute. |
  | `:already_transformed` | The beam has the stamp. |
  | `{:error, reason}` | The beam could not be read, has no debug information, or could not be transformed or compiled. |

  See `:eta_beam.transform/1`.
  """
  @spec transform(Path.t()) :: outcome()
  def transform(path) when is_binary(path), do: :eta_beam.transform(path)

  @doc """
  Rewrites modules that the project does not own, in memory, for this VM only.

  `use Eta` applies only to code that the project can edit. A system also runs on
  other code: the GenServers of a dependency, `Registry`, `Task`, and
  `:supervisor` and `:pg` from OTP. `instrument/1` applies the same rewrite to
  those modules. No file on disk changes.

  Call `instrument/1` once, before the first run. It returns one
  `{module, outcome}` tuple per module. The outcome is `:instrumented`,
  `:already_transformed`, or `{:error, reason}`.

  See `:eta_beam.instrument/1`.
  """
  @spec instrument([module()]) :: [{module(), :instrumented | :already_transformed | {:error, term()}}]
  def instrument(modules) when is_list(modules), do: :eta_beam.instrument(modules)
end
