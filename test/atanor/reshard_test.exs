defmodule Atanor.ReshardTest do
  @moduledoc "Single-node online partition resharding: API, pruning, re-keying, fencing, Admin API, and CLI."
  use ExUnit.Case, async: true

  import Atanor.Test.Await

  alias Atanor.{Cell, CLI, Deployments, Env, Partition, Registry}
  alias Atanor.Partition.Meta, as: PartitionMeta
  alias Atanor.Sweeps.Reshard
  alias Atanor.Test.{Manifests, ReshardWorker}
  alias AtanorTestkit.Node

  @operator "reshard-operator-secret"
  @plain [[1, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"]]

  defp start(partitions, opts \\ []) do
    manifest =
      Manifests.partitioned(
        "r",
        partitions,
        module: ReshardWorker,
        cells: %{"events" => ReshardWorker.migrations(), "plain" => @plain},
        jobs: true,
        alarms: true
      )

    alarms = Keyword.get(opts, :alarms, tick_ms: 50, timeout_ms: 1_000, max_attempts: 3)

    node =
      Node.start(
        workers: [manifest],
        admin: [token: @operator, port: 0],
        alarms: alarms
      )

    on_exit(fn -> Node.stop(node) end)
    node
  end

  defp admin_url(node), do: "http://127.0.0.1:#{Atanor.admin_port(node.name)}"

  defp admin_req(node, method, path, opts \\ []) do
    token = Keyword.get(opts, :token, @operator)
    headers = if token, do: [{"authorization", "Bearer " <> token}], else: []

    Req.request!(
      [
        method: method,
        url: admin_url(node) <> path,
        headers: headers,
        retry: false
      ] ++ Keyword.drop(opts, [:token])
    )
  end

  defp env(node) do
    {:ok, deployment} = Registry.deployment(node.name, "r")
    Env.new(node.name, deployment)
  end

  describe "Reshard lifecycle & pruning" do
    test "doubles 2 -> 4 -> 8 with table pruning, empty shards, and manifest deploy compatibility" do
      node = start(2)
      e = env(node)

      # Write keys that land across both epoch-0 shards and split across all 4 epoch-1 shards.
      keys = for i <- 1..20, do: "user-#{i}"

      for {pk, i} <- Enum.with_index(keys, 1) do
        assert %{status: 200} = Req.post!(node.url <> "/p/#{pk}", body: Integer.to_string(i), retry: false)
      end

      assert {:ok, record} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}],
                 sync: true
               )

      assert record["state"] == "done"
      assert record["phase"] == "done"
      assert record["from_epoch"] == 0
      assert record["to_epoch"] == 1
      assert record["from_partitions"] == 2
      assert record["to_partitions"] == 4
      assert record["summary"]["conserved"] == true
      assert record["summary"]["rows_before"] == %{"log" => 20}
      assert record["summary"]["rows_after"] == %{"log" => 20}

      # Active layout is now epoch 1 with 4 partitions.
      assert %{epoch: 1, partitions: 4} == Registry.partition_layout(node.name, "events")
      assert Registry.partitions(node.name, "events") == 4

      # Every key reads back from its epoch-1 shard, and every shard only holds its own keys.
      for {pk, i} <- Enum.with_index(keys, 1) do
        expected_key = Partition.key("stream", Partition.index(pk, 4), 1)

        assert %{status: 200, body: %{"cell" => ^expected_key, "rows" => [^i]}} =
                 Req.get!(node.url <> "/p/#{pk}", retry: false)
      end

      %{status: 200, body: %{"partitions" => 4, "shards" => shards}} = Req.get!(node.url <> "/all", retry: false)
      all_rows = Enum.flat_map(shards, & &1["log"])
      assert length(all_rows) == 20

      for shard <- shards do
        {:ok, {"stream", idx, 1}} = Partition.split_epoch(shard["cell"])
        for [pk, _n] <- shard["log"], do: assert(Partition.index(pk, 4) == idx)
      end

      # Stale epoch-0 physical keys are refused with retryable :fenced, not silently written.
      assert {:error, {:unavailable, :fenced}} = Env.execute(e, {"events", "0.stream"}, "SELECT 1")
      assert {:error, {:partition_required, "events"}} = Env.execute(e, {"events", "stream"}, "SELECT 1")

      # Second reshard: 4 -> 8 (epoch 1 -> epoch 2).
      assert {:ok, r2} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}],
                 sync: true
               )

      assert r2["state"] == "done"
      assert r2["from_epoch"] == 1
      assert r2["to_epoch"] == 2
      assert r2["to_partitions"] == 8
      assert r2["summary"]["conserved"] == true
      assert %{epoch: 2, partitions: 8} == Registry.partition_layout(node.name, "events")

      for {pk, i} <- Enum.with_index(keys, 1) do
        expected_key = Partition.key("stream", Partition.index(pk, 8), 2)

        assert %{status: 200, body: %{"cell" => ^expected_key, "rows" => [^i]}} =
                 Req.get!(node.url <> "/p/#{pk}", retry: false)
      end

      # Deploying a new package with either the original manifest count (2) or active count (8) succeeds,
      # while an unrelated count (5) is refused with :partitions_changed.
      pkg8 =
        Manifests.package(
          Manifests.partitioned("r", 8,
            module: ReshardWorker,
            cells: %{"events" => ReshardWorker.migrations(), "plain" => @plain},
            jobs: true,
            alarms: true
          )
        )

      {:ok, id8} = Deployments.publish(node.name, pkg8)
      assert {:ok, _} = Deployments.activate(node.name, "r", id8)

      pkg5 =
        Manifests.package(
          Manifests.partitioned("r", 5,
            module: ReshardWorker,
            cells: %{"events" => ReshardWorker.migrations(), "plain" => @plain},
            jobs: true,
            alarms: true
          )
        )

      {:ok, id5} = Deployments.publish(node.name, pkg5)
      assert {:error, {:partitions_changed, "events", 8, 5}} = Deployments.activate(node.name, "r", id5)
    end

    test "re-keys jobs, crons, user alarms, and supports prune_fun and json key extractors" do
      node = start(2)
      due = System.os_time(:millisecond) + 1_500

      # Write one row and schedule a job (JSON payload with pk) and a user alarm (payload = pk).
      pk_a = Enum.find(1..50, &(Partition.index("k-#{&1}", 4) == 0)) |> then(&"k-#{&1}")
      pk_b = Enum.find(1..50, &(Partition.index("k-#{&1}", 4) == 2)) |> then(&"k-#{&1}")
      assert Partition.index(pk_a, 2) == 0
      assert Partition.index(pk_b, 2) == 0

      assert %{status: 200} = Req.post!(node.url <> "/p/#{pk_a}", body: "10", retry: false)
      assert %{status: 200} = Req.post!(node.url <> "/p/#{pk_b}", body: "20", retry: false)

      assert %{status: 200} =
               Req.post!(node.url <> "/job/#{pk_a}",
                 json: %{payload: Jason.encode!(%{"pk" => pk_a}), scheduled_at_ms: due},
                 retry: false
               )

      assert %{status: 200} =
               Req.post!(node.url <> "/job/#{pk_b}",
                 json: %{payload: Jason.encode!(%{"pk" => pk_b}), scheduled_at_ms: due},
                 retry: false
               )

      assert %{status: 200} =
               Req.post!(node.url <> "/alarm/#{pk_b}",
                 json: %{payload: pk_b, at_ms: due},
                 retry: false
               )

      parent = self()

      assert {:ok, record} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}],
                 prune_fun: fn _tx, meta ->
                   send(parent, {:pruned, meta.cell_id, meta.target_index})
                   :ok
                 end,
                 job_key: {:json, "pk"},
                 alarm_key: :payload,
                 sync: true
               )

      assert record["state"] == "done"
      assert record["summary"]["conserved"] == true
      assert record["summary"]["jobs_before"] == 2
      assert record["summary"]["jobs_after"] == 2
      assert record["summary"]["alarms_before"] == 1
      assert record["summary"]["alarms_after"] == 1

      assert_received {:pruned, "events.e1-p0.stream", 0}
      assert_received {:pruned, "events.e1-p2.stream", 2}

      # Wait for both jobs and the alarm to fire on their exact owning epoch-1 target shards.
      until(
        fn ->
          %{status: 200, body: %{"shards" => shards}} = Req.get!(node.url <> "/all", retry: false)
          by_cell = Map.new(shards, &{&1["cell"], &1})

          length(by_cell["e1-p0.stream"]["job_runs"]) == 1 and
            length(by_cell["e1-p2.stream"]["job_runs"]) == 1 and
            by_cell["e1-p2.stream"]["alarm_runs"] == [pk_b] and
            by_cell["e1-p0.stream"]["alarm_runs"] == []
        end,
        15_000
      )

      # Verify zero leftover epoch-0 alarm index entries in store.
      {:ok, keys, _} = Atanor.Store.list(node.name, "alarms/", nil, 1_000)
      refute Enum.any?(keys, &String.contains?(&1, "events.0.stream"))
    end

    test "Alarms.run skips write-fenced shards mid-reshard without leaking lease index keys" do
      node = start(2, alarms: [tick_ms: 60_000, timeout_ms: 1_000, max_attempts: 3])
      due = System.os_time(:millisecond) - 10

      pk_a = Enum.find(1..50, &(Partition.index("k-#{&1}", 4) == 0)) |> then(&"k-#{&1}")
      pk_b = Enum.find(1..50, &(Partition.index("k-#{&1}", 4) == 2)) |> then(&"k-#{&1}")

      assert %{status: 200} =
               Req.post!(node.url <> "/job/#{pk_a}",
                 json: %{payload: Jason.encode!(%{"pk" => pk_a}), scheduled_at_ms: due},
                 retry: false
               )

      assert %{status: 200} =
               Req.post!(node.url <> "/alarm/#{pk_b}",
                 json: %{payload: pk_b, at_ms: due},
                 retry: false
               )

      handler_id = "reshard-alarm-fence-#{System.unique_integer([:positive])}"
      :ok = ReshardWorker.attach_shard_gate(handler_id, self())
      on_exit(fn -> :telemetry.detach(handler_id) end)

      task =
        Task.async(fn ->
          Reshard.start(node.name, "events",
            job_key: {:json, "pk"},
            alarm_key: :payload,
            sync: true
          )
        end)

      assert_receive {:reshard_shard_gate, gate_pid, %{source: "events.0.stream"}}, 10_000

      # Shard 0 is write-fenced while due alarms exist in alarms/: scanning must skip without writing lease keys.
      {:ok, keys_before, _} = Atanor.Store.list(node.name, "alarms/", nil, 1_000)
      assert Atanor.Alarms.run(node.name, fn _ -> true end) == 0
      {:ok, keys_after, _} = Atanor.Store.list(node.name, "alarms/", nil, 1_000)

      src_before = Enum.filter(keys_before, &String.contains?(&1, "events.0.stream"))
      src_after = Enum.filter(keys_after, &String.contains?(&1, "events.0.stream"))
      assert src_after == src_before

      send(gate_pid, :proceed)
      assert {:ok, %{"state" => "done"}} = Task.await(task, 15_000)

      {:ok, keys_done, _} = Atanor.Store.list(node.name, "alarms/", nil, 1_000)
      refute Enum.any?(keys_done, &String.contains?(&1, "events.0.stream"))

      # Re-keyed epoch-1 alarms and jobs now fire cleanly on scan.
      assert Atanor.Alarms.run(node.name, fn _ -> true end) >= 2

      until(
        fn ->
          %{status: 200, body: %{"shards" => shards}} = Req.get!(node.url <> "/all", retry: false)
          by_cell = Map.new(shards, &{&1["cell"], &1})

          length(by_cell["e1-p0.stream"]["job_runs"]) == 1 and
            by_cell["e1-p2.stream"]["alarm_runs"] == [pk_b]
        end,
        10_000
      )
    end

    test "handles empty namespace, max_partitions_exceeded, validation errors, fencing, and cancel" do
      node = start(2)

      # Empty namespace (zero cells) still flips cleanly.
      assert {:ok, r} = Reshard.start(node.name, "events", sync: true)
      assert r["state"] == "done"
      assert r["summary"]["source_shards"] == 0
      assert {:ok, ^r} = Reshard.resume(node.name, r["id"])
      assert {:error, :invalid_state} = Reshard.cancel(node.name, r["id"])

      # Validation errors.
      assert {:error, :invalid_namespace} = Reshard.start(node.name, "BAD!")
      assert {:error, :not_partitioned} = Reshard.start(node.name, "plain")
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", unknown: 1)

      assert {:error, {:invalid, _}} =
               Reshard.start(node.name, "events", prune: [%{table: "bad;sql", key_column: "pk"}])

      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", job_key: :invalid)
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", timeout_ms: 0)
      assert {:error, :not_found} = Reshard.get(node.name, "rs-000000000000")
      assert {:error, :not_found} = Reshard.get(node.name, "bad-id")

      # Max partitions exceeded (1024 cannot double to 2048).
      node_max = start(Partition.max_partitions())
      assert {:error, {:max_partitions_exceeded, "events", 1024, 2048}} = Reshard.start(node_max.name, "events")
    end

    test "write fencing rejects writes and alarms on fenced shards and cancel lifts the fence" do
      node = start(2)
      e = env(node)

      # Manually install a fence via PartitionMeta to test direct fencing + cancel cleanly.
      meta = %{
        PartitionMeta.initial("events", 2, System.os_time(:millisecond))
        | fenced_epoch: 0,
          fenced_shards: [0, 1],
          pending: %{reshard_id: "rs-abcdef123456", to_epoch: 1, to_partitions: 4}
      }

      {:ok, _} = PartitionMeta.put(node.name, meta, :if_none_match)
      :ok = PartitionMeta.broadcast(node.name, meta)

      assert Cell.partition_fenced?(node.name, {"events", "0.stream"})
      assert {:error, {:unavailable, :fenced}} = Env.execute(e, {"events", "0.stream"}, "SELECT 1")

      assert {:error, {:unavailable, :fenced}} =
               Env.set_alarm(e, {"events", "0.stream"}, System.os_time(:millisecond) + 60_000, "x")

      # Pending epoch keys also return non-permanent :fenced (never :partition_required).
      assert {:error, {:unavailable, :fenced}} = Cell.partitioned(node.name, {"events", "e1-p0.stream"})

      # HTTP write request gets 503 with reason "fenced" and Retry-After header.
      resp = Req.post!(node.url <> "/p/alice", body: "1", retry: false)
      assert resp.status == 503
      assert resp.body == %{"error" => "unavailable", "reason" => "fenced"}
      assert Req.Response.get_header(resp, "retry-after") != []

      # Persist a running reshard record and cancel it -> fence lifts and writes succeed again.
      rec = %{
        "id" => "rs-abcdef123456",
        "namespace" => "events",
        "state" => "running",
        "phase" => "prepare",
        "from_epoch" => 0,
        "from_partitions" => 2,
        "to_epoch" => 1,
        "to_partitions" => 4,
        "driver" => "other@node",
        "lease_until_ms" => System.os_time(:millisecond) + 60_000,
        "created_at_ms" => System.os_time(:millisecond),
        "updated_at_ms" => System.os_time(:millisecond)
      }

      {:ok, _} = Atanor.Store.put(node.name, "reshards/rs-abcdef123456", Jason.encode!(rec), :if_none_match)
      assert {:ok, %{"state" => "cancelled"}} = Reshard.cancel(node.name, "rs-abcdef123456")
      assert {:ok, %{"state" => "cancelled"}} = Reshard.cancel(node.name, "rs-abcdef123456")
      assert {:error, :invalid_state} = Reshard.resume(node.name, "rs-abcdef123456")

      refute Cell.partition_fenced?(node.name, {"events", "0.stream"})
      assert %{status: 200} = Req.post!(node.url <> "/p/alice", body: "1", retry: false)
    end
  end

  describe "Admin API & CLI" do
    @describetag :tmp_dir

    test "Admin API endpoints enforce cluster:admin, write audit logs, and CLI commands work", %{tmp_dir: dir} do
      node = start(2)
      assert %{status: 200} = Req.post!(node.url <> "/p/alice", body: "42", retry: false)

      # Scoped token without cluster:admin is forbidden (403) and audited.
      %{status: 201, body: %{"token" => worker_token}} =
        admin_req(node, :post, "/tokens", json: %{name: "w", scopes: ["worker:r:read"]})

      assert %{status: 403, body: %{"required" => "cluster:admin"}} =
               admin_req(node, :post, "/partitions/events/reshard", token: worker_token, json: %{})

      # Status before reshard.
      assert %{status: 200, body: %{"namespace" => "events", "epoch" => 0, "partitions" => 2}} =
               admin_req(node, :get, "/partitions/events")

      assert %{status: 404, body: %{"error" => "not_partitioned"}} = admin_req(node, :get, "/partitions/plain")
      assert %{status: 400, body: %{"error" => "invalid_namespace"}} = admin_req(node, :get, "/partitions/BAD!")

      # Trigger via CLI `reshard start`.
      ctx = %{
        env: %{
          "HOME" => dir,
          "XDG_CONFIG_HOME" => dir,
          "ATANOR_URL" => admin_url(node),
          "ATANOR_TOKEN" => @operator
        },
        cwd: dir,
        stdin: fn _ -> :eof end
      }

      assert {2, "", err} = CLI.run(["reshard", "start", "events", "--prune", "bad"], ctx)
      assert err =~ "TABLE:COLUMN"
      assert {2, "", err} = CLI.run(["reshard", "start", "events", "--job-key", "bogus"], ctx)
      assert err =~ "--job-key"

      assert {0, out, ""} =
               CLI.run(
                 ["reshard", "start", "events", "--prune", "log:pk", "--job-key", "payload", "--alarm-key", "json:pk"],
                 ctx
               )

      assert [_, id] = Regex.run(~r/(rs-[0-9a-f]+)/, out)
      assert out =~ "events  2->4"

      until(
        fn ->
          %{status: 200, body: body} = admin_req(node, :get, "/reshards/#{id}")
          body["state"] == "done"
        end,
        15_000
      )

      # CLI status by ID, by --namespace, and list.
      assert {0, detail, ""} = CLI.run(["reshard", "status", id], ctx)
      assert detail =~ "done (done)"
      assert detail =~ "conserved true"

      assert {0, ns_out, ""} = CLI.run(["reshard", "status", "--namespace", "events"], ctx)
      assert ns_out =~ "events: epoch 1, 4 partitions"

      assert {0, list_out, ""} = CLI.run(["reshard", "status"], ctx)
      assert list_out =~ id

      # Idempotent resume on done reshard returns 200.
      assert {0, resume_out, ""} = CLI.run(["reshard", "resume", id], ctx)
      assert resume_out =~ "done (done)"

      # Cancel on done reshard fails with 409 invalid_state.
      assert {1, "", cancel_err} = CLI.run(["reshard", "cancel", id], ctx)
      assert cancel_err =~ "invalid_state"

      # Audit log recorded the reshard actions.
      %{status: 200, body: %{"entries" => entries}} = admin_req(node, :get, "/audit")
      actions = Enum.map(entries, & &1["action"])
      assert "partition.reshard" in actions
      assert "partition.reshard.resume" in actions
      assert "partition.reshard.cancel" in actions

      # Invalid JSON and unknown reshard ID handling.
      assert %{status: 400, body: %{"error" => "invalid_json"}} =
               admin_req(node, :post, "/partitions/events/reshard", body: "{bad")

      assert %{status: 404, body: %{"error" => "not_found"}} = admin_req(node, :get, "/reshards/rs-000000000000")
      assert %{status: 200, body: %{"reshards" => [_]}} = admin_req(node, :get, "/reshards")
    end
  end

  describe "edge cases, crons, dead jobs, resume, conservation failure, and PartitionMeta" do
    test "PartitionMeta sync_namespace, list, and invalid JSON handling" do
      node = start(2)
      meta = PartitionMeta.initial("events", 2, System.os_time(:millisecond))
      {:ok, _} = PartitionMeta.put(node.name, meta, :if_none_match)
      :ok = PartitionMeta.sync_namespace(node.name, "events")
      assert %{epoch: 0, partitions: 2} = Registry.partition_meta(node.name, "events")

      # Corrupt entry in meta/partitions/ is ignored by list and returns error on get.
      {:ok, _} = Atanor.Store.put(node.name, "meta/partitions/broken", "{not-json")
      assert {:error, :invalid_partition_meta} = PartitionMeta.get(node.name, "broken")
      assert {:ok, [%{namespace: "events"}]} = PartitionMeta.list(node.name)

      # Deleting the store object and syncing clears the local ETS cache.
      :ok = Atanor.Store.delete(node.name, "meta/partitions/events")
      :ok = PartitionMeta.sync_namespace(node.name, "events")
      assert Registry.partition_meta(node.name, "events") == nil
    end

    test "handles default cell-level jobs/alarms, crons, dead jobs, function key extractors, and missing prune tables" do
      node = start(2)
      e = env(node)
      later = System.os_time(:millisecond) + 3_600_000
      {:ok, cell0} = Env.partition(e, {"events", "stream"}, "alice")
      {:ok, _} = Env.execute(e, cell0, "INSERT INTO log (pk, n) VALUES (?, ?)", ["alice", 1])

      # Schedule a pending job, a recurring cron, a user alarm, and a dead job with dead index.
      assert {:ok, _job_id} = Env.enqueue(e, cell0, %{kind: "k", payload: "not-json", scheduled_at_ms: later})
      assert {:ok, _cron_id} = Env.cron(e, cell0, %{kind: "c", payload: "p", expression: "0 0 1 1 *"})
      assert :ok = Env.set_alarm(e, cell0, later, "alarm-payload")

      # Insert a dead job row directly to exercise dead-letter index re-keying and cleanup.
      dead_id = "dead-job-1"

      {:ok, _} =
        Env.execute(
          e,
          cell0,
          "INSERT INTO _atanor_jobs (id, worker, kind, payload, state, due_at_ms, inserted_at_ms, max_attempts, idempotency_key, last_error, completed_at_ms) VALUES (?, 'r', 'k', ?, 'dead', ?, ?, 1, ?, 'boom', ?)",
          [dead_id, {:blob, "dead"}, later, later, dead_id, later]
        )

      {:ok, _} = Atanor.Store.put(node.name, Atanor.Jobs.dead_index_key(cell0, dead_id), ~s({"id":"dead-job-1"}))

      # Reshard with default nil job_key/alarm_key + a non-existent prune table.
      assert {:ok, r1} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}, %{table: "missing_tbl", key_column: "id"}],
                 sync: true
               )

      assert r1["state"] == "done"
      assert r1["summary"]["conserved"] == true
      assert r1["summary"]["jobs_before"] == 1
      assert r1["summary"]["jobs_after"] == 1
      assert r1["summary"]["crons_before"] == 1
      assert r1["summary"]["crons_after"] == 1
      assert r1["summary"]["alarms_before"] == 1
      assert r1["summary"]["alarms_after"] == 1

      # Old dead index entry was deleted and moved to the target shard.
      assert {:error, :not_found} = Atanor.Store.get(node.name, Atanor.Jobs.dead_index_key(cell0, dead_id))
      {:ok, dead_keys, _} = Atanor.Store.list(node.name, "jobs/dead/", nil, 100)
      assert Enum.any?(dead_keys, &String.ends_with?(&1, "/#{dead_id}"))

      # Second reshard exercises function key extractors, integer key column pruning, and invalid JSON fallback.
      {:ok, cell_num} = Env.partition(e, {"events", "stream"}, "1")
      {:ok, _} = Env.execute(e, cell_num, "INSERT INTO log (pk, n) VALUES (?, ?)", ["1", 1])

      assert {:ok, r2} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}],
                 job_key: fn %{payload: p} -> if(p == "not-json", do: nil, else: p) end,
                 alarm_key: {:json, "missing"},
                 sync: true
               )

      assert r2["state"] == "done"
      assert r2["summary"]["conserved"] == true

      # Third reshard (on fresh namespace) tests integer key column pruning (`key_to_binary` integer branch)
      # and empty source shards (`Alambique.clone` -> `:not_found`).
      node_num = start(2)
      e_num = env(node_num)
      {:ok, c1} = Env.partition(e_num, {"events", "stream"}, "1")
      {:ok, _} = Env.execute(e_num, c1, "INSERT INTO log (pk, n) VALUES (?, ?)", ["1", 1])

      assert {:ok, r_num} =
               Reshard.start(node_num.name, "events",
                 prune: [%{table: "log", key_column: "n"}],
                 sync: true
               )

      assert r_num["state"] == "done"
      assert r_num["summary"]["conserved"] == true
    end

    test "resume, poll, already_running, idempotent clone (:already_exists), and conservation failure" do
      node = start(2)
      e = env(node)
      {:ok, cell0} = Env.partition(e, {"events", "stream"}, "alice")
      {:ok, _} = Env.execute(e, cell0, "INSERT INTO log (pk, n) VALUES (?, ?)", ["alice", 1])

      # Pre-clone one target shard to exercise idempotent `:already_exists` handling during Phase 2!
      alambique = Registry.config(node.name).alambique
      {:ok, src_id} = Cell.id(cell0)
      {:ok, {"stream", src_idx, 0}} = Partition.split_epoch(elem(cell0, 1))
      :ok = Alambique.hibernate(alambique, src_id)
      target_a = "events." <> Partition.key("stream", src_idx, 1)
      assert {:ok, _} = Alambique.clone(alambique, src_id, target_a)

      # Create an expired running reshard checkpoint at phase "prepare" owned by another node.
      now = System.os_time(:millisecond)
      id = "rs-112233445566"

      meta = %{
        PartitionMeta.initial("events", 2, now)
        | fenced_epoch: 0,
          fenced_shards: [0, 1],
          pending: %{reshard_id: id, to_epoch: 1, to_partitions: 4}
      }

      {:ok, _} = PartitionMeta.put(node.name, meta, :if_none_match)
      :ok = PartitionMeta.broadcast(node.name, meta)

      rec = %{
        "id" => id,
        "namespace" => "events",
        "state" => "running",
        "phase" => "prepare",
        "from_epoch" => 0,
        "from_partitions" => 2,
        "to_epoch" => 1,
        "to_partitions" => 4,
        "prune" => [%{"table" => "log", "key_column" => "pk"}],
        "job_key" => nil,
        "alarm_key" => nil,
        "driver" => "dead@node",
        "lease_until_ms" => now + 60_000,
        "created_at_ms" => now,
        "updated_at_ms" => now,
        "finished_at_ms" => nil,
        "sources" => [],
        "shards" => %{},
        "summary" => nil,
        "error" => nil
      }

      {:ok, etag} = Atanor.Store.put(node.name, "reshards/#{id}", Jason.encode!(rec), :if_none_match)

      # Starting a second reshard on the same namespace is refused with :already_running.
      assert {:error, :already_running} = Reshard.start(node.name, "events")

      assert {:ok, %{"pending" => %{"reshard_id" => ^id}, "reshard" => %{"id" => ^id}}} =
               Reshard.status(node.name, "events")

      # Live lease owned by another node refuses resume without force: true.
      assert {:error, :already_running} = Reshard.resume(node.name, id)

      # Expire the lease and let Reshard.poll/1 pick it up automatically!
      expired = %{rec | "lease_until_ms" => now - 1}
      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{id}", Jason.encode!(expired), {:if_match, etag})
      :ok = Reshard.poll(node.name)

      until(
        fn ->
          match?({:ok, %{"state" => "done", "summary" => %{"conserved" => true}}}, Reshard.get(node.name, id))
        end,
        15_000
      )

      assert {:ok, [_ | _]} = Reshard.list(node.name)

      # Conservation failure: a prune_fun that deletes an extra row fails before flipping the epoch.
      assert {:error, {:conservation_mismatch, _, %{rows: _}}} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "pk"}],
                 prune_fun: fn tx, _meta ->
                   {:ok, _} = Alambique.Tx.execute(tx, "DELETE FROM log", [])
                   :ok
                 end,
                 sync: true
               )

      assert %{epoch: 1, partitions: 4} == Registry.partition_layout(node.name, "events")

      # Cancel the failed reshard so we can run transient retry + empty shard + already-flipped recovery tests.
      {:ok, [failed_rec | _]} = Reshard.list(node.name)
      assert failed_rec["state"] == "failed"
      assert {:ok, %{"state" => "cancelled"}} = Reshard.cancel(node.name, failed_rec["id"])

      # Transient retry in drive_loop: first attempt returns transient `:timeout`, second succeeds!
      attempts = :atomics.new(1, signed: false)

      assert {:ok, retried} =
               Reshard.start(node.name, "events",
                 prune: nil,
                 retry_ms: 10,
                 prune_fun: fn _tx, _meta ->
                   if :atomics.add_get(attempts, 1, 1) == 1, do: {:error, :timeout}, else: :ok
                 end,
                 sync: true
               )

      assert retried["state"] == "done"
      assert %{epoch: 2, partitions: 8} == Registry.partition_layout(node.name, "events")

      # Transient stall timeout leaves the record running so resume can pick it up.
      assert {:error, {:store, :timeout}} =
               Reshard.start(node.name, "events",
                 retry_ms: 10,
                 stall_ms: 25,
                 prune_fun: fn _tx, _meta -> {:error, :timeout} end,
                 sync: true
               )

      {:ok, [stalled | _]} = Reshard.list(node.name)
      assert stalled["state"] == "running"
      assert {:ok, %{"state" => "cancelled"}} = Reshard.cancel(node.name, stalled["id"])

      # Empty source shard (:not_found from Alambique.clone) and resume-after-flip (idempotent flip_epoch).
      now2 = System.os_time(:millisecond)
      empty_id = "rs-223344556677"

      {:ok, current_meta, meta_etag} = PartitionMeta.get(node.name, "events")

      fenced2 = %{
        current_meta
        | fenced_epoch: 2,
          fenced_shards: Enum.to_list(0..7),
          pending: %{reshard_id: empty_id, to_epoch: 3, to_partitions: 16},
          updated_at_ms: now2
      }

      {:ok, _} = PartitionMeta.put(node.name, fenced2, {:if_match, meta_etag})
      :ok = PartitionMeta.broadcast(node.name, fenced2)

      # Put a checkpoint directly in phase "cloning" naming a nonexistent shard to cover `:not_found` -> empty!
      empty_rec = %{
        "id" => empty_id,
        "namespace" => "events",
        "state" => "running",
        "phase" => "cloning",
        "from_epoch" => 2,
        "from_partitions" => 8,
        "to_epoch" => 3,
        "to_partitions" => 16,
        "prune" => [],
        "job_key" => nil,
        "alarm_key" => nil,
        "driver" => nil,
        "lease_until_ms" => now2 - 1,
        "created_at_ms" => now2,
        "updated_at_ms" => now2,
        "finished_at_ms" => nil,
        "sources" => ["events.e2-p7.never-created"],
        "shards" => %{
          "events.e2-p7.never-created" => %{"status" => "pending", "source" => "events.e2-p7.never-created"}
        },
        "summary" => nil,
        "error" => nil
      }

      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{empty_id}", Jason.encode!(empty_rec), :if_none_match)
      assert {:ok, done_empty} = Reshard.resume(node.name, empty_id, sync: true)
      assert done_empty["state"] == "done"
      assert done_empty["summary"]["empty_shards"] == 1

      # Resuming a checkpoint stuck at phase "flipping" AFTER meta already flipped is idempotent!
      flip_id = "rs-334455667788"
      flip_rec = %{empty_rec | "id" => flip_id, "phase" => "flipping", "shards" => done_empty["shards"]}
      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{flip_id}", Jason.encode!(flip_rec), :if_none_match)
      assert {:ok, %{"state" => "done"}} = Reshard.resume(node.name, flip_id, force: true, sync: true)

      # Cancel after meta already flipped refuses with :invalid_state.
      late_id = "rs-445566778899"
      late_rec = %{empty_rec | "id" => late_id}
      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{late_id}", Jason.encode!(late_rec), :if_none_match)
      assert {:error, :invalid_state} = Reshard.cancel(node.name, late_id)

      # Corrupt record JSON returns store error.
      {:ok, _} = Atanor.Store.put(node.name, "reshards/rs-deadbeef0000", "{corrupt")
      assert {:error, {:store, :invalid_reshard_record}} = Reshard.get(node.name, "rs-deadbeef0000")

      # Non-transient string error from prune_fun marks reshard failed with string error message.
      assert {:error, "custom failure"} =
               Reshard.start(node.name, "events",
                 prune_fun: fn _tx, _meta -> {:error, "custom failure"} end,
                 sync: true
               )

      {:ok, [str_fail | _]} = Reshard.list(node.name)
      assert str_fail["error"] == "custom failure"
      assert {:ok, _} = Reshard.cancel(node.name, str_fail["id"])

      # Additional option validation branches (including map opts with atom keys).
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", %{bad_key: 1})
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", "bad")
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", prune: "bad")
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", prune: [123])
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", prune: [%{table: 1, key_column: "pk"}])
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", prune_fun: :not_a_fun)
      assert {:error, {:invalid, _}} = Reshard.start(node.name, "events", sync: "yes")
    end

    test "handles CAS handoff (reconcile_lost), SQL errors, recreated _atanor_alarms, and store failures" do
      node = start(2)
      e = env(node)
      later = System.os_time(:millisecond) + 3_600_000
      {:ok, cell0} = Env.partition(e, {"events", "stream"}, "alice")
      {:ok, _} = Env.execute(e, cell0, "INSERT INTO log (pk, n) VALUES (?, ?)", ["alice", 1])
      {:ok, _} = Env.enqueue(e, cell0, %{kind: "k", payload: "p", scheduled_at_ms: later})

      # Missing column in prune triggers SQL error -> Tx.rollback -> permanent failure.
      assert {:error, _} =
               Reshard.start(node.name, "events",
                 prune: [%{table: "log", key_column: "no_such_col"}],
                 sync: true
               )

      {:ok, [sql_fail | _]} = Reshard.list(node.name)
      assert sql_fail["state"] == "failed"
      assert {:ok, _} = Reshard.cancel(node.name, sql_fail["id"])

      # Dropping _atanor_alarms in prune_fun forces rearm_jobs_alarm! to recreate _atanor_alarms cleanly.
      assert {:ok, recreated} =
               Reshard.start(node.name, "events",
                 prune_fun: fn tx, _meta ->
                   {:ok, _} = Alambique.Tx.execute(tx, "DROP TABLE IF EXISTS _atanor_alarms", [])
                   :ok
                 end,
                 sync: true
               )

      assert recreated["state"] == "done"

      # CAS collision during Phase 2 checkpoint (another driver claims the record mid-run -> reconcile_lost).
      assert {:ok, lost_rec} =
               Reshard.start(node.name, "events",
                 prune_fun: fn _tx, _meta ->
                   {:ok, [cur | _]} = Reshard.list(node.name)
                   {:ok, _, etag, _} = Atanor.Store.get(node.name, "reshards/" <> cur["id"])
                   stolen = Map.put(cur, "driver", "other@node")
                   _ = Atanor.Store.put(node.name, "reshards/" <> cur["id"], Jason.encode!(stolen), {:if_match, etag})
                   :ok
                 end,
                 sync: true
               )

      assert lost_rec["driver"] == "other@node"
      assert {:ok, _} = Reshard.cancel(node.name, lost_rec["id"])

      # Cancel when meta/partitions/<ns> was deleted covers :not_found branch; status with missing pending reshard covers nil.
      now = System.os_time(:millisecond)
      ghost_id = "rs-998877665544"

      ghost_meta = %{
        PartitionMeta.initial("events", 4, now)
        | fenced_epoch: 1,
          fenced_shards: [0, 1, 2, 3],
          pending: %{reshard_id: ghost_id, to_epoch: 2, to_partitions: 8}
      }

      {:ok, _, meta_etag} = PartitionMeta.get(node.name, "events")
      {:ok, _} = PartitionMeta.put(node.name, ghost_meta, {:if_match, meta_etag})
      assert {:ok, %{"reshard" => nil}} = Reshard.status(node.name, "events")

      :ok = Atanor.Store.delete(node.name, "meta/partitions/events")

      ghost_rec = %{
        "id" => ghost_id,
        "namespace" => "events",
        "state" => "running",
        "phase" => "done",
        "from_epoch" => 1,
        "from_partitions" => 4,
        "to_epoch" => 2,
        "to_partitions" => 8,
        "driver" => "other@node",
        "lease_until_ms" => now - 1,
        "created_at_ms" => now,
        "updated_at_ms" => now
      }

      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{ghost_id}", Jason.encode!(ghost_rec), :if_none_match)
      assert {:ok, %{"state" => "cancelled"}} = Reshard.cancel(node.name, ghost_id)

      # Shard.cleanup_source_indexes handles missing alarms/dead entries idempotently.
      assert :ok =
               Atanor.Sweeps.Reshard.Shard.cleanup_source_indexes(node.name, Registry.config(node.name), %{
                 "status" => "done",
                 "source" => "events.0.stream",
                 "source_alarms" => [%{"worker" => "r", "at_ms" => later, "nonce" => nil}],
                 "source_dead_jobs" => ["missing-dead-id"]
               })
    end

    test "propagates store failures cleanly across Reshard API and Admin API" do
      defmodule FailStore do
        @behaviour Alambique.Store

        def put(%{fail: ref, inner: {m, c}}, k, b, cond, meta),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.put(c, k, b, cond, meta))

        def get(%{fail: ref, inner: {m, c}}, k),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.get(c, k))

        def head(%{fail: ref, inner: {m, c}}, k),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.head(c, k))

        def list(%{fail: ref, inner: {m, c}}, p, a, l),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.list(c, p, a, l))

        def delete(%{fail: ref, inner: {m, c}}, k),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.delete(c, k))

        def get_range(%{fail: ref, inner: {m, c}}, k, s, e),
          do: if(:atomics.get(ref, 1) == 1, do: {:error, :boom}, else: m.get_range(c, k, s, e))
      end

      fail_ref = :atomics.new(1, signed: false)
      inner_name = :"reshard_fail_store_#{System.unique_integer([:positive])}"
      start_supervised!({AlambiqueTestkit.MemoryStore, name: inner_name})
      inner = {AlambiqueTestkit.MemoryStore, AlambiqueTestkit.MemoryStore.config(inner_name)}
      wrapped = {FailStore, %{fail: fail_ref, inner: inner}}

      manifest =
        Manifests.partitioned("r", 2,
          module: ReshardWorker,
          cells: %{"events" => ReshardWorker.migrations()},
          jobs: true,
          alarms: true
        )

      node =
        Node.start(
          store: wrapped,
          workers: [manifest],
          admin: [token: @operator, port: 0]
        )

      on_exit(fn -> Node.stop(node) end)

      :atomics.put(fail_ref, 1, 1)

      assert {:error, {:store, :boom}} = Reshard.list(node.name)
      assert {:error, {:store, :boom}} = Reshard.get(node.name, "rs-000000000000")
      assert {:error, {:store, :boom}} = Reshard.status(node.name, "events")
      assert {:error, {:store, :boom}} = Reshard.start(node.name, "events")
      assert :ok = Reshard.poll(node.name)
      assert {:error, :boom} = PartitionMeta.sync_namespace(node.name, "events")

      assert {:error, :boom} =
               Atanor.Sweeps.Reshard.Shard.cleanup_source_indexes(node.name, Registry.config(node.name), %{
                 "status" => "done",
                 "source" => "events.0.stream",
                 "source_alarms" => [%{"worker" => "r", "at_ms" => 1000, "nonce" => nil}],
                 "source_dead_jobs" => []
               })

      assert {:error, :boom} =
               Atanor.Sweeps.Reshard.Shard.cleanup_source_indexes(node.name, Registry.config(node.name), %{
                 "status" => "done",
                 "source" => "events.0.stream",
                 "source_alarms" => [],
                 "source_dead_jobs" => ["dead-1"]
               })

      assert %{status: 503} = admin_req(node, :get, "/partitions/events")
      assert %{status: 503} = admin_req(node, :get, "/reshards")
      assert %{status: 503} = admin_req(node, :get, "/reshards/rs-000000000000")
      assert %{status: 503} = admin_req(node, :post, "/partitions/events/reshard", json: %{})

      :atomics.put(fail_ref, 1, 0)

      # Seed one record + meta, then test store errors on cancel, resume, and mid-driver retry_after_sleep.
      now = System.os_time(:millisecond)
      rec_id = "rs-5566778899aa"

      rec = %{
        "id" => rec_id,
        "namespace" => "events",
        "state" => "running",
        "phase" => "prepare",
        "from_epoch" => 0,
        "from_partitions" => 2,
        "to_epoch" => 1,
        "to_partitions" => 4,
        "prune" => [],
        "job_key" => nil,
        "alarm_key" => nil,
        "driver" => "other@node",
        "lease_until_ms" => now - 1,
        "created_at_ms" => now,
        "updated_at_ms" => now,
        "finished_at_ms" => nil,
        "sources" => [],
        "shards" => %{},
        "summary" => nil,
        "error" => nil
      }

      {:ok, _} = Atanor.Store.put(node.name, "reshards/#{rec_id}", Jason.encode!(rec), :if_none_match)

      # Missing meta/partitions/events during prepare triggers permanent :not_found failure on resume.
      assert {:error, :not_found} = Reshard.resume(node.name, rec_id, sync: true)

      :atomics.put(fail_ref, 1, 1)
      assert {:error, {:store, :boom}} = Reshard.cancel(node.name, rec_id)
      assert {:error, {:store, :boom}} = Reshard.resume(node.name, rec_id)
      :atomics.put(fail_ref, 1, 0)

      # Test driver hitting store outage during retry_after_sleep (flips fail_ref inside prune_fun).
      {:ok, cell0} = Env.partition(env(node), {"events", "stream"}, "bob")
      {:ok, _} = Env.execute(env(node), cell0, "INSERT INTO log (pk, n) VALUES (?, ?)", ["bob", 1])

      assert {:error, {:store, reason}} =
               Reshard.start(node.name, "events",
                 retry_ms: 10,
                 stall_ms: 40,
                 prune_fun: fn _tx, _meta ->
                   :atomics.put(fail_ref, 1, 1)
                   {:error, :timeout}
                 end,
                 sync: true
               )

      assert reason in [:boom, :store_unavailable, :timeout]

      :atomics.put(fail_ref, 1, 0)

      # Exercise retry_after_sleep when another driver takes over mid-retry, plus poll skipping terminal records.
      {:ok, [stalled | _]} = Reshard.list(node.name)
      assert {:ok, _} = Reshard.cancel(node.name, stalled["id"])
      :ok = Reshard.poll(node.name)

      assert {:ok, handoff} =
               Reshard.start(node.name, "events",
                 retry_ms: 10,
                 prune_fun: fn _tx, _meta ->
                   {:ok, [cur | _]} = Reshard.list(node.name)
                   {:ok, _, etag, _} = Atanor.Store.get(node.name, "reshards/" <> cur["id"])
                   other = Map.put(cur, "driver", "other@node")
                   _ = Atanor.Store.put(node.name, "reshards/" <> cur["id"], Jason.encode!(other), {:if_match, etag})
                   {:error, :timeout}
                 end,
                 sync: true
               )

      assert handoff["driver"] == "other@node"
      assert {:ok, _} = Reshard.cancel(node.name, handoff["id"])

      # Resuming a record deleted mid-retry returns {:error, :not_found} cleanly.
      assert {:error, :not_found} =
               Reshard.start(node.name, "events",
                 retry_ms: 10,
                 prune_fun: fn _tx, _meta ->
                   {:ok, [cur | _]} = Reshard.list(node.name)
                   :ok = Atanor.Store.delete(node.name, "reshards/" <> cur["id"])
                   {:error, :timeout}
                 end,
                 sync: true
               )
    end
  end
end
