defmodule Atanor.Jobs.Cron do
  @moduledoc false
  # A small five-field cron parser: minute hour day-of-month month day-of-week.
  # It supports `*`, lists, ranges, steps, the usual `@...` macros, and optional
  # IANA time zones (design §15.4).
  #
  # `"Etc/UTC"` (the default) and `"UTC"` use a built-in UTC fast path with no
  # time-zone database calls. Other IANA zones use the configured
  # `Calendar.TimeZoneDatabase` (default `Calendar.get_time_zone_database()`).
  #
  # DST transition rules:
  # - Spring-forward (gap / non-existent wall time): skipped; the schedule
  #   advances to the next valid local wall time that matches the expression.
  # - Fall-back (ambiguous / repeated wall time): fires once on the first
  #   occurrence (before the offset change); the repeated occurrence is skipped.

  @default_timezone "Etc/UTC"
  @utc_timezones ["Etc/UTC", "UTC"]
  @search_limit_seconds 5 * 366 * 86_400
  @search_limit_ms @search_limit_seconds * 1_000

  @macros %{
    "@hourly" => "0 * * * *",
    "@daily" => "0 0 * * *",
    "@midnight" => "0 0 * * *",
    "@weekly" => "0 0 * * 0",
    "@monthly" => "0 0 1 * *",
    "@yearly" => "0 0 1 1 *",
    "@annually" => "0 0 1 1 *"
  }

  @unix_epoch :calendar.datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}})

  @fields [
    {:minute, 0, 59},
    {:hour, 0, 23},
    {:dom, 1, 31},
    {:month, 1, 12},
    {:dow, 0, 7}
  ]

  @opts_keys [:timezone, :time_zone_database]

  @type spec :: %{
          minute: MapSet.t(non_neg_integer),
          hour: MapSet.t(non_neg_integer),
          dom: MapSet.t(pos_integer),
          month: MapSet.t(pos_integer),
          dow: MapSet.t(non_neg_integer),
          dom_any: boolean,
          dow_any: boolean,
          timezone: String.t(),
          time_zone_database: module | nil
        }

  @doc "The default cron time zone (`\"Etc/UTC\"`)."
  @spec default_timezone() :: String.t()
  def default_timezone, do: @default_timezone

  @doc """
  Parses `expression`; `{:error, reason}` names the first bad field or option.

  Options:
  - `:timezone` - IANA time zone name (default `"Etc/UTC"`).
  - `:time_zone_database` - `Calendar.TimeZoneDatabase` module (default
    `Calendar.get_time_zone_database()`). Ignored for built-in UTC unless set.
  """
  @spec parse(term, keyword) :: {:ok, spec} | {:error, term}
  def parse(expression, opts \\ [])

  def parse(expression, opts) when is_binary(expression) do
    with {:ok, timezone, db} <- parse_opts(opts, @default_timezone, nil),
         {:ok, fields} <- parse_expression(expression) do
      {:ok, Map.merge(fields, %{timezone: timezone, time_zone_database: db})}
    end
  end

  def parse(_, _opts), do: {:error, :not_a_string}

  @doc """
  The first instant strictly after `from_ms` (Unix ms) that `expression` fires
  in its time zone.
  """
  @spec next_after(spec | String.t(), integer, keyword) :: {:ok, integer} | {:error, term}
  def next_after(expression, from_ms, opts \\ [])

  def next_after(expression, from_ms, opts) when is_binary(expression) and is_integer(from_ms) do
    with {:ok, spec} <- parse(expression, opts), do: next_after(spec, from_ms)
  end

  def next_after(%{timezone: tz} = spec, from_ms, []) when is_integer(from_ms) and tz in @utc_timezones do
    next_after_utc(spec, from_ms)
  end

  def next_after(%{timezone: tz, time_zone_database: db} = spec, from_ms, []) when is_integer(from_ms) do
    next_after_tz(spec, from_ms, tz, db || Calendar.get_time_zone_database())
  end

  def next_after(spec, from_ms, opts) when is_map(spec) and is_integer(from_ms) do
    default_tz = Map.get(spec, :timezone, @default_timezone)
    default_db = Map.get(spec, :time_zone_database)

    with {:ok, tz, db} <- parse_opts(opts, default_tz, default_db) do
      if tz in @utc_timezones,
        do: next_after_utc(spec, from_ms),
        else: next_after_tz(spec, from_ms, tz, db)
    end
  end

  # -- UTC fast path ---------------------------------------------------------

  defp next_after_utc(spec, from_ms) do
    start = Integer.floor_div(from_ms, 60_000) * 60_000 + 60_000
    search_utc(spec, start, start + @search_limit_ms)
  end

  # Steps by the largest field that does not match: a month, a day, an hour or a minute.
  defp search_utc(_spec, ms, limit) when ms > limit, do: {:error, :no_match}

  defp search_utc(spec, ms, limit) do
    {{year, month, day}, {hour, minute, _second}} = :calendar.system_time_to_universal_time(div(ms, 1000), :second)

    case next_utc_step(spec, {year, month, day}, {hour, minute}, ms) do
      :match -> {:ok, ms}
      next_ms -> search_utc(spec, next_ms, limit)
    end
  end

  defp next_utc_step(spec, {year, month, day} = date, {hour, minute}, ms) do
    cond do
      not MapSet.member?(spec.month, month) -> next_month_ms(year, month)
      not day?(spec, year, month, day) -> seconds(date, {0, 0, 0}) * 1000 + 86_400_000
      not MapSet.member?(spec.hour, hour) -> seconds(date, {hour, 0, 0}) * 1000 + 3_600_000
      MapSet.member?(spec.minute, minute) -> :match
      true -> ms + 60_000
    end
  end

  defp next_month_ms(year, 12), do: seconds({year + 1, 1, 1}, {0, 0, 0}) * 1000
  defp next_month_ms(year, month), do: seconds({year, month + 1, 1}, {0, 0, 0}) * 1000

  defp seconds(date, time), do: :calendar.datetime_to_gregorian_seconds({date, time}) - @unix_epoch

  # -- IANA time zone search -------------------------------------------------

  defp next_after_tz(spec, from_ms, tz, db) do
    with {:ok, utc_dt} <- DateTime.from_unix(from_ms, :millisecond),
         {:ok, local_dt} <- shift_zone(utc_dt, tz, db) do
      start_naive = next_naive_minute(local_dt)
      limit_naive = NaiveDateTime.add(start_naive, @search_limit_seconds, :second)
      search_tz(%{spec: spec, from_ms: from_ms, limit: limit_naive, tz: tz, db: db}, start_naive)
    end
  end

  defp shift_zone(utc_dt, tz, db) do
    case DateTime.shift_zone(utc_dt, tz, db) do
      {:ok, local_dt} -> {:ok, local_dt}
      {:error, reason} -> {:error, {:timezone, reason}}
    end
  end

  defp next_naive_minute(local_dt) do
    local_dt
    |> DateTime.to_naive()
    |> Map.merge(%{second: 0, microsecond: {0, 0}})
    |> NaiveDateTime.add(60, :second)
  end

  defp search_tz(ctx, naive) do
    if NaiveDateTime.compare(naive, ctx.limit) == :gt do
      {:error, :no_match}
    else
      step_tz(ctx, naive)
    end
  end

  defp step_tz(ctx, naive) do
    case next_local_step(ctx.spec, naive) do
      :match -> resolve_local(ctx, naive)
      next_naive -> search_tz(ctx, next_naive)
    end
  end

  defp resolve_local(ctx, naive) do
    case DateTime.from_naive(naive, ctx.tz, ctx.db) do
      {:ok, dt} ->
        accept_or_advance(ctx, dt, naive)

      # Ambiguous wall time during fall-back: fire once on the first occurrence.
      {:ambiguous, first_dt, _second_dt} ->
        accept_or_advance(ctx, first_dt, naive)

      # Non-existent wall time during spring-forward: skip the gap and continue
      # from the first valid local minute after the transition.
      {:gap, _just_before, just_after} ->
        search_tz(ctx, ceil_local_minute(just_after))

      {:error, reason} ->
        {:error, {:timezone, reason}}
    end
  end

  defp accept_or_advance(ctx, dt, naive) do
    ms = DateTime.to_unix(dt, :millisecond)

    if ms > ctx.from_ms do
      {:ok, ms}
    else
      search_tz(ctx, NaiveDateTime.add(naive, 60, :second))
    end
  end

  defp ceil_local_minute(%DateTime{second: 0, microsecond: {0, _}} = dt) do
    DateTime.to_naive(dt)
  end

  defp ceil_local_minute(dt) do
    dt
    |> DateTime.to_naive()
    |> Map.merge(%{second: 0, microsecond: {0, 0}})
    |> NaiveDateTime.add(60, :second)
  end

  defp next_local_step(spec, %NaiveDateTime{year: year, month: month, day: day, hour: hour, minute: minute} = naive) do
    cond do
      not MapSet.member?(spec.month, month) -> next_local_month(year, month)
      not day?(spec, year, month, day) -> next_local_day(year, month, day)
      not MapSet.member?(spec.hour, hour) -> next_local_hour(year, month, day, hour)
      MapSet.member?(spec.minute, minute) -> :match
      true -> NaiveDateTime.add(naive, 60, :second)
    end
  end

  defp next_local_month(year, 12), do: NaiveDateTime.new!(year + 1, 1, 1, 0, 0, 0)
  defp next_local_month(year, month), do: NaiveDateTime.new!(year, month + 1, 1, 0, 0, 0)

  defp next_local_day(year, month, day) do
    next_date = Date.add(Date.new!(year, month, day), 1)
    NaiveDateTime.new!(next_date, ~T[00:00:00])
  end

  defp next_local_hour(year, month, day, 23), do: next_local_day(year, month, day)
  defp next_local_hour(year, month, day, hour), do: NaiveDateTime.new!(year, month, day, hour + 1, 0, 0)

  # -- Option & time zone validation -----------------------------------------

  defp parse_opts([], tz, nil) when tz in @utc_timezones, do: {:ok, tz, nil}

  defp parse_opts(opts, default_tz, default_db) do
    with :ok <- check_opts_keyword(opts),
         :ok <- check_opts_keys(opts) do
      timezone = resolve_opt_timezone(opts, default_tz)
      explicit_db = Keyword.get(opts, :time_zone_database, default_db)
      validate_timezone(timezone, explicit_db)
    end
  end

  defp check_opts_keyword(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:options, :not_a_keyword_list}}
  end

  defp check_opts_keyword(_), do: {:error, {:options, :not_a_keyword_list}}

  defp check_opts_keys(opts) do
    case Keyword.keys(opts) -- @opts_keys do
      [] -> :ok
      unknown -> {:error, {:options, {:unknown, unknown}}}
    end
  end

  defp resolve_opt_timezone(opts, default_tz) do
    case Keyword.fetch(opts, :timezone) do
      {:ok, nil} -> default_tz
      {:ok, tz} -> tz
      :error -> default_tz
    end
  end

  defp validate_timezone(timezone, nil) when timezone in @utc_timezones, do: {:ok, timezone, nil}

  defp validate_timezone(timezone, explicit_db) when timezone in @utc_timezones do
    with {:ok, db} <- validate_db(explicit_db), do: {:ok, timezone, db}
  end

  defp validate_timezone(timezone, explicit_db) when is_binary(timezone) and timezone != "" do
    db = explicit_db || Calendar.get_time_zone_database()

    with {:ok, db} <- validate_db(db),
         :ok <- check_zone_exists(timezone, db) do
      {:ok, timezone, db}
    end
  end

  defp validate_timezone(_, _explicit_db), do: {:error, {:timezone, :invalid_timezone}}

  defp validate_db(db) when is_atom(db) do
    valid? =
      Code.ensure_loaded?(db) and
        function_exported?(db, :time_zone_period_from_utc_iso_days, 2) and
        function_exported?(db, :time_zone_periods_from_wall_datetime, 2)

    if valid?, do: {:ok, db}, else: {:error, {:time_zone_database, :invalid}}
  end

  defp validate_db(_), do: {:error, {:time_zone_database, :invalid}}

  defp check_zone_exists(timezone, db) do
    case DateTime.shift_zone(~U[2020-01-01 00:00:00Z], timezone, db) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:timezone, reason}}
    end
  end

  # -- Expression parsing ----------------------------------------------------

  defp parse_expression(expression) do
    expression = @macros |> Map.get(String.downcase(expression), expression) |> String.trim()
    parts = String.split(expression, ~r/\s+/, trim: true)

    if length(parts) == 5 do
      with {:ok, sets} <- parse_fields(Enum.zip(@fields, parts)) do
        {:ok,
         Map.merge(Map.new(sets), %{
           dom_any: MapSet.size(Map.fetch!(sets, :dom)) == 31,
           dow_any: MapSet.size(Map.fetch!(sets, :dow)) == 7
         })}
      end
    else
      {:error, {:field_count, length(parts)}}
    end
  end

  defp day?(spec, year, month, day) do
    # :calendar Monday is 1; cron Sunday is 0.
    dow = rem(:calendar.day_of_the_week({year, month, day}), 7)
    dom? = MapSet.member?(spec.dom, day)
    dow? = MapSet.member?(spec.dow, dow)

    cond do
      spec.dom_any and spec.dow_any -> true
      spec.dom_any -> dow?
      spec.dow_any -> dom?
      true -> dom? or dow?
    end
  end

  defp parse_fields(fields) do
    Enum.reduce_while(fields, {:ok, %{}}, fn {{name, min, max}, text}, {:ok, acc} ->
      case field(text, min, max) do
        {:ok, set} -> {:cont, {:ok, Map.put(acc, name, normalize(name, set))}}
        {:error, reason} -> {:halt, {:error, {name, reason}}}
      end
    end)
  end

  defp normalize(:dow, set),
    do:
      MapSet.new(set, fn
        7 -> 0
        day -> day
      end)

  defp normalize(_, set), do: set

  defp field("*", min, max), do: {:ok, MapSet.new(min..max//1)}

  defp field(text, min, max) do
    text
    |> String.split(",")
    |> Enum.reduce_while({:ok, MapSet.new()}, fn part, {:ok, acc} ->
      case part(part, min, max) do
        {:ok, set} -> {:cont, {:ok, MapSet.union(acc, set)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp part(part, min, max) do
    {range, step} =
      case String.split(part, "/", parts: 2) do
        [range] -> {range, 1}
        [range, step] -> {range, parse_int(step)}
        _ -> {nil, 1}
      end

    with true <- is_integer(step) and step > 0,
         {:ok, first, last} <- bounds(range, min, max) do
      {:ok, MapSet.new(Enum.take_every(first..last//1, step))}
    else
      false -> {:error, :bad_step}
      {:error, reason} -> {:error, reason}
    end
  end

  defp bounds("*", min, max), do: {:ok, min, max}

  defp bounds(text, min, max) do
    case String.split(text, "-", parts: 2) do
      [single] -> bound_single(single, min, max)
      [first, last] -> bound_range(first, last, min, max)
    end
  end

  defp bound_single(single, min, max) do
    case parse_int(single) do
      value when is_integer(value) and value in min..max//1 -> {:ok, value, value}
      _ -> {:error, :out_of_range}
    end
  end

  defp bound_range(first, last, min, max) do
    with first when is_integer(first) and first in min..max//1 <- parse_int(first),
         last when is_integer(last) and last in min..max//1 <- parse_int(last),
         true <- first <= last do
      {:ok, first, last}
    else
      _ -> {:error, :bad_range}
    end
  end

  defp parse_int(text) do
    case Integer.parse(text) do
      {value, ""} -> value
      _ -> nil
    end
  end
end
