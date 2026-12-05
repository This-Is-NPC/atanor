defmodule Atanor.Response do
  @moduledoc """
  An HTTP response as plain data (design §3.1). `headers` is a list of
  `{name, value}`; names are lowercased when written.

  `body` is either a binary for a buffered response or `{:stream, source}` for a
  chunked / SSE streaming response (`stream/3`), where `source` is an
  `Enumerable` yielding iodata chunks (such as `Stream.resource/3`, a list of
  binaries, an `Atanor.Egress.Stream`, or an `Atanor.HTTP.Stream`).
  """

  defstruct status: 200, headers: [], body: ""

  @type stream_source :: Enumerable.t()
  @type body :: binary | {:stream, stream_source}
  @type t :: %__MODULE__{status: 100..599, headers: [{String.t(), String.t()}], body: body}

  @disallowed_enumerables [nil, Enumerable.Map, Enumerable.MapSet, Enumerable.Range, Enumerable.Date.Range]

  @doc "Builds a streaming HTTP response."
  @spec stream(100..599, [{String.t(), String.t()}], stream_source) :: t
  def stream(status \\ 200, headers \\ [], source) do
    %__MODULE__{status: status, headers: headers, body: {:stream, source}}
  end

  @doc "Whether `response` has a streaming body."
  @spec streaming?(term) :: boolean
  def streaming?(%__MODULE__{body: {:stream, _}}), do: true
  def streaming?(_), do: false

  @doc "Whether a worker returned a well-formed response."
  @spec valid?(term) :: boolean
  def valid?(%__MODULE__{status: status, headers: headers, body: body}) do
    status in 100..599 and valid_body?(body) and is_list(headers) and
      Enum.all?(headers, &match?({n, v} when is_binary(n) and is_binary(v), &1))
  end

  def valid?(_), do: false

  defp valid_body?(body) when is_binary(body), do: true
  defp valid_body?({:stream, source}), do: valid_stream_source?(source)
  defp valid_body?(_), do: false

  defp valid_stream_source?(source) when is_function(source, 2), do: true
  defp valid_stream_source?(source) when is_list(source), do: true
  defp valid_stream_source?(%Stream{}), do: true

  defp valid_stream_source?(source) when is_struct(source),
    do: Enumerable.impl_for(source) not in @disallowed_enumerables

  defp valid_stream_source?(_), do: false
end
