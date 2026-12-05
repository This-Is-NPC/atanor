defmodule Atanor.WasmWit020Test do
  @moduledoc "WIT 0.2.0 interfaces (sql query-strong, job-handler app/infra, feed) and WASM route_key."
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Atanor.Test.Await
  import Atanor.Test.WasmCase

  alias AlambiqueTestkit.ManualClock
  alias Atanor.{Cell, Dispatch, Env, Registry, Request}
  alias Atanor.Test.Manifests

  @start 1_000_000_000_000
  @notes [[1, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)"]]

  defp query(node, cell, sql) do
    until(
      fn ->
        case Cell.query(node.name, cell, sql) do
          {:error, :busy} -> nil
          other -> other
        end
      end,
      30_000
    )
  end

  describe "atanor:cell/sql@0.2.0" do
    test "supports query-strong (verify_lease: true) and all 0.1.0 SQL operations" do
      node =
        start([
          {"sqlv2", "cell_v2", cells: %{"notes" => @notes, "events" => @notes}, partitions: %{"events" => 4}}
        ])

      call = fn op, ns, key, body, extra ->
        headers = [{"x-op", op}, {"x-ns", ns}, {"x-key", key} | extra]
        request(node, "sqlv2", "", method: :post, body: body, headers: headers)
      end

      assert %{status: 200} =
               call.("execute", "notes", "a", "INSERT INTO notes (body) VALUES (?)", [{"x-params", "v1"}])

      assert %{status: 200, body: "[body] v1"} = call.("query-strong", "notes", "a", "SELECT body FROM notes", [])
      assert %{status: 200, body: "[body] v1"} = call.("query", "notes", "a", "SELECT body FROM notes", [])

      assert %{status: 200, body: "[body] v1"} =
               call.("query-bounded", "notes", "a", "SELECT body FROM notes", [{"x-lag", "5000"}])

      assert %{status: 200} =
               call.(
                 "batch",
                 "notes",
                 "a",
                 "INSERT INTO notes (body) VALUES ('v2')\nSELECT count(*) FROM notes",
                 []
               )

      assert %{status: 200, body: "[body] v1|v2"} =
               call.("query-strong", "notes", "a", "SELECT body FROM notes ORDER BY id", [])

      assert %{status: 200, body: "events." <> _} =
               call.("partition", "events", "e1", "", [{"x-partition", "u1"}])

      assert %{status: 403, body: "not granted: other"} =
               call.("query-strong", "other", "a", "SELECT 1", [])
    end
  end

  describe "atanor:worker/job-handler@0.2.0" do
    @job_migrations [
      [
        1,
        [
          "CREATE TABLE fires (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)",
          "CREATE TABLE tries (id INTEGER PRIMARY KEY, attempt INTEGER NOT NULL)"
        ]
      ]
    ]

    defp start_job_v2(job_opts) do
      world = ManualClock.new(@start)
      alarms = [clock: {ManualClock, ManualClock.config(world, 0)}, tick_ms: 20]

      node =
        start(
          [{"wjob2", "job_v2", jobs: true, cells: %{"jobs" => @job_migrations}}],
          alarms: alarms,
          jobs: Keyword.merge([backoff_ms: 1_000, max_backoff_ms: 5_000], job_opts)
        )

      capture([[:atanor, :job, :finished], [:atanor, :job, :dead]])
      {node, world}
    end

    defp enqueue(node, key, payload, opts \\ []) do
      headers = [
        {"x-op", "enqueue"},
        {"x-ns", "jobs"},
        {"x-key", key},
        {"x-kind", "test"},
        {"x-at", to_string(opts[:at] || @start)}
      ]

      headers =
        if opts[:max_attempts],
          do: [{"x-max-attempts", to_string(opts[:max_attempts])} | headers],
          else: headers

      request(node, "wjob2", "", method: :post, body: payload, headers: headers)
    end

    defp job_row(node, key) do
      {:ok, %{rows: rows}} = query(node, {"jobs", key}, "SELECT state, attempts, last_error FROM _atanor_jobs")
      rows
    end

    test "job-error.app burns an attempt while job-error.infra refunds it and retries" do
      {node, world} = start_job_v2(max_attempts: 1, infrastructure_timeout_ms: 60_000)

      # Application error consumes the single allowed attempt and moves to dead.
      assert %{status: 200} = enqueue(node, "app-cell", "app")

      assert_receive {:telemetry, [:atanor, :job, :finished], _,
                      %{worker: "wjob2", infrastructure: false, result: :error, reason: "bad payload", final: true}},
                     10_000

      assert until(fn -> job_row(node, "app-cell") == [["dead", 1, "bad payload"]] end)

      # Infrastructure error refunds the attempt (attempts back to 0) and succeeds on retry.
      assert %{status: 200} = enqueue(node, "infra-cell", "infra-once")

      assert_receive {:telemetry, [:atanor, :job, :finished], _,
                      %{
                        worker: "wjob2",
                        infrastructure: true,
                        result: :error,
                        reason: "temporary outage",
                        final: false
                      }},
                     10_000

      assert until(fn -> job_row(node, "infra-cell") == [["pending", 0, "temporary outage"]] end)

      ManualClock.advance(world, 2_000)

      assert_receive {:telemetry, [:atanor, :job, :finished], _,
                      %{worker: "wjob2", result: :ok, attempt: 1, infrastructure: false}},
                     10_000

      assert until(fn ->
               {:ok, %{rows: rows}} = query(node, {"jobs", "infra-cell"}, "SELECT payload FROM fires")
               rows == [["recovered:attempt=1"]]
             end)
    end

    test "repeated job-error.infra moves job to dead with :infrastructure cause after timeout" do
      {node, world} = start_job_v2(max_attempts: 1, infrastructure_timeout_ms: 2_000, backoff_ms: 1_000)

      assert %{status: 200} = enqueue(node, "dead-infra", "infra")

      assert_receive {:telemetry, [:atanor, :job, :finished], _,
                      %{worker: "wjob2", infrastructure: true, final: false}},
                     10_000

      ManualClock.advance(world, 2_500)

      assert_receive {:telemetry, [:atanor, :job, :dead], _, %{worker: "wjob2", cause: :infrastructure}},
                     10_000

      assert until(fn ->
               match?([["dead", 0, "infrastructure: transient store error"]], job_row(node, "dead-infra"))
             end)
    end
  end

  describe "atanor:cell/feed@0.2.0" do
    test "refuses component importing feed@0.2.0 when bindings.feed is not granted" do
      node = start([])
      m = Manifests.wasm("nofeed", "feed_v2", cells: %{"notes" => @notes}, routes: [{"127.0.0.1", "/nofeed"}])

      assert {:error, {:not_granted, {:import, "atanor:cell/feed@0.2.0"}}} =
               Atanor.Dev.deploy(node.name, m, Path.expand("../fixtures/wasm", __DIR__))
    end

    test "polls feed changes and feed-position, and enforces namespace grants" do
      node =
        start(
          [{"wfeed", "feed_v2", feed: true, cells: %{"notes" => @notes}}],
          alambique: [feed: [window_ms: 1, linger_ms: 0], op_timeout_ms: 50, skew_margin_ms: 0]
        )

      feed_op = fn op, extra, body ->
        request(node, "wfeed", "", method: :post, body: body, headers: [{"x-op", op} | extra])
      end

      assert %{status: 200, body: start_pos} = feed_op.("feed-position", [], "")
      assert start_pos != ""

      assert %{status: 200} =
               feed_op.("execute", [{"x-ns", "notes"}, {"x-key", "c1"}], "INSERT INTO notes (body) VALUES ('hello')")

      body =
        until(
          fn ->
            resp = feed_op.("changes", [{"x-ns", "notes"}, {"x-pos", start_pos}, {"x-limit", "50"}], "")
            if resp.status == 200 and resp.body =~ "change:notes.c1.notes:insert:", do: resp.body
          end,
          10_000
        )

      assert body =~ "body=hello"
      ["next=" <> next_pos | _] = String.split(body, "\n")
      assert next_pos != ""

      # Reading again from next_pos returns no duplicate for the already-read object.
      assert %{status: 200, body: empty} =
               feed_op.("changes", [{"x-ns", "notes"}, {"x-pos", next_pos}, {"x-limit", "50"}], "")

      refute empty =~ "body=hello"

      # Ungranted namespace is refused with 403 not granted.
      assert %{status: 403, body: "not granted: other"} =
               feed_op.("changes", [{"x-ns", "other"}, {"x-limit", "10"}], "")

      # Runtime defense-in-depth: Host.handle denies feed ops when manifest.feed is false.
      {:ok, dep} = Registry.deployment(node.name, "wfeed")
      no_feed_env = Env.new(node.name, %{dep | manifest: %{dep.manifest | feed: false}})
      assert {:error, :not_granted, "feed"} = Atanor.Wasm.Host.handle(no_feed_env, :feed_position, [], 1_000)

      assert {:error, :not_granted, "feed"} =
               Atanor.Wasm.Host.handle(no_feed_env, :feed_changes, ["notes", nil, 10], 1_000)

      # Rewind marker wire encoding.
      rewind = %Atanor.Change.Rewind{
        namespace: "notes",
        cell: "c1",
        from_txid: 5,
        to_txid: 2,
        txid: 6,
        target: {:txid, 2},
        kept: ["_atanor_jobs"],
        at: 1_000,
        id: "rew-1"
      }

      assert {:rewind, "notes", "c1", 5, 2, 6, {:txid, 2}, ["_atanor_jobs"], 1_000, "rew-1"} =
               Atanor.Wasm.Host.wire_feed_entry(rewind)
    end
  end

  describe "declarative route_key for WASM workers" do
    test "routes by path_segment, query, header, static, partitions, and bounded consistency" do
      node =
        start(
          [
            {"byseg", "cell_v2",
             cells: %{"notes" => @notes}, route_key: %{"namespace" => "notes", "from" => %{"path_segment" => 1}}},
            {"byquery", "cell_v2",
             cells: %{"notes" => @notes}, route_key: %{"namespace" => "notes", "from" => %{"query" => "cell"}}},
            {"byhdr", "cell_v2",
             cells: %{"notes" => @notes},
             route_key: %{
               "namespace" => "notes",
               "from" => %{"header" => "x-cell"},
               "consistency" => %{"bounded_ms" => 5_000, "methods" => ["GET"]}
             }},
            {"bystatic", "cell_v2",
             cells: %{"notes" => @notes},
             route_key: %{
               "namespace" => "notes",
               "from" => %{"static" => "singleton"},
               "consistency" => %{"bounded_ms" => 1_000}
             }},
            {"bypart", "cell_v2",
             cells: %{"events" => @notes},
             partitions: %{"events" => 4},
             route_key: %{
               "namespace" => "events",
               "from" => %{"path_segment" => 1},
               "partition_from" => %{"header" => "x-partition"}
             }}
          ],
          namespaces: %{"notes" => ["byseg", "byquery", "byhdr", "bystatic"]}
        )

      env_of = fn name ->
        {:ok, dep} = Registry.deployment(node.name, name)
        Env.new(node.name, dep)
      end

      assert {:ok, {"notes", "alpha"}, :strong} =
               Dispatch.route(env_of.("byseg"), %Request{path: "/byseg/alpha/sub"})

      assert :none = Dispatch.route(env_of.("byseg"), %Request{path: "/byseg"})

      assert {:ok, {"notes", "q1"}, :strong} =
               Dispatch.route(env_of.("byquery"), %Request{path: "/byquery", query: "foo=1&cell=q1"})

      assert :none = Dispatch.route(env_of.("byquery"), %Request{path: "/byquery", query: "foo=1"})
      assert :none = Dispatch.route(env_of.("byquery"), %Request{path: "/byquery", query: ""})
      assert {:error, :invalid_key} = Dispatch.route(env_of.("byquery"), %Request{path: "/byquery", query: "cell=%ZZ"})

      assert {:ok, {"notes", "h1"}, {:bounded, 5_000}} =
               Dispatch.route(env_of.("byhdr"), %Request{method: "GET", path: "/byhdr", headers: [{"x-cell", "h1"}]})

      assert {:ok, {"notes", "h1"}, :strong} =
               Dispatch.route(env_of.("byhdr"), %Request{method: "POST", path: "/byhdr", headers: [{"x-cell", "h1"}]})

      assert {:ok, {"notes", "singleton"}, {:bounded, 1_000}} =
               Dispatch.route(env_of.("bystatic"), %Request{method: "POST", path: "/bystatic"})

      assert {:ok, {"events", part_key}, :strong} =
               Dispatch.route(env_of.("bypart"), %Request{path: "/bypart/ev1", headers: [{"x-partition", "u9"}]})

      assert String.ends_with?(part_key, ".ev1")

      assert :none = Dispatch.route(env_of.("bypart"), %Request{path: "/bypart/ev1", headers: []})

      # Bounded GET rejects SQL writes with read_only; strong POST succeeds.
      assert %{status: 200} =
               request(node, "byhdr", "",
                 method: :post,
                 body: "INSERT INTO notes (body) VALUES ('ok')",
                 headers: [{"x-cell", "h1"}, {"x-op", "execute"}, {"x-ns", "notes"}, {"x-key", "h1"}]
               )

      assert %{status: 500, body: "failed: :read_only"} =
               request(node, "byhdr", "",
                 method: :get,
                 body: "INSERT INTO notes (body) VALUES ('nope')",
                 headers: [{"x-cell", "h1"}, {"x-op", "execute"}, {"x-ns", "notes"}, {"x-key", "h1"}]
               )

      # Invalid placement key returns 400 invalid_key.
      assert %{status: 400} =
               request(node, "byseg", "/bad!key",
                 method: :get,
                 headers: [{"x-op", "query"}, {"x-ns", "notes"}, {"x-key", "a"}]
               )
    end
  end

  describe "pure WASM route-key@0.2.0" do
    test "refuses component missing route-key@0.2.0 export when route_key is wasm" do
      node = start([])

      m =
        Manifests.wasm("nork", "cell_v2",
          cells: %{"notes" => @notes},
          route_key: "wasm",
          routes: [{"127.0.0.1", "/nork"}]
        )

      assert {:error, {:missing_export, "atanor:worker/route-key@0.2.0"}} =
               Atanor.Dev.deploy(node.name, m, Path.expand("../fixtures/wasm", __DIR__))
    end

    test "routes with empty grants (denying SQL inside route-key), validates grants, and enforces CPU limits" do
      node =
        start(
          [
            {"wrk", "routed_v2",
             cells: %{"notes" => @notes, "events" => @notes},
             partitions: %{"events" => 4},
             route_key: %{"wasm" => true, "cpu_ms" => 50, "timeout_ms" => 200}}
          ],
          wasm: [route_key_cpu_ms: 50, route_key_timeout_ms: 200]
        )

      capture([[:atanor, :wasm, :limit], [:atanor, :wasm, :invoke]])

      {:ok, dep} = Registry.deployment(node.name, "wrk")
      env = Env.new(node.name, dep)

      # Normal routing and :none.
      assert {:ok, {"notes", "alpha"}, :strong} = Dispatch.route(env, %Request{path: "/wrk/alpha"})
      assert :none = Dispatch.route(env, %Request{path: "/wrk", headers: [{"x-mode", "none"}]})

      # Partitioned routing.
      assert {:ok, {"events", part_key}, :strong} =
               Dispatch.route(env, %Request{
                 path: "/wrk/ev1",
                 headers: [{"x-mode", "partitioned"}, {"x-ns", "events"}, {"x-partition", "p1"}]
               })

      assert String.ends_with?(part_key, ".ev1")

      # Bounded consistency routing.
      assert {:ok, {"notes", "b1"}, {:bounded, 5_000}} =
               Dispatch.route(env, %Request{path: "/wrk/b1", headers: [{"x-mode", "bounded"}]})

      # SQL attempted inside route-key is denied by the empty grant set.
      assert {:ok, {"notes", "sql-denied"}, :strong} =
               Dispatch.route(env, %Request{path: "/wrk/any", headers: [{"x-mode", "try-sql"}]})

      # Returning an ungranted namespace is rejected by Dispatch.validate/2.
      assert {:error, {:bad_route_key, _}} =
               Dispatch.route(env, %Request{path: "/wrk/any", headers: [{"x-mode", "ungranted"}]})

      assert %{status: 500} = request(node, "wrk", "/any", headers: [{"x-mode", "ungranted"}])

      # Bounded route refuses writes, allows query-strong.
      assert %{status: 200} =
               request(node, "wrk", "/b1",
                 method: :post,
                 body: "INSERT INTO notes (body) VALUES ('saved')",
                 headers: [{"x-op", "execute"}]
               )

      assert %{status: 500, body: "failed: :read_only"} =
               request(node, "wrk", "/b1",
                 method: :post,
                 body: "INSERT INTO notes (body) VALUES ('blocked')",
                 headers: [{"x-mode", "bounded"}, {"x-op", "execute"}]
               )

      assert %{status: 200, body: "[body] saved"} =
               request(node, "wrk", "/b1",
                 method: :get,
                 body: "SELECT body FROM notes",
                 headers: [{"x-mode", "bounded"}, {"x-op", "query-strong"}]
               )

      # Spinning route-key is stopped by the tight route_key_cpu_ms limit.
      assert %{status: 500} = request(node, "wrk", "/spin", headers: [{"x-mode", "spin"}])
      assert_receive {:telemetry, [:atanor, :wasm, :limit], _, %{worker: "wrk", call: :route_key, limit: :cpu}}, 5_000
    end
  end
end
