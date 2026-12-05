defmodule Atanor.Config.Jobs do
  @moduledoc false
  # Validation of `:jobs`, `:alarms`, and `:feed` consumer options.

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate

  @doc false
  @spec jobs!(term) :: map
  def jobs!(nil), do: Defaults.jobs()

  def jobs!(opts) do
    defaults = Defaults.jobs()
    {dead, rest} = pop_opt(opts, :dead_retention_ms)
    {tzdb, rest} = pop_opt(rest, :time_zone_database)
    jobs = Validate.settings!(rest, defaults, :jobs)
    dead = dead_retention!(dead, defaults.dead_retention_ms)
    tzdb = time_zone_database!(tzdb)

    check_jobs_constraints!(jobs)
    Map.merge(jobs, %{dead_retention_ms: dead, time_zone_database: tzdb})
  end

  @doc false
  @spec alarms!(term) :: map
  def alarms!(nil), do: Map.put(Defaults.alarms(), :clock, Defaults.clock())

  def alarms!(opts) do
    default_clock = Defaults.clock()
    {clock, rest} = if Keyword.keyword?(opts), do: Keyword.pop(opts, :clock, default_clock), else: {nil, opts}
    Validate.check!(match?({m, _} when is_atom(m), clock), ":alarms :clock must be {module, config}")
    rest |> Validate.limits!(Defaults.alarms(), :alarms) |> Map.put(:clock, clock)
  end

  @doc false
  @spec feed!(term) :: map
  def feed!(nil), do: Defaults.feed()

  def feed!(opts) do
    feed = Validate.settings!(opts, Defaults.feed(), :feed)
    Validate.check!(feed.retry_ms <= feed.max_backoff_ms, ":feed :retry_ms must not exceed :max_backoff_ms")
    feed
  end

  defp pop_opt(opts, key) do
    if Keyword.keyword?(opts), do: Keyword.pop(opts, key), else: {nil, opts}
  end

  defp dead_retention!(nil, default), do: default
  defp dead_retention!(:infinity, _default), do: :infinity
  defp dead_retention!(value, _default) when is_integer(value) and value > 0, do: value

  defp dead_retention!(_, _),
    do: raise(ArgumentError, ":jobs :dead_retention_ms must be a positive integer or :infinity")

  defp time_zone_database!(nil), do: nil

  defp time_zone_database!(module) when is_atom(module) do
    valid? =
      Code.ensure_loaded?(module) and
        function_exported?(module, :time_zone_period_from_utc_iso_days, 2) and
        function_exported?(module, :time_zone_periods_from_wall_datetime, 2)

    Validate.check!(valid?, ":jobs :time_zone_database must be a Calendar.TimeZoneDatabase module or nil")
    module
  end

  defp time_zone_database!(_),
    do: raise(ArgumentError, ":jobs :time_zone_database must be a Calendar.TimeZoneDatabase module or nil")

  defp check_jobs_constraints!(jobs) do
    Validate.check!(jobs.claim_ms > jobs.timeout_ms, ":jobs :claim_ms must be greater than :timeout_ms")
    Validate.check!(jobs.backoff_ms <= jobs.max_backoff_ms, ":jobs :backoff_ms must not exceed :max_backoff_ms")

    Validate.check!(
      jobs.worker_concurrency <= jobs.concurrency,
      ":jobs :worker_concurrency must not exceed :concurrency"
    )

    Validate.check!(
      jobs.cell_concurrency <= jobs.worker_concurrency,
      ":jobs :cell_concurrency must not exceed :worker_concurrency"
    )
  end
end
