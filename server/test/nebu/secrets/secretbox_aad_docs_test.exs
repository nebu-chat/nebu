defmodule Nebu.Secrets.SecretboxAadDocsTest do
  @moduledoc """
  RED-phase ATDD tests for story `secretbox-aad-adoption` (epic `secrets-module`), AC9 + AC10
  (`docs/stories/secrets-module/05-secretbox-aad-adoption.md`): plain file-content assertions on
  `docs/architecture/adr/ADR-033-secrets-module.md` (section 7) and `CHANGELOG.md`.

  Contract for the dev agent: both documents mention the story slug `secretbox-aad-adoption`
  (ADR section 7 in a paragraph/subsection of its own, CHANGELOG in one `[Unreleased]` entry that
  starts with `- ` at column 0). Everything the ACs require must be inside that text, so a stray
  match elsewhere (e.g. the `secretbox-v2` rollout notes that already exist) cannot satisfy a test.
  """

  use ExUnit.Case, async: true

  @root Path.expand("../../../..", __DIR__)
  @adr Path.join(@root, "docs/architecture/adr/ADR-033-secrets-module.md")
  @changelog Path.join(@root, "CHANGELOG.md")
  @slug "secretbox-aad-adoption"

  # ADR section 7 up to the next top-level ("## ") heading, from the slug marker on.
  defp adr_note do
    adr = File.read!(@adr)
    [_, s7] = String.split(adr, "### 7. Rollout and migration", parts: 2)
    [s7, _] = String.split(s7, "\n## ", parts: 2)

    case String.split(s7, @slug, parts: 2) do
      [_, note] -> note
      [_] -> flunk("ADR-033 section 7 has no paragraph for story #{@slug}")
    end
  end

  defp changelog_entry do
    unreleased =
      @changelog
      |> File.read!()
      |> String.split("\n## [", parts: 3)
      |> Enum.at(1, "")

    case Enum.find(String.split(unreleased, "\n- "), &String.contains?(&1, @slug)) do
      nil -> flunk("CHANGELOG [Unreleased] has no entry for story #{@slug}")
      entry -> entry
    end
  end

  describe "AC9: compromise-rotation runbook" do
    @tag ac: "AC9"
    test "ADR-033 section 7 states that rotation does not cover a compromised key" do
      note = adr_note()
      assert note =~ ~r/compromise/i
      assert note =~ ~r/NEBU_INTERNAL_SECRET_PREVIOUS|PREVIOUS/
      assert note =~ ~r/forge/i
      assert note =~ ~r/not cover|does not cover|no protection|cannot protect/i
    end

    @tag ac: "AC9"
    test "ADR-033 section 7 gives the compromise procedure: remove the key, force re-entry" do
      note = adr_note()
      assert note =~ ~r/remove/i
      assert note =~ ~r/keyring/i
      assert note =~ ~r/re-save|save .* again|re-enter|re-entry/i
      assert note =~ ~r/bootstrap/i
      assert note =~ ~r/invalidate.{0,40}sessions|sessions.{0,40}invalidat/i
    end

    @tag ac: "AC9"
    test "CHANGELOG notes the AAD change and the one-release read-compatibility of v1 / no-AAD blobs" do
      entry = changelog_entry()
      assert entry =~ "AAD"
      assert entry =~ ~r/v1/
      assert entry =~ ~r/no-AAD|without AAD|no AAD/i
      assert entry =~ ~r/read-compat/i
      assert entry =~ ~r/one release|single release|next release/i
    end
  end

  describe "AC10: rollout note" do
    @tag ac: "AC10"
    test "CHANGELOG repeats the accepted risk: previous-version nodes cannot read AAD-bound blobs" do
      entry = changelog_entry()
      assert entry =~ ~r/downgrade/i
      assert entry =~ ~r/previous version/i
      assert entry =~ ~r/cannot read/i
    end

    @tag ac: "AC10"
    test "ADR-033 section 7 repeats the risk and lists the per-location recovery steps" do
      note = adr_note()
      assert note =~ ~r/downgrade/i
      assert note =~ ~r/cannot read/i
      assert note =~ ~r/log in again|login again|sign in again/i
      assert note =~ ~r/bootstrap wizard|bootstrap/i
    end
  end
end
