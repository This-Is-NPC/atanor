defmodule Atanor.Test.StreamWorker do
  @moduledoc """
  Native test worker exercising HTTP streaming responses, SSE, backpressure,
  mid-stream disconnects, errors, direct `Atanor.HTTP.Stream` producers, and
  streaming outbound egress proxying.
  """
  @behaviour Atanor.Worker

  alias Atanor.{Env, Request, Response}
  alias Atanor.HTTP.Stream, as: HTTPStream

  @impl true
  def route_key(%Request{path: "/cell/" <> rest}, _env) do
    case String.split(rest, "/", parts: 2) do
      [key, _action] when key != "" -> {:cell, "notes", key}
      _ -> :none
    end
  end

  def route_key(_input, _env), do: :none

  @impl true
  def handle_request(%Request{path: "/cell/" <> rest} = req, env) do
    case String.split(rest, "/", parts: 2) do
      [_key, action] -> dispatch(action, req, env)
      _ -> %Response{status: 404, body: "not found"}
    end
  end

  def handle_request(%Request{path: "/" <> action} = req, env), do: dispatch(action, req, env)

  defp dispatch("chunks", req, _env) do
    params = URI.decode_query(req.query)
    count = String.to_integer(params["count"] || "3")
    size = params["size"] && String.to_integer(params["size"])
    delay = String.to_integer(params["delay_ms"] || "0")
    iodata? = params["iodata"] == "1"
    empties? = params["empties"] == "1"
    test = test_pid(req)

    headers =
      [{"content-type", "text/plain"}, {"x-owner-node", Atom.to_string(node())}] ++
        if(params["bad_headers"] == "1",
          do: [{"content-length", "999"}, {"transfer-encoding", "chunked"}],
          else: []
        )

    stream =
      Stream.resource(
        fn ->
          if test, do: send(test, {:stream_started, self(), node()})
          0
        end,
        fn
          i when i >= count ->
            {:halt, i}

          i ->
            if delay > 0, do: Process.sleep(delay)
            idx = i + 1
            if test, do: send(test, {:produced, idx, node()})
            chunk = build_chunk(idx, size, iodata?)
            items = if empties?, do: ["", chunk, ""], else: [chunk]
            {items, idx}
        end,
        fn produced ->
          if test, do: send(test, {:cleaned_up, produced, node()})
        end
      )

    Response.stream(200, headers, stream)
  end

  defp dispatch("sse", req, _env) do
    params = URI.decode_query(req.query)
    count = String.to_integer(params["count"] || "3")
    delay = String.to_integer(params["delay_ms"] || "0")

    stream =
      Stream.resource(
        fn -> 0 end,
        fn
          i when i >= count ->
            {:halt, i}

          i ->
            if delay > 0, do: Process.sleep(delay)
            idx = i + 1
            {["id: #{idx}\ndata: event-#{idx}-#{node()}\n\n"], idx}
        end,
        fn _ -> :ok end
      )

    Response.stream(
      200,
      [{"content-type", "text/event-stream"}, {"cache-control", "no-cache"}],
      stream
    )
  end

  defp dispatch("infinite", req, _env) do
    params = URI.decode_query(req.query)
    delay = String.to_integer(params["delay_ms"] || "10")
    size = String.to_integer(params["size"] || "64")
    test = test_pid(req)
    payload = :binary.copy("x", size)

    stream =
      Stream.resource(
        fn ->
          if test, do: send(test, {:stream_started, self(), node()})
          0
        end,
        fn i ->
          if i > 0 and delay > 0, do: Process.sleep(delay)
          idx = i + 1
          if test, do: send(test, {:produced, idx, node()})
          {[payload], idx}
        end,
        fn produced ->
          if test, do: send(test, {:cleaned_up, produced, node()})
        end
      )

    Response.stream(200, [{"content-type", "application/octet-stream"}], stream)
  end

  defp dispatch("stuck", req, _env) do
    test = test_pid(req)

    stream =
      Stream.resource(
        fn ->
          if test, do: send(test, {:enumerator, self(), node()})
          0
        end,
        fn
          0 ->
            {["first\n"], 1}

          _ ->
            Process.sleep(:infinity)
        end,
        fn _ -> :ok end
      )

    Response.stream(200, [{"content-type", "text/plain"}], stream)
  end

  defp dispatch("idle", req, _env) do
    params = URI.decode_query(req.query)
    sleep_ms = String.to_integer(params["sleep_ms"] || "5000")
    test = test_pid(req)

    stream =
      Stream.resource(
        fn -> 0 end,
        fn
          0 ->
            {["first\n"], 1}

          1 ->
            Process.sleep(sleep_ms)
            {["second\n"], 2}

          _ ->
            {:halt, 2}
        end,
        fn count ->
          if test, do: send(test, {:cleaned_up, count, node()})
        end
      )

    Response.stream(200, [{"content-type", "text/plain"}], stream)
  end

  defp dispatch("crash", _req, _env) do
    stream =
      Stream.resource(
        fn -> 0 end,
        fn
          0 -> {["before-crash\n"], 1}
          1 -> raise "stream boom"
        end,
        fn _ -> :ok end
      )

    Response.stream(200, [{"content-type", "text/plain"}], stream)
  end

  defp dispatch("invalid-chunk", _req, _env) do
    Response.stream(200, [{"content-type", "text/plain"}], ["ok\n", :not_iodata])
  end

  defp dispatch("empty", _req, _env) do
    Response.stream(200, [{"content-type", "text/plain"}], [])
  end

  defp dispatch("direct-stream", req, _env) do
    params = URI.decode_query(req.query)
    mode = params["mode"] || "ok"
    test = test_pid(req)
    ref = make_ref()
    parent = self()

    {pid, mref} =
      spawn_monitor(fn ->
        receive do
          {:atanor_stream_demand, ^ref, n} when n > 0 ->
            if test, do: send(test, {:direct_demand, n, node()})
            send(parent, {:atanor_stream_chunk, ref, "part-1-" <> Atom.to_string(node()) <> "\n"})

            case mode do
              "ok" ->
                send(parent, {:atanor_stream_chunk, ref, "part-2\n"})
                send(parent, {:atanor_stream_done, ref})

              "error" ->
                send(parent, {:atanor_stream_error, ref, :upstream_boom})

              "crash" ->
                exit(:boom)
            end
        after
          5_000 -> :ok
        end
      end)

    Response.stream(200, [{"content-type", "text/plain"}], HTTPStream.new(pid, ref, monitor: mref))
  end

  defp dispatch("proxy", req, env) do
    url = req.query |> URI.decode_query() |> Map.fetch!("url") |> URI.parse()

    upstream_req = %Request{
      method: "GET",
      scheme: url.scheme,
      host: url.host,
      port: url.port,
      path: url.path || "/",
      query: url.query || ""
    }

    case Env.fetch_stream(env, upstream_req) do
      {:ok, response} -> response
      {:error, reason} -> %Response{status: 502, body: inspect(reason)}
    end
  end

  defp dispatch("hold-before-stream", req, _env) do
    test = test_pid(req)
    if test, do: send(test, {:in_handler, self(), node()})

    receive do
      :go -> Response.stream(200, [{"content-type", "text/plain"}], ["released\n"])
    end
  end

  defp dispatch("unavail-stream", req, _env) do
    test = test_pid(req)
    Atanor.Cell.mark_unavailable(:fenced)

    stream =
      Stream.resource(
        fn -> 0 end,
        fn _ -> {["never"], 1} end,
        fn _ -> if test, do: send(test, :disposed) end
      )

    Response.stream(500, [{"content-type", "text/plain"}], stream)
  end

  defp dispatch("buffered", _req, _env) do
    %Response{status: 200, headers: [{"content-type", "text/plain"}], body: "buffered-" <> Atom.to_string(node())}
  end

  defp build_chunk(idx, nil, true), do: ["chunk-", Integer.to_string(idx), "\n"]
  defp build_chunk(idx, nil, false), do: "chunk-#{idx}\n"
  defp build_chunk(idx, size, _iodata?), do: :binary.copy(<<?a + rem(idx - 1, 26)>>, size)

  defp test_pid(req) do
    case Request.header(req, "x-test-pid") do
      nil -> nil
      encoded -> encoded |> Base.decode64!() |> :erlang.binary_to_term()
    end
  end
end
