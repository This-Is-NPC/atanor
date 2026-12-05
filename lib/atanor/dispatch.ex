defmodule Atanor.Dispatch do
  @moduledoc """
  The one path through which work reaches a worker (design §7.2): HTTP
  requests, TCP connections, WebSocket frames, alarms and job attempts.

  `route/2` asks the worker for the cell that work belongs to, validated
  against the manifest's grants. `execute/3` runs one worker callback given
  plain data: the env (instance, deployment, socket), the cell the work is
  bound to and the call; it returns plain data. It runs on the owner of the
  cell (design §8), which is why callers pass the cell and nothing else of
  their own state.

  The callbacks are those of `Atanor.Worker`. They run according to the
  deployment's kind. WASM HTTP, WebSocket, alarm, job, and opt-in TCP
  (`wasm: [tcp: true]`) calls run their exported handlers through
  `Atanor.Wasm`, each in a fresh instance, and return what the native
  callbacks return (the WebSocket state is the socket id; the TCP state is
  `{connection_id, state_bytes}`). A WASM worker may configure `route_key` in
  its manifest (either declarative extraction in Elixir or an opt-in pure
  `atanor:worker/route-key@0.2.0` export) so requests dispatch directly to the
  cell owner.
  """

  alias Atanor.{
    Cell,
    Detector,
    Env,
    Fence,
    Registry,
    Request,
    Response,
    Takeover,
    Telemetry,
    Unavailable,
    Wasm,
    Workers
  }

  alias Atanor.Diagnostics.Breadcrumb
  alias Atanor.HTTP.Stream, as: HTTPStream

  @type call ::
          {:http, Request.t()}
          | {:tcp_init, map}
          | {:tcp_data, binary, term}
          | {:tcp_close, term, term}
          | {:ws_init, Request.t()}
          | {:ws_in, term, term}
          | {:ws_local, term, term}
          | {:ws_close, term}
          | {:alarm, Cell.address(), binary}
          | {:job, Atanor.Jobs.Job.t()}

  @doc """
  Runs an internal call (`{:jobs, at_ms}`) for `cell` on its owner. No worker
  or deployment is involved; the jobs runner resolves each job's worker. Used
  by the alarm scheduler for the reserved `@jobs` row (design §15.3).
  """
  @spec internal(atom, Cell.address(), {:jobs, integer | nil}) :: :ok | {:error, term}
  def internal(instance, cell, call) do
    with {:ok, id} <- Cell.id(cell) do
      internal_owned(instance, cell, id, call, Registry.config(instance).routing.attempts)
    end
  end

  defp internal_owned(instance, cell, id, call, attempts) do
    case Cell.owner(instance, cell) do
      {:ok, owner} when owner == node() ->
        if current?(instance, id),
          do: local_internal(instance, cell, call),
          else: internal_retry(instance, cell, id, call, attempts, :fenced)

      {:ok, owner} ->
        forward_internal(instance, cell, id, call, owner, attempts)

      {:error, {:unavailable, owner, _}} ->
        recover_internal(instance, cell, id, call, owner, attempts)

      error ->
        unavailable(instance, error)
    end
  end

  defp recover_internal(instance, cell, id, call, owner, attempts) do
    case Takeover.recover(instance, id, owner) do
      {:ok, _} -> internal_retry(instance, cell, id, call, attempts, :takeover)
      :stale -> internal_retry(instance, cell, id, call, attempts, :stale)
      :no_quorum -> {:error, {:unavailable, :no_quorum}}
      {:error, reason} -> Unavailable.error(instance, reason)
    end
  end

  defp internal_retry(instance, _cell, _id, _call, attempts, reason) when attempts <= 1,
    do: Unavailable.error(instance, reason)

  defp internal_retry(instance, cell, id, call, attempts, _reason) do
    Process.sleep(Registry.config(instance).routing.retry_ms)
    internal_owned(instance, cell, id, call, attempts - 1)
  end

  defp forward_internal(instance, cell, id, call, node, attempts) do
    timeout = Registry.config(instance).routing.remote_timeout_ms

    outcome =
      if Detector.blocked?(instance, node) do
        :lost
      else
        try do
          :erpc.call(node, __MODULE__, :remote_internal, [instance, cell, call], timeout)
        catch
          :error, _ -> :lost
          kind, _ -> {:error, {kind, :internal_forward}}
        end
      end

    case outcome do
      {:executed, result} -> result
      :lost -> internal_retry(instance, cell, id, call, attempts, :lost)
      {:moved, _} -> internal_retry(instance, cell, id, call, attempts, :moved)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # Runs on the node an internal call was forwarded to.
  @spec remote_internal(atom, Cell.address(), {:jobs, integer | nil}) ::
          {:executed, :ok | {:error, term}} | {:moved, node | nil} | {:error, term}
  def remote_internal(instance, cell, call) do
    with {:ok, id} <- Cell.id(cell),
         :ok <- owns(instance, cell),
         :ok <- if(current?(instance, id), do: :ok, else: {:moved, nil}) do
      {:executed, local_internal(instance, cell, call)}
    end
  end

  defp local_internal(instance, cell, {:jobs, at_ms}), do: Atanor.Jobs.run(instance, cell, at_ms)

  @doc """
  The cell for `input` (a request, or `{:tcp, state}`) and how it may be read,
  `:none` when the worker has no routing key or declines, `{:error, reason}`
  when it crashes or returns a cell it was not granted. Failures are logged.

  The key may end with options: `consistency: {:bounded, ms}` declares a
  request that only reads and accepts data up to `ms` old (design §19.3). A TCP
  connection is bound to its owner for good, so it takes no such option.
  """
  @spec route(Env.t(), term) :: {:ok, Cell.address(), Env.consistency()} | :none | {:error, term}
  def route(%Env{deployment: %{manifest: %{kind: :native}, module: module}} = env, input) do
    if function_exported?(module, :route_key, 2) do
      validate_routed(env, input, module.route_key(input, env))
    else
      :none
    end
  catch
    kind, reason -> crashed(env, kind, reason, __STACKTRACE__)
  end

  def route(%Env{deployment: %{manifest: %{kind: :wasm, route_key: {:declarative, spec}}}} = env, %Request{} = req) do
    validate_routed(env, req, declarative_route_key(spec, req))
  end

  def route(
        %Env{deployment: %{manifest: %{kind: :wasm, route_key: {:wasm, rk_limits}}} = deployment} = env,
        %Request{} = req
      ) do
    case Wasm.route_key(deployment, req, env, rk_limits) do
      {:ok, key} -> validate_routed(env, req, key)
      {:error, _} = error -> error
    end
  end

  def route(%Env{}, _input), do: :none

  defp validate_routed(env, input, key) do
    case {input, validate(env, key)} do
      {{:tcp, _}, {:ok, _, {:bounded, _}}} -> bad_route_key(env.deployment, key)
      {_, {:ok, cell, _consistency} = routed} -> placeable(env, cell, routed)
      {_, result} -> result
    end
  end

  defp declarative_route_key(spec, %Request{} = req) do
    case extract(req, spec.from) do
      key when is_binary(key) and key != "" ->
        build_declarative_key(spec, req, key, resolve_consistency(spec.consistency, req.method))

      _ ->
        :none
    end
  end

  defp build_declarative_key(%{partition_from: nil, namespace: ns}, _req, key, consistency),
    do: {:cell, ns, key, [consistency: consistency]}

  defp build_declarative_key(%{partition_from: from, namespace: ns}, req, key, consistency) do
    case extract(req, from) do
      pkey when is_binary(pkey) and pkey != "" -> {:cell, ns, key, pkey, [consistency: consistency]}
      _ -> :none
    end
  end

  defp extract(%Request{path: path}, {:path_segment, index}) do
    path
    |> String.split("/")
    |> Enum.reject(&(&1 == ""))
    |> Enum.at(index)
  end

  defp extract(%Request{query: ""}, {:query, _name}), do: nil

  defp extract(%Request{query: query}, {:query, name}) do
    query
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {^name, value} -> value
      _ -> nil
    end)
  end

  defp extract(%Request{} = req, {:header, name}), do: Request.header(req, name)
  defp extract(%Request{}, {:static, value}), do: value

  defp resolve_consistency(:strong, _method), do: :strong
  defp resolve_consistency({:bounded, ms}, _method), do: {:bounded, ms}

  defp resolve_consistency({:bounded, ms, methods}, method),
    do: if(method in methods, do: {:bounded, ms}, else: :strong)

  # A key from the request that the placement cannot name is the client's mistake, not unavailability.
  defp placeable(env, cell, routed) do
    {:ok, id} = Cell.id(cell)

    case Alambique.Placement.validate_id(Alambique.Config.fetch!(Registry.config(env.instance).alambique), id) do
      :ok -> routed
      {:error, _} -> {:error, :invalid_key}
    end
  end

  @doc """
  Runs `call` for the worker of `env`; `cell` is the address it is bound to,
  or `nil`. Work bound to a cell runs on the node that owns the cell
  (design §8), except a request whose env is bounded (`consistency:` of
  `route/2`), which runs on this node (design §19.3). Errors from the routing itself are `{:unavailable, reason}`,
  which means the call did not run, and `:unknown_outcome`, which means it may
  have run on a node that was lost.
  """
  @spec execute(Env.t(), Cell.address() | nil, call) :: {:ok, term} | {:error, term}
  def execute(%Env{} = env, cell, call) do
    # The wait for the handler is bounded by the deadline of the request (`Atanor.Admission`); a nested call
    # belongs to a handler that runs.
    if env.depth == 0 and Atanor.Admission.expired?(),
      do: Cell.queue_timeout(),
      else: route_call(env, cell, call)
  end

  defp route_call(env, nil, call), do: local(env, nil, call, false)
  defp route_call(%Env{consistency: c} = env, cell, call) when c != :strong, do: local(env, cell, call, false)

  defp route_call(env, cell, call) do
    with {:ok, id} <- Cell.id(cell),
         :ok <- check_cell_epoch(env.instance, cell) do
      if Node.list() != [] do
        req = %{env: env, cell: cell, id: id, call: call}
        owned(req, Registry.config(env.instance).routing.attempts, nil)
      else
        route_single_node(env, cell, id, call)
      end
    end
  end

  defp check_cell_epoch(instance, cell) do
    case Cell.partitioned(instance, cell) do
      {:error, {:unavailable, :fenced}} = fenced -> fenced
      _ -> :ok
    end
  end

  # No peers: run here, unless this node lost the cell without being told (design §8.13).
  defp route_single_node(env, cell, id, call) do
    case ownership(env.instance, id) do
      :owned -> local(env, cell, call, false)
      {:lost, reason} when reason in [:held_elsewhere, :draining] -> Unavailable.error(env.instance, reason)
      lost -> if Atanor.Admission.expired?(), do: Cell.queue_timeout(), else: refused(lost)
    end
  end

  # A real fence (`:lost`), or a lease that could not be read, which names the failure (`ownership/2`).
  defp refused(:lost), do: {:error, {:unavailable, :fenced}}
  defp refused({:unknown, reason}), do: {:error, {:unavailable, reason}}

  @doc """
  Runs a `{:ws_local, frame, state}` call here, on the node of the socket, without
  routing it to the owner of `cell`. The env cannot reach cells (`Env.local`); the
  call is the one a worker uses to publish to a channel (design §7.6).
  """
  @spec execute_local(Env.t(), Cell.address() | nil, call) :: {:ok, :pass | :drop} | {:error, term}
  def execute_local(%Env{} = env, cell, {:ws_local, _, _} = call), do: local(%{env | local: true}, cell, call, false)

  # Cluster routing. The first attempt takes the owner from Alambique's hint;
  # the node it names checks that it still owns the cell before it runs
  # anything (`remote/1`), so a stale hint costs one retry, not a wrong run. A
  # retry asks the cell's owner, which also corrects the hint. An owner that
  # the detector confirmed down loses the cell to this node (`Takeover`, §8.10).
  defp owned(%{env: env, cell: cell, id: id} = req, attempts, until) do
    first? = attempts == Registry.config(env.instance).routing.attempts

    case owner(env, cell, id, first?) do
      {:ok, node} when node == node() -> owned_local(req, attempts, until)
      {:ok, node} -> forward(req, node, attempts, until)
      {:error, {:unavailable, owner, _}} -> recover_owned(req, owner, attempts, until)
      # The cell's preferred node left the members after this node chose it, and this node's view still
      # has it: the call did not run, and the view catches up while it waits (design §8.11).
      {:error, :draining} -> wait(env.instance, true, attempts, until, &retry(req, &1, &2, :draining))
      error -> unavailable(env.instance, error)
    end
  end

  defp owned_local(%{env: env, cell: cell, id: id, call: call} = req, attempts, until) do
    case ownership(env.instance, id) do
      :owned -> env |> local(cell, call, false) |> draining(req, attempts, until)
      {:unknown, reason} -> Unavailable.error(env.instance, reason)
      _ -> retry(req, attempts, until, :fenced)
    end
  end

  defp recover_owned(%{env: env, cell: cell, id: id, call: call} = req, owner, attempts, until) do
    case Takeover.recover(env.instance, id, owner) do
      {:ok, node} when node == node() -> local(env, cell, call, false)
      {:ok, _} -> retry(req, attempts, until, :taken_elsewhere)
      :stale -> retry(req, attempts, until, :stale)
      :no_quorum -> {:error, {:unavailable, :no_quorum}}
      {:error, reason} -> Unavailable.error(env.instance, reason)
    end
  end

  defp unavailable(instance, {:error, reason}), do: Unavailable.error(instance, reason)

  # `Alambique.owner/3` with the hint drops a hint to a node that is gone, which a
  # touch would otherwise try to reach (a connection attempt to a lost host can
  # take seconds). A retry then asks the owner itself, which corrects a stale hint.
  # When the store cannot be read, peer registries still locate an already-awake cell.
  defp owner(env, cell, id, first?) do
    alambique = Registry.config(env.instance).alambique

    case Alambique.owner(alambique, id, hint: true) do
      {:ok, _} = hinted when first? -> hinted
      {:ok, _} -> owner_or_peer(env, cell, alambique, id)
      :none -> owner_or_peer(env, cell, alambique, id)
      {:error, reason} = error -> peer_owner_on_outage(alambique, id, reason, error)
    end
  end

  defp owner_or_peer(env, cell, alambique, id) do
    case Cell.owner(env.instance, cell) do
      {:error, reason} = error -> peer_owner_on_outage(alambique, id, reason, error)
      other -> other
    end
  end

  defp peer_owner_on_outage(alambique, id, reason, error) do
    if store_unreadable?(reason), do: peer_owner(alambique, id, error), else: error
  end

  defp peer_owner(alambique, id, error) do
    case Alambique.owner(alambique, id, peers: true) do
      {:ok, _} = owned -> owned
      _ -> error
    end
  end

  defp store_unreadable?(:store_unavailable), do: true
  defp store_unreadable?({:lease_unreadable, _}), do: true
  defp store_unreadable?({:store, _}), do: true
  defp store_unreadable?({:unavailable, reason}), do: store_unreadable?(reason)
  defp store_unreadable?(_), do: false

  defp forward(%{env: env, cell: cell, call: call} = req, node, attempts, until) do
    ref = make_ref()
    started = System.monotonic_time()
    outcome = send_remote(env, cell, call, node, ref)
    flush(ref)
    emit_forward(env, cell, node, started, outcome)
    handle_forward(outcome, req, node, attempts, until)
  end

  defp send_remote(env, cell, call, node, ref) do
    payload = %{
      instance: env.instance,
      worker: Env.worker(env),
      id: env.deployment.id,
      socket: env.socket,
      depth: env.depth,
      cell: cell,
      call: call,
      from: self(),
      ref: ref
    }

    # The link is made here, so that a failure of the call itself always counts as possibly started: a call
    # that connects by itself can start the handler and lose the link before the caller hears of it.
    cond do
      blocked?(env.instance, node, call) ->
        {:lost, :unreachable, false}

      node not in Node.list() and not Node.connect(node) ->
        {:lost, :noconnection, false}

      true ->
        send_call(node, payload, Registry.config(env.instance).routing.remote_timeout_ms)
    end
  end

  defp send_call(node, %{call: {:http, _}} = payload, timeout), do: rpc_remote_http(node, payload, timeout)
  defp send_call(node, payload, timeout), do: rpc_remote(node, payload, timeout)

  defp rpc_remote(node, payload, timeout) do
    :erpc.call(node, __MODULE__, :remote, [payload], timeout)
  catch
    # Sent over a connection that later failed: the node may still have received it.
    :error, {:erpc, reason} -> {:lost, reason, true}
    kind, reason -> {:lost, {kind, reason}, true}
  end

  # Forwarded HTTP calls spawn a monitored process on the cell owner so streaming responses relay
  # chunks directly over the BEAM protocol without buffering the body in `:erpc`.
  defp rpc_remote_http(node, %{ref: ref} = payload, timeout) do
    {pid, mref} = Node.spawn_monitor(node, __MODULE__, :remote_http, [payload])

    receive do
      {:atanor_http_reply, ^ref, outcome} ->
        _ = Process.demonitor(mref, [:flush])
        outcome

      {:atanor_http_stream, ^ref, status, headers, ^pid} ->
        stream = HTTPStream.new(pid, ref, monitor: mref)
        {:executed, {:ok, Response.stream(status, headers, stream)}}

      {:DOWN, ^mref, :process, ^pid, reason} ->
        {:lost, reason, true}
    after
      timeout ->
        _ = Process.exit(pid, :kill)
        _ = Process.demonitor(mref, [:flush])
        {:lost, :timeout, true}
    end
  end

  defp emit_forward(env, cell, node, started, outcome) do
    :telemetry.execute([:atanor, :forward], %{duration: System.monotonic_time() - started}, %{
      worker: Env.worker(env),
      deployment: env.deployment.id,
      cell: cell,
      target: node,
      result: forward_status(outcome)
    })
  end

  defp handle_forward({:executed, result}, req, _node, attempts, until), do: draining(result, req, attempts, until)

  defp handle_forward({:rejected, {:unavailable, reason}}, req, _node, _attempts, _until),
    do: Unavailable.error(req.env.instance, reason)

  defp handle_forward({:rejected, _reason}, _req, _node, _attempts, _until),
    do: {:error, {:unavailable, :deployment_unavailable}}

  defp handle_forward({:moved, _}, req, node, attempts, until),
    do: handoff(req.env, node, attempts, until, &retry(req, &1, &2, {:moved, node}))

  # The call never reached the node (or it never started).
  defp handle_forward({:lost, reason, false}, req, node, attempts, until),
    do: handoff(req.env, node, attempts, until, &retry(req, &1, &2, {:lost, node, reason}))

  # It started and the node was lost or too slow: the effect is unknown.
  defp handle_forward({:lost, _reason, true}, req, node, attempts, until) do
    if idempotent?(req.call),
      do: handoff(req.env, node, attempts, until, &retry(req, &1, &2, :unknown)),
      else: {:error, :unknown_outcome}
  end

  # A node that is leaving still runs its cells until they are handed off: only a call that a
  # repeat cannot hurt goes to it, since the node may stop while the call runs (design §8.11).
  defp blocked?(instance, node, call),
    do: Detector.blocked?(instance, node) and not (idempotent?(call) and Detector.left?(instance, node))

  # A cell call refused with `owner_down` or `draining` did not run (design §8.4). While a node leaves, that is a
  # node that hibernated the cell and refused to wake it: the call waits for the handoff like the others.
  defp draining({:error, {:unavailable, reason}} = refused, %{env: env} = req, attempts, until)
       when reason in [:owner_down, :draining] do
    if Detector.any_left?(env.instance),
      do: wait(env.instance, true, attempts, until, &retry(req, &1, &2, reason)),
      else: refused
  end

  defp draining(result, _req, _attempts, _until), do: result

  defp handoff(env, node, attempts, until, retry),
    do: wait(env.instance, Detector.left?(env.instance, node), attempts, until, retry)

  # While an owner leaves, a call retries until `until`, `routing.leave_wait_ms` after the first
  # such failure, however many tries that takes; after it the usual count applies, now spent.
  @doc false
  # Shared with `Atanor.Cell`, for the cell calls of a handler.
  @spec wait(atom, boolean, pos_integer, integer | nil, (pos_integer, integer | nil -> term)) :: term
  def wait(_instance, false, attempts, until, retry), do: retry.(attempts, until)

  def wait(instance, true, attempts, until, retry) do
    now = System.monotonic_time(:millisecond)
    until = until || now + Registry.config(instance).routing.leave_wait_ms
    retry.(if(now < until, do: max(attempts, 2), else: 1), until)
  end

  defp forward_status({:executed, _}), do: :ok
  defp forward_status({:rejected, _}), do: :rejected
  defp forward_status({:moved, _}), do: :moved
  defp forward_status({:lost, _, started?}), do: if(started?, do: :unknown_outcome, else: :lost)

  defp retry(%{env: env}, attempts, _until, reason) when attempts <= 1,
    do: Unavailable.error(env.instance, reason)

  # Whatever made the call wait did not start it, except `:unknown`: a repeat after a start is not refused.
  defp retry(%{env: env} = req, attempts, until, reason) do
    if reason != :unknown and env.depth == 0 and Atanor.Admission.expired?(),
      do: Cell.queue_timeout(),
      else: retried(req, attempts, until)
  end

  defp retried(%{env: env} = req, attempts, until) do
    Process.sleep(Registry.config(env.instance).routing.retry_ms)
    owned(req, attempts - 1, until)
  end

  # A repeated call has the same effect as one: reads, and alarms, which are
  # delivered at least once (design §7.4).
  defp idempotent?({:http, %Request{method: method}}), do: method in ["GET", "HEAD", "OPTIONS"]
  defp idempotent?({:alarm, _, _}), do: true
  defp idempotent?(_), do: false

  # The start message and any late HTTP reply are part of the forwarding protocol.
  defp flush(ref) do
    receive do
      {:atanor_started, ^ref} -> flush(ref)
      {:atanor_http_reply, ^ref, _} -> flush(ref)
      {:atanor_http_stream, ^ref, _, _, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  @doc false
  # Runs on the node an HTTP call was forwarded to. Sends `{:atanor_http_reply, ref, outcome}` for
  # buffered responses, errors, moves and rejections, or switches into the `Atanor.HTTP.Stream`
  # credit-based relay for streaming responses.
  @spec remote_http(map) :: :ok
  def remote_http(%{from: from, ref: ref} = payload) do
    caller_mref = Process.monitor(from)

    case run_remote(payload) do
      {:stream, deployment, status, headers, source} ->
        _ = send(from, {:atanor_http_stream, ref, status, headers, self()})
        HTTPStream.run_producer(source, from, ref, caller_mref: caller_mref, deployment: deployment)

      outcome ->
        _ = send(from, {:atanor_http_reply, ref, outcome})
        _ = Process.demonitor(caller_mref, [:flush])
        :ok
    end
  end

  defp run_remote(%{
         instance: instance,
         worker: worker,
         id: id,
         socket: socket,
         depth: depth,
         cell: cell,
         call: call,
         from: from,
         ref: ref
       }) do
    with {:ok, deployment} <- admit(instance, worker, id, cell) do
      _ = send(from, {:atanor_started, ref})
      env = %{Env.new(instance, deployment) | socket: socket, depth: depth}
      finish_remote_http(deployment, handed_off(instance, call, local(env, cell, call, true)))
    end
  end

  defp finish_remote_http(
         deployment,
         {:executed, {:ok, %Response{status: status, headers: headers, body: {:stream, source}}}}
       ),
       do: {:stream, deployment, status, headers, source}

  defp finish_remote_http(_deployment, outcome), do: outcome

  @doc false
  # Runs on the node a call was forwarded to. Returns `{:moved, node | nil}`
  # when this node does not own the cell, `{:rejected, reason}` when it cannot
  # run the deployment, and `{:executed, result}`; only the last means the call ran.
  @spec remote(map) :: {:executed, term} | {:moved, node | nil} | {:rejected, term}
  def remote(%{
        instance: instance,
        worker: worker,
        id: id,
        socket: socket,
        depth: depth,
        cell: cell,
        call: call,
        from: from,
        ref: ref
      }) do
    with {:ok, deployment} <- admit(instance, worker, id, cell) do
      send(from, {:atanor_started, ref})
      env = %{Env.new(instance, deployment) | socket: socket, depth: depth}
      handed_off(instance, call, local(env, cell, call, true))
    end
  end

  # Nothing has run yet. `Alambique.owner/3` still raises `ArgumentError` on a stopped instance
  # (`Router.owner/3` uses `Config.fetch!/1`; only `Router.remote/5` answers `:draining`);
  # the node then answers like one that does not own the cell, so the caller routes again.
  defp admit(instance, worker, id, cell) do
    with :ok <- admit_partition(instance, cell),
         :ok <- owns(instance, cell),
         :ok <- admit_owner(instance, elem(Cell.id(cell), 1)) do
      pinned(instance, worker, id)
    end
  rescue
    ArgumentError -> {:moved, nil}
  end

  defp admit_partition(instance, cell) do
    case Cell.partitioned(instance, cell) do
      {:error, {:unavailable, :fenced}} -> {:rejected, {:unavailable, :fenced}}
      _ -> :ok
    end
  end

  defp admit_owner(instance, id) do
    case ownership(instance, id) do
      :owned -> :ok
      {:unknown, reason} -> {:rejected, {:unavailable, reason}}
      _ -> {:moved, nil}
    end
  end

  # A node that stops hibernates its cells under the handlers that still run: a failure then
  # says nothing about the cell, and the caller routes an idempotent call again.
  defp handed_off(instance, call, {:error, _} = failure) do
    if Registry.state(instance) in [:draining, :stopping] and idempotent?(call),
      do: {:moved, nil},
      else: {:executed, failure}
  end

  defp handed_off(_instance, _call, result), do: {:executed, result}

  # Before a handler starts for a cell this node owns, the lease is read from the store unless it was read
  # within `routing.owner_check_ms`: a node that was not told it lost the cell (it was frozen, or cut off from
  # its peers) stops starting handlers for it within that time (design §8.13). A lease that cannot be read
  # does not stop the cell, as in Alambique.
  defp current?(instance, id), do: ownership(instance, id) == :owned

  # `:lost` is a definite answer: the lease or the router says another node serves the cell. `{:unknown, reason}`
  # is any other failure of the read (a timeout, an overloaded cell); it stops a new handler but not one
  # that is running. `{:lost, reason}` is a lost cell that is `:held_elsewhere` (a node outside the cluster holds
  # its lease) or `:draining` (this node hands its cells off).
  defp ownership(instance, id) do
    config = Registry.config(instance)
    routing = config.routing

    cond do
      not routing.owner_check ->
        :owned

      Registry.verified?(instance, id, routing.owner_check_ms) ->
        Fence.refresh_ahead(instance, config, id)
        :owned

      true ->
        verify_ownership(instance, config, routing, id)
    end
  end

  defp verify_ownership(instance, config, routing, id) do
    if Atanor.HotCells.gated?(config), do: Atanor.HotCells.hold(instance, id, config.hot_cells.move_timeout_ms)
    query = &Alambique.query(config.alambique, id, "SELECT 1", [], &1)

    case Cell.within_deadline(config.alambique, id, :read, [verify_lease: true], query) do
      {:ok, _} -> confirm_owner(instance, config.alambique, routing.owner_check_cells, id)
      {:error, reason} -> verify_ownership_error(instance, config, routing, id, reason)
    end
  end

  defp verify_ownership_error(_instance, _config, routing, _id, {:lease_unreadable, reason}),
    do: unreadable_owner(routing, reason)

  defp verify_ownership_error(_instance, config, routing, id, :store_unavailable),
    do: unavailable_store_owner(config, routing, id)

  # The router of this node refuses to wake the cell: it hands its cells off.
  defp verify_ownership_error(_instance, _config, _routing, _id, :draining), do: {:lost, :draining}

  defp verify_ownership_error(_instance, _config, _routing, _id, reason)
       when reason in [:fenced, :lease_lost, :lease_expired],
       do: :lost

  # The lease names another node that this one cannot reach.
  defp verify_ownership_error(instance, _config, _routing, _id, {:unavailable, owner, _expires}),
    do: unreachable_owner(instance, owner)

  defp verify_ownership_error(_instance, _config, _routing, _id, reason),
    do: {:unknown, unknown_owner(reason)}

  defp unreadable_owner(%{owner_check_fail_closed: true}, reason),
    do: {:unknown, unknown_owner({:lease_unreadable, reason})}

  defp unreadable_owner(_routing, _reason), do: :owned

  # When the store breaker is open, an already-awake cell keeps serving plain reads while its local
  # lease is valid (`expires_at_ms - skew_margin_ms`), unless fail-closed is enabled. Cold cells stay 503.
  defp unavailable_store_owner(_config, %{owner_check_fail_closed: true}, _id),
    do: {:unknown, :store_unavailable}

  defp unavailable_store_owner(config, _routing, id) do
    case Alambique.load(config.alambique, id) do
      {:ok, %{waking: false}} -> verify_local_lease(config.alambique, id)
      _ -> {:unknown, :store_unavailable}
    end
  end

  defp verify_local_lease(alambique, id) do
    query = &Alambique.query(alambique, id, "SELECT 1", [], &1)

    case Cell.within_deadline(alambique, id, :read, [], query) do
      {:ok, _} -> :owned
      {:error, :draining} -> {:lost, :draining}
      {:error, reason} when reason in [:fenced, :lease_lost, :lease_expired] -> :lost
      {:error, reason} -> {:unknown, unknown_owner(reason)}
    end
  end

  defp confirm_owner(instance, alambique, check_cells, id) do
    if Alambique.owner(alambique, id) == {:ok, node()} do
      Registry.put_verified(instance, id, check_cells)
      :owned
    else
      :lost
    end
  end

  defp unreachable_owner(instance, owner) do
    case Takeover.unreachable(instance, owner) do
      :held_elsewhere -> {:lost, :held_elsewhere}
      _ -> :lost
    end
  end

  # What a failed lease read says: its availability reason (`:store_unavailable`, `:overloaded`, ...),
  # `:owner_unknown` when it names none.
  @doc false
  @spec unknown_owner(term) :: atom
  def unknown_owner(reason), do: Unavailable.reason(reason) || :owner_unknown

  defp owns(instance, cell) do
    alambique = Registry.config(instance).alambique
    {:ok, id} = Cell.id(cell)

    case Alambique.owner(alambique, id) do
      {:ok, node} when node == node() -> :ok
      {:ok, node} -> {:moved, node}
      _ -> {:moved, nil}
    end
  end

  defp pinned(instance, worker, id) do
    case Workers.pinned(instance, worker, id) do
      {:ok, deployment} -> {:ok, deployment}
      {:error, reason} -> {:rejected, {:deployment_unavailable, reason}}
    end
  end

  defp local(env, cell, call, forwarded?) do
    fun = fn -> Telemetry.call(env, cell, elem(call, 0), forwarded?, fn -> guarded(env, call) end) end

    case call do
      {:job, job} ->
        Fence.run(env, :job, cell, fn ->
          Breadcrumb.wrap(
            env.instance,
            %{
              kind: "job",
              worker: job.worker,
              deployment: env.deployment.id,
              cell: {:cell, cell},
              job_id: job.id,
              operation_id: job.operation_id,
              attempt: job.attempt
            },
            fun
          )
        end)

      {:alarm, _, _} ->
        Fence.run(env, :alarm, cell, fn ->
          Breadcrumb.wrap(
            env.instance,
            %{kind: "alarm", worker: Env.worker(env), deployment: env.deployment.id, cell: {:cell, cell}},
            fun
          )
        end)

      call when elem(call, 0) in [:ws_init, :ws_in, :ws_local, :ws_close] ->
        fun.()

      _ ->
        Breadcrumb.callback(
          env.instance,
          %{
            kind: Atom.to_string(elem(call, 0)),
            worker: Env.worker(env),
            deployment: env.deployment.id,
            cell: {:cell, cell}
          },
          fun
        )
    end
  end

  # A cell write that may have been applied (Alambique's `:outcome_unknown`) makes a
  # failed call `:unknown_outcome`; an availability reason makes it the matching
  # 503 (design §8.4). A worker that handled the error and answered below 500 is
  # left alone. Unknown outcome wins: it is the stronger statement.
  defp guarded(env, call) do
    Cell.clear_unknown()
    Cell.clear_unavailable()

    # Its cell calls wait for an owner that leaves (design §8.11).
    handler = Cell.begin_handler()

    result =
      try do
        run(env, call)
      catch
        kind, reason -> crashed(env, kind, reason, __STACKTRACE__)
      after
        Cell.end_handler(handler)
      end

    classify(result, call, env)
  end

  # A job's `{:error, reason}` return reaches here as `{:ok, {:error, reason}}`. It is an error of the
  # infrastructure only when `reason` is, term for term, an error that a cell call of the attempt returned
  # after failing for such a reason (`Cell.recording/1`); any other term is the handler's own
  # (`Atanor.Jobs`, design §15.4). A WASM job has no such match: see `failed?/3`.
  defp classify(result, call, env) do
    if failed?(result, call, env) do
      classified = classify_failure(result, call)
      if classified != result, do: dispose_response(result)
      classified
    else
      result
    end
  end

  defp dispose_response({:ok, %Response{body: {:stream, source}}}), do: HTTPStream.dispose(source)
  defp dispose_response(_), do: :ok

  defp classify_failure(result, call) do
    cond do
      Cell.unknown_outcome?() -> {:error, :unknown_outcome}
      reason = Cell.unavailable_reason() -> classify_unavailable(reason)
      Cell.unanswered?() and match?({:job, _}, call) -> {:error, {:unavailable, :owner_unreachable}}
      true -> result
    end
  end

  defp classify_unavailable(:overloaded), do: {:error, :overloaded}
  defp classify_unavailable({:foreign_store, _} = reason), do: {:error, reason}
  defp classify_unavailable(reason), do: {:error, {:unavailable, reason}}

  # A guest's error cannot be matched with the errors of its cell calls: `@0.1.0` returns
  # `{:error, {:guest, _}}` (always an application error), while `@0.2.0` explicitly tags
  # `{:ok, {:error, msg}}` vs `{:ok, {:infrastructure, msg}}`. Only what Atanor made of the
  # attempt (a full queue, a crash) is reclassified here.
  defp failed?(result, {:job, _}, %Env{deployment: %{manifest: %{kind: kind}}}) when kind != :native,
    do: result in [{:error, :overloaded}, {:error, :crashed}]

  # The error of a native handler that returns, unchanged, one that a cell call gave it.
  defp failed?({:ok, {:error, reason}}, {:job, _}, _env), do: Enum.any?(Cell.returned_errors(), &(&1 === reason))

  defp failed?(result, _call, _env), do: failed?(result)
  defp failed?({:ok, %{status: status}}) when is_integer(status), do: status >= 500
  defp failed?({:error, _}), do: true
  defp failed?(_), do: false

  defp run(%Env{deployment: %{manifest: %{kind: :native}}} = env, call), do: native(env, call)
  defp run(env, {:http, request}), do: Workers.invoke(env, request)
  defp run(env, call), do: Wasm.execute(env, call)

  defp native(env, {:http, request}), do: Workers.invoke(env, request)
  defp native(env, {:tcp_init, info}), do: callback(env, :tcp_init, [info, env], {:ok, nil})
  defp native(env, {:tcp_data, data, state}), do: callback(env, :handle_tcp, [data, state, env])
  defp native(_env, {:tcp_close, _state, _reason}), do: {:ok, :ok}
  defp native(env, {:ws_init, request}), do: callback(env, :ws_init, [request, env], {:ok, nil})
  defp native(env, {:ws_in, message, state}), do: callback(env, :handle_ws, [message, state, env])
  defp native(env, {:ws_local, message, state}), do: callback(env, :handle_ws_local, [message, state, env])
  defp native(_env, {:ws_close, _state}), do: {:ok, :ok}
  defp native(env, {:alarm, cell, payload}), do: callback(env, :handle_alarm, [cell, payload, env])
  defp native(env, {:job, job}), do: callback(env, :handle_job, [job, env])

  defp callback(%Env{deployment: %{module: module}} = env, name, args, default \\ :required) do
    if default != :required and not function_exported?(module, name, length(args)) do
      {:ok, default}
    else
      result = apply(module, name, args)

      if valid?(name, result) do
        {:ok, result}
      else
        Workers.log(env.deployment, "returned an invalid #{name} result", inspect(result, limit: 20))
        {:error, :bad_return}
      end
    end
  end

  defp valid?(:tcp_init, {:ok, _}), do: true
  defp valid?(:tcp_init, {:reply, bytes, _}), do: iodata?(bytes)
  defp valid?(:tcp_init, {:close, bytes}), do: iodata?(bytes)
  defp valid?(:handle_tcp, {:continue, _}), do: true
  defp valid?(:handle_tcp, {:reply, bytes, _}), do: iodata?(bytes)
  defp valid?(:handle_tcp, {:close, bytes}), do: iodata?(bytes)
  defp valid?(:handle_tcp, {:starttls, bytes, _}), do: iodata?(bytes)
  defp valid?(:ws_init, {:ok, _}), do: true
  defp valid?(:ws_init, {:reject, response}), do: Response.valid?(response) and not Response.streaming?(response)
  defp valid?(:handle_ws, {:ok, _}), do: true
  defp valid?(:handle_ws, {:stop, _}), do: true
  defp valid?(:handle_ws, {:reply, frames, _}), do: is_list(frames) and Enum.all?(frames, &frame?/1)
  defp valid?(:handle_ws_local, verdict), do: verdict in [:pass, :drop]
  defp valid?(:handle_alarm, :ok), do: true
  defp valid?(:handle_alarm, {:error, _}), do: true
  defp valid?(:handle_job, :ok), do: true
  defp valid?(:handle_job, {:error, _}), do: true
  defp valid?(_, _), do: false

  defp frame?({type, data}) when type in [:text, :binary] and is_binary(data), do: true
  defp frame?(_), do: false

  defp iodata?(bytes) when is_binary(bytes), do: true

  defp iodata?(bytes) when is_list(bytes) do
    _ = :erlang.iolist_size(bytes)
    true
  rescue
    ArgumentError -> false
  end

  defp iodata?(_), do: false

  defp validate(_env, :none), do: :none

  # `{:cell, ns, key, partition_key}` names the partition of a partitioned namespace (design §4.2); a
  # last element that is a keyword list holds the options (`consistency:`), also after a partition key.
  defp validate(%Env{} = env, {:cell, ns, key, partition_key, opts} = result) when is_binary(partition_key) do
    with {:ok, consistency} <- consistency(opts),
         {:ok, cell} <- Env.partition(env, {ns, key}, partition_key) do
      {:ok, cell, consistency}
    else
      _ -> bad_route_key(env.deployment, result)
    end
  end

  defp validate(%Env{} = env, {:cell, ns, key, partition_key} = result) when is_binary(partition_key) do
    case Env.partition(env, {ns, key}, partition_key) do
      {:ok, cell} -> {:ok, cell, :strong}
      {:error, _} -> bad_route_key(env.deployment, result)
    end
  end

  defp validate(%Env{deployment: deployment} = env, {:cell, ns, key, opts} = result) when is_list(opts) do
    with {:ok, consistency} <- consistency(opts),
         {:ok, cell} <- plain(env, ns, key) do
      {:ok, cell, consistency}
    else
      _ -> bad_route_key(deployment, result)
    end
  end

  defp validate(%Env{deployment: deployment} = env, {:cell, ns, key} = result) do
    case plain(env, ns, key) do
      {:ok, cell} -> {:ok, cell, :strong}
      :error -> bad_route_key(deployment, result)
    end
  end

  defp validate(%Env{deployment: deployment}, other) do
    Workers.log(deployment, "returned an invalid routing key", inspect(other, limit: 20))
    {:error, {:bad_route_key, other}}
  end

  # A cell of a namespace the worker is granted, not partitioned.
  defp plain(%Env{deployment: deployment} = env, ns, key) do
    with true <- is_map_key(deployment.manifest.cells, ns),
         {:ok, _id} <- Cell.id({ns, key}),
         :ok <- Cell.partitioned(env.instance, {ns, key}) do
      {:ok, {ns, key}}
    else
      _ -> :error
    end
  end

  defp consistency(opts) do
    with true <- Keyword.keyword?(opts),
         [] <- Keyword.keys(opts) -- [:consistency] do
      case Keyword.get(opts, :consistency, :strong) do
        :strong -> {:ok, :strong}
        {:bounded, ms} = bounded when is_integer(ms) and ms > 0 -> {:ok, bounded}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp bad_route_key(deployment, result) do
    Workers.log(deployment, "returned a routing key it may not use", inspect(result))
    {:error, {:bad_route_key, result}}
  end

  defp crashed(env, kind, reason, stacktrace) do
    Workers.log(env.deployment, "crashed", Workers.format_crash(kind, reason, stacktrace))
    {:error, :crashed}
  end
end
