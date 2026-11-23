defmodule Nebu.Admin.SecretsLive do
  @moduledoc """
  The Secrets admin page (story `secrets-admin-ui`, epic `secrets-module`, ADR-033 section 4).

    * `GET /admin/secrets`                 (`:index`)   - every registered secret grouped by `module.function`: label,
      source (`environment` / `database` / `unset`), active version, fingerprint, `required` badge, `not_after`
      (when known), a status sentence in words. Values are NEVER rendered. An `admin` gets a write-only set form per
      secret (a plain CSRF-protected POST to `Nebu.Admin.SecretsController`, disabled and labelled "set by
      environment - read-only" while ENV is authoritative); a `compliance` session gets a History link and, with
      `SECRETS_ALLOW_READ=true`, a Reveal button.
    * `GET /admin/secrets/:name/history`   (`:history`, compliance only) - the version ledger (creator, time,
      state in words) with a Revoke control per live version. There is NO delete control anywhere.

  ## Roles are enforced in the event handlers

  The router gates (`Nebu.Admin.SecretsAccess`) decide who opens a page; hiding a button is never the
  protection. `request_revoke`, `confirm_revoke` and `reveal` re-check the `compliance` role from the session's
  `current_user` (`reveal` additionally requires `SECRETS_ALLOW_READ=true`, checked again inside
  `Nebu.Secrets.reveal/2`). The set is not an event at all (see the controller).

  A value that is not valid UTF-8 is never rendered: `Nebu.Secrets.reveal/2` returns `{:error, :not_displayable}`
  and the view shows a notice naming the rule (never the value); `revealed` stays nil.

  ## Revoke needs an explicit confirm step

  `request_revoke` only stores `pending_revoke = {name, version}` and renders the confirm dialog
  (`role="dialog"`, `aria-modal`, focus moved to its safe default, the Cancel button; Escape cancels).
  `confirm_revoke` revokes only when its `name` + `version` equal the pending request, then clears it.

  ## No cleartext in the socket

  Assigns hold names, labels, versions, fingerprints and states only. A revealed value is rendered ONCE: it is put
  into a transient assign for that render and cleared by a message the process sends itself, so it is not kept
  in the assigns beyond the render. The browser hook `SecretReveal` (priv/static/assets/app.js) copies it from the
  transient element into a `phx-update="ignore"` output area, so the operator can read it until they hide it.
  Flash messages and notices never carry a value.
  """
  use Phoenix.LiveView, layout: {Nebu.Admin.Layouts, :live}

  alias Nebu.Admin.SecretsAccess
  alias Phoenix.LiveView.JS

  require Logger

  @list_path "/admin/secrets"

  # How often an open compliance socket re-checks its session snapshot (`SecretsAccess.session_still_usable?/2`). The admin pages have no such
  # periodic check; the compliance branch of the secrets gate only checked at mount, so an expired session kept working in an open socket.
  @recheck_interval :timer.seconds(30)

  @impl true
  def mount(_params, session, socket) do
    socket =
      assign(socket,
        active_nav: "secrets",
        page_title: "Secrets",
        notice: nil,
        pending_revoke: nil,
        revealed: nil,
        secret: nil,
        versions: [],
        auth_snapshot: SecretsAccess.session_snapshot(session, socket.assigns[:current_user]),
        recheck_timer: nil
      )

    {:ok, if(connected?(socket), do: schedule_recheck(socket), else: socket)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :history -> load_history(socket, params["name"])
      _ -> {:noreply, load_list(socket)}
    end
  end

  # ── events: roles re-checked here, not only by hidden buttons ─────────────

  @impl true
  def handle_event("request_revoke", params, socket) do
    with :ok <- require_compliance(socket),
         {:ok, name, version} <- parse_target(params),
         true <- live_version?(socket, name, version) do
      plan = revoke_plan(socket, version)
      {:noreply, assign(socket, pending_revoke: Map.merge(%{name: name, version: version}, plan), notice: nil)}
    else
      {:error, :forbidden} -> {:noreply, deny(socket)}
      _ -> {:noreply, assign(socket, pending_revoke: nil, notice: {:error, "That version cannot be revoked."})}
    end
  end

  def handle_event("cancel_revoke", _params, socket) do
    {:noreply, assign(socket, pending_revoke: nil)}
  end

  def handle_event("confirm_revoke", params, socket) do
    with :ok <- require_compliance(socket),
         {:ok, name, version} <- parse_target(params),
         %{name: ^name, version: ^version} = pending <- socket.assigns.pending_revoke do
      {:noreply, confirm(socket, pending, params["deactivate"] == "true")}
    else
      {:error, :forbidden} -> {:noreply, deny(socket)}
      _ -> {:noreply, assign(socket, pending_revoke: nil)}
    end
  end

  def handle_event("reveal", %{"name" => name}, socket) when is_binary(name) do
    with :ok <- require_compliance(socket),
         true <- Nebu.Secrets.reveal_enabled?(),
         actor when is_binary(actor) <- SecretsAccess.actor_id(socket.assigns.current_user) do
      reveal(socket, name, actor)
    else
      {:error, :forbidden} -> {:noreply, deny(socket)}
      _ -> {:noreply, assign(socket, notice: {:error, "Reveal is not available."})}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(:clear_revealed, socket), do: {:noreply, assign(socket, revealed: nil)}

  # The periodic session re-check of a compliance socket. It enforces what the mount snapshot carries (`session_exp`, and past it the
  # `refresh_grace_exp` bound with the refresh token): an IdP-side revocation is only seen by the HTTP keepalive refresh, so it stays
  # bounded by `refresh_grace_exp`. A session that is still refreshable stays, otherwise healthy tabs would be logged out.
  def handle_info(:recheck_session, socket) do
    user = socket.assigns.current_user

    if SecretsAccess.compliance?(user) and not SecretsAccess.session_still_usable?(socket.assigns.auth_snapshot, user) do
      {:noreply, socket |> assign(pending_revoke: nil, revealed: nil) |> redirect(to: "/admin/login")}
    else
      {:noreply, schedule_recheck(socket)}
    end
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  # One timer per socket: a tick that arrives early (or is sent by hand) replaces the pending one instead of starting a second chain.
  # Only compliance sockets are re-checked here; an admin session is governed by the admin gate.
  defp schedule_recheck(socket) do
    if is_reference(socket.assigns.recheck_timer), do: Process.cancel_timer(socket.assigns.recheck_timer)

    if SecretsAccess.compliance?(socket.assigns[:current_user]) do
      assign(socket, recheck_timer: Process.send_after(self(), :recheck_session, @recheck_interval))
    else
      assign(socket, recheck_timer: nil)
    end
  end

  # ── actions ───────────────────────────────────────────────────────────────

  # The dialog names the version that becomes active. The history is re-read here: when it changed since the dialog opened (another revoke or a new
  # version) the plan the officer saw is no longer true, so nothing is revoked and the officer starts again.
  defp confirm(socket, pending, deactivate?) do
    socket = socket |> assign(pending_revoke: nil) |> reload_history()

    if revoke_plan(socket, pending.version) == Map.take(pending, [:active?, :successor]) do
      do_revoke(socket, pending, deactivate?)
    else
      assign(socket, notice: {:error, "The history changed while the dialog was open. Nothing was revoked. Please check the versions and try again."})
    end
  end

  # What a revoke of `version` does to the active version, from the history on the page: `active?` (is it the active version) and `successor` (the newest
  # earlier version that is not revoked, the one that becomes active; nil for none or when the version is not the active one).
  defp revoke_plan(socket, version) do
    versions = socket.assigns.versions
    active? = Enum.any?(versions, &(&1.version == version and &1.active? == true))

    successor =
      if active? do
        case for(v <- versions, v.version < version and is_nil(v.revoked_at), do: v.version) do
          [] -> nil
          earlier -> Enum.max(earlier)
        end
      end

    %{active?: active?, successor: successor}
  end

  # The page-side re-check above runs outside the DB lock; the expectation handed to `Nebu.Secrets.revoke/4` is compared again under `FOR UPDATE`
  # inside the transaction, so a concurrent revoke between the reload and the write cannot change the successor the dialog named.
  defp do_revoke(socket, %{name: name, version: version} = pending, deactivate?) do
    actor = SecretsAccess.actor_id(socket.assigns.current_user)
    expected = expected_plan(socket, pending)

    case actor && Nebu.Secrets.revoke(name, version, %{id: actor, role: "compliance"}, deactivate: deactivate?, expected: expected) do
      {:ok, %{active_version: active}} ->
        text =
          case active do
            nil -> "Version #{version} revoked. No version is active now."
            ^version -> "Version #{version} revoked."
            n -> "Version #{version} revoked. Version #{n} is active."
          end

        socket |> assign(notice: {:info, text}) |> reload_history()

      {:error, reason} ->
        socket |> assign(notice: {:error, revoke_message(reason)}) |> reload_history()

      _no_actor ->
        assign(socket, notice: {:error, "Your session carries no user identity. Nothing was changed."})
    end
  end

  # `active_version` is the version the history shows as active (nil: none), `successor` what the dialog named.
  defp expected_plan(socket, pending) do
    active = Enum.find_value(socket.assigns.versions, fn v -> if v.active? == true, do: v.version end)
    %{active_version: active, successor: pending.successor}
  end

  defp reveal(socket, name, actor) do
    case safe_reveal(name, actor) do
      {:ok, value} ->
        # rendered once; cleared by the message below, so the assigns never hold it beyond this render
        send(self(), :clear_revealed)
        {:noreply, assign(socket, revealed: %{name: name, value: value}, notice: nil)}

      {:error, reason} ->
        {:noreply, assign(socket, notice: {:error, reveal_message(reason)})}
    end
  end

  defp safe_reveal(name, actor) do
    Nebu.Secrets.reveal(name, %{id: actor, role: "compliance"})
  rescue
    error in [RuntimeError, ArgumentError] ->
      Logger.error("Nebu.Admin.SecretsLive: reveal failed error=#{inspect(error.__struct__)}")
      {:error, :store_unavailable}
  end

  @doc false
  # The text of the notice for each revoke error (public so the wording is unit-testable; it never carries a value).
  def revoke_message(:plan_changed),
    do: "The versions changed while you were confirming. Nothing was revoked. Please reload the page, check the versions and try again."

  def revoke_message(:last_version_of_required_secret),
    do: "This is the last version of a required secret and cannot be revoked."

  def revoke_message(:cannot_deactivate_required),
    do: "This is a required secret and must keep an active version, so it cannot be deactivated. Nothing was changed."

  def revoke_message(:not_active_version), do: "Only the active version can be revoked and deactivated. Nothing was changed."
  def revoke_message(:already_revoked), do: "That version is already revoked."
  def revoke_message(:version_not_found), do: "That version does not exist."
  def revoke_message(:unregistered), do: "This secret is not registered."
  def revoke_message(:store_unavailable), do: "The secret store is unavailable. Nothing was changed."
  def revoke_message(_other), do: "The version could not be revoked. Nothing was changed."

  defp reveal_message(:read_disabled), do: "Reveal is disabled."
  defp reveal_message(:not_displayable), do: "This value is not valid UTF-8 and cannot be shown in the browser."
  defp reveal_message(:not_set), do: "This secret has no value to reveal."
  defp reveal_message(:audit_failed), do: "The reveal could not be audited, so nothing was revealed."
  defp reveal_message(_other), do: "The value could not be revealed."

  defp require_compliance(socket) do
    if SecretsAccess.compliance?(socket.assigns.current_user), do: :ok, else: {:error, :forbidden}
  end

  defp deny(socket), do: assign(socket, pending_revoke: nil, notice: {:error, "You are not allowed to do that."})

  defp parse_target(%{"name" => name, "version" => version}) when is_binary(name) and is_binary(version) do
    case Integer.parse(version) do
      {n, ""} when n > 0 -> {:ok, name, n}
      _ -> :error
    end
  end

  defp parse_target(_), do: :error

  defp live_version?(socket, name, version) do
    socket.assigns.secret != nil and socket.assigns.secret.name == name and
      Enum.any?(socket.assigns.versions, &(&1.version == version and is_nil(&1.revoked_at)))
  end

  # ── data ──────────────────────────────────────────────────────────────────

  defp load_list(socket) do
    entries = Nebu.Secrets.list()
    groups = entries |> Enum.group_by(&group_of(&1.name)) |> Enum.sort_by(&elem(&1, 0))

    assign(socket,
      groups: groups,
      secret: nil,
      versions: [],
      pending_revoke: nil,
      reveal_enabled: Nebu.Secrets.reveal_enabled?()
    )
  end

  defp load_history(socket, name) do
    case Nebu.Secrets.list() |> Enum.find(&(&1.name == name)) do
      nil ->
        {:noreply, socket |> put_flash(:error, "This secret is not registered.") |> push_navigate(to: @list_path)}

      entry ->
        socket =
          socket
          |> assign(secret: entry, page_title: "Secret history", groups: [], reveal_enabled: false)
          |> reload_history()

        {:noreply, socket}
    end
  end

  defp reload_history(%{assigns: %{secret: %{name: name}}} = socket) do
    case Nebu.Secrets.history(name) do
      {:ok, versions} -> assign(socket, versions: versions)
      {:error, _reason} -> assign(socket, versions: [], notice: {:error, "The history could not be loaded."})
    end
  end

  defp reload_history(socket), do: socket

  defp group_of(name), do: name |> String.split(".") |> Enum.take(2) |> Enum.join(".")

  # ── render ────────────────────────────────────────────────────────────────

  @impl true
  def render(%{live_action: :history} = assigns) do
    ~H"""
    <div class="admin-secrets" data-page="secrets">
      <%!-- the page behind the revoke dialog: while the dialog is open it is inert (no Tab, no click, hidden from assistive technology) --%>
      <div id="secrets-background" inert={@pending_revoke != nil} aria-hidden={if @pending_revoke, do: "true"}>
        <h1 id="secrets-heading" tabindex="-1" class="text-2xl font-bold mb-2">Secret history: {@secret.label}</h1>
        <p class="mb-4">
          <code>{@secret.name}</code>
          &mdash; <.link navigate="/admin/secrets" class="link link-primary">Back to all secrets</.link>
        </p>

        <.messages flash={@flash} notice={@notice} />

        <p :if={@versions == []} class="text-base-content/70">No versions have been stored for this secret yet.</p>

        <div :if={@versions != []} class="overflow-x-auto" tabindex="0" role="region" aria-label={"Versions of " <> @secret.label}>
          <table class="table table-zebra w-full">
            <caption class="sr-only">Versions of {@secret.label}, newest first. Values are never shown.</caption>
            <thead>
              <tr>
                <th scope="col">Version</th>
                <th scope="col">Fingerprint</th>
                <th scope="col">Created by</th>
                <th scope="col">Created at</th>
                <th scope="col">State</th>
                <th scope="col">Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={v <- @versions} data-role="secret-version-row" data-version={v.version}>
                <td data-field="version">{v.version}</td>
                <td data-field="fingerprint"><code>{v.fingerprint}</code></td>
                <td data-field="created-by">{v.created_by}</td>
                <td data-field="created-at">{format_time(v.created_at)}</td>
                <td data-field="state">{state_text(v)}</td>
                <td>
                  <button :if={is_nil(v.revoked_at)} id={"revoke-version-#{v.version}"} type="button" class="btn btn-sm btn-error" data-role="revoke-version" phx-click="request_revoke" phx-value-name={@secret.name} phx-value-version={v.version} aria-label={"Revoke version #{v.version} of #{@secret.label}"}>
                    Revoke
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>

      <%!-- a real modal: an overlay above the page, a Tab trap + focus return by the SecretRevokeModal hook (app.js), Escape cancels --%>
      <div :if={@pending_revoke} id="revoke-confirm-overlay" class="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4">
        <div id="revoke-confirm-dialog" data-role="revoke-confirm" role="dialog" aria-modal="true" aria-labelledby="revoke-confirm-title" aria-describedby="revoke-confirm-text" phx-hook="SecretRevokeModal" data-trigger-id={"revoke-version-#{@pending_revoke.version}"} phx-window-keydown="cancel_revoke" phx-key="Escape" class="card bg-base-200 border border-error p-4 max-w-lg w-full">
          <h2 id="revoke-confirm-title" class="text-lg font-semibold">Revoke version {@pending_revoke.version}?</h2>
          <p id="revoke-confirm-text" class="my-2">
            <%= cond do %>
              <% !@pending_revoke.active? -> %>
                Version {@pending_revoke.version} will stop being used. The active version stays unchanged.
              <% @pending_revoke.successor -> %>
                Version {@pending_revoke.version} will stop being used. Version {@pending_revoke.successor} becomes the active version.
              <% @secret.required -> %>
                Version {@pending_revoke.version} is the last version of a required secret and cannot be revoked.
              <% true -> %>
                Version {@pending_revoke.version} will stop being used. No version will be active afterwards.
            <% end %>
            A revoked version cannot be restored.
            <span data-field="secret-name">Secret: <code>{@pending_revoke.name}</code></span>
          </p>
          <div class="flex gap-2">
            <button id="revoke-confirm-cancel" type="button" class="btn btn-outline" phx-click="cancel_revoke" autofocus phx-mounted={JS.focus()}>
              Cancel
            </button>
            <button :if={!@pending_revoke.active? or @pending_revoke.successor} id="revoke-confirm-confirm" type="button" class="btn btn-error" phx-click="confirm_revoke" phx-value-name={@pending_revoke.name} phx-value-version={@pending_revoke.version}>
              Confirm revoke
            </button>
            <button :if={@pending_revoke.active? and not @secret.required} id="revoke-confirm-deactivate" type="button" class="btn btn-outline border-error text-status-error-text hover:bg-error hover:text-error-content hover:border-error" phx-click="confirm_revoke" phx-value-name={@pending_revoke.name} phx-value-version={@pending_revoke.version} phx-value-deactivate="true">
              Revoke and deactivate
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="admin-secrets" data-page="secrets">
      <h1 id="secrets-heading" tabindex="-1" class="text-2xl font-bold mb-2">Secrets</h1>
      <p class="text-base-content/70 mb-4">
        Credentials Nebu uses, by the part of the system that needs them. Values are never shown here.
        Versions are kept and can be revoked, never deleted.
      </p>

      <.messages flash={@flash} notice={@notice} />

      <div id="secret-reveal-output" phx-update="ignore" role="region" aria-label="Revealed secret value" tabindex="-1" hidden></div>
      <span :if={@revealed} id="secret-reveal-payload" phx-hook="SecretReveal" data-name={@revealed.name} data-value={@revealed.value} hidden>
        {@revealed.value}
      </span>

      <section :for={{group, entries} <- @groups} class="mb-8" aria-labelledby={"group-" <> group}>
        <h2 id={"group-" <> group} class="text-lg font-semibold mb-2">{group}</h2>
        <div class="overflow-x-auto" tabindex="0" role="region" aria-label={"Secrets of " <> group}>
          <table class="table table-zebra w-full">
            <caption class="sr-only">Secrets of {group}</caption>
            <thead>
              <tr>
                <th scope="col">Secret</th>
                <th scope="col">Source</th>
                <th scope="col">Version</th>
                <th scope="col">Fingerprint</th>
                <th scope="col">Required</th>
                <th scope="col">Status</th>
                <th scope="col">Actions</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={e <- entries} data-role="secret-row" data-secret-name={e.name}>
                <td>
                  <span data-field="label">{e.label}</span><br /><code class="text-xs">{e.name}</code>
                </td>
                <td data-field="source">{source_text(e.status.source)}</td>
                <td>
                  <span data-field="version">{if e.status.version, do: e.status.version, else: ""}</span>
                  <.none_marker :if={is_nil(e.status.version)} />
                </td>
                <td>
                  <span data-field="fingerprint">{if e.status.fingerprint, do: e.status.fingerprint, else: ""}</span>
                  <.none_marker :if={is_nil(e.status.fingerprint)} />
                </td>
                <td>
                  <span data-field="required" class={["badge", if(e.required, do: "badge-info", else: "badge-ghost")]}>{if e.required, do: "required", else: "optional"}</span>
                </td>
                <td>
                  <span data-field="status-text">{status_text(e.status)}</span>
                  <span :if={e.status.not_after} data-field="not-after"><br />Expires {format_time(e.status.not_after)}</span>
                </td>
                <td>
                  <form :if={admin?(@current_user)} action={set_path(e.name)} method="post" class="flex flex-col gap-1">
                    <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
                    <input type="hidden" name="_click_proof" value="" data-click-proof />
                    <label for={"secret-value-" <> e.name} class="text-sm">New value for {e.label}</label>
                    <input id={"secret-value-" <> e.name} type="password" name="secret[value]" autocomplete="new-password" class="input input-bordered input-sm" disabled={not e.status.writable?} aria-describedby={"secret-status-" <> e.name} />
                    <span id={"secret-status-" <> e.name} class="text-xs text-base-content/70">
                      {if e.status.writable?, do: "Write-only: the current value is never shown.", else: "Set by environment — read-only."}
                    </span>
                    <button type="submit" class="btn btn-sm btn-primary" disabled={not e.status.writable?} aria-label={"Set value for " <> e.label}>Set value</button>
                  </form>
                  <.link :if={compliance?(@current_user)} navigate={history_path(e.name)} class="link link-primary" aria-label={"History of " <> e.label}>History</.link>
                  <button :if={compliance?(@current_user) and @reveal_enabled and e.status.source != :unset} id={"reveal-" <> e.name} type="button" class="btn btn-sm btn-outline ml-2" phx-click="reveal" phx-value-name={e.name} aria-label={"Reveal value of " <> e.label}>
                    Reveal
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>
    </div>
    """
  end

  attr :flash, :map, required: true
  attr :notice, :any, default: nil

  defp messages(assigns) do
    ~H"""
    <p :if={Phoenix.Flash.get(@flash, :info)} id="secrets-flash" tabindex="-1" phx-mounted={JS.focus()} class="alert alert-success my-4" role="status" data-role="toast" data-toast-kind="success">
      {Phoenix.Flash.get(@flash, :info)}
    </p>
    <p :if={Phoenix.Flash.get(@flash, :error)} id="secrets-flash-error" tabindex="-1" phx-mounted={JS.focus()} class="alert alert-error my-4" role="alert" data-role="toast" data-toast-kind="error">
      {Phoenix.Flash.get(@flash, :error)}
    </p>
    <p :if={match?({:info, _}, @notice)} id="secrets-notice" tabindex="-1" class="alert alert-success my-4" role="status" data-role="notice">
      {elem(@notice, 1)}
    </p>
    <p :if={match?({:error, _}, @notice)} id="secrets-notice" tabindex="-1" class="alert alert-error my-4" role="alert" data-role="notice">
      {elem(@notice, 1)}
    </p>
    """
  end

  # An empty Version / Fingerprint cell (secret not set): a dash for the eye, "none" for a screen reader.
  defp none_marker(assigns) do
    ~H"""
    <span aria-hidden="true">&mdash;</span><span class="sr-only">none</span>
    """
  end

  # ── view helpers ──────────────────────────────────────────────────────────

  defp admin?(user), do: SecretsAccess.admin?(user)
  defp compliance?(user), do: SecretsAccess.compliance?(user)

  defp set_path(name), do: "/admin/secrets/" <> URI.encode(name, &URI.char_unreserved?/1)
  defp history_path(name), do: set_path(name) <> "/history"

  defp source_text(:env), do: "environment"
  defp source_text(:db), do: "database"
  defp source_text(_), do: "unset"

  defp status_text(%{source: :env, writable?: false}), do: "Set by environment — read-only"
  defp status_text(%{source: :env}), do: "Provided by environment (a value set here takes precedence)"
  defp status_text(%{source: :db}), do: "Set in the database"
  defp status_text(_), do: "Not set"

  defp state_text(%{revoked_at: %DateTime{}}), do: "Revoked"
  defp state_text(%{revoked_at: %NaiveDateTime{}}), do: "Revoked"
  defp state_text(%{active?: true}), do: "Active"
  defp state_text(_), do: "Superseded"

  defp format_time(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
  defp format_time(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
  defp format_time(_), do: "—"
end
