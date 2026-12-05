defmodule Atanor.Egress.StreamError do
  @moduledoc """
  Raised when an `Atanor.Egress.Stream` fails mid-stream while being enumerated
  (for example `:response_too_large`, `:timeout`, or `{:fetch_failed, message}`).
  """
  defexception [:reason, :message]

  @type t :: %__MODULE__{reason: term, message: String.t()}

  @impl true
  def exception(opts) do
    reason = Keyword.fetch!(opts, :reason)
    %__MODULE__{reason: reason, message: "egress stream failed: #{inspect(reason)}"}
  end
end

defmodule Atanor.Egress.Stream do
  @moduledoc """
  A streaming outbound HTTP response backed by a passive `Mint.HTTP` connection.

  Returned inside `Atanor.Response` by `Atanor.Env.fetch_stream/3` or directly
  by `Atanor.Egress.open_stream/3`. Chunks can be pulled with
  `Atanor.Egress.next_chunk/1` (closed with `Atanor.Egress.close_stream/1`) or
  consumed as an `Enumerable` (including returning the `Atanor.Response` directly
  from `handle_request/2`).
  """

  @enforce_keys [:status, :headers, :conn, :ref, :limits]
  defstruct [:status, :headers, :conn, :ref, :limits, buffer: [], bytes: 0, done: false]

  @type limits :: %{deadline: integer, max_bytes: pos_integer}
  @type t :: %__MODULE__{
          status: 100..599,
          headers: [{String.t(), String.t()}],
          conn: Mint.HTTP.t() | nil,
          ref: Mint.Types.request_ref(),
          limits: limits,
          buffer: [Mint.Types.response()],
          bytes: non_neg_integer,
          done: boolean
        }
end

defimpl Enumerable, for: Atanor.Egress.Stream do
  alias Atanor.Egress

  @impl true
  def count(_stream), do: {:error, __MODULE__}
  @impl true
  def member?(_stream, _elem), do: {:error, __MODULE__}
  @impl true
  def slice(_stream), do: {:error, __MODULE__}

  @impl true
  def reduce(stream, {:halt, acc}, _fun) do
    _ = Egress.close_stream(stream)
    {:halted, acc}
  end

  @impl true
  def reduce(stream, {:suspend, acc}, fun) do
    {:suspended, acc, &reduce(stream, &1, fun)}
  end

  @impl true
  def reduce(stream, {:cont, acc}, fun) do
    case Egress.next_chunk(stream) do
      {:chunk, data, next_stream} ->
        reduce(next_stream, fun.(data, acc), fun)

      {:done, _closed} ->
        {:done, acc}

      {:error, reason} ->
        raise Atanor.Egress.StreamError, reason: reason
    end
  end
end
