defmodule Atanor.Config.AlambiqueLimits do
  @moduledoc false
  # Schema and value validators for `:alambique` option groups (`:sql`, `:awake`, `:wal`,
  # `:local_cache`, `:restore`, `:lazy_restore`, `:compaction`, and `:feed`).

  alias Atanor.Config.Validate

  # The options of the `alambique:` groups that Atanor checks at start, with the kind of value each takes
  # (`limit?/2`). The other options of `feed:` are checked by Alambique; any other key of these groups is refused.
  @alambique_limits [
    sql: [
      statement_timeout_ms: :positive,
      script_timeout_ms: :positive,
      max_result_rows: :positive,
      max_result_bytes: :positive,
      max_concurrent_statements: :positive,
      orphan_frames: :orphan_frames,
      locking_mode: :locking_mode
    ],
    awake: [
      max_cells: :positive,
      max_wakes: :positive,
      wake_queue_ms: :positive,
      max_wake_queue: :positive,
      max_pending: :positive,
      cache_kib: :positive,
      max_bytes: :positive_or_nil,
      idle_cache_after_ms: :positive_or_nil,
      idle_close_after_ms: :positive_or_nil,
      idle_cache_kib: :non_negative,
      lookaside_bytes: :non_negative_or_nil,
      lookaside_count: :non_negative_or_nil,
      idle_gc: :boolean,
      track_bytes: :boolean,
      cell_cache_kib_max: :positive_or_nil,
      cell_idle_timeout_ms_min: :positive_or_nil,
      cell_idle_timeout_ms_max: :positive_or_nil
    ],
    wal: [
      checkpoint_bytes: :positive,
      checkpoint_deadline_ms: :positive,
      max_bytes: :positive,
      budget_interval_ms: :positive
    ],
    local_cache: [max_bytes: :positive, interval_ms: :positive],
    restore: [edge_bytes: :positive, fetch_concurrency: :positive, max_inflight_bytes: :positive],
    lazy_restore: [
      min_bytes: :non_negative,
      concurrency: :positive,
      batch_bytes: :positive,
      miss_pages: :positive,
      verify_bytes: :non_negative,
      verify_reads: :boolean,
      verify_writes: :boolean,
      page_sidecar: :boolean,
      mode: :lazy_restore_mode
    ],
    compaction: [
      hold_bytes: :non_negative,
      hold_object_bytes: :non_negative,
      concurrency: :positive,
      urgent_concurrency: :non_negative,
      merge_concurrency: :positive,
      release_concurrency: :positive,
      release_on: :release_on,
      snapshot_ratio: :ratio,
      snapshot_keep_ms: :non_negative,
      snapshot_interval_ms: :positive,
      delete_superseded: :boolean,
      max_level: :positive,
      moved_scan_ms: :positive,
      moved_scan_page: :positive,
      release_min_tail: :positive,
      release_deadline_ms: :non_negative,
      release_reserve_ms: :non_negative
    ]
  ]

  @alambique_feed_limits [
    object_batches: :positive,
    linger_ms: :non_negative,
    stop_publish_ms: :non_negative,
    retention_ms: :positive_or_nil,
    cleanup: :feed_cleanup,
    cleanup_after_ms: :positive,
    cleanup_rows: :positive_or_nil,
    hand_over_rows: :positive_or_nil,
    hand_over: :hand_over,
    reader_cache_kib: :positive_or_nil,
    reader_close: :reader_close,
    tables: :tables,
    other_tables: :other_tables,
    max_object_bytes: :positive
  ]

  # Groups that `false` turns off.
  @alambique_switchable [:local_cache, :lazy_restore]

  @enum_values %{
    other_tables: [:capture, :skip],
    orphan_frames: [:stop, :replicate],
    locking_mode: [:normal, :exclusive],
    lazy_restore_mode: [:ranged, :whole],
    hand_over: [:cell, :sender, :native],
    reader_close: [nil, :after_read, :after_burst],
    feed_cleanup: [:in_write, :idle, :after_publish, :idle_or_write]
  }

  @must_messages %{
    positive: "a positive integer",
    non_negative: "a non-negative integer",
    positive_or_nil: "nil or a positive integer",
    non_negative_or_nil: "nil or a non-negative integer",
    ratio: "a number above 0",
    boolean: "true or false",
    other_tables: ":capture or :skip",
    orphan_frames: ":stop or :replicate",
    locking_mode: ":normal or :exclusive",
    lazy_restore_mode: ":ranged or :whole",
    hand_over: ":cell, :sender or :native",
    reader_close: "nil, :after_read or :after_burst",
    feed_cleanup: ":in_write, :idle, :after_publish or :idle_or_write",
    release_on: "a list of :request, :shutdown, :evict, :idle and :frozen",
    tables:
      "a map of non-empty table name to true, false, or a list of ops: " <>
        "(a non-empty list of :insert, :update and :delete) " <>
        "and at most one of omit: or only: (non-empty column name strings)"
  }

  @doc false
  @spec check_groups!(keyword) :: :ok
  def check_groups!(opts) do
    for {name, kinds} <- @alambique_limits do
      _ = check_group!(name, Keyword.get(opts, name, []), kinds)
    end

    :ok
  end

  @doc false
  @spec check_feed_group!(keyword) :: :ok
  def check_feed_group!(feed) do
    _ = alambique_group!(:feed, Keyword.take(feed, Keyword.keys(@alambique_feed_limits)), @alambique_feed_limits)
    :ok
  end

  defp check_group!(name, false, _kinds) when name in @alambique_switchable, do: :ok
  defp check_group!(name, group, kinds), do: alambique_group!(name, group, kinds)

  defp alambique_group!(name, opts, kinds) do
    Validate.check!(Keyword.keyword?(opts), ":alambique #{inspect(name)} must be a keyword list")

    for {key, value} <- opts do
      Validate.check!(
        Keyword.has_key?(kinds, key),
        ":alambique #{inspect(name)} has no option #{inspect(key)} (known: #{inspect(Keyword.keys(kinds))})"
      )

      Validate.check!(
        limit?(kinds[key], value),
        ":alambique #{inspect(name)} #{inspect(key)} must be #{must(kinds[key])}"
      )
    end
  end

  defp limit?(:positive, value), do: Validate.positive_integer?(value)
  defp limit?(:non_negative, value), do: Validate.non_neg_integer?(value)
  defp limit?(:positive_or_nil, value), do: is_nil(value) or Validate.positive_integer?(value)
  defp limit?(:non_negative_or_nil, value), do: is_nil(value) or Validate.non_neg_integer?(value)
  defp limit?(:ratio, value), do: is_number(value) and value > 0
  defp limit?(:boolean, value), do: is_boolean(value)

  defp limit?(:release_on, value),
    do: is_list(value) and value -- [:request, :shutdown, :evict, :idle, :frozen] == []

  defp limit?(:tables, value), do: tables_limit?(value)
  defp limit?(kind, value), do: value in Map.fetch!(@enum_values, kind)

  # The rules of Alambique's own check: names are non-empty valid strings, a selection is a boolean or a list
  # of at most one `omit:` or `only:` with a list of column names and at most one `ops:`, a non-empty list of
  # `:insert`, `:update` and `:delete`.
  defp tables_limit?(tables) when is_map(tables),
    do: Enum.all?(tables, fn {name, spec} -> name?(name) and selection?(spec) end)

  defp tables_limit?(_), do: false

  defp selection?(spec) when is_boolean(spec), do: true

  defp selection?([_ | _] = spec) do
    if Keyword.keyword?(spec) do
      {ops, columns} = Keyword.split(spec, [:ops])
      length(ops) <= 1 and Enum.all?(ops, &ops?/1) and (columns == [] or columns?(columns))
    else
      false
    end
  end

  defp selection?(_), do: false

  defp columns?([{kind, columns}]) when kind in [:omit, :only], do: is_list(columns) and Enum.all?(columns, &name?/1)
  defp columns?(_), do: false

  defp ops?({:ops, [_ | _] = ops}), do: Enum.all?(ops, &(&1 in [:insert, :update, :delete]))
  defp ops?(_), do: false

  defp name?(name), do: is_binary(name) and name != "" and String.valid?(name)

  defp must(kind), do: Map.fetch!(@must_messages, kind)
end
