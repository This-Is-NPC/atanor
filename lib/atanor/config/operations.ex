defmodule Atanor.Config.Operations do
  @moduledoc false
  # Validation of `:release`, `:diagnostics`, and `:rehearsal` operational options (design §17).

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Release

  @diagnostics_positive_keys [:max_files, :max_units, :max_bytes, :pending_retry_ms, :retention_ms, :cleanup_ms]
  @rehearsal_positive_keys [
    :sample_size,
    :max_cells,
    :max_scan,
    :page_size,
    :concurrency,
    :timeout_ms,
    :stale_ms,
    :retention_ms
  ]

  @doc false
  @spec release!(term) :: map
  def release!(nil), do: %{Defaults.release() | id: Release.default_id()}

  def release!(opts) do
    defaults = Defaults.release()

    Validate.check!(
      Keyword.keyword?(opts) and Keyword.keys(opts) -- Map.keys(defaults) == [],
      ":release must be a keyword list with #{inspect(Map.keys(defaults))}"
    )

    release = Map.merge(defaults, Map.new(opts))
    id = release.id || Release.default_id()
    check_release_fields!(release, id)
    %{release | id: id}
  end

  defp check_release_fields!(release, id) do
    Validate.check!(
      valid_release_id?(id),
      ":release :id must be a non-empty string of at most 128 printable bytes"
    )

    Validate.check!(
      is_nil(release.built_at) or (is_binary(release.built_at) and release.built_at != ""),
      ":release :built_at must be a non-empty string (ISO 8601) or nil"
    )

    Validate.check!(is_boolean(release.hash_nifs), ":release :hash_nifs must be a boolean")
  end

  @doc false
  @spec diagnostics!(term, String.t()) :: map
  def diagnostics!(nil, data_dir), do: %{Defaults.diagnostics() | dir: Path.join(data_dir, "diagnostics")}

  def diagnostics!(opts, data_dir) do
    defaults = Defaults.diagnostics()

    Validate.check!(
      Keyword.keyword?(opts) and Keyword.keys(opts) -- Map.keys(defaults) == [],
      ":diagnostics must be a keyword list with #{inspect(Map.keys(defaults))}"
    )

    diagnostics = Map.merge(defaults, Map.new(opts))
    dir = diagnostics.dir || Path.join(data_dir, "diagnostics")
    check_diagnostics_fields!(diagnostics, dir)
    %{diagnostics | dir: dir}
  end

  @doc false
  @spec rehearsal!(term) :: map
  def rehearsal!(nil), do: Defaults.rehearsal()

  def rehearsal!(opts) do
    defaults = Defaults.rehearsal()

    Validate.check!(
      Keyword.keyword?(opts) and Keyword.keys(opts) -- Map.keys(defaults) == [],
      ":rehearsal must be a keyword list with #{inspect(Map.keys(defaults))}"
    )

    rehearsal = Map.merge(defaults, Map.new(opts))
    check_rehearsal_fields!(rehearsal)
    rehearsal
  end

  defp valid_release_id?(id) do
    is_binary(id) and id != "" and byte_size(id) <= 128 and String.valid?(id) and
      not String.contains?(id, ["\n", "\r", <<0>>])
  end

  defp check_diagnostics_fields!(diagnostics, dir) do
    Validate.check!(is_boolean(diagnostics.enabled), ":diagnostics :enabled must be a boolean")

    Validate.check!(
      diagnostics.breadcrumbs in [:off, :durable, :all],
      ":diagnostics :breadcrumbs must be :off, :durable or :all"
    )

    Validate.check!(is_binary(dir) and dir != "", ":diagnostics :dir must be a non-empty path or nil")

    for key <- @diagnostics_positive_keys do
      Validate.check!(
        Validate.positive_integer?(diagnostics[key]),
        ":diagnostics #{inspect(key)} must be a positive integer"
      )
    end

    Validate.check!(
      Validate.non_neg_integer?(diagnostics.settle_ms),
      ":diagnostics :settle_ms must be a non-negative integer"
    )
  end

  defp check_rehearsal_fields!(rehearsal) do
    _ = check_rehearsal_positives!(rehearsal)
    check_rehearsal_options!(rehearsal)
  end

  defp check_rehearsal_positives!(rehearsal) do
    for key <- @rehearsal_positive_keys do
      Validate.check!(
        Validate.positive_integer?(rehearsal[key]),
        ":rehearsal #{inspect(key)} must be a positive integer"
      )
    end
  end

  defp check_rehearsal_options!(rehearsal) do
    Validate.check!(
      rehearsal.integrity_check in [:quick_check, :integrity_check],
      ":rehearsal :integrity_check must be :quick_check or :integrity_check"
    )

    Validate.check!(is_boolean(rehearsal.strict_schema), ":rehearsal :strict_schema must be a boolean")
    Validate.check!(is_nil(rehearsal.seed) or is_integer(rehearsal.seed), ":rehearsal :seed must be an integer or nil")

    Validate.check!(
      is_nil(rehearsal.dir) or (is_binary(rehearsal.dir) and rehearsal.dir != ""),
      ":rehearsal :dir must be a non-empty path or nil"
    )

    Validate.check!(rehearsal.sample_size <= rehearsal.max_cells, ":rehearsal :sample_size must not exceed :max_cells")
    Validate.check!(rehearsal.timeout_ms < rehearsal.stale_ms, ":rehearsal :timeout_ms must be less than :stale_ms")
  end
end
