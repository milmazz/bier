defmodule Bier.Guc do
  @moduledoc """
  Reads and applies the PostgREST response GUCs a function or trigger may set
  during a request:

    * `response.headers` — a JSON array of single-key objects, each becoming a
      response header. The same name may appear twice (e.g. two `Set-Cookie`),
      so headers are emitted in order and never folded. A malformed value
      (anything but an array of single-key string-valued objects) is `PGRST111`.
    * `response.status` — overrides the HTTP status, read as its leading decimal
      digits (`'202 Accepted'` is 202; a sign or a leading space is not a
      digit). A value with no leading digits, or out of range, is `PGRST112`.

  The GUCs are transaction-local (`set_config(..., true)` / `SET LOCAL`), so
  `read/1` must run on the SAME Postgrex transaction connection that executed the
  function/mutation, before the transaction ends.
  """

  import Plug.Conn

  alias Plug.Conn.Status

  @doc """
  Read the two response GUCs on transaction connection `tx`.

  Returns `{:ok, %{headers: [{name, value}], status: integer | nil}}` or
  `{:error, :bad_response_headers_guc}` / `{:error, :bad_response_status_guc}`.
  """
  def read(tx, cache? \\ false) do
    sql =
      "SELECT current_setting('response.headers', true), current_setting('response.status', true)"

    %Postgrex.Result{rows: [[headers_raw, status_raw]]} =
      Postgrex.query!(tx, sql, [], Bier.StatementCache.opts(cache?, sql))

    parse(headers_raw, status_raw)
  end

  @doc """
  Parse the raw text of the two response GUCs, as `read/2` does once it has
  queried them.

  For a statement that selects both settings itself: a relation read carries
  them as its last two columns (`response_headers` / `response_status`),
  as upstream's `mainRead` does, because without a transaction a statement of
  its own would not see what the read's functions set. `nil` and `""` are both
  "not set".
  """
  @spec parse(String.t() | nil, String.t() | nil) ::
          {:ok, %{headers: [{String.t(), String.t()}], status: integer() | nil}}
          | {:error, :bad_response_headers_guc | :bad_response_status_guc}
  def parse(headers_raw, status_raw) do
    with {:ok, headers} <- parse_headers(headers_raw),
         {:ok, status} <- parse_status(status_raw) do
      {:ok, %{headers: headers, status: status}}
    end
  end

  @doc """
  Apply parsed GUC `headers` to `conn`, preserving order and duplicates. The
  status override (`guc.status`) is NOT applied here — the caller must pass it to
  `send_resp` so it takes effect — use `status/2` to fold it with the default.
  """
  def put_headers(conn, %{headers: headers}), do: put_guc_headers(conn, headers)
  def put_headers(conn, _), do: conn

  @doc "The effective status: the GUC override when present, else `default`."
  def status(%{status: status}, _default) when is_integer(status), do: status
  def status(_guc, default), do: default

  # ---- header GUC ----------------------------------------------------------

  defp parse_headers(nil), do: {:ok, []}
  defp parse_headers(""), do: {:ok, []}

  defp parse_headers(raw) do
    case Bier.json_library().decode(raw) do
      {:ok, list} when is_list(list) ->
        collect_header_objects(list, [])

      _ ->
        {:error, :bad_response_headers_guc}
    end
  end

  # Each element must be an object with EXACTLY one key whose value is a string
  # — and the pair must be something that can go on the wire as a header: a
  # token for a name, and no CR, LF or NUL in the value. That is judged HERE,
  # while the transaction is still open, so a function that builds a bad header
  # fails the request before its writes commit. Left to `put_resp_header/3` it
  # raised after the commit, and a repeated `Set-Cookie`, which is appended to
  # the response without going through it, went out as written.
  defp collect_header_objects([], acc), do: {:ok, Enum.reverse(acc)}

  defp collect_header_objects([obj | rest], acc) when is_map(obj) do
    with [{name, value}] when is_binary(name) and is_binary(value) <- Map.to_list(obj),
         true <- sendable_header?(name, value) do
      collect_header_objects(rest, [{name, value} | acc])
    else
      _ -> {:error, :bad_response_headers_guc}
    end
  end

  defp collect_header_objects(_other, _acc), do: {:error, :bad_response_headers_guc}

  # Whether a header of this name and value can go on the wire: both are
  # binaries, the name is an RFC 9110 `token`, and the value holds no CR, LF or
  # NUL. Shared with the headers of a `PGRST` raise (`Bier.PgError`).
  @doc false
  @spec sendable_header?(term(), term()) :: boolean()
  def sendable_header?(name, value) when is_binary(name) and is_binary(value) do
    name =~ ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/ and
      not String.contains?(value, ["\r", "\n", <<0>>])
  end

  def sendable_header?(_name, _value), do: false

  # Emit each header preserving order/duplicates. `Plug.Conn.put_resp_header/3`
  # replaces an existing header, so a repeatable name (Set-Cookie) that appears
  # more than once is appended as an additional `resp_headers` tuple instead,
  # matching PostgREST which emits two distinct Set-Cookie headers on the wire.
  # (Header values may not contain control chars, so values are never folded
  # with "\n".)
  #
  # Every header the routine set goes out, a name it set twice included: only
  # the response's OWN header of that name is replaced (`addHeadersIfNotIncluded`,
  # `Response.hs`). So the first of a name replaces, and the rest are appended.
  defp put_guc_headers(conn, headers) do
    {conn, _seen} =
      Enum.reduce(headers, {conn, MapSet.new()}, fn {name, value}, {acc, seen} ->
        lname = String.downcase(name)

        acc =
          if MapSet.member?(seen, lname) or (repeatable?(lname) and has_header?(acc, lname)) do
            %{acc | resp_headers: acc.resp_headers ++ [{lname, value}]}
          else
            put_resp_header(acc, lname, value)
          end

        {acc, MapSet.put(seen, lname)}
      end)

    conn
  end

  # Headers that legitimately repeat must not be comma-folded (Set-Cookie).
  defp repeatable?("set-cookie"), do: true
  defp repeatable?(_), do: false

  defp has_header?(conn, lname), do: List.keymember?(conn.resp_headers, lname, 0)

  # ---- status GUC ----------------------------------------------------------

  defp parse_status(nil), do: {:ok, nil}
  defp parse_status(""), do: {:ok, nil}

  # PostgREST's `decodeGucStatus` is `decimal` from `Data.Text.Read`: the
  # leading run of unsigned ASCII digits, the rest dropped. A sign or a leading
  # space is not a digit, so `"+202"` and `" 202"` have no leading decimal.
  defp parse_status(raw) do
    with [digits] <- Regex.run(~r/\A[0-9]+/, raw),
         code when code >= 100 and code <= 599 <- String.to_integer(digits),
         true <- sendable_status?(code) do
      {:ok, code}
    else
      _ -> {:error, :bad_response_status_guc}
    end
  end

  # A status the server has no reason phrase for cannot be written: the
  # response fails after the routine's transaction has committed, and the
  # client gets a bare 500 for a write that happened. Judged here, the request
  # fails before the commit (PGRST112). A host application makes a
  # non-standard code sendable with `config :plug, :statuses`.
  #
  # `Bier.Plugs.FallbackController` asks the same of the status an error
  # carries (a `PT<nnn>` or `PGRST` raise names its own).
  @doc false
  @spec sendable_status?(integer()) :: boolean()
  def sendable_status?(code) do
    is_binary(Status.reason_phrase(code))
  rescue
    ArgumentError -> false
  end
end
