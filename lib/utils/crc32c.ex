defmodule ExSecrets.Utils.Crc32c do
  @moduledoc """
  CRC32C (Castagnoli) checksum in plain Elixir.

  Google Secret Manager returns the CRC32C of every secret payload so the
  client can detect corruption in transit. Secrets are small (Secret Manager
  caps a version at 64 KiB), so a table-driven implementation is fast enough
  and avoids a NIF dependency.

      iex> ExSecrets.Utils.Crc32c.checksum("123456789")
      0xE3069283
  """
  import Bitwise

  @polynomial 0x82F63B78

  @table (for n <- 0..255 do
            Enum.reduce(1..8, n, fn _, c ->
              if band(c, 1) == 1, do: bxor(@polynomial, c >>> 1), else: c >>> 1
            end)
          end)
         |> List.to_tuple()

  @doc "Returns the CRC32C of `data` as a non-negative integer."
  @spec checksum(binary()) :: non_neg_integer()
  def checksum(data) when is_binary(data) do
    data
    |> update(0xFFFFFFFF)
    |> bxor(0xFFFFFFFF)
  end

  defp update(<<byte, rest::binary>>, crc) do
    update(rest, bxor(elem(@table, band(bxor(crc, byte), 0xFF)), crc >>> 8))
  end

  defp update(<<>>, crc), do: crc
end
