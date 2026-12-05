defmodule Atanor.Manifest do
  @moduledoc """
  The manifest of a worker (design §3): the JSON of `atanor.json` as a map
  with string keys, parsed and validated into a struct.

  This is the only module that knows the manifest's keys and shape.

  `parse/1` returns `{:error, {:invalid_manifest, path, reason}}` for the
  first invalid input, where `path` lists the keys and indexes leading to it.
  `format_error/1` renders it. Unknown keys are errors, so a typo is never
  silently ignored.

  `parse/1` accepts `"kind": "wasm"` with a `component` (design §3.2).

  `"manifest_version": 1` is required (design §3).

  A cell binding is `{"migrations": [...], "partitions": n}`; `partitions`
  (an integer from 2 to `Atanor.Partition.max_partitions/0`) makes the
  namespace partitioned (design §4.2) and is kept in `partitions`.
  """

  alias Atanor.{Cell, Partition}

  @type migration_statement :: String.t() | {:file, String.t()}
  @type migration :: {pos_integer, [migration_statement]}
  @type route ::
          {:http, host :: String.t(), path :: String.t()}
          | {:tcp, listener :: String.t(), protocol :: :thousand_island | :ranch}
  @type allow :: {scheme :: String.t() | nil, host :: String.t(), port :: :inet.port_number() | nil}
  @type extractor ::
          {:path_segment, non_neg_integer}
          | {:query, String.t()}
          | {:header, String.t()}
          | {:static, String.t()}
  @type route_consistency ::
          :strong
          | {:bounded, pos_integer}
          | {:bounded, pos_integer, [String.t()]}
  @type declarative_route_key :: %{
          namespace: String.t(),
          from: extractor,
          partition_from: extractor | nil,
          consistency: route_consistency
        }
  @type route_key ::
          {:declarative, declarative_route_key}
          | {:wasm, %{optional(:timeout_ms | :cpu_ms | :fuel) => pos_integer}}
          | nil
  @type t :: %__MODULE__{
          name: String.t(),
          kind: :native | :wasm,
          module: String.t() | nil,
          component: String.t() | nil,
          cells: %{String.t() => [migration]},
          partitions: %{String.t() => pos_integer},
          secrets: [String.t()],
          http_allow: [allow],
          workers: [String.t()],
          callable_by: [String.t()],
          alarms: boolean,
          sockets: boolean,
          jobs: boolean,
          feed: boolean,
          routes: [route],
          route_key: route_key,
          limits: %{optional(atom) => pos_integer}
        }

  defstruct [
    :name,
    :kind,
    :module,
    :component,
    cells: %{},
    partitions: %{},
    secrets: [],
    http_allow: [],
    workers: [],
    callable_by: [],
    alarms: false,
    sockets: false,
    jobs: false,
    feed: false,
    routes: [],
    route_key: nil,
    limits: %{}
  ]

  @version 1
  @name ~r/\A[a-z0-9_-]+\z/
  @component ~r/\A(?!\.\.?\z)[A-Za-z0-9._-]+\z/
  @allow ~r/\A(?:(?<scheme>https?):\/\/)?(?<wildcard>\*\.)?(?<host>[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*)(?::(?<port>[0-9]{1,5}))?\z/
  @default_ports %{"http" => 80, "https" => 443}
  @host ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/
  @secret ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @module ~r/\AElixir(\.[A-Z][A-Za-z0-9_]*)+\z/
  # The longest atom the VM accepts.
  @max_module_bytes 255
  @path ~r/\A\/[^\s?#]*\z/
  @header_name ~r/\A[a-z0-9-]+\z/
  @http_method ~r/\A[A-Z]+\z/
  @limits %{"timeout_ms" => :timeout_ms, "memory_bytes" => :memory_bytes, "fuel" => :fuel, "cpu_ms" => :cpu_ms}
  @route_key_limits %{"timeout_ms" => :timeout_ms, "cpu_ms" => :cpu_ms, "fuel" => :fuel}

  @doc "Whether `value` is a valid worker name (`[a-z0-9_-]+`)."
  @spec worker_name?(term) :: boolean
  def worker_name?(value), do: is_binary(value) and Regex.match?(@name, value)

  @doc "Whether `value` is the name of a native worker module, such as `\"Elixir.MyApp.Worker\"`."
  @spec module_name?(term) :: boolean
  def module_name?(value),
    do: is_binary(value) and byte_size(value) <= @max_module_bytes and Regex.match?(@module, value)

  @doc "Whether `manifest` claims any TCP listener route."
  @spec tcp_routes?(t) :: boolean
  def tcp_routes?(%__MODULE__{routes: routes}), do: Enum.any?(routes, &match?({:tcp, _, _}, &1))

  @doc "Whether `manifest` claims any Ranch TCP listener route."
  @spec ranch_routes?(t) :: boolean
  def ranch_routes?(%__MODULE__{routes: routes}), do: Enum.any?(routes, &match?({:tcp, _, :ranch}, &1))

  @doc "Parses and validates a manifest map."
  @spec parse(term) :: {:ok, t} | {:error, {:invalid_manifest, [String.t() | non_neg_integer], term}}
  def parse(map) when is_map(map) do
    with :ok <-
           keys(map, ~w(manifest_version name kind module component bindings callable_by routes route_key limits), []),
         {:ok, header} <- parse_header(map),
         {:ok, bindings} <- bindings(Map.get(map, "bindings", %{}), ["bindings"]),
         {:ok, extra} <- parse_extra(map, header, bindings) do
      {:ok, struct!(__MODULE__, header ++ bindings ++ extra)}
    end
  end

  def parse(_), do: error([], :not_a_map)

  defp parse_header(map) do
    with {:ok, _} <- required(map, "manifest_version", [], &version/2),
         {:ok, name} <- required(map, "name", [], &name/2),
         {:ok, kind} <- required(map, "kind", [], &kind/2),
         {:ok, module, component} <- code(map, kind) do
      {:ok, [name: name, kind: kind, module: module, component: component]}
    end
  end

  defp parse_extra(map, header, bindings) do
    with {:ok, callable_by} <-
           optional(map, "callable_by", [], [], &list(&1, &2, @name, "a list of worker names")),
         {:ok, routes} <- optional(map, "routes", [], [], &routes/2),
         {:ok, route_key} <- optional(map, "route_key", nil, [], &route_key(&1, &2, header, bindings)),
         {:ok, limits} <- optional(map, "limits", %{}, [], &limits/2) do
      {:ok, [callable_by: callable_by, routes: routes, route_key: route_key, limits: limits]}
    end
  end

  @doc "Reads and validates a manifest file; returns the map, or a message that names the file."
  @spec read_file(Path.t()) :: {:ok, map} | {:error, String.t()}
  def read_file(path) do
    with {:ok, json} <- File.read(path),
         {:ok, map} <- Jason.decode(json),
         {:ok, _} <- parse(map) do
      {:ok, map}
    else
      {:error, {:invalid_manifest, _, _} = error} -> {:error, "#{path}: " <> format_error(error)}
      {:error, %Jason.DecodeError{}} -> {:error, "#{path}: not valid JSON"}
      {:error, reason} -> {:error, "cannot read manifest #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc "The normalized manifest as a JSON-friendly map: `parse(to_map(m)) == {:ok, m}`."
  @spec to_map(t) :: map
  def to_map(%__MODULE__{} = m) do
    code = if m.kind == :native, do: %{"module" => m.module}, else: %{"component" => m.component}
    # Left out when empty/default, so a manifest without them keeps its canonical form and package id.
    callers = if m.callable_by == [], do: %{}, else: %{"callable_by" => m.callable_by}
    route_key = if is_nil(m.route_key), do: %{}, else: %{"route_key" => route_key_to_map(m.route_key)}

    code
    |> Map.merge(callers)
    |> Map.merge(route_key)
    |> Map.merge(%{
      "manifest_version" => @version,
      "name" => m.name,
      "kind" => Atom.to_string(m.kind),
      "bindings" => bindings_to_map(m),
      "routes" => Enum.map(m.routes, &route_map/1),
      "limits" => Map.new(m.limits, fn {k, v} -> {Atom.to_string(k), v} end)
    })
  end

  defp bindings_to_map(%__MODULE__{} = m) do
    base = %{
      "cells" => Map.new(m.cells, fn {ns, migs} -> {ns, cell_map(migs, m.partitions[ns])} end),
      "secrets" => m.secrets,
      "http" => %{"allow" => Enum.map(m.http_allow, &allow_string/1)},
      "workers" => m.workers,
      "alarms" => m.alarms,
      "sockets" => m.sockets,
      "jobs" => m.jobs
    }

    if m.feed, do: Map.put(base, "feed", true), else: base
  end

  @doc "The canonical manifest as JSON with sorted keys, the same for equal manifests."
  @spec canonical_json(t) :: binary
  def canonical_json(%__MODULE__{} = m), do: m |> to_map() |> sorted() |> Jason.encode!()

  @doc false
  @spec first_migration_file(t) :: String.t() | nil
  def first_migration_file(%__MODULE__{cells: cells}) do
    cells
    |> Enum.flat_map(fn {_ns, migrations} -> migrations end)
    |> Enum.flat_map(fn {_version, statements} -> statements end)
    |> Enum.find_value(fn
      {:file, path} -> path
      _ -> nil
    end)
  end

  @doc "Renders an error returned by `parse/1`."
  @spec format_error({:invalid_manifest, list, term}) :: String.t()
  def format_error({:invalid_manifest, path, reason}) do
    where = if path == [], do: "manifest", else: Enum.join(path, ".")
    "invalid manifest at #{where}: #{reason(reason)}"
  end

  defp reason(:not_a_map), do: "must be an object"
  defp reason(:required), do: "is required"
  defp reason({:unknown_key, key}), do: "unknown key #{inspect(key)}"
  defp reason({:expected, what}), do: "must be #{what}"
  defp reason(other), do: inspect(other)

  defp cell_map(migrations, nil) do
    %{
      "migrations" =>
        Enum.map(migrations, fn {version, statements} ->
          [version, Enum.map(statements, &statement_to_map/1)]
        end)
    }
  end

  defp cell_map(migrations, n), do: migrations |> cell_map(nil) |> Map.put("partitions", n)

  defp statement_to_map({:file, path}), do: %{"file" => path}
  defp statement_to_map(sql) when is_binary(sql), do: sql

  defp route_map({:http, host, path}), do: %{"http" => %{"host" => host, "path" => path}}
  defp route_map({:tcp, listener, :thousand_island}), do: %{"tcp" => %{"listener" => listener}}
  defp route_map({:tcp, listener, :ranch}), do: %{"tcp" => %{"listener" => listener, "protocol" => "ranch"}}

  defp route_key_to_map({:wasm, limits}) when map_size(limits) == 0, do: "wasm"

  defp route_key_to_map({:wasm, limits}) do
    limits
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> Map.put("wasm", true)
  end

  defp route_key_to_map({:declarative, spec}) do
    base = %{"namespace" => spec.namespace, "from" => extractor_to_map(spec.from)}

    base =
      if spec.partition_from,
        do: Map.put(base, "partition_from", extractor_to_map(spec.partition_from)),
        else: base

    case spec.consistency do
      :strong -> base
      {:bounded, ms} -> Map.put(base, "consistency", %{"bounded_ms" => ms})
      {:bounded, ms, methods} -> Map.put(base, "consistency", %{"bounded_ms" => ms, "methods" => methods})
    end
  end

  defp extractor_to_map({:path_segment, index}), do: %{"path_segment" => index}
  defp extractor_to_map({:query, name}), do: %{"query" => name}
  defp extractor_to_map({:header, name}), do: %{"header" => name}
  defp extractor_to_map({:static, value}), do: %{"static" => value}

  defp allow_string({scheme, host, port}),
    do: if(scheme, do: scheme <> "://", else: "") <> host <> if(port, do: ":#{port}", else: "")

  defp sorted(map) when is_map(map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> {k, sorted(v)} end) |> Jason.OrderedObject.new()

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  defp error(path, reason), do: {:error, {:invalid_manifest, path, reason}}
  defp expected(path, what), do: error(path, {:expected, what})

  defp keys(map, allowed, path) do
    case Enum.find(Map.keys(map), &(&1 not in allowed)) do
      nil -> :ok
      key -> error(path, {:unknown_key, key})
    end
  end

  defp required(map, key, path, parse) do
    case map do
      %{^key => value} -> parse.(value, path ++ [key])
      _ -> error(path ++ [key], :required)
    end
  end

  defp optional(map, key, default, path, parse) do
    case map do
      %{^key => value} -> parse.(value, path ++ [key])
      _ -> {:ok, default}
    end
  end

  defp version(@version, _), do: {:ok, @version}
  defp version(_, path), do: expected(path, "the integer #{@version}")

  defp name(value, path) do
    if is_binary(value) and Regex.match?(@name, value),
      do: {:ok, value},
      else: expected(path, "a string matching [a-z0-9_-]+")
  end

  defp kind("native", _), do: {:ok, :native}
  defp kind("wasm", _), do: {:ok, :wasm}
  defp kind(_, path), do: expected(path, ~s("native" or "wasm"))

  defp code(map, :native) do
    with {:ok, module} <- required(map, "module", [], &module/2),
         do:
           if(is_map_key(map, "component"),
             do: error(["component"], {:unknown_key, "component"}),
             else: {:ok, module, nil}
           )
  end

  defp code(map, :wasm) do
    with {:ok, component} <- required(map, "component", [], &component/2),
         do: if(is_map_key(map, "module"), do: error(["module"], {:unknown_key, "module"}), else: {:ok, nil, component})
  end

  defp module(value, path) do
    if module_name?(value),
      do: {:ok, value},
      else: expected(path, ~s(a module name like "Elixir.MyApp.Worker"))
  end

  defp component(value, path) do
    if is_binary(value) and Regex.match?(@component, value),
      do: {:ok, value},
      else: expected(path, "a file name like worker.wasm")
  end

  defp bindings(map, path) when is_map(map) do
    with :ok <- keys(map, ~w(cells secrets http workers alarms sockets jobs feed), path),
         {:ok, resources} <- resource_bindings(map, path),
         {:ok, flags} <- flag_bindings(map, path) do
      {:ok, resources ++ flags}
    end
  end

  defp bindings(_, path), do: expected(path, "an object")

  defp resource_bindings(map, path) do
    with {:ok, cell_opts} <- cell_bindings(map, path),
         {:ok, secrets} <- optional(map, "secrets", [], path, &list(&1, &2, @secret, "a list of names like API_TOKEN")),
         {:ok, allow} <- optional(map, "http", [], path, &http/2),
         {:ok, workers} <- optional(map, "workers", [], path, &list(&1, &2, @name, "a list of worker names")) do
      {:ok, cell_opts ++ [secrets: secrets, http_allow: allow, workers: workers]}
    end
  end

  defp cell_bindings(map, path) do
    with {:ok, cells} <- optional(map, "cells", %{}, path, &cells/2) do
      {:ok,
       [
         cells: Map.new(cells, fn {ns, {migrations, _}} -> {ns, migrations} end),
         partitions: for({ns, {_, n}} <- cells, n, into: %{}, do: {ns, n})
       ]}
    end
  end

  defp flag_bindings(map, path) do
    with {:ok, alarms} <- optional(map, "alarms", false, path, &boolean/2),
         {:ok, sockets} <- optional(map, "sockets", false, path, &boolean/2),
         {:ok, jobs} <- optional(map, "jobs", false, path, &boolean/2),
         {:ok, feed} <- optional(map, "feed", false, path, &boolean/2) do
      {:ok, [alarms: alarms, sockets: sockets, jobs: jobs, feed: feed]}
    end
  end

  defp boolean(value, _) when is_boolean(value), do: {:ok, value}
  defp boolean(_, path), do: expected(path, "true or false")

  defp list(values, path, regex, what) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.find(fn {v, _} -> not (is_binary(v) and Regex.match?(regex, v)) end)
    |> case do
      nil -> {:ok, values}
      {_, i} -> expected(path ++ [i], what)
    end
  end

  defp list(_, path, _, what), do: expected(path, what)

  defp http(%{} = map, path) do
    with :ok <- keys(map, ["allow"], path),
         do: optional(map, "allow", [], path, &allow/2)
  end

  defp http(_, path), do: expected(path, "an object")

  @allow_what "a list of host, host:port, scheme://host[:port] or *.domain entries, in lowercase"

  defp allow(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, i}, {:ok, acc} ->
      case allow_entry(entry) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        :error -> {:halt, expected(path ++ [i], @allow_what)}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp allow(_, path), do: expected(path, @allow_what)

  # A scheme without a port means the scheme's default port; a bare host
  # matches any scheme and port. A wildcard needs a domain below the TLD.
  defp allow_entry(entry) when is_binary(entry) do
    with %{"scheme" => scheme, "wildcard" => wildcard, "host" => host, "port" => port} <-
           Regex.named_captures(@allow, entry),
         true <- wildcard == "" or String.contains?(host, "."),
         {:ok, port} <- allow_port(scheme, port) do
      {:ok, {if(scheme == "", do: nil, else: scheme), wildcard <> host, port}}
    else
      _ -> :error
    end
  end

  defp allow_entry(_), do: :error

  defp allow_port("", ""), do: {:ok, nil}
  defp allow_port(scheme, ""), do: {:ok, Map.fetch!(@default_ports, scheme)}

  defp allow_port(_, port) do
    port = String.to_integer(port)
    if port in 1..65_535, do: {:ok, port}, else: :error
  end

  @doc """
  Whether `http.allow` permits a request to `scheme://host:port`. `host` must
  be lowercase. An entry `*.example.com` matches subdomains, never the bare
  domain.
  """
  @spec http_allowed?(t, String.t(), String.t(), :inet.port_number()) :: boolean
  def http_allowed?(%__MODULE__{http_allow: allow}, scheme, host, port) do
    Enum.any?(allow, fn {s, h, p} ->
      (is_nil(s) or s == scheme) and (is_nil(p) or p == port) and host_match?(h, host)
    end)
  end

  defp host_match?("*." <> domain, host), do: String.ends_with?(host, "." <> domain)
  defp host_match?(pattern, host), do: pattern == host

  @doc """
  Whether a route host `host` (exact, `*.domain` or `*`) falls under the
  operator pattern `pattern` (exact, `*.domain` for subdomains of `domain`, or
  `*` for every host, the catch-all route included).
  """
  @spec host_covered?(String.t(), String.t()) :: boolean
  def host_covered?("*", _host), do: true
  def host_covered?(pattern, host), do: pattern == host or host_match?(pattern, host)

  @doc """
  Whether the `http.allow` host `host` (exact or `*.domain`) stays inside the
  operator pattern `pattern` (exact, `*.domain` or `*`): a wildcard entry needs
  a wildcard pattern at least as wide.
  """
  @spec allow_covered?(String.t(), String.t()) :: boolean
  def allow_covered?("*", _host), do: true
  def allow_covered?(pattern, host) when pattern == host, do: true
  def allow_covered?("*." <> wide, "*." <> domain), do: String.ends_with?(domain, "." <> wide)
  def allow_covered?(_pattern, "*." <> _domain), do: false
  def allow_covered?(pattern, host), do: host_match?(pattern, host)

  defp cells(map, path) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {ns, spec}, {:ok, acc} ->
      case cell(ns, spec, path ++ [ns]) do
        {:ok, cell} -> {:cont, {:ok, Map.put(acc, ns, cell)}}
        error -> {:halt, error}
      end
    end)
  end

  defp cells(_, path), do: expected(path, "an object")

  defp cell(ns, %{} = spec, path) do
    with :ok <- Cell.validate_namespace(ns) |> namespace(path),
         :ok <- keys(spec, ["migrations", "partitions"], path),
         {:ok, migrations} <- optional(spec, "migrations", [], path, &migrations/2),
         {:ok, partitions} <- optional(spec, "partitions", nil, path, &partitions/2),
         do: {:ok, {migrations, partitions}}
  end

  defp cell(_, _, path), do: expected(path, "an object")

  defp partitions(n, path) do
    max = Partition.max_partitions()

    if is_integer(n) and n in 2..max//1,
      do: {:ok, n},
      else: expected(path, "an integer from 2 to #{max}")
  end

  defp namespace(:ok, _), do: :ok
  defp namespace({:error, _}, path), do: expected(path, "a namespace matching [a-z0-9_-]+")

  defp migrations(list, path) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {entry, version}, {:ok, acc} ->
      case migration(entry, version, path ++ [version - 1]) do
        {:ok, m} -> {:cont, {:ok, [m | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp migrations(_, path), do: expected(path, "a list of [version, sql] pairs")

  @migration_what ~s(a SQL statement, a {"file": "relative/path.sql"} reference, or a non-empty list of them)
  @migration_file_what "a relative .sql path without . or .. segments"

  defp migration([version, sql], version, path) do
    case statements(sql, path ++ [1]) do
      {:ok, statements} -> {:ok, {version, statements}}
      {:error, _} = error -> error
    end
  end

  defp migration([_, _], version, path),
    do: expected(path ++ [0], "version #{version} (versions are contiguous from 1)")

  defp migration(_, _, path), do: expected(path, "a [version, sql] pair")

  defp statements(sql, _path) when is_binary(sql) and sql != "", do: {:ok, [sql]}

  defp statements(%{} = ref, path) do
    with {:ok, file} <- migration_file_ref(ref, path), do: {:ok, [{:file, file}]}
  end

  defp statements([_ | _] = list, path) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      case statement_item(item, path, index) do
        {:ok, stmt} -> {:cont, {:ok, [stmt | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp statements(_, path), do: expected(path, @migration_what)

  defp statement_item(sql, _path, _index) when is_binary(sql) and sql != "", do: {:ok, sql}

  defp statement_item(%{} = ref, path, index) do
    with {:ok, file} <- migration_file_ref(ref, path ++ [index]), do: {:ok, {:file, file}}
  end

  defp statement_item(_, path, _index), do: expected(path, @migration_what)

  defp migration_file_ref(ref, path) do
    with :ok <- keys(ref, ["file"], path),
         do: required(ref, "file", path, &migration_file/2)
  end

  defp migration_file(value, path) do
    if migration_file_path?(value), do: {:ok, value}, else: expected(path, @migration_file_what)
  end

  defp migration_file_path?(value) when is_binary(value) and value != "" do
    not String.starts_with?(value, "/") and
      not String.contains?(value, ["\\", <<0>>]) and
      String.ends_with?(value, ".sql") and
      valid_migration_segments?(String.split(value, "/"))
  end

  defp migration_file_path?(_), do: false

  defp valid_migration_segments?(segments) do
    Enum.all?(segments, &(&1 not in ["", ".", ".."])) and List.last(segments) != ".sql"
  end

  defp routes(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, i}, {:ok, acc} ->
      case route(entry, path ++ [i]) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp routes(_, path), do: expected(path, "a list of routes")

  defp route(%{"http" => %{} = http} = route, path) when map_size(route) == 1 do
    path = path ++ ["http"]

    with :ok <- keys(http, ~w(host path), path),
         {:ok, host} <- required(http, "host", path, &route_host/2),
         {:ok, url_path} <- optional(http, "path", "/", path, &route_path/2),
         do: {:ok, {:http, host, url_path}}
  end

  defp route(%{"tcp" => %{} = tcp} = route, path) when map_size(route) == 1 do
    path = path ++ ["tcp"]

    with :ok <- keys(tcp, ["listener", "protocol"], path),
         {:ok, listener} <- required(tcp, "listener", path, &name/2),
         {:ok, protocol} <- optional(tcp, "protocol", :thousand_island, path, &route_protocol/2),
         do: {:ok, {:tcp, listener, protocol}}
  end

  defp route(_, path), do: expected(path, ~s(an object with one key, "http" or "tcp"))

  defp route_protocol("thousand_island", _path), do: {:ok, :thousand_island}
  defp route_protocol("ranch", _path), do: {:ok, :ranch}
  defp route_protocol(_, path), do: expected(path, ~s("thousand_island" or "ranch"))

  defp route_host(host, path),
    do: if(host_pattern?(host), do: {:ok, host}, else: expected(path, "a lowercase host name, *.host or *"))

  @doc "Whether `value` is a lowercase host name, `*.` and a host name, or `*` (every host)."
  @spec host_pattern?(term) :: boolean
  def host_pattern?("*"), do: true
  def host_pattern?("*." <> rest), do: Regex.match?(@host, rest)
  def host_pattern?(value), do: is_binary(value) and Regex.match?(@host, value)

  # A trailing slash is dropped, so "/api/" and "/api" are the same prefix.
  defp route_path(url, path) do
    if is_binary(url) and Regex.match?(@path, url),
      do: {:ok, if(String.trim_trailing(url, "/") == "", do: "/", else: String.trim_trailing(url, "/"))},
      else: expected(path, "a path starting with /")
  end

  defp limits(%{} = map, path) do
    with :ok <- keys(map, Map.keys(@limits), path) do
      Enum.reduce_while(map, {:ok, %{}}, &put_limit(&1, &2, path))
    end
  end

  defp limits(_, path), do: expected(path, "an object")

  defp put_limit({key, value}, {:ok, acc}, _path) when is_integer(value) and value > 0,
    do: {:cont, {:ok, Map.put(acc, Map.fetch!(@limits, key), value)}}

  defp put_limit({key, _value}, _acc, path), do: {:halt, expected(path ++ [key], "a positive integer")}

  defp route_key(value, path, header, bindings) do
    with :ok <- route_key_kind(header, path) do
      parse_route_key(value, path, bindings)
    end
  end

  defp route_key_kind(header, path) do
    if Keyword.fetch!(header, :kind) == :wasm, do: :ok, else: error(path, {:unknown_key, "route_key"})
  end

  defp parse_route_key("wasm", _path, _bindings), do: {:ok, {:wasm, %{}}}

  defp parse_route_key(%{"wasm" => true} = map, path, _bindings) do
    allowed = ["wasm" | Map.keys(@route_key_limits)]

    with :ok <- keys(map, allowed, path),
         {:ok, limits} <-
           map
           |> Map.delete("wasm")
           |> Enum.reduce_while({:ok, %{}}, &put_route_key_limit(&1, &2, path)) do
      {:ok, {:wasm, limits}}
    end
  end

  defp parse_route_key(%{"wasm" => _}, path, _bindings),
    do: expected(path ++ ["wasm"], "true")

  defp parse_route_key(%{} = map, path, bindings) do
    with :ok <- keys(map, ~w(namespace from partition_from consistency), path),
         {:ok, spec} <- parse_declarative_route_key(map, path, bindings) do
      {:ok, {:declarative, spec}}
    end
  end

  defp parse_route_key(_, path, _bindings),
    do: expected(path, ~s("wasm", {"wasm": true, ...}, or a declarative {"namespace", "from"} object))

  defp parse_declarative_route_key(map, path, bindings) do
    with {:ok, ns} <- required(map, "namespace", path, &route_key_namespace(&1, &2, bindings[:cells])),
         {:ok, from} <- required(map, "from", path, &extractor/2),
         {:ok, partition_from} <- optional(map, "partition_from", nil, path, &extractor/2),
         :ok <- validate_route_key_partition(ns, partition_from, bindings[:partitions], path),
         {:ok, consistency} <- optional(map, "consistency", :strong, path, &route_key_consistency/2) do
      {:ok, %{namespace: ns, from: from, partition_from: partition_from, consistency: consistency}}
    end
  end

  defp put_route_key_limit({key, value}, {:ok, acc}, _path) when is_integer(value) and value > 0,
    do: {:cont, {:ok, Map.put(acc, Map.fetch!(@route_key_limits, key), value)}}

  defp put_route_key_limit({key, _value}, _acc, path),
    do: {:halt, expected(path ++ [key], "a positive integer")}

  defp route_key_namespace(ns, path, cells) do
    if is_binary(ns) and is_map_key(cells, ns),
      do: {:ok, ns},
      else: expected(path, "a namespace granted in bindings.cells")
  end

  defp validate_route_key_partition(ns, nil, partitions, path) do
    if is_map_key(partitions, ns),
      do: error(path ++ ["partition_from"], :required),
      else: :ok
  end

  defp validate_route_key_partition(ns, _extractor, partitions, path) do
    if is_map_key(partitions, ns),
      do: :ok,
      else: expected(path ++ ["partition_from"], "omitted because namespace #{inspect(ns)} is not partitioned")
  end

  defp extractor(%{"path_segment" => index} = map, path) when map_size(map) == 1 do
    if is_integer(index) and index >= 0,
      do: {:ok, {:path_segment, index}},
      else: expected(path ++ ["path_segment"], "a non-negative integer")
  end

  defp extractor(%{"query" => name} = map, path) when map_size(map) == 1 do
    if is_binary(name) and name != "",
      do: {:ok, {:query, name}},
      else: expected(path ++ ["query"], "a non-empty query parameter name")
  end

  defp extractor(%{"header" => name} = map, path) when map_size(map) == 1 do
    if is_binary(name) and Regex.match?(@header_name, name),
      do: {:ok, {:header, name}},
      else: expected(path ++ ["header"], "a lowercase HTTP header name")
  end

  defp extractor(%{"static" => value} = map, path) when map_size(map) == 1 do
    if is_binary(value) and value != "",
      do: {:ok, {:static, value}},
      else: expected(path ++ ["static"], "a non-empty string")
  end

  defp extractor(_, path),
    do: expected(path, ~s(an object with one key: "path_segment", "query", "header" or "static"))

  defp route_key_consistency("strong", _path), do: {:ok, :strong}

  defp route_key_consistency(%{} = map, path) do
    with :ok <- keys(map, ~w(bounded_ms methods), path),
         {:ok, ms} <- required(map, "bounded_ms", path, &positive_integer/2),
         {:ok, methods} <- optional(map, "methods", nil, path, &non_empty_methods/2) do
      if methods, do: {:ok, {:bounded, ms, methods}}, else: {:ok, {:bounded, ms}}
    end
  end

  defp route_key_consistency(_, path),
    do: expected(path, ~s("strong" or {"bounded_ms": ms}))

  defp positive_integer(value, _path) when is_integer(value) and value > 0, do: {:ok, value}
  defp positive_integer(_, path), do: expected(path, "a positive integer")

  defp non_empty_methods([_ | _] = values, path),
    do: list(values, path, @http_method, "a non-empty list of uppercase HTTP methods")

  defp non_empty_methods(_, path),
    do: expected(path, "a non-empty list of uppercase HTTP methods")
end
