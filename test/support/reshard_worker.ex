defmodule Atanor.Test.ReshardWorker do
  @moduledoc """
  Test worker for online partition resharding tests. Supports partitioned data
  writes/reads, job enqueues, and `set_alarm` calls, recording every executed
  job and alarm in SQLite tables on the physical cell that ran it.
  """
  @behaviour Atanor.Worker

  alias Atanor.{Env, Request, Response}

  @migrations [
    [1, "CREATE TABLE log (id INTEGER PRIMARY KEY AUTOINCREMENT, pk TEXT NOT NULL, n INTEGER NOT NULL)"],
    [2, "CREATE TABLE job_runs (id INTEGER PRIMARY KEY AUTOINCREMENT, job_id TEXT NOT NULL, payload TEXT NOT NULL)"],
    [3, "CREATE TABLE alarm_runs (id INTEGER PRIMARY KEY AUTOINCREMENT, payload TEXT NOT NULL)"]
  ]

  @cell {"events", "stream"}

  def migrations, do: @migrations

  @impl true
  def route_key(%Request{path: "/p/" <> pk}, _env), do: {:cell, "events", "stream", pk}
  def route_key(%Request{path: "/job/" <> pk}, _env), do: {:cell, "events", "stream", pk}
  def route_key(%Request{path: "/alarm/" <> pk}, _env), do: {:cell, "events", "stream", pk}
  def route_key(_request, _env), do: :none

  @impl true
  def handle_request(%Request{method: "POST", path: "/p/" <> pk, body: body}, env) do
    {:ok, cell} = Env.partition(env, @cell, pk)

    case Env.execute(env, cell, "INSERT INTO log (pk, n) VALUES (?, ?)", [pk, String.to_integer(body)]) do
      {:ok, _} -> json(200, %{node: node(), cell: elem(cell, 1)})
      {:error, reason} -> json(500, %{node: node(), error: inspect(reason)})
    end
  end

  def handle_request(%Request{method: "GET", path: "/p/" <> pk}, env) do
    {:ok, cell} = Env.partition(env, @cell, pk)

    case Env.query(env, cell, "SELECT n FROM log WHERE pk = ? ORDER BY id", [pk]) do
      {:ok, %{rows: rows}} -> json(200, %{node: node(), cell: elem(cell, 1), rows: List.flatten(rows)})
      {:error, reason} -> json(500, %{node: node(), error: inspect(reason)})
    end
  end

  def handle_request(%Request{method: "POST", path: "/job/" <> pk, body: body}, env) do
    {:ok, cell} = Env.partition(env, @cell, pk)
    %{"payload" => payload, "scheduled_at_ms" => at} = Jason.decode!(body)

    case Env.enqueue(env, cell, %{kind: "work", payload: payload, scheduled_at_ms: at}) do
      {:ok, id} -> json(200, %{id: id, cell: elem(cell, 1)})
      {:error, reason} -> json(500, %{error: inspect(reason)})
    end
  end

  def handle_request(%Request{method: "POST", path: "/alarm/" <> pk, body: body}, env) do
    {:ok, cell} = Env.partition(env, @cell, pk)
    %{"payload" => payload, "at_ms" => at} = Jason.decode!(body)

    case Env.set_alarm(env, cell, at, payload) do
      :ok -> json(200, %{cell: elem(cell, 1)})
      {:error, reason} -> json(500, %{error: inspect(reason)})
    end
  end

  def handle_request(%Request{method: "GET", path: "/all"}, env) do
    {:ok, cells} = Env.partitions(env, @cell)

    result =
      Enum.reduce_while(cells, {:ok, []}, fn {_, key} = cell, {:ok, acc} ->
        with {:ok, %{rows: log_rows}} <- Env.query(env, cell, "SELECT pk, n FROM log ORDER BY id"),
             {:ok, %{rows: job_rows}} <- Env.query(env, cell, "SELECT job_id, payload FROM job_runs ORDER BY id"),
             {:ok, %{rows: alarm_rows}} <- Env.query(env, cell, "SELECT payload FROM alarm_runs ORDER BY id") do
          shard = %{cell: key, log: log_rows, job_runs: job_rows, alarm_runs: List.flatten(alarm_rows)}
          {:cont, {:ok, [shard | acc]}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, shards} -> json(200, %{partitions: length(cells), shards: Enum.reverse(shards)})
      {:error, reason} -> json(500, %{error: inspect(reason)})
    end
  end

  def handle_request(_request, _env), do: json(404, %{error: "not_found"})

  @impl true
  def handle_job(job, env) do
    {:ok, _} = Env.execute(env, job.cell, "INSERT INTO job_runs (job_id, payload) VALUES (?, ?)", [job.id, job.payload])
    :ok
  end

  @impl true
  def handle_alarm(cell, payload, env) do
    {:ok, _} = Env.execute(env, cell, "INSERT INTO alarm_runs (payload) VALUES (?)", [payload])
    :ok
  end

  defp json(status, term),
    do: %Response{status: status, headers: [{"content-type", "application/json"}], body: Jason.encode!(term)}

  @doc "Attaches a one-shot telemetry gate on `[:atanor, :reshard, :shard]` for deterministic fault injection."
  def attach_shard_gate(handler_id, test_pid) do
    :telemetry.attach(
      handler_id,
      [:atanor, :reshard, :shard],
      &__MODULE__.handle_shard_gate/4,
      %{test_pid: test_pid, handler_id: handler_id}
    )
  end

  @doc false
  def handle_shard_gate(_event, _measurements, meta, %{test_pid: test_pid, handler_id: handler_id}) do
    _ = :telemetry.detach(handler_id)
    send(test_pid, {:reshard_shard_gate, self(), meta})

    receive do
      :proceed -> :ok
    after
      30_000 -> :ok
    end
  end
end
