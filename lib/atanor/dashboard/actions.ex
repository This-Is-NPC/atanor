if Code.ensure_loaded?(Phoenix.LiveDashboard) do
  defmodule Atanor.Dashboard.Actions.Credential do
    @moduledoc false
    # Wraps a per-session scoped admin token so `inspect/1`, logs, and crash reports never print it.
    @enforce_keys [:token]
    defstruct [:token]

    @type t :: %__MODULE__{token: String.t()}

    defimpl Inspect do
      @impl true
      @spec inspect(Atanor.Dashboard.Actions.Credential.t(), Inspect.Opts.t()) :: String.t()
      def inspect(_credential, _opts), do: "#Atanor.Dashboard.Actions.Credential<***>"
    end
  end

  defmodule Atanor.Dashboard.Actions do
    @moduledoc false
    # Opt-in operational actions for the dashboard. Disabled unless `dashboard: [actions: true]`.
    # Every mutation requires an explicitly presented per-session scoped admin token
    # (`Atanor.Admin.Tokens`), validated on every execution against `Atanor.Admin.Scope`,
    # an explicit single-use confirmation step, and writes an actor-attributed `Atanor.Admin.Audit` entry.

    require Logger

    alias Atanor.Admin.{Audit, Scope, Throttle, Tokens}
    alias Atanor.{Cell, Jobs, Overview, Registry, Sweeps}
    alias Atanor.Dashboard.Actions.Credential
    alias Atanor.Dashboard.Data
    alias Phoenix.Component

    @private_credential :atanor_action_credential
    @private_remote_ip :atanor_remote_ip

    @type spec ::
            {:unfreeze_cell, Cell.address()}
            | {:retry_job, Cell.address(), String.t()}
            | {:discard_job, Cell.address(), String.t()}
            | {:pause_operation, String.t()}
            | {:resume_operation, String.t()}
            | {:cancel_operation, String.t()}

    @doc "Whether opt-in dashboard actions are enabled for the instance."
    @spec enabled?(atom()) :: boolean()
    def enabled?(name \\ Data.instance()) do
      match?(%{actions: true}, Registry.config(name).dashboard)
    end

    @doc "Initializes or preserves action session assigns on a dashboard LiveView socket."
    @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
    def assign_defaults(socket) do
      if enabled?() do
        socket
        |> Component.assign(:actions_enabled, true)
        |> Component.assign_new(:action_actor, fn -> nil end)
        |> Component.assign_new(:pending_action, fn -> nil end)
        |> Component.assign_new(:action_notice, fn -> nil end)
        |> Component.assign_new(:action_error, fn -> nil end)
      else
        socket
        |> clear_credential()
        |> Component.assign(
          actions_enabled: false,
          action_actor: nil,
          pending_action: nil,
          action_notice: nil,
          action_error: nil
        )
      end
    end

    @doc "Handles dashboard action LiveView events with defense-in-depth checks."
    @spec handle_event(
            String.t(),
            map(),
            Phoenix.LiveView.Socket.t(),
            (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())
          ) :: {:noreply, Phoenix.LiveView.Socket.t()}
    def handle_event(event, params, socket, reload) do
      name = Data.instance()

      if enabled?(name) do
        {:noreply, dispatch(event, params, socket, name, reload)}
      else
        {:noreply, reject_disabled(socket)}
      end
    end

    defp reject_disabled(socket) do
      socket
      |> clear_credential()
      |> Component.assign(
        actions_enabled: false,
        action_actor: nil,
        pending_action: nil,
        action_notice: nil,
        action_error: "Dashboard actions are disabled."
      )
    end

    defp dispatch("unlock_actions", %{"token" => raw}, socket, name, _reload), do: unlock(socket, name, raw)
    defp dispatch("unlock_actions", _params, socket, _name, _reload), do: fail(socket, "Enter a scoped admin token.")

    defp dispatch("lock_actions", _params, socket, _name, _reload) do
      socket
      |> clear_credential()
      |> Component.assign(action_actor: nil, pending_action: nil, action_notice: "Actions locked.", action_error: nil)
    end

    defp dispatch("request_action", params, socket, _name, _reload), do: request_action(socket, params)

    defp dispatch("cancel_action", _params, socket, _name, _reload),
      do: Component.assign(socket, pending_action: nil, action_error: nil)

    defp dispatch("confirm_action", params, socket, name, reload), do: confirm_action(socket, name, params, reload)
    defp dispatch(_event, _params, socket, _name, _reload), do: fail(socket, "Unsupported action.")

    defp unlock(socket, name, raw) when is_binary(raw) do
      token = String.trim(raw)

      if token == "" do
        fail(socket, "Enter a scoped admin token.")
      else
        verify_unlock(socket, name, token)
      end
    end

    defp unlock(socket, _name, _raw), do: fail(socket, "Enter a scoped admin token.")

    defp verify_unlock(socket, name, token) do
      limits = Registry.config(name).dashboard

      result =
        Throttle.run(name, :dashboard, remote_ip(socket), limits, fn ->
          Tokens.authenticate_scoped(name, token)
        end)

      handle_unlock_result(socket, name, token, result)
    end

    defp handle_unlock_result(socket, name, token, {:ok, principal}) do
      if Scope.allows?(principal.scopes, :cluster) do
        socket
        |> put_credential(token)
        |> Component.assign(
          action_actor: %{id: principal.id, name: principal.name},
          action_notice: "Actions unlocked as #{principal.name} (#{principal.id}).",
          action_error: nil
        )
      else
        record_audit(name, socket, principal, %{
          action: "dashboard.unlock",
          target: "dashboard",
          result: "denied",
          error: "forbidden"
        })

        socket
        |> clear_credential()
        |> Component.assign(
          action_actor: nil,
          action_notice: nil,
          action_error: "Forbidden: token #{principal.name} lacks required scope cluster:admin."
        )
      end
    end

    defp handle_unlock_result(socket, _name, _token, {:error, :unauthorized}) do
      socket
      |> clear_credential()
      |> Component.assign(
        action_actor: nil,
        action_notice: nil,
        action_error: "Invalid, expired, or revoked scoped admin token."
      )
    end

    defp handle_unlock_result(socket, _name, _token, {:error, {:throttled, seconds}}),
      do: fail(socket, "Too many failed token attempts. Try again in #{seconds}s.")

    defp handle_unlock_result(socket, _name, _token, {:error, {:store, _reason}}),
      do: fail(socket, "Metadata store unavailable while verifying token.")

    defp request_action(socket, params) do
      case parse_action(params) do
        {:ok, spec, label} ->
          confirm_id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

          Component.assign(socket,
            pending_action: %{id: confirm_id, spec: spec, label: label},
            action_notice: nil,
            action_error: nil
          )

        {:error, message} ->
          fail(socket, message)
      end
    end

    defp parse_action(%{"action" => "unfreeze_cell", "cell" => cell}) when is_binary(cell) do
      case Cell.parse(String.trim(cell)) do
        {:ok, {ns, key}} -> {:ok, {:unfreeze_cell, {ns, key}}, "Unfreeze cell #{ns}.#{key}"}
        _ -> {:error, "Cell must be namespace.key."}
      end
    end

    defp parse_action(%{"action" => action, "cell" => cell} = params) when action in ["retry_job", "discard_job"] do
      id = params["job-id"] || params["job_id"]
      parse_job_action(action, cell, id)
    end

    defp parse_action(%{"action" => action} = params)
         when action in ["pause_operation", "resume_operation", "cancel_operation"] do
      id = params["operation-id"] || params["operation_id"]
      parse_operation_action(action, id)
    end

    defp parse_action(_params), do: {:error, "Unknown or incomplete action."}

    defp parse_job_action(action, cell, id) when is_binary(cell) and is_binary(id) and id != "" do
      case Cell.parse(String.trim(cell)) do
        {:ok, {ns, key}} ->
          short = String.slice(id, 0, 12)
          verb = if action == "retry_job", do: "Requeue", else: "Discard"
          spec = if action == "retry_job", do: {:retry_job, {ns, key}, id}, else: {:discard_job, {ns, key}, id}
          {:ok, spec, "#{verb} dead job #{short} in #{ns}.#{key}"}

        _ ->
          {:error, "Cell must be namespace.key."}
      end
    end

    defp parse_job_action(_action, _cell, _id), do: {:error, "Job action requires a cell and job id."}

    defp parse_operation_action(action, id) when is_binary(id) and id != "" do
      short = String.slice(id, 0, 12)

      case action do
        "pause_operation" -> {:ok, {:pause_operation, id}, "Pause sweep operation #{short}"}
        "resume_operation" -> {:ok, {:resume_operation, id}, "Resume sweep operation #{short}"}
        "cancel_operation" -> {:ok, {:cancel_operation, id}, "Cancel sweep operation #{short}"}
      end
    end

    defp parse_operation_action(_action, _id), do: {:error, "Operation action requires an operation id."}

    defp confirm_action(socket, name, params, reload) do
      given_id = params["confirm-id"] || params["confirm_id"]

      with {:ok, spec} <- match_confirmation(socket.assigns[:pending_action], given_id),
           {:ok, raw_token} <- fetch_credential(socket) do
        authorize_and_execute(socket, name, raw_token, spec, reload)
      else
        {:error, :confirmation_required} ->
          socket
          |> Component.assign(pending_action: nil)
          |> fail("Confirmation required before executing an action.")

        {:error, :missing_credential} ->
          socket
          |> Component.assign(pending_action: nil)
          |> fail("Unlock actions with a scoped cluster:admin token first.")
      end
    end

    defp match_confirmation(%{id: expected, spec: spec}, given)
         when is_binary(expected) and is_binary(given) do
      if Plug.Crypto.secure_compare(given, expected), do: {:ok, spec}, else: {:error, :confirmation_required}
    end

    defp match_confirmation(_pending, _given), do: {:error, :confirmation_required}

    defp authorize_and_execute(socket, name, raw_token, spec, reload) do
      socket = Component.assign(socket, pending_action: nil)

      case Tokens.authenticate_scoped(name, raw_token) do
        {:ok, principal} ->
          check_scope_and_execute(socket, name, principal, spec, reload)

        {:error, :unauthorized} ->
          socket
          |> clear_credential()
          |> Component.assign(action_actor: nil)
          |> fail("Scoped admin token is no longer valid (expired or revoked). Unlock again.")

        {:error, {:store, _reason}} ->
          fail(socket, "Metadata store unavailable while verifying token.")
      end
    end

    defp check_scope_and_execute(socket, name, principal, spec, reload) do
      need = required_scope(spec)

      if Scope.allows?(principal.scopes, need) do
        execute_authorized(socket, name, principal, spec, reload)
      else
        record_audit(name, socket, principal, %{
          action: audit_action(spec),
          target: audit_target(spec),
          result: "denied",
          error: "forbidden"
        })

        socket
        |> clear_credential()
        |> Component.assign(action_actor: nil)
        |> fail("Forbidden: requires #{Scope.format(need)} scope.")
      end
    end

    defp execute_authorized(socket, name, principal, spec, reload) do
      action_name = audit_action(spec)
      target = audit_target(spec)
      log_and_emit(name, socket, action_name, target)

      case run_spec(name, spec) do
        {:ok, message} ->
          record_audit(name, socket, principal, %{action: action_name, target: target, result: "ok", error: nil})
          socket |> reload.() |> Component.assign(action_notice: message, action_error: nil)

        {:error, code, message} ->
          record_audit(name, socket, principal, %{action: action_name, target: target, result: "failed", error: code})
          socket |> reload.() |> fail(message)
      end
    end

    defp required_scope(_spec), do: :cluster

    defp run_spec(name, {:unfreeze_cell, {ns, key}}) do
      case Overview.unfreeze(name, {ns, key}) do
        :ok ->
          {:ok, "Unfroze cell #{ns}.#{key}."}

        {:error, reason} when reason in [:invalid_address, :invalid_namespace, :invalid_key] ->
          {:error, "invalid_cell", "Invalid cell address."}

        {:error, _reason} ->
          {:error, "store_unavailable", "Metadata store unavailable."}
      end
    end

    defp run_spec(name, {:retry_job, {ns, key}, id}),
      do: job_result(Jobs.retry(name, {ns, key}, id), "Requeued dead job #{String.slice(id, 0, 12)} in #{ns}.#{key}.")

    defp run_spec(name, {:discard_job, {ns, key}, id}),
      do:
        job_result(Jobs.discard(name, {ns, key}, id), "Discarded dead job #{String.slice(id, 0, 12)} in #{ns}.#{key}.")

    defp run_spec(name, {:pause_operation, id}), do: operation_result(Sweeps.pause(name, id), id)
    defp run_spec(name, {:resume_operation, id}), do: operation_result(Sweeps.resume(name, id), id)
    defp run_spec(name, {:cancel_operation, id}), do: operation_result(Sweeps.cancel(name, id), id)

    defp job_result(:ok, message), do: {:ok, message}
    defp job_result({:error, :not_dead}, _message), do: {:error, "not_dead", "Job is not in the dead state."}
    defp job_result({:error, :not_found}, _message), do: {:error, "not_found", "Job not found."}
    defp job_result({:error, _reason}, _message), do: {:error, "store_unavailable", "Could not update job."}

    defp operation_result({:ok, op}, id),
      do: {:ok, "Sweep operation #{String.slice(id, 0, 12)} is now #{op["state"]}."}

    defp operation_result({:error, :invalid_state}, _id),
      do: {:error, "invalid_state", "Sweep operation cannot change from its current state."}

    defp operation_result({:error, :not_found}, _id), do: {:error, "not_found", "Sweep operation not found."}
    defp operation_result({:error, _reason}, _id), do: {:error, "store_unavailable", "Metadata store unavailable."}

    defp audit_action({:unfreeze_cell, _}), do: "cell.unfreeze"
    defp audit_action({:retry_job, _, _}), do: "job.retry"
    defp audit_action({:discard_job, _, _}), do: "job.discard"
    defp audit_action({:pause_operation, _}), do: "operation.pause"
    defp audit_action({:resume_operation, _}), do: "operation.resume"
    defp audit_action({:cancel_operation, _}), do: "operation.cancel"

    defp audit_target({:unfreeze_cell, {ns, key}}), do: "#{ns}.#{key}"
    defp audit_target({:retry_job, {ns, key}, id}), do: "#{ns}.#{key}/#{id}"
    defp audit_target({:discard_job, {ns, key}, id}), do: "#{ns}.#{key}/#{id}"
    defp audit_target({action, id}) when action in [:pause_operation, :resume_operation, :cancel_operation], do: id

    defp log_and_emit(name, socket, action_name, target) do
      remote = remote_ip_string(socket)
      :ok = Logger.info("atanor dashboard #{action_name} #{inspect(target)} from #{remote} on #{node()}")

      :telemetry.execute([:atanor, :admin, :action], %{count: 1}, %{
        instance: name,
        action: action_name,
        target: inspect(target),
        remote_ip: remote,
        node: node(),
        source: :dashboard
      })
    end

    defp record_audit(name, socket, principal, event) do
      entry = %{
        "actor" => %{"type" => "token", "id" => principal.id, "name" => principal.name},
        "source" => "dashboard",
        "action" => event.action,
        "target" => event.target,
        "result" => event.result,
        "error" => event.error,
        "remote_ip" => remote_ip_string(socket)
      }

      :ok = Audit.record(name, entry)
    end

    defp put_credential(socket, token) do
      %{socket | private: Map.put(socket.private, @private_credential, %Credential{token: token})}
    end

    defp clear_credential(socket) do
      %{socket | private: Map.delete(socket.private, @private_credential)}
    end

    defp fetch_credential(socket) do
      case Map.get(socket.private, @private_credential) do
        %Credential{token: token} when is_binary(token) -> {:ok, token}
        _ -> {:error, :missing_credential}
      end
    end

    defp remote_ip(socket), do: Map.get(socket.private, @private_remote_ip) || {0, 0, 0, 0}

    defp remote_ip_string(socket) do
      case Map.get(socket.private, @private_remote_ip) do
        nil -> "unknown"
        ip -> ip |> :inet.ntoa() |> to_string()
      end
    end

    defp fail(socket, message), do: Component.assign(socket, action_notice: nil, action_error: message)
  end
end
