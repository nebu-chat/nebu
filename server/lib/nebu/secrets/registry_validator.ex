defmodule Nebu.Secrets.Registry.Validator do
  @moduledoc """
  Pure validation of secret declarations (AC1). Lives in its own module so that
  `Nebu.Secrets.Registry` can validate its declaration list at COMPILE time (in its module
  body) with the very same rules that `Nebu.Secrets.Registry.validate/1` applies at runtime.

  A declaration is a map `%{name:, type:, max_size:, label:, required:}` (optional
  `required_by`). Names are exactly `module.function.name`: `module` / `function` match
  `[a-z0-9]+`, `name` matches `[a-z0-9]+([_-][a-z0-9]+)*`.
  """

  @name_regex ~r/\A[a-z0-9]+\.[a-z0-9]+\.[a-z0-9]+(?:[_-][a-z0-9]+)*\z/
  @types [:string, :pem]

  @doc "True for a binary that is a syntactically valid secret name (never raises)."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name), do: Regex.match?(@name_regex, name)
  def valid_name?(_), do: false

  @doc "Name normalisation used for collision detection and ENV lookups: `-` -> `_`."
  @spec normalise(String.t()) :: String.t()
  def normalise(name) when is_binary(name), do: String.replace(name, "-", "_")

  @doc "`:ok | {:error, reason}` over a declaration list. The reason names the offending secret name only."
  @spec validate(term()) :: :ok | {:error, term()}
  def validate(declarations) when is_list(declarations) do
    with :ok <- each_declaration(declarations) do
      uniqueness(declarations)
    end
  end

  def validate(_), do: {:error, :declarations_not_a_list}

  @doc "Like `validate/1` but raises `ArgumentError` on an invalid list."
  @spec validate!(term()) :: :ok
  def validate!(declarations) do
    case validate(declarations) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "invalid secret declarations: #{inspect(reason)}"
    end
  end

  defp each_declaration(declarations) do
    Enum.reduce_while(declarations, :ok, fn decl, :ok ->
      case check(decl) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp check(%{name: name} = decl) do
    cond do
      not valid_name?(name) -> {:error, {:invalid_name, name}}
      Map.get(decl, :type) not in @types -> {:error, {:invalid_type, name}}
      not (is_integer(Map.get(decl, :max_size)) and Map.get(decl, :max_size) > 0) -> {:error, {:invalid_max_size, name}}
      not is_binary(Map.get(decl, :label)) -> {:error, {:invalid_label, name}}
      not is_boolean(Map.get(decl, :required)) -> {:error, {:invalid_required, name}}
      true -> :ok
    end
  end

  defp check(_other), do: {:error, :invalid_declaration}

  defp uniqueness(declarations) do
    names = Enum.map(declarations, & &1.name)

    case names -- Enum.uniq(names) do
      [dup | _] ->
        {:error, {:duplicate_name, dup}}

      [] ->
        normalised = Enum.map(names, &normalise/1)

        case normalised -- Enum.uniq(normalised) do
          [] -> :ok
          [collision | _] -> {:error, {:name_collision, collision}}
        end
    end
  end
end
