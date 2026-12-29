# Reference Bandit server for the cross-server benchmark.
#
# Mirrors the livery/cowboy reference handlers:
#   GET  /            -> 200 application/json {"ok":true}
#   GET  /bytes/<n>   -> 200 text/plain, n bytes
#   POST /echo        -> 200 application/json, the request body echoed
#   POST /form        -> 200 application/json, decoded form pair count
#   GET  /gzip        -> 200 application/json, ~4 KiB payload (Bandit gzips on Accept-Encoding: gzip)
#
# Run:
#   elixir bench/servers/bandit_server.exs <port>                  # HTTP/1.1
#   elixir bench/servers/bandit_server.exs <port> <cert> <key>     # HTTPS (h2 via ALPN)
#
# Pulls Bandit (and Plug, Thousand Island) via Mix.install on first run,
# which needs network access; compiled artifacts are cached afterwards.

{port, scheme, extra} =
  case System.argv() do
    [p, cert, key] ->
      {String.to_integer(p), :https, [certfile: cert, keyfile: key]}

    [p | _] ->
      {String.to_integer(p), :http, []}

    [] ->
      {9103, :http, []}
  end

Mix.install([:bandit])

defmodule BenchPlug do
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST", request_path: "/echo"} = conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 16_000_000)
    conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end

  def call(%Plug.Conn{method: "POST", request_path: "/form"} = conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 16_000_000)
    count = body |> URI.query_decoder() |> Enum.to_list() |> length()
    conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"count":#{count}}))
  end

  def call(%Plug.Conn{method: "POST", request_path: "/post1m"} = conn, _opts) do
    {bytes, conn} = count_body(conn, 0)
    conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"bytes":#{bytes}}))
  end

  defp count_body(conn, acc) do
    case read_body(conn) do
      {:ok, chunk, conn} -> {acc + byte_size(chunk), conn}
      {:more, chunk, conn} -> count_body(conn, acc + byte_size(chunk))
      {:error, _} -> {acc, conn}
    end
  end

  def call(%Plug.Conn{method: "GET", request_path: "/gzip"} = conn, _opts) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, gzip_payload())
  end

  def call(%Plug.Conn{method: "GET", request_path: "/bytes/" <> n} = conn, _opts) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, payload(String.to_integer(n)))
  end

  def call(conn, _opts) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, ~s({"ok":true}))
  end

  # Cached sized payload (built once), matching the livery/cowboy handlers.
  defp payload(size) do
    case :persistent_term.get({:bench_payload, size}, nil) do
      nil ->
        p = String.duplicate("x", size)
        :persistent_term.put({:bench_payload, size}, p)
        p

      p ->
        p
    end
  end

  # Cached ~4 KiB compressible JSON payload, matching livery/cowboy.
  defp gzip_payload do
    case :persistent_term.get({:bench_payload, :gzip_4k}, nil) do
      nil ->
        row =
          ~s({"id":1001,"name":"livery-bench","tags":["http1","http2","http3"],"active":true,"score":98.5,"note":"compressible-json-row"},)

        p = "[" <> String.duplicate(row, 30) <> ~s({"id":1031,"name":"last"}])
        :persistent_term.put({:bench_payload, :gzip_4k}, p)
        p

      p ->
        p
    end
  end
end

{:ok, _} = Bandit.start_link([plug: BenchPlug, scheme: scheme, port: port] ++ extra)
IO.puts("READY bandit #{scheme} #{port}")
Process.sleep(:infinity)
