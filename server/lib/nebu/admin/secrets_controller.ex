defmodule Nebu.Admin.SecretsController do
  @moduledoc """
  `POST /admin/secrets/:name` - sets a new version of a registered secret (story `secrets-admin-ui`, AC2, AC3,
  AC5, AC7, AC9; ADR-033 section 4). The page itself, the history, revoke and reveal are in `Nebu.Admin.SecretsLive`.

  The value is set by a plain HTTP form POST (field `secret[value]` plus the CSRF token of the page), NOT by a
  LiveView event, so the cleartext never travels in LiveView event params, WebSocket frames or LiveView telemetry.
  `config :phoenix, filter_parameters` masks `value` / `secret`, so Phoenix's debug parameter log never shows it.

  Checks, in this order: the router pipeline (session, CSRF, `Nebu.Admin.SecretsAccess` gate: no session ->
  login, neither admin nor compliance -> `403`), then THIS controller requires the `admin` role (a compliance
  session gets `403` too: role checks live in the handler, not only in hidden buttons), then the strict fetch
  metadata gate (`click_gate/2`, like every other admin form post: a POST without the headers of a user-clicked
  form submit is refused with the `403` page and nothing is read or written), then
  `Nebu.Secrets.put/3`, which validates the value, rejects a write against an ENV-authoritative secret (audited
  there) and audits a success. Every outcome is a redirect to `/admin/secrets` carrying a flash that names the
  version + fingerprint (success) or the RULE that was violated (never the value, ciphertext or environment value).

  ADR-018: no SQL here; ADR-020: the secrets domain is reached only through `Nebu.Secrets`.
  """
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn

  require Logger

  alias Nebu.Admin.SecretsAccess

  # the role first (a compliance / other session gets 403), then story admin-forms-gate-sweep's strict fetch metadata of a user-clicked
  # form submit (Safari: the click proof), BEFORE `put/2` reads the value or writes anything; its refusal page never echoes the request
  plug :require_admin_role

  import Nebu.Admin.OAuthAdminHelpers, only: [click_gate: 2]
  plug :click_gate when action in [:put]

  @list_path "/admin/secrets"

  def put(conn, %{"name" => name} = params) do
    actor = SecretsAccess.actor_id(conn.assigns[:current_user])

    conn =
      case params["secret"] do
        %{"value" => value} when is_binary(value) -> do_put(conn, name, value, actor)
        %{"value" => _other} -> put_flash(conn, :error, message(:invalid_value))
        _missing -> put_flash(conn, :error, message(:empty_value))
      end

    redirect(conn, to: @list_path)
  end

  defp do_put(conn, _name, _value, nil), do: put_flash(conn, :error, message(:invalid_actor))

  defp do_put(conn, name, value, actor) do
    case safe_put(name, value, actor) do
      {:ok, %{version: version, fingerprint: fingerprint}} ->
        put_flash(conn, :info, "Secret #{name} set: version #{version}, fingerprint #{fingerprint}.")

      {:error, reason} ->
        put_flash(conn, :error, message(reason))
    end
  end

  # `Nebu.Secrets.put/3` raises (before any I/O) when no root secret is configured: an expected
  # deployment error here, reported as unavailable.
  defp safe_put(name, value, actor) do
    Nebu.Secrets.put(name, value, actor)
  rescue
    error in [RuntimeError, ArgumentError] ->
      Logger.error("Nebu.Admin.SecretsController: set failed error=#{inspect(error.__struct__)}")
      {:error, :store_unavailable}
  end

  # The rule that was violated, never the value.
  defp message(:unregistered), do: "This secret is not registered."
  defp message(:empty_value), do: "The value must not be empty (a value is required)."
  defp message(:invalid_value), do: "The value must be text."
  defp message(:too_large), do: "The value is too large: it exceeds the maximum size (limit in bytes) of this secret."
  defp message(:invalid_type), do: "The value is not in the required type format (PEM: a BEGIN/END block is expected)."
  defp message(:env_authoritative), do: "Set by environment - read-only. Change it where the environment is configured."
  defp message(:store_unavailable), do: "The secret store is unavailable. Nothing was changed."
  defp message(:invalid_actor), do: "Your session carries no user identity. Nothing was changed."
  defp message(_other), do: "The value could not be set. Nothing was changed."

  defp require_admin_role(conn, _opts) do
    if SecretsAccess.admin?(conn.assigns[:current_user]), do: conn, else: SecretsAccess.forbidden(conn)
  end
end
