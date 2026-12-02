defmodule Bier.Csv do
  @moduledoc false
  # The reader for a `text/csv` request body: RFC 4180, the way cassava's
  # `decodeByName` reads it for PostgREST (`getPayload`, `Payload.hs`).
  #
  #   * A field is either bare, running to the next `,` or line end, or wrapped
  #     in double quotes, where it may hold commas, line breaks and `""` for one
  #     quote. After the closing quote comes a `,` or a line end, nothing else,
  #     and a bare field holds no quote at all.
  #   * A record ends at `\r\n`, `\n` or `\r`, or with the input.
  #   * Nothing is trimmed: the spaces around a field are part of it.
  #   * A blank line — a record of one empty field — is skipped.
  #
  # Splitting on `\n` and `,` and trimming every field, which is what this
  # replaced, could not read back a CSV response of Bier's own (#180).

  @doc """
  The records of `data`, each a list of its fields in order, or
  `{:error, :invalid_csv}` when the quoting is not well-formed. The header is
  the first record; whether the records agree on a width is the caller's to
  check.
  """
  @spec parse(binary()) :: {:ok, [[binary()]]} | {:error, :invalid_csv}
  def parse(data) when is_binary(data), do: field(data, [], [])

  defp field(<<?", rest::binary>>, row, rows), do: quoted(rest, rest, 0, [], row, rows)
  defp field(data, row, rows), do: bare(data, data, 0, row, rows)

  # A bare field: `start` is where it began and `len` how much of it is read.
  defp bare(<<?,, rest::binary>>, start, len, row, rows),
    do: field(rest, [binary_part(start, 0, len) | row], rows)

  defp bare(<<?\r, ?\n, rest::binary>>, start, len, row, rows),
    do: end_record(rest, [binary_part(start, 0, len) | row], rows)

  defp bare(<<eol, rest::binary>>, start, len, row, rows) when eol in [?\n, ?\r],
    do: end_record(rest, [binary_part(start, 0, len) | row], rows)

  defp bare(<<?", _rest::binary>>, _start, _len, _row, _rows), do: {:error, :invalid_csv}

  defp bare(<<_byte, rest::binary>>, start, len, row, rows),
    do: bare(rest, start, len + 1, row, rows)

  defp bare(<<>>, start, len, row, rows),
    do: finish([binary_part(start, 0, len) | row], rows)

  # A quoted field: `acc` holds the chunks before the last `""`.
  defp quoted(<<?", ?", rest::binary>>, start, len, acc, row, rows),
    do: quoted(rest, rest, 0, [acc, binary_part(start, 0, len), ?"], row, rows)

  defp quoted(<<?", rest::binary>>, start, len, acc, row, rows) do
    value = IO.iodata_to_binary([acc, binary_part(start, 0, len)])
    after_quote(rest, [value | row], rows)
  end

  defp quoted(<<_byte, rest::binary>>, start, len, acc, row, rows),
    do: quoted(rest, start, len + 1, acc, row, rows)

  defp quoted(<<>>, _start, _len, _acc, _row, _rows), do: {:error, :invalid_csv}

  defp after_quote(<<?,, rest::binary>>, row, rows), do: field(rest, row, rows)
  defp after_quote(<<?\r, ?\n, rest::binary>>, row, rows), do: end_record(rest, row, rows)

  defp after_quote(<<eol, rest::binary>>, row, rows) when eol in [?\n, ?\r],
    do: end_record(rest, row, rows)

  defp after_quote(<<>>, row, rows), do: finish(row, rows)
  defp after_quote(_other, _row, _rows), do: {:error, :invalid_csv}

  defp end_record(<<>>, row, rows), do: finish(row, rows)
  defp end_record(rest, row, rows), do: field(rest, [], push(row, rows))

  defp finish(row, rows), do: {:ok, Enum.reverse(push(row, rows))}

  defp push([""], rows), do: rows
  defp push(row, rows), do: [Enum.reverse(row) | rows]
end
