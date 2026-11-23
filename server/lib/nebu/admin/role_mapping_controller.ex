defmodule Nebu.Admin.RoleMappingController do
  @moduledoc """
  HTTP controller for the Role Mapping editor (admin-http-refactor story).

  Replaces Nebu.Admin.RoleMappingLive. Analogous to ClaimMappingController
  but with a single `admin_group_claim` field.

  Story admin-config-privileged-forms-sweep (follow-up `cw`): this field decides WHO IS AN ADMINISTRATOR, so the POST is protected like the SSO
  trust lists: `Nebu.Admin.OAuthAdminHelpers.gate(conn, :marker, "/admin/config/role-mapping")` (strict fetch metadata incl. the Safari click
  proof, then a fresh admin re-authentication marker bound to THIS page, consumed after a SUCCESSFUL write only), the page is not framable
  (router), one audit row `admin_group_claim_changed` (the group VALUE the admin check looks for) after the save. The bootstrap wizard is not gated (no admin exists yet).

  Story role-mapping-self-lockout-guard (follow-up `dg`): after the empty / universal-value refusals the value must also be among the values of the
  FRESH sign-in of the saving admin (`Nebu.Admin.Auth.reauth_role_check/2`, a fingerprint in the marker): a value the admin would not satisfy
  would lock every administrator out at the next sign-in or refresh. No override (ADR-033 SO10); the operator recovers with `bin/nebu rpc`.

  Story compliance-admin-login: the page also holds the COMPLIANCE claim (`compliance_group_claim_path` + `compliance_group_claim`, the pair a compliance
  officer signs in with; empty value = compliance login disabled). `POST /admin/config/role-mapping/compliance` is protected like the admin save (the same
  gate, the same marker of this page) and refuses, per field and with nothing written: a path that is not a bounded dot-path, a universal value, a value the
  saving admin's own fresh sign-in holds anywhere in its claims tree (it would make the admin a "both claims" user, who is refused at login) or that cannot be
  checked (undecidable / unknown), and a pair equal to the admin pair. The admin save is refused when its value equals the stored compliance pair at the same path.

  ADR-018: DB helpers, no domain model.
  ADR-019: Single OTP app.
  """
  use Phoenix.Controller, formats: [:html]

  import Plug.Conn
  require Logger

  plug Nebu.Admin.Auth, :require_admin

  # the page the fresh re-authentication marker of the form is bound to (and where the admin returns)
  @page "/admin/config/role-mapping"

  @key "admin_group_claim"
  # the value the admin check looks for when none is stored (`Nebu.Admin.Auth`)
  @default "instance_admin"

  def index(conn, _params) do
    conn
    |> assign(:value, current_value())
    |> assign(:error, nil)
    |> assign(:claim_path, Nebu.Admin.Auth.configured_admin_claim_path())
    |> assign(:inline_reauth_link, false)
    |> assign_compliance(nil, nil, %{})
    |> Nebu.Admin.OAuthAdminHelpers.assign_reauth(@page)
    |> assign(:page_title, "Role Mapping")
    |> assign(:active_nav, "role-mapping")
    |> assign(:bootstrap_completed, Nebu.Admin.Auth.bootstrap_completed?())
    |> put_layout(html: {Nebu.Admin.Layouts, :live})
    |> render(:index)
  end

  def update(conn, _params) do
    with {:ok, conn, _kind} <- Nebu.Admin.OAuthAdminHelpers.gate(conn, :marker, @page) do
      do_update(conn, conn.body_params)
    else
      {:halt, conn} -> conn
    end
  end

  defp do_update(conn, params) do
    value = String.trim(if is_binary(params[@key]), do: params[@key], else: "")

    case refusal(conn, value) do
      {message, sign_in_link?} ->
        # per-field refusal (200, nothing written, the marker kept): empty (mirrors ClaimMappingController), a value that occurs in EVERY token
        # (SEC delta gate X2-1) or a value the saving admin would not satisfy (follow-up dg)
        render_form(conn, value, message, sign_in_link?)

      nil ->
        save(conn, value)
    end
  end

  defp save(conn, value) do
    result =
      Nebu.Admin.OAuthAdminHelpers.save_config_audited(conn, %{@key => value},
        action: "admin_group_claim_changed",
        target_id: @key,
        metadata: %{"admin_group_claim" => value},
        label: "role mapping",
        form: :role_mapping
      )

    case result do
      {:ok, :audited} ->
        conn
        |> Nebu.Admin.Auth.consume_reauth()
        |> put_flash(:info, "Role mapping saved.")
        |> redirect(to: @page)

      {:error, :audit} ->
        conn
        |> put_flash(:error, Nebu.Admin.OAuthAdminHelpers.audit_refused_flash("Role mapping"))
        |> render_form(value, nil, false)

      _ ->
        conn
        |> put_flash(:error, "Could not save (database unavailable).")
        |> render_form(value, nil, false)
    end
  end

  # the refusals in order: empty, universal (SEC delta gate X2-1), not satisfied by the saving admin (follow-up dg); `nil` = go on and save.
  # `{message, sign_in_link?}`: whether the error also offers the inline "Sign in again" link (a fresh sign-in can change the outcome)
  defp refusal(conn, value) do
    cond do
      value == "" ->
        {"must not be empty", false}

      universal_value?(value) ->
        {"Not saved. This value occurs in every sign-in token, it would make every user an administrator.", false}

      equals_compliance_pair?(value) ->
        {"Not saved. This value is the compliance claim at the same claim path. A token that holds it would satisfy both claims, and a user who satisfies both is refused at sign-in.", false}

      true ->
        case Nebu.Admin.Auth.reauth_role_check(conn, value) do
          :ok -> nil
          reason -> lockout_refusal(reason)
        end
    end
  end

  @rpc_hint ~s|bin/nebu rpc 'IO.inspect(Nebu.Release.reset_admin_group_claim("<value>"))'|

  defp lockout_refusal(reason) do
    # value-free: the reason only
    Logger.info("admin: role mapping save refused, the saving admin would not satisfy the value (#{reason})")

    case reason do
      :not_in_token ->
        where = Nebu.Admin.Auth.configured_admin_claim_path() || "any claim"

        {"Not saved. This value is not in your own sign-in token (claim: #{where}). If it were saved, you could not sign in as an administrator again, and other administrators " <>
           "would lose access unless their tokens hold it too. Join that group at your identity provider and sign in again, or ask the person who runs the server to set it with: #{@rpc_hint}",
         true}

      :undecidable ->
        {"Not saved. Your sign-in token has more than 32 distinct values under this claim, so this value cannot be checked here, and we cannot tell whether other administrators " <>
           "would keep access. Ask the person who runs the server to set it with: #{@rpc_hint}", false}

      :unknown ->
        {"Not saved. This value could not be verified: your fresh sign-in did not record which values your token holds. Sign in again and enter the value once more.", true}
    end
  end

  defp render_form(conn, value, error, sign_in_link?) do
    conn
    |> assign(:value, value)
    |> assign(:error, error)
    |> assign(:claim_path, Nebu.Admin.Auth.configured_admin_claim_path())
    |> assign(:inline_reauth_link, sign_in_link?)
    |> assign_compliance(nil, nil, %{})
    |> Nebu.Admin.OAuthAdminHelpers.assign_reauth(@page)
    |> assign(:page_title, "Role Mapping")
    |> assign(:active_nav, "role-mapping")
    |> assign(:bootstrap_completed, Nebu.Admin.Auth.bootstrap_completed?())
    |> put_layout(html: {Nebu.Admin.Layouts, :live})
    |> put_status(200)
    |> render(:index)
  end

  # Values that occur in EVERY token of an OIDC sign-in or by default in every realm: the issuer URL and the client / audience ids (iss, aud, azp), the
  # protocol scope names, the default realm roles. Refused: with an any-key claim scan (no claim path configured) or a role claim they would make every
  # user an instance administrator. A deliberately broad group is still possible with a value that is not one of these.
  defp universal_value?(value) do
    down = String.downcase(value)

    down in ["openid", "profile", "email", "offline_access", "uma_authorization", "authenticated", "user", "users", "everyone", "true"] or
      String.starts_with?(down, "default-roles-") or
      down in configured_universal_values()
  end

  defp configured_universal_values do
    case Process.whereis(Nebu.Repo) && Nebu.Admin.DB.get_server_config() do
      {:ok, cfg} ->
        ~w(oidc_issuer oidc_client_id oidc_audience)
        |> Enum.map(&Map.get(cfg, &1))
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

      _ ->
        []
    end
  end

  # ── compliance claim (story compliance-admin-login) ─────────────────────────────────────────────────────────────

  @path_max_length 200
  @value_max_length 255

  def update_compliance(conn, _params) do
    with {:ok, conn, _kind} <- Nebu.Admin.OAuthAdminHelpers.gate(conn, :marker, @page) do
      do_update_compliance(conn, conn.body_params)
    else
      {:halt, conn} -> conn
    end
  end

  defp do_update_compliance(conn, params) do
    path = String.trim(if is_binary(params["compliance_group_claim_path"]), do: params["compliance_group_claim_path"], else: "")
    value = String.trim(if is_binary(params["compliance_group_claim"]), do: params["compliance_group_claim"], else: "")

    case compliance_refusal(conn, path, value) do
      {field, message, sign_in_link?} ->
        render_compliance_form(conn, path, value, %{field => message}, sign_in_link?)

      nil ->
        save_compliance(conn, path, value)
    end
  end

  defp save_compliance(conn, path, value) do
    # an empty value DISABLES compliance login: only the value is written (the stored path stays, it is inert without a value)
    {changes, meta_path} =
      if value == "",
        do: {%{"compliance_group_claim" => ""}, stored_compliance_path()},
        else: {%{"compliance_group_claim" => value, "compliance_group_claim_path" => path}, path}

    result =
      Nebu.Admin.OAuthAdminHelpers.save_config_audited(conn, changes,
        action: "compliance_group_claim_changed",
        target_id: "compliance_group_claim",
        metadata: %{"compliance_group_claim" => value, "compliance_group_claim_path" => meta_path},
        label: "compliance claim",
        form: :compliance_claim
      )

    case result do
      {:ok, :audited} ->
        conn
        |> Nebu.Admin.Auth.consume_reauth()
        |> put_flash(:compliance_info, if(value == "", do: "Compliance login disabled.", else: "Compliance claim saved."))
        |> redirect(to: @page)

      {:error, :audit} ->
        conn
        |> put_flash(:compliance_error, Nebu.Admin.OAuthAdminHelpers.audit_refused_flash("Compliance claim"))
        |> render_compliance_form(path, value, %{}, false)

      _ ->
        conn
        |> put_flash(:compliance_error, "Could not save (database unavailable).")
        |> render_compliance_form(path, value, %{}, false)
    end
  end

  # `{field, message, sign_in_link?}` of the first refusal, `nil` = save. An empty value is the way to disable (no path needed).
  defp compliance_refusal(conn, path, value) do
    cond do
      value == "" ->
        nil

      not valid_path?(path) ->
        {"compliance_group_claim_path",
         "Not saved. The claim path must be a dot-path of non-empty segments (for example groups or realm_access.roles), at most #{@path_max_length} characters.", false}

      String.length(value) > @value_max_length or not String.printable?(value) ->
        {"compliance_group_claim", "Not saved. The value must be printable text of at most #{@value_max_length} characters.", false}

      universal_value?(value) ->
        {"compliance_group_claim", "Not saved. This value occurs in every sign-in token, it would make every user a compliance officer.", false}

      equals_admin_pair?(path, value) ->
        {"compliance_group_claim", "Not saved. This is the admin claim. The compliance claim must differ from it: a user who satisfies both is refused at sign-in.", false}

      true ->
        case Nebu.Admin.Auth.reauth_tree_check(conn, value) do
          :not_in_token -> nil
          reason -> compliance_own_token_refusal(reason)
        end
    end
  end

  defp compliance_own_token_refusal(reason) do
    # value-free: the reason only
    Logger.info("admin: compliance claim save refused (#{reason})")

    case reason do
      :ok ->
        {"compliance_group_claim",
         "Not saved. Your own sign-in token holds this value. If it were saved you would satisfy both the admin and the compliance claim, and a user who satisfies both is refused at sign-in.",
         false}

      :undecidable ->
        {"compliance_group_claim",
         "Not saved. Your sign-in token has more than 32 distinct values, so this value cannot be checked against it here, and we cannot rule out that it would lock you out. " <>
           "Ask the person who runs the server.", false}

      :unknown ->
        {"compliance_group_claim", "Not saved. This value could not be verified: your fresh sign-in did not record which values your token holds. Sign in again and enter the values once more.", true}
    end
  end

  defp valid_path?(path) do
    path != "" and String.length(path) <= @path_max_length and String.printable?(path) and
      Enum.all?(String.split(path, "."), &(&1 != "" and String.trim(&1) == &1))
  end

  defp equals_admin_pair?(path, value) do
    Nebu.Admin.Auth.configured_admin_claim_path() == path and value == current_value()
  end

  # the admin claim value equals the stored compliance pair at the admin's claim path
  defp equals_compliance_pair?(value) do
    case {Nebu.Admin.Auth.configured_compliance_claim(), Nebu.Admin.Auth.configured_admin_claim_path()} do
      {{path, ^value}, path} -> true
      _ -> false
    end
  end

  defp stored_compliance_path do
    case Nebu.Admin.Auth.configured_compliance_claim() do
      {path, _value} -> path
      nil -> ""
    end
  end

  defp render_compliance_form(conn, path, value, errors, sign_in_link?) do
    conn
    |> assign(:value, current_value())
    |> assign(:error, nil)
    |> assign(:claim_path, Nebu.Admin.Auth.configured_admin_claim_path())
    |> assign(:inline_reauth_link, false)
    |> assign_compliance(path, value, errors)
    |> assign(:compliance_reauth_link, sign_in_link?)
    |> Nebu.Admin.OAuthAdminHelpers.assign_reauth(@page)
    |> assign(:page_title, "Role Mapping")
    |> assign(:active_nav, "role-mapping")
    |> assign(:bootstrap_completed, Nebu.Admin.Auth.bootstrap_completed?())
    |> put_layout(html: {Nebu.Admin.Layouts, :live})
    |> put_status(200)
    |> render(:index)
  end

  # the assigns of the compliance form: the stored state (`enabled` pair or disabled) and the field values / inline errors of a refused post
  defp assign_compliance(conn, path, value, errors) do
    stored = Nebu.Admin.Auth.configured_compliance_claim()

    conn
    |> assign(:compliance, stored)
    |> assign(:compliance_path, path || (stored && elem(stored, 0)) || Nebu.Admin.Auth.configured_admin_claim_path() || "")
    |> assign(:compliance_value, value || (stored && elem(stored, 1)) || "")
    |> assign(:compliance_errors, errors)
    |> assign(:compliance_reauth_link, false)
  end

  defp current_value do
    case Process.whereis(Nebu.Repo) && Nebu.Admin.DB.get_server_config() do
      {:ok, cfg} -> Map.get(cfg, @key) || @default
      _ -> @default
    end
  end
end
