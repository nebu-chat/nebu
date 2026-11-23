defmodule Nebu.Secrets.CacheSupervisor do
  @moduledoc """
  Dedicated child supervisor for `Nebu.Secrets.Cache`, started UNCONDITIONALLY by
  `Nebu.Application` (same placement rule as `Nebu.Media.Config.Supervisor` /
  `Nebu.Media.StorageConfig.Supervisor`): the cache must be a genuinely supervised,
  always-running process so a crash repopulates it, and cluster-wide invalidation must work
  without a restart.

  It has its own generous restart intensity instead of the root supervisor's default
  (`max_restarts: 3, max_seconds: 5`): the cache tests kill the process repeatedly, and a
  crash-looping cache must not take the whole `:nebu` application down - `Nebu.Secrets`
  keeps working without the cache (direct snapshot load), so the blast radius of this one
  child is deliberately confined here.
  """
  use Supervisor

  def start_link(_opts \\ []), do: Supervisor.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    Supervisor.init([Nebu.Secrets.Cache], strategy: :one_for_one, max_restarts: 1000, max_seconds: 5)
  end
end
