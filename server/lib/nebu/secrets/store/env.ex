defmodule Nebu.Secrets.Store.Env do
  @moduledoc """
  ENV store of `Nebu.Secrets` (ADR-033 §3, AC5).

  Secrets are provided as `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME...>`:

    * the variable is split on `_`; parts 1/2 must be `SECRETS` / `VAL`, part 3 is the module,
      part 4 the function, the remainder (joined with `_`) the name - all lower-cased;
    * `_` in the variable matches `_` OR `-` in a registered name;
    * a variable ending in `_FILE` is first tried unstripped (an exactly registered name wins,
      e.g. a registered `...exact_file`), else the stripped name must be registered; the file's
      content is the value, with ONE trailing `\\n` / `\\r\\n` removed (nothing else);
    * when both `X` and `X_FILE` are set, `_FILE` wins;
    * an empty value (or an empty file) counts as unset;
    * `SECRETS_ALLOW_ENV_OVERWRITE`, `SECRETS_ALLOW_READ` and any variable that does not start
      with the exact upper-case prefix `SECRETS_VAL_` are never treated as secrets;
    * a `SECRETS_VAL_*` variable that maps to no registered secret is ignored (the startup scan
      in `Nebu.Secrets.Boot.verify!/0` warns, naming the variable ONLY).

  An unreadable `_FILE` of a registered secret resolves to `{:error, :unreadable}`: it never
  falls through to a plain variable or to another store (no silent credential substitution).
  The log line names only the variable - never the path, the file content or a value.

  The resolution's `fingerprint` is the keyed fingerprint of the value, or `nil` when no root secret
  (keyring) is configured: an ENV-only installation without `NEBU_INTERNAL_SECRET` still resolves its
  values (`Nebu.Secrets.fingerprint_or_nil/1`).

  The cached snapshot is only the name -> variable-name mapping; the value (or the file) is
  read at `resolve/2` time. Test seams: `Application.get_env(:nebu, :secrets_env_reader)`
  (0-arity, returns a `%{String => String}` map; default `System.get_env/0`) and
  `:secrets_file_reader` (arity 1, default `File.read/1`).
  """

  @behaviour Nebu.Secrets.Store

  require Logger

  alias Nebu.Secrets.Registry

  @prefix "SECRETS_VAL_"

  @impl Nebu.Secrets.Store
  def id, do: :env

  @impl Nebu.Secrets.Store
  def snapshot do
    %{mapped: mapped} = scan(env_map())
    {:ok, mapped}
  rescue
    _ -> {:error, :unavailable}
  end

  @impl Nebu.Secrets.Store
  def resolve(name, mapping) when is_binary(name) and is_map(mapping) do
    case Map.fetch(mapping, name) do
      :error -> :not_set
      {:ok, vars} -> resolve_vars(vars)
    end
  end

  @doc """
  Classifies every `SECRETS_VAL_*` variable of `env` (a `%{String => String}` map):
  `%{mapped: %{secret_name => %{plain: var | nil, file: var | nil}}, unmapped: [var]}`.
  Never looks at a value and never reads a file.
  """
  @spec scan(map()) :: %{mapped: map(), unmapped: [String.t()]}
  def scan(env) when is_map(env) do
    env
    |> Map.keys()
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, @prefix)))
    |> Enum.sort()
    |> Enum.reduce(%{mapped: %{}, unmapped: []}, fn var, acc ->
      case classify(var) do
        {:ok, name, kind} ->
          mapped = Map.update(acc.mapped, name, %{plain: nil, file: nil} |> Map.put(kind, var), &Map.put(&1, kind, var))
          %{acc | mapped: mapped}

        :unmapped ->
          %{acc | unmapped: [var | acc.unmapped]}
      end
    end)
    |> then(fn acc -> %{acc | unmapped: Enum.reverse(acc.unmapped)} end)
  end

  @doc "The environment as a `%{String => String}` map (honours the `:secrets_env_reader` seam)."
  @spec env_map() :: map()
  def env_map do
    case Application.get_env(:nebu, :secrets_env_reader) do
      reader when is_function(reader, 0) -> reader.()
      _ -> System.get_env()
    end
  end

  # ── classification ────────────────────────────────────────────────────────

  # Exact match first (the unstripped name), then - for `_FILE` variables - the stripped one.
  defp classify(var) do
    case parse(var) do
      {:ok, parts} ->
        case registered(parts) do
          {:ok, name} -> {:ok, name, :plain}
          :error -> classify_file(parts)
        end

      :error ->
        :unmapped
    end
  end

  defp classify_file(parts) do
    case List.last(parts.rest) do
      "FILE" when length(parts.rest) >= 2 ->
        case registered(%{parts | rest: Enum.drop(parts.rest, -1)}) do
          {:ok, name} -> {:ok, name, :file}
          :error -> :unmapped
        end

      _ ->
        :unmapped
    end
  end

  defp parse(var) do
    case String.split(var, "_") do
      ["SECRETS", "VAL", module, function | rest] when module != "" and function != "" and rest != [] ->
        {:ok, %{module: module, function: function, rest: rest}}

      _ ->
        :error
    end
  end

  defp registered(%{module: module, function: function, rest: rest}) do
    candidate = String.downcase(module) <> "." <> String.downcase(function) <> "." <> String.downcase(Enum.join(rest, "_"))

    case Registry.lookup_normalised(candidate) do
      {:ok, entry} -> {:ok, entry.name}
      :error -> :error
    end
  end

  # ── resolution ────────────────────────────────────────────────────────────

  defp resolve_vars(%{plain: plain, file: file}) do
    case file && read_var(file) do
      path when is_binary(path) and path != "" -> resolve_file(file, path)
      _ -> resolve_plain(plain)
    end
  end

  defp resolve_plain(nil), do: :not_set

  defp resolve_plain(var) do
    case read_var(var) do
      value when is_binary(value) and value != "" -> {:ok, resolution(value)}
      _ -> :not_set
    end
  end

  defp resolve_file(var, path) do
    case file_reader().(path) do
      {:ok, content} when is_binary(content) ->
        case strip_newline(content) do
          "" -> :not_set
          value -> {:ok, resolution(value)}
        end

      _ ->
        # Only the variable is named: never the path, the file content or an OS error text.
        Logger.warning("Nebu.Secrets.Store.Env: secret file unreadable variable=#{var}")
        {:error, :unreadable}
    end
  end

  defp resolution(value) do
    %{
      source: :env,
      version: nil,
      fingerprint: Nebu.Secrets.fingerprint_or_nil(value),
      not_after: nil,
      read: fn -> {:ok, value} end
    }
  end

  defp strip_newline(content) do
    cond do
      String.ends_with?(content, "\r\n") -> binary_part(content, 0, byte_size(content) - 2)
      String.ends_with?(content, "\n") -> binary_part(content, 0, byte_size(content) - 1)
      true -> content
    end
  end

  defp read_var(var) do
    case Application.get_env(:nebu, :secrets_env_reader) do
      reader when is_function(reader, 0) -> Map.get(reader.(), var)
      _ -> System.get_env(var)
    end
  end

  defp file_reader do
    case Application.get_env(:nebu, :secrets_file_reader) do
      reader when is_function(reader, 1) -> reader
      _ -> &File.read/1
    end
  end
end
