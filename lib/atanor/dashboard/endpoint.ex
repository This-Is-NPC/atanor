if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Endpoint do
    @moduledoc false
    use Phoenix.Endpoint, otp_app: :atanor

    alias Atanor.Dashboard.{Auth, Router}

    socket("/live", Atanor.Dashboard.Socket,
      websocket: [connect_info: [:peer_data, session: {__MODULE__, :session_options, []}], check_origin: :conn]
    )

    # The cookie only says that the token was shown; its signing key is random
    # at each start, so a restart signs everyone out. `Max-Age` and `Secure` come
    # from the dashboard options, which are known only at start.
    @doc false
    @spec session_options() :: keyword()
    def session_options do
      [
        store: :cookie,
        key: "_atanor_dashboard",
        signing_salt: "atanor dashboard",
        same_site: "Strict",
        max_age: config(:atanor_cookie_max_age_s),
        secure: config(:atanor_cookie_secure)
      ]
    end

    plug(:session)
    plug(:auth)
    plug(:router)

    defp session(conn, _opts), do: Plug.Session.call(conn, Plug.Session.init(session_options()))
    defp auth(conn, _opts), do: Auth.call(conn, Auth.init([]))
    defp router(conn, _opts), do: Router.call(conn, Router.init([]))
  end
end
