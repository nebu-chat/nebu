defmodule Nebu.TestHygiene.RefreshWorkerSessionIsolationTest do
  @moduledoc """
  Bugfix `test-flake-hardening-rw`, brief items 1 (RED reproduction) and 4 (contract pin): the mid-test `401 M_UNKNOWN_TOKEN` of
  RoomKeysBudgetHttpTest, MembershipWriteLimits AC3(d) and RoomKeysLimits is the `Nebu.Matrix.Session.RefreshWorker` deleting TEST sessions.

  ROOT CAUSE: the worker is started by `Nebu.Application` in the test VM as well. Each cycle selects every `auth_api = 'legacy'`, not revoked
  row with `expires_at <= NOW() + lookahead` (default 3600 s); without a stored `oidc_refresh_token` the redemption fails with
  `:no_oidc_refresh_token`, which is a CONFIRMED rejection, so the worker hard-deletes the row. BEFORE THE FIX
  `Nebu.OAuth.TestSupport.legacy_session!/3` created its row with `expires_at: now + 3600 s` by DEFAULT, i.e. exactly on the lookahead boundary:
  every such session was a worker candidate from its first second, and a test that was running when a cycle fired lost its token. The default is now
  `Nebu.OAuth.TestSupport.default_session_expires_at/0` (now + lookahead + 3600 s, capped by the session TTL).

  LIMITATION (documented, not hidden): when the effective session TTL is <= lookahead + the pin margin (e.g. a test that sets the TTL to 60 s, or a saved
  setting of 3600 s) no default lies outside the worker window; the pins below fail loudly under such a configuration. A test that needs a session in that
  situation passes an explicit `expires_at:` and/or an `oidc_refresh_token`.

  Deterministic reproduction (no sleep, no interval change, the worker is neither stopped nor restarted): the worker process of the
  supervision tree gets one `:refresh` message and `:sys.get_state/2` is the barrier (the mailbox is FIFO, so the cycle is complete when it
  returns). Isolation: each test deletes its own rows by `user_id`, tolerates foreign rows (the cycle also visits them) and does not depend on
  the worker interval.

  The worker itself is correct and not under test; the fix belongs into the test support (default `expires_at` of `legacy_session!/3`).
  """
  use ExUnit.Case, async: false
  @moduletag :integration
  @moduletag bug: "test-flake-hardening-rw"

  alias Nebu.OAuth.TestSupport, as: T
  alias Nebu.Matrix.Session.MatrixSessionStore, as: Store

  @worker Nebu.Matrix.Session.RefreshWorker
  # Worker default (`@default_lookahead_seconds` of refresh_worker.ex, private there): used only when the app env key is unset, exactly as
  # the worker does it.
  @worker_default_lookahead_seconds 3600
  # How long a test may keep using its session before the sliding window `NOW() + lookahead` reaches the row. A row only just beyond the
  # lookahead becomes a candidate seconds later; the longest affected tests run for minutes. A margin below this lets the flake come back.
  @min_margin_seconds 600

  setup do
    user_id = T.provision_user!()
    on_exit(fn -> T.sql!("DELETE FROM matrix_sessions WHERE user_id = $1", [user_id]) end)
    {:ok, user_id: user_id}
  end

  # The real worker of `Nebu.Application` (it is not registered under a name: `start_link/1` passes none), found through its supervisor.
  defp worker_pid! do
    case List.keyfind(Supervisor.which_children(Nebu.Supervisor), @worker, 0) do
      {@worker, pid, _type, _modules} when is_pid(pid) -> pid
      other -> flunk("the application's RefreshWorker is not running under Nebu.Supervisor: #{inspect(other)}")
    end
  end

  # One deterministic worker cycle: FIFO mailbox + a synchronous call = the cycle has finished when this returns.
  defp run_one_worker_cycle! do
    pid = worker_pid!()
    send(pid, :refresh)
    _ = :sys.get_state(pid, 60_000)
    :ok
  end

  defp lookahead_seconds do
    Application.get_env(:nebu_http, :matrix_refresh_worker_lookahead_seconds, @worker_default_lookahead_seconds)
  end

  # The worker's own candidate predicate (`RefreshWorker.candidates/0`), evaluated by Postgres for the row of `at`, with the window widened
  # by `extra_seconds`: "would a cycle that runs `extra_seconds` from now select this row?".
  defp candidate_in?(at, extra_seconds) do
    %{rows: rows} =
      T.sql!(
        """
        SELECT revoked_at IS NULL
               AND auth_api = 'legacy'
               AND expires_at <= NOW() + (($2::bigint + $3::bigint) * INTERVAL '1 second')
               AND created_at + ($4::bigint * INTERVAL '1 second') > NOW()
          FROM matrix_sessions
         WHERE access_token_hash = $1
        """,
        [T.token_hash(at), lookahead_seconds(), extra_seconds, Nebu.Web.SessionConfig.matrix_session_ttl_seconds()]
      )

    case rows do
      [[candidate?]] -> candidate?
      [] -> flunk("the session row is gone")
    end
  end

  describe "item 1 - RED reproduction through the helper the tests use" do
    @tag ac: "test-flake-hardening-rw-worker-keeps-default-session"
    test "a legacy_session! with default opts survives one RefreshWorker cycle", %{user_id: user_id} do
      %{at: at} = T.legacy_session!(user_id, "RWISO" <> T.rand(4))

      assert {:ok, _session} = Store.get_by_access_token(at), "precondition: the freshly created session resolves"

      run_one_worker_cycle!()

      assert {:ok, %{user_id: ^user_id}} = Store.get_by_access_token(at),
             "the RefreshWorker deleted a session created by legacy_session!/3 with DEFAULT opts (default expires_at is inside the worker's " <>
               "lookahead window and the row has no oidc_refresh_token): every long test that uses it gets 401 M_UNKNOWN_TOKEN when a cycle fires"

      assert T.row_by_at(at), "the row must still exist after the worker cycle"
    end

    @tag ac: "test-flake-hardening-rw-barrier-control"
    test "control: the barrier really runs a cycle (an explicit near-expiry row without an IdP refresh token IS removed by it)",
         %{user_id: user_id} do
      %{at: at} =
        T.legacy_session!(user_id, "RWCTL" <> T.rand(4), expires_at: DateTime.add(DateTime.utc_now(), 60, :second))

      assert {:ok, _} = Store.get_by_access_token(at)

      run_one_worker_cycle!()

      assert Store.get_by_access_token(at) == :error,
             "without this the reproduction above would pass vacuously: the worker cycle must have run and hard-deleted the near-expiry row"
    end
  end

  describe "item 4 - contract pin: the default of legacy_session! lies outside the worker's candidate window" do
    @tag ac: "test-flake-hardening-rw-default-outside-window"
    test "the default session is no worker candidate now, nor for at least #{@min_margin_seconds} s", %{user_id: user_id} do
      %{at: at} = T.legacy_session!(user_id, "RWPIN" <> T.rand(4))

      refute candidate_in?(at, 0),
             "default legacy_session! row is inside the RefreshWorker window right now (lookahead #{lookahead_seconds()} s)"

      refute candidate_in?(at, @min_margin_seconds),
             "default legacy_session! row enters the RefreshWorker window within #{@min_margin_seconds} s (lookahead #{lookahead_seconds()} s): " <>
               "a test that keeps using the token for longer loses it as soon as a worker cycle fires. The default expires_at must lie " <>
               "beyond now + lookahead + margin."
    end

    @tag ac: "test-flake-hardening-rw-default-respects-ttl-cap"
    test "the default expires_at does not exceed the absolute session cap (created_at + matrix_session_ttl_seconds)", %{user_id: user_id} do
      %{at: at} = T.legacy_session!(user_id, "RWCAP" <> T.rand(4))

      ttl = Nebu.Web.SessionConfig.matrix_session_ttl_seconds()

      %{rows: [[within_cap?]]} =
        T.sql!(
          "SELECT expires_at <= created_at + ($2::bigint * INTERVAL '1 second') FROM matrix_sessions WHERE access_token_hash = $1",
          [T.token_hash(at), ttl]
        )

      assert within_cap?, "the default expires_at exceeds created_at + #{ttl} s (the session TTL ceiling)"
    end

    @tag ac: "test-flake-hardening-rw-pin-not-vacuous"
    test "the pin's predicate is the worker's: an explicit near-expiry row IS a candidate", %{user_id: user_id} do
      %{at: at} =
        T.legacy_session!(user_id, "RWNEAR" <> T.rand(4), expires_at: DateTime.add(DateTime.utc_now(), 60, :second))

      assert candidate_in?(at, 0), "explicit near-expiry rows must stay candidates (the RefreshWorker and expiry tests rely on them)"
    end
  end
end
