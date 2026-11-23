defmodule Nebu.Secrets.Config do
  @moduledoc """
  Runtime switches of `Nebu.Secrets`, read from `Application.get_env(:nebu, :secrets, [])`
  (populated in `config/runtime.exs` from `SECRETS_ALLOW_ENV_OVERWRITE`,
  `SECRETS_ALLOW_READ` and `NEBU_DEPLOYMENT_POSTURE`):

    * `allow_env_overwrite:` - boolean, default `false`. `true` flips the default resolution
      chain from `[Env, Db]` (ENV wins) to `[Db, Env]` (the DB's active version wins).
    * `allow_read:` - boolean, default `false`. Gates `Nebu.Secrets.reveal/2`.
    * `posture:` - the raw `NEBU_DEPLOYMENT_POSTURE` string (`"compliance"` | `"normal"`,
      case-insensitive) or `nil` when unset.
    * `stores:` - explicit ordered store-module list; overrides the default chain.

  Every flag is strict: only the boolean `true` enables it.
  """

  alias Nebu.Secrets.Store.{Db, Env}

  @spec allow_env_overwrite?() :: boolean()
  def allow_env_overwrite?, do: get(:allow_env_overwrite) == true

  @spec allow_read?() :: boolean()
  def allow_read?, do: get(:allow_read) == true

  @doc "The ordered resolution chain (first store that has the secret wins)."
  @spec stores() :: [module()]
  def stores do
    case get(:stores) do
      stores when is_list(stores) -> stores
      _ -> if allow_env_overwrite?(), do: [Db, Env], else: [Env, Db]
    end
  end

  @doc "The raw configured posture string, or `nil` when unset/blank."
  @spec posture() :: String.t() | nil
  def posture do
    case get(:posture) do
      nil -> nil
      "" -> nil
      other -> other
    end
  end

  @doc """
  `:compliance | :normal | :invalid` for the configured posture. UNSET counts as `:compliance`
  (fail closed, ADR-033 §4).
  """
  @spec posture_kind() :: :compliance | :normal | :invalid
  def posture_kind do
    case posture() do
      nil ->
        :compliance

      value when is_binary(value) ->
        case String.downcase(value) do
          "compliance" -> :compliance
          "normal" -> :normal
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  @doc "True for the compliance posture, and when the posture is unset or invalid (fail closed)."
  @spec compliance_posture?() :: boolean()
  def compliance_posture?, do: posture_kind() != :normal

  defp get(key) do
    case Application.get_env(:nebu, :secrets, []) do
      config when is_list(config) -> Keyword.get(config, key)
      _ -> nil
    end
  end
end
