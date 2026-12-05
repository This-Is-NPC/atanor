defmodule Atanor.Jobs.Record do
  @moduledoc false
  # Shared job row, queue-limit, id, and dead-index helpers used across the
  # job lifecycle modules.

  alias Alambique.Tx
  alias Atanor.{Cell, Store}
  alias Atanor.Jobs.Job

  @table "_atanor_jobs"

  @doc "The cell id string for a cell address."
  @spec cell_id!(Cell.address()) :: String.t()
  def cell_id!(cell) do
    {:ok, id} = Cell.id(cell)
    id
  end

  @doc "Generates a time-ordered job or cron id."
  @spec new_id(integer) :: String.t()
  def new_id(now) do
    now
    |> Integer.to_string(36)
    |> String.pad_leading(9, "0")
    |> Kernel.<>(Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))
  end

  @doc """
  Whether the cell's pending and running jobs are at `max_pending`, or adding
  `size` bytes of payload would pass `max_cell_bytes`.
  """
  @spec full?(Tx.t(), map, non_neg_integer) :: boolean
  def full?(tx, config, size) do
    {:ok, %{rows: [[count, bytes]]}} =
      Tx.query(
        tx,
        "SELECT count(*), coalesce(sum(length(payload)), 0) FROM #{@table} WHERE state IN ('pending','running')",
        []
      )

    count >= config.max_pending or bytes + size > config.max_cell_bytes
  end

  @doc "Converts a claimed SQLite row into an `Atanor.Jobs.Job` struct."
  @spec job_from_row(list, Cell.address()) :: Job.t()
  def job_from_row([id, worker, kind, payload, due, inserted, attempts, max, key, operation, infra_since], cell) do
    %Job{
      id: id,
      cell: cell,
      worker: worker,
      kind: kind,
      payload: payload,
      attempt: attempts,
      max_attempts: max,
      idempotency_key: key || id,
      operation_id: operation,
      due_at_ms: due,
      inserted_at_ms: inserted,
      infrastructure_since_ms: infra_since
    }
  end

  @doc "The object store key for a dead job's index entry."
  @spec dead_index_key(Cell.address(), String.t()) :: String.t()
  def dead_index_key(cell, id), do: "jobs/dead/#{cell_id!(cell)}/#{id}"

  @doc "Writes the dead-letter index object for a job."
  @spec write_dead_index(atom, Cell.address(), Job.t(), map) :: :ok
  def write_dead_index(instance, cell, job, %{reason: error, cause: cause, at_ms: now}) do
    body =
      Jason.encode!(%{
        id: job.id,
        cell: cell_id!(cell),
        worker: job.worker,
        kind: job.kind,
        reason: error,
        cause: cause,
        at_ms: now
      })

    _ = Store.put(Store.handle(instance), dead_index_key(cell, job.id), body)
    :ok
  end

  @doc "Deletes the dead-letter index object for a job."
  @spec delete_dead_index(atom, Cell.address(), String.t()) :: :ok | {:error, term}
  def delete_dead_index(instance, cell, id), do: Store.delete(Store.handle(instance), dead_index_key(cell, id))

  @doc "Whether a SQLite error reports a missing table."
  @spec no_table?(term) :: boolean
  def no_table?(reason) when is_binary(reason), do: String.contains?(reason, "no such table")
  def no_table?(_), do: false
end
