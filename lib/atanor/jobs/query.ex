defmodule Atanor.Jobs.Query do
  @moduledoc false
  # Job inspection and dead-letter operator actions (page, get, retry, discard).

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Registry}
  alias Atanor.Jobs.{Record, Wake}

  @table "_atanor_jobs"
  @select_columns "id, worker, kind, payload, state, due_at_ms, inserted_at_ms, attempts, max_attempts, last_error, operation_id"

  @doc "Lists a page of jobs in a cell."
  @spec page(atom, Cell.address(), keyword) :: {:ok, %{jobs: [map], next: String.t() | nil}} | {:error, term}
  def page(instance, cell, opts) do
    limit = Keyword.get(opts, :limit, 100)
    {clauses, params} = page_filters(Keyword.get(opts, :state), Keyword.get(opts, :after))
    sql = "SELECT #{@select_columns} FROM #{@table} #{clauses} ORDER BY id LIMIT ?"

    case Cell.query(instance, cell, sql, params ++ [limit + 1]) do
      {:ok, %{rows: rows}} -> {:ok, build_page(rows, limit)}
      {:error, reason} -> if Record.no_table?(reason), do: {:ok, %{jobs: [], next: nil}}, else: {:error, reason}
    end
  end

  @doc "Fetches a single job by id in a cell."
  @spec get(atom, Cell.address(), String.t()) :: {:ok, map} | {:error, term}
  def get(instance, cell, id) do
    sql = "SELECT #{@select_columns} FROM #{@table} WHERE id = ?"

    case Cell.query(instance, cell, sql, [id]) do
      {:ok, %{rows: [row]}} -> {:ok, row(row)}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, reason} -> if Record.no_table?(reason), do: {:error, :not_found}, else: {:error, reason}
    end
  end

  @doc "Retries a dead job, resetting its attempts."
  @spec retry(atom, Cell.address(), String.t()) :: :ok | {:error, term}
  def retry(instance, cell, id) do
    case Cell.transaction(instance, cell, &retry_tx(&1, instance, id)) do
      {:ok, {:ok, _worker}} ->
        _ = Record.delete_dead_index(instance, cell, id)
        _ = Wake.rearm(instance, cell, nil, 0)
        :ok

      {:ok, {:error, _} = error} ->
        error

      {:error, _} = error ->
        error
    end
  end

  @doc "Discards a dead job (kept as cancelled)."
  @spec discard(atom, Cell.address(), String.t()) :: :ok | {:error, term}
  def discard(instance, cell, id) do
    case Cell.transaction(instance, cell, &discard_tx(&1, instance, id)) do
      {:ok, :ok} ->
        _ = Record.delete_dead_index(instance, cell, id)
        _ = Wake.rearm(instance, cell, nil, 0)
        :ok

      {:ok, {:error, _} = error} ->
        error

      {:error, _} = error ->
        error
    end
  end

  defp retry_tx(tx, instance, id) do
    sql =
      "UPDATE #{@table} SET state = 'pending', attempts = 0, due_at_ms = ?, claimed_until_ms = NULL, " <>
        "claimed_by = NULL, last_error = NULL, completed_at_ms = NULL WHERE id = ? AND state = 'dead' RETURNING worker"

    case Tx.execute(tx, sql, [Alarms.now(Registry.config(instance)), id]) do
      {:ok, %{rows: [[worker]]}} -> {:ok, worker}
      {:ok, %{rows: []}} -> {:error, :not_dead}
      {:error, reason} -> if Record.no_table?(reason), do: {:error, :not_found}, else: Tx.rollback(tx, reason)
    end
  end

  defp discard_tx(tx, instance, id) do
    sql =
      "UPDATE #{@table} SET state = 'cancelled', unique_key = NULL, payload = x'', completed_at_ms = ? " <>
        "WHERE id = ? AND state = 'dead' RETURNING id"

    case Tx.execute(tx, sql, [Alarms.now(Registry.config(instance)), id]) do
      {:ok, %{rows: [_ | _]}} -> :ok
      {:ok, %{rows: []}} -> {:error, :not_dead}
      {:error, reason} -> if Record.no_table?(reason), do: {:error, :not_found}, else: Tx.rollback(tx, reason)
    end
  end

  defp page_filters(nil, after_id) when is_binary(after_id), do: {"WHERE id > ?", [after_id]}
  defp page_filters(nil, _after_id), do: {"", []}

  defp page_filters(state, after_id) when is_binary(after_id),
    do: {"WHERE state = ? AND id > ?", [to_string(state), after_id]}

  defp page_filters(state, _after_id), do: {"WHERE state = ?", [to_string(state)]}

  defp build_page(rows, limit) do
    {page, rest} = Enum.split(rows, limit)
    next = if rest == [], do: nil, else: page |> List.last() |> hd()
    %{jobs: Enum.map(page, &row/1), next: next}
  end

  defp row([id, worker, kind, payload, state, due, inserted, attempts, max, error, operation]) do
    %{
      id: id,
      worker: worker,
      kind: kind,
      payload: payload,
      state: state,
      due_at_ms: due,
      inserted_at_ms: inserted,
      attempts: attempts,
      max_attempts: max,
      last_error: error,
      operation_id: operation
    }
  end
end
