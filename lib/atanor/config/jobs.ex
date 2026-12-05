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
    {dead, rest} = if Keyword.keyword?(opts), do: Keyword.pop(opts, :dead_retention_ms), else: {nil, opts}
    jobs = Validate.settings!(rest, defaults, :jobs)
    dead = dead_retention!(dead, defaults.dead_retention_ms)

    check_jobs_constraints!(jobs)
    Map.put(jobs, :dead_retention_ms, dead)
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

  defp dead_retention!(nil, default), do: default
  defp dead_retention!(:infinity, _default), do: :infinity
  defp dead_retention!(value, _default) when is_integer(value) and value > 0, do: value

  defp dead_retention!(_, _),
    do: raise(ArgumentError, ":jobs :dead_retention_ms must be a positive integer or :infinity")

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
