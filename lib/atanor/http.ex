defmodule Atanor.HTTP do
  @moduledoc """
  HTTP ingress (design §7.1). A request is matched to a route, its deployment
  is resolved once and carried in the env until the response is written
  (guarantee D1).

  A request that asks for a WebSocket upgrade on a route of a worker with
  `handle_ws/3` is accepted if the worker's `ws_init/2` accepts it. Plug
  workers upgrade through the Plug itself.

  Failures never leak internals: no route is a 404, an oversized body a 413,
  a worker that crashes or returns something else a 500, all with a JSON body.
  A node that is out of memory or already serves `:http`'s `:max_in_flight`
  requests refuses first, with a 503 `overloaded` (`Atanor.Admission`). A request that waits longer than
  `:queue_wait_ms` for its handler or its cells is a 503 `overloaded` with reason `queue_timeout`.
  Expected unavailability is a 503 with the reason and `Retry-After`
  (`:http`'s `:retry_after_s`, design §8.4); a worker that mapped the error to
  5xx still gets the 503.
  """
  @behaviour Plug

  import Plug.Conn

  alias Atanor.{Admission, Auth, Cell, Dispatch, Env, Registry, Request, Response, Route, Telemetry, Workers}
  alias Atanor.Diagnostics.Breadcrumb
  alias Atanor.HTTP.{Deadline, Socket, Stream}

  @rejections %{400 => "bad_request", 403 => "forbidden", 404 => "not_found", 413 => "payload_too_large"}

  @impl true
  def init(opts), do: Keyword.fetch!(opts, :name)

  @impl true
  def call(conn, name) do
    config = Registry.config(name)
    # The headers are read: their deadline is over, the body has its own.
    Deadline.clear()

    case Admission.enter(name) do
      :ok ->
        try do
          admitted(conn, name, config)
        after
          Admission.leave(name)
          # A connection serves many requests in one process: what one call recorded is not the next one's.
          Cell.clear_unknown()
          Cell.clear_unavailable()
        end

      {:refuse, reason} ->
        # Before the route, the token and the body: a refused request costs almost nothing.
        refuse(conn, reason, config)
    end
  end

  defp refuse(conn, reason, config) do
    :telemetry.execute([:atanor, :http, :reject], %{count: 1}, %{
      reason: reason,
      status: 503,
      host: conn.host,
      worker: nil
    })

    unavailable(conn, "overloaded", Atom.to_string(reason), config.http.retry_after_s)
  end

  defp admitted(conn, name, config) do
    case Route.canonical(conn.host, conn.request_path, config.http) do
      {:ok, host, path} ->
        conn = canonical(conn, host, path)

        case Registry.match(name, host, path) do
          {:ok, deployment, _route} -> authorize(conn, name, config, deployment)
          :error -> reject(conn, 404, :no_route)
        end

      {:error, reason} ->
        reject(conn, 400, reason)
    end
  end

  # Routing, authorization and the worker see one request: workers that decode the path (a Plug router) get
  # the canonical segments.
  defp canonical(conn, host, path) do
    %{
      conn
      | host: host,
        request_path: path,
        path_info: for(segment <- String.split(path, "/"), segment != "", do: segment)
    }
  end

  # A protected route (design §7.5) answers without calling the worker unless the token is valid. The claims
  # header is Atanor's: every copy the client sent is dropped.
  defp authorize(conn, name, config, deployment) do
    conn = %{conn | req_headers: Auth.strip_claims(conn.req_headers)}
    env = Env.new(name, deployment)

    case Auth.check(name, config, conn.host, conn.request_path, conn.req_headers) do
      :open -> dispatch(conn, env, config)
      {:ok, claims} -> dispatch(put_req_header(conn, Auth.claims_header(), Auth.encode_claims(claims)), env, config)
      {:reject, status, challenge, error, reason} -> deny(conn, env, config, {status, challenge, error, reason})
    end
  end

  # A Plug reads its own body, so the deadline covers the reads it makes.
  defp dispatch(conn, %Env{deployment: %{plug?: true}} = env, config),
    do: Deadline.within(config.http.body_timeout_ms, fn -> serve_plug(conn, env) end)

  defp dispatch(conn, env, config), do: serve(conn, env, config)

  defp deny(conn, env, config, {status, challenge, error, reason}) do
    meta = %{reason: reason, status: status, host: conn.host, worker: Env.worker(env)}
    :telemetry.execute([:atanor, :auth, :reject], %{count: 1}, meta)

    conn =
      if challenge, do: put_resp_header(conn, "www-authenticate", challenge), else: conn

    conn =
      if status == 503 do
        Admission.refuse_unavailable(config.name, reason)
        put_resp_header(conn, "retry-after", Integer.to_string(config.http.retry_after_s))
      else
        conn
      end

    json(conn, status, error || "unauthorized")
  end

  defp serve(conn, %Env{deployment: deployment} = env, config) do
    cond do
      deployment.ws? and upgrade?(conn) -> serve_socket(conn, env, config)
      deployment.request? -> serve_request(conn, env, config)
      true -> reject(conn, 404, :no_handler)
    end
  end

  defp upgrade?(conn), do: Enum.any?(get_req_header(conn, "upgrade"), &(String.downcase(&1) == "websocket"))

  # The slot is given up while the client sends the body, which is not the node working, and taken again
  # after: a slow client holds a connection, not a slot. The read has an absolute deadline.
  defp serve_request(conn, env, config) do
    if body?(conn) do
      Admission.leave(config.name)
      read = read(conn, config)

      case Admission.enter(config.name) do
        :ok -> served(read, conn, env, config)
        {:refuse, reason} -> refuse(conn, reason, config)
      end
    else
      served(read(conn, config), conn, env, config)
    end
  end

  defp body?(conn) do
    get_req_header(conn, "transfer-encoding") != [] or
      Enum.any?(get_req_header(conn, "content-length"), &(&1 != "0"))
  end

  defp read(conn, config) do
    Deadline.within(config.http.body_timeout_ms, fn ->
      read_body(conn,
        length: config.max_body_bytes,
        read_length: config.max_body_bytes,
        read_timeout: config.http.read_timeout_ms
      )
    end)
  end

  defp served({:ok, body, conn}, _orig_conn, env, config) do
    request = request(conn, body)

    with {:ok, cell, consistency} <- route(env, request),
         {:ok, response} <- Dispatch.execute(%{env | consistency: consistency}, cell, {:http, request}) do
      write(conn, response, config, env)
    else
      {:error, reason} -> failure(conn, reason, config)
    end
  end

  defp served({:more, _, conn}, _orig_conn, env, _config), do: reject(conn, 413, :payload_too_large, env)
  defp served({:error, _}, conn, env, _config), do: reject(conn, 400, :bad_request, env)

  defp failure(conn, :invalid_key, _config), do: json(conn, 400, "invalid_key")

  # A call that the node refused after admitting the request: the reason names the gate (`Atanor.Unavailable.cause/1`).
  defp failure(conn, :overloaded, config) do
    cause = Cell.overload_cause() || :overloaded

    cond do
      # `wake_gate` is counted where the wake is refused, once per call (`Atanor.Cell`).
      cause == :wake_gate -> :ok
      cause in Admission.call_causes() -> Admission.refuse_call(config.name, cause)
      true -> Admission.refuse_unavailable(config.name, :overloaded_unattributed)
    end

    reject_503(conn, config, "overloaded", cause)
  end

  # A refusal of the node itself before the handler ran (the wake gate, the deadline) names its gate too.
  defp failure(conn, {:unavailable, :overloaded}, config), do: failure(conn, :overloaded, config)

  defp failure(conn, {:unavailable, reason}, config) do
    Admission.refuse_unavailable(config.name, reason)
    reject_503(conn, config, "unavailable", reason)
  end

  # A configuration error, not unavailability: no `Retry-After`, a repeat fails the same way (design §8.4).
  defp failure(conn, {:foreign_store, _node}, _config),
    do: json(conn, 500, %{error: "foreign_store", reason: "foreign_store"})

  defp failure(conn, :unknown_outcome, config) do
    Admission.refuse_unavailable(config.name, :unknown_outcome)
    reject_503(conn, config, "unknown_outcome", :unknown_outcome)
  end

  defp failure(conn, {:limit, :timeout}, _config), do: json(conn, 504, "timeout")
  defp failure(conn, {:limit, _}, _config), do: json(conn, 500, "limit_exceeded")
  defp failure(conn, _reason, _config), do: json(conn, 500, "internal_error")

  # A 503 after the request was admitted: the event, then the answer.
  defp reject_503(conn, config, error, reason) do
    :telemetry.execute([:atanor, :http, :reject], %{count: 1}, %{
      reason: reason,
      status: 503,
      host: conn.host,
      worker: nil
    })

    unavailable(conn, error, reason_name(reason), config.http.retry_after_s)
  end

  defp unavailable(conn, error, reason, retry_after_s) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after_s))
    |> json(503, %{error: error, reason: reason})
  end

  defp reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_name(reason), do: inspect(reason)

  defp serve_socket(conn, env, config) do
    if origin_allowed?(conn, config.websocket.allowed_origins) do
      upgrade_socket(conn, env, config)
    else
      reject(conn, 403, :origin_not_allowed, env)
    end
  end

  # No list: any origin. A request without `Origin` is not from a browser page, which is what the list guards.
  defp origin_allowed?(_conn, nil), do: true

  defp origin_allowed?(conn, allowed) do
    case get_req_header(conn, "origin") do
      [] -> true
      [origin] -> String.downcase(origin) in allowed
      _ -> false
    end
  end

  defp upgrade_socket(conn, env, config) do
    request = request(conn, "")

    # The bound of `route_key/2` is for plain requests: a socket is served by the owner.
    case route(env, request) do
      {:ok, cell, _consistency} ->
        case Dispatch.execute(env, cell, {:ws_init, request}) do
          {:ok, {:ok, worker}} -> upgrade(conn, config, %{env: env, cell: cell, worker: worker})
          {:ok, {:reject, response}} -> write(conn, response, config, env)
          {:error, reason} -> failure(conn, reason, config)
        end

      {:error, reason} ->
        failure(conn, reason, config)
    end
  end

  defp upgrade(conn, config, arg) do
    options = [
      timeout: config.websocket.idle_timeout_ms,
      max_frame_size: config.websocket.max_frame_bytes,
      compress: config.websocket.compress
    ]

    WebSockAdapter.upgrade(conn, Socket, Map.put(arg, :expires_at, token_expiry(conn)), options)
  end

  # The `exp` (seconds) of the verified token of a protected route, which the socket must not outlive.
  defp token_expiry(conn) do
    with [value | _] <- get_req_header(conn, Auth.claims_header()),
         {:ok, %{"exp" => exp}} when is_number(exp) <- Auth.decode_claims(value) do
      exp
    else
      _ -> nil
    end
  end

  # No routing key means the work is not bound to a cell.
  defp route(env, request) do
    case Dispatch.route(env, request) do
      {:ok, _cell, _consistency} = routed -> routed
      :none -> {:ok, nil, :strong}
      {:error, _} = error -> error
    end
  end

  defp request(conn, body) do
    %Request{
      method: conn.method,
      scheme: Atom.to_string(conn.scheme),
      host: conn.host,
      port: conn.port,
      path: conn.request_path,
      query: conn.query_string,
      headers: conn.req_headers,
      body: body
    }
  end

  defp write(conn, %Response{body: {:stream, _}} = response, config, env),
    do: Stream.serve(conn, response, config, deployment: env.deployment)

  defp write(conn, %Response{status: status, headers: headers, body: body}, _config, _env) do
    conn = Enum.reduce(headers, conn, fn {name, value}, conn -> put_resp_header(conn, String.downcase(name), value) end)
    send_resp(conn, status, body)
  end

  defp serve_plug(conn, %Env{} = env) do
    result =
      Breadcrumb.callback(
        env.instance,
        %{kind: "http", worker: Env.worker(env), deployment: env.deployment.id, cell: nil},
        fn -> Telemetry.call(env, nil, :plug, false, fn -> run_plug(conn, env) end) end
      )

    case result do
      {_, conn} -> conn
    end
  end

  # `{:ok, conn}` when the Plug answered, `{:error, conn}` when it failed.
  defp run_plug(conn, %Env{deployment: deployment} = env) do
    {plug, opts} = deployment.module.plug(env)
    result = plug.call(put_private(conn, :atanor, env), plug.init(opts))

    case result do
      %Plug.Conn{state: state} = conn when state in [:sent, :chunked, :upgraded, :file] ->
        {:ok, conn}

      %Plug.Conn{} = other ->
        # Not `inspect(other)`: it prints the request headers, Authorization among them.
        Workers.log(deployment, "returned an unsent conn", "#{other.method} #{other.request_path} (#{other.state})")
        {:error, json(conn, 500, "internal_error")}

      other ->
        Workers.log(deployment, "returned a non-conn", inspect(other, limit: 5, printable_limit: 80))
        {:error, json(conn, 500, "internal_error")}
    end
  catch
    kind, reason ->
      Workers.log(deployment, "crashed", Workers.format_crash(kind, reason, __STACKTRACE__))
      {:error, if(conn.state == :unset, do: json(conn, 500, "internal_error"), else: conn)}
  end

  # A request the ingress answers without calling the worker.
  defp reject(conn, status, reason, env \\ nil) do
    meta = %{reason: reason, status: status, host: conn.host, worker: env && Env.worker(env)}
    :telemetry.execute([:atanor, :http, :reject], %{count: 1}, meta)
    json(conn, status, Map.fetch!(@rejections, status))
  end

  defp json(conn, status, error) when is_binary(error), do: json(conn, status, %{error: error})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
