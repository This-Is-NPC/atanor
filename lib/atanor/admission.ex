defmodule Atanor.Admission do
  @moduledoc """
  Admission control of the HTTP ingress (design §7.1): a node refuses with 503
  `overloaded` before it dies of memory.

  Three gates, checked first in `Atanor.HTTP.call/2`:

    * the memory gate refuses while the working set of the cgroup (`memory.current` minus the
      `inactive_file` of `memory.stat`, so reclaimable page cache never counts) is at least
      `memory: [refuse_fraction:]` of the limit, and resumes below that fraction minus 5 points;
    * the disk gate refuses while `data_dir` holds at least `disk: [refuse_fraction:]` of the disk budget
      (`Atanor.Disk` samples it and calls `disk_sample/2`), and resumes 5 points below;
    * the in-flight gate refuses at once when `http: [max_in_flight:]` requests are being served.

  `step/2` is the pure model (state and event to decision), which the property tests check. The node runs
  it as a sampler process, which reads the cgroup every `memory: [sample_ms:]` and publishes the verdict
  in an `:atomics`, so a request pays two reads and an ETS insert.

  A request that is admitted also gets a wait deadline, `http: [queue_wait_ms:]` (default 5 s) after its admission,
  kept in the process dictionary of the request process. The places where a request waits, not where it works,
  ask `remaining/0` and refuse with 503 `queue_timeout` once it has passed (design §7.1): before the handler
  starts, while the cell owner is found or woken, and for a cell call or a WASM queue slot while the handler has
  not written yet. A request gives its slot up while the client sends the body, and the deadline starts again
  when it is admitted after it.

  A request is an ETS row keyed by its process: the in-flight count is the table size. A handler that is
  killed does not run `after`, so the sampler also drops the rows of dead processes on every tick.

  A cell call that would wake a cell (it has no process on this node) is refused with `overloaded` while the
  memory gate refuses (`Atanor.Cell`): a request already in flight can still start a wake, and a burst of
  wakes of admitted requests is what the gate at the ingress cannot see.

  A sample older than 10 sample periods is ignored (the gates fail open). A dead sampler restarts the
  node (the supervisor is `one_for_all`), and a live one that stalls under CPU starvation must not refuse
  forever on a stale reading; the in-flight gate still bounds the node then.
  """
  use GenServer

  require Logger

  alias Atanor.{Disk, Memory}

  @hysteresis 0.05
  @stale_periods 10

  @refused_memory 1
  @refused_in_flight 2
  @working_set 3
  @refusing 4
  @sampled_at 5
  @refused_disk 6
  @disk_used 7
  @disk_refusing 8
  @disk_sampled_at 9
  @refused_wake 10
  @refused_queue 11
  @refused_worker_queue 12
  @refused_nested 13
  @refused_awake_limit 14
  @refused_busy 15
  @refused_disk_full 16
  @refused_unavailable 17
  @wakes 18
  @compaction_none 19
  @compaction_done 20
  @compaction_deadline 21
  @compaction_error 22
  @tail_max 23
  @warned_at 24
  @wake_ms_total 25
  @wake_ms_max 26
  @compaction_deadline_error 27
  @overloaded_no_wait 28
  @overloaded_queue_full 29
  @overloaded_wait_expired 30
  @overloaded_crowded 31
  @overloaded_max_children 32
  @compaction_busy 33
  @lazy_ok 34
  @lazy_error 35
  @lazy_pages 36
  @lazy_misses 37
  @lazy_ms_total 38
  @lazy_ms_max 39
  @counters 39
  @warn_every_ms 1_000
  @deadline {__MODULE__, :deadline}

  @doc "The gap, as a fraction of the limit, between the refuse and the resume marks."
  @spec hysteresis() :: float
  def hysteresis, do: @hysteresis

  ## Pure model

  @type state :: %{
          max_in_flight: pos_integer,
          refuse_at: number | nil,
          resume_at: number | nil,
          in_flight: non_neg_integer,
          refusing: boolean,
          working_set: non_neg_integer,
          disk_refuse_at: number | nil,
          disk_resume_at: number | nil,
          disk_refusing: boolean,
          disk_used: non_neg_integer
        }
  @type event :: {:sample, non_neg_integer} | {:disk, non_neg_integer} | :enter | :leave
  @type decision :: :ok | :admit | {:refuse, :memory | :disk | :in_flight}

  @doc """
  The state of a node. `limit` is the memory limit in bytes, `nil` when the memory gate is off. `disk` is
  `{budget_bytes, refuse_fraction}` of the disk gate, `nil` when it is off.
  """
  @spec new(pos_integer | nil, number | nil, pos_integer, {pos_integer, number} | nil) :: state
  def new(limit, refuse_fraction, max_in_flight, disk \\ nil) do
    {disk_refuse_at, disk_resume_at} =
      case disk do
        {budget, fraction} -> {budget * fraction, budget * (fraction - @hysteresis)}
        nil -> {nil, nil}
      end

    {refuse_at, resume_at} =
      if limit && refuse_fraction,
        do: {limit * refuse_fraction, limit * (refuse_fraction - @hysteresis)},
        else: {nil, nil}

    %{
      max_in_flight: max_in_flight,
      refuse_at: refuse_at,
      resume_at: resume_at,
      in_flight: 0,
      refusing: false,
      working_set: 0,
      disk_refuse_at: disk_refuse_at,
      disk_resume_at: disk_resume_at,
      disk_refusing: false,
      disk_used: 0
    }
  end

  @doc "One event: a sample of the working set or of the disk use, a request that enters, or one that leaves."
  @spec step(state, event) :: {decision, state}
  def step(%{disk_refuse_at: nil} = state, {:disk, bytes}), do: {:ok, %{state | disk_used: bytes}}

  def step(state, {:disk, bytes}) do
    refusing = Disk.hold(state.disk_refusing, bytes, state.disk_refuse_at, state.disk_resume_at)
    {:ok, %{state | disk_used: bytes, disk_refusing: refusing}}
  end

  def step(%{refuse_at: nil} = state, {:sample, bytes}), do: {:ok, %{state | working_set: bytes}}

  def step(state, {:sample, bytes}) do
    refusing =
      cond do
        bytes >= state.refuse_at -> true
        bytes < state.resume_at -> false
        true -> state.refusing
      end

    {:ok, %{state | working_set: bytes, refusing: refusing}}
  end

  def step(%{refusing: true} = state, :enter), do: {{:refuse, :memory}, state}
  def step(%{disk_refusing: true} = state, :enter), do: {{:refuse, :disk}, state}

  def step(%{in_flight: n, max_in_flight: max} = state, :enter) when n >= max, do: {{:refuse, :in_flight}, state}

  def step(state, :enter), do: {:admit, %{state | in_flight: state.in_flight + 1}}

  def step(state, :leave), do: {:ok, %{state | in_flight: max(state.in_flight - 1, 0)}}

  ## Ingress

  @doc false
  @spec enter(atom) :: :ok | {:refuse, :memory | :disk | :in_flight}
  def enter(name) do
    handle = handle(name)

    cond do
      refusing?(handle) ->
        :atomics.add(handle.counters, @refused_memory, 1)
        {:refuse, :memory}

      disk_refusing?(handle) ->
        :atomics.add(handle.counters, @refused_disk, 1)
        {:refuse, :disk}

      # A row that exists is the same process entering again: it holds one slot.
      :ets.insert_new(handle.table, {self()}) and :ets.info(handle.table, :size) > handle.max_in_flight ->
        :ets.delete(handle.table, self())
        :atomics.add(handle.counters, @refused_in_flight, 1)
        {:refuse, :in_flight}

      true ->
        start_clock(handle.queue_wait_ms)
        :ok
    end
  end

  defp start_clock(:infinity), do: Process.delete(@deadline)
  defp start_clock(ms), do: Process.put(@deadline, System.monotonic_time(:millisecond) + ms)

  @doc false
  # The time the request of the calling process may still wait: `:infinity` without a deadline, otherwise
  # the milliseconds left, zero or negative once it has passed.
  @spec remaining() :: :infinity | integer
  def remaining do
    case Process.get(@deadline) do
      nil -> :infinity
      deadline when is_integer(deadline) -> deadline - System.monotonic_time(:millisecond)
    end
  end

  @doc false
  @spec expired?() :: boolean
  def expired?, do: remaining() != :infinity and remaining() <= 0

  @doc false
  # Counts a call the node refused after admitting the request, by the gate that refused it (`call_causes/0`).
  @call_causes [:wake_gate, :queue_timeout, :worker_queue, :nested_calls, :awake_limit, :busy, :disk_full]
  @spec call_causes() :: [atom]
  def call_causes, do: @call_causes

  @spec refuse_call(atom, atom) :: :ok
  def refuse_call(name, :wake_gate), do: add(name, @refused_wake)
  def refuse_call(name, :queue_timeout), do: add(name, @refused_queue)
  def refuse_call(name, :worker_queue), do: add(name, @refused_worker_queue)
  def refuse_call(name, :nested_calls), do: add(name, @refused_nested)
  def refuse_call(name, :awake_limit), do: add(name, @refused_awake_limit)
  def refuse_call(name, :busy), do: add(name, @refused_busy)
  def refuse_call(name, :disk_full), do: add(name, @refused_disk_full)

  @doc false
  # Counts a 503 that is not an overload refusal counted above (`stats/1`, `unavailable_by_reason`). Any
  # reason that is not an atom is `other`, so the map stays small.
  @spec refuse_unavailable(atom, atom | term) :: :ok
  def refuse_unavailable(name, reason) do
    handle = handle(name)
    key = if is_atom(reason), do: reason, else: :other
    :atomics.add(handle.counters, @refused_unavailable, 1)
    _ = :ets.update_counter(handle.reasons, key, 1, {key, 0})
    :ok
  end

  @doc false
  # Counts a cell woken on this node (`wakes/1`) and the `ms` the wake took (`wake_ms/1`). A node that is
  # stopping has no counters left.
  @spec wake(atom, non_neg_integer) :: :ok
  def wake(name, ms) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        :ok

      %{counters: counters} ->
        :atomics.add(counters, @wakes, 1)
        :atomics.add(counters, @wake_ms_total, ms)
        put_max(counters, @wake_ms_max, ms)
    end
  end

  @doc "The cells woken on this node since it started."
  @spec wakes(atom) :: non_neg_integer
  def wakes(name), do: :atomics.get(handle(name).counters, @wakes)

  @doc "The time the wakes of `wakes/1` took: the sum and the longest one, in milliseconds."
  @spec wake_ms(atom) :: %{total: non_neg_integer, max: non_neg_integer}
  def wake_ms(name) do
    counters = handle(name).counters
    %{total: :atomics.get(counters, @wake_ms_total), max: :atomics.get(counters, @wake_ms_max)}
  end

  @doc false
  # Counts a lazy restore that ended (`lazy_restores/1`): its `result`, the `pages` it fetched, the `misses`
  # (pages a query waited for) and the `ms` it took.
  @spec lazy_restore(atom, atom, non_neg_integer, non_neg_integer, non_neg_integer) :: :ok
  def lazy_restore(name, result, pages, misses, ms) do
    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        :ok

      %{counters: counters} ->
        :atomics.add(counters, if(result == :ok, do: @lazy_ok, else: @lazy_error), 1)
        :atomics.add(counters, @lazy_pages, pages)
        :atomics.add(counters, @lazy_misses, misses)
        :atomics.add(counters, @lazy_ms_total, ms)
        put_max(counters, @lazy_ms_max, ms)
    end
  end

  @doc "The lazy restores on this node since it started: how many ended `ok` and in `error`, their pages and misses, and the time they took (sum and longest, in milliseconds)."
  @spec lazy_restores(atom) :: %{atom => non_neg_integer}
  def lazy_restores(name) do
    counters = handle(name).counters
    get = &:atomics.get(counters, &1)

    %{
      ok: get.(@lazy_ok),
      error: get.(@lazy_error),
      pages: get.(@lazy_pages),
      misses: get.(@lazy_misses),
      ms_total: get.(@lazy_ms_total),
      ms_max: get.(@lazy_ms_max)
    }
  end

  @compaction_counters %{
    none: @compaction_none,
    done: @compaction_done,
    deadline: @compaction_deadline,
    deadline_error: @compaction_deadline_error,
    busy: @compaction_busy,
    error: @compaction_error
  }

  @overloaded_counters %{
    no_wait: @overloaded_no_wait,
    queue_full: @overloaded_queue_full,
    wait_expired: @overloaded_wait_expired,
    crowded: @overloaded_crowded,
    max_children: @overloaded_max_children
  }

  @doc false
  # Counts a wake Alambique refused with `{:error, :overloaded}`, by the reason of its event (`stats/1`,
  # `awake_limit_by`). Any other reason is ignored.
  @spec overloaded(atom, atom) :: :ok
  def overloaded(name, reason) do
    with %{counters: counters} <- :persistent_term.get({__MODULE__, name}, nil),
         {:ok, counter} <- Map.fetch(@overloaded_counters, reason) do
      :atomics.add(counters, counter, 1)
    end

    :ok
  end

  @doc false
  # Counts a hibernation by the outcome of its release compaction and keeps the longest `tail` (WAL files) left
  # after it (`hibernations/1`). Any other outcome is ignored.
  @spec hibernation(atom, atom, non_neg_integer) :: :ok
  def hibernation(name, outcome, tail) do
    with %{counters: counters} <- :persistent_term.get({__MODULE__, name}, nil),
         {:ok, counter} <- Map.fetch(@compaction_counters, outcome) do
      :atomics.add(counters, counter, 1)
      put_max(counters, @tail_max, tail)
    end

    :ok
  end

  defp put_max(counters, index, value) do
    current = :atomics.get(counters, index)

    if value > current and :atomics.compare_exchange(counters, index, current, value) != :ok,
      do: put_max(counters, index, value)

    :ok
  end

  @doc "The hibernations on this node since it started, by compaction outcome (`busy`: refused by `release_concurrency`), and the longest tail left after one."
  @spec hibernations(atom) :: %{compaction: %{atom => non_neg_integer}, tail_max: non_neg_integer}
  def hibernations(name) do
    counters = handle(name).counters

    %{
      compaction:
        Map.new(@compaction_counters, fn {outcome, counter} -> {outcome, :atomics.get(counters, counter)} end),
      tail_max: :atomics.get(counters, @tail_max)
    }
  end

  @doc false
  # True at most once per second per node: the warning of a compaction that did not finish is rate-limited, the
  # counters are not.
  @spec warn_hibernation?(atom) :: boolean
  def warn_hibernation?(name) do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get({__MODULE__, name}, nil) do
      nil ->
        false

      %{counters: counters} ->
        last = :atomics.get(counters, @warned_at)

        (last == 0 or now - last >= @warn_every_ms) and
          :atomics.compare_exchange(counters, @warned_at, last, now) == :ok
    end
  end

  defp add(name, counter) do
    :atomics.add(handle(name).counters, counter, 1)
    :ok
  end

  @doc false
  # Whether the memory gate is refusing now. A cell call that would wake a cell asks it: the wake is the
  # work the gate cannot stop at the ingress once the request is in.
  @spec memory_refusing?(atom) :: boolean
  def memory_refusing?(name), do: refusing?(handle(name))

  @doc false
  # The disk use of `data_dir`, from `Atanor.Disk`.
  @spec disk_sample(atom, non_neg_integer) :: :ok
  def disk_sample(name, bytes), do: GenServer.cast(handle(name).pid, {:disk, bytes})

  @doc false
  @spec leave(atom) :: :ok
  def leave(name) do
    Process.delete(@deadline)
    :ets.delete(handle(name).table, self())
    :ok
  end

  defp refusing?(%{memory: false}), do: false

  defp refusing?(%{counters: counters, stale_ms: stale_ms}) do
    :atomics.get(counters, @refusing) == 1 and
      System.monotonic_time(:millisecond) - :atomics.get(counters, @sampled_at) <= stale_ms
  end

  defp disk_refusing?(%{disk: false}), do: false

  defp disk_refusing?(%{counters: counters, disk_stale_ms: stale_ms}) do
    :atomics.get(counters, @disk_refusing) == 1 and
      System.monotonic_time(:millisecond) - :atomics.get(counters, @disk_sampled_at) <= stale_ms
  end

  defp handle(name), do: :persistent_term.get({__MODULE__, name})

  @doc """
  What the admission of a running node has done: the requests in flight now, the refusals by reason, the
  last working set and the limit it is judged against (`nil` when the memory gate is off), the disk use and
  budget (`nil` when the disk gate is off) and whether the gates are refusing now. Every 503 `overloaded` is in
  `refused` under its reason: `memory`, `disk` and `in_flight` at the ingress, then `wake_gate` (the cell calls
  that would have woken a cell while the memory gate was refusing), `queue_timeout` (waited past
  `http: [queue_wait_ms:]`), `worker_queue` (the WASM queue was full), `nested_calls` (calls between workers
  refused at `max_nested_calls`), `awake_limit` (the awake cells are at their ceiling, or the wake slots and queue are full: Alambique's bare
  `{:error, :overloaded}`, also when it refuses the wake of a cell that a request is looking up; `awake_limit_by`
  counts the wakes Alambique refused by its reason: `no_wait`, `queue_full`, `wait_expired`, `crowded`,
  `max_children`), `busy` and
  `disk_full`. Every other 503 the HTTP layer answers is in `refused.unavailable`, and `unavailable_by_reason`
  has the same count by reason (`owner_unreachable`, `fenced`, `unknown_outcome`, `overloaded_unattributed`,
  ...); `overloaded_unattributed` is a 503 `overloaded` whose gate is unknown.
  """
  @spec stats(atom) :: map
  def stats(name) do
    handle = handle(name)
    counters = handle.counters

    %{
      in_flight: :ets.info(handle.table, :size),
      max_in_flight: handle.max_in_flight,
      refused: %{
        memory: :atomics.get(counters, @refused_memory),
        disk: :atomics.get(counters, @refused_disk),
        in_flight: :atomics.get(counters, @refused_in_flight),
        queue_timeout: :atomics.get(counters, @refused_queue),
        worker_queue: :atomics.get(counters, @refused_worker_queue),
        nested_calls: :atomics.get(counters, @refused_nested),
        wake_gate: :atomics.get(counters, @refused_wake),
        awake_limit: :atomics.get(counters, @refused_awake_limit),
        busy: :atomics.get(counters, @refused_busy),
        disk_full: :atomics.get(counters, @refused_disk_full),
        unavailable: :atomics.get(counters, @refused_unavailable)
      },
      awake_limit_by:
        Map.new(@overloaded_counters, fn {reason, counter} -> {reason, :atomics.get(counters, counter)} end),
      unavailable_by_reason: Map.new(:ets.tab2list(handle.reasons)),
      working_set_bytes: if(handle.memory, do: :atomics.get(counters, @working_set)),
      limit_bytes: handle.limit,
      refuse_at_bytes: if(handle.memory, do: trunc(handle.model.refuse_at)),
      refusing: refusing?(handle),
      disk_used_bytes: if(handle.disk, do: :atomics.get(counters, @disk_used)),
      disk_budget_bytes: handle.disk_budget,
      disk_refusing: disk_refusing?(handle)
    }
  end

  ## Sampler

  @spec start_link(map) :: GenServer.on_start()
  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)

    {limit, source} = Memory.limit(config.memory)
    fraction = config.memory.refuse_fraction
    memory? = not is_nil(limit) and not is_nil(fraction)
    disk = config.disk
    disk? = not is_nil(disk.budget) and not is_nil(disk.refuse_fraction)
    model = new(limit, fraction, config.http.max_in_flight, if(disk?, do: {disk.budget, disk.refuse_fraction}))

    handle = %{
      pid: self(),
      table: :ets.new(__MODULE__, [:set, :public, write_concurrency: true]),
      reasons: :ets.new(__MODULE__, [:set, :public, write_concurrency: true]),
      counters: :atomics.new(@counters, []),
      max_in_flight: config.http.max_in_flight,
      queue_wait_ms: config.http.queue_wait_ms,
      memory: memory?,
      limit: limit,
      model: model,
      stale_ms: @stale_periods * config.memory.sample_ms,
      disk: disk?,
      disk_budget: disk.budget,
      disk_stale_ms: @stale_periods * disk.sample_ms
    }

    :persistent_term.put({__MODULE__, config.name}, handle)

    if memory?,
      do:
        Logger.info(
          "atanor: refusing requests at #{trunc(model.refuse_at)} bytes of working set (#{source} limit #{limit})"
        )

    state = %{name: config.name, handle: handle, model: model, memory: config.memory}
    {:ok, tick(state, false)}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, tick(state, true)}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_cast({:disk, bytes}, %{handle: %{counters: counters}} = state) do
    {:ok, model} = step(state.model, {:disk, bytes})
    :atomics.put(counters, @disk_used, bytes)
    :atomics.put(counters, @disk_refusing, if(model.disk_refusing, do: 1, else: 0))
    :atomics.put(counters, @disk_sampled_at, System.monotonic_time(:millisecond))
    {:noreply, %{state | model: model}}
  end

  @impl true
  def terminate(_reason, %{name: name}), do: :persistent_term.erase({__MODULE__, name})

  defp tick(%{handle: handle} = state, sweep?) do
    if sweep?, do: sweep(handle.table)
    Process.send_after(self(), :tick, state.memory.sample_ms)
    if handle.memory, do: sample(state), else: state
  end

  defp sample(%{handle: %{counters: counters}, model: model, memory: memory} = state) do
    case Memory.working_set(memory) do
      {:ok, bytes} ->
        {:ok, model} = step(model, {:sample, bytes})
        :atomics.put(counters, @working_set, bytes)
        :atomics.put(counters, @refusing, if(model.refusing, do: 1, else: 0))
        :atomics.put(counters, @sampled_at, System.monotonic_time(:millisecond))
        %{state | model: model}

      :error ->
        state
    end
  end

  # Rows of killed handlers: their `after` did not run.
  defp sweep(table) do
    for [pid] <- :ets.match(table, {:"$1"}), not Process.alive?(pid), do: :ets.delete(table, pid)
    :ok
  end
end
