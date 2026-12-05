defmodule Atanor.Jobs.Claim do
  @moduledoc false
  # Fires due cron schedules, purges expired terminal rows, selects and claims
  # due jobs under per-cell and per-node concurrency limits, and re-arms the
  # cell's `@jobs` wake alarm.

  require Logger

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Fence, Registry}
  alias Atanor.Jobs.{Cron, Job, Record, Schema, Slots, Wake}

  @table "_atanor_jobs"

  @doc """
  Scans a cell for due jobs, fires due crons, purges expired terminal rows,
  claims runnable jobs into `'running'`, and re-arms the `@jobs` alarm.
  """
  @spec claim_due(atom, Cell.address(), map, integer | nil) :: {:ok, [{Job.t(), integer}]} | {:error, term}
  def claim_due(instance, cell, config, alarm_at) do
    now = Alarms.now(config)

    with {:ok, listed} <- claim_candidates(instance, cell, config, now),
         candidates = deployed_candidates(instance, listed),
         ctx = %{instance: instance, cell: cell, config: config, alarm_at: alarm_at, listed?: listed != []},
         {:ok, {claimed, rearm_result}} <- claim_batch(ctx, candidates) do
      Wake.apply_rearm(instance, cell, rearm_result)
      {:ok, claimed}
    end
  end

  @doc """
  Claims the next due job of `worker` inside a finish transaction when the cell
  still has room under `cell_concurrency`.
  """
  @spec claim_next(Tx.t(), map, String.t(), integer, String.t()) :: {list, integer} | nil
  def claim_next(tx, config, worker, now, by) do
    {:ok, %{rows: [[running]]}} =
      Tx.query(tx, "SELECT count(*) FROM #{@table} WHERE state = 'running' AND claimed_until_ms > ?", [now])

    with true <- running < config.jobs.cell_concurrency,
         {:ok, %{rows: [[id, ^worker]]}} <-
           Tx.query(
             tx,
             "SELECT id, worker FROM #{@table} WHERE (state = 'pending' AND due_at_ms <= ?) OR (state = 'running' AND claimed_until_ms <= ?) " <>
               "ORDER BY due_at_ms, id LIMIT 1",
             [now, now]
           ) do
      lease = now + config.jobs.claim_ms

      {:ok, %{rows: [row]}} =
        Tx.execute(
          tx,
          "UPDATE #{@table} SET state = 'running', claimed_until_ms = ?, claimed_by = ?, attempts = attempts + 1 WHERE id = ? " <>
            "RETURNING id, worker, kind, payload, due_at_ms, inserted_at_ms, attempts, max_attempts, idempotency_key, operation_id, completed_at_ms",
          [lease, by, id]
        )

      {row, lease}
    else
      _ -> nil
    end
  end

  defp deployed_candidates(instance, listed) do
    Enum.filter(listed, fn [_, worker | _] -> match?({:ok, _}, Registry.deployment(instance, worker)) end)
  end

  defp claim_candidates(instance, cell, config, now) do
    Cell.transaction(instance, cell, fn tx ->
      Schema.ensure!(tx, [:indexes])
      cron!(tx, config, now)
      purge!(tx, instance, cell, config, now)
      select_due(tx, config, now)
    end)
  end

  defp select_due(tx, config, now) do
    {:ok, %{rows: [[running]]}} =
      Tx.query(tx, "SELECT count(*) FROM #{@table} WHERE state = 'running' AND claimed_until_ms > ?", [now])

    take = max(config.jobs.cell_concurrency - running, 0)

    if take == 0 do
      []
    else
      sql =
        "SELECT id, worker, kind, payload, due_at_ms, inserted_at_ms, attempts, max_attempts, idempotency_key, operation_id " <>
          "FROM #{@table} WHERE (state = 'pending' AND due_at_ms <= ?) OR (state = 'running' AND claimed_until_ms <= ?) " <>
          "ORDER BY due_at_ms, id LIMIT ?"

      {:ok, %{rows: rows}} = Tx.query(tx, sql, [now, now, min(take, config.jobs.batch_size)])
      rows
    end
  end

  # Re-arms `@jobs` in the claim transaction, so a scan costs one cell transaction, not two.
  defp claim_batch(ctx, candidates) do
    # The node that runs the claim, which awaits the attempt: not the cell owner whose transaction records it.
    by = Atom.to_string(node())
    selected = checkout_candidates(ctx.instance, candidates)

    case Cell.transaction(ctx.instance, ctx.cell, &claim_tx(&1, ctx, candidates, selected, by)) do
      {:ok, {claimed, rearm_result}} ->
        release_unclaimed(ctx.instance, selected, claimed)
        jobs = for {row, lease} <- claimed, do: {Record.job_from_row(row, ctx.cell), lease}
        {:ok, {jobs, rearm_result}}

      {:error, reason} ->
        release_all(ctx.instance, selected)
        {:error, reason}
    end
  end

  defp checkout_candidates(instance, candidates) do
    Enum.flat_map(candidates, fn [id, worker | _] = row ->
      case Slots.checkout(instance, worker) do
        :ok -> [{id, worker, row}]
        :none -> []
      end
    end)
  end

  defp claim_tx(tx, %{instance: instance, cell: cell, config: config} = ctx, candidates, selected, by) do
    # The claim lasts from the moment it is written, not from the start of the scan: a slow cell
    # must not shorten it below the attempt it has to outlast (`jobs.timeout_ms`).
    now = Alarms.now(config)
    lease = now + config.jobs.claim_ms
    runnable = runnable_selected(instance, cell, selected)
    room = cell_room(tx, config.jobs, now)
    claimed = claim_selected(tx, runnable, room, %{lease: lease, by: by, now: now})
    Schema.ensure!(tx)
    delay = claim_rearm_delay(ctx.listed?, candidates, claimed, config.jobs)
    {claimed, Wake.rearm_tx(tx, instance, cell, ctx.alarm_at, delay)}
  end

  # A cell taken over before the old lease ended starts no handler yet (design §8.13).
  defp runnable_selected(instance, cell, selected) do
    if Fence.held?(instance, Record.cell_id!(cell)), do: [], else: selected
  end

  # Runs of one cell can overlap (an alarm and a finishing job): the bound is checked here, where it is serialized.
  defp cell_room(tx, jobs_config, now) do
    {:ok, %{rows: [[running]]}} =
      Tx.query(tx, "SELECT count(*) FROM #{@table} WHERE state = 'running' AND claimed_until_ms > ?", [now])

    max(jobs_config.cell_concurrency - running, 0)
  end

  defp claim_rearm_delay(listed?, candidates, claimed, jobs_config) do
    if (listed? and candidates == []) or (candidates != [] and claimed == []),
      do: jobs_config.wait_ms,
      else: 0
  end

  defp claim_selected(tx, selected, room, claim_ctx) do
    {claimed, _room} =
      Enum.reduce_while(selected, {[], room}, fn
        _, {acc, 0} -> {:halt, {acc, 0}}
        {id, _worker, _row}, {acc, left} -> claim_one(tx, id, claim_ctx, acc, left)
      end)

    Enum.reverse(claimed)
  end

  defp claim_one(tx, id, %{lease: lease, by: by, now: now}, acc, left) do
    sql =
      "UPDATE #{@table} SET state = 'running', claimed_until_ms = ?, claimed_by = ?, attempts = attempts + 1 " <>
        "WHERE id = ? AND ((state = 'pending' AND due_at_ms <= ?) OR (state = 'running' AND claimed_until_ms <= ?)) " <>
        "RETURNING id, worker, kind, payload, due_at_ms, inserted_at_ms, attempts, max_attempts, idempotency_key, operation_id, completed_at_ms"

    case Tx.execute(tx, sql, [lease, by, id, now, now]) do
      {:ok, %{rows: [job]}} -> {:cont, {[{job, lease} | acc], left - 1}}
      _ -> {:cont, {acc, left}}
    end
  end

  defp release_unclaimed(instance, selected, claimed) do
    claimed_ids = MapSet.new(claimed, fn {[id | _], _} -> id end)
    for {id, worker, _row} <- selected, not MapSet.member?(claimed_ids, id), do: Slots.release(instance, worker)
    :ok
  end

  defp release_all(instance, selected) do
    for {_id, worker, _row} <- selected, do: Slots.release(instance, worker)
    :ok
  end

  # -- cron firing & purging -------------------------------------------------

  defp cron!(tx, config, now) do
    for row <- due_crons(tx, config, now), do: fire_cron!(tx, row, config, now)
    :ok
  end

  defp due_crons(tx, config, now) do
    if Schema.feature?(tx, :cron) do
      Schema.ensure_cron_columns!(tx)

      sql =
        "SELECT id, worker, kind, payload, expression, timezone, next_at_ms, max_attempts, idempotency_key " <>
          "FROM _atanor_cron WHERE enabled = 1 AND next_at_ms <= ? ORDER BY next_at_ms LIMIT ?"

      {:ok, %{rows: rows}} = Tx.query(tx, sql, [now, config.jobs.batch_size])
      rows
    else
      []
    end
  end

  defp fire_cron!(tx, [id, worker, kind, payload, expression, timezone, next_at, max, key], config, now) do
    case Cron.next_after(expression, now, cron_opts(timezone, config.jobs)) do
      {:ok, following} ->
        # A fire into a full queue is skipped: the schedule moves on.
        next_id = maybe_insert_cron_job!(tx, config, {worker, kind, payload, max, "#{key}:#{next_at}"}, now)

        {:ok, _} =
          Tx.execute(
            tx,
            "UPDATE _atanor_cron SET next_at_ms = ?, last_job_id = coalesce(?, last_job_id) WHERE id = ?",
            [following, next_id, id]
          )

        :ok

      {:error, reason} ->
        Logger.warning("atanor: cron #{id} is invalid and is disabled: #{inspect(reason)}")
        {:ok, _} = Tx.execute(tx, "UPDATE _atanor_cron SET enabled = 0 WHERE id = ?", [id])
        :ok
    end
  end

  defp cron_opts(timezone, jobs_config) do
    tz = timezone || Cron.default_timezone()

    case jobs_config.time_zone_database do
      nil -> [timezone: tz]
      db -> [timezone: tz, time_zone_database: db]
    end
  end

  defp maybe_insert_cron_job!(tx, config, {worker, kind, payload, max, idempotency_key}, now) do
    if Record.full?(tx, config.jobs, byte_size(payload)) do
      nil
    else
      next_id = Record.new_id(now)

      {:ok, _} =
        Tx.execute(
          tx,
          "INSERT INTO #{@table} (id, worker, kind, payload, state, due_at_ms, inserted_at_ms, attempts, max_attempts, idempotency_key) " <>
            "VALUES (?, ?, ?, ?, 'pending', ?, ?, 0, ?, ?)",
          [next_id, worker, kind, {:blob, payload}, now, now, max, idempotency_key]
        )

      next_id
    end
  end

  # Terminal rows are kept for listing and retry, then removed in bounded
  # batches. A `:forever` unique row is a tombstone and is never purged.
  defp purge!(tx, instance, cell, config, now) do
    done_before = now - config.jobs.retention_ms

    {:ok, _} =
      Tx.execute(
        tx,
        "DELETE FROM #{@table} WHERE id IN (SELECT id FROM #{@table} " <>
          "WHERE state IN ('done','cancelled') AND completed_at_ms < ? AND (unique_period IS NULL OR unique_period != 'forever') LIMIT ?)",
        [done_before, config.jobs.purge_limit]
      )

    if config.jobs.dead_retention_ms != :infinity, do: purge_dead!(tx, instance, cell, config, now)
    :ok
  end

  defp purge_dead!(tx, instance, cell, config, now) do
    {:ok, %{rows: expired}} =
      Tx.query(
        tx,
        "SELECT id FROM #{@table} WHERE state = 'dead' AND completed_at_ms < ? " <>
          "AND (unique_period IS NULL OR unique_period != 'forever') LIMIT ?",
        [now - config.jobs.dead_retention_ms, config.jobs.purge_limit]
      )

    # A row goes only with its index object. A refused delete keeps the row, and the next purge repeats
    # it; a delete is idempotent.
    for [id] <- expired, Record.delete_dead_index(instance, cell, id) == :ok do
      {:ok, _} = Tx.execute(tx, "DELETE FROM #{@table} WHERE id = ?", [id])
    end

    :ok
  end
end
