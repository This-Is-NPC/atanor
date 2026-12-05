defmodule Atanor.WasmSdkTest do
  @moduledoc "Integration tests for real `atanor-sdk`-compiled WASM components (grant minimality, HTTP, SQL 0.2.0, jobs 0.2.0, WebSockets)."
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Atanor.Test.Await

  alias Atanor.Test.WSClient
  alias AtanorTestkit.Node

  @root Path.expand("../..", __DIR__)

  defp build_guest!(guest_rel, artifact_name, dest_dir, dest_name) do
    guest_dir = Path.join(@root, guest_rel)

    {out, status} =
      System.cmd("cargo", ["build", "--release", "--quiet", "--target", "wasm32-wasip2"],
        cd: guest_dir,
        stderr_to_stdout: true
      )

    assert status == 0, "cargo build failed for #{guest_rel}: #{out}"

    target_dir = System.get_env("CARGO_TARGET_DIR") || Path.join(guest_dir, "target")
    src = Path.join([target_dir, "wasm32-wasip2", "release", artifact_name])
    dest = Path.join(dest_dir, dest_name)
    File.cp!(src, dest)
    dest
  end

  defp load_manifest(rel, host, path) do
    @root
    |> Path.join(rel)
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("routes", [%{"http" => %{"host" => host, "path" => path}}])
  end

  defp start_node do
    node = Node.start()
    on_exit(fn -> Node.stop(node) end)
    node
  end

  @tag :tmp_dir
  @tag timeout: 300_000
  test "hello-wasm compiles with zero grants and serves HTTP requests", %{tmp_dir: dir} do
    build_guest!("examples/hello-wasm/guest", "hello_guest.wasm", dir, "hello.wasm")
    manifest = load_manifest("examples/hello-wasm/atanor.json", "127.0.0.1", "/hello")

    node = start_node()
    assert {:ok, _} = Atanor.Dev.deploy(node.name, manifest, dir)

    resp = Req.get!("#{node.url}/hello/world?x=1", retry: false)
    assert resp.status == 200
    assert resp.body == "hello from wasm, you asked for /hello/world?x=1\n"
    assert {"content-type", ["text/plain"]} = Enum.find(resp.headers, fn {k, _} -> k == "content-type" end)
  end

  @tag :tmp_dir
  @tag timeout: 300_000
  test "load-plain enforces sql@0.2.0 grant minimality and serves SQL reads and writes", %{tmp_dir: dir} do
    build_guest!("examples/load-plain/guest", "load_plain_guest.wasm", dir, "load-plain.wasm")
    manifest = load_manifest("examples/load-plain/atanor.json", "127.0.0.1", "/plain")

    node = start_node()

    # Without the cells binding, activation refuses the component for importing sql@0.2.0.
    ungranted = Map.delete(manifest, "bindings")

    assert {:error, {:not_granted, {:import, "atanor:cell/sql@0.2.0"}}} =
             Atanor.Dev.deploy(node.name, ungranted, dir)

    assert {:ok, _} = Atanor.Dev.deploy(node.name, manifest, dir)

    assert %{status: 201, body: %{"ok" => true}} =
             Req.post!("#{node.url}/plain/sdk-1", body: "hello", retry: false)

    assert %{status: 200, body: %{"rows" => 1}} =
             Req.get!("#{node.url}/plain/sdk-1", retry: false)
  end

  @tag :tmp_dir
  @tag timeout: 300_000
  test "scoreboard runs HTTP, SQL 0.2.0, job-handler 0.2.0, and WebSockets end-to-end", %{tmp_dir: dir} do
    build_guest!("examples/scoreboard/guest", "scoreboard_guest.wasm", dir, "scoreboard.wasm")
    manifest = load_manifest("examples/scoreboard/atanor.json", "127.0.0.1", "/rooms")

    node = start_node()
    assert {:ok, _} = Atanor.Dev.deploy(node.name, manifest, dir)

    assert {:ok, client} = WSClient.connect(node.port, "/rooms/r1/live")
    on_exit(fn -> WSClient.close(client) end)

    client = WSClient.send_frame(client, {:text, "join r1"})
    assert {{:text, joined}, client} = WSClient.recv(client, 5_000)
    assert %{"type" => "joined", "room" => "r1"} = Jason.decode!(joined)

    resp = Req.post!("#{node.url}/rooms/r1/scores?id=s1&player=ana&points=15&once=1", retry: false)
    assert resp.status == 201
    assert resp.body == %{"id" => "s1", "room" => "r1"}
    assert {"x-scoreboard-version", ["1"]} = Enum.find(resp.headers, fn {k, _} -> k == "x-scoreboard-version" end)

    # WebSocket receives the live score event.
    assert {{:text, score_event}, _client} = WSClient.recv(client, 5_000)
    assert %{"type" => "score", "id" => "s1", "player" => "ana", "points" => 15} = Jason.decode!(score_event)

    # Background rank job (atanor:worker/job-handler@0.2.0) updates rankings.
    summary =
      until(
        fn ->
          %{status: 200, body: body} = Req.get!("#{node.url}/rooms/r1", retry: false)
          if body["ranked_through"] == 1, do: body
        end,
        10_000
      )

    assert summary["writes"] == 1
    assert summary["rankings"] == [%{"player" => "ana", "rank" => 1, "total" => 15}]
  end
end
