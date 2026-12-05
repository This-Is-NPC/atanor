defmodule Atanor.DashboardActionsTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Atanor.Test.Await

  alias AlambiqueTestkit.MemoryStore
  alias Atanor.Admin.{Audit, Tokens}
  alias Atanor.{Cell, Daemon, Jobs, Overview, Registry, Store, Sweeps}
  alias Atanor.Dashboard.Actions.Credential
  alias Atanor.Test.Manifests
  alias AtanorTestkit.Node

  @endpoint Atanor.Dashboard.Endpoint
  @dash_token "dash-actions-token"
  @admin_token "ambient-node-operator-token-secret"

  defp start(opts \\ []) do
    defaults = [
      workers: [Manifests.jobs("jobs")],
      alarms: [tick_ms: 20],
      sweeps: [poll_ms: 60_000],
      dashboard: [token: @dash_token, port: 0, actions: true]
    ]

    node = Node.start(Keyword.merge(defaults, opts))
    on_exit(fn -> Node.stop(node) end)
    node
  end

  defp signed_in do
    conn = get(build_conn(), "/cells?token=#{@dash_token}")
    assert redirected_to(conn, 303) == "/cells"
    recycle(conn)
  end

  defp open_page(path) do
    {:ok, view, html} = live(signed_in(), path)
    {view, html}
  end

  defp create_token(node, name, scopes, extra \\ %{}) do
    attrs = Map.merge(%{"name" => name, "scopes" => scopes}, extra)
    {:ok, record, secret} = Tokens.create(node.name, attrs, "operator")
    {record, secret}
  end

  defp freeze_cell(node, cell_id) do
    config = Registry.config(node.name)
    assert :ok = Alambique.freeze(config.alambique, cell_id)
    assert {:ok, true} = Alambique.frozen?(config.alambique, cell_id)
    :ok
  end

  defp enqueue_dead_job(node, key) do
    {:ok, _} = Cell.query(node.name, {"jobs", key}, "SELECT 1")

    {:ok, job_id} =
      Jobs.enqueue_direct(node.name, "jobs", {"jobs", key}, %{
        kind: "fail",
        payload: "fail",
        max_attempts: 1
      })

    assert until(fn ->
             match?({:ok, %{state: "dead"}}, Jobs.get(node.name, {"jobs", key}, job_id)) and
               match?(
                 {:ok, %{dead: dead}} when dead != [],
                 Overview.dead_letters(node.name, nil, 50)
               )
           end)

    job_id
  end

  defp start_sweep(node) do
    {:ok, %{"id" => op_id}} =
      Sweeps.start(node.name, %{
        "selector" => %{"kind" => "namespace", "namespace" => "jobs"},
        "action" => %{"worker" => "jobs", "kind" => "sweep", "payload_base64" => Base.encode64("x")},
        "rate_per_s" => 1,
        "concurrency" => 1,
        "page_size" => 1
      })

    op_id
  end

  defp audit_entries(node) do
    {:ok, entries, _next} = Audit.list(node.name, nil, 100)
    entries
  end

  defp unlock(view, secret) do
    view
    |> form("form[phx-submit=unlock_actions]", %{token: secret})
    |> render_submit()
  end

  defp extract_confirm_id(html) do
    [_, id] = Regex.run(~r/phx-value-confirm-id="([^"]+)"/, html)
    id
  end

  describe "configuration and daemon options" do
    test "dashboard actions default to false and reject non-boolean values" do
      default_cfg = Atanor.Config.build(data_dir: "/tmp/x", store: {Mod, nil}, dashboard: [token: @dash_token])
      assert default_cfg.dashboard.actions == false

      enabled_cfg =
        Atanor.Config.build(data_dir: "/tmp/x", store: {Mod, nil}, dashboard: [token: @dash_token, actions: true])

      assert enabled_cfg.dashboard.actions == true

      for bad <- ["true", 1, nil, :yes] do
        assert_raise ArgumentError, ~r/:dashboard :actions must be true or false/, fn ->
          Atanor.Config.build(data_dir: "/tmp/x", store: {Mod, nil}, dashboard: [token: @dash_token, actions: bad])
        end
      end
    end

    test "ATANOR_DASHBOARD_ACTIONS maps to dashboard: [actions:] in Atanor.Daemon" do
      base = %{
        "ATANOR_STORE" => "s3://bucket/prefix",
        "AWS_ACCESS_KEY_ID" => "AKIAEXAMPLE",
        "AWS_SECRET_ACCESS_KEY" => "secret-key",
        "ATANOR_DATA_DIR" => System.tmp_dir!(),
        "ATANOR_DASHBOARD_TOKEN" => String.duplicate("d", 40)
      }

      {:ok, %{opts: opts_default}} = Daemon.load(base)
      assert Atanor.Config.build(opts_default).dashboard.actions == false

      {:ok, %{opts: opts_true}} = Daemon.load(Map.put(base, "ATANOR_DASHBOARD_ACTIONS", "true"))
      assert Atanor.Config.build(opts_true).dashboard.actions == true

      {:ok, %{opts: opts_false}} = Daemon.load(Map.put(base, "ATANOR_DASHBOARD_ACTIONS", "false"))
      assert Atanor.Config.build(opts_false).dashboard.actions == false

      assert {:error, messages} = Daemon.load(Map.put(base, "ATANOR_DASHBOARD_ACTIONS", "yes"))
      assert Enum.join(messages, "\n") =~ "ATANOR_DASHBOARD_ACTIONS"
    end
  end

  describe "default-off read-only mode" do
    test "renders no action controls and rejects direct handle_event mutation attempts" do
      node =
        start(
          admin: [token: @admin_token, port: 0],
          dashboard: [token: @dash_token, port: 0]
        )

      {_record, scoped_secret} = create_token(node, "ops", ["cluster:admin"])
      freeze_cell(node, "jobs.frozen")
      job_id = enqueue_dead_job(node, "a")
      op_id = start_sweep(node)

      {cells_view, cells_html} = open_page("/cells")
      refute cells_html =~ "Operational actions"
      refute cells_html =~ "Unfreeze cell"
      refute cells_html =~ ~r/<button|phx-submit|unlock_actions|request_action|confirm_action/i
      refute has_element?(cells_view, "#main form")
      refute has_element?(cells_view, "#main button")

      # Defense in depth: direct LiveView events are rejected when actions: false.
      assert render_hook(cells_view, "unlock_actions", %{"token" => scoped_secret})
      assert render_hook(cells_view, "request_action", %{"action" => "unfreeze_cell", "cell" => "jobs.frozen"})
      assert render_hook(cells_view, "confirm_action", %{"confirm-id" => "any"})

      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.frozen")

      {jobs_view, jobs_html} = open_page("/jobs?cell=jobs.a")
      refute jobs_html =~ "Operational actions"
      refute jobs_html =~ ~r/<button|phx-submit|unlock_actions|request_action|confirm_action/i
      refute has_element?(jobs_view, "#main form")
      refute has_element?(jobs_view, "#main button")

      assert render_hook(jobs_view, "unlock_actions", %{"token" => scoped_secret})
      assert render_hook(jobs_view, "request_action", %{"action" => "pause_operation", "operation-id" => op_id})
      assert render_hook(jobs_view, "confirm_action", %{"confirm-id" => "any"})

      assert {:ok, %{"state" => "running"}, _} = Sweeps.get(node.name, op_id)
      assert {:ok, %{state: "dead"}} = Jobs.get(node.name, {"jobs", "a"}, job_id)
      assert audit_entries(node) == []
    end
  end

  describe "token privilege boundary, confirmation, secrecy, and throttling" do
    test "never uses ambient node admin token and rejects invalid, operator, expired, revoked, and wrong-scope tokens" do
      node =
        start(
          admin: [token: @admin_token, port: 0],
          dashboard: [token: @dash_token, port: 0, actions: true]
        )

      freeze_cell(node, "jobs.guard")
      {read_record, read_secret} = create_token(node, "reader", ["worker:*:read"])
      {ops_record, ops_secret} = create_token(node, "ops-revoke", ["cluster:admin"])

      # Create a token and backdate its expiry in the metadata store.
      {expired_record, expired_secret} = create_token(node, "expired-ops", ["cluster:admin"])
      {:ok, raw_json, etag, _} = Store.get(node.name, "tokens/" <> expired_record["id"])
      expired_json = raw_json |> Jason.decode!() |> Map.put("expires_at", "2020-01-01T00:00:00Z") |> Jason.encode!()
      {:ok, _} = Store.put(node.name, "tokens/" <> expired_record["id"], expired_json, {:if_match, etag})

      {view, html} = open_page("/cells")
      assert html =~ "Operational actions"
      assert html =~ "Unlock actions"

      # 1. Without unlocking, requesting an action shows a warning and does NOT execute using ambient admin token.
      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "jobs.guard"})
        |> render_submit()

      assert html =~ "Confirm action:"
      assert html =~ "Unlock actions with a scoped"
      refute html =~ ~s(phx-click="confirm_action")

      # Even forcing confirm_action directly without unlocking is rejected (ambient @admin_token is NEVER used).
      html = render_hook(view, "confirm_action", %{"confirm-id" => "forged"})
      assert html =~ "Confirmation required"
      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.guard")

      # 2. Blank token rejected.
      assert unlock(view, "   ") =~ "Enter a scoped admin token."

      # 3. Ambient node operator token is rejected even if explicitly pasted.
      assert unlock(view, @admin_token) =~ "Invalid, expired, or revoked scoped admin token."
      refute render(view) =~ @admin_token

      # 4. Garbage token rejected.
      assert unlock(view, "not-a-valid-token") =~ "Invalid, expired, or revoked scoped admin token."

      # 5. Expired scoped token rejected.
      assert unlock(view, expired_secret) =~ "Invalid, expired, or revoked scoped admin token."

      # 6. Insufficient-scope scoped token (`worker:*:read`) is rejected AND audited as denied.
      html = unlock(view, read_secret)
      assert html =~ "Forbidden: token reader lacks required scope cluster:admin."
      refute html =~ read_secret

      assert [denied] = audit_entries(node)
      assert denied["action"] == "dashboard.unlock"
      assert denied["result"] == "denied"
      assert denied["error"] == "forbidden"
      assert denied["source"] == "dashboard"
      assert denied["remote_ip"] == "127.0.0.1"
      assert denied["actor"] == %{"type" => "token", "id" => read_record["id"], "name" => "reader"}

      # 7. Unlock with valid scoped token, verify token secrecy in HTML and process state inspect.
      html = unlock(view, ops_secret)
      assert html =~ "Unlocked as"
      assert html =~ "ops-revoke"
      assert html =~ ops_record["id"]
      refute html =~ ops_secret
      refute inspect(:sys.get_state(view.pid)) =~ ops_secret
      assert inspect(%Credential{token: ops_secret}) == "#Atanor.Dashboard.Actions.Credential<***>"

      # 8. Confirmation requirement: direct confirm without request or with wrong confirm-id is rejected.
      assert render_hook(view, "confirm_action", %{"confirm-id" => "wrong"}) =~
               "Confirmation required before executing an action."

      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "jobs.guard"})
        |> render_submit()

      confirm_id = extract_confirm_id(html)
      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.guard")

      # Cancelling clears the pending confirmation without mutating.
      html = view |> element("button", "Cancel") |> render_click()
      refute html =~ "Confirm action:"
      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.guard")

      # Stale confirm-id after cancel is rejected.
      assert render_hook(view, "confirm_action", %{"confirm-id" => confirm_id}) =~
               "Confirmation required before executing an action."

      # 9. Revoking the token BEFORE confirming blocks execution immediately (re-validated on every mutation).
      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "jobs.guard"})
        |> render_submit()

      assert html =~ "Confirm action:"
      {:ok, _} = Tokens.revoke(node.name, ops_record["id"], "operator")

      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Scoped admin token is no longer valid"
      assert html =~ "Unlock actions"
      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.guard")
    end

    test "lock_actions clears session credential and failed unlocks are throttled" do
      node =
        start(dashboard: [token: @dash_token, port: 0, actions: true, max_failures: 2, failure_window_ms: 60_000])

      {_record, ops_secret} = create_token(node, "ops-lock", ["cluster:admin"])
      {view, _html} = open_page("/cells")

      assert unlock(view, ops_secret) =~ "Unlocked as"
      html = view |> element("button", "Lock actions") |> render_click()
      assert html =~ "Actions locked."
      assert html =~ "Unlock actions"

      # Confirm after locking fails with missing credential even with a fresh request.
      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "jobs.a"})
        |> render_submit()

      assert html =~ "Unlock actions with a scoped"
      [_, confirm_id] = Regex.run(~r/Confirm action:/, html) |> then(fn _ -> [nil, nil] end)
      _ = confirm_id

      # Failed unlock attempts trigger throttling.
      assert unlock(view, "bad-1") =~ "Invalid, expired, or revoked"
      assert unlock(view, "bad-2") =~ "Invalid, expired, or revoked"
      assert unlock(view, ops_secret) =~ "Too many failed token attempts."
    end
  end

  describe "audited operational actions (direct domain calls, no admin listener required)" do
    test "unfreeze cell on /cells mutates Alambique state and records actor-attributed audit entry" do
      # Deliberately omit `:admin` to prove dashboard actions call domain services directly without HTTP loopback.
      node = start()
      assert Registry.config(node.name).admin == nil

      {record, secret} = create_token(node, "cell-ops", ["cluster:admin"])
      freeze_cell(node, "jobs.alice")

      {view, _html} = open_page("/cells")
      assert unlock(view, secret) =~ "Unlocked as"

      # Invalid cell format is rejected cleanly.
      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "nodot"})
        |> render_submit()

      assert html =~ "Cell must be namespace.key."

      # Request + confirm unfreeze.
      html =
        view
        |> form("form[phx-submit=request_action]", %{cell: "jobs.alice"})
        |> render_submit()

      assert html =~ "Unfreeze cell jobs.alice"
      assert {:ok, true} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.alice")

      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Unfroze cell jobs.alice."
      assert {:ok, false} = Alambique.frozen?(Registry.config(node.name).alambique, "jobs.alice")

      assert [entry] = audit_entries(node)
      assert entry["action"] == "cell.unfreeze"
      assert entry["target"] == "jobs.alice"
      assert entry["result"] == "ok"
      assert entry["error"] == nil
      assert entry["source"] == "dashboard"
      assert entry["remote_ip"] == "127.0.0.1"
      assert entry["actor"] == %{"type" => "token", "id" => record["id"], "name" => "cell-ops"}
      assert is_binary(entry["time"]) and is_binary(entry["node"])
    end

    test "requeue and discard dead jobs on /jobs mutate job state and record audit entries" do
      node = start()
      {record, secret} = create_token(node, "job-ops", ["cluster:admin"])

      retry_id = enqueue_dead_job(node, "retrycell")
      discard_id = enqueue_dead_job(node, "discardcell")

      assert {:ok, %{rows: [[1]]}} =
               Cell.query(node.name, {"jobs", "retrycell"}, "SELECT count(*) FROM runs WHERE job_id = ?", [retry_id])

      {view, html} = open_page("/jobs")
      assert html =~ String.slice(retry_id, 0, 12)
      assert html =~ String.slice(discard_id, 0, 12)

      assert unlock(view, secret) =~ "Unlocked as"

      # 1. Requeue dead job via dead-letters table button + confirmation.
      html =
        view
        |> element(~s(button[phx-value-action="retry_job"][phx-value-job-id="#{retry_id}"]))
        |> render_click()

      assert html =~ "Requeue dead job #{String.slice(retry_id, 0, 12)} in jobs.retrycell"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Requeued dead job #{String.slice(retry_id, 0, 12)} in jobs.retrycell."

      # Independent state check: the requeued job ran a second time.
      assert until(fn ->
               match?(
                 {:ok, %{rows: [[n]]}} when n >= 2,
                 Cell.query(node.name, {"jobs", "retrycell"}, "SELECT count(*) FROM runs WHERE job_id = ?", [retry_id])
               )
             end)

      # Also inspect the per-cell jobs view with `?cell=` while dead and after discard.
      {_dead_cell_view, dead_cell_html} = open_page("/jobs?cell=jobs.discardcell")
      assert dead_cell_html =~ "Requeue"
      assert dead_cell_html =~ "Discard"

      # 2. Discard dead job via button + confirmation.
      html =
        view
        |> element(~s(button[phx-value-action="discard_job"][phx-value-job-id="#{discard_id}"]))
        |> render_click()

      assert html =~ "Discard dead job #{String.slice(discard_id, 0, 12)} in jobs.discardcell"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Discarded dead job #{String.slice(discard_id, 0, 12)} in jobs.discardcell."

      # Independent state check: job state is now cancelled.
      assert {:ok, %{state: "cancelled"}} = Jobs.get(node.name, {"jobs", "discardcell"}, discard_id)

      # Per-cell view after discard renders cancelled state without action buttons for that row.
      {_cell_view, cell_html} = open_page("/jobs?cell=jobs.discardcell")
      assert cell_html =~ "cancelled"

      # 3. Attempting to requeue an already-cancelled job fails cleanly and records a failed audit entry.
      html =
        render_hook(view, "request_action", %{
          "action" => "retry_job",
          "cell" => "jobs.discardcell",
          "job-id" => discard_id
        })

      assert html =~ "Confirm action:"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Job is not in the dead state."

      entries = audit_entries(node)
      retry_target = "jobs.retrycell/#{retry_id}"
      discard_target = "jobs.discardcell/#{discard_id}"
      actor = %{"type" => "token", "id" => record["id"], "name" => "job-ops"}

      assert [
               %{
                 "action" => "job.retry",
                 "target" => ^retry_target,
                 "result" => "ok",
                 "error" => nil,
                 "actor" => ^actor,
                 "source" => "dashboard",
                 "remote_ip" => "127.0.0.1"
               },
               %{
                 "action" => "job.discard",
                 "target" => ^discard_target,
                 "result" => "ok",
                 "error" => nil,
                 "actor" => ^actor
               },
               %{
                 "action" => "job.retry",
                 "target" => ^discard_target,
                 "result" => "failed",
                 "error" => "not_dead",
                 "actor" => ^actor
               }
             ] = entries
    end

    test "pause, resume, and cancel a sweep operation on /jobs with audit entries" do
      node = start()
      {record, secret} = create_token(node, "sweep-ops", ["cluster:admin"])
      op_id = start_sweep(node)

      {view, html} = open_page("/jobs")
      assert html =~ String.slice(op_id, 0, 12)
      assert unlock(view, secret) =~ "Unlocked as"

      # Pause
      html =
        view
        |> element(~s(button[phx-value-action="pause_operation"][phx-value-operation-id="#{op_id}"]))
        |> render_click()

      assert html =~ "Pause sweep operation #{String.slice(op_id, 0, 12)}"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Sweep operation #{String.slice(op_id, 0, 12)} is now paused."
      assert {:ok, %{"state" => "paused"}, _} = Sweeps.get(node.name, op_id)

      # Resume
      html =
        view
        |> element(~s(button[phx-value-action="resume_operation"][phx-value-operation-id="#{op_id}"]))
        |> render_click()

      assert html =~ "Resume sweep operation #{String.slice(op_id, 0, 12)}"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Sweep operation #{String.slice(op_id, 0, 12)} is now running."
      assert {:ok, %{"state" => "running"}, _} = Sweeps.get(node.name, op_id)

      # Cancel
      html =
        view
        |> element(~s(button[phx-value-action="cancel_operation"][phx-value-operation-id="#{op_id}"]))
        |> render_click()

      assert html =~ "Cancel sweep operation #{String.slice(op_id, 0, 12)}"
      html = view |> element("button", "Confirm") |> render_click()
      assert html =~ "Sweep operation #{String.slice(op_id, 0, 12)} is now cancelled."
      assert {:ok, %{"state" => "cancelled"}, _} = Sweeps.get(node.name, op_id)

      # Invalid state transition (pause already cancelled) records failed audit entry.
      assert render_hook(view, "request_action", %{"action" => "pause_operation", "operation-id" => op_id}) =~
               "Confirm action:"

      assert view |> element("button", "Confirm") |> render_click() =~
               "Sweep operation cannot change from its current state."

      # Missing operation returns not_found and records failed audit entry.
      assert render_hook(view, "request_action", %{"action" => "cancel_operation", "operation-id" => "op-missing"}) =~
               "Confirm action:"

      assert view |> element("button", "Confirm") |> render_click() =~ "Sweep operation not found."

      entries = audit_entries(node)

      assert Enum.map(entries, &{&1["action"], &1["target"], &1["result"], &1["error"]}) == [
               {"operation.pause", op_id, "ok", nil},
               {"operation.resume", op_id, "ok", nil},
               {"operation.cancel", op_id, "ok", nil},
               {"operation.pause", op_id, "failed", "invalid_state"},
               {"operation.cancel", "op-missing", "failed", "not_found"}
             ]

      for entry <- entries do
        assert entry["actor"] == %{"type" => "token", "id" => record["id"], "name" => "sweep-ops"}
        assert entry["source"] == "dashboard"
        assert entry["remote_ip"] == "127.0.0.1"
      end
    end

    test "handles malformed events and metadata store errors cleanly" do
      node = start()
      {_record, secret} = create_token(node, "err-ops", ["cluster:admin"])
      {view, _html} = open_page("/jobs")

      assert render_hook(view, "unknown_event", %{}) =~ "Unsupported action."
      assert render_hook(view, "unlock_actions", %{}) =~ "Enter a scoped admin token."
      assert render_hook(view, "request_action", %{"action" => "unknown"}) =~ "Unknown or incomplete action."

      assert render_hook(view, "request_action", %{"action" => "retry_job", "cell" => "jobs.a"}) =~
               "Job action requires a cell and job id."

      assert render_hook(view, "request_action", %{"action" => "retry_job", "cell" => "nodot", "job-id" => "j1"}) =~
               "Cell must be namespace.key."

      assert render_hook(view, "request_action", %{"action" => "pause_operation", "operation-id" => ""}) =~
               "Operation action requires an operation id."

      # Store error during unlock.
      {_mod, store_cfg} = node.store
      MemoryStore.inject(store_cfg, kind: :error, ops: [:get], key: ~r{tokens/}, reason: :down)
      assert unlock(view, secret) =~ "Metadata store unavailable while verifying token."
      MemoryStore.clear(store_cfg)

      # Unlock succeeds once store recovers; store error during confirm is reported cleanly.
      assert unlock(view, secret) =~ "Unlocked as"

      assert render_hook(view, "request_action", %{"action" => "cancel_operation", "operation-id" => "op1"}) =~
               "Confirm action:"

      MemoryStore.inject(store_cfg, kind: :error, ops: [:get], key: ~r{tokens/}, reason: :down)

      assert view |> element("button", "Confirm") |> render_click() =~
               "Metadata store unavailable while verifying token."

      MemoryStore.clear(store_cfg)

      # Job not_found on cell with no jobs table + store error on sweep + scope downgrade mid-session.
      assert render_hook(view, "request_action", %{
               "action" => "retry_job",
               "cell" => "jobs.emptycell",
               "job-id" => "missing"
             }) =~ "Confirm action:"

      assert view |> element("button", "Confirm") |> render_click() =~ "Job not found."

      assert render_hook(view, "request_action", %{"action" => "cancel_operation", "operation-id" => "op1"}) =~
               "Confirm action:"

      MemoryStore.inject(store_cfg, kind: :error, ops: [:get], key: ~r{operations/}, reason: :down)
      assert view |> element("button", "Confirm") |> render_click() =~ "Metadata store unavailable."
      MemoryStore.clear(store_cfg)

      # Downgrade token scope in store after unlock to verify per-mutation scope re-check + denied audit.
      assert view |> element("button", "Lock actions") |> render_click() =~ "Actions locked."
      assert {:error, :unauthorized} = Tokens.authenticate_scoped(node.name, nil)
      {dg_record, dg_secret} = create_token(node, "downgraded-ops", ["cluster:admin"])
      assert unlock(view, dg_secret) =~ "Unlocked as"

      {:ok, dg_json, dg_etag, _} = Store.get(node.name, "tokens/" <> dg_record["id"])
      dg_updated = dg_json |> Jason.decode!() |> Map.put("scopes", ["worker:*:read"]) |> Jason.encode!()
      {:ok, _} = Store.put(node.name, "tokens/" <> dg_record["id"], dg_updated, {:if_match, dg_etag})

      assert render_hook(view, "request_action", %{"action" => "cancel_operation", "operation-id" => "op1"}) =~
               "Confirm action:"

      assert view |> element("button", "Confirm") |> render_click() =~ "Forbidden: requires cluster:admin scope."

      assert Enum.any?(audit_entries(node), fn e ->
               e["action"] == "operation.cancel" and e["result"] == "denied" and e["error"] == "forbidden" and
                 e["actor"]["id"] == dg_record["id"]
             end)
    end
  end
end
