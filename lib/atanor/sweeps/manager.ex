defmodule Atanor.Sweeps.Supervisor do
  @moduledoc false
  use DynamicSupervisor

  @spec child_spec(map) :: Elixir.Supervisor.child_spec()
  def child_spec(config) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}, type: :supervisor}
  end

  @spec start_link(map) :: Supervisor.on_start()
  def start_link(config), do: DynamicSupervisor.start_link(__MODULE__, config, name: name(config.name))

  @doc "The dynamic supervisor of the instance's sweep drivers."
  @spec name(atom) :: atom
  def name(instance), do: Module.concat(instance, SweepsSupervisor)

  @impl true
  def init(_config), do: DynamicSupervisor.init(strategy: :one_for_one)
end

defmodule Atanor.Sweeps.Manager do
  @moduledoc false
  # Polls the operation records and starts a driver for every running operation
  # that has no live lease, up to `sweeps.max_active` on this node.

  use GenServer

  require Logger

  alias Atanor.{Store, Sweeps}
  alias Atanor.Sweeps.{Driver, Reshard, Supervisor, Undo}

  @spec child_spec(map) :: Elixir.Supervisor.child_spec()
  def child_spec(config) do
    %{id: __MODULE__, start: {GenServer, :start_link, [__MODULE__, config, [name: name(config.name)]]}}
  end

  @spec name(atom) :: atom
  def name(instance), do: Module.concat(instance, SweepsManager)

  @impl true
  def init(config) do
    Process.send_after(self(), :poll, config.sweeps.poll_ms)
    {:ok, %{config: config, drivers: %{}, terminal: %{}}}
  end

  @impl true
  def handle_info(:poll, state) do
    state = poll(state)
    Process.send_after(self(), :poll, state.config.sweeps.poll_ms)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    drivers = for {id, {ref, other}} <- state.drivers, other != pid, into: %{}, do: {id, {ref, other}}
    {:noreply, %{state | drivers: drivers}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp poll(state) do
    instance = state.config.name
    now = System.os_time(:millisecond)
    alive = for {id, {ref, pid}} <- state.drivers, Process.alive?(pid), into: %{}, do: {id, {ref, pid}}
    state = %{state | drivers: alive}

    known = for {key, {op, expires}} <- state.terminal, expires > now, into: %{}, do: {key, op}
    _ = Reshard.poll(instance)

    case Sweeps.list(instance, nil, state.config.sweeps.max_records, known) do
      {:ok, operations} ->
        operations = cleanup(instance, operations, state.config, now)
        state = %{state | terminal: terminal(operations, state.terminal, known, state.config.sweeps.reread_ms, now)}
        start_drivers(state, instance, operations, now)

      {:error, reason} ->
        Logger.warning("atanor: could not list sweep operations: #{inspect(reason)}")
        state
    end
  rescue
    exception ->
      Logger.warning("atanor: sweep manager failed: " <> Exception.format(:error, exception, __STACKTRACE__))
      state
  end

  defp start_drivers(state, instance, operations, now) do
    Enum.reduce(Enum.sort_by(operations, & &1["created_at_ms"]), state, fn op, acc ->
      if map_size(acc.drivers) < acc.config.sweeps.max_active and start?(op, acc.drivers, now),
        do: start_driver(acc, instance, op["id"]),
        else: acc
    end)
  end

  defp start_driver(state, instance, id) do
    case DynamicSupervisor.start_child(Supervisor.name(instance), {Driver, {instance, id}}) do
      {:ok, pid} ->
        track_driver(state, id, pid)

      {:error, {:already_started, pid}} ->
        track_driver(state, id, pid)

      {:error, reason} ->
        Logger.warning("atanor: could not start sweep #{id}: #{inspect(reason)}")
        state
    end
  end

  defp track_driver(state, id, pid) do
    ref = Process.monitor(pid)
    %{state | drivers: Map.put(state.drivers, id, {ref, pid})}
  end

  # A finished record is kept for `reread_ms`, spread per key so the rereads do not coincide.
  defp terminal(operations, old, known, reread_ms, now) do
    for op <- operations, Sweeps.terminal?(op), into: %{} do
      key = "operations/" <> op["id"]

      case old do
        %{^key => entry} when is_map_key(known, key) -> {key, entry}
        _ -> {key, {op, now + reread_ms + :erlang.phash2(key, max(div(reread_ms, 2), 1))}}
      end
    end
  end

  defp cleanup(instance, operations, config, now) do
    store = Store.handle(instance)

    Enum.reject(operations, fn op ->
      old? =
        Sweeps.terminal?(op) and
          now - (op["updated_at_ms"] || op["created_at_ms"] || 0) > config.sweeps.retention_ms

      if old? do
        Undo.delete(instance, op["id"])
        _ = Store.delete(store, "operations/" <> op["id"])
        true
      else
        false
      end
    end)
  end

  defp start?(op, drivers, now) do
    op["state"] == "running" and not Map.has_key?(drivers, op["id"]) and
      (op["driver"] == nil or op["lease_until_ms"] <= now or op["driver"] == to_string(node()))
  end
end
