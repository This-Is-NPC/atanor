defmodule Atanor.Jobs.Wake do
  @moduledoc false
  # Manages the reserved `@jobs` alarm row in `_atanor_alarms` and its object
  # store wake index entries.

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Registry, Store}
  alias Atanor.Jobs.{Record, Schema}

  @jobs_worker "@jobs"
  @table "_atanor_jobs"

  @type alarm_entry :: {integer, String.t() | nil} | nil

  @type rearm_result ::
          :unchanged
          | {:deleted, integer | nil, String.t() | nil, non_neg_integer}
          | {:inserted, integer}
          | {:moved, integer | nil, String.t() | nil, {integer, String.t()}, non_neg_integer}

  @doc """
  Arms the `@jobs` alarm for `due` if no earlier wake exists. Returns the
  superseded `{at, nonce}` entry when replaced, or `nil` otherwise.
  """
  @spec arm!(Tx.t(), atom, Cell.address(), integer) :: alarm_entry
  def arm!(tx, instance, cell, due) do
    config = Registry.config(instance)
    id = Record.cell_id!(cell)
    current = current_alarm(tx)

    if current == nil or due < elem(current, 0) do
      upsert_alarm!(tx, instance, config, id, due)
      current
    else
      {at, nonce} = current
      heal_index(instance, config, id, Alarms.now(config), at, nonce)
      nil
    end
  end

  @doc """
  Re-arms the `@jobs` row to the next wake, conditional on `from` when given.
  """
  @spec rearm(atom, Cell.address(), integer | nil, non_neg_integer) :: :ok | {:error, term}
  def rearm(instance, cell, from \\ nil, delay \\ 0) do
    result =
      Cell.transaction(instance, cell, fn tx ->
        Schema.ensure!(tx)
        rearm_tx(tx, instance, cell, from, delay)
      end)

    case result do
      {:ok, rearm_result} -> apply_rearm(instance, cell, rearm_result)
      {:error, _} = error -> error
    end
  end

  @doc """
  Computes and applies the `@jobs` alarm update inside an open cell transaction.
  Returns the post-commit index cleanup action for `apply_rearm/3`.
  """
  @spec rearm_tx(Tx.t(), atom, Cell.address(), integer | nil, non_neg_integer) :: rearm_result
  def rearm_tx(tx, instance, cell, from, delay) do
    config = Registry.config(instance)
    now = Alarms.now(config)
    id = Record.cell_id!(cell)
    current = current_alarm(tx)
    {current_at, current_nonce} = current || {nil, nil}
    next = next_wake(tx, now, delay)
    expected = from || current_at

    if from == nil, do: heal_index(instance, config, id, now, current_at, current_nonce)

    ctx = %{instance: instance, config: config, id: id, current: current, expected: expected}
    apply_rearm_tx(tx, ctx, from, next)
  end

  @doc "Performs post-commit store index cleanup for a `rearm_tx/5` result."
  @spec apply_rearm(atom, Cell.address(), rearm_result) :: :ok
  def apply_rearm(_instance, _cell, :unchanged), do: :ok
  def apply_rearm(_instance, _cell, {:inserted, _next}), do: :ok

  def apply_rearm(instance, cell, {:deleted, current, nonce, rows}) do
    _ =
      if rows > 0 and current != nil do
        Alarms.delete_previous_index(
          Store.handle(instance),
          Registry.config(instance),
          current,
          @jobs_worker,
          Record.cell_id!(cell),
          nonce
        )
      end

    :ok
  end

  def apply_rearm(instance, cell, {:moved, current, nonce, {next, new_nonce}, rows}) do
    config = Registry.config(instance)
    id = Record.cell_id!(cell)

    _ =
      if rows > 0 do
        delete_previous_if_present(instance, config, id, current, nonce)
      else
        # Another writer moved the row first and its row names its own entry: the one written here, under
        # a nonce of its own, is referenced by no row.
        Alarms.delete_index(Store.handle(instance), config, next, @jobs_worker, id, new_nonce)
      end

    :ok
  end

  @doc """
  Deletes the superseded `@jobs` wake index entry after the replacing enqueue
  transaction has committed.
  """
  @spec delete_superseded(atom, Cell.address(), alarm_entry) :: :ok
  def delete_superseded(_instance, _cell, nil), do: :ok

  def delete_superseded(instance, cell, {at, nonce}) do
    _ =
      Alarms.delete_previous_index(
        Store.handle(instance),
        Registry.config(instance),
        at,
        @jobs_worker,
        Record.cell_id!(cell),
        nonce
      )

    :ok
  end

  defp apply_rearm_tx(tx, ctx, from, next) do
    {current_at, current_nonce} = ctx.current || {nil, nil}

    cond do
      wake_covered?(from, current_at, next) ->
        :unchanged

      next == nil ->
        delete_alarm!(tx, current_at, current_nonce, ctx.expected)

      ctx.current == nil ->
        insert_alarm!(tx, ctx, next)

      true ->
        move_alarm!(tx, ctx, current_at, current_nonce, next)
    end
  end

  # A wake not later than the next one still covers every job, and its entry exists: a scan that claims
  # the entry moves the row first, so a row still at `current_at` is unclaimed.
  defp wake_covered?(_from, current_at, next) when next == current_at, do: true

  defp wake_covered?(nil, current_at, next) when current_at != nil and next != nil and current_at <= next, do: true

  defp wake_covered?(_from, _current_at, _next), do: false

  defp upsert_alarm!(tx, instance, config, id, due) do
    nonce = put_index!(tx, instance, config, due, id)

    {:ok, _} =
      Tx.execute(
        tx,
        "INSERT INTO _atanor_alarms (worker, at_ms, payload, attempts) VALUES (?, ?, ?, 0) " <>
          "ON CONFLICT(worker) DO UPDATE SET at_ms = excluded.at_ms, payload = excluded.payload, attempts = 0",
        [@jobs_worker, due, {:blob, nonce}]
      )

    :ok
  end

  defp delete_alarm!(tx, current_at, current_nonce, expected) do
    {:ok, result} =
      Tx.execute(tx, "DELETE FROM _atanor_alarms WHERE worker = ? AND at_ms = ? RETURNING at_ms", [
        @jobs_worker,
        expected
      ])

    {:deleted, current_at, current_nonce, length(result.rows)}
  end

  defp insert_alarm!(tx, ctx, next) do
    nonce = put_index!(tx, ctx.instance, ctx.config, next, ctx.id)

    {:ok, _} =
      Tx.execute(
        tx,
        "INSERT INTO _atanor_alarms (worker, at_ms, payload, attempts) VALUES (?, ?, ?, 0)",
        [@jobs_worker, next, {:blob, nonce}]
      )

    {:inserted, next}
  end

  defp move_alarm!(tx, ctx, current_at, current_nonce, next) do
    nonce = put_index!(tx, ctx.instance, ctx.config, next, ctx.id)

    {:ok, %{rows: rows}} =
      Tx.execute(
        tx,
        "UPDATE _atanor_alarms SET at_ms = ?, attempts = 0, payload = ? WHERE worker = ? AND at_ms = ? RETURNING at_ms",
        [next, {:blob, nonce}, @jobs_worker, ctx.expected]
      )

    {:moved, current_at, current_nonce, {next, nonce}, length(rows)}
  end

  defp delete_previous_if_present(_instance, _config, _id, nil, _nonce), do: :ok

  defp delete_previous_if_present(instance, config, id, current, nonce) do
    Alarms.delete_previous_index(Store.handle(instance), config, current, @jobs_worker, id, nonce)
  end

  # A wake that is overdue by more than `alarms.timeout_ms` was not claimed: its entry is missing (a bucket
  # copied while the node ran, the cell newer than the index) or the scheduler is behind. One `HEAD` tells,
  # and only then; the entry is put back under the nonce the row names. A refused store
  # call leaves it to the next rearm.
  defp heal_index(_instance, _config, _id, _now, nil, _nonce), do: :ok

  defp heal_index(instance, config, id, now, at, nonce) do
    _ =
      if at <= now - config.alarms.timeout_ms do
        store = Store.handle(instance)
        key = Alarms.index_key(at, @jobs_worker, id, config.alarms.shards, nonce)

        if Store.head(store, key) == {:error, :not_found} do
          Alarms.put_index(store, config, at, @jobs_worker, id, nonce)
        end
      end

    :ok
  end

  defp current_alarm(tx) do
    case Tx.query(tx, "SELECT at_ms, payload FROM _atanor_alarms WHERE worker = ?", [@jobs_worker]) do
      {:ok, %{rows: [[at, nonce]]}} -> {at, normalize_nonce(nonce)}
      {:ok, %{rows: []}} -> nil
      {:error, reason} -> if Record.no_table?(reason), do: nil, else: Tx.rollback(tx, reason)
    end
  end

  defp normalize_nonce(nonce) when nonce in [nil, ""], do: nil
  defp normalize_nonce(nonce), do: nonce

  defp next_wake(tx, now, delay) do
    {:ok, %{rows: [[pending]]}} =
      Tx.query(tx, "SELECT min(due_at_ms) FROM #{@table} WHERE state = 'pending'", [])

    {:ok, %{rows: [[running]]}} =
      Tx.query(tx, "SELECT min(claimed_until_ms) FROM #{@table} WHERE state = 'running' AND claimed_until_ms > ?", [now])

    {:ok, %{rows: [[expired]]}} =
      Tx.query(tx, "SELECT count(*) FROM #{@table} WHERE state = 'running' AND claimed_until_ms <= ?", [now])

    cron = next_cron_wake(tx)
    due = if expired > 0 or (pending != nil and pending <= now), do: now + delay
    future = if pending != nil and pending > now, do: pending
    candidates = Enum.reject([due, future, running, cron], &is_nil/1)
    if candidates == [], do: nil, else: Enum.min(candidates)
  end

  defp next_cron_wake(tx) do
    if Schema.feature?(tx, :cron) do
      {:ok, %{rows: [[at]]}} = Tx.query(tx, "SELECT min(next_at_ms) FROM _atanor_cron WHERE enabled = 1", [])
      at
    end
  end

  defp put_index!(tx, instance, config, at_ms, id) do
    nonce = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    case Alarms.put_index(Store.handle(instance), config, at_ms, @jobs_worker, id, nonce) do
      :ok -> nonce
      {:error, reason} -> Tx.rollback(tx, {:store, reason})
    end
  end
end
