defmodule EtaOperatorTest do
  @moduledoc """
  The functions of `:eta`, which inspect a paused replay, drive the replay
  through `:eta_replay`, write a static page, and release the system.

  The system under test is two-phase commit without a network. Each test
  records a run, then replays its trace with `:eta.replay/3`, which waits
  before the first entry.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 1]

  @eta :eta
  @sut :eta_2pc

  @opts %{seed: 5, max_ops: 4, max_steps: 8_000, preload: [:eta]}

  setup do
    on_exit(fn ->
      _ = :eta_run.stop_released()
      :eta_replay.stop()
      :eta_net.stop()
      :eta_time.stop()
      :eta_log.stop()
    end)

    %{outcome: :ok, trace: trace} = :eta_run.run(@sut, @opts)
    %{trace: trace}
  end

  defp replay(trace), do: io(fn -> @eta.replay(@sut, trace, @opts) end)

  defp io(fun), do: with_io(fun)

  defp index, do: :eta_replay.snapshot().index

  defp ids do
    %{sched: sched} = :eta_run.paused()
    :eta_sched.procs(sched)
  end

  describe "without a replay" do
    test "the inspection functions return {:error, :not_paused}" do
      :eta_replay.stop()

      for fun <- [
            fn -> @eta.i() end,
            fn -> @eta.procs() end,
            fn -> @eta.harness() end,
            fn -> @eta.next() end,
            fn -> @eta.release() end,
            fn -> @eta.i(1) end,
            fn -> @eta.pid(1) end,
            fn -> @eta.state(1) end,
            fn -> @eta.mailbox(1) end,
            fn -> @eta.stack(1) end,
            fn -> @eta.where(1) end
          ] do
        assert {{:error, :not_paused}, output} = io(fun)
        assert output =~ "No paused replay or released system"
      end
    end

    test "the drive functions and export return {:error, :no_replay}" do
      :eta_replay.stop()

      for fun <- [
            fn -> @eta.step() end,
            fn -> @eta.next_op() end,
            fn -> @eta.to_end() end,
            fn -> @eta.restart() end,
            fn -> @eta.goto(3) end,
            fn -> @eta.to_row(3) end,
            fn -> @eta.export("unused.html") end
          ] do
        assert {{:error, :no_replay}, output} = io(fun)
        assert output =~ "No replay"
      end
    end

    test "stop/0 returns {:error, :not_released}" do
      assert {{:error, :not_released}, "Not released.\n"} = io(fn -> @eta.stop() end)
    end
  end

  describe "a paused replay" do
    setup %{trace: trace} do
      {:ok, output} = replay(trace)
      %{output: output}
    end

    test "replay/3 waits before the first entry and prints the status", %{
      trace: trace,
      output: output
    } do
      assert output =~ ~r/^paused  entry 0\/#{length(trace)}  next /
      assert :eta_run.paused().index == 0
      assert {:ok, ^output} = io(fn -> @eta.status() end)
    end

    test "next/0 returns the next entry of the trace", %{trace: trace} do
      assert {entry, ""} = io(fn -> @eta.next() end)
      assert entry == hd(trace)
    end

    test "harness/0 returns the harness state" do
      assert {%{coordinator: coordinator, participants: participants}, ""} =
               io(fn -> @eta.harness() end)

      assert is_pid(coordinator)
      assert length(participants) == 3
    end

    test "i/0 prints the run, the workload and the callbacks", %{trace: trace} do
      assert {:ok, output} = io(fn -> @eta.i() end)
      assert output =~ "Harness     eta_2pc"
      assert output =~ "Seed        5"
      assert output =~ "Entry       0/#{length(trace)}"
      assert output =~ "Workload  Two-phase commit"
      assert output =~ ~r/participants\s+3/
      assert output =~ "Callbacks  eta_2pc"
      assert output =~ ~r/init\/2\s+required\s+yes/
      assert output =~ ~r/labels\/1\s+optional\s+yes/
      assert output =~ ~r/describe\/1\s+optional\s+yes/
      assert output =~ ~r/describe_op\/1\s+optional\s+yes/
    end

    test "procs/0 prints one line for each process" do
      assert {:ok, output} = io(fn -> @eta.procs() end)
      [header | lines] = String.split(output, "\n", trim: true)
      assert header =~ ~r/Id\s+Label\s+Pid\s+Status\s+Queue\s+Runnable\s+Function/
      assert length(lines) == map_size(ids())
      assert output =~ "coordinator"
      assert output =~ "participant-1"
    end

    test "a process is found by id, pid, label term, label text and registered name" do
      {id, pid} = Enum.find(ids(), fn {_id, pid} -> pid == :eta.harness().coordinator end)

      for who <- [id, pid, :coordinator, "coordinator"] do
        assert {^pid, ""} = io(fn -> @eta.pid(who) end)
      end

      {_id, participant} = Enum.at(Enum.sort(ids()), 1)

      for who <- [{:participant, 1}, "participant-1"] do
        assert {^participant, ""} = io(fn -> @eta.pid(who) end)
      end

      Process.register(participant, :eta_operator_test_name)

      try do
        assert {^participant, ""} = io(fn -> @eta.pid(:eta_operator_test_name) end)
      after
        Process.unregister(:eta_operator_test_name)
      end
    end

    test "an unknown process gives {:error, :not_found}" do
      for fun <- [
            fn -> @eta.pid(:no_such_process) end,
            fn -> @eta.i(10_000) end,
            fn -> @eta.state(self()) end,
            fn -> @eta.mailbox("nobody") end,
            fn -> @eta.stack({:client, 99}) end
          ] do
        assert {{:error, :not_found}, output} = io(fun)
        assert output =~ "No process matches"
      end
    end

    test "state/1, mailbox/1 and stack/1 read the process without a message" do
      pid = :eta.harness().coordinator
      {:messages, queue} = Process.info(pid, :messages)
      {:current_stacktrace, stack} = Process.info(pid, :current_stacktrace)

      assert {:eta_observe.read(pid), ""} == io(fn -> @eta.state(:coordinator) end)
      assert {queue, ""} == io(fn -> @eta.mailbox(:coordinator) end)
      assert {stack, ""} == io(fn -> @eta.stack(:coordinator) end)
      assert Process.info(pid, :status) == {:status, :suspended}
    end

    test "i/1 prints the details of one process" do
      assert {:ok, output} = io(fn -> @eta.i(:coordinator) end)
      assert output =~ "Label     coordinator"
      assert output =~ "Status    suspended"
      assert output =~ "\nStack\n"
      assert output =~ ~r/\nQueue  \d+\n/
      assert output =~ "\nState\n"
    end
  end

  describe "where/1" do
    setup %{trace: trace} do
      {:ok, _} = replay(trace)
      :ok
    end

    test "a process that waits inside a gen_server has no location" do
      assert {{:error, :no_location}, output} = io(fn -> @eta.where(:coordinator) end)
      assert output =~ "No location"
    end

    test "a client that waits for its call prints the line of the call" do
      where = client_location(30)
      assert {:eta_2pc, line} = where

      path = to_string(:proplists.get_value(:source, :eta_2pc.module_info(:compile)))
      text = path |> File.read!() |> String.split("\n") |> Enum.at(line - 1)
      assert text =~ "eta_2pc_coordinator:run_tx"

      assert {^where, output} = io(fn -> @eta.where({:client, 1}) end)
      assert output =~ "#{path}:#{line}"
      assert output =~ ~r/^>\s+#{line}  .*run_tx/m
    end
  end

  # Steps the replay until the first client waits in the code of eta_2pc.
  defp client_location(0), do: :none

  defp client_location(n) do
    with {pid, _} when is_pid(pid) <- io(fn -> @eta.pid({:client, 1}) end),
         {:eta_2pc, _} = where <- :eta_log.where(pid) do
      where
    else
      _ ->
        {:ok, _} = io(fn -> @eta.step() end)
        client_location(n - 1)
    end
  end

  describe "driving a replay" do
    setup %{trace: trace} do
      {:ok, _} = replay(trace)
      :ok
    end

    test "step/0 applies one entry, and the paused state follows", %{trace: trace} do
      assert {:ok, output} = io(fn -> @eta.step() end)
      assert output =~ ~r/^paused  entry 1\/#{length(trace)}/
      assert index() == 1
      assert :eta_run.paused().index == 1
      assert {Enum.at(trace, 1), ""} == io(fn -> @eta.next() end)
    end

    test "next_op/0 pauses before the next operation", %{trace: trace} do
      {:ok, _} = io(fn -> @eta.step() end)
      assert {:ok, _} = io(fn -> @eta.next_op() end)
      i = index()
      assert i > 1
      assert :eta_run.action(Enum.at(trace, i)) |> elem(0) == :op
      assert Enum.all?(Enum.slice(trace, 1, i - 1), &(elem(&1, 0) != :op))
    end

    test "goto/1 replays to a number of entries, before or after the position" do
      assert {:ok, _} = io(fn -> @eta.goto(7) end)
      assert index() == 7
      assert {:ok, _} = io(fn -> @eta.goto(3) end)
      assert index() == 3
      assert :eta_run.paused().index == 3
    end

    test "to_row/1 before any row pauses at the first entry" do
      assert {:ok, output} = io(fn -> @eta.to_row(5) end)
      assert output =~ ~r/^paused  entry 0\//
    end

    test "to_row/1 pauses after the action of a row of the current page", %{trace: trace} do
      {:ok, _} = io(fn -> @eta.to_end() end)
      rows = length(:json.decode(:eta_replay.snapshot().data)["rows"])

      # The last entry, {final, quiescent}, has no row of its own.
      assert {:ok, _} = io(fn -> @eta.to_row(rows - 1) end)
      assert index() == length(trace) - 1
      assert {{:final, :quiescent}, ""} = io(fn -> @eta.next() end)

      assert {:ok, _} = io(fn -> @eta.to_row(5) end)
      early = index()
      assert early > 0
      assert early < length(trace)

      # The page now ends at the new position, so a later row is the last row.
      assert {:ok, _} = io(fn -> @eta.to_row(rows - 1) end)
      assert index() == early
    end

    test "restart/0 returns to the first entry" do
      {:ok, _} = io(fn -> @eta.goto(5) end)
      assert {:ok, output} = io(fn -> @eta.restart() end)
      assert output =~ ~r/^paused  entry 0\//
      assert :eta_run.paused().index == 0
    end

    test "to_end/0 applies every entry and leaves no paused replay", %{trace: trace} do
      assert {:ok, output} = io(fn -> @eta.to_end() end)
      n = length(trace)
      assert output =~ ~r/entry #{n}\/#{n}  next none/
      assert :eta_run.paused() == nil or :eta_run.paused() == :undefined
      assert {{:error, :not_paused}, _} = io(fn -> @eta.i() end)
      assert {:ok, ^output} = io(fn -> @eta.step() end)
    end
  end

  describe "export" do
    setup %{trace: trace} do
      {:ok, _} = replay(trace)
      :ok
    end

    @tag :tmp_dir
    test "export/1 writes a static page of the current position", %{tmp_dir: dir} do
      {:ok, _} = io(fn -> @eta.goto(6) end)
      file = Path.join(dir, "run.html")

      assert {:ok, output} = io(fn -> @eta.export(file) end)
      assert output =~ ~r/^Wrote .*run\.html \(\d+ bytes, entry 6\/\d+\)\n$/
      page = File.read!(file)
      assert page =~ ~r/^<!doctype html>/i
      refute page =~ "/*DATA*/"
    end

    @tag :tmp_dir
    test "export/2 opens the page with the named processes", %{tmp_dir: dir} do
      file = Path.join(dir, "run.html")
      assert {:ok, _} = io(fn -> @eta.export(file, ["coordinator"]) end)
      assert File.read!(file) =~ ~r/"focus":\[\d+\]/

      assert {:ok, _} = io(fn -> @eta.export(file, ["coordinator", "participant-1"]) end)
      assert File.read!(file) =~ ~r/"focus":\[\d+,\d+\]/
    end

    test "export/1 returns the error of a file that cannot be written" do
      assert {{:error, :enoent}, output} = io(fn -> @eta.export("/no/such/dir/run.html") end)
      assert output =~ "Write failed"
    end
  end

  describe "release" do
    setup %{trace: trace} do
      {:ok, _} = replay(trace)
      {:ok, _} = io(fn -> @eta.goto(5) end)
      :ok
    end

    test "release/0 hands the system to the real scheduler" do
      coordinator = :eta.harness().coordinator
      assert {:ok, output} = io(fn -> @eta.release() end)
      assert output =~ ~r/^Released at \d+ ms\. \d+ timers moved to real time\./
      assert output =~ "released (real time)  entry 5/"
      assert %{index: 5} = :eta_run.released()
      assert :eta_run.paused() in [nil, :undefined]
      assert Process.info(coordinator, :status) != {:status, :suspended}
    end

    test "the inspection functions read the released system" do
      {:ok, _} = io(fn -> @eta.release() end)

      assert {:ok, output} = io(fn -> @eta.i() end)
      assert output =~ "released (real time)"
      assert output =~ "at entry 5"

      assert {:ok, output} = io(fn -> @eta.procs() end)
      assert output =~ "coordinator"
      assert is_pid(elem(io(fn -> @eta.pid(:coordinator) end), 0))
      assert {{:error, :released}, "Released: no next entry.\n"} = io(fn -> @eta.next() end)
      assert {{:error, :released}, "Already released.\n"} = io(fn -> @eta.release() end)
    end

    test "stop/0 stops the released system once" do
      coordinator = :eta.harness().coordinator
      {:ok, _} = io(fn -> @eta.release() end)

      assert {:ok, output} = io(fn -> @eta.stop() end)
      assert output =~ "Stopped.\n"
      assert :eta_run.released() in [nil, :undefined]
      refute Process.alive?(coordinator)
      assert {{:error, :not_released}, _} = io(fn -> @eta.stop() end)
      assert {{:error, :not_paused}, _} = io(fn -> @eta.i() end)
    end

    test "restart/0 stops the released system and pauses at the first entry" do
      {:ok, _} = io(fn -> @eta.release() end)
      assert {:ok, output} = io(fn -> @eta.restart() end)
      assert output =~ ~r/^paused  entry 0\//
      assert :eta_run.released() in [nil, :undefined]
      assert :eta_run.paused().index == 0
    end
  end
end
