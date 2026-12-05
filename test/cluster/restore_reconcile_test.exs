defmodule Atanor.Cluster.RestoreReconcileTest do
  @moduledoc """
  Cluster reconciliation of `@jobs` and `set_alarm` index entries after a
  live-bucket copy (missing `alarms/` objects): awake cells self-heal on wake
  without a new enqueue, and asleep cells recover via `POST /alarms/reconcile`.
  """
  use ExUnit.Case, async: false

  import Atanor.Test.ClusterCase

  alias Atanor.{Cell, Env, Jobs, Store}
  alias Atanor.Test.{AlarmWorker, Await, Manifests}
  alias AtanorTestkit.Cluster

  @moduletag :cluster
  @moduletag timeout: 600_000

  @names [:n1, :n2, :n3]
  @operator "cluster-reconcile-secret"

  defp start do
    alarm_manifest =
      Manifests.probe("alarms",
        module: AlarmWorker,
        cells: %{"clock" => AlarmWorker.migrations()},
        alarms: true,
        routes: [{"127.0.0.1", "/alarm"}]
      )

    jobs_manifest = Manifests.jobs("jobs", routes: [{"127.0.0.1", "/jobs"}])

    start_cluster(
      names: @names,
      ttl_ms: 3_000,
      skew_margin_ms: 400,
      workers: [alarm_manifest, jobs_manifest],
      atanor: [
        admin: [token: @operator, port: 0],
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

  defp enqueue(cluster, via, key, payload, scheduled_at_ms) do
    {:ok, {:ok, id}} =
      Cluster.call(cluster, via, Jobs, :enqueue_direct, [
        Cluster.instance(cluster),
        "jobs",
        {"jobs", key},
        %{kind: "test", payload: payload, scheduled_at_ms: scheduled_at_ms}
      ])

    id
  end

  defp set_alarm(cluster, via, key, at_ms, payload) do
    {:ok, {:ok, deployment}} =
      Cluster.call(cluster, via, Atanor.Registry, :deployment, [Cluster.instance(cluster), "alarms"])

    {:ok, env} = Cluster.call(cluster, via, Env, :new, [Cluster.instance(cluster), deployment])
    {:ok, :ok} = Cluster.call(cluster, via, Env, :set_alarm, [env, {"clock", key}, at_ms, payload])
  end

  defp hibernate(cluster, via, address) do
    {:ok, :ok} = Cluster.call(cluster, via, Cell, :hibernate, [Cluster.instance(cluster), address])
  end

  defp delete_all_alarm_indexes(cluster) do
    {:ok, handle} = Cluster.call(cluster, :n1, Store, :handle, [Cluster.instance(cluster)])
    {:ok, {:ok, keys, _}} = Cluster.call(cluster, :n1, Store, :list, [handle, "alarms/"])

    for key <- keys do
      {:ok, :ok} = Cluster.call(cluster, :n1, Store, :delete, [handle, key])
    end

    keys
  end

  defp job_effects(cluster, via, key) do
    case Cluster.call(cluster, via, Cell, :query, [
           Cluster.instance(cluster),
           {"jobs", key},
           "SELECT payload FROM effects ORDER BY job_id"
         ]) do
      {:ok, {:ok, %{rows: rows}}} -> List.flatten(rows)
      _ -> nil
    end
  end

  defp alarm_fires(cluster, via, key) do
    case Cluster.call(cluster, via, Cell, :query, [
           Cluster.instance(cluster),
           {"clock", key},
           "SELECT payload FROM fires ORDER BY id"
         ]) do
      {:ok, {:ok, %{rows: rows}}} -> List.flatten(rows)
      _ -> nil
    end
  end

  test "awake cells self-heal on wake and asleep cells recover via POST /alarms/reconcile across the cluster" do
    cluster = start()
    due_at = System.os_time(:millisecond) + 1_500

    # Schedule 4 cells: 2 to be woken by traffic, 2 to stay asleep until restore-reconcile.
    enqueue(cluster, :n1, "wake-job", "wake-job-done", due_at)
    set_alarm(cluster, :n2, "wake-alarm", due_at, "wake-alarm-done")
    enqueue(cluster, :n2, "asleep-job", "asleep-job-done", due_at)
    set_alarm(cluster, :n3, "asleep-alarm", due_at, "asleep-alarm-done")

    # Hibernate all four cells before deleting the alarms/ index (simulating live-bucket restore).
    hibernate(cluster, :n1, {"jobs", "wake-job"})
    hibernate(cluster, :n2, {"clock", "wake-alarm"})
    hibernate(cluster, :n2, {"jobs", "asleep-job"})
    hibernate(cluster, :n3, {"clock", "asleep-alarm"})

    deleted = delete_all_alarm_indexes(cluster)
    assert length(deleted) == 4

    # Wait until past due_at + alarms.timeout_ms (1_000 ms).
    Await.until(fn -> System.os_time(:millisecond) > due_at + 1_200 end, 10_000)

    # Wake the first two cells with plain reads (no new enqueue or set_alarm).
    {:ok, {:ok, _}} =
      Cluster.call(cluster, :n3, Cell, :query, [Cluster.instance(cluster), {"jobs", "wake-job"}, "SELECT 1"])

    {:ok, {:ok, _}} =
      Cluster.call(cluster, :n1, Cell, :query, [Cluster.instance(cluster), {"clock", "wake-alarm"}, "SELECT 1"])

    Await.until(fn -> job_effects(cluster, :n1, "wake-job") == ["wake-job-done"] end, 20_000)
    Await.until(fn -> alarm_fires(cluster, :n2, "wake-alarm") == ["wake-alarm-done"] end, 20_000)

    # Reconcile the remaining asleep cells via the Admin API on n1.
    {:ok, admin_port} = Cluster.call(cluster, :n1, Atanor, :admin_port, [Cluster.instance(cluster)])

    resp =
      Req.post!("http://127.0.0.1:#{admin_port}/alarms/reconcile",
        headers: [{"authorization", "Bearer " <> @operator}],
        retry: false
      )

    assert resp.status == 200
    assert resp.body["alarms_repaired"] >= 2
    assert resp.body["errors"] == []

    Await.until(fn -> job_effects(cluster, :n2, "asleep-job") == ["asleep-job-done"] end, 20_000)
    Await.until(fn -> alarm_fires(cluster, :n3, "asleep-alarm") == ["asleep-alarm-done"] end, 20_000)
  end
end
