defmodule ExSecrets.Exceptions.SecretNotAvailable do
  @moduledoc """
  Raised by `ExSecrets.fetch!/2` when a secret cannot be read. The message
  names the key and the reason, never a value.
  """
  defexception [:key, :reason]

  @impl true
  def message(%{key: key, reason: reason}) do
    "secret #{inspect(key)} is not available: #{inspect(reason)}"
  end
end
