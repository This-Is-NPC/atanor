if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Data do
    @moduledoc false
    # Runtime helpers for dashboard pages, separated from Atanor.Dashboard.Page so the
    # compile-time `use Atanor.Dashboard.Page` edge never forms a cycle with the endpoint.

    alias Atanor.Dashboard.Endpoint
    alias Atanor.{Overview, Registry}

    @doc "The instance the dashboard shows."
    @spec instance() :: atom()
    def instance, do: Endpoint.config(:atanor_instance)

    @doc "Calls an `Atanor.Overview` function on the node selected in the dashboard."
    @spec on_node(Phoenix.LiveView.Socket.t(), atom(), list()) :: {:ok, term()} | {:error, term()}
    def on_node(socket, fun, args \\ []), do: Overview.call_node(instance(), socket.assigns.page.node, fun, args)

    @doc "Rows per page: `?limit=` from 1 to the dashboard's `:max_page_size` (500), `:page_size` (50) by default."
    @spec limit(Phoenix.LiveView.Socket.t()) :: pos_integer()
    def limit(socket) do
      dashboard = Registry.config(instance()).dashboard

      case Integer.parse(socket.assigns.page.params["limit"] || "") do
        {n, ""} when n in 1..dashboard.max_page_size//1 -> n
        _ -> dashboard.page_size
      end
    end
  end
end
