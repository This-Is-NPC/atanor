defmodule Atanor.Wasm.Native do
  @moduledoc """
  The Rust NIF (design §14). Internal: use `Atanor.Wasm`.

  `prepare/2` runs on a dirty CPU scheduler. `compile/5` and `invoke/5` only
  queue the work: guests run on threads of the crate's own pool and never
  occupy a BEAM scheduler. Results and host calls arrive as messages to the
  pid given to `invoke/5`:

    * `{:atanor_wasm, tag, :done, result, stderr, timing}`
    * `{:atanor_wasm, tag, :host, id, op, args}`, answered with `host_reply/2`
    * `{:atanor_wasm, tag, :stream_head, status, headers, ctrl}` and
      `{:atanor_wasm, tag, :stream_chunk, binary}` for streaming HTTP responses,
      controlled with `stream_attach/2`, `stream_demand/2` and `stream_cancel/1`
  """

  # A built NIF is kept in `ATANOR_NIF_CACHE` (set by mise.toml outside CI) under a hash of the crate's
  # sources and the Rust pin, so a new checkout or worktree copies it instead of compiling wasmtime again.
  root = Path.expand("../../..", __DIR__)
  crate = Path.join(root, "native/atanor_wasm")

  sources =
    ["Cargo.toml", "Cargo.lock", "src/**/*", "wit/**/*", "wit-v2/**/*"]
    |> Enum.flat_map(&Path.wildcard(Path.join(crate, &1)))
    |> Kernel.++(Path.wildcard(Path.join(root, "wit/**/*.wit")))
    |> Enum.filter(&File.regular?/1)
    |> Enum.sort()

  for source <- sources, do: @external_resource(source)

  nif = Path.join(root, "priv/native/atanor_wasm.so")

  cached =
    case System.get_env("ATANOR_NIF_CACHE", "") do
      "" ->
        nil

      dir ->
        mise = Path.join(root, "mise.toml")
        rust = if File.regular?(mise), do: Regex.run(~r/^rust = .*$/m, File.read!(mise)), else: nil
        parts = [inspect(rust) | Enum.map(sources, &[Path.relative_to(&1, crate), 0, File.read!(&1), 0])]
        Path.join([dir, Base.encode16(:crypto.hash(:sha256, parts), case: :lower), "atanor_wasm.so"])
    end

  hit? = cached != nil and File.regular?(cached)

  if hit? do
    File.mkdir_p!(Path.dirname(nif))
    File.cp!(cached, nif)
  end

  use Rustler,
    otp_app: :atanor,
    crate: "atanor_wasm",
    path: "native/atanor_wasm",
    mode: :release,
    skip_compilation?: hit?

  if cached != nil and not hit? and File.regular?(nif) do
    File.mkdir_p!(Path.dirname(cached))
    partial = cached <> ".#{System.unique_integer([:positive])}"
    File.cp!(nif, partial)
    File.rename!(partial, cached)
  end

  @doc "Starts the engine, the pool and the epoch ticker once per VM."
  @spec configure(map) :: :ok | {:error, String.t()}
  def configure(_settings), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Starts the compile pool once per VM (`:threads` and `:queue`)."
  @spec configure_compile(map) :: :ok | {:error, String.t()}
  def configure_compile(_settings), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Queues the compile of `bytes`, or the load of the compiled code cached under
  `key` in `dir`, on the crate's compile pool; `:overloaded` when its queue is
  full. The result arrives at `pid` as `{:atanor_compile, tag, result}`, where
  `result` is `{:ok, {reference, :compiled | :disk | :recompiled}}` or
  `{:error, message}`.
  """
  @spec compile(binary, String.t() | nil, String.t() | nil, pid, String.t()) :: :ok | :overloaded
  def compile(_bytes, _dir, _key, _pid, _tag), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Links the granted imports of a compiled component; tells whether it exports
  the socket handler and the local socket handler.
  """
  @spec prepare(reference, map) :: {:ok, {reference, boolean, boolean}} | {:error, {atom, String.t()}}
  def prepare(_compiled, _grants), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Queues a call and returns `{:ok, ticket}`, or `{:error, gate}` when it is refused: `:queue_full` (the queue
  holds `:queue` calls) or `:nested_calls` (a call between workers found `:max_nested_calls` in flight). A queued
  call waits for a thread and for its worker to have fewer than `:worker_calls` busy calls. The call is
  `{:http, method, scheme, authority, path_query, headers, body}`,
  `{:alarm, namespace, key, payload}`, `{:job, ...}`, `{:ws_open, ...}`,
  `{:ws_message, ...}`, `{:ws_local, ...}`, `{:ws_close, socket}`,
  `{:route_key, ...}`, `{:tcp_connect, id, listener, ip, port}`,
  `{:tcp_chunk, id, data, state}` or `{:tcp_close, id, state, reason}`.
  """
  @spec invoke(reference, tuple, map, pid, non_neg_integer) :: {:ok, reference} | {:error, :queue_full | :nested_calls}
  def invoke(_prepared, _request, _limits, _pid, _tag), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Takes back a call that no thread has started: `true`, and it never runs and sends no result. `false` when
  it started or ended, and its result still arrives.
  """
  @spec withdraw(reference) :: boolean
  def withdraw(_ticket), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Answers a host call. A reply of `:host_reply_dirty_bytes` or more is copied
  on a dirty scheduler, a smaller one on a normal scheduler.
  """
  @spec host_reply(non_neg_integer, term) :: :ok
  def host_reply(id, reply) do
    case reply_entry(reply, Atanor.Wasm.settings().host_reply_dirty_bytes) do
      :small -> host_reply_small(id, reply)
      :large -> host_reply_large(id, reply)
    end
  end

  @doc false
  @spec reply_entry(term, pos_integer) :: :small | :large
  def reply_entry(reply, threshold), do: if(size(reply) >= threshold, do: :large, else: :small)

  # A binary's size is free; other terms cost a walk of the term, not of its binaries.
  defp size(reply) when is_binary(reply), do: byte_size(reply)
  defp size(reply), do: :erlang.external_size(reply)

  @doc false
  @spec host_reply_small(integer, term) :: :ok
  def host_reply_small(_id, _reply), do: :erlang.nif_error(:nif_not_loaded)

  @doc false
  @spec host_reply_large(integer, term) :: :ok
  def host_reply_large(_id, _reply), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Attaches the spawned `Atanor.Wasm.Stream` producer pid to a streaming HTTP call."
  @spec stream_attach(reference, pid) :: :ok
  def stream_attach(_ctrl, _pid), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Grants `credits` chunk sends to a streaming HTTP guest."
  @spec stream_demand(reference, pos_integer) :: :ok
  def stream_demand(_ctrl, _credits), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Cancels a streaming HTTP guest so its store and body are dropped."
  @spec stream_cancel(reference) :: :ok
  def stream_cancel(_ctrl), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Counters and gauges of the native library."
  @spec stats() :: %{atom => integer}
  def stats, do: :erlang.nif_error(:nif_not_loaded)
end
