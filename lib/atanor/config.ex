defmodule Atanor.Config do
  @moduledoc false

  alias Atanor.Auth
  alias Atanor.Config.Admin
  alias Atanor.Config.Alambique, as: AlambiqueConfig
  alias Atanor.Config.Cluster
  alias Atanor.Config.Defaults
  alias Atanor.Config.HotCells
  alias Atanor.Config.HTTP
  alias Atanor.Config.Jobs
  alias Atanor.Config.Operations
  alias Atanor.Config.Resources
  alias Atanor.Config.Sweeps
  alias Atanor.Config.Validate
  alias Atanor.Config.Wasm
  alias Atanor.Migrations

  # Secrets and the admin and dashboard tokens are left out of inspect output and crash reports.
  @derive {Inspect, except: [:secrets, :admin, :dashboard, :alambique_opts]}
  @enforce_keys [:name, :alambique, :data_dir, :meta_store, :prefix, :port, :ip, :max_body_bytes]
  @type t :: %__MODULE__{}
  # Built once per node start and read from ETS; top-level keys mirror the user-facing options.
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :name,
    :alambique,
    :data_dir,
    :meta_store,
    :prefix,
    :port,
    :ip,
    :max_body_bytes,
    :hosts,
    :namespaces,
    :http_allow,
    :modules,
    :admin,
    :dashboard,
    behind_tls_proxy: false,
    callers: %{},
    package: %{},
    auth: %{},
    oidc: Defaults.oidc(),
    detector: Defaults.detector(),
    takeover: Defaults.takeover(),
    hot_cells: Defaults.hot_cells(),
    rebalance: Defaults.rebalance(),
    routing: Defaults.routing(),
    stop: Defaults.stop(),
    migrate: Defaults.migrate(),
    deployments: Defaults.deployments(),
    ready: Defaults.ready(),
    calls: Defaults.calls(),
    http: Defaults.http(),
    overview: Defaults.overview(),
    metadata: Defaults.metadata(),
    sockets: Defaults.sockets(),
    wasm: Defaults.wasm(),
    channels: Defaults.channels(),
    secrets: %{},
    listeners: %{},
    private_hosts: [],
    tcp: Defaults.tcp(),
    websocket: Defaults.websocket(),
    alarms: Map.put(Defaults.alarms(), :clock, Defaults.clock()),
    jobs: Defaults.jobs(),
    sweeps: Defaults.sweeps(),
    feed: Defaults.feed(),
    release: Defaults.release(),
    diagnostics: Defaults.diagnostics(),
    rehearsal: Defaults.rehearsal(),
    poll_interval_ms: 5_000,
    memory: Map.put(Defaults.memory(), :awake_source, :none),
    disk: Map.merge(Defaults.disk(), %{budget: nil, budget_source: :none}),
    alambique_opts: []
  ]

  @keys [
    :name,
    :data_dir,
    :store,
    :placement,
    :meta_store,
    :prefix,
    :port,
    :ip,
    :secrets,
    :hosts,
    :namespaces,
    :callers,
    :http_allow,
    :modules,
    :package,
    :auth,
    :oidc,
    :listeners,
    :allow_private_hosts,
    :behind_tls_proxy,
    :tcp,
    :websocket,
    :alarms,
    :jobs,
    :sweeps,
    :feed,
    :release,
    :diagnostics,
    :rehearsal,
    :admin,
    :dashboard,
    :detector,
    :takeover,
    :hot_cells,
    :rebalance,
    :routing,
    :stop,
    :migrate,
    :deployments,
    :ready,
    :calls,
    :http,
    :overview,
    :metadata,
    :sockets,
    :wasm,
    :channels,
    :poll_interval_ms,
    :max_body_bytes,
    :memory,
    :disk,
    :alambique
  ]
  @prefix ~r/\A[a-z0-9_-]+(\/[a-z0-9_-]+)*\z/

  @doc "The clock the cells' leases use: `{module, config}`."
  @spec lease_clock(t) :: {module, term}
  def lease_clock(%__MODULE__{alambique_opts: opts}),
    do: Keyword.get(opts, :clock, AlambiqueConfig.default_clock())

  @doc "The time on the clock the cells' leases use, in milliseconds."
  @spec now_ms(t) :: integer
  def now_ms(%__MODULE__{} = config) do
    {clock, clock_config} = lease_clock(config)
    clock.now_ms(clock_config)
  end

  @doc "The clock skew the cells' leases tolerate, in milliseconds."
  @spec skew_margin_ms(t) :: pos_integer
  def skew_margin_ms(%__MODULE__{alambique_opts: opts}),
    do: Keyword.get(opts, :skew_margin_ms, AlambiqueConfig.default_skew_margin_ms())

  @doc "Whether `ip` is a loopback address (127.0.0.0/8 or ::1)."
  @spec loopback?(:inet.ip_address()) :: boolean
  def loopback?(ip), do: Validate.loopback?(ip)

  @doc "Validates the options of `{Atanor, opts}` and builds the config."
  @spec build(term) :: t
  def build(opts) do
    validate_keys!(opts)
    core = build_core!(opts)
    storage = build_storage_and_resources!(opts, core)
    network = build_network!(opts, core)

    fields =
      core
      |> Map.merge(storage)
      |> Map.merge(network)
      |> Map.merge(build_workers!(opts, network.oidc))
      |> Map.merge(build_workloads!(opts))
      |> Map.merge(build_ops_and_admin!(opts, core))
      |> Map.merge(build_cluster!(opts))
      |> Map.merge(build_misc!(opts))

    struct!(__MODULE__, fields)
  end

  defp validate_keys!(opts) do
    unless Keyword.keyword?(opts), do: raise(ArgumentError, "options must be a keyword list")

    case Keyword.keys(opts) -- @keys do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown options: #{inspect(unknown)}"
    end
  end

  defp build_core!(opts) do
    name = Keyword.get(opts, :name, Atanor)
    prefix = Keyword.get(opts, :prefix, "atanor")
    port = Keyword.get(opts, :port, 4000)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    behind_tls_proxy = Keyword.get(opts, :behind_tls_proxy, false)

    check_core_identity!(name, opts[:data_dir], prefix)
    check_core_net!(port, ip, behind_tls_proxy)

    %{
      name: name,
      alambique: Module.concat(name, Cells),
      data_dir: opts[:data_dir],
      prefix: prefix,
      port: port,
      ip: ip,
      behind_tls_proxy: behind_tls_proxy
    }
  end

  defp check_core_identity!(name, data_dir, prefix) do
    Validate.check!(is_atom(name) and not is_nil(name), ":name must be an atom")
    Validate.check!(is_binary(data_dir) and data_dir != "", ":data_dir is required")

    Validate.check!(
      is_binary(prefix) and Regex.match?(@prefix, prefix),
      ":prefix must match #{inspect(@prefix.source)}"
    )
  end

  defp check_core_net!(port, ip, behind_tls_proxy) do
    Validate.check!(is_integer(port) and port in 0..65_535, ":port must be an integer from 0 to 65535")
    Validate.check!(is_tuple(ip), ":ip must be an address tuple")
    Validate.check!(is_boolean(behind_tls_proxy), ":behind_tls_proxy must be true or false")
  end

  defp build_storage_and_resources!(opts, %{name: name, alambique: cells, data_dir: data_dir, prefix: prefix}) do
    raw_alambique = Keyword.get(opts, :alambique, [])
    AlambiqueConfig.validate!(raw_alambique)
    memory = Resources.memory!(opts[:memory])
    disk = Resources.disk!(opts[:disk], data_dir)
    {alambique, awake_source} = Resources.apply_budgets(raw_alambique, memory, disk)
    user_feed = AlambiqueConfig.check_feed_prefixes!(raw_alambique)
    {placement, meta_store} = AlambiqueConfig.storage!(opts, prefix)

    meta = %{cells: cells, data_dir: data_dir, migrations: Migrations.callback(name)}

    %{
      meta_store: meta_store,
      memory: Map.put(memory, :awake_source, awake_source),
      disk: disk,
      alambique_opts: AlambiqueConfig.build_opts(alambique, user_feed, placement, meta)
    }
  end

  defp build_network!(opts, %{ip: ip}) do
    tcp = HTTP.tcp!(opts[:tcp])
    listeners = HTTP.listeners!(Keyword.get(opts, :listeners, %{}), ip, tcp)
    max_body_bytes = max_body_bytes!(opts)

    Map.merge(
      %{tcp: tcp, listeners: listeners, max_body_bytes: max_body_bytes, oidc: HTTP.oidc!(opts[:oidc])},
      build_http_groups!(opts)
    )
  end

  defp max_body_bytes!(opts) do
    bytes = Keyword.get(opts, :max_body_bytes, 1_000_000)
    Validate.check!(Validate.positive_integer?(bytes), ":max_body_bytes must be a positive integer")
    bytes
  end

  defp build_http_groups!(opts) do
    %{
      private_hosts: HTTP.private_hosts!(Keyword.get(opts, :allow_private_hosts, [])),
      websocket: HTTP.websocket!(opts[:websocket]),
      calls: HTTP.calls!(opts[:calls]),
      http: HTTP.http!(opts[:http]),
      sockets: HTTP.sockets!(opts[:sockets]),
      channels: HTTP.channels!(opts[:channels])
    }
  end

  defp build_workers!(opts, oidc) do
    opts
    |> Wasm.worker_grants!()
    |> Map.put(:auth, Auth.rules!(opts[:auth], oidc))
    |> Map.put(:wasm, Wasm.wasm!(opts[:wasm]))
  end

  defp build_workloads!(opts) do
    %{
      alarms: Jobs.alarms!(opts[:alarms]),
      jobs: Jobs.jobs!(opts[:jobs]),
      sweeps: Sweeps.sweeps!(opts[:sweeps]),
      feed: Jobs.feed!(opts[:feed])
    }
  end

  defp build_ops_and_admin!(opts, %{data_dir: data_dir, behind_tls_proxy: behind_tls_proxy}) do
    %{
      release: Operations.release!(opts[:release]),
      diagnostics: Operations.diagnostics!(opts[:diagnostics], data_dir),
      rehearsal: Operations.rehearsal!(opts[:rehearsal]),
      admin: Admin.admin!(opts[:admin]),
      dashboard: Admin.dashboard!(opts[:dashboard], behind_tls_proxy),
      overview: Admin.overview!(opts[:overview]),
      metadata: Admin.metadata!(opts[:metadata])
    }
  end

  defp build_cluster!(opts) do
    %{
      detector: Cluster.detector!(opts[:detector]),
      takeover: Cluster.takeover!(opts[:takeover]),
      hot_cells: HotCells.hot_cells!(opts[:hot_cells], Keyword.get(opts, :alambique, [])),
      rebalance: Cluster.rebalance!(opts[:rebalance]),
      routing: Cluster.routing!(opts[:routing]),
      stop: Cluster.stop!(opts[:stop]),
      migrate: Cluster.migrate!(opts[:migrate]),
      deployments: Cluster.deployments!(opts[:deployments]),
      ready: Cluster.ready!(opts[:ready])
    }
  end

  defp build_misc!(opts) do
    ms = Keyword.get(opts, :poll_interval_ms, 5_000)
    Validate.check!(Validate.positive_integer?(ms), ":poll_interval_ms must be a positive integer")
    %{poll_interval_ms: ms}
  end
end
