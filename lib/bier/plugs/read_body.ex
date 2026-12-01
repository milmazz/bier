defmodule Bier.Plugs.ReadBody do
  @moduledoc """
  Reads the raw request body once, up to the instance's `server_max_body_size`,
  and caches it in `conn.assigns[:bier_raw_body]`.

  PostgREST-style content negotiation needs the raw body for every request
  payload — JSON, CSV inserts, form bodies, octet-stream RPC — so this plug
  replaces `Plug.Parsers`, and a single read serves every content type; the
  write and RPC paths decode it themselves.

  Replacing `Plug.Parsers` must not mean dropping its limit. This plug runs
  before authentication and before the target is resolved, for every method
  and path, so whatever it is willing to buffer, any client can make it buffer.
  A body over the limit is refused with `413 BIER005` as soon as that is known:
  from `Content-Length` before a byte is kept, otherwise at the first read past
  the limit. Nothing beyond the limit is ever held in memory.

  What happens to the rest of an over-limit body decides whether the client
  ever sees that answer. Closing a connection the client is still writing to
  resets it, and a reset can discard a response the client has not read yet.
  So a body whose `Content-Length` is at most twice the limit is read and
  thrown away, a small piece at a time, before the 413 is sent: the client
  finishes its upload, reads the answer, and the connection stays usable. A
  body declared larger than that, or a chunked one that runs past the limit
  with no declared end, is not read any further; on HTTP/1.1 the answer then
  carries `Connection: close`, which also keeps Bandit from draining it.
  """

  @behaviour Plug

  import Plug.Conn

  alias Bier.Plugs.FallbackController

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    limit = limit(conn)

    case read(conn, limit) do
      {:ok, body, conn} ->
        assign(conn, :bier_raw_body, body)

      # The conn that did the reading answers: it carries the adapter's view of
      # how much of the body is still on the socket.
      {:too_large, conn} ->
        conn
        |> FallbackController.call({:error, {:payload_too_large, limit}})
        |> halt()
    end
  end

  defp read(conn, nil), do: read_all(conn, "")

  defp read(conn, limit) do
    case declared_length(conn) do
      length when is_integer(length) and length > limit ->
        {:too_large, discard_declared(conn, length, limit)}

      # Within the limit, absent (a chunked body) or unparseable: the read is
      # what enforces the limit.
      _ ->
        read_within(conn, limit, "")
    end
  end

  # An over-limit body of known length. Up to twice the limit it is read and
  # discarded so the answer reaches a client that is still sending; beyond
  # that it is left unread and the connection is closed.
  defp discard_declared(conn, length, limit) when length <= 2 * limit, do: drain(conn)
  defp discard_declared(conn, _length, _limit), do: close(conn)

  @drain_chunk 64_000

  defp drain(conn) do
    case read_body(conn, length: @drain_chunk) do
      {:ok, _discarded, conn} -> conn
      {:more, _discarded, conn} -> drain(conn)
    end
  end

  # `Connection` is an HTTP/1 header; in HTTP/2 it is malformed, and the stream
  # is simply reset.
  defp close(conn) do
    case get_http_protocol(conn) do
      :"HTTP/1.1" -> put_resp_header(conn, "connection", "close")
      _other -> conn
    end
  end

  # `nil` is "no limit". A conn that reached this plug without an instance
  # (none does through the generated router) is read without one too.
  defp limit(conn) do
    case conn.assigns[:supervisor_name] do
      nil -> nil
      name -> Bier.Registry.config(name).server_max_body_size
    end
  end

  defp declared_length(conn) do
    with [value | _] <- get_req_header(conn, "content-length"),
         {length, ""} <- Integer.parse(value) do
      length
    else
      _ -> nil
    end
  end

  defp read_all(conn, acc) do
    case read_body(conn) do
      {:ok, chunk, conn} -> {:ok, acc <> chunk, conn}
      {:more, chunk, conn} -> read_all(conn, acc <> chunk)
    end
  end

  # Each read asks for one byte more than is still allowed, so a single read is
  # enough to learn that the body runs past the limit, and the most ever
  # buffered is the limit plus one read. A body that does run past it here has
  # no declared end (it is chunked), so it is not read any further.
  defp read_within(conn, limit, acc) do
    {status, chunk, conn} = read_body(conn, length: limit - byte_size(acc) + 1)
    body = acc <> chunk

    cond do
      byte_size(body) > limit -> {:too_large, close(conn)}
      status == :ok -> {:ok, body, conn}
      status == :more -> read_within(conn, limit, body)
    end
  end
end
