defmodule Atanor.Test.CountingStore do
  @moduledoc "A store that counts the reads, the writes and the bytes written of the keys that contain a fragment, and passes every call to another store."
  @behaviour Alambique.Store

  @doc "Wraps `{module, config}`; counts `get`, `put`, `head`, `list` and `delete` calls matching `fragment`."
  def wrap({module, config}, fragment), do: {__MODULE__, {module, config, fragment, :counters.new(7, [])}}

  @doc "The `list` calls whose prefix contains the fragment, and the keys they returned."
  def lists({__MODULE__, {_, _, _, counter}}), do: {:counters.get(counter, 4), :counters.get(counter, 5)}

  @doc "Zeroes the `list` counters."
  def reset_lists({__MODULE__, {_, _, _, counter}}) do
    :counters.put(counter, 4, 0)
    :counters.put(counter, 5, 0)
  end

  @doc "Zeroes all counters."
  def reset({__MODULE__, {_, _, _, counter}}) do
    for i <- 1..7, do: :counters.put(counter, i, 0)
    :ok
  end

  def reads({__MODULE__, {_, _, _, counter}}), do: :counters.get(counter, 1)
  def puts({__MODULE__, {_, _, _, counter}}), do: :counters.get(counter, 2)
  def put_bytes({__MODULE__, {_, _, _, counter}}), do: :counters.get(counter, 3)
  def heads({__MODULE__, {_, _, _, counter}}), do: :counters.get(counter, 6)
  def deletes({__MODULE__, {_, _, _, counter}}), do: :counters.get(counter, 7)

  def total({__MODULE__, _} = store) do
    {list_calls, _} = lists(store)
    reads(store) + puts(store) + heads(store) + list_calls + deletes(store)
  end

  @impl true
  def put({m, c, fragment, counter}, key, body, condition, meta) do
    if String.contains?(key, fragment) do
      :counters.add(counter, 2, 1)
      :counters.add(counter, 3, IO.iodata_length(body))
    end

    m.put(c, key, body, condition, meta)
  end

  @impl true
  def get({m, c, fragment, counter}, key) do
    if String.contains?(key, fragment), do: :counters.add(counter, 1, 1)
    m.get(c, key)
  end

  @impl true
  def head({m, c, fragment, counter}, key) do
    if String.contains?(key, fragment), do: :counters.add(counter, 6, 1)
    m.head(c, key)
  end

  @impl true
  def get_range({m, c, _, _}, key, offset, length), do: m.get_range(c, key, offset, length)

  @impl true
  def list({m, c, fragment, counter}, prefix, start_after, limit) do
    result = m.list(c, prefix, start_after, limit)

    if String.contains?(prefix, fragment) do
      :counters.add(counter, 4, 1)
      with {:ok, keys, _} <- result, do: :counters.add(counter, 5, length(keys))
    end

    result
  end

  @impl true
  def delete({m, c, fragment, counter}, key) do
    if String.contains?(key, fragment), do: :counters.add(counter, 7, 1)
    m.delete(c, key)
  end
end
