defmodule Atanor.Config.HTTP do
  @moduledoc false
  # Validation of ingress HTTP, TCP, WebSocket, listeners, OIDC, outbound calls, sockets, channels, and egress hosts.

  alias Atanor.Config.Defaults
  alias Atanor.Config.Validate
  alias Atanor.Egress
  alias Atanor.TCP.Listener

  @doc false
  @spec http!(term) :: map
  def http!(opts) do
    defaults = Defaults.http()
    {wait, rest} = pop_if_keyword(opts, :queue_wait_ms)
    http = Validate.settings!(rest, Map.delete(defaults, :queue_wait_ms), :http)
    Validate.check!(http.acceptors <= http.max_connections, ":http :acceptors must not exceed :max_connections")
    Map.put(http, :queue_wait_ms, queue_wait!(wait, defaults.queue_wait_ms))
  end

  @doc false
  @spec tcp!(term) :: map
  def tcp!(opts) do
    tcp = Validate.limits!(opts, Defaults.tcp(), :tcp)
    Validate.check!(tcp.acceptors <= tcp.max_connections, ":tcp :acceptors must not exceed :max_connections")
    tcp
  end

  # `settings!` for the numbers and `:compress`; `:allowed_origins` is `nil` (any origin) or a list of origins.
  @doc false
  @spec websocket!(term) :: map
  def websocket!(nil), do: Defaults.websocket()

  def websocket!(opts) do
    Validate.check!(Keyword.keyword?(opts), ":websocket must be a keyword list")
    {origins, rest} = Keyword.pop(opts, :allowed_origins)

    Validate.check!(
      valid_origins?(origins),
      ":websocket :allowed_origins must be nil or a non-empty list of origins, for example \"https://app.example.com\""
    )

    rest
    |> Validate.settings!(Defaults.websocket(), :websocket)
    |> Map.put(:allowed_origins, origins && Enum.map(origins, &String.downcase/1))
  end

  @doc false
  @spec listeners!(term, :inet.ip_address(), map) :: map
  def listeners!(listeners, ip, tcp) do
    Validate.check!(is_map(listeners), ":listeners must be a map from listener names to ports or keyword lists")

    Map.new(listeners, fn {name, entry} ->
      Validate.check!(is_binary(name) and name =~ ~r/\A[a-z0-9_-]+\z/, ":listeners names must match [a-z0-9_-]+")
      {name, Listener.build!(name, entry, ip, tcp)}
    end)
  end

  @doc false
  @spec oidc!(term) :: map
  def oidc!(opts) do
    oidc = Validate.settings!(opts, Defaults.oidc(), :oidc)

    Validate.check!(
      oidc.error_backoff_ms <= oidc.min_refresh_ms,
      ":oidc :error_backoff_ms must not exceed :min_refresh_ms"
    )

    oidc
  end

  @doc false
  @spec calls!(term) :: map
  def calls!(opts), do: Validate.limits!(opts, Defaults.calls(), :calls)

  @doc false
  @spec sockets!(term) :: map
  def sockets!(opts), do: Validate.limits!(opts, Defaults.sockets(), :sockets)

  @doc false
  @spec channels!(term) :: map
  def channels!(opts), do: Validate.limits!(opts, Defaults.channels(), :channels)

  @doc false
  @spec private_hosts!(term) :: list
  def private_hosts!(entries) do
    Validate.check!(is_list(entries), ":allow_private_hosts must be a list of host names, IP addresses or CIDR blocks")
    Enum.map(entries, &parse_private_host!/1)
  end

  defp pop_if_keyword(opts, key) do
    if Keyword.keyword?(opts), do: Keyword.pop(opts, key), else: {nil, opts}
  end

  defp queue_wait!(nil, default), do: default
  defp queue_wait!(value, _default) when value in [0, :infinity], do: :infinity
  defp queue_wait!(value, _default) when is_integer(value) and value > 0, do: value
  defp queue_wait!(_, _), do: raise(ArgumentError, ":http :queue_wait_ms must be a positive integer, 0 or :infinity")

  defp valid_origins?(nil), do: true
  defp valid_origins?([_ | _] = origins), do: Enum.all?(origins, &(is_binary(&1) and &1 != ""))
  defp valid_origins?(_), do: false

  defp parse_private_host!(entry) do
    case Egress.parse_entry(entry) do
      {:ok, parsed} -> parsed
      :error -> raise ArgumentError, ":allow_private_hosts: invalid entry #{inspect(entry)}"
    end
  end
end
