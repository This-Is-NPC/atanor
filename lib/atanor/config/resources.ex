defmodule Atanor.Config.Resources do
  @moduledoc false
  # Validation of `:memory` and `:disk` options and derivation of Alambique awake/wake/disk budgets.

  alias Atanor.Admission
  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Disk
  alias Atanor.Memory

  @doc false
  @spec memory!(term) :: map
  def memory!(nil), do: Defaults.memory()

  def memory!(opts) do
    defaults = Defaults.memory()
    Validate.check!(Keyword.keyword?(opts), ":memory must be a keyword list")
    Validate.check!(Keyword.keys(opts) -- Map.keys(defaults) == [], ":memory has only #{inspect(Map.keys(defaults))}")
    memory = Map.merge(defaults, Map.new(opts))
    memory = if Keyword.has_key?(opts, :hibernate_fraction), do: memory, else: default_hibernate(memory)

    check_memory_fractions!(memory)
    _ = check_memory_intervals_and_paths!(memory)
    memory
  end

  @doc false
  @spec disk!(term, String.t()) :: map
  def disk!(opts, data_dir) do
    opts = opts || []
    defaults = Map.put(Defaults.disk(), :probe, &Disk.filesystem_bytes/1)
    Validate.check!(Keyword.keyword?(opts), ":disk must be a keyword list")
    Validate.check!(Keyword.keys(opts) -- Map.keys(defaults) == [], ":disk has only #{inspect(Map.keys(defaults))}")
    disk = Map.merge(defaults, Map.new(opts))

    check_disk_fields!(disk)
    {budget, source} = Disk.budget(disk, data_dir)
    Map.merge(disk, %{budget: budget, budget_source: source})
  end

  # Derives awake and wake budgets from memory, then wires disk budget into `:alambique` options.
  @doc false
  @spec apply_budgets(keyword, map, map) :: {keyword, atom}
  def apply_budgets(alambique, memory, disk) do
    {alambique, awake_source} = awake_budget(alambique, memory)
    alambique = wake_budget(alambique, memory)
    alambique = apply_disk_budget(alambique, disk)
    {alambique, awake_source}
  end

  defp check_memory_fractions!(memory) do
    hysteresis = Admission.hysteresis()

    Validate.check!(
      is_nil(memory.limit_bytes) or Validate.positive_integer?(memory.limit_bytes),
      ":memory :limit_bytes must be nil or a positive integer"
    )

    Validate.check!(
      unit_fraction?(memory.awake_fraction),
      ":memory :awake_fraction must be a number above 0 and at most 1"
    )

    Validate.check!(
      unit_fraction?(memory.wake_fraction),
      ":memory :wake_fraction must be a number above 0 and at most 1"
    )

    Validate.check!(
      is_nil(memory.refuse_fraction) or bounded_fraction?(memory.refuse_fraction, hysteresis),
      ":memory :refuse_fraction must be nil or a number above #{hysteresis} and at most 1"
    )

    Validate.check!(
      valid_hibernate_fraction?(memory.hibernate_fraction, memory.refuse_fraction),
      ":memory :hibernate_fraction must be nil or a number above 0 and below :refuse_fraction (below 1 without one)"
    )
  end

  defp check_memory_intervals_and_paths!(memory) do
    Validate.check!(
      Validate.positive_integer?(memory.hibernate_batch),
      ":memory :hibernate_batch must be a positive integer"
    )

    Validate.check!(
      Validate.positive_integer?(memory.hibernate_interval_ms),
      ":memory :hibernate_interval_ms must be a positive integer"
    )

    Validate.check!(Validate.positive_integer?(memory.sample_ms), ":memory :sample_ms must be a positive integer")

    for key <- [:cgroup_path, :current_path, :stat_path] do
      Validate.check!(is_binary(memory[key]), ":memory :#{key} must be a string")
    end
  end

  defp check_disk_fields!(disk) do
    check_disk_fractions!(disk)
    Validate.check!(Validate.positive_integer?(disk.sample_ms), ":disk :sample_ms must be a positive integer")
    Validate.check!(is_function(disk.probe, 1), ":disk :probe must be a function of one argument")
  end

  defp check_disk_fractions!(disk) do
    gap = Admission.hysteresis()

    Validate.check!(
      is_nil(disk.max_bytes) or Validate.positive_integer?(disk.max_bytes),
      ":disk :max_bytes must be nil or a positive integer"
    )

    Validate.check!(
      unit_fraction?(disk.fraction),
      ":disk :fraction must be a number above 0 and at most 1"
    )

    Validate.check!(
      bounded_fraction?(disk.evict_fraction, gap),
      ":disk :evict_fraction must be a number above #{gap} and at most 1"
    )

    Validate.check!(
      is_nil(disk.refuse_fraction) or bounded_fraction?(disk.refuse_fraction, disk.evict_fraction),
      ":disk :refuse_fraction must be nil or a number above :evict_fraction and at most 1"
    )
  end

  defp unit_fraction?(value), do: is_number(value) and value > 0 and value <= 1
  defp bounded_fraction?(value, low), do: is_number(value) and value > low and value <= 1

  defp valid_hibernate_fraction?(nil, _refuse), do: true

  defp valid_hibernate_fraction?(value, refuse),
    do: is_number(value) and value > 0 and value < (refuse || 1)

  # A refuse mark below the default pressure mark pulls it down, so an existing setting stays valid.
  defp default_hibernate(%{refuse_fraction: refuse} = memory) when is_number(refuse) and refuse * 0.9 < 0.75,
    do: %{memory | hibernate_fraction: refuse * 0.9}

  defp default_hibernate(memory), do: memory

  # `awake: [max_bytes:]` is the operator's when given (nil: no ceiling); else it follows the memory limit and
  # the working set now, at boot, before any cell is awake. An explicit `memory_budget_bytes` leaves derivation
  # to Alambique's budget layer.
  defp awake_budget(alambique, memory) do
    if Keyword.get(alambique, :memory_budget_bytes) != nil do
      {alambique, :option}
    else
      derive_awake_budget(alambique, memory)
    end
  end

  defp derive_awake_budget(alambique, memory) do
    awake = Keyword.get(alambique, :awake, [])
    baseline = memory_baseline(memory)

    case Memory.awake_max_bytes(memory, Keyword.fetch(awake, :max_bytes), baseline) do
      {max_bytes, source} when source in [:limit_bytes, :cgroup] ->
        {Keyword.put(alambique, :awake, Keyword.put(awake, :max_bytes, max_bytes)), source}

      {_, source} ->
        {alambique, source}
    end
  end

  defp memory_baseline(memory) do
    case Memory.working_set(memory) do
      {:ok, bytes} -> bytes
      :error -> nil
    end
  end

  # The wakes in flight are bounded by the headroom above the refuse mark (`Atanor.Memory.wake_limits/1`);
  # each option the operator gave stays. An explicit `memory_budget_bytes` leaves `max_wakes` to Alambique.
  defp wake_budget(alambique, memory) do
    case Memory.wake_budget(memory) do
      nil -> alambique
      budget -> apply_wake_limits(alambique, budget)
    end
  end

  defp apply_wake_limits(alambique, budget) do
    limits =
      case get_in(alambique, [:restore, :edge_bytes]) do
        nil -> Memory.wake_limits(budget)
        edge -> Memory.wake_limits(budget, edge)
      end

    alambique =
      if Keyword.get(alambique, :memory_budget_bytes) != nil,
        do: alambique,
        else: put_missing(alambique, :awake, :max_wakes, limits.max_wakes)

    put_missing(alambique, :restore, :max_inflight_bytes, limits.max_inflight_bytes)
  end

  defp apply_disk_budget(alambique, disk) do
    if Keyword.get(alambique, :disk_budget_bytes) != nil,
      do: alambique,
      else: Disk.alambique_options(alambique, disk.budget, disk.sample_ms)
  end

  defp put_missing(alambique, group, key, value) do
    opts = Keyword.get(alambique, group, [])
    Keyword.put(alambique, group, Keyword.put_new(opts, key, value))
  end
end
