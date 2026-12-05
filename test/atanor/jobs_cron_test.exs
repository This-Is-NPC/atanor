defmodule Atanor.Jobs.CronTest do
  use ExUnit.Case, async: true

  alias Atanor.Jobs.Cron

  @base 1_767_225_600_000

  test "macros and steps produce the expected next minute" do
    assert {:ok, at} = Cron.next_after("@hourly", @base)
    assert rem(at, 3_600_000) == 0

    assert {:ok, at} = Cron.next_after("*/15 * * * *", @base)
    assert rem(at, 900_000) == 0
  end

  test "weekdays and month boundaries are UTC" do
    # 2026-01-01 is a Thursday; the next Monday 00:00 is 2026-01-05.
    assert {:ok, at} = Cron.next_after("0 0 * * 1", DateTime.to_unix(~U[2026-01-01 00:00:00Z], :millisecond))
    assert DateTime.to_unix(DateTime.from_unix!(at, :millisecond), :millisecond) == 1_767_571_200_000
  end

  test "day-of-month and day-of-week are ORed when both are restricted" do
    from = DateTime.to_unix(~U[2026-01-01 00:00:00Z], :millisecond)
    # The 13th or a Friday: 2026-01-02 is the first Friday.
    assert {:ok, at} = Cron.next_after("0 0 13 * 5", from)
    assert DateTime.to_unix(DateTime.from_unix!(at, :millisecond), :millisecond) == 1_767_312_000_000
  end

  test "leap day is found and impossible expressions are refused" do
    from = DateTime.to_unix(~U[2025-01-01 00:00:00Z], :millisecond)
    assert {:ok, at} = Cron.next_after("0 0 29 2 *", from)
    assert DateTime.to_unix(DateTime.from_unix!(at, :millisecond), :millisecond) == 1_835_395_200_000

    assert {:error, _} = Cron.parse("60 * * * *")
    assert {:error, _} = Cron.parse("* * * *")
  end

  # Reductions, not time: the work done does not depend on how busy the machine is.
  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    result = fun.()
    {:reductions, after_} = Process.info(self(), :reductions)
    {after_ - before, result}
  end

  test "an impossible schedule is refused without scanning the minutes" do
    for expression <- ["0 0 31 2 *", "0 0 30 2 *", "0 0 31 4,6,9,11 *"] do
      {work, result} = reductions(fn -> Cron.next_after(expression, @base) end)
      assert {:error, :no_match} = result
      assert work < 1_000_000, "#{expression} took #{work} reductions"
    end
  end

  test "a rare schedule is found exactly and without scanning the minutes" do
    {work, result} = reductions(fn -> Cron.next_after("59 23 31 12 *", @base) end)
    assert {:ok, at} = result
    assert at == DateTime.to_unix(~U[2026-12-31 23:59:00Z], :millisecond)
    assert work < 1_000_000
  end

  describe "time zones" do
    @tz_opts [time_zone_database: Tzdata.TimeZoneDatabase]

    defp unix_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

    defp local_ms(naive, tz) do
      case DateTime.from_naive(naive, tz, Tzdata.TimeZoneDatabase) do
        {:ok, dt} -> unix_ms(dt)
        {:ambiguous, first, _second} -> unix_ms(first)
      end
    end

    test "defaults to Etc/UTC and accepts UTC without a time zone database" do
      assert {:ok, default_spec} = Cron.parse("0 9 * * *")
      assert default_spec.timezone == "Etc/UTC"
      assert default_spec.time_zone_database == nil

      assert {:ok, utc_spec} = Cron.parse("0 9 * * *", timezone: "UTC")
      assert utc_spec.timezone == "UTC"
      assert utc_spec.time_zone_database == nil

      assert Cron.next_after(default_spec, @base) == Cron.next_after(utc_spec, @base)

      # Both built-in UTC spellings work even with UTCOnlyTimeZoneDatabase.
      assert {:ok, at_etc} =
               Cron.next_after("0 9 * * *", @base,
                 timezone: "Etc/UTC",
                 time_zone_database: Calendar.UTCOnlyTimeZoneDatabase
               )

      assert {:ok, at_utc} =
               Cron.next_after("0 9 * * *", @base,
                 timezone: "UTC",
                 time_zone_database: Calendar.UTCOnlyTimeZoneDatabase
               )

      assert at_etc == at_utc
      assert at_etc == unix_ms(~U[2026-01-01 09:00:00Z])
    end

    test "rejects invalid time zones, options, and missing time zone databases at parse time" do
      assert {:error, {:timezone, :invalid_timezone}} = Cron.parse("0 9 * * *", timezone: "")
      assert {:error, {:timezone, :invalid_timezone}} = Cron.parse("0 9 * * *", timezone: 123)
      assert {:error, {:timezone, :invalid_timezone}} = Cron.parse("0 9 * * *", timezone: :utc)

      assert {:error, {:timezone, :time_zone_not_found}} =
               Cron.parse("0 9 * * *", [{:timezone, "Mars/Olympus"} | @tz_opts])

      assert {:error, {:timezone, :time_zone_not_found}} =
               Cron.next_after("0 9 * * *", @base, [{:timezone, "America/Not_A_City"} | @tz_opts])

      assert {:error, {:timezone, :utc_only_time_zone_database}} =
               Cron.parse("0 9 * * *",
                 timezone: "America/New_York",
                 time_zone_database: Calendar.UTCOnlyTimeZoneDatabase
               )

      assert {:error, {:time_zone_database, :invalid}} =
               Cron.parse("0 9 * * *", timezone: "America/New_York", time_zone_database: :not_a_tzdb)

      assert {:error, {:options, {:unknown, [:tz]}}} = Cron.parse("0 9 * * *", tz: "UTC")
      assert {:error, {:options, :not_a_keyword_list}} = Cron.parse("0 9 * * *", [:bad])
    end

    test "evaluates fixed-offset zones and local weekday boundaries" do
      # Asia/Tokyo is UTC+9 year-round.
      # 2026-01-04 15:00:00Z is 2026-01-05 00:00:00 JST (Monday).
      from = unix_ms(~U[2026-01-04 15:00:00Z])
      assert {:ok, at} = Cron.next_after("0 1 * * 1", from, [{:timezone, "Asia/Tokyo"} | @tz_opts])
      # Monday 01:00 JST is Sunday 16:00 UTC.
      assert at == unix_ms(~U[2026-01-04 16:00:00Z])

      # Asia/Kathmandu is UTC+5:45 (quarter-hour offset).
      from_ktm = unix_ms(~U[2026-01-01 00:00:00Z])
      assert {:ok, at_ktm} = Cron.next_after("0 9 * * *", from_ktm, [{:timezone, "Asia/Kathmandu"} | @tz_opts])
      assert at_ktm == unix_ms(~U[2026-01-01 03:15:00Z])
    end

    test "spring-forward skips non-existent wall times across America/New_York, Europe/Berlin, and America/Sao_Paulo" do
      # America/New_York springs forward on 2026-03-08: 01:59 EST -> 03:00 EDT (02:00..02:59 do not exist).
      ny = [{:timezone, "America/New_York"} | @tz_opts]
      from_ny = unix_ms(~U[2026-03-08 06:00:00Z])

      # 02:30 does not exist on 2026-03-08; advances to 2026-03-09 02:30 EDT (06:30Z).
      assert {:ok, at_ny} = Cron.next_after("30 2 * * *", from_ny, ny)
      assert at_ny == unix_ms(~U[2026-03-09 06:30:00Z])

      # Every-minute schedule advances from 01:59 EST (06:59Z) to 03:00 EDT (07:00Z).
      assert {:ok, at_min} = Cron.next_after("* * * * *", unix_ms(~U[2026-03-08 06:59:00Z]), ny)
      assert at_min == unix_ms(~U[2026-03-08 07:00:00Z])

      # Europe/Berlin springs forward on 2026-03-29: 01:59 CET -> 03:00 CEST.
      berlin = [{:timezone, "Europe/Berlin"} | @tz_opts]
      assert {:ok, at_de} = Cron.next_after("30 2 * * *", unix_ms(~U[2026-03-29 00:00:00Z]), berlin)
      assert at_de == unix_ms(~U[2026-03-30 00:30:00Z])

      # America/Sao_Paulo had a midnight spring-forward on 2018-11-04: 00:00 -> 01:00.
      sp = [{:timezone, "America/Sao_Paulo"} | @tz_opts]
      assert {:ok, at_sp} = Cron.next_after("@daily", unix_ms(~U[2018-11-04 02:00:00Z]), sp)
      assert at_sp == unix_ms(~U[2018-11-05 02:00:00Z])

      # Australia/Lord_Howe has a 30-minute spring-forward on 2026-10-04: 02:00 -> 02:30.
      lh = [{:timezone, "Australia/Lord_Howe"} | @tz_opts]
      from_lh = local_ms(~N[2026-10-04 01:00:00], "Australia/Lord_Howe")
      assert {:ok, at_lh_skip} = Cron.next_after("15 2 * * *", from_lh, lh)
      assert at_lh_skip == local_ms(~N[2026-10-05 02:15:00], "Australia/Lord_Howe")
      assert {:ok, at_lh_valid} = Cron.next_after("45 2 * * *", from_lh, lh)
      assert at_lh_valid == local_ms(~N[2026-10-04 02:45:00], "Australia/Lord_Howe")

      # Pacific/Apia skipped the entire calendar day 2011-12-30 crossing the date line.
      apia = [{:timezone, "Pacific/Apia"} | @tz_opts]
      assert {:ok, at_apia} = Cron.next_after("0 12 * * *", unix_ms(~U[2011-12-29 23:00:00Z]), apia)
      assert at_apia == unix_ms(~U[2011-12-30 22:00:00Z])
    end

    test "fall-back fires once on the first occurrence without double-firing" do
      # America/New_York falls back on 2026-11-01: 01:00..01:59 occurs at 05:xxZ (EDT) and 06:xxZ (EST).
      ny = [{:timezone, "America/New_York"} | @tz_opts]
      {:ok, spec} = Cron.parse("30 1 * * *", ny)

      # Before 01:30 EDT -> fires on first occurrence (05:30Z).
      assert {:ok, first} = Cron.next_after(spec, unix_ms(~U[2026-11-01 04:00:00Z]))
      assert first == unix_ms(~U[2026-11-01 05:30:00Z])

      # Advancing from the fired instant skips 06:30Z (second 01:30) and moves to 2026-11-02 01:30 EST (06:30Z).
      assert {:ok, second} = Cron.next_after(spec, first)
      assert second == unix_ms(~U[2026-11-02 06:30:00Z])

      # Starting inside the repeated hour (01:00 EST = 06:00Z) also skips 06:30Z.
      assert {:ok, from_second_pass} = Cron.next_after(spec, unix_ms(~U[2026-11-01 06:00:00Z]))
      assert from_second_pass == second

      # A later minute within the first pass still fires on its first occurrence.
      assert {:ok, at_45} = Cron.next_after("45 1 * * *", first, ny)
      assert at_45 == unix_ms(~U[2026-11-01 05:45:00Z])

      # Every-minute schedule does not repeat 01:00..01:59 during the second pass.
      assert {:ok, after_ambig} = Cron.next_after("* * * * *", unix_ms(~U[2026-11-01 05:59:00Z]), ny)
      assert after_ambig == unix_ms(~U[2026-11-01 07:00:00Z])

      # Europe/Berlin falls back on 2026-10-25: 02:00..02:59 occurs at 00:xxZ (CEST) and 01:xxZ (CET).
      berlin = [{:timezone, "Europe/Berlin"} | @tz_opts]
      assert {:ok, de_first} = Cron.next_after("30 2 * * *", unix_ms(~U[2026-10-24 23:00:00Z]), berlin)
      assert de_first == unix_ms(~U[2026-10-25 00:30:00Z])
      assert {:ok, de_next} = Cron.next_after("30 2 * * *", de_first, berlin)
      assert de_next == unix_ms(~U[2026-10-26 01:30:00Z])

      # America/Sao_Paulo fell back on 2019-02-17: 2019-02-16 23:00..23:59 occurred at 01:xxZ and 02:xxZ.
      sp = [{:timezone, "America/Sao_Paulo"} | @tz_opts]
      assert {:ok, sp_first} = Cron.next_after("30 23 * * *", unix_ms(~U[2019-02-17 00:00:00Z]), sp)
      assert sp_first == unix_ms(~U[2019-02-17 01:30:00Z])
      assert {:ok, sp_next} = Cron.next_after("30 23 * * *", sp_first, sp)
      assert sp_next == unix_ms(~U[2019-02-18 02:30:00Z])
    end

    test "impossible and rare schedules in IANA zones terminate quickly" do
      ny = [{:timezone, "America/New_York"} | @tz_opts]
      # 2026-01-01 05:00:00Z is 2026-01-01 00:00:00 EST in America/New_York.
      ny_year_start = unix_ms(~U[2026-01-01 05:00:00Z])

      {work, result} = reductions(fn -> Cron.next_after("0 0 31 2 *", ny_year_start, ny) end)
      assert {:error, :no_match} = result
      assert work < 1_000_000

      {work2, result2} = reductions(fn -> Cron.next_after("59 23 31 12 *", ny_year_start, ny) end)
      assert {:ok, at} = result2
      assert at == unix_ms(~U[2027-01-01 04:59:00Z])
      assert work2 < 1_000_000
    end
  end
end
