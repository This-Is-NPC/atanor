defmodule Atanor.Restore do
  @moduledoc false
  # Restored copies of cells in temporary files, for the migration rehearsal
  # (design §17.3), the undo report (design §15.10), and post-restore alarm
  # index reconciliation. Only the public Alambique API: `Ops.restore/5` writes
  # a local file and never touches the live cell.

  require Logger

  alias Alambique.{Ops, Replication, Sqlite}
  alias Atanor.{Alarms, Cell, Registry, Store}
  alias Atanor.Jobs.Wake

  @default_concurrency 4
  @default_page_size 100
  @default_timeout_ms 30_000
  @stale_ms 3_600_000
  @tables_sql "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('_atanor_alarms', '_atanor_jobs', '_atanor_cron')"
  @alarms_sql "SELECT worker, at_ms, payload FROM _atanor_alarms"
  @active_jobs_sql "SELECT EXISTS(SELECT 1 FROM _atanor_jobs WHERE state IN ('pending', 'running'))"
  @active_cron_sql "SELECT EXISTS(SELECT 1 FROM _atanor_cron WHERE enabled = 1)"

  @type reconcile_error :: %{cell: String.t(), reason: String.t()}

  @type reconcile_result :: %{
          cells_scanned: non_neg_integer,
          alarms_checked: non_neg_integer,
          alarms_repaired: non_neg_integer,
          jobs_rearmed: non_neg_integer,
          errors: [reconcile_error]
        }

  @doc """
  Restores `cell` from `location` at `target` (`:latest`, `{:txid, n}` or
  `{:timestamp, ms}`) into the file `path`. A cell with no history at the
  target leaves no file.
  """
  @spec to_file(Alambique.Location.t(), {module, term}, String.t(), Path.t(), Replication.target(), pos_integer) ::
          {:ok, Replication.Restore.result()} | {:error, term}
  def to_file(location, clock, cell, path, target, timeout_ms) do
    ctx =
      Replication.ctx(
        store: location.store,
        prefix: location.prefix,
        node: "atanor-restore-" <> Atom.to_string(node()),
        clock: clock,
        timeout_ms: timeout_ms
      )

    Ops.restore(ctx, cell, path, target)
  end

  @doc "Removes the entries of `root` not modified for `stale_ms`: leftovers of a killed node."
  @spec remove_abandoned(Path.t(), pos_integer) :: :ok
  def remove_abandoned(root, stale_ms) do
    cutoff = System.os_time(:second) - div(stale_ms, 1000)

    for entry <- File.ls!(root),
        path = Path.join(root, entry),
        {:ok, %{mtime: mtime}} <- [File.stat(path, time: :posix)],
        mtime < cutoff,
        do: _ = File.rm_rf(path)

    :ok
  end

  @doc "Quotes an SQL identifier."
  @spec quote_identifier(String.t()) :: String.t()
  def quote_identifier(name), do: ~s("#{String.replace(name, ~s("), ~s(""))}")

  @doc """
  Scans cells in the store (including asleep cells) and recreates missing
  `alarms/` index entries for both `@jobs` and user `set_alarm` rows, without
  waking cells unless a cell has active jobs/crons without an armed `@jobs` row.

  Options: `:namespace` (restrict to one namespace), `:concurrency`, `:page_size`,
  `:timeout_ms`.
  """
  @spec reconcile_alarms(atom, keyword) :: {:ok, reconcile_result} | {:error, term}
  def reconcile_alarms(instance, opts \\ []) do
    config = Registry.config(instance)

    with {:ok, params} <- parse_opts(opts, config) do
      run_reconcile(instance, config, params)
    end
  end

  defp parse_opts(opts, config) do
    with :ok <- validate_namespace(opts[:namespace]),
         {:ok, concurrency} <- positive_int(opts, :concurrency, @default_concurrency),
         {:ok, page_size} <- positive_int(opts, :page_size, @default_page_size),
         {:ok, timeout_ms} <- positive_int(opts, :timeout_ms, @default_timeout_ms) do
      {:ok,
       %{
         namespace: opts[:namespace],
         prefix: if(opts[:namespace], do: opts[:namespace] <> ".", else: ""),
         concurrency: concurrency,
         page_size: page_size,
         timeout_ms: timeout_ms,
         root: Path.join(config.data_dir, "reconcile")
       }}
    end
  end

  defp validate_namespace(nil), do: :ok
  defp validate_namespace(ns), do: Cell.validate_namespace(ns)

  defp positive_int(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      _ -> {:error, {:invalid_option, key}}
    end
  end

  defp run_reconcile(instance, config, params) do
    File.mkdir_p!(params.root)
    remove_abandoned(params.root, @stale_ms)
    run_dir = Path.join(params.root, "r-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower))
    File.mkdir_p!(run_dir)

    try do
      feed_ctx = Alambique.Feed.ctx(config.alambique)

      ctx = %{
        instance: instance,
        config: config,
        store: Store.handle(instance),
        clock: feed_ctx.clock,
        run_dir: run_dir,
        params: params
      }

      with {:ok, summary} <- scan_locations(feed_ctx.locations, ctx, empty_summary()) do
        report = finalize_summary(summary)
        emit_reconciled(instance, params.namespace, report)
        {:ok, report}
      end
    after
      File.rm_rf(run_dir)
    end
  end

  defp empty_summary do
    %{cells_scanned: 0, alarms_checked: 0, alarms_repaired: 0, jobs_rearmed: 0, errors: []}
  end

  defp finalize_summary(summary), do: %{summary | errors: Enum.sort_by(summary.errors, & &1.cell)}

  defp emit_reconciled(instance, namespace, report) do
    Logger.info(
      "atanor: reconciled alarms (namespace=#{namespace || "all"}): " <>
        "#{report.cells_scanned} cells scanned, #{report.alarms_checked} checked, " <>
        "#{report.alarms_repaired} repaired, #{report.jobs_rearmed} jobs rearmed, " <>
        "#{length(report.errors)} errors"
    )

    :telemetry.execute(
      [:atanor, :alarm, :reconciled],
      %{
        cells_scanned: report.cells_scanned,
        alarms_checked: report.alarms_checked,
        repaired: report.alarms_repaired,
        rearmed: report.jobs_rearmed,
        errors: length(report.errors)
      },
      %{instance: instance, source: :restore, namespace: namespace, node: node()}
    )
  end

  defp scan_locations(locations, ctx, acc) do
    Enum.reduce_while(locations, {:ok, acc}, fn location, {:ok, acc} ->
      case scan_location(location, nil, ctx, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp scan_location(location, cursor, ctx, acc) do
    opts = [
      location: location,
      prefix: ctx.params.prefix,
      after: cursor,
      limit: ctx.params.page_size,
      timeout_ms: ctx.params.timeout_ms
    ]

    case Alambique.list_cells(ctx.config.alambique, opts) do
      {:ok, %{cells: ids, next: next}} ->
        acc = reconcile_page(location, ids, ctx, acc)
        if next == nil, do: {:ok, acc}, else: scan_location(location, next, ctx, acc)

      {:error, reason} ->
        {:error, {:store, reason}}
    end
  end

  defp reconcile_page(_location, [], _ctx, acc), do: acc

  defp reconcile_page(location, ids, ctx, acc) do
    items = Enum.with_index(ids, acc.cells_scanned)

    ctx.instance
    |> Atanor.Tasks.name()
    |> Task.Supervisor.async_stream_nolink(
      items,
      fn {id, index} -> reconcile_cell(location, id, Path.join(ctx.run_dir, "#{index}.db"), ctx) end,
      max_concurrency: ctx.params.concurrency,
      timeout: ctx.params.timeout_ms * 2,
      on_timeout: :kill_task,
      zip_input_on_exit: true,
      ordered: false
    )
    |> Enum.reduce(acc, &merge_stream_result/2)
  end

  defp merge_stream_result({:ok, delta}, acc), do: merge_summary(acc, delta)

  defp merge_stream_result({:exit, {{id, _index}, reason}}, acc) do
    merge_summary(acc, %{
      cells_scanned: 1,
      alarms_checked: 0,
      alarms_repaired: 0,
      jobs_rearmed: 0,
      errors: [%{cell: id, reason: format_reason(reason)}]
    })
  end

  defp merge_summary(a, b) do
    %{
      cells_scanned: a.cells_scanned + b.cells_scanned,
      alarms_checked: a.alarms_checked + b.alarms_checked,
      alarms_repaired: a.alarms_repaired + b.alarms_repaired,
      jobs_rearmed: a.jobs_rearmed + b.jobs_rearmed,
      errors: b.errors ++ a.errors
    }
  end

  defp reconcile_cell(location, cell_id, path, ctx) do
    case Cell.parse(cell_id) do
      {:ok, cell} -> restore_and_inspect(location, cell, cell_id, path, ctx)
      {:error, _} -> empty_summary()
    end
  end

  defp restore_and_inspect(location, cell, cell_id, path, ctx) do
    case to_file(location, ctx.clock, cell_id, path, :latest, ctx.params.timeout_ms) do
      {:ok, %{txid: 0}} ->
        %{empty_summary() | cells_scanned: 1}

      {:ok, _restored} ->
        if File.exists?(path),
          do: open_and_inspect(cell, cell_id, path, ctx),
          else: %{empty_summary() | cells_scanned: 1}

      {:error, reason} ->
        cell_error(cell_id, reason)
    end
  after
    remove_sqlite_files(path)
  end

  defp remove_sqlite_files(path) do
    _ = File.rm(path)
    _ = File.rm(path <> "-wal")
    _ = File.rm(path <> "-shm")
    :ok
  end

  defp open_and_inspect(cell, cell_id, path, ctx) do
    case Sqlite.open(path) do
      {:ok, conn} ->
        try do
          inspect_conn(conn, cell, cell_id, ctx)
        after
          _ = Sqlite.close(conn)
        end

      {:error, reason} ->
        cell_error(cell_id, reason)
    end
  end

  defp inspect_conn(conn, cell, cell_id, ctx) do
    timeout = ctx.params.timeout_ms

    case Sqlite.run(conn, @tables_sql, [], timeout_ms: timeout) do
      {:ok, %{rows: []}} ->
        %{empty_summary() | cells_scanned: 1}

      {:ok, %{rows: rows}} ->
        reconcile_tables(conn, cell, cell_id, List.flatten(rows), ctx)

      {:error, reason} ->
        cell_error(cell_id, reason)
    end
  end

  defp reconcile_tables(conn, cell, cell_id, tables, ctx) do
    case read_sqlite_alarms(conn, tables, ctx.params.timeout_ms) do
      {:ok, alarm_rows} ->
        {checked, repaired, errors} = heal_alarm_rows(ctx.store, ctx.config, cell_id, alarm_rows)
        {rearmed, rearm_errors} = maybe_rearm_sqlite_jobs(conn, cell, cell_id, tables, alarm_rows, ctx)

        %{
          cells_scanned: 1,
          alarms_checked: checked,
          alarms_repaired: repaired,
          jobs_rearmed: rearmed,
          errors: errors ++ rearm_errors
        }

      {:error, reason} ->
        cell_error(cell_id, reason)
    end
  end

  defp read_sqlite_alarms(conn, tables, timeout) do
    if "_atanor_alarms" in tables do
      case Sqlite.run(conn, @alarms_sql, [], timeout_ms: timeout) do
        {:ok, %{rows: rows}} -> {:ok, rows}
        {:error, reason} -> {:error, reason}
      end
    else
      {:ok, []}
    end
  end

  defp heal_alarm_rows(store, config, cell_id, alarm_rows) do
    Enum.reduce(alarm_rows, {0, 0, []}, fn [worker, at_ms, payload], {checked, repaired, errors} ->
      nonce = Alarms.row_nonce(worker, payload)

      case Alarms.heal_index(store, config, cell_id, at_ms, worker, nonce) do
        :ok -> {checked + 1, repaired, errors}
        :healed -> {checked + 1, repaired + 1, errors}
        {:error, reason} -> {checked + 1, repaired, [%{cell: cell_id, reason: format_reason(reason)} | errors]}
      end
    end)
  end

  defp maybe_rearm_sqlite_jobs(conn, cell, cell_id, tables, alarm_rows, ctx) do
    has_jobs_alarm? = Enum.any?(alarm_rows, fn [worker | _] -> Alarms.jobs_worker?(worker) end)

    if not has_jobs_alarm? and sqlite_active_jobs?(conn, tables, ctx.params.timeout_ms) do
      case Wake.rearm(ctx.instance, cell) do
        :ok -> {1, []}
        {:error, reason} -> {0, [%{cell: cell_id, reason: format_reason(reason)}]}
      end
    else
      {0, []}
    end
  end

  defp sqlite_active_jobs?(conn, tables, timeout) do
    sqlite_exists?(conn, "_atanor_jobs" in tables, @active_jobs_sql, timeout) or
      sqlite_exists?(conn, "_atanor_cron" in tables, @active_cron_sql, timeout)
  end

  defp sqlite_exists?(_conn, false, _sql, _timeout), do: false

  defp sqlite_exists?(conn, true, sql, timeout) do
    match?({:ok, %{rows: [[1]]}}, Sqlite.run(conn, sql, [], timeout_ms: timeout))
  end

  defp cell_error(cell_id, reason) do
    %{empty_summary() | cells_scanned: 1, errors: [%{cell: cell_id, reason: format_reason(reason)}]}
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
