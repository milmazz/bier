defmodule Bier.JsonBody do
  @moduledoc false
  # A JSON request body is decoded to learn its keys and shape, never to carry
  # its values to PostgreSQL: those travel as the body's own text (#192). So a
  # body is not refused for a number the decoder cannot hold, such as `1e400`,
  # which `JSON.decode/1` fails on because OTP calls `binary_to_float/1`.
  #
  # The configured library decodes first. The second decode, with the standard
  # library's `JSON.decode/3` and a `:float` decoder that keeps a number's text
  # when it is not a float, runs only for a body the first one refused. A body
  # that is not JSON fails both times and keeps the first error. OTP hands the
  # float decoder a normalized token, not the body's text, so nothing may read
  # a number back out of the decoded term.

  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(raw) when is_binary(raw) do
    case Bier.json_library().decode(raw) do
      {:ok, _} = ok -> ok
      {:error, _} = error -> retry(raw, error)
    end
  end

  defp retry(raw, first_error) do
    case JSON.decode(raw, :ok, float: &float_or_text/1) do
      {term, :ok, ""} -> {:ok, term}
      _ -> first_error
    end
  end

  defp float_or_text(token) do
    String.to_float(token)
  rescue
    ArgumentError -> token
  end
end
