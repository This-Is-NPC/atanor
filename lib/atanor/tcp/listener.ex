defmodule Atanor.TCP.Listener do
  @moduledoc false
  # One operator `listeners:` entry (design §7.3): the address it binds, the
  # server that runs it and its TLS mode. The shape is validated by
  # `Atanor.Config`, which raises `ArgumentError` through `build!/4`.

  alias Atanor.TCP.TLS

  defstruct [:name, :port, :ip, :protocol, :tls_mode, :tls, :acceptors, :max_connections, :workers]

  @type t :: %__MODULE__{
          name: String.t(),
          port: :inet.port_number(),
          ip: :inet.ip_address(),
          protocol: :thousand_island | :ranch,
          tls_mode: nil | :implicit | :starttls,
          tls: map | nil,
          acceptors: pos_integer,
          max_connections: pos_integer,
          workers: [String.t()] | nil
        }

  @protocols [:thousand_island, :ranch]
  @tls_modes [nil, :implicit, :starttls]
  @keys [:port, :ip, :protocol, :tls_mode, :tls, :acceptors, :max_connections, :workers]

  @doc """
  Builds a listener from an integer port or a keyword list. `ingress_ip` is
  the default of `:ip`, and `tcp` supplies the defaults of `:acceptors` and
  `:max_connections`. `:workers`, a list of worker names, says which workers may
  claim the listener (default: any, like an absent `hosts:`). `:ip` is an IPv4 or IPv6 address tuple, or a string
  such as `"127.0.0.2"` or `"::1"`, which is parsed here.
  """
  @spec build!(String.t(), term, :inet.ip_address(), map) :: t
  def build!(name, port, ingress_ip, tcp) when is_integer(port), do: build!(name, [port: port], ingress_ip, tcp)

  def build!(name, opts, ingress_ip, tcp) when is_list(opts) do
    check_keys!(name, opts)
    attrs = extract_attrs(name, opts, ingress_ip, tcp)
    validate_attrs!(name, attrs)

    %__MODULE__{
      name: name,
      port: attrs.port,
      ip: attrs.ip,
      protocol: attrs.protocol,
      tls_mode: attrs.tls_mode,
      tls: if(attrs.tls, do: TLS.build!(name, attrs.tls)),
      acceptors: attrs.acceptors,
      max_connections: attrs.max_connections,
      workers: attrs.workers
    }
  end

  def build!(name, _other, _ingress_ip, _tcp),
    do: raise(ArgumentError, ":listeners entry #{inspect(name)}: invalid entry")

  defp check_keys!(name, opts) do
    check!(Keyword.keyword?(opts), name, "must be an integer port or a keyword list")

    case Keyword.keys(opts) -- @keys do
      [] -> :ok
      unknown -> raise ArgumentError, ":listeners entry #{inspect(name)}: unknown options #{inspect(unknown)}"
    end
  end

  defp extract_attrs(name, opts, ingress_ip, tcp) do
    %{
      port: Keyword.get(opts, :port),
      ip: ip!(name, Keyword.get(opts, :ip, ingress_ip)),
      protocol: Keyword.get(opts, :protocol, :thousand_island),
      tls_mode: Keyword.get(opts, :tls_mode),
      tls: Keyword.get(opts, :tls),
      acceptors: Keyword.get(opts, :acceptors, tcp.acceptors),
      max_connections: Keyword.get(opts, :max_connections, tcp.max_connections),
      workers: Keyword.get(opts, :workers)
    }
  end

  defp validate_attrs!(name, attrs) do
    check!(
      is_integer(attrs.port) and attrs.port in 0..65_535,
      name,
      ":port is required and must be an integer from 0 to 65535"
    )

    check!(attrs.protocol in @protocols, name, ":protocol must be :thousand_island or :ranch")
    check!(attrs.tls_mode in @tls_modes, name, ":tls_mode must be :implicit or :starttls")
    check!(positive_integer?(attrs.acceptors), name, ":acceptors must be a positive integer")
    check!(positive_integer?(attrs.max_connections), name, ":max_connections must be a positive integer")
    check!(attrs.acceptors <= attrs.max_connections, name, ":acceptors must not exceed :max_connections")

    check!(
      is_nil(attrs.workers) or (is_list(attrs.workers) and Enum.all?(attrs.workers, &is_binary/1)),
      name,
      ":workers must be a list of worker names"
    )

    validate_tls_pair!(name, attrs.tls_mode, attrs.tls)
  end

  defp validate_tls_pair!(name, tls_mode, nil) when tls_mode != nil,
    do: raise(ArgumentError, ":listeners entry #{inspect(name)}: :tls_mode needs :tls")

  defp validate_tls_pair!(name, nil, tls) when tls != nil,
    do: raise(ArgumentError, ":listeners entry #{inspect(name)}: :tls needs :tls_mode (:implicit or :starttls)")

  defp validate_tls_pair!(_name, _tls_mode, _tls), do: :ok

  defp ip!(name, ip) when is_binary(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, address} -> address
      {:error, _} -> bad_ip!(name)
    end
  end

  defp ip!(name, ip) when is_tuple(ip) do
    if is_list(:inet.ntoa(ip)), do: ip, else: bad_ip!(name)
  end

  defp ip!(name, _ip), do: bad_ip!(name)

  @spec bad_ip!(term) :: no_return
  defp bad_ip!(name),
    do: raise(ArgumentError, ":listeners entry #{inspect(name)}: :ip must be an IPv4 or IPv6 address (tuple or string)")

  defp positive_integer?(value), do: is_integer(value) and value > 0

  defp check!(true, _name, _message), do: :ok

  defp check!(false, name, message),
    do: raise(ArgumentError, ":listeners entry #{inspect(name)}: #{message}")
end
