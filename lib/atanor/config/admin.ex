defmodule Atanor.Config.Admin do
  @moduledoc false
  # Validation of `:admin`, `:dashboard`, `:overview`, and `:metadata` options.

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Dashboard

  # The limit of failed token attempts per client address of the admin and the dashboard listeners.
  @throttle %{max_failures: 10, failure_window_ms: 60_000, tracked_addresses: 10_000}

  # The connection settings of the admin listener.
  @admin_net %{
    max_connections: 128,
    acceptors: 4,
    read_timeout_ms: 10_000,
    header_timeout_ms: 10_000,
    body_timeout_ms: 120_000,
    http_2: true,
    unknown_token_ms: 2_000,
    unknown_tokens: 1_000
  }

  @min_public_token_bytes 32
  @admin_port 4001
  @dashboard_port 4002

  @doc false
  @spec overview!(term) :: map
  def overview!(opts), do: Validate.limits!(opts, Defaults.overview(), :overview)

  @doc false
  @spec metadata!(term) :: map
  def metadata!(opts), do: Validate.limits!(opts, Defaults.metadata(), :metadata)

  @doc false
  @spec admin!(term) :: map | nil
  def admin!(nil), do: nil

  def admin!(opts) do
    net_keys = Map.keys(@admin_net)
    extra = [:default_limit, :max_limit, :max_package_bytes, :max_scopes] ++ net_keys ++ Map.keys(@throttle)
    admin = listener!(opts, :admin, @admin_port, extra)
    net = Validate.settings!(Keyword.take(opts, net_keys), @admin_net, :admin)
    Validate.check!(net.acceptors <= net.max_connections, ":admin :acceptors must not exceed :max_connections")

    admin
    |> Map.merge(net)
    |> Map.merge(throttle!(opts, :admin))
    |> Map.merge(admin_limits!(opts))
  end

  @doc false
  @spec dashboard!(term, boolean) :: map | nil
  def dashboard!(nil, _behind_tls_proxy), do: nil

  def dashboard!(opts, behind_tls_proxy) do
    extra = [:page_size, :max_page_size, :poll_ms, :cookie_max_age_s, :secure_cookie, :actions] ++ Map.keys(@throttle)
    dashboard = listener!(opts, :dashboard, @dashboard_port, extra)
    settings = dashboard_settings!(opts, behind_tls_proxy)

    Validate.check!(
      Dashboard.available?(),
      ":dashboard needs these dependencies in your project (then `mix deps.compile atanor --force`): " <>
        Dashboard.dependencies()
    )

    dashboard
    |> Map.merge(throttle!(opts, :dashboard))
    |> Map.merge(settings)
  end

  defp listener!(opts, option, default_port, extra) do
    allowed = [:token, :port, :ip] ++ extra
    valid? = Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == []
    Validate.check!(valid?, ":#{option} must be a keyword list with #{Enum.map_join(allowed, ", ", &inspect/1)}")

    token = opts[:token]
    port = Keyword.get(opts, :port, default_port)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    check_listener_fields!(option, token, port, ip)
    %{token: token, port: port, ip: ip}
  end

  defp check_listener_fields!(option, token, port, ip) do
    Validate.check!(is_binary(token) and token != "", ":#{option} needs a :token (a non-empty string)")
    Validate.check!(is_integer(port) and port in 0..65_535, ":#{option} :port must be an integer from 0 to 65535")
    Validate.check!(is_tuple(ip), ":#{option} :ip must be an address tuple")

    Validate.check!(
      byte_size(token) >= @min_public_token_bytes or Validate.loopback?(ip),
      ":#{option} :token must be at least #{@min_public_token_bytes} bytes unless :ip is a loopback address"
    )
  end

  defp throttle!(opts, option), do: Validate.settings!(Keyword.take(opts, Map.keys(@throttle)), @throttle, option)

  defp admin_limits!(opts) do
    default_limit = Keyword.get(opts, :default_limit, 100)
    max_limit = Keyword.get(opts, :max_limit, 1_000)
    max_package_bytes = Keyword.get(opts, :max_package_bytes, 67_108_864)
    max_scopes = Keyword.get(opts, :max_scopes, 64)

    Validate.check!(
      Validate.positive_integer?(max_package_bytes),
      ":admin :max_package_bytes must be a positive integer"
    )

    Validate.check!(Validate.positive_integer?(max_scopes), ":admin :max_scopes must be a positive integer")
    Validate.check!(Validate.positive_integer?(default_limit), ":admin :default_limit must be a positive integer")
    Validate.check!(Validate.positive_integer?(max_limit), ":admin :max_limit must be a positive integer")
    Validate.check!(default_limit <= max_limit, ":admin :default_limit must not exceed :max_limit")

    %{
      default_limit: default_limit,
      max_limit: max_limit,
      max_package_bytes: max_package_bytes,
      max_scopes: max_scopes
    }
  end

  defp dashboard_settings!(opts, behind_tls_proxy) do
    defaults = Defaults.dashboard()
    page_size = Keyword.get(opts, :page_size, defaults.page_size)
    max_page_size = Keyword.get(opts, :max_page_size, defaults.max_page_size)
    poll_ms = Keyword.get(opts, :poll_ms, defaults.poll_ms)
    cookie_max_age_s = Keyword.get(opts, :cookie_max_age_s, defaults.cookie_max_age_s)
    secure_cookie = Keyword.get(opts, :secure_cookie, behind_tls_proxy)
    actions = Keyword.get(opts, :actions, defaults.actions)

    Validate.check!(Validate.positive_integer?(page_size), ":dashboard :page_size must be a positive integer")
    Validate.check!(Validate.positive_integer?(max_page_size), ":dashboard :max_page_size must be a positive integer")
    Validate.check!(page_size <= max_page_size, ":dashboard :page_size must not exceed :max_page_size")
    Validate.check!(Validate.positive_integer?(poll_ms), ":dashboard :poll_ms must be a positive integer")

    Validate.check!(
      Validate.positive_integer?(cookie_max_age_s),
      ":dashboard :cookie_max_age_s must be a positive integer"
    )

    Validate.check!(is_boolean(secure_cookie), ":dashboard :secure_cookie must be true or false")
    Validate.check!(is_boolean(actions), ":dashboard :actions must be true or false")

    %{
      page_size: page_size,
      max_page_size: max_page_size,
      poll_ms: poll_ms,
      cookie_max_age_s: cookie_max_age_s,
      secure_cookie: secure_cookie,
      actions: actions
    }
  end
end
