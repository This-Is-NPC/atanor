defmodule Atanor.Sweeps.Reshard do
  @moduledoc """
  Resumable, crash-safe multi-phase online partition resharding (`n -> 2n`,
  design §4.2) built on `Alambique.clone/4`.

  Each reshard record lives at `reshards/<id>` in the metadata store and tracks
  a single deterministic doubling of a partitioned namespace from epoch `e`
  (`n` shards) to epoch `e + 1` (`2n` shards):

    1. **Prepare & Fence:** Atomically fence writes on epoch `e` and register
       pending epoch `e + 1` in `meta/partitions/<namespace>` (CAS), push the
       fence to all cluster peers, discover every awake and stored source cell
       of epoch `e`, and quiesce/flush each source shard via
       `Alambique.hibernate/3`.
    2. **Clone, Prune & Re-key:** For each source shard `i`, clone into fresh
       epoch-qualified target shards `{e<e+1>-p<i>, e<e+1>-p<i+n>}` via
       `Alambique.clone/4` (treating `:already_exists` idempotently on resume
       and `:not_found` as empty), prune configured tables and split
       `_atanor_jobs`, `_atanor_cron`, and `_atanor_alarms` deterministically
       across the two children, write target `alarms/` index entries, and verify
       row, job, cron, and alarm conservation before checkpointing the shard.
    3. **Atomic Flip & Verify:** Delete old source `alarms/` and `jobs/dead/`
       index entries, atomically flip `meta/partitions/<namespace>` to epoch
       `e + 1` (`2n` partitions, fence cleared) via CAS, push the new epoch to
       all cluster peers, and record the final conservation summary.

  A coordinator crash or transient store partition leaves the checkpoint intact
  so another cluster node (automatically via `Atanor.Sweeps.Manager` once the
  driver lease expires or the driver node is confirmed down, or explicitly via
  `resume/3`) resumes idempotently without losing or duplicating writes, jobs,
  or alarms.
  """

  require Logger

  alias Atanor.{Alarms, Cell, Detector, Partition, Registry, Restore, Store, Takeover, Tasks}
  alias Atanor.Deployments.Watcher
  alias Atanor.Partition.Meta, as: PartitionMeta
  alias Atanor.Sweeps.Reshard.Shard

  @prefix "reshards/"
  @id_pattern ~r/\Ars-[0-9a-f]+\z/
  @ident_pattern ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @default_timeout_ms 30_000
  @default_lease_ms 10_000
  @default_retry_ms 150
  @default_stall_ms 60_000
  @stale_work_ms 3_600_000
  @page_size 100

  @type error ::
          :invalid_namespace
          | :not_partitioned
          | :not_found
          | :already_running
          | :invalid_state
          | {:max_partitions_exceeded, String.t(), pos_integer, pos_integer}
          | {:invalid, String.t()}
          | {:store, term}

  @doc """
  Starts an online `n -> 2n` reshard for `namespace`.

  Options:
    * `:prune` — list of `%{table: name, key_column: column}` entries whose rows
      are pruned by `Atanor.Partition.index(key_value, 2 * n)` on each target
      shard.
    * `:prune_fun` — optional Elixir callback `(tx, ctx) -> :ok | {:error, term}`
      executed inside each target shard's pruning transaction.
    * `:job_key` — `nil | :payload | {:json, field} | (row -> binary | nil)`
      controlling how `_atanor_jobs` and `_atanor_cron` rows split between the
      two child shards (default `nil`: owned by the primary child `i`).
    * `:alarm_key` — `nil | :payload | {:json, field} | (row -> binary | nil)`
      controlling how user `_atanor_alarms` rows split between the two child
      shards (default `nil`: owned by the primary child `i`).
    * `:timeout_ms` — per-operation store/cell timeout (default `30_000`).
    * `:lease_ms` — coordinator lease duration before another node may take over
      (default `10_000`).
    * `:retry_ms` — backoff between transient store retries (default `150`).
    * `:stall_ms` — maximum wait for a partitioned store before exiting the
      driver task so `resume/3` or `poll/1` can continue later (default `60_000`).
    * `:sync` — when `true`, runs inline and returns the final record (default
      `false`: returns `{:ok, record}` immediately while a supervised task drives
      the reshard).
  """
  @spec start(atom, String.t(), keyword | map) :: {:ok, map} | {:error, error}
  def start(instance, namespace, opts \\ []) do
    config = Registry.config(instance)

    with :ok <- Cell.validate_namespace(namespace),
         {:ok, parsed} <- parse_opts(opts),
         {:ok, meta, condition} <- read_namespace_meta(instance, namespace, config),
         :ok <- check_can_split(meta),
         now = Alarms.now(config),
         record = new_record(meta, parsed, now),
         {:ok, rec_etag} <- put_record(instance, record, :if_none_match),
         {:ok, fenced_meta} <- fence_meta(instance, meta, record, condition, now) do
      PartitionMeta.broadcast(instance, fenced_meta)
      emit(:started, %{}, %{instance: instance, id: record["id"], namespace: namespace, node: node()})
      launch(instance, record, rec_etag, parsed)
    end
  end

  @doc """
  Resumes an in-progress reshard `id` on this node. Succeeds idempotently when
  the reshard is already `"done"`.
  """
  @spec resume(atom, String.t(), keyword) :: {:ok, map} | {:error, error}
  def resume(instance, id, opts \\ []) do
    config = Registry.config(instance)

    with {:ok, record, etag} <- read_record(instance, id),
         {:ok, runtime_opts} <- parse_runtime_opts(record, opts) do
      resume_record(instance, config, record, etag, runtime_opts, opts)
    end
  end

  @doc """
  Aborts a reshard before its epoch flip, lifting the write fence on
  `meta/partitions/<namespace>` and marking the record `"cancelled"`.
  """
  @spec cancel(atom, String.t()) :: {:ok, map} | {:error, error}
  def cancel(instance, id) do
    config = Registry.config(instance)

    with {:ok, record, etag} <- read_record(instance, id) do
      do_cancel(instance, config, record, etag)
    end
  end

  @doc "Reads a reshard record by `id`."
  @spec get(atom, String.t()) :: {:ok, map} | {:error, :not_found | {:store, term}}
  def get(instance, id) do
    with {:ok, record, _etag} <- read_record(instance, id), do: {:ok, record}
  end

  @doc "Lists recent reshard records, newest first, up to `limit`."
  @spec list(atom, pos_integer) :: {:ok, [map]} | {:error, {:store, term}}
  def list(instance, limit \\ 100) do
    case Store.list(instance, @prefix, nil, max(limit, 100)) do
      {:ok, keys, _next} ->
        records =
          keys
          |> Enum.flat_map(&fetch_decoded_record(instance, &1))
          |> Enum.sort_by(& &1["created_at_ms"], :desc)
          |> Enum.take(limit)

        {:ok, records}

      {:error, reason} ->
        {:error, {:store, reason}}
    end
  end

  defp fetch_decoded_record(instance, key) do
    with {:ok, body, _, _} <- Store.get(instance, key),
         {:ok, map} when is_map(map) <- Jason.decode(body) do
      [map]
    else
      _ -> []
    end
  end

  @doc "Current partition epoch layout, fence status, and active reshard (if any) for `namespace`."
  @spec status(atom, String.t()) :: {:ok, map} | {:error, :invalid_namespace | :not_partitioned | {:store, term}}
  def status(instance, namespace) do
    with :ok <- Cell.validate_namespace(namespace),
         {:ok, layout} <- active_layout(instance, namespace) do
      meta_map =
        case PartitionMeta.get(instance, namespace) do
          {:ok, meta, _etag} -> PartitionMeta.to_map(meta)
          {:error, :not_found} -> PartitionMeta.to_map(PartitionMeta.initial(namespace, layout.partitions, 0))
          {:error, reason} -> {:error, {:store, reason}}
        end

      case meta_map do
        {:error, _} = error ->
          error

        map ->
          reshard = fetch_pending_reshard(instance, map["pending"])
          {:ok, Map.put(map, "reshard", reshard)}
      end
    end
  end

  @doc false
  # Polled by `Atanor.Sweeps.Manager` to automatically resume any running reshard
  # whose coordinator lease expired or whose coordinator node is confirmed down.
  @spec poll(atom) :: :ok
  def poll(instance) do
    config = Registry.config(instance)
    now = Alarms.now(config)

    case list(instance, 100) do
      {:ok, records} ->
        for record <- records, resumable?(instance, record, now) do
          _ = resume(instance, record["id"])
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  defp resumable?(instance, %{"state" => "running", "driver" => driver, "lease_until_ms" => lease_until}, now) do
    expired? = not is_integer(lease_until) or lease_until <= now
    down? = driver_down?(instance, driver)
    expired? or down?
  end

  defp resumable?(_instance, _record, _now), do: false

  defp driver_down?(_instance, nil), do: true

  defp driver_down?(instance, driver) when is_binary(driver) do
    if driver == Atom.to_string(node()) do
      false
    else
      Enum.any?(Detector.peers(instance), fn peer ->
        Atom.to_string(peer.node) == driver and peer.state == :down
      end)
    end
  end

  # -- start / resume / cancel helpers ----------------------------------------

  defp read_namespace_meta(instance, namespace, config) do
    with {:ok, layout} <- active_layout(instance, namespace) do
      case PartitionMeta.get(instance, namespace) do
        {:ok, meta, etag} ->
          {:ok, meta, {:if_match, etag}}

        {:error, :not_found} ->
          {:ok, PartitionMeta.initial(namespace, layout.partitions, Alarms.now(config)), :if_none_match}

        {:error, reason} ->
          {:error, {:store, reason}}
      end
    end
  end

  defp active_layout(instance, namespace) do
    case Registry.partition_layout(instance, namespace) do
      nil -> {:error, :not_partitioned}
      layout -> {:ok, layout}
    end
  end

  defp check_can_split(%{pending: pending}) when pending != nil, do: {:error, :already_running}

  defp check_can_split(%{namespace: ns, partitions: n}) do
    if 2 * n <= Partition.max_partitions(),
      do: :ok,
      else: {:error, {:max_partitions_exceeded, ns, n, 2 * n}}
  end

  defp fence_meta(instance, meta, record, condition, now) do
    fenced = %{
      meta
      | fenced_epoch: meta.epoch,
        fenced_shards: Enum.to_list(0..(meta.partitions - 1)),
        pending: %{
          reshard_id: record["id"],
          to_epoch: record["to_epoch"],
          to_partitions: record["to_partitions"]
        },
        updated_at_ms: now
    }

    case PartitionMeta.put(instance, fenced, condition) do
      {:ok, _etag} ->
        {:ok, fenced}

      {:error, :precondition_failed} ->
        _ = Store.delete(instance, @prefix <> record["id"])
        {:error, :already_running}

      {:error, reason} ->
        _ = Store.delete(instance, @prefix <> record["id"])
        {:error, {:store, reason}}
    end
  end

  defp resume_record(_instance, _config, %{"state" => "done"} = record, _etag, _runtime, _opts),
    do: {:ok, record}

  defp resume_record(_instance, _config, %{"state" => state}, _etag, _runtime, _opts)
       when state != "running",
       do: {:error, :invalid_state}

  defp resume_record(instance, config, record, etag, runtime, opts) do
    now = Alarms.now(config)
    force? = Keyword.get(opts, :force, false) == true

    if not force? and not resumable?(instance, record, now) do
      {:error, :already_running}
    else
      claimed =
        Map.merge(record, %{
          "driver" => Atom.to_string(node()),
          "lease_until_ms" => now + runtime.lease_ms,
          "updated_at_ms" => now
        })

      case put_record(instance, claimed, {:if_match, etag}) do
        {:ok, new_etag} -> launch(instance, claimed, new_etag, runtime)
        {:error, :precondition_failed} -> {:error, :already_running}
        {:error, _} = error -> error
      end
    end
  end

  defp do_cancel(_instance, _config, %{"state" => "done"}, _etag), do: {:error, :invalid_state}
  defp do_cancel(_instance, _config, %{"state" => "cancelled"} = record, _etag), do: {:ok, record}

  defp do_cancel(instance, config, record, etag) do
    now = Alarms.now(config)
    ns = record["namespace"]

    with :ok <- lift_fence_if_unflipped(instance, ns, record, now) do
      cancelled =
        Map.merge(record, %{
          "state" => "cancelled",
          "phase" => "cancelled",
          "updated_at_ms" => now,
          "finished_at_ms" => now
        })

      case put_record(instance, cancelled, {:if_match, etag}) do
        {:ok, _} -> {:ok, cancelled}
        {:error, :precondition_failed} -> {:error, :invalid_state}
        {:error, _} = error -> error
      end
    end
  end

  defp lift_fence_if_unflipped(instance, ns, record, now) do
    to_epoch = record["to_epoch"]

    case PartitionMeta.get(instance, ns) do
      {:ok, %{epoch: epoch}, _meta_etag} when epoch >= to_epoch ->
        {:error, :invalid_state}

      {:ok, meta, meta_etag} ->
        cleared = %{meta | fenced_epoch: nil, fenced_shards: [], pending: nil, updated_at_ms: now}

        case PartitionMeta.put(instance, cleared, {:if_match, meta_etag}) do
          {:ok, _} ->
            PartitionMeta.broadcast(instance, cleared)
            :ok

          {:error, :precondition_failed} ->
            {:error, :invalid_state}

          {:error, reason} ->
            {:error, {:store, reason}}
        end

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, {:store, reason}}
    end
  end

  defp fetch_pending_reshard(_instance, nil), do: nil

  defp fetch_pending_reshard(instance, %{"reshard_id" => id}) do
    case get(instance, id) do
      {:ok, record} -> record
      _ -> nil
    end
  end

  # -- driver execution -------------------------------------------------------

  defp launch(instance, record, etag, runtime) do
    if runtime.sync do
      drive(instance, record, etag, runtime)
    else
      {:ok, _pid} =
        Task.Supervisor.start_child(Tasks.name(instance), fn ->
          _ = drive(instance, record, etag, runtime)
          :ok
        end)

      {:ok, record}
    end
  end

  defp drive(instance, record, etag, runtime) do
    config = Registry.config(instance)
    root = Path.join(config.data_dir, "reshard")
    work_dir = Path.join(root, record["id"])
    File.mkdir_p!(root)
    Restore.remove_abandoned(root, @stale_work_ms)
    File.mkdir_p!(work_dir)

    drv = %{
      instance: instance,
      config: config,
      runtime: runtime,
      work_dir: work_dir,
      started: System.monotonic_time()
    }

    try do
      drive_loop(drv, record, etag, nil)
    after
      _ = File.rm_rf(work_dir)
    end
  end

  defp drive_loop(drv, record, etag, stall_since) do
    case step(drv, record, etag) do
      {:continue, next_record, next_etag} ->
        drive_loop(drv, next_record, next_etag, nil)

      {:done, final_record} ->
        emit_finished(drv.instance, final_record, drv.started)
        {:ok, final_record}

      {:lost, current} ->
        {:ok, current}

      {:retry, reason} ->
        handle_retry(drv, record, stall_since, reason)

      {:fail, reason} ->
        fail_record(drv, record, etag, reason)
    end
  end

  defp handle_retry(drv, record, stall_since, reason) do
    now_mono = System.monotonic_time(:millisecond)
    stall_since = stall_since || now_mono

    if now_mono - stall_since >= drv.runtime.stall_ms do
      Logger.warning("atanor: reshard #{record["id"]} stalled on transient error: #{inspect(reason)}")
      {:error, {:store, reason}}
    else
      Process.sleep(drv.runtime.retry_ms)
      retry_after_sleep(drv, record, stall_since)
    end
  end

  defp retry_after_sleep(drv, record, stall_since) do
    me = Atom.to_string(node())

    case read_record(drv.instance, record["id"]) do
      {:ok, %{"state" => "running", "driver" => ^me} = fresh, fresh_etag} ->
        drive_loop(drv, fresh, fresh_etag, stall_since)

      {:ok, other, _etag} ->
        {:ok, other}

      {:error, {:store, store_reason}} ->
        handle_retry(drv, record, stall_since, store_reason)

      {:error, other} ->
        {:error, other}
    end
  end

  defp step(drv, %{"phase" => "prepare"} = record, etag), do: phase_prepare(drv, record, etag)
  defp step(drv, %{"phase" => "cloning"} = record, etag), do: phase_clone_next(drv, record, etag)
  defp step(drv, %{"phase" => "flipping"} = record, etag), do: phase_flip(drv, record, etag)
  defp step(_drv, %{"state" => "done"} = record, _etag), do: {:done, record}
  defp step(_drv, record, _etag), do: {:lost, record}

  # -- Phase 1: Prepare & Fence -----------------------------------------------

  defp phase_prepare(%{instance: instance, config: config, runtime: runtime}, record, etag) do
    ns = record["namespace"]
    emit_phase(instance, record, :prepare)

    with :ok <- sync_fence_to_peers(instance, ns),
         {:ok, sources} <- discover_sources(instance, config, ns, record["from_epoch"], record["from_partitions"]),
         :ok <- hibernate_all(instance, config.alambique, sources, runtime.timeout_ms) do
      updated =
        record
        |> Map.merge(%{"phase" => "cloning", "sources" => sources, "shards" => init_shards(record, sources)})
        |> touch_lease(config, runtime)

      checkpoint(instance, updated, etag)
    else
      {:error, reason} -> classify_step_error(reason)
    end
  end

  defp init_shards(record, sources) do
    existing = record["shards"] || %{}

    for src_id <- sources, into: existing do
      {src_id, Map.get(existing, src_id, %{"status" => "pending", "source" => src_id})}
    end
  end

  defp sync_fence_to_peers(instance, ns) do
    case PartitionMeta.get(instance, ns) do
      {:ok, meta, _etag} ->
        PartitionMeta.broadcast(instance, meta)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp discover_sources(instance, config, ns, from_epoch, from_n) do
    with {:ok, stored} <- list_stored_cells(config.alambique, ns, config.metadata.page_size) do
      awake = list_awake_cells(instance, config.alambique, ns)

      sources =
        (stored ++ awake)
        |> Enum.uniq()
        |> Enum.filter(&matching_source_cell?(&1, ns, from_epoch, from_n))
        |> Enum.sort()

      {:ok, sources}
    end
  end

  defp list_stored_cells(alambique, ns, page_size) do
    prefix = ns <> "."
    locations = Alambique.Feed.ctx(alambique).locations

    Enum.reduce_while(locations, {:ok, []}, fn location, {:ok, acc} ->
      case list_location_cells(alambique, location, prefix, nil, min(page_size, @page_size), acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp list_location_cells(alambique, location, prefix, cursor, limit, acc) do
    opts = [location: location, prefix: prefix, after: cursor, limit: limit]

    case Alambique.list_cells(alambique, opts) do
      {:ok, %{cells: cells, next: nil}} -> {:ok, cells ++ acc}
      {:ok, %{cells: cells, next: next}} -> list_location_cells(alambique, location, prefix, next, limit, cells ++ acc)
      {:error, reason} -> {:error, reason}
    end
  end

  defp list_awake_cells(instance, alambique, ns) do
    prefix = ns <> "."
    peers = Watcher.nodes(instance)

    Enum.flat_map(peers, fn peer ->
      try do
        :erpc.call(peer, __MODULE__, :local_awake_cells, [alambique, prefix], 5_000)
      catch
        _, _ -> []
      end
    end)
  end

  @doc false
  @spec local_awake_cells(atom, String.t()) :: [String.t()]
  def local_awake_cells(alambique, prefix), do: collect_awake(alambique, prefix, prefix, [])

  defp collect_awake(alambique, prefix, cursor, acc) do
    %{cells: cells, next: next} = Alambique.cells(alambique, after: cursor, limit: @page_size)
    matching = Enum.take_while(cells, &String.starts_with?(&1, prefix))

    if next == nil or length(matching) < length(cells),
      do: matching ++ acc,
      else: collect_awake(alambique, prefix, next, matching ++ acc)
  end

  defp matching_source_cell?(cell_id, ns, from_epoch, from_n) do
    case Cell.parse(cell_id) do
      {:ok, {^ns, key}} -> Partition.physical?(key, from_n, from_epoch)
      _ -> false
    end
  end

  defp hibernate_all(_instance, _alambique, [], _timeout_ms), do: :ok

  defp hibernate_all(instance, alambique, [src_id | rest], timeout_ms) do
    case hibernate_one(instance, alambique, src_id, timeout_ms) do
      :ok -> hibernate_all(instance, alambique, rest, timeout_ms)
      {:error, reason} -> {:error, reason}
    end
  end

  defp hibernate_one(instance, alambique, src_id, timeout_ms) do
    case Alambique.hibernate(alambique, src_id, timeout: timeout_ms) do
      :ok ->
        :ok

      {:error, {:unavailable, owner, _}} ->
        case Takeover.recover(instance, src_id, owner) do
          ok when ok == :stale or elem(ok, 0) == :ok -> Alambique.hibernate(alambique, src_id, timeout: timeout_ms)
          :no_quorum -> {:error, {:unavailable, :no_quorum}}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- Phase 2: Clone, Prune & Re-key -----------------------------------------

  defp phase_clone_next(drv, record, etag) do
    sources = record["sources"] || []
    shards = record["shards"] || %{}

    case Enum.find(sources, fn src_id -> Map.get(shards, src_id, %{})["status"] not in ["done", "empty"] end) do
      nil ->
        updated = record |> Map.put("phase", "flipping") |> touch_lease(drv.config, drv.runtime)
        checkpoint(drv.instance, updated, etag)

      src_id ->
        process_one_shard(drv, record, etag, src_id)
    end
  end

  defp process_one_shard(%{instance: instance, config: config, runtime: runtime} = drv, record, etag, src_id) do
    # Re-ensure the source shard is hibernated on resume (e.g. after a killed coordinator).
    with :ok <- sync_fence_to_peers(instance, record["namespace"]),
         :ok <- hibernate_one(instance, config.alambique, src_id, runtime.timeout_ms),
         {:ok, entry} <- Shard.process(shard_ctx(drv, record), src_id) do
      updated =
        record
        |> put_in(["shards", src_id], entry)
        |> touch_lease(config, runtime)

      case checkpoint(instance, updated, etag) do
        {:continue, _, _} = cont ->
          emit(:shard, %{}, %{
            instance: instance,
            id: record["id"],
            namespace: record["namespace"],
            source: src_id,
            targets: entry["targets"],
            status: entry["status"],
            node: node()
          })

          cont

        other ->
          other
      end
    else
      {:error, reason} -> classify_step_error(reason)
    end
  end

  defp shard_ctx(%{instance: instance, config: config, runtime: runtime, work_dir: work_dir}, record) do
    %{
      instance: instance,
      config: config,
      alambique: config.alambique,
      store: Store.handle(instance),
      reshard_id: record["id"],
      namespace: record["namespace"],
      from_epoch: record["from_epoch"],
      from_partitions: record["from_partitions"],
      to_epoch: record["to_epoch"],
      to_partitions: record["to_partitions"],
      prune: record["prune"] || [],
      prune_fun: runtime.prune_fun,
      job_key: runtime.job_key,
      alarm_key: runtime.alarm_key,
      timeout_ms: runtime.timeout_ms,
      work_dir: work_dir
    }
  end

  # -- Phase 3: Clean Old Index, Atomic Flip & Verify -------------------------

  defp phase_flip(%{instance: instance, config: config}, record, etag) do
    ns = record["namespace"]
    emit_phase(instance, record, :flipping)

    with :ok <- cleanup_all_source_indexes(instance, config, Map.values(record["shards"] || %{})),
         {:ok, flipped} <- flip_epoch(instance, config, ns, record),
         :ok <- PartitionMeta.broadcast(instance, flipped) do
      now = Alarms.now(config)
      summary = build_summary(record)

      final =
        Map.merge(record, %{
          "state" => "done",
          "phase" => "done",
          "summary" => summary,
          "updated_at_ms" => now,
          "finished_at_ms" => now,
          "error" => nil
        })

      case put_record(instance, final, {:if_match, etag}) do
        {:ok, _} -> {:done, final}
        {:error, :precondition_failed} -> reconcile_lost(instance, record["id"])
        {:error, reason} -> classify_step_error(reason)
      end
    else
      {:error, reason} -> classify_step_error(reason)
    end
  end

  defp cleanup_all_source_indexes(_instance, _config, []), do: :ok

  defp cleanup_all_source_indexes(instance, config, [entry | rest]) do
    case Shard.cleanup_source_indexes(instance, config, entry) do
      :ok -> cleanup_all_source_indexes(instance, config, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp flip_epoch(instance, config, ns, record) do
    to_epoch = record["to_epoch"]
    to_partitions = record["to_partitions"]

    case PartitionMeta.get(instance, ns) do
      {:ok, %{epoch: ^to_epoch, partitions: ^to_partitions, fenced_epoch: nil} = already, _etag} ->
        {:ok, already}

      {:ok, meta, meta_etag} ->
        flipped = %{
          meta
          | epoch: to_epoch,
            partitions: to_partitions,
            previous_epoch: record["from_epoch"],
            previous_partitions: record["from_partitions"],
            fenced_epoch: nil,
            fenced_shards: [],
            pending: nil,
            updated_at_ms: Alarms.now(config)
        }

        case PartitionMeta.put(instance, flipped, {:if_match, meta_etag}) do
          {:ok, _} -> {:ok, flipped}
          {:error, :precondition_failed} -> flip_epoch(instance, config, ns, record)
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_summary(record) do
    entries = Map.values(record["shards"] || %{})
    done = Enum.filter(entries, &(&1["status"] == "done"))
    totals = aggregate_counts(done)

    Map.merge(totals, %{
      "source_shards" => length(entries),
      "cloned_shards" => length(done),
      "empty_shards" => Enum.count(entries, &(&1["status"] == "empty")),
      "conserved" => conserved?(totals)
    })
  end

  defp aggregate_counts(done) do
    %{
      "rows_before" => sum_nested_rows(done, "source"),
      "rows_after" => sum_nested_rows(done, "targets"),
      "jobs_before" => sum_count(done, "source", "jobs"),
      "jobs_after" => sum_count(done, "targets", "jobs"),
      "crons_before" => sum_count(done, "source", "crons"),
      "crons_after" => sum_count(done, "targets", "crons"),
      "alarms_before" => sum_count(done, "source", "alarms"),
      "alarms_after" => sum_count(done, "targets", "alarms")
    }
  end

  defp sum_count(entries, side, field),
    do: Enum.reduce(entries, 0, fn entry, acc -> acc + (get_in(entry, ["counts", side, field]) || 0) end)

  defp conserved?(totals) do
    totals["rows_before"] == totals["rows_after"] and
      totals["jobs_before"] == totals["jobs_after"] and
      totals["crons_before"] == totals["crons_after"] and
      totals["alarms_before"] == totals["alarms_after"]
  end

  defp sum_nested_rows(entries, side) do
    Enum.reduce(entries, %{}, fn entry, acc ->
      rows = get_in(entry, ["counts", side, "rows"]) || %{}
      Map.merge(acc, rows, fn _k, a, b -> a + b end)
    end)
  end

  # -- checkpoint & error handling --------------------------------------------

  defp checkpoint(instance, record, etag) do
    case put_record(instance, record, {:if_match, etag}) do
      {:ok, next_etag} -> {:continue, record, next_etag}
      {:error, :precondition_failed} -> reconcile_lost(instance, record["id"])
      {:error, reason} -> classify_step_error(reason)
    end
  end

  defp reconcile_lost(instance, id) do
    case read_record(instance, id) do
      {:ok, %{"state" => "done"} = current, _} -> {:done, current}
      {:ok, current, _} -> {:lost, current}
      {:error, reason} -> {:retry, reason}
    end
  end

  defp fail_record(%{instance: instance, config: config, started: started}, record, etag, reason) do
    now = Alarms.now(config)
    msg = format_reason(reason)

    failed =
      Map.merge(record, %{
        "state" => "failed",
        "phase" => "failed",
        "updated_at_ms" => now,
        "finished_at_ms" => now,
        "error" => msg
      })

    _ = put_record(instance, failed, {:if_match, etag})
    emit_finished(instance, failed, started)
    {:error, reason}
  end

  defp classify_step_error(reason) do
    if transient_error?(reason), do: {:retry, reason}, else: {:fail, reason}
  end

  @transient_atoms [:partitioned, :store_unavailable, :timeout]
  @transient_tags [
    :store,
    :store_exception,
    :store_exit,
    :unavailable,
    :forward_failed,
    :lease_unreadable,
    :epoch_changed,
    :contended,
    :sync_failed,
    :wake_failed,
    :store_crashed
  ]

  defp transient_error?(reason) when reason in @transient_atoms, do: true

  defp transient_error?(reason) when is_tuple(reason) and tuple_size(reason) >= 2,
    do: elem(reason, 0) in @transient_tags

  defp transient_error?(_), do: false

  defp touch_lease(record, config, runtime) do
    now = Alarms.now(config)
    %{record | "updated_at_ms" => now, "lease_until_ms" => now + runtime.lease_ms}
  end

  # -- store helpers ----------------------------------------------------------

  defp read_record(instance, id) do
    if is_binary(id) and Regex.match?(@id_pattern, id),
      do: fetch_record(instance, id),
      else: {:error, :not_found}
  end

  defp fetch_record(instance, id) do
    case Store.get(instance, @prefix <> id) do
      {:ok, body, etag, _meta} -> decode_record(body, etag)
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, {:store, reason}}
    end
  end

  defp decode_record(body, etag) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> {:ok, map, etag}
      _ -> {:error, {:store, :invalid_reshard_record}}
    end
  end

  defp put_record(instance, record, condition) do
    case Store.put(instance, @prefix <> record["id"], Jason.encode!(record), condition) do
      {:ok, etag} -> {:ok, etag}
      {:error, :precondition_failed} -> {:error, :precondition_failed}
      {:error, reason} -> {:error, {:store, reason}}
    end
  end

  defp new_record(meta, parsed, now) do
    %{
      "id" => "rs-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      "namespace" => meta.namespace,
      "state" => "running",
      "phase" => "prepare",
      "from_epoch" => meta.epoch,
      "from_partitions" => meta.partitions,
      "to_epoch" => meta.epoch + 1,
      "to_partitions" => meta.partitions * 2,
      "prune" => parsed.prune,
      "job_key" => serialize_key_mode(parsed.job_key),
      "alarm_key" => serialize_key_mode(parsed.alarm_key),
      "driver" => Atom.to_string(node()),
      "lease_until_ms" => now + parsed.lease_ms,
      "created_at_ms" => now,
      "updated_at_ms" => now,
      "finished_at_ms" => nil,
      "sources" => [],
      "shards" => %{},
      "summary" => nil,
      "error" => nil
    }
  end

  # -- option parsing ---------------------------------------------------------

  defp parse_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts),
      do: parse_opt_map(Map.new(opts, fn {k, v} -> {Atom.to_string(k), v} end)),
      else: {:error, {:invalid, "options must be a keyword list or map"}}
  end

  defp parse_opts(opts) when is_map(opts) do
    normalized =
      Map.new(opts, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        {k, v} -> {k, v}
      end)

    parse_opt_map(normalized)
  end

  defp parse_opts(_), do: {:error, {:invalid, "options must be a keyword list or map"}}

  @allowed_keys ~w(prune prune_fun job_key alarm_key timeout_ms lease_ms retry_ms stall_ms sync)

  defp parse_opt_map(map) do
    with :ok <- check_unknown_keys(map),
         {:ok, split_opts} <- parse_split_opts(map),
         {:ok, timing_opts} <- parse_timing_opts(map) do
      {:ok, Map.merge(split_opts, timing_opts)}
    end
  end

  defp parse_split_opts(map) do
    with {:ok, prune} <- parse_prune(Map.get(map, "prune", [])),
         {:ok, prune_fun} <- parse_prune_fun(Map.get(map, "prune_fun")),
         {:ok, job_key} <- parse_key_mode(Map.get(map, "job_key"), "job_key"),
         {:ok, alarm_key} <- parse_key_mode(Map.get(map, "alarm_key"), "alarm_key") do
      {:ok, %{prune: prune, prune_fun: prune_fun, job_key: job_key, alarm_key: alarm_key}}
    end
  end

  defp parse_timing_opts(map) do
    with {:ok, timeout_ms} <- parse_pos_int(Map.get(map, "timeout_ms", @default_timeout_ms), "timeout_ms"),
         {:ok, lease_ms} <- parse_pos_int(Map.get(map, "lease_ms", @default_lease_ms), "lease_ms"),
         {:ok, retry_ms} <- parse_pos_int(Map.get(map, "retry_ms", @default_retry_ms), "retry_ms"),
         {:ok, stall_ms} <- parse_pos_int(Map.get(map, "stall_ms", @default_stall_ms), "stall_ms"),
         {:ok, sync} <- parse_bool(Map.get(map, "sync", false), "sync") do
      {:ok, %{timeout_ms: timeout_ms, lease_ms: lease_ms, retry_ms: retry_ms, stall_ms: stall_ms, sync: sync}}
    end
  end

  defp parse_runtime_opts(record, opts) do
    base = [
      prune: record["prune"] || [],
      job_key: record["job_key"],
      alarm_key: record["alarm_key"]
    ]

    opts = Keyword.drop(opts, [:force])
    parse_opts(Keyword.merge(base, opts))
  end

  defp check_unknown_keys(map) do
    case Map.keys(map) -- @allowed_keys do
      [] -> :ok
      unknown -> {:error, {:invalid, "unknown fields: #{Enum.join(unknown, ", ")}"}}
    end
  end

  defp parse_prune(nil), do: {:ok, []}

  defp parse_prune(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case parse_prune_entry(item) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp parse_prune(_), do: {:error, {:invalid, "prune must be a list of {table, key_column} maps"}}

  defp parse_prune_entry(item) when is_map(item) do
    table = Map.get(item, "table") || Map.get(item, :table)
    col = Map.get(item, "key_column") || Map.get(item, :key_column)

    cond do
      not valid_ident?(table) -> {:error, {:invalid, "invalid prune table #{inspect(table)}"}}
      not valid_ident?(col) -> {:error, {:invalid, "invalid prune key_column #{inspect(col)}"}}
      true -> {:ok, %{"table" => table, "key_column" => col}}
    end
  end

  defp parse_prune_entry(_), do: {:error, {:invalid, "each prune entry must be a map with table and key_column"}}

  defp valid_ident?(name) when is_binary(name), do: Regex.match?(@ident_pattern, name)
  defp valid_ident?(_), do: false

  defp parse_prune_fun(nil), do: {:ok, nil}
  defp parse_prune_fun(fun) when is_function(fun, 2), do: {:ok, fun}
  defp parse_prune_fun(_), do: {:error, {:invalid, "prune_fun must be a 2-arity function"}}

  defp parse_key_mode(nil, _field), do: {:ok, nil}
  defp parse_key_mode(:payload, _field), do: {:ok, :payload}
  defp parse_key_mode("payload", _field), do: {:ok, :payload}

  defp parse_key_mode({:json, key}, _field) when is_binary(key) and key != "",
    do: {:ok, {:json, key}}

  defp parse_key_mode(%{"json" => key}, _field) when is_binary(key) and key != "",
    do: {:ok, {:json, key}}

  defp parse_key_mode(fun, _field) when is_function(fun, 1), do: {:ok, fun}

  defp parse_key_mode(_, field),
    do: {:error, {:invalid, "#{field} must be null, \"payload\", or {\"json\": \"<field>\"}"}}

  defp serialize_key_mode(:payload), do: "payload"
  defp serialize_key_mode({:json, field}), do: %{"json" => field}
  defp serialize_key_mode(_), do: nil

  defp parse_pos_int(n, _field) when is_integer(n) and n > 0, do: {:ok, n}
  defp parse_pos_int(_, field), do: {:error, {:invalid, "#{field} must be a positive integer"}}

  defp parse_bool(b, _field) when is_boolean(b), do: {:ok, b}
  defp parse_bool(_, field), do: {:error, {:invalid, "#{field} must be a boolean"}}

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  # -- telemetry --------------------------------------------------------------

  defp emit(event, measurements, metadata),
    do: :telemetry.execute([:atanor, :reshard, event], measurements, metadata)

  defp emit_phase(instance, record, phase) do
    emit(:phase, %{}, %{
      instance: instance,
      id: record["id"],
      namespace: record["namespace"],
      phase: phase,
      node: node()
    })
  end

  defp emit_finished(instance, record, started) do
    emit(:finished, %{duration: System.monotonic_time() - started}, %{
      instance: instance,
      id: record["id"],
      namespace: record["namespace"],
      state: record["state"],
      from_partitions: record["from_partitions"],
      to_partitions: record["to_partitions"],
      epoch: record["to_epoch"],
      node: node()
    })
  end
end
