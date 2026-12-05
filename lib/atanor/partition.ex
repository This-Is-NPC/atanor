defmodule Atanor.Partition do
  @moduledoc """
  Partitioned cells (design §4.2): the mapping of a partition key to the
  physical cell that holds it, including epoch-versioned layouts for online
  `n -> 2n` resharding.

  A namespace that declares `partitions: n` in its manifest starts at epoch 0
  with `n` physical cells for each logical cell `{namespace, key}`:

    * **Epoch 0:** `{namespace, "<index>.<key>"}` (Alambique id
      `<namespace>.<index>.<key>`), keeping backward compatibility with
      single-epoch partitioned namespaces.
    * **Epoch `e >= 1`:** `{namespace, "e<e>-p<index>.<key>"}` (Alambique id
      `<namespace>.e<e>-p<index>.<key>`), so every reshard writes into fresh
      physical cell ids that never collide with earlier epochs.

  Both forms use decimal numbers without leading zeros and only the characters
  every Alambique placement allows (`A-Za-z0-9_.-`).

  The index is the first 8 bytes of the SHA-256 of the partition key, read as
  an unsigned big-endian integer, modulo `n`. Because `rem(hash, n) == i` implies
  `rem(hash, 2 * n) in {i, i + n}`, doubling `n -> 2n` deterministically splits
  each source shard `i` into child shards `{i, i + n}`.
  """

  @separator "."
  @max 1024

  @typedoc "An active partition layout: the current epoch and partition count."
  @type layout :: %{epoch: non_neg_integer, partitions: pos_integer}

  @doc "The largest number of partitions a namespace can declare or reshard to."
  @spec max_partitions() :: pos_integer
  def max_partitions, do: @max

  @doc "The partition, in `0..n-1`, of `partition_key`."
  @spec index(binary, pos_integer) :: non_neg_integer
  def index(partition_key, n) when is_binary(partition_key) and is_integer(n) and n > 0 do
    <<hash::unsigned-big-64, _::binary>> = :crypto.hash(:sha256, partition_key)
    rem(hash, n)
  end

  @doc "The physical key of partition `index` of logical `key` at `epoch` (default 0)."
  @spec key(String.t(), non_neg_integer, non_neg_integer) :: String.t()
  def key(key, index, epoch \\ 0)

  def key(key, index, 0) when is_binary(key) and is_integer(index) and index >= 0,
    do: Integer.to_string(index) <> @separator <> key

  def key(key, index, epoch)
      when is_binary(key) and is_integer(index) and index >= 0 and is_integer(epoch) and epoch > 0,
      do: "e" <> Integer.to_string(epoch) <> "-p" <> Integer.to_string(index) <> @separator <> key

  @doc """
  The physical address of the logical cell `{namespace, key}` for
  `partition_key` at `epoch` (default 0). `{:error, :invalid_key}` when `key`
  is empty or contains `/` or a NUL byte, `{:error, :invalid_partition_key}`
  when `partition_key` is not a binary.
  """
  @spec address({String.t(), String.t()}, term, pos_integer, non_neg_integer) ::
          {:ok, Atanor.Cell.address()} | {:error, :invalid_key | :invalid_partition_key}
  def address({ns, key}, partition_key, n, epoch \\ 0)
      when is_integer(n) and n > 0 and is_integer(epoch) and epoch >= 0 do
    cond do
      not logical?(key) -> {:error, :invalid_key}
      not is_binary(partition_key) -> {:error, :invalid_partition_key}
      true -> {:ok, {ns, key(key, index(partition_key, n), epoch)}}
    end
  end

  @doc """
  Deterministic mapping from a logical cell `{namespace, key}` and `partition_key`
  to its physical cell address for `n` partitions at `epoch` (default 0).
  """
  @spec for_key({String.t(), String.t()}, term, pos_integer, non_neg_integer) ::
          {:ok, Atanor.Cell.address()} | {:error, :invalid_key | :invalid_partition_key}
  def for_key({ns, key}, partition_key, n, epoch \\ 0), do: address({ns, key}, partition_key, n, epoch)

  @doc "The `n` physical addresses of the logical cell `{namespace, key}` at `epoch` (default 0), in partition order."
  @spec addresses({String.t(), String.t()}, pos_integer, non_neg_integer) ::
          {:ok, [Atanor.Cell.address()]} | {:error, :invalid_key}
  def addresses({ns, key}, n, epoch \\ 0) when is_integer(n) and n > 0 and is_integer(epoch) and epoch >= 0 do
    if logical?(key), do: {:ok, for(i <- 0..(n - 1), do: {ns, key(key, i, epoch)})}, else: {:error, :invalid_key}
  end

  @doc """
  The two child partition indices `{i, i + n}` that source shard `i` splits into
  when doubling `n -> 2n`.
  """
  @spec children(non_neg_integer, pos_integer) :: {non_neg_integer, non_neg_integer}
  def children(index, n)
      when is_integer(n) and n > 0 and is_integer(index) and index >= 0 and index < n and 2 * n <= @max,
      do: {index, index + n}

  @doc "The source partition index in `0..old_n-1` that `child_index` split from under `old_n -> 2 * old_n`."
  @spec parent(non_neg_integer, pos_integer) :: non_neg_integer
  def parent(child_index, old_n)
      when is_integer(old_n) and old_n > 0 and is_integer(child_index) and child_index >= 0 and child_index < 2 * old_n,
      do: rem(child_index, old_n)

  @doc "The two target physical addresses `{child_a, child_b}` for source shard `src_index` when doubling `from_n -> 2 * from_n` at `to_epoch`."
  @spec child_addresses({String.t(), String.t()}, non_neg_integer, pos_integer, pos_integer) ::
          {Atanor.Cell.address(), Atanor.Cell.address()}
  def child_addresses({ns, logical_key}, src_index, from_n, to_epoch)
      when is_binary(ns) and is_binary(logical_key) and is_integer(to_epoch) and to_epoch > 0 do
    {a, b} = children(src_index, from_n)
    {{ns, key(logical_key, a, to_epoch)}, {ns, key(logical_key, b, to_epoch)}}
  end

  @doc """
  Splits a physical key (epoch 0 or epoch `>= 1`) into the logical key and the
  partition index: `{:ok, {key, index}}`, or `:error` for a key that is not a
  canonical physical key. Use it on the `cell` of an `Atanor.Change` to group
  the changes by logical cell.
  """
  @spec split(String.t()) :: {:ok, {String.t(), non_neg_integer}} | :error
  def split(physical) when is_binary(physical) do
    case split_epoch(physical) do
      {:ok, {key, index, _epoch}} -> {:ok, {key, index}}
      :error -> :error
    end
  end

  @doc """
  Splits a physical key into `{:ok, {logical_key, index, epoch}}`, or `:error`
  when it is not a canonical physical key.
  """
  @spec split_epoch(String.t()) :: {:ok, {String.t(), non_neg_integer, non_neg_integer}} | :error
  def split_epoch(physical) when is_binary(physical) do
    with [prefix, key] <- String.split(physical, @separator, parts: 2),
         true <- logical?(key),
         {:ok, index, epoch} <- parse_prefix(prefix) do
      {:ok, {key, index, epoch}}
    else
      _ -> :error
    end
  end

  @doc "Whether `key` is a physical key of a namespace with `n` partitions at `epoch` (default 0)."
  @spec physical?(String.t(), pos_integer, non_neg_integer) :: boolean
  def physical?(key, n, epoch \\ 0) when is_integer(n) and n > 0 and is_integer(epoch) and epoch >= 0,
    do: match?({:ok, {_, index, ^epoch}} when index < n, split_epoch(key))

  defp parse_prefix("e" <> rest) do
    with [epoch_str, index_str] <- String.split(rest, "-p", parts: 2),
         {epoch, ""} when epoch > 0 <- Integer.parse(epoch_str),
         true <- Integer.to_string(epoch) == epoch_str,
         {index, ""} when index >= 0 <- Integer.parse(index_str),
         true <- Integer.to_string(index) == index_str do
      {:ok, index, epoch}
    else
      _ -> :error
    end
  end

  defp parse_prefix(digits) do
    with {index, ""} when index >= 0 <- Integer.parse(digits),
         true <- Integer.to_string(index) == digits do
      {:ok, index, 0}
    else
      _ -> :error
    end
  end

  defp logical?(key), do: is_binary(key) and key != "" and not String.contains?(key, ["/", <<0>>])
end
