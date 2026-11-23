defmodule Nebu.Oauth.OauthModulesAadBindingTest do
  @moduledoc """
  ATDD for story `oauth-modules-aad-binding` (REQ-2026-001) - Bind the OAuth broker SecretBox blobs to their row via AAD
  (`docs/stories/secrets-module/06-oauth-modules-aad-binding.md`, ADR-033 section 7).

  One scenario = one or more tests, tagged `@tag ac: "<scenario-slug>"`. Red until the story is implemented.

  Everything here is DB-free (the unit run has no `Nebu.Repo`):

    * Signing keys: `Nebu.OAuth.SigningKeyStore` is driven through its `:nebu_http, :oauth_repo` seam with a tiny
      in-memory "table" (a map shaped like an Ecto adapter meta whose `sql` module answers the two statements of the
      load / lazy-generation path). Failure messages never print a key (only atoms and booleans).
    * Session refresh tokens: `Nebu.Matrix.HttpPublic.revalidate_with_idp/1` with the existing
      `:matrix_oidc_refresh_override` seam, and `HttpPublic.encrypt_session_rt/3` (the one session-AAD writer).
    * Call sites that need a database or an HTTP exchange (authorize callback, account-management flow, consent / code
      copy, `OAuthSessionStore.insert_replacing_device/1`, `OAuthSession` rotation) are pinned by source checks of the
      AAD domain strings and by the AC1 scan, exactly like the neighbouring `*_static_test.exs` files; their DB
      behaviour belongs to the integration run of the dev story.

  Location AAD (normative, from the story):

      oauth_signing_keys.private_jwk_enc              [kid]
      oauth_authz_requests.idp_code_verifier_enc      [state_hash]
      oauth_account_login_requests.idp_verifier_enc   [state_hash]
      oauth.idp_refresh_token.pending                 [user_id, device_id, client_id]   (consent row + code row)
      matrix_sessions.oidc_refresh_token              [user_id, device_id]              (the HttpPublic domain)

  `async: false`: mutates Application env, System env and the Logger level; everything is restored in `on_exit`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Nebu.Matrix.HttpPublic
  alias Nebu.OAuth.SigningKeyStore
  alias Nebu.Secrets.TestSupport
  alias Nebu.Web.SecretBox

  @lib Path.expand("../../../lib", __DIR__)
  @root Path.expand("../../../..", __DIR__)

  @sk_domain "oauth_signing_keys.private_jwk_enc"
  @authz_domain "oauth_authz_requests.idp_code_verifier_enc"
  @account_domain "oauth_account_login_requests.idp_verifier_enc"
  @pending_domain "oauth.idp_refresh_token.pending"
  @session_domain "matrix_sessions.oidc_refresh_token"

  @user "@u1:test.local"
  @device "DEVICE1"
  @client "client-c1"

  # ── in-memory "oauth_signing_keys" table behind the :oauth_repo seam ───────────────────────────────

  defmodule FakeSql do
    @moduledoc "Answers the SELECT of the active key and the lazy-generation INSERT of `SigningKeyStore`. Test-private."

    def query(table, sql, params, _opts) when is_pid(table) do
      cond do
        String.starts_with?(sql, "SELECT kid, public_jwk, private_jwk_enc FROM oauth_signing_keys") ->
          rows = Agent.get(table, & &1)
          {:ok, %{rows: rows, num_rows: length(rows), columns: nil}}

        String.starts_with?(String.trim(sql), "INSERT INTO oauth_signing_keys") ->
          [kid, public_json, enc | _] = params
          Agent.update(table, fn rows -> rows ++ [[kid, Jason.decode!(public_json), enc]] end)
          {:ok, %{rows: [], num_rows: 1, columns: nil}}

        true ->
          {:error, :unexpected_sql_in_fake_table}
      end
    end
  end

  setup do
    TestSupport.isolate!()

    saved_prev = System.get_env("NEBU_INTERNAL_SECRET_PREVIOUS")
    saved_repo = Application.fetch_env(:nebu_http, :oauth_repo)
    test_pid = self()

    # IdP leg of `HttpPublic.revalidate_with_idp/1`: reports the redeemed plaintext to the test process.
    Application.put_env(:nebu_http, :matrix_oidc_refresh_override, fn rt ->
      send(test_pid, {:exchanged, rt})
      {:ok, %{"sub" => "u1", "exp" => System.system_time(:second) + 3600}, nil}
    end)

    {:ok, table} = Agent.start_link(fn -> [] end)

    Application.put_env(:nebu_http, :oauth_repo, %{
      pid: table,
      telemetry: {__MODULE__, false, [:nebu, :fake, :query]},
      sql: FakeSql,
      opts: [],
      log_stacktrace_mfa: nil
    })

    on_exit(fn ->
      Application.delete_env(:nebu_http, :matrix_oidc_refresh_override)

      case saved_repo do
        {:ok, v} -> Application.put_env(:nebu_http, :oauth_repo, v)
        :error -> Application.delete_env(:nebu_http, :oauth_repo)
      end

      case saved_prev do
        nil -> System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
        v -> System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", v)
      end
    end)

    {:ok, table: table}
  end

  # ── helpers (never print key material or tokens) ───────────────────────────────────────────────────

  defp aad(domain, parts), do: SecretBox.aad_for(domain, parts)

  defp new_key do
    jwk = JOSE.JWK.generate_key({:ec, "P-256"})
    {_, pub} = JOSE.JWK.to_public_map(jwk)
    {_, priv} = JOSE.JWK.to_map(jwk)
    %{kid: JOSE.JWK.thumbprint(jwk), pub: pub, priv_json: Jason.encode!(priv), d: priv["d"]}
  end

  defp put_row(table, kid, pub, enc), do: Agent.update(table, fn _ -> [[kid, pub, enc]] end)

  defp ensure, do: SigningKeyStore.ensure_active_key()

  # Never inspects a success value (it would carry the key).
  defp loaded_kid(result) do
    case result do
      {:ok, %{kid: kid, jwk: %JOSE.JWK{}}} -> kid
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> :unexpected
    end
  end

  defp ok?({:ok, _}), do: true
  defp ok?(_), do: false

  defp source(rel), do: File.read!(Path.join(@lib, rel))

  defp strip_comments(text),
    do: text |> String.split("\n") |> Enum.reject(&String.match?(&1, ~r/^\s*#/)) |> Enum.join("\n")

  defp sess(blob, user \\ @user, device \\ @device),
    do: %{user_id: user, device_id: device, oidc_refresh_token: blob}

  # `revalidate_with_idp/1` may fail AFTER the IdP exchange (no database in the unit run): only what happens
  # BEFORE it (the decrypt and the exchange) is asserted.
  defp revalidate(session) do
    HttpPublic.revalidate_with_idp(session)
  rescue
    e -> {:crashed_after_decrypt, e.__struct__}
  catch
    kind, _ -> {:crashed_after_decrypt, kind}
  end

  # ── Scenario: Signing key JWK is bound to its kid ──────────────────────────────────────────────────
  #   Given an OAuth signing key row with kid "K1" whose private_jwk_enc is encrypted under aad_for("oauth_signing_keys.private_jwk_enc", ["K1"])
  #   When the blob is copied onto the row of kid "K2" and the signing key store loads kid "K2"
  #   Then the load fails closed with today's failed-decrypt handling (no key loaded, no 500, no JWK in logs or error terms), kid "K1" still loads, and a SecretBox.rewrap of K1 to a new keyring key keeps its blob bound to kid "K1"
  @tag ac: "signing-key-jwk-is-bound-to-its-kid"
  test "Scenario: Signing key JWK is bound to its kid", %{table: table} do
    k1 = new_key()
    k2 = new_key()
    blob1 = SecretBox.encrypt(k1.priv_json, aad: aad(@sk_domain, [k1.kid]))

    # (a) the literal copy: K1's blob on the row of K2 (K2's public key stored there)
    # (b) the AAD-only copy: K2's OWN private key, sealed under K1's binding. Thumbprint and public part would
    #     both match, so ONLY the associated data can reject it.
    copied_literal = blob1
    copied_own_key = SecretBox.encrypt(k2.priv_json, aad: aad(@sk_domain, [k1.kid]))

    log =
      capture_log(fn ->
        put_row(table, k1.kid, k1.pub, blob1)
        assert loaded_kid(ensure()) == k1.kid, "kid K1 must load from a blob bound to aad_for(domain, [K1])"

        for copied <- [copied_literal, copied_own_key] do
          put_row(table, k2.kid, k2.pub, copied)

          assert loaded_kid(ensure()) == {:error, :key_unavailable},
                 "a blob bound to K1 copied onto the row of K2 must fail closed with the failed-decrypt result"
        end

        # K1 still loads after the failed attempts (nothing was poisoned / cached for K2)
        put_row(table, k1.kid, k1.pub, blob1)
        assert loaded_kid(ensure()) == k1.kid
      end)

    for secret <- [k1.d, k2.d, k1.priv_json, k2.priv_json, blob1, copied_own_key] do
      refute log =~ secret, "no JWK material, blob or private member may reach the log"
    end
  end

  @tag ac: "signing-key-jwk-is-bound-to-its-kid"
  test "Scenario: Signing key JWK is bound to its kid (a lazily generated key is sealed under aad_for(domain, [kid]))",
       %{table: table} do
    assert is_binary(loaded_kid(ensure())), "an empty table must lazily generate and load an active key"

    assert [[kid, _pub, enc]] = Agent.get(table, & &1)

    assert ok?(SecretBox.decrypt(enc, aad: aad(@sk_domain, [kid]))),
           "the generated private JWK must be encrypted under aad_for(#{@sk_domain}, [kid])"

    refute ok?(SecretBox.decrypt(enc)), "a no-AAD blob is only the legacy READ form, never what is written"
    refute ok?(SecretBox.decrypt(enc, aad: aad(@sk_domain, ["another-kid"])))
    refute ok?(SecretBox.decrypt(enc, aad: aad(@authz_domain, [kid])))
  end

  @tag ac: "signing-key-jwk-is-bound-to-its-kid"
  test "Scenario: Signing key JWK is bound to its kid (a rewrap to a new keyring key keeps the blob bound to K1)",
       %{table: table} do
    k1 = new_key()
    k2 = new_key()
    blob1 = SecretBox.encrypt(k1.priv_json, aad: aad(@sk_domain, [k1.kid]))

    # root-secret rotation: a NEW current key, the old one in the PREVIOUS list
    Application.put_env(:nebu_http, :admin_secret_at_rest, "rotated-root-secret-for-oauth-aad-binding-0123456789")
    System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", TestSupport.root_secret())

    assert {:ok, rewrapped} = SecretBox.rewrap(blob1, aad: aad(@sk_domain, [k1.kid]))
    refute rewrapped == blob1, "the rewrapped blob is sealed under the new current keyring key"
    assert ok?(SecretBox.decrypt(rewrapped, aad: aad(@sk_domain, [k1.kid])))
    refute ok?(SecretBox.decrypt(rewrapped, aad: aad(@sk_domain, [k2.kid]))), "still bound to K1 after the rewrap"
    refute ok?(SecretBox.decrypt(rewrapped)), "the rewrap must not strip the binding"

    # and the store loads K1 from the rewrapped blob but still refuses it on the row of K2
    put_row(table, k1.kid, k1.pub, rewrapped)
    assert loaded_kid(ensure()) == k1.kid

    put_row(table, k2.kid, k2.pub, rewrapped)
    assert loaded_kid(ensure()) == {:error, :key_unavailable}
  end

  # ── Scenario: Authorization request and account-management verifiers are bound to their row ────────
  #   Given an authorization request with state_hash "R1" whose idp_code_verifier_enc is encrypted under aad_for("oauth_authz_requests.idp_code_verifier_enc", ["R1"]) and an account login request with state_hash "A1" in oauth_account_login_requests whose idp_verifier_enc is encrypted under aad_for("oauth_account_login_requests.idp_verifier_enc", ["A1"])
  #   When the callback and the account-management flow decrypt the verifiers and a copy of either blob is placed on request "R2" or account row "A2"
  #   Then "R1" and "A1" decrypt, the copies fail closed (no verifier in logs or error terms), and the change keeps the SQL inline in the handler (ADR-018) and calls only the public API of the owning domain (ADR-020)
  @tag ac: "authorization-request-and-account-management-verifiers-are-bound-to"
  test "Scenario: Authorization request and account-management verifiers are bound to their row" do
    authz_verifier = "pkce-verifier-authz-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    account_verifier = "pkce-verifier-account-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    r1 = SecretBox.encrypt(authz_verifier, aad: aad(@authz_domain, ["R1"]))
    a1 = SecretBox.encrypt(account_verifier, aad: aad(@account_domain, ["A1"]))

    log =
      capture_log(fn ->
        assert {:ok, ^authz_verifier} = SecretBox.decrypt(r1, aad: aad(@authz_domain, ["R1"]))
        assert {:ok, ^account_verifier} = SecretBox.decrypt(a1, aad: aad(@account_domain, ["A1"]))

        # a copy placed on another request / account row, or on the other table, fails closed
        assert {:error, :decrypt_failed} = SecretBox.decrypt(r1, aad: aad(@authz_domain, ["R2"]))
        assert {:error, :decrypt_failed} = SecretBox.decrypt(a1, aad: aad(@account_domain, ["A2"]))
        assert {:error, :decrypt_failed} = SecretBox.decrypt(r1, aad: aad(@account_domain, ["R1"]))
        assert {:error, :decrypt_failed} = SecretBox.decrypt(a1, aad: aad(@authz_domain, ["A1"]))
        assert {:error, :decrypt_failed} = SecretBox.decrypt(r1)
      end)

    refute log =~ authz_verifier
    refute log =~ account_verifier

    # The call sites bind the verifier: encrypted at authorize / account start under the state_hash, decrypted
    # under the state_hash of the row they just loaded (never the no-AAD form).
    authorize = source("nebu/oauth/authorize.ex")
    account = source("nebu/oauth/account.ex")

    assert authorize =~ @authz_domain,
           "authorize.ex must bind idp_code_verifier_enc to aad_for(#{inspect(@authz_domain)}, [state_hash])"

    assert account =~ @account_domain,
           "account.ex must bind idp_verifier_enc to aad_for(#{inspect(@account_domain)}, [state_hash])"

    for {name, text} <- [{"authorize.ex", authorize}, {"account.ex", account}] do
      refute strip_comments(text) =~ ~r/SecretBox\.(encrypt|decrypt)\(\s*(plaintext|blob)\s*\)/,
             "#{name} still calls SecretBox without AAD"
    end

    # ADR-018 (SQL inline) and ADR-020 (public API of the owning domain): no new repository / service module for
    # the OAuth secrets, and no reach into another domain's internals from the two flows.
    helper_files =
      @lib
      |> Path.join("nebu/oauth/**/*.ex")
      |> Path.wildcard()
      |> Enum.filter(&(Path.basename(&1) =~ ~r/(queries|repository|secret_?store|aad)/i))

    assert helper_files == [], "ADR-018: no separate query/repository/aad module for the OAuth blobs"

    for {name, text} <- [{"authorize.ex", authorize}, {"account.ex", account}] do
      refute strip_comments(text) =~ ~r/Nebu\.Matrix\.(Session|Room|Compliance)\./,
             "#{name} must reach Matrix only through the Nebu.Matrix facade (ADR-020)"
    end
  end

  # ── Scenario: IdP refresh token is bound while it travels and re-encrypted under the session AAD at the move ──
  #   Given the authorize callback of user "U1" on device "D1" for client "C1" has encrypted the IdP refresh token (`oauth_consent_requests.idp_rt_enc`, then `oauth_codes.idp_rt_enc`, the same ciphertext is copied between those rows) under a stable AAD of its pre-session hops, aad_for("oauth.idp_refresh_token.pending", ["U1", "D1", "C1"]), ...
  #   When the code is exchanged and `Nebu.Matrix.oauth_issue_session` (...) writes the token, it decrypts it under the pending AAD and re-encrypts it in the same transaction under aad_for(<the domain string HttpPublic already uses ...>, ["U1", "D1"])
  #   Then a pending blob copied to a consent or code row of another user, device or client fails closed (...), the session row holds only the session-bound ciphertext, and a session blob copied to another user or device fails closed
  @tag ac: "idp-refresh-token-is-bound-while-it-travels-and-re-encrypted-under"
  test "Scenario: IdP refresh token is bound while it travels and re-encrypted under the session AAD at the move" do
    idp_rt = "idp-refresh-token-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    pending_aad = aad(@pending_domain, [@user, @device, @client])
    pending = SecretBox.encrypt(idp_rt, aad: pending_aad)

    log =
      capture_log(fn ->
        # the pending blob opens only for its own (user, device, client)
        assert {:ok, ^idp_rt} = SecretBox.decrypt(pending, aad: pending_aad)

        for other <- [
              aad(@pending_domain, ["@u2:test.local", @device, @client]),
              aad(@pending_domain, [@user, "DEVICE2", @client]),
              aad(@pending_domain, [@user, @device, "client-c2"]),
              aad(@session_domain, [@user, @device])
            ] do
          assert {:error, :decrypt_failed} = SecretBox.decrypt(pending, aad: other)
        end

        assert {:error, :decrypt_failed} = SecretBox.decrypt(pending)

        # the move: pending AAD -> session AAD (the shared HttpPublic writer), same plaintext
        session_blob = HttpPublic.encrypt_session_rt(idp_rt, @user, @device)
        refute session_blob == pending

        # the session row's blob is redeemed by the existing read path ...
        _ = revalidate(sess(session_blob))
        assert_received {:exchanged, ^idp_rt}

        # ... and a copy on another user or device fails closed (confirmed, never a 500)
        assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(session_blob, "@u2:test.local", @device))
        assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(session_blob, @user, "DEVICE2"))
        refute_received {:exchanged, _}

        # a pending blob that was never re-encrypted must not be accepted as a session blob
        assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(pending))
        refute_received {:exchanged, _}
      end)

    refute log =~ idp_rt
    refute log =~ pending

    # the callback is the writer of the pending ciphertext: it must bind it to (user_id, device_id, client_id)
    assert strip_comments(source("nebu/oauth/authorize.ex")) =~ @pending_domain,
           "authorize.ex must encrypt the IdP refresh token under the pending AAD"
  end

  @tag ac: "idp-refresh-token-is-bound-while-it-travels-and-re-encrypted-under"
  test "Scenario: IdP refresh token is bound while it travels (the callback encrypts under the pending AAD, consent and code rows only copy it)" do
    authorize = strip_comments(source("nebu/oauth/authorize.ex"))

    assert authorize =~ @pending_domain,
           "authorize.ex must encrypt the IdP refresh token under aad_for(#{inspect(@pending_domain)}, [user_id, device_id, client_id])"

    # the ciphertext is copied between consent row and code row, never re-encrypted or decrypted there
    for rel <- ~w(nebu/oauth/consent.ex nebu/oauth/consent_store.ex nebu/oauth/code_store.ex nebu/oauth/token.ex) do
      refute strip_comments(source(rel)) =~ ~r/SecretBox\./,
             "#{rel} must only copy the pending ciphertext (the same bytes), not touch SecretBox"
    end
  end

  @tag ac: "idp-refresh-token-is-bound-while-it-travels-and-re-encrypted-under"
  test "Scenario: IdP refresh token is re-encrypted under the session AAD in the same transaction as the matrix_sessions INSERT" do
    store = strip_comments(source("nebu/matrix/session/oauth_session_store.ex"))
    session = strip_comments(source("nebu/matrix/oauth_session.ex"))
    # the move happens where `oauth_issue_session` writes the token: the store's transaction (or its direct caller)
    mover = store <> "\n" <> session

    assert mover =~ @pending_domain,
           "the code exchange (Nebu.Matrix.oauth_issue_session) must decrypt the token under the pending AAD"

    assert mover =~ ~r/#{Regex.escape(@session_domain)}|encrypt_session_rt/,
           "... and re-encrypt it under the session AAD (the HttpPublic domain string #{inspect(@session_domain)})"

    # the session-AAD domain is NOT redefined with a different spelling: HttpPublic stays the one source of it
    assert source("nebu/matrix/http_public.ex") =~ ~s(@session_rt_domain "#{@session_domain}")

    # the decrypt of the pending blob is inside the transaction body of insert_replacing_device/1
    [_, tx_body] = String.split(store, "def insert_replacing_device(attrs) do", parts: 2)
    [tx_body | _] = String.split(tx_body, ~r/\n  (@doc|def) /, parts: 2)

    assert tx_body =~ ~r/SecretBox|encrypt_session_rt|rewrap/,
           "the re-encryption must happen inside the insert transaction, not before it"
  end

  # ── Scenario: Session refresh-token rotation is bound to user and device ────────────────────────────
  #   Given an OAuth session is a `matrix_sessions` row with auth_api 'oauth' ... for user "U1" and device "D1" whose oidc_refresh_token is bound to aad_for(<the HttpPublic domain>, ["U1", "D1"])
  #   When `Nebu.Matrix.OAuthSession` rotation (`rotate_loop`, `encrypt/1`) writes the new refresh token and `HttpPublic.revalidate_with_idp` reads it back, and a copy of the blob is placed on user "U2" or device "D2"
  #   Then the rotation writes under the same AAD as the HttpPublic path, the read succeeds, the copy fails closed as a failed refresh under the unchanged confirmed-failure rules (never a 500), and the HttpPublic legacy_decrypt_session_rt window is recorded in follow-ups, ADR-033 section 7 and the CHANGELOG with a removal condition but not removed in this story
  @tag ac: "session-refresh-token-rotation-is-bound-to-user-and-device"
  test "Scenario: Session refresh-token rotation is bound to user and device" do
    rotated = "rotated-idp-rt-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    # what the HttpPublic path writes is what `OAuthSession` rotation must write too: same domain, [user_id, device_id]
    blob = HttpPublic.encrypt_session_rt(rotated, @user, @device)
    assert {:ok, ^rotated} = SecretBox.decrypt(blob, aad: aad(@session_domain, [@user, @device]))

    # read succeeds ...
    _ = revalidate(sess(blob))
    assert_received {:exchanged, ^rotated}

    # ... and a copy on user U2 / device D2 is a failed refresh under the unchanged confirmed-failure rules
    for {u, d} <- [{"@u2:test.local", @device}, {@user, "DEVICE2"}] do
      assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(blob, u, d))
      refute_received {:exchanged, _}
    end

    refute Nebu.Matrix.Session.RefreshErrors.transient?(:decrypt_failed),
           "an AAD mismatch stays a CONFIRMED (non-transient) failure: 401, never a 503 / 500"

    # THE WRITE SIDE: `Nebu.Matrix.OAuthSession.encrypt/1` must no longer be the no-AAD form
    session = strip_comments(source("nebu/matrix/oauth_session.ex"))

    refute session =~ ~r/SecretBox\.encrypt\(\s*plain\s*\)/,
           "OAuthSession rotation still writes the refresh token without AAD"

    assert session =~ ~r/#{Regex.escape(@session_domain)}|encrypt_session_rt/,
           "OAuthSession rotation must write under the SAME AAD as HttpPublic (domain #{inspect(@session_domain)}, [user_id, device_id])"

    assert session =~ ~r/user_id/ and session =~ ~r/device_id/

    # the legacy read window is NOT removed in this story
    http_public = strip_comments(source("nebu/matrix/http_public.ex"))
    assert http_public =~ "defp legacy_decrypt_session_rt("
    assert http_public =~ "Nebu.Web.SecretBox.decrypt_legacy("
  end

  @tag ac: "session-refresh-token-rotation-is-bound-to-user-and-device"
  test "Scenario: Session refresh-token rotation is bound to user and device (the legacy_decrypt_session_rt window is recorded with a removal condition)" do
    docs = [
      {"docs/stories/secrets-module/follow-ups.md", Path.join(@root, "docs/stories/secrets-module/follow-ups.md")},
      {"ADR-033 section 7", Path.join(@root, "docs/architecture/adr/ADR-033-secrets-module.md")},
      {"CHANGELOG.md", Path.join(@root, "CHANGELOG.md")}
    ]

    for {name, path} <- docs do
      text = File.read!(path)
      assert text =~ "legacy_decrypt_session_rt", "#{name} must record the legacy_decrypt_session_rt window"

      assert text =~ ~r/zero no-AAD blobs/i,
             "#{name} must state the removal condition: zero no-AAD blobs left in the OAuth columns (read-only count)"

      assert text =~ ~r/read-only count/i, "#{name}: the count is read-only"
      assert text =~ ~r/oauth-modules-aad-binding|OAuth modules|OAuth broker/i, "#{name} must name this story"
    end
  end

  # ── Scenario: Rows written before this story stay readable for one release ──────────────────────────
  #   Given rows written before this story hold no-AAD blobs in the four OAuth columns
  #   When each of them is read by its call site and the AC1 secretbox AAD scan runs
  #   Then each legacy blob decrypts through the legacy helper inside the SecretBox module with a log line naming only the column (never a value), the next write of that row uses AAD, the scan passes with the four OAuth files removed from its allowlist so that only nebu/secrets/migration/storage_credentials.ex remains, no migration is added, no new env var is introduced so deploy/, compose and Helm stay unchanged, and the fallback removal condition is recorded as zero no-AAD blobs left in these columns (read-only count) before the fallback is removed in a later story
  @tag ac: "rows-written-before-this-story-stay-readable-for-one-release"
  test "Scenario: Rows written before this story stay readable for one release" do
    # the AC1 scan of `Nebu.Web.SecretBoxAadAdoptionTest`, with the allowlist of this story: SecretBox itself and the
    # legacy-import migration of storage credentials, nothing else
    allowed = [
      Path.join(@lib, "nebu/web/secret_box.ex"),
      Path.join(@lib, "nebu/secrets/migration/storage_credentials.ex")
    ]

    offenders =
      @lib
      |> Path.join("**/*.ex")
      |> Path.wildcard()
      |> Enum.reject(&(&1 in allowed))
      |> Enum.flat_map(fn file ->
        lines = file |> File.read!() |> String.split("\n")

        lines
        |> Enum.with_index()
        |> Enum.filter(fn {line, idx} ->
          not String.match?(line, ~r/^\s*#/) and
            String.match?(line, ~r/SecretBox\.(encrypt|decrypt|rewrap)\(/) and
            not (lines |> Enum.slice(idx, 4) |> Enum.join("\n") |> String.contains?("aad"))
        end)
        |> Enum.map(fn {_line, idx} -> "#{Path.relative_to(file, @lib)}:#{idx + 1}" end)
      end)

    assert offenders == [],
           "AAD-less SecretBox calls remain (only secret_box.ex and secrets/migration/storage_credentials.ex may keep them): #{inspect(offenders)}"
  end

  @tag ac: "rows-written-before-this-story-stay-readable-for-one-release"
  test "Scenario: Rows written before this story stay readable for one release (a legacy signing-key blob still loads and the read logs only the column)",
       %{table: table} do
    k1 = new_key()
    legacy_blob = SecretBox.encrypt(k1.priv_json)
    put_row(table, k1.kid, k1.pub, legacy_blob)

    log =
      capture_log(fn ->
        assert loaded_kid(ensure()) == k1.kid, "a no-AAD (pre-story) private_jwk_enc must stay readable for one release"
      end)

    assert log =~ @sk_domain,
           "the legacy read must log a line that names the column (#{@sk_domain})"

    for value <- [k1.d, k1.priv_json, legacy_blob] do
      refute log =~ value, "the legacy-read log line names the column only, never a value"
    end
  end

  @tag ac: "rows-written-before-this-story-stay-readable-for-one-release"
  test "Scenario: Rows written before this story stay readable for one release (a legacy session refresh token is redeemed, logs only the column, and the next write is bound)" do
    legacy_token = "legacy-idp-rt-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    legacy_blob = SecretBox.encrypt(legacy_token)

    log =
      capture_log(fn ->
        _ = revalidate(sess(legacy_blob))
        assert_received {:exchanged, ^legacy_token}
      end)

    assert log =~ @session_domain, "the legacy read must log a line that names the column (#{@session_domain})"

    for value <- [legacy_token, legacy_blob, TestSupport.root_secret()] do
      refute log =~ value, "the legacy-read log line names the column only, never a value"
    end

    # "the next write of that row uses AAD": the OAuth rotation re-seals a legacy token that the IdP did not rotate
    # (HttpPublic.revalidate_and_migrate/1 hands back the old plaintext for exactly that) instead of keeping the blob
    session = strip_comments(source("nebu/matrix/oauth_session.ex"))

    assert session =~ "revalidate_and_migrate",
           "OAuthSession rotation must use HttpPublic.revalidate_and_migrate/1 so a legacy blob is re-written AAD-bound"
  end

  @tag ac: "rows-written-before-this-story-stay-readable-for-one-release"
  test "Scenario: Rows written before this story stay readable for one release (no migration, no new env var, fallback removal condition recorded)" do
    # no migration after 000066 may touch the four OAuth columns (the existing blobs are re-written lazily, never in bulk)
    columns = ~w(private_jwk_enc idp_code_verifier_enc idp_verifier_enc idp_rt_enc oidc_refresh_token)

    touching =
      @root
      |> Path.join("server/priv/migrations/*.sql")
      |> Path.wildcard()
      |> Enum.filter(fn f ->
        [num | _] = f |> Path.basename() |> String.split("_", parts: 2)
        String.to_integer(num) > 66
      end)
      |> Enum.filter(fn f -> Enum.any?(columns, &(File.read!(f) =~ &1)) end)

    assert touching == [], "this story adds no migration: #{inspect(Enum.map(touching, &Path.basename/1))}"

    # no new environment variable: the SecretBox module and the four call sites only know the existing keyring variables
    # (NEBU_TRUSTED_PROXY_CIDRS is the pre-existing proxy setting named in the authorize / account docs)
    known =
      ~w(NEBU_INTERNAL_SECRET NEBU_INTERNAL_SECRET_FILE NEBU_INTERNAL_SECRET_PREVIOUS NEBU_INTERNAL_SECRET_PREVIOUS_FILE NEBU_TRUSTED_PROXY_CIDRS)

    for rel <- ~w(nebu/web/secret_box.ex nebu/oauth/authorize.ex nebu/oauth/account.ex nebu/oauth/signing_key_store.ex nebu/matrix/oauth_session.ex) do
      vars = ~r/\bNEBU_[A-Z0-9_]+\b/ |> Regex.scan(source(rel)) |> List.flatten() |> Enum.uniq()
      assert vars -- known == [], "#{rel} introduces a new env var: #{inspect(vars -- known)}"
    end

    # the fallback removal condition for the four columns is recorded: zero no-AAD blobs left (read-only count)
    follow_ups = File.read!(Path.join(@root, "docs/stories/secrets-module/follow-ups.md"))

    assert follow_ups =~ ~r/zero no-AAD blobs/i
    assert follow_ups =~ ~r/read-only count/i

    for column <- ~w(private_jwk_enc idp_code_verifier_enc idp_verifier_enc idp_rt_enc) do
      assert follow_ups =~ column, "the removal condition must name the column #{column}"
    end
  end
end
