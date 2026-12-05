defmodule Atanor.AlambiqueLimitsConfigTest do
  use ExUnit.Case, async: true

  alias Atanor.Config

  defp build(alambique) do
    Config.build(
      name: :limits_config,
      store: {AlambiqueTestkit.MemoryStore, %{}},
      data_dir: System.tmp_dir!(),
      port: 0,
      alambique: alambique
    )
  end

  test "the limits of Alambique are passed through unchanged" do
    alambique = [
      sql: [statement_timeout_ms: 500, max_result_rows: 10, max_result_bytes: 1_000],
      awake: [max_cells: 5, max_wakes: 2, wake_queue_ms: 100, max_wake_queue: 7, max_pending: 9],
      local_cache: [max_bytes: 1_000_000, interval_ms: 5_000],
      wal: [checkpoint_bytes: 1_000_000, checkpoint_deadline_ms: 2_000, max_bytes: 5_000_000, budget_interval_ms: 500]
    ]

    config = build(alambique)

    for {key, value} <- alambique,
        do: assert(Keyword.take(config.alambique_opts[key], Keyword.keys(value)) |> Enum.sort() == Enum.sort(value))
  end

  test "the statement slots, the script deadline and the moved-cell scan are passed through" do
    alambique = [
      sql: [script_timeout_ms: 5_000, max_concurrent_statements: 3],
      compaction: [
        moved_scan_ms: 1_000,
        moved_scan_page: 10,
        release_min_tail: 8,
        release_deadline_ms: 0,
        release_reserve_ms: 0
      ],
      replicas: [poll_max_ms: 2_000],
      lazy_restore: [verify_reads: true, verify_writes: false],
      query: [reflink: false]
    ]

    config = build(alambique)
    for {key, value} <- alambique, do: assert(Keyword.take(config.alambique_opts[key], Keyword.keys(value)) == value)

    for bad <- [
          [sql: [max_concurrent_statements: 0]],
          [compaction: [moved_scan_page: 1.5]],
          [compaction: [release_min_tail: 0]],
          [compaction: [release_deadline_ms: -1]],
          [compaction: [release_reserve_ms: 1.5]],
          [sql: [script_timeout_ms: -1]],
          [lazy_restore: [verify_reads: 1]],
          [lazy_restore: [verify_writes: 1]]
        ] do
      assert_raise ArgumentError, fn -> build(bad) end
    end
  end

  test "Alambique's default statement slots keep a thread free on small nodes" do
    slots = for dio <- [1, 2, 10], do: Alambique.Config.default_statement_slots(dio)
    assert slots == [1, 2, 8]
  end

  test "Atanor leaves the statement slots to Alambique unless the operator sets them" do
    refute Keyword.has_key?(build([]).alambique_opts[:sql] || [], :max_concurrent_statements)
    assert build(sql: [max_concurrent_statements: 7]).alambique_opts[:sql][:max_concurrent_statements] == 7
  end

  test "the registry is off by default and its options are checked" do
    assert build([]).alambique_opts[:registry] == nil
    assert build(registry: false).alambique_opts[:registry] == false

    registry = [advertise: "10.0.0.1:4000", meta: %{"zone" => "a"}, ttl_ms: 30_000, renew_ms: 10_000, sweep_ms: 60_000]
    assert build(registry: registry).alambique_opts[:registry] == registry

    for bad <- [
          [registry: true],
          [registry: []],
          [registry: [advertise: ""]],
          [registry: [advertise: "a", meta: []]],
          [registry: [advertise: "a", ttl_ms: 0]],
          [registry: [advertise: "a", page_size: 1.5]],
          [registry: [advertise: "a", other: 1]]
        ] do
      assert_raise ArgumentError, ~r/:registry/, fn -> build(bad) end
    end
  end

  test "compaction and feed options are passed through, zero is allowed" do
    config =
      build(
        compaction: [hold_bytes: 0, hold_object_bytes: 0],
        feed: [object_batches: 4, linger_ms: 0, stop_publish_ms: 0]
      )

    assert config.alambique_opts[:compaction] == [hold_bytes: 0, hold_object_bytes: 0]
    assert config.alambique_opts[:feed][:object_batches] == 4

    release = [
      concurrency: 4,
      urgent_concurrency: 0,
      merge_concurrency: 6,
      release_concurrency: 2,
      release_on: [:request, :evict, :frozen]
    ]

    assert build(compaction: release).alambique_opts[:compaction] == release
    assert config.alambique_opts[:feed][:linger_ms] == 0
    assert config.alambique_opts[:feed][:stop_publish_ms] == 0
    assert build(feed: [window_ms: 5_000]).alambique_opts[:feed][:window_ms] == 5_000
  end

  test "the snapshot, restore and lazy restore options are passed through" do
    alambique = [
      compaction: [
        snapshot_ratio: 1.5,
        snapshot_keep_ms: 0,
        snapshot_interval_ms: 86_400_000,
        delete_superseded: false,
        max_level: 3
      ],
      restore: [fetch_concurrency: 8, max_inflight_bytes: 1_000_000],
      lazy_restore: [min_bytes: 16_777_216],
      feed: [retention_ms: 1_209_600_000]
    ]

    config = build(alambique)

    for {key, value} <- alambique,
        do: assert(Keyword.take(config.alambique_opts[key], Keyword.keys(value)) == value)

    assert build(lazy_restore: [min_bytes: 0])
    assert build(lazy_restore: false)
    assert build(feed: [retention_ms: nil]).alambique_opts[:feed][:retention_ms] == nil
  end

  test "the feed retention is Alambique's unless the operator sets it" do
    feed = build([]).alambique_opts[:feed]
    refute Keyword.has_key?(feed, :retention_ms)
  end

  test "the change feed cannot be turned off" do
    assert_raise ArgumentError, ~r/:alambique :feed cannot be false: Atanor reads the change feed/, fn ->
      build(feed: false)
    end
  end

  test "the feed groups 16 batches and lingers 250 ms unless the operator says otherwise" do
    feed = build([]).alambique_opts[:feed]
    assert {feed[:object_batches], feed[:linger_ms]} == {16, 250}
    assert feed[:stop_publish_ms] == nil

    feed = build(feed: [object_batches: 1]).alambique_opts[:feed]
    assert {feed[:object_batches], feed[:linger_ms]} == {1, 250}
    feed = build(feed: [linger_ms: 100]).alambique_opts[:feed]
    assert {feed[:object_batches], feed[:linger_ms]} == {16, 100}
  end

  test "linger_ms is at most a tenth of window_ms while batches are grouped" do
    assert build(feed: [window_ms: 2_500]).alambique_opts[:feed][:window_ms] == 2_500
    assert build(feed: [window_ms: 1_000, linger_ms: 100])
    assert build(feed: [window_ms: 1, object_batches: 1])
    assert build(feed: [window_ms: 1, linger_ms: 0])

    for bad <- [
          [feed: [window_ms: 2_499]],
          [feed: [window_ms: 1]],
          [feed: [linger_ms: 1_001]],
          [feed: [window_ms: 1_000, linger_ms: 101]]
        ] do
      assert_raise ArgumentError, ~r/:linger_ms .* at most 1\/10 of :window_ms/, fn -> build(bad) end
    end
  end

  test "local_cache can be turned off, and every limit is optional" do
    assert build(local_cache: false)
    assert build(sql: [], awake: [max_cells: 1], wal: [])
  end

  test "an unknown key or a value that is not a positive integer is refused at start" do
    for bad <- [
          [sql: [timeout: 1]],
          [sql: [statement_timeout_ms: 0]],
          [sql: [max_result_rows: 1.5]],
          [sql: :fast],
          [awake: [max_cells: -1]],
          [awake: [max_pending: "9"]],
          [wal: [checkpoint_bytes: nil]],
          [local_cache: [max_bytes: 0]],
          [local_cache: true],
          [local_cache: [size: 1]],
          [compaction: [hold_bytes: -1]],
          [compaction: [hold_object_bytes: 1.5]],
          [compaction: [budget: 1]],
          [compaction: [concurrency: 0]],
          [compaction: [urgent_concurrency: -1]],
          [compaction: [merge_concurrency: 0]],
          [compaction: [release_concurrency: 0]],
          [compaction: [release_on: [:never]]],
          [compaction: [release_on: :idle]],
          [compaction: [snapshot_ratio: 0]],
          [compaction: [snapshot_ratio: "2"]],
          [compaction: [snapshot_keep_ms: -1]],
          [compaction: [snapshot_interval_ms: 0]],
          [compaction: [delete_superseded: 1]],
          [compaction: [max_level: 0]],
          [restore: [fetch_concurrency: 0]],
          [restore: [max_inflight_bytes: 1.5]],
          [awake: [wake_queue_ms: 0]],
          [awake: [max_wake_queue: nil]],
          [wal: [max_bytes: 0]],
          [wal: [budget_interval_ms: 1.5]],
          [restore: [prefetch_bytes: 1_000]],
          [restore: [window: 1]],
          [lazy_restore: [min_bytes: -1]],
          [lazy_restore: [concurrency: 0]],
          [lazy_restore: true],
          [lazy_restore: [size: 1]],
          [feed: [retention_ms: 0]],
          [feed: [retention_ms: "7d"]],
          [feed: [object_batches: 0]],
          [feed: [object_batches: "4"]],
          [feed: [linger_ms: -1]],
          [feed: [linger_ms: 1.5]],
          [feed: [stop_publish_ms: -1]],
          [feed: [stop_publish_ms: 1.5]]
        ] do
      assert_raise ArgumentError, ~r/:alambique/, fn -> build(bad) end
    end
  end

  test "the feed selection and object size are passed through to Alambique" do
    tables = %{
      "messages" => [omit: ["body"]],
      "parts" => false,
      "tags" => [only: ["name"]],
      "users" => true,
      "events" => [ops: [:insert]],
      "drafts" => [ops: [:update, :delete], only: ["id"]]
    }

    feed =
      build(feed: [tables: tables, other_tables: :skip, max_object_bytes: 1_048_576]).alambique_opts[
        :feed
      ]

    assert feed[:tables] == tables
    assert {feed[:other_tables], feed[:max_object_bytes]} == {:skip, 1_048_576}
  end

  test "the feed selection defaults are Alambique's: nothing is set by Atanor" do
    feed = build([]).alambique_opts[:feed]
    for key <- [:tables, :other_tables, :max_object_bytes], do: refute(Keyword.has_key?(feed, key))
  end

  test "a feed selection or object size of the wrong shape is refused with a message" do
    for {bad, message} <- [
          {[tables: [messages: true]], ~r/:tables must be a map of non-empty table name to true, false/},
          {[tables: %{"" => true}], ~r/:tables must be a map/},
          {[tables: %{messages: true}], ~r/:tables must be a map/},
          {[tables: %{"messages" => :omit}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [omit: "body"]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [omit: [:body]]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [omit: [""]]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [skip: ["body"]]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [omit: ["a"], only: ["b"]]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [ops: []]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [ops: [:upsert]]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [ops: :insert]}], ~r/:tables must be a map/},
          {[tables: %{"messages" => [ops: [:insert], ops: [:delete]]}], ~r/:tables must be a map/},
          {[other_tables: :all], ~r/:other_tables must be :capture or :skip/},
          {[other_tables: false], ~r/:other_tables must be :capture or :skip/},
          {[max_object_bytes: 0], ~r/:max_object_bytes must be a positive integer/},
          {[max_object_bytes: "1MB"], ~r/:max_object_bytes must be a positive integer/}
        ] do
      assert_raise ArgumentError, message, fn -> build(feed: bad) end
    end
  end

  test "the idle shrink of the awake cells is passed through and checked against the hibernation" do
    awake = [cache_kib: 512, idle_cache_after_ms: 10_000, idle_cache_kib: 32, idle_gc: false, track_bytes: false]
    config = build(idle_timeout_ms: 60_000, awake: awake)
    assert Keyword.take(config.alambique_opts[:awake], Keyword.keys(awake)) |> Enum.sort() == Enum.sort(awake)
    assert build(awake: [idle_cache_after_ms: 299_999]).alambique_opts[:awake][:idle_cache_after_ms] == 299_999

    for {bad, message} <- [
          {[awake: [idle_cache_after_ms: 0]], ~r/:idle_cache_after_ms must be nil or a positive integer/},
          {[awake: [idle_cache_kib: -1]], ~r/:idle_cache_kib must be a non-negative integer/},
          {[awake: [idle_gc: 1]], ~r/:idle_gc must be true or false/},
          {[awake: [track_bytes: nil]], ~r/:track_bytes must be true or false/},
          {[awake: [idle_cache_after_ms: 300_000]],
           ~r/:idle_cache_after_ms \(300000\) must be less than :idle_timeout_ms/},
          {[idle_timeout_ms: 5_000, awake: [idle_cache_after_ms: 5_000]],
           ~r/must be less than :idle_timeout_ms \(5000\)/},
          {[awake: [idle_cache_after_ms: 1_000, idle_cache_kib: 512]], ~r/:idle_cache_kib \(512\) must be less than/},
          {[awake: [idle_cache_after_ms: 1_000, cache_kib: 64]],
           ~r/:idle_cache_kib \(64\) must be less than :cache_kib/}
        ] do
      assert_raise ArgumentError, message, fn -> build(bad) end
    end
  end

  defmodule FakeKeyProvider do
    @behaviour Alambique.KeyProvider

    @impl true
    def fetch_key(_cfg, _cell), do: {:ok, {"k1", :binary.copy(<<1>>, 32)}}

    @impl true
    def fetch_key(_cfg, _cell, "k1"), do: {:ok, :binary.copy(<<1>>, 32)}
  end

  def sample_cell_options(_cell), do: [cache_kib: 128]
  def sample_cell_options(_cell, _extra), do: [cache_kib: 128]

  test "presets and node resource budgets are validated and passed through" do
    for preset <- [:high_density, :low_latency, :low_memory, nil] do
      config = build(preset: preset)
      assert config.alambique_opts[:preset] == preset
      assert Alambique.Config.build(config.alambique_opts).preset == preset
    end

    config =
      Config.build(
        name: :budget_passthrough,
        store: {AlambiqueTestkit.MemoryStore, %{}},
        data_dir: System.tmp_dir!(),
        port: 0,
        memory: [limit_bytes: 512_000_000, current_path: "/nonexistent/memory.current"],
        disk: [max_bytes: 2_000_000_000],
        alambique: [memory_budget_bytes: 256_000_000, disk_budget_bytes: 1_000_000_000]
      )

    assert config.alambique_opts[:memory_budget_bytes] == 256_000_000
    assert config.alambique_opts[:disk_budget_bytes] == 1_000_000_000
    assert config.memory.awake_source == :option
    # Explicit Alambique budgets are not overridden by Atanor's derived awake/wal/local_cache defaults.
    refute Keyword.has_key?(config.alambique_opts, :awake)
    refute Keyword.has_key?(config.alambique_opts, :wal)
    refute Keyword.has_key?(config.alambique_opts, :local_cache)
    built = Alambique.Config.build(config.alambique_opts)
    assert built.memory_budget_bytes == 256_000_000
    assert built.disk_budget_bytes == 1_000_000_000

    # Preset defaults are respected by cross-option validation.
    assert Alambique.Config.build(
             build(preset: :low_latency, awake: [idle_cache_after_ms: 10_000, idle_cache_kib: 1_024]).alambique_opts
           )

    assert Alambique.Config.build(build(preset: :low_latency, sql: [locking_mode: :exclusive]).alambique_opts)

    for bad <- [
          [preset: :turbo],
          [preset: "high_density"],
          [memory_budget_bytes: 0],
          [memory_budget_bytes: -1],
          [memory_budget_bytes: "256m"],
          [disk_budget_bytes: 0],
          [disk_budget_bytes: 1.5],
          # low_memory sets idle_timeout_ms: 30_000 and idle_close_after_ms: 15_000
          [preset: :low_memory, awake: [idle_cache_after_ms: 35_000]],
          [preset: :low_memory, idle_timeout_ms: 10_000],
          # high_density keeps lazy_restore enabled and idle_close_after_ms: 45_000
          [preset: :high_density, sql: [locking_mode: :exclusive]]
        ] do
      assert_raise ArgumentError, ~r/:alambique/, fn -> build(bad) end
    end
  end

  test "awake idle_close_after_ms, lookaside and per-cell clamps are validated" do
    awake = [
      cache_kib: 512,
      idle_cache_after_ms: 10_000,
      idle_close_after_ms: 20_000,
      lookaside_bytes: 256,
      lookaside_count: 8,
      cell_cache_kib_max: 1_024,
      cell_idle_timeout_ms_min: 5_000,
      cell_idle_timeout_ms_max: 600_000
    ]

    config = build(idle_timeout_ms: 60_000, awake: awake)
    assert Keyword.take(config.alambique_opts[:awake], Keyword.keys(awake)) |> Enum.sort() == Enum.sort(awake)
    assert Alambique.Config.build(config.alambique_opts).awake.idle_close_after_ms == 20_000
    assert Alambique.Config.build(build(awake: [lookaside_bytes: 0, lookaside_count: 0]).alambique_opts)
    assert Alambique.Config.build(build(awake: [lookaside_bytes: nil, lookaside_count: nil]).alambique_opts)

    for {bad, message} <- [
          {[awake: [idle_close_after_ms: 0]], ~r/:idle_close_after_ms must be nil or a positive integer/},
          {[idle_timeout_ms: 10_000, awake: [idle_close_after_ms: 10_000]],
           ~r/:idle_close_after_ms \(10000\) must be less than :idle_timeout_ms/},
          {[awake: [idle_cache_after_ms: 10_000, idle_close_after_ms: 10_000]],
           ~r/:idle_close_after_ms \(10000\) must be greater than :idle_cache_after_ms/},
          {[awake: [lookaside_bytes: nil]], ~r/must be set together/},
          {[awake: [lookaside_bytes: 12, lookaside_count: 8]], ~r/multiple of 8/},
          {[awake: [lookaside_bytes: 65_528, lookaside_count: 100]], ~r/must not exceed/},
          {[awake: [cache_kib: 512, cell_cache_kib_max: 256]], ~r/:cache_kib must not exceed :cell_cache_kib_max/},
          {[awake: [max_bytes: 262_144, cell_cache_kib_max: 512]], ~r/:cell_cache_kib_max must fit in :max_bytes/},
          {[awake: [cell_idle_timeout_ms_min: 10_000, cell_idle_timeout_ms_max: 5_000]],
           ~r/:cell_idle_timeout_ms_min must not exceed :cell_idle_timeout_ms_max/},
          {[idle_timeout_ms: 5_000, awake: [cell_idle_timeout_ms_min: 10_000]],
           ~r/:idle_timeout_ms must be within :awake :cell_idle_timeout_ms_min and _max/},
          {[idle_timeout_ms: 60_000, awake: [cell_idle_timeout_ms_max: 30_000]],
           ~r/:idle_timeout_ms must be within :awake :cell_idle_timeout_ms_min and _max/}
        ] do
      assert_raise ArgumentError, message, fn -> build(bad) end
    end
  end

  test "cell_options, sql locking_mode, lazy_restore mode/page_sidecar, feed hand_over/reader_close and encryption are validated" do
    alambique = [
      cell_options: {__MODULE__, :sample_cell_options},
      cell_options_timeout_ms: 500,
      cell_options_invalid: :refuse,
      sql: [locking_mode: :normal, orphan_frames: :replicate],
      lazy_restore: [mode: :whole, page_sidecar: true, verify_bytes: 0],
      feed: [
        hand_over: :sender,
        reader_close: :after_burst,
        reader_cache_kib: 128,
        cleanup: :idle,
        cleanup_after_ms: 500,
        cleanup_rows: 100,
        hand_over_rows: 50
      ],
      encryption: [provider: {FakeKeyProvider, %{}}, allow_plaintext: false]
    ]

    config = build(alambique)
    assert config.alambique_opts[:cell_options] == {__MODULE__, :sample_cell_options}
    assert config.alambique_opts[:cell_options_timeout_ms] == 500
    assert config.alambique_opts[:cell_options_invalid] == :refuse
    assert config.alambique_opts[:sql] == [locking_mode: :normal, orphan_frames: :replicate]
    assert config.alambique_opts[:lazy_restore] == [mode: :whole, page_sidecar: true, verify_bytes: 0]
    assert config.alambique_opts[:feed][:hand_over] == :sender
    assert config.alambique_opts[:feed][:reader_close] == :after_burst
    assert config.alambique_opts[:encryption] == [provider: {FakeKeyProvider, %{}}, allow_plaintext: false]

    built = Alambique.Config.build(config.alambique_opts)
    assert built.cell_options == {__MODULE__, :sample_cell_options, []}
    assert built.lazy_restore.mode == :whole
    assert built.lazy_restore.page_sidecar == true
    assert built.feed.reader_close == :after_burst
    assert built.encryption.allow_plaintext == false

    assert Alambique.Config.build(build(cell_options: {__MODULE__, :sample_cell_options, [:extra]}).alambique_opts)
    assert Alambique.Config.build(build(feed: [hand_over: :native]).alambique_opts)
    assert Alambique.Config.build(build(sql: [locking_mode: :exclusive], lazy_restore: false).alambique_opts)
    assert Alambique.Config.build(build(encryption: false).alambique_opts)
    assert Alambique.Config.build(build(encryption: nil).alambique_opts)

    for bad <- [
          [cell_options: :nope],
          [cell_options: {__MODULE__, :missing_fn}],
          [cell_options: {__MODULE__, :sample_cell_options, [:a, :b]}],
          [cell_options_timeout_ms: 0],
          [cell_options: {__MODULE__, :sample_cell_options}, cell_options_timeout_ms: 9_000],
          [cell_options_invalid: :crash],
          [sql: [locking_mode: :shared]],
          [sql: [orphan_frames: :ignore]],
          [sql: [locking_mode: :exclusive]],
          [sql: [locking_mode: :exclusive], lazy_restore: false, feed: [hand_over: :sender]],
          [sql: [locking_mode: :exclusive], lazy_restore: false, awake: [idle_close_after_ms: 1_000]],
          [lazy_restore: [mode: :partial]],
          [lazy_restore: [page_sidecar: "yes"]],
          [lazy_restore: [verify_bytes: -1]],
          [feed: [hand_over: :beam]],
          [feed: [reader_close: :after_read]],
          [feed: [hand_over: :native, reader_close: :after_read]],
          [feed: [hand_over: :sender, reader_close: :never]],
          [feed: [reader_cache_kib: 64]],
          [feed: [cleanup: :never]],
          [idle_timeout_ms: 1_000, feed: [cleanup_after_ms: 1_000]],
          [encryption: true],
          [encryption: []],
          [encryption: [provider: {__MODULE__, %{}}]],
          [encryption: [provider: {FakeKeyProvider, %{}}, allow_plaintext: "yes"]],
          [encryption: [provider: {FakeKeyProvider, %{}}, extra: true]]
        ] do
      assert_raise ArgumentError, ~r/:alambique/, fn -> build(bad) end
    end
  end
end
