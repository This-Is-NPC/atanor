defmodule Atanor.StoreLogTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  defp emit(event, measurements, meta) do
    capture_log(fn -> :telemetry.execute([:alambique | event], measurements, meta) end)
  end

  defp finch(event, duration_ms, meta, request \\ Finch.build(:get, "http://store:8333/bucket/key")) do
    measurements = %{duration: System.convert_time_unit(duration_ms, :millisecond, :native)}
    meta = Map.put(meta, :request, request)
    capture_log(fn -> :telemetry.execute([:finch | event], measurements, meta) end)
  end

  test "an open breaker is logged with its location and reason, and its closing too" do
    meta = %{instance: :x, location: "s3://bucket", reason: :failures}
    log = emit([:store, :breaker, :open], %{cooldown_ms: 5_000}, meta)
    assert log =~ "store breaker open for 5000 ms (:failures): s3://bucket"

    log = emit([:store, :breaker, :close], %{}, Map.delete(meta, :reason))
    assert log =~ "store breaker closed: s3://bucket"
  end

  test "the feed breaker of a location says so when it opens, closes and counts a failure" do
    meta = %{instance: :x, location: "s3://bucket", reason: :failures, class: :feed}
    log = emit([:store, :breaker, :open], %{cooldown_ms: 5_000}, meta)
    assert log =~ "store feed breaker open for 5000 ms (:failures): s3://bucket"

    log = emit([:store, :breaker, :close], %{}, Map.delete(meta, :reason))
    assert log =~ "store feed breaker closed: s3://bucket"

    failure = %{meta | reason: :timeout} |> Map.merge(%{operation: :get, counted: true})
    assert emit([:store, :failure], %{}, failure) =~ "reason=:timeout counted=true breaker=feed"
    default_log = emit([:store, :failure], %{}, %{failure | class: :default})
    assert default_log =~ "reason=:timeout counted=true"
    refute default_log =~ "breaker=feed"
  end

  test "a store failure is logged with its operation, reason and whether the breaker counted it" do
    meta = %{instance: :x, location: "s3://bucket", operation: :head, reason: {:http, 503}, counted: true}
    log = emit([:store, :failure], %{}, meta)
    assert log =~ "store failure: :head on s3://bucket: reason={:http, 503} counted=true"

    log = emit([:store, :failure], %{}, %{meta | operation: :put, reason: :local, counted: false})
    assert log =~ "store failure: :put on s3://bucket: reason=:local counted=false"
  end

  test "a crashed store failure is logged with its kind and detail" do
    meta = %{instance: :x, location: "s3://bucket", operation: :list, reason: :crashed, counted: true}

    log = emit([:store, :failure], %{}, Map.merge(meta, %{kind: :exit, detail: :pool_checkout_timeout}))
    assert log =~ "reason=:crashed kind=:exit detail=:pool_checkout_timeout counted=true"

    log = emit([:store, :failure], %{}, Map.merge(meta, %{kind: :error, detail: "%RuntimeError{message: \"boom\"}"}))
    assert log =~ "kind=:error detail=%RuntimeError{message: \"boom\"} counted=true"

    log = emit([:store, :failure], %{}, Map.merge(meta, %{kind: nil, detail: nil, reason: :transport}))
    assert log =~ "reason=:transport counted=true"
    refute log =~ "kind="
  end

  test "a store error of a request that reached the store is logged with its reason" do
    reason = {:request_crashed, :exit, :timeout}

    log = emit([:cell, :upload_retry], %{delay_ms: 100}, %{cell: "a.1", reason: reason})
    assert log =~ "store error: upload of a.1 failed (retry in 100 ms): {:request_crashed, :exit, :timeout}"

    assert emit([:lease, :renew], %{}, %{cell: "a.1", result: :error, reason: {:http, 500, ""}}) =~
             "store error: lease renew of a.1 failed: {:http, 500, \"\"}"

    assert emit([:replication, :sync], %{}, %{cell: "a.1", result: :error, reason: :timeout}) =~
             "store error: sync of a.1 failed: :timeout"
  end

  test "an HTTP request that failed, raised or was slow is logged with its target and time" do
    error = %Mint.TransportError{reason: :closed}

    assert finch([:request, :stop], 12, %{result: {:error, error}}) =~
             "HTTP request GET store:8333/bucket/ failed after 12 ms: socket closed"

    assert finch([:request, :exception], 30, %{kind: :exit, reason: :timeout}) =~
             "HTTP request of GET store:8333/bucket/ raised after 30 ms: {:exit, :timeout}"

    assert finch([:queue, :exception], 5000, %{kind: :exit, reason: :timeout}) =~
             "HTTP queue of GET store:8333/bucket/ raised after 5000 ms"

    assert finch([:request, :stop], 1500, %{result: {:ok, %{status: 200}}}) =~
             "HTTP request GET store:8333/bucket/ took 1500 ms"

    assert finch([:request, :stop], 20, %{result: {:ok, %{status: 200}}}) == ""
  end

  test "a slow request names its operation and the first folders of its key, never the object or the query" do
    ok = %{result: {:ok, %{status: 200}}}

    list =
      "http://store:8333/atanor/?list-type=2&prefix=atanor%2Falarms%2F&max-keys=1000&start-after=atanor%2Falarms%2F0029921271%2Fx"

    log = finch([:request, :stop], 2134, ok, Finch.build(:get, list))
    assert log =~ "HTTP request LIST store:8333/atanor/?prefix=atanor/alarms/ took 2134 ms"
    refute log =~ "0029921271"

    cell = "http://store:8333/atanor/atanor/cells/rooms/s1-15/db?X-Amz-Signature=abc"
    log = finch([:request, :stop], 1500, ok, Finch.build(:put, cell))
    assert log =~ "HTTP request PUT store:8333/atanor/atanor/cells/ took 1500 ms"
    refute log =~ "s1-15"
    refute log =~ "Signature"

    assert finch([:request, :stop], 1200, ok, Finch.build(:head, "http://store:8333/b/k")) =~
             "HTTP request HEAD store:8333/b/ took 1200 ms"
  end

  test "a request refused by an open breaker, and a success, are not logged" do
    assert emit([:cell, :upload_retry], %{delay_ms: 1}, %{cell: "a.1", reason: :store_unavailable}) == ""
    assert emit([:lease, :renew], %{}, %{cell: "a.1", result: :ok, epoch: 1}) == ""
    assert emit([:replication, :sync], %{}, %{cell: "a.1", result: :ok}) == ""
  end

  test "the handler is attached when the application starts and can be detached" do
    assert Enum.any?(:telemetry.list_handlers([:alambique, :store, :breaker, :open]), &(&1.id == "atanor-store-log"))
    :ok = Atanor.StoreLog.detach()
    refute Enum.any?(:telemetry.list_handlers([:alambique, :store, :breaker, :open]), &(&1.id == "atanor-store-log"))
    :ok = Atanor.StoreLog.attach()
  end

  test "breaker open logs first_failure and opened_by metadata when present" do
    same = %{reason: {:http, 503}, class: :http, operation: :get}
    meta = %{instance: :x, location: "default", reason: :failures, first_failure: same, opened_by: same}

    assert emit([:store, :breaker, :open], %{cooldown_ms: 5_000}, meta) =~
             "store breaker open for 5000 ms (:failures): default cause=:get/{:http, 503}"

    first = %{reason: :timeout_recv, class: :timeout, operation: :put}
    opened = %{reason: {:http, 503}, class: :http, operation: :get}
    diff_meta = %{meta | first_failure: first, opened_by: opened}

    assert emit([:store, :breaker, :open], %{cooldown_ms: 5_000}, diff_meta) =~
             "first=:put/:timeout_recv opened_by=:get/{:http, 503}"
  end

  defmodule FakeStore do
    @behaviour Alambique.Store

    @impl true
    def location(_), do: "fake"
    @impl true
    def put(fun, _k, _b, _c, _m), do: fun.()
    @impl true
    def get(fun, _k), do: fun.()
    @impl true
    def head(fun, _k), do: fun.()
    @impl true
    def get_range(fun, _k, _o, _l), do: fun.()
    @impl true
    def list(fun, _p, _s, _l), do: fun.()
    @impl true
    def delete(fun, _k), do: fun.()
  end

  test "local overload failures are logged as uncounted and do not trip the store breaker, while real store failures do" do
    alias Alambique.Store.Breaker

    settings = %{failures: 2, cooldown_ms: 5_000, probe_timeout_ms: 10_000, detail_limit: 200, log_interval_ms: 60_000}
    breaker = Breaker.new(settings, %{instance: :overload_test, location: "default", class: :default}, jitter: 0.0)

    local_errors = [
      {:error, {:store_crashed, :exit, {:timeout, {NimblePool, :checkout, []}}}},
      {:error, {:request_crashed, :error, %RuntimeError{message: "Finch was unable to provide a connection"}}},
      {:error, %Req.TransportError{reason: :pool_timeout}},
      {:error, %Finch.Error{reason: :pool_not_available}}
    ]

    for err <- local_errors do
      guarded = {Breaker, %{store: {FakeStore, fn -> err end}, breaker: breaker, feed: breaker}}

      log =
        capture_log(fn ->
          assert ^err = Breaker.get(elem(guarded, 1), "k")
        end)

      assert log =~ "reason=:local"
      assert log =~ "counted=false"
      refute Breaker.open?(breaker)
    end

    # Deadline kills before network I/O or after a non-5xx response also stay local.
    guarded = {Breaker, %{store: {FakeStore, fn -> {:ok, <<>>, %{}} end}, breaker: breaker, feed: breaker}}

    for phase <- [:queued, :checked_out, :received] do
      log = capture_log(fn -> Breaker.timed_out(guarded, {:get, phase}) end)
      assert log =~ "reason=:local counted=false"
      refute Breaker.open?(breaker)
    end

    assert %{state: :closed, failures: 0} = Breaker.status(breaker)

    # Real store failures count, log, and open the breaker with first_failure and opened_by metadata.
    fail_503 = {FakeStore, fn -> {:error, {:http, 503, "busy"}} end}
    fail_timeout = {FakeStore, fn -> {:error, :timeout} end}

    log1 =
      capture_log(fn -> Breaker.put(%{store: fail_timeout, breaker: breaker, feed: breaker}, "k", "v", :any, %{}) end)

    assert log1 =~ "reason=:timeout_recv counted=true"
    refute Breaker.open?(breaker)

    log2 = capture_log(fn -> Breaker.get(%{store: fail_503, breaker: breaker, feed: breaker}, "k") end)
    assert log2 =~ "reason={:http, 503} counted=true"

    assert log2 =~
             "store breaker open for 5000 ms (:failures): default first=:put/:timeout_recv opened_by=:get/{:http, 503}"

    assert Breaker.open?(breaker)

    assert %{
             state: :open,
             failures: 2,
             first_failure: %{reason: :timeout_recv, class: :timeout, operation: :put},
             opened_by: %{reason: {:http, 503}, class: :http, operation: :get}
           } = Breaker.status(breaker)
  end
end
