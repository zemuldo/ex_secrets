defmodule ExSecrets.Google.Http do
  @moduledoc false
  # Calls through the configured HTTP adapter (`config :ex_secrets, :http_adapter`,
  # HTTPoison by default) and retries what is worth retrying: transport errors,
  # 429 and 5xx. Errors never carry request or response bodies, so a token or a
  # secret value can never end up in a log line through them.

  @default_retries 3
  @default_backoff_ms 250

  @type result :: {:ok, non_neg_integer(), binary()} | {:error, term()}

  @spec get(String.t(), map(), keyword()) :: result()
  def get(url, headers, opts \\ []), do: request(:get, url, nil, headers, opts)

  @spec post(String.t(), binary(), map(), keyword()) :: result()
  def post(url, body, headers, opts \\ []), do: request(:post, url, body, headers, opts)

  defp request(method, url, body, headers, opts) do
    attempts = max(Keyword.get(opts, :retries, @default_retries), 1)
    backoff = Keyword.get(opts, :backoff_ms, @default_backoff_ms)
    attempt(method, url, body, headers, 1, attempts, backoff)
  end

  defp attempt(method, url, body, headers, n, attempts, backoff) do
    result = method |> call(url, body, headers) |> normalize()

    if retry?(result) and n < attempts do
      Process.sleep(backoff * n)
      attempt(method, url, body, headers, n + 1, attempts, backoff)
    else
      result
    end
  end

  defp call(:get, url, _body, headers), do: adapter().get(url, headers)
  defp call(:post, url, body, headers), do: adapter().post(url, body, headers)

  defp normalize({:ok, %{status_code: status, body: body}}), do: {:ok, status, body || ""}
  defp normalize({:error, %{reason: reason}}), do: {:error, {:transport_error, reason}}
  defp normalize({:error, reason}), do: {:error, {:transport_error, reason}}
  defp normalize(_), do: {:error, :invalid_response}

  defp retry?({:ok, status, _}), do: status == 429 or status >= 500
  defp retry?({:error, {:transport_error, _}}), do: true
  defp retry?(_), do: false

  @doc false
  def status_error(401), do: :unauthenticated
  def status_error(403), do: :permission_denied
  def status_error(404), do: :not_found
  def status_error(status), do: {:http_error, status}

  @doc false
  def decode_json(body) do
    case Poison.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, :invalid_response}
    end
  end

  defp adapter, do: Application.get_env(:ex_secrets, :http_adapter, HTTPoison)
end
