defmodule Atanor.Cluster.StoreOutageReadTest do
  @moduledoc """
  Plain reads of an already-awake cell keep answering during a store outage while the owner's local lease
  is valid (`expires_at_ms - skew_margin_ms`), whereas explicit `verify_lease: true` reads, cold cells, and
  writes fail with 503.
  """
  use ExUnit.Case, async: false

  import Atanor.Test.ClusterCase

  alias Atanor.Test.{Await, Manifests}
  alias AtanorTestkit.Cluster

  @moduletag :cluster
  @moduletag timeout: 120_000

  defp breaker_open?(cluster, node_name) do
    {:ok, breakers} = Cluster.call(cluster, node_name, Atanor.Overview, :store_breakers, [Cluster.instance(cluster)])
    Enum.any?(Map.values(breakers), &(&1.state == "open"))
  end

  defp verified?(cluster, node_name, id, within_ms) do
    {:ok, result} =
      Cluster.call(cluster, node_name, Atanor.Registry, :verified?, [Cluster.instance(cluster), id, within_ms])

    result
  end

  defp open_breaker(cluster, node_name, trip_cell) do
    :ok = Cluster.partition_store(cluster, node_name)

    Await.until(
      fn ->
        _ = request(cluster, node_name, :post, "/c/#{trip_cell}", body: "1")
        breaker_open?(cluster, node_name)
      end,
      10_000
    )
  end

  defp get_json(cluster, via, path) do
    {:ok, resp} = request(cluster, via, :get, path)
    {resp.status, Jason.decode!(resp.body)}
  end

  test "plain reads of an awake cell succeed from any node while the store breaker is open, while verify_lease and writes return 503" do
    owner_check_ms = 150

    cluster =
      start_cluster(
        workers: [Manifests.counter("counter")],
        atanor: [
          routing: [owner_check_ms: owner_check_ms],
          alambique: [breaker: [failures: 1, cooldown_ms: 60_000], lease_ttl_ms: 30_000, skew_margin_ms: 2_000]
        ]
      )

    assert {200, _} = write(cluster, :n1, "a", 1)
    assert {:ok, owner_node} = owner(cluster, :n1, "log", "a")
    owner_name = name_of(cluster, owner_node)
    [peer1, peer2] = Cluster.names(cluster) -- [owner_name]

    {hinted_peer, unhinted_peer} =
      if peer2 == :n1 do
        {peer2, peer1}
      else
        assert {200, %{"rows" => [1]}} = get_json(cluster, peer1, "/c/a")
        {peer1, peer2}
      end

    for n <- Cluster.names(cluster), do: open_breaker(cluster, n, "trip-#{n}")

    # Wait deterministically until the owner's cached lease verification expires past owner_check_ms.
    Await.until(fn -> not verified?(cluster, owner_name, "log.a", owner_check_ms) end, 5_000)

    for via <- [owner_name, hinted_peer, unhinted_peer] do
      assert {200, %{"rows" => [1]}} = get_json(cluster, via, "/c/a")
      assert {200, %{"rows" => [1]}} = get_json(cluster, via, "/c/direct/a")
      assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, via, "/v/a")
    end

    assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, owner_name, "/c/cold")
    assert {503, _} = write(cluster, owner_name, "a", 2)
  end

  test "plain reads succeed after a cell moved off its preferred node when routed through an unhinted peer during a store outage" do
    owner_check_ms = 150

    cluster =
      start_cluster(
        workers: [Manifests.counter("counter")],
        atanor: [
          routing: [owner_check_ms: owner_check_ms],
          rebalance: [enabled: false],
          alambique: [breaker: [failures: 1, cooldown_ms: 60_000], lease_ttl_ms: 30_000, skew_margin_ms: 2_000]
        ]
      )

    assert {200, _} = write(cluster, :n1, "m", 7)
    assert {:ok, initial_owner_node} = owner(cluster, :n1, "log", "m")
    initial_owner = name_of(cluster, initial_owner_node)
    [new_owner, third_peer] = Cluster.names(cluster) -- [initial_owner]

    # Populate a hint on third_peer pointing to initial_owner, then move the cell to new_owner.
    assert {200, %{"rows" => [7]}} = get_json(cluster, third_peer, "/c/m")

    cells = Module.concat(Cluster.instance(cluster), Cells)
    target_node = Cluster.node(cluster, new_owner)

    assert {:ok, {:ok, ^target_node}} =
             Cluster.call(cluster, initial_owner, Alambique, :move, [cells, "log.m", target_node])

    for n <- Cluster.names(cluster), do: open_breaker(cluster, n, "trip-m-#{n}")
    Await.until(fn -> not verified?(cluster, new_owner, "log.m", owner_check_ms) end, 5_000)

    # Both initial_owner (former owner) and third_peer (stale hint) still reach the awake cell on new_owner.
    for via <- [new_owner, initial_owner, third_peer] do
      assert {200, %{"rows" => [7]}} = get_json(cluster, via, "/c/m")
      assert {200, %{"rows" => [7]}} = get_json(cluster, via, "/c/direct/m")
      assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, via, "/v/m")
    end
  end

  test "single-node awake plain reads keep answering past owner_check_ms until the local lease expires" do
    owner_check_ms = 100

    cluster =
      start_cluster(
        names: [:n1],
        workers: [Manifests.counter("counter")],
        atanor: [
          routing: [owner_check_ms: owner_check_ms],
          alambique: [breaker: [failures: 1, cooldown_ms: 60_000], lease_ttl_ms: 2_500, skew_margin_ms: 200]
        ]
      )

    assert {200, _} = write(cluster, :n1, "s", 42)
    open_breaker(cluster, :n1, "trip-s")

    Await.until(fn -> not verified?(cluster, :n1, "log.s", owner_check_ms) end, 1_500)

    assert {200, %{"rows" => [42]}} = get_json(cluster, :n1, "/c/s")
    assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, :n1, "/v/s")
    assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, :n1, "/c/cold")

    # Once the local lease expires (expires_at_ms - skew_margin_ms), plain reads stop answering 200.
    Await.until(
      fn ->
        {status, _} = get_json(cluster, :n1, "/c/s")
        status == 503
      end,
      5_000
    )
  end

  test "opt-in routing.owner_check_fail_closed returns 503 store_unavailable for plain reads during a store outage" do
    owner_check_ms = 150

    cluster =
      start_cluster(
        workers: [Manifests.counter("counter")],
        atanor: [
          routing: [owner_check_ms: owner_check_ms, owner_check_fail_closed: true],
          alambique: [breaker: [failures: 1, cooldown_ms: 60_000], lease_ttl_ms: 30_000, skew_margin_ms: 2_000]
        ]
      )

    assert {200, _} = write(cluster, :n1, "fc", 9)
    assert {:ok, owner_node} = owner(cluster, :n1, "log", "fc")
    owner_name = name_of(cluster, owner_node)
    [peer | _] = Cluster.names(cluster) -- [owner_name]

    for n <- Cluster.names(cluster), do: open_breaker(cluster, n, "trip-fc-#{n}")
    Await.until(fn -> not verified?(cluster, owner_name, "log.fc", owner_check_ms) end, 5_000)

    assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, owner_name, "/c/fc")
    assert {503, %{"reason" => "store_unavailable"}} = get_json(cluster, peer, "/c/fc")
  end
end
