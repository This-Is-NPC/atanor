defmodule Atanor.Cell do
  @moduledoc """
  Cells addressed by `{namespace, key}` (design §4.1).

  The Alambique cell id is `<namespace>.<key>`. A namespace matches
  `[a-z0-9_-]+`; the key follows the placement's id rule. Alambique applies
  the namespace's migrations when the cell wakes (`Atanor.Migrations`), so a
  call on an awake cell is one Alambique call.
  """

  alias Atanor.{Admission, Detector, Dispatch, HotCells, Partition, Registry, Takeover, Unavailable}

  @type address :: {namespace :: String.t(), key :: String.t()}

  @doc "Whether `namespace` is a valid namespace."
  @spec validate_namespace(term) :: :ok | {:error, :invalid_namespace}
  def validate_namespace(ns) when is_binary(ns) and ns != "",
    do: if(namespace?(ns), do: :ok, else: {:error, :invalid_namespace})

  def validate_namespace(_), do: {:error, :invalid_namespace}

  # A byte loop: a regex literal is imported again at each use on OTP 28.
  defp namespace?(<<c, rest::binary>>) when c in ?a..?z or c in ?0..?9 or c in [?_, ?-], do: namespace?(rest)
  defp namespace?(rest), do: rest == ""

  @doc "The Alambique cell id of an address."
  @spec id(address) :: {:ok, String.t()} | {:error, :invalid_namespace | :invalid_key}
  def id({ns, key}) do
    with :ok <- validate_namespace(ns), :ok <- validate_key(key), do: {:ok, ns <> "." <> key}
  end

  def id(_), do: {:error, :invalid_address}

  @doc "The address of an Alambique cell id."
  @spec parse(String.t()) :: {:ok, address} | {:error, :invalid_cell_id}
  def parse(id) when is_binary(id) do
    with [ns, key] <- String.split(id, ".", parts: 2),
         {:ok, ^id} <- id({ns, key}) do
      {:ok, {ns, key}}
    else
      _ -> {:error, :invalid_cell_id}
    end
  end

  @doc """
  Runs a read statement. See `Alambique.query/5`. Pass `verify_lease: true` for
  a read that must not be stale: after a takeover the old owner can answer for a
  short time (design §8.12).
  """
  @spec query(atom, address, String.t(), list, keyword) :: {:ok, map} | {:error, term}
  def query(instance, address, sql, params \\ [], opts \\ []),
    do: call(instance, address, :read, &run_query(instance, &1, &2, {sql, params, opts}))

  defp run_query(instance, alambique, id, {sql, params, opts} = query) do
    result = within_deadline(alambique, id, :read, opts, &Alambique.query(alambique, id, sql, params, &1))

    with {:error, reason} <- result,
         true <- fallback_to_peer?(reason, opts) do
      peer_query(instance, alambique, id, query, result)
    else
      _ -> result
    end
  end

  defp fallback_to_peer?(reason, opts) do
    Node.list() != [] and opts[:verify_lease] != true and
      Keyword.get(opts, :consistency, :strong) == :strong and
      store_unreadable?(reason)
  end

  defp store_unreadable?(:store_unavailable), do: true
  defp store_unreadable?({:lease_unreadable, _}), do: true
  defp store_unreadable?({:store, _}), do: true
  defp store_unreadable?(_), do: false

  defp peer_query(instance, alambique, id, query, error) do
    with {:ok, peer} <- Alambique.owner(alambique, id, peers: true),
         true <- peer != node() and not Detector.blocked?(instance, peer) do
      call_peer_query(instance, peer, {alambique, id, query}, error)
    else
      _ -> error
    end
  end

  defp call_peer_query(instance, peer, {alambique, id, {sql, params, opts}}, error) do
    timeout = peer_query_timeout(instance, opts)
    call_opts = Keyword.put(opts, :timeout, timeout)

    try do
      :erpc.call(peer, Alambique, :query, [alambique, id, sql, params, call_opts], timeout)
    catch
      _, _ -> error
    end
  end

  defp peer_query_timeout(instance, opts) do
    base = opts[:timeout] || Registry.config(instance).routing.remote_timeout_ms

    case deadline_left(:read) do
      :infinity -> base
      left -> min(max(left, 1), base)
    end
  end

  @doc "Runs a write statement. See `Alambique.execute/5`."
  @spec execute(atom, address, String.t(), list, keyword) :: {:ok, map} | {:error, term}
  def execute(instance, address, sql, params \\ [], opts \\ []),
    do:
      call(
        instance,
        address,
        :write,
        &within_deadline(&1, &2, :write, opts, fn opts -> Alambique.execute(&1, &2, sql, params, opts) end)
      )

  @doc "Runs `fun` in one transaction. See `Alambique.transaction/4`."
  @spec transaction(atom, address, (Alambique.Tx.t() -> term), keyword) :: {:ok, term} | {:error, term}
  def transaction(instance, address, fun, opts \\ []),
    do:
      call(
        instance,
        address,
        :write,
        &within_deadline(&1, &2, :write, opts, fn opts -> Alambique.transaction(&1, &2, fun, opts) end)
      )

  @doc """
  Replaces the cell with its state at `target`. See `Alambique.rewind/4`. Design
  §15.10.
  """
  @spec rewind(atom, address, term, keyword) :: :ok | {:ok, term} | {:error, term}
  def rewind(instance, address, target, opts \\ []),
    do: call(instance, address, :admin, &Alambique.rewind(&1, &2, target, opts))

  @doc """
  Where the cell's replicated chain ends. See `Alambique.position/3`.
  """
  @spec position(atom, address, keyword) :: {:ok, term} | {:error, term}
  def position(instance, address, opts \\ []),
    do: call(instance, address, :admin, &Alambique.position(&1, &2, opts))

  @doc """
  Turns the read replicas of a cell on or off in the whole cluster, or reads the switch without waking the
  cell. See `Alambique.replicas/3`. The instance needs `alambique: [replicas: []]`. Design §19.
  """
  @spec replicas(atom, address, boolean) :: :ok | {:error, term}
  def replicas(instance, address, on?) when is_boolean(on?) do
    with {:ok, id} <- id(address), do: Alambique.replicas(Registry.config(instance).alambique, id, on?)
  end

  @spec replicas(atom, address) :: {:ok, boolean} | {:error, term}
  def replicas(instance, address) do
    with {:ok, id} <- id(address), do: Alambique.replicas(Registry.config(instance).alambique, id)
  end

  @doc """
  The node that serves the cell, waking the cell where a call would. See
  `Alambique.touch/3`. Design §8.
  """
  @spec owner(atom, address) :: {:ok, node} | {:error, term}
  def owner(instance, address) do
    with {:ok, id} <- id(address) do
      owner_for_id(instance, Registry.config(instance), id)
    end
  end

  defp owner_for_id(instance, config, id) do
    with :ok <- wake_gate(instance, config, id),
         :ok <- patience() do
      if HotCells.gated?(config), do: HotCells.hold(instance, id, config.hot_cells.move_timeout_ms)
      touch_owner(instance, config.alambique, id)
    end
  end

  defp touch_owner(instance, alambique, id) do
    case within_deadline(alambique, id, :touch, [], &Alambique.touch(alambique, id, &1)) do
      {:error, :timeout} -> if Admission.expired?(), do: queue_timeout(), else: {:error, :timeout}
      result -> note_outcome(instance, result)
    end
  end

  # While the node is over its memory mark, a call for a cell that no member holds awake would wake it:
  # it gets `overloaded` instead. A cell awake here or on another node is served or forwarded.
  # `owner/3` with `peers: true` asks the members' registries, never the store, and never wakes a cell.
  defp wake_gate(instance, config, id) do
    if Admission.memory_refusing?(instance) and not match?({:ok, _}, Alambique.owner(config.alambique, id, peers: true)) do
      Admission.refuse_call(instance, :wake_gate)
      mark_overload(:wake_gate)
      {:error, {:unavailable, :overloaded}}
    else
      :ok
    end
  end

  # A call waits while its cell moves (design §8.15), then counts for the placement of hot cells.
  defp hot_cells(instance, config, id, kind) do
    HotCells.hold(instance, id, config.hot_cells.move_timeout_ms)
    if config.hot_cells.enabled, do: HotCells.count(instance, id, kind)
  end

  @doc "Puts the cell to sleep. See `Alambique.hibernate/3`."
  @spec hibernate(atom, address, keyword) :: :ok | {:error, term}
  def hibernate(instance, address, opts \\ []),
    do: call(instance, address, :admin, &Alambique.hibernate(&1, &2, opts))

  @doc """
  Moves the cell to `node`: its owner hibernates it and `node` wakes it. See `Alambique.move/4`. Use
  `Atanor.HotCells.move/4`, which also tells the other nodes (design §8.15).
  """
  @spec move(atom, address, node, keyword) :: {:ok, node} | {:error, term}
  def move(instance, address, node, opts \\ []),
    do: call(instance, address, :admin, &Alambique.move(&1, &2, node, opts))

  # A call whose owner is a node confirmed down takes the cell over and runs
  # again, here (design §8.10). A wake that lost a takeover race on this node
  # answers `epoch_changed` or `contended` to the calls waiting for it; they did
  # not run, so they are repeated.
  # Reads and writes are counted for the placement of hot cells (design §8.15).
  @unknown {__MODULE__, :unknown_outcome}
  @wrote {__MODULE__, :wrote}
  @bounded {__MODULE__, :bounded}
  # The deadline passed during the wake: the call was not sent.
  @unsent {__MODULE__, :unsent}
  @unanswered {__MODULE__, :unanswered}

  defp call(instance, address, kind, fun) do
    with {:ok, id} <- id(address),
         :ok <- granted(instance, address, kind),
         config = Registry.config(instance),
         :ok <- maybe_wake_gate(instance, config, id, kind),
         :ok <- maybe_patience(kind) do
      if HotCells.gated?(config) and kind != :admin, do: hot_cells(instance, config, id, kind)
      Process.delete(@bounded)
      Process.delete(@unsent)
      instance |> run(id, fun, config.takeover.attempts, nil) |> timed_out(kind) |> wrote(kind)
    end
  end

  defp maybe_wake_gate(_instance, _config, _id, :admin), do: :ok
  defp maybe_wake_gate(instance, config, id, _kind), do: wake_gate(instance, config, id)

  defp maybe_patience(:admin), do: :ok
  defp maybe_patience(_kind), do: handler_patience()

  # The request deadline (`Atanor.Admission`) bounds the wait of a cell call. A call that did not start is
  # refused with `queue_timeout`; a read that is still waiting when the deadline passes is refused the same way.
  # A write that is still waiting may have been applied, so its timeout is an unknown outcome, as for any
  # write that times out. A handler that has written, or whose write is unknown, is not bounded any more:
  # refusing its next call would say that the request did not run, and the handler must finish what it began.
  @doc false
  # The error of a call that waited past the deadline, with the cause for the 503 body.
  @spec queue_timeout() :: {:error, {:unavailable, :overloaded}}
  def queue_timeout do
    mark_overload(:queue_timeout)
    {:error, {:unavailable, :overloaded}}
  end

  # Nothing was sent yet: a request past its deadline refuses.
  defp patience, do: if(Admission.expired?(), do: queue_timeout(), else: :ok)

  defp handler_patience, do: if(committed?(), do: :ok, else: patience())

  defp committed?, do: Process.get(@wrote) == true or Process.get(@unknown) == true

  @doc false
  # Runs `call.(opts)`, a call to Alambique, within what the deadline of the request leaves. A call always
  # runs in the process of the caller, awake cell or not, and answers within Alambique's `:timeout`. A call
  # that would wake the cell waits for the wake first, on a process of its own (`Alambique.touch/3`) that the
  # request leaves at the deadline and the wake finishes without it. Nothing was sent then: a read or a write
  # is refused with `queue_timeout`. If the cell sleeps again between the wake and the call, the call wakes it
  # once more, bounded by `:timeout`. A write to a cell that has a process waits the same way only while
  # `Alambique.load/2` reports it waking, because a write queued behind the wake commits after it. `{:error, :timeout}` says the call did not answer in time, which for a
  # write is an unknown outcome.
  @spec within_deadline(atom, String.t(), :read | :write | :touch | :admin, keyword, (keyword -> term)) :: term
  def within_deadline(alambique, id, kind, opts, call) do
    case deadline_left(kind) do
      :infinity -> call.(opts)
      left -> within_bounded_deadline(alambique, id, kind, opts, call, left)
    end
  end

  defp deadline_left(:admin), do: :infinity
  defp deadline_left(_kind), do: if(committed?(), do: :infinity, else: Admission.remaining())

  defp within_bounded_deadline(alambique, id, kind, opts, call, left) do
    Process.put(@bounded, true)

    case {kind, Alambique.load(alambique, id)} do
      {:touch, :none} ->
        detached(max(left, 0), fn -> call.(opts) end)

      {_, :none} ->
        woken(detached(max(left, 0), fn -> Alambique.touch(alambique, id) end), call, opts)

      # A write sent to a cell that is still waking commits after the wake. The touch queues behind the wake,
      # so a write that waits for it past the deadline was not sent. An awake cell needs no touch.
      {:write, {:ok, %{waking: true}}} ->
        woken(Alambique.touch(alambique, id, timeout: max(left, 1)), call, opts)

      _ ->
        bounded(call, opts, left)
    end
  end

  defp woken({:ok, _}, call, opts), do: bounded(call, opts, Admission.remaining())

  defp woken({:error, :timeout}, _call, _opts) do
    Process.put(@unsent, true)
    {:error, :timeout}
  end

  defp woken(error, _call, _opts), do: error

  defp bounded(call, opts, left),
    do: call.(Keyword.put(opts, :timeout, min(max(left, 1), opts[:timeout] || :infinity)))

  defp detached(left, fun) do
    alias = :erlang.alias()

    spawn(fn ->
      send(alias, {alias, try(do: {:ok, fun.()}, catch: (kind, reason -> {:raised, kind, reason, __STACKTRACE__}))})
    end)

    receive do
      {^alias, {:ok, result}} -> result
      {^alias, {:raised, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
    after
      left ->
        :erlang.unalias(alias)
        {:error, :timeout}
    end
  end

  defp timed_out({:error, :timeout} = error, :write) do
    if Process.get(@unsent) == true do
      queue_timeout()
    else
      Process.put(@unknown, true)
      error
    end
  end

  defp timed_out({:error, :timeout} = error, :read) do
    if Process.get(@unsent) == true or (Process.get(@bounded) == true and Admission.expired?()) do
      queue_timeout()
    else
      Process.put(@unanswered, true)
      error
    end
  end

  defp timed_out(result, _kind), do: result

  # A handler that had a write acknowledged has part of its effect durable: a later refusal of
  # another call says the call did not run, which is no longer true of the handler, so it is unknown.
  defp wrote({:ok, _} = result, :write) do
    Process.put(@wrote, true)
    result
  end

  defp wrote({:error, _} = error, _kind) do
    if Process.get(@wrote) && Unavailable.from_error(error), do: Process.put(@unknown, true)
    error
  end

  defp wrote(result, _kind), do: result

  @unavailable {__MODULE__, :unavailable_reason}
  @cause {__MODULE__, :overload_cause}

  @doc false
  # Whether a cell write of the calling process answered `:outcome_unknown` since `clear_unknown/0`.
  @spec unknown_outcome?() :: boolean
  def unknown_outcome?, do: Process.get(@unknown, false)

  @doc false
  @spec clear_unknown() :: term
  def clear_unknown do
    Process.delete(@wrote)
    Process.delete(@unknown)
  end

  @doc false
  # Records the availability reason of a failed cell call for `Atanor.Dispatch`.
  @spec mark_unavailable(atom) :: term
  def mark_unavailable(reason) when is_atom(reason), do: Process.put(@unavailable, reason)

  @doc false
  # The availability reason of the last failed cell call since `clear_unavailable/0`.
  @spec unavailable_reason() :: term
  def unavailable_reason, do: Process.get(@unavailable)

  @doc false
  # Whether a cell read of the calling process timed out since `clear_unavailable/0`. `Atanor.Jobs` counts it
  # as an error of the infrastructure, not of the handler, however the handler reports it.
  @spec unanswered?() :: boolean
  def unanswered?, do: Process.get(@unanswered, false)

  @returned {__MODULE__, :returned}

  @doc false
  # Runs `call`, a cell call made for a handler, and keeps the error it returns when the call itself failed for
  # an availability reason, an unknown outcome or a timed out read. `returned_errors/0` then holds the terms
  # that Atanor gave the handler, so `Atanor.Dispatch` can tell a job that passes one on from one that
  # makes its own. The marks of earlier calls are left as they were.
  @spec recording((-> result)) :: result when result: term
  def recording(call) do
    keys = [@unknown, @unavailable, @unanswered, @cause]
    saved = for key <- keys, do: {key, Process.get(key)}
    Enum.each(keys, &Process.delete/1)

    try do
      result = call.()

      with {:error, reason} <- result,
           true <- Enum.any?([@unknown, @unavailable, @unanswered], &(Process.get(&1) not in [nil, false])) do
        Process.put(@returned, [reason | Process.get(@returned, [])])
      end

      result
    after
      for {key, value} <- saved, value != nil and Process.get(key) == nil, do: Process.put(key, value)
    end
  end

  @doc false
  # The error terms of `recording/1` since `clear_unavailable/0`.
  @spec returned_errors() :: [term]
  def returned_errors, do: Process.get(@returned, [])

  @doc false
  @spec clear_unavailable() :: term
  def clear_unavailable do
    Process.delete(@returned)
    Process.delete(@unanswered)
    Process.delete(@cause)
    Process.delete(@unavailable)
  end

  @doc false
  # Records an `:overloaded` refusal with the gate that made it (`Atanor.Unavailable.cause/1`), for the 503 body.
  @spec mark_overload(atom) :: term
  def mark_overload(cause) when is_atom(cause) do
    Process.put(@cause, cause)
    Process.put(@unavailable, :overloaded)
  end

  @doc false
  # The gate behind the last `:overloaded` since `clear_unavailable/0`, `nil` when unknown.
  @spec overload_cause() :: atom | nil
  def overload_cause, do: Process.get(@cause)

  @handler {__MODULE__, :handler_deadline}

  @doc false
  # Marks the calling process as running a handler until `end_handler/1`, with the time it has left
  # (`:infinity` when it has no deadline of its own). A cell call from a handler waits for an owner that
  # leaves, like one that `Atanor.Dispatch` routes (design §8.11). Returns what `end_handler/1` restores.
  @spec begin_handler(non_neg_integer | :infinity) :: integer | :infinity | nil
  def begin_handler(left_ms \\ :infinity) do
    previous = Process.get(@handler)
    deadline = if left_ms == :infinity, do: :infinity, else: System.monotonic_time(:millisecond) + left_ms
    # Numbers sort before `:infinity`.
    Process.put(@handler, if(previous == nil, do: deadline, else: min(previous, deadline)))
    previous
  end

  @doc false
  @spec end_handler(integer | :infinity | nil) :: term
  def end_handler(nil), do: Process.delete(@handler)
  def end_handler(previous), do: Process.put(@handler, previous)

  @doc false
  # Whether an answer to a cell call says the call did not run because its owner is leaving or has stopped:
  # `:draining` (the router refused it) or `:stopped` (a stopped Alambique instance failed before it looked at
  # the call). `nil` for any other answer.
  @spec refusal(term) :: :draining | :stopped | nil
  def refusal({:error, :draining}), do: :draining
  def refusal({:error, {:forward_failed, {:error, reason}}}), do: stopped(reason)
  def refusal(_), do: nil

  # What Alambique f3aa20c still raises, as `ArgumentError`/`badarg`, for a call that did not run:
  # * `ets:lookup` of the admission table that a stopping instance deletes, the first thing a wake does
  #   (`Config.delete/1` is covered by Alambique, deleting the table alone is not);
  # * the caller's own `Router.erpc/3`, which reads the config of its instance before it sends.
  defp stopped({:exception, :badarg, [{:ets, :lookup, [table, {:failed, _}], _} | _]}) when is_atom(table),
    do: if(String.ends_with?(Atom.to_string(table), ".Admission"), do: :stopped)

  defp stopped(%ArgumentError{message: "no Alambique instance named " <> _}), do: :stopped
  defp stopped(_), do: nil

  # A refused call waits for the handoff while the handler has time and `routing.leave_wait_ms` lasts. A
  # router that is draining says so itself; a stopped instance counts only while a node announced that it
  # leaves, as in `Atanor.Dispatch`.
  defp refused(instance, id, fun, until, result, kind) do
    if Process.get(@handler) != nil and (kind == :draining or Detector.any_left?(instance)) do
      Dispatch.wait(instance, true, 2, until, &retry_refused(instance, id, fun, result, &1, &2))
    else
      unrun(instance, result)
    end
  end

  defp retry_refused(instance, id, fun, result, attempts, until) do
    if attempts <= 1 or past_deadline?() do
      unrun(instance, result)
    else
      Process.sleep(Registry.config(instance).routing.retry_ms)
      run(instance, id, fun, Registry.config(instance).takeover.attempts, until)
    end
  end

  defp past_deadline? do
    case Process.get(@handler) do
      deadline when is_integer(deadline) -> System.monotonic_time(:millisecond) >= deadline
      _ -> false
    end
  end

  # The call did not run: the router's own answer stays as it is, a stopped instance is a draining owner.
  defp unrun(instance, {:error, :draining} = result), do: note_outcome(instance, result)
  defp unrun(_instance, _result), do: unavailable(:owner_down)

  defp run(instance, id, fun, attempts, until) do
    alambique = Registry.config(instance).alambique
    ctx = %{instance: instance, alambique: alambique, id: id, fun: fun, attempts: attempts, until: until}
    handle_run_result(fun.(alambique, id), ctx)
  end

  defp handle_run_result({:error, {:unavailable, owner, _}}, %{
         instance: instance,
         alambique: alambique,
         id: id,
         fun: fun
       }) do
    case Takeover.recover(instance, id, owner) do
      {:ok, _} -> note_outcome(instance, fun.(alambique, id))
      :stale -> note_outcome(instance, fun.(alambique, id))
      :no_quorum -> unavailable(:no_quorum)
      {:error, reason} -> unavailable(Unavailable.reason(reason) || :owner_unreachable)
    end
  end

  defp handle_run_result({:error, {:epoch_changed, _}}, %{attempts: attempts} = ctx) when attempts > 1,
    do: run(ctx.instance, ctx.id, ctx.fun, attempts - 1, ctx.until)

  defp handle_run_result({:error, {:contended, _, _}}, %{attempts: attempts} = ctx) when attempts > 1,
    do: run(ctx.instance, ctx.id, ctx.fun, attempts - 1, ctx.until)

  defp handle_run_result({:error, :outcome_unknown} = unknown, _ctx) do
    Process.put(@unknown, true)
    unknown
  end

  defp handle_run_result(other, %{instance: instance, id: id, fun: fun, until: until}) do
    case refusal(other) do
      nil ->
        note_outcome(instance, other)
        other

      kind ->
        refused(instance, id, fun, until, other, kind)
    end
  end

  defp unavailable(reason) do
    Process.put(@unavailable, reason)
    {:error, {:unavailable, reason}}
  end

  defp note_outcome(_instance, {:error, :outcome_unknown} = unknown) do
    Process.put(@unknown, true)
    unknown
  end

  # An upload that failed stopped the cell: the batch may have reached the store (Alambique design §8).
  defp note_outcome(_instance, {:error, {:sync_failed, _}} = unknown) do
    Process.put(@unknown, true)
    unknown
  end

  # A call refused because a node of another store is in the cluster is a configuration error,
  # not unavailability. The worker may map it to anything; the ingress still names it (design §8.4).
  defp note_outcome(instance, {:error, {:foreign_store, node}} = error) do
    Unavailable.foreign_store(instance, node)
    Process.put(@unavailable, {:foreign_store, node})
    error
  end

  defp note_outcome(_instance, error) do
    if reason = Unavailable.from_error(error) do
      Process.put(@unavailable, reason)
      if reason == :overloaded, do: Process.put(@cause, Unavailable.cause(error))
    end

    error
  end

  defp granted(instance, {ns, _} = address, kind) do
    case Registry.namespace(instance, ns) do
      {:ok, _} -> check_partition_access(instance, address, kind)
      :error -> {:error, {:unknown_namespace, ns}}
    end
  end

  defp check_partition_access(instance, address, kind) do
    case partitioned(instance, address) do
      :ok ->
        if kind == :write and partition_fenced?(instance, address),
          do: unavailable(:fenced),
          else: :ok

      {:error, {:unavailable, :fenced}} ->
        unavailable(:fenced)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Whether `address` can be used in its namespace: always in one that is not
  partitioned; in a partitioned one only the physical keys of its active epoch
  (`{:error, {:partition_required, namespace}}` for invalid keys, or
  `{:error, {:unavailable, :fenced}}` for a stale or pending reshard epoch,
  design §4.2).
  """
  @spec partitioned(atom, address) ::
          :ok | {:error, {:partition_required, String.t()} | {:unavailable, :fenced}}
  def partitioned(instance, {ns, key}) do
    case Registry.partition_layout(instance, ns) do
      nil -> :ok
      %{epoch: epoch, partitions: n} -> check_partition_key(instance, ns, key, epoch, n)
    end
  end

  @doc """
  Whether `address` belongs to a partition shard currently write-fenced for
  online resharding.
  """
  @spec partition_fenced?(atom, address) :: boolean
  def partition_fenced?(instance, {ns, key}) do
    case {Registry.partition_meta(instance, ns), Partition.split_epoch(key)} do
      {%{fenced_epoch: fenced_epoch, fenced_shards: shards}, {:ok, {_, index, key_epoch}}}
      when fenced_epoch == key_epoch ->
        MapSet.member?(shards, index)

      _ ->
        false
    end
  end

  @doc false
  # Validates both partition epoch membership and write-fence status before side-effecting store writes (e.g. alarms).
  @spec check_writable_partition(atom, address) ::
          :ok | {:error, {:partition_required, String.t()} | {:unavailable, :fenced}}
  def check_writable_partition(instance, address) do
    with :ok <- partitioned(instance, address) do
      if partition_fenced?(instance, address), do: unavailable(:fenced), else: :ok
    end
  end

  defp check_partition_key(instance, ns, key, active_epoch, active_n) do
    case Partition.split_epoch(key) do
      {:ok, {_, index, ^active_epoch}} when index < active_n ->
        :ok

      {:ok, {_, _index, key_epoch}} when key_epoch < active_epoch ->
        {:error, {:unavailable, :fenced}}

      {:ok, {_, index, key_epoch}} ->
        if pending_partition?(Registry.partition_meta(instance, ns), key_epoch, index),
          do: {:error, {:unavailable, :fenced}},
          else: {:error, {:partition_required, ns}}

      :error ->
        {:error, {:partition_required, ns}}
    end
  end

  defp pending_partition?(%{pending_epoch: epoch, pending_partitions: n}, epoch, index)
       when is_integer(epoch) and is_integer(n) and index < n,
       do: true

  defp pending_partition?(_, _, _), do: false

  defp validate_key(key) when is_binary(key) and key != "",
    do: if(String.contains?(key, ["/", <<0>>]), do: {:error, :invalid_key}, else: :ok)

  defp validate_key(_), do: {:error, :invalid_key}
end
