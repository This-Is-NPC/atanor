defmodule Atanor.EctoTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias Alambique.Tx
  alias Atanor.{Env, Registry}
  alias Atanor.Test.Manifests
  alias AtanorTestkit.Node

  defmodule Note do
    use Ecto.Schema
    import Ecto.Changeset

    schema "notes" do
      field(:title, :string)
      field(:body, :string)
      field(:published, :boolean, default: false)
      field(:tags, :map, default: %{})
      field(:labels, {:array, :string}, default: [])
      field(:score, :float)
      timestamps(type: :utc_datetime)
    end

    def changeset(note, attrs) do
      note
      |> cast(attrs, [:title, :body, :published, :tags, :labels, :score])
      |> validate_required([:title])
    end
  end

  defmodule Token do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "tokens" do
      field(:label, :string)
    end

    def changeset(token, attrs) do
      token
      |> cast(attrs, [:label])
      |> validate_required([:label])
    end
  end

  @migrations [
    [
      1,
      [
        """
        CREATE TABLE notes (
          id INTEGER PRIMARY KEY,
          title TEXT NOT NULL,
          body TEXT,
          published INTEGER NOT NULL DEFAULT 0,
          tags TEXT NOT NULL DEFAULT '{}',
          labels TEXT NOT NULL DEFAULT '[]',
          score REAL,
          inserted_at TEXT,
          updated_at TEXT
        )
        """,
        """
        CREATE TABLE tokens (
          id TEXT PRIMARY KEY,
          label TEXT NOT NULL
        )
        """
      ]
    ]
  ]

  defp start_node(opts \\ []) do
    workers = [
      Manifests.probe("writer", cells: %{"notes" => @migrations}),
      Manifests.probe("other", cells: %{"other" => [[1, "CREATE TABLE other (id INTEGER PRIMARY KEY)"]]})
    ]

    node = Node.start([workers: workers] ++ opts)
    on_exit(fn -> Node.stop(node) end)
    node
  end

  defp env_for(node, worker \\ "writer") do
    {:ok, deployment} = Registry.deployment(node.name, worker)
    Env.new(node.name, deployment)
  end

  defp hot_counts(node, cell_id) do
    case :ets.lookup(Module.concat(node.name, HotCells), cell_id) do
      [{^cell_id, reads, writes}] -> {reads, writes}
      [] -> {0, 0}
    end
  end

  describe "CRUD and queries via Atanor.Env and Atanor.Ecto" do
    test "insert, get, all, one, update, delete and binary_id autogeneration" do
      node = start_node()
      env = env_for(node)
      cell = {"notes", "org-1"}

      # Insert via Env.insert
      assert {:ok, %Note{} = first} =
               Env.insert(
                 env,
                 cell,
                 Note.changeset(%Note{}, %{
                   title: "First",
                   body: "hello",
                   tags: %{"env" => "prod"},
                   labels: ["a", "b"],
                   score: 1.5
                 })
               )

      assert is_integer(first.id)
      assert first.__meta__.state == :loaded
      assert first.published == false
      assert first.tags == %{"env" => "prod"}
      assert first.labels == ["a", "b"]
      assert first.score == 1.5
      assert %DateTime{} = first.inserted_at
      assert %DateTime{} = first.updated_at

      # Insert struct directly via Atanor.Ecto.insert
      assert {:ok, %Note{} = second} =
               Atanor.Ecto.insert({env, cell}, %Note{title: "Second", published: true, score: 4.0})

      # Binary UUID primary key autogeneration
      assert {:ok, %Token{id: token_id, label: "api"}} =
               Env.insert(env, cell, Token.changeset(%Token{}, %{label: "api"}))

      assert {:ok, ^token_id} = Ecto.UUID.cast(token_id)

      # Lookup by primary key
      assert {:ok, ^first} = Env.get(env, cell, Note, first.id)
      assert {:ok, nil} = Env.get(env, cell, Note, 999_999)

      # Query with Ecto.Query
      min_score = 1.0

      assert {:ok, [^second, ^first]} =
               Env.all(
                 env,
                 cell,
                 from(n in Note, where: n.score >= ^min_score, order_by: [desc: n.id])
               )

      # Single row, empty, and multiple_results
      assert {:ok, 2} = Env.one(env, cell, from(n in Note, select: count(n.id)))
      assert {:ok, nil} = Env.one(env, cell, from(n in Note, where: n.title == "missing"))
      assert {:error, :multiple_results} = Env.one(env, cell, from(n in Note))

      # Update with changes and no-op update
      assert {:ok, updated} = Env.update(env, cell, Note.changeset(first, %{published: true}))
      assert updated.published == true
      assert {:ok, ^updated} = Env.update(env, cell, Note.changeset(updated, %{}))

      # Delete and stale error on second delete/update
      assert {:ok, deleted} = Env.delete(env, cell, updated)
      assert deleted.__meta__.state == :deleted
      assert {:error, :stale} = Env.delete(env, cell, updated)
      assert {:error, :stale} = Env.update(env, cell, Note.changeset(updated, %{title: "Ghost"}))
      assert {:error, :missing_primary_key} = Env.delete(env, cell, %Note{title: "No PK"})

      # Invalid changeset returns action without touching SQLite
      assert {:error, %Ecto.Changeset{valid?: false, action: :insert}} =
               Env.insert(env, cell, Note.changeset(%Note{}, %{}))

      assert {:error, %Ecto.Changeset{valid?: false, action: :update}} =
               Env.update(env, cell, Note.changeset(second, %{title: nil}))

      assert {:error, %Ecto.Changeset{valid?: false, action: :delete}} =
               Env.delete(env, cell, Note.changeset(second, %{title: nil}))
    end

    test "transactions commit atomically and abort cleanly on Tx.rollback" do
      node = start_node()
      env = env_for(node)
      cell = {"notes", "tx-cell"}

      assert {:ok, saved} =
               Atanor.Ecto.transaction(env, cell, fn tx ->
                 {:ok, draft} = Atanor.Ecto.insert(tx, Note.changeset(%Note{}, %{title: "Draft"}))
                 {:ok, fetched} = Atanor.Ecto.get(tx, Note, draft.id)
                 {:ok, published} = Atanor.Ecto.update(tx, Note.changeset(fetched, %{published: true}))
                 {:ok, [row]} = Atanor.Ecto.all(tx, from(n in Note, where: n.id == ^published.id))
                 {:ok, 1} = Atanor.Ecto.one(tx, from(n in Note, select: count(n.id)))
                 row
               end)

      assert saved.published == true
      assert {:ok, ^saved} = Env.get(env, cell, Note, saved.id)

      # Rollback inside Env.transaction undoes all writes
      assert {:error, :abort_test} =
               Env.transaction(env, cell, fn tx ->
                 {:ok, doomed} = Atanor.Ecto.insert(tx, Note.changeset(%Note{}, %{title: "Doomed"}))
                 {:ok, _} = Atanor.Ecto.delete(tx, saved)
                 Tx.rollback(tx, :abort_test)
                 doomed
               end)

      assert {:ok, [^saved]} = Env.all(env, cell, from(n in Note))
    end
  end

  describe "grants, read-only bounded mode, and read options" do
    test "denies ungranted namespaces across all Ecto operations" do
      node = start_node()
      env = env_for(node, "writer")
      other = {"other", "a"}
      note = %Note{id: 1, title: "X"}

      assert {:error, {:not_granted, {:cell, "other"}}} = Env.all(env, other, from(n in Note))
      assert {:error, {:not_granted, {:cell, "other"}}} = Env.one(env, other, from(n in Note))
      assert {:error, {:not_granted, {:cell, "other"}}} = Env.get(env, other, Note, 1)

      # Even invalid changesets and no-op updates fail with :not_granted first
      assert {:error, {:not_granted, {:cell, "other"}}} =
               Env.insert(env, other, Note.changeset(%Note{}, %{}))

      assert {:error, {:not_granted, {:cell, "other"}}} =
               Env.update(env, other, Note.changeset(note, %{}))

      assert {:error, {:not_granted, {:cell, "other"}}} =
               Env.delete(env, other, note)

      assert {:error, {:not_granted, {:cell, "other"}}} =
               Atanor.Ecto.transaction(env, other, fn _tx -> :ok end)

      # Raw {alambique, cell_id} tuples are rejected and cannot bypass Atanor.Env / Atanor.Cell
      raw_target = {Module.concat(node.name, Cells), "notes.bypass"}
      assert_raise FunctionClauseError, fn -> apply(Atanor.Ecto, :all, [raw_target, from(n in Note)]) end
      assert_raise FunctionClauseError, fn -> apply(Atanor.Ecto, :insert, [raw_target, %Note{title: "Bypass"}]) end
    end

    test "denies local WebSocket env and rejects writes in bounded read-only mode" do
      node = start_node()
      env = env_for(node)
      cell = {"notes", "modes"}

      assert {:ok, note} = Env.insert(env, cell, Note.changeset(%Note{}, %{title: "Readable"}))

      local_env = %{env | local: true}
      assert {:error, {:not_granted, {:cell, "notes"}}} = Env.all(local_env, cell, from(n in Note))
      assert {:error, {:not_granted, {:cell, "notes"}}} = Env.insert(local_env, cell, %Note{title: "No"})

      bounded_env = %{env | consistency: {:bounded, 500}}
      assert {:ok, [^note]} = Env.all(bounded_env, cell, from(n in Note))
      assert {:ok, ^note} = Env.get(bounded_env, cell, Note, note.id)
      assert {:error, :read_only} = Env.insert(bounded_env, cell, %Note{title: "Blocked"})
      assert {:error, :read_only} = Env.update(bounded_env, cell, Note.changeset(note, %{}))
      assert {:error, :read_only} = Env.delete(bounded_env, cell, note)
      assert {:error, :read_only} = Atanor.Ecto.transaction(bounded_env, cell, fn _tx -> :ok end)

      # Read options are validated by Env.query
      assert {:error, {:invalid_option, :consistency}} =
               Env.all(env, cell, from(n in Note), consistency: {:bounded, 500}, verify_lease: true)

      assert {:error, {:invalid_option, :bogus}} =
               Env.all(env, cell, from(n in Note), bogus: true)
    end
  end

  describe "HotCells accounting" do
    test "counts every Ecto read and write through Atanor.Cell without counting invalid/no-op calls" do
      node = start_node(hot_cells: [enabled: true, interval_ms: 60_000])
      env = env_for(node)
      cell = {"notes", "counted"}
      cell_id = "notes.counted"

      assert hot_counts(node, cell_id) == {0, 0}

      # 1 write: insert
      assert {:ok, note} = Env.insert(env, cell, Note.changeset(%Note{}, %{title: "A"}))
      assert hot_counts(node, cell_id) == {0, 1}

      # 3 reads: all, one, get
      assert {:ok, [^note]} = Env.all(env, cell, from(n in Note))
      assert {:ok, 1} = Env.one(env, cell, from(n in Note, select: count(n.id)))
      assert {:ok, ^note} = Env.get(env, cell, Note, note.id)
      assert hot_counts(node, cell_id) == {3, 1}

      # Bounded read still counts as a read
      assert {:ok, [^note]} = Env.all(env, cell, from(n in Note), consistency: {:bounded, 500})
      assert hot_counts(node, cell_id) == {4, 1}

      # Invalid changeset and no-op update do not contact Cell
      assert {:error, %Ecto.Changeset{valid?: false}} = Env.insert(env, cell, Note.changeset(%Note{}, %{}))
      assert {:ok, ^note} = Env.update(env, cell, Note.changeset(note, %{}))
      assert hot_counts(node, cell_id) == {4, 1}

      # 3 more writes: update, transaction, delete
      assert {:ok, updated} = Env.update(env, cell, Note.changeset(note, %{body: "edited"}))

      assert {:ok, :ok} =
               Atanor.Ecto.transaction(env, cell, fn tx ->
                 {:ok, _} = Atanor.Ecto.get(tx, Note, updated.id)
                 :ok
               end)

      assert {:ok, _} = Env.delete(env, cell, updated)
      assert hot_counts(node, cell_id) == {4, 4}
    end
  end
end
