defmodule Atanor.Cluster.ReshardTest do
  @moduledoc """
  Multi-node cluster tests for online partition resharding (`n -> 2n`, design §4.2):
  concurrent acknowledged writes with zero lost or duplicated writes, pending
  `@jobs` and `set_alarm` re-keying with zero orphaned or duplicated fires, and
  fault injection (killing the coordinator node mid-reshard and partitioning the
  store mid-reshard).
  """
  use ExUnit.Case, async: false

  import Atanor.Test.ClusterCase

  alias Atanor.{Partition, Registry, Store}
  alias Atanor.Sweeps.Reshard
  alias Atanor.Test.{Await, Manifests, ReshardWorker}
  alias AtanorTestkit.Cluster

  @moduletag :cluster
  @moduletag timeout: 300_000

  @names [:n1, :n2, :n3]
  @operator "cluster-reshard-secret"

  defp start_reshard_cluster do
    manifest =
      Manifests.partitioned("r", 2,
        module: ReshardWorker,
        cells: %{"events" => ReshardWorker.migrations()},
        jobs: true,
        alarms: true
      )

    start_cluster(
      names: @names,
      ttl_ms: 2_000,
      skew_margin_ms: 300,
      workers: [manifest],
      atanor: [
        admin: [token: @operator, port: 0],
        poll_interval_ms: 200,
        sweeps: [poll_ms: 200],
        alarms: [tick_ms: 100, timeout_ms: 1_000, max_attempts: 5],
        jobs: [
          claim_ms: 2_000,
          timeout_ms: 1_000,
          backoff_ms: 100,
          max_backoff_ms: 100,
          concurrency: 8,
          worker_concurrency: 8,
          cell_concurrency: 1
        ]
      ]
    )
  end

  defp admin_post(cluster, via, path, body) do
    {:ok, port} = Cluster.call(cluster, via, Atanor, :admin_port, [Cluster.instance(cluster)])

    Req.post!("http://127.0.0.1:#{port}" <> path,
      headers: [{"authorization", "Bearer " <> @operator}],
      json: body,
      retry: false
    )
  end

  defp admin_get(cluster, via, path) do
    {:ok, port} = Cluster.call(cluster, via, Atanor, :admin_port, [Cluster.instance(cluster)])

    Req.get!("http://127.0.0.1:#{port}" <> path,
      headers: [{"authorization", "Bearer " <> @operator}],
      retry: false
    )
  end

  defp post_row(cluster, via, pk, n) do
    request(cluster, via, :post, "/p/#{pk}", body: Integer.to_string(n))
  end

  defp schedule_job(cluster, via, pk, payload, at_ms) do
    {:ok, %{status: 200}} =
      request(cluster, via, :post, "/job/#{pk}",
        body: Jason.encode!(%{payload: payload, scheduled_at_ms: at_ms}),
        headers: [{"content-type", "application/json"}]
      )
  end

  defp schedule_alarm(cluster, via, pk, payload, at_ms) do
    {:ok, %{status: 200}} =
      request(cluster, via, :post, "/alarm/#{pk}",
        body: Jason.encode!(%{payload: payload, at_ms: at_ms}),
        headers: [{"content-type", "application/json"}]
      )
  end

  defp all_shards(cluster, via) do
    Await.until(
      fn ->
        case request(cluster, via, :get, "/all") do
          {:ok, %{status: 200, body: body}} -> Jason.decode!(body)
          _ -> nil
        end
      end,
      15_000
    )
  end

  # Pick 4 partition keys: one for each target shard 0..3 under n=4 (so 2 land in epoch-0 shard 0, 2 in shard 1).
  defp four_shard_keys do
    for target <- 0..3 do
      Enum.find_value(1..200, fn i ->
        pk = "pk-#{i}"
        if Partition.index(pk, 4) == target, do: pk
      end)
    end
  end

  defp assert_all_nodes_at(cluster, nodes, epoch, partitions) do
    for n <- nodes do
      Await.until(
        fn ->
          Cluster.call(cluster, n, Registry, :partition_layout, [Cluster.instance(cluster), "events"]) ==
            {:ok, %{epoch: epoch, partitions: partitions}}
        end,
        15_000
      )
    end
  end

  defp assert_exact_shard_placement(shards, expected_writes, epoch, partitions) do
    assert length(shards) == partitions
    actual = Enum.flat_map(shards, fn s -> Enum.map(s["log"], fn [pk, n] -> {pk, n} end) end)
    assert Enum.sort(actual) == Enum.sort(expected_writes)

    for shard <- shards do
      {:ok, {"stream", idx, ^epoch}} = Partition.split_epoch(shard["cell"])

      for [pk, _n] <- shard["log"] do
        assert Partition.index(pk, partitions) == idx,
               "row #{pk} found in shard #{shard["cell"]} instead of index #{Partition.index(pk, partitions)}"
      end
    end
  end

  defp await_jobs_and_alarms(cluster, via, expected_jobs, expected_alarms) do
    Await.until(
      fn ->
        %{"shards" => shards} = all_shards(cluster, via)
        jobs = Enum.flat_map(shards, fn s -> Enum.map(s["job_runs"], fn [_id, p] -> p end) end)
        alarms = Enum.flat_map(shards, & &1["alarm_runs"])
        length(jobs) == length(expected_jobs) and length(alarms) == length(expected_alarms)
      end,
      25_000
    )

    %{"shards" => shards} = all_shards(cluster, via)
    jobs = Enum.flat_map(shards, fn s -> Enum.map(s["job_runs"], fn [_id, p] -> p end) end)
    alarms = Enum.flat_map(shards, & &1["alarm_runs"])

    # Exact multiset match: zero orphaned, zero duplicated.
    assert Enum.sort(jobs) == Enum.sort(expected_jobs)
    assert Enum.sort(alarms) == Enum.sort(expected_alarms)

    # Verify each job and alarm ran on its exact owning epoch-1 shard (payload == pk).
    for shard <- shards do
      {:ok, {"stream", idx, 1}} = Partition.split_epoch(shard["cell"])

      for [_id, pk] <- shard["job_runs"], do: assert(Partition.index(pk, 4) == idx)
      for pk <- shard["alarm_runs"], do: assert(Partition.index(pk, 4) == idx)
    end

    # Zero leftover epoch-0 alarm index entries in the store.
    {:ok, handle} = Cluster.call(cluster, via, Store, :handle, [Cluster.instance(cluster)])
    {:ok, {:ok, alarm_keys, _}} = Cluster.call(cluster, via, Store, :list, [handle, "alarms/"])
    refute Enum.any?(alarm_keys, &String.contains?(&1, "events.0.stream"))
    refute Enum.any?(alarm_keys, &String.contains?(&1, "events.1.stream"))
  end

  test "online reshard 2 -> 4 under concurrent writes conserves every write, pending job, and alarm" do
    cluster = start_reshard_cluster()
    [k0, k1, k2, k3] = keys = four_shard_keys()

    # Seed initial writes across both epoch-0 shards through different cluster nodes.
    seeded =
      for {pk, seq} <- Enum.with_index(keys, 1) do
        via = Enum.at(@names, rem(seq, 3))
        assert {:ok, %{status: 200}} = post_row(cluster, via, pk, seq)
        {pk, seq}
      end

    # Schedule pending jobs (4 total, one per target shard) and alarms (2 total, one per source shard)
    # far enough ahead that they fire AFTER the reshard completes.
    due_at = System.os_time(:millisecond) + 1_800

    for {pk, i} <- Enum.with_index(keys) do
      schedule_job(cluster, Enum.at(@names, rem(i, 3)), pk, pk, due_at)
    end

    # One alarm per epoch-0 shard (Atanor supports one alarm per worker per cell):
    # k2 lives in epoch-0 shard 0 and moves to epoch-1 shard 2; k3 lives in epoch-0 shard 1 and moves to epoch-1 shard 3.
    schedule_alarm(cluster, :n1, k2, k2, due_at)
    schedule_alarm(cluster, :n2, k3, k3, due_at)

    # Start concurrent writers hitting all 3 nodes during the entire reshard.
    stop_ref = :atomics.new(1, signed: false)

    writer =
      Task.async(fn ->
        Stream.iterate(100, &(&1 + 1))
        |> Enum.reduce_while({[], 0}, fn seq, {acked, fenced_count} ->
          if :atomics.get(stop_ref, 1) == 1 do
            {:halt, {acked, fenced_count}}
          else
            pk = Enum.at(keys, rem(seq, 4))
            via = Enum.at(@names, rem(seq, 3))

            case post_row(cluster, via, pk, seq) do
              {:ok, %{status: 200}} ->
                {:cont, {[{pk, seq} | acked], fenced_count}}

              {:ok, %{status: 503, body: body}} ->
                assert Jason.decode!(body)["reason"] in ["fenced", "owner_unreachable", "draining"]
                {:cont, {acked, fenced_count + 1}}

              {:ok, other} ->
                flunk("unexpected write status during reshard: #{inspect(other)}")

              {:error, _} ->
                {:cont, {acked, fenced_count}}
            end
          end
        end)
      end)

    # Trigger reshard via Admin API on :n1.
    resp =
      admin_post(cluster, :n1, "/partitions/events/reshard", %{
        prune: [%{table: "log", key_column: "pk"}],
        job_key: "payload",
        alarm_key: "payload"
      })

    assert resp.status == 202
    reshard_id = resp.body["id"]

    # Wait until reshard completes.
    Await.until(
      fn ->
        r = admin_get(cluster, :n2, "/reshards/#{reshard_id}")
        r.status == 200 and r.body["state"] == "done"
      end,
      30_000
    )

    # Keep writing a bit after flip to prove post-flip writes succeed on epoch 1.
    Await.until(
      fn ->
        match?({:ok, %{status: 200}}, post_row(cluster, :n3, k0, 9999))
      end,
      10_000
    )

    :atomics.put(stop_ref, 1, 1)
    {concurrent_acked, _fenced_count} = Task.await(writer, 15_000)

    assert_all_nodes_at(cluster, @names, 1, 4)

    expected_writes = seeded ++ [{k0, 9999}] ++ concurrent_acked
    %{"partitions" => 4, "shards" => shards} = all_shards(cluster, :n1)
    assert_exact_shard_placement(shards, expected_writes, 1, 4)

    # Verify post-reshard reads from every node see all acknowledged writes for every key.
    by_pk = Enum.group_by(expected_writes, &elem(&1, 0), &elem(&1, 1))

    for pk <- keys, via <- @names do
      {:ok, %{status: 200, body: body}} = request(cluster, via, :get, "/p/#{pk}")
      %{"rows" => rows, "cell" => cell_key} = Jason.decode!(body)
      assert cell_key == Partition.key("stream", Partition.index(pk, 4), 1)
      assert Enum.sort(rows) == Enum.sort(Map.fetch!(by_pk, pk))
    end

    await_jobs_and_alarms(cluster, :n2, [k0, k1, k2, k3], [k2, k3])
  end

  test "killing the coordinator node mid-reshard resumes cleanly on surviving nodes with full conservation" do
    cluster = start_reshard_cluster()
    [k0, k1, k2, k3] = keys = four_shard_keys()

    seeded =
      for {pk, seq} <- Enum.with_index(keys, 1) do
        assert {:ok, %{status: 200}} = post_row(cluster, Enum.at(@names, rem(seq, 3)), pk, seq)
        {pk, seq}
      end

    due_at = System.os_time(:millisecond) + 3_000

    for pk <- keys, do: schedule_job(cluster, :n2, pk, pk, due_at)
    schedule_alarm(cluster, :n2, k2, k2, due_at)
    schedule_alarm(cluster, :n3, k3, k3, due_at)

    # Pause :n1 right after it checkpoints the first shard so we can kill it mid-Phase-2 deterministically.
    handler_id = {:reshard_kill_gate, System.unique_integer([:positive])}
    {:ok, :ok} = Cluster.call(cluster, :n1, ReshardWorker, :attach_shard_gate, [handler_id, self()])

    {:ok, {:ok, record}} =
      Cluster.call(cluster, :n1, Reshard, :start, [
        Cluster.instance(cluster),
        "events",
        [
          prune: [%{table: "log", key_column: "pk"}],
          job_key: :payload,
          alarm_key: :payload,
          lease_ms: 1_500
        ]
      ])

    reshard_id = record["id"]

    # Wait until shard 0 is checkpointed on :n1, then kill :n1 mid-reshard!
    assert_receive {:reshard_shard_gate, _gate_pid, %{id: ^reshard_id}}, 15_000
    :ok = Cluster.kill(cluster, :n1)

    # A surviving node (:n2 or :n3) automatically resumes via Sweeps.Manager once :n1's lease expires / detector marks it down.
    Await.until(
      fn ->
        case Cluster.call(cluster, :n2, Reshard, :get, [Cluster.instance(cluster), reshard_id]) do
          {:ok, {:ok, %{"state" => "done", "summary" => %{"conserved" => true}}}} -> true
          _ -> false
        end
      end,
      30_000
    )

    assert_all_nodes_at(cluster, [:n2, :n3], 1, 4)

    # Restart :n1 and confirm it boots directly into epoch 1 (4 partitions).
    :ok = Cluster.restart(cluster, :n1)
    assert_all_nodes_at(cluster, @names, 1, 4)

    # Post-reshard write through restarted :n1 lands in epoch 1.
    assert {:ok, %{status: 200}} = post_row(cluster, :n1, k1, 777)

    %{"partitions" => 4, "shards" => shards} = all_shards(cluster, :n2)
    assert_exact_shard_placement(shards, seeded ++ [{k1, 777}], 1, 4)
    await_jobs_and_alarms(cluster, :n3, [k0, k1, k2, k3], [k2, k3])
  end

  test "partitioning the store mid-reshard preserves the fence and completes cleanly once healed" do
    cluster = start_reshard_cluster()
    [k0, k1, k2, k3] = keys = four_shard_keys()

    seeded =
      for {pk, seq} <- Enum.with_index(keys, 1) do
        assert {:ok, %{status: 200}} = post_row(cluster, Enum.at(@names, rem(seq, 3)), pk, seq)
        {pk, seq}
      end

    due_at = System.os_time(:millisecond) + 3_000

    for pk <- keys, do: schedule_job(cluster, :n1, pk, pk, due_at)
    schedule_alarm(cluster, :n1, k0, k0, due_at)
    schedule_alarm(cluster, :n3, k1, k1, due_at)

    handler_id = {:reshard_store_gate, System.unique_integer([:positive])}
    {:ok, :ok} = Cluster.call(cluster, :n1, ReshardWorker, :attach_shard_gate, [handler_id, self()])

    {:ok, {:ok, record}} =
      Cluster.call(cluster, :n1, Reshard, :start, [
        Cluster.instance(cluster),
        "events",
        [
          prune: [%{table: "log", key_column: "pk"}],
          job_key: :payload,
          alarm_key: :payload,
          retry_ms: 100,
          lease_ms: 2_000
        ]
      ])

    reshard_id = record["id"]

    # Wait until shard 0 is checkpointed, then partition ALL nodes from the store and release the gate!
    assert_receive {:reshard_shard_gate, gate_pid, %{id: ^reshard_id}}, 15_000
    for n <- @names, do: :ok = Cluster.partition_store(cluster, n)
    send(gate_pid, :proceed)

    # While partitioned, the fence stays active on every node and writes are refused with 503.
    assert {:ok, true} ==
             Cluster.call(cluster, :n2, Atanor.Cell, :partition_fenced?, [
               Cluster.instance(cluster),
               {"events", "0.stream"}
             ])

    {:ok, %{status: 503, body: fenced_body}} = post_row(cluster, :n2, k0, 888)
    assert Jason.decode!(fenced_body)["reason"] in ["fenced", "store_unavailable"]

    # Heal the store across all nodes; the coordinator retries and completes the reshard automatically.
    for n <- @names, do: :ok = Cluster.heal_store(cluster, n)

    Await.until(
      fn ->
        case Cluster.call(cluster, :n1, Reshard, :get, [Cluster.instance(cluster), reshard_id]) do
          {:ok, {:ok, %{"state" => "done", "summary" => %{"conserved" => true}}}} -> true
          _ -> false
        end
      end,
      30_000
    )

    assert_all_nodes_at(cluster, @names, 1, 4)

    # Post-heal write succeeds on epoch 1.
    assert {:ok, %{status: 200}} = post_row(cluster, :n3, k2, 555)

    %{"partitions" => 4, "shards" => shards} = all_shards(cluster, :n1)
    assert_exact_shard_placement(shards, seeded ++ [{k2, 555}], 1, 4)
    await_jobs_and_alarms(cluster, :n2, [k0, k1, k2, k3], [k0, k1])
  end
end
