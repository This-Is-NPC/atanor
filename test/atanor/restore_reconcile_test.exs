defmodule Atanor.RestoreReconcileTest do
  # Uses `AlarmWorker`, which reports to the global `:alarm_probe` name used by `Atanor.AlarmsTest`.
  use ExUnit.Case, async: false

  import Atanor.Test.Await

  alias AlambiqueTestkit.{ManualClock, MemoryStore}
  alias Atanor.{Cell, CLI, Env, Jobs, Restore, Store}
  alias Atanor.Test.{AlarmWorker, CountingStore, Manifests}
  alias AtanorTestkit.Node

  @start 1_000_000_000_000
  @operator "reconcile-secret"

  defp alarm_manifest do
    Manifests.probe("clock",
      module: AlarmWorker,
      alarms: true,
      cells: %{"clock" => AlarmWorker.migrations()},
      routes: [{"127.0.0.1", "/alarm"}]
    )
  end

  defp jobs_manifest do
    Manifests.jobs("jobs", routes: [{"127.0.0.1", "/jobs"}])
  end

  defp counted_store(fragment) do
    name = Module.concat(__MODULE__, "Store#{System.unique_integer([:positive])}")
    {:ok, pid} = MemoryStore.start_link(name: name)
    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    CountingStore.wrap({MemoryStore, MemoryStore.config(name)}, fragment)
  end

  defp start_node(opts \\ []) do
    world = ManualClock.new(@start)

    alarms =
      Keyword.merge(
        [clock: {ManualClock, ManualClock.config(world, 0)}, tick_ms: 20, timeout_ms: 1_000],
        opts[:alarms] || []
      )

    node =
      Node.start(
        Keyword.merge(
          [
            workers: [alarm_manifest(), jobs_manifest()],
            admin: [token: @operator, port: 0]
          ],
          Keyword.put(opts, :alarms, alarms)
        )
      )

    on_exit(fn -> Node.stop(node) end)
    {node, world}
  end

  defp delete_all_alarm_indexes(node) do
    store = Store.handle(node.name)
    {:ok, keys, _} = Store.list(store, "alarms/")
    for key <- keys, do: :ok = Store.delete(store, key)
    {:ok, remaining, _} = Store.list(store, "alarms/")
    assert remaining == []
    keys
  end

  defp set_alarm(node, key, at_ms, payload) do
    {:ok, deployment} = Atanor.Registry.deployment(node.name, "clock")
    env = Env.new(node.name, deployment)
    :ok = Env.set_alarm(env, {"clock", key}, at_ms, payload)
  end

  defp enqueue_job(node, key, payload, scheduled_at_ms) do
    {:ok, id} =
      Jobs.enqueue_direct(node.name, "jobs", {"jobs", key}, %{
        kind: "test",
        payload: payload,
        scheduled_at_ms: scheduled_at_ms
      })

    id
  end

  defp alarm_fires(node, key) do
    {:ok, %{rows: rows}} = Cell.query(node.name, {"clock", key}, "SELECT payload FROM fires ORDER BY id")
    List.flatten(rows)
  end

  defp job_effects(node, key) do
    {:ok, %{rows: rows}} = Cell.query(node.name, {"jobs", key}, "SELECT payload FROM effects ORDER BY job_id")
    List.flatten(rows)
  end

  defp admin_url(node), do: "http://127.0.0.1:#{Atanor.admin_port(node.name)}"

  describe "wake-time overdue check" do
    test "waking a cell reconciles overdue @jobs and set_alarm rows without any new enqueue" do
      {node, world} = start_node()

      # Schedule both a @jobs wake and a user set_alarm in the future, then hibernate both cells.
      enqueue_job(node, "awake-job", "recovered-job", @start + 5_000)
      set_alarm(node, "awake-alarm", @start + 5_000, "recovered-alarm")

      :ok = Cell.hibernate(node.name, {"jobs", "awake-job"})
      :ok = Cell.hibernate(node.name, {"clock", "awake-alarm"})

      # Simulate live-bucket copy skew: alarms/ index objects are missing while SQLite has the rows.
      deleted = delete_all_alarm_indexes(node)
      assert length(deleted) == 2

      # Advance clock past due_at + alarms.timeout_ms (1_000 ms).
      ManualClock.advance(world, 10_000)

      # Wait a few ticks while cells are asleep: nothing fires because alarms/ is empty.
      Process.sleep(100)
      assert {:ok, [], _} = Store.list(Store.handle(node.name), "alarms/")

      # Wake both cells with a plain read (no new enqueue or set_alarm).
      assert {:ok, _} = Cell.query(node.name, {"jobs", "awake-job"}, "SELECT 1")
      assert {:ok, _} = Cell.query(node.name, {"clock", "awake-alarm"}, "SELECT 1")

      # Wake-time reconciliation restores the missing index entries and both fire automatically.
      assert until(fn -> job_effects(node, "awake-job") == ["recovered-job"] end, 10_000)
      assert until(fn -> alarm_fires(node, "awake-alarm") == ["recovered-alarm"] end, 10_000)
    end

    test "waking a cell with pending jobs and no @jobs alarm row rearms and runs the job" do
      {node, world} = start_node()

      enqueue_job(node, "missing-row", "rearmed-job", @start + 5_000)

      # Delete the @jobs row in SQLite and its index entry to simulate an unarmed pending job.
      {:ok, _} = Cell.execute(node.name, {"jobs", "missing-row"}, "DELETE FROM _atanor_alarms WHERE worker = '@jobs'")
      delete_all_alarm_indexes(node)

      :ok = Cell.hibernate(node.name, {"jobs", "missing-row"})
      ManualClock.advance(world, 10_000)

      # Plain read wakes the cell; wake hook rearms @jobs and runs the pending job.
      assert {:ok, _} = Cell.query(node.name, {"jobs", "missing-row"}, "SELECT 1")
      assert until(fn -> job_effects(node, "missing-row") == ["rearmed-job"] end, 10_000)
    end

    test "healthy wakes perform zero extra store trips to alarms/" do
      store = counted_store("alarms/")
      {node, world} = start_node(store: store, alarms: [tick_ms: 3_600_000, timeout_ms: 5_000])

      # Cell 1: plain cell with no alarms/jobs tables at all.
      {:ok, _} = Cell.execute(node.name, {"clock", "plain"}, "INSERT INTO fires (payload) VALUES ('init')")

      # Cell 2: healthy future set_alarm (not overdue).
      set_alarm(node, "future-alarm", @start + 60_000, "later")

      # Cell 3: healthy future pending job with armed @jobs alarm (not overdue).
      enqueue_job(node, "future-job", "later", @start + 60_000)

      # Cell 4: just-due alarm within timeout_ms (at_ms > now - timeout_ms).
      set_alarm(node, "within-timeout", @start + 1_000, "soon")

      for address <- [
            {"clock", "plain"},
            {"clock", "future-alarm"},
            {"jobs", "future-job"},
            {"clock", "within-timeout"}
          ] do
        :ok = Cell.hibernate(node.name, address)
      end

      # Advance clock so cell 4 is due by 1_000 ms (< timeout_ms 5_000 ms), cells 2 & 3 are in the future.
      ManualClock.advance(world, 2_000)

      # Attach wake event listener so we know every wake has completed.
      test_pid = self()
      handler_id = "healthy-wake-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:alambique, :cell, :wake],
        fn _, _, %{cell: cell, result: :ok}, _ -> send(test_pid, {:woken, cell}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      CountingStore.reset(store)

      for {ns, key} = address <- [
            {"clock", "plain"},
            {"clock", "future-alarm"},
            {"jobs", "future-job"},
            {"clock", "within-timeout"}
          ] do
        assert {:ok, _} = Cell.query(node.name, address, "SELECT 1")
        cell_id = ns <> "." <> key
        assert_receive {:woken, ^cell_id}, 5_000
      end

      # Wait for any async wake-reconcile tasks to finish.
      assert until(fn -> Task.Supervisor.children(Atanor.Tasks.name(node.name)) == [] end, 5_000)

      # ZERO store trips of any kind to alarms/!
      assert CountingStore.heads(store) == 0
      assert CountingStore.puts(store) == 0
      assert CountingStore.reads(store) == 0
      assert CountingStore.deletes(store) == 0
      assert CountingStore.total(store) == 0
    end
  end

  describe "restore-time reconciliation for asleep cells" do
    test "Restore.reconcile_alarms repairs missing index entries for asleep @jobs and set_alarm cells" do
      {node, world} = start_node()

      enqueue_job(node, "asleep-job", "job-payload", @start + 5_000)
      set_alarm(node, "asleep-alarm", @start + 5_000, "alarm-payload")
      # Also a future alarm whose index entry was lost in a live-bucket copy.
      set_alarm(node, "future-lost", @start + 60_000, "future-payload")

      :ok = Cell.hibernate(node.name, {"jobs", "asleep-job"})
      :ok = Cell.hibernate(node.name, {"clock", "asleep-alarm"})
      :ok = Cell.hibernate(node.name, {"clock", "future-lost"})

      deleted = delete_all_alarm_indexes(node)
      assert length(deleted) == 3

      ManualClock.advance(world, 10_000)

      # Cells remain asleep; reconcile scans the bucket and repairs all three index entries.
      assert {:ok, report} = Restore.reconcile_alarms(node.name)
      assert report.cells_scanned == 3
      assert report.alarms_checked == 3
      assert report.alarms_repaired == 3
      assert report.jobs_rearmed == 0
      assert report.errors == []

      # The two due entries now fire automatically without any client touching the cells.
      assert until(fn -> job_effects(node, "asleep-job") == ["job-payload"] end, 10_000)
      assert until(fn -> alarm_fires(node, "asleep-alarm") == ["alarm-payload"] end, 10_000)

      # The future alarm fires once the clock reaches its time.
      ManualClock.advance(world, 60_000)
      assert until(fn -> alarm_fires(node, "future-lost") == ["future-payload"] end, 10_000)

      # Re-running reconcile when healthy repairs nothing (idempotent).
      assert {:ok, second} = Restore.reconcile_alarms(node.name)
      assert second.alarms_repaired == 0
      assert second.errors == []
    end

    test "Restore.reconcile_alarms rearms an asleep cell with pending jobs and no @jobs row" do
      {node, world} = start_node()

      enqueue_job(node, "asleep-unarmed", "unarmed-ok", @start + 5_000)

      {:ok, _} =
        Cell.execute(node.name, {"jobs", "asleep-unarmed"}, "DELETE FROM _atanor_alarms WHERE worker = '@jobs'")

      delete_all_alarm_indexes(node)
      :ok = Cell.hibernate(node.name, {"jobs", "asleep-unarmed"})

      ManualClock.advance(world, 10_000)

      assert {:ok, report} = Restore.reconcile_alarms(node.name)
      assert report.cells_scanned == 1
      assert report.jobs_rearmed == 1
      assert report.errors == []

      assert until(fn -> job_effects(node, "asleep-unarmed") == ["unarmed-ok"] end, 10_000)
    end

    test "Admin API POST /alarms/reconcile repairs asleep cells and supports namespace filter and auth" do
      {node, world} = start_node()

      enqueue_job(node, "api-job", "api-job-ok", @start + 5_000)
      set_alarm(node, "api-alarm", @start + 5_000, "api-alarm-ok")

      :ok = Cell.hibernate(node.name, {"jobs", "api-job"})
      :ok = Cell.hibernate(node.name, {"clock", "api-alarm"})

      delete_all_alarm_indexes(node)
      ManualClock.advance(world, 10_000)

      # Unauthorized without token.
      resp = Req.post!(admin_url(node) <> "/alarms/reconcile", retry: false)
      assert resp.status == 401

      # Worker-scoped token is forbidden (requires cluster:admin).
      token_resp =
        Req.post!(admin_url(node) <> "/tokens",
          headers: [{"authorization", "Bearer " <> @operator}],
          json: %{name: "reader", scopes: ["worker:jobs:read"]},
          retry: false
        )

      assert token_resp.status == 201
      scoped_token = token_resp.body["token"]

      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> scoped_token}],
          retry: false
        )

      assert resp.status == 403
      assert resp.body["required"] == "cluster:admin"

      # Invalid JSON, unknown field, invalid option and invalid namespace return 400.
      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          body: "not-json",
          retry: false
        )

      assert resp.status == 400
      assert resp.body["error"] == "invalid_json"

      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          json: %{bogus: 1},
          retry: false
        )

      assert resp.status == 400
      assert resp.body["error"] == "invalid_request"

      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          json: %{concurrency: 0},
          retry: false
        )

      assert resp.status == 400
      assert resp.body["error"] == "invalid_request"

      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          json: %{namespace: "BAD!NS"},
          retry: false
        )

      assert resp.status == 400
      assert resp.body["error"] == "invalid_namespace"

      # Reconcile only the "clock" namespace first.
      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          json: %{namespace: "clock"},
          retry: false
        )

      assert resp.status == 200
      assert resp.body["cells_scanned"] == 1
      assert resp.body["alarms_repaired"] == 1
      assert resp.body["errors"] == []

      assert until(fn -> alarm_fires(node, "api-alarm") == ["api-alarm-ok"] end, 10_000)
      # The jobs cell was not in namespace "clock" and stays asleep/unfired.
      assert Alambique.load(Atanor.Registry.config(node.name).alambique, "jobs.api-job") == :none

      # Now reconcile all namespaces with empty body.
      resp =
        Req.post!(admin_url(node) <> "/alarms/reconcile",
          headers: [{"authorization", "Bearer " <> @operator}],
          retry: false
        )

      assert resp.status == 200
      assert resp.body["alarms_repaired"] == 1
      assert resp.body["errors"] == []

      assert until(fn -> job_effects(node, "api-job") == ["api-job-ok"] end, 10_000)
    end

    @tag :tmp_dir
    test "CLI `atanor alarms reconcile` repairs asleep cells and supports --namespace", %{tmp_dir: dir} do
      {node, world} = start_node()

      enqueue_job(node, "cli-job", "cli-job-ok", @start + 5_000)
      set_alarm(node, "cli-alarm", @start + 5_000, "cli-alarm-ok")

      :ok = Cell.hibernate(node.name, {"jobs", "cli-job"})
      :ok = Cell.hibernate(node.name, {"clock", "cli-alarm"})

      delete_all_alarm_indexes(node)
      ManualClock.advance(world, 10_000)

      ctx = %{
        env: %{
          "HOME" => dir,
          "XDG_CONFIG_HOME" => Path.join(dir, "config"),
          "ATANOR_URL" => admin_url(node),
          "ATANOR_TOKEN" => @operator
        },
        cwd: dir,
        stdin: fn _ -> :eof end
      }

      assert {0, out, ""} = CLI.run(["alarms", "reconcile", "--namespace", "clock"], ctx)
      assert out =~ "reconciled alarms: 1 cells scanned, 1 alarms checked, 1 repaired, 0 jobs rearmed"
      assert until(fn -> alarm_fires(node, "cli-alarm") == ["cli-alarm-ok"] end, 10_000)

      assert {0, out, ""} = CLI.run(["alarms", "reconcile"], ctx)
      assert out =~ "reconciled alarms: 2 cells scanned, 1 alarms checked, 1 repaired, 0 jobs rearmed"
      assert until(fn -> job_effects(node, "cli-job") == ["cli-job-ok"] end, 10_000)
    end
  end
end
