defmodule Nebu.Secrets.SecretRedactionTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`).

  Covers AC7 (the `%Nebu.Secrets.Secret{}` struct returned by `fetch/1`): "A test asserts
  `inspect/1`, `Logger` metadata and crash-report formatting never contain the value." Plus the
  Dev Notes' stronger promise that the value is held in a closure so even `:io_lib ~p`,
  `Map.from_struct` and `inspect(structs: false)` cannot print it.

  Target: `Nebu.Secrets.Secret` (`server/lib/nebu/secrets/secret.ex`, does not exist yet).
  The only public way to obtain a `%Secret{}` is `Nebu.Secrets.fetch/1` (no constructor is
  pinned by the story), so every test obtains one through the ENV seam. All plaintexts are
  synthetic. The plaintext is reachable ONLY via `Secret.expose/1`.

  Not asserted (cannot be redacted by design): `:erlang.term_to_binary/1` or
  `:erlang.fun_info(fun, :env)` on the closure.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets.Secret
  alias Nebu.Secrets.TestSupport.Holder

  require Logger

  @name "test.alpha.plain_key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  setup do
    isolate!()
    value = "ac7-plaintext-" <> unique_value("redaction")
    set_env!(%{@var => value})
    {:ok, value: value, secret: fetch_secret!(@name)}
  end

  describe "AC7: expose/1 is the only way to the plaintext" do
    test "Secret.expose/1 returns the plaintext", %{secret: secret, value: value} do
      assert Secret.expose(secret) == value
    end

    test "the struct has no field holding the plaintext binary", %{secret: secret, value: value} do
      for {_field, field_value} <- Map.from_struct(secret) do
        refute is_binary(field_value) and String.contains?(field_value, value)
      end
    end
  end

  describe "AC7: Inspect is redacted" do
    test "inspect/1", %{secret: secret, value: value} do
      out = inspect(secret)
      refute out =~ value
      assert out != ""
    end

    test "inspect/2 with generous limits and pretty printing", %{secret: secret, value: value} do
      refute inspect(secret, limit: :infinity, printable_limit: :infinity, pretty: true, width: 200) =~ value
    end

    test "inspect/2 with structs: false (bypasses the Inspect impl)", %{secret: secret, value: value} do
      refute inspect(secret, structs: false) =~ value
      refute inspect(secret, structs: false, limit: :infinity, printable_limit: :infinity) =~ value
    end

    test "inspect of containers holding the struct", %{secret: secret, value: value} do
      refute inspect([secret, {secret}, %{k: secret}, %{secret => 1}, [a: secret]]) =~ value
    end

    test "Map.from_struct/1 inspection", %{secret: secret, value: value} do
      refute inspect(Map.from_struct(secret)) =~ value
      refute inspect(Map.from_struct(secret), limit: :infinity, printable_limit: :infinity) =~ value
    end

    test "IO.inspect to a captured device", %{secret: secret, value: value} do
      out = ExUnit.CaptureIO.capture_io(fn -> IO.inspect(secret) end)
      refute out =~ value
      out = ExUnit.CaptureIO.capture_io(:stderr, fn -> IO.inspect(secret, label: "x", structs: false) end)
      refute out =~ value
    end
  end

  describe "AC7: String.Chars is redacted" do
    test "to_string/1", %{secret: secret, value: value} do
      out = to_string(secret)
      assert is_binary(out)
      refute out =~ value
    end

    test "string interpolation", %{secret: secret, value: value} do
      refute "the secret is #{secret}" =~ value
    end

    test "IO.puts / IO.write to a captured device", %{secret: secret, value: value} do
      out = ExUnit.CaptureIO.capture_io(fn -> IO.puts(secret) end)
      refute out =~ value
    end
  end

  describe "AC7: Erlang formatting (:io_lib / ~p / ~w)" do
    test ":io_lib.format ~p", %{secret: secret, value: value} do
      out = ~c"~p" |> :io_lib.format([secret]) |> IO.chardata_to_string()
      refute out =~ value
    end

    test ":io_lib.format ~w and ~tp", %{secret: secret, value: value} do
      for fmt <- [~c"~w", ~c"~tp", ~c"~tw", ~c"~P"] do
        args = if fmt == ~c"~P", do: [secret, 100], else: [secret]
        out = fmt |> :io_lib.format(args) |> IO.chardata_to_string()
        refute out =~ value, "format #{inspect(fmt)} leaked the plaintext"
      end
    end

    test ":io_lib.format ~p on the underlying map form", %{secret: secret, value: value} do
      out = ~c"~p" |> :io_lib.format([Map.from_struct(secret)]) |> IO.chardata_to_string()
      refute out =~ value
    end
  end

  describe "AC7: Logger metadata and messages" do
    test "a %Secret{} as Logger metadata never reaches the formatted output",
         %{secret: secret, value: value} do
      Logger.metadata(secret: secret)
      on_exit(fn -> Logger.reset_metadata([:secret]) end)

      log =
        capture_log([format: "$metadata$message\n", metadata: [:secret]], fn ->
          require Logger
          Logger.error("something happened")
          Logger.warning("again")
          Logger.debug("and at debug")
        end)

      assert log =~ "something happened"
      refute log =~ value
    end

    test "a %Secret{} passed as per-call metadata", %{secret: secret, value: value} do
      log =
        capture_log([format: "$metadata$message\n", metadata: [:secret, :other]], fn ->
          require Logger
          Logger.error("per-call", secret: secret, other: {:wrapped, secret})
        end)

      assert log =~ "per-call"
      refute log =~ value
    end

    test "inspect / interpolation of the struct inside a message", %{secret: secret, value: value} do
      log =
        capture_log(fn ->
          require Logger
          Logger.error("got #{inspect(secret)} and #{secret}")
          Logger.error(fn -> "lazy #{inspect(secret)}" end)
        end)

      assert log =~ "got "
      refute log =~ value
    end
  end

  describe "AC7: crash reports and process introspection" do
    test "GenServer crash report (raise in handle_cast) does not print the plaintext",
         %{secret: secret, value: value} do
      {:ok, pid} = Holder.start(secret)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          GenServer.cast(pid, :crash)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
          # the crash report is logged by the dying process before it exits; flush the logger
          Logger.flush()
        end)

      assert log =~ "holder cast crash"
      refute log =~ value
    end

    test "GenServer crash report where the state is part of the stop reason",
         %{secret: secret, value: value} do
      {:ok, pid} = Holder.start(secret)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          GenServer.cast(pid, :stop_with_state)
          assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2_000
          refute inspect(reason) =~ value
          Logger.flush()
        end)

      refute log =~ value
    end

    test "GenServer crash report where the secret is in the last message",
         %{secret: secret, value: value} do
      {:ok, pid} = Holder.start(secret)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(pid, {:store, secret}))
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
          Logger.flush()
        end)

      assert log =~ "holder call crash"
      refute log =~ value
    end

    test ":sys.get_status / :sys.get_state formatting does not print the plaintext",
         %{secret: secret, value: value} do
      {:ok, pid} = Holder.start(secret)

      refute inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity) =~ value
      refute inspect(:sys.get_state(pid), limit: :infinity, printable_limit: :infinity) =~ value
      refute :io_lib.format(~c"~p", [:sys.get_status(pid)]) |> IO.chardata_to_string() =~ value

      GenServer.stop(pid)
    end

    test "Process.info of the holder (dictionary / messages) does not print the plaintext via inspect",
         %{secret: secret, value: value} do
      {:ok, pid} = Holder.start(secret)
      info = Process.info(pid, [:dictionary, :messages, :links])
      refute inspect(info) =~ value
      GenServer.stop(pid)
    end
  end
end
