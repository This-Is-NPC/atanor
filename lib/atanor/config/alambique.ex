defmodule Atanor.Config.Alambique do
  @moduledoc false
  # Validation and assembly of `:alambique` options and storage (`:store` / `:placement` / `:meta_store`).

  alias Alambique.Config, as: AlambiqueConfig
  alias Alambique.Store
  alias Atanor.Config.AlambiqueLimits
  alias Atanor.Config.Validate

  # The prefix of Atanor's own tables in a cell (`Atanor.Jobs.Schema`).
  @internal_prefix "_atanor_"

  # Grouped feed objects, unless the operator sets them (Alambique `3dc2686`). The window is
  # Alambique's default `feed: [window_ms:]`.
  @feed_groups [object_batches: 16, linger_ms: 250]
  @alambique_window_ms 10_000
  @linger_ratio 10

  @alambique_registry_ints [:ttl_ms, :renew_ms, :refresh_ms, :page_size, :sweep_ms]

  # The clock and the skew margin of the leases are those of the Alambique instance.
  @alambique_clock {Alambique.Clock.System, nil}
  @alambique_skew_margin_ms 2_000
  @alambique_lease_ttl_ms 30_000
  @alambique_lease_renew_jitter 0.1

  # Alambique's defaults, for the checks of `awake:` against them.
  @alambique_presets [:high_density, :low_latency, :low_memory]
  @alambique_idle_timeout_ms 300_000
  @alambique_cache_kib 512
  @alambique_idle_cache_kib 64
  @alambique_lookaside_bytes 512
  @alambique_lookaside_count 16

  @doc false
  @spec default_clock() :: {module, nil}
  def default_clock, do: @alambique_clock

  @doc false
  @spec default_skew_margin_ms() :: pos_integer
  def default_skew_margin_ms, do: @alambique_skew_margin_ms

  # The options of the Alambique instance that Atanor relies on are checked at start, so a mistake is not
  # found by the first cell.
  @doc false
  @spec validate!(term) :: :ok
  def validate!(opts) do
    Validate.check!(Keyword.keyword?(opts), ":alambique must be a keyword list")
    Validate.check!(not Keyword.has_key?(opts, :join), ":alambique :join is set by Atanor")

    check_top_level!(opts)
    AlambiqueLimits.check_groups!(opts)
    feed = check_feed!(opts)
    _ = check_cross!(opts, feed)
    :ok
  end

  @doc false
  @spec check_feed_prefixes!(keyword) :: keyword
  def check_feed_prefixes!(raw_alambique) do
    user_feed = Keyword.get(raw_alambique, :feed, [])

    Validate.check!(
      not Keyword.has_key?(user_feed, :internal_prefixes),
      ":alambique :feed :internal_prefixes is set by Atanor"
    )

    user_feed
  end

  @doc false
  @spec storage!(keyword, String.t()) :: {keyword, {module, term}}
  def storage!(opts, prefix) do
    case {opts[:store], opts[:placement]} do
      {nil, nil} ->
        raise ArgumentError, "give :store or :placement"

      {store, nil} ->
        Validate.check!(match?({m, _} when is_atom(m), store), ":store must be {module, config}")
        Validate.check!(is_nil(opts[:meta_store]), ":meta_store is only for :placement")
        store = Store.conceal(store)
        {[store: store, prefix: prefix <> "/cells"], store}

      {nil, placement} ->
        Validate.check!(match?({m, _} when is_atom(m), placement), ":placement must be {module, opts}")

        Validate.check!(
          match?({m, _} when is_atom(m), opts[:meta_store]),
          ":placement needs :meta_store as {module, config}"
        )

        {[placement: placement], Store.conceal(opts[:meta_store])}

      {_, _} ->
        raise ArgumentError, "give :store or :placement, not both"
    end
  end

  @doc false
  @spec build_opts(keyword, keyword, keyword, map) :: keyword
  def build_opts(alambique, user_feed, placement, %{cells: cells, data_dir: data_dir, migrations: migrations}) do
    # Jobs, alarms, cron and undo positions stay out of the change feed. Every node must use
    # the same prefixes, so they are fixed here.
    feed = @feed_groups |> Keyword.merge(user_feed) |> Keyword.put(:internal_prefixes, [@internal_prefix])

    Keyword.merge(
      alambique,
      [name: cells, data_dir: data_dir, migrations: migrations, join: false, feed: feed] ++ placement
    )
  end

  defp check_top_level!(opts) do
    _ = check_preset_and_budgets!(opts)
    check_runtime_scalars!(opts)
    registry!(Keyword.get(opts, :registry, false), Keyword.get(opts, :skew_margin_ms, @alambique_skew_margin_ms))
    cell_options!(opts)
    encryption!(Keyword.get(opts, :encryption, false))
  end

  defp check_preset_and_budgets!(opts) do
    preset = Keyword.get(opts, :preset)

    Validate.check!(
      is_nil(preset) or preset in @alambique_presets,
      ":alambique :preset must be nil or one of #{inspect(@alambique_presets)}"
    )

    for key <- [:memory_budget_bytes, :disk_budget_bytes] do
      value = Keyword.get(opts, key)

      Validate.check!(
        is_nil(value) or Validate.positive_integer?(value),
        ":alambique #{inspect(key)} must be nil or a positive integer"
      )
    end
  end

  defp check_runtime_scalars!(opts) do
    Validate.check!(
      Validate.positive_integer?(Keyword.get(opts, :idle_timeout_ms, 1)),
      ":alambique :idle_timeout_ms must be a positive integer"
    )

    depth = Keyword.get(opts, :pipeline_depth, 8)
    Validate.check!(is_integer(depth) and depth in 1..16, ":alambique :pipeline_depth must be an integer from 1 to 16")

    Validate.check!(
      Keyword.get(opts, :replicas, false) == false or Keyword.keyword?(opts[:replicas]),
      ":alambique :replicas must be false or a keyword list"
    )
  end

  # Atanor reads the change feed (tailer, subscriptions, rewind markers), so it cannot be turned off.
  # Zero turns holding off; `linger_ms: 0` never waits and `stop_publish_ms: 0` publishes nothing at a stop.
  # `retention_ms: nil` keeps the feed objects for ever; unset, Alambique's seven days apply.
  defp check_feed!(opts) do
    feed = Keyword.get(opts, :feed, [])
    Validate.check!(feed != false, ":alambique :feed cannot be false: Atanor reads the change feed (design §16)")
    Validate.check!(Keyword.keyword?(feed), ":alambique :feed must be a keyword list")
    AlambiqueLimits.check_feed_group!(feed)
    feed_linger!(Keyword.merge(@feed_groups, feed))
    feed
  end

  defp check_cross!(opts, feed) do
    effective = merge_alambique_layers(preset_opts(Keyword.get(opts, :preset)), opts)
    awake_cross!(effective)
    sql_locking!(effective, feed)
    feed_cross!(feed, effective)
  end

  defp preset_opts(nil), do: []

  defp preset_opts(:high_density) do
    [
      idle_timeout_ms: 60_000,
      awake: [
        cache_kib: 256,
        idle_cache_after_ms: 15_000,
        idle_cache_kib: 32,
        idle_close_after_ms: 45_000,
        idle_gc: true
      ],
      lazy_restore: [mode: :ranged]
    ]
  end

  defp preset_opts(:low_latency) do
    [
      idle_timeout_ms: 600_000,
      awake: [cache_kib: 2_048, idle_cache_after_ms: nil, idle_close_after_ms: nil],
      pipeline_depth: 12,
      lazy_restore: false
    ]
  end

  defp preset_opts(:low_memory) do
    [
      idle_timeout_ms: 30_000,
      awake: [
        cache_kib: 128,
        idle_cache_after_ms: 5_000,
        idle_cache_kib: 16,
        idle_close_after_ms: 15_000,
        idle_gc: true,
        max_cells: 2_000,
        max_wakes: 32
      ],
      lazy_restore: [mode: :ranged]
    ]
  end

  defp merge_alambique_layers([], opts), do: opts

  defp merge_alambique_layers(base, override) do
    Keyword.merge(base, override, fn _key, a, b ->
      if Keyword.keyword?(a) and Keyword.keyword?(b), do: Keyword.merge(a, b), else: b
    end)
  end

  defp cell_options!(opts) do
    cell_options = Keyword.get(opts, :cell_options)
    check_cell_options_mfa!(cell_options)

    timeout = Keyword.get(opts, :cell_options_timeout_ms)

    Validate.check!(
      is_nil(timeout) or Validate.positive_integer?(timeout),
      ":alambique :cell_options_timeout_ms must be nil or a positive integer"
    )

    check_cell_options_timeout!(cell_options, timeout, opts)

    invalid = Keyword.get(opts, :cell_options_invalid, :fallback)

    Validate.check!(
      invalid in [:fallback, :refuse],
      ":alambique :cell_options_invalid must be :fallback or :refuse"
    )
  end

  defp check_cell_options_timeout!(nil, _timeout, _opts), do: :ok

  defp check_cell_options_timeout!(_mfa, timeout, opts) when is_integer(timeout) do
    ttl = Keyword.get(opts, :lease_ttl_ms, @alambique_lease_ttl_ms)
    jitter = Keyword.get(opts, :lease_renew_jitter, @alambique_lease_renew_jitter)

    if Validate.positive_integer?(ttl) and is_number(jitter) and jitter >= 0 and jitter <= 0.5 do
      base = div(ttl, 3)
      floor = base - trunc(base * jitter)

      Validate.check!(
        timeout < floor,
        ":alambique :cell_options_timeout_ms must be less than the lease renewal interval"
      )
    end
  end

  defp check_cell_options_timeout!(_mfa, _timeout, _opts), do: :ok

  defp check_cell_options_mfa!(nil), do: :ok

  defp check_cell_options_mfa!({mod, fun}) when is_atom(mod) and is_atom(fun),
    do: check_cell_options_mfa!({mod, fun, []})

  defp check_cell_options_mfa!({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args) do
    arity = 1 + length(args)

    Validate.check!(
      Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity),
      ":alambique :cell_options #{inspect(mod)}.#{fun}/#{arity} must be exported"
    )
  end

  defp check_cell_options_mfa!(_) do
    raise ArgumentError, ":alambique :cell_options must be nil, {module, function} or {module, function, extra_args}"
  end

  defp encryption!(false), do: :ok
  defp encryption!(nil), do: :ok

  defp encryption!(opts) do
    Validate.check!(Keyword.keyword?(opts), ":alambique :encryption must be false, nil or a keyword list")

    case Keyword.keys(opts) -- [:provider, :allow_plaintext] do
      [] -> :ok
      unknown -> raise ArgumentError, ":alambique :encryption has no option #{inspect(unknown)}"
    end

    check_encryption_provider!(Keyword.get(opts, :provider))
    allow_plaintext = Keyword.get(opts, :allow_plaintext, true)
    Validate.check!(is_boolean(allow_plaintext), ":alambique :encryption :allow_plaintext must be true or false")
  end

  defp check_encryption_provider!({mod, _cfg}) when is_atom(mod) and not is_nil(mod) do
    Validate.check!(
      Code.ensure_loaded?(mod) and function_exported?(mod, :fetch_key, 2) and function_exported?(mod, :fetch_key, 3),
      ":alambique :encryption :provider module #{inspect(mod)} must implement Alambique.KeyProvider"
    )
  end

  defp check_encryption_provider!(nil),
    do: raise(ArgumentError, ":alambique :encryption :provider is required as {module, config}")

  defp check_encryption_provider!(_other),
    do: raise(ArgumentError, ":alambique :encryption :provider must be {module, config}")

  # Cross-option checks for `:awake`: idle cache shrink, idle connection close, SQLite lookaside and per-cell clamps.
  defp awake_cross!(opts) do
    awake = Keyword.get(opts, :awake, [])
    idle_timeout = Keyword.get(opts, :idle_timeout_ms, @alambique_idle_timeout_ms)
    cache = Keyword.get(awake, :cache_kib, @alambique_cache_kib)

    check_idle_timers!(awake, idle_timeout, cache)
    check_lookaside!(awake)
    cell_limits!(opts, awake, cache, idle_timeout)
  end

  defp check_idle_timers!(awake, idle_timeout, cache) do
    after_ms = awake[:idle_cache_after_ms]
    close_ms = awake[:idle_close_after_ms]
    kib = Keyword.get(awake, :idle_cache_kib, @alambique_idle_cache_kib)

    Validate.check!(
      is_nil(after_ms) or after_ms < idle_timeout,
      ":alambique :awake :idle_cache_after_ms (#{after_ms}) must be less than :idle_timeout_ms (#{idle_timeout})"
    )

    Validate.check!(
      is_nil(after_ms) or kib < cache,
      ":alambique :awake :idle_cache_kib (#{kib}) must be less than :cache_kib (#{cache})"
    )

    Validate.check!(
      is_nil(close_ms) or close_ms < idle_timeout,
      ":alambique :awake :idle_close_after_ms (#{close_ms}) must be less than :idle_timeout_ms (#{idle_timeout})"
    )

    Validate.check!(
      not (is_integer(close_ms) and is_integer(after_ms)) or close_ms > after_ms,
      ":alambique :awake :idle_close_after_ms (#{close_ms}) must be greater than :idle_cache_after_ms (#{after_ms})"
    )
  end

  defp check_lookaside!(awake) do
    lookaside_bytes = Keyword.get(awake, :lookaside_bytes, @alambique_lookaside_bytes)
    lookaside_count = Keyword.get(awake, :lookaside_count, @alambique_lookaside_count)

    if message = AlambiqueConfig.lookaside_error(lookaside_bytes, lookaside_count) do
      raise ArgumentError, ":alambique #{message}"
    end
  end

  defp cell_limits!(opts, awake, cache, idle_timeout) do
    kib_max = awake[:cell_cache_kib_max]
    idle_min = awake[:cell_idle_timeout_ms_min]
    idle_max = awake[:cell_idle_timeout_ms_max]
    max_bytes = effective_max_bytes(opts, awake)

    Validate.check!(
      is_nil(kib_max) or cache <= kib_max,
      ":alambique :awake :cache_kib must not exceed :cell_cache_kib_max"
    )

    Validate.check!(
      is_nil(kib_max) or is_nil(max_bytes) or kib_max * 1024 <= max_bytes,
      ":alambique :awake :cell_cache_kib_max must fit in :max_bytes"
    )

    Validate.check!(
      is_nil(idle_min) or is_nil(idle_max) or idle_min <= idle_max,
      ":alambique :awake :cell_idle_timeout_ms_min must not exceed :cell_idle_timeout_ms_max"
    )

    Validate.check!(
      (is_nil(idle_min) or idle_timeout >= idle_min) and (is_nil(idle_max) or idle_timeout <= idle_max),
      ":alambique :idle_timeout_ms must be within :awake :cell_idle_timeout_ms_min and _max"
    )
  end

  defp effective_max_bytes(opts, awake) do
    case Keyword.fetch(awake, :max_bytes) do
      {:ok, bytes} -> bytes
      :error -> derived_memory_budget_max_bytes(opts[:memory_budget_bytes])
    end
  end

  defp derived_memory_budget_max_bytes(bytes) when is_integer(bytes), do: max(div(bytes * 70, 100), 1)
  defp derived_memory_budget_max_bytes(_), do: nil

  defp sql_locking!(opts, feed) do
    sql = Keyword.get(opts, :sql, [])
    if sql[:locking_mode] == :exclusive, do: check_exclusive_locking!(opts, feed)
  end

  defp check_exclusive_locking!(opts, feed) do
    awake = Keyword.get(opts, :awake, [])

    Validate.check!(
      feed[:hand_over] != :sender,
      ":alambique :sql :locking_mode :exclusive does not work with :feed hand_over: :sender"
    )

    Validate.check!(
      Keyword.get(opts, :lazy_restore, []) == false,
      ":alambique :sql :locking_mode :exclusive needs :lazy_restore false"
    )

    Validate.check!(
      is_nil(awake[:idle_close_after_ms]),
      ":alambique :awake :idle_close_after_ms does not work with :sql locking_mode: :exclusive"
    )
  end

  defp feed_cross!(feed, effective) do
    check_sender_reader_opts!(feed, Keyword.get(feed, :hand_over, :cell))
    check_cleanup_after!(feed, effective)
  end

  defp check_sender_reader_opts!(_feed, :sender), do: :ok

  defp check_sender_reader_opts!(feed, _hand_over) do
    Validate.check!(
      is_nil(feed[:reader_cache_kib]),
      ":alambique :feed :reader_cache_kib applies only with hand_over: :sender"
    )

    Validate.check!(
      is_nil(feed[:reader_close]),
      ":alambique :feed :reader_close applies only with hand_over: :sender"
    )
  end

  defp check_cleanup_after!(feed, effective) do
    if Keyword.has_key?(feed, :cleanup_after_ms) do
      idle_timeout = Keyword.get(effective, :idle_timeout_ms, @alambique_idle_timeout_ms)

      Validate.check!(
        feed[:cleanup_after_ms] < idle_timeout,
        ":alambique :feed :cleanup_after_ms must be less than :idle_timeout_ms"
      )
    end
  end

  # A lingering sender holds batches the feed's window has not seen yet, so `linger_ms` must stay well below
  # `window_ms`: at most a tenth of it (250 against its 10 000 is a
  # fortieth). Without grouping, nothing lingers.
  defp feed_linger!(feed) do
    window = Keyword.get(feed, :window_ms, @alambique_window_ms)

    Validate.check!(
      feed[:object_batches] == 1 or not is_integer(window) or feed[:linger_ms] * @linger_ratio <= window,
      ":alambique :feed :linger_ms (#{feed[:linger_ms]}) must be at most 1/#{@linger_ratio} " <>
        "of :window_ms (#{window}); lower :linger_ms, raise :window_ms, or set :object_batches to 1"
    )
  end

  # `registry:` publishes this node in the store (Alambique's `peers/1`), and `Atanor.Discovery` connects to the peers.
  # The integers default in Alambique (`ttl_ms` to the lease TTL), and Alambique checks their ordering at start.
  defp registry!(false, _skew), do: :ok

  defp registry!(opts, skew) do
    Validate.check!(Keyword.keyword?(opts), ":alambique :registry must be false or a keyword list")
    advertise = Keyword.get(opts, :advertise)

    Validate.check!(
      is_binary(advertise) and advertise != "",
      ":alambique :registry :advertise must be a non-empty string"
    )

    Validate.check!(is_map(Keyword.get(opts, :meta, %{})), ":alambique :registry :meta must be a map")

    check_registry_ints!(opts, skew)
  end

  defp check_registry_ints!(opts, skew) do
    ints = Enum.filter(@alambique_registry_ints, &Keyword.has_key?(opts, &1))
    rest = Keyword.drop(opts, [:advertise, :meta | ints])

    Validate.check!(
      rest == [],
      ":alambique :registry has no option #{inspect(Keyword.keys(rest))} " <>
        "(known: #{inspect([:advertise, :meta | @alambique_registry_ints])})"
    )

    for key <- ints do
      Validate.check!(
        Validate.positive_integer?(opts[key]),
        ":alambique :registry #{inspect(key)} must be a positive integer"
      )
    end

    ttl = opts[:ttl_ms]

    Validate.check!(
      is_nil(ttl) or ttl > 2 * skew,
      ":alambique :registry :ttl_ms must be greater than twice :skew_margin_ms"
    )

    Validate.check!(
      is_nil(ttl) or is_nil(opts[:renew_ms]) or opts[:renew_ms] < ttl,
      ":alambique :registry :renew_ms must be less than :ttl_ms"
    )
  end
end
