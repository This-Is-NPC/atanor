defmodule Atanor.Config.HotCells do
  @moduledoc false
  # Validation of `:hot_cells` placement and read-replica options.

  alias Atanor.Cell
  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate

  @threshold_pairs [
    write_exit: :write_enter,
    read_exit: :read_enter,
    queue_exit: :queue_enter,
    cpu_exit: :cpu_enter,
    replica_exit: :replica_enter
  ]

  @doc false
  @spec hot_cells!(term, keyword) :: map
  def hot_cells!(nil, _alambique), do: Defaults.hot_cells()

  def hot_cells!(opts, alambique) do
    Validate.check!(Keyword.keyword?(opts), ":hot_cells must be a keyword list")
    {tags, opts} = Keyword.pop(opts, :tags, [])
    {affinity, opts} = Keyword.pop(opts, :affinity, [])
    {release_deadline, opts} = Keyword.pop(opts, :release_deadline_ms)

    check_tags_and_affinity!(tags, affinity, release_deadline)
    hot = Validate.settings!(opts, Map.drop(Defaults.hot_cells(), [:tags, :affinity, :release_deadline_ms]), :hot_cells)
    check_thresholds!(hot, alambique)

    Map.merge(hot, %{tags: tags, affinity: affinity, release_deadline_ms: release_deadline})
  end

  defp check_tags_and_affinity!(tags, affinity, release_deadline) do
    Validate.check!(
      is_list(tags) and Enum.all?(tags, &(is_binary(&1) and &1 != "")),
      ":hot_cells :tags must be a list of strings"
    )

    Validate.check!(
      is_list(affinity) and Enum.all?(affinity, &affinity_rule?/1),
      ":hot_cells :affinity must be a list of {namespace, tag}"
    )

    Validate.check!(
      is_nil(release_deadline) or Validate.non_neg_integer?(release_deadline),
      ":hot_cells :release_deadline_ms must be nil or a non-negative integer"
    )
  end

  defp affinity_rule?({ns, tag}) when is_binary(ns) and is_binary(tag) and tag != "",
    do: Cell.validate_namespace(ns) == :ok

  defp affinity_rule?(_), do: false

  defp check_thresholds!(hot, alambique) do
    for {exit_key, enter_key} <- @threshold_pairs do
      Validate.check!(hot[exit_key] < hot[enter_key], ":hot_cells :#{exit_key} must be below :#{enter_key}")
    end

    Validate.check!(hot.cpu_enter <= 100 and hot.margin <= 100, ":hot_cells :cpu_enter and :margin are percentages")

    Validate.check!(
      not hot.replicas or Keyword.get(alambique, :replicas, false) != false,
      ":hot_cells :replicas needs the Alambique replicas: give alambique: [replicas: []]"
    )
  end
end
