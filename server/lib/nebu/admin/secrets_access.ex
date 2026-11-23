defmodule Nebu.Admin.SecretsAccess do
  @moduledoc """
  Role gate of the Secrets pages (story `secrets-admin-ui`, ADR-033 section 4, AC5).

  The secrets routes are NOT behind the plain `Nebu.Admin.Auth, :require_admin` plug, because a
  `compliance` session (`current_user["role"] == "compliance"`, `"admin" => false`) must reach the history,
  revoke and reveal controls. The roles are read from the signed admin session only, never from a request
  parameter:

    * `admin?/1`      - the admin-group session (`"admin" => true`); may SET a value
    * `compliance?/1` - `"role" == "compliance"`; may view the history, revoke and (flag permitting) reveal

  Three enforcement points, none of which relies on hidden buttons:

    * the plug (`plug Nebu.Admin.SecretsAccess, :gate`, router pipeline `:secrets_access`): no session -> redirect
      to the login, a session with neither role -> `403`
    * the `on_mount` hook (`{Nebu.Admin.SecretsAccess, :require_secrets_role}`) of the LiveViews (WebSocket mount)
    * the controller / LiveView event handlers, which re-check the specific role of every state-changing action
  """

  @behaviour Plug

  import Plug.Conn

  alias Nebu.Admin.Auth

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, :gate) do
    case conn.assigns[:current_user] do
      %{} = user ->
        if allowed?(user), do: conn, else: forbidden(conn)

      _ ->
        conn
        |> Phoenix.Controller.put_flash(:error, "Admin access required")
        |> Phoenix.Controller.redirect(to: "/admin/login")
        |> halt()
    end
  end

  def call(conn, :compliance) do
    if compliance?(conn.assigns[:current_user]), do: conn, else: forbidden(conn)
  end

  @doc "True for a session that may use the secrets pages at all."
  @spec allowed?(term()) :: boolean()
  def allowed?(user), do: admin?(user) or compliance?(user)

  @doc """
  True for an admin session (may set a value): the admin-group flag of the signed session. The SAME predicate is
  used by the HTTP plug gate, the controller and the LiveView `on_mount` hook, so they cannot disagree.
  """
  @spec admin?(term()) :: boolean()
  def admin?(%{"admin" => true}), do: true
  def admin?(_), do: false

  @doc """
  True for a compliance session (may view the history and revoke): `"role" => "compliance"` AND `"admin" => false`. A session that does not say
  `"admin" => false`, or that carries both flags, is never a compliance session.
  """
  @spec compliance?(term()) :: boolean()
  def compliance?(%{"role" => "compliance", "admin" => false}), do: true
  def compliance?(_), do: false

  @doc """
  What an open socket keeps of the session for `session_still_usable?/2`: ONLY the boolean "the refresh token blob is present and decrypts for this
  user", decided once at mount. The blob itself is never kept (LiveView prints the socket state into crash reports).
  """
  @spec session_snapshot(term(), term()) :: %{refreshable: boolean()}
  def session_snapshot(session, user), do: %{refreshable: Auth.refresh_token_decryptable?(session, user)}

  @doc """
  The periodic re-check of an open compliance socket: the predicate of the mount gate (`Nebu.Admin.Auth.session_usable?/2`) over the snapshot
  taken at mount and the `session_exp` / `refresh_grace_exp` of the user. A session whose `session_exp` has passed but that is still refreshable
  (refresh token + `refresh_grace_exp` in the future) stays usable; IdP-side revocation is only noticed by the HTTP keepalive refresh, so it is
  bounded by `refresh_grace_exp`.
  """
  @spec session_still_usable?(map(), map()) :: boolean()
  def session_still_usable?(%{refreshable: flag}, user) when is_boolean(flag), do: Auth.session_usable_with_refresh_flag?(flag, user)
  def session_still_usable?(_snapshot, user), do: Auth.session_usable_with_refresh_flag?(false, user)

  @doc "The audit actor of the session: the Matrix user id, else the `sub`; nil when neither is present."
  @spec actor_id(term()) :: String.t() | nil
  def actor_id(%{"matrix_user_id" => id}) when is_binary(id) and id != "", do: id
  def actor_id(%{"sub" => sub}) when is_binary(sub) and sub != "", do: sub
  def actor_id(_), do: nil

  @doc "Standard 403 response (no secret data in the body)."
  @spec forbidden(Plug.Conn.t()) :: Plug.Conn.t()
  def forbidden(conn) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(403, "Forbidden")
    |> halt()
  end

  # ── LiveView on_mount ─────────────────────────────────────────────────────

  @doc """
  `{Nebu.Admin.SecretsAccess, :require_secrets_role}`: an admin session goes through the regular admin gate
  (`Nebu.Admin.Auth.on_mount(:require_admin, ...)`: expiry, refresh grace, bootstrap); a compliance session is
  accepted while it holds an integer `session_exp` that has not elapsed (or, once elapsed, inside the refresh grace bound: the same
  predicate `Nebu.Admin.Auth.session_usable?/2`) and the bootstrap is completed; anything else is sent to the login.
  """
  def on_mount(:require_secrets_role, params, session, socket) do
    case session["current_user"] do
      %{} = user ->
        cond do
          admin?(user) ->
            Auth.on_mount(:require_admin, params, session, socket)

          compliance?(user) and Auth.session_usable?(session, user) ->
            # the compliance branch needs a completed bootstrap too (like the admin branch): before it the instance funnels to the login
            if Auth.bootstrap_completed?() do
              {:cont, Phoenix.Component.assign(socket, current_user: user, bootstrap_completed: true)}
            else
              {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/login")}
            end

          true ->
            {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/login")}
        end

      _ ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/login")}
    end
  end

  # `{Nebu.Admin.SecretsAccess, :require_compliance}`: the history page is compliance-only at the WebSocket mount too
  # (the HTTP pipeline `:secrets_compliance` is not the only guard). Runs after `:require_secrets_role`; an admin-only
  # session is sent back to the list, anything else to the login.
  def on_mount(:require_compliance, _params, session, socket) do
    user = session["current_user"]

    cond do
      compliance?(user) and Auth.session_usable?(session, user) ->
        {:cont, socket}

      admin?(user) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/secrets")}

      true ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/admin/login")}
    end
  end
end
