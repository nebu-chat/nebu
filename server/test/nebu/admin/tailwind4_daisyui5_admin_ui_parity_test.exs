defmodule Nebu.Admin.Tailwind4Daisyui5AdminUiParityTest do
  @moduledoc """
  ATDD for story `tailwind4-daisyui5-admin-ui-parity` (REQ-2026-001) — Tailwind CSS 4 and DaisyUI 5 upgrade with unchanged Admin UI.

  One test per Gherkin scenario, tagged `@tag ac: "<scenario-slug>"`. Red until the story is implemented.

  Strategy: the upgrade is observable server-side in three places — the asset toolchain
  (`server/assets/package.json`, `server/assets/css/app.css` as CSS-first Tailwind 4 config),
  the committed build artefact (`server/priv/static/assets/app.css`) and the rendered admin
  HTML. Pixel/axe checks run in the Playwright feature (`tailwind4-daisyui5-admin-ui-parity.feature`).
  Crash/restart: NOT APPLICABLE (no process state).
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  @endpoint Nebu.Admin.Endpoint
  @secret_key_base String.duplicate("nebu-admin-test-secret-key-base!", 2)

  @server_root Path.expand("../../..", __DIR__)
  @package_json Path.join(@server_root, "assets/package.json")
  @source_css Path.join(@server_root, "assets/css/app.css")
  @built_css Path.join(@server_root, "priv/static/assets/app.css")

  # Admin pages that render form controls (inputs / selects) and labels.
  @form_pages [
    "/admin/config",
    "/admin/rooms/new",
    "/admin/media/settings",
    "/admin/logs/config",
    "/admin/config/claim-mapping",
    "/admin/config/role-mapping"
  ]

  # The logs-config retention fields are server-conditional (`:if={@state.info_enabled}` /
  # `debug_enabled`, absent in the default state), so the controller-rendered page has no
  # labelled fields. That page is therefore checked through its template rendered with both
  # levels enabled, so its migrated labels exist and `labels != []` stays mandatory everywhere.
  @logs_config_enabled_state %{
    info_enabled: true,
    info_days: "7",
    info_max_entries: "1000",
    debug_enabled: true,
    debug_days: "1",
    debug_max_entries: "100"
  }

  # DaisyUI 4-only form markup that DaisyUI 5 no longer styles (removed components/classes).
  @daisyui4_only_classes ~w(form-control label-text label-text-alt input-bordered select-bordered textarea-bordered)

  setup do
    Application.put_env(:nebu_http, :admin_csrf_bypass, true)
    on_exit(fn -> Application.delete_env(:nebu_http, :admin_csrf_bypass) end)
    :ok
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp admin_conn(path) do
    %{conn(:get, path) | secret_key_base: @secret_key_base}
    |> Nebu.Admin.Endpoint.admin_session([])
    |> fetch_session()
    |> put_session("current_user", %{
      "admin" => true,
      "sub" => "admin-1",
      "matrix_user_id" => "@admin:test.local"
    })
    |> Nebu.OAuth.TestSupport.put_strict_fetch_headers()
    |> put_session("admin_reauth", Nebu.OAuth.TestSupport.fresh_marker("admin-1", 0, "auth_time", path))
  end

  defp anon_conn(path) do
    %{conn(:get, path) | secret_key_base: @secret_key_base}
    |> Nebu.Admin.Endpoint.admin_session([])
    |> fetch_session()
  end

  defp call(conn), do: @endpoint.call(conn, @endpoint.init([]))

  defp render_page(path) do
    conn = path |> admin_conn() |> call()
    assert conn.status == 200, "GET #{path} expected 200, got #{conn.status}"
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    doc
  end

  defp render_logs_config_enabled do
    html =
      %{state: @logs_config_enabled_state, flash: %{}}
      |> Nebu.Admin.LogsConfigHTML.index()
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    {:ok, doc} = Floki.parse_fragment(html)
    doc
  end

  defp class_tokens(node) do
    node |> Floki.attribute("class") |> Enum.flat_map(&String.split/1)
  end

  # ── Scenario 1 ─────────────────────────────────────────────────────────────

  # Scenario: Admin form controls render with the same bordered style
  #   Given the Admin UI is served with the upgraded assets
  #   When I open an Admin form page with text inputs and selects
  #   Then the inputs and selects show the same borders and layout as before the upgrade
  @tag ac: "admin-form-controls-render-with-the-same-bordered-style"
  test "Scenario: Admin form controls render with the same bordered style" do
    # Given: upgraded toolchain and a Tailwind 4 build artefact
    pkg = @package_json |> File.read!() |> Jason.decode!()
    dev_deps = Map.get(pkg, "devDependencies", %{})

    assert dev_deps["tailwindcss"] =~ ~r/^[\^~]?4\./, "tailwindcss must be 4.x, got #{inspect(dev_deps["tailwindcss"])}"
    assert dev_deps["daisyui"] =~ ~r/^[\^~]?5\./, "daisyui must be 5.x, got #{inspect(dev_deps["daisyui"])}"

    source = File.read!(@source_css)
    assert source =~ ~r/@import\s+["']tailwindcss["']/, "app.css must use the Tailwind 4 CSS-first entry"
    assert source =~ ~r/@plugin\s+["']daisyui["']/, "app.css must load DaisyUI 5 via @plugin"

    built = File.read!(@built_css)
    assert built =~ ~r{/\*! tailwindcss v4\.}, "priv/static/assets/app.css must be built by Tailwind 4"

    # The bordered look must survive: DaisyUI 5 .input / .select carry a border natively
    for component <- ["input", "select"] do
      assert built =~ ~r/\.#{component}\{[^}]*border/, ".#{component} must still define a border in the built CSS"
    end

    # DaisyUI 5 emits its components in sublayers nested inside `@layer utilities`; cascade-layer
    # order beats specificity, so parity overrides and the media-badge colours must NOT live in
    # the lower `components` layer (they would be dead code). They are declared directly in
    # `@layer utilities` (outranks the nested daisyui sublayers).
    refute source =~ ~r/@layer\s+components\s*\{/,
           "app.css must not declare rules in `@layer components` (DaisyUI 5 rules in utilities outrank it)"

    assert built =~ ~r/@layer utilities\{@layer daisyui\./, "DaisyUI 5 sublayers are expected nested in utilities"

    {utilities_start, _} = :binary.match(built, "@layer utilities{")
    utilities_css = binary_part(built, utilities_start, byte_size(built) - utilities_start)

    for rule <- [
          ":where(.input,.select,.textarea){width:auto}",
          ":where(.btn:not(.btn-xs,.btn-sm,.btn-lg,.btn-xl)){--size:3rem}",
          ".media-badge--released{",
          ".media-badge--terminal{"
        ] do
      assert utilities_css =~ rule, "#{rule} must be emitted inside `@layer utilities` in the built CSS"
    end

    # When: an admin form page with inputs is rendered
    doc = render_page("/admin/config")
    inputs = Floki.find(doc, "form input.input")
    assert inputs != [], "expected DaisyUI .input controls on /admin/config"

    # Then: no dead DaisyUI 4 border modifier left behind that DaisyUI 5 ignores
    leftovers =
      doc
      |> Floki.find("input, select, textarea")
      |> Enum.flat_map(&class_tokens/1)
      |> Enum.filter(&(&1 in ~w(input-bordered select-bordered textarea-bordered)))

    assert leftovers == [], "DaisyUI 4-only border classes still rendered: #{inspect(Enum.uniq(leftovers))}"
  end

  # ── Scenario 2 ─────────────────────────────────────────────────────────────

  # Scenario: Form labels stay associated with their controls
  #   Given the Admin UI is served with the upgraded assets
  #   When I open an Admin form page that uses labelled fields
  #   Then each label is associated with its control and the label text is displayed as before
  @tag ac: "form-labels-stay-associated-with-their-controls"
  test "Scenario: Form labels stay associated with their controls" do
    pages =
      Enum.map(@form_pages, fn
        "/admin/logs/config" = path -> {path, render_logs_config_enabled()}
        path -> {path, render_page(path)}
      end)

    for {path, doc} <- pages do
      ids = doc |> Floki.attribute("[id]", "id") |> MapSet.new()
      labels = Floki.find(doc, "label")

      assert labels != [], "#{path}: expected labelled fields"

      for {"label", attrs, _children} = label <- labels do
        for_id =
          case List.keyfind(attrs, "for", 0) do
            {_, v} -> v
            nil -> nil
          end

        wraps_control? = Floki.find(label, "input, select, textarea") != []

        assert wraps_control? or (for_id != nil and MapSet.member?(ids, for_id)),
               "#{path}: label #{inspect(label |> Floki.text() |> String.trim())} is not associated with a control"
      end

      # Label text keeps its styling hooks: no DaisyUI 4-only form classes (dead in DaisyUI 5)
      stale =
        doc
        |> Floki.find("[class]")
        |> Enum.flat_map(&class_tokens/1)
        |> Enum.filter(&(&1 in @daisyui4_only_classes))
        |> Enum.uniq()

      assert stale == [], "#{path}: DaisyUI 4-only classes no longer styled by DaisyUI 5: #{inspect(stale)}"
    end
  end

  # ── Bugfix: DaisyUI 4-only classes on the Secrets page (ADR-033) ───────────

  # Scenario: No Admin UI page uses a DaisyUI 4-only class after the rebase onto main
  #   Given the Admin UI pages including the role mapping page and the Secrets page
  #   When the pages are rendered
  #   Then no element carries a class that DaisyUI 5 removed, in particular "input-bordered"
  #   And the inputs keep their other classes, ids, names, labels and aria attributes
  #
  # The Secrets page is a LiveView that needs the DB for its list, so its `render/1` is rendered
  # directly with static assigns (an admin session, one writable and one env-locked secret).
  @tag ac: "no-admin-ui-page-uses-a-daisyui-4-only-class-after-the-rebase-onto-main"
  test "Scenario: No Admin UI page uses a DaisyUI 4-only class after the rebase onto main" do
    entry = fn name, writable? ->
      %{
        name: name,
        label: "Label of #{name}",
        required: true,
        status: %{
          source: if(writable?, do: :db, else: :env),
          version: 1,
          fingerprint: "abcd1234",
          not_after: nil,
          writable?: writable?
        }
      }
    end

    assigns = %{
      live_action: :index,
      flash: %{},
      notice: nil,
      revealed: nil,
      reveal_enabled: false,
      current_user: %{"admin" => true, "role" => "admin", "sub" => "admin-1", "matrix_user_id" => "@admin:test.local"},
      groups: [{"test.alpha", [entry.("test.alpha.plain_key", true), entry.("test.alpha.locked_key", false)]}]
    }

    html = assigns |> Nebu.Admin.SecretsLive.render() |> Phoenix.LiveViewTest.rendered_to_string()
    {:ok, doc} = Floki.parse_fragment(html)

    # Given/When: the Secrets page rendered its set-value inputs
    inputs = Floki.find(doc, "input[id^=secret-value-]")
    assert length(inputs) == 2, "expected one secret-value-* input per secret, got #{length(inputs)}"

    # Then: no DaisyUI 4-only class anywhere on the page, in particular no input-bordered
    stale =
      doc
      |> Floki.find("[class]")
      |> Enum.flat_map(&class_tokens/1)
      |> Enum.filter(&(&1 in @daisyui4_only_classes))
      |> Enum.uniq()

    assert stale == [], "Secrets page: DaisyUI 4-only classes no longer styled by DaisyUI 5: #{inspect(stale)}"

    # And: the inputs keep their other classes, ids, names, labels and aria attributes
    ids = doc |> Floki.attribute("[id]", "id") |> MapSet.new()

    for input <- inputs do
      [id] = Floki.attribute(input, "id")
      assert class_tokens(input) -- ["input", "input-sm"] == [], "unexpected classes on #{id}: #{inspect(class_tokens(input))}"
      assert "input" in class_tokens(input) and "input-sm" in class_tokens(input)
      assert Floki.attribute(input, "name") == ["secret[value]"]
      assert Floki.attribute(input, "type") == ["password"]
      assert Floki.attribute(input, "autocomplete") == ["new-password"]

      [describedby] = Floki.attribute(input, "aria-describedby")
      assert MapSet.member?(ids, describedby), "#{id}: aria-describedby #{describedby} does not point to an element"
      assert Floki.find(doc, ~s(label[for="#{id}"])) != [], "#{id}: no label associated"
    end
  end

  # ── Scenario 3 ─────────────────────────────────────────────────────────────

  # Scenario: Theme colours keep WCAG AA contrast
  #   Given the "nebu" DaisyUI theme is applied to the Admin UI
  #   When the axe-core accessibility checks run on the Admin pages
  #   Then no colour contrast violations are reported
  @tag ac: "theme-colours-keep-wcag-aa-contrast"
  test "Scenario: Theme colours keep WCAG AA contrast" do
    # Given: the nebu theme is applied via data-theme
    doc = render_page("/admin/config")
    assert Floki.attribute(doc, "html", "data-theme") == ["nebu"]

    # DaisyUI 5 defines custom themes in CSS: @plugin "daisyui/theme" { name: "nebu"; --color-*: ...; }
    source = File.read!(@source_css)

    assert [_, block] = Regex.run(~r/@plugin\s+["']daisyui\/theme["']\s*\{([^}]*name:\s*["']nebu["'][^}]*)\}/s, source),
           "app.css must define the nebu theme with @plugin \"daisyui/theme\""

    colors =
      ~r/--color-([a-z0-9-]+):\s*([^;]+);/
      |> Regex.scan(block)
      |> Map.new(fn [_, name, value] -> {name, parse_color(String.trim(value))} end)

    # Then: every foreground/background pair keeps WCAG AA (4.5:1 for text)
    pairs = [
      {"primary", "primary-content"},
      {"secondary", "secondary-content"},
      {"accent", "accent-content"},
      {"base-100", "base-content"},
      {"base-200", "base-content"},
      {"base-300", "base-content"},
      {"success", "success-content"},
      {"warning", "warning-content"},
      {"error", "error-content"},
      {"info", "info-content"}
    ]

    for {bg, fg} <- pairs do
      assert colors[bg] && colors[fg], "nebu theme must define --color-#{bg} and --color-#{fg}"
      ratio = contrast(colors[bg], colors[fg])
      assert ratio >= 4.5, "#{fg} on #{bg} has contrast #{Float.round(ratio, 2)}:1, below WCAG AA 4.5:1"
    end
  end

  # ── Scenario 4 ─────────────────────────────────────────────────────────────

  # Scenario: Unauthorized access to the Admin UI is still rejected
  #   Given I am not logged in as an administrator
  #   When I request an Admin UI page after the upgrade
  #   Then I am denied access as before the upgrade
  @tag ac: "unauthorized-access-to-the-admin-ui-is-still-rejected"
  test "Scenario: Unauthorized access to the Admin UI is still rejected" do
    for path <- ["/admin/config", "/admin/users", "/admin/rooms/new", "/admin/media/settings"] do
      conn = path |> anon_conn() |> call()

      assert conn.status == 302, "#{path}: expected redirect for anonymous request, got #{conn.status}"
      assert [location] = get_resp_header(conn, "location")
      assert location =~ "/admin/login"
      refute conn.resp_body =~ "<form", "#{path}: anonymous response must not leak admin form markup"
    end

    # After the upgrade the (public) login page is still served, styled by the upgraded stylesheet
    login = "/admin/login" |> anon_conn() |> call()
    assert login.status == 200
    assert login.resp_body =~ "/admin/static/assets/app.css"

    css = "/admin/static/assets/app.css" |> anon_conn() |> call()
    assert css.status == 200
    assert css.resp_body =~ ~r{/\*! tailwindcss v4\.}, "served stylesheet must be the Tailwind 4 build"
  end

  # ── colour maths (WCAG 2.x relative luminance; hex and oklch inputs) ───────

  defp parse_color("#" <> hex) when byte_size(hex) == 6 do
    <<r::binary-size(2), g::binary-size(2), b::binary-size(2)>> = hex
    Enum.map([r, g, b], &(String.to_integer(&1, 16) / 255))
  end

  defp parse_color("oklch(" <> rest) do
    [l, c, h] =
      rest
      |> String.trim_trailing(")")
      |> String.split(~r{[\s/]+}, trim: true)
      |> Enum.take(3)
      |> Enum.with_index()
      |> Enum.map(fn
        {v, 0} -> if String.ends_with?(v, "%"), do: parse_num(String.trim_trailing(v, "%")) / 100, else: parse_num(v)
        {v, _} -> parse_num(String.trim_trailing(v, "deg"))
      end)

    oklch_to_srgb(l, c, h)
  end

  defp parse_color(other), do: flunk("unsupported colour format in nebu theme: #{inspect(other)}")

  defp parse_num(s) do
    {n, _} = Float.parse(if String.starts_with?(s, "."), do: "0" <> s, else: s)
    n
  end

  defp oklch_to_srgb(l, c, h) do
    hr = h * :math.pi() / 180
    a = c * :math.cos(hr)
    b = c * :math.sin(hr)

    l_ = :math.pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
    m_ = :math.pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
    s_ = :math.pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)

    [
      4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_,
      -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_,
      -0.0041960863 * l_ - 0.7034186147 * m_ + 1.7076147010 * s_
    ]
    |> Enum.map(fn v ->
      v = min(max(v, 0.0), 1.0)
      if v <= 0.0031308, do: 12.92 * v, else: 1.055 * :math.pow(v, 1 / 2.4) - 0.055
    end)
  end

  defp luminance(rgb) do
    [r, g, b] =
      Enum.map(rgb, fn c ->
        if c <= 0.03928, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
      end)

    0.2126 * r + 0.7152 * g + 0.0722 * b
  end

  defp contrast(a, b) do
    [lo, hi] = Enum.sort([luminance(a), luminance(b)])
    (hi + 0.05) / (lo + 0.05)
  end
end
