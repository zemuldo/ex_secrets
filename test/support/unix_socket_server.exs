defmodule ExSecrets.Test.UnixSocketServer do
  @moduledoc false
  # A one-shot HTTP server on a Unix socket: accepts one connection, sends the
  # raw request to the test process, replies with `response` and closes.

  def start(response) do
    path = "/tmp/exs-#{System.unique_integer([:positive])}.sock"
    File.rm(path)
    parent = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}, reuseaddr: true])

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen, 5_000)
      request = read_request(socket, "")
      send(parent, {:unix_request, request})
      :ok = :gen_tcp.send(socket, response)
      :gen_tcp.close(socket)
      :gen_tcp.close(listen)
      File.rm(path)
    end)

    path
  end

  defp read_request(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data

    with [head, body] <- :binary.split(acc, "\r\n\r\n"),
         [_, length] <- Regex.run(~r/Content-Length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      acc
    else
      _ -> read_request(socket, acc)
    end
  end
end
