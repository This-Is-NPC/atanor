defmodule Atanor.Partition.Meta do
  @moduledoc false
  # Persisted epoch-versioned partition metadata under `meta/partitions/<namespace>`
  # in the metadata store. Updates use conditional writes (CAS) so epoch flips and
  # write fences are atomic across the cluster.

  alias Atanor.{Registry, Store}

  @prefix "meta/partitions/"
  @scope Atanor.PG
  @broadcast_timeout_ms 5_000

  @type pending :: %{
          reshard_id: String.t(),
          to_epoch: pos_integer,
          to_partitions: pos_integer
        }

  @type t :: %{
          namespace: String.t(),
          epoch: non_neg_integer,
          partitions: pos_integer,
          previous_epoch: non_neg_integer | nil,
          previous_partitions: pos_integer | nil,
          fenced_epoch: non_neg_integer | nil,
          fenced_shards: [non_neg_integer],
          pending: pending | nil,
          updated_at_ms: integer
        }

  @doc "The store key for `namespace`'s partition epoch metadata."
  @spec key(String.t()) :: String.t()
  def key(ns), do: @prefix <> ns

  @doc "Reads the partition metadata record for `namespace` from `store`."
  @spec get(Store.t(), String.t()) :: {:ok, t, String.t()} | {:error, :not_found | term}
  def get(store, ns) do
    with {:ok, body, etag, _meta} <- Store.get(store, key(ns)),
         {:ok, record} <- decode(body) do
      {:ok, record, etag}
    end
  end

  @doc "Lists all persisted partition metadata records in `store`."
  @spec list(Store.t()) :: {:ok, [t]} | {:error, term}
  def list(store), do: list_keys(store, nil, [])

  defp list_keys(store, cursor, acc) do
    with {:ok, keys, next} <- Store.list(store, @prefix, cursor, 1_000),
         {:ok, acc} <- fetch_records(store, keys, acc) do
      if next, do: list_keys(store, next, acc), else: {:ok, Enum.reverse(acc)}
    end
  end

  defp fetch_records(_store, [], acc), do: {:ok, acc}

  defp fetch_records(store, [key | rest], acc) do
    case Store.get(store, key) do
      {:ok, body, _etag, _meta} ->
        case decode(body) do
          {:ok, record} -> fetch_records(store, rest, [record | acc])
          {:error, _} -> fetch_records(store, rest, acc)
        end

      {:error, :not_found} ->
        fetch_records(store, rest, acc)

      {:error, _} = error ->
        error
    end
  end

  @doc "Writes `record` to `store` with conditional write `condition` (`:if_none_match` or `{:if_match, etag}`)."
  @spec put(Store.t(), t, :if_none_match | {:if_match, String.t()}) :: {:ok, String.t()} | {:error, term}
  def put(store, record, condition) do
    Store.put(store, key(record.namespace), encode(record), condition)
  end

  @doc """
  Builds an initial epoch-0 metadata record for a namespace that has no persisted
  `meta/partitions/<namespace>` object yet.
  """
  @spec initial(String.t(), pos_integer, integer) :: t
  def initial(ns, partitions, now_ms) do
    %{
      namespace: ns,
      epoch: 0,
      partitions: partitions,
      previous_epoch: nil,
      previous_partitions: nil,
      fenced_epoch: nil,
      fenced_shards: [],
      pending: nil,
      updated_at_ms: now_ms
    }
  end

  @doc "Applies `record` into the local node's `Registry` ETS table."
  @spec apply_local(atom, t) :: :ok
  def apply_local(instance, record) do
    ets_meta = %{
      epoch: record.epoch,
      partitions: record.partitions,
      fenced_epoch: record.fenced_epoch,
      fenced_shards: MapSet.new(record.fenced_shards),
      pending_epoch: record.pending && record.pending.to_epoch,
      pending_partitions: record.pending && record.pending.to_partitions,
      pending_reshard_id: record.pending && record.pending.reshard_id
    }

    Registry.put_partition_meta(instance, record.namespace, ets_meta)
    :ok
  end

  @doc "Reads `namespace`'s partition metadata from the store and applies it locally."
  @spec sync_namespace(atom, String.t()) :: :ok | {:error, term}
  def sync_namespace(instance, ns) do
    case get(instance, ns) do
      {:ok, record, _etag} ->
        apply_local(instance, record)

      {:error, :not_found} ->
        Registry.delete_partition_meta(instance, ns)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Loads all `meta/partitions/` records from the store and updates the local `Registry`."
  @spec sync_all(atom) :: :ok | {:error, term}
  def sync_all(instance) do
    with {:ok, records} <- list(instance) do
      Enum.each(records, &apply_local(instance, &1))
      :ok
    end
  end

  @doc """
  Applies `record` locally and synchronously pushes it to every live peer sharing
  this instance's store prefix so fences and epoch flips converge before the
  next phase proceeds.
  """
  @spec broadcast(atom, t) :: :ok
  def broadcast(instance, record) do
    apply_local(instance, record)
    prefix = Registry.config(instance).prefix
    members = :pg.get_members(@scope, {Atanor.Deployments, prefix})
    peers = members |> Enum.map(&node/1) |> Enum.uniq() |> Enum.reject(&(&1 == node()))

    _ =
      if peers != [] do
        :erpc.multicall(peers, __MODULE__, :apply_local, [instance, record], @broadcast_timeout_ms)
      end

    for pid <- members, node(pid) != node(), do: send(pid, {:partition_meta_changed, record.namespace})
    :ok
  end

  @doc "JSON-friendly view of `record` for the admin API."
  @spec to_map(t) :: map
  def to_map(record) do
    %{
      "namespace" => record.namespace,
      "epoch" => record.epoch,
      "partitions" => record.partitions,
      "previous_epoch" => record.previous_epoch,
      "previous_partitions" => record.previous_partitions,
      "fenced_epoch" => record.fenced_epoch,
      "fenced_shards" => record.fenced_shards,
      "pending" =>
        if(record.pending,
          do: %{
            "reshard_id" => record.pending.reshard_id,
            "to_epoch" => record.pending.to_epoch,
            "to_partitions" => record.pending.to_partitions
          }
        ),
      "updated_at_ms" => record.updated_at_ms
    }
  end

  defp encode(record), do: record |> to_map() |> Jason.encode!()

  defp decode(body) do
    case Jason.decode(body) do
      {:ok,
       %{
         "namespace" => ns,
         "epoch" => epoch,
         "partitions" => partitions
       } = map}
      when is_binary(ns) and is_integer(epoch) and epoch >= 0 and is_integer(partitions) and partitions > 0 ->
        {:ok,
         %{
           namespace: ns,
           epoch: epoch,
           partitions: partitions,
           previous_epoch: map["previous_epoch"],
           previous_partitions: map["previous_partitions"],
           fenced_epoch: map["fenced_epoch"],
           fenced_shards: map["fenced_shards"] || [],
           pending: decode_pending(map["pending"]),
           updated_at_ms: map["updated_at_ms"] || 0
         }}

      _ ->
        {:error, :invalid_partition_meta}
    end
  end

  defp decode_pending(%{"reshard_id" => id, "to_epoch" => epoch, "to_partitions" => n})
       when is_binary(id) and is_integer(epoch) and epoch > 0 and is_integer(n) and n > 0 do
    %{reshard_id: id, to_epoch: epoch, to_partitions: n}
  end

  defp decode_pending(_), do: nil
end
