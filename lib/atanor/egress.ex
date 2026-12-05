defmodule Atanor.Egress do
  @moduledoc """
  Address policy for outbound HTTP (design §4). A host is resolved before
  connecting, and the request goes to an address that was checked: when any
  resolved address is private, loopback, link-local, multicast or
  unspecified, the request is refused unless the operator's
  `allow_private_hosts` permits it.

  `allow_private_hosts` entries are a host name (every address of that name is
  permitted) or a CIDR block or IP address (`"10.0.0.0/8"`, `"::1"`).

  `redirect/2` decides the next hop of a redirect: it never leaves https and
  it drops credentials when the origin changes.
  """

  alias Atanor.Egress.Stream, as: EgressStream
  alias Atanor.{Request, Response}

  import Bitwise

  @type entry :: {:host, String.t()} | {:cidr, :inet.ip_address(), 0..128}

  @blocked_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]
  # `::/96` holds `::` and `::1` and the IPv4-compatible addresses; Teredo (`2001::/32`) and the local-use
  # NAT64 prefix (`64:ff9b:1::/48`) hide an address that cannot be judged.
  @blocked_v6 [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 96},
    {{0x64, 0xFF9B, 1, 0, 0, 0, 0, 0}, 48},
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 32},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @doc "Parses an `allow_private_hosts` entry."
  @spec parse_entry(term) :: {:ok, entry} | :error
  def parse_entry(entry) when is_binary(entry) do
    case String.split(entry, "/") do
      [one] -> single(one)
      [ip, len] -> cidr(ip, len)
      _ -> :error
    end
  end

  def parse_entry(_), do: :error

  @doc """
  Resolves `host` and returns the address to connect to. Errors:
  `{:unresolved, host}` and `{:private_address, host, ip}`.
  """
  @spec resolve(String.t(), [entry], timeout) ::
          {:ok, :inet.ip_address()} | {:error, {:unresolved, String.t()} | {:private_address, String.t(), String.t()}}
  def resolve(host, permitted, timeout \\ 5_000) do
    case addresses(host, timeout) do
      [] ->
        {:error, {:unresolved, host}}

      [first | _] = addresses ->
        case Enum.find(addresses, &(blocked?(&1) and not permitted?(host, &1, permitted))) do
          nil -> {:ok, first}
          ip -> {:error, {:private_address, host, ip |> :inet.ntoa() |> to_string()}}
        end
    end
  end

  @doc "Whether the address is in a range that outbound HTTP refuses by default."
  @spec blocked?(:inet.ip_address()) :: boolean
  def blocked?({_, _, _, _} = ip), do: Enum.any?(@blocked_v4, &in_cidr?(ip, &1))

  # IPv4-mapped, NAT64 and 6to4 addresses carry an IPv4 address that is judged on its own.
  def blocked?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}), do: blocked?(embedded(hi, lo))
  def blocked?({0x64, 0xFF9B, 0, 0, 0, 0, hi, lo}), do: blocked?(embedded(hi, lo))
  def blocked?({0x2002, hi, lo, _, _, _, _, _}), do: blocked?(embedded(hi, lo))
  def blocked?({_, _, _, _, _, _, _, _} = ip), do: Enum.any?(@blocked_v6, &in_cidr?(ip, &1))

  @credentials ~w(authorization cookie proxy-authorization)
  @default_ports %{"http" => 80, "https" => 443}

  @doc """
  The request to send after `response`: `{:ok, request}`, `nil` when the
  response is not a redirect with a location, or `{:error, :insecure_redirect}`
  for a redirect from https to http. A 301, 302 or 303 becomes a GET without a
  body. The request keeps its credential headers (`authorization`, `cookie`,
  `proxy-authorization`) only within its origin.
  """
  @spec redirect(Response.t(), Request.t()) :: {:ok, Request.t()} | nil | {:error, :insecure_redirect}
  def redirect(%Response{status: status, headers: headers}, %Request{} = request)
      when status in [301, 302, 303, 307, 308] do
    with {_, location} <- List.keyfind(headers, "location", 0) do
      next = redirected_request(request, location, status in [307, 308])
      finalize_redirect(request, next)
    end
  end

  def redirect(_, _), do: nil

  defp redirected_request(%Request{} = request, location, keep?) do
    uri = URI.merge(URI.parse("#{request.scheme}://#{request.host}:#{request.port}#{request.path}"), location)

    %Request{
      request
      | method: if(keep?, do: request.method, else: "GET"),
        body: if(keep?, do: request.body, else: ""),
        scheme: uri.scheme,
        host: uri.host || "",
        port: uri.port,
        path: uri.path || "/",
        query: uri.query || ""
    }
  end

  defp finalize_redirect(%Request{scheme: "https"}, %Request{scheme: scheme}) when scheme != "https",
    do: {:error, :insecure_redirect}

  defp finalize_redirect(request, next) do
    if origin(next) == origin(request) do
      {:ok, next}
    else
      {:ok,
       %Request{
         next
         | headers: Enum.reject(next.headers, fn {name, _} -> String.downcase(name) in @credentials end)
       }}
    end
  end

  @doc "Milliseconds left until `limits.deadline` (a monotonic time in milliseconds)."
  @spec remaining(%{required(:deadline) => integer, optional(any) => any}) :: non_neg_integer
  def remaining(%{deadline: deadline}) when is_integer(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  @type limits :: %{deadline: integer, max_bytes: pos_integer}
  @type stream_meta :: %{status: 100..599, headers: [{String.t(), String.t()}]}

  @doc """
  Sends `request` to `address` (an IP address, or a host name) and reads the
  answer, which is never followed. The name of the request goes in the Host
  header and the TLS handshake. A connection serves one request, so no pool is
  keyed by the names a worker may reach. The body is read while the deadline
  and `limits.max_bytes` hold: `{:error, :timeout}` or `{:error,
  :response_too_large}` end it.
  """
  @spec send_request(Request.t(), :inet.ip_address() | String.t(), limits) ::
          {:ok, Response.t()} | {:error, term}
  def send_request(%Request{} = r, ip, limits) do
    with {:ok, stream} <- open_stream(r, ip, limits) do
      collect_stream(stream, [])
    end
  end

  @doc """
  Sends `request` to `address` (an IP address, or a host name) and streams its
  response body chunks to `fun`, which returns `:cont`, `:ok`, or `:halt`.
  Redirects are not followed. Enforces `limits.deadline` and cumulative
  `limits.max_bytes`, and always closes the underlying Mint connection.
  """
  @spec fetch_stream(Request.t(), :inet.ip_address() | String.t(), limits, (binary -> :cont | :ok | :halt)) ::
          {:ok, stream_meta} | {:error, term}
  def fetch_stream(%Request{} = r, ip, limits, fun) when is_function(fun, 1) do
    with {:ok, stream} <- open_stream(r, ip, limits) do
      consume_stream(stream, fun)
    end
  end

  @doc """
  Opens a streaming HTTP request to `address` (an IP address, or a host name)
  and reads only until the final response status and headers arrive. The caller
  pulls chunks with `next_chunk/1` (or enumerates the stream) and closes it
  with `close_stream/1`.
  """
  @spec open_stream(Request.t(), :inet.ip_address() | String.t(), limits) ::
          {:ok, EgressStream.t()} | {:error, term}
  def open_stream(%Request{} = r, ip, limits) do
    case remaining(limits) do
      0 ->
        {:error, :timeout}

      wait ->
        connect_and_send(r, ip, limits, wait)
    end
  end

  @doc """
  Reads the next non-empty chunk from an open `Atanor.Egress.Stream`, enforcing
  `limits.deadline` and cumulative `limits.max_bytes`. Closes the Mint
  connection automatically on `:done` or `{:error, reason}`.
  """
  @spec next_chunk(EgressStream.t()) ::
          {:chunk, binary, EgressStream.t()} | {:done, EgressStream.t()} | {:error, term}
  def next_chunk(%EgressStream{done: true} = stream), do: {:done, stream}
  def next_chunk(%EgressStream{buffer: [_ | _] = parts} = stream), do: consume_body(parts, stream)

  def next_chunk(%EgressStream{conn: conn, limits: limits} = stream) do
    case remaining(limits) do
      0 ->
        close_stream(stream)
        {:error, :timeout}

      wait ->
        recv_body(conn, wait, stream)
    end
  end

  @doc "Consumes an open `Atanor.Egress.Stream` through `fun`, closing the connection when done, halted, or on error."
  @spec consume_stream(EgressStream.t(), (binary -> :cont | :ok | :halt)) :: {:ok, stream_meta} | {:error, term}
  def consume_stream(%EgressStream{} = stream, fun) when is_function(fun, 1) do
    case next_chunk(stream) do
      {:chunk, data, next_stream} ->
        run_chunk_callback(next_stream, data, fun)

      {:done, _closed} ->
        {:ok, %{status: stream.status, headers: stream.headers}}

      {:error, _} = error ->
        error
    end
  end

  @doc "Closes the Mint connection behind an `Atanor.Egress.Stream`. Safe to call more than once."
  @spec close_stream(EgressStream.t()) :: :ok
  def close_stream(%EgressStream{conn: nil}), do: :ok

  def close_stream(%EgressStream{conn: conn}) do
    {:ok, _} = Mint.HTTP.close(conn)
    :ok
  end

  defp connect_and_send(%Request{} = r, ip, limits, wait) do
    default? = Map.get(@default_ports, r.scheme) == r.port
    host_header = if default?, do: r.host, else: "#{r.host}:#{r.port}"
    headers = [{"host", host_header} | Enum.reject(r.headers, fn {name, _} -> String.downcase(name) == "host" end)]
    target = if r.query == "", do: r.path, else: r.path <> "?" <> r.query
    options = [hostname: r.host, mode: :passive, protocols: [:http1], transport_opts: [timeout: wait]]

    case Mint.HTTP.connect(String.to_existing_atom(r.scheme), ip, r.port, options) do
      {:ok, conn} ->
        send_head(conn, r.method, target, headers, if(r.body == "", do: nil, else: r.body), limits)

      {:error, exception} ->
        mint_error(exception)
    end
  end

  defp send_head(conn, method, target, headers, body, limits) do
    case Mint.HTTP.request(conn, method, target, headers, body) do
      {:ok, conn, ref} ->
        read_head(conn, ref, nil, [], limits)

      {:error, conn, exception} ->
        {:ok, _} = Mint.HTTP.close(conn)
        mint_error(exception)
    end
  end

  defp read_head(conn, ref, status, headers, limits) do
    case remaining(limits) do
      0 ->
        {:ok, _} = Mint.HTTP.close(conn)
        {:error, :timeout}

      wait ->
        recv_head(conn, ref, status, headers, limits, wait)
    end
  end

  defp recv_head(conn, ref, status, headers, limits, wait) do
    case Mint.HTTP.recv(conn, 0, wait) do
      {:ok, conn, parts} ->
        consume_head(parts, conn, ref, status, headers, limits)

      {:error, conn, exception, _} ->
        {:ok, _} = Mint.HTTP.close(conn)
        mint_error(exception)
    end
  end

  defp consume_head([], conn, ref, status, headers, limits),
    do: read_head(conn, ref, status, headers, limits)

  defp consume_head([{:status, ref, code} | rest], conn, ref, _status, headers, limits),
    do: consume_head(rest, conn, ref, code, headers, limits)

  defp consume_head([{:headers, ref, _} | rest], conn, ref, status, _headers, limits) when status in 100..199,
    do: consume_head(rest, conn, ref, nil, [], limits)

  defp consume_head([{:headers, ref, more} | rest], conn, ref, status, headers, limits) when is_integer(status) do
    {:ok,
     %EgressStream{
       status: status,
       headers: headers ++ more,
       conn: conn,
       ref: ref,
       limits: limits,
       buffer: rest
     }}
  end

  defp consume_head([{:error, ref, exception} | _], conn, ref, _status, _headers, _limits) do
    {:ok, _} = Mint.HTTP.close(conn)
    mint_error(exception)
  end

  defp consume_head([{:done, ref} | _], conn, ref, _status, _headers, _limits) do
    {:ok, _} = Mint.HTTP.close(conn)
    {:error, {:fetch_failed, "unexpected end of response"}}
  end

  defp recv_body(conn, wait, stream) do
    case Mint.HTTP.recv(conn, 0, wait) do
      {:ok, conn, parts} ->
        consume_body(parts, %{stream | conn: conn})

      {:error, conn, exception, _} ->
        {:ok, _} = Mint.HTTP.close(conn)
        mint_error(exception)
    end
  end

  defp consume_body([], stream), do: next_chunk(%{stream | buffer: []})

  defp consume_body([{:data, ref, <<>>} | rest], %EgressStream{ref: ref} = stream),
    do: consume_body(rest, %{stream | buffer: rest})

  defp consume_body([{:data, ref, data} | _], %EgressStream{ref: ref, bytes: bytes, limits: %{max_bytes: max}} = stream)
       when bytes + byte_size(data) > max do
    close_stream(stream)
    {:error, :response_too_large}
  end

  defp consume_body([{:data, ref, data} | rest], %EgressStream{ref: ref, bytes: bytes} = stream),
    do: {:chunk, data, %{stream | buffer: rest, bytes: bytes + byte_size(data)}}

  defp consume_body([{:headers, ref, _trailers} | rest], %EgressStream{ref: ref} = stream),
    do: consume_body(rest, %{stream | buffer: rest})

  defp consume_body([{:done, ref} | _], %EgressStream{ref: ref} = stream) do
    close_stream(stream)
    {:done, %{stream | conn: nil, buffer: [], done: true}}
  end

  defp consume_body([{:error, ref, exception} | _], %EgressStream{ref: ref} = stream) do
    close_stream(stream)
    mint_error(exception)
  end

  defp collect_stream(stream, acc) do
    case next_chunk(stream) do
      {:chunk, data, next_stream} ->
        collect_stream(next_stream, [acc, data])

      {:done, _closed} ->
        {:ok, %Response{status: stream.status, headers: stream.headers, body: IO.iodata_to_binary(acc)}}

      {:error, _} = error ->
        error
    end
  end

  defp run_chunk_callback(next_stream, data, fun) do
    result =
      try do
        fun.(data)
      catch
        kind, reason ->
          close_stream(next_stream)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    if result == :halt do
      close_stream(next_stream)
      {:ok, %{status: next_stream.status, headers: next_stream.headers}}
    else
      consume_stream(next_stream, fun)
    end
  end

  defp mint_error(%Mint.TransportError{reason: :timeout}), do: {:error, :timeout}
  defp mint_error(exception), do: {:error, {:fetch_failed, Exception.message(exception)}}

  defp origin(%Request{scheme: scheme, host: host, port: port}), do: {scheme, String.downcase(host), port}

  defp embedded(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  defp permitted?(host, ip, permitted) do
    Enum.any?(permitted, fn
      {:host, name} -> name == host
      {:cidr, _, _} = cidr -> in_cidr?(ip, cidr)
    end)
  end

  defp addresses(host, timeout) do
    case parse_ip(host) do
      {:ok, ip} ->
        [ip]

      :error ->
        name = String.to_charlist(host)
        Enum.uniq(lookup(name, :inet, timeout) ++ lookup(name, :inet6, timeout))
    end
  end

  defp lookup(name, family, timeout) do
    case :inet.getaddrs(name, family, timeout) do
      {:ok, list} -> list
      {:error, _} -> []
    end
  end

  defp parse_ip(string) do
    case :inet.parse_strict_address(String.to_charlist(string)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> :error
    end
  end

  defp single(entry) do
    case parse_ip(entry) do
      {:ok, addr} -> {:ok, {:cidr, addr, bits(addr)}}
      :error -> if entry =~ ~r/\A[a-z0-9.-]+\z/, do: {:ok, {:host, entry}}, else: :error
    end
  end

  defp cidr(ip, len) do
    with {:ok, addr} <- parse_ip(ip),
         {bits, ""} <- Integer.parse(len),
         true <- bits in 0..bits(addr) do
      {:ok, {:cidr, addr, bits}}
    else
      _ -> :error
    end
  end

  defp bits(addr), do: tuple_size(addr) * if(tuple_size(addr) == 4, do: 8, else: 16)

  defp in_cidr?(ip, {:cidr, base, bits}) when tuple_size(ip) == tuple_size(base) do
    shift = bits(base) - bits
    to_int(ip) >>> shift == to_int(base) >>> shift
  end

  defp in_cidr?(ip, {base, bits}), do: in_cidr?(ip, {:cidr, base, bits})
  defp in_cidr?(_, _), do: false

  defp to_int(ip) do
    width = if tuple_size(ip) == 4, do: 8, else: 16
    ip |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> acc <<< width ||| part end)
  end
end
