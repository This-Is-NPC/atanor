defmodule Atanor.MigrationsFileTest do
  use ExUnit.Case, async: true

  import Atanor.Test.Await

  alias Atanor.{Cell, Deployments, Manifest, Package, Rehearsal}
  alias Atanor.Test.Manifests
  alias AtanorTestkit.Node

  @md5 String.duplicate("ab", 16)

  defp base_manifest(migrations) do
    Manifests.probe("notes", cells: %{"notes" => migrations}, routes: [{"127.0.0.1", "/notes"}])
  end

  defp write_sql!(dir, rel, content) do
    full = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, content)
    full
  end

  describe "Manifest.parse/1 with external .sql references" do
    test "accepts single file ref, list of file refs, and mixed inline + file lists" do
      manifest =
        base_manifest([
          [1, %{"file" => "migrations/001_init.sql"}],
          [2, ["ALTER TABLE notes ADD COLUMN tag TEXT", %{"file" => "migrations/002_idx.sql"}]]
        ])

      assert {:ok, parsed} = Manifest.parse(manifest)

      assert parsed.cells["notes"] == [
               {1, [{:file, "migrations/001_init.sql"}]},
               {2, ["ALTER TABLE notes ADD COLUMN tag TEXT", {:file, "migrations/002_idx.sql"}]}
             ]

      # Round-trips through to_map/1 and JSON
      assert {:ok, ^parsed} = parsed |> Manifest.to_map() |> Jason.encode!() |> Jason.decode!() |> Manifest.parse()
    end

    test "rejects path traversal, absolute paths, non-.sql extensions, and unknown keys" do
      bad_paths = [
        "../outside.sql",
        "migrations/../../outside.sql",
        "./migrations/001.sql",
        "migrations/./001.sql",
        "/etc/passwd.sql",
        "migrations//001.sql",
        "migrations\\001.sql",
        "migrations/001.txt",
        ".sql",
        "migrations/.sql",
        "",
        "migrations/001\0.sql",
        123
      ]

      for bad <- bad_paths do
        assert {:error, {:invalid_manifest, ["bindings", "cells", "notes", "migrations", 0, 1, "file"], _}} =
                 Manifest.parse(base_manifest([[1, %{"file" => bad}]]))

        assert {:error, {:invalid_manifest, ["bindings", "cells", "notes", "migrations", 0, 1, 0, "file"], _}} =
                 Manifest.parse(base_manifest([[1, [%{"file" => bad}]]]))
      end

      assert {:error, {:invalid_manifest, ["bindings", "cells", "notes", "migrations", 0, 1], {:unknown_key, "extra"}}} =
               Manifest.parse(base_manifest([[1, %{"file" => "migrations/001.sql", "extra" => 1}]]))

      assert {:error, {:invalid_manifest, ["bindings", "cells", "notes", "migrations", 0, 1, "file"], :required}} =
               Manifest.parse(base_manifest([[1, %{}]]))
    end
  end

  describe "Package.from_project/3 resolution, determinism, security, and size limits" do
    @tag :tmp_dir
    test "resolves .sql files deterministically to the same package id as inline SQL", %{tmp_dir: dir} do
      sql1 = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)"
      sql2 = "ALTER TABLE notes ADD COLUMN tag TEXT"
      write_sql!(dir, "migrations/001_init.sql", sql1)
      write_sql!(dir, "migrations/002_tag.sql", sql2)

      from_files =
        base_manifest([
          [1, %{"file" => "migrations/001_init.sql"}],
          [2, [%{"file" => "migrations/002_tag.sql"}]]
        ])

      inline = base_manifest([[1, sql1], [2, [sql2]]])

      assert {:ok, pkg_files} = Package.from_project(from_files, dir)
      assert {:ok, pkg_inline} = Package.from_project(inline, dir)
      assert pkg_files.id == pkg_inline.id
      assert pkg_files.bytes == pkg_inline.bytes
      assert pkg_files.manifest.cells["notes"] == [{1, [sql1]}, {2, [sql2]}]
      assert {:ok, ^pkg_files} = Package.parse(pkg_files.bytes)
    end

    @tag :tmp_dir
    test "Package.build/2 and Package.parse/2 refuse unresolved file references", %{tmp_dir: dir} do
      manifest = base_manifest([[1, %{"file" => "migrations/001.sql"}]])
      assert {:error, {:unresolved_migration_file, "migrations/001.sql"}} = Package.build(manifest, {:native, @md5})

      # Hand-crafted archive containing an unresolved file ref is refused by Package.parse/2
      {:ok, parsed} = Manifest.parse(manifest)
      json = Manifest.canonical_json(parsed)
      entry = fn name, data -> <<byte_size(name)::16, name::binary, byte_size(data)::64, data::binary>> end
      raw = "ATANORPKG1\n" <> entry.("atanor.json", json) <> entry.("module.md5", @md5)

      assert {:error, {:invalid_package, {:unresolved_migration_file, "migrations/001.sql"}}} = Package.parse(raw)
      assert File.dir?(dir)
    end

    @tag :tmp_dir
    test "rejects symlinks escaping the project root while permitting symlinks staying inside", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      outside = Path.join(dir, "outside")
      File.mkdir_p!(Path.join(project, "migrations"))
      File.mkdir_p!(outside)

      outside_sql = Path.join(outside, "secret.sql")
      File.write!(outside_sql, "CREATE TABLE leaked (id INTEGER PRIMARY KEY)")

      # Direct file symlink escaping root
      File.ln_s!(outside_sql, Path.join(project, "migrations/escape.sql"))

      assert {:error, {:migration_path_outside_root, "migrations/escape.sql"}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/escape.sql"}]]), project)

      # Broken symlink pointing outside root is also rejected as outside root (no oracle)
      File.ln_s!(Path.join(outside, "nonexistent.sql"), Path.join(project, "migrations/broken_escape.sql"))

      assert {:error, {:migration_path_outside_root, "migrations/broken_escape.sql"}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/broken_escape.sql"}]]), project)

      # Directory symlink escaping root
      File.ln_s!(outside, Path.join(project, "linked_dir"))

      assert {:error, {:migration_path_outside_root, "linked_dir/secret.sql"}} =
               Package.from_project(base_manifest([[1, %{"file" => "linked_dir/secret.sql"}]]), project)

      # Symlink loop
      File.ln_s!("loop_b.sql", Path.join(project, "migrations/loop_a.sql"))
      File.ln_s!("loop_a.sql", Path.join(project, "migrations/loop_b.sql"))

      assert {:error, {:migration_unreadable, "migrations/loop_a.sql", :eloop}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/loop_a.sql"}]]), project)

      # Symlink staying inside project root succeeds
      real = write_sql!(project, "sql/real.sql", "CREATE TABLE notes (id INTEGER PRIMARY KEY)")
      File.ln_s!(real, Path.join(project, "migrations/internal.sql"))

      assert {:ok, pkg} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/internal.sql"}]]), project)

      assert pkg.manifest.cells["notes"] == [{1, ["CREATE TABLE notes (id INTEGER PRIMARY KEY)"]}]
    end

    @tag :tmp_dir
    test "rejects missing, non-regular, empty, non-UTF-8, and oversized migration files", %{tmp_dir: dir} do
      assert {:error, {:migration_unreadable, "migrations/missing.sql", :enoent}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/missing.sql"}]]), dir)

      File.mkdir_p!(Path.join(dir, "migrations/subdir.sql"))

      assert {:error, {:migration_unreadable, "migrations/subdir.sql", :not_a_regular_file}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/subdir.sql"}]]), dir)

      write_sql!(dir, "migrations/empty.sql", "   \n\t  ")

      assert {:error, {:invalid_migration_file, "migrations/empty.sql", :empty}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/empty.sql"}]]), dir)

      write_sql!(dir, "migrations/bad_utf8.sql", <<0xFF, 0xFE, 0x00>>)

      assert {:error, {:invalid_migration_file, "migrations/bad_utf8.sql", :invalid_utf8}} =
               Package.from_project(base_manifest([[1, %{"file" => "migrations/bad_utf8.sql"}]]), dir)

      # Exceeds max_manifest_bytes
      write_sql!(dir, "migrations/big.sql", "-- " <> String.duplicate("a", 500) <> "\nSELECT 1")

      assert {:error, {:invalid_package, {:manifest_too_large, _}}} =
               Package.from_project(
                 base_manifest([[1, %{"file" => "migrations/big.sql"}]]),
                 dir,
                 max_manifest_bytes: 200
               )
    end
  end

  describe "live cell wake and Rehearsal parity" do
    @tag :tmp_dir
    test "applies external .sql migrations on live cell wake and in Rehearsal", %{tmp_dir: dir} do
      write_sql!(
        dir,
        "migrations/001_notes.sql",
        """
        -- Initial table
        CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
        """
      )

      write_sql!(dir, "migrations/002_tag.sql", "ALTER TABLE notes ADD COLUMN tag TEXT DEFAULT ''")

      v1_manifest = base_manifest([[1, %{"file" => "migrations/001_notes.sql"}]])
      {:ok, v1_pkg} = Package.from_project(v1_manifest, dir)

      node = Node.start(admin: [token: "mig-tok", port: 0])
      on_exit(fn -> Node.stop(node) end)

      {:ok, v1_id} = Deployments.publish(node.name, v1_pkg)
      {:ok, _} = Deployments.activate(node.name, "notes", v1_id)
      :ok = Deployments.sync(node.name)

      # Live cell wakes and applies v1 from the bundled .sql file
      assert {:ok, _} = Cell.execute(node.name, {"notes", "c1"}, "INSERT INTO notes (body) VALUES ('hello')")
      assert {:ok, %{rows: [[1]]}} = Cell.query(node.name, {"notes", "c1"}, "PRAGMA user_version")
      :ok = Alambique.hibernate(Module.concat(node.name, Cells), "notes.c1")

      # Rehearse v2 packaged from external .sql files
      v2_manifest =
        base_manifest([
          [1, %{"file" => "migrations/001_notes.sql"}],
          [2, %{"file" => "migrations/002_tag.sql"}]
        ])

      {:ok, v2_pkg} = Package.from_project(v2_manifest, dir)
      {:ok, v2_id} = Deployments.publish(node.name, v2_pkg)

      {:ok, started} = Rehearsal.start(node.name, %{"worker" => "notes", "id" => v2_id})

      report =
        until(
          fn ->
            {:ok, r} = Rehearsal.get(node.name, started["id"])
            if r["state"] != "running", do: r
          end,
          30_000
        )

      assert report["state"] == "done"
      assert %{"ok" => 1, "failed" => 0} = report["summary"]

      assert [%{"cell" => "notes.c1", "outcome" => "migrated", "from_version" => 1, "to_version" => 2}] =
               report["cells"]

      # Live cell stayed at v1 until activation
      assert {:ok, %{rows: [[1]]}} = Cell.query(node.name, {"notes", "c1"}, "PRAGMA user_version")
    end

    @tag :tmp_dir
    test "enforces single-statement and no_transaction_control on external .sql files in both live wakes and Rehearsal",
         %{tmp_dir: dir} do
      write_sql!(dir, "migrations/001_notes.sql", "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")

      write_sql!(
        dir,
        "migrations/002_multi.sql",
        "ALTER TABLE notes ADD COLUMN a TEXT; ALTER TABLE notes ADD COLUMN b TEXT"
      )

      write_sql!(dir, "migrations/002_begin.sql", "BEGIN")
      write_sql!(dir, "migrations/002_commit.sql", "COMMIT")

      # First, verify Rehearsal rejects all three bad .sql files
      v1_manifest = base_manifest([[1, %{"file" => "migrations/001_notes.sql"}]])
      {:ok, v1_pkg} = Package.from_project(v1_manifest, dir)

      node = Node.start(admin: [token: "mig-tok-2", port: 0])
      on_exit(fn -> Node.stop(node) end)

      {:ok, v1_id} = Deployments.publish(node.name, v1_pkg)
      {:ok, _} = Deployments.activate(node.name, "notes", v1_id)
      :ok = Deployments.sync(node.name)

      {:ok, _} = Cell.execute(node.name, {"notes", "c1"}, "INSERT INTO notes (body) VALUES ('x')")
      :ok = Alambique.hibernate(Module.concat(node.name, Cells), "notes.c1")

      for {file, expected_msg} <- [
            {"migrations/002_multi.sql", "multiple_statements"},
            {"migrations/002_begin.sql", "not_authorized"},
            {"migrations/002_commit.sql", "not_authorized"}
          ] do
        bad_manifest =
          base_manifest([
            [1, %{"file" => "migrations/001_notes.sql"}],
            [2, %{"file" => file}]
          ])

        {:ok, bad_pkg} = Package.from_project(bad_manifest, dir)
        {:ok, bad_id} = Deployments.publish(node.name, bad_pkg)
        {:ok, started} = Rehearsal.start(node.name, %{"worker" => "notes", "id" => bad_id})

        report =
          until(
            fn ->
              {:ok, r} = Rehearsal.get(node.name, started["id"])
              if r["state"] != "running", do: r
            end,
            30_000
          )

        assert report["state"] == "failed"

        assert [
                 %{
                   "cell" => "notes.c1",
                   "outcome" => "failed",
                   "error" => %{"stage" => "migration", "version" => 2, "message" => message}
                 }
               ] = report["cells"]

        assert message =~ expected_msg
      end

      # Second, verify live cell wakes reject multi-statement and transaction control from external .sql files
      for {ns, file, expected_err} <- [
            {"bad_multi", "migrations/002_multi.sql", :multiple_statements},
            {"bad_tx", "migrations/002_begin.sql", :not_authorized}
          ] do
        manifest =
          Manifests.probe("w_" <> ns,
            cells: %{
              ns => [
                [1, %{"file" => "migrations/001_notes.sql"}],
                [2, %{"file" => file}]
              ]
            }
          )

        {:ok, pkg} = Package.from_project(manifest, dir)
        {:ok, id} = Deployments.publish(node.name, pkg)
        {:ok, _} = Deployments.activate(node.name, "w_" <> ns, id)
        :ok = Deployments.sync(node.name)

        result = Cell.query(node.name, {ns, "wake1"}, "SELECT 1")
        assert {:error, reason} = result
        assert inspect(reason) =~ Atom.to_string(expected_err)
      end
    end
  end
end
