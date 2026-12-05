defmodule Atanor.Cluster.HTTPStreamTest do
  @moduledoc "Cross-node BEAM chunk-relay streaming, disconnect/crash cleanup, and Admission accounting."
  use ExUnit.Case, async: false

  import Atanor.Test.ClusterCase

  alias Atanor.Test.{Await, Manifests}
  alias AtanorTestkit.Cluster

  @moduletag :cluster
  @moduletag timeout: 120_000

  defp stream_manifest do
    Manifests.probe("stream",
      module: Atanor.Test.StreamWorker,
      cells: %{"notes" => Manifests.notes_migrations()},
      routes: [{"127.0.0.1", "/"}]
    )
  end

  defp pid_header, do: {"x-test-pid", self() |> :erlang.term_to_binary() |> Base.encode64()}

  defp peer_port(cluster, peer), do: cluster |> Cluster.url(peer) |> URI.parse() |> Map.fetch!(:port)

  defp wake_cell(cluster, key) do
    {:ok, {:ok, owner_node}} =
      Cluster.call(cluster, :n1, Atanor.Cell, :owner, [Cluster.instance(cluster), {"notes", key}])

    owner_peer = name_of(cluster, owner_node)
    ingress_peer = Enum.find(Cluster.names(cluster), &(&1 != owner_peer))
    {owner_peer, owner_node, ingress_peer}
  end

  defp in_flight(cluster, peer) do
    {:ok, stats} = Cluster.call(cluster, peer, Atanor.Admission, :stats, [Cluster.instance(cluster)])
    stats.in_flight
  end

  defp mint_open(cluster, peer, path, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", peer_port(cluster, peer), mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    read_head(conn, ref, nil, [])
  end

  defp read_head(conn, ref, status, headers) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 10_000)
    consume_head(parts, conn, ref, status, headers)
  end

  defp consume_head([], conn, ref, status, headers), do: read_head(conn, ref, status, headers)

  defp consume_head([{:status, ref, code} | rest], conn, ref, _, headers),
    do: consume_head(rest, conn, ref, code, headers)

  defp consume_head([{:headers, ref, more} | rest], conn, ref, status, headers),
    do: {conn, ref, status, headers ++ more, rest}

  defp next_data(conn, ref, [{:data, ref, data} | _]), do: {conn, data}
  defp next_data(conn, ref, [_ | rest]), do: next_data(conn, ref, rest)

  defp next_data(conn, ref, []) do
    {:ok, conn, parts} = Mint.HTTP.recv(conn, 0, 10_000)
    next_data(conn, ref, parts)
  end

  defp mint_drain(conn, ref, parts, acc \\ []) do
    case consume_body(parts, ref, acc) do
      {:done, chunks} ->
        {:ok, _} = Mint.HTTP.close(conn)
        {:ok, Enum.reverse(chunks)}

      {:more, chunks} ->
        case Mint.HTTP.recv(conn, 0, 10_000) do
          {:ok, conn, more} ->
            mint_drain(conn, ref, more, chunks)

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

  describe "cross-node streaming via BEAM chunk relay" do
    setup do
      %{cluster: start_cluster(workers: [stream_manifest()])}
    end

    test "streams chunked and SSE responses from remote cell owner to ingress with Admission accounting", %{cluster: c} do
      {_owner_peer, owner_node, ingress} = wake_cell(c, "s1")

      {conn, ref, 200, headers, parts} = mint_open(c, ingress, "/cell/s1/chunks?count=4&delay_ms=25", [pid_header()])
      assert {"x-owner-node", Atom.to_string(owner_node)} in headers
      assert {"transfer-encoding", "chunked"} in headers

      assert_receive {:stream_started, _pid, ^owner_node}, 5_000
      assert in_flight(c, ingress) == 1

      assert {:ok, chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(chunks) == "chunk-1\nchunk-2\nchunk-3\nchunk-4\n"
      assert_receive {:cleaned_up, 4, ^owner_node}, 5_000
      Await.until(fn -> in_flight(c, ingress) == 0 end)

      # SSE over cross-node relay.
      {conn, ref, 200, headers, parts} = mint_open(c, ingress, "/cell/s1/sse?count=2&delay_ms=20")
      assert {"content-type", "text/event-stream"} in headers
      assert {:ok, sse_chunks} = mint_drain(conn, ref, parts)
      sse_body = IO.iodata_to_binary(sse_chunks)
      assert sse_body =~ "data: event-1-#{owner_node}\n\n"
      assert sse_body =~ "data: event-2-#{owner_node}\n\n"

      # Pass-through `%Atanor.HTTP.Stream{}` returned on remote owner relays cleanly.
      {conn, ref, 200, _headers, parts} = mint_open(c, ingress, "/cell/s1/direct-stream?mode=ok", [pid_header()])
      assert_receive {:direct_demand, _, ^owner_node}, 5_000
      assert {:ok, direct_chunks} = mint_drain(conn, ref, parts)
      assert IO.iodata_to_binary(direct_chunks) == "part-1-#{owner_node}\npart-2\n"

      forwarded = events(c, [:atanor, :forward], &(&1.cell == {"notes", "s1"}))
      assert forwarded != []
      assert Enum.all?(forwarded, &(&1.meta.target == owner_node and &1.meta.result == :ok))
    end

    test "mid-stream client disconnect on ingress stops remote owner producer and releases Admission slot", %{
      cluster: c
    } do
      {owner_peer, owner_node, ingress} = wake_cell(c, "disc1")

      {conn, ref, 200, _headers, parts} =
        mint_open(c, ingress, "/cell/disc1/infinite?delay_ms=15&size=64", [pid_header()])

      assert_receive {:stream_started, remote_enum_pid, ^owner_node}, 5_000
      {conn, _first} = next_data(conn, ref, parts)
      assert in_flight(c, ingress) == 1

      # Client disconnects mid-stream on the ingress node.
      {:ok, _} = Mint.HTTP.close(conn)

      assert_receive {:cleaned_up, _produced, ^owner_node}, 5_000

      Await.until(fn ->
        {:ok, alive?} = Cluster.call(c, owner_peer, Process, :alive?, [remote_enum_pid])
        not alive?
      end)

      Await.until(fn -> in_flight(c, ingress) == 0 end)
    end

    test "slow reader on ingress backpressures remote owner producer", %{cluster: c} do
      {_owner_peer, owner_node, ingress} = wake_cell(c, "bp1")

      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", peer_port(c, ingress), [:binary, active: false, recbuf: 4096])
      on_exit(fn -> :gen_tcp.close(sock) end)

      {hdr_name, hdr_val} = pid_header()
      req = "GET /cell/bp1/chunks?count=150&size=65536 HTTP/1.1\r\nhost: 127.0.0.1\r\n#{hdr_name}: #{hdr_val}\r\n\r\n"
      :ok = :gen_tcp.send(sock, req)

      assert_receive {:stream_started, _pid, ^owner_node}, 5_000
      assert {:ok, _initial} = :gen_tcp.recv(sock, 0, 5_000)

      Process.sleep(300)
      produced = drain_produced(0)
      assert produced > 0
      assert produced < 100

      # Closing client stops the paused remote producer cleanly.
      :gen_tcp.close(sock)
      assert_receive {:cleaned_up, _, ^owner_node}, 5_000
      Await.until(fn -> in_flight(c, ingress) == 0 end)
    end

    test "pre-header unavailability on remote owner returns 503 and disposes stream", %{cluster: c} do
      {_owner_peer, _owner_node, ingress} = wake_cell(c, "unavail1")

      {:ok, resp} = request(c, ingress, :get, "/cell/unavail1/unavail-stream", headers: [pid_header()])
      assert resp.status == 503
      assert resp.headers["retry-after"] == ["1"]
      assert Jason.decode!(resp.body) == %{"error" => "unavailable", "reason" => "fenced"}
      assert in_flight(c, ingress) == 0
    end
  end

  describe "peer crash during and before streaming" do
    setup do
      %{cluster: start_cluster(workers: [stream_manifest()], atanor: [takeover: [enabled: false]])}
    end

    test "peer owner crash mid-stream aborts ingress response and releases Admission slot", %{cluster: c} do
      {owner_peer, owner_node, ingress} = wake_cell(c, "crash1")

      {conn, ref, 200, _headers, parts} =
        mint_open(c, ingress, "/cell/crash1/infinite?delay_ms=40&size=32", [pid_header()])

      assert_receive {:stream_started, _pid, ^owner_node}, 5_000
      {conn, _first} = next_data(conn, ref, parts)
      assert in_flight(c, ingress) == 1

      Cluster.kill(c, owner_peer)

      assert {:error, %Mint.TransportError{}, _} = mint_drain(conn, ref, [])
      Await.until(fn -> in_flight(c, ingress) == 0 end)
    end

    test "pre-header owner crash preserves unknown_outcome for POST and retry for GET", %{cluster: c} do
      {owner_peer, owner_node, ingress} = wake_cell(c, "pre1")
      hdr = pid_header()

      post_task =
        Task.async(fn ->
          request(c, ingress, :post, "/cell/pre1/hold-before-stream", headers: [hdr])
        end)

      get_task =
        Task.async(fn ->
          request(c, ingress, :get, "/cell/pre1/hold-before-stream", headers: [hdr])
        end)

      assert_receive {:in_handler, _pid1, ^owner_node}, 5_000
      assert_receive {:in_handler, _pid2, ^owner_node}, 5_000
      Cluster.kill(c, owner_peer)

      assert {:ok, post_resp} = Task.await(post_task, 20_000)
      assert post_resp.status == 503
      assert Jason.decode!(post_resp.body) == %{"error" => "unknown_outcome", "reason" => "unknown_outcome"}

      assert {:ok, get_resp} = Task.await(get_task, 20_000)
      assert get_resp.status == 503
      assert %{"error" => "unavailable", "reason" => reason} = Jason.decode!(get_resp.body)
      assert reason in ["owner_down", "owner_unreachable"]

      Await.until(fn -> in_flight(c, ingress) == 0 end)
    end
  end

  defp drain_produced(acc) do
    receive do
      {:produced, idx, _node} -> drain_produced(max(acc, idx))
    after
      0 -> acc
    end
  end
end
