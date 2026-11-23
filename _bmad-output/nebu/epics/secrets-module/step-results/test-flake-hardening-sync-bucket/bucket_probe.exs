# Measurement probe (NOT part of the repo): who charges the shared per-IP rate-limit bucket?
#
# Loaded with `elixir -r bucket_probe.exs -S mix test --formatter ExUnit.CLIFormatter --formatter BucketProbe.Formatter ...`
# Writes to $PROBE_OUT:
#   E <os_ms> <event> <module> [test]      ExUnit events (module/test started/finished)
#   C <os_ms> <tier> <key_kind>            one Nebu.Web.Plugs.RateLimit.call/2 (per request, any tier)
#   B <os_ms> <key> <tokens_eff>           sampled bucket (refilled to now, capped at 100) every 100 ms
defmodule BucketProbe.Tracer do
  def start(out) do
    spawn(fn -> loop(out) end)
  end

  defp loop(out) do
    receive do
      {:trace_ts, _pid, :call, _mfa, opts, {mega, sec, micro}} ->
        ms = (mega * 1_000_000 + sec) * 1000 + div(micro, 1000)
        tier = if is_map(opts), do: Map.get(opts, :tier), else: "?"
        key = if is_map(opts), do: Map.get(opts, :key), else: "?"
        IO.write(out, "C #{ms} #{tier} #{key}\n")
        loop(out)

      _other ->
        loop(out)
    end
  end
end

defmodule BucketProbe.Sampler do
  @table :nebu_http_rate_limit_buckets

  def start(out) do
    spawn(fn -> loop(out) end)
  end

  defp loop(out) do
    now = System.monotonic_time(:millisecond)
    wall = System.os_time(:millisecond)

    rows =
      try do
        :ets.tab2list(@table)
      rescue
        ArgumentError -> []
      end

    for {key, tokens, last} <- rows, is_binary(key) do
      eff = min(100.0, tokens + max(0, now - last) * 600 / 60_000.0)
      IO.write(out, "B #{wall} #{key} #{Float.round(eff * 1.0, 1)}\n")
    end

    Process.sleep(100)
    loop(out)
  end
end

defmodule BucketProbe.Formatter do
  use GenServer

  def init(_opts) do
    path = System.get_env("PROBE_OUT") || "/probe/out.log"
    {:ok, out} = File.open(path, [:write, :append, :raw, :delayed_write])
    # raw files cannot be shared across processes; use a non-raw, process-owned file in each helper instead
    File.close(out)
    out = File.open!(path, [:append, :utf8])
    tracer = BucketProbe.Tracer.start(File.open!(path <> ".c", [:append, :utf8]))
    BucketProbe.Sampler.start(File.open!(path <> ".b", [:append, :utf8]))

    :erlang.trace_pattern({Nebu.Web.Plugs.RateLimit, :call, 2}, [{[:"$1", :"$2"], [], [{:message, :"$2"}]}], [:local])
    :erlang.trace(:all, true, [:call, :arity, :timestamp, {:tracer, tracer}])
    {:ok, out}
  end

  def handle_cast({:module_started, %{name: m}}, out), do: ev(out, "module_started", m, "")
  def handle_cast({:module_finished, %{name: m}}, out), do: ev(out, "module_finished", m, "")
  def handle_cast({:test_started, %{module: m, name: n}}, out), do: ev(out, "test_started", m, n)
  def handle_cast({:test_finished, %{module: m, name: n}}, out), do: ev(out, "test_finished", m, n)
  def handle_cast(_other, out), do: {:noreply, out}

  defp ev(out, kind, m, n) do
    IO.write(out, "E #{System.os_time(:millisecond)} #{kind} #{inspect(m)} #{n |> to_string() |> String.replace("\n", " ")}\n")
    {:noreply, out}
  end
end
