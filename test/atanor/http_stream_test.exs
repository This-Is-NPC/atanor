defmodule Atanor.HTTPStreamTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Atanor.{Admission, Daemon, Response}
  alias Atanor.HTTP.Stream, as: HTTPStream
  alias Atanor.HTTP.StreamError
  alias Atanor.Test.{Await, HTTPTarget, Manifests}
  alias AtanorTestkit.Node

  defp start_node(opts \\ []) do
    worker =
      Manifests.probe("stream",
        module: Atanor.Test.StreamWorker,
        cells: %{"notes" => Manifests.notes_migrations()},
        allow: Keyword.get(opts, :allow, ["127.0.0.1"]),
        routes: [{"127.0.0.1", "/"}]
      )

    node_opts =
      opts
      |> Keyword.delete(:allow)
      |> Keyword.put_new(:workers, [worker])
      |> Keyword.put_new(:allow_private_hosts, ["127.0.0.0/8"])

    node = Node.start(node_opts)
    on_exit(fn -> Node.stop(node) end)
    node
  end

  defp pid_header, do: {"x-test-pid", self() |> :erlang.term_to_binary() |> Base.encode64()}

  # Opens a raw Mint HTTP/1.1 connection and reads until headers arrive, returning `{conn, ref, status, headers, parts}`.
  defp mint_open(port, path, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    read_mint_head(conn, ref, nil, [])
  end

  defp read_mint_head(conn, ref, status, headers) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 5_000)
    consume_mint_head(parts, conn, ref, status, headers)
  end

  defp consume_mint_head([], conn, ref, status, headers), do: read_mint_head(conn, ref, status, headers)

  defp consume_mint_head([{:status, ref, code} | rest], conn, ref, _, headers),
    do: consume_mint_head(rest, conn, ref, code, headers)

  defp consume_mint_head([{:headers, ref, more} | rest], conn, ref, status, headers),
    do: {conn, ref, status, headers ++ more, rest}

  # Drains a Mint response until `{:done, ref}` or a transport error; returns `{:ok, chunks}` or `{:error, reason, chunks}`.
  defp mint_drain(conn, ref, initial_parts, acc \\ []) do
    case consume_mint_body(initial_parts, ref, acc) do
      {:done, chunks} ->
        {:ok, _} = Mint.HTTP.close(conn)
        {:ok, Enum.reverse(chunks)}

      {:more, chunks} ->
        case Mint.HTTP.recv(conn, 0, 5_000) do
          {:ok, conn, parts} ->
            mint_drain(conn, ref, parts, chunks)

          {:error, conn, reason, _} ->
            {:ok, _} = Mint.HTTP.close(conn)
            {:error, reason, Enum.reverse(chunks)}
        end
    end
  end

  defp consume_mint_body([], _ref, acc), do: {:more, acc}
  defp consume_mint_body([{:data, ref, data} | rest], ref, acc), do: consume_mint_body(rest, ref, [data | acc])
  defp consume_mint_body([{:done, ref} | _], ref, acc), do: {:done, acc}
  defp consume_mint_body([_ | rest], ref, acc), do: consume_mint_body(rest, ref, acc)

  describe "Atanor.Response streaming validation" do
    test "constructs and validates streaming responses" do
      stream =
        Stream.resource(
          fn -> 0 end,
          fn
            0 -> {["a"], 1}
            1 -> {:halt, 1}
          end,
          fn _ -> :ok end
        )

      resp = Response.stream(200, [{"content-type", "text/plain"}], stream)

      assert Response.streaming?(resp)
      assert Response.valid?(resp)
      assert Response.valid?(Response.stream(["only-source"]))
      refute Response.streaming?(%Response{body: "buffered"})
      refute Response.streaming?(:not_a_response)
      refute Response.valid?(:not_a_response)
      refute Response.valid?(%Response{body: 123})

      assert Response.valid?(Response.stream(200, [], ["a", "b"]))
      assert Response.valid?(Response.stream(200, [], Stream.map([1, 2], &to_string/1)))

      # Maps, ranges, integers, and bad headers are refused.
      refute Response.valid?(Response.stream(200, [], %{"a" => "b"}))
      refute Response.valid?(Response.stream(200, [], 1..5))
      refute Response.valid?(Response.stream(200, [], 123))
      refute Response.valid?(Response.stream(99, [], ["a"]))
      refute Response.valid?(Response.stream(200, [{:atom, "v"}], ["a"]))
    end
  end

  describe "chunked and SSE streaming over Bandit" do
    test "streams chunked responses, iodata chunks, empty-chunk skipping, and strips conflicting headers" do
      node = start_node()

      {conn, ref, 200, headers, parts} = mint_open(node.port, "/chunks?count=4&iodata=1&empties=1&bad_headers=1")
      assert {"transfer-encoding", "chunked"} in headers
      refute List.keymember?(headers, "content-length", 0)
      assert {"content-type", "text/plain"} in headers
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "chunk-1\nchunk-2\nchunk-3\nchunk-4\n"

      # Empty streams complete cleanly with zero body bytes.
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/empty")
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == ""
      assert Admission.stats(node.name).in_flight == 0
    end

    test "streams SSE events incrementally as they are produced" do
      node = start_node()

      {conn, ref, 200, headers, parts} = mint_open(node.port, "/sse?count=3&delay_ms=40")
      assert {"content-type", "text/event-stream"} in headers
      assert {"cache-control", "no-cache"} in headers

      {conn, first_event} = next_mint_data(conn, ref, parts)
      assert first_event =~ "id: 1\ndata: event-1-"

      assert {:ok, rest} = mint_drain(conn, ref, [])
      full = first_event <> IO.iodata_to_binary(rest)
      assert full =~ "id: 2\ndata: event-2-"
      assert full =~ "id: 3\ndata: event-3-"
    end

    test "serves direct Atanor.HTTP.Stream producers (WASM OutgoingBody interface)" do
      node = start_node()

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/direct-stream?mode=ok", [pid_header()])
      assert_receive {:direct_demand, n, _node}, 5_000
      assert n == HTTPStream.default_credits()
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      body = IO.iodata_to_binary(chunks)
      assert body =~ "part-1-"
      assert body =~ "part-2\n"

      # Producer error mid-stream aborts without clean EOF terminator.
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/direct-stream?mode=error")
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)

      # Producer crash mid-stream aborts cleanly and releases Admission slot.
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/direct-stream?mode=crash")
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "proxies streaming outbound Env.fetch_stream directly through Bandit" do
      {_target, target_port} = HTTPTarget.start(self())
      node = start_node(calls: [fetch_max_bytes: 100_000])
      url = URI.encode_www_form("http://127.0.0.1:#{target_port}/chunks?count=3&delay_ms=20")

      {conn, ref, 200, headers, parts} = mint_open(node.port, "/proxy?url=" <> url)
      assert {"x-streamed", "true"} in headers
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "chunk-1\nchunk-2\nchunk-3\n"

      # Upstream exceeding fetch_max_bytes aborts the proxied response mid-stream.
      big_url = URI.encode_www_form("http://127.0.0.1:#{target_port}/big?bytes=500000")
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/proxy?url=" <> big_url)
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end
  end

  describe "backpressure, limits, and timeouts" do
    test "slow-reader backpressure pauses chunk production under bounded credits" do
      node = start_node(http: [stream_max_bytes: 16_777_216])

      # Small TCP receive buffer so the server's socket send buffer fills quickly when we stop reading.
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", node.port, [:binary, active: false, recbuf: 4096])
      on_exit(fn -> :gen_tcp.close(sock) end)

      {hdr_name, hdr_val} = pid_header()
      req = "GET /chunks?count=200&size=65536 HTTP/1.1\r\nhost: 127.0.0.1\r\n#{hdr_name}: #{hdr_val}\r\n\r\n"
      :ok = :gen_tcp.send(sock, req)

      assert_receive {:stream_started, _pid, _node}, 5_000
      # Read headers + first fragment, then stop reading from the TCP socket.
      assert {:ok, _initial} = :gen_tcp.recv(sock, 0, 5_000)

      # Wait briefly for the TCP buffer + credit window to fill, then verify production stalls far below 200.
      Process.sleep(250)
      produced_while_paused = drain_produced_count(0)
      assert produced_while_paused > 0
      assert produced_while_paused < 120

      # Confirm production stays paused while client is not reading.
      Process.sleep(150)
      assert drain_produced_count(0) == 0

      # Resume draining the TCP socket; all 200 chunks complete and cleanup runs.
      drain_tcp(sock)
      assert_receive {:cleaned_up, 200, _node}, 10_000
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "enforces configurable stream_max_bytes cap and cleans up producer" do
      node = start_node(http: [stream_max_bytes: 1_000])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/chunks?count=10&size=300", [pid_header()])
      assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) |> byte_size() <= 1_000
      assert_receive {:cleaned_up, produced, _node}, 5_000
      assert produced < 10
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "enforces configurable stream_timeout_ms total duration cap" do
      node = start_node(http: [stream_timeout_ms: 200, stream_idle_timeout_ms: 5_000])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/infinite?delay_ms=50&size=16", [pid_header()])
      assert {:error, %Mint.TransportError{}, _chunks} = mint_drain(conn, ref, parts)
      assert_receive {:cleaned_up, _produced, _node}, 5_000
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "enforces configurable stream_idle_timeout_ms between chunks" do
      node = start_node(http: [stream_idle_timeout_ms: 150, stream_timeout_ms: 5_000])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/idle?sleep_ms=5000", [pid_header()])
      assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "first\n"
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end
  end

  describe "client disconnect and failure cleanup" do
    test "client disconnect mid-stream promptly stops producer and runs after_fun cleanup" do
      node = start_node()

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/infinite?delay_ms=15&size=64", [pid_header()])
      assert_receive {:stream_started, producer_pid, _node}, 5_000
      {conn, _first} = next_mint_data(conn, ref, parts)

      # Client disconnects mid-stream.
      {:ok, _} = Mint.HTTP.close(conn)

      assert_receive {:cleaned_up, _produced, _node}, 5_000
      Await.until(fn -> not Process.alive?(producer_pid) end)
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "stuck enumerator is forcefully terminated after idle timeout" do
      node = start_node(http: [stream_idle_timeout_ms: 120, stream_timeout_ms: 5_000])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/stuck", [pid_header()])
      assert_receive {:enumerator, enum_pid, _node}, 5_000
      assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "first\n"

      Await.until(fn -> not Process.alive?(enum_pid) end)
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "producer crash and invalid chunk mid-stream abort cleanly without leaking slots" do
      node = start_node()

      log =
        capture_log(fn ->
          {conn, ref, 200, _headers, parts} = mint_open(node.port, "/crash")
          assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
          assert IO.iodata_to_binary(chunks) == "before-crash\n"

          {conn, ref, 200, _headers, parts} = mint_open(node.port, "/invalid-chunk")
          assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
          assert IO.iodata_to_binary(chunks) == "ok\n"
        end)

      assert log =~ "stream crashed"
      assert log =~ "stream yielded an invalid chunk"
      Await.until(fn -> Admission.stats(node.name).in_flight == 0 end)

      # Node stays healthy for subsequent requests.
      assert %{status: 200, body: "buffered-" <> _} = Req.get!(node.url <> "/buffered", retry: false)
    end
  end

  describe "Atanor.HTTP.Stream Enumerable protocol and Plug.Test fallback" do
    test "enumerates, supports early halt cleanup, and raises StreamError on failure" do
      test = self()

      source =
        Stream.resource(
          fn -> 0 end,
          fn i -> {["c#{i}"], i + 1} end,
          fn count -> send(test, {:halted_at, count}) end
        )

      stream = HTTPStream.start_producer(source, self(), credits: 2)
      assert ["c0", "c1", "c2"] == Enum.take(stream, 3)
      assert_receive {:halted_at, _}, 5_000

      ok_stream = HTTPStream.start_producer(["a", "b", "c"], self(), credits: 4)
      assert Enum.to_list(ok_stream) == ["a", "b", "c"]

      # Suspension (`Stream.zip`) and protocol callbacks (`count`, `member?`, `slice`).
      zip_stream = HTTPStream.start_producer(["x", "y", "z"])
      assert Enumerable.count(zip_stream) == {:error, Enumerable.Atanor.HTTP.Stream}
      assert Enumerable.member?(zip_stream, "x") == {:error, Enumerable.Atanor.HTTP.Stream}
      assert Enumerable.slice(zip_stream) == {:error, Enumerable.Atanor.HTTP.Stream}
      assert Stream.zip(zip_stream, 1..2) |> Enum.to_list() == [{"x", 1}, {"y", 2}]

      # Error from producer raises StreamError.
      err_ref = make_ref()

      err_pid =
        spawn(fn ->
          receive do
            {:atanor_stream_demand, ^err_ref, _} ->
              send(test, {:atanor_stream_error, err_ref, :bad_data})
          end
        end)

      err_stream = HTTPStream.new(err_pid, err_ref)
      assert_raise StreamError, ~r/bad_data/, fn -> Enum.to_list(err_stream) end

      # Unexpected producer exit raises StreamError.
      down_ref = make_ref()

      down_pid =
        spawn(fn ->
          receive do
            {:atanor_stream_demand, ^down_ref, _} -> exit(:killed_mid_stream)
          end
        end)

      down_stream = HTTPStream.new(down_pid, down_ref)
      assert_raise StreamError, ~r/producer_down/, fn -> Enum.to_list(down_stream) end
    end

    test "Plug.Test fallback halts conn on mid-stream byte cap" do
      node = start_node(http: [stream_max_bytes: 5])
      conn = Plug.Test.conn(:get, "http://127.0.0.1/chunks?count=3&size=4")
      conn = Atanor.HTTP.call(conn, Atanor.HTTP.init(name: node.name))
      assert conn.halted
      assert conn.status == 200

      # Direct `serve/3` with default opts.
      config = Atanor.Registry.config(node.name)
      conn2 = Plug.Test.conn(:get, "http://127.0.0.1/")
      conn2 = HTTPStream.serve(conn2, Response.stream(200, [], ["hi"]), config)
      assert conn2.state == :chunked
    end

    test "relay_stream, dispose, unstarted cancel, consumer crash, and malformed iodata" do
      test = self()

      # Pass-through relay of an `%HTTPStream{}` through `run_producer/3`: normal, error, upstream DOWN, cancel, consumer DOWN.
      upstream_ok = HTTPStream.start_producer(["r1", "r2"], self(), credits: 2)
      ref_ok = make_ref()
      {relay_pid, relay_mref} = spawn_monitor(HTTPStream, :run_producer, [upstream_ok, self(), ref_ok])
      # Relaying sends upstream chunks to `relay_pid` when `upstream` targets `relay_pid`.
      _ = HTTPStream.cancel(HTTPStream.new(relay_pid, ref_ok, monitor: relay_mref))
      Await.until(fn -> not Process.alive?(relay_pid) end)

      # Relay happy path where upstream sends to relay process.
      relay_done_test = fn mode ->
        rref = make_ref()

        {rpid, rmref} =
          spawn_monitor(fn ->
            up =
              case mode do
                :ok ->
                  HTTPStream.start_producer(["a", "b"], self(), credits: 2)

                :error ->
                  uref = make_ref()
                  me = self()

                  {upid, umref} =
                    spawn_monitor(fn ->
                      receive do
                        {:atanor_stream_demand, ^uref, _} ->
                          send(me, {:atanor_stream_error, uref, :relay_err})
                      end
                    end)

                  HTTPStream.new(upid, uref, monitor: umref)

                :down ->
                  uref = make_ref()

                  {upid, umref} =
                    spawn_monitor(fn ->
                      receive do
                        {:atanor_stream_demand, ^uref, _} -> exit(:up_dead)
                      end
                    end)

                  HTTPStream.new(upid, uref, monitor: umref)

                :consumer_down ->
                  HTTPStream.start_producer(Stream.repeatedly(fn -> "z" end), self(), credits: 2)
              end

            HTTPStream.run_producer(up, test, rref)
          end)

        HTTPStream.new(rpid, rref, monitor: rmref)
      end

      assert Enum.to_list(relay_done_test.(:ok)) == ["a", "b"]
      assert_raise StreamError, ~r/relay_err/, fn -> Enum.to_list(relay_done_test.(:error)) end
      assert_raise StreamError, ~r/producer_down/, fn -> Enum.to_list(relay_done_test.(:down)) end

      # Consumer crash triggers relay cleanup.
      dead_consumer =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      ref_cd = make_ref()

      {rpid_cd, _} =
        spawn_monitor(fn ->
          up = HTTPStream.start_producer(Stream.repeatedly(fn -> "z" end), self(), credits: 2)
          HTTPStream.run_producer(up, dead_consumer, ref_cd)
        end)

      send(dead_consumer, :die)
      Await.until(fn -> not Process.alive?(rpid_cd) end)

      # Consumer crash triggers coordinator cleanup on an Enumerable producer.
      dead_consumer2 =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      coord_stream = HTTPStream.start_producer(Stream.repeatedly(fn -> "z" end), dead_consumer2)
      send(dead_consumer2, :die)
      Await.until(fn -> not Process.alive?(coord_stream.pid) end)

      # Cancel before any demand runs `halt_unstarted`.
      unstarted = HTTPStream.start_producer(["never"], self())
      assert :ok == HTTPStream.cancel(unstarted)
      Await.until(fn -> not Process.alive?(unstarted.pid) end)

      # Malformed iodata list raises ArgumentError inside `to_chunk_binary` and reports `:invalid_chunk`.
      bad_iodata = HTTPStream.start_producer([["ok", :bad_tail]], self())
      assert_raise StreamError, ~r/invalid_chunk/, fn -> Enum.to_list(bad_iodata) end

      # `dispose/1` handles `%HTTPStream{}`, `Enumerable`, and non-enumerables safely.
      disposed_stream = HTTPStream.start_producer(["x"], self())
      assert :ok == HTTPStream.dispose(disposed_stream)
      Await.until(fn -> not Process.alive?(disposed_stream.pid) end)
      assert :ok == HTTPStream.dispose(["a", "b"])
      assert :ok == HTTPStream.dispose(:not_enumerable)
    end
  end

  describe "streaming HTTP configuration" do
    test "validates stream config options and daemon environment variables" do
      base_env = %{
        "ATANOR_STORE" => "s3://bucket/prefix",
        "AWS_ACCESS_KEY_ID" => "AKIAEXAMPLE",
        "AWS_SECRET_ACCESS_KEY" => "secret-key",
        "ATANOR_DATA_DIR" => System.tmp_dir!(),
        "ATANOR_HTTP_STREAM_MAX_BYTES" => "16m",
        "ATANOR_HTTP_STREAM_TIMEOUT_MS" => "120000",
        "ATANOR_HTTP_STREAM_IDLE_TIMEOUT_MS" => "15000"
      }

      assert {:ok, %{opts: opts}} = Daemon.load(base_env)
      config = Atanor.Config.build(opts)
      assert config.http.stream_max_bytes == 16 * 1_048_576
      assert config.http.stream_timeout_ms == 120_000
      assert config.http.stream_idle_timeout_ms == 15_000

      assert_raise ArgumentError, fn ->
        Atanor.Config.build(
          store: {AlambiqueTestkit.MemoryStore, %{}},
          data_dir: System.tmp_dir!(),
          http: [stream_max_bytes: 0]
        )
      end

      assert_raise ArgumentError, fn ->
        Atanor.Config.build(
          store: {AlambiqueTestkit.MemoryStore, %{}},
          data_dir: System.tmp_dir!(),
          http: [stream_idle_timeout_ms: -1]
        )
      end
    end
  end

  defp next_mint_data(conn, ref, [{:data, ref, data} | _rest]), do: {conn, data}
  defp next_mint_data(conn, ref, [_ | rest]), do: next_mint_data(conn, ref, rest)

  defp next_mint_data(conn, ref, []) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 5_000)
    next_mint_data(conn, ref, parts)
  end

  defp drain_produced_count(acc) do
    receive do
      {:produced, idx, _node} -> drain_produced_count(max(acc, idx))
    after
      0 -> acc
    end
  end

  defp drain_tcp(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} ->
        if String.ends_with?(data, "0\r\n\r\n"), do: :ok, else: drain_tcp(sock)

      {:error, _} ->
        :ok
    end
  end
end
