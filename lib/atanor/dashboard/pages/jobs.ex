if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Pages.Jobs do
    @moduledoc false
    use Atanor.Dashboard.Page, title: "Jobs"

    alias Atanor.{Cell, Overview}
    alias Atanor.Dashboard.Actions

    @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
    def load(socket) do
      socket =
        socket
        |> Actions.assign_defaults()
        |> assign(
          error: nil,
          stats: nil,
          operations: [],
          dead: [],
          jobs: [],
          cell_error: nil,
          cell: socket.assigns.page.params["cell"],
          cursor: socket.assigns.page.params["after"]
        )

      socket =
        case on_node(socket, :jobs_stats) do
          {:ok, stats} -> assign(socket, stats: stats)
          {:error, reason} -> unreachable(socket, reason)
        end

      socket =
        case Overview.operations(instance()) do
          {:ok, operations} -> assign(socket, operations: operations)
          {:error, reason} -> assign(socket, error: "The store did not answer: #{inspect(reason)}")
        end

      socket =
        case Overview.dead_letters(instance(), nil, limit(socket)) do
          {:ok, page} -> assign(socket, dead: page.dead)
          {:error, _} -> socket
        end

      load_cell(socket)
    end

    @impl true
    @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
    def handle_event(event, params, socket), do: Actions.handle_event(event, params, socket, &load/1)

    defp load_cell(%{assigns: %{cell: cell}} = socket) when is_binary(cell) and cell != "" do
      case Cell.parse(cell) do
        {:ok, address} ->
          case Overview.jobs_page(instance(), address, after: socket.assigns.cursor, limit: limit(socket)) do
            {:ok, page} -> assign(socket, jobs: page.jobs, next: page.next)
            {:error, reason} -> assign(socket, cell_error: "The cell did not answer: #{inspect(reason)}")
          end

        _ ->
          assign(socket, cell_error: "The cell is not namespace.key")
      end
    end

    defp load_cell(socket), do: assign(socket, next: nil)

    defp selector(op), do: op["selector"]["kind"]

    defp counters(op) do
      c = op["counters"]
      "#{c["dispatched"] || 0} / #{c["skipped"] || 0} / #{c["failed"] || 0}"
    end

    defp cancellable?(state), do: state in ["running", "paused", "halted", "awaiting_confirmation"]

    @impl true
    @spec render(map()) :: Phoenix.LiveView.Rendered.t()
    def render(assigns) do
      ~H"""
      <.error error={@error} />
      <.error error={@cell_error} />
      <.action_bar
        enabled={@actions_enabled}
        actor={@action_actor}
        pending={@pending_action}
        notice={@action_notice}
        error={@action_error}
      />
      <.data_table title="Bulk operations" rows={@operations} empty="No operation exists.">
        <:col :let={op} label="Operation">{String.slice(op["id"], 0, 12)}</:col>
        <:col :let={op} label="State">{op["state"]}</:col>
        <:col :let={op} label="Selector">{selector(op)}</:col>
        <:col :let={op} label="Cursor">{op["cursor"] || "-"}</:col>
        <:col :let={op} label="Dispatched / skipped / failed">{counters(op)}</:col>
        <:col :let={op} label="Driver">{op["driver"] || "-"}</:col>
        <:col :if={@actions_enabled} :let={op} label="Actions">
          <button
            :if={op["state"] == "running"}
            type="button"
            phx-click="request_action"
            phx-value-action="pause_operation"
            phx-value-operation-id={op["id"]}
            class="btn btn-sm btn-outline-warning mr-1"
          >
            Pause
          </button>
          <button
            :if={op["state"] in ["paused", "halted"]}
            type="button"
            phx-click="request_action"
            phx-value-action="resume_operation"
            phx-value-operation-id={op["id"]}
            class="btn btn-sm btn-outline-primary mr-1"
          >
            Resume
          </button>
          <button
            :if={cancellable?(op["state"])}
            type="button"
            phx-click="request_action"
            phx-value-action="cancel_operation"
            phx-value-operation-id={op["id"]}
            class="btn btn-sm btn-outline-danger"
          >
            Cancel
          </button>
          <span :if={!cancellable?(op["state"])} class="text-muted">-</span>
        </:col>
      </.data_table>
      <.data_table title="Job slots on this node" rows={if @stats, do: [@stats], else: []} empty="No stats.">
        <:col :let={stats} label="Node">{stats.node}</:col>
        <:col :let={stats} label="Running">{stats.running}</:col>
        <:col :let={stats} label="By worker">{inspect(stats.workers)}</:col>
      </.data_table>
      <.data_table title="Dead letters" rows={@dead} empty="No dead letter.">
        <:col :let={job} label="Cell">{job["cell"]}</:col>
        <:col :let={job} label="Job">{String.slice(job["id"], 0, 12)}</:col>
        <:col :let={job} label="Worker">{job["worker"]}</:col>
        <:col :let={job} label="Kind">{job["kind"]}</:col>
        <:col :let={job} label="Reason">{job["reason"]}</:col>
        <:col :if={@actions_enabled} :let={job} label="Actions">
          <button
            type="button"
            phx-click="request_action"
            phx-value-action="retry_job"
            phx-value-cell={job["cell"]}
            phx-value-job-id={job["id"]}
            class="btn btn-sm btn-outline-primary mr-1"
          >
            Requeue
          </button>
          <button
            type="button"
            phx-click="request_action"
            phx-value-action="discard_job"
            phx-value-cell={job["cell"]}
            phx-value-job-id={job["id"]}
            class="btn btn-sm btn-outline-danger"
          >
            Discard
          </button>
        </:col>
      </.data_table>
      <.data_table title={"Jobs of #{@cell || "a cell"}"} rows={@jobs} empty="Give ?cell=namespace.key to list a cell's jobs.">
        <:col :let={job} label="Job">{String.slice(job.id, 0, 12)}</:col>
        <:col :let={job} label="Worker">{job.worker}</:col>
        <:col :let={job} label="Kind">{job.kind}</:col>
        <:col :let={job} label="State">{job.state}</:col>
        <:col :let={job} label="Attempts">{job.attempts}</:col>
        <:col :let={job} label="Due (UTC)">{time(job.due_at_ms)}</:col>
        <:col :if={@actions_enabled} :let={job} label="Actions">
          <button
            :if={job.state == "dead" and is_binary(@cell)}
            type="button"
            phx-click="request_action"
            phx-value-action="retry_job"
            phx-value-cell={@cell}
            phx-value-job-id={job.id}
            class="btn btn-sm btn-outline-primary mr-1"
          >
            Requeue
          </button>
          <button
            :if={job.state == "dead" and is_binary(@cell)}
            type="button"
            phx-click="request_action"
            phx-value-action="discard_job"
            phx-value-cell={@cell}
            phx-value-job-id={job.id}
            class="btn btn-sm btn-outline-danger"
          >
            Discard
          </button>
          <span :if={job.state != "dead" or !is_binary(@cell)} class="text-muted">-</span>
        </:col>
      </.data_table>
      <p class="text-muted">
        Operations are read from the metadata store; jobs and dead letters need a cell
        (<code>?cell=namespace.key</code>).
        <span :if={@actions_enabled}>
          Operational actions require a scoped <code>cluster:admin</code> token, confirmation, and are written to the admin audit log.
        </span>
        <span :if={!@actions_enabled}>
          Pause, cancel and retry use the admin API (or enable <code>dashboard: [actions: true]</code>).
        </span>
      </p>
      """
    end
  end
end
