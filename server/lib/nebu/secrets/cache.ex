defmodule Nebu.Secrets.Cache do
  @moduledoc """
  ETS cache of the RAW store snapshots of `Nebu.Secrets` (ADR-033 §5, AC9) - structured like
  `Nebu.Media.StorageConfig`:

    * a named, `:protected` ETS table `:nebu_secrets_cache` (`read_concurrency: true`) owned by
      this GenServer; readers do `:ets.lookup/2`, only the owner writes;
    * the GenServer joins the `:pg` group `"nebu_secrets"`; `{:invalidate_secrets}` (sent by
      `invalidate_all/0` on every `put`/`revoke`, cluster-wide) clears the table;
    * a 60 s TTL tick clears the table too, so a partitioned node cannot serve stale rows
      indefinitely;
    * supervised under `Nebu.Secrets.CacheSupervisor`, started unconditionally by
      `Nebu.Application`.

  ## What is cached

  Only what a store's `snapshot/0` returns: the ENV store's parsed name -> variable-name
  mapping (never a value, never a file content, never a fingerprint) and the DB store's raw
  rows of the ACTIVE versions (ciphertext + metadata). NEVER a cleartext - the table is
  VM-globally readable. Decryption happens per `Nebu.Secrets.fetch/1`.

  ## Races

  Snapshots are loaded by the CALLER (a slow database never blocks the cache process) and
  inserted via a synchronous call carrying the cache generation read before the load. An
  invalidation bumps the generation, so a snapshot that was loaded before an invalidation is
  discarded instead of resurrecting stale rows.

  `Nebu.Secrets` keeps working while the table is absent (cache crashed / restarting): the
  snapshot is then loaded directly from the store and simply not cached.
  """

  use GenServer

  @table :nebu_secrets_cache
  @pg_group "nebu_secrets"
  @ttl_ms 60_000
  @generation_key :__generation__

  # ── Public API ────────────────────────────────────────────────────────────

  @doc "The `:pg` group used for cluster-wide invalidation (ADR-020)."
  @spec pg_group() :: String.t()
  def pg_group, do: @pg_group

  @doc """
  The snapshot of `store`, from the cache when present, else loaded from the store (and
  cached on success). `{:error, :unavailable}` when the store cannot be read.
  """
  @spec snapshot(module()) :: {:ok, term()} | {:error, :unavailable}
  def snapshot(store) when is_atom(store) do
    id = store.id()

    case lookup(id) do
      {:hit, snapshot} -> {:ok, snapshot}
      {:miss, generation} -> load_and_cache(store, id, generation)
      :no_table -> store.snapshot()
    end
  end

  @doc """
  Drops every cached snapshot on this node (synchronously) and tells every OTHER cache in the
  cluster to do the same via `:pg`. Called after a committed `put`/`revoke`.
  """
  @spec invalidate_all() :: :ok
  def invalidate_all do
    local = Process.whereis(__MODULE__)

    try do
      GenServer.call(__MODULE__, :invalidate)
    catch
      :exit, _ -> :ok
    end

    try do
      for pid <- :pg.get_members(@pg_group), pid != local do
        send(pid, {:invalidate_secrets})
      end
    catch
      _, _ -> :ok
    end

    :ok
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # ── Reading (caller process) ──────────────────────────────────────────────

  defp lookup(id) do
    case :ets.lookup(@table, id) do
      [{^id, snapshot}] ->
        {:hit, snapshot}

      [] ->
        case :ets.lookup(@table, @generation_key) do
          [{@generation_key, generation}] -> {:miss, generation}
          [] -> :no_table
        end
    end
  rescue
    ArgumentError -> :no_table
  end

  defp load_and_cache(store, id, generation) do
    case store.snapshot() do
      {:ok, snapshot} = ok ->
        try do
          GenServer.call(__MODULE__, {:put, id, generation, snapshot})
        catch
          :exit, _ -> :ok
        end

        ok

      other ->
        other
    end
  end

  # ── GenServer ─────────────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    ensure_pg()
    :pg.join(@pg_group, self())
    ensure_table()
    # Monotonic ACROSS restarts of this process: a snapshot loaded before a crash (or before an
    # invalidation) carries an older generation and can never be inserted by the successor.
    :ets.insert(@table, {@generation_key, next_generation()})
    schedule_ttl_tick()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call({:put, id, generation, snapshot}, _from, state) do
    if current_generation() == generation, do: :ets.insert(@table, {id, snapshot})
    {:reply, :ok, state}
  end

  def handle_call(:invalidate, _from, state) do
    clear()
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:invalidate_secrets}, state) do
    clear()
    {:noreply, state}
  end

  def handle_info(:ttl_tick, state) do
    clear()
    schedule_ttl_tick()
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp clear do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, {@generation_key, next_generation()})
  end

  defp next_generation, do: System.unique_integer([:positive, :monotonic])

  defp current_generation, do: :ets.lookup_element(@table, @generation_key, 2)

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined -> :ets.new(@table, [:set, :protected, :named_table, read_concurrency: true])
      _ -> :ok
    end
  end

  defp schedule_ttl_tick, do: Process.send_after(self(), :ttl_tick, @ttl_ms)

  defp ensure_pg do
    case :pg.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      _ -> :ok
    end
  end
end
