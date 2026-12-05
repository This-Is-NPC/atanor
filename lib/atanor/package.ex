defmodule Atanor.Package do
  @moduledoc """
  A deployable package (design §5): the bytes of a deterministic archive, and
  what they hold once parsed and validated.

  The archive is `"ATANORPKG1\\n"` followed by entries in name order, each
  `<<name_size::16, name, data_size::64, data>>`. It has no timestamps, modes
  or owners, so the same inputs give the same bytes. Entries:

    * `atanor.json` - the canonical manifest JSON;
    * `module.md5` - native only: the MD5 (hex) of the worker module's object
      code;
    * the file the manifest names as `component` - WASM only.

  The package id is the SHA-256 (hex) of the bytes.
  """

  alias Atanor.Manifest

  @enforce_keys [:id, :bytes, :manifest]
  defstruct [:id, :bytes, :manifest, :md5, :component]

  @type t :: %__MODULE__{
          id: String.t(),
          bytes: binary,
          manifest: Manifest.t(),
          md5: String.t() | nil,
          component: binary | nil
        }
  @type code :: {:native, md5 :: binary} | {:wasm, component :: binary}

  @limits %{max_manifest_bytes: 262_144, max_component_bytes: 8_388_608}
  @max_symlink_hops 40
  @magic "ATANORPKG1\n"
  @manifest_file "atanor.json"
  @md5_file "module.md5"
  @md5 ~r/\A[0-9a-f]{32}\z/

  @doc """
  Builds the package of a manifest map. `code` is the MD5 of the native
  module (raw or hex) or the component bytes. External `.sql` migration file
  references must be resolved first (see `from_project/3`).
  """
  @spec build(map, code) :: {:ok, t} | {:error, term}
  def build(manifest_map, code), do: build_with_limits(manifest_map, code, [])

  defp build_with_limits(manifest_map, code, parse_opts) do
    with {:ok, manifest} <- Manifest.parse(manifest_map),
         :ok <- ensure_resolved(manifest),
         {:ok, entries} <- entries(manifest, code) do
      bytes = [@magic | for({name, data} <- Enum.sort(entries), do: entry(name, data))] |> IO.iodata_to_binary()
      parse(bytes, parse_opts)
    end
  end

  @doc """
  Builds the package of a manifest map from the project that holds its code:
  the native module, or the `component` file inside `dir`, and any external
  `.sql` migration files referenced in `bindings.cells.<ns>.migrations`.

  External `.sql` files are resolved relative to `dir`, validated against
  path traversal and symlinks escaping `dir`, bounded by `:max_manifest_bytes`,
  and inlined deterministically into the package's canonical `atanor.json`.

  The module is the loaded one, or with the `:ebin` option (a list of
  directories) the `<module>.beam` file found in the first directory that has
  it, which is how the `atanor` command builds without loading the project.
  """
  @spec from_project(map, Path.t(), keyword) :: {:ok, t} | {:error, term}
  def from_project(manifest_map, dir \\ ".", opts \\ []) do
    max_manifest_bytes = Keyword.get(opts, :max_manifest_bytes, @limits.max_manifest_bytes)
    parse_opts = if Keyword.has_key?(opts, :max_manifest_bytes), do: [max_manifest_bytes: max_manifest_bytes], else: []

    with {:ok, manifest} <- Manifest.parse(manifest_map),
         {:ok, resolved} <- resolve_migrations(manifest, dir, max_manifest_bytes),
         {:ok, code} <- project_code(resolved, dir, opts[:ebin]) do
      build_with_limits(Manifest.to_map(resolved), code, parse_opts)
    end
  end

  @doc "The default size limits of a package, as the instance's `:package` option."
  @spec limits() :: %{max_manifest_bytes: pos_integer, max_component_bytes: pos_integer}
  def limits, do: @limits

  @doc """
  Parses and validates package bytes; the id is computed from them. The
  limits `:max_manifest_bytes` (256 KiB) and `:max_component_bytes` (8 MiB),
  given as a keyword list or a map (the instance's `:package` option), bound the entries before they are decoded or compiled.
  """
  @spec parse(binary, keyword | map) :: {:ok, t} | {:error, {:invalid_package, term}}
  def parse(bytes, opts \\ [])

  def parse(bytes, opts) when is_binary(bytes) do
    limits = Map.merge(@limits, Map.new(opts))

    with {:ok, entries} <- decode(bytes),
         {:ok, manifest} <- parse_manifest(entries, limits.max_manifest_bytes),
         {:ok, md5, component} <- code(manifest, entries),
         :ok <- check_size(component || "", :component_too_large, limits.max_component_bytes) do
      {:ok, build_package(bytes, manifest, md5, component)}
    end
  end

  def parse(_, _opts), do: invalid(:not_binary)

  defp parse_manifest(entries, max_bytes) do
    with {:ok, json} <- fetch(entries, @manifest_file),
         :ok <- check_size(json, :manifest_too_large, max_bytes),
         {:ok, map} <- decode_json(json) do
      manifest(map, json)
    end
  end

  defp build_package(bytes, manifest, md5, component) do
    %__MODULE__{
      id: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower),
      bytes: bytes,
      manifest: manifest,
      md5: md5,
      component: component
    }
  end

  defp check_size(data, reason, max),
    do: if(byte_size(data) <= max, do: :ok, else: invalid({reason, byte_size(data)}))

  defp ensure_resolved(manifest) do
    case Manifest.first_migration_file(manifest) do
      nil -> :ok
      path -> {:error, {:unresolved_migration_file, path}}
    end
  end

  defp resolve_migrations(%Manifest{} = manifest, dir, max_manifest_bytes) do
    case Manifest.first_migration_file(manifest) do
      nil ->
        {:ok, manifest}

      first_path ->
        with {:ok, root} <- canonical_root(dir, first_path),
             {:ok, cells, _used} <- resolve_cells(manifest.cells, root, max_manifest_bytes) do
          {:ok, %{manifest | cells: cells}}
        end
    end
  end

  defp canonical_root(dir, first_path) do
    with {:ok, resolved} <- resolve_existing_path(Path.expand(dir)),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(resolved) do
      {:ok, resolved}
    else
      {:ok, _non_dir} -> {:error, {:migration_unreadable, first_path, :enotdir}}
      {:error, reason} -> {:error, {:migration_unreadable, first_path, reason}}
    end
  end

  defp resolve_cells(cells, root, max_bytes) do
    cells
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}, 0}, fn {ns, migrations}, {:ok, acc, used} ->
      case resolve_namespace_migrations(migrations, root, max_bytes, used) do
        {:ok, resolved, used} -> {:cont, {:ok, Map.put(acc, ns, resolved), used}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp resolve_namespace_migrations(migrations, root, max_bytes, used) do
    migrations
    |> Enum.reduce_while({:ok, [], used}, fn {version, statements}, {:ok, acc, used} ->
      case resolve_statements(statements, root, max_bytes, used) do
        {:ok, resolved, used} -> {:cont, {:ok, [{version, resolved} | acc], used}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc, used} -> {:ok, Enum.reverse(acc), used}
      error -> error
    end
  end

  defp resolve_statements(statements, root, max_bytes, used) do
    statements
    |> Enum.reduce_while({:ok, [], used}, fn stmt, {:ok, acc, used} ->
      case resolve_statement(stmt, root, max_bytes, used) do
        {:ok, sql, used} -> {:cont, {:ok, [sql | acc], used}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc, used} -> {:ok, Enum.reverse(acc), used}
      error -> error
    end
  end

  defp resolve_statement(sql, _root, _max_bytes, used) when is_binary(sql), do: {:ok, sql, used}

  defp resolve_statement({:file, rel_path}, root, max_bytes, used) do
    with {:ok, resolved} <- resolve_within_root(root, rel_path),
         {:ok, size} <- regular_file_size(resolved, rel_path),
         :ok <- check_migration_budget(used + size, max_bytes),
         {:ok, sql} <- read_migration_file(resolved, rel_path) do
      {:ok, sql, used + byte_size(sql)}
    end
  end

  defp regular_file_size(path, rel_path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _other} -> {:error, {:migration_unreadable, rel_path, :not_a_regular_file}}
      {:error, reason} -> {:error, {:migration_unreadable, rel_path, reason}}
    end
  end

  defp check_migration_budget(total, max_bytes) do
    if total <= max_bytes, do: :ok, else: invalid({:manifest_too_large, total})
  end

  defp read_migration_file(path, rel_path) do
    case File.read(path) do
      {:ok, sql} -> validate_migration_sql(sql, rel_path)
      {:error, reason} -> {:error, {:migration_unreadable, rel_path, reason}}
    end
  end

  defp validate_migration_sql(sql, rel_path) do
    cond do
      not String.valid?(sql) -> {:error, {:invalid_migration_file, rel_path, :invalid_utf8}}
      String.trim(sql) == "" -> {:error, {:invalid_migration_file, rel_path, :empty}}
      true -> {:ok, sql}
    end
  end

  defp resolve_within_root(root, rel_path) do
    case walk_within_root(root, String.split(rel_path, "/"), root, @max_symlink_hops) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, :outside_root} -> {:error, {:migration_path_outside_root, rel_path}}
      {:error, reason} -> {:error, {:migration_unreadable, rel_path, reason}}
    end
  end

  defp resolve_existing_path(path), do: resolve_path(path, @max_symlink_hops)

  defp resolve_path(_path, 0), do: {:error, :eloop}

  defp resolve_path(path, hops) do
    [root | rest] = Path.split(path)
    walk_path(root, rest, hops)
  end

  defp walk_path(current, [], _hops) do
    case :file.read_link_info(current) do
      {:ok, _} -> {:ok, current}
      {:error, reason} -> {:error, reason}
    end
  end

  defp walk_path(current, [seg | rest], hops) do
    next = Path.join(current, seg)

    case :file.read_link_info(next) do
      {:ok, {:file_info, _size, :symlink, _, _, _, _, _, _, _, _, _, _, _}} ->
        follow_link(current, next, rest, hops)

      {:ok, _info} ->
        walk_path(next, rest, hops)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_link(current, next, rest, hops) do
    case :file.read_link(next) do
      {:ok, target} ->
        expanded = target |> List.to_string() |> Path.expand(current)
        rejoined = Enum.reduce(rest, expanded, &Path.join(&2, &1))
        resolve_path(rejoined, hops - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp walk_within_root(_current, _segments, _root, 0), do: {:error, :eloop}

  defp walk_within_root(current, [], root, _hops) do
    if within_root?(current, root), do: {:ok, current}, else: {:error, :outside_root}
  end

  defp walk_within_root(current, [seg | rest], root, hops) do
    next = Path.join(current, seg)

    case :file.read_link_info(next) do
      {:ok, {:file_info, _size, :symlink, _, _, _, _, _, _, _, _, _, _, _}} ->
        follow_link_within_root(current, next, rest, root, hops)

      {:ok, _info} ->
        walk_within_root(next, rest, root, hops)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_link_within_root(current, next, rest, root, hops) do
    case :file.read_link(next) do
      {:ok, target} ->
        expanded = target |> List.to_string() |> Path.expand(current)
        rejoined = Enum.reduce(rest, expanded, &Path.join(&2, &1))

        if within_root?(rejoined, root) do
          rel = Path.relative_to(rejoined, root)
          walk_within_root(root, String.split(rel, "/"), root, hops - 1)
        else
          {:error, :outside_root}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp within_root?(path, "/"), do: String.starts_with?(path, "/")
  defp within_root?(path, root), do: String.starts_with?(path, root <> "/")

  defp project_code(%Manifest{kind: :native, module: module}, _dir, nil) do
    with {:ok, loaded} <- load_module(module), do: {:ok, {:native, loaded.module_info(:md5)}}
  end

  defp project_code(%Manifest{kind: :native, module: module}, _dir, ebin) do
    beam = module <> ".beam"

    case Enum.find(ebin, &File.regular?(Path.join(&1, beam))) do
      nil ->
        {:error, {:beam_not_found, module, ebin}}

      path ->
        file = Path.join(path, beam)

        case :beam_lib.md5(String.to_charlist(file)) do
          {:ok, {_module, md5}} -> {:ok, {:native, md5}}
          {:error, _, reason} -> {:error, {:beam_unreadable, file, reason}}
        end
    end
  end

  defp project_code(%Manifest{kind: :wasm, component: component}, dir, _ebin) do
    case File.read(Path.join(dir, component)) do
      {:ok, bytes} -> {:ok, {:wasm, bytes}}
      {:error, reason} -> {:error, {:component_unreadable, component, reason}}
    end
  end

  @doc """
  The loaded module named `name`, a native manifest's `module`, loaded from the
  code path if needed (a node in interactive mode loads modules on demand). The
  name comes from a package, so an atom is created for it only when the name is
  a valid module name and `<name>.beam` is on the code path: the atoms are
  bounded by the files the node has. `{:error, {:module_not_loaded, name}}`
  otherwise.
  """
  @spec load_module(String.t()) :: {:ok, module} | {:error, {:module_not_loaded, String.t()}}
  def load_module(name) when is_binary(name) do
    with {:ok, module} <- module_atom(name), true <- Code.ensure_loaded?(module) do
      {:ok, module}
    else
      _ -> {:error, {:module_not_loaded, name}}
    end
  end

  defp module_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError ->
      if Manifest.module_name?(name) and :code.where_is_file(String.to_charlist(name <> ".beam")) != :non_existing,
        do: {:ok, String.to_atom(name)},
        else: :error
  end

  defp entries(%Manifest{kind: :native} = m, {:native, md5}) do
    md5 = if byte_size(md5) == 16, do: Base.encode16(md5, case: :lower), else: md5
    {:ok, [{@manifest_file, Manifest.canonical_json(m)}, {@md5_file, md5}]}
  end

  defp entries(%Manifest{kind: :wasm} = m, {:wasm, bytes}),
    do: {:ok, [{@manifest_file, Manifest.canonical_json(m)}, {m.component, bytes}]}

  defp entries(%Manifest{kind: kind}, _), do: {:error, {:code_does_not_match_kind, kind}}

  defp entry(name, data), do: [<<byte_size(name)::16>>, name, <<byte_size(data)::64>>, data]

  defp decode(@magic <> rest), do: decode(rest, [], nil)
  defp decode(_), do: invalid(:bad_magic)

  defp decode(<<>>, acc, _last), do: {:ok, Map.new(acc)}

  defp decode(<<n::16, name::binary-size(n), size::64, data::binary-size(size), rest::binary>>, acc, last) do
    if last == nil or name > last,
      do: decode(rest, [{name, data} | acc], name),
      else: invalid({:entries_not_sorted, name})
  end

  defp decode(_, _, _), do: invalid(:truncated)

  defp fetch(entries, name) do
    case entries do
      %{^name => data} -> {:ok, data}
      _ -> invalid({:missing_entry, name})
    end
  end

  defp decode_json(json) do
    case Jason.decode(json) do
      {:ok, map} -> {:ok, map}
      {:error, _} -> invalid(:manifest_not_json)
    end
  end

  # Only the canonical form is accepted, so one package has one set of bytes.
  # A packaged manifest must not carry unresolved migration file references.
  defp manifest(map, json) do
    with {:ok, manifest} <- parse_manifest_map(map),
         :ok <- check_resolved(manifest) do
      if Manifest.canonical_json(manifest) == json, do: {:ok, manifest}, else: invalid(:manifest_not_canonical)
    end
  end

  defp parse_manifest_map(map) do
    case Manifest.parse(map) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, error} -> invalid(error)
    end
  end

  defp check_resolved(manifest) do
    case Manifest.first_migration_file(manifest) do
      nil -> :ok
      path -> invalid({:unresolved_migration_file, path})
    end
  end

  defp code(%Manifest{kind: :native}, entries) do
    with {:ok, md5} <- fetch(entries, @md5_file),
         :ok <- check(Regex.match?(@md5, md5), :bad_md5),
         :ok <- extra(entries, [@manifest_file, @md5_file]),
         do: {:ok, md5, nil}
  end

  defp code(%Manifest{kind: :wasm, component: name}, entries) do
    with :ok <- check(name not in [@manifest_file, @md5_file], {:reserved_component_name, name}),
         {:ok, component} <- fetch(entries, name),
         :ok <- extra(entries, [@manifest_file, name]),
         do: {:ok, nil, component}
  end

  defp extra(entries, allowed) do
    case Map.keys(entries) -- allowed do
      [] -> :ok
      [name | _] -> invalid({:unexpected_entry, name})
    end
  end

  defp check(true, _), do: :ok
  defp check(false, reason), do: invalid(reason)

  defp invalid(reason), do: {:error, {:invalid_package, reason}}
end
