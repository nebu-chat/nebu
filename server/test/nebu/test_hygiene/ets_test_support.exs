defmodule Nebu.Test.Ets do
  @moduledoc """
  Shared test helper (bugfixes `test-flake-hardening-ets` and `test-flake-hardening-ets2`): delete or empty an ETS table without a
  check-then-act race.

  `if :ets.info(tab) != :undefined, do: :ets.delete(tab)` is a TOCTOU: the named table of a dead owner process is freed
  asynchronously, so `on_exit` (which runs in ANOTHER process after the test process exited) can see the table with
  `:ets.info/1` while `:ets.delete/1` already finds it gone and raises `ArgumentError`. `:ets.delete_all_objects/1` raises the
  same `ArgumentError` on such a table, so `if :ets.whereis(tab) != :undefined, do: :ets.delete_all_objects(tab)` is the same race.
  The desired end state of a delete cleanup is "table absent", of a clear cleanup "table empty or absent"; an absent table is
  not an error.

    * `delete_if_present/1` - the table is gone afterwards;
    * `clear_if_present/1` - the table is empty afterwards if it was present (it is NOT deleted, and never created).

  Loaded once from `test/test_helper.exs`. The file name ends with `ets_test_support.exs`, a suffix listed in
  `test_ignore_filters` of `mix.exs`, so the test runner does not treat this support file as a test file.
  """

  @doc """
  Deletes the table `table` (a name or a reference) and returns `:ok`.

  What is swallowed (returns `:ok`):

    * a table that does not exist: never created, already deleted, or being freed after its owner died
      (this includes any atom that names no table, e.g. `nil`);
    * a table that exists but is owned by the calling process or by a DEAD process (the owner is about to take it with it).

  What is NOT swallowed:

    * an argument that is neither an atom nor a reference: `FunctionClauseError`;
    * a table that exists, is owned by ANOTHER LIVE process and cannot be deleted by the caller (protected or private table):
      the `ArgumentError` of `:ets.delete/1` is re-raised, because the table is still there and the cleanup did not happen.
  """
  @spec delete_if_present(atom() | :ets.tid()) :: :ok
  def delete_if_present(table) when is_atom(table) or is_reference(table) do
    apply_if_present(table, &:ets.delete/1)
  end

  @doc """
  Empties the table `table` (a name or a reference; the table itself stays) and returns `:ok`.

  Same contract as `delete_if_present/1`, with `:ets.delete_all_objects/1` as the operation. An absent table is NOT created.

  What is swallowed (returns `:ok`):

    * a table that does not exist: never created, already deleted, or being freed after its owner died
      (this includes any atom that names no table, e.g. `nil`);
    * a table that exists but is owned by the calling process or by a DEAD process (the owner is about to take it with it).

  What is NOT swallowed:

    * an argument that is neither an atom nor a reference: `FunctionClauseError`;
    * a table that exists, is owned by ANOTHER LIVE process and cannot be modified by the caller (protected or private table):
      the `ArgumentError` of `:ets.delete_all_objects/1` is re-raised, because the table still holds its rows and the cleanup
      did not happen.
  """
  @spec clear_if_present(atom() | :ets.tid()) :: :ok
  def clear_if_present(table) when is_atom(table) or is_reference(table) do
    apply_if_present(table, &:ets.delete_all_objects/1)
  end

  # Applies `fun` (`:ets.delete/1` or `:ets.delete_all_objects/1`) to `table` and returns `:ok`; the ArgumentError of a table that
  # vanished (or is about to vanish with its dead owner) is swallowed, the one of a live foreign owner is re-raised.
  defp apply_if_present(table, fun) do
    fun.(table)
    :ok
  rescue
    error in ArgumentError ->
      # `:ets.info(table, :owner)` returns `:undefined` for an absent table (it does not raise), so this lookup is race-safe.
      case :ets.info(table, :owner) do
        owner when is_pid(owner) and owner != self() ->
          if Process.alive?(owner), do: reraise(error, __STACKTRACE__), else: :ok

        _absent_or_own_or_dead ->
          :ok
      end
  end
end
