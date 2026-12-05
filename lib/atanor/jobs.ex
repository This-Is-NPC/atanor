defmodule Atanor.Jobs do
  @moduledoc """
  Jobs per cell and the managed bulk operations' queue (design §15).

  A job is a row in the cell's SQLite, written in the same transaction as the
  worker's data. The earliest due job is the cell's `@jobs` alarm, a reserved
  row in `_atanor_alarms`; a sleeping cell is woken only when a job is due.
  Delivery is at least once. A job id is stable across retries and takeovers;
  it is the default idempotency key.
  """

  alias Alambique.Tx
  alias Atanor.{Cell, Env}
  alias Atanor.Jobs.{Enqueue, Job, Query, Reconcile, Record, Runner, Slots, Wake}

  @doc "Enqueue a job inside the transaction of a native worker."
  @spec enqueue(Tx.t(), Env.t(), Cell.address(), map) ::
          {:ok, String.t()} | {:ok, {:duplicate, String.t()}} | {:error, term}
  def enqueue(tx, env, cell, spec), do: Enqueue.enqueue(tx, env, cell, spec)

  @doc "Enqueue a job inside a transaction, naming the worker directly."
  @spec enqueue(Tx.t(), atom, String.t(), Cell.address(), map) ::
          {:ok, String.t()} | {:ok, {:duplicate, String.t()}}
  def enqueue(tx, instance, worker, cell, spec), do: Enqueue.enqueue(tx, instance, worker, cell, spec)

  @doc "Enqueue a job in its own transaction, naming the worker directly."
  @spec enqueue_direct(atom, String.t(), Cell.address(), map) ::
          {:ok, String.t()} | {:ok, {:duplicate, String.t()}} | {:error, term}
  def enqueue_direct(instance, worker, cell, spec) when is_atom(instance) and is_binary(worker),
    do: Enqueue.enqueue_direct(instance, worker, cell, spec)

  @doc "Enqueue a job in its own transaction (no worker data to join)."
  @spec enqueue(Env.t(), Cell.address(), map) :: {:ok, String.t()} | {:ok, {:duplicate, String.t()}} | {:error, term}
  def enqueue(env, cell, spec), do: Enqueue.enqueue(env, cell, spec)

  @doc """
  Registers a recurring job. The cron row is a schedule; each fire inserts a
  normal job with the deterministic idempotency key `<cron id>:<fire ms>`.
  `spec` takes `:expression` (five-field cron) and an optional `:timezone`
  (IANA time zone name, defaulting to `"Etc/UTC"`).
  """
  @spec cron(Tx.t(), Env.t(), Cell.address(), map) ::
          {:ok, String.t()} | {:ok, {:duplicate, String.t()}} | {:error, term}
  def cron(tx, env, cell, spec), do: Enqueue.cron(tx, env, cell, spec)

  @spec cron(Tx.t(), atom, String.t(), Cell.address(), map) :: {:ok, String.t()} | {:ok, {:duplicate, String.t()}}
  def cron(tx, instance, worker, cell, spec), do: Enqueue.cron(tx, instance, worker, cell, spec)

  @doc false
  # Called by `Atanor.Alarms` for the reserved `@jobs` row. It claims due jobs
  # inside `Cell.transaction` and starts one supervised task per job.
  @spec run(atom, Cell.address(), integer | nil) :: :ok | {:error, term}
  def run(instance, cell, alarm_at), do: Runner.run(instance, cell, alarm_at)

  @doc false
  # Makes the jobs that `node` claimed in the cell `id` claimable at once, after this node raised the
  # cell's epoch from `epoch - 1` to `epoch` by taking it over from `node` (design §15.11).
  @spec release_claims(atom, String.t(), node, non_neg_integer) ::
          {:ok, non_neg_integer} | :stale | {:error, term}
  def release_claims(instance, id, node, epoch), do: Reconcile.release_claims(instance, id, node, epoch)

  @doc false
  # Makes the jobs this node claimed in the cell `id` claimable at once, when the node hands the cell back
  # (design §15.12).
  @spec release_own(atom, String.t()) :: {:ok, non_neg_integer} | :stale | {:error, term}
  def release_own(instance, id), do: Reconcile.release_own(instance, id)

  @doc "The runner's slot counts on this node."
  @spec stats(atom) :: map
  def stats(instance), do: Slots.stats(instance)

  @doc false
  @spec page(atom, Cell.address(), keyword) :: {:ok, %{jobs: [map], next: String.t() | nil}} | {:error, term}
  def page(instance, cell, opts), do: Query.page(instance, cell, opts)

  @doc false
  @spec get(atom, Cell.address(), String.t()) :: {:ok, map} | {:error, term}
  def get(instance, cell, id), do: Query.get(instance, cell, id)

  @doc "Retries a dead job, resetting its attempts."
  @spec retry(atom, Cell.address(), String.t()) :: :ok | {:error, term}
  def retry(instance, cell, id), do: Query.retry(instance, cell, id)

  @doc "Discards a dead job (kept as cancelled)."
  @spec discard(atom, Cell.address(), String.t()) :: :ok | {:error, term}
  def discard(instance, cell, id), do: Query.discard(instance, cell, id)

  @doc false
  @spec dead_index_key(Cell.address(), String.t()) :: String.t()
  def dead_index_key(cell, id), do: Record.dead_index_key(cell, id)

  @doc false
  @spec cell_id!(Cell.address()) :: String.t()
  def cell_id!(cell), do: Record.cell_id!(cell)

  @doc false
  @spec outcome(:ok | {:error | :infrastructure, term}, Job.t(), integer, map) :: Runner.outcome_tuple()
  def outcome(result, job, now, config), do: Runner.outcome(result, job, now, config)

  @doc false
  @spec rearm(atom, Cell.address(), integer | nil, non_neg_integer) :: :ok | {:error, term}
  def rearm(instance, cell, from \\ nil, delay \\ 0), do: Wake.rearm(instance, cell, from, delay)
end
