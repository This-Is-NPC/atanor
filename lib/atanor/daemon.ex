defmodule Atanor.Daemon do
  @moduledoc """
  The configuration of an Atanor node run as a daemon (the release, or an image derived from it):
  environment variables, plus an optional JSON file, turned into the options of `{Atanor, opts}`.

  The reference of every key, with its default, is in `docs/configuration.md`.

      settings = Atanor.Daemon.load!()
      children = [{Atanor, settings.opts}]

  A node is the processes of `children/1`; an app derived from the release (`mix atanor.release`)
  puts them first in its own supervision tree, so its code and Atanor share one VM.

  The rules:

    * The environment and the file share one namespace. The file key of `ATANOR_LISTEN` is `listen`
      (the name in lowercase, without `ATANOR_`; `AWS_*` keep their prefix: `aws_access_key_id`).
      The environment overrides the file, key by key. An empty variable counts as unset.
    * A key that is not known fails: an `ATANOR_` variable (the error names it and the closest known
      key) and a key of the file. The variables of the CLI (`cli_variables/0`) are the only
      exceptions.
    * A secret `K` also has `K_FILE`, which names a file that holds the value. Giving both in one
      place is an error. The secrets are `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
      `AWS_SESSION_TOKEN`, `AWS_CONTAINER_AUTHORIZATION_TOKEN`, `ATANOR_ADMIN_TOKEN` and
      `ATANOR_DASHBOARD_TOKEN`.
    * The S3 credentials come from the AWS chain (`Atanor.AwsCredentials`): the environment, web
      identity, the shared files, container credentials, then EC2 metadata. Without a region
      `ATANOR_S3_REGION`, `AWS_REGION` and `AWS_DEFAULT_REGION` decide it, in that order.
    * `ATANOR_ADVERTISE`, `ATANOR_NET_TICKTIME` and `ATANOR_COOKIE_FILE` are read by the release's
      start script, before the VM boots (`rel/env.sh.eex`), so they come from the environment only.
    * The options are checked by `Atanor.Config.build/1`, the single validator of an instance.

  `load/3` is a pure function of the environment map and the contents of the file (the shared AWS
  files are the only other thing it reads); `load!/1` reads
  the process environment and the file named by `ATANOR_CONFIG`, and logs the effective settings
  once, with the secrets masked.
  """

  require Logger

  @any {0, 0, 0, 0}
  @default_region "us-east-1"
  @default_data_dir "/var/lib/atanor/cells"
  @default_prefix "atanor"
  @mask "***"
  # The node name of the release (rel/env.sh.eex): `atanor@<ATANOR_ADVERTISE>`.
  @node_base "atanor"
  # A node joins within a renewal; a node that stopped without leaving is forgotten after the TTL plus
  # the skew margin (2 s).
  @registry_ttl_ms 15_000
  @registry_renew_ms 3_000

  # `listen` keys take `ip:port`; `grants` take `name=item,item;name=item` (a map from a name to a list);
  # `bytes` take a number of bytes, with an optional k, m or g (powers
  # of 1024). `:boot` keys are read by the start script.
  @keys [
    {"ATANOR_STORE", :url, "The bucket as `s3://bucket` or `s3://bucket/prefix` (prefix default `atanor`). Required."},
    {"ATANOR_S3_ENDPOINT", :string,
     "The S3 endpoint URL. Default: Alambique derives `https://s3.<region>.amazonaws.com` from the region."},
    {"ATANOR_S3_REGION", :string, "The signing region. Default `#{@default_region}`."},
    {"AWS_ACCESS_KEY_ID", :secret, "The S3 access key id (first source of the AWS chain)."},
    {"AWS_SECRET_ACCESS_KEY", :secret, "The S3 secret access key."},
    {"AWS_SESSION_TOKEN", :secret, "The token of temporary keys."},
    {"AWS_REGION", :string, "The region when `ATANOR_S3_REGION` is unset."},
    {"AWS_DEFAULT_REGION", :string, "The region when neither `ATANOR_S3_REGION` nor `AWS_REGION` is set."},
    {"AWS_WEB_IDENTITY_TOKEN_FILE", :string, "The web identity token file (with `AWS_ROLE_ARN`)."},
    {"AWS_ROLE_ARN", :string, "The role to assume with the web identity token."},
    {"AWS_ROLE_SESSION_NAME", :string, "The session name of the assumed role. Default `atanor`."},
    {"AWS_ENDPOINT_URL_STS", :string, "The STS endpoint URL. Default: derived from the region."},
    {"AWS_PROFILE", :string, "The profile of the shared files. Default `default`."},
    {"AWS_SHARED_CREDENTIALS_FILE", :string, "The shared credentials file. Default `~/.aws/credentials`."},
    {"AWS_CONFIG_FILE", :string, "The shared config file. Default `~/.aws/config`."},
    {"AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", :string, "The ECS credentials path, on 169.254.170.2."},
    {"AWS_CONTAINER_CREDENTIALS_FULL_URI", :string, "The container credentials URL (EKS Pod Identity)."},
    {"AWS_CONTAINER_AUTHORIZATION_TOKEN", :token, "The authorization token of the container credentials."},
    {"AWS_EC2_METADATA_DISABLED", :string, "`true` turns the EC2 metadata source off."},
    {"AWS_EC2_METADATA_SERVICE_ENDPOINT", :string, "The EC2 metadata endpoint. Default `http://169.254.169.254`."},
    {"ATANOR_LISTEN", :listen, "The cell ingress, `ip:port`. Default `0.0.0.0:4000`."},
    {"ATANOR_ADMIN_LISTEN", :listen, "The admin API, `ip:port`. Default `0.0.0.0:4001`."},
    {"ATANOR_ADMIN_TOKEN", :secret, "The admin token, at least 32 bytes. Without it there is no admin API."},
    {"ATANOR_DASHBOARD_LISTEN", :listen, "The dashboard, `ip:port`. Default `0.0.0.0:4002`."},
    {"ATANOR_DASHBOARD_TOKEN", :secret, "The dashboard token, at least 32 bytes. Without it there is no dashboard."},
    {"ATANOR_DASHBOARD_ACTIONS", :boolean,
     "Whether the dashboard enables opt-in operational actions (`dashboard: [actions:]`). Default false: read-only."},
    {"ATANOR_HOSTS", :grants,
     "The HTTP hosts each worker may claim in its routes (`hosts:`), `worker=host,host;worker=*.domain`; `*` allows any host. Default: unset, any host."},
    {"ATANOR_HTTP_ALLOW", :grants,
     "The outbound HTTP hosts each worker may ask its manifest for (`http_allow:`), same format as `ATANOR_HOSTS`. Default: unset, any public host."},
    {"ATANOR_NAMESPACES", :grants,
     "The workers that may use each cell namespace (`namespaces:`), `namespace=worker,worker;namespace=worker`. Default: unset, the first worker to claim a namespace owns it."},
    {"ATANOR_BEHIND_TLS_PROXY", :boolean,
     "Declares that a proxy terminates TLS in front of the node (`behind_tls_proxy:`): the dashboard cookie is `Secure` and the start warning about a clear admin or dashboard listener is off. Default false."},
    {"ATANOR_ADVERTISE", :boot,
     "The host or IP the other nodes reach this one at; the Erlang node is `atanor@<it>`, which is what the node registry advertises."},
    {"ATANOR_NET_TICKTIME", :boot, "Seconds a silent peer goes unnoticed (Erlang's `net_ticktime`). Default 60."},
    {"ATANOR_COOKIE_FILE", :boot, "The file that holds the Erlang cookie (or give `RELEASE_COOKIE`)."},
    {"ATANOR_NODE_ID", :string, "The node's id in the leases. Default: the Erlang node name."},
    {"ATANOR_DATA_DIR", :string, "The directory of the cells' files. Default `#{@default_data_dir}`."},
    {"ATANOR_MEMORY_LIMIT", :bytes, "The memory the node may use. Default: the cgroup limit."},
    {"ATANOR_DISK_LIMIT", :bytes, "The disk budget of the data directory. Default: 80% of its file system."},
    {"ATANOR_WAL_LIMIT", :bytes,
     "The bytes of write-ahead log a node may hold. Default: derived from the disk budget."},
    {"ATANOR_RELEASE", :string, "The release id. Default `atanor-<version>`."},
    {"ATANOR_PRESET", :preset,
     "Alambique option preset (`alambique: [preset:]`): `high_density`, `low_latency` or `low_memory`. Default: unset."},
    {"ATANOR_LEASE_TTL_MS", :integer, "The cell lease time to live. Default: Alambique's."},
    {"ATANOR_AWAKE_IDLE_CACHE_AFTER_MS", :integer,
     "Idle milliseconds before an awake cell shrinks its SQLite page cache (`awake: [idle_cache_after_ms:]`). Default: unset (or the preset's)."},
    {"ATANOR_AWAKE_IDLE_CLOSE_AFTER_MS", :integer,
     "Idle milliseconds before an awake cell closes its SQLite connection (`awake: [idle_close_after_ms:]`). Default: unset (or the preset's)."},
    {"ATANOR_SQL_LOCKING_MODE", :locking_mode,
     "SQLite locking mode of cells (`sql: [locking_mode:]`): `normal` or `exclusive` (`exclusive` needs `lazy_restore` off). Default: `normal`."},
    {"ATANOR_FEED_HAND_OVER", :feed_hand_over,
     "How captured change-feed rows are handed to the publisher (`feed: [hand_over:]`): `cell`, `sender` or `native`. Default: `cell`."},
    {"ATANOR_FEED_READER_CLOSE", :feed_reader_close,
     "When the feed sender closes its reader connection (`feed: [reader_close:]`, only with `hand_over: :sender`): `after_read` or `after_burst`. Default: `after_read`."},
    {"ATANOR_S3_POOL_SIZE", :integer,
     "The connections the S3 store may hold open at once (`pool_size:` of the store). Default: Alambique's, 256."},
    {"ATANOR_S3_POOL_TIMEOUT_MS", :integer,
     "How long a request may wait for a free connection of the S3 pool (`pool_timeout:` of the store). Default: Alambique's, 2000."},
    {"ATANOR_COMPACTION_MERGE_CONCURRENCY", :integer,
     "The merges of one level that run at once in a compaction pass (`compaction: [merge_concurrency:]`). Default: Alambique's, 4."},
    {"ATANOR_COMPACTION_RELEASE_CONCURRENCY", :integer,
     "The cells of the node that compact their tail at a release at once (`compaction: [release_concurrency:]`); a cell that finds no place in its budget is released with `busy`. Default: Alambique's, 4."},
    {"ATANOR_COMPACTION_HOLD_BYTES", :bytes,
     "The memory for the files cells just replicated (`compaction: [hold_bytes:]`); 0 turns it off. Default: Alambique's, 32 MiB."},
    {"ATANOR_COMPACTION_CONCURRENCY", :integer,
     "The compactions that run at once (`compaction: [concurrency:]`). Default: Alambique's, 2."},
    {"ATANOR_COMPACTION_URGENT_CONCURRENCY", :integer,
     "The passes added to it for a cell at its cap (`compaction: [urgent_concurrency:]`). Default: Alambique's, 4."},
    {"ATANOR_LAZY_RESTORE_MIN_BYTES", :bytes,
     "The size from which a cell's files are restored lazily, page by page (`lazy_restore: [min_bytes:]`); 0 makes every restore lazy. Default: Alambique's, 4 MiB."},
    {"ATANOR_LAZY_RESTORE_MODE", :lazy_restore_mode,
     "How lazy restore hydrates cells (`lazy_restore: [mode:]`): `ranged` or `whole`. Default: `ranged`."},
    {"ATANOR_LAZY_RESTORE_PAGE_SIDECAR", :boolean,
     "Whether writers publish `.pages` page-hash sidecars for verified ranged restores (`lazy_restore: [page_sidecar:]`). Default: false."},
    {"ATANOR_SHUTDOWN_MS", :integer, "The bound of a whole drain (`stop.shutdown_ms`). Default 75000."},
    {"ATANOR_DRAIN_TIMEOUT_MS", :integer, "The bound of one cell's handoff in a drain. Default 15000."},
    {"ATANOR_DRAIN_CONCURRENCY", :integer, "The cells handed off at once in a drain. Default 64."},
    {"ATANOR_DETECTOR_PAUSE_MS", :integer, "The pause the failure detector tolerates. Default 2000."},
    {"ATANOR_HTTP_QUEUE_WAIT_MS", :integer,
     "How long an admitted request may wait for its handler, a worker slot or a cell before a 503 `queue_timeout` (`http: [queue_wait_ms:]`). Default 5000; 0 turns it off."},
    {"ATANOR_HTTP_MAX_CONNECTIONS", :integer,
     "The most connections the HTTP listener holds at once (`http: [max_connections:]`). Default 16384; at least the acceptors (10)."},
    {"ATANOR_HTTP_HEADER_TIMEOUT_MS", :integer,
     "The whole time a client may take to send the headers of a request, HTTP/1 (`http: [header_timeout_ms:]`). Default 10000."},
    {"ATANOR_HTTP_BODY_TIMEOUT_MS", :integer,
     "The whole time a client may take to send the body of a request, HTTP/1 (`http: [body_timeout_ms:]`). Default 30000."},
    {"ATANOR_HTTP_STREAM_MAX_BYTES", :bytes,
     "The most bytes a single streaming HTTP response may write (`http: [stream_max_bytes:]`). Default 64 MiB."},
    {"ATANOR_HTTP_STREAM_TIMEOUT_MS", :integer,
     "The longest total duration of a streaming HTTP response (`http: [stream_timeout_ms:]`). Default 300000."},
    {"ATANOR_HTTP_STREAM_IDLE_TIMEOUT_MS", :integer,
     "The longest wait between consecutive chunks of a streaming HTTP response (`http: [stream_idle_timeout_ms:]`). Default 30000."},
    {"ATANOR_WEBSOCKET_COMPRESS", :boolean,
     "Whether WebSockets may negotiate permessage-deflate (`websocket: [compress:]`). Default false: a small compressed frame can inflate far past `max_frame_bytes`."},
    {"ATANOR_WEBSOCKET_ALLOWED_ORIGINS", :origins,
     "Comma-separated `Origin` values a WebSocket upgrade may carry (`websocket: [allowed_origins:]`); any other gets 403. Default: any."},
    {"ATANOR_WASM_TCP", :boolean,
     "Whether WASM workers may claim TCP listeners via `atanor:worker/tcp-handler@0.2.0` (`wasm: [tcp:]`). Default false."},
    {"ATANOR_ADMIN_HEADER_TIMEOUT_MS", :integer,
     "The same for the admin API (`admin: [header_timeout_ms:]`). Default 10000."},
    {"ATANOR_ADMIN_BODY_TIMEOUT_MS", :integer,
     "The same for the body of an admin request, a package upload included (`admin: [body_timeout_ms:]`). Default 120000."},
    {"ATANOR_REBALANCE", :boolean,
     "Whether the node moves awake cells to the node that now prefers them when a node joins (`rebalance: [enabled:]`). Default true."},
    {"ATANOR_REBALANCE_MAX_MOVES_PER_S", :integer,
     "The most cells the node moves in a second, 1 to 20 (`rebalance: [max_moves_per_s:]`). Default 5."},
    {"ATANOR_REBALANCE_START_DELAY_MS", :integer,
     "How long the membership must stay unchanged before the moves start (`rebalance: [start_delay_ms:]`). Default 30000."},
    {"ATANOR_ROUTING_OWNER_CHECK_FAIL_CLOSED", :boolean,
     "Whether an unreadable lease during the owner check refuses requests with 503 `store_unavailable` instead of serving while the local lease is still valid (`routing: [owner_check_fail_closed:]`). Default false."},
    {"ATANOR_GROUP", :group,
     "The discovery group: a node dials only the nodes of its own group. Default none. A node that replaces another in a swap takes one."},
    {"ATANOR_REGISTRY_TTL_MS", :integer,
     "How long the node's entry in the store is live without a renewal. Default #{@registry_ttl_ms}."},
    {"ATANOR_REGISTRY_RENEW_MS", :integer,
     "How often the node renews its entry and reads the peers. Default #{@registry_renew_ms}."}
  ]

  @secrets for {name, type, _} <- @keys, type in [:secret, :token], do: name
  @boot for {name, :boot, _} <- @keys, do: name
  @store_key "ATANOR_STORE"
  # The `alambique:` option groups that daemon variables populate.
  @awake_keys [
    idle_cache_after_ms: "ATANOR_AWAKE_IDLE_CACHE_AFTER_MS",
    idle_close_after_ms: "ATANOR_AWAKE_IDLE_CLOSE_AFTER_MS"
  ]
  @sql_keys [
    locking_mode: "ATANOR_SQL_LOCKING_MODE"
  ]
  @feed_keys [
    hand_over: "ATANOR_FEED_HAND_OVER",
    reader_close: "ATANOR_FEED_READER_CLOSE"
  ]
  @compaction_keys [
    hold_bytes: "ATANOR_COMPACTION_HOLD_BYTES",
    concurrency: "ATANOR_COMPACTION_CONCURRENCY",
    urgent_concurrency: "ATANOR_COMPACTION_URGENT_CONCURRENCY",
    merge_concurrency: "ATANOR_COMPACTION_MERGE_CONCURRENCY",
    release_concurrency: "ATANOR_COMPACTION_RELEASE_CONCURRENCY"
  ]
  @lazy_restore_keys [
    min_bytes: "ATANOR_LAZY_RESTORE_MIN_BYTES",
    mode: "ATANOR_LAZY_RESTORE_MODE",
    page_sidecar: "ATANOR_LAZY_RESTORE_PAGE_SIDECAR"
  ]
  # The path of the file, read before the loader runs.
  @config_var "ATANOR_CONFIG"

  # The documented variables of the CLI (`Atanor.CLI`), listed one by one on purpose.
  @cli_variables ~w(ATANOR_URL ATANOR_TOKEN ATANOR_PROFILE ATANOR_CONNECT_TIMEOUT ATANOR_TIMEOUT
                    ATANOR_UPLOAD_TIMEOUT ATANOR_DRAIN_TIMEOUT)

  @file_forms for name <- @secrets, do: name <> "_FILE"
  @known Enum.map(@keys, &elem(&1, 0)) ++ @file_forms ++ [@config_var]

  # `children` are the processes to start before `{Atanor, opts}`: the holder of renewable credentials.
  @type settings :: %{
          opts: keyword,
          children: [Supervisor.child_spec()],
          effective: [{String.t(), String.t()}]
        }

  # The name of the node's Atanor instance (`Atanor.port/1`, `Atanor.Registry`, ...).
  @instance AtanorDaemon.Atanor

  @doc "The name of the Atanor instance that `children/1` starts."
  @spec instance() :: atom
  def instance, do: @instance

  @doc """
  The processes of a node, in start order: the renewable credentials and the instance named `instance/0`
  (which finds the other nodes through the store, `Atanor.Discovery`). The default settings are those of `load!/0`.
  """
  @spec children(settings) :: [Supervisor.child_spec()]
  def children(settings \\ load!()) do
    settings.children ++ [{Atanor, Keyword.put(settings.opts, :name, @instance)}]
  end

  @doc "The keys: `{variable, type, description}`, in the order of the reference."
  @spec keys() :: [{String.t(), atom, String.t()}]
  def keys, do: @keys

  @doc "The environment variables of the node's keys, the `*_FILE` forms and `ATANOR_CONFIG` included."
  @spec known_variables() :: [String.t()]
  def known_variables, do: @known

  @doc "The `ATANOR_` variables of the CLI, which the daemon does not take as its own and does not refuse."
  @spec cli_variables() :: [String.t()]
  def cli_variables, do: @cli_variables

  @doc "The variables the start script reads before the VM boots."
  @spec boot_variables() :: [String.t()]
  def boot_variables, do: @boot

  @doc """
  The settings from the environment and the contents of the file (a JSON object, or `nil`).

  Returns `{:ok, settings}` with `opts` (for `{Atanor, opts}`), `children` and `effective`, the list of
  `{variable, text}` in effect, secrets masked, and the source of the credentials; or `{:error, messages}` with every problem found.
  The options are `:read_file`, a function of a path that returns `{:ok, binary}` or
  `{:error, reason}`, used for the `*_FILE` variables and the shared AWS files (default `File.read/1`),
  `:home` (default `HOME` of `env`) and `:ecs_endpoint` (the host of the relative container URI).
  """
  @spec load(%{optional(String.t()) => String.t()}, binary | nil, keyword) ::
          {:ok, settings} | {:error, [String.t()]}
  def load(env, file_contents \\ nil, opts \\ []) when is_map(env) do
    read = Keyword.get(opts, :read_file, &File.read/1)

    with {:ok, file} <- decode(file_contents),
         {:ok, layers} <- layers(env, file),
         {:ok, values} <- resolve(layers, read) do
      build(values, env, read, opts)
    end
  end

  @doc """
  Reads `System.get_env/0` and the file named by `ATANOR_CONFIG`, logs the effective settings and
  returns them. Raises `ArgumentError` with every problem when a setting is wrong.
  """
  @spec load!(%{optional(String.t()) => String.t()}) :: settings
  def load!(env \\ System.get_env()) do
    result =
      case blank(env[@config_var]) do
        nil ->
          load(env)

        path ->
          case File.read(path) do
            {:ok, contents} -> load(env, contents)
            {:error, reason} -> {:error, ["#{@config_var}: cannot read #{path}: #{:file.format_error(reason)}"]}
          end
      end

    case result do
      {:ok, settings} ->
        Logger.info(describe(settings))
        warn_open(settings)
        settings

      {:error, messages} ->
        raise ArgumentError, "invalid configuration:\n" <> Enum.map_join(messages, "\n", &("  " <> &1))
    end
  end

  @doc """
  The store of an `s3://bucket/prefix` URL under the rules of the node, for tools that run without one
  (`atanor deploy --bucket`): the same endpoint, region and AWS credential chain, read from `env` (the
  config file is not read). Returns `{:ok, %{store: {module, config}, prefix: prefix, children:
  children, credentials: source}}`, where `children` hold renewable credentials and must be running
  while the store is used, or `{:error, messages}`. The prefix is `atanor` when the URL has none, as
  for the node. Takes the options of `load/3`.
  """
  @spec store(String.t(), %{optional(String.t()) => String.t()}, keyword) ::
          {:ok,
           %{store: {module, map}, prefix: String.t(), children: [Supervisor.child_spec()], credentials: String.t()}}
          | {:error, [String.t()]}
  def store(url, env, opts \\ []) when is_binary(url) and is_map(env) do
    read = Keyword.get(opts, :read_file, &File.read/1)

    with {:ok, parsed} <- resolve_store_values(url, env, read),
         {:ok, aws} <- credentials(parsed, env, read, opts) do
      build_store(parsed, aws)
    end
  end

  defp resolve_store_values(url, env, read) do
    with {:ok, layers} <- layers(Map.put(env, @store_key, url), %{}),
         {:ok, values} <- resolve(layers, read) do
      case parse_all(Enum.filter(values, &store_value?/1)) do
        {parsed, []} -> {:ok, parsed}
        {_, errors} -> {:error, errors}
      end
    end
  end

  defp build_store(parsed, aws) do
    {store, prefix} = s3_store(parsed, aws)
    prefix = if prefix == "", do: @default_prefix, else: prefix

    with {:ok, _} <- validate(store: store, prefix: prefix, data_dir: @default_data_dir) do
      {:ok, %{store: store, prefix: prefix, children: credential_children(aws), credentials: aws.source}}
    end
  end

  # What the S3 store and its credentials read: the bucket, the endpoint, the region and every AWS_ variable.
  defp store_value?({name, _type, _text}),
    do: name in [@store_key, "ATANOR_S3_ENDPOINT", "ATANOR_S3_REGION"] or String.starts_with?(name, "AWS_")

  @doc "The effective settings as one log line, secrets masked."
  @spec describe(settings) :: String.t()
  def describe(%{effective: effective}),
    do: "atanor: effective settings " <> Enum.map_join(effective, " ", fn {name, text} -> "#{name}=#{text}" end)

  # Without any of the three ceilings, a token with the deploy and activate scopes claims any free route,
  # namespace and outbound host.
  defp warn_open(%{opts: opts}) do
    unless Enum.any?([:hosts, :namespaces, :http_allow], &Keyword.has_key?(opts, &1)) do
      Logger.warning(
        "atanor: this node trusts every deployer: any route host, cell namespace and outbound HTTP host is allowed; " <>
          "restrict them with ATANOR_HOSTS, ATANOR_NAMESPACES and ATANOR_HTTP_ALLOW"
      )
    end
  end

  # The file: a flat JSON object. Values are strings or integers; null counts as unset.
  defp decode(nil), do: {:ok, %{}}

  defp decode(contents) do
    case Jason.decode(contents) do
      {:ok, %{} = object} -> {:ok, object}
      {:ok, _} -> {:error, ["the config file must be a JSON object"]}
      {:error, _} -> {:error, ["the config file is not valid JSON"]}
    end
  end

  # Each layer maps a variable name (the inline form or `*_FILE`) to its text.
  defp layers(env, file) do
    {env_layer, env_errors} = env_layer(env)
    {file_layer, file_errors} = file_layer(file)

    case env_errors ++ file_errors do
      [] -> {:ok, {env_layer, file_layer}}
      errors -> {:error, errors}
    end
  end

  defp env_layer(env) do
    own = Map.new(for {name, value} <- env, name in @known, text = blank(value), do: {name, text})

    errors =
      for {name, _} <- env, String.starts_with?(name, "ATANOR_"), name not in @known, name not in @cli_variables do
        unknown("variable #{name}", name, @known)
      end

    {own, Enum.sort(errors)}
  end

  defp file_layer(file) do
    index = Map.new(@known -- [@config_var], &{file_key(&1), &1})
    Enum.reduce(Enum.sort(file), {%{}, []}, &add_file_entry(&1, &2, index))
  end

  defp add_file_entry({key, value}, {layer, errors}, index) do
    case Map.fetch(index, key) do
      :error ->
        {layer, errors ++ [unknown("key #{inspect(key)} of the config file", key, Map.keys(index))]}

      {:ok, name} ->
        apply_file_value(key, name, value, layer, errors)
    end
  end

  defp apply_file_value(key, name, _value, layer, errors) when name in @boot,
    do: {layer, errors ++ ["file key #{key}: #{name} is read before the VM boots: set it in the environment"]}

  defp apply_file_value(_key, _name, nil, layer, errors), do: {layer, errors}

  defp apply_file_value(_key, name, value, layer, errors) when is_binary(value) or is_integer(value),
    do: {put_text(layer, name, to_string(value)), errors}

  defp apply_file_value(key, _name, _value, layer, errors),
    do: {layer, errors ++ ["file key #{key}: must be a string or an integer"]}

  defp put_text(layer, name, text), do: if(blank(text), do: Map.put(layer, name, text), else: layer)

  defp file_key("ATANOR_" <> rest), do: String.downcase(rest)
  defp file_key(name), do: String.downcase(name)

  defp unknown(what, given, candidates) do
    {best, score} =
      candidates
      |> Enum.map(&{&1, String.jaro_distance(String.downcase(given), String.downcase(&1))})
      |> Enum.max_by(&elem(&1, 1))

    hint = if score >= 0.7, do: "; did you mean #{best}?", else: "; see docs/configuration.md"
    "unknown #{what}#{hint}"
  end

  # One value per key: the environment wins over the file; a secret is inline or from a file, not both
  # in the same layer.
  defp resolve({env, file}, read) do
    results =
      for {name, type, _} <- @keys, type != :boot, do: {name, type, pick(name, type, env, file, read)}

    case for({_, _, {:error, message}} <- results, do: message) do
      [] -> {:ok, for({name, type, {:ok, value}} <- results, value != nil, do: {name, type, value})}
      errors -> {:error, errors}
    end
  end

  defp pick(name, type, env, file, read) when type in [:secret, :token] do
    layer = Enum.find([env, file], &(Map.has_key?(&1, name) or Map.has_key?(&1, name <> "_FILE")))

    case layer && {layer[name], layer[name <> "_FILE"]} do
      nil -> {:ok, nil}
      {inline, nil} -> {:ok, inline}
      {nil, path} -> read_secret(name, path, read, type)
      {_, _} -> {:error, "#{name} and #{name}_FILE are both set: give one"}
    end
  end

  defp pick(name, _type, env, file, _read), do: {:ok, env[name] || file[name]}

  # A `:token` keeps its path, because the holder of the credentials reads it again (it rotates).
  defp read_secret(name, path, read, type) do
    case read.(path) do
      {:ok, contents} ->
        case blank(String.trim(contents)) do
          nil -> {:error, "#{name}_FILE: #{path} is empty"}
          value -> {:ok, if(type == :token, do: {:file, path}, else: value)}
        end

      {:error, reason} ->
        {:error, "#{name}_FILE: cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp build(values, env, read, opts) do
    {parsed, errors} = parse_all(values)
    errors = errors ++ boot_errors(env) ++ missing(parsed)

    with [] <- errors,
         {:ok, aws} <- credentials(parsed, env, read, opts),
         {:ok, store_opts} <- options(parsed, aws, blank(env["ATANOR_ADVERTISE"])) do
      {:ok,
       %{
         opts: store_opts,
         children: credential_children(aws),
         effective: effective(parsed, env) ++ [{"credentials", aws.source}]
       }}
    else
      [_ | _] = errors -> {:error, errors}
      {:error, _} = error -> error
    end
  end

  defp parse_all(values) do
    Enum.reduce(values, {%{}, []}, fn {name, type, text}, {acc, errors} ->
      case parse(type, text) do
        {:ok, value} -> {Map.put(acc, name, value), errors}
        {:error, why} -> {acc, errors ++ ["#{name}: #{why}"]}
      end
    end)
  end

  defp credential_children(%{provider: nil}), do: []

  defp credential_children(%{provider: provider, source: source}),
    do: [{Atanor.AwsCredentials, {provider, source: source}}]

  defp credentials(parsed, env, read, opts) do
    detect_opts =
      [home: Keyword.get(opts, :home, blank(env["HOME"])), read_file: read] ++
        Keyword.take(opts, [:ecs_endpoint])

    case Atanor.AwsCredentials.detect(parsed, detect_opts) do
      {:ok, aws} -> {:ok, aws}
      {:error, message} -> {:error, [message]}
    end
  end

  defp boot_errors(env) do
    advertise = blank(env["ATANOR_ADVERTISE"])
    ticktime = blank(env["ATANOR_NET_TICKTIME"])

    [
      if(advertise && not (advertise =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/),
        do: "ATANOR_ADVERTISE: must be a host name or an IP address"
      ),
      if(ticktime && not (ticktime =~ ~r/\A[1-9][0-9]*\z/), do: "ATANOR_NET_TICKTIME: must be a positive integer")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp missing(parsed) do
    for name <- ["ATANOR_STORE"], not Map.has_key?(parsed, name) do
      "#{name} is required"
    end
  end

  defp parse(:secret, text), do: {:ok, text}
  defp parse(:token, text), do: {:ok, text}
  defp parse(:string, text), do: {:ok, text}

  defp parse(:group, text),
    do:
      if(text =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/,
        do: {:ok, text},
        else: {:error, "must be 1 to 64 letters, digits, '.', '_' or '-'"}
      )

  defp parse(:origins, text) do
    origins = text |> String.split(",") |> Enum.map(&String.trim/1)

    if "" in origins,
      do:
        {:error, "must be origins separated by commas, for example https://app.example.com,https://admin.example.com"},
      else: {:ok, origins}
  end

  defp parse(:boolean, text) when text in ["true", "false"], do: {:ok, text == "true"}
  defp parse(:boolean, _text), do: {:error, "must be true or false"}

  defp parse(:preset, "high_density"), do: {:ok, :high_density}
  defp parse(:preset, "low_latency"), do: {:ok, :low_latency}
  defp parse(:preset, "low_memory"), do: {:ok, :low_memory}
  defp parse(:preset, _text), do: {:error, "must be high_density, low_latency or low_memory"}

  defp parse(:locking_mode, "normal"), do: {:ok, :normal}
  defp parse(:locking_mode, "exclusive"), do: {:ok, :exclusive}
  defp parse(:locking_mode, _text), do: {:error, "must be normal or exclusive"}

  defp parse(:lazy_restore_mode, "ranged"), do: {:ok, :ranged}
  defp parse(:lazy_restore_mode, "whole"), do: {:ok, :whole}
  defp parse(:lazy_restore_mode, _text), do: {:error, "must be ranged or whole"}

  defp parse(:feed_hand_over, "cell"), do: {:ok, :cell}
  defp parse(:feed_hand_over, "sender"), do: {:ok, :sender}
  defp parse(:feed_hand_over, "native"), do: {:ok, :native}
  defp parse(:feed_hand_over, _text), do: {:error, "must be cell, sender or native"}

  defp parse(:feed_reader_close, "after_read"), do: {:ok, :after_read}
  defp parse(:feed_reader_close, "after_burst"), do: {:ok, :after_burst}
  defp parse(:feed_reader_close, _text), do: {:error, "must be after_read or after_burst"}

  defp parse(:integer, text) do
    if text =~ ~r/\A[0-9]+\z/, do: {:ok, String.to_integer(text)}, else: {:error, "must be a non-negative integer"}
  end

  defp parse(:bytes, text) do
    case Regex.run(~r/\A([0-9]+)([kKmMgG])?\z/, text) do
      [_, n] -> {:ok, String.to_integer(n)}
      [_, n, unit] -> {:ok, String.to_integer(n) * unit_bytes(String.downcase(unit))}
      nil -> {:error, "must be a number of bytes, with an optional k, m or g"}
    end
  end

  defp parse(:grants, text) do
    entries =
      for entry <- String.split(text, ";", trim: true) do
        with [name, items] <- String.split(entry, "=", parts: 2),
             items = items |> String.split(",") |> Enum.map(&String.trim/1),
             name = String.trim(name),
             true <- name != "" and "" not in items do
          {name, items}
        else
          _ -> :error
        end
      end

    if entries != [] and :error not in entries,
      do: {:ok, Map.new(entries)},
      else: {:error, "must be name=item,item;name=item"}
  end

  defp parse(:listen, text) do
    with [host, port] <- Regex.run(~r/\A(.+):([0-9]+)\z/, text, capture: :all_but_first),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(String.trim(host, "[") |> String.trim("]"))),
         {port, ""} when port in 0..65_535 <- Integer.parse(port) do
      {:ok, {ip, port}}
    else
      _ -> {:error, "must be ip:port, for example 0.0.0.0:4000"}
    end
  end

  defp parse(:url, text) do
    case URI.parse(text) do
      %URI{scheme: "s3", host: bucket, path: path, userinfo: nil, port: nil, query: nil, fragment: nil}
      when is_binary(bucket) and bucket != "" ->
        {:ok, {bucket, String.trim(path || "", "/")}}

      _ ->
        {:error, "must be s3://bucket or s3://bucket/prefix"}
    end
  end

  defp unit_bytes("k"), do: 1_024
  defp unit_bytes("m"), do: 1_048_576
  defp unit_bytes("g"), do: 1_073_741_824

  # The bucket under the prefix, with the region and credentials rules of the node. Without an endpoint
  # Alambique derives the AWS one from the region. Renewable credentials are a function Alambique caches
  # by its identity.
  defp s3_store(v, aws) do
    {bucket, prefix} = v["ATANOR_STORE"]
    region = v["ATANOR_S3_REGION"] || v["AWS_REGION"] || v["AWS_DEFAULT_REGION"] || @default_region
    config = Map.merge(%{region: region, bucket: bucket}, credential_options(aws))

    config =
      for {key, name} <- [
            endpoint: "ATANOR_S3_ENDPOINT",
            pool_size: "ATANOR_S3_POOL_SIZE",
            pool_timeout: "ATANOR_S3_POOL_TIMEOUT_MS"
          ],
          value = v[name],
          into: config,
          do: {key, value}

    {{Alambique.Store.S3, config}, prefix}
  end

  defp options(v, aws, advertise) do
    {store, prefix} = s3_store(v, aws)
    {ip, port} = v["ATANOR_LISTEN"] || {@any, 4000}

    [store: store, data_dir: v["ATANOR_DATA_DIR"] || @default_data_dir, ip: ip, port: port]
    |> put_core_options(v, prefix)
    |> put_alambique_options(v, advertise)
    |> put_runtime_options(v)
    |> validate()
  end

  defp put_core_options(opts, v, prefix) do
    opts
    |> put_unless(prefix == "", :prefix, prefix)
    |> put_unless(is_nil(v["ATANOR_BEHIND_TLS_PROXY"]), :behind_tls_proxy, v["ATANOR_BEHIND_TLS_PROXY"])
    |> put_unless(is_nil(v["ATANOR_HOSTS"]), :hosts, v["ATANOR_HOSTS"])
    |> put_unless(is_nil(v["ATANOR_HTTP_ALLOW"]), :http_allow, v["ATANOR_HTTP_ALLOW"])
    |> put_unless(is_nil(v["ATANOR_NAMESPACES"]), :namespaces, v["ATANOR_NAMESPACES"])
    |> put_listener(:admin, v["ATANOR_ADMIN_LISTEN"], 4001, v["ATANOR_ADMIN_TOKEN"],
      header_timeout_ms: v["ATANOR_ADMIN_HEADER_TIMEOUT_MS"],
      body_timeout_ms: v["ATANOR_ADMIN_BODY_TIMEOUT_MS"]
    )
    |> put_listener(:dashboard, v["ATANOR_DASHBOARD_LISTEN"], 4002, v["ATANOR_DASHBOARD_TOKEN"],
      actions: v["ATANOR_DASHBOARD_ACTIONS"]
    )
    |> put_group(:release, id: v["ATANOR_RELEASE"])
    |> put_group(:memory, limit_bytes: v["ATANOR_MEMORY_LIMIT"])
    |> put_group(:disk, max_bytes: v["ATANOR_DISK_LIMIT"])
  end

  defp put_alambique_options(opts, v, advertise) do
    put_group(opts, :alambique,
      preset: v["ATANOR_PRESET"],
      lease_ttl_ms: v["ATANOR_LEASE_TTL_MS"],
      node_id: v["ATANOR_NODE_ID"],
      awake: take_keys(v, @awake_keys),
      sql: take_keys(v, @sql_keys),
      feed: take_keys(v, @feed_keys),
      wal: for(bytes <- [v["ATANOR_WAL_LIMIT"]], bytes, do: {:max_bytes, bytes}),
      compaction: take_keys(v, @compaction_keys),
      lazy_restore: take_keys(v, @lazy_restore_keys),
      registry: registry(v, advertise)
    )
  end

  defp put_runtime_options(opts, v) do
    opts
    |> put_group(:stop,
      shutdown_ms: v["ATANOR_SHUTDOWN_MS"],
      drain_timeout_ms: v["ATANOR_DRAIN_TIMEOUT_MS"],
      drain_concurrency: v["ATANOR_DRAIN_CONCURRENCY"]
    )
    |> put_group(:detector, acceptable_pause_ms: v["ATANOR_DETECTOR_PAUSE_MS"])
    |> put_group(:rebalance,
      enabled: v["ATANOR_REBALANCE"],
      max_moves_per_s: v["ATANOR_REBALANCE_MAX_MOVES_PER_S"],
      start_delay_ms: v["ATANOR_REBALANCE_START_DELAY_MS"]
    )
    |> put_group(:routing, owner_check_fail_closed: v["ATANOR_ROUTING_OWNER_CHECK_FAIL_CLOSED"])
    |> put_group(:websocket,
      compress: v["ATANOR_WEBSOCKET_COMPRESS"],
      allowed_origins: v["ATANOR_WEBSOCKET_ALLOWED_ORIGINS"]
    )
    |> put_group(:wasm, tcp: v["ATANOR_WASM_TCP"])
    |> put_group(:http,
      queue_wait_ms: v["ATANOR_HTTP_QUEUE_WAIT_MS"],
      max_connections: v["ATANOR_HTTP_MAX_CONNECTIONS"],
      header_timeout_ms: v["ATANOR_HTTP_HEADER_TIMEOUT_MS"],
      body_timeout_ms: v["ATANOR_HTTP_BODY_TIMEOUT_MS"],
      stream_max_bytes: v["ATANOR_HTTP_STREAM_MAX_BYTES"],
      stream_timeout_ms: v["ATANOR_HTTP_STREAM_TIMEOUT_MS"],
      stream_idle_timeout_ms: v["ATANOR_HTTP_STREAM_IDLE_TIMEOUT_MS"]
    )
  end

  defp validate(opts) do
    _ = Atanor.Config.build(opts)
    {:ok, opts}
  rescue
    error in ArgumentError -> {:error, ["#{Exception.message(error)}"]}
  end

  defp credential_options(%{static: {id, secret, token}}) do
    %{access_key_id: id, secret_access_key: secret}
    |> then(&if(token, do: Map.put(&1, :session_token, token), else: &1))
  end

  defp credential_options(%{provider: _}), do: %{credentials: &Atanor.AwsCredentials.credentials/0}

  # The node registry: this node is found at its Erlang node name (`Atanor.Discovery`). Without an
  # advertised host (a pure load) there is no registry.
  defp registry(_v, nil), do: []

  defp registry(v, advertise) do
    [
      advertise: "#{@node_base}@#{advertise}",
      ttl_ms: v["ATANOR_REGISTRY_TTL_MS"] || @registry_ttl_ms,
      renew_ms: v["ATANOR_REGISTRY_RENEW_MS"] || @registry_renew_ms
    ] ++ if(v["ATANOR_GROUP"], do: [meta: %{"group" => v["ATANOR_GROUP"]}], else: [])
  end

  defp put_unless(opts, true, _key, _value), do: opts
  defp put_unless(opts, false, key, value), do: opts ++ [{key, value}]

  defp put_listener(opts, _name, nil, _port, nil, _extra), do: opts

  defp put_listener(opts, name, listen, port, token, extra) do
    {ip, port} = listen || {@any, port}
    extra = Enum.reject(extra, fn {_, value} -> is_nil(value) end)
    opts ++ [{name, [ip: ip, port: port] ++ if(token, do: [token: token], else: []) ++ extra}]
  end

  # A group with only the options that are set; no group when none is.
  defp put_group(opts, key, group) do
    case Enum.reject(group, fn {_, value} -> value in [nil, []] end) do
      [] -> opts
      group -> opts ++ [{key, group}]
    end
  end

  defp take_keys(v, keys) do
    for {key, name} <- keys, Map.has_key?(v, name), do: {key, v[name]}
  end

  defp effective(parsed, env) do
    set =
      for {name, type, _} <- @keys, text = shown(name, type, parsed, env), do: {name, text}

    Enum.reject(set ++ [{@config_var, env[@config_var]}], fn {_, text} -> is_nil(blank(text)) end)
  end

  defp shown(name, type, parsed, _env) when type in [:secret, :token], do: if(Map.has_key?(parsed, name), do: @mask)
  defp shown(name, :boot, _parsed, env), do: blank(env[name])

  defp shown(name, :url, parsed, _env),
    do: with({bucket, prefix} <- parsed[name], do: Path.join("s3://" <> bucket, prefix))

  defp shown(name, :grants, parsed, _env) do
    with %{} = grants <- parsed[name],
         do: grants |> Enum.sort() |> Enum.map_join(";", fn {key, items} -> key <> "=" <> Enum.join(items, ",") end)
  end

  defp shown(name, :listen, parsed, _env), do: with({ip, port} <- parsed[name], do: "#{:inet.ntoa(ip)}:#{port}")

  defp shown(name, :origins, parsed, _env),
    do: with(origins when origins != nil <- parsed[name], do: Enum.join(origins, ","))

  defp shown(name, _type, parsed, _env), do: with(value when value != nil <- parsed[name], do: to_string(value))

  defp blank(nil), do: nil
  defp blank(text), do: if(String.trim(text) == "", do: nil, else: text)
end
