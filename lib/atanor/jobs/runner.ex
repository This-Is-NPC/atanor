defmodule Atanor.Jobs.Runner do
  @moduledoc false
  # Executes claimed jobs in supervised tasks, computes attempt outcomes and
  # backoff, persists terminal or retry state, emits telemetry, and chains the
  # cell's next due job onto the finished job's slot.

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Dispatch, Env, Registry, Tasks}
  alias Atanor.Jobs.{Claim, Job, Record, Slots, Wake}

  @table "_atanor_jobs"

  @type outcome_tuple :: {String.t(), String.t() | nil, integer | nil, integer | nil, 0 | 1, atom | nil}

  @doc "Claims due jobs in `cell` and starts one supervised task per job."
  @spec run(atom, Cell.address(), integer | nil) :: :ok | {:error, term}
  def run(instance, cell, alarm_at) do
    config = Registry.config(instance)

    with {:ok, claimed} <- Claim.claim_due(instance, cell, config, alarm_at) do
      for {job, lease} <- claimed do
        deployment = deployment!(instance, job.worker)
        start(instance, cell, {job, lease}, deployment, config)
      end

      :ok
    end
  end

  @doc """
  Computes the state transition for the end of an attempt:
  `{state, last_error, due_at_ms, completed_at_ms, refund, cause}`.

  `completed_at_ms` of a pending job is the start of its wait on the
  infrastructure (`nil` after a handler failure). An infrastructure error gives
  the attempt back (`refund` 1) and waits `infrastructure_timeout_ms`; only a
  handler failure consumes one of `max_attempts`.
  """
  @spec outcome(:ok | {:error | :infrastructure, term}, Job.t(), integer, map) :: outcome_tuple
  def outcome(:ok, _job, now, _config), do: {"done", nil, nil, now, 0, nil}

  def outcome({:infrastructure, reason}, job, now, config) do
    since = job.infrastructure_since_ms || now

    # The delay doubles with every error (it is the time waited so far), so a long outage is not retried
    # every `backoff_ms` by every job.
    delay = min(max(backoff(job.attempt, config), now - since), config.jobs.max_backoff_ms)

    if now - since >= config.jobs.infrastructure_timeout_ms do
      {"dead", "infrastructure: " <> error_text(reason), nil, now, 1, :infrastructure}
    else
      {"pending", error_text(reason), now + delay, since, 1, nil}
    end
  end

  def outcome({:error, reason}, job, now, config) do
    if job.attempt >= job.max_attempts do
      {"dead", error_text(reason), nil, now, 0, :max_attempts}
    else
      {"pending", error_text(reason), now + backoff(job.attempt, config), nil, 0, nil}
    end
  end

  defp start(instance, cell, {job, lease}, deployment, config) do
    started = System.monotonic_time()
    emit_started(instance, cell, {job, lease}, deployment)

    # The task takes over the slot the caller holds and gives it back by exiting, however it ends.
    {:ok, pid} =
      Task.Supervisor.start_child(Tasks.name(instance), fn ->
        run_task(instance, cell, {job, lease}, deployment, {config, started})
      end)

    Slots.transfer(instance, job.worker, pid)
  end

  defp run_task(instance, cell, {job, lease}, deployment, {config, started}) do
    ctx = %{instance: instance, cell: cell, job: job, lease: lease, started: started}

    outcome =
      case attempt(instance, cell, job, deployment, config) do
        # The node lost the cell: the new owner decides what the job does next.
        :fenced -> :lost
        # A node that drains while the job runs claims no next job.
        result -> finished(ctx, result, chain?(instance, config))
      end

    # The finish transaction claimed the cell's next due job, which takes over this job's slot (design §15.5).
    with {:ok, {row, next_lease}} <- outcome do
      start(instance, cell, {Record.job_from_row(row, cell), next_lease}, deployment, config)
    end
  end

  defp emit_started(instance, cell, {job, lease}, deployment) do
    :telemetry.execute([:atanor, :job, :started], %{count: 1}, %{
      instance: instance,
      worker: job.worker,
      deployment: deployment.id,
      cell: cell,
      id: job.id,
      kind: job.kind,
      attempt: job.attempt,
      operation_id: job.operation_id,
      claimed_until_ms: lease,
      node: node()
    })
  end

  defp chain?(instance, config), do: config.jobs.claim_on_finish and not Slots.closed?(instance)

  defp attempt(instance, cell, job, deployment, config) do
    env = Env.new(instance, deployment)
    task = Task.Supervisor.async_nolink(Tasks.name(instance), fn -> Dispatch.execute(env, cell, {:job, job}) end)
    result = Task.yield(task, config.jobs.timeout_ms) || Task.shutdown(task, :brutal_kill)
    classify_attempt(result)
  end

  defp classify_attempt({:ok, {:ok, :ok}}), do: :ok
  # The handler's own return: its error is a handler failure, whatever the term.
  defp classify_attempt({:ok, {:ok, {:error, reason}}}), do: {:error, reason}
  # Explicit infrastructure error returned by a WIT 0.2.0 WASM job handler (`job-error.infra`).
  defp classify_attempt({:ok, {:ok, {:infrastructure, reason}}}), do: {:infrastructure, reason}
  defp classify_attempt({:ok, {:error, :handler_fenced}}), do: :fenced

  # An error of Atanor or Alambique (`Atanor.Dispatch` marks it where the cell call failed, also when the
  # handler passed it through): the cell, the store or the owner could not be reached.
  defp classify_attempt({:ok, {:error, reason}}) do
    if infrastructure?(reason), do: {:infrastructure, reason}, else: {:error, reason}
  end

  defp classify_attempt({:ok, other}), do: {:error, {:bad_return, other}}
  defp classify_attempt({:exit, reason}), do: {:error, {:exit, reason}}
  defp classify_attempt(nil), do: {:error, :handler_timeout}

  defp finished(ctx, result, chain?) do
    config = Registry.config(ctx.instance)
    now = Alarms.now(config)
    transition = outcome(result, ctx.job, now, config)
    by = Atom.to_string(node())
    ctx = Map.put(ctx, :chain?, chain?)
    tx_result = Cell.transaction(ctx.instance, ctx.cell, &finish_tx(&1, ctx, transition, {config, now, by}))
    handle_finish_result(tx_result, ctx, transition, now)
  end

  defp finish_tx(tx, ctx, transition, {config, now, by}) do
    {sql, params} = finish_update(transition, ctx.job.id, ctx.lease)
    {:ok, result} = Tx.execute(tx, sql, params)
    rows = length(result.rows)
    next = if rows > 0 and ctx.chain?, do: Claim.claim_next(tx, config, ctx.job.worker, now, by)
    rearm_result = if rows > 0, do: Wake.rearm_tx(tx, ctx.instance, ctx.cell, nil, 0), else: :unchanged
    {rows, rearm_result, next}
  end

  defp finish_update({"pending", error, due, completed, refund, _cause}, job_id, lease) do
    sql =
      "UPDATE #{@table} SET state = 'pending', claimed_until_ms = NULL, claimed_by = NULL, due_at_ms = ?, last_error = ?, " <>
        "completed_at_ms = ?, attempts = attempts - ? WHERE id = ? AND state = 'running' AND claimed_until_ms = ? RETURNING id"

    {sql, [due, error, completed, refund, job_id, lease]}
  end

  defp finish_update({"done", error, _due, completed, refund, _cause}, job_id, lease) do
    sql =
      "UPDATE #{@table} SET state = ?, claimed_until_ms = NULL, claimed_by = NULL, last_error = ?, completed_at_ms = ?, attempts = attempts - ?, " <>
        "payload = x'', unique_key = CASE WHEN unique_period = 'until_done' THEN NULL ELSE unique_key END " <>
        "WHERE id = ? AND state = 'running' AND claimed_until_ms = ? RETURNING id"

    {sql, ["done", error, completed, refund, job_id, lease]}
  end

  defp finish_update({state, error, _due, completed, refund, _cause}, job_id, lease) do
    sql =
      "UPDATE #{@table} SET state = ?, claimed_until_ms = NULL, claimed_by = NULL, last_error = ?, completed_at_ms = ?, attempts = attempts - ?, " <>
        "unique_key = CASE WHEN unique_period = 'until_done' THEN NULL ELSE unique_key END " <>
        "WHERE id = ? AND state = 'running' AND claimed_until_ms = ? RETURNING id"

    {sql, [state, error, completed, refund, job_id, lease]}
  end

  defp handle_finish_result({:ok, {rows, rearm_result, next}}, ctx, transition, now) when rows > 0 do
    Wake.apply_rearm(ctx.instance, ctx.cell, rearm_result)
    maybe_record_dead(ctx, transition, now)
    emit_finished(ctx, transition)
    {:ok, next}
  end

  # The write may have been applied and answered too late: the job may already be pending again.
  defp handle_finish_result({:error, reason}, ctx, _transition, _now) do
    emit_unconfirmed(ctx, reason)
    :lost
  end

  defp handle_finish_result(_other, _ctx, _transition, _now), do: :lost

  defp maybe_record_dead(ctx, {"dead", error, _due, _completed, _refund, cause}, now) do
    Record.write_dead_index(ctx.instance, ctx.cell, ctx.job, %{reason: error, cause: cause, at_ms: now})

    :telemetry.execute([:atanor, :job, :dead], %{count: 1}, %{
      instance: ctx.instance,
      worker: ctx.job.worker,
      cell: ctx.cell,
      id: ctx.job.id,
      kind: ctx.job.kind,
      reason: error,
      cause: cause,
      node: node()
    })
  end

  defp maybe_record_dead(_ctx, _transition, _now), do: :ok

  defp emit_finished(ctx, {state, error, _due, _completed, refund, _cause}) do
    :telemetry.execute([:atanor, :job, :finished], %{duration: System.monotonic_time() - ctx.started}, %{
      instance: ctx.instance,
      worker: ctx.job.worker,
      cell: ctx.cell,
      id: ctx.job.id,
      kind: ctx.job.kind,
      attempt: ctx.job.attempt,
      result: if(state == "done", do: :ok, else: :error),
      reason: error,
      infrastructure: refund == 1,
      final: state == "dead",
      node: node()
    })
  end

  defp emit_unconfirmed(ctx, reason) do
    :telemetry.execute([:atanor, :job, :unconfirmed], %{count: 1}, %{
      instance: ctx.instance,
      worker: ctx.job.worker,
      cell: ctx.cell,
      id: ctx.job.id,
      attempt: ctx.job.attempt,
      reason: reason,
      node: node()
    })
  end

  defp backoff(attempt, config),
    do: min(config.jobs.backoff_ms * Integer.pow(2, attempt - 1), config.jobs.max_backoff_ms)

  # The errors `Atanor.Dispatch` makes of a failed attempt that reach a job: it did not fail, the cell or the
  # owner could not be reached (`Atanor.Unavailable`), or its effects are unknown. Only the result of
  # Dispatch is looked at, never the term a handler returns.
  defp infrastructure?(:unknown_outcome), do: true
  defp infrastructure?(:overloaded), do: true
  defp infrastructure?({:unavailable, _}), do: true
  defp infrastructure?(_), do: false

  defp error_text(nil), do: nil
  defp error_text(reason) when is_binary(reason), do: String.slice(reason, 0, 1000)
  defp error_text(reason), do: String.slice(inspect(reason), 0, 1000)

  defp deployment!(instance, worker) do
    {:ok, deployment} = Registry.deployment(instance, worker)
    deployment
  end
end
