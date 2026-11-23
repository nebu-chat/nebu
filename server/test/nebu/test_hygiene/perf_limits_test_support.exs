defmodule Nebu.Test.PerfLimits do
  @moduledoc """
  Shared test helper (bugfix `test-flake-hardening-perf`): TWO-LEVEL limits for tests that assert a MEASURED row count (rows of `events` a statement reads).

  Why: how many rows a read touches depends on the planner's choice, and that choice depends on the statistics the OTHER modules left in the table
  (measured: 426 rows for 400 hidden events instead of ~23, evidence `test-flake-hardening-sync-bucket/measurement-50call.md`). An exact or difference
  comparison (`big - small <= 10`) turns that into a flake; a single hard bound is either too tight (flaky) or too loose (useless). So:

    * `target` - the healthy value (what the read measures when the plan is the intended one, plus a margin);
    * `limit`  - the HARD limit, far below the cost of a full scan of the hidden stretch (a read above it is the regression).

  `check_rows(measured, target: t, limit: l)`:

    * `:ok` when `measured <= t`;
    * `{:warn, message}` when `t < measured <= l` (the test still passes, the margin stays visible);
    * `{:error, message}` when `measured > l`.

  The message names measured, target and limit.

  `assert_rows!(measured, [target: t, limit: l, hidden: h], label)` returns `:ok` for `:ok` and for `:warn` (the warning is printed with `IO.puts`) and raises
  `ExUnit.AssertionError` for `:error`; the message has measured, target, limit, the hidden-event count `h` and the `label` (the planner regime / scenario).

  `skip_unless_perf_run/0` is the guard of the `:perf` chunk, see its doc. Note: `mix test path/to/file.exs:LINE` of a P test WITHOUT `--include perf` / `--only perf`
  is skipped SILENTLY (the reason is only shown with `--trace`); run a single P test as `mix test --only perf path/to/file.exs:LINE`. `make test-perf` runs one
  `mix test --only perf` invocation per file (see the Makefile target).

  Loaded once from `test/test_helper.exs`. The file name ends with `perf_limits_test_support.exs`, a suffix listed in `test_ignore_filters` of `mix.exs`, so the
  test runner does not treat this support file as a test file.
  """

  @doc "`:ok` | `{:warn, message}` | `{:error, message}`, see the moduledoc."
  @spec check_rows(non_neg_integer(), keyword()) :: :ok | {:warn, String.t()} | {:error, String.t()}
  def check_rows(measured, opts) when is_integer(measured) do
    target = Keyword.fetch!(opts, :target)
    limit = Keyword.fetch!(opts, :limit)

    cond do
      measured <= target -> :ok
      measured <= limit -> {:warn, "#{measured} rows read: above the target #{target}, within the hard limit #{limit}"}
      true -> {:error, "#{measured} rows read: above the hard limit #{limit} (target #{target})"}
    end
  end

  @doc "`:ok`; prints the warning of a read between target and limit; raises `ExUnit.AssertionError` above the limit. `opts` has `:target`, `:limit` and `:hidden`."
  @spec assert_rows!(non_neg_integer(), keyword(), String.t()) :: :ok
  def assert_rows!(measured, opts, label) do
    hidden = Keyword.fetch!(opts, :hidden)

    case check_rows(measured, Keyword.take(opts, [:target, :limit])) do
      :ok ->
        :ok

      {:warn, message} ->
        IO.puts("[perf] #{label} (#{hidden} hidden events): #{message}")
        :ok

      {:error, message} ->
        raise ExUnit.AssertionError,
          message: "#{label}: #{message}; measured #{measured}, target #{Keyword.fetch!(opts, :target)}, limit #{Keyword.fetch!(opts, :limit)}, hidden events #{hidden}"
    end
  end

  @doc """
  The value for `@tag skip:` of a test that is tagged `:perf` in a module that also carries `:integration`.

  In ExUnit an include filter wins over an exclude: `mix test --include integration` (the integration run, CI) would run every test that carries the
  `:integration` tag even though it is also tagged `:perf` and `test/test_helper.exs` excludes `:perf`. This guard keeps such a test out of every run that did
  not ask for it: `false` (not skipped) when `:perf` is in the include list of the run (`mix test --only perf` = `make test-perf`), a reason string otherwise.
  Evaluated at compile time of the test file (the include list of the run is final by then).
  """
  @spec skip_unless_perf_run() :: false | String.t()
  def skip_unless_perf_run do
    include = ExUnit.configuration() |> Keyword.get(:include, []) |> List.wrap()

    if Enum.any?(include, &match?(:perf, &1)) or Enum.any?(include, &match?({:perf, _}, &1)),
      do: false,
      else: "perf chunk: run on demand with `make test-perf` (mix test --only perf)"
  end
end
