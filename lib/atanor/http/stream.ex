defmodule Atanor.HTTP.StreamError do
  @moduledoc """
  Raised when an `Atanor.HTTP.Stream` fails mid-stream while being enumerated.
  """
  defexception [:reason, :message]

  @type t :: %__MODULE__{reason: term, message: String.t()}

  @impl true
  def exception(opts) do
    reason = Keyword.fetch!(opts, :reason)
    %__MODULE__{reason: reason, message: "http stream failed: #{inspect(reason)}"}
  end
end

defmodule Atanor.HTTP.Stream do
  @moduledoc """
  Demand-driven streaming HTTP responses and cross-node BEAM chunk relay
  (design §7.1, §8.2).

  A stream handle (`%Atanor.HTTP.Stream{}`) connects a producer process to a
  consumer process with bounded credit-based backpressure and bidirectional
  `Process.monitor/1` cleanup. Local native workers, remote cell owners, and
  external streaming producers (such as WASM `OutgoingBody`) share one message
  protocol:

  Consumer -> Producer:
    * `{:atanor_stream_demand, ref, credits}` - grant `credits` chunks (positive integer)
    * `{:atanor_stream_cancel, ref, reason}` - stop producing and run cleanup

  Producer -> Consumer:
    * `{:atanor_stream_chunk, ref, binary}` - one chunk of response bytes
    * `{:atanor_stream_done, ref}` - stream completed normally
    * `{:atanor_stream_error, ref, reason}` - stream failed mid-body
  """

  import Plug.Conn

  alias Atanor.{Config, Response, Workers}

  @default_credits 8
  @cleanup_grace_ms 200

  @enforce_keys [:pid, :ref]
  defstruct [:pid, :ref, :monitor, credits: @default_credits]

  @type t :: %__MODULE__{
          pid: pid,
          ref: reference,
          monitor: reference | nil,
          credits: pos_integer
        }

  @doc "Default in-flight chunk credit window for streaming responses."
  @spec default_credits() :: pos_integer
  def default_credits, do: @default_credits

  @doc "Wraps an existing producer process speaking the `Atanor.HTTP.Stream` protocol."
  @spec new(pid, reference, keyword) :: t
  def new(pid, ref, opts \\ []) when is_pid(pid) and is_reference(ref) and is_list(opts) do
    %__MODULE__{
      pid: pid,
      ref: ref,
      monitor: Keyword.get(opts, :monitor),
      credits: Keyword.get(opts, :credits, @default_credits)
    }
  end

  @doc """
  Starts a producer process for `source` delivering chunks to `consumer` under
  credit-based backpressure. If `source` is already an `%Atanor.HTTP.Stream{}`,
  ensures it is monitored and returns it directly.
  """
  @spec start_producer(Response.stream_source(), pid, keyword) :: t
  def start_producer(source, consumer \\ self(), opts \\ [])

  def start_producer(%__MODULE__{} = stream, _consumer, opts) do
    stream = if opts[:credits], do: %{stream | credits: opts[:credits]}, else: stream
    ensure_monitored(stream)
  end

  def start_producer(source, consumer, opts) when is_pid(consumer) and is_list(opts) do
    ref = make_ref()
    {pid, mref} = spawn_monitor(__MODULE__, :run_producer, [source, consumer, ref, opts])
    new(pid, ref, monitor: mref, credits: Keyword.get(opts, :credits, @default_credits))
  end

  @doc """
  Serves a streaming `Atanor.Response` over `conn` with `Plug.Conn.send_chunked/2`
  and `Plug.Conn.chunk/2`, enforcing `config.http`'s `:stream_max_bytes`,
  `:stream_timeout_ms`, and `:stream_idle_timeout_ms`.
  """
  @spec serve(Plug.Conn.t(), Response.t(), Config.t(), keyword) :: Plug.Conn.t()
  def serve(conn, %Response{status: status, headers: headers, body: {:stream, source}}, %Config{http: http}, opts \\ []) do
    stream = start_producer(source, self(), opts)

    conn =
      try do
        conn |> put_stream_headers(headers) |> send_chunked(status)
      catch
        kind, reason ->
          cancel(stream, :send_failed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    pump_start(conn, stream, http)
  end

  @doc "Cancels a stream producer, demonitors it, and flushes queued messages for its ref."
  @spec cancel(t, term) :: :ok
  def cancel(%__MODULE__{pid: pid, ref: ref, monitor: mref}, reason \\ :cancelled) do
    _ = send(pid, {:atanor_stream_cancel, ref, reason})
    if mref, do: _ = Process.demonitor(mref, [:flush])
    flush(ref)
  end

  @doc false
  @spec ensure_monitored(t) :: t
  def ensure_monitored(%__MODULE__{monitor: mref} = stream) when is_reference(mref), do: stream
  def ensure_monitored(%__MODULE__{pid: pid} = stream), do: %{stream | monitor: Process.monitor(pid)}

  @doc false
  @spec finish(t) :: :ok
  def finish(%__MODULE__{ref: ref, monitor: mref}) do
    if mref, do: _ = Process.demonitor(mref, [:flush])
    flush(ref)
  end

  @doc false
  @spec flush(reference) :: :ok
  def flush(ref) do
    receive do
      {:atanor_stream_chunk, ^ref, _} -> flush(ref)
      {:atanor_stream_done, ^ref} -> flush(ref)
      {:atanor_stream_error, ^ref, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  @doc false
  # Cancels or halts a stream source that was discarded before headers were sent.
  @spec dispose(term) :: :ok
  def dispose(%__MODULE__{} = stream), do: cancel(stream, :discarded)

  def dispose(source) do
    _ =
      if Enumerable.impl_for(source) do
        Enumerable.reduce(source, {:halt, nil}, fn _, acc -> {:halt, acc} end)
      end

    :ok
  catch
    _, _ -> :ok
  end

  ## Producer (runs on the local node or inside the remote owner's spawned process)

  @doc false
  @spec run_producer(Response.stream_source(), pid, reference, keyword) :: :ok
  def run_producer(source, consumer, ref, opts \\ []) do
    consumer_mref = Keyword.get_lazy(opts, :caller_mref, fn -> Process.monitor(consumer) end)

    case source do
      %__MODULE__{} = upstream ->
        relay_stream(ensure_monitored(upstream), consumer, consumer_mref, ref)

      enumerable ->
        {enum_pid, enum_mref} = spawn_monitor(__MODULE__, :run_enumerator, [enumerable, self()])

        coord_loop(%{
          consumer: consumer,
          consumer_mref: consumer_mref,
          ref: ref,
          enum_pid: enum_pid,
          enum_mref: enum_mref,
          credits: 0,
          waiting?: false,
          deployment: opts[:deployment]
        })
    end
  end

  @doc false
  @spec run_enumerator(Enumerable.t(), pid) :: :ok
  def run_enumerator(source, coord) do
    coord_mref = Process.monitor(coord)

    case await_step(coord, coord_mref) do
      :step ->
        enumerate(source, coord, coord_mref)

      :halt ->
        halt_unstarted(source)
    end

    _ = Process.demonitor(coord_mref, [:flush])
    :ok
  end

  defp enumerate(source, coord, coord_mref) do
    reducer = fn item, _acc -> {:suspend, item} end
    step_result(Enumerable.reduce(source, {:cont, nil}, reducer), coord, coord_mref)
  rescue
    e in Atanor.Egress.StreamError ->
      _ = send(coord, {:error, self(), e.reason})
      :ok
  catch
    kind, reason ->
      _ = send(coord, {:crash, self(), kind, reason, __STACKTRACE__})
      :ok
  end

  defp halt_unstarted(source) do
    _ = Enumerable.reduce(source, {:halt, nil}, fn _, acc -> {:halt, acc} end)
    :ok
  catch
    _, _ -> :ok
  end

  defp step_result({:suspended, item, cont}, coord, coord_mref) do
    _ = send(coord, {:chunk, self(), item})

    case await_step(coord, coord_mref) do
      :step -> step_result(cont.({:cont, nil}), coord, coord_mref)
      :halt -> safe_halt(cont)
    end
  end

  defp step_result({:done, _acc}, coord, _coord_mref) do
    _ = send(coord, {:done, self()})
    :ok
  end

  defp step_result({:halted, _acc}, coord, _coord_mref) do
    _ = send(coord, {:done, self()})
    :ok
  end

  defp safe_halt(cont) do
    _ = cont.({:halt, nil})
    :ok
  catch
    _, _ -> :ok
  end

  defp await_step(coord, coord_mref) do
    receive do
      {:step, ^coord} -> :step
      :halt -> :halt
      {:DOWN, ^coord_mref, :process, ^coord, _} -> :halt
    end
  end

  # Relay coordinator for Enumerable sources.
  defp coord_loop(%{credits: credits, waiting?: false, enum_pid: enum_pid} = state) when credits > 0 do
    _ = send(enum_pid, {:step, self()})
    coord_loop(%{state | waiting?: true})
  end

  defp coord_loop(state) do
    receive do
      msg -> handle_coord_msg(msg, state)
    end
  end

  defp handle_coord_msg({:atanor_stream_demand, ref, n}, %{ref: ref} = state) when is_integer(n) and n > 0,
    do: coord_loop(%{state | credits: state.credits + n})

  defp handle_coord_msg({:chunk, epid, data}, %{enum_pid: epid} = state),
    do: handle_chunk(state, data)

  defp handle_coord_msg({:done, epid}, %{enum_pid: epid, ref: ref} = state),
    do: coord_finish(state, {:atanor_stream_done, ref})

  defp handle_coord_msg({:error, epid, reason}, %{enum_pid: epid, ref: ref} = state),
    do: coord_finish(state, {:atanor_stream_error, ref, reason})

  defp handle_coord_msg({:crash, epid, kind, reason, stack}, %{enum_pid: epid, ref: ref} = state) do
    log_stream_crash(state.deployment, kind, reason, stack)
    coord_finish(state, {:atanor_stream_error, ref, :crashed})
  end

  defp handle_coord_msg({:DOWN, emref, :process, epid, reason}, %{enum_mref: emref, enum_pid: epid} = state),
    do: handle_enum_down(state, reason)

  defp handle_coord_msg({:atanor_stream_cancel, ref, _reason}, %{ref: ref} = state),
    do: coord_cancel(state, true)

  defp handle_coord_msg(
         {:DOWN, cmref, :process, consumer, _reason},
         %{consumer_mref: cmref, consumer: consumer} = state
       ),
       do: coord_cancel(state, false)

  defp handle_coord_msg(_other, state), do: coord_loop(state)

  defp handle_chunk(
         %{consumer: consumer, consumer_mref: cmref, ref: ref, enum_pid: epid, enum_mref: emref} = state,
         data
       ) do
    case to_chunk_binary(data) do
      {:ok, bin} ->
        _ = send(consumer, {:atanor_stream_chunk, ref, bin})
        coord_loop(%{state | credits: state.credits - 1, waiting?: false})

      :error ->
        stop_enumerator(epid, emref)

        if state.deployment,
          do: Workers.log(state.deployment, "stream yielded an invalid chunk", inspect(data, limit: 10))

        _ = send(consumer, {:atanor_stream_error, ref, :invalid_chunk})
        _ = Process.demonitor(cmref, [:flush])
        :ok
    end
  end

  defp coord_finish(%{consumer: consumer, consumer_mref: cmref, enum_mref: emref}, message) do
    _ = Process.demonitor(emref, [:flush])
    _ = Process.demonitor(cmref, [:flush])
    _ = send(consumer, message)
    :ok
  end

  defp coord_cancel(%{enum_pid: epid, enum_mref: emref, consumer_mref: cmref}, demonitor_consumer?) do
    stop_enumerator(epid, emref)
    if demonitor_consumer?, do: _ = Process.demonitor(cmref, [:flush])
    :ok
  end

  defp handle_enum_down(%{consumer: consumer, consumer_mref: cmref, ref: ref}, reason) do
    _ = Process.demonitor(cmref, [:flush])
    message = if reason == :normal, do: {:atanor_stream_done, ref}, else: {:atanor_stream_error, ref, reason}
    _ = send(consumer, message)
    :ok
  end

  defp log_stream_crash(nil, _kind, _reason, _stack), do: :ok

  defp log_stream_crash(deployment, kind, reason, stack),
    do: Workers.log(deployment, "stream crashed", Workers.format_crash(kind, reason, stack))

  defp stop_enumerator(enum_pid, enum_mref) do
    _ = send(enum_pid, :halt)

    receive do
      {:DOWN, ^enum_mref, :process, ^enum_pid, _} -> :ok
    after
      @cleanup_grace_ms ->
        _ = Process.exit(enum_pid, :kill)
        await_killed(enum_pid, enum_mref)
    end
  end

  defp await_killed(enum_pid, enum_mref) do
    receive do
      {:DOWN, ^enum_mref, :process, ^enum_pid, _} -> :ok
    after
      100 ->
        _ = Process.demonitor(enum_mref, [:flush])
        :ok
    end
  end

  defp to_chunk_binary(data) when is_binary(data), do: {:ok, data}

  defp to_chunk_binary(data) when is_list(data) do
    {:ok, IO.iodata_to_binary(data)}
  rescue
    ArgumentError -> :error
  end

  defp to_chunk_binary(_), do: :error

  # Pass-through relay when a remote worker returns an existing `%Atanor.HTTP.Stream{}`.
  defp relay_stream(upstream, consumer, cmref, ref) do
    state = %{upstream: upstream, consumer: consumer, cmref: cmref, ref: ref}
    relay_loop(state)
  end

  defp relay_loop(state) do
    receive do
      msg -> handle_relay_msg(msg, state)
    end
  end

  defp handle_relay_msg(
         {:atanor_stream_demand, ref, n},
         %{ref: ref, upstream: %__MODULE__{pid: up_pid, ref: up_ref}} = state
       )
       when is_integer(n) and n > 0 do
    _ = send(up_pid, {:atanor_stream_demand, up_ref, n})
    relay_loop(state)
  end

  defp handle_relay_msg(
         {:atanor_stream_chunk, up_ref, chunk},
         %{upstream: %__MODULE__{ref: up_ref}, consumer: consumer, ref: ref} = state
       ) do
    _ = send(consumer, {:atanor_stream_chunk, ref, chunk})
    relay_loop(state)
  end

  defp handle_relay_msg({:atanor_stream_done, up_ref}, %{upstream: %__MODULE__{ref: up_ref}, ref: ref} = state),
    do: relay_end(state, {:atanor_stream_done, ref})

  defp handle_relay_msg(
         {:atanor_stream_error, up_ref, reason},
         %{upstream: %__MODULE__{ref: up_ref}, ref: ref} = state
       ),
       do: relay_end(state, {:atanor_stream_error, ref, reason})

  defp handle_relay_msg(
         {:DOWN, up_mref, :process, up_pid, reason},
         %{upstream: %__MODULE__{monitor: up_mref, pid: up_pid}} = state
       ),
       do: relay_upstream_down(state, reason)

  defp handle_relay_msg({:atanor_stream_cancel, ref, reason}, %{ref: ref} = state),
    do: relay_cancel(state, reason, true)

  defp handle_relay_msg({:DOWN, cmref, :process, consumer, _reason}, %{cmref: cmref, consumer: consumer} = state),
    do: relay_cancel(state, :consumer_down, false)

  defp handle_relay_msg(_other, state), do: relay_loop(state)

  defp relay_end(%{upstream: upstream, consumer: consumer, cmref: cmref}, message) do
    finish(upstream)
    _ = Process.demonitor(cmref, [:flush])
    _ = send(consumer, message)
    :ok
  end

  defp relay_upstream_down(%{upstream: %__MODULE__{ref: up_ref}, consumer: consumer, cmref: cmref, ref: ref}, reason) do
    flush(up_ref)
    _ = Process.demonitor(cmref, [:flush])
    _ = send(consumer, {:atanor_stream_error, ref, {:producer_down, reason}})
    :ok
  end

  defp relay_cancel(%{upstream: upstream, cmref: cmref}, reason, demonitor_consumer?) do
    cancel(upstream, reason)
    if demonitor_consumer?, do: _ = Process.demonitor(cmref, [:flush])
    :ok
  end

  ## Consumer (Bandit / Plug HTTP chunk writer)

  defp put_stream_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn ->
      lower = String.downcase(name)

      if lower in ["content-length", "transfer-encoding"],
        do: conn,
        else: put_resp_header(conn, lower, value)
    end)
  end

  defp pump_start(conn, %__MODULE__{pid: pid, ref: ref, credits: window} = stream, http) do
    _ = send(pid, {:atanor_stream_demand, ref, window})

    pump(%{
      conn: conn,
      stream: stream,
      max_bytes: http.stream_max_bytes,
      idle_ms: http.stream_idle_timeout_ms,
      deadline: System.monotonic_time(:millisecond) + http.stream_timeout_ms,
      bytes: 0,
      unacked: 0,
      refill: max(div(window, 2), 1)
    })
  end

  defp pump(%{conn: conn, stream: stream, deadline: deadline, idle_ms: idle_ms} = state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      cancel(stream, :stream_timeout)
      abort(conn, :stream_timeout)
    else
      await_chunk(state, min(idle_ms, remaining))
    end
  end

  defp await_chunk(%{conn: conn, stream: %__MODULE__{pid: pid, ref: ref, monitor: mref} = stream} = state, wait) do
    receive do
      {:atanor_stream_chunk, ^ref, chunk} ->
        write_chunk(state, chunk)

      {:atanor_stream_done, ^ref} ->
        finish(stream)
        conn

      {:atanor_stream_error, ^ref, reason} ->
        finish(stream)
        abort(conn, reason)

      {:DOWN, ^mref, :process, ^pid, reason} ->
        flush(ref)
        abort(conn, {:producer_down, reason})
    after
      wait ->
        reason =
          if System.monotonic_time(:millisecond) >= state.deadline,
            do: :stream_timeout,
            else: :stream_idle_timeout

        cancel(stream, reason)
        abort(conn, reason)
    end
  end

  defp write_chunk(%{conn: conn, stream: stream, bytes: bytes, max_bytes: max_bytes}, chunk)
       when bytes + byte_size(chunk) > max_bytes do
    cancel(stream, :response_too_large)
    abort(conn, :response_too_large)
  end

  defp write_chunk(%{bytes: bytes} = state, <<>>) do
    state |> Map.put(:bytes, bytes) |> replenish() |> pump()
  end

  defp write_chunk(%{conn: conn, stream: stream, bytes: bytes} = state, chunk) do
    case chunk(conn, chunk) do
      {:ok, conn} ->
        %{state | conn: conn, bytes: bytes + byte_size(chunk)}
        |> replenish()
        |> pump()

      {:error, reason} ->
        cancel(stream, {:client_closed, reason})
        conn
    end
  end

  defp replenish(%{unacked: unacked, refill: refill, stream: %__MODULE__{pid: pid, ref: ref}} = state)
       when unacked + 1 >= refill do
    _ = send(pid, {:atanor_stream_demand, ref, unacked + 1})
    %{state | unacked: 0}
  end

  defp replenish(%{unacked: unacked} = state), do: %{state | unacked: unacked + 1}

  # Mid-stream aborts must not write the final HTTP/1.1 `0\r\n\r\n` terminator; raising
  # `Bandit.TransportError` with `error: :closed` closes the HTTP/1 socket or resets the HTTP/2 stream.
  defp abort(%Plug.Conn{adapter: {Bandit.Adapter, _}}, reason) do
    raise Bandit.TransportError, message: "stream aborted: #{inspect(reason)}", error: :closed
  end

  defp abort(conn, _reason), do: halt(conn)
end

defimpl Enumerable, for: Atanor.HTTP.Stream do
  alias Atanor.HTTP.Stream, as: HTTPStream

  @impl true
  def count(_stream), do: {:error, __MODULE__}
  @impl true
  def member?(_stream, _elem), do: {:error, __MODULE__}
  @impl true
  def slice(_stream), do: {:error, __MODULE__}

  @impl true
  def reduce(%HTTPStream{} = stream, acc, fun) do
    stream = HTTPStream.ensure_monitored(stream)
    do_reduce(stream, acc, fun, false, 0)
  end

  defp do_reduce(stream, {:halt, acc}, _fun, _started?, _unacked) do
    HTTPStream.cancel(stream, :halted)
    {:halted, acc}
  end

  defp do_reduce(stream, {:suspend, acc}, fun, started?, unacked) do
    {:suspended, acc, &do_reduce(stream, &1, fun, started?, unacked)}
  end

  defp do_reduce(%HTTPStream{pid: pid, ref: ref, credits: window} = stream, {:cont, acc}, fun, false, 0) do
    _ = send(pid, {:atanor_stream_demand, ref, window})
    do_reduce(stream, {:cont, acc}, fun, true, 0)
  end

  defp do_reduce(
         %HTTPStream{pid: pid, ref: ref, monitor: mref, credits: window} = stream,
         {:cont, acc},
         fun,
         true,
         unacked
       ) do
    refill = max(div(window, 2), 1)

    receive do
      {:atanor_stream_chunk, ^ref, chunk} ->
        unacked = replenish(pid, ref, unacked + 1, refill)
        do_reduce(stream, fun.(chunk, acc), fun, true, unacked)

      {:atanor_stream_done, ^ref} ->
        HTTPStream.finish(stream)
        {:done, acc}

      {:atanor_stream_error, ^ref, reason} ->
        HTTPStream.finish(stream)
        raise Atanor.HTTP.StreamError, reason: reason

      {:DOWN, ^mref, :process, ^pid, reason} ->
        HTTPStream.flush(ref)
        raise Atanor.HTTP.StreamError, reason: {:producer_down, reason}
    end
  end

  defp replenish(pid, ref, unacked, refill) when unacked >= refill do
    _ = send(pid, {:atanor_stream_demand, ref, unacked})
    0
  end

  defp replenish(_pid, _ref, unacked, _refill), do: unacked
end
