# Compiled only when the optional `:ecto` dependency (and therefore `Alambique.Ecto`) is present.
if Code.ensure_loaded?(Ecto) and Code.ensure_loaded?(Alambique.Ecto) do
  defmodule Atanor.Ecto do
    @moduledoc """
    Cell-scoped `Ecto` query and persistence API for native Atanor workers,
    backed by `Alambique.Ecto` and routed strictly through `Atanor.Env` and
    `Atanor.Cell`.

    Every call preserves Atanor's cell grant enforcement, bounded read-only
    enforcement, `Atanor.HotCells` read/write counting, `Atanor.Admission`
    deadlines and wake gates, and `Atanor.Takeover` recovery.

    This module compiles only when your project depends on `{:ecto, "~> 3.12"}`.
    Every read and write function accepts a `target` that is either:

      * `{env, address}` — an `Atanor.Env` and `{namespace, key}` address,
        routed through `Atanor.Env.query/5` or `Atanor.Env.execute/5`.
      * an `Alambique.Tx.t()` handle passed to `transaction/4` (or
        `Atanor.Env.transaction/4`) — runs inside the active SQLite transaction.

    `Atanor.Env` also exposes `all/4`, `one/4`, `get/5`, `insert/4`, `update/4`
    and `delete/4` shortcuts for `{env, address}` targets.
    """

    alias Alambique.Ecto.{Loader, SQL}
    alias Alambique.Tx
    alias Atanor.{Cell, Env}
    alias Ecto.Changeset

    @type target :: {Env.t(), Cell.address()} | Tx.t()

    @doc """
    Compiles `queryable` to parameterized SQLite SQL, executes it against
    `target` via `Atanor.Env.query/5` (or `Alambique.Tx`), and decodes the rows
    into schema structs or projected values.

    Options for `{env, address}` targets are those of `Atanor.Env.query/5`
    (`:consistency`, `:verify_lease`, `:timeout`).
    """
    @spec all(target, Ecto.Queryable.t(), keyword) :: {:ok, [term]} | {:error, term}
    def all(target, queryable, opts \\ [])

    def all({%Env{} = env, {_ns, _key} = address}, queryable, opts) do
      with :ok <- Env.check_cell(env, address, :read),
           {:ok, sql, params, projection} <- SQL.compile_select(queryable),
           {:ok, result} <- Env.query(env, address, sql, params, opts) do
        Loader.load_rows(result, projection)
      end
    end

    def all(tx, queryable, opts) when not is_tuple(tx), do: Alambique.Ecto.all(tx, queryable, opts)

    @doc """
    Runs `queryable` against `target` and returns `{:ok, row}` for one row,
    `{:ok, nil}` when no rows match, or `{:error, :multiple_results}` when more
    than one row matches.
    """
    @spec one(target, Ecto.Queryable.t(), keyword) :: {:ok, term} | {:error, term}
    def one(target, queryable, opts \\ [])

    def one({%Env{}, {_ns, _key}} = target, queryable, opts) do
      case all(target, queryable, opts) do
        {:ok, []} -> {:ok, nil}
        {:ok, [row]} -> {:ok, row}
        {:ok, [_ | _]} -> {:error, :multiple_results}
        {:error, _} = error -> error
      end
    end

    def one(tx, queryable, opts) when not is_tuple(tx), do: Alambique.Ecto.one(tx, queryable, opts)

    @doc """
    Fetches a single `schema` struct by primary key `id` from `target`.

    Returns `{:ok, struct}` when found, `{:ok, nil}` when absent, or
    `{:error, reason}`.
    """
    @spec get(target, module, term, keyword) :: {:ok, Ecto.Schema.t() | nil} | {:error, term}
    def get(target, schema, id, opts \\ [])

    def get({%Env{} = env, {_ns, _key} = address}, schema, id, opts) when is_atom(schema) do
      with :ok <- Env.check_cell(env, address, :read),
           {:ok, sql, params, fields} <- SQL.compile_get(schema, id),
           {:ok, %{rows: rows}} <- Env.query(env, address, sql, params, opts) do
        case rows do
          [] -> {:ok, nil}
          [row | _] -> Loader.load_schema(schema, fields, row)
        end
      end
    end

    def get(tx, schema, id, opts) when not is_tuple(tx) and is_atom(schema),
      do: Alambique.Ecto.get(tx, schema, id, opts)

    @doc """
    Inserts a schema struct or `Ecto.Changeset` into `target` via
    `Atanor.Env.execute/5` (or `Alambique.Tx`).

    Cell grant and write-mode checks run first; an invalid changeset returns
    `{:error, %{changeset | action: :insert}}` without touching the cell.
    """
    @spec insert(target, Ecto.Schema.t() | Changeset.t(), keyword) ::
            {:ok, Ecto.Schema.t()} | {:error, term}
    def insert(target, struct_or_changeset, opts \\ [])

    def insert({%Env{} = env, {_ns, _key} = address}, struct_or_changeset, opts) do
      with :ok <- Env.check_cell(env, address, :write) do
        do_insert(env, address, struct_or_changeset, opts)
      end
    end

    def insert(tx, struct_or_changeset, opts) when not is_tuple(tx),
      do: Alambique.Ecto.insert(tx, struct_or_changeset, opts)

    @doc """
    Updates a record in `target` from a validated `Ecto.Changeset` via
    `Atanor.Env.execute/5` (or `Alambique.Tx`).

    Cell grant and write-mode checks run first; an invalid changeset returns
    `{:error, %{changeset | action: :update}}` without touching the cell. When
    the changeset has no changes, the struct is returned as loaded without
    writing. Returns `{:error, :stale}` if no row matches the primary key.
    """
    @spec update(target, Changeset.t(), keyword) :: {:ok, Ecto.Schema.t()} | {:error, term}
    def update(target, changeset, opts \\ [])

    def update({%Env{} = env, {_ns, _key} = address}, changeset, opts) do
      with :ok <- Env.check_cell(env, address, :write) do
        do_update(env, address, changeset, opts)
      end
    end

    def update(tx, changeset, opts) when not is_tuple(tx),
      do: Alambique.Ecto.update(tx, changeset, opts)

    @doc """
    Deletes a schema struct or valid `Ecto.Changeset` from `target` by primary
    key via `Atanor.Env.execute/5` (or `Alambique.Tx`).

    Returns `{:ok, struct}` with `__meta__.state` set to `:deleted`,
    `{:error, :stale}` when no row matched the primary key, or
    `{:error, %{changeset | action: :delete}}` for an invalid changeset.
    """
    @spec delete(target, Ecto.Schema.t() | Changeset.t(), keyword) ::
            {:ok, Ecto.Schema.t()} | {:error, term}
    def delete(target, struct_or_changeset, opts \\ [])

    def delete({%Env{} = env, {_ns, _key} = address}, struct_or_changeset, opts) do
      with :ok <- Env.check_cell(env, address, :write) do
        do_delete(env, address, struct_or_changeset, opts)
      end
    end

    def delete(tx, struct_or_changeset, opts) when not is_tuple(tx),
      do: Alambique.Ecto.delete(tx, struct_or_changeset, opts)

    @doc """
    Runs `fun` inside one atomic SQLite transaction on `address` via
    `Atanor.Env.transaction/4`.

    Pass the `tx` handle given to `fun.(tx)` as `target` to `all/3`, `one/3`,
    `get/4`, `insert/3`, `update/3` and `delete/3`. Calling
    `Alambique.Tx.rollback/2` aborts the transaction and returns
    `{:error, reason}`.
    """
    @spec transaction(Env.t(), Cell.address(), (Tx.t() -> term), keyword) ::
            {:ok, term} | {:error, term}
    def transaction(%Env{} = env, {_ns, _key} = address, fun, opts \\ [])
        when is_function(fun, 1) do
      Env.transaction(env, address, fun, opts)
    end

    defp do_insert(_env, _address, %Changeset{valid?: false} = changeset, _opts) do
      {:error, %{changeset | action: :insert}}
    end

    defp do_insert(env, address, %Changeset{valid?: true} = changeset, opts) do
      schema = changeset.data.__struct__
      field_values = insert_field_values(schema, changeset)

      with {:ok, sql, params, fields} <- SQL.compile_insert(schema, field_values),
           {:ok, %{rows: rows}} <- Env.execute(env, address, sql, params, opts) do
        load_returning_row(schema, fields, rows, :no_results)
      end
    end

    defp do_insert(env, address, %{__struct__: _} = record, opts) do
      do_insert(env, address, Changeset.change(record), opts)
    end

    defp do_update(_env, _address, %Changeset{valid?: false} = changeset, _opts) do
      {:error, %{changeset | action: :update}}
    end

    defp do_update(env, address, %Changeset{valid?: true} = changeset, opts) do
      schema = changeset.data.__struct__

      with {:ok, pks} <- pk_values(schema, changeset.data) do
        apply_update(env, address, schema, changeset, pks, opts)
      end
    end

    defp apply_update(_env, _address, _schema, %Changeset{changes: changes, data: data}, _pks, _opts)
         when map_size(changes) == 0 do
      {:ok, Ecto.put_meta(data, state: :loaded)}
    end

    defp apply_update(env, address, schema, changeset, pks, opts) do
      changes = update_field_values(schema, changeset.changes)

      with {:ok, sql, params, fields} <- SQL.compile_update(schema, changes, pks),
           {:ok, %{rows: rows}} <- Env.execute(env, address, sql, params, opts) do
        load_returning_row(schema, fields, rows, :stale)
      end
    end

    defp do_delete(_env, _address, %Changeset{valid?: false} = changeset, _opts) do
      {:error, %{changeset | action: :delete}}
    end

    defp do_delete(env, address, %Changeset{valid?: true, data: record}, opts) do
      do_delete(env, address, record, opts)
    end

    defp do_delete(env, address, %{__struct__: schema} = record, opts) do
      with {:ok, pks} <- pk_values(schema, record),
           {:ok, sql, params} <- SQL.compile_delete(schema, pks),
           {:ok, result} <- Env.execute(env, address, sql, params, opts) do
        case result.rows do
          [] -> {:error, :stale}
          [_ | _] -> {:ok, Ecto.put_meta(record, state: :deleted)}
        end
      end
    end

    defp load_returning_row(schema, fields, [row], _empty_reason),
      do: Loader.load_schema(schema, fields, row)

    defp load_returning_row(_schema, _fields, [], empty_reason),
      do: {:error, empty_reason}

    defp load_returning_row(_schema, _fields, [_ | _], _empty_reason),
      do: {:error, :multiple_results}

    defp insert_field_values(schema, changeset) do
      applied = Changeset.apply_changes(changeset)
      generated = autogenerate_values(schema, applied)
      merged = Map.merge(applied, generated)
      autogen_int_pk = autogen_integer_pk(schema)

      for field <- schema.__schema__(:fields),
          val = Map.get(merged, field),
          include_insert_field?(field, val, autogen_int_pk, changeset.changes, generated) do
        {field, val}
      end
    end

    defp include_insert_field?(field, nil, field, _changes, _generated), do: false

    defp include_insert_field?(field, val, _autogen_pk, changes, generated) do
      not is_nil(val) or Map.has_key?(changes, field) or Map.has_key?(generated, field)
    end

    defp autogen_integer_pk(schema) do
      case schema.__schema__(:autogenerate_id) do
        {field, _source, :id} -> field
        _ -> nil
      end
    end

    defp autogenerate_values(schema, applied) do
      id_gen = autogenerate_binary_id(schema, applied)

      Enum.reduce(schema.__schema__(:autogenerate), id_gen, fn {fields, {m, f, a}}, acc ->
        missing = Enum.filter(fields, &(is_nil(Map.get(applied, &1)) and not Map.has_key?(acc, &1)))
        put_generated(acc, missing, m, f, a)
      end)
    end

    defp autogenerate_binary_id(schema, applied) do
      case schema.__schema__(:autogenerate_id) do
        {field, _source, :binary_id} ->
          if is_nil(Map.get(applied, field)), do: %{field => Ecto.UUID.generate()}, else: %{}

        _ ->
          %{}
      end
    end

    defp put_generated(acc, [], _m, _f, _a), do: acc

    defp put_generated(acc, fields, m, f, a) do
      value = apply(m, f, a)
      Enum.reduce(fields, acc, &Map.put(&2, &1, value))
    end

    defp update_field_values(schema, changes) do
      merged =
        Enum.reduce(schema.__schema__(:autoupdate), changes, fn {fields, {m, f, a}}, acc ->
          missing = Enum.reject(fields, &Map.has_key?(acc, &1))
          put_generated(acc, missing, m, f, a)
        end)

      for field <- schema.__schema__(:fields), Map.has_key?(merged, field) do
        {field, Map.fetch!(merged, field)}
      end
    end

    defp pk_values(schema, record) do
      case schema.__schema__(:primary_key) do
        [] -> {:error, :missing_primary_key}
        pks -> collect_pks(pks, record, [])
      end
    end

    defp collect_pks([], _record, acc), do: {:ok, Enum.reverse(acc)}

    defp collect_pks([pk | rest], record, acc) do
      case Map.get(record, pk) do
        nil -> {:error, :missing_primary_key}
        val -> collect_pks(rest, record, [{pk, val} | acc])
      end
    end
  end
end
