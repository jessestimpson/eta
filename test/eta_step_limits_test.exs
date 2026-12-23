defmodule EtaStepLimitsTest do
  @moduledoc """
  The 2 limits of a step of `:eta_sched`: `step_timeout` and
  `max_step_events`.

  A step ends in a time-out when the stepped process does not reach a
  `receive` within the limits. The scheduler then suspends the process at a
  point that the real clock chose. A system in which a process computes for a
  long time between 2 `receive` expressions needs larger limits. An example is
  an interpreter that runs a guest program in one Erlang process.
  """
  use ExUnit.Case, async: false

  # The system under test is Erlang: test/support/eta_step_limits_sut.erl
  @sut :eta_step_limits_sut

  describe "step_timeout" do
    test "a wait of 300 ms ends a step with a step_timeout of 50 ms" do
      assert @sut.waits(%{step_timeout: 50}, 300) == {1, false}
    end

    test "a wait of 300 ms stays below the default of 1000 ms" do
      assert @sut.waits(%{}, 300) == {0, true}
    end

    test "a wait of 1500 ms ends a step with the default" do
      assert @sut.waits(%{}, 1500) == {1, false}
    end

    test "a wait of 1500 ms stays below a step_timeout of 5000 ms" do
      assert @sut.waits(%{step_timeout: 5000}, 1500) == {0, true}
    end

    test "a wait of 1500 ms stays below a step_timeout of infinity" do
      assert @sut.waits(%{step_timeout: :infinity}, 1500) == {0, true}
    end

    # See https://github.com/jessestimpson/eta/issues/41
    test "a process that is suspended for 100 ms does not end a step with the default" do
      assert @sut.suspended(%{}, 100) == {0, true}
    end

    test "a process that is suspended for 300 ms ends a step with a step_timeout of 50 ms" do
      assert @sut.suspended(%{step_timeout: 50}, 300) == {1, false}
    end
  end

  describe "max_step_events" do
    test "a long computation ends a step with a max_step_events of 3" do
      assert @sut.spins(%{max_step_events: 3}, 20_000_000) == {1, false}
    end

    test "the same computation stays below the default" do
      assert @sut.spins(%{}, 20_000_000) == {0, true}
    end

    test "the same computation stays below a max_step_events of infinity" do
      assert @sut.spins(%{max_step_events: :infinity}, 20_000_000) == {0, true}
    end
  end

  describe "validation" do
    for key <- [:step_timeout, :max_step_events], bad <- [0, -1, 1.5, :never] do
      test "#{key} of #{inspect(bad)} is refused" do
        key = unquote(key)
        bad = unquote(bad)

        assert {:eta_sched, {:bad_step_limit, ^key, ^bad, _}} =
                 catch_error(:eta_sched.new(%{key => bad}))
      end
    end
  end

  describe "eta_run:run/2" do
    @opts %{seed: 1, max_ops: 3, config: %{wait: 300}}

    test "passes step_timeout to the scheduler" do
      short = :eta_run.run(@sut, Map.put(@opts, :step_timeout, 50))
      assert short.sched.timeouts > 0
      assert {:suspect, reasons} = :eta_run.audit(short)
      assert Keyword.has_key?(reasons, :timeouts)

      long = :eta_run.run(@sut, Map.put(@opts, :step_timeout, 5000))
      assert long.sched.timeouts == 0
      assert :eta_run.audit(long) == :ok
    end
  end
end
