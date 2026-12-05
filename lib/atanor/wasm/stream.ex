defmodule Atanor.Wasm.Stream do
  @moduledoc false
  # Producer process that bridges a streaming WASM `wasi:http` `OutgoingBody`
  # to `Atanor.HTTP.Stream`'s 5-message credit/cancellation protocol.
  #
  # While the guest streams chunks, it may continue issuing host calls (SQL,
  # secrets, outbound HTTP, etc.); this process answers them using the request's
  # `env` until the native task completes or the consumer cancels.

  alias Atanor.Wasm
  alias Atanor.Wasm.{Host, Native}

  # Bounds the number of chunks (<= 32 KiB each) in flight between Rust and this
  # producer so total buffered bytes stay strictly bounded even if a consumer
  # grants a large credit window.
  @max_rust_window 8

  @spec run(map) :: :ok
  def run(%{
        ctrl: ctrl,
        tag: tag,
        consumer: consumer,
        ref: ref,
        env: env,
        deployment: deployment,
        limits: limits,
        started: started
      }) do
    consumer_mref = Process.monitor(consumer)
    wait_ms = limits.timeout_ms + limits.queue_wait_ms + Wasm.settings().grace_ms

    state = %{
      ctrl: ctrl,
      tag: tag,
      consumer: consumer,
      consumer_mref: consumer_mref,
      ref: ref,
      env: env,
      deployment: deployment,
      wait_ms: wait_ms,
      started: started,
      pending_credits: 0,
      rust_credits: 0
    }

    loop(state)
  end

  defp loop(state) do
    elapsed = elapsed_ms(state.started)
    remaining = max(state.wait_ms - elapsed, 0)

    receive do
      msg -> handle_msg(msg, state, remaining)
    after
      remaining ->
        Native.stream_cancel(state.ctrl)

        _ =
          Wasm.finish_stream(
            {{:error, {:limit, :timeout}}, "", nil},
            state.env.instance,
            state.deployment,
            state.started
          )

        _ = send(state.consumer, {:atanor_stream_error, state.ref, {:limit, :timeout}})
        _ = Process.demonitor(state.consumer_mref, [:flush])
        :ok
    end
  end

  defp handle_msg({:atanor_stream_demand, ref, n}, %{ref: ref} = state, _remaining)
       when is_integer(n) and n > 0 do
    state
    |> Map.update!(:pending_credits, &(&1 + n))
    |> grant_rust_credits()
    |> loop()
  end

  defp handle_msg({:atanor_wasm, tag, :stream_chunk, bin}, %{tag: tag} = state, _remaining) do
    _ = send(state.consumer, {:atanor_stream_chunk, state.ref, bin})

    state
    |> Map.update!(:rust_credits, &max(&1 - 1, 0))
    |> grant_rust_credits()
    |> loop()
  end

  defp handle_msg({:atanor_wasm, tag, :host, id, op, args}, %{tag: tag} = state, remaining) do
    Native.host_reply(id, Host.handle(state.env, op, args, remaining))
    loop(state)
  end

  defp handle_msg({:atanor_wasm, tag, :done, result, stderr, timing}, %{tag: tag} = state, _remaining) do
    _ = Wasm.finish_stream({result, stderr, timing}, state.env.instance, state.deployment, state.started)
    _ = Process.demonitor(state.consumer_mref, [:flush])

    case result do
      {:ok, :streamed} ->
        _ = send(state.consumer, {:atanor_stream_done, state.ref})

      {:ok, :cancelled} ->
        :ok

      {:error, reason} ->
        _ = send(state.consumer, {:atanor_stream_error, state.ref, reason})
    end

    :ok
  end

  defp handle_msg({:atanor_stream_cancel, ref, _reason}, %{ref: ref} = state, _remaining) do
    cancel_and_drain(state, true)
  end

  defp handle_msg({:DOWN, mref, :process, consumer, _reason}, %{consumer_mref: mref, consumer: consumer} = state, _) do
    cancel_and_drain(state, false)
  end

  defp handle_msg(_other, state, _remaining), do: loop(state)

  defp grant_rust_credits(%{pending_credits: 0} = state), do: state

  defp grant_rust_credits(%{pending_credits: pending, rust_credits: in_flight} = state) do
    room = max(@max_rust_window - in_flight, 0)
    grant = min(pending, room)

    if grant > 0 do
      Native.stream_demand(state.ctrl, grant)
      %{state | pending_credits: pending - grant, rust_credits: in_flight + grant}
    else
      state
    end
  end

  defp cancel_and_drain(state, demonitor?) do
    Native.stream_cancel(state.ctrl)
    if demonitor?, do: _ = Process.demonitor(state.consumer_mref, [:flush])
    drain_done(state, Wasm.settings().grace_ms)
  end

  defp drain_done(%{tag: tag} = state, wait_ms) do
    receive do
      {:atanor_wasm, ^tag, :done, result, stderr, timing} ->
        _ = Wasm.finish_stream({result, stderr, timing}, state.env.instance, state.deployment, state.started)
        :ok

      {:atanor_wasm, ^tag, :stream_chunk, _bin} ->
        drain_done(state, wait_ms)

      {:atanor_wasm, ^tag, :host, id, _op, _args} ->
        Native.host_reply(id, {:error, :failed, "stream cancelled"})
        drain_done(state, wait_ms)
    after
      wait_ms -> :ok
    end
  end

  defp elapsed_ms(started),
    do: System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
end
