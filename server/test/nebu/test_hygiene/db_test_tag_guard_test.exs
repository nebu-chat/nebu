defmodule Nebu.TestHygiene.DbTestTagGuardTest do
  @moduledoc """
  Bugfix `unit-job-db-tests`: the CI unit job runs `mix test --warnings-as-errors --partitions 4` WITHOUT a database and excludes `:integration` and `:perf`.
  A test that calls `Nebu.OAuth.TestSupport.without_bootstrap_row!/0` opens a privileged DB connection (`with_privileged_conn/1` raises "NEBU_DB_URL_MIGRATE (or
  NEBU_DB_URL) is not set" without one), so it MUST be tagged `:integration`; otherwise it fails in the unit job and nowhere else (local runs use
  `--include integration` with a DB, so it was never seen).

  Pure unit test, no DB (no `:integration` tag): scans the SOURCE TEXT of every `*_test.exs` under server/test for a line that starts with a call of
  `without_bootstrap_row!(` and checks that the test containing the call is tagged `:integration` by one of

    * `@tag :integration` directly above the `test "..."` line (other `@tag` / comment lines may sit between them),
    * `@describetag :integration` inside the enclosing `describe`,
    * `@moduletag :integration` anywhere in the file.

  A violation is reported as `file:line`.
  """
  use ExUnit.Case, async: true

  @test_root Path.expand("../..", __DIR__)
  @call ~r/^(?:[A-Z][\w.]*\.)?without_bootstrap_row!\(/
  # built, not written out, so that no line of this file starts with a call the scanner would pick up
  @sample_call "T.without" <> "_bootstrap_row!()"
  @integration_tag ~r/^@(?:tag|describetag|moduletag)\s+:integration\b/

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))

  # `[{line_number, reason}]` for the calls of `without_bootstrap_row!(` in `source` whose test is not tagged `:integration`
  defp violations(source) do
    lines = String.split(source, "\n")
    module_tagged? = Enum.any?(lines, &(&1 |> String.trim() |> String.match?(~r/^@moduletag\s+:integration\b/)))

    for {line, index} <- Enum.with_index(lines),
        String.match?(String.trim(line), @call),
        not module_tagged?,
        reason = untagged_reason(lines, index),
        do: {index + 1, reason}
  end

  defp untagged_reason(lines, call_index) do
    before = lines |> Enum.take(call_index) |> Enum.with_index()

    case last_index(before, "test \"") do
      nil ->
        "the call is in no `test \"...\"`"

      test_index ->
        test_indent = lines |> Enum.at(test_index) |> indent()

        if tag_above?(lines, test_index) or describetag?(lines, test_index, test_indent),
          do: nil,
          else: "the test on line #{test_index + 1} is not tagged `:integration`"
    end
  end

  defp last_index(indexed, prefix) do
    indexed
    |> Enum.filter(fn {line, _} -> String.starts_with?(String.trim_leading(line), prefix) end)
    |> List.last()
    |> case do
      {_, index} -> index
      nil -> nil
    end
  end

  # walk upwards over `@tag` / comment lines directly above the test line
  defp tag_above?(lines, test_index) do
    lines
    |> Enum.take(test_index)
    |> Enum.reverse()
    |> Enum.map(&String.trim/1)
    |> Enum.take_while(&(String.starts_with?(&1, "@") or String.starts_with?(&1, "#")))
    |> Enum.any?(&String.match?(&1, @integration_tag))
  end

  defp describetag?(lines, test_index, test_indent) do
    indexed = lines |> Enum.take(test_index) |> Enum.with_index()

    case last_describe(indexed, test_indent) do
      nil ->
        false

      describe_index ->
        lines
        |> Enum.slice(describe_index..(test_index - 1)//1)
        |> Enum.any?(&String.match?(String.trim(&1), ~r/^@describetag\s+:integration\b/))
    end
  end

  defp last_describe(indexed, test_indent) do
    indexed
    |> Enum.filter(fn {line, _} ->
      String.starts_with?(String.trim_leading(line), "describe \"") and indent(line) < test_indent
    end)
    |> List.last()
    |> case do
      {_, index} -> index
      nil -> nil
    end
  end

  defp scan_test_tree do
    for path <- Path.wildcard(Path.join(@test_root, "**/*_test.exs")),
        {line_no, reason} <- path |> File.read!() |> violations(),
        do: "#{Path.relative_to(path, @test_root)}:#{line_no}: #{reason}"
  end

  defp callers do
    for path <- Path.wildcard(Path.join(@test_root, "**/*_test.exs")),
        source = File.read!(path),
        source |> String.split("\n") |> Enum.any?(&String.match?(String.trim(&1), @call)),
        do: Path.relative_to(path, @test_root)
  end

  describe "the scanner" do
    test "flags a call in an untagged test" do
      source = """
      defmodule X do
        describe "d" do
          test "a" do
            #{@sample_call}
          end
        end
      end
      """

      assert [{4, _}] = violations(source)
    end

    test "accepts @tag, @describetag and @moduletag :integration" do
      tag = "defmodule X do\n  describe \"d\" do\n    @tag ac: \"AC1\"\n    @tag :integration\n    # note\n    test \"a\" do\n      #{@sample_call}\n    end\n  end\nend\n"
      describetag = "defmodule X do\n  describe \"d\" do\n    @describetag :integration\n    test \"a\" do\n      #{@sample_call}\n    end\n  end\nend\n"
      moduletag = "defmodule X do\n  @moduletag :integration\n  test \"a\" do\n    #{@sample_call}\n  end\nend\n"

      assert violations(tag) == []
      assert violations(describetag) == []
      assert violations(moduletag) == []
    end

    test "a @describetag of an earlier, closed describe does not cover a later test" do
      source =
        "defmodule X do\n  describe \"d1\" do\n    @describetag :integration\n    test \"a\" do\n      :ok\n    end\n  end\n\n  test \"b\" do\n    #{@sample_call}\n  end\nend\n"

      assert [{10, _}] = violations(source)
    end
  end

  describe "the test tree" do
    test "the scan finds the known callers (so a broken scan cannot pass silently)" do
      for file <- [
            "nebu/admin/admin_secret_aad_test.exs",
            "nebu/admin/logs_live/trace_map_zoom_pan_test.exs",
            "nebu/admin/admin_token_refresh_test.exs",
            "nebu/oauth/oauth_admin_clients_test.exs"
          ] do
        assert file in callers(), "#{file} calls without_bootstrap_row! but the scan did not find it"
      end
    end

    test "every test that calls without_bootstrap_row! (a DB connection) is tagged :integration" do
      assert scan_test_tree() == [],
             "these tests need a DB but run in the DB-less unit job; tag them `@tag :integration`:\n" <> Enum.join(scan_test_tree(), "\n")
    end
  end
end
