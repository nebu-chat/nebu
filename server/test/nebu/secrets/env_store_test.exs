defmodule Nebu.Secrets.EnvStoreTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §3).

  Covers AC5 (ENV store: positional parse, `_` for `-`, `_FILE` variants, unmapped variables)
  and the ENV side of AC8 (store behaviour). Target: `Nebu.Secrets.Store.Env` via the public
  API (`Nebu.Secrets.fetch/1`, `status/1`) and `Nebu.Secrets.Boot.verify!/0` (the startup
  ENV scan). None of `lib/nebu/secrets/**` exists yet, so these tests fail until dev-story.

  Everything runs against the seams from the Dev Notes - no real environment, files or DB:

    * `Application.put_env(:nebu, :secrets_env_reader, fn -> %{"VAR" => "value"} end)`
    * `Application.put_env(:nebu, :secrets_file_reader, fn path -> {:ok, bin} | {:error, r} end)`
    * `Application.put_env(:nebu, :secrets, stores: [Nebu.Secrets.Store.Env], ...)`

  ## Contract pinned here

    * Variable `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME...>`: split on `_`, parts 1/2 are
      `SECRETS`/`VAL`, part 3 = module, part 4 = function, remainder = name, all lower-cased;
      `_` matches `_` or `-` in a registered name; only the exact `SECRETS_VAL_` upper-case
      prefix counts.
    * `..._FILE`: tried unstripped first (a registered name ending in `_file` wins), else the
      stripped name must be registered. File content: only a trailing `\\n` / `\\r\\n` is stripped.
      `_FILE` wins over the plain variable. An empty value counts as unset.
    * Unreadable `_FILE` of a registered secret: `fetch/1` -> `{:error, :store_unavailable}`,
      never a fall-through, log names the variable only.
    * Unmapped `SECRETS_VAL_*`: ignored, one warning (by `Boot.verify!/0`) naming the VARIABLE
      NAME only - never value, path or file content - and a `_FILE` path is never read for it.
    * The ENV store's ETS cache holds the name -> variable mapping only, never values
      (asserted in cache_test.exs).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Secret

  setup do
    isolate!()
    :ok
  end

  defp plaintext_of(name) do
    {:ok, secret} = Secrets.fetch(name)
    Secret.expose(secret)
  end

  describe "AC5: positional parse" do
    test "3rd part = module, 4th part = function, remainder = name" do
      value = unique_value("ac5-plain")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      assert plaintext_of("test.alpha.plain_key") == value
    end

    test "a name with several underscores keeps all of them" do
      value = unique_value("ac5-many")
      set_env!(%{"SECRETS_VAL_TEST_BETA_MANY_PART_NAME_HERE" => value})

      assert plaintext_of("test.beta.many_part_name_here") == value
    end

    test "'_' in the variable stands for '-' in the registered name" do
      value = unique_value("ac5-hyphen")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => value})

      assert plaintext_of("test.alpha.hyphen-key") == value
    end

    test "module and function must match positionally (swapped / wrong parts do not resolve)" do
      set_env!(%{
        "SECRETS_VAL_ALPHA_TEST_PLAIN_KEY" => unique_value("swapped"),
        "SECRETS_VAL_TEST_BETA_PLAIN_KEY" => unique_value("wrong-function"),
        "SECRETS_VAL_OTHER_ALPHA_PLAIN_KEY" => unique_value("wrong-module")
      })

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
    end

    test "a variable naming only a prefix or an extension of the name does not resolve" do
      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN" => unique_value("prefix"),
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_EXTRA" => unique_value("extension")
      })

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
    end

    test "only the exact upper-case SECRETS_VAL_ prefix counts" do
      set_env!(%{
        "secrets_val_test_alpha_plain_key" => unique_value("lower"),
        "Secrets_Val_Test_Alpha_Plain_Key" => unique_value("mixed"),
        "XSECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("prefixed"),
        "SECRETS_TEST_ALPHA_PLAIN_KEY" => unique_value("no-val")
      })

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
    end

    test "SECRETS_ALLOW_ENV_OVERWRITE and SECRETS_ALLOW_READ are never treated as secrets" do
      set_env!(%{"SECRETS_ALLOW_ENV_OVERWRITE" => "true", "SECRETS_ALLOW_READ" => "true"})

      for entry <- Secrets.list() do
        assert entry.status.source == :unset
      end
    end

    test "independent secrets resolve independently" do
      a = unique_value("a")
      b = unique_value("b")

      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => a,
        "SECRETS_VAL_TEST_BETA_SMALL" => b,
        "SECRETS_VAL_TEST_UNKNOWN_THING_X" => "irrelevant"
      })

      assert plaintext_of("test.alpha.plain_key") == a
      assert plaintext_of("test.beta.small") == b
      assert Secrets.fetch("test.alpha.required_key") == {:error, :not_set}
    end

    test "an empty value counts as unset" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => ""})

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
      assert Secrets.status("test.alpha.plain_key").source == :unset
    end

    test "the value is delivered as the redacted struct, plaintext only via expose/1" do
      value = unique_value("ac5-struct")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      assert {:ok, secret} = Secrets.fetch("test.alpha.plain_key")
      assert secret.__struct__ == Secret
      assert Secret.expose(secret) == value
    end
  end

  describe "AC5: _FILE variants" do
    test "reads the file at the given path and strips ONE trailing newline" do
      path = "/run/secrets/alpha_plain"
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => path})
      set_files!(%{path => {:ok, "from-file-value\n"}})

      assert plaintext_of("test.alpha.plain_key") == "from-file-value"
      assert_received {:file_read, ^path}
    end

    test "strips a trailing CRLF" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/crlf"})
      set_files!(%{"/run/secrets/crlf" => {:ok, "crlf-value\r\n"}})

      assert plaintext_of("test.alpha.plain_key") == "crlf-value"
    end

    test "strips nothing but the trailing newline (inner newlines and trailing spaces stay)" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/multi"})
      set_files!(%{"/run/secrets/multi" => {:ok, "line1\nline2  \n"}})

      assert plaintext_of("test.alpha.plain_key") == "line1\nline2  "
    end

    test "a file without a trailing newline is used as is" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/raw"})
      set_files!(%{"/run/secrets/raw" => {:ok, "no-newline"}})

      assert plaintext_of("test.alpha.plain_key") == "no-newline"
    end

    test "_FILE works for hyphen names ('_' for '-')" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY_FILE" => "/run/secrets/h"})
      set_files!(%{"/run/secrets/h" => {:ok, "hyphen-from-file\n"}})

      assert plaintext_of("test.alpha.hyphen-key") == "hyphen-from-file"
    end

    test "_FILE wins over the plain variable when both are set" do
      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "plain-loses",
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/wins"
      })

      set_files!(%{"/run/secrets/wins" => {:ok, "file-wins\n"}})

      assert plaintext_of("test.alpha.plain_key") == "file-wins"
    end

    test "an empty file (or a file with only a newline) counts as unset" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/empty"})
      set_files!(%{"/run/secrets/empty" => {:ok, ""}})
      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}

      set_files!(%{"/run/secrets/empty" => {:ok, "\n"}})
      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
    end

    test "exact-match-first: a registered name ending in _file is addressed WITHOUT file semantics" do
      # `test.alpha.exact_file` and `test.alpha.exact` are both registered.
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT_FILE" => "literal-value-for-exact_file"})
      set_files!(%{"literal-value-for-exact_file" => {:ok, "must-not-be-read\n"}})

      assert plaintext_of("test.alpha.exact_file") == "literal-value-for-exact_file"
      # ...and it did not become the FILE variant of `test.alpha.exact`
      assert Secrets.fetch("test.alpha.exact") == {:error, :not_set}
      refute_received {:file_read, _}
    end

    test "exact-match-first: _FILE_FILE addresses the file variant of the _file-named secret" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT_FILE_FILE" => "/run/secrets/ef"})
      set_files!(%{"/run/secrets/ef" => {:ok, "ef-from-file\n"}})

      assert plaintext_of("test.alpha.exact_file") == "ef-from-file"
      assert Secrets.fetch("test.alpha.exact") == {:error, :not_set}
    end

    test "a registered stripped name still works via _FILE when the unstripped name is unregistered" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT_FILE_FILE" => "/run/secrets/x"})
      set_files!(%{"/run/secrets/x" => {:ok, "x\n"}})
      assert plaintext_of("test.alpha.exact_file") == "x"

      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT_FILE_X" => "ignored"})
      # `exact_file_x` is not registered; nothing resolves
      assert Secrets.fetch("test.alpha.exact_file") == {:error, :not_set}
    end

    test "a _FILE variable whose stripped name is not registered is ignored and its path is never read" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_NOPE_FILE" => "/run/secrets/never-read"})
      set_files!(%{"/run/secrets/never-read" => {:ok, "x\n"}})

      for entry <- Secrets.list(), do: assert(entry.status.source == :unset)
      refute_received {:file_read, "/run/secrets/never-read"}
    end
  end

  describe "AC5: unreadable _FILE fails closed" do
    test "fetch returns {:error, :store_unavailable} (no DB / ENV fall-through)" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/missing"})
      set_files!(%{"/run/secrets/missing" => {:error, :enoent}})

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :store_unavailable}
    end

    test "other reasons (eacces, eisdir) are unavailable too" do
      for reason <- [:eacces, :eisdir, :enoent, :einval] do
        set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/bad"})
        set_files!(%{"/run/secrets/bad" => {:error, reason}})
        assert Secrets.fetch("test.alpha.plain_key") == {:error, :store_unavailable}
      end
    end

    test "a plain value set next to an unreadable _FILE does NOT substitute (no silent credential swap)" do
      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "plain-must-not-substitute",
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/missing"
      })

      set_files!(%{"/run/secrets/missing" => {:error, :enoent}})

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :store_unavailable}
    end

    test "the log line names only the variable, never the path or file content" do
      path = "/run/secrets/very-distinctive-path-ac5"
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => path})
      set_files!(%{path => {:error, :enoent}})

      log = capture_log(fn -> assert {:error, :store_unavailable} = Secrets.fetch("test.alpha.plain_key") end)

      refute log =~ path
      refute log =~ "very-distinctive-path-ac5"
      # (prefix of both the plain and the _FILE variable name)
      assert log =~ "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"
    end

    test "an unreadable file of one secret does not break another secret" do
      other = unique_value("other")

      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/missing",
        "SECRETS_VAL_TEST_BETA_SMALL" => other
      })

      set_files!(%{"/run/secrets/missing" => {:error, :enoent}})

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :store_unavailable}
      assert plaintext_of("test.beta.small") == other
    end
  end

  describe "AC5: unmapped variables (startup scan, Boot.verify!/0)" do
    test "an unmapped SECRETS_VAL_* variable is ignored with a warning naming the variable only" do
      value = "super-secret-value-ac5-xyz"

      set_env!(%{
        "SECRETS_VAL_NOPE_NOTHING_TO_SEE" => value,
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("mapped")
      })

      log = capture_log(fn -> Nebu.Secrets.Boot.verify!() end)

      assert log =~ "SECRETS_VAL_NOPE_NOTHING_TO_SEE"
      refute log =~ value
      # the mapped one is fine and is not reported
      refute log =~ "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"
    end

    test "a variable with too few parts is reported by name only" do
      set_env!(%{"SECRETS_VAL_ONLYMODULE" => "value-xyz-few", "SECRETS_VAL_" => "empty-suffix-xyz"})

      log = capture_log(fn -> Nebu.Secrets.Boot.verify!() end)

      assert log =~ "SECRETS_VAL_ONLYMODULE"
      refute log =~ "value-xyz-few"
      refute log =~ "empty-suffix-xyz"
    end

    test "an unmapped _FILE variable is reported by name; its path and content never appear and are never read" do
      path = "/run/secrets/unmapped-path-ac5"

      set_env!(%{"SECRETS_VAL_NOPE_NOTHING_FILE" => path})
      set_files!(%{path => {:ok, "unmapped-file-content-ac5\n"}})

      log = capture_log(fn -> Nebu.Secrets.Boot.verify!() end)

      assert log =~ "SECRETS_VAL_NOPE_NOTHING_FILE"
      refute log =~ path
      refute log =~ "unmapped-file-content-ac5"
      refute_received {:file_read, ^path}
    end

    test "unrelated variables and the two switches produce no warning" do
      set_env!(%{
        "PATH" => "/usr/bin",
        "HOME" => "/root",
        "SECRETS_ALLOW_ENV_OVERWRITE" => "true",
        "SECRETS_ALLOW_READ" => "false",
        "NEBU_DEPLOYMENT_POSTURE" => "normal"
      })

      log = capture_log(fn -> Nebu.Secrets.Boot.verify!() end)

      refute log =~ "SECRETS_ALLOW_ENV_OVERWRITE"
      refute log =~ "SECRETS_ALLOW_READ"
      refute log =~ "NEBU_DEPLOYMENT_POSTURE"
      refute log =~ "PATH"
    end

    test "verify!/0 does not raise for unmapped variables (ignored, not fatal)" do
      set_env!(%{"SECRETS_VAL_NOPE_NOTHING_X" => "x"})
      capture_log(fn -> assert Nebu.Secrets.Boot.verify!() == :ok end)
    end
  end

  describe "AC8: Env store implements the Store behaviour" do
    test "Nebu.Secrets.Store declares id/0, snapshot/0 and resolve/2" do
      callbacks = Nebu.Secrets.Store.behaviour_info(:callbacks)

      for cb <- [id: 0, snapshot: 0, resolve: 2] do
        assert cb in callbacks, "Nebu.Secrets.Store must declare callback #{inspect(cb)}"
      end
    end

    test "Nebu.Secrets.Store.Env declares the behaviour and exports the callbacks" do
      mod = Nebu.Secrets.Store.Env
      assert Code.ensure_loaded?(mod)
      behaviours = mod.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
      assert Nebu.Secrets.Store in behaviours

      for {f, a} <- [id: 0, snapshot: 0, resolve: 2] do
        assert function_exported?(mod, f, a)
      end
    end
  end
end
