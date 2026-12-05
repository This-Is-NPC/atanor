defmodule Atanor.Config.Validate do
  @moduledoc false
  # Shared option validation helpers used by `Atanor.Config` and its subsystem modules.

  @doc false
  @spec check!(boolean, String.t()) :: :ok
  def check!(true, _message), do: :ok
  def check!(false, message), do: raise(ArgumentError, message)

  @doc false
  @spec positive_integer?(term) :: boolean
  def positive_integer?(value), do: is_integer(value) and value > 0

  @doc false
  @spec non_neg_integer?(term) :: boolean
  def non_neg_integer?(value), do: is_integer(value) and value >= 0

  @doc false
  @spec loopback?(:inet.ip_address()) :: boolean
  def loopback?({127, _, _, _}), do: true
  def loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  def loopback?(_ip), do: false

  # Keyword overrides of positive-integer defaults.
  @doc false
  @spec limits!(term, map, atom) :: map
  def limits!(nil, defaults, _option), do: defaults

  def limits!(opts, defaults, option) do
    valid? =
      Keyword.keyword?(opts) and
        Enum.all?(opts, fn {key, value} -> is_map_key(defaults, key) and positive_integer?(value) end)

    check!(valid?, ":#{option} must be a keyword list with positive integers for #{inspect(Map.keys(defaults))}")
    Map.merge(defaults, Map.new(opts))
  end

  # Keyword overrides typed by each default value (boolean, atom, positive integer or nil).
  @doc false
  @spec settings!(term, map, atom) :: map
  def settings!(nil, defaults, _option), do: defaults

  def settings!(opts, defaults, option) do
    valid? =
      Keyword.keyword?(opts) and
        Enum.all?(opts, fn {key, value} -> is_map_key(defaults, key) and setting?(defaults[key], value) end)

    check!(
      valid?,
      ":#{option} must be a keyword list for #{inspect(Map.keys(defaults))}: booleans or positive integers"
    )

    Map.merge(defaults, Map.new(opts))
  end

  @doc false
  @spec setting?(term, term) :: boolean
  def setting?(default, value) when is_boolean(default), do: is_boolean(value)
  def setting?(default, value) when is_atom(default) and not is_nil(default), do: is_atom(value)
  def setting?(nil, value), do: is_nil(value) or positive_integer?(value)
  def setting?(_default, value), do: positive_integer?(value)
end
