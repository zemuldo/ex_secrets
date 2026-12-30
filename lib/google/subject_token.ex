defmodule ExSecrets.Google.SubjectToken do
  @moduledoc """
  Where a workload's own identity token comes from, before Google's Security
  Token Service exchanges it for a Google access token (Workload Identity
  Federation).

  Sources:

    * `:fly` or `{:fly, opts}` — the Fly.io machine API (`POST /v1/tokens/oidc`
      on the `/.fly/api` Unix socket). Fly signs a short-lived OIDC token that
      names the organization, app and machine. Options: `:socket` (default
      `"/.fly/api"`) and `:audience`. The audience defaults to the workload
      identity provider's resource name as an `https:` URL, which is the
      audience a Google provider accepts by default.
    * `{:file, path}` or `{:file, path, format}` — a token written to a file,
      for example by Kubernetes or a CI runner.
    * `{:env, name}` or `{:env, name, format}` — a token in an environment
      variable.
    * `{:url, url}`, `{:url, url, headers}` or `{:url, url, headers, format}` —
      a token served over HTTP(S), for example GitHub Actions'
      `ACTIONS_ID_TOKEN_REQUEST_URL`.
    * a zero-arity function returning `{:ok, token}` or `{:error, reason}`, for
      anything else.

  `format` is `:text` (the default) or `{:json, field}` when the token is a
  field of a JSON document.
  """

  alias ExSecrets.Google.Http
  alias ExSecrets.Utils.UnixHttp

  @fly_socket "/.fly/api"

  @type format :: :text | {:json, String.t()}
  @type source ::
          :fly
          | {:fly, keyword()}
          | {:file, Path.t()}
          | {:file, Path.t(), format()}
          | {:env, String.t()}
          | {:env, String.t(), format()}
          | {:url, String.t()}
          | {:url, String.t(), map()}
          | {:url, String.t(), map(), format()}
          | (-> {:ok, String.t()} | {:error, term()})

  @doc """
  Returns the subject token from `source`. `provider_audience` is the
  workload identity provider (`//iam.googleapis.com/projects/…/providers/…`),
  used to derive the token audience where the source needs one.
  """
  @spec fetch(source(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch(source, provider_audience) do
    source
    |> read(provider_audience)
    |> validate()
  end

  defp read(:fly, audience), do: read({:fly, []}, audience)

  defp read({:fly, opts}, provider_audience) do
    socket = Keyword.get(opts, :socket, @fly_socket)
    audience = Keyword.get(opts, :audience, default_audience(provider_audience))
    body = Poison.encode!(%{aud: audience})

    case UnixHttp.request(socket, "POST", "/v1/tokens/oidc", body,
           headers: %{"Content-Type" => "application/json"}
         ) do
      {:ok, 200, token} -> {:ok, token}
      {:ok, status, _} -> {:error, {:fly_oidc, Http.status_error(status)}}
      {:error, reason} -> {:error, {:fly_oidc, reason}}
    end
  end

  defp read({:file, path}, aud), do: read({:file, path, :text}, aud)

  defp read({:file, path, format}, _) do
    case File.read(path) do
      {:ok, content} -> extract(content, format)
      {:error, reason} -> {:error, {:subject_token_file, reason}}
    end
  end

  defp read({:env, name}, aud), do: read({:env, name, :text}, aud)

  defp read({:env, name, format}, _) do
    case System.get_env(name) do
      nil -> {:error, {:subject_token_env, :not_set}}
      content -> extract(content, format)
    end
  end

  defp read({:url, url}, aud), do: read({:url, url, %{}, :text}, aud)
  defp read({:url, url, headers}, aud), do: read({:url, url, headers, :text}, aud)

  defp read({:url, url, headers, format}, _) do
    case Http.get(url, Map.new(headers)) do
      {:ok, 200, body} -> extract(body, format)
      {:ok, status, _} -> {:error, {:subject_token_url, Http.status_error(status)}}
      {:error, reason} -> {:error, {:subject_token_url, reason}}
    end
  end

  defp read(fun, _) when is_function(fun, 0) do
    case fun.() do
      {:ok, token} -> {:ok, token}
      {:error, reason} -> {:error, {:subject_token_function, reason}}
      _ -> {:error, {:subject_token_function, :invalid_return}}
    end
  end

  defp read(_, _), do: {:error, :invalid_subject_token_source}

  defp extract(content, :text), do: {:ok, content}

  defp extract(content, {:json, field}) do
    case Poison.decode(content) do
      {:ok, %{^field => token}} when is_binary(token) -> {:ok, token}
      _ -> {:error, {:subject_token, :field_missing}}
    end
  end

  defp validate({:ok, token}) when is_binary(token) do
    case String.trim(token) do
      "" -> {:error, {:subject_token, :empty}}
      token -> {:ok, token}
    end
  end

  defp validate(error), do: error

  @doc false
  def default_audience("//" <> _ = provider), do: "https:" <> provider
  def default_audience(provider), do: provider
end
