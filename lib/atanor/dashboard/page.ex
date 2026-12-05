if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Page do
    @moduledoc false
    # What the Atanor pages share. A page defines `load/1`, which puts its data
    # in the assigns, and `render/1`; the data is loaded when the page opens,
    # when its parameters change and on every automatic refresh.

    use Phoenix.Component

    alias Phoenix.LiveDashboard.PageBuilder

    defmacro __using__(title: title) do
      quote do
        use Phoenix.LiveDashboard.PageBuilder

        import Atanor.Dashboard.Data
        import Atanor.Dashboard.Page

        @impl true
        def menu_link(_session, _capabilities), do: {:ok, unquote(title)}

        @impl true
        def handle_params(_params, _uri, socket), do: {:noreply, load(socket)}

        @impl true
        def handle_refresh(socket), do: {:noreply, load(socket)}
      end
    end

    @doc "The key after which the page starts (`?after=`), or `nil` for the first."
    @spec cursor(Phoenix.LiveView.Socket.t()) :: String.t() | nil
    def cursor(socket) do
      case socket.assigns.page.params["after"] do
        "" -> nil
        key -> key
      end
    end

    @doc "Shows the reason a node could not be asked."
    @spec unreachable(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
    def unreachable(socket, reason),
      do: assign(socket, error: "#{socket.assigns.page.node} did not answer: #{inspect(reason)}")

    attr :title, :string, required: true
    attr :rows, :list, required: true
    attr :empty, :string, default: "Nothing to show."

    slot :col, required: true do
      attr :label, :string, required: true
    end

    @doc "A table in the style of the dashboard's own."
    @spec data_table(map()) :: Phoenix.LiveView.Rendered.t()
    def data_table(assigns) do
      ~H"""
      <div class="tabular">
        <h5 class="card-title">{@title}</h5>
        <div class="card tabular-card mb-4 mt-4">
          <div class="card-body p-0">
            <div class="dash-table-wrapper">
              <table class="table table-hover mt-0 dash-table">
                <thead>
                  <tr>
                    <th :for={col <- @col}>{col.label}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={row <- @rows}>
                    <td :for={col <- @col}>{render_slot(col, row)}</td>
                  </tr>
                  <tr :if={@rows == []}>
                    <td colspan={length(@col)} class="text-muted">{@empty}</td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>
        </div>
      </div>
      """
    end

    attr :socket, :any, required: true
    attr :page, :any, required: true
    attr :cursor, :string, default: nil
    attr :next, :string, default: nil

    @doc "Links to the first page and to the one after the current."
    @spec pager(map()) :: Phoenix.LiveView.Rendered.t()
    def pager(assigns) do
      ~H"""
      <div class="mb-4">
        <.link :if={@cursor} patch={PageBuilder.live_dashboard_path(@socket, @page, after: nil)}>
          First page
        </.link>
        <.link :if={@next} patch={PageBuilder.live_dashboard_path(@socket, @page, after: @next)} class="ml-3">
          Next page
        </.link>
      </div>
      """
    end

    attr :error, :string, default: nil

    @spec error(map()) :: Phoenix.LiveView.Rendered.t()
    def error(assigns) do
      ~H"""
      <div :if={@error} class="alert alert-warning">{@error}</div>
      """
    end

    attr :enabled, :boolean, required: true
    attr :actor, :map, default: nil
    attr :pending, :map, default: nil
    attr :notice, :string, default: nil
    attr :error, :string, default: nil

    @doc "Per-session scoped admin token bar and explicit confirmation banner for opt-in actions."
    @spec action_bar(map()) :: Phoenix.LiveView.Rendered.t()
    def action_bar(assigns) do
      ~H"""
      <div :if={@enabled} class="card mb-4">
        <div class="card-body">
          <h6 class="card-title mb-2">Operational actions</h6>
          <div :if={@actor} class="d-flex align-items-center flex-wrap">
            <span>
              Unlocked as <strong>{@actor.name}</strong> (<code>{@actor.id}</code>).
            </span>
            <button type="button" phx-click="lock_actions" class="btn btn-sm btn-outline-secondary ml-2">
              Lock actions
            </button>
          </div>
          <div :if={!@actor}>
            <form phx-submit="unlock_actions" class="form-inline">
              <input
                type="password"
                name="token"
                value=""
                autocomplete="off"
                placeholder="Scoped cluster:admin token"
                class="form-control form-control-sm mr-2"
              />
              <button type="submit" class="btn btn-sm btn-primary">Unlock actions</button>
            </form>
            <small class="text-muted d-block mt-1">
              Present a scoped <code>cluster:admin</code> token for this session. Every action requires confirmation
              and writes an entry to the admin audit log.
            </small>
          </div>
          <div :if={@notice} class="alert alert-success mt-3 mb-0">{@notice}</div>
          <div :if={@error} class="alert alert-danger mt-3 mb-0">{@error}</div>
          <div :if={@pending} class="alert alert-warning mt-3 mb-0">
            <div class="mb-2">
              Confirm action: <strong>{@pending.label}</strong>
            </div>
            <div :if={@actor}>
              <button
                type="button"
                phx-click="confirm_action"
                phx-value-confirm-id={@pending.id}
                class="btn btn-sm btn-danger"
              >
                Confirm
              </button>
              <button type="button" phx-click="cancel_action" class="btn btn-sm btn-secondary ml-2">
                Cancel
              </button>
            </div>
            <div :if={!@actor}>
              <span class="mr-2">Unlock actions with a scoped <code>cluster:admin</code> token above first.</span>
              <button type="button" phx-click="cancel_action" class="btn btn-sm btn-secondary">
                Cancel
              </button>
            </div>
          </div>
        </div>
      </div>
      """
    end

    @doc "The first 12 characters of a package id."
    @spec short(String.t() | nil) :: String.t()
    def short(nil), do: "-"
    def short(id), do: String.slice(id, 0, 12)

    @doc "A UTC time in milliseconds as `2026-10-27 12:00:00`."
    @spec time(integer()) :: String.t()
    def time(ms) when is_integer(ms),
      do: ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end
end
