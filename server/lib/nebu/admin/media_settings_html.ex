defmodule Nebu.Admin.MediaSettingsHTML do
  @moduledoc """
  Template module for `Nebu.Admin.MediaSettingsController`
  (media-security-admin-control/9b-media-settings-ui). Mirrors
  `Nebu.Admin.ConfigHTML`'s exact pattern (`embed_templates
  "templates/<dir>/*"` + a single `templates/media_settings/index.html.heex`).
  """
  use Phoenix.Component
  import Nebu.Admin.ReauthComponents

  embed_templates "templates/media_settings/*"

  # The status words of the storage credentials block (story media-storage-consumes-secrets, AC4): the state is written
  # in words, never by colour alone, and no value, fingerprint or path is part of it.
  @doc false
  def credential_source_text(%{source: :env}), do: "environment"
  def credential_source_text(%{source: :db}), do: "database"
  def credential_source_text(_credential), do: "not set"

  @doc false
  def credential_version_text(%{source: :db, version: version}) when is_integer(version), do: Integer.to_string(version)
  def credential_version_text(_credential), do: "n/a"

  @doc false
  def credential_state_text(%{state: :set}), do: "set"
  def credential_state_text(%{state: :unreadable}), do: "unreadable"
  def credential_state_text(_credential), do: "not set"

  @doc false
  def credential_bound_text(%{bound: true}), do: "yes"
  def credential_bound_text(%{bound: false}), do: "no"
  def credential_bound_text(_credential), do: "n/a"
end
