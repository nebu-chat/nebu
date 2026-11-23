defmodule Nebu.Secrets.RegistryTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §1).

  Covers AC1 (names + registry) of `docs/stories/secrets-module/02-secrets-foundation.md`.
  Target: `Nebu.Secrets.Registry` (`server/lib/nebu/secrets/registry.ex`, does not exist yet,
  so every test fails with UndefinedFunctionError until dev-story implements it).

  ## Contract pinned here (from the story's Dev Notes)

    * `valid_name?/1` - exactly three `.`-separated parts; `module` and `function` match
      `[a-z0-9]+`, `name` matches `[a-z0-9]+([_-][a-z0-9]+)*` (anchored `\\A...\\z`, so a
      trailing newline is invalid). Non-binaries are simply invalid (no raise).
    * `validate/1` takes a list of declaration PLAIN MAPS
      `%{name:, type:, max_size:, label:, required:}` and returns `:ok | {:error, reason}`
      (reason shape is not pinned; only the `{:error, _}` tag is). Rejected: invalid name,
      duplicate name, two names equal after `-` -> `_` normalisation, type other than
      `:string | :pem`, non-positive / non-integer `max_size`.
    * `validate!/1` raises on the same bad lists (exception module not pinned) and does not
      raise on a good list.
    * `all/0` returns the registered entries (production list + the test-only declarations from
      `config :nebu, :secrets_extra_declarations`, see server/config/test.exs); each entry
      exposes `name`, `type`, `max_size`, `label`, `required` via dot access (struct or map).
    * `lookup/1` returns `{:ok, entry} | :error`.
  """

  use ExUnit.Case, async: true

  alias Nebu.Secrets.Registry

  defp decl(name, overrides \\ %{}) do
    Map.merge(
      %{name: name, type: :string, max_size: 1024, label: "Label #{name}", required: false},
      overrides
    )
  end

  # Runs fun/0 and returns :raised | :no_raise (exception module is not pinned by the story).
  defp raises?(fun) do
    fun.()
    false
  rescue
    # a missing Registry module (red phase) must fail the test, not count as "raised"
    e in UndefinedFunctionError -> reraise e, __STACKTRACE__
    _ -> true
  end

  @valid_names [
    "media.storage.secret_access_key_id",
    "admin.oidc.client_secret",
    "mtls.upstream.client-key",
    "a.b.c",
    "m0.f1.n2",
    "test.alpha.a1_b2-c3",
    "media.storage.key",
    "mod123.func456.name-with-hyphens-only"
  ]

  @invalid_names [
    {"two parts", "media.storage"},
    {"one part", "media"},
    {"four parts", "media.storage.key.extra"},
    {"empty string", ""},
    {"empty module", ".storage.key"},
    {"empty function", "media..key"},
    {"empty name", "media.storage."},
    {"uppercase module", "Media.storage.key"},
    {"uppercase function", "media.Storage.key"},
    {"uppercase name", "media.storage.Key"},
    {"underscore in module", "media_x.storage.key"},
    {"hyphen in module", "media-x.storage.key"},
    {"underscore in function", "media.stor_age.key"},
    {"hyphen in function", "media.stor-age.key"},
    {"leading underscore in name", "media.storage._key"},
    {"trailing underscore in name", "media.storage.key_"},
    {"leading hyphen in name", "media.storage.-key"},
    {"trailing hyphen in name", "media.storage.key-"},
    {"double underscore in name", "media.storage.a__b"},
    {"mixed double separator in name", "media.storage.a_-b"},
    {"space in name", "media.storage.key name"},
    {"non-ascii in name", "media.storage.schlüssel"},
    {"trailing newline", "media.storage.key\n"},
    {"leading whitespace", " media.storage.key"},
    {"slash in name", "media.storage.a/b"},
    {"colon in name", "media.storage.a:b"}
  ]

  describe "AC1: valid_name?/1" do
    for name <- @valid_names do
      test "accepts #{inspect(name)}" do
        assert Registry.valid_name?(unquote(name))
      end
    end

    for {label, name} <- @invalid_names do
      test "rejects #{label}: #{inspect(name)}" do
        refute Registry.valid_name?(unquote(name))
      end
    end

    test "rejects non-binaries without raising" do
      for bad <- [nil, :atom, 123, %{}, ["media.storage.key"], ~c"media.storage.key"] do
        refute Registry.valid_name?(bad)
      end
    end
  end

  describe "AC1: validate/1 (pure) and validate!/1" do
    test "a list of valid, unique declarations is :ok" do
      list = Enum.map(@valid_names, &decl/1)
      assert Registry.validate(list) == :ok
      refute raises?(fn -> Registry.validate!(list) end)
    end

    test "the empty list is valid" do
      assert Registry.validate([]) == :ok
      refute raises?(fn -> Registry.validate!([]) end)
    end

    test "both types are accepted" do
      list = [decl("a.b.one", %{type: :string}), decl("a.b.two", %{type: :pem})]
      assert Registry.validate(list) == :ok
    end

    for {label, name} <- @invalid_names do
      test "an invalid name is rejected (#{label})" do
        list = [decl("ok.valid.name"), decl(unquote(name))]
        assert {:error, _reason} = Registry.validate(list)
        assert raises?(fn -> Registry.validate!(list) end)
      end
    end

    test "a duplicate name is rejected" do
      list = [decl("a.b.dup"), decl("a.b.other"), decl("a.b.dup", %{label: "other label"})]
      assert {:error, _} = Registry.validate(list)
      assert raises?(fn -> Registry.validate!(list) end)
    end

    test "two names that collide after '-' -> '_' normalisation are rejected" do
      list = [decl("a.b.x_y"), decl("a.b.x-y")]
      assert {:error, _} = Registry.validate(list)
      assert raises?(fn -> Registry.validate!(list) end)

      # order independent, several separators
      list2 = [decl("a.b.p-q_r"), decl("a.b.p_q-r")]
      assert {:error, _} = Registry.validate(list2)
    end

    test "names that differ in more than the separator do not collide" do
      assert Registry.validate([decl("a.b.x_y"), decl("a.b.x_z"), decl("a.c.x_y"), decl("d.b.x-y")]) == :ok
    end

    test "an unknown type is rejected" do
      for bad <- [:binary, :integer, "string", nil, :Pem] do
        list = [decl("a.b.c", %{type: bad})]
        assert {:error, _} = Registry.validate(list), "type #{inspect(bad)} must be rejected"
        assert raises?(fn -> Registry.validate!(list) end)
      end
    end

    test "a non-positive or non-integer max_size is rejected" do
      for bad <- [0, -1, -4096, nil, "16", 1.5, :infinity] do
        list = [decl("a.b.c", %{max_size: bad})]
        assert {:error, _} = Registry.validate(list), "max_size #{inspect(bad)} must be rejected"
        assert raises?(fn -> Registry.validate!(list) end)
      end
    end

    test "one bad entry poisons an otherwise valid list" do
      list = [decl("a.b.one"), decl("a.b.two"), decl("A.b.three")]
      assert {:error, _} = Registry.validate(list)
    end
  end

  describe "AC1: the shipped (compiled) registry" do
    test "all/0 is a list of entries with name/type/max_size/label/required" do
      entries = Registry.all()
      assert is_list(entries)
      refute Enum.empty?(entries)

      for e <- entries do
        assert is_binary(e.name)
        assert e.type in [:string, :pem]
        assert is_integer(e.max_size) and e.max_size > 0
        assert is_binary(e.label)
        assert is_boolean(e.required)
      end
    end

    test "every shipped name is valid, unique and collision-free" do
      names = Enum.map(Registry.all(), & &1.name)
      assert Enum.all?(names, &Registry.valid_name?/1)
      assert length(Enum.uniq(names)) == length(names)

      normalised = Enum.map(names, &String.replace(&1, "-", "_"))
      assert length(Enum.uniq(normalised)) == length(normalised)
    end

    test "the shipped list passes validate/1 (declarations validated at compile time)" do
      declarations = Enum.map(Registry.all(), &Map.take(&1, [:name, :type, :max_size, :label, :required]))
      assert Registry.validate(declarations) == :ok
    end

    test "the test-only declarations from config/test.exs are registered with the documented shape" do
      expect = %{
        "test.alpha.plain_key" => {:string, false},
        "test.alpha.required_key" => {:string, true},
        "test.alpha.hyphen-key" => {:string, false},
        "test.alpha.cert_pem" => {:pem, false},
        "test.beta.small" => {:string, false}
      }

      for {name, {type, required}} <- expect do
        assert {:ok, entry} = Registry.lookup(name)
        assert entry.name == name
        assert entry.type == type
        assert entry.required == required
      end

      assert {:ok, small} = Registry.lookup("test.beta.small")
      assert small.max_size == 16
    end

    test "lookup/1 returns :error for an unregistered or malformed name" do
      assert Registry.lookup("nope.nope.nope") == :error
      assert Registry.lookup("media.storage") == :error
      assert Registry.lookup("") == :error
      assert Registry.lookup("test.alpha.PLAIN_KEY") == :error
    end
  end

  describe "AC1: test-only declarations never leak into non-test builds" do
    @config_dir Path.expand("../../../config", __DIR__)

    test "secrets_extra_declarations is set in config/test.exs only" do
      assert File.read!(Path.join(@config_dir, "test.exs")) =~ "secrets_extra_declarations"

      for f <- ~w(config.exs dev.exs prod.exs runtime.exs) do
        path = Path.join(@config_dir, f)

        if File.exists?(path) do
          refute File.read!(path) =~ "secrets_extra_declarations",
                 "#{f} must not declare test-only secrets (they would be compiled into dev/prod)"
        end
      end
    end

    test "test.exs declares the five names from the Dev Notes" do
      src = File.read!(Path.join(@config_dir, "test.exs"))

      for name <-
            ~w(test.alpha.plain_key test.alpha.required_key test.alpha.hyphen-key test.alpha.cert_pem test.beta.small) do
        assert src =~ name
      end
    end
  end
end
