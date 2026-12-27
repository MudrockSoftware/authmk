defmodule Authmk.Test.FakeRedis do
  @moduledoc false
  # A Redis server for tests: the wire protocol and the few commands
  # Authmk.Storage.Redis sends, with real expiry. The same storage runs
  # against Redis and Valkey when REDIS_URL is set (redis_storage_test.exs).

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  def port(server), do: GenServer.call(server, :port)

  @impl true
  def init(_opts) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    server = self()
    spawn_link(fn -> accept(listener, server) end)
    {:ok, %{listener: listener, data: %{}}}
  end

  @impl true
  def handle_call(:port, _from, state) do
    {:ok, port} = :inet.port(state.listener)
    {:reply, port, state}
  end

  def handle_call({:command, command}, _from, state) do
    now = System.monotonic_time(:millisecond)
    data = Map.reject(state.data, fn {_key, {_value, expires}} -> expires <= now end)
    {reply, data} = run(command, data, now)
    {:reply, reply, %{state | data: data}}
  end

  defp accept(listener, server) do
    {:ok, socket} = :gen_tcp.accept(listener)
    spawn_link(fn -> serve(socket, server, nil) end)
    accept(listener, server)
  end

  # `queued` holds a MULTI's commands until EXEC.
  defp serve(socket, server, queued) do
    case read(socket) do
      {:ok, ["MULTI"]} ->
        reply(socket, :ok)
        serve(socket, server, [])

      {:ok, ["EXEC"]} ->
        reply(
          socket,
          queued |> Enum.reverse() |> Enum.map(&GenServer.call(server, {:command, &1}))
        )

        serve(socket, server, nil)

      {:ok, command} when is_list(queued) ->
        reply(socket, :queued)
        serve(socket, server, [command | queued])

      {:ok, command} ->
        reply(socket, GenServer.call(server, {:command, command}))
        serve(socket, server, nil)

      :closed ->
        :ok
    end
  end

  # A command is an array of bulk strings: *2\r\n$3\r\nGET\r\n$1\r\nk\r\n
  defp read(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, "*" <> count} -> {:ok, for(_ <- 1..int(count), do: read_bulk(socket))}
      {:error, _closed} -> :closed
    end
  end

  defp read_bulk(socket) do
    {:ok, "$" <> size} = :gen_tcp.recv(socket, 0)
    size = int(size)
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, <<value::binary-size(^size), "\r\n">>} = :gen_tcp.recv(socket, size + 2)
    :ok = :inet.setopts(socket, packet: :line)
    value
  end

  defp int(line), do: line |> String.trim() |> String.to_integer()

  defp reply(socket, value), do: :ok = :gen_tcp.send(socket, encode(value))

  defp encode(:ok), do: "+OK\r\n"
  defp encode(:queued), do: "+QUEUED\r\n"
  defp encode(nil), do: "$-1\r\n"
  defp encode(value) when is_integer(value), do: ":#{value}\r\n"
  defp encode(value) when is_binary(value), do: "$#{byte_size(value)}\r\n#{value}\r\n"

  defp encode(values) when is_list(values),
    do: ["*#{length(values)}\r\n" | Enum.map(values, &encode/1)]

  defp run(["GET", key], data, _now), do: {value(data, key), data}
  defp run(["GETDEL", key], data, _now), do: {value(data, key), Map.delete(data, key)}
  defp run(["SET", key, value], data, _now), do: {:ok, Map.put(data, key, {value, :infinity})}

  defp run(["SET", key, value, "EX", ttl], data, now),
    do: {:ok, Map.put(data, key, {value, now + int(ttl) * 1000})}

  defp run(["DEL", key], data, _now),
    do: {if(is_map_key(data, key), do: 1, else: 0), Map.delete(data, key)}

  defp run(["INCR", key], data, _now) do
    {value, expires} = Map.get(data, key, {"0", :infinity})
    count = int(value) + 1
    {count, Map.put(data, key, {Integer.to_string(count), expires})}
  end

  defp run(["EXPIRE", key, ttl, "NX"], data, now) do
    case data do
      %{^key => {value, :infinity}} -> {1, Map.put(data, key, {value, now + int(ttl) * 1000})}
      _expiring_or_missing -> {0, data}
    end
  end

  defp value(data, key) do
    with {value, _expires} <- data[key], do: value
  end
end
