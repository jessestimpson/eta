defmodule EtaExploreTest do
  @moduledoc """
  `:eta_explore` records a run with its messages and writes the HTML page.

  The system under test is two-phase commit with a network that drops and
  delays messages, so that a recording has messages of each kind.
  """
  use ExUnit.Case, async: false

  @run :eta_run
  @explore :eta_explore
  @sut :eta_2pc

  @opts %{
    seed: 5,
    max_ops: 12,
    max_steps: 8_000,
    preload: [:eta],
    net: %{policy: %{drop_p: 0.1, delay_p: 0.3, max_delay: 20}}
  }

  setup do
    on_exit(fn ->
      :eta_net.stop()
      :eta_time.stop()
      :eta_log.stop()
    end)

    :ok
  end

  defp messages(recording, fate), do: for(%{k: :m, f: ^fate} = row <- recording.rows, do: row)

  test "the recording of messages does not change the run" do
    plain = @run.run(@sut, @opts)
    recorded = @run.run(@sut, Map.put(@opts, :log, :messages))

    assert plain.trace == recorded.trace
    assert plain.outcome == recorded.outcome
    assert plain.net == recorded.net
    assert plain.rand == recorded.rand
  end

  test "a recording has every message that the network counted" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)

    assert length(messages(recording, :ok)) == result.net.delivered
    assert length(messages(recording, :delay)) == result.net.delayed
    assert length(messages(recording, :drop)) > 0
    assert length(messages(recording, :drop)) + result.net.cancelled == result.net.dropped
  end

  test "a delayed message points at the row of its arrival" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)
    rows = List.to_tuple(recording.rows)
    arrived = for %{r: r} = row when is_integer(r) <- messages(recording, :delay), do: {row, r}

    assert arrived != []

    for {sent, r} <- arrived do
      assert %{k: :a, b: to, m: m} = elem(rows, r)
      assert to == sent.b
      assert elem(rows, m) == sent
      assert r > m
    end
  end

  test "a step row names the column of the process, and each column has a name" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)
    columns = length(recording.cols)
    steps = for %{k: :s, p: p} <- recording.rows, do: p

    assert length(steps) == result.steps
    assert Enum.all?(steps, &(&1 >= 1 and &1 < columns))
    assert Enum.all?(recording.cols, &(is_binary(&1.name) and &1.name != ""))
  end

  test "an operation row lists the columns of the processes that the operation created" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)
    ops = for %{k: :o} = row <- recording.rows, do: row

    created =
      for entry <- result.trace,
          elem(:eta_run.action(entry), 0) == :op,
          do: :eta_run.created(entry)

    assert length(ops) == result.ops
    assert Enum.map(ops, &length(&1.c)) == Enum.map(created, &length/1)
    assert Enum.any?(ops, &(&1.c != []))
  end

  test "record/3 replays a trace and reports the outcome of the replay" do
    result = @run.run(@sut, @opts)
    assert {:ok, recording} = @explore.record(@sut, result.trace, @opts)

    assert recording.meta.outcome == "ok"
    assert recording.meta.steps == result.steps
    assert length(messages(recording, :ok)) == result.net.delivered
  end

  test "record/3 returns the error of a trace that does not apply" do
    assert {:error, {:diverged, 999, _}} = @explore.record(@sut, [{:step, 999}], @opts)
  end

  test "the page holds the data as JSON, and the data cannot end the script element" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)
    page = IO.iodata_to_binary(@explore.html(recording))

    [_, rest] = String.split(page, ~s(<script id="data" type="application/json">), parts: 2)
    [data, _] = String.split(rest, "</script>", parts: 2)
    decoded = :json.decode(data)

    assert length(decoded["rows"]) == length(recording.rows)
    assert length(decoded["cols"]) == length(recording.cols)
    refute data =~ "<"
  end

  test "a term with a quote, a backslash, a control character and markup is encoded" do
    text = ~s(a"b\\c\n</script><b>) <> <<0xE9::utf8, 0x2028::utf8>>
    recording = %{meta: %{outcome: "ok"}, cols: [], rows: [%{k: :l, t: text}]}

    page = IO.iodata_to_binary(@explore.html(recording))
    [_, rest] = String.split(page, ~s(<script id="data" type="application/json">), parts: 2)
    [data, _] = String.split(rest, "</script>", parts: 2)

    assert %{"rows" => [%{"t" => ^text}]} = :json.decode(data)
    refute data =~ "<"
  end

  test "write/2 writes the page to a file" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))

    file =
      Path.join(System.tmp_dir!(), "eta_explore_test_#{System.unique_integer([:positive])}.html")

    on_exit(fn -> File.rm(file) end)

    assert :ok = @explore.write(file, @explore.recording(result))
    assert File.read!(file) =~ "<!doctype html>"
  end

  describe "the state of a process" do
    # `eta_observe_sut` publishes `%{epoch: _, leader: _}`. `bump/1` changes both.
    defp states, do: for({_, _, {:state, _, _} = what} <- :eta_log.events(), do: what)

    defp observed do
      {:ok, pid} = :eta_observe_sut.start_link()
      on_exit(fn -> Process.exit(pid, :kill) end)
      pid
    end

    test "the log records a published state once for each change" do
      :ok = :eta_log.trace(:messages)
      pid = observed()

      assert :ok = :eta_log.state(7, pid)
      assert :ok = :eta_log.state(7, pid)
      :eta_observe_sut.bump(pid)
      :eta_observe_sut.get(pid)
      assert :ok = :eta_log.state(7, pid)

      assert [{:state, 7, %{epoch: 0}}, {:state, 7, %{epoch: 1}}] = states()
    end

    test "the log records the result of the view, and compares that result" do
      :ok = :eta_log.trace(:messages)
      :ok = :eta_log.view(fn state -> map_size(state) end)
      pid = observed()

      assert :ok = :eta_log.state(7, pid)
      :eta_observe_sut.bump(pid)
      :eta_observe_sut.get(pid)
      assert :ok = :eta_log.state(7, pid)

      assert [{:state, 7, 2}] = states()
    end

    test "a view that raises is recorded as view_failed" do
      :ok = :eta_log.trace(:messages)
      :ok = :eta_log.view(fn _ -> raise "no" end)

      assert :ok = :eta_log.state(1, observed())
      assert [{:state, 1, {:view_failed, _}}] = states()
    end

    test "state/2 records nothing without the recording of messages, or for a process without a state" do
      :ok = :eta_log.trace(:start)
      assert :ok = :eta_log.state(1, observed())
      assert [] = states()

      :ok = :eta_log.trace(:messages)
      assert :ok = :eta_log.state(1, self())
      assert [] = states()
    end

    test "a state is a row with one pair for each key of a map" do
      :ok = :eta_log.trace(:messages)
      :ok = :eta_log.label(:"$eta")
      :ok = :eta_log.state(0, observed())
      :ok = :eta_log.register_procs(%{0 => self()})
      :ok = :eta_log.register_labels(%{0 => :server})

      recording = @explore.recording(%{outcome: :ok})

      assert [%{k: :v, p: 1, s: [["epoch", "0"], ["leader", "undefined"]]}] = recording.rows
    end

    test "a record in a state is a row with one pair for each field" do
      :ok = :eta_log.trace(:messages)
      :ok = :eta_log.label(:"$eta")
      :ok = :eta_log.register_procs(%{0 => self(), 1 => self()})
      :ok = :eta_log.register_labels(%{0 => :server, 1 => :other})
      # The record `st` of eta_observe_sut has the fields epoch, leader and scratch.
      :ok = :eta_log.view(fn %{epoch: e, leader: l} -> %{core: {:st, e, l, []}, n: 1} end)
      :ok = :eta_log.state(0, observed())
      :ok = :eta_log.view(fn %{epoch: e, leader: l} -> {:st, e, l, []} end)
      :ok = :eta_log.state(1, observed())

      recording = @explore.recording(%{outcome: :ok})

      assert [
               %{
                 k: :v,
                 s: [
                   ["core.epoch", "0"],
                   ["core.leader", "undefined"],
                   ["core.scratch", "[]"],
                   ["n", "1"]
                 ]
               },
               %{k: :v, s: [["epoch", "0"], ["leader", "undefined"], ["scratch", "[]"]]}
             ] = recording.rows

      none = @explore.recording(:undefined, %{records: :none}, %{outcome: :ok})

      assert [%{s: [["core", "{st,0,undefined,[]}"], ["n", "1"]]}, %{s: [["state", _]]}] =
               none.rows
    end
  end

  test "a record with one field that holds a record is labelled by both records" do
    defs = %{{:envelope, 2} => [:to, :body], {:vote, 1} => [:yes], {:pair, 2} => [:left, :right]}
    assert @explore.label(:envelope, {:envelope, :n2, {:vote, true}}, defs) == "envelope: vote"

    assert @explore.label(:envelope, {:"$gen_cast", {:envelope, :n2, {:vote, true}}}, defs) ==
             "envelope: vote"

    assert @explore.label(:pair, {:pair, {:vote, true}, {:vote, false}}, defs) == "pair"
    assert @explore.label(:vote, {:vote, true}, defs) == "vote"
    assert @explore.label(:envelope, {:envelope, :n2, {:vote, true}}, %{}) == "envelope"
  end

  describe "Elixir structs" do
    defmodule Vote do
      defstruct [:yes]
    end

    defmodule Msg do
      defstruct [:from, :body]
    end

    defp one_line(term), do: :io_lib.format(~c"~0tP", [term, 40])

    test "a struct prints as %Name{field: value}, inside other terms and inside a struct" do
      msg = %Msg{from: :n1, body: %Vote{yes: true}}

      assert IO.iodata_to_binary(
               @explore.print_structs({:cast, [msg, 1]}, &one_line/1, &one_line/1)
             ) ==
               "{cast,[%EtaExploreTest.Msg{body: %EtaExploreTest.Vote{yes: true}, from: n1},1]}"

      assert IO.iodata_to_binary(@explore.print_structs(%{a: 1}, &one_line/1, &one_line/1)) ==
               "\#{a => 1}"
    end

    test "a message that is a struct is labelled by the struct and its one inner struct" do
      msg = %Msg{from: :n1, body: %Vote{yes: true}}
      assert @explore.label(:unknown, msg, %{}) == "EtaExploreTest.Msg: EtaExploreTest.Vote"

      assert @explore.label(:"$gen_cast", {:"$gen_cast", msg}, %{}) ==
               "EtaExploreTest.Msg: EtaExploreTest.Vote"

      assert @explore.label(:unknown, %Vote{yes: true}, %{}) == "EtaExploreTest.Vote"

      defs = %{{:envelope, 1} => [:body]}

      assert @explore.label(:envelope, {:envelope, %Vote{yes: false}}, defs) ==
               "envelope: EtaExploreTest.Vote"
    end

    test "a struct in a state is a row with one pair for each field" do
      :ok = :eta_log.trace(:messages)
      :ok = :eta_log.label(:"$eta")
      :ok = :eta_log.register_procs(%{0 => self(), 1 => self()})
      :ok = :eta_log.register_labels(%{0 => :server, 1 => :other})
      :ok = :eta_log.view(fn %{epoch: e} -> %{core: %Vote{yes: e}} end)
      :ok = :eta_log.state(0, observed())
      :ok = :eta_log.view(fn %{epoch: e} -> %Msg{from: e, body: %Vote{yes: true}} end)
      :ok = :eta_log.state(1, observed())

      recording = @explore.recording(%{outcome: :ok})

      assert [
               %{k: :v, s: [["core.yes", "0"]]},
               %{
                 k: :v,
                 s: [["body", "%EtaExploreTest.Vote{yes: true}"], ["from", "0"]]
               }
             ] = recording.rows
    end
  end

  test "focus/2 names the columns of the given processes" do
    result = @run.run(@sut, Map.put(@opts, :log, :messages))
    recording = @explore.recording(result)
    names = Enum.map(recording.cols, & &1.name)

    focused = @explore.focus(recording, ["coordinator", {:participant, 2}, "nobody"])

    assert recording.meta.focus == []

    assert focused.meta.focus ==
             [
               Enum.find_index(names, &(&1 == "coordinator")),
               Enum.find_index(names, &(&1 == "participant-2"))
             ]
  end

  describe "source locations" do
    defp line_of(mod, text) do
      path = to_string(:proplists.get_value(:source, mod.module_info(:compile)))

      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.find_index(&String.contains?(&1, text))
      |> Kernel.+(1)
    end

    defp recorded do
      @explore.recording(@run.run(@sut, Map.put(@opts, :log, :messages)))
    end

    test "a log row has the module and the line of its ?ETA_LOG" do
      recording = recorded()

      row =
        Enum.find(recording.rows, &(&1.k == :l and String.starts_with?(&1.t, "{prepare_sent,")))

      assert row.x == [
               "eta_2pc_coordinator",
               line_of(:eta_2pc_coordinator, "?ETA_LOG({prepare_sent")
             ]
    end

    test "a message row has the module and the line of the call that sent it" do
      recording = recorded()
      row = Enum.find(recording.rows, &(&1.k == :m and &1.g == "prepare"))
      [mod, line] = row.x
      path = recording.src[mod].path
      text = path |> File.read!() |> String.split("\n") |> Enum.at(line - 1)

      assert mod == "eta_2pc_coordinator"
      assert text =~ "gen_server:cast"
    end

    test "the recording keeps the source lines around each location" do
      recording = recorded()
      located = for %{x: [mod, line]} <- recording.rows, do: {mod, line}

      assert located != []

      for {mod, line} <- located do
        source = recording.src[mod]
        assert source.file == mod <> ".erl"
        assert Map.has_key?(source.lines, Integer.to_string(line))
        assert Map.has_key?(source.lines, Integer.to_string(max(line - 3, 1)))
      end
    end

    test "a step of a process that waits inside a gen_server has no location" do
      recording = recorded()
      coordinator = Enum.find_index(recording.cols, &(&1.name == "coordinator"))
      steps = for %{k: :s, p: ^coordinator} = row <- recording.rows, do: row

      assert steps != []
      assert Enum.all?(steps, &(not Map.has_key?(&1, :x)))
    end

    test "the log keeps no location without the recording of messages" do
      _ = @run.run(@sut, Map.put(@opts, :log, true))

      assert :eta_log.events() != []
      assert Enum.all?(:eta_log.events(), fn {seq, _, _} -> :eta_log.src(seq) == :undefined end)
    end
  end

  test "recording/1 raises for a run without the recording of messages" do
    result = @run.run(@sut, @opts)
    assert_raise ErlangError, ~r/no_messages/, fn -> @explore.recording(result) end
  end
end
