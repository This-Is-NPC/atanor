defmodule Atanor.Jobs.Enqueue do
  @moduledoc false
  # Enqueues one-off jobs and recurring cron schedules, validating specs and
  # enforcing cell queue, uniqueness, and tombstone limits.

  alias Alambique.Tx
  alias Atanor.{Alarms, Cell, Env, Registry}
  alias Atanor.Jobs.{Cron, Record, Schema, Wake}

  @table "_atanor_jobs"

  @type enqueue_result :: {:ok, String.t()} | {:ok, {:duplicate, String.t()}}

  @doc "Enqueues a job in its own transaction using a worker's `Env`."
  @spec enqueue(Env.t(), Cell.address(), map) :: enqueue_result | {:error, term}
  def enqueue(%Env{} = env, cell, spec) do
    result =
      Cell.transaction(
        env.instance,
        cell,
        fn tx -> enqueue_granted_tx(tx, env, cell, spec) end,
        idempotent: true
      )

    enqueue_committed(env.instance, cell, result)
  end

  @doc "Enqueues a job inside the transaction of a native worker."
  @spec enqueue(Tx.t(), Env.t(), Cell.address(), map) :: enqueue_result | {:error, term}
  def enqueue(tx, %Env{} = env, cell, spec) do
    with :ok <- granted(env, cell), do: enqueue(tx, env.instance, Env.worker(env), cell, spec)
  end

  @doc "Enqueues a job inside a transaction, naming the worker directly."
  @spec enqueue(Tx.t(), atom, String.t(), Cell.address(), map) :: enqueue_result
  def enqueue(tx, instance, worker, cell, spec) do
    tx |> enqueue_tx(instance, worker, cell, spec) |> elem(0)
  end

  @doc "Enqueues a job in its own transaction, naming the worker directly."
  @spec enqueue_direct(atom, String.t(), Cell.address(), map) :: enqueue_result | {:error, term}
  def enqueue_direct(instance, worker, cell, spec) when is_atom(instance) and is_binary(worker) do
    result =
      Cell.transaction(instance, cell, fn tx -> enqueue_tx(tx, instance, worker, cell, spec) end, idempotent: true)

    enqueue_committed(instance, cell, result)
  end

  @doc "Registers a recurring job inside a native worker's transaction."
  @spec cron(Tx.t(), Env.t(), Cell.address(), map) :: enqueue_result | {:error, term}
  def cron(tx, %Env{} = env, cell, spec) do
    with :ok <- granted(env, cell), do: cron(tx, env.instance, Env.worker(env), cell, spec)
  end

  @doc "Registers a recurring job inside a transaction, naming the worker directly."
  @spec cron(Tx.t(), atom, String.t(), Cell.address(), map) :: enqueue_result
  def cron(tx, instance, worker, cell, spec) do
    config = Registry.config(instance)
    now = Alarms.now(config)
    spec = normalize_cron!(spec, config.jobs, now)
    Schema.ensure!(tx, [:cron])
    check_cron!(tx, config.jobs)
    id = Record.new_id(now)

    case unique_cron(tx, worker, spec) do
      {:duplicate, existing} ->
        {:ok, {:duplicate, existing}}

      :ok ->
        insert_cron!(tx, id, worker, spec, now)
        _ = Wake.arm!(tx, instance, cell, spec.next_at_ms)
        {:ok, id}
    end
  end

  defp enqueue_granted_tx(tx, env, cell, spec) do
    case granted(env, cell) do
      :ok -> enqueue_tx(tx, env.instance, Env.worker(env), cell, spec)
      error -> {error, nil}
    end
  end

  # The result and the `@jobs` index entry that the enqueue replaced (`nil` when none), which only a
  # caller that owns its transaction can delete, once it has committed.
  defp enqueue_tx(tx, instance, worker, cell, spec) do
    config = Registry.config(instance)
    now = Alarms.now(config)
    spec = normalize!(spec, config.jobs, now)
    Schema.ensure!(tx)
    if Record.full?(tx, config.jobs, byte_size(spec.payload)), do: Tx.rollback(tx, :queue_full)
    id = Record.new_id(now)

    with :ok <- unique_conflict(tx, worker, spec, now),
         :ok <- check_tombstones!(tx, config.jobs, spec),
         :ok <- operation_marker(tx, spec) do
      insert!(tx, id, worker, spec, now)
      superseded = Wake.arm!(tx, instance, cell, spec.due_at_ms)
      emit_enqueued(instance, worker, cell, spec)
      {{:ok, id}, superseded}
    else
      {:duplicate, existing} -> {{:ok, {:duplicate, existing}}, nil}
    end
  end

  defp enqueue_committed(instance, cell, {:ok, {result, superseded}}) do
    Wake.delete_superseded(instance, cell, superseded)
    result
  end

  defp enqueue_committed(_instance, _cell, {:error, _} = error), do: error

  defp emit_enqueued(instance, worker, cell, spec) do
    :telemetry.execute([:atanor, :job, :enqueued], %{count: 1}, %{
      instance: instance,
      worker: worker,
      cell: cell,
      kind: spec.kind,
      operation_id: spec.operation_id,
      unique: spec.unique_key != nil,
      node: node()
    })
  end

  defp insert!(tx, id, worker, spec, now) do
    {:ok, _} =
      Tx.execute(
        tx,
        "INSERT INTO #{@table} (id, worker, kind, payload, state, due_at_ms, inserted_at_ms, attempts, max_attempts, " <>
          "unique_key, unique_period, unique_until_ms, idempotency_key, operation_id) " <>
          "VALUES (?, ?, ?, ?, 'pending', ?, ?, 0, ?, ?, ?, ?, ?, ?)",
        [
          id,
          worker,
          spec.kind,
          {:blob, spec.payload},
          spec.due_at_ms,
          now,
          spec.max_attempts,
          spec.unique_key,
          spec.unique_period,
          spec.unique_until_ms,
          spec.idempotency_key || id,
          spec.operation_id
        ]
      )

    :ok
  end

  defp insert_cron!(tx, id, worker, spec, now) do
    {:ok, _} =
      Tx.execute(
        tx,
        "INSERT INTO _atanor_cron (id, worker, kind, payload, expression, timezone, next_at_ms, max_attempts, unique_key, idempotency_key, enabled, inserted_at_ms) " <>
          "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?)",
        [
          id,
          worker,
          spec.kind,
          {:blob, spec.payload},
          spec.expression,
          spec.timezone,
          spec.next_at_ms,
          spec.max_attempts,
          spec.unique_key,
          spec.idempotency_key || id,
          now
        ]
      )

    :ok
  end

  defp operation_marker(_tx, %{operation_id: nil}), do: :ok

  defp operation_marker(tx, spec) do
    case Tx.query(tx, "SELECT id FROM #{@table} WHERE operation_id = ? LIMIT 1", [spec.operation_id]) do
      {:ok, %{rows: [[existing]]}} -> {:duplicate, existing}
      {:ok, %{rows: []}} -> :ok
      {:error, reason} -> Tx.rollback(tx, reason)
    end
  end

  defp unique_conflict(_tx, _worker, %{unique_key: nil}, _now), do: :ok

  defp unique_conflict(tx, worker, spec, now) do
    {:ok, %{rows: rows}} =
      Tx.query(tx, "SELECT id, state, unique_until_ms FROM #{@table} WHERE worker = ? AND unique_key = ?", [
        worker,
        spec.unique_key
      ])

    resolve_unique_conflict(tx, rows, now)
  end

  defp resolve_unique_conflict(_tx, [], _now), do: :ok

  defp resolve_unique_conflict(tx, [[id, state, until_ms]], now) do
    if state in ["done", "cancelled"] or (until_ms != nil and until_ms <= now) do
      {:ok, _} = Tx.execute(tx, "UPDATE #{@table} SET unique_key = NULL WHERE id = ?", [id])
      :ok
    else
      {:duplicate, id}
    end
  end

  defp unique_cron(_tx, _worker, %{unique_key: nil}), do: :ok

  defp unique_cron(tx, worker, spec) do
    case Tx.query(tx, "SELECT id FROM _atanor_cron WHERE worker = ? AND unique_key = ? AND enabled = 1", [
           worker,
           spec.unique_key
         ]) do
      {:ok, %{rows: [[id]]}} -> {:duplicate, id}
      {:ok, %{rows: []}} -> :ok
    end
  end

  defp check_cron!(tx, config) do
    {:ok, %{rows: [[count]]}} = Tx.query(tx, "SELECT count(*) FROM _atanor_cron", [])
    if count >= config.max_cron, do: Tx.rollback(tx, :too_many_crons)
  end

  # A `:forever` row is never purged, so the cell holds at most `max_tombstones` of them.
  defp check_tombstones!(tx, config, %{unique_period: "forever"}) do
    {:ok, %{rows: [[count]]}} = Tx.query(tx, "SELECT count(*) FROM #{@table} WHERE unique_period = 'forever'", [])
    if count >= config.max_tombstones, do: Tx.rollback(tx, :too_many_tombstones)
    :ok
  end

  defp check_tombstones!(_tx, _config, _spec), do: :ok

  defp normalize!(spec, config, now) do
    {period, until_ms} = spec |> fetch_field(:unique_period, "unique_period", :until_done) |> period!(now)

    %{
      kind: spec |> fetch_field(:kind, "kind") |> validate_kind!(),
      payload: spec |> fetch_field(:payload, "payload", "") |> validate_payload!(config.max_payload_bytes),
      due_at_ms: spec |> fetch_field(:scheduled_at_ms, "scheduled_at_ms", now) |> validate_scheduled!(),
      max_attempts:
        spec |> fetch_field(:max_attempts, "max_attempts", config.max_attempts) |> validate_max_attempts!(config),
      unique_key: spec |> fetch_field(:unique_key, "unique_key") |> validate_optional_string!(200, "unique_key"),
      unique_period: period,
      unique_until_ms: until_ms,
      idempotency_key:
        spec |> fetch_field(:idempotency_key, "idempotency_key") |> validate_optional_string!(200, "idempotency_key"),
      operation_id: spec |> fetch_field(:operation_id, "operation_id") |> validate_optional_string!(100, "operation_id")
    }
  end

  defp normalize_cron!(spec, config, now) do
    base = normalize!(spec, config, now)
    expression = fetch_field(spec, :expression, "expression")
    timezone = fetch_timezone(spec)

    unless is_binary(expression), do: raise(ArgumentError, "a cron job needs an expression")

    opts = cron_opts(timezone, config)

    case Cron.next_after(expression, now, opts) do
      {:ok, next} ->
        Map.merge(base, %{expression: expression, timezone: timezone, next_at_ms: next})

      {:error, {:timezone, reason}} ->
        raise ArgumentError, "invalid cron timezone #{inspect(timezone)}: #{inspect(reason)}"

      {:error, reason} ->
        raise ArgumentError, "invalid cron expression: #{inspect(reason)}"
    end
  end

  defp fetch_timezone(spec) do
    raw =
      cond do
        Map.has_key?(spec, :timezone) -> Map.fetch!(spec, :timezone)
        Map.has_key?(spec, "timezone") -> Map.fetch!(spec, "timezone")
        true -> nil
      end

    if is_nil(raw), do: Cron.default_timezone(), else: raw
  end

  defp cron_opts(timezone, %{time_zone_database: nil}), do: [timezone: timezone]
  defp cron_opts(timezone, %{time_zone_database: db}), do: [timezone: timezone, time_zone_database: db]

  defp fetch_field(spec, atom_key, string_key, default \\ nil) do
    spec[atom_key] || spec[string_key] || default
  end

  defp validate_kind!(kind) when is_binary(kind) and kind != "" and byte_size(kind) <= 100, do: kind
  defp validate_kind!(_), do: raise(ArgumentError, "a job kind is a non-empty string of at most 100 bytes")

  defp validate_payload!(payload, max_bytes) when is_binary(payload) and byte_size(payload) <= max_bytes, do: payload

  defp validate_payload!(_, max_bytes),
    do: raise(ArgumentError, "a job payload must be a binary of at most #{max_bytes} bytes")

  defp validate_scheduled!(scheduled) when is_integer(scheduled), do: scheduled
  defp validate_scheduled!(_), do: raise(ArgumentError, "a job's scheduled_at_ms must be an integer")

  defp validate_max_attempts!(max_attempts, config)
       when is_integer(max_attempts) and max_attempts >= 1 and max_attempts <= config.max_attempts,
       do: max_attempts

  defp validate_max_attempts!(_, _), do: raise(ArgumentError, "invalid job max_attempts")

  defp validate_optional_string!(nil, _max, _label), do: nil

  defp validate_optional_string!(value, max, _label) when is_binary(value) and byte_size(value) <= max, do: value

  defp validate_optional_string!(_, _max, label), do: raise(ArgumentError, "invalid #{label}")

  defp period!(:until_done, _now), do: {"until_done", nil}
  defp period!("until_done", _now), do: {"until_done", nil}
  defp period!(:forever, _now), do: {"forever", nil}
  defp period!("forever", _now), do: {"forever", nil}
  defp period!({:seconds, n}, now) when is_integer(n) and n > 0, do: {"seconds", now + n * 1000}
  defp period!([:seconds, n], now) when is_integer(n) and n > 0, do: {"seconds", now + n * 1000}
  defp period!(%{"seconds" => n}, now) when is_integer(n) and n > 0, do: {"seconds", now + n * 1000}
  defp period!(other, _now), do: raise(ArgumentError, "invalid unique_period: #{inspect(other)}")

  defp granted(%Env{deployment: %{manifest: manifest}}, {ns, _}) do
    cond do
      not manifest.jobs -> {:error, {:not_granted, :jobs}}
      not is_map_key(manifest.cells, ns) -> {:error, {:not_granted, {:cell, ns}}}
      true -> :ok
    end
  end
end
