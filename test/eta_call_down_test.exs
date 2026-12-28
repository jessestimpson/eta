defmodule EtaCallDownTest do
  @moduledoc """
  A `gen_server:call/3` between two simulated nodes leaves no `DOWN` message in
  the mailbox of the caller, whenever the server exits.
  """
  use ExUnit.Case, async: false

  for request <- [:reply_and_stop, :stop_at_timeout, :stop] do
    test "the mailbox of the caller is empty after the call: #{request}" do
      for m <- [:eta_call_down, :eta_call_down_sut], do: {:module, _} = Code.ensure_loaded(m)
      outcomes = for seed <- 1..50, do: run(unquote(request), seed).outcome
      assert outcomes == List.duplicate(:ok, 50)
    end
  end

  defp run(request, seed) do
    :eta_run.run(:eta_call_down_sut, %{
      seed: seed,
      max_ops: 1,
      net: true,
      config: %{request: request}
    })
  end
end
