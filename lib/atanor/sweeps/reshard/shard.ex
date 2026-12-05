defmodule Atanor.Sweeps.Reshard.Shard do
  @moduledoc false
  # Per-shard Phase 2 execution for online partition resharding:
  # clones one source shard into its two child shards via `Alambique.clone/4`,
  # inspects the untouched source snapshot via `Atanor.Restore.to_file/6`,
  # idempotently prunes user tables and splits `_atanor_jobs`, `_atanor_cron`,
  # and `_atanor_alarms` across the two children, writes target `alarms/` S3
  # index entries, and verifies row/job/cron/alarm conservation.

  alias Alambique.{Sqlite, Tx}
  alias Atanor.{Alarms, Cell, Jobs, Partition, Restore, Store, Takeover}

  @internal_tables_sql "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('_atanor_alarms', '_atanor_jobs', '_atanor_cron')"
  @alarms_sql "SELECT worker, at_ms, payload FROM _atanor_alarms"
  @active_jobs_sql "SELECT count(*) FROM _atanor_jobs WHERE state IN ('pending', 'running')"
  @active_crons_sql "SELECT count(*) FROM _atanor_cron WHERE enabled = 1"
  @dead_jobs_sql "SELECT id, worker, kind, payload, last_error, completed_at_ms FROM _atanor_jobs WHERE state = 'dead'"

  @type ctx :: %{
          instance: atom,
          config: Atanor.Config.t(),
          alambique: atom,
          store: Store.handle(),
          reshard_id: String.t(),
          namespace: String.t(),
          from_epoch: non_neg_integer,
          from_partitions: pos_integer,
          to_epoch: pos_integer,
          to_partitions: pos_integer,
          prune: [map],
          prune_fun: (Tx.t(), map -> term) | nil,
          job_key: term,
          alarm_key: term,
          timeout_ms: pos_integer,
          work_dir: Path.t()
        }

  @doc """
  Clones, prunes, re-keys, and verifies one source physical cell `src_id`.
  Returns `{:ok, shard_checkpoint}` or `{:error, reason}`.
  """
  @spec process(ctx, String.t()) :: {:ok, map} | {:error, term}
  def process(ctx, src_id) do
    with {:ok, {ns, src_key}} <- Cell.parse(src_id),
         ^ns <- ctx.namespace,
         {:ok, {logical_key, src_idx, epoch}} when epoch == ctx.from_epoch <- Partition.split_epoch(src_key) do
      {{^ns, child_a_key}, {^ns, child_b_key}} =
        Partition.child_addresses({ns, logical_key}, src_idx, ctx.from_partitions, ctx.to_epoch)

      {child_a_idx, child_b_idx} = Partition.children(src_idx, ctx.from_partitions)
      child_a_id = ns <> "." <> child_a_key
      child_b_id = ns <> "." <> child_b_key

      spec = %{
        src_id: src_id,
        logical_key: logical_key,
        src_idx: src_idx,
        child_a_idx: child_a_idx,
        child_b_idx: child_b_idx,
        child_a_id: child_a_id,
        child_b_id: child_b_id
      }

      clone_and_split(ctx, spec)
    else
      _ -> {:error, {:invalid_source_shard, src_id}}
    end
  end

  @doc "Deletes old source `alarms/` and `jobs/dead/` index entries recorded in a shard checkpoint."
  @spec cleanup_source_indexes(atom, Atanor.Config.t(), map) :: :ok | {:error, term}
  def cleanup_source_indexes(instance, config, %{"status" => "done"} = entry) do
    store = Store.handle(instance)
    src_id = entry["source"]

    with :ok <- delete_source_alarms(store, config, src_id, entry["source_alarms"] || []) do
      delete_source_dead_jobs(store, src_id, entry["source_dead_jobs"] || [])
    end
  end

  def cleanup_source_indexes(_instance, _config, _entry), do: :ok

  defp delete_source_alarms(_store, _config, _src_id, []), do: :ok

  defp delete_source_alarms(store, config, src_id, [alarm | rest]) do
    case Alarms.delete_previous_index(store, config, alarm["at_ms"], alarm["worker"], src_id, alarm["nonce"]) do
      :ok -> delete_source_alarms(store, config, src_id, rest)
      {:error, :not_found} -> delete_source_alarms(store, config, src_id, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp delete_source_dead_jobs(_store, _src_id, []), do: :ok

  defp delete_source_dead_jobs(store, src_id, [job_id | rest]) do
    case Store.delete(store, "jobs/dead/#{src_id}/#{job_id}") do
      :ok -> delete_source_dead_jobs(store, src_id, rest)
      {:error, :not_found} -> delete_source_dead_jobs(store, src_id, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp clone_and_split(ctx, spec) do
    with {:ok, status_a} <- clone_one(ctx.alambique, spec.src_id, spec.child_a_id, ctx.timeout_ms),
         {:ok, status_b} <- clone_second(ctx, spec, status_a) do
      if status_a == :empty and status_b == :empty do
        {:ok, empty_checkpoint(spec)}
      else
        split_cloned_targets(ctx, spec)
      end
    end
  end

  defp clone_second(_ctx, _spec, :empty), do: {:ok, :empty}

  defp clone_second(ctx, spec, _status_a),
    do: clone_one(ctx.alambique, spec.src_id, spec.child_b_id, ctx.timeout_ms)

  defp clone_one(alambique, src_id, dst_id, timeout_ms) do
    case Alambique.clone(alambique, src_id, dst_id, timeout: timeout_ms) do
      {:ok, _} -> {:ok, :cloned}
      {:error, :already_exists} -> {:ok, :exists}
      {:error, :not_found} -> {:ok, :empty}
      {:error, reason} -> {:error, reason}
    end
  end

  defp split_cloned_targets(ctx, spec) do
    with {:ok, source_info} <- inspect_source(ctx, spec.src_id),
         {:ok, target_a} <- prune_target(ctx, spec, spec.child_a_id, spec.child_a_idx),
         {:ok, target_b} <- prune_target(ctx, spec, spec.child_b_id, spec.child_b_idx),
         :ok <- write_target_indexes(ctx, spec.child_a_id, target_a),
         :ok <- write_target_indexes(ctx, spec.child_b_id, target_b),
         :ok <- verify_conservation(ctx, spec, source_info, target_a.counts, target_b.counts) do
      {:ok, done_checkpoint(spec, source_info, target_a.counts, target_b.counts)}
    end
  end

  # -- source inspection (read-only via Restore.to_file, never wakes source) ---

  defp inspect_source(ctx, src_id) do
    alambique_config = Alambique.Config.fetch!(ctx.alambique)
    feed_ctx = Alambique.Feed.ctx(ctx.alambique)
    path = Path.join(ctx.work_dir, Base.encode16(:crypto.hash(:sha256, src_id), case: :lower) <> ".db")

    with {:ok, location} <- Alambique.Placement.locate(alambique_config, src_id, fresh: true) do
      try do
        case Restore.to_file(location, feed_ctx.clock, src_id, path, :latest, ctx.timeout_ms) do
          {:ok, %{txid: 0}} -> {:ok, empty_source_info(ctx.prune)}
          {:ok, _} -> read_source_sqlite(path, ctx)
          {:error, reason} -> {:error, reason}
        end
      after
        remove_sqlite_files(path)
      end
    end
  end

  defp read_source_sqlite(path, ctx) do
    case Sqlite.open(path) do
      {:ok, conn} ->
        try do
          collect_source_info(conn, ctx)
        after
          _ = Sqlite.close(conn)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp collect_source_info(conn, ctx) do
    timeout = ctx.timeout_ms

    with {:ok, %{rows: internal_rows}} <- Sqlite.run(conn, @internal_tables_sql, [], timeout_ms: timeout),
         internal = List.flatten(internal_rows),
         {:ok, row_counts} <- count_source_tables(conn, ctx.prune, timeout),
         {:ok, alarms} <- read_sqlite_alarms(conn, internal, timeout),
         {:ok, jobs} <- read_sqlite_count(conn, "_atanor_jobs" in internal, @active_jobs_sql, timeout),
         {:ok, crons} <- read_sqlite_count(conn, "_atanor_cron" in internal, @active_crons_sql, timeout),
         {:ok, dead_jobs} <- read_sqlite_dead_ids(conn, "_atanor_jobs" in internal, timeout) do
      user_alarms = Enum.count(alarms, &(not Alarms.jobs_worker?(&1["worker"])))

      {:ok,
       %{
         counts: %{"rows" => row_counts, "jobs" => jobs, "crons" => crons, "alarms" => user_alarms},
         alarms: alarms,
         dead_jobs: dead_jobs
       }}
    end
  end

  defp count_source_tables(conn, prune, timeout) do
    Enum.reduce_while(prune, {:ok, %{}}, fn %{"table" => table}, {:ok, acc} ->
      case count_source_table(conn, table, timeout) do
        {:ok, n} -> {:cont, {:ok, Map.put(acc, table, n)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp count_source_table(conn, table, timeout) do
    with {:ok, true} <- sqlite_table_exists?(conn, table, timeout),
         {:ok, %{rows: [[n]]}} <-
           Sqlite.run(conn, "SELECT count(*) FROM " <> Restore.quote_identifier(table), [], timeout_ms: timeout) do
      {:ok, n}
    else
      {:ok, false} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sqlite_table_exists?(conn, table, timeout) do
    case Sqlite.run(conn, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table], timeout_ms: timeout) do
      {:ok, %{rows: [[1]]}} -> {:ok, true}
      {:ok, %{rows: []}} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_sqlite_alarms(conn, internal, timeout) do
    if "_atanor_alarms" in internal, do: fetch_sqlite_alarms(conn, timeout), else: {:ok, []}
  end

  defp fetch_sqlite_alarms(conn, timeout) do
    with {:ok, %{rows: rows}} <- Sqlite.run(conn, @alarms_sql, [], timeout_ms: timeout) do
      alarms =
        for [worker, at_ms, payload] <- rows do
          %{"worker" => worker, "at_ms" => at_ms, "nonce" => Alarms.row_nonce(worker, payload)}
        end

      {:ok, alarms}
    end
  end

  defp read_sqlite_count(_conn, false, _sql, _timeout), do: {:ok, 0}

  defp read_sqlite_count(conn, true, sql, timeout) do
    case Sqlite.run(conn, sql, [], timeout_ms: timeout) do
      {:ok, %{rows: [[n]]}} -> {:ok, n}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_sqlite_dead_ids(_conn, false, _timeout), do: {:ok, []}

  defp read_sqlite_dead_ids(conn, true, timeout) do
    case Sqlite.run(conn, "SELECT id FROM _atanor_jobs WHERE state = 'dead'", [], timeout_ms: timeout) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [id] -> id end)}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- target pruning & re-keying (idempotent Alambique.transaction) ----------

  defp prune_target(ctx, spec, dst_id, dst_idx) do
    run_target_tx(ctx, dst_id, ctx.config.takeover.attempts, fn tx ->
      prune_user_tables!(tx, ctx, dst_idx)
      maybe_run_prune_fun!(tx, ctx, spec, dst_id, dst_idx)
      internal = tx_internal_tables!(tx)
      prune_jobs!(tx, internal, ctx, spec, dst_idx)
      prune_crons!(tx, internal, ctx, spec, dst_idx)
      prune_user_alarms!(tx, internal, ctx, spec, dst_idx)
      rearm_jobs_alarm!(tx, internal, ctx, dst_id)
      collect_target_summary!(tx, ctx)
    end)
  end

  defp run_target_tx(ctx, dst_id, attempts, fun) do
    case Alambique.transaction(ctx.alambique, dst_id, fun, timeout: ctx.timeout_ms) do
      {:ok, result} ->
        {:ok, result}

      {:error, {:unavailable, owner, _}} ->
        recover_target_tx(ctx, dst_id, owner, attempts, fun)

      {:error, {:epoch_changed, _}} when attempts > 1 ->
        run_target_tx(ctx, dst_id, attempts - 1, fun)

      {:error, {:contended, _, _}} when attempts > 1 ->
        run_target_tx(ctx, dst_id, attempts - 1, fun)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp recover_target_tx(ctx, dst_id, owner, attempts, fun) when attempts > 1 do
    case Takeover.recover(ctx.instance, dst_id, owner) do
      ok when ok == :stale or elem(ok, 0) == :ok -> run_target_tx(ctx, dst_id, attempts - 1, fun)
      :no_quorum -> {:error, {:unavailable, :no_quorum}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp recover_target_tx(_ctx, _dst_id, _owner, _attempts, _fun),
    do: {:error, {:unavailable, :owner_unreachable}}

  defp prune_user_tables!(tx, ctx, dst_idx) do
    Enum.each(ctx.prune, &prune_user_table!(tx, &1, ctx.to_partitions, dst_idx))
  end

  defp prune_user_table!(tx, %{"table" => table, "key_column" => col}, to_n, dst_idx) do
    if tx_table_exists?(tx, table) do
      q_table = Restore.quote_identifier(table)
      q_col = Restore.quote_identifier(col)
      %{rows: rows} = tx_query!(tx, "SELECT rowid, #{q_col} FROM #{q_table}", [])
      delete_foreign_rows!(tx, q_table, rows, to_n, dst_idx)
    end
  end

  defp delete_foreign_rows!(tx, q_table, rows, to_n, dst_idx) do
    for [rowid, value] <- rows, Partition.index(key_to_binary(value), to_n) != dst_idx do
      _ = tx_exec!(tx, "DELETE FROM #{q_table} WHERE rowid = ?", [rowid])
    end

    :ok
  end

  defp maybe_run_prune_fun!(_tx, %{prune_fun: nil}, _spec, _dst_id, _dst_idx), do: :ok

  defp maybe_run_prune_fun!(tx, %{prune_fun: fun} = ctx, spec, dst_id, dst_idx) do
    meta = %{
      cell_id: dst_id,
      logical_key: spec.logical_key,
      source_index: spec.src_idx,
      target_index: dst_idx,
      from_partitions: ctx.from_partitions,
      to_partitions: ctx.to_partitions,
      to_epoch: ctx.to_epoch
    }

    case fun.(tx, meta) do
      {:error, reason} -> Tx.rollback(tx, reason)
      _ -> :ok
    end
  end

  defp prune_jobs!(tx, internal, ctx, spec, dst_idx) do
    if "_atanor_jobs" in internal, do: prune_job_table!(tx, "_atanor_jobs", ctx, spec, dst_idx), else: :ok
  end

  defp prune_crons!(tx, internal, ctx, spec, dst_idx) do
    if "_atanor_cron" in internal, do: prune_job_table!(tx, "_atanor_cron", ctx, spec, dst_idx), else: :ok
  end

  defp prune_job_table!(tx, table, ctx, spec, dst_idx) do
    %{rows: rows} = tx_query!(tx, "SELECT id, worker, kind, payload FROM #{table}", [])

    for [id, worker, kind, payload] <- rows,
        owner_for_item(
          %{id: id, worker: worker, kind: kind, payload: payload},
          payload,
          ctx.job_key,
          spec,
          ctx.to_partitions
        ) !=
          dst_idx do
      _ = tx_exec!(tx, "DELETE FROM #{table} WHERE id = ?", [id])
    end

    :ok
  end

  defp prune_user_alarms!(tx, internal, ctx, spec, dst_idx) do
    if "_atanor_alarms" in internal, do: delete_foreign_alarms!(tx, ctx, spec, dst_idx), else: :ok
  end

  defp delete_foreign_alarms!(tx, ctx, spec, dst_idx) do
    %{rows: rows} = tx_query!(tx, "SELECT worker, at_ms, payload FROM _atanor_alarms WHERE worker != '@jobs'", [])

    for [worker, at_ms, payload] <- rows,
        owner_for_item(
          %{worker: worker, at_ms: at_ms, payload: payload},
          payload,
          ctx.alarm_key,
          spec,
          ctx.to_partitions
        ) !=
          dst_idx do
      _ = tx_exec!(tx, "DELETE FROM _atanor_alarms WHERE worker = ?", [worker])
    end

    :ok
  end

  defp rearm_jobs_alarm!(tx, internal, ctx, dst_id) do
    now = Alarms.now(ctx.config)
    next_due = next_jobs_due!(tx, internal, now)

    cond do
      next_due != nil ->
        ensure_alarms_table!(tx, internal)
        nonce = deterministic_nonce(ctx.reshard_id, dst_id)

        _ =
          tx_exec!(
            tx,
            "INSERT INTO _atanor_alarms (worker, at_ms, payload, attempts) VALUES ('@jobs', ?, ?, 0) " <>
              "ON CONFLICT(worker) DO UPDATE SET at_ms = excluded.at_ms, payload = excluded.payload, attempts = 0",
            [next_due, {:blob, nonce}]
          )

        :ok

      "_atanor_alarms" in internal ->
        _ = tx_exec!(tx, "DELETE FROM _atanor_alarms WHERE worker = '@jobs'", [])
        :ok

      true ->
        :ok
    end
  end

  defp ensure_alarms_table!(tx, internal) do
    _ =
      unless "_atanor_alarms" in internal do
        tx_exec!(
          tx,
          "CREATE TABLE IF NOT EXISTS _atanor_alarms (worker TEXT PRIMARY KEY, at_ms INTEGER NOT NULL, payload BLOB NOT NULL, attempts INTEGER NOT NULL DEFAULT 0)",
          []
        )
      end

    :ok
  end

  defp next_jobs_due!(tx, internal, now) do
    candidates =
      (job_due_candidates!(tx, "_atanor_jobs" in internal, now) ++
         cron_due_candidates!(tx, "_atanor_cron" in internal))
      |> Enum.reject(&is_nil/1)

    if candidates == [], do: nil, else: Enum.min(candidates)
  end

  defp job_due_candidates!(_tx, false, _now), do: []

  defp job_due_candidates!(tx, true, now) do
    %{rows: [[pending]]} = tx_query!(tx, "SELECT min(due_at_ms) FROM _atanor_jobs WHERE state = 'pending'", [])

    %{rows: [[running]]} =
      tx_query!(
        tx,
        "SELECT min(claimed_until_ms) FROM _atanor_jobs WHERE state = 'running' AND claimed_until_ms > ?",
        [now]
      )

    %{rows: [[expired]]} =
      tx_query!(
        tx,
        "SELECT count(*) FROM _atanor_jobs WHERE state = 'running' AND claimed_until_ms <= ?",
        [now]
      )

    due = if expired > 0 or (pending != nil and pending <= now), do: now
    future = if pending != nil and pending > now, do: pending
    [due, future, running]
  end

  defp cron_due_candidates!(_tx, false), do: []

  defp cron_due_candidates!(tx, true) do
    %{rows: [[at]]} = tx_query!(tx, "SELECT min(next_at_ms) FROM _atanor_cron WHERE enabled = 1", [])
    [at]
  end

  defp collect_target_summary!(tx, ctx) do
    internal = tx_internal_tables!(tx)
    row_counts = tx_table_counts!(tx, ctx.prune)
    alarms = tx_alarms!(tx, "_atanor_alarms" in internal)
    jobs = tx_count!(tx, "_atanor_jobs" in internal, @active_jobs_sql)
    crons = tx_count!(tx, "_atanor_cron" in internal, @active_crons_sql)
    dead_jobs = tx_dead_jobs!(tx, "_atanor_jobs" in internal)
    user_alarms = Enum.count(alarms, &(not Alarms.jobs_worker?(&1.worker)))

    %{
      counts: %{"rows" => row_counts, "jobs" => jobs, "crons" => crons, "alarms" => user_alarms},
      alarms: alarms,
      dead_jobs: dead_jobs
    }
  end

  defp tx_table_counts!(tx, prune) do
    for %{"table" => table} <- prune, into: %{} do
      {table, tx_count!(tx, tx_table_exists?(tx, table), "SELECT count(*) FROM " <> Restore.quote_identifier(table))}
    end
  end

  defp tx_count!(_tx, false, _sql), do: 0

  defp tx_count!(tx, true, sql) do
    %{rows: [[n]]} = tx_query!(tx, sql, [])
    n
  end

  defp tx_alarms!(_tx, false), do: []

  defp tx_alarms!(tx, true) do
    %{rows: rows} = tx_query!(tx, @alarms_sql, [])

    for [worker, at_ms, payload] <- rows do
      %{worker: worker, at_ms: at_ms, nonce: Alarms.row_nonce(worker, payload)}
    end
  end

  defp tx_dead_jobs!(_tx, false), do: []

  defp tx_dead_jobs!(tx, true) do
    %{rows: rows} = tx_query!(tx, @dead_jobs_sql, [])

    for [id, worker, kind, payload, last_error, completed_at_ms] <- rows do
      %{
        id: id,
        worker: worker,
        kind: kind,
        payload: payload,
        last_error: last_error,
        completed_at_ms: completed_at_ms
      }
    end
  end

  # -- index writing & conservation checks ------------------------------------

  defp write_target_indexes(ctx, dst_id, target) do
    with :ok <- write_alarm_indexes(ctx.store, ctx.config, dst_id, target.alarms) do
      write_dead_job_indexes(ctx, dst_id, target.dead_jobs)
    end
  end

  defp write_alarm_indexes(_store, _config, _dst_id, []), do: :ok

  defp write_alarm_indexes(store, config, dst_id, [alarm | rest]) do
    case Alarms.put_index(store, config, alarm.at_ms, alarm.worker, dst_id, alarm.nonce) do
      :ok -> write_alarm_indexes(store, config, dst_id, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp write_dead_job_indexes(_ctx, _dst_id, []), do: :ok

  defp write_dead_job_indexes(ctx, dst_id, [dead | rest]) do
    {:ok, cell} = Cell.parse(dst_id)

    body =
      Jason.encode!(%{
        "id" => dead.id,
        "cell" => dst_id,
        "worker" => dead.worker,
        "kind" => dead.kind,
        "last_error" => dead.last_error,
        "completed_at_ms" => dead.completed_at_ms
      })

    case Store.put(ctx.store, Jobs.dead_index_key(cell, dead.id), body) do
      {:ok, _} -> write_dead_job_indexes(ctx, dst_id, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify_conservation(_ctx, spec, source_info, counts_a, counts_b) do
    src = source_info.counts
    combined_rows = merge_row_counts(counts_a["rows"], counts_b["rows"])

    mismatches =
      Enum.reject(
        [
          if(combined_rows != src["rows"],
            do: {:rows, %{source: src["rows"], targets: combined_rows}}
          ),
          if(counts_a["jobs"] + counts_b["jobs"] != src["jobs"],
            do: {:jobs, %{source: src["jobs"], targets: counts_a["jobs"] + counts_b["jobs"]}}
          ),
          if(counts_a["crons"] + counts_b["crons"] != src["crons"],
            do: {:crons, %{source: src["crons"], targets: counts_a["crons"] + counts_b["crons"]}}
          ),
          if(counts_a["alarms"] + counts_b["alarms"] != src["alarms"],
            do: {:alarms, %{source: src["alarms"], targets: counts_a["alarms"] + counts_b["alarms"]}}
          )
        ],
        &is_nil/1
      )

    if mismatches == [] do
      :ok
    else
      {:error, {:conservation_mismatch, spec.src_id, Map.new(mismatches)}}
    end
  end

  # -- ownership helpers ------------------------------------------------------

  defp owner_for_item(_row, _payload, nil, spec, _to_n), do: spec.child_a_idx
  defp owner_for_item(_row, payload, :payload, spec, to_n), do: route_key_to_child(payload, spec, to_n)

  defp owner_for_item(_row, payload, {:json, field}, spec, to_n),
    do: route_json_field_to_child(payload, field, spec, to_n)

  defp owner_for_item(row, _payload, fun, spec, to_n) when is_function(fun, 1),
    do: route_key_to_child(fun.(row), spec, to_n)

  defp route_json_field_to_child(payload, field, spec, to_n) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, %{^field => value}} when value != nil -> route_key_to_child(key_to_binary(value), spec, to_n)
      _ -> spec.child_a_idx
    end
  end

  defp route_json_field_to_child(_payload, _field, spec, _to_n), do: spec.child_a_idx

  defp route_key_to_child(pk, spec, to_n) when is_binary(pk) do
    idx = Partition.index(pk, to_n)
    if idx in [spec.child_a_idx, spec.child_b_idx], do: idx, else: spec.child_a_idx
  end

  defp route_key_to_child(_other, spec, _to_n), do: spec.child_a_idx

  defp key_to_binary(v) when is_binary(v), do: v
  defp key_to_binary(v) when is_integer(v), do: Integer.to_string(v)
  defp key_to_binary(v), do: to_string(v)

  # Deterministic per-{reshard, target} nonce so resume after a crash writes the exact same S3 key.
  defp deterministic_nonce(reshard_id, dst_id) do
    :sha256
    |> :crypto.hash(reshard_id <> ":" <> dst_id)
    |> :binary.part(0, 4)
    |> Base.encode16(case: :lower)
  end

  # -- checkpoint helpers -----------------------------------------------------

  defp empty_source_info(prune) do
    rows = for %{"table" => t} <- prune, into: %{}, do: {t, 0}
    %{counts: %{"rows" => rows, "jobs" => 0, "crons" => 0, "alarms" => 0}, alarms: [], dead_jobs: []}
  end

  defp empty_checkpoint(spec) do
    %{
      "status" => "empty",
      "source" => spec.src_id,
      "logical_key" => spec.logical_key,
      "source_index" => spec.src_idx,
      "targets" => [spec.child_a_id, spec.child_b_id],
      "source_alarms" => [],
      "source_dead_jobs" => [],
      "counts" => nil
    }
  end

  defp done_checkpoint(spec, source_info, counts_a, counts_b) do
    target_counts = %{
      "rows" => merge_row_counts(counts_a["rows"], counts_b["rows"]),
      "jobs" => counts_a["jobs"] + counts_b["jobs"],
      "crons" => counts_a["crons"] + counts_b["crons"],
      "alarms" => counts_a["alarms"] + counts_b["alarms"]
    }

    %{
      "status" => "done",
      "source" => spec.src_id,
      "logical_key" => spec.logical_key,
      "source_index" => spec.src_idx,
      "targets" => [spec.child_a_id, spec.child_b_id],
      "source_alarms" => source_info.alarms,
      "source_dead_jobs" => source_info.dead_jobs,
      "counts" => %{"source" => source_info.counts, "targets" => target_counts}
    }
  end

  defp merge_row_counts(a, b), do: Map.merge(a, b, fn _k, v1, v2 -> v1 + v2 end)

  # -- sqlite tx helpers ------------------------------------------------------

  defp tx_internal_tables!(tx) do
    %{rows: rows} = tx_query!(tx, @internal_tables_sql, [])
    List.flatten(rows)
  end

  defp tx_table_exists?(tx, table) do
    %{rows: rows} = tx_query!(tx, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table])
    rows != []
  end

  defp tx_query!(tx, sql, params) do
    case Tx.query(tx, sql, params) do
      {:ok, result} -> result
      {:error, reason} -> Tx.rollback(tx, reason)
    end
  end

  defp tx_exec!(tx, sql, params) do
    case Tx.execute(tx, sql, params) do
      {:ok, result} -> result
      {:error, reason} -> Tx.rollback(tx, reason)
    end
  end

  defp remove_sqlite_files(path) do
    _ = File.rm(path)
    _ = File.rm(path <> "-wal")
    _ = File.rm(path <> "-shm")
    :ok
  end
end
