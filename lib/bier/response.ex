defmodule Bier.Response do
  @moduledoc """
  Shared response rendering for read, RPC, and mutation paths: applies the
  negotiated media-type transform (`Bier.Render`), sets the `Content-Type` and
  `Content-Range`, and emits the right status.
  """

  import Plug.Conn

  alias Bier.MediaType
  alias Bier.Pagination
  alias Bier.Render

  @doc """
  Render a JSON-array result `body` for the negotiated `media`, honoring
  pagination (`Content-Range`, 200/206) and out-of-bounds offsets.

  Options: `:columns` (CSV column order), `:status` (override status for
  mutations, e.g. 201), `:rows` (the number of rows in `body`, when the caller
  already has it; otherwise the body is decoded to count them), `:guc` (what
  the request left in `response.headers` / `response.status`: a call's, read
  with `Bier.Guc.read/2`, or a relation read's, `Bier.Guc.parse/2` over the
  read statement's last two columns; its status replaces the response's, and
  each of its headers the response's own of that name —
  `overrideStatusHeaders`, `Response.hs`).
  """
  def render(conn, body, count, plan, count_mode, media, opts \\ []) do
    rows = opts[:rows] || row_count(body)
    offset = plan_offset(plan)
    total = if count_mode == :none, do: nil, else: count

    if Pagination.out_of_bounds?(offset, rows, total) do
      out_of_bounds(conn, offset, total, opts[:guc])
    else
      case Render.render(media, body, columns: opts[:columns]) do
        {:ok, payload} ->
          range = Pagination.content_range(offset, rows, total)
          status = opts[:status] || Pagination.status(offset, rows, total)
          out = response_body(conn, payload)

          conn
          |> put_resp_header("content-type", MediaType.content_type(media))
          |> put_resp_header("content-range", range)
          |> put_resp_header("content-length", Integer.to_string(byte_size(out)))
          |> Bier.Guc.put_headers(opts[:guc])
          |> send_resp(Bier.Guc.status(opts[:guc], status), out)

        {:error, _} = err ->
          err
      end
    end
  end

  defp plan_offset(%{offset: offset}), do: offset || 0
  defp plan_offset(_), do: 0

  defp response_body(%Plug.Conn{method: "HEAD"}, _body), do: ""
  defp response_body(_conn, body), do: body

  # The 416 body is NOT produced by the error path: `Response.hs#L76` builds it
  # inline while assembling the normal read response, by calling
  # `Error.errorPayload configClientErrorVerbosity` on an OutOfBounds error. The
  # configured verbosity therefore reaches it too — hence `Bier.ErrorPayload`
  # rather than a local encode. (No `Proxy-Status` either, for the same reason:
  # that header is assembled by `errorResponseFor`, which never runs here.)
  #
  # `actionResponse` runs `overrideStatusHeaders` on that status like on any
  # other: the `response.headers` a call or a relation read left are added, and
  # a `response.status` set replaces the 416 (the body stays the range error).
  # On a relation read `guc` is `Bier.Guc.parse/2` over the read statement's
  # last two columns, so a `db_pre_request` hook's headers are on its 416 too.
  defp out_of_bounds(conn, offset, total, guc) do
    body = %{
      message: "Requested range not satisfiable",
      code: "PGRST103",
      details: "An offset of #{offset} was requested, but there are only #{total} rows.",
      hint: nil
    }

    verbosity = Bier.ErrorPayload.verbosity_for(conn.assigns[:supervisor_name])
    payload = Bier.ErrorPayload.encode(body, verbosity)

    conn
    |> put_resp_content_type("application/json", "utf-8")
    |> put_resp_header("content-range", "*/#{total}")
    |> Bier.Guc.put_headers(guc)
    |> send_resp(Bier.Guc.status(guc, 416), payload)
  end

  @doc """
  Cheap row count without decoding when possible.

  A geo+json body is a FeatureCollection object whose `features` array carries
  one Feature per row; PostgREST computes `Content-Range` from the row window
  regardless of the negotiated media type (live-verified against 14.12, e.g.
  `0-2/*` on a geo+json read), so the Features are counted as rows.
  """
  def row_count("[]"), do: 0
  def row_count("null"), do: 0

  def row_count(body) do
    case Bier.json_library().decode(body) do
      {:ok, list} when is_list(list) -> length(list)
      {:ok, %{"type" => "FeatureCollection", "features" => features}} -> length(features)
      _ -> 0
    end
  end
end
