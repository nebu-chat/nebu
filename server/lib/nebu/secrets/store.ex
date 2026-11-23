defmodule Nebu.Secrets.Store do
  @moduledoc """
  Behaviour of a secret store (ADR-033 §3, AC8). `Nebu.Secrets.Store.Env` and
  `Nebu.Secrets.Store.Db` implement it; the resolution chain (which stores, in which order)
  is configuration (`Nebu.Secrets.Config.stores/0`), not code in `Nebu.Secrets.fetch/1`.

    * `id/0` - short atom naming the store (`:env`, `:db`); also the key of the store's entry
      in the `Nebu.Secrets.Cache`.
    * `snapshot/0` - loads the store's RAW state, which is what the cache holds: for ENV the
      parsed name -> variable-name mapping (never a value), for the DB the ciphertext and
      metadata of the ACTIVE versions. `{:error, :unavailable}` when the store cannot be read.
    * `resolve/2` - looks one registered secret name up in a snapshot.
  """

  @typedoc """
  A resolved secret. `fingerprint` is the keyed HMAC-SHA256 (truncated, key derived from the SecretBox keyring) of the cleartext (stored with the
  version for the DB, computed at call time for ENV; `nil` if it cannot be known). `read` is
  a thunk returning the cleartext (ENV) or decrypting the ciphertext (DB). Resolutions are
  internal to `Nebu.Secrets`; they never leave it, and never reach a log line. `created_at` (optional, `nil` for ENV)
  is the creation time of the active version; `Nebu.Secrets.status/1` exposes it.
  """
  @type resolution :: %{
          optional(:created_at) => DateTime.t() | nil,
          source: atom(),
          version: pos_integer() | nil,
          fingerprint: String.t() | nil,
          not_after: DateTime.t() | nil,
          read: (-> {:ok, binary()} | {:error, :decrypt_failed})
        }

  @callback id() :: atom()
  @callback snapshot() :: {:ok, term()} | {:error, :unavailable}
  @callback resolve(name :: String.t(), snapshot :: term()) ::
              {:ok, resolution()} | :not_set | {:error, :unreadable | :unavailable}
end
