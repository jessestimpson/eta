defmodule EtaDiskDropTest do
  @moduledoc """
  The `drop` value of the `failed_sync` key of the policy of `:eta_disk`.

  The claims under test:

  1. **A later sync does not make dropped data durable.** The sync returns `ok`,
     every reader sees the data, and a crash loses the data.
  2. **A write over dropped bytes, or a write to a new file, makes them durable**
     at the next successful sync.
  3. **The model holds for sequences of operations.** A random sequence of
     appends, writes, cuts and syncs leaves the contents that a model with one
     state for each byte predicts.
  4. **`keep` is the default and is unchanged.**

  Each file exists and is empty before the disk starts, so the creation of the
  file and the empty contents are durable.
  """
  use ExUnit.Case, async: false

  @disk :eta_disk
  @fix :eta_disk_fixture
  @seeds 1..60

  setup do
    dir = Path.join(System.tmp_dir!(), "eta_disk_drop_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      @disk.stop()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp each_seed(dir, policy \\ %{failed_sync: :drop}, seeds \\ @seeds, fun) do
    for seed <- seeds do
      path = Path.join(dir, Integer.to_string(seed))
      File.write!(path, "")
      :ok = @disk.start(%{seed: seed, policy: policy})
      fun.(String.to_charlist(path))
    end
  end

  defp append(file, data, sync \\ false), do: {:ok, :ok} = @fix.append(file, data, sync)

  defp read(file) do
    {:ok, contents} = @fix.read(file)
    contents
  end

  # Only this sync fails.
  defp failed_sync(file) do
    policy = @disk.policy()
    :ok = @disk.set_policy(%{policy | error_p: 1.0})
    {:error, :eio} = @fix.sync(file)
    :ok = @disk.set_policy(policy)
  end

  defp after_crash(file) do
    :ok = @disk.crash(node())
    read(file)
  end

  describe "a failed sync under the drop policy" do
    test "loses data at the end of the file, also after a successful sync", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        assert :ok = @fix.sync(f)
        assert read(f) == "one.two."
        assert %{syncs_dropped: 1, syncs_incomplete: 1} = @disk.stats()
        assert after_crash(f) == "one."
      end)
    end

    test "loses the data without a later sync", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        assert after_crash(f) == "one."
        # The crash decided the contents. They are durable now.
        assert after_crash(f) == "one."
      end)
    end

    test "leaves zeros under later data that was synced", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        append(f, "three", true)
        assert read(f) == "one.two.three"
        assert after_crash(f) == "one." <> <<0::32>> <> "three"
      end)
    end

    test "leaves the old bytes of data that was overwritten", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "abcdef", true)
        :ok = @fix.patch(f, 2, "XY")
        failed_sync(f)
        append(f, "!", true)
        assert read(f) == "abXYef!"
        assert after_crash(f) == "abcdef!"
      end)
    end

    test "stores the bytes that are written again", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        :ok = @fix.patch(f, 4, "tw")
        :ok = @fix.write_at(f, 6, "o.")
        assert :ok = @fix.sync(f)
        assert %{syncs_incomplete: 0} = @disk.stats()
        assert after_crash(f) == "one.two."
      end)
    end

    test "loses only the bytes that are not written again", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "012345")
        failed_sync(f)
        :ok = @fix.patch(f, 2, "23")
        assert :ok = @fix.sync(f)
        assert after_crash(f) == <<0, 0, "23">>
      end)
    end

    test "does not affect a copy in a new file", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        :ok = @fix.replace(f, read(f), :all)
        append(f, "three", true)
        assert %{syncs_incomplete: 0} = @disk.stats()
        assert after_crash(f) == "one.two.three"
      end)
    end

    test "follows the file through a rename", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        :ok = @fix.move(f, f ++ ~c".new", true)
        assert :ok = @fix.sync(f ++ ~c".new")
        assert after_crash(f ++ ~c".new") == "one."
      end)
    end

    test "follows the file when a crash undoes the rename", %{dir: dir} do
      results =
        each_seed(dir, fn f ->
          append(f, "one.", true)
          append(f, "two.")
          failed_sync(f)
          :ok = @fix.move(f, f ++ ~c".new", false)
          :ok = @disk.crash(node())
          [left] = Enum.filter([f, f ++ ~c".new"], &File.exists?/1)
          assert read(left) == "one."
          left == f
        end)

      assert Enum.sort(Enum.uniq(results)) == [false, true]
    end

    test "drops nothing if the file did not change", %{dir: dir} do
      each_seed(dir, fn f ->
        append(f, "one.", true)
        failed_sync(f)
        append(f, "two.", true)
        assert %{syncs_dropped: 0, syncs_incomplete: 0} = @disk.stats()
        assert after_crash(f) == "one.two."
      end)
    end

    test "drops nothing that a barrier recorded", %{dir: dir} do
      each_seed(dir, %{failed_sync: :drop, sync: :barrier}, fn f ->
        append(f, "one.", true)
        failed_sync(f)
        assert %{syncs_dropped: 0} = @disk.stats()
        assert :ok = @fix.sync(f)
        :ok = @disk.flush()
        assert after_crash(f) == "one."
      end)
    end

    test "loses the data that a barrier and a flush cover", %{dir: dir} do
      each_seed(dir, %{failed_sync: :drop, sync: :barrier}, fn f ->
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        append(f, "three", true)
        :ok = @disk.flush()
        assert read(f) == "one.two.three"
        assert after_crash(f) == "one." <> <<0::32>> <> "three"
      end)
    end
  end

  describe "the keep policy" do
    test "is the default, and a later sync makes the data durable", %{dir: dir} do
      each_seed(dir, %{}, fn f ->
        assert %{failed_sync: :keep} = @disk.policy()
        append(f, "one.", true)
        append(f, "two.")
        failed_sync(f)
        assert :ok = @fix.sync(f)
        assert %{syncs_dropped: 0} = @disk.stats()
        assert after_crash(f) == "one.two."
      end)
    end

    test "an unknown value is refused" do
      assert_raise ErlangError, fn -> @disk.start(%{policy: %{failed_sync: :lose}}) end
    end
  end

  # The model holds the bytes on the disk, and for each byte that a reader sees
  # its value and its state: `:clean`, `:dirty` or `:dropped`. The last operation
  # is a successful sync, so a crash has nothing to decide, and the file must
  # hold exactly the bytes on the disk.
  describe "a random sequence" do
    for sync <- [:durable, :barrier] do
      test "leaves what the model predicts, with sync: #{sync}", %{dir: dir} do
        policy = %{failed_sync: :drop, sync: unquote(sync)}

        dropped =
          each_seed(dir, policy, 1..2000, fn f ->
            :rand.seed(:exsss, {1, 2, :erlang.phash2(f)})

            {disk, cache} =
              Enum.reduce(1..12, {[], []}, fn _, model -> step(f, model) end)

            assert read(f) == for({byte, _} <- cache, into: "", do: <<byte>>)
            :ok = @fix.sync(f)
            {disk, _} = synced(disk, cache)
            :ok = @disk.flush()
            incomplete = @disk.stats().syncs_incomplete
            assert after_crash(f) == :erlang.list_to_binary(disk)
            incomplete
          end)

        assert Enum.count(dropped, &(&1 > 0)) > 500
      end
    end
  end

  defp step(f, {disk, cache}) do
    size = length(cache)

    case :rand.uniform(6) do
      1 ->
        data = data()
        append(f, data)
        {disk, cache ++ dirty(data)}

      2 ->
        at = :rand.uniform(size + 1) - 1
        data = data()
        :ok = @fix.patch(f, at, data)
        {disk, Enum.take(cache, at) ++ dirty(data) ++ Enum.drop(cache, at + byte_size(data))}

      3 ->
        to = :rand.uniform(size + 1) - 1
        :ok = @fix.cut(f, to)
        {disk, Enum.take(cache, to)}

      4 ->
        :ok = @fix.sync(f)
        synced(disk, cache)

      _ ->
        failed_sync(f)

        {disk,
         for {byte, state} <- cache do
           {byte, if(state == :dirty, do: :dropped, else: state)}
         end}
    end
  end

  # Few distinct bytes, so that a write often stores the byte that is there.
  defp data, do: for(_ <- 1..:rand.uniform(4), into: "", do: <<Enum.random(~c"ab")>>)

  defp dirty(data), do: for(<<byte <- data>>, do: {byte, :dirty})

  defp synced(disk, cache) do
    old = length(disk)

    {stored, _} =
      cache
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.drop_while(fn {{_, state}, at} -> state == :dropped and at >= old end)
      |> Enum.reverse()
      |> Enum.map_reduce(nil, fn
        {{_, :dropped}, at}, acc -> {Enum.at(disk, at, 0), acc}
        {{byte, _}, _}, acc -> {byte, acc}
      end)

    {stored,
     for {byte, state} <- cache do
       {byte, if(state == :dropped, do: :dropped, else: :clean)}
     end}
  end
end
