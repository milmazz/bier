defmodule Bier.QueryString do
  @moduledoc """
  Guards the request query string against bytes that are not valid UTF-8.

  PostgREST decodes every query parameter with the *strict* `T.decodeUtf8`:

      qString = HTTP.parseQueryReplacePlus True qs
      qParams = [(T.decodeUtf8 k, T.decodeUtf8 <$> v) | (k, v) <- qString]

  (`ApiRequest/QueryParams.hs`). A percent-escape that decodes to a byte
  sequence with no UTF-8 interpretation — `key=caf%E9`, a lone Latin-1 `é` —
  makes that decode *throw* instead of returning a parse error, and the
  exception escapes the request handler. Since v16.6 (PostgREST#5363) the
  server answers it with the standard envelope: 500 `PGRSTX00`, whose `message`
  is the Haskell exception's own rendering (`Error.hs`
  `message (WarpServerError ex) = show ex`).

  `validate/1` reproduces the decode's outcome, not its laziness. Upstream only
  throws when a decoded key or value is actually forced, which `parse` does for
  every key and for every value it hands to a parser — so, short of an earlier
  parse error in the same request, any undecodable key or value is fatal, and
  that is the rule applied here to the whole query string at once. Splitting
  into parameters first would change nothing: the separators (`&`, `;`, `=`)
  are ASCII, a UTF-8 sequence never contains an ASCII byte, so the query string
  is valid exactly when each of its keys and values is.

  Callers place the check where upstream's `QueryParams.parse` sits in
  `ApiRequest.userApiRequest`: after authentication and after the path, schema
  and method have resolved (PGRST125/PGRST106/PGRST117/PGRST101 still win), and
  before anything the plan stage decides (relation and routine lookup, media
  negotiation).
  """

  @typedoc "The failure `Bier.Plugs.FallbackController` renders as PGRSTX00."
  @type undecodable :: {:undecodable_query, byte()}

  @doc """
  `:ok` when every byte of the percent-decoded query string is valid UTF-8,
  otherwise `{:error, {:undecodable_query, byte}}` naming the offending byte.

  The byte is the one the `text` decoder reports — the first byte of the first
  sequence it cannot decode, i.e. the byte right after the longest valid
  prefix. A sequence cut short by the end of the input counts the same as a
  malformed one: the strict decoder has no more input to wait for.
  """
  @spec validate(String.t()) :: :ok | {:error, undecodable()}
  def validate(query_string) when is_binary(query_string) do
    # `+` decodes to a space and a malformed escape (`%zz`) stays literal in
    # both http-types' `urlDecode` and `URI.decode/1`; neither affects validity.
    case :unicode.characters_to_binary(URI.decode(query_string)) do
      decoded when is_binary(decoded) ->
        :ok

      {_error_or_incomplete, _valid, <<byte, _rest::binary>>} ->
        {:error, {:undecodable_query, byte}}
    end
  end

  @doc """
  The message of the exception upstream's decode throws for `byte`.

  It is `show` of text's `DecodeError desc (Just byte)`:
  `"Cannot decode byte '\\\\x" ++ showHex byte ("': " ++ desc)` — a literal
  backslash, then the byte in lowercase hex without padding (an undecodable
  byte is always >= 0x80, so always two digits).
  """
  @spec decode_error_message(byte()) :: String.t()
  def decode_error_message(byte) when byte in 0..255 do
    hex = byte |> Integer.to_string(16) |> String.downcase()
    "Cannot decode byte '\\x#{hex}': Data.Text.Encoding: Invalid UTF-8 stream"
  end
end
