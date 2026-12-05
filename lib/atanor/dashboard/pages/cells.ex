if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Pages.Cells do
    @moduledoc false
    use Atanor.Dashboard.Page, title: "Cells"

    alias Atanor.Dashboard.Actions

    @spec load(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
    def load(socket) do
      socket =
        socket
        |> Actions.assign_defaults()
        |> assign(error: nil, cursor: cursor(socket), cells: [], next: nil, count: nil)

      with {:ok, %{count: count}} <- on_node(socket, :cells_count),
           {:ok, page} <- on_node(socket, :cells_page, [cursor(socket), limit(socket)]) do
        assign(socket, count: count, cells: page.cells, next: page.next)
      else
        {:error, reason} -> unreachable(socket, reason)
      end
    end

    @impl true
    @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) :: {:noreply, Phoenix.LiveView.Socket.t()}
    def handle_event(event, params, socket), do: Actions.handle_event(event, params, socket, &load/1)

    @impl true
    @spec render(map()) :: Phoenix.LiveView.Rendered.t()
    def render(assigns) do
      ~H"""
      <.error error={@error} />
      <.action_bar
        enabled={@actions_enabled}
        actor={@action_actor}
        pending={@pending_action}
        notice={@action_notice}
        error={@action_error}
      />
      <div :if={@actions_enabled} class="card mb-4">
        <div class="card-body">
          <h6 class="card-title mb-2">Unfreeze a cell</h6>
          <form phx-submit="request_action" class="form-inline">
            <input type="hidden" name="action" value="unfreeze_cell" />
            <input
              type="text"
              name="cell"
              placeholder="namespace.key"
              class="form-control form-control-sm mr-2"
            />
            <button type="submit" class="btn btn-sm btn-warning">Unfreeze cell</button>
          </form>
        </div>
      </div>
      <.data_table
        title={"Live cells of #{@page.node}" <> if(@count, do: " (#{@count})", else: "")}
        rows={@cells}
        empty="No cell is awake on this node."
      >
        <:col :let={c} label="Namespace">{c.namespace}</:col>
        <:col :let={c} label="Key">{c.key}</:col>
        <:col :let={c} label="Id"><code>{c.id}</code></:col>
      </.data_table>
      <.pager socket={@socket} page={@page} cursor={@cursor} next={@next} />
      """
    end
  end
end
