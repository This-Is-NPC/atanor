defmodule Atanor.Jobs.Reconcile do
  @moduledoc false
  # Releases running job claims when a node takes over a cell from a lost peer
  # (design §15.11) or hands its own cells back during drain (design §15.12),
  # and checks local SQLite on cell wake to heal overdue alarm index entries
  # (both `@jobs` and user `set_alarm` rows) with zero store trips on healthy wakes.

  require Logger

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Dispatch, Registry, Store}
  alias Atanor.Jobs.{Record, Wake}

  @table "_atanor_jobs"
  @wake_event [:alambique, :cell, :wake]
  @tables_sql "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('_atanor_alarms', '_atanor_jobs', '_atanor_cron')"
  @alarms_sql "SELECT worker, at_ms, payload FROM _atanor_alarms"
  @active_jobs_sql "SELECT EXISTS(SELECT 1 FROM _atanor_jobs WHERE state IN ('pending', 'running'))"
  @active_cron_sql "SELECT EXISTS(SELECT 1 FROM _atanor_cron WHERE enabled = 1)"

  @doc "Attaches the wake-time alarm reconciliation handler for `instance`."
  @spec attach_wake(atom) :: :ok
  def attach_wake(instance) do
    _ = :telemetry.detach(wake_handler(instance))
    :ok = :telemetry.attach(wake_handler(instance), @wake_event, &__MODULE__.handle_wake/4, instance)
  end

  @doc "Detaches the wake-time alarm reconciliation handler for `instance`."
  @spec detach_wake(atom) :: :ok
  def detach_wake(instance) do
    _ = :telemetry.detach(wake_handler(instance))
    :ok
  end

  @doc false
  @spec handle_wake([atom], map, map, atom) :: :ok
  def handle_wake(_event, _measurements, %{result: :ok, cell: cell_id, source: source}, instance)
      when source != :empty do
    if owns_waking_cell?(instance, cell_id) do
      start_wake_reconcile(instance, cell_id)
    end

    :ok
  end

  def handle_wake(_event, _measurements, _meta, _instance), do: :ok

  @doc """
  Inspects a locally awake cell's `_atanor_alarms` and `_atanor_jobs` tables and
  repairs missing `alarms/` index entries only for rows already overdue beyond
  `alarms.timeout_ms`, or rearms `@jobs` when pending/running/cron jobs exist
  without an armed `@jobs` row. Healthy wakes perform zero store trips.
  """
  @spec reconcile_on_wake(atom, String.t()) :: :ok
  def reconcile_on_wake(instance, cell_id) do
    config = Registry.config(instance)

    with {:ok, cell} <- Cell.parse(cell_id),
         true <- local_awake?(config.alambique, cell_id),
         {:ok, tables} <- local_tables(config.alambique, cell_id),
         true <- tables != [] do
      reconcile_local(instance, config, cell, cell_id, tables)
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Makes the jobs that `node` claimed in the cell `id` claimable at once, after
  this node raised the cell's epoch to `epoch` by taking it over from `node`.
  """
  @spec release_claims(atom, String.t(), node, non_neg_integer) ::
          {:ok, non_neg_integer} | :stale | {:error, term}
  def release_claims(instance, id, node, epoch), do: release(instance, id, node, epoch, true)

  @doc """
  Makes the jobs this node claimed in the cell `id` claimable at once when the
  node hands the cell back.
  """
  @spec release_own(atom, String.t()) :: {:ok, non_neg_integer} | :stale | {:error, term}
  def release_own(instance, id), do: release(instance, id, node(), nil, false)

  defp wake_handler(instance), do: {__MODULE__, :wake, instance}

  defp owns_waking_cell?(instance, cell_id) do
    case Registry.state(instance) do
      state when state in [:draining, :stopping] ->
        false

      _ ->
        registry = Module.concat(Registry.config(instance).alambique, "Registry")
        me = self()
        Process.whereis(registry) != nil and match?([{^me, _}], Elixir.Registry.lookup(registry, cell_id))
    end
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  defp start_wake_reconcile(instance, cell_id) do
    _ = Task.Supervisor.start_child(Atanor.Tasks.name(instance), fn -> reconcile_on_wake(instance, cell_id) end)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp local_awake?(alambique, cell_id), do: Alambique.load(alambique, cell_id) != :none

  defp local_tables(alambique, cell_id) do
    case Alambique.query(alambique, cell_id, @tables_sql, []) do
      {:ok, %{rows: rows}} -> {:ok, List.flatten(rows)}
      _ -> :error
    end
  end

  defp reconcile_local(instance, config, cell, cell_id, tables) do
    alarm_rows = read_local_alarms(config.alambique, cell_id, tables)
    repaired = heal_overdue_alarms(instance, config, cell_id, alarm_rows)
    rearmed = maybe_rearm_jobs(instance, config.alambique, cell, cell_id, tables, alarm_rows)

    if repaired > 0 or rearmed > 0 do
      Logger.info("atanor: wake reconciled #{cell_id} (repaired #{repaired} alarms, rearmed #{rearmed} jobs)")

      :telemetry.execute(
        [:atanor, :alarm, :reconciled],
        %{repaired: repaired, rearmed: rearmed},
        %{instance: instance, source: :wake, cell: cell_id, node: node()}
      )
    end

    :ok
  end

  defp read_local_alarms(alambique, cell_id, tables) do
    if "_atanor_alarms" in tables do
      case Alambique.query(alambique, cell_id, @alarms_sql, []) do
        {:ok, %{rows: rows}} -> rows
        _ -> []
      end
    else
      []
    end
  end

  defp heal_overdue_alarms(instance, config, cell_id, alarm_rows) do
    cutoff = Alarms.now(config) - config.alarms.timeout_ms
    overdue = for [worker, at_ms, payload] <- alarm_rows, at_ms <= cutoff, do: {worker, at_ms, payload}

    if overdue == [] do
      0
    else
      store = Store.handle(instance)

      Enum.count(overdue, fn {worker, at_ms, payload} ->
        nonce = Alarms.row_nonce(worker, payload)
        Alarms.heal_index(store, config, cell_id, at_ms, worker, nonce) == :healed
      end)
    end
  end

  defp maybe_rearm_jobs(instance, alambique, cell, cell_id, tables, alarm_rows) do
    has_jobs_alarm? = Enum.any?(alarm_rows, fn [worker | _] -> Alarms.jobs_worker?(worker) end)

    if not has_jobs_alarm? and local_active_jobs?(alambique, cell_id, tables) do
      if Wake.rearm(instance, cell) == :ok, do: 1, else: 0
    else
      0
    end
  end

  defp local_active_jobs?(alambique, cell_id, tables) do
    local_exists?(alambique, cell_id, "_atanor_jobs" in tables, @active_jobs_sql) or
      local_exists?(alambique, cell_id, "_atanor_cron" in tables, @active_cron_sql)
  end

  defp local_exists?(_alambique, _cell_id, false, _sql), do: false

  defp local_exists?(alambique, cell_id, true, sql) do
    match?({:ok, %{rows: [[1]]}}, Alambique.query(alambique, cell_id, sql, []))
  end

  defp release(instance, id, node, epoch, claim?) do
    config = Registry.config(instance)
    by = Atom.to_string(node)

    with {:ok, cell} <- Cell.parse(id),
         {:ok, result} <-
           Alambique.transaction(config.alambique, id, fn tx -> release_tx(tx, instance, cell, id, by, epoch) end) do
      apply_release(result, %{instance: instance, cell: cell, from: node, epoch: epoch, claim?: claim?})
    end
  end

  defp apply_release({:released, 0, _}, _ctx), do: {:ok, 0}
  defp apply_release(:stale, _ctx), do: :stale

  defp apply_release({:released, count, rearm_result}, ctx) do
    Wake.apply_rearm(ctx.instance, ctx.cell, rearm_result)

    :telemetry.execute([:atanor, :job, :released], %{count: count}, %{
      instance: ctx.instance,
      cell: ctx.cell,
      from: ctx.from,
      epoch: ctx.epoch,
      node: node()
    })

    # Claim them now instead of at the next scan.
    _ = if ctx.claim?, do: Dispatch.internal(ctx.instance, ctx.cell, {:jobs, nil})
    {:ok, count}
  end

  # `epoch` nil: the caller owns the cell and releases its own claims.
  defp release_tx(tx, instance, cell, id, by, epoch) do
    running = "FROM #{@table} WHERE state = 'running' AND claimed_by = ? AND claimed_until_ms > ?"
    now = Alarms.now(Registry.config(instance))

    case Tx.query(tx, "SELECT count(*) " <> running, [by, now]) do
      {:ok, %{rows: [[0]]}} ->
        {:released, 0, :unchanged}

      {:ok, _} ->
        expire_claims(tx, %{instance: instance, cell: cell, id: id, by: by, epoch: epoch, now: now}, running)

      {:error, reason} ->
        if Record.no_table?(reason), do: {:released, 0, :unchanged}, else: Tx.rollback(tx, reason)
    end
  end

  defp expire_claims(tx, ctx, running) do
    # Read inside the owner's transaction, so a later owner cannot be mistaken for this one.
    if owns?(ctx.instance, ctx.id, ctx.epoch) do
      {:ok, %{rows: rows}} =
        Tx.execute(
          tx,
          "UPDATE #{@table} SET claimed_until_ms = ? WHERE id IN (SELECT id " <> running <> ") RETURNING id",
          [ctx.now, ctx.by, ctx.now]
        )

      {:released, length(rows), Wake.rearm_tx(tx, ctx.instance, ctx.cell, nil, 0)}
    else
      :stale
    end
  end

  defp owns?(_instance, _id, nil), do: true

  defp owns?(instance, id, epoch) do
    case Alambique.lease(Registry.config(instance).alambique, id) do
      {:ok, %{epoch: ^epoch, owner: owner}} -> owner == node()
      _ -> false
    end
  end
end
