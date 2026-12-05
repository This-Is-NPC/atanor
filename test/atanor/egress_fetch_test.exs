defmodule Atanor.EgressFetchTest do
  use ExUnit.Case, async: true

  alias Atanor.{Env, Request}
  alias Atanor.Test.{HTTPTarget, Manifests}
  alias AtanorTestkit.Node

  # An env of a worker that may fetch `allow`, on a node that lets loopback through.
  defp env(allow, opts \\ []) do
    node =
      Node.start(
        Keyword.merge([workers: [Manifests.probe("w", allow: allow)], allow_private_hosts: ["127.0.0.0/8"]], opts)
      )

    on_exit(fn -> Node.stop(node) end)
    {:ok, deployment} = Atanor.Registry.deployment(node.name, "w")
    Env.new(node.name, deployment)
  end

  defp request(port, path, opts \\ []),
    do: struct!(%Request{host: Keyword.get(opts, :host, "127.0.0.1"), port: port, path: path}, opts)

  # The fetch runs in a task so that a fetch that never returns fails the test instead of hanging it.
  defp fetch(env, request, wait_ms \\ 10_000) do
    task = Task.async(fn -> Env.fetch(env, request) end)
    Task.yield(task, wait_ms) || Task.shutdown(task, :brutal_kill) || :still_running
  end

  describe "response body" do
    setup do
      {_target, port} = HTTPTarget.start(self())
      %{port: port, env: env(["127.0.0.1"])}
    end

    test "is refused above the default cap", %{env: env, port: port} do
      assert {:ok, {:error, :response_too_large}} = fetch(env, request(port, "/big", query: "bytes=20000000"))
    end

    test "is refused above the configured cap, and read below it", %{port: port} do
      env = env(["127.0.0.1"], calls: [fetch_max_bytes: 100_000])
      assert {:ok, {:error, :response_too_large}} = fetch(env, request(port, "/big", query: "bytes=1000000"))
      assert {:ok, {:ok, %{status: 200, body: body}}} = fetch(env, request(port, "/big", query: "bytes=65536"))
      assert byte_size(body) == 65_536
    end
  end

  describe "deadline" do
    setup do
      {_target, port} = HTTPTarget.start(self())
      %{port: port, env: env(["127.0.0.1"], calls: [fetch_timeout_ms: 300])}
    end

    test "ends a response that never completes", %{env: env, port: port} do
      assert {:ok, {:error, :timeout}} = fetch(env, request(port, "/hang"))
    end

    test "is for the whole response, not for each read", %{env: env, port: port} do
      assert {:ok, {:error, :timeout}} = fetch(env, request(port, "/drip"))
    end

    test "is also bounded by the timeout the caller gives", %{port: port} do
      env = env(["127.0.0.1"])
      task = Task.async(fn -> Env.fetch(env, request(port, "/hang"), timeout_ms: 200) end)
      assert {:ok, {:error, :timeout}} = Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill)
    end
  end

  describe "connections" do
    test "to many host names do not start a pool each" do
      {:ok, server} = Bandit.start_link(plug: {HTTPTarget, self()}, port: 0, ip: :any, startup_log: false)
      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      hosts = for i <- 1..40, do: "127.0.1.#{i}"
      env = env(hosts)

      pools = DynamicSupervisor.count_children(Req.FinchSupervisor).active

      for host <- hosts, do: assert({:ok, %{status: 200}} = Env.fetch(env, request(port, "/ok", host: host)))

      assert DynamicSupervisor.count_children(Req.FinchSupervisor).active - pools < 5
    end
  end

  describe "redirects" do
    setup do
      {_a, a} = HTTPTarget.start(self())
      {_b, b} = HTTPTarget.start(self())
      %{a: a, b: b, env: env(["127.0.0.1"])}
    end

    @credentials [{"authorization", "secret"}, {"cookie", "k=v"}, {"proxy-authorization", "p"}, {"x-keep", "1"}]

    test "to another origin do not carry credentials", %{env: env, a: a, b: b} do
      to = URI.encode_www_form("http://127.0.0.1:#{b}/ok")

      assert {:ok, {:ok, %{status: 200}}} =
               fetch(env, request(a, "/redirect-to", query: "to=" <> to, headers: @credentials))

      assert_receive {:target_headers, "/redirect-to", first}
      assert_receive {:target_headers, "/ok", second}
      assert List.keymember?(first, "authorization", 0)

      assert second |> Enum.map(&elem(&1, 0)) |> Enum.filter(&(&1 in ~w(authorization cookie proxy-authorization))) ==
               []

      assert {"x-keep", "1"} in second
    end

    test "within an origin keep them", %{env: env, a: a} do
      assert {:ok, {:ok, %{status: 200}}} = fetch(env, request(a, "/redirect-in", headers: @credentials))
      assert_receive {:target_headers, "/ok", headers}
      assert {"authorization", "secret"} in headers
    end
  end

  describe "streaming fetch" do
    setup do
      {_a, a} = HTTPTarget.start(self())
      {_b, b} = HTTPTarget.start(self())
      %{a: a, b: b, env: env(["127.0.0.1"])}
    end

    @stream_creds [{"authorization", "secret"}, {"cookie", "k=v"}, {"proxy-authorization", "p"}, {"x-keep", "1"}]

    test "streams chunks via fetch_stream/4 and supports early halt", %{env: env, a: a} do
      parent = self()

      assert {:ok, %{status: 200, headers: headers}} =
               Env.fetch_stream(env, request(a, "/chunks", query: "count=4&delay_ms=10"), [], fn chunk ->
                 send(parent, {:chunk, chunk})
                 :cont
               end)

      assert {"x-streamed", "true"} in headers
      received = collect_chunks([])
      assert IO.iodata_to_binary(received) == "chunk-1\nchunk-2\nchunk-3\nchunk-4\n"

      # Early `:halt` stops reading and closes the upstream connection cleanly.
      assert {:ok, %{status: 200}} =
               Env.fetch_stream(env, request(a, "/chunks", query: "count=100&size=4096"), [], fn chunk ->
                 send(parent, {:chunk, chunk})
                 :halt
               end)

      halted_chunks = collect_chunks([])
      assert length(halted_chunks) == 1
    end

    test "returns a lazy streaming Response via fetch_stream/3 and stream: true", %{env: env, a: a} do
      assert {:ok, %Atanor.Response{status: 200, body: {:stream, %Atanor.Egress.Stream{} = stream}}} =
               Env.fetch_stream(env, request(a, "/chunks", query: "count=3"))

      assert stream |> Enum.to_list() |> IO.iodata_to_binary() == "chunk-1\nchunk-2\nchunk-3\n"

      assert {:ok, %Atanor.Response{status: 200, body: {:stream, %Atanor.Egress.Stream{} = stream2}}} =
               Env.fetch(env, request(a, "/chunks", query: "count=10&size=1024"), stream: true)

      assert {:chunk, first, stream2} = Atanor.Egress.next_chunk(stream2)
      assert byte_size(first) > 0
      assert :ok == Atanor.Egress.close_stream(stream2)

      # Enum.take halts early and closes cleanly.
      assert {:ok, %Atanor.Response{body: {:stream, stream3}}} =
               Env.fetch_stream(env, request(a, "/chunks", query: "count=20&size=2048"))

      assert Enumerable.count(stream3) == {:error, Enumerable.Atanor.Egress.Stream}
      assert Enumerable.member?(stream3, "x") == {:error, Enumerable.Atanor.Egress.Stream}
      assert Enumerable.slice(stream3) == {:error, Enumerable.Atanor.Egress.Stream}
      assert length(Enum.take(stream3, 1)) == 1
    end

    test "Egress low-level streaming primitives handle direct fetch_stream, done/close idempotency, 1xx, errors, and callback raise",
         %{a: a} do
      limits = %{deadline: System.monotonic_time(:millisecond) + 5_000, max_bytes: 1_000_000}
      parent = self()

      # Direct `Egress.fetch_stream/4`.
      assert {:ok, %{status: 200}} =
               Atanor.Egress.fetch_stream(request(a, "/chunks", query: "count=2"), {127, 0, 0, 1}, limits, fn chunk ->
                 send(parent, {:chunk, chunk})
                 :ok
               end)

      assert IO.iodata_to_binary(collect_chunks([])) == "chunk-1\nchunk-2\n"

      # Callback raising closes the Mint connection and re-raises.
      assert_raise RuntimeError, "cb_boom", fn ->
        Atanor.Egress.fetch_stream(request(a, "/chunks", query: "count=2"), {127, 0, 0, 1}, limits, fn _chunk ->
          raise "cb_boom"
        end)
      end

      # Already-expired deadline returns `{:error, :timeout}` before connecting.
      expired = %{deadline: System.monotonic_time(:millisecond) - 1, max_bytes: 1_000_000}
      assert {:error, :timeout} = Atanor.Egress.open_stream(request(a, "/ok"), {127, 0, 0, 1}, expired)

      # Unreachable port returns `{:error, {:fetch_failed, _}}`.
      {:ok, tmp_sock} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, closed_port} = :inet.port(tmp_sock)
      :gen_tcp.close(tmp_sock)

      assert {:error, {:fetch_failed, _}} =
               Atanor.Egress.open_stream(request(closed_port, "/ok"), {127, 0, 0, 1}, limits)

      # `next_chunk/1` on a done stream and `close_stream/1` on a closed stream are idempotent.
      {:ok, stream} = Atanor.Egress.open_stream(request(a, "/ok"), {127, 0, 0, 1}, limits)
      {:chunk, "hello", stream} = Atanor.Egress.next_chunk(stream)
      {:done, closed} = Atanor.Egress.next_chunk(stream)
      assert {:done, ^closed} = Atanor.Egress.next_chunk(closed)
      assert :ok == Atanor.Egress.close_stream(closed)

      # Raw TCP upstream: 100 Continue followed by chunked 200 with trailers, and premature EOF before headers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, raw_port} = :inet.port(listen)

      spawn(fn ->
        {:ok, s1} = :gen_tcp.accept(listen, 5_000)
        {:ok, _} = :gen_tcp.recv(s1, 0, 5_000)

        :ok =
          :gen_tcp.send(
            s1,
            "HTTP/1.1 100 Continue\r\n\r\n" <>
              "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n" <>
              "5\r\nhello\r\n0\r\nx-trailer: 1\r\n\r\n"
          )

        :gen_tcp.close(s1)

        {:ok, s2} = :gen_tcp.accept(listen, 5_000)
        {:ok, _} = :gen_tcp.recv(s2, 0, 5_000)
        :gen_tcp.close(s2)
        :gen_tcp.close(listen)
      end)

      assert {:ok, %Atanor.Response{status: 200, body: "hello"}} =
               Atanor.Egress.send_request(request(raw_port, "/100"), {127, 0, 0, 1}, limits)

      assert {:error, {:fetch_failed, _}} =
               Atanor.Egress.open_stream(request(raw_port, "/eof"), {127, 0, 0, 1}, limits)
    end

    test "enforces DNS-pinning SSRF blocks and manifest http.allow", %{a: a} do
      # Without allow_private_hosts, loopback is refused before connecting.
      strict_env = env(["127.0.0.1", "localhost"], allow_private_hosts: [])

      assert {:error, {:private_address, "127.0.0.1", "127.0.0.1"}} =
               Env.fetch_stream(strict_env, request(a, "/chunks"), [], fn _ -> :cont end)

      assert {:error, {:private_address, "localhost", _}} =
               Env.fetch_stream(strict_env, request(a, "/chunks", host: "localhost"))

      # Host outside manifest http.allow is denied.
      assert {:error, {:not_granted, {:http, "example.test"}}} =
               Env.fetch_stream(strict_env, request(a, "/chunks", host: "example.test"))
    end

    test "validates every redirect hop and strips credentials across origins", %{env: env, a: a, b: b} do
      to = URI.encode_www_form("http://127.0.0.1:#{b}/chunks?count=2")
      parent = self()

      assert {:ok, %{status: 200}} =
               Env.fetch_stream(
                 env,
                 request(a, "/redirect-to", query: "to=" <> to, headers: @stream_creds),
                 [],
                 fn chunk ->
                   send(parent, {:chunk, chunk})
                   :cont
                 end
               )

      assert IO.iodata_to_binary(collect_chunks([])) == "chunk-1\nchunk-2\n"
      assert_receive {:target_headers, "/redirect-to", first}
      assert_receive {:target_headers, "/chunks", second}
      assert List.keymember?(first, "authorization", 0)

      assert second |> Enum.map(&elem(&1, 0)) |> Enum.filter(&(&1 in ~w(authorization cookie proxy-authorization))) ==
               []

      assert {"x-keep", "1"} in second

      # Same-origin redirect preserves credentials.
      assert {:ok, %{status: 200}} =
               Env.fetch_stream(env, request(a, "/redirect-in", headers: @stream_creds), [], fn _ -> :cont end)

      assert_receive {:target_headers, "/ok", same_origin}
      assert {"authorization", "secret"} in same_origin

      # Redirect to a disallowed host is refused on the redirect hop.
      assert {:error, {:not_granted, {:http, "localhost"}}} =
               Env.fetch_stream(env, request(a, "/redirect-out"), [], fn _ -> :cont end)

      # Redirect loops stop at max_redirects.
      assert {:error, :too_many_redirects} =
               Env.fetch_stream(env, request(a, "/redirect-loop"), [], fn _ -> :cont end)
    end

    test "enforces cumulative fetch_max_bytes cap mid-stream", %{a: a} do
      capped = env(["127.0.0.1"], calls: [fetch_max_bytes: 100_000])
      parent = self()

      assert {:error, :response_too_large} =
               Env.fetch_stream(capped, request(a, "/big", query: "bytes=1000000"), [], fn chunk ->
                 send(parent, {:chunk, chunk})
                 :cont
               end)

      seen = collect_chunks([])
      assert seen != []
      assert seen |> IO.iodata_to_binary() |> byte_size() <= 100_000

      # Lazy enumerable raises StreamError with reason :response_too_large.
      assert {:ok, %Atanor.Response{body: {:stream, stream}}} =
               Env.fetch_stream(capped, request(a, "/big", query: "bytes=1000000"))

      error = assert_raise Atanor.Egress.StreamError, fn -> Enum.to_list(stream) end
      assert error.reason == :response_too_large
    end

    test "enforces fetch_timeout_ms and caller timeout_ms across headers and streaming chunks", %{a: a} do
      short = env(["127.0.0.1"], calls: [fetch_timeout_ms: 250])

      assert {:error, :timeout} = Env.fetch_stream(short, request(a, "/hang"), [], fn _ -> :cont end)
      assert {:error, :timeout} = Env.fetch_stream(short, request(a, "/drip"), [], fn _ -> :cont end)

      normal = env(["127.0.0.1"])

      assert {:error, :timeout} =
               Env.fetch_stream(normal, request(a, "/drip"), [timeout_ms: 200], fn _ -> :cont end)
    end

    defp collect_chunks(acc) do
      receive do
        {:chunk, data} -> collect_chunks([data | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
  end
end
