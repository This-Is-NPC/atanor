defmodule Atanor.Config.Cluster do
  @moduledoc false
  # Validation of cluster, membership, routing, takeover, rebalance, drain/stop, migration, readiness, and deployments.

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate

  @detector_positive_keys [
    :interval_ms,
    :min_std_ms,
    :window,
    :indirect_timeout_ms,
    :indirect_round_timeout_ms,
    :reprobe_ms,
    :reconnect_ms,
    :stall_intervals,
    :forget_after_ms
  ]

  @doc false
  @spec detector!(term) :: map
  def detector!(nil), do: Defaults.detector()

  def detector!(opts) do
    detector = parse_detector!(opts)
    check_detector_fields!(detector)
    %{detector | phi_threshold: detector.phi_threshold * 1.0}
  end

  @doc false
  @spec takeover!(term) :: map
  def takeover!(opts), do: Validate.settings!(opts, Defaults.takeover(), :takeover)

  @doc false
  @spec rebalance!(term) :: map
  def rebalance!(opts) do
    rebalance = Validate.settings!(opts, Defaults.rebalance(), :rebalance)
    Validate.check!(rebalance.max_moves_per_s in 1..20, ":rebalance :max_moves_per_s must be from 1 to 20")
    rebalance
  end

  @doc false
  @spec routing!(term) :: map
  def routing!(opts), do: Validate.settings!(opts, Defaults.routing(), :routing)

  @doc false
  @spec stop!(term) :: map
  def stop!(opts) do
    stop = Validate.settings!(opts, Defaults.stop(), :stop)
    Validate.check!(stop.sigterm in [:drain, :stop], ":stop :sigterm must be :drain or :stop")
    Validate.check!(stop.drain_timeout_ms <= stop.shutdown_ms, ":stop :drain_timeout_ms must not exceed :shutdown_ms")
    stop
  end

  @doc false
  @spec migrate!(term) :: map
  def migrate!(opts), do: Validate.settings!(opts, Defaults.migrate(), :migrate)

  @doc false
  @spec deployments!(term) :: map
  def deployments!(opts), do: Validate.limits!(opts, Defaults.deployments(), :deployments)

  @doc false
  @spec ready!(term) :: map
  def ready!(opts) do
    ready = Validate.limits!(opts, Defaults.ready(), :ready)
    Validate.check!(ready.retry_ms <= ready.timeout_ms, ":ready :retry_ms must not exceed :timeout_ms")
    ready
  end

  defp parse_detector!(opts) do
    defaults = Defaults.detector()
    {indirect, rest} = extract_indirect!(opts)
    detector = merge_detector(defaults, rest, indirect)

    Validate.check!(
      Map.keys(detector) -- Map.keys(defaults) == [],
      ":detector options are #{inspect(Map.keys(defaults))}"
    )

    detector
  end

  defp extract_indirect!(opts) do
    {indirect, rest} = if Keyword.keyword?(opts), do: Keyword.pop(opts, :indirect, []), else: {nil, opts}

    valid? =
      Keyword.keyword?(rest) and Keyword.keyword?(indirect) and
        Keyword.keys(indirect) -- [:k, :timeout_ms, :round_timeout_ms] == []

    Validate.check!(valid?, ":detector must be a keyword list; :indirect takes :k, :timeout_ms and :round_timeout_ms")
    {indirect, rest}
  end

  defp merge_detector(defaults, rest, indirect) do
    defaults
    |> Map.merge(Map.new(rest))
    |> Map.put(:indirect_k, Keyword.get(indirect, :k, defaults.indirect_k))
    |> Map.put(:indirect_timeout_ms, Keyword.get(indirect, :timeout_ms, defaults.indirect_timeout_ms))
    |> Map.put(
      :indirect_round_timeout_ms,
      Keyword.get(indirect, :round_timeout_ms, defaults.indirect_round_timeout_ms)
    )
  end

  defp check_detector_fields!(detector) do
    for key <- @detector_positive_keys do
      Validate.check!(Validate.positive_integer?(detector[key]), ":detector #{key} must be a positive integer")
    end

    Validate.check!(
      Validate.non_neg_integer?(detector.acceptable_pause_ms),
      ":detector acceptable_pause_ms must be a non-negative integer"
    )

    Validate.check!(
      Validate.non_neg_integer?(detector.indirect_k),
      ":detector indirect k must be a non-negative integer"
    )

    Validate.check!(
      is_number(detector.seed_spread) and detector.seed_spread >= 0 and detector.seed_spread < 1,
      ":detector seed_spread must be a number from 0 to below 1"
    )

    Validate.check!(
      is_number(detector.phi_threshold) and detector.phi_threshold > 0,
      ":detector phi_threshold must be a positive number"
    )
  end
end
