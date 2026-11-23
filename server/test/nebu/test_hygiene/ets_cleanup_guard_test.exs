defmodule Nebu.TestHygiene.EtsCleanupGuardTest do
  @moduledoc """
  Bugfixes `test-flake-hardening-ets` and `test-flake-hardening-ets2`: a check-then-act on an ETS table in test setup / `on_exit` is a TOCTOU.

  `if :ets.info(tab) != :undefined, do: :ets.delete(tab)` (or the `:ets.whereis/1` variant) races with the asynchronous freeing of the named
  table of a dead owner process: `on_exit` runs in ANOTHER process after the test process has exited, `:ets.info/1` can still report the table
  while `:ets.delete/1` already finds it gone and raises `ArgumentError` (SetRoomStateTest AC9, rate-limit helper test, MediaDownloadStallTest).
  `:ets.delete_all_objects/1` raises the same `ArgumentError` on such a table, so the check-then-`delete_all_objects` is the same race.
  The desired end state of a delete cleanup is "table absent", of a clear cleanup "table empty or absent"; an absent table is not an error.

  Three groups of tests:

    1. PINS: scan `server/test/**/*.{ex,exs}` and fail, listing every `file:line`, for each presence check whose consequence deletes
       (`:ets.delete/1`, pin 1) or empties (`:ets.delete_all_objects/1`, pin 2) the SAME table (single-line `if ..., do: ...`,
       `if check,` followed by `do: ...` on the next line, and multi-line `if ... do ... end`).
       Excluded: the shared helper `Nebu.Test.Ets` itself and this file. Ignored: `:ets.delete(tab, key)` (arity 2: deletes a key),
       a `:ets.delete_all_objects(tab)` WITHOUT a presence check of the same table (an action on a table the test owns, not a cleanup),
       comments and docs.
    2. SCANNER SELF-CHECK: the scanner is exercised on synthetic sources, so the pins cannot pass vacuously (and stay green when it is correct).
    3. HELPER BEHAVIOUR: `Nebu.Test.Ets.delete_if_present/1` and `Nebu.Test.Ets.clear_if_present/1` (the shared helpers, loaded from
       `test/test_helper.exs`): absent table -> `:ok`; present table -> deleted resp. emptied but still present, `:ok`; table whose owner has
       just been killed -> never raises (a smoke test over a few hundred iterations); table of a LIVE foreign owner that the caller cannot
       modify -> still raises; a non-atom / non-reference argument -> `FunctionClauseError`.

  Known blind spots of the PIN (all produce false negatives only, none a false positive):

    * other presence-check shapes: `unless`, `case`, `if :ets.info(t) == :undefined, do: ..., else: :ets.delete(t)` and `== :undefined` in general;
    * a presence check of table A whose consequence reaches table B through an alias, a variable or another function (only the SAME table
      expression, compared as text, counts);
    * `:ets.delete_all_objects/1` or `:ets.delete/1` called through `apply/3`, imported, or on a table expression with a comma or parentheses;
    * a block whose `end` is not alone on its line, or that contains a nested `end` (the block is cut at the first line that is just `end`);
    * `strip_comment/1` treats every `#` outside a double-quoted string as the start of a comment, also `?#` and a `#` inside a sigil or a
      charlist, so code after such a `#` on the same line is not scanned;
    * `blank_heredocs/1` blanks every line that contains `\"\"\"`, so a check-then-delete on the same line as a heredoc delimiter is not scanned.
  """
  use ExUnit.Case, async: false
  @moduletag bug: "test-flake-hardening-ets"

  @pin_file __ENV__.file
  # server/test (this file lives in server/test/nebu/test_hygiene)
  @iterations 300

  # ---------------------------------------------------------------------------------------------------------------------------
  # 1. PIN
  # ---------------------------------------------------------------------------------------------------------------------------

  describe "pin - no unguarded check-then-delete of an ETS table in server/test" do
    @tag ac: "test-flake-hardening-ets-pin-no-check-then-delete"
    test "no test source deletes an ETS table after checking its presence (use Nebu.Test.Ets.delete_if_present/1)" do
      hits = pin_hits(:delete)

      if hits != [] do
        flunk(
          "#{length(hits)} check-then-delete of an ETS table in server/test (TOCTOU: the table of a dead owner is freed asynchronously, so " <>
            ":ets.info/1 / :ets.whereis/1 can report it while :ets.delete/1 already raises ArgumentError). Replace each with " <>
            "Nebu.Test.Ets.delete_if_present(table):\n" <> pin_listing(hits)
        )
      end
    end
  end

  describe "pin - no unguarded check-then-delete_all_objects of an ETS table in server/test" do
    @tag ac: "test-flake-hardening-ets2-pin-no-check-then-clear"
    test "no test source empties an ETS table after checking its presence (use Nebu.Test.Ets.clear_if_present/1)" do
      hits = pin_hits(:delete_all_objects)

      if hits != [] do
        flunk(
          "#{length(hits)} check-then-delete_all_objects of an ETS table in server/test (TOCTOU: the table of a dead owner is freed " <>
            "asynchronously, so :ets.info/1 / :ets.whereis/1 can report it while :ets.delete_all_objects/1 already raises ArgumentError). " <>
            "Replace each with Nebu.Test.Ets.clear_if_present(table):\n" <> pin_listing(hits)
        )
      end
    end
  end

  # ---------------------------------------------------------------------------------------------------------------------------
  # 2. SCANNER SELF-CHECK (green; keeps the pin honest)
  # ---------------------------------------------------------------------------------------------------------------------------

  describe "scanner self-check" do
    @tag ac: "test-flake-hardening-ets-scanner-flags-patterns"
    test "flags single-line, whereis, parenthesised and multi-line check-then-delete of the same table" do
      assert offenders(src(["setup do", "  if :ets.info(:t1) != :undefined, do: :ets.delete(:t1)", "end"])) == [2]
      assert offenders(src(["  if :ets.whereis(tab) != :undefined, do: :ets.delete(tab)"])) == [1]
      assert offenders(src(["  if(:ets.whereis(@cache) != :undefined, do: :ets.delete(@cache))"])) == [1]

      assert offenders(src(["for tab <- [:a, :b] do", "  if :ets.info(tab) != :undefined, do: :ets.delete(tab)", "end"])) == [2]

      multi = [
        "on_exit(fn ->",
        "  if :ets.info(@tab) != :undefined do",
        "    :ets.delete(@tab)",
        "  end",
        "end)"
      ]

      assert offenders(src(multi)) == [2]

      multi_two_lines = [
        "if :ets.whereis(:t) != :undefined do",
        "  Logger.debug(\"cleanup\")",
        "  :ets.delete(:t)",
        "end"
      ]

      assert offenders(src(multi_two_lines)) == [1]

      # `do:` on the next line (the shape that existed in session_supervisor_test.exs)
      assert offenders(src(["if :ets.whereis(:t) != :undefined,", "  do: :ets.delete(:t)"])) == [1]
      assert offenders(src(["on_exit(fn ->", "  if :ets.info(@tab) != :undefined,", "    do: :ets.delete(@tab)", "end)"])) == [2]
    end

    @tag ac: "test-flake-hardening-ets-scanner-ignores-safe-forms"
    test "ignores key deletes, other tables, comments, docs and the guarded replacement" do
      safe = [
        # arity 2 deletes a key, not the table
        ["if :ets.info(:t) != :undefined, do: :ets.delete(:t, :key)"],
        # a different table
        ["if :ets.info(:a) != :undefined, do: :ets.delete(:b)"],
        # comments
        ["# if :ets.info(:t) != :undefined, do: :ets.delete(:t)"],
        ["x = 1 # if :ets.info(:t) != :undefined, do: :ets.delete(:t)"],
        # docs / heredocs
        [~s(@moduledoc """), "if :ets.info(:t) != :undefined, do: :ets.delete(:t)", ~s(""")],
        # multi-line blocks that do not delete the checked table
        ["if :ets.info(:t) != :undefined do", "  :ets.delete(:t, :k)", "end"],
        ["if :ets.info(:t) != :undefined do", "  :ets.delete(:other)", "end"],
        # `do:` on the next line, but another table / a key delete
        ["if :ets.whereis(:t) != :undefined,", "  do: :ets.delete(:other)"],
        ["if :ets.whereis(:t) != :undefined,", "  do: :ets.delete(:t, :k)"],
        # the guarded replacement
        ["Nebu.Test.Ets.delete_if_present(:t)"],
        ["Nebu.Test.Ets.clear_if_present(:t)"],
        # unrelated reads
        ["assert :ets.whereis(:t) != :undefined"]
      ]

      for lines <- safe do
        assert offenders(src(lines)) == [], "false positive for: #{inspect(lines)}"
      end
    end

    @tag ac: "test-flake-hardening-ets2-scanner-flags-clear-patterns"
    test "flags single-line, whereis, parenthesised, multi-line and do-on-next-line check-then-delete_all_objects of the same table" do
      assert offenders(src(["setup do", "  if :ets.info(:t1) != :undefined, do: :ets.delete_all_objects(:t1)", "end"])) == [2]
      assert offenders(src(["  if :ets.whereis(tab) != :undefined, do: :ets.delete_all_objects(tab)"])) == [1]
      assert offenders(src(["  if(:ets.whereis(@cache) != :undefined, do: :ets.delete_all_objects(@cache))"])) == [1]

      assert offenders(src(["for tab <- [:a, :b] do", "  if :ets.info(tab) != :undefined, do: :ets.delete_all_objects(tab)", "end"])) == [2]

      multi = [
        "on_exit(fn ->",
        "  if :ets.info(@tab) != :undefined do",
        "    :ets.delete_all_objects(@tab)",
        "  end",
        "end)"
      ]

      assert offenders(src(multi)) == [2]

      multi_two_lines = [
        "if :ets.whereis(:t) != :undefined do",
        "  Logger.debug(\"cleanup\")",
        "  :ets.delete_all_objects(:t)",
        "end"
      ]

      assert offenders(src(multi_two_lines)) == [1]

      # `do:` on the next line
      assert offenders(src(["if :ets.whereis(:t) != :undefined,", "  do: :ets.delete_all_objects(:t)"])) == [1]

      assert offenders(src(["on_exit(fn ->", "  if :ets.info(@tab) != :undefined,", "    do: :ets.delete_all_objects(@tab)", "end)"])) == [2]

      # a table expression with surrounding blanks
      assert offenders(src(["if :ets.info( :t ) != :undefined, do: :ets.delete_all_objects( :t )"])) == [1]
    end

    @tag ac: "test-flake-hardening-ets2-scanner-ignores-unchecked-and-other-table-clear"
    test "ignores a delete_all_objects without a presence check and a check of one table followed by delete_all_objects of another" do
      safe = [
        # an action on a table the test owns: no presence check at all
        [":ets.delete_all_objects(:t)"],
        ["  :ets.delete_all_objects(@tab)"],
        ["setup do", "  :ets.delete_all_objects(:t)", "  :ok", "end"],
        # a check of table A, delete_all_objects of table B
        ["if :ets.info(:a) != :undefined, do: :ets.delete_all_objects(:b)"],
        ["if :ets.whereis(:a) != :undefined,", "  do: :ets.delete_all_objects(:b)"],
        ["if :ets.info(:a) != :undefined do", "  :ets.delete_all_objects(:b)", "end"],
        # a check that is not followed by any delete
        ["if :ets.info(:t) != :undefined, do: :ok"],
        ["if :ets.info(:t) != :undefined do", "  :ets.insert(:t, {:k, :v})", "end"],
        # comments and docs
        ["# if :ets.info(:t) != :undefined, do: :ets.delete_all_objects(:t)"],
        ["x = 1 # if :ets.info(:t) != :undefined, do: :ets.delete_all_objects(:t)"],
        [~s(@moduledoc """), "if :ets.info(:t) != :undefined, do: :ets.delete_all_objects(:t)", ~s(""")]
      ]

      for lines <- safe do
        assert offenders(src(lines)) == [], "false positive for: #{inspect(lines)}"
      end
    end

    @tag ac: "test-flake-hardening-ets2-scanner-separates-delete-and-clear"
    test "the two pins see only their own operation: delete is not clear and clear is not delete" do
      delete = ["if :ets.info(:t) != :undefined, do: :ets.delete(:t)"]
      clear = ["if :ets.info(:t) != :undefined, do: :ets.delete_all_objects(:t)"]

      assert offenders(src(delete), :delete) == [1]
      assert offenders(src(delete), :delete_all_objects) == []
      assert offenders(src(clear), :delete_all_objects) == [1]
      assert offenders(src(clear), :delete) == []
      assert offenders(src(delete ++ clear)) == [1, 2]
    end

    @tag ac: "test-flake-hardening-ets-scanner-excludes-helper-source"
    test "recognises the source of the shared helper module" do
      assert helper_source?(src(["defmodule Nebu.Test.Ets do", "  def delete_if_present(t), do: :ok", "end"]))
      refute helper_source?(src(["defmodule Nebu.Test.ServerName do", "end"]))
    end
  end

  # ---------------------------------------------------------------------------------------------------------------------------
  # 3. HELPER BEHAVIOUR
  # ---------------------------------------------------------------------------------------------------------------------------

  describe "Nebu.Test.Ets.delete_if_present/1" do
    @tag ac: "test-flake-hardening-ets-helper-absent-table"
    test "an absent table is not an error: returns :ok" do
      name = unique_table_name()
      assert :ets.whereis(name) == :undefined, "precondition: the table does not exist"

      assert Nebu.Test.Ets.delete_if_present(name) == :ok
    end

    @tag ac: "test-flake-hardening-ets-helper-present-table"
    test "a present table is deleted and the helper returns :ok" do
      name = unique_table_name()
      ^name = :ets.new(name, [:named_table, :public])
      true = :ets.insert(name, {:k, :v})
      assert :ets.whereis(name) != :undefined, "precondition: the table exists"

      assert Nebu.Test.Ets.delete_if_present(name) == :ok
      assert :ets.whereis(name) == :undefined, "the helper must delete the table"
    end

    @tag ac: "test-flake-hardening-ets-helper-only-named-table"
    test "deletes only the named table, not a neighbour" do
      target = unique_table_name()
      neighbour = unique_table_name()
      ^target = :ets.new(target, [:named_table, :public])
      ^neighbour = :ets.new(neighbour, [:named_table, :public])

      assert Nebu.Test.Ets.delete_if_present(target) == :ok

      assert :ets.whereis(target) == :undefined
      assert :ets.whereis(neighbour) != :undefined, "the helper deleted a table it was not asked to delete"
    end

    @tag ac: "test-flake-hardening-ets-helper-dead-owner-never-raises"
    test "smoke: a table whose owner has just been killed never makes the helper raise (#{@iterations} iterations)" do
      parent = self()

      for _ <- 1..@iterations do
        name = unique_table_name()

        owner =
          spawn(fn ->
            :ets.new(name, [:named_table, :public])
            send(parent, {:table_created, self()})

            receive do
              :stop -> :ok
            end
          end)

        receive do
          {:table_created, ^owner} -> :ok
        after
          5_000 -> flunk("the owner process did not create its table")
        end

        # No wait for the owner's DOWN, so the helper runs right after the kill, when the dead owner's named table may still be being freed.
        # This is a SMOKE test: it does not prove that the race window is hit (a naive `:ets.delete/1` without the rescue may pass as well).
        Process.exit(owner, :kill)

        assert Nebu.Test.Ets.delete_if_present(name) == :ok
      end
    end
  end

  describe "Nebu.Test.Ets.delete_if_present/1 - what is not swallowed" do
    @tag ac: "test-flake-hardening-ets-helper-live-foreign-owner-raises"
    test "a protected table of a LIVE foreign owner is still there after the call: the ArgumentError is re-raised" do
      parent = self()
      name = unique_table_name()

      owner =
        spawn(fn ->
          :ets.new(name, [:named_table, :protected])
          send(parent, {:table_created, self()})

          receive do
            :stop -> :ok
          end
        end)

      try do
        receive do
          {:table_created, ^owner} -> :ok
        after
          5_000 -> flunk("the owner process did not create its table")
        end

        assert Process.alive?(owner), "precondition: the owner is alive"
        assert :ets.info(name, :owner) == owner, "precondition: the table belongs to the foreign owner"

        assert_raise ArgumentError, fn -> Nebu.Test.Ets.delete_if_present(name) end
        assert :ets.whereis(name) != :undefined, "the foreign table must not have been deleted"
      after
        ref = Process.monitor(owner)
        send(owner, :stop)

        receive do
          {:DOWN, ^ref, :process, ^owner, _} -> :ok
        after
          5_000 -> Process.exit(owner, :kill)
        end
      end
    end

    @tag ac: "test-flake-hardening-ets-helper-rejects-non-table-argument"
    test "an argument that is neither an atom nor a reference raises FunctionClauseError" do
      # the argument comes through a function so that the compiler does not see the literal
      for bad <- [Enum.random(["not a table"]), Enum.random([42]), Enum.random([{:a, :b}])] do
        assert_raise FunctionClauseError, fn -> Nebu.Test.Ets.delete_if_present(bad) end
      end
    end
  end

  describe "Nebu.Test.Ets.clear_if_present/1" do
    @tag ac: "test-flake-hardening-ets2-helper-clear-absent-table"
    test "an absent table is not an error: returns :ok" do
      name = unique_table_name()
      assert :ets.whereis(name) == :undefined, "precondition: the table does not exist"

      assert clear_if_present(name) == :ok
      assert :ets.whereis(name) == :undefined, "the helper must not create the table"
    end

    @tag ac: "test-flake-hardening-ets2-helper-clear-present-table"
    test "a present table is emptied but not deleted, and the helper returns :ok" do
      name = unique_table_name()
      ^name = :ets.new(name, [:named_table, :public])
      true = :ets.insert(name, [{:k1, :v1}, {:k2, :v2}])
      assert :ets.info(name, :size) == 2, "precondition: the table holds two rows"

      assert clear_if_present(name) == :ok

      assert :ets.whereis(name) != :undefined, "the helper must not delete the table"
      assert :ets.info(name, :size) == 0, "the helper must empty the table"
    end

    @tag ac: "test-flake-hardening-ets2-helper-clear-only-named-table"
    test "empties only the named table, not a neighbour" do
      target = unique_table_name()
      neighbour = unique_table_name()
      ^target = :ets.new(target, [:named_table, :public])
      ^neighbour = :ets.new(neighbour, [:named_table, :public])
      true = :ets.insert(target, {:k, :v})
      true = :ets.insert(neighbour, {:k, :v})

      assert clear_if_present(target) == :ok

      assert :ets.info(target, :size) == 0
      assert :ets.info(neighbour, :size) == 1, "the helper emptied a table it was not asked to empty"
    end

    @tag ac: "test-flake-hardening-ets2-helper-clear-reference-table"
    test "an unnamed table is addressed by its reference: emptied, still present, :ok" do
      tab = :ets.new(:ets_cleanup_guard_unnamed, [:public])
      true = :ets.insert(tab, {:k, :v})

      assert clear_if_present(tab) == :ok

      assert :ets.info(tab, :size) == 0
      assert :ets.info(tab, :id) != :undefined, "the helper must not delete the table"
    end

    @tag ac: "test-flake-hardening-ets2-helper-clear-dead-owner-never-raises"
    test "smoke: a table whose owner has just been killed never makes the helper raise (#{@iterations} iterations)" do
      parent = self()

      for _ <- 1..@iterations do
        name = unique_table_name()

        owner =
          spawn(fn ->
            :ets.new(name, [:named_table, :public])
            :ets.insert(name, {:k, :v})
            send(parent, {:table_created, self()})

            receive do
              :stop -> :ok
            end
          end)

        receive do
          {:table_created, ^owner} -> :ok
        after
          5_000 -> flunk("the owner process did not create its table")
        end

        # No wait for the owner's DOWN, so the helper runs right after the kill, when the dead owner's named table may still be being freed.
        # This is a SMOKE test: it does not prove that the race window is hit (a naive `:ets.delete_all_objects/1` without the rescue may
        # pass as well).
        Process.exit(owner, :kill)

        assert clear_if_present(name) == :ok
      end
    end
  end

  describe "Nebu.Test.Ets.clear_if_present/1 - what is not swallowed" do
    @tag ac: "test-flake-hardening-ets2-helper-clear-live-foreign-owner-raises"
    test "a protected table of a LIVE foreign owner keeps its rows: the ArgumentError is re-raised" do
      parent = self()
      name = unique_table_name()

      owner =
        spawn(fn ->
          :ets.new(name, [:named_table, :protected])
          :ets.insert(name, {:k, :v})
          send(parent, {:table_created, self()})

          receive do
            :stop -> :ok
          end
        end)

      try do
        receive do
          {:table_created, ^owner} -> :ok
        after
          5_000 -> flunk("the owner process did not create its table")
        end

        assert Process.alive?(owner), "precondition: the owner is alive"
        assert :ets.info(name, :owner) == owner, "precondition: the table belongs to the foreign owner"

        assert_raise ArgumentError, fn -> clear_if_present(name) end
        assert :ets.info(name, :size) == 1, "the foreign table must not have been emptied"
      after
        ref = Process.monitor(owner)
        send(owner, :stop)

        receive do
          {:DOWN, ^ref, :process, ^owner, _} -> :ok
        after
          5_000 -> Process.exit(owner, :kill)
        end
      end
    end

    @tag ac: "test-flake-hardening-ets2-helper-clear-rejects-non-table-argument"
    test "an argument that is neither an atom nor a reference raises FunctionClauseError" do
      # the argument comes through a function so that the compiler does not see the literal
      for bad <- [Enum.random(["not a table"]), Enum.random([42]), Enum.random([{:a, :b}])] do
        assert_raise FunctionClauseError, fn -> clear_if_present(bad) end
      end
    end
  end

  # ---------------------------------------------------------------------------------------------------------------------------
  # helpers
  # ---------------------------------------------------------------------------------------------------------------------------

  defp unique_table_name, do: :"ets_cleanup_guard_#{System.unique_integer([:positive])}"

  defp src(lines), do: Enum.join(lines, "\n")

  # `Nebu.Test.Ets.clear_if_present/1` is called through the module name held in a function: the suite compiles with
  # `--warnings-as-errors`, and a remote call that the compiler can resolve statically is checked at compile time.
  defp clear_if_present(table), do: apply(helper_module(), :clear_if_present, [table])

  defp helper_module, do: Nebu.Test.Ets

  # Every `{file, line_no, text}` of a check-then-`op` in server/test (`op`: `:delete` or `:delete_all_objects`).
  defp pin_hits(op) do
    files = test_files()
    assert files != [], "the scan found no test files under #{test_root()}: the pin would pass vacuously"

    for file <- files,
        source = File.read!(file),
        not helper_source?(source),
        line_no <- offenders(source, op) do
      {file, line_no, source |> String.split("\n") |> Enum.at(line_no - 1) |> String.trim()}
    end
  end

  defp pin_listing(hits) do
    Enum.map_join(hits, "\n", fn {file, line_no, text} ->
      "  server/test/#{Path.relative_to(file, test_root())}:#{line_no}  #{text}"
    end)
  end

  defp test_root, do: Path.expand("../..", __DIR__)

  defp test_files do
    pin = Path.expand(@pin_file)

    [test_root(), "**", "*.{ex,exs}"]
    |> Path.join()
    |> Path.wildcard()
    |> Enum.map(&Path.expand/1)
    |> Enum.reject(&(&1 == pin))
    |> Enum.sort()
  end

  # The one shared helper is allowed to contain the delete (inside its rescue).
  defp helper_source?(source), do: Regex.match?(~r/^\s*defmodule\s+Nebu\.Test\.Ets\s+do/m, source)

  # `:ets.info(X) != :undefined` / `:ets.whereis(X) != :undefined`; X is a single argument (no comma: `:ets.info(tab, :size)` is not a presence
  # check). The rest of the line is captured to look for `, do: :ets.delete(X)` / a trailing `do`.
  defp check_re, do: ~r/:ets\.(?:info|whereis)\(([^(),]+)\)\s*!=\s*:undefined(.*)$/

  # `op`: `:delete` (`:ets.delete/1`), `:delete_all_objects` (`:ets.delete_all_objects/1`) or `:any` (either).
  defp op_pattern(:delete), do: "delete"
  defp op_pattern(:delete_all_objects), do: "delete_all_objects"
  defp op_pattern(:any), do: "delete(?:_all_objects)?"

  # Line numbers (1-based) of every check-then-`op` of the SAME table in `source`.
  defp offenders(source, op \\ :any) do
    lines =
      source
      |> String.split("\n")
      |> blank_heredocs()
      |> Enum.map(&strip_comment/1)

    indexed = Enum.with_index(lines, 1)

    for {line, no} <- indexed,
        [_, table, rest] <- Regex.scan(check_re(), line),
        deletes_table?(String.trim(table), rest, Enum.drop(lines, no), op) do
      no
    end
  end

  # `rest` = what follows the check on the same line; `following` = the lines after it.
  defp deletes_table?(table, rest, following, op) do
    delete = Regex.compile!(":ets\\.#{op_pattern(op)}\\(\\s*" <> Regex.escape(table) <> "\\s*\\)")

    cond do
      # single line: `if cond, do: :ets.delete(tab)` / `if(cond, do: :ets.delete(tab))`
      Regex.match?(~r/^\s*,\s*do:/, rest) -> Regex.match?(delete, rest)
      # `if cond,` with `do: :ets.delete(tab)` on the NEXT line
      Regex.match?(~r/^\s*\)?\s*,\s*$/, rest) ->
        case Enum.drop_while(following, &(String.trim(&1) == "")) do
          [next | _] -> Regex.match?(~r/^\s*do:/, next) and Regex.match?(delete, next)
          [] -> false
        end

      # multi-line: `if cond do` ... `end`
      Regex.match?(~r/^\s*\)?\s*do\s*$/, rest) -> following |> block_lines() |> Enum.any?(&Regex.match?(delete, &1))
      true -> false
    end
  end

  # Lines up to the first line that is just `end` (bounded: a cleanup block is a few lines).
  defp block_lines(following) do
    following
    |> Enum.take(12)
    |> Enum.take_while(&(String.trim(&1) != "end"))
  end

  # Docs and heredocs are blanked (line numbers are kept): they may quote the pattern.
  defp blank_heredocs(lines) do
    {out, _in_doc?} =
      Enum.map_reduce(lines, false, fn line, in_doc? ->
        marks = length(String.split(line, ~s("""))) - 1
        next = if rem(marks, 2) == 1, do: not in_doc?, else: in_doc?
        {if(in_doc? or marks > 0, do: "", else: line), next}
      end)

    out
  end

  # Drops a trailing `# comment` (a `#` inside a double-quoted string is kept).
  defp strip_comment(line) do
    case Regex.run(~r/^((?:[^"#]|"(?:[^"\\]|\\.)*")*)#.*$/, line) do
      [_, code] -> code
      nil -> line
    end
  end
end
