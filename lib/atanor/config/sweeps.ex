defmodule Atanor.Config.Sweeps do
  @moduledoc false
  # Validation of `:sweeps` and sweep guard options.

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Sweeps

  @doc false
  @spec sweeps!(term) :: map
  def sweeps!(nil), do: Map.merge(Defaults.sweeps(), Defaults.sweeps_guards())

  def sweeps!(opts) do
    guard_defaults = Defaults.sweeps_guards()
    {guards, rest} = split_guards(opts, Map.keys(guard_defaults))
    guards = Map.merge(guard_defaults, Map.new(guards))
    check_guards!(guards)

    sweeps = rest |> Validate.settings!(Defaults.sweeps(), :sweeps) |> Map.merge(guards)
    Validate.check!(sweeps.renew_ms < sweeps.lease_ttl_ms, ":sweeps :renew_ms must be less than :lease_ttl_ms")

    Validate.check!(
      sweeps.cell_timeout_ms < sweeps.lease_ttl_ms,
      ":sweeps :cell_timeout_ms must be less than :lease_ttl_ms"
    )

    sweeps
  end

  defp split_guards(opts, guard_keys) do
    if Keyword.keyword?(opts), do: Keyword.split(opts, guard_keys), else: {[], opts}
  end

  defp check_guards!(guards) do
    case Sweeps.check_options(guards) do
      :ok -> :ok
      {:error, message} -> Validate.check!(false, ":sweeps #{message}")
    end
  end
end
