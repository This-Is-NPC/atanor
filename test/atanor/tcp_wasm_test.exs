defmodule Atanor.TCPWasmTest do
  @moduledoc "Opt-in stateless WASM TCP (`atanor:worker/tcp-handler@0.2.0`) tests."
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Atanor.Test.Await

  alias Atanor.{Cell, Config, Daemon, TCP}
  alias Atanor.Test.Manifests
  alias Atanor.Wasm.Native
  alias AtanorTestkit.Node

  @kv [[1, "CREATE TABLE kv (id INTEGER PRIMARY KEY, k TEXT NOT NULL, v TEXT NOT NULL)"]]

  defp start_node(opts \\ []) do
    node =
      Node.start(
        Keyword.merge(
          [
            listeners: %{"echo" => 0, "reject" => 0},
            wasm: [tcp: true]
          ],
          opts
        )
      )

    on_exit(fn -> Node.stop(node) end)
    node
  end

  defp tcp_manifest(name \\ "tcpg", opts \\ []) do
    Manifests.wasm(
      name,
      Keyword.get(opts, :guest, "tcp_v2"),
      Keyword.merge(
        [
          cells: %{"kv" => @kv},
          routes: [{"127.0.0.1", "/#{name}"}],
          tcp: ["echo"]
        ],
        Keyword.delete(opts, :guest)
      )
    )
  end

  defp deploy(node, manifest) do
    Atanor.Dev.deploy(node.name, manifest, Path.expand("test/fixtures/wasm"))
  end

  defp connect(node, listener \\ "echo") do
    {:ok, port} = TCP.port(node.name, listener)
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :line])
    on_exit(fn -> :gen_tcp.close(socket) end)
    socket
  end

  defp recv_line(socket) do
    {:ok, line} = :gen_tcp.recv(socket, 0, 30_000)
    String.trim_trailing(line)
  end

  defp say(socket, text) do
    :ok = :gen_tcp.send(socket, text <> "\r\n")
    recv_line(socket)
  end

  defp closed?(socket), do: :gen_tcp.recv(socket, 0, 15_000) == {:error, :closed}

  defp close_rows(node) do
    {:ok, %{rows: rows}} = Cell.query(node.name, {"kv", "closes"}, "SELECT k, v FROM kv ORDER BY id")
    rows
  end

  describe "opt-in gating and configuration" do
    test "refuses WASM TCP deployments by default when wasm.tcp is false" do
      node = start_node(wasm: [tcp: false])

      assert {:error, :wasm_tcp_disabled} = deploy(node, tcp_manifest())
      assert :error = TCP.port(node.name, "echo")
    end

    test "refuses Ranch TCP routes for WASM even when wasm.tcp is true" do
      node = start_node(listeners: %{"smtp" => [port: 0, protocol: :ranch]})

      assert {:error, {:unsupported_for_wasm, :ranch}} =
               deploy(node, tcp_manifest("wasmranch", tcp: [{"smtp", :ranch}]))
    end

    test "refuses WASM TCP component that does not export tcp-handler@0.2.0" do
      node = start_node()

      assert {:error, {:missing_export, "atanor:worker/tcp-handler@0.2.0"}} =
               deploy(node, tcp_manifest("notcp", guest: "cell_v2"))
    end

    test "validates wasm.tcp and max_tcp_state_bytes in Config and ATANOR_WASM_TCP in Daemon" do
      base = [store: {AlambiqueTestkit.MemoryStore, %{}}, data_dir: "/tmp/atanor-cfg-test"]
      assert Config.build(base).wasm.tcp == false
      assert Config.build(base).wasm.max_tcp_state_bytes == 65_536
      assert Config.build(base ++ [wasm: [tcp: true, max_tcp_state_bytes: 4096]]).wasm.tcp == true

      assert_raise ArgumentError, fn -> Config.build(base ++ [wasm: [tcp: "yes"]]) end
      assert_raise ArgumentError, fn -> Config.build(base ++ [wasm: [max_tcp_state_bytes: 0]]) end

      env = %{
        "ATANOR_STORE" => "s3://bucket",
        "AWS_ACCESS_KEY_ID" => "key",
        "AWS_SECRET_ACCESS_KEY" => "secret",
        "ATANOR_WASM_TCP" => "true"
      }

      assert {:ok, %{opts: opts}} = Daemon.load(env)
      assert opts[:wasm] == [tcp: true]

      assert {:error, [msg]} = Daemon.load(Map.put(env, "ATANOR_WASM_TCP", "maybe"))
      assert msg =~ "ATANOR_WASM_TCP"
    end
  end

  describe "stateless WASM TCP sessions" do
    test "runs echo, split-packet state framing, cell KV access, and releases Wasmtime stores while idle" do
      node = start_node()
      assert {:ok, _} = deploy(node, tcp_manifest())

      socket = connect(node)
      assert recv_line(socket) =~ ~r/\AREADY echo 127\.0\.0\.1:\d+\z/

      # Idle TCP socket holds ZERO live Wasmtime instances.
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)

      # Split a single line across two TCP packets; opaque `state` bytes carry the buffer.
      :ok = :gen_tcp.send(socket, "ECH")
      :ok = :gen_tcp.send(socket, "O hello world\r\n")
      assert recv_line(socket) == "ECHO hello world"

      # Connection id is stable across chunks and usable with cell SQL.
      "CONN " <> conn_id = say(socket, "CONN")
      assert byte_size(conn_id) > 0
      assert say(socket, "CONN") == "CONN " <> conn_id

      assert say(socket, "PUT greeting hi-from-tcp") == "OK"
      assert say(socket, "GET greeting") == "VAL hi-from-tcp"
      assert say(socket, "GET missing") == "MISS"

      # Still idle -> zero live Wasmtime stores held.
      assert until(fn -> Native.stats().live_instances == 0 end, 5_000)

      assert say(socket, "QUIT") == "BYE"
      assert closed?(socket)

      # on-close recorded the worker-initiated close with connection_id.
      assert until(fn -> [conn_id, "worker:0"] in close_rows(node) end, 5_000)
    end

    test "invokes on-close for peer disconnect, idle timeout, and guest error, and handles on-connect close" do
      node = start_node(tcp: [idle_timeout_ms: 150])
      assert {:ok, _} = deploy(node, tcp_manifest("tcpg", tcp: ["echo", "reject"]))

      # 1) on-connect returning directive.close flushes banner and closes immediately.
      rej = connect(node, "reject")
      assert recv_line(rej) == "554 rejected"
      assert closed?(rej)

      # 2) Peer disconnect invokes on-close with reason `peer` and buffered state length.
      s1 = connect(node)
      _ = recv_line(s1)
      "CONN " <> id1 = say(s1, "CONN")
      :ok = :gen_tcp.send(s1, "ECHO sync\r\npartial")
      assert recv_line(s1) == "ECHO sync"
      :gen_tcp.close(s1)
      assert until(fn -> [id1, "peer:7"] in close_rows(node) end, 5_000)

      # 3) Guest error in on-chunk closes connection and runs on-close with reason `error`.
      s2 = connect(node)
      _ = recv_line(s2)
      "CONN " <> id2 = say(s2, "CONN")
      :ok = :gen_tcp.send(s2, "ERR\r\n")
      assert closed?(s2)
      assert until(fn -> [id2, "error:0"] in close_rows(node) end, 5_000)

      # 4) Idle timeout closes connection and runs on-close with reason `timeout`.
      s3 = connect(node)
      _ = recv_line(s3)
      "CONN " <> id3 = say(s3, "CONN")
      assert closed?(s3)
      assert until(fn -> [id3, "timeout:0"] in close_rows(node) end, 5_000)
    end

    test "enforces max_tcp_state_bytes and supports STARTTLS upgrade" do
      cert_dir = Path.join(System.tmp_dir!(), "atanor-wasm-tls-#{System.unique_integer([:positive])}")
      File.mkdir_p!(cert_dir)
      on_exit(fn -> File.rm_rf!(cert_dir) end)

      cert = Path.join(cert_dir, "cert.pem")
      key = Path.join(cert_dir, "key.pem")

      {_, 0} =
        System.cmd("openssl", [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-keyout",
          key,
          "-out",
          cert,
          "-days",
          "1",
          "-subj",
          "/CN=localhost"
        ])

      node =
        start_node(
          listeners: %{
            "echo" => [port: 0, tls_mode: :starttls, tls: [certfile: cert, keyfile: key]]
          },
          wasm: [tcp: true, max_tcp_state_bytes: 1_024]
        )

      assert {:ok, _} = deploy(node, tcp_manifest())

      # Oversized state returned by guest closes the connection cleanly.
      s1 = connect(node)
      _ = recv_line(s1)
      :ok = :gen_tcp.send(s1, "BIGSTATE\r\n")
      assert closed?(s1)

      # STARTTLS upgrades the TCP socket to TLS and continues the same session.
      s2 = connect(node)
      _ = recv_line(s2)
      assert say(s2, "STARTTLS") == "220 TLS"
      {:ok, tls_socket} = :ssl.connect(s2, [verify: :verify_none], 10_000)
      on_exit(fn -> :ssl.close(tls_socket) end)
      :ok = :ssl.send(tls_socket, "ECHO encrypted\r\n")
      assert {:ok, "ECHO encrypted\r\n"} = :ssl.recv(tls_socket, 0, 10_000)
    end
  end
end
