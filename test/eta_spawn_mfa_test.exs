defmodule EtaSpawnMfaTest do
  @moduledoc """
  A spawn that names a function, `spawn(M, F, Args)`, runs the function that the
  transform gives for the call `M:F(A1, ..., An)`, as the fun form
  `spawn(fun() -> M:F(A1, ..., An) end)` does.
  """
  use ExUnit.Case, async: false

  # Each expression, and what the transform makes of it.
  @cases [
    # The network pass.
    {"spawn_monitor(net_kernel, connect_node, [n])",
     "eta_sched:spawn_monitor(eta_net, connect_node, [n])"},
    {"spawn_link(b, net_kernel, connect_node, [n])",
     "eta_sched:spawn_link(b, eta_net, connect_node, [n])"},
    # A target with another function name.
    {"spawn(net_kernel, disconnect, [n])", "eta_sched:spawn(eta_net, disconnect_node, [n])"},
    # The pass that is always on.
    {"erlang:spawn(timer, sleep, [10])", "eta_sched:spawn(eta_time, sleep, [10])"},
    {"spawn_opt(timer, sleep, [10], [link])",
     "eta_sched:spawn_opt(eta_time, sleep, [10], [link])"},
    {"proc_lib:spawn(timer, sleep, [10])", "eta_sched:plib_spawn(eta_time, sleep, [10])"},
    # A target that reorders the arguments.
    {"spawn('Elixir.Process', send_after, [p, m, 10])",
     "eta_sched:spawn(eta_time, send_after, [10, p, m])"},
    # Unchanged: the rewrite of `gen_server:stop/1` changes its argument.
    {"spawn(gen_server, stop, [s])", "eta_sched:spawn(gen_server, stop, [s])"},
    # Unchanged: the arguments are not a literal list.
    {"spawn(timer, sleep, L)", "eta_sched:spawn(timer, sleep, L)"}
  ]

  for {expr, expected} <- @cases do
    test "rewrites #{expr}" do
      assert transformed(unquote(expr)) == unquote(expected)
    end
  end

  test "a spawned net_kernel:connect_node/1 connects the simulated nodes, as the fun form does" do
    for m <- [:eta_spawn_mfa, :eta_spawn_mfa_sut], do: {:module, _} = Code.ensure_loaded(m)
    forms = [:via_fun, :via_mfa]
    outcomes = for form <- forms, seed <- 1..10, do: {form, run(form, seed).outcome}
    assert outcomes == for(form <- forms, _ <- 1..10, do: {form, :ok})
  end

  defp run(form, seed) do
    :eta_run.run(:eta_spawn_mfa_sut, %{
      seed: seed,
      max_ops: 1,
      net: true,
      config: %{form: form}
    })
  end

  # `expr`, in the body of a function of a module, after the transform.
  defp transformed(expr) do
    forms =
      for src <- ["-module(m).", "-export([f/1]).", "f(L) -> #{expr}."] do
        {:ok, tokens, _} = :erl_scan.string(String.to_charlist(src))
        {:ok, form} = :erl_parse.parse_form(tokens)
        form
      end

    [body] =
      for {:function, _, :f, 1, [{:clause, _, _, _, [b]}]} <-
            :eta_transform.parse_transform(forms, []),
          do: b

    body |> :erl_pp.expr() |> IO.chardata_to_string()
  end
end
