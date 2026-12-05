defmodule Atanor.Feed.Supervisor do
  @moduledoc false
  # The dynamic supervisor of the instance's change feed tailers. A tailer is
  # started by the first subscriber and stops when none remain.

  use DynamicSupervisor

  @spec child_spec(map) :: Supervisor.child_spec()
  def child_spec(config) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [config]}, type: :supervisor}
  end

  @spec start_link(map) :: Supervisor.on_start()
  def start_link(config), do: DynamicSupervisor.start_link(__MODULE__, :ok, name: name(config.name))

  @doc "The dynamic supervisor of the instance's feed tailers."
  @spec name(atom) :: atom
  def name(instance), do: Module.concat(instance, FeedSupervisor)

  @doc "Starts the instance's tailer at `position`, or returns the running one."
  @spec start_tailer(atom, String.t() | nil) :: {:ok, pid} | {:error, term}
  def start_tailer(instance, position) do
    case DynamicSupervisor.start_child(name(instance), {Atanor.Feed.Tailer, {instance, position}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  def init(_arg), do: DynamicSupervisor.init(strategy: :one_for_one)
end
