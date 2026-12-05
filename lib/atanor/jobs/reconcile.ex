defmodule Atanor.Jobs.Reconcile do
  @moduledoc false
  # Releases running job claims when a node takes over a cell from a lost peer
  # (design §15.11) or hands its own cells back during drain (design §15.12).

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Dispatch, Registry}
  alias Atanor.Jobs.{Record, Wake}

  @table "_atanor_jobs"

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
