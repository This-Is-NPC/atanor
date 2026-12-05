defmodule Atanor.JobsTest do
  use ExUnit.Case, async: true

  import Atanor.Test.Await

  alias Atanor.Cell
  alias Atanor.Test.Manifests
  alias AlambiqueTestkit.ManualClock
  alias AtanorTestkit.Node

  @start 1_000_000_000_000

  defp start(opts \\ []) do
    world = ManualClock.new(@start)
    alarms = Keyword.merge([clock: {ManualClock, ManualClock.config(world, 0)}, tick_ms: 20], opts[:alarms] || [])
    node = Node.start(Keyword.merge([workers: [Manifests.jobs("jobs")]], Keyword.put(opts, :alarms, alarms)))
    on_exit(fn -> Node.stop(node) end)
    {node, world}
  end

  defp enqueue(node, key, params) do
    query = URI.encode_query(Keyword.merge([key: key], params))
    Req.post!("#{node.url}/enqueue?#{query}", retry: false)
  end

  # A read the node refuses with `{:error, :busy}` (a gate that other cells and tests share) is asked again.
  defp query(node, key, sql) do
    until(
      fn ->
        case Cell.query(node.name, {"jobs", key}, sql) do
          {:error, :busy} -> nil
          other -> other
        end
      end,
      30_000
    )
  end

  defp effects(node, key) do
    {:ok, %{rows: rows}} = query(node, key, "SELECT payload FROM effects ORDER BY job_id")
    rows |> List.flatten() |> Enum.sort()
  end

  defp runs(node, key) do
    {:ok, %{rows: rows}} = query(node, key, "SELECT attempt FROM runs ORDER BY id")
    List.flatten(rows)
  end

  test "an enqueued job runs once on the cell and leaves the wake-up clean" do
    {node, world} = start()
    assert %{status: 200} = enqueue(node, "a", payload: "hello")

    assert until(fn -> effects(node, "a") == ["hello"] end)
    assert runs(node, "a") == [1]

    # The @jobs row is gone once the job is done; stale index entries are
    # removed after the alarm timeout, as for any alarm.
    assert until(fn ->
             match?(
               {:ok, %{rows: []}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT at_ms FROM _atanor_alarms WHERE worker = '@jobs'")
             )
           end)

    ManualClock.advance(world, 31_000)
    _ = Atanor.Alarms.run(node.name, fn _ -> true end)

    # The store may answer `{:error, :busy}` while the node is loaded: ask again.
    assert until(fn -> match?({:ok, %{alarms: []}}, Atanor.Alarms.pending(node.name, nil, 10)) end, 30_000)
  end

  test "finished jobs leave no @jobs entries in the alarm index" do
    {node, _world} = start()

    # One at a time, each finished before the next: an enqueue that moves a later wake earlier leaves that
    # entry to expire.
    for n <- 1..8 do
      assert %{status: 200} = enqueue(node, "a", payload: "p#{n}")
      assert until(fn -> length(effects(node, "a")) == n and no_wake?(node) end)
    end

    # The clock does not move: only entries that were deleted are gone.
    assert until(fn ->
             {:ok, keys, _} = Atanor.Store.list(Atanor.Store.handle(node.name), "alarms/")
             Enum.filter(keys, &String.contains?(&1, "/@jobs/")) == []
           end)
  end

  test "an enqueue that moves the wake earlier deletes the entry it replaced" do
    {node, _world} = start()

    for at <- [@start + 600_000, @start + 300_000, @start + 100_000] do
      assert %{status: 200} = enqueue(node, "a", payload: "later", at: at)
    end

    {:ok, keys, _} = Atanor.Store.list(Atanor.Store.handle(node.name), "alarms/")
    assert [key] = Enum.filter(keys, &String.contains?(&1, "/@jobs/"))
    assert String.contains?(key, "/#{String.pad_leading("#{@start + 100_000}", 15, "0")}/")
  end

  test "an overdue wake whose index object is missing is put back by the next enqueue" do
    {node, world} = start()
    store = Atanor.Store.handle(node.name)
    assert %{status: 200} = enqueue(node, "a", payload: "first", at: @start + 100_000)

    wake = fn ->
      {:ok, keys, _} = Atanor.Store.list(store, "alarms/")
      Enum.filter(keys, &String.contains?(&1, "/@jobs/"))
    end

    assert [key] = wake.()
    # The copy of the bucket lacks the entry the cell's row names.
    assert :ok = Atanor.Store.delete(store, key)

    ManualClock.advance(world, 200_000)
    assert %{status: 200} = enqueue(node, "a", payload: "second", at: @start + 500_000)

    assert until(fn -> effects(node, "a") == ["first"] end, 30_000)
  end

  defp no_wake?(node) do
    match?(
      {:ok, %{rows: []}},
      Cell.query(node.name, {"jobs", "a"}, "SELECT at_ms FROM _atanor_alarms WHERE worker = '@jobs'")
    )
  end

  test "a failing job retries with backoff and then succeeds" do
    {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000])
    assert %{status: 200} = enqueue(node, "a", payload: "flaky", max: 3)
    assert until(fn -> runs(node, "a") == [1] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [["pending"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    ManualClock.advance(world, 1_000)
    assert until(fn -> runs(node, "a") == [1, 2] end)
    assert effects(node, "a") == ["flaky"]
  end

  test "purging a dead job removes its index object in the store" do
    {node, world} = start(jobs: [max_attempts: 1, dead_retention_ms: 1_000])
    assert %{status: 200} = enqueue(node, "a", payload: "fail", max: 1)

    # A wake-up that fails on a loaded node is retried at a later time of the manual clock, so the clock
    # moves while the test waits. The job is purged only by a later wake-up, which this test causes itself.
    assert until(fn ->
             ManualClock.advance(world, 60_000)

             match?(
               {:ok, %{rows: [["dead"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    # The index object is put after the transaction that marks the job dead commits.
    assert until(fn -> match?({:ok, [_], _}, Atanor.Store.list(Atanor.Store.handle(node.name), "jobs/dead/")) end)
    ManualClock.advance(world, 60_000)
    assert %{status: 200} = enqueue(node, "a", payload: "noop")

    assert until(fn ->
             match?(
               {:ok, %{rows: [[0]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT count(*) FROM _atanor_jobs WHERE state = 'dead'")
             )
           end)

    assert until(fn -> Atanor.Store.list(Atanor.Store.handle(node.name), "jobs/dead/") == {:ok, [], nil} end)
  end

  test "a purge whose index delete is refused keeps the job until the delete succeeds" do
    name = Module.concat(__MODULE__, "Store#{System.unique_integer([:positive])}")
    {:ok, pid} = AlambiqueTestkit.MemoryStore.start_link(name: name)

    # on_exit callbacks run last-in first-out: the node stops, drains into the store, and then the store stops.
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    store =
      Atanor.Test.FlakyDeleteStore.wrap(
        {AlambiqueTestkit.MemoryStore, AlambiqueTestkit.MemoryStore.config(name)},
        "jobs/dead/",
        1
      )

    {node, world} = start(store: store, jobs: [max_attempts: 1, dead_retention_ms: 1_000])
    assert %{status: 200} = enqueue(node, "a", payload: "fail", max: 1)

    assert until(fn ->
             ManualClock.advance(world, 60_000)

             match?(
               {:ok, %{rows: [["dead"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    assert until(fn -> match?({:ok, [_], _}, Atanor.Store.list(Atanor.Store.handle(node.name), "jobs/dead/")) end)

    # Each wake-up purges again; the first delete is refused, a later one succeeds.
    assert until(fn ->
             ManualClock.advance(world, 60_000)
             enqueue(node, "a", payload: "noop")
             Atanor.Store.list(Atanor.Store.handle(node.name), "jobs/dead/") == {:ok, [], nil}
           end)
  end

  test "a transaction enqueues a job together with data" do
    {node, _world} = start()
    assert %{status: 200, body: body} = Req.post!("#{node.url}/tx?key=a", retry: false)
    assert body =~ "{:ok, {:ok,"
    assert until(fn -> effects(node, "a") == ["tx"] end)
    assert {:ok, %{rows: [["committed"]]}} = query(node, "a", "SELECT body FROM notes")
  end

  test "a job over max attempts becomes dead and can be retried" do
    {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2])
    assert %{status: 200} = enqueue(node, "a", payload: "fail", max: 2)
    assert until(fn -> runs(node, "a") == [1] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [["pending"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    ManualClock.advance(world, 1_000)
    assert until(fn -> runs(node, "a") == [1, 2] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [["dead", 2, _]]}},
               Cell.query(
                 node.name,
                 {"jobs", "a"},
                 "SELECT state, attempts, last_error FROM _atanor_jobs"
               )
             )
           end)

    {:ok, %{rows: [[id]]}} = query(node, "a", "SELECT id FROM _atanor_jobs")
    assert :ok = Atanor.Jobs.retry(node.name, {"jobs", "a"}, id)
    ManualClock.advance(world, 2_000)
    assert until(fn -> length(runs(node, "a")) >= 3 end)
  end

  defp heal_table, do: :ets.new(:"heal_#{System.unique_integer([:positive])}", [:public, :set, :named_table])

  def relay(_event, _measurements, meta, test), do: send(test, {:dead, meta})

  defp job_row(node, key), do: query(node, key, "SELECT state, attempts, last_error FROM _atanor_jobs")

  describe "infrastructure errors" do
    test "never consume an attempt, however long they last" do
      {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2])
      table = heal_table()
      assert %{status: 200} = enqueue(node, "a", payload: "heal:#{table}", max: 2)

      # Five times max_attempts: on a handler failure the job would be dead after the second.
      for n <- 1..5 do
        assert until(fn -> length(runs(node, "a")) == n end)
        assert until(fn -> match?({:ok, %{rows: [["pending", 0, _]]}}, job_row(node, "a")) end)
        ManualClock.advance(world, 1_000)
      end

      :ets.insert(table, {:healed, true})
      assert until(fn -> match?({:ok, %{rows: [["done", 1, nil]]}}, job_row(node, "a")) end)
    end

    test "a handler that fails goes dead with cause max_attempts" do
      {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2])
      handler = "dead-#{System.unique_integer([:positive])}"
      test = self()
      :telemetry.attach(handler, [:atanor, :job, :dead], &__MODULE__.relay/4, test)
      on_exit(fn -> :telemetry.detach(handler) end)

      assert %{status: 200} = enqueue(node, "a", payload: "fail", max: 2)
      assert until(fn -> runs(node, "a") == [1] end)
      assert until(fn -> match?({:ok, %{rows: [["pending", 1, _]]}}, job_row(node, "a")) end)
      ManualClock.advance(world, 1_000)

      assert until(fn -> match?({:ok, %{rows: [["dead", 2, ":boom"]]}}, job_row(node, "a")) end)

      assert_receive {:dead, %{cause: :max_attempts}}, 30_000
    end

    test "errors the handler makes up count as attempts, whatever the term" do
      for {payload, error} <- [{"own_timeout", ":timeout"}, {"own_no_quorum", ":no_quorum"}] do
        {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2])
        assert %{status: 200} = enqueue(node, "a", payload: payload, max: 2)
        assert until(fn -> runs(node, "a") == [1] end)
        assert until(fn -> match?({:ok, %{rows: [["pending", 1, _]]}}, job_row(node, "a")) end)
        ManualClock.advance(world, 1_000)
        assert until(fn -> match?({:ok, %{rows: [["dead", 2, ^error]]}}, job_row(node, "a")) end)
      end
    end

    test "a handler that recovers from a failed cell call and then fails for its own reason consumes an attempt" do
      {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2])
      assert %{status: 200} = enqueue(node, "a", payload: "recovered_then_own", max: 2)
      assert until(fn -> runs(node, "a") == [1] end)
      assert until(fn -> match?({:ok, %{rows: [["pending", 1, _]]}}, job_row(node, "a")) end)
      ManualClock.advance(world, 1_000)
      assert until(fn -> match?({:ok, %{rows: [["dead", 2, ":timeout"]]}}, job_row(node, "a")) end)
    end

    test "a cell read that timed out and was passed on does not consume an attempt" do
      {node, world} = start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 1])
      assert %{status: 200} = enqueue(node, "a", payload: "cell_timeout", max: 1)

      for n <- 1..3 do
        assert until(fn -> length(runs(node, "a")) == n end)
        assert until(fn -> match?({:ok, %{rows: [["pending", 0, _]]}}, job_row(node, "a")) end)
        ManualClock.advance(world, 1_000)
      end
    end

    test "a handler that outlasts jobs.timeout_ms consumes an attempt" do
      {node, _world} = start(jobs: [timeout_ms: 200, claim_ms: 1_000, max_attempts: 1])
      assert %{status: 200} = enqueue(node, "a", payload: "slow", max: 1)
      assert until(fn -> match?({:ok, %{rows: [["dead", 1, ":handler_timeout"]]}}, job_row(node, "a")) end)
    end

    test "past infrastructure_timeout_ms the job is dead with cause infrastructure" do
      {node, world} =
        start(jobs: [backoff_ms: 1_000, max_backoff_ms: 1_000, max_attempts: 2, infrastructure_timeout_ms: 3_500])

      handler = "dead-#{System.unique_integer([:positive])}"
      test = self()
      :telemetry.attach(handler, [:atanor, :job, :dead], &__MODULE__.relay/4, test)
      on_exit(fn -> :telemetry.detach(handler) end)

      table = heal_table()
      assert %{status: 200} = enqueue(node, "a", payload: "heal:#{table}", max: 2)

      for n <- 1..4 do
        assert until(fn -> length(runs(node, "a")) == n end)

        assert until(fn ->
                 match?({:ok, %{rows: [[state, 0, _]]}} when state in ["pending", "dead"], job_row(node, "a"))
               end)

        ManualClock.advance(world, 1_000)
      end

      assert until(fn ->
               match?({:ok, %{rows: [["dead", 0, "infrastructure: " <> _]]}}, job_row(node, "a"))
             end)

      assert_receive {:dead, %{cause: :infrastructure, reason: "infrastructure: " <> _}}, 30_000
    end
  end

  test "unique keys conflict until done and then allow a new job" do
    {node, world} = start()
    assert %{body: first} = enqueue(node, "a", payload: "one", unique: "u")
    assert first =~ "{:ok, "
    assert %{body: second} = enqueue(node, "a", payload: "two", unique: "u")
    assert second =~ "{:ok, {:duplicate, "
    assert until(fn -> effects(node, "a") == ["one"] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [["done"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    assert %{body: third} = enqueue(node, "a", payload: "three", unique: "u")
    refute third =~ "duplicate"

    assert until(
             fn ->
               ManualClock.advance(world, 250)
               effects(node, "a") == ["one", "three"]
             end,
             10_000
           )
  end

  test "a full cell refuses a new job" do
    {node, _world} = start(jobs: [max_pending: 1], alarms: [tick_ms: 3_600_000])
    assert %{status: 200} = enqueue(node, "a", payload: "one")
    assert %{body: body} = enqueue(node, "a", payload: "two")
    assert body =~ ":queue_full"
  end

  describe "storage bounds" do
    defp count(node, key, sql) do
      {:ok, %{rows: [[n]]}} = query(node, key, sql)
      n
    end

    test "a cell refuses jobs beyond max_cell_bytes" do
      {node, _world} = start(jobs: [max_cell_bytes: 1_000], alarms: [tick_ms: 3_600_000])
      assert %{body: "{:ok, " <> _} = enqueue(node, "a", payload: String.duplicate("x", 600))
      assert %{body: body} = enqueue(node, "a", payload: String.duplicate("x", 600))
      assert body =~ ":queue_full"
      assert %{body: "{:ok, " <> _} = enqueue(node, "a", payload: String.duplicate("x", 300))
      assert %{body: "{:ok, " <> _} = enqueue(node, "b", payload: String.duplicate("x", 600))
    end

    test "a cell holds at most max_cron schedules" do
      {node, _world} = start(jobs: [max_cron: 3], alarms: [tick_ms: 3_600_000])
      for _ <- 1..5, do: Req.post!("#{node.url}/cron?key=a&expr=*+*+*+*+*", retry: false)
      assert count(node, "a", "SELECT count(*) FROM _atanor_cron") == 3
      assert %{body: body} = Req.post!("#{node.url}/cron?key=a&expr=*+*+*+*+*", retry: false)
      assert body =~ ":too_many_crons"
    end

    test "a cron fire does not go past max_pending" do
      {node, world} = start(jobs: [max_pending: 1])
      assert %{status: 200} = enqueue(node, "a", payload: "later", at: @start + 86_400_000)
      Req.post!("#{node.url}/cron?key=a&expr=*+*+*+*+*", retry: false)
      next = fn -> count(node, "a", "SELECT next_at_ms FROM _atanor_cron") end
      first = next.()

      # The schedule moves on through three fires; none of them adds a job.
      assert until(fn ->
               ManualClock.advance(world, 60_000)
               next.() >= first + 180_000
             end)

      assert count(node, "a", "SELECT count(*) FROM _atanor_jobs") == 1
    end

    test "a finished job does not keep its payload" do
      {node, _world} = start()
      assert %{status: 200} = enqueue(node, "a", payload: String.duplicate("x", 5_000))
      assert until(fn -> count(node, "a", "SELECT count(*) FROM _atanor_jobs WHERE state = 'done'") == 1 end)
      assert count(node, "a", "SELECT sum(length(payload)) FROM _atanor_jobs WHERE state = 'done'") == 0
    end

    test "a cell holds at most max_tombstones forever-unique jobs" do
      {node, _world} = start(jobs: [max_tombstones: 2], alarms: [tick_ms: 3_600_000])
      for u <- ~w(u1 u2), do: assert(%{body: "{:ok, " <> _} = enqueue(node, "a", unique: u, period: "forever"))
      assert %{body: body} = enqueue(node, "a", unique: "u3", period: "forever")
      assert body =~ ":too_many_tombstones"
      assert %{body: "{:ok, " <> _} = enqueue(node, "a", unique: "u3")
    end
  end

  test "terminal jobs are purged after the retention" do
    {node, world} = start(jobs: [retention_ms: 1_000, purge_limit: 10])
    assert %{status: 200} = enqueue(node, "a", payload: "old")
    assert until(fn -> effects(node, "a") == ["old"] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [["done"]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs")
             )
           end)

    ManualClock.advance(world, 2_000)
    assert %{status: 200} = enqueue(node, "a", payload: "new")
    assert until(fn -> effects(node, "a") == ["new", "old"] end)

    assert until(fn ->
             match?(
               {:ok, %{rows: [[1]]}},
               Cell.query(node.name, {"jobs", "a"}, "SELECT count(*) FROM _atanor_jobs")
             )
           end)
  end

  test "a cell that has the due index only gets the done index at its next wake" do
    {node, _world} = start()
    assert %{status: 200} = enqueue(node, "a", payload: "x")
    assert until(fn -> effects(node, "a") == ["x"] end)

    indexes = fn ->
      {:ok, %{rows: rows}} =
        query(node, "a", "SELECT name FROM sqlite_master WHERE name LIKE '_atanor_jobs_%' ORDER BY name")

      List.flatten(rows)
    end

    # The purge relies on the done index to skip the finished jobs.
    assert indexes.() == ["_atanor_jobs_done", "_atanor_jobs_due"]

    assert until(
             fn -> match?({:ok, _}, Cell.execute(node.name, {"jobs", "a"}, "DROP INDEX _atanor_jobs_done")) end,
             30_000
           )

    assert indexes.() == ["_atanor_jobs_due"]

    assert %{status: 200} = enqueue(node, "a", payload: "y")
    assert until(fn -> effects(node, "a") == ["x", "y"] end)
    assert until(fn -> indexes.() == ["_atanor_jobs_done", "_atanor_jobs_due"] end)
  end

  test "job listings show only real jobs and a purge keeps the schema state" do
    {node, world} = start(jobs: [retention_ms: 1_000, purge_limit: 10])
    assert %{status: 200} = enqueue(node, "a", payload: "first")
    assert until(fn -> effects(node, "a") == ["first"] end)

    assert until(fn ->
             match?({:ok, %{rows: [["done"]]}}, Cell.query(node.name, {"jobs", "a"}, "SELECT state FROM _atanor_jobs"))
           end)

    assert {:ok, %{jobs: [%{id: id}]}} = Atanor.Jobs.page(node.name, {"jobs", "a"}, limit: 10)
    refute String.starts_with?(id, "$")

    ManualClock.advance(world, 2_000)
    assert %{status: 200} = enqueue(node, "a", payload: "second")
    assert until(fn -> effects(node, "a") == ["first", "second"] end)

    assert until(fn ->
             match?({:ok, %{rows: [[1]]}}, Cell.query(node.name, {"jobs", "a"}, "SELECT count(*) FROM _atanor_jobs"))
           end)

    assert {:ok, %{jobs: [%{id: second}]}} = Atanor.Jobs.page(node.name, {"jobs", "a"}, limit: 10)
    refute String.starts_with?(second, "$")

    assert {:ok, %{rows: [["_atanor_jobs"]]}} =
             query(node, "a", "SELECT name FROM sqlite_master WHERE type='table' AND name='_atanor_jobs'")

    assert %{status: 200} = enqueue(node, "a", payload: "third")
    assert until(fn -> effects(node, "a") == ["first", "second", "third"] |> Enum.sort() end)
  end

  test "cron schedules a recurring job and advances the schedule" do
    {node, world} = start()
    assert %{status: 200} = Req.post!("#{node.url}/cron?key=a&expr=*%20*%20*%20*%20*", retry: false)
    ManualClock.advance(world, 60_000)
    assert until(fn -> effects(node, "a") == ["cron"] end)
    ManualClock.advance(world, 60_000)
    assert until(fn -> length(effects(node, "a")) >= 2 end)
  end

  describe "cron time zones" do
    defp start_at(start_ms, opts) do
      world = ManualClock.new(start_ms)
      alarms = Keyword.merge([clock: {ManualClock, ManualClock.config(world, 0)}, tick_ms: 20], opts[:alarms] || [])
      node = Node.start(Keyword.merge([workers: [Manifests.jobs("jobs")]], Keyword.put(opts, :alarms, alarms)))
      on_exit(fn -> Node.stop(node) end)
      {node, world}
    end

    test "schedules and fires in an IANA time zone across spring-forward and fall-back DST" do
      # Start at 2026-03-08 06:00:00Z (01:00:00 EST in America/New_York, 1 hour before spring-forward).
      spring_start = DateTime.to_unix(~U[2026-03-08 06:00:00Z], :millisecond)
      {node, world} = start_at(spring_start, jobs: [time_zone_database: Tzdata.TimeZoneDatabase])

      assert %{status: 200, body: "{:ok, " <> _} =
               Req.post!(
                 "#{node.url}/cron?key=spring&expr=30%202%20*%20*%20*&tz=America%2FNew_York",
                 retry: false
               )

      # 02:30 does not exist on 2026-03-08; first fire is 2026-03-09 02:30 EDT (06:30:00Z).
      expected_spring = DateTime.to_unix(~U[2026-03-09 06:30:00Z], :millisecond)

      assert {:ok, %{rows: [["America/New_York", ^expected_spring]]}} =
               query(node, "spring", "SELECT timezone, next_at_ms FROM _atanor_cron")

      # Advance to just before 2026-03-09 06:30Z: still not fired.
      ManualClock.advance(world, expected_spring - spring_start - 1_000)
      assert effects(node, "spring") == []

      # Advance past 2026-03-09 06:30Z: fires once.
      ManualClock.advance(world, 1_000)
      assert until(fn -> effects(node, "spring") == ["cron"] end)

      # Fall-back: start at 2026-11-01 04:00:00Z (00:00:00 EDT in America/New_York).
      fall_start = DateTime.to_unix(~U[2026-11-01 04:00:00Z], :millisecond)
      {node2, world2} = start_at(fall_start, jobs: [time_zone_database: Tzdata.TimeZoneDatabase])

      assert %{status: 200, body: "{:ok, " <> _} =
               Req.post!(
                 "#{node2.url}/cron?key=fall&expr=30%201%20*%20*%20*&tz=America%2FNew_York",
                 retry: false
               )

      first_fire = DateTime.to_unix(~U[2026-11-01 05:30:00Z], :millisecond)
      next_day_fire = DateTime.to_unix(~U[2026-11-02 06:30:00Z], :millisecond)

      assert {:ok, %{rows: [["America/New_York", ^first_fire]]}} =
               query(node2, "fall", "SELECT timezone, next_at_ms FROM _atanor_cron")

      # Advance to first occurrence (01:30 EDT = 05:30Z): fires once and advances past the repeated 01:30 EST.
      ManualClock.advance(world2, first_fire - fall_start)
      assert until(fn -> effects(node2, "fall") == ["cron"] end)

      assert until(fn ->
               match?(
                 {:ok, %{rows: [[^next_day_fire]]}},
                 Cell.query(node2.name, {"jobs", "fall"}, "SELECT next_at_ms FROM _atanor_cron")
               )
             end)

      # Advance past the repeated 01:30 EST (06:30Z): must NOT double-fire.
      ManualClock.advance(world2, 3_600_000)
      assert until(fn -> runs(node2, "fall") == [1] end)
      assert length(effects(node2, "fall")) == 1
    end

    test "rejects invalid time zones at cron registration time" do
      {node, _world} = start(jobs: [time_zone_database: Tzdata.TimeZoneDatabase])

      assert {:error, reason} =
               Cell.transaction(node.name, {"jobs", "badtz"}, fn tx ->
                 Atanor.Jobs.cron(tx, node.name, "jobs", {"jobs", "badtz"}, %{
                   kind: "cron",
                   payload: "",
                   expression: "0 9 * * *",
                   timezone: "Mars/Olympus"
                 })
               end)

      assert inspect(reason) =~ "invalid cron timezone"
      assert inspect(reason) =~ "time_zone_not_found"

      assert {:ok, %{rows: []}} =
               query(node, "badtz", "SELECT name FROM sqlite_master WHERE type = 'table' AND name = '_atanor_cron'")

      # Without a non-UTC time zone database, non-UTC zones are refused at registration time.
      {node_utc, _world_utc} = start(jobs: [time_zone_database: Calendar.UTCOnlyTimeZoneDatabase])

      assert {:error, utc_reason} =
               Cell.transaction(node_utc.name, {"jobs", "utconly"}, fn tx ->
                 Atanor.Jobs.cron(tx, node_utc.name, "jobs", {"jobs", "utconly"}, %{
                   kind: "cron",
                   payload: "",
                   expression: "0 9 * * *",
                   timezone: "America/New_York"
                 })
               end)

      assert inspect(utc_reason) =~ "utc_only_time_zone_database"
    end

    test "migrates a legacy _atanor_cron table without a timezone column" do
      {node, world} = start(jobs: [time_zone_database: Tzdata.TimeZoneDatabase])

      # Simulate an existing cell created before the timezone column existed.
      assert {:ok, _} =
               Cell.transaction(node.name, {"jobs", "legacy"}, fn tx ->
                 Atanor.Jobs.Schema.ensure!(tx)

                 :ok =
                   Alambique.Tx.script(tx, """
                   CREATE TABLE _atanor_cron (
                     id TEXT PRIMARY KEY,
                     worker TEXT NOT NULL,
                     kind TEXT NOT NULL,
                     payload BLOB NOT NULL,
                     expression TEXT NOT NULL,
                     next_at_ms INTEGER NOT NULL,
                     max_attempts INTEGER NOT NULL,
                     unique_key TEXT,
                     idempotency_key TEXT NOT NULL,
                     enabled INTEGER NOT NULL DEFAULT 1,
                     inserted_at_ms INTEGER NOT NULL,
                     last_job_id TEXT
                   );
                   CREATE INDEX _atanor_cron_next ON _atanor_cron(enabled, next_at_ms);
                   """)

                 {:ok, _} =
                   Alambique.Tx.execute(
                     tx,
                     "INSERT INTO _atanor_cron (id, worker, kind, payload, expression, next_at_ms, max_attempts, idempotency_key, enabled, inserted_at_ms) " <>
                       "VALUES ('legacy1', 'jobs', 'cron', ?, '* * * * *', ?, 3, 'legacy1', 1, ?)",
                     [{:blob, "cron"}, @start + 60_000, @start]
                   )

                 _ = Atanor.Jobs.Wake.arm!(tx, node.name, {"jobs", "legacy"}, @start + 60_000)
                 :ok
               end)

      # Advance clock so Claim fires the legacy cron row and runs the column migration.
      ManualClock.advance(world, 60_000)
      assert until(fn -> effects(node, "legacy") == ["cron"] end)

      assert {:ok, %{rows: [["legacy1", "Etc/UTC"]]}} =
               query(node, "legacy", "SELECT id, timezone FROM _atanor_cron WHERE id = 'legacy1'")

      # Registering a new timezone-aware cron on the migrated cell also works.
      assert %{status: 200, body: "{:ok, " <> _} =
               Req.post!(
                 "#{node.url}/cron?key=legacy&expr=0%209%20*%20*%20*&tz=Asia%2FTokyo",
                 retry: false
               )

      assert {:ok, %{rows: [["Etc/UTC"], ["Asia/Tokyo"]]}} =
               query(node, "legacy", "SELECT timezone FROM _atanor_cron ORDER BY inserted_at_ms")
    end
  end

  test "a stop cancels the attempt that outlives stop.jobs_ms before the detector goes" do
    {node, _world} = start(stop: [jobs_ms: 50])
    table = :"gate_#{System.unique_integer([:positive])}"
    :ets.new(table, [:named_table, :public])

    assert %{status: 200} = enqueue(node, "a", payload: "gate:#{table}")

    pid =
      until(fn -> match?([{:gate, _}], :ets.lookup(table, :gate)) && :ets.lookup(table, :gate) |> hd() |> elem(1) end)

    ref = Process.monitor(pid)

    # The runner gives the attempt 50 ms, then the instance cancels it while the tables exist.
    :ok = Node.stop(node)
    send(pid, :go)

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
    assert reason in [:shutdown, :killed], "the attempt crashed instead of being cancelled: #{inspect(reason)}"
    assert :ets.lookup(table, :blocked) == []
  end

  test "a stop gives a running job stop.jobs_ms to finish, and claims no other" do
    {node, _world} = start(stop: [jobs_ms: 600_000])
    table = :"gate_#{System.unique_integer([:positive])}"
    :ets.new(table, [:named_table, :public])
    assert %{status: 200} = enqueue(node, "a", payload: "gate:#{table}")

    pid =
      until(fn -> match?([{:gate, _}], :ets.lookup(table, :gate)) && :ets.lookup(table, :gate) |> hd() |> elem(1) end)

    slots = Process.whereis(Atanor.Jobs.Slots.name(node.name))
    ref = Process.monitor(pid)
    # The supervisor's default 5 s would kill the drain long before a larger stop.jobs_ms.
    config = Atanor.Registry.config(node.name)
    assert %{shutdown: 605_000} = Atanor.Jobs.Drain.child_spec(config)
    stopping = Task.async(fn -> Node.stop(node) end)

    # The slots close while the job still runs: the drain waits, and only the job's end lets the stop go on.
    assert until(fn -> Atanor.Jobs.Slots.closed?(node.name) end)
    assert Process.alive?(slots)
    assert Process.alive?(pid)

    send(pid, :go)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000
    assert :ok = Task.await(stopping, 30_000)
    assert [{:blocked, false}] = :ets.lookup(table, :blocked)
  end
end
