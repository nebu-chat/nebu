defmodule Nebu.Admin.SecretsControllerTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-admin-ui` (epic `secrets-module`, ADR-033 section 4):
  the POST that sets a new secret version, `POST /admin/secrets/:name` (`Nebu.Admin.SecretsController.put/2`).

  Story: docs/stories/secrets-module/03-secrets-admin-ui.md

    * AC2  - an `admin` sets a value: new version + fingerprint are reported, validation errors name the
             RULE (size / type / empty), never the value; unregistered names are rejected
    * AC3  - a DIRECT POST against an ENV-authoritative secret is rejected server-side with the reason
             "set by environment - read-only" (nothing written, the rejection is audited by `Nebu.Secrets`);
             with `SECRETS_ALLOW_ENV_OVERWRITE=true` the same POST is accepted
    * AC5  - role enforcement in the HANDLER: `compliance` and any other role get `403`, an
             unauthenticated request is redirected to the login; nothing is written in either case
    * AC7  - CSRF: a POST without the token is rejected (the bypass of the other admin tests is OFF here),
             one with the token of the page's form is accepted
    * AC9  - the submitted value never appears in the flash, the response body, the audit metadata,
             the log output (Phoenix's debug parameter log) or the `filter_parameters` config

  Contract (see `secrets_live_test.exs` for the page): form field `secret[value]`, the response is a
  redirect to `/admin/secrets` carrying a flash, or a re-render of the page; both are accepted here, the
  tests read the flash plus the body (`outcome_text/1`). The audit actor is the session's
  `matrix_user_id`.

  Needs `make test-integration` (live Nebu.Repo, NEBU_DB_URL); excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Nebu.Secrets.TestSupport
  import ExUnit.CaptureLog

  alias Nebu.Secrets

  @endpoint Nebu.Admin.Endpoint
  @skb String.duplicate("nebu-secrets-controller-key", 3)

  @plain "test.alpha.plain_key"
  @small "test.beta.small"
  @pem "test.alpha.cert_pem"
  @env_name "test.beta.ui_env"

  setup do
    ensure_repo!()
    isolate!()
    Nebu.Release.migrate()
    Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})

    saved_bypass = Application.fetch_env(:nebu_http, :admin_csrf_bypass)
    Application.put_env(:nebu_http, :admin_csrf_bypass, true)

    on_exit(fn ->
      case saved_bypass do
        {:ok, v} -> Application.put_env(:nebu_http, :admin_csrf_bypass, v)
        :error -> Application.delete_env(:nebu_http, :admin_csrf_bypass)
      end
    end)

    config!(stores: [db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
    :ok
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp user_for(:admin), do: %{"admin" => true, "role" => "admin", "sub" => "sub-admin", "matrix_user_id" => "@admin:test.local"}

  defp user_for(:compliance),
    do: %{"admin" => false, "role" => "compliance", "sub" => "sub-auditor", "matrix_user_id" => "@auditor:test.local"}

  defp user_for(:other), do: %{"admin" => false, "role" => "user", "sub" => "sub-user", "matrix_user_id" => "@user:test.local"}

  defp with_session(conn, role) do
    conn = %{conn | secret_key_base: @skb} |> Nebu.Admin.Endpoint.admin_session([]) |> Plug.Conn.fetch_session()
    if role == :none, do: conn, else: Plug.Conn.put_session(conn, "current_user", user_for(role))
  end

  # the strict fetch metadata headers of a user-clicked top-level form submit: every admin form post needs them (click gate, story admin-forms-gate-sweep)
  @click_headers [{"sec-fetch-site", "same-origin"}, {"sec-fetch-mode", "navigate"}, {"sec-fetch-dest", "document"}, {"sec-fetch-user", "?1"}]

  defp post_conn(path, params), do: Plug.Test.conn(:post, path, params) |> put_click_headers()

  defp put_click_headers(conn), do: Enum.reduce(@click_headers, conn, fn {k, v}, acc -> Plug.Conn.put_req_header(acc, k, v) end)

  defp post_set(name, value, role) do
    params = %{"secret" => %{"value" => value}}

    post_conn("/admin/secrets/#{name}", params)
    |> with_session(role)
    |> @endpoint.call(@endpoint.init([]))
  end

  # flash (set before the redirect) + body: the reason / confirmation may be either
  #
  # Phoenix empties `conn.private[:phoenix_flash]` once the response is sent; for a redirect the flash is stored in the SESSION
  # ("phoenix_flash", the same way the other admin tests read it), which is what the page after the redirect reads.
  defp outcome_text(conn) do
    flash = Map.merge(conn.private[:phoenix_flash] || %{}, session_flash(conn))
    inspect(flash, limit: :infinity) <> " " <> if(is_binary(conn.resp_body), do: conn.resp_body, else: "")
  end

  defp session_flash(conn) do
    case conn.private[:plug_session] do
      %{"phoenix_flash" => %{} = flash} -> flash
      _ -> %{}
    end
  end

  defp count_audit(action, name), do: length(audit_db_rows(action, name))
  defp version_count(name), do: length(versions(name))

  defp call_or_error(conn) do
    @endpoint.call(conn, @endpoint.init([]))
  rescue
    error -> {:raised, error}
  end

  defp csrf_reason({:raised, %Plug.Conn.WrapperError{reason: reason}}), do: reason
  defp csrf_reason({:raised, error}), do: error
  defp csrf_reason(%Plug.Conn{} = conn), do: {:status, conn.status}

  defp assert_no_route_or_status(result, statuses) do
    case result do
      {:raised, error} ->
        reason = if match?(%Plug.Conn.WrapperError{}, error), do: error.reason, else: error
        assert %Phoenix.Router.NoRouteError{} = reason

      %Plug.Conn{status: status} ->
        assert status in statuses
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC2: set
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC2: an admin sets a new version" do
    test "creates version n+1, activates it, stores the fingerprint and reports version + fingerprint" do
      before_max = max_version(@plain)
      value = unique_value("set")

      conn = post_set(@plain, value, :admin)

      assert conn.status in [200, 302, 303]
      new_version = before_max + 1
      assert max_version(@plain) == new_version
      assert active_version(@plain) == new_version

      row = version_row(@plain, new_version)
      assert row.fingerprint == fingerprint(value)
      assert row.created_by == "@admin:test.local"

      # the stored version decrypts to the submitted value (through the public API)
      assert {:ok, secret} = Secrets.fetch(@plain)
      assert Nebu.Secrets.Secret.expose(secret) == value

      text = outcome_text(conn)
      assert text =~ ~r/(version|v)\s*#?#{new_version}\b/i
      assert text =~ fingerprint(value)
    end

    test "a successful set is audited with name + version + fingerprint, never the value" do
      before_audit = count_audit("secret_put", @plain)
      value = unique_value("auditset")

      post_set(@plain, value, :admin)

      assert [row] = Enum.drop(audit_db_rows("secret_put", @plain), before_audit)
      assert row.actor_user_id == "@admin:test.local"
      assert meta(row.metadata, :fingerprint) == fingerprint(value)
      refute contains?(row, value)
    end

    test "NEGATIVE: a value above the secret's max size is refused, the rule is named, the value is not echoed" do
      before_count = version_count(@small)
      # test.beta.small allows 16 bytes
      value = "too-large-" <> unique_value("size")

      conn = post_set(@small, value, :admin)

      assert version_count(@small) == before_count
      text = outcome_text(conn)
      assert text =~ ~r/too large|too long|size|bytes|exceed|limit/i
      refute text =~ value
    end

    test "NEGATIVE: a PEM secret refuses a value that is not PEM, the rule is named, the value is not echoed" do
      before_count = version_count(@pem)
      value = "definitely-not-a-pem-" <> unique_value("pem")

      conn = post_set(@pem, value, :admin)

      assert version_count(@pem) == before_count
      text = outcome_text(conn)
      assert text =~ ~r/pem|type|format/i
      refute text =~ value
    end

    test "NEGATIVE: an empty value is refused and nothing is written" do
      before_count = version_count(@plain)

      conn = post_set(@plain, "", :admin)

      assert version_count(@plain) == before_count
      assert outcome_text(conn) =~ ~r/empty|required|blank|must not be/i
    end

    test "NEGATIVE: a missing or malformed secret parameter writes nothing and does not crash" do
      before_count = version_count(@plain)

      for params <- [%{}, %{"secret" => "flat-string-#{System.unique_integer([:positive])}"}, %{"secret" => %{"value" => ["a", "b"]}}] do
        conn =
          post_conn("/admin/secrets/#{@plain}", params)
          |> with_session(:admin)
          |> @endpoint.call(@endpoint.init([]))

        assert conn.status in [200, 302, 303, 400, 422]
      end

      assert version_count(@plain) == before_count
    end

    test "NEGATIVE: an unregistered name is rejected with the handler's reason, nothing is stored or audited" do
      # positive control: a REGISTERED name is accepted by the same route (so a rejection below is the handler's, not a missing route)
      before_max = max_version(@plain)
      control = post_set(@plain, unique_value("control"), :admin)
      assert control.status in [200, 302, 303]
      assert max_version(@plain) == before_max + 1

      value = unique_value("unreg")
      name = "no.such.secret"
      before_audit = count_audit("secret_put", name)

      conn = post_set(name, value, :admin)

      assert conn.status in [200, 302, 303, 400, 404, 422]
      text = outcome_text(conn)
      assert text =~ ~r/not registered|unregistered|unknown|no such/i
      assert %{rows: [[0]]} = sql!("SELECT count(*) FROM secret_versions WHERE name = $1", [name])
      assert count_audit("secret_put", name) == before_audit
      refute text =~ value
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC3: a direct POST against an ENV-authoritative secret
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC3: ENV-authoritative secret, direct POST" do
    setup do
      config!(stores: [env_store(), db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
      env_value = unique_value("envlock")
      set_env!(%{env_var(@env_name) => env_value})
      %{env_value: env_value}
    end

    test "is rejected server-side with the same reason as the UI, nothing is written", %{env_value: env_value} do
      before_count = version_count(@env_name)
      before_audit = count_audit("secret_write_rejected", @env_name)
      value = unique_value("directpost")

      conn = post_set(@env_name, value, :admin)

      assert version_count(@env_name) == before_count
      text = outcome_text(conn)
      assert text =~ ~r/set by environment/i
      assert text =~ ~r/read-only/i
      refute text =~ value
      refute text =~ env_value

      # the rejection is audited by Nebu.Secrets (name + reason, no value)
      assert count_audit("secret_write_rejected", @env_name) == before_audit + 1
    end

    test "with SECRETS_ALLOW_ENV_OVERWRITE=true the same POST is accepted (positive control)" do
      config!(stores: [db_store(), env_store()], allow_env_overwrite: true, allow_read: false, posture: "normal")
      before_max = max_version(@env_name)
      value = unique_value("overwrite")

      conn = post_set(@env_name, value, :admin)

      assert conn.status in [200, 302, 303]
      assert max_version(@env_name) == before_max + 1
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC5: roles, enforced in the handler
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC5: roles on the set POST" do
    test "NEGATIVE: a compliance session cannot set (403), nothing is written" do
      before_count = version_count(@plain)
      value = unique_value("compliance")

      conn = post_set(@plain, value, :compliance)

      assert conn.status == 403
      assert version_count(@plain) == before_count
      refute outcome_text(conn) =~ value
    end

    test "NEGATIVE: any other role gets the standard 403, nothing is written" do
      before_count = version_count(@plain)
      value = unique_value("other")

      conn = post_set(@plain, value, :other)

      assert conn.status == 403
      assert version_count(@plain) == before_count
      refute outcome_text(conn) =~ value
    end

    test "NEGATIVE: an unauthenticated POST is redirected to the login, nothing is written" do
      before_count = version_count(@plain)
      value = unique_value("anon")

      conn = post_set(@plain, value, :none)

      assert conn.status in [302, 303]
      assert [location] = Plug.Conn.get_resp_header(conn, "location")
      assert location =~ "/admin/login"
      assert version_count(@plain) == before_count
    end

    test "NEGATIVE: a \"role\" => \"admin\" session without the admin flag cannot set (same classification as the LiveView hook)" do
      before_count = version_count(@plain)
      value = unique_value("roleonly")

      conn =
        post_conn("/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}})
        |> Map.put(:secret_key_base, @skb)
        |> Nebu.Admin.Endpoint.admin_session([])
        |> Plug.Conn.fetch_session()
        |> Plug.Conn.put_session("current_user", %{"admin" => false, "role" => "admin", "sub" => "sub-ra", "matrix_user_id" => "@ra:test.local"})
        |> @endpoint.call(@endpoint.init([]))

      assert conn.status == 403
      assert version_count(@plain) == before_count
    end

    test "NEGATIVE: a role claim in the request params does not grant anything" do
      before_count = version_count(@plain)
      value = unique_value("paramrole")

      conn =
        post_conn("/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}, "role" => "admin", "admin" => "true"})
        |> with_session(:other)
        |> @endpoint.call(@endpoint.init([]))

      assert conn.status == 403
      assert version_count(@plain) == before_count
    end
  end

  describe "AC7: click gate (strict fetch metadata of a user-clicked form submit)" do
    test "NEGATIVE: a POST WITHOUT the fetch metadata of a user-clicked form submit is refused (403) before anything is written, and does not echo the value" do
      before_count = version_count(@plain)
      value = unique_value("noclick")

      for conn <- [
            # no headers at all (a script, curl, a proxy that strips them)
            Plug.Test.conn(:post, "/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}}),
            # a fetch() (mode cors, empty destination) with otherwise valid-looking headers
            Plug.Test.conn(:post, "/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}})
            |> Plug.Conn.put_req_header("sec-fetch-site", "same-origin")
            |> Plug.Conn.put_req_header("sec-fetch-mode", "cors")
            |> Plug.Conn.put_req_header("sec-fetch-dest", "empty")
          ] do
        refused = conn |> with_session(:admin) |> @endpoint.call(@endpoint.init([]))

        assert refused.status == 403
        assert refused.resp_body =~ ~s(data-error="fetch_metadata")
        refute refused.resp_body =~ value
        refute inspect(refused.resp_headers) =~ value
      end

      assert version_count(@plain) == before_count
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC7: CSRF
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC7: CSRF protection of the set POST (the test bypass is off)" do
    setup do
      Application.put_env(:nebu_http, :admin_csrf_bypass, false)
      :ok
    end

    test "NEGATIVE: a POST without a CSRF token is rejected and nothing is written" do
      before_count = version_count(@plain)
      value = unique_value("nocsrf")

      result =
        post_conn("/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}})
        |> with_session(:admin)
        |> call_or_error()

      case csrf_reason(result) do
        %Plug.CSRFProtection.InvalidCSRFTokenError{} -> :ok
        {:status, 403} -> :ok
        other -> flunk("expected a CSRF rejection, got #{inspect(other)}")
      end

      assert version_count(@plain) == before_count
    end

    test "NEGATIVE: a POST with a forged token is rejected and nothing is written" do
      before_count = version_count(@plain)
      value = unique_value("badcsrf")

      result =
        post_conn("/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}, "_csrf_token" => "forged-token"})
        |> with_session(:admin)
        |> call_or_error()

      case csrf_reason(result) do
        %Plug.CSRFProtection.InvalidCSRFTokenError{} -> :ok
        {:status, 403} -> :ok
        other -> flunk("expected a CSRF rejection, got #{inspect(other)}")
      end

      assert version_count(@plain) == before_count
    end

    test "the token of the page's own form is accepted (positive control)" do
      before_max = max_version(@plain)
      value = unique_value("goodcsrf")

      page = Plug.Test.conn(:get, "/admin/secrets") |> with_session(:admin) |> @endpoint.call(@endpoint.init([]))
      assert page.status == 200

      {:ok, doc} = Floki.parse_document(page.resp_body)

      [token | _] =
        doc
        |> Floki.find(~s(form[action="/admin/secrets/#{@plain}"] input[name="_csrf_token"]))
        |> Floki.attribute("value")

      # the browser sends the session cookie of the page back (it carries current_user + the CSRF secret)
      conn =
        post_conn("/admin/secrets/#{@plain}", %{"secret" => %{"value" => value}, "_csrf_token" => token})
        |> Plug.Test.recycle_cookies(page)
        |> Map.put(:secret_key_base, @skb)
        |> @endpoint.call(@endpoint.init([]))

      assert conn.status in [200, 302, 303]
      assert max_version(@plain) == before_max + 1
    end

    test "NEGATIVE: there is no state-changing GET and no delete route" do
      # positive control: the path IS routed for the POST (an admin POST writes a version)
      # (this describe turns the CSRF test bypass off; the control needs it ON to prove the route, the CSRF rejection itself is tested above)
      Application.put_env(:nebu_http, :admin_csrf_bypass, true)
      before_max = max_version(@plain)
      control = post_set(@plain, unique_value("routed"), :admin)
      Application.put_env(:nebu_http, :admin_csrf_bypass, false)
      assert control.status in [200, 302, 303]
      assert max_version(@plain) == before_max + 1

      before_count = version_count(@plain)
      value = unique_value("getwrite")

      get_result =
        Plug.Test.conn(:get, "/admin/secrets/#{@plain}?secret[value]=#{value}")
        |> with_session(:admin)
        |> call_or_error()

      assert_no_route_or_status(get_result, [404, 405])
      assert version_count(@plain) == before_count

      for method <- [:delete, :put, :patch] do
        result =
          Plug.Test.conn(method, "/admin/secrets/#{@plain}", %{})
          |> with_session(:admin)
          |> call_or_error()

        assert_no_route_or_status(result, [403, 404, 405])
      end

      assert version_count(@plain) == before_count
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC9: no leakage of the submitted value
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC9: the submitted value is nowhere but in the encrypted version" do
    test "not in the response, the flash, the audit rows, the log output or the plaintext column" do
      value = unique_value("noleak")
      before_max = max_version(@plain)

      {conn, log} = with_log([level: :debug], fn -> post_set(@plain, value, :admin) end)

      # positive path first: the request really was handled by the secrets handler and wrote a version
      assert conn.status in [200, 302, 303]
      new_version = before_max + 1
      assert max_version(@plain) == new_version
      row = version_row(@plain, new_version)
      assert row.fingerprint == fingerprint(value)
      text = outcome_text(conn)
      assert text =~ ~r/(version|v)\s*#?#{new_version}\b/i
      assert text =~ fingerprint(value)

      # the log capture is live: Phoenix's debug line names the handler
      assert log =~ "SecretsController"

      refute text =~ value
      refute inspect(conn.resp_headers) =~ value
      refute log =~ value
      refute contains?(row, value)
      refute contains?(audit_db_rows("secret_put", @plain), value)
    end

    test "not in the log output of a REFUSED set either (size / env-locked / role)" do
      config!(stores: [env_store(), db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
      env_value = unique_value("logenv")
      set_env!(%{env_var(@env_name) => env_value})

      small_value = "refused-size-" <> unique_value("logsize")
      role_value = unique_value("logrole")
      env_post_value = unique_value("logenvpost")
      before_small = version_count(@small)
      before_plain = version_count(@plain)
      before_env = version_count(@env_name)

      {{small, role, env}, log} =
        with_log([level: :debug], fn ->
          {post_set(@small, small_value, :admin), post_set(@plain, role_value, :compliance), post_set(@env_name, env_post_value, :admin)}
        end)

      # each request was REFUSED by the handler, for its own reason
      assert version_count(@small) == before_small
      assert outcome_text(small) =~ ~r/too large|too long|size|bytes|exceed|limit/i
      assert role.status == 403
      assert version_count(@plain) == before_plain
      assert version_count(@env_name) == before_env
      assert outcome_text(env) =~ ~r/set by environment/i

      # the log capture is live: the handler's debug lines are in it
      assert log =~ "SecretsController"

      for secret <- [small_value, role_value, env_post_value, env_value] do
        refute log =~ secret
      end
    end

    test "config :phoenix, filter_parameters masks the set form's parameters" do
      filter = Application.get_env(:phoenix, :filter_parameters, [])
      canary = "canary-value-zq99-secrets-ui"

      for params <- [
            %{"secret" => %{"value" => canary}},
            %{"value" => canary},
            %{"secret_value" => canary}
          ] do
        masked = Phoenix.Logger.filter_values(params, filter)

        refute inspect(masked) =~ canary,
               "config :phoenix, filter_parameters (server/config/config.exs) must mask the secrets form parameter: #{inspect(params)} -> #{inspect(masked)}"
      end
    end

    test "the existing masked keys stay masked" do
      filter = Application.get_env(:phoenix, :filter_parameters, [])

      for name <- ["password", "_csrf_token"] do
        assert Phoenix.Logger.filter_values(%{name => "canary-value-zq99"}, filter)[name] == "[FILTERED]"
      end
    end
  end
end
