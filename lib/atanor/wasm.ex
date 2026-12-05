defmodule Atanor.Wasm do
  @moduledoc """
  WASM workers (design §3.2, §14): components implementing
  `wasi:http/incoming-handler`, run by Wasmtime inside `native/atanor_wasm`.
  A component also exports `atanor:worker/alarm-handler` when its manifest
  grants alarms, `atanor:worker/socket-handler` to serve WebSockets, and
  `atanor:worker/job-handler` for jobs.

  `build/2` compiles a manifest's component (cached by hash), checks that its
  imports are granted by the manifest and that it exports the handlers the
  grants need, and returns the deployment. `invoke/3` runs one request, and
  `execute/2` one alarm, job or WebSocket call, each in a fresh instance under
  the limits of the manifest and the node settings.

  ## Node settings

  Application environment `:atanor, :wasm`, read when the first instance
  starts and fixed for the VM:

    * `:threads` - pinned OS worker threads and guests that execute CPU at once
      (default: the logical processors, at most the CPU quota of the container,
      rounded up). A guest that waits (sleeps, polls, waits for a host call, an
      outbound response or a worker it called) parks on its worker's `LocalSet`
      and does not count.
    * `:max_calls` - calls in flight that are not waiting (default: 4 per thread,
      at least `:threads`).
    * `:max_waiting` - guests that wait without holding a call slot, so they do
      not count against `:max_calls` or `:worker_calls` (default: what the node's
      memory fits, `waiting_budget / waiting_bytes`, 1 to 256, see `Atanor.Memory`;
      2 per thread when the node has no memory limit). The settings are fixed for
      the VM by the first node that starts, so the limit of that node derives them.
      Each holds an instance slot of its own and parks on a worker thread without
      spawning an extra OS thread; a guest that waits above this number keeps its
      call slot, as it would without the setting.
    * `:max_nested_calls` - calls that guests make to other workers, in flight
      at once. They skip the regular queue and run on the same bounded worker
      pool with priority, so they never deadlock behind their callers (default:
      1 per thread).
    * `:worker_calls` - busy calls of one deployment at once, waiting guests excepted. A call
      of a deployment at its limit stays queued and a call of another deployment may pass it, so a busy
      worker cannot take every thread (default: three quarters of `:max_calls`, at least 1).
    * `:waiting_bytes` - what one waiting guest or queued call is counted to hold when
      `:max_waiting` and `:queue` are derived from the memory (default 2 MiB).
    * `:queue` - calls that may wait for a pool thread (default: the same number as
      `:max_waiting` with a memory limit, else 4 per thread).
      A full queue refuses the call with `{:error, :overloaded}`, 503 `worker_queue`; so does a call
      between workers above `:max_nested_calls`, 503 `nested_calls`.
    * `:worker_queue` - calls of one deployment that may wait in `:queue`, so a flooded worker cannot
      fill it: the rest stays for the others, which are refused with 503 `worker_queue` only
      when the queue is full (default: three quarters of `:queue`, at least 1; with a `:queue` of 1
      one worker can take it).
    * `:queue_wait_ms` - longest wait in the queue and for the right to run
      (default 1000; less when the request's `http: [queue_wait_ms:]` leaves less). The caller takes the call
      back at that time unless a thread started it, and answers 503 `queue_timeout`.
    * `:tick_ms` - epoch tick, the resolution of the time limits (default 10).
    * `:cpu` - `:epoch` or `:fuel`, how CPU is limited (default `:epoch`).
    * `:pooling` - `true` to reuse pre-mapped instance slots (Wasmtime's pooling
      allocator) instead of mapping memory for every call (default `true`). The
      pool holds, per thread, one store of at most 8 instances, 8 memories and
      16 tables; each memory slot reserves address space up to `:max_memory_bytes`
      (at most 4 GiB) and each table slot `:table_elements`. A component that
      asks for more than a slot fails to instantiate; set `false` to map on
      demand. The memory and CPU limits are the same in both modes.
    * `:cpu_ms` - CPU time per request in epoch mode (default 5000).
    * `:fuel` - fuel per request in fuel mode, unless the manifest's
      `limits.fuel` gives it (default 1,000,000,000).
    * `:max_response_bytes` - largest response body (default 8,000,000).
    * `:timeout_ms` - wall-clock limit of a call when the manifest does not
      set `limits.timeout_ms` (default 30,000).
    * `:memory_bytes` - memory cap of a call, all memories together, when the
      manifest does not set `limits.memory_bytes` (default 64 MiB).
    * `:max_timeout_ms`, `:max_memory_bytes` and `:max_fuel` - ceilings for
      the manifest's `limits.timeout_ms`, `limits.memory_bytes` and
      `limits.fuel`; a larger value is lowered to the ceiling (defaults
      120,000, 512 MiB and 10,000,000,000).
    * `:max_resources` - host resources (field sets, streams, pollables) a
      call may hold at once (default 4,096).
    * `:max_field_bytes` - memory of one `wasi:http` field set, the headers of
      a request or response (default 16,384).
    * `:grace_ms` - time to let the native side report a limit before the
      caller gives up (default 2,000).
    * `:stderr_bytes` - bytes of a guest's stderr kept for the log (default
      4,096).
    * `:table_elements` - largest table a guest may grow to (default 100,000).
    * `:compile_timeout_ms` - longest a deployment waits for a component to
      compile (default 60,000). The compile itself cannot be interrupted: it
      ends on the compile pool and its result is cached.
    * `:compile_threads` - components compiled at once, on threads of their
      own that are not BEAM schedulers (default 2).
    * `:compile_queue` - compiles that may wait for a thread; a deployment
      that finds the queue full fails at once (default 16).
    * `:host_reply_dirty_bytes` - size from which the reply to a host call is
      copied into the native side on a dirty scheduler instead of a normal one
      (default 262,144; a binary's `byte_size`, another term's external size).

  A manifest's `limits` set `timeout_ms` and `memory_bytes` per call, up to the
  node's ceilings; `limits.cpu_ms` lowers the CPU time of epoch mode below the
  node's `:cpu_ms`; `limits.fuel` is read only in fuel mode, up to `:max_fuel`.
  """

  require Logger

  alias Atanor.{Deployment, Env, Manifest, Package, Registry, Request, Response}
  alias Atanor.HTTP.Stream, as: HTTPStream
  alias Atanor.Wasm.{Cache, Host, Native, Stream}

  @defaults [
    queue_wait_ms: 1_000,
    tick_ms: 10,
    cpu: :epoch,
    pooling: true,
    cpu_ms: 5_000,
    fuel: 1_000_000_000,
    max_response_bytes: 8_000_000,
    timeout_ms: 30_000,
    memory_bytes: 64 * 1024 * 1024,
    max_timeout_ms: 120_000,
    max_memory_bytes: 512 * 1024 * 1024,
    max_fuel: 10_000_000_000,
    max_resources: 4_096,
    max_field_bytes: 16_384,
    grace_ms: 2_000,
    stderr_bytes: 4_096,
    table_elements: 100_000,
    compile_timeout_ms: 60_000,
    compile_threads: 2,
    compile_queue: 16,
    host_reply_dirty_bytes: 262_144
  ]

  @type limit :: :timeout | :memory | :cpu
  @type error :: {:limit, limit} | :overloaded | :response_too_large | {:trap | :guest, String.t()}

  @doc """
  The node settings with their defaults. Without overrides they are built once and kept in `:persistent_term`,
  as they are fixed for the VM. `overrides` is for tests and tools; invalid settings raise `ArgumentError`.
  """
  @spec settings(keyword) :: map
  def settings(overrides \\ [])

  def settings([]), do: settings_for(nil)
  def settings(overrides), do: settings(overrides, nil)

  @doc false
  # `overrides` as for `settings/1`, with the budget of `Atanor.Memory.waiting_budget/1` (nil: no limit).
  @spec settings(keyword, non_neg_integer | nil) :: map
  def settings(overrides, waiting_budget), do: build_settings(overrides, waiting_budget)

  @doc false
  # Builds the VM's settings from the memory the first node gives (`Atanor.Memory.waiting_budget/1`):
  # the waiting guests and the queue follow it. The first call fixes them for the VM.
  @spec configure(map) :: map
  def configure(memory), do: settings_for(Atanor.Memory.waiting_budget(memory))

  defp settings_for(budget) do
    case :persistent_term.get({__MODULE__, :settings}, nil) do
      nil ->
        settings = build_settings([], budget)
        :persistent_term.put({__MODULE__, :settings}, settings)
        settings

      settings ->
        settings
    end
  end

  # The host's processors, capped by the CPU quota of the container (cgroup v2 `cpu.max`), which the
  # VM does not see: a node of 1 CPU on a 12-core host would run 12 guests at once.
  defp default_threads, do: cpu_threads(:erlang.system_info(:logical_processors), File.read("/sys/fs/cgroup/cpu.max"))

  @doc false
  @spec cpu_threads(pos_integer, {:ok, binary} | {:error, term}) :: pos_integer
  def cpu_threads(processors, {:ok, text}) do
    with [quota, period] <- String.split(text),
         {quota, ""} when quota > 0 <- Integer.parse(quota),
         {period, ""} when period > 0 <- Integer.parse(period) do
      min(processors, div(quota + period - 1, period))
    else
      _ -> processors
    end
  end

  def cpu_threads(processors, {:error, _}), do: processors

  @doc false
  # A guest that waits holds a store, an instance with its memory and a stack, and a call its request: 2 MiB
  # covers both (about 0.7 MiB measured for a small guest, design §14.2).
  @spec waiting_bytes() :: pos_integer
  def waiting_bytes, do: 2 * 1_048_576

  @doc false
  # `{max_waiting, queue}`. With a memory budget the guests that wait and the calls that queue follow what it
  # fits; the CPU only limits the guests that run (`threads`, `max_calls`, `worker_calls`).
  @spec waiting_limits(pos_integer, non_neg_integer | nil, pos_integer) :: {pos_integer, pos_integer}
  def waiting_limits(threads, nil, _waiting_bytes), do: {2 * threads, 4 * threads}

  def waiting_limits(_threads, budget, waiting_bytes) do
    limit = Atanor.Memory.waiting_limit(budget, waiting_bytes)
    {limit, limit}
  end

  defp build_settings(overrides, waiting_budget) do
    config =
      Application.get_env(:atanor, :wasm, [])
      |> Keyword.merge(overrides)

    threads = Keyword.get_lazy(config, :threads, &default_threads/0)
    waiting_bytes = Keyword.get(config, :waiting_bytes, waiting_bytes())

    {waiting, queue} = waiting_limits(threads, waiting_budget, waiting_bytes)

    config =
      config
      |> Keyword.put_new(:threads, threads)
      |> Keyword.put_new(:queue, queue)
      |> Keyword.put_new(:waiting_bytes, waiting_bytes)

    max_calls = Keyword.get(config, :max_calls, 4 * threads)

    config =
      config
      |> Keyword.put_new(:max_calls, max_calls)
      |> Keyword.put_new(:max_nested_calls, threads)
      |> Keyword.put_new(:max_waiting, waiting)
      |> Keyword.put_new(:worker_calls, max(max_calls - div(max_calls, 4), 1))
      |> Keyword.put_new(:worker_queue, max(config[:queue] - div(config[:queue], 4), 1))

    settings = Map.new(Keyword.merge(@defaults, config))
    _ = validate!(settings)
    settings
  end

  defp validate!(settings) do
    unless settings.cpu in [:epoch, :fuel] do
      raise ArgumentError, ":atanor, :wasm :cpu must be :epoch or :fuel"
    end

    unless is_boolean(settings.pooling) do
      raise ArgumentError, ":atanor, :wasm :pooling must be true or false"
    end

    unless settings.max_calls >= settings.threads do
      raise ArgumentError, ":atanor, :wasm :max_calls must be at least :threads"
    end

    for key <- [
          :threads,
          :max_calls,
          :max_nested_calls,
          :max_waiting,
          :waiting_bytes,
          :worker_calls,
          :queue,
          :worker_queue,
          :queue_wait_ms,
          :tick_ms,
          :cpu_ms,
          :fuel,
          :max_response_bytes,
          :timeout_ms,
          :memory_bytes,
          :max_timeout_ms,
          :max_memory_bytes,
          :max_fuel,
          :max_resources,
          :max_field_bytes,
          :grace_ms,
          :stderr_bytes,
          :table_elements,
          :compile_timeout_ms,
          :compile_threads,
          :compile_queue,
          :host_reply_dirty_bytes
        ] do
      unless is_integer(settings[key]) and settings[key] > 0 do
        raise ArgumentError, ":atanor, :wasm #{inspect(key)} must be a positive integer"
      end
    end

    settings
  end

  @doc """
  Compiles and links the component of a WASM package, cached under the
  package id. Refused with `{:not_granted, {:import, name}}` when the
  component imports an interface the manifest does not grant (B1), and with
  `{:missing_export, name}` when the manifest grants alarms or sockets and
  the component does not export the handler.
  """
  @spec build(atom, Package.t()) :: {:ok, Deployment.t()} | {:error, term}
  def build(instance, %Package{id: id, manifest: %Manifest{kind: :wasm} = manifest, component: bytes}) do
    with {:ok, compiled} <- compile(instance, id, bytes),
         {:ok, prepared, sockets?, local?} <- prepare(compiled, manifest) do
      {:ok,
       %Deployment{
         id: id,
         manifest: manifest,
         module: __MODULE__,
         wasm: prepared,
         request?: true,
         ws?: sockets?,
         local_ws?: local?
       }}
    end
  end

  defp compile(instance, hash, bytes) do
    case Cache.fetch(instance, hash, bytes) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, message} -> {:error, {:invalid_component, message}}
    end
  end

  defp prepare(compiled, manifest) do
    grants = %{
      sql: manifest.cells != %{},
      secrets: manifest.secrets != [],
      call: manifest.workers != [],
      http: manifest.http_allow != [],
      alarms: manifest.alarms,
      sockets: manifest.sockets,
      jobs: manifest.jobs,
      feed: manifest.feed,
      route_key: match?({:wasm, _}, manifest.route_key),
      tcp: Manifest.tcp_routes?(manifest)
    }

    started = System.monotonic_time()

    case Native.prepare(compiled, grants) do
      {:ok, {prepared, sockets?, local?}} ->
        :telemetry.execute([:atanor, :wasm, :prepare], %{duration: System.monotonic_time() - started}, %{
          worker: manifest.name
        })

        {:ok, prepared, sockets?, local?}

      {:error, {:not_granted, name}} ->
        {:error, {:not_granted, {:import, name}}}

      {:error, {kind, name}} when kind in [:unsupported_import, :missing_export] ->
        {:error, {kind, name}}

      {:error, {:prepare_failed, message}} ->
        {:error, {:invalid_component, message}}
    end
  end

  @doc """
  Runs `request` in a fresh instance of the deployment.

  Returns `{:error, {:limit, :timeout | :memory | :cpu}}` when a limit
  stopped the guest, and `{:error, :overloaded}` when no thread was free in
  time. The calling process answers the guest's host calls (cells, secrets,
  worker calls, outbound HTTP, alarms, sockets) with `env`, so they run with
  the grants of the deployment the request started on (D1).
  """
  @spec invoke(Deployment.t(), Request.t(), Env.t()) :: {:ok, Response.t()} | {:error, error | term}
  def invoke(%Deployment{} = deployment, %Request{} = request, %Env{} = env) do
    case run(deployment, env, http_call(request)) do
      {:ok, %Response{} = response} -> {:ok, response}
      {:ok, {status, headers, body}} -> {:ok, %Response{status: status, headers: headers, body: body}}
      {:error, _} = error -> error
    end
  end

  @doc false
  # Runs the component's exported `atanor:worker/route-key@0.2.0` on ingress with
  # an empty grant set and tight limits (configured via `wasm.route_key_*` and
  # optionally tightened in `manifest.route_key`).
  @spec route_key(Deployment.t(), Request.t(), Env.t(), map) ::
          {:ok, :none | tuple} | {:error, error | term}
  def route_key(%Deployment{} = deployment, %Request{} = request, %Env{} = env, rk_limits) do
    call =
      {:route_key, request.method, request.scheme, request.host, request.port, request.path, request.query,
       request.headers}

    custom = route_key_limits(env, deployment.manifest, rk_limits)

    case run(deployment, empty_grants_env(env), call, custom) do
      {:ok, :none} -> {:ok, :none}
      {:ok, {:cell, ns, key, nil, consistency}} -> {:ok, {:cell, ns, key, [consistency: consistency]}}
      {:ok, {:cell, ns, key, pkey, consistency}} -> {:ok, {:cell, ns, key, pkey, [consistency: consistency]}}
      {:error, _} = error -> error
    end
  end

  defp route_key_limits(env, manifest, rk_limits) do
    settings = settings()
    wasm_cfg = Atanor.Registry.config(env.instance).wasm
    base = limits(manifest, settings)

    %{
      base
      | timeout_ms: min(Map.get(rk_limits, :timeout_ms, wasm_cfg.route_key_timeout_ms), wasm_cfg.route_key_timeout_ms),
        cpu_ms: min(Map.get(rk_limits, :cpu_ms, wasm_cfg.route_key_cpu_ms), wasm_cfg.route_key_cpu_ms),
        fuel: min(Map.get(rk_limits, :fuel, wasm_cfg.route_key_fuel), wasm_cfg.route_key_fuel)
    }
  end

  defp empty_grants_env(%Env{deployment: %Deployment{manifest: manifest} = deployment} = env) do
    stripped = %Manifest{name: manifest.name, kind: manifest.kind, component: manifest.component}
    %{env | deployment: %{deployment | manifest: stripped}, socket: nil, pins: %{}}
  end

  @doc false
  # The alarm and WebSocket calls of `Atanor.Dispatch`, each in a fresh
  # instance, with the results the native callbacks return. The caller answers
  # the host calls, so `attach` finds the socket in `env`.
  @spec execute(Env.t(), Atanor.Dispatch.call()) :: {:ok, term} | {:error, term}
  def execute(%Env{deployment: deployment} = env, {:alarm, {namespace, key}, payload}) do
    with {:ok, nil} <- run(deployment, env, {:alarm, namespace, key, payload}), do: {:ok, :ok}
  end

  def execute(%Env{deployment: deployment} = env, {:job, job}) do
    call =
      {:job, elem(job.cell, 0), elem(job.cell, 1), job.id, job.idempotency_key || job.id, job.kind, job.payload,
       job.attempt}

    case run(deployment, env, call) do
      {:ok, nil} -> {:ok, :ok}
      {:ok, {:app_error, message}} -> {:ok, {:error, message}}
      {:ok, {:infra_error, message}} -> {:ok, {:infrastructure, message}}
      {:error, _} = error -> error
    end
  end

  def execute(%Env{deployment: deployment} = env, {:ws_init, %Request{} = r}) do
    socket = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    case run(deployment, env, {:ws_open, socket, r.method, r.path, r.query, r.headers}) do
      {:ok, :accept} -> {:ok, {:ok, socket}}
      {:ok, {:reject, response}} -> reject(deployment, response)
      {:error, _} = error -> error
    end
  end

  def execute(%Env{}, {:ws_in, {:cell_message, message}, socket}) when not is_binary(message) do
    # Cell messages reach a guest as bytes; other terms are for native workers.
    {:ok, {:ok, socket}}
  end

  def execute(%Env{deployment: deployment} = env, {:ws_in, message, socket}) do
    {kind, data} = incoming(message)

    case run(deployment, env, {:ws_message, socket, kind, data}) do
      {:ok, {frames, close?}} -> {:ok, reply(frames, close?, socket)}
      {:error, _} = error -> error
    end
  end

  def execute(%Env{deployment: deployment} = env, {:ws_local, {kind, data}, socket}) do
    run(deployment, env, {:ws_local, socket, kind, data})
  end

  def execute(%Env{deployment: deployment} = env, {:ws_close, socket}) do
    with {:ok, nil} <- run(deployment, env, {:ws_close, socket}), do: {:ok, :ok}
  end

  def execute(%Env{deployment: deployment} = env, {:tcp_init, %{listener: listener, peer: {ip, port}}}) do
    connection_id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    peer_ip = ip |> :inet.ntoa() |> List.to_string()

    case run(deployment, env, {:tcp_connect, connection_id, listener, peer_ip, port}) do
      {:ok, action} -> tcp_init_reply(env, connection_id, action)
      {:error, _} = error -> error
    end
  end

  def execute(%Env{deployment: deployment} = env, {:tcp_data, data, {connection_id, state_bytes}})
      when is_binary(data) and is_binary(state_bytes) do
    case run(deployment, env, {:tcp_chunk, connection_id, data, state_bytes}) do
      {:ok, action} -> tcp_data_reply(env, connection_id, action)
      {:error, _} = error -> error
    end
  end

  def execute(%Env{deployment: deployment} = env, {:tcp_close, {connection_id, state_bytes}, reason})
      when is_binary(state_bytes) do
    with {:ok, nil} <- run(deployment, env, {:tcp_close, connection_id, state_bytes, tcp_close_reason(reason)}),
         do: {:ok, :ok}
  end

  defp tcp_init_reply(env, connection_id, {:keep_open, <<>>, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:ok, {connection_id, state}}}
  end

  defp tcp_init_reply(env, connection_id, {:keep_open, send_bytes, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:reply, send_bytes, {connection_id, state}}}
  end

  defp tcp_init_reply(env, connection_id, {:starttls, send_bytes, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:starttls, send_bytes, {connection_id, state}}}
  end

  defp tcp_init_reply(_env, _connection_id, {:close, send_bytes}), do: {:ok, {:close, send_bytes}}

  defp tcp_data_reply(env, connection_id, {:keep_open, <<>>, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:continue, {connection_id, state}}}
  end

  defp tcp_data_reply(env, connection_id, {:keep_open, send_bytes, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:reply, send_bytes, {connection_id, state}}}
  end

  defp tcp_data_reply(env, connection_id, {:starttls, send_bytes, state}) do
    with :ok <- check_tcp_state_size(env, state), do: {:ok, {:starttls, send_bytes, {connection_id, state}}}
  end

  defp tcp_data_reply(_env, _connection_id, {:close, send_bytes}), do: {:ok, {:close, send_bytes}}

  defp check_tcp_state_size(env, state) when is_binary(state) do
    limit = Registry.config(env.instance).wasm.max_tcp_state_bytes

    if byte_size(state) <= limit do
      :ok
    else
      Atanor.Workers.log(
        env.deployment,
        "returned a TCP state larger than max_tcp_state_bytes",
        "#{byte_size(state)} > #{limit}"
      )

      {:error, :tcp_state_too_large}
    end
  end

  defp tcp_close_reason(reason) when reason in [:peer, :timeout, :shutdown, :error, :worker], do: reason
  defp tcp_close_reason(_other), do: :error

  defp incoming({:cell_message, data}), do: {:cell, data}
  defp incoming({kind, data}), do: {kind, data}

  defp reply([], false, socket), do: {:ok, socket}
  defp reply([], true, socket), do: {:stop, socket}
  defp reply(frames, false, socket), do: {:reply, frames, socket}
  defp reply(frames, true, socket), do: {:close, frames, socket}

  defp reject(deployment, {status, headers, body}) do
    response = %Response{status: status, headers: headers, body: body}

    if Response.valid?(response) do
      {:ok, {:reject, response}}
    else
      Atanor.Workers.log(deployment, "returned an invalid response", inspect(response, limit: 20))
      {:error, :bad_response}
    end
  end

  # Runs one call and waits for its result, answering host calls meanwhile.
  defp run(%Deployment{} = deployment, %Env{} = env, call, custom_limits \\ nil) do
    settings = settings()
    limits = call_limits(deployment, env, settings, custom_limits)
    started = System.monotonic_time()
    {result, cause} = submit_and_await(deployment, env, call, limits, settings, started)

    case result do
      {:stream_response, response} ->
        {:ok, response}

      _ ->
        # No cell is behind a refusal; `cause` says whether the call was refused as it came or after it waited
        # past `queue_wait_ms` or what the request deadline left.
        if match?({{:error, :overloaded}, _, _}, result), do: Atanor.Cell.mark_overload(cause)

        finish(result, env.instance, deployment, started, elem(call, 0))
    end
  end

  defp call_limits(deployment, env, settings, custom_limits) do
    (custom_limits || limits(deployment.manifest, settings))
    |> Map.put(:nested, env.depth > 0)
    |> bound_queue_wait(env)
  end

  defp submit_and_await(%Deployment{wasm: prepared} = deployment, env, call, limits, settings, started) do
    tag = :erlang.unique_integer([:positive])

    case Native.invoke(prepared, call, limits, self(), tag) do
      {:ok, ticket} ->
        wait_ms = limits.timeout_ms + limits.queue_wait_ms + settings.grace_ms
        ctx = %{env: env, deployment: deployment, limits: limits, wait_ms: wait_ms, started: started}
        {await(tag, ctx, {ticket, limits.queue_wait_ms}), :queue_timeout}

      # The gate that refused: the queue is full, or a call between workers found `max_nested_calls`.
      {:error, gate} when gate in [:queue_full, :nested_calls] ->
        {{{:error, :overloaded}, "", nil}, if(gate == :queue_full, do: :worker_queue, else: gate)}
    end
  end

  # A call waits in the queue at most until the request deadline (`Atanor.Admission`). A call that a guest
  # made to another worker belongs to a handler that runs, and keeps `queue_wait_ms`.
  defp bound_queue_wait(%{nested: false} = limits, _env) do
    case Atanor.Admission.remaining() do
      :infinity -> limits
      left -> %{limits | queue_wait_ms: min(limits.queue_wait_ms, max(left, 0))}
    end
  end

  defp bound_queue_wait(limits, _env), do: limits

  @doc false
  @spec limits(Manifest.t(), map) :: map
  def limits(manifest, settings) do
    %{
      timeout_ms: min(Map.get(manifest.limits, :timeout_ms, settings.timeout_ms), settings.max_timeout_ms),
      memory_bytes: min(Map.get(manifest.limits, :memory_bytes, settings.memory_bytes), settings.max_memory_bytes),
      cpu_ms: min(Map.get(manifest.limits, :cpu_ms, settings.cpu_ms), settings.cpu_ms),
      fuel: min(Map.get(manifest.limits, :fuel, settings.fuel), settings.max_fuel),
      max_response_bytes: settings.max_response_bytes,
      queue_wait_ms: settings.queue_wait_ms,
      stderr_bytes: settings.stderr_bytes,
      table_elements: settings.table_elements,
      max_resources: settings.max_resources,
      max_field_bytes: settings.max_field_bytes
    }
  end

  defp http_call(%Request{} = r) do
    authority = if r.port in [80, 443], do: r.host, else: "#{r.host}:#{r.port}"
    path = if r.query == "", do: r.path, else: r.path <> "?" <> r.query
    {:http, r.method, r.scheme, authority, path, r.headers, r.body}
  end

  # `queue` is `{ticket, queue_wait_ms}` while the call may still be queued: a host call, stream head, or
  # result says a thread took it. At `queue_wait_ms` the call is taken back unless a thread started it meanwhile.
  defp await(tag, ctx, queue) do
    elapsed = elapsed_ms(ctx.started)

    receive do
      {:atanor_wasm, ^tag, :host, id, op, args} ->
        reply_host(ctx, id, op, args, elapsed)
        await(tag, ctx, nil)

      {:atanor_wasm, ^tag, :stream_head, status, headers, ctrl} ->
        start_stream(tag, ctx, status, headers, ctrl)

      {:atanor_wasm, ^tag, :done, result, stderr, timing} ->
        {result, stderr, timing}
    after
      max(next_timeout(ctx.wait_ms, queue) - elapsed, 0) ->
        await_timeout(tag, ctx, queue)
    end
  end

  defp reply_host(ctx, id, op, args, elapsed) do
    Native.host_reply(id, Host.handle(ctx.env, op, args, max(ctx.wait_ms - elapsed, 0)))
  end

  defp elapsed_ms(started),
    do: System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)

  defp start_stream(tag, ctx, status, headers, ctrl) do
    stream_ref = make_ref()

    args = %{
      ctrl: ctrl,
      tag: tag,
      consumer: self(),
      ref: stream_ref,
      env: ctx.env,
      deployment: ctx.deployment,
      limits: ctx.limits,
      started: ctx.started
    }

    {pid, mref} = spawn_monitor(Stream, :run, [args])
    Native.stream_attach(ctrl, pid)
    {:stream_response, Response.stream(status, headers, HTTPStream.new(pid, stream_ref, monitor: mref))}
  end

  defp await_timeout(tag, ctx, {ticket, _}) do
    if Native.withdraw(ticket),
      do: {{:error, :overloaded}, "", nil},
      else: await(tag, ctx, nil)
  end

  defp await_timeout(_tag, _ctx, nil), do: {{:error, {:limit, :timeout}}, "", nil}

  defp next_timeout(wait_ms, nil), do: wait_ms
  defp next_timeout(_wait_ms, {_ticket, queue_wait_ms}), do: queue_wait_ms

  @doc false
  # Guest text for one log line: control characters (C0, DEL, C1) and line separators are escaped, so the
  # guest cannot forge lines or terminal sequences; printable UTF-8 stays as it is.
  @spec printable(String.t()) :: String.t()
  def printable(text) do
    text
    |> String.replace_invalid()
    |> String.trim()
    |> String.replace(~r/[\x00-\x1f\x7f\x{80}-\x{9f}\x{2028}\x{2029}]/u, fn
      "\n" -> "\\n"
      "\r" -> "\\r"
      "\t" -> "\\t"
      <<codepoint::utf8>> when codepoint < 0x100 -> "\\x" <> Base.encode16(<<codepoint>>, case: :lower)
      <<codepoint::utf8>> -> "\\u{" <> Integer.to_string(codepoint, 16) <> "}"
    end)
  end

  @doc false
  # Records telemetry and stderr for a streaming HTTP call once its guest finishes.
  @spec finish_stream({term, binary, list | nil}, atom, Deployment.t(), integer) :: term
  def finish_stream(outcome, instance, deployment, started),
    do: finish(outcome, instance, deployment, started, :http)

  defp finish({result, stderr, timing}, instance, deployment, started, call) do
    worker = Deployment.worker(deployment)
    duration = System.monotonic_time() - started
    metadata = %{instance: instance, worker: worker, deployment: deployment.id, call: call}

    if stderr != "" do
      Logger.warning("worker #{worker} (deployment #{deployment.id}) wrote to stderr: #{printable(stderr)}")
    end

    measurements = Map.merge(%{duration: duration}, timings(timing))

    case result do
      {:ok, value} ->
        :telemetry.execute([:atanor, :wasm, :invoke], measurements, Map.put(metadata, :result, :ok))
        {:ok, value}

      {:error, {:limit, kind}} = error ->
        :telemetry.execute([:atanor, :wasm, :invoke], measurements, Map.put(metadata, :result, {:limit, kind}))
        :telemetry.execute([:atanor, :wasm, :limit], %{count: 1}, Map.put(metadata, :limit, kind))
        error

      {:error, reason} = error ->
        :telemetry.execute([:atanor, :wasm, :invoke], measurements, Map.put(metadata, :result, error_kind(reason)))
        log(deployment, reason)
        error
    end
  end

  defp error_kind({kind, _}) when kind in [:trap, :guest], do: kind
  defp error_kind(reason), do: reason

  defp log(deployment, {kind, message}) when kind in [:trap, :guest],
    do: Atanor.Workers.log(deployment, "failed (#{kind})", message)

  defp log(_deployment, _reason), do: :ok

  defp timings([instantiate_ns, run_ns, cpu_ns, memory_bytes, fuel_used]) do
    %{
      instantiate: System.convert_time_unit(instantiate_ns, :nanosecond, :native),
      run: System.convert_time_unit(run_ns, :nanosecond, :native),
      cpu: System.convert_time_unit(cpu_ns, :nanosecond, :native),
      memory_bytes: memory_bytes,
      fuel_used: fuel_used
    }
  end

  defp timings(nil), do: %{}
end
