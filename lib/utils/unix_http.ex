defmodule ExSecrets.Utils.UnixHttp do
  @moduledoc """
  A minimal HTTP/1.0 client over a Unix domain socket.

  Used to talk to machine-local APIs that only listen on a socket, such as the
  Fly.io Machines API at `/.fly/api`. It sends one request, reads the response
  until the server closes the connection and returns the status and body.
  HTTP/1.0 keeps the response free of chunked encoding; a chunked body is
  still decoded if a server sends one.
  """

  @max_response_bytes 1_048_576

  @type response :: {:ok, pos_integer(), binary()} | {:error, term()}

  @doc """
  Sends `method` `path` with `body` to the server listening on `socket_path`.

  Options: `:headers` (a map or list of `{name, value}`), `:timeout` in
  milliseconds (default 10 000).
  """
  @spec request(Path.t(), String.t(), String.t(), iodata(), keyword()) :: response()
  def request(socket_path, method, path, body \\ "", opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 10_000)
    headers = Keyword.get(opts, :headers, %{})
    body = IO.iodata_to_binary(body)

    with {:ok, socket} <- connect(socket_path, timeout) do
      try do
        with :ok <- :gen_tcp.send(socket, encode(method, path, headers, body)),
             {:ok, raw} <- recv_all(socket, timeout, []) do
          parse(raw)
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp connect(socket_path, timeout) do
    case :gen_tcp.connect({:local, socket_path}, 0, [:binary, active: false], timeout) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} -> {:error, {:socket_error, reason}}
    end
  end

  defp encode(method, path, headers, body) do
    header_lines =
      headers
      |> Enum.reject(fn {name, _} ->
        String.downcase(to_string(name)) in ["host", "content-length"]
      end)
      |> Enum.map(fn {name, value} -> [to_string(name), ": ", to_string(value), "\r\n"] end)

    [
      method,
      " ",
      path,
      " HTTP/1.0\r\n",
      "Host: localhost\r\n",
      header_lines,
      "Content-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ]
  end

  defp recv_all(socket, timeout, acc) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        acc = [acc | data]

        if IO.iodata_length(acc) > @max_response_bytes,
          do: {:error, :response_too_large},
          else: recv_all(socket, timeout, acc)

      {:error, :closed} ->
        {:ok, IO.iodata_to_binary(acc)}

      {:error, reason} ->
        {:error, {:socket_error, reason}}
    end
  end

  defp parse(raw) do
    with [head, body] <- :binary.split(raw, "\r\n\r\n"),
         [status_line | header_lines] <- String.split(head, "\r\n"),
         [_version, code | _] <- String.split(status_line, " ", parts: 3),
         {status, ""} <- Integer.parse(code) do
      decoded = if chunked?(header_lines), do: dechunk(body, []), else: {:ok, body}

      case decoded do
        {:ok, decoded_body} -> {:ok, status, decoded_body}
        error -> error
      end
    else
      _ -> {:error, :invalid_response}
    end
  end

  defp chunked?(header_lines) do
    Enum.any?(header_lines, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          String.downcase(String.trim(name)) == "transfer-encoding" and
            String.contains?(String.downcase(value), "chunked")

        _ ->
          false
      end
    end)
  end

  defp dechunk(data, acc) do
    with [size_line, rest] <- :binary.split(data, "\r\n"),
         {size, _} <- size_line |> String.split(";") |> hd() |> String.trim() |> Integer.parse(16) do
      cond do
        size == 0 ->
          {:ok, IO.iodata_to_binary(acc)}

        byte_size(rest) >= size + 2 and binary_part(rest, size, 2) == "\r\n" ->
          chunk = binary_part(rest, 0, size)
          remaining = binary_part(rest, size + 2, byte_size(rest) - size - 2)
          dechunk(remaining, [acc | chunk])

        true ->
          {:error, :invalid_response}
      end
    else
      _ -> {:error, :invalid_response}
    end
  end
end
