defmodule Nebu.Secrets.Secret do
  @moduledoc """
  The value returned by `Nebu.Secrets.fetch/1`: a redacted handle to a secret's cleartext.

  The cleartext is reachable ONLY via `expose/1`. It is held in a closure (not in a struct
  field), so `inspect/2` (also with `structs: false`), `Map.from_struct/1`, `:io_lib` `~p`,
  `Logger` metadata and GenServer crash reports print `#Function<...>` / `[REDACTED]` and
  never the value. `Inspect` and `String.Chars` are redacted explicitly.

  (A closure can still be serialised with `:erlang.term_to_binary/1`; that cannot be
  redacted by design and nothing in Nebu does it with a `Secret`.)
  """

  @enforce_keys [:name, :exposer]
  defstruct [:name, :exposer]

  @type t :: %__MODULE__{name: String.t(), exposer: (-> binary())}

  @doc false
  @spec new(String.t(), binary()) :: t()
  def new(name, value) when is_binary(name) and is_binary(value) do
    %__MODULE__{name: name, exposer: fn -> value end}
  end

  @doc "Returns the cleartext. The only way to obtain it from a `%Secret{}`."
  @spec expose(t()) :: binary()
  def expose(%__MODULE__{exposer: exposer}) when is_function(exposer, 0), do: exposer.()

  defimpl Inspect do
    def inspect(%{name: name}, _opts), do: "#Nebu.Secrets.Secret<name: #{name}, value: [REDACTED]>"
  end

  defimpl String.Chars do
    def to_string(_secret), do: "[REDACTED]"
  end
end
