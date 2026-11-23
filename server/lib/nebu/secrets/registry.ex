defmodule Nebu.Secrets.Registry do
  @moduledoc """
  Compile-time registry of the secrets Nebu knows about (ADR-033 §1, AC1).

  Every secret is declared once with `name` (`module.function.name`), `type`
  (`:string | :pem`), `max_size` (bytes of cleartext), `label`, `required` and an optional
  `required_by`. Writing, reading or revoking an unregistered name is rejected by
  `Nebu.Secrets`.

  The shipped declaration list is validated at COMPILE time (`validate!/1` in the module
  body): an invalid name, a duplicate, or two names that collide after `-` -> `_`
  normalisation fail the build.

  Production secrets: `media.storage.access_key_id` and `media.storage.secret_access_key` (the S3 / MinIO
  credentials of `Nebu.Media.StorageConfig`, story `media-storage-consumes-secrets`). Test-only declarations
  come from `Application.compile_env(:nebu, :secrets_extra_declarations, [])`, which is set in
  `config/test.exs` ONLY, so they are never compiled into a dev or prod build.
  """

  alias Nebu.Secrets.Registry.Validator

  defmodule Entry do
    @moduledoc "One registered secret."
    @enforce_keys [:name, :type, :max_size, :label, :required]
    defstruct [:name, :type, :max_size, :label, :required, :required_by]

    @type t :: %__MODULE__{
            name: String.t(),
            type: :string | :pem,
            max_size: pos_integer(),
            label: String.t(),
            required: boolean(),
            required_by: term()
          }
  end

  # Production declarations. Consumers register their secrets here, one story each.
  #
  # media-storage-consumes-secrets: the S3 / MinIO credentials of the media storage target (module `media`, function
  # `storage`). The names use the S3 vocabulary of the cloud consoles and the OpenTofu outputs; the ENV forms are
  # SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID[_FILE] / SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY[_FILE]. `required`: the
  # media storage cannot be used without them (the operational path fails closed, see StorageConfig.request_target/0).
  @production_declarations [
    %{name: "media.storage.access_key_id", type: :string, max_size: 4096, label: "Media storage access key ID", required: true},
    %{name: "media.storage.secret_access_key", type: :string, max_size: 4096, label: "Media storage secret access key", required: true}
  ]

  # The two demo secrets of the Playwright scenarios of the Secrets admin page (secrets-admin-ui). Compiled in ONLY when the image
  # is built with NEBU_E2E_SECRETS_DECLARATIONS=true (build arg of server/Dockerfile, passed by the dev/e2e docker-compose.yml);
  # every other build, a production image included, gets an empty list. The env var is read in config/config.exs
  # (`:secrets_e2e_declarations`) and consumed via `Application.compile_env/3`, which Mix tracks: flipping the variable
  # recompiles this module (a bare `System.get_env/1` in a module attribute would be invisible build-cache state).
  @e2e_declarations if(
                      Application.compile_env(:nebu, :secrets_e2e_declarations, false),
                      do: [
                        %{name: "e2e.secretsui.demo_key", type: :string, max_size: 4096, label: "E2E demo key", required: false},
                        %{name: "e2e.secretsui.env_key", type: :string, max_size: 4096, label: "E2E environment key", required: false}
                      ],
                      else: []
                    )

  @declarations @production_declarations ++ @e2e_declarations ++ Application.compile_env(:nebu, :secrets_extra_declarations, [])

  Validator.validate!(@declarations)

  @entries Enum.map(@declarations, fn decl ->
             struct!(Entry, Map.take(decl, [:name, :type, :max_size, :label, :required, :required_by]))
           end)

  @by_name Map.new(@entries, &{&1.name, &1})
  @by_normalised Map.new(@entries, &{Validator.normalise(&1.name), &1})

  @doc "All registered entries (declaration order)."
  @spec all() :: [Entry.t()]
  def all, do: @entries

  @doc "`{:ok, entry}` for a registered name, `:error` for anything else (never raises)."
  @spec lookup(term()) :: {:ok, Entry.t()} | :error
  def lookup(name) when is_binary(name), do: Map.fetch(@by_name, name)
  def lookup(_), do: :error

  @doc """
  Looks a name up ignoring the `-` / `_` distinction (`_` in an ENV variable name may stand
  for `-` in the registered name). Returns the entry with its exact registered name.
  """
  @spec lookup_normalised(term()) :: {:ok, Entry.t()} | :error
  def lookup_normalised(name) when is_binary(name), do: Map.fetch(@by_normalised, Validator.normalise(name))
  def lookup_normalised(_), do: :error

  @doc "True for a syntactically valid `module.function.name` (never raises)."
  @spec valid_name?(term()) :: boolean()
  defdelegate valid_name?(name), to: Validator

  @doc "Pure validation of a declaration list: `:ok | {:error, reason}`."
  @spec validate(term()) :: :ok | {:error, term()}
  defdelegate validate(declarations), to: Validator

  @doc "Like `validate/1` but raises on an invalid list."
  @spec validate!(term()) :: :ok
  defdelegate validate!(declarations), to: Validator
end
