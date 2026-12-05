defmodule Atanor.Config.Defaults do
  @moduledoc false
  # Pure default option maps shared by `Atanor.Config` and its subsystem validators.
  # Keeps zero dependencies on other `Atanor.*` modules so `Atanor.Config` has no compile cycles.

  @tcp %{idle_timeout_ms: 60_000, max_chunk_bytes: 65_536, max_connections: 16_384, acceptors: 10}

  @websocket %{
    idle_timeout_ms: 60_000,
    max_frame_bytes: 1_000_000,
    max_frames_per_s: 100,
    frame_burst: 200,
    compress: false,
    allowed_origins: nil
  }

  @alarms %{
    tick_ms: 1_000,
    timeout_ms: 30_000,
    max_attempts: 5,
    page_size: 1_000,
    concurrency: 16,
    backoff_ms: 1_000,
    max_backoff_ms: 60_000,
    shards: 64
  }

  @clock {Alambique.Clock.System, nil}

  @jobs %{
    max_attempts: 20,
    timeout_ms: 30_000,
    claim_ms: 60_000,
    backoff_ms: 1_000,
    max_backoff_ms: 300_000,
    infrastructure_timeout_ms: 3_600_000,
    concurrency: 64,
    worker_concurrency: 8,
    cell_concurrency: 1,
    claim_on_finish: true,
    release_claims: true,
    batch_size: 20,
    wait_ms: 1_000,
    max_payload_bytes: 1_000_000,
    max_pending: 10_000,
    max_cell_bytes: 67_108_864,
    max_cron: 100,
    max_tombstones: 10_000,
    retention_ms: 604_800_000,
    dead_retention_ms: 2_592_000_000,
    purge_limit: 100,
    time_zone_database: nil
  }

  @sweeps %{
    poll_ms: 5_000,
    lease_ttl_ms: 30_000,
    renew_ms: 10_000,
    cell_timeout_ms: 10_000,
    page_size: 100,
    rate_per_s: 50,
    concurrency: 8,
    max_active: 4,
    cell_attempts: 3,
    control_attempts: 10,
    retry_ms: 1_000,
    retention_ms: 2_592_000_000,
    max_records: 1_000,
    reread_ms: 600_000,
    undo: false,
    undo_concurrency: 2,
    undo_max_cells: 1_000,
    undo_timeout_ms: 120_000,
    undo_stale_ms: 600_000
  }

  @sweeps_guards %{
    canary_size: 10,
    canary_gate: "auto",
    canary_window_ms: 60_000,
    canary_timeout_ms: 300_000,
    guard_window_cells: 50,
    guard_error_rate: 0.1,
    guard_min_cells: 10,
    guard_poll_ms: 5_000,
    guard_attempts: 3
  }

  # The node's memory limit, the part of it the awake cells may use (`Atanor.Memory`, design §4.3), and the
  # working set at which the ingress refuses requests (`Atanor.Admission`, design §7.1).
  @memory %{
    limit_bytes: nil,
    awake_fraction: 0.5,
    wake_fraction: 0.5,
    cgroup_path: "/sys/fs/cgroup/memory.max",
    refuse_fraction: 0.85,
    # Under pressure (`Atanor.Pressure`): the working set at which idle cells hibernate; unset, 0.75 or
    # 90% of `refuse_fraction` when that is lower.
    hibernate_fraction: 0.75,
    hibernate_batch: 32,
    hibernate_interval_ms: 1_000,
    sample_ms: 100,
    current_path: "/sys/fs/cgroup/memory.current",
    stat_path: "/sys/fs/cgroup/memory.stat"
  }

  # The disk budget of `data_dir` (`Atanor.Disk`, design §4.4). `probe` defaults to
  # `&Atanor.Disk.filesystem_bytes/1` at runtime in `Atanor.Config.Resources.disk!/2`.
  @disk %{
    max_bytes: nil,
    fraction: 0.8,
    evict_fraction: 0.7,
    refuse_fraction: 0.95,
    sample_ms: 5_000,
    probe: nil
  }

  @feed %{poll_ms: 1_000, page_size: 100, retry_ms: 1_000, max_backoff_ms: 30_000, max_backlog: 1_000}
  @deployments %{max_previous: 20, max_attempts: 16}
  @ready %{timeout_ms: 60_000, retry_ms: 1_000}
  @calls %{max_depth: 8, max_redirects: 5, fetch_max_bytes: 8_000_000, fetch_timeout_ms: 30_000}

  @http %{
    retry_after_s: 1,
    queue_wait_ms: 5_000,
    max_in_flight: 1_024,
    max_connections: 16_384,
    acceptors: 10,
    read_timeout_ms: 10_000,
    header_timeout_ms: 10_000,
    body_timeout_ms: 30_000,
    stream_max_bytes: 67_108_864,
    stream_timeout_ms: 300_000,
    stream_idle_timeout_ms: 30_000,
    max_path_segments: 64,
    max_host_labels: 16,
    http_2: true
  }

  @oidc %{
    min_refresh_ms: 60_000,
    error_backoff_ms: 5_000,
    jwks_max_age_ms: 3_600_000,
    jwks_max_stale_ms: 86_400_000,
    discovery_ttl_ms: 3_600_000,
    connect_timeout_ms: 2_000,
    receive_timeout_ms: 5_000,
    max_response_bytes: 1_000_000,
    allow_http: false
  }

  @overview %{timeout_ms: 5_000}
  @metadata %{page_size: 1_000}
  @dashboard %{page_size: 50, max_page_size: 500, poll_ms: 5_000, cookie_max_age_s: 86_400, actions: false}
  @sockets %{attach_timeout_ms: 5_000, max_attachments: 16}
  @wasm %{
    max_batch_bytes: 67_108_864,
    max_cell_message_bytes: 1_048_576,
    route_key_timeout_ms: 100,
    route_key_cpu_ms: 10,
    route_key_fuel: 10_000_000,
    tcp: false,
    max_tcp_state_bytes: 65_536
  }

  @channels %{
    max_message_bytes: 16_384,
    max_subscriptions: 16,
    max_channels: 10_000,
    max_channels_per_namespace: 2_000,
    max_queue: 1_000
  }

  @detector %{
    interval_ms: 1_000,
    phi_threshold: 8.0,
    min_std_ms: 200,
    acceptable_pause_ms: 2_000,
    window: 100,
    indirect_k: 3,
    indirect_timeout_ms: 1_000,
    indirect_round_timeout_ms: 1_500,
    reprobe_ms: 1_000,
    reconnect_ms: 1_000,
    stall_intervals: 3,
    seed_spread: 0.25,
    forget_after_ms: 600_000
  }

  @takeover %{
    enabled: true,
    quorum: true,
    settle_ms: 2_000,
    attempts: 3,
    timeout_ms: nil,
    no_quorum_event_interval_ms: 10_000
  }

  @hot_cells %{
    enabled: false,
    interval_ms: 1_000,
    sustain_ms: 10_000,
    write_enter: 500,
    write_exit: 250,
    read_enter: 2_000,
    read_exit: 1_000,
    queue_enter: 50,
    queue_exit: 10,
    cpu_enter: 70,
    cpu_exit: 50,
    os_cpu: true,
    margin: 20,
    residence_ms: 300_000,
    node_cooldown_ms: 30_000,
    max_moves: 1,
    move_timeout_ms: 15_000,
    release_deadline_ms: nil,
    pre_warm: true,
    pre_compact: true,
    pre_warm_timeout_ms: nil,
    stale_ms: 5_000,
    max_tracked: 100,
    move: true,
    replicas: false,
    replica_enter: 1_000,
    replica_exit: 500,
    replica_hold_ms: 60_000,
    tags: [],
    affinity: []
  }

  @rebalance %{enabled: true, max_moves_per_s: 5, start_delay_ms: 30_000}

  @routing %{
    attempts: 3,
    retry_ms: 50,
    remote_timeout_ms: 60_000,
    owner_check: true,
    owner_check_ms: 1_000,
    owner_check_cells: 10_000,
    owner_check_fail_closed: false,
    fence: true,
    fence_check_ms: 1_000,
    fence_defer_after_takeover: true,
    pinned_limit: 16,
    leave_wait_ms: 3_000
  }

  @stop %{
    drain_timeout_ms: 15_000,
    drain_concurrency: 64,
    exit: true,
    sigterm: :drain,
    shutdown_ms: 75_000,
    connections_ms: 15_000,
    jobs_ms: 15_000,
    sweeps_ms: 5_000,
    tasks_ms: 5_000
  }

  @migrate %{concurrency: 8, page_size: 100, timeout_ms: nil}
  @release %{id: nil, built_at: nil, hash_nifs: true}

  @rehearsal %{
    sample_size: 10,
    max_cells: 100,
    max_scan: 10_000,
    page_size: 1_000,
    concurrency: 2,
    timeout_ms: 120_000,
    integrity_check: :quick_check,
    strict_schema: false,
    seed: nil,
    dir: nil,
    stale_ms: 600_000,
    retention_ms: 604_800_000
  }

  @diagnostics %{
    enabled: true,
    breadcrumbs: :durable,
    dir: nil,
    settle_ms: 1_000,
    max_files: 10_000,
    max_units: 1_000,
    max_bytes: 33_554_432,
    pending_retry_ms: 60_000,
    retention_ms: 2_592_000_000,
    cleanup_ms: 3_600_000
  }

  @doc false
  @spec tcp() :: map
  def tcp, do: @tcp

  @doc false
  @spec websocket() :: map
  def websocket, do: @websocket

  @doc false
  @spec alarms() :: map
  def alarms, do: @alarms

  @doc false
  @spec clock() :: {module, nil}
  def clock, do: @clock

  @doc false
  @spec jobs() :: map
  def jobs, do: @jobs

  @doc false
  @spec sweeps() :: map
  def sweeps, do: @sweeps

  @doc false
  @spec sweeps_guards() :: map
  def sweeps_guards, do: @sweeps_guards

  @doc false
  @spec memory() :: map
  def memory, do: @memory

  @doc false
  @spec disk() :: map
  def disk, do: @disk

  @doc false
  @spec feed() :: map
  def feed, do: @feed

  @doc false
  @spec deployments() :: map
  def deployments, do: @deployments

  @doc false
  @spec ready() :: map
  def ready, do: @ready

  @doc false
  @spec calls() :: map
  def calls, do: @calls

  @doc false
  @spec http() :: map
  def http, do: @http

  @doc false
  @spec oidc() :: map
  def oidc, do: @oidc

  @doc false
  @spec overview() :: map
  def overview, do: @overview

  @doc false
  @spec metadata() :: map
  def metadata, do: @metadata

  @doc false
  @spec dashboard() :: map
  def dashboard, do: @dashboard

  @doc false
  @spec sockets() :: map
  def sockets, do: @sockets

  @doc false
  @spec wasm() :: map
  def wasm, do: @wasm

  @doc false
  @spec channels() :: map
  def channels, do: @channels

  @doc false
  @spec detector() :: map
  def detector, do: @detector

  @doc false
  @spec takeover() :: map
  def takeover, do: @takeover

  @doc false
  @spec hot_cells() :: map
  def hot_cells, do: @hot_cells

  @doc false
  @spec rebalance() :: map
  def rebalance, do: @rebalance

  @doc false
  @spec routing() :: map
  def routing, do: @routing

  @doc false
  @spec stop() :: map
  def stop, do: @stop

  @doc false
  @spec migrate() :: map
  def migrate, do: @migrate

  @doc false
  @spec release() :: map
  def release, do: @release

  @doc false
  @spec rehearsal() :: map
  def rehearsal, do: @rehearsal

  @doc false
  @spec diagnostics() :: map
  def diagnostics, do: @diagnostics
end
