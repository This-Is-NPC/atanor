defmodule Atanor.WasmStreamTest do
  @moduledoc "WASM `wasi:http` `OutgoingBody` streaming, backpressure, cancellation, and limits."
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Atanor.Test.Await
  import Atanor.Test.WasmCase

  alias Atanor.{Admission, Cell, Dispatch, Env, Registry, Request, Response}
  alias Atanor.HTTP.Stream, as: HTTPStream
  alias Atanor.Test.Manifests
  alias Atanor.Wasm.Native

  @notes Manifests.notes_migrations()

  defp mint_open(port, path, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    read_head(conn, ref, nil, [])
  end

  defp read_head(conn, ref, status, headers) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 15_000)
    consume_head(parts, conn, ref, status, headers)
  end

  defp consume_head([], conn, ref, status, headers), do: read_head(conn, ref, status, headers)

  defp consume_head([{:status, ref, code} | rest], conn, ref, _, headers),
    do: consume_head(rest, conn, ref, code, headers)

  defp consume_head([{:headers, ref, more} | rest], conn, ref, status, headers),
    do: {conn, ref, status, headers ++ more, rest}

  defp next_data(conn, ref, parts) do
    case Enum.find_value(parts, fn
           {:data, ^ref, bin} when bin != "" -> bin
           _ -> nil
         end) do
      nil ->
        {:ok, conn, more} = Mint.HTTP.recv(conn, 0, 15_000)
        next_data(conn, ref, more)

      bin ->
        {conn, bin}
    end
  end

  defp mint_drain(conn, ref, initial_parts, acc \\ []) do
    case consume_body(initial_parts, ref, acc) do
      {:done, chunks} ->
        {:ok, _} = Mint.HTTP.close(conn)
        {:ok, Enum.reverse(chunks)}

      {:more, chunks} ->
        case Mint.HTTP.recv(conn, 0, 15_000) do
          {:ok, conn, parts} ->
            mint_drain(conn, ref, parts, chunks)

          {:error, conn, reason, _} ->
            {:ok, _} = Mint.HTTP.close(conn)
            {:error, reason, Enum.reverse(chunks)}
        end
    end
  end

  defp consume_body([], _ref, acc), do: {:more, acc}
  defp consume_body([{:data, ref, data} | rest], ref, acc), do: consume_body(rest, ref, [data | acc])
  defp consume_body([{:done, ref} | _], ref, acc), do: {:done, acc}
  defp consume_body([_ | rest], ref, acc), do: consume_body(rest, ref, acc)

  describe "WASM OutgoingBody HTTP streaming" do
    test "streams SSE events incrementally and completes empty SSE cleanly" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])

      t0 = System.monotonic_time(:millisecond)
      {conn, ref, 200, headers, parts} = mint_open(node.port, "/streamer/sse?count=3&delay_ms=60")
      assert {"content-type", "text/event-stream"} in headers
      assert {"transfer-encoding", "chunked"} in headers
      refute List.keymember?(headers, "content-length", 0)

      {conn, first} = next_data(conn, ref, parts)
      first_ms = System.monotonic_time(:millisecond) - t0
      assert first =~ "id: 1\ndata: event-1\n\n"
      # Event 1 arrives incrementally before events 2 and 3 finish sleeping.
      assert first_ms < 250

      assert {:ok, rest} = mint_drain(conn, ref, [])
      full = first <> IO.iodata_to_binary(rest)
      assert full == "id: 1\ndata: event-1\n\nid: 2\ndata: event-2\n\nid: 3\ndata: event-3\n\n"

      # Empty SSE completes cleanly with zero bytes.
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/streamer/empty-sse")
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == ""
      assert until(fn -> Admission.stats(node.name).in_flight == 0 end)
    end

    test "keeps small one-shot responses on the buffered fast path" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}, {"hello", "hello", []}])

      {conn, ref, 200, headers, parts} = mint_open(node.port, "/streamer/small")
      assert {"content-length", "14"} in headers
      refute {"transfer-encoding", "chunked"} in headers
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "small-buffered"

      assert %{status: 200, body: "hello GET /hello/?" <> _} = request(node, "hello", "/")
    end

    test "streams large multi-chunk payloads without full-response buffering" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])

      # 512 KiB (> 64 KiB fast-path threshold) streams chunked across many frames.
      {conn, ref, 200, headers, parts} = mint_open(node.port, "/streamer/chunks?count=32&size=16384")
      assert {"transfer-encoding", "chunked"} in headers
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      body = IO.iodata_to_binary(chunks)
      assert byte_size(body) == 32 * 16_384
      assert binary_part(body, 0, 16_384) == String.duplicate("a", 16_384)
      assert binary_part(body, 31 * 16_384, 16_384) == String.duplicate("f", 16_384)
    end

    test "applies bounded backpressure on a slow reader without blocking other guests" do
      node =
        start([
          {"streamer", "stream_http", cells: %{"notes" => @notes}},
          {"hello", "hello", []}
        ])

      # Open a 1 MiB chunked stream and deliberately pause reading after headers.
      {conn, ref, 200, headers, parts} = mint_open(node.port, "/streamer/chunks?count=64&size=16384")
      assert {"transfer-encoding", "chunked"} in headers

      # While the streaming guest is backpressured, other WASM guests still run freely.
      for _ <- 1..5 do
        assert %{status: 200, body: "hello GET /hello/?" <> _} = request(node, "hello", "/")
      end

      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert byte_size(IO.iodata_to_binary(chunks)) == 64 * 16_384
    end

    test "cancels and drops the guest cleanly when the client disconnects mid-stream" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/streamer/sse?count=200&delay_ms=50")
      {conn, first} = next_data(conn, ref, parts)
      assert first =~ "id: 1"

      # Drop the TCP connection mid-stream.
      {:ok, _} = Mint.HTTP.close(conn)

      assert until(fn -> Admission.stats(node.name).in_flight == 0 end, 5_000)
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)
    end

    test "enforces both http.stream_max_bytes and wasm max_response_bytes mid-stream" do
      # 1) HTTP ingress stream_max_bytes aborts a 256 KiB WASM stream capped at 100 KiB.
      node_http =
        start(
          [{"streamer", "stream_http", cells: %{"notes" => @notes}}],
          http: [stream_max_bytes: 100_000]
        )

      {conn, ref, 200, _headers, parts} = mint_open(node_http.port, "/streamer/chunks?count=16&size=16384")
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)
      assert until(fn -> Admission.stats(node_http.name).in_flight == 0 end, 5_000)

      # 2) Rust WASM max_response_bytes (default 8_000_000) aborts an 8.5 MiB stream
      #    even when http.stream_max_bytes is larger.
      node_wasm =
        start(
          [{"streamer", "stream_http", cells: %{"notes" => @notes}}],
          http: [stream_max_bytes: 16_000_000]
        )

      {conn, ref, 200, _headers, parts} = mint_open(node_wasm.port, "/streamer/chunks?count=130&size=65536")
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)
      assert until(fn -> Admission.stats(node_wasm.name).in_flight == 0 end, 5_000)
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)
    end

    test "supports SQL host calls both before headers and mid-stream" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/streamer/sql-stream?ns=notes&key=s1&count=3")
      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "data: row-1\n\ndata: row-2\n\ndata: row-3\n\n"

      assert {:ok, %{rows: rows}} = Cell.query(node.name, {"notes", "s1"}, "SELECT body FROM notes ORDER BY id")
      assert rows == [["pre-head"], ["row-1"], ["row-2"], ["row-3"]]
    end

    test "aborts cleanly when the guest traps mid-stream" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])

      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/streamer/trap-mid")
      assert {:error, %Mint.TransportError{}, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) =~ "before-trap"
      assert until(fn -> Admission.stats(node.name).in_flight == 0 end, 5_000)
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)
    end

    test "collects streaming responses cleanly across worker-to-worker Env.call and direct Enum.take halt" do
      node =
        start([
          {"streamer", "stream_http", cells: %{"notes" => @notes}, callable_by: ["caller"]},
          {"caller", "caller", workers: ["streamer"]}
        ])

      # Worker-to-worker call from WASM `caller` into streaming WASM `streamer`.
      assert %{status: 200, body: body} =
               request(node, "caller", "",
                 method: :post,
                 headers: [{"x-worker", "streamer"}, {"x-path", "/streamer/sse?count=2&delay_ms=10"}]
               )

      assert body == "200 id: 1\ndata: event-1\n\nid: 2\ndata: event-2\n\n"

      # Direct `Atanor.Dispatch.execute` returns `%Response{body: {:stream, %HTTPStream{}}}`
      # and early `Enum.take/2` halts and cancels the guest cleanly.
      {:ok, dep} = Registry.deployment(node.name, "streamer")
      env = Env.new(node.name, dep)
      req = %Request{method: "GET", host: "127.0.0.1", path: "/streamer/sse", query: "count=50&delay_ms=50"}

      assert {:ok, %Response{status: 200, body: {:stream, %HTTPStream{} = stream}}} =
               Dispatch.execute(env, nil, {:http, req})

      assert [first_chunk] = Enum.take(stream, 1)
      assert first_chunk =~ "id: 1"
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)
    end

    test "handles consumer crash, large demand windows, unknown messages, and mid-stream wall timeout" do
      node = start([{"streamer", "stream_http", cells: %{"notes" => @notes}}])
      {:ok, dep} = Registry.deployment(node.name, "streamer")
      env = Env.new(node.name, dep)

      # 1) Consumer process crash triggers :DOWN cancellation in Atanor.Wasm.Stream.
      parent = self()

      consumer =
        spawn(fn ->
          req = %Request{method: "GET", host: "127.0.0.1", path: "/streamer/sse", query: "count=100&delay_ms=50"}
          {:ok, %Response{body: {:stream, %HTTPStream{} = stream}}} = Dispatch.execute(env, nil, {:http, req})
          send(parent, {:stream_started, stream.pid})
          send(stream.pid, {:atanor_stream_demand, stream.ref, 20})
          send(stream.pid, :unexpected_noise)

          receive do
            {:atanor_stream_chunk, _, _} -> send(parent, :got_first)
          after
            5_000 -> :ok
          end

          receive do
            :die -> exit(:killed)
          end
        end)

      assert_receive {:stream_started, producer_pid}, 5_000
      assert_receive :got_first, 5_000
      prod_mref = Process.monitor(producer_pid)
      Process.exit(consumer, :kill)
      assert_receive {:DOWN, ^prod_mref, :process, ^producer_pid, _}, 5_000
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)

      # 2) Large demand window (> 8) drains all chunks smoothly across window refills.
      req2 = %Request{method: "GET", host: "127.0.0.1", path: "/streamer/chunks", query: "count=20&size=8192"}
      {:ok, %Response{body: {:stream, %HTTPStream{} = stream2}}} = Dispatch.execute(env, nil, {:http, req2})
      big_window = %{stream2 | credits: 24}
      collected = big_window |> Enum.to_list() |> IO.iodata_to_binary()
      assert byte_size(collected) == 20 * 8_192

      # 3) Stream wall-clock timeout aborts cleanly via Atanor.Wasm.Stream.
      short_manifest =
        Manifests.wasm("shortstream", "stream_http",
          cells: %{"shortnotes" => @notes},
          routes: [{"127.0.0.1", "/shortstream"}],
          limits: %{"timeout_ms" => 120}
        )

      {:ok, _} = Atanor.Dev.deploy(node.name, short_manifest, Path.expand("test/fixtures/wasm"))
      {conn, ref, 200, _headers, parts} = mint_open(node.port, "/shortstream/sse?count=100&delay_ms=50")
      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, parts)
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)

      # 4) Cancelling a fast chunked stream while chunks are in flight drains cleanly.
      req3 = %Request{method: "GET", host: "127.0.0.1", path: "/streamer/chunks", query: "count=64&size=8192"}
      {:ok, %Response{body: {:stream, %HTTPStream{} = stream3}}} = Dispatch.execute(env, nil, {:http, req3})
      send(stream3.pid, {:atanor_stream_demand, stream3.ref, 8})
      assert_receive {:atanor_stream_chunk, _, _}, 5_000
      assert :ok = HTTPStream.cancel(stream3, :test_abort)
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)
    end
  end
end
