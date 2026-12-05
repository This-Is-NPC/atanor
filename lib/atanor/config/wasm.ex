defmodule Atanor.Config.Wasm do
  @moduledoc false
  # Validation of WASM limits, package limits, worker secrets, hosts, and capability grants.

  alias Atanor.Cell
  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Manifest
  alias Atanor.Package

  @doc false
  @spec wasm!(term) :: map
  def wasm!(opts), do: Validate.settings!(opts, Defaults.wasm(), :wasm)

  @doc false
  @spec package!(term) :: map
  def package!(opts), do: Validate.limits!(opts, Package.limits(), :package)

  @doc false
  @spec secrets!(term) :: map
  def secrets!(secrets) do
    valid? = is_map(secrets) and Enum.all?(secrets, &valid_worker_secrets?/1)
    Validate.check!(valid?, ":secrets must be a map from worker name to a map of secret name to value (strings)")
    secrets
  end

  @doc false
  @spec hosts!(term) :: map | nil
  def hosts!(nil), do: nil

  def hosts!(hosts) do
    valid? = is_map(hosts) and Enum.all?(hosts, &valid_worker_hosts?/1)
    Validate.check!(valid?, ":hosts must map worker names to lists of host patterns (\"host\" or \"*.domain\")")
    hosts
  end

  # An operator map from a name to the list of values it may use; absent means no map.
  @doc false
  @spec grants!(term, atom, (term -> boolean), (term -> boolean)) :: map | nil
  def grants!(nil, _option, _key?, _value?), do: nil

  def grants!(map, option, key?, value?) do
    valid? =
      is_map(map) and
        Enum.all?(map, fn {key, values} -> key?.(key) and is_list(values) and Enum.all?(values, value?) end)

    Validate.check!(valid?, ":#{option} must map names to lists of valid entries")
    map
  end

  @doc false
  @spec worker_grants!(keyword) :: map
  def worker_grants!(opts) do
    %{
      secrets: secrets!(Keyword.get(opts, :secrets, %{})),
      hosts: hosts!(opts[:hosts]),
      namespaces:
        grants!(
          opts[:namespaces],
          :namespaces,
          &(Cell.validate_namespace(&1) == :ok),
          &Manifest.worker_name?/1
        ),
      callers: grants!(opts[:callers], :callers, &Manifest.worker_name?/1, &Manifest.worker_name?/1) || %{},
      http_allow: grants!(opts[:http_allow], :http_allow, &Manifest.worker_name?/1, &Manifest.host_pattern?/1),
      modules: grants!(opts[:modules], :modules, &Manifest.worker_name?/1, &Manifest.module_name?/1),
      package: package!(opts[:package])
    }
  end

  defp valid_worker_secrets?({worker, values}) when is_binary(worker) and is_map(values) do
    Enum.all?(values, &match?({k, v} when is_binary(k) and is_binary(v), &1))
  end

  defp valid_worker_secrets?(_), do: false

  defp valid_worker_hosts?({worker, patterns}) when is_binary(worker) and is_list(patterns) do
    Enum.all?(patterns, &Manifest.host_pattern?/1)
  end

  defp valid_worker_hosts?(_), do: false
end
