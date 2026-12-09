defmodule Bier.CustomMedia do
  @moduledoc """
  PostgREST custom media-type handlers.

  A custom media type is a `DOMAIN` whose name is the MIME string; a handler is
  an aggregate whose transition-state type is that domain. The aggregate's first
  argument is the relation (or `anyelement`) it applies to.

  When a request's `Accept` matches a handler for the target relation/RPC, the
  handler runs in SQL and its (already-serialized) output becomes the response
  body, with the domain's MIME as the `Content-Type`.

  A function that is not set-returning and returns a media-type domain is its
  own handler, as in PostgREST (`negotiateContent`, `Plan/Negotiate.hs`). The
  accepted types are tried in the client's order and the first one anything
  serves is the pick. A function returning the `*/*` domain serves every type
  but the vendored ones (`application/vnd.pgrst.object+json`, the nulls-stripped
  array, `application/vnd.pgrst.plan`), which keep their built-in handlers, and
  answers as `application/octet-stream`. A function returning a domain named
  after one media type serves that type only, and answers as it: `*/*`, or no
  `Accept`, is the built-in JSON. A request with a `select` other than `*` is
  never answered by the function: the built-in producers render it, which for a
  function returning the `application/octet-stream` domain still means its
  bytes when that type is asked for. The body is the value as PostgreSQL holds it: the
  bytes of a `bytea`, the text of a `text`, `json` or `jsonb` (the last behind
  a `0x01` byte).
  """

  import Plug.Conn

  alias Bier.MediaType
  alias Bier.Negotiation
  alias Bier.Plugs.ActionController
  alias Bier.QueryExecutor, as: QE

  @doc """
  Try to satisfy a relation GET via a custom media handler aggregate keyed on
  the relation. Returns a `Plug.Conn` if handled, or `:no_handler`.

  `lookupHandler` gates BOTH of its relation-keyed probes behind
  `when' defaultSelect` (`Plan/Negotiate.hs#L76-L77`): a relation-scoped handler
  aggregates the relation's whole ROW type, so it can only serve a request that
  projects the default select list. An explicit `?select=` drops it out of
  negotiation entirely and the request falls back to the built-in producers —
  which, for a media type none of them emits, is a 406 (case 1646).
  """
  def maybe_relation(conn, config, relation) do
    case relation_handler(conn, config, relation) do
      nil -> :no_handler
      handler -> run_relation_aggregate(conn, config, relation, handler)
    end
  end

  defp relation_handler(conn, config, relation) do
    if default_select?(conn) do
      handlers = handlers(config.name)
      accepts = Negotiation.accept(conn) |> MediaType.parse_accept()

      Enum.find_value(accepts, fn mt ->
        Enum.find(handlers, &relation_handler?(&1, mt, relation))
      end)
    end
  end

  defp default_select?(conn) do
    conn.query_string
    |> URI.query_decoder()
    |> Enum.all?(fn {key, _value} -> key != "select" end)
  end

  @doc """
  Try to satisfy an RPC via a custom handler: either the function itself returns
  a media-type domain (the "Any"/scalar handler), or an `anyelement` aggregate
  applies to the function's result. Returns a `Plug.Conn` or `:no_handler`.

  `run_call` executes the handler's statement. It is given a function from the
  routine's call expression (`"schema"."fn"(<args>)`) to the statement to run,
  and a function from that statement's result to the number of rows the
  routine returned (for `Prefer: max-affected`), and returns `{:ok, %Postgrex.Result{}, guc}` or `{:error, reason}`. `Bier.Rpc`
  supplies it, so the statement runs the way every other call does: inside the
  request's auth context, READ ONLY on GET/HEAD, with the request's arguments
  bound.

  `guc` is what the routine left in `response.headers` / `response.status`
  (`Bier.Guc.read/2`). It is folded into the response like any other call's:
  the status when one is set, and each header over the response's own — which
  is how a function returning the `*/*` domain says what it is serving
  (`Content-Type: text/html`). It used to be read and dropped here (#183).
  """
  def maybe_rpc(conn, config, fn_def, run_call) do
    case handler_mime(fn_def) do
      nil -> run_rpc_aggregate(conn, config, run_call)
      mime -> run_media_fn(conn, config, fn_def, mime, run_call)
    end
  end

  # ---- relation aggregate (e.g. ov_json override) -------------------------

  # The handler replaces the read query's aggregate, not the read query itself:
  # the rows it folds are the request's filtered/ordered/paged rows, so
  # `/projects?id=in.(1,2)` hands the aggregate exactly those two rows
  # (case 1644). It is still that request's read, so it runs inside the
  # request's auth context: the aggregate sees the rows the request's role may
  # see, and `db-pre-request` runs first.
  defp run_relation_aggregate(conn, config, relation, handler) do
    with {:ok, plan} <- ActionController.parse(conn, config),
         {:ok, source, params} <- QE.build_media_source(relation, plan) do
      # Like any relation read, the statement selects the response settings
      # itself (`QE.response_guc_columns/0`); `send_aggregate/4` takes the
      # two-column row a call hands it, so they are taken off first.
      QE.query_in_context(
        Bier.Registry.via(config.name, Postgrex),
        aggregate_sql(handler, "(#{source}) __s(__r)", ", " <> QE.response_guc_columns()),
        params,
        ActionController.auth_setup(conn, config)
      )
      |> case do
        {:ok, %Postgrex.Result{rows: [[value, rows, headers_raw, status_raw]]} = result} ->
          with {:ok, guc} <- Bier.Guc.parse(headers_raw, status_raw) do
            send_aggregate({:ok, %{result | rows: [[value, rows]]}, guc}, conn, handler, & &1)
          end

        {:error, _} = err ->
          err
      end
    end
  end

  # ---- function returning a media-type domain (Any handler) ---------------

  # The function answers the request only when the walk over the accepted
  # types (`function_handler?/3`) reaches a type it serves before one a
  # built-in handler serves: any non-vendored type for the `*/*` domain, its
  # own name for any other domain. Every other request is `:no_handler`, and
  # `Bier.Rpc.run/4` renders the call with the built-in producers (or 406s).
  #
  # An `anyelement` aggregate is not tried for a function returning a
  # media-type domain, which upstream's third probe (`(anyelement, type)`)
  # would do; that is a known limit.
  defp run_media_fn(conn, config, fn_def, mime, run_call) do
    if function_handler?(conn, config, mime) do
      base = fn_def.ret_base_type

      case run_call.(fn call -> media_fn_sql(call, base) end, & &1.num_rows) do
        {:ok, %Postgrex.Result{rows: [[value] | _]}, guc} ->
          send_body(conn, media_fn_type(mime), media_fn_body(base, value), guc)

        {:error, _} = err ->
          err
      end
    else
      :no_handler
    end
  end

  # `negotiateContent` (`Plan/Negotiate.hs`): the accepted types are tried in
  # the client's order, and the first one that anything serves is the pick. The
  # function is a candidate only under the default select (`when' defaultSelect`).
  defp function_handler?(conn, config, mime) do
    accepts = Negotiation.accept(conn) |> MediaType.parse_accept()

    routine_default_select?(conn) and
      Enum.find_value(accepts, &served_by(&1, mime, config.db_plan_enabled)) == :function
  end

  # `hasDefaultSelect` (`Plan.hs`) holds when the read plan selects `*` alone,
  # and an absent `select` parses as `"*"` (`QueryParams.hs`), so `select=*`
  # is the default too. The first `select` is the one read (`lookupParam`).
  defp routine_default_select?(conn) do
    conn.query_string
    |> URI.query_decoder()
    |> Enum.find_value("*", fn {key, value} -> if key == "select", do: value end)
    |> Kernel.==("*")
  end

  # `matchMT`: the vendored types keep their own handlers ("they cannot be
  # overridden"). A plan is one of them while the plan is enabled, and matches
  # nothing when it is not.
  defp served_by(%MediaType{symbol: symbol}, _mime, _plan?)
       when symbol in [:singular, :array_strip],
       do: :builtin

  defp served_by(%MediaType{symbol: :plan}, _mime, plan?), do: if(plan?, do: :builtin)

  # `lookupHandler`: `(routine, */*)` answers any other type, `(routine, type)`
  # its own …
  defp served_by(%MediaType{}, "*/*", _plan?), do: :function
  defp served_by(%MediaType{mime: mime}, mime, _plan?), do: :function

  # … and `(anyelement, type)` is a built-in handler for these four.
  defp served_by(%MediaType{symbol: symbol}, _mime, _plan?)
       when symbol in [:any, :json, :csv, :geojson],
       do: :builtin

  defp served_by(%MediaType{}, _mime, _plan?), do: nil

  # The handler answers as its domain's name; `*/*` resolves to octet-stream
  # (`resolved_media_type` in `mediaHandlers`). A `Content-Type` the routine
  # set still replaces it (`send_body/4`).
  defp media_fn_type("*/*"), do: "application/octet-stream"
  defp media_fn_type(mime), do: content_type(mime)

  # Upstream sends the value as PostgreSQL's binary protocol carries it
  # (`customFuncF`, `standardRow`): for `text` and `json` that is their text,
  # for `jsonb` its text behind the `0x01` of case 1636. Any other base type
  # keeps the statement this function always ran, which is right for `bytea`
  # (Postgrex returns its raw bytes). A domain over another domain, or over a
  # type other than these four, keeps the `::bytea` statement too: a known
  # limit, nothing changes for it.
  defp media_fn_sql(call, base) when base in ["text", "json", "jsonb"],
    do: "SELECT #{call}::text"

  defp media_fn_sql(call, _base), do: "SELECT #{call}::bytea"

  defp media_fn_body("jsonb", value) when is_binary(value), do: soh(value)
  defp media_fn_body(_base, value), do: octet(value)

  # ---- anyelement aggregate over an RPC result (e.g. geo2json) -------------

  defp run_rpc_aggregate(conn, config, run_call) do
    handlers = handlers(config.name)
    accepts = Negotiation.accept(conn) |> MediaType.parse_accept()

    match =
      Enum.find_value(accepts, fn mt ->
        Enum.find(handlers, &anyelement_handler?(&1, mt))
      end)

    case match do
      nil ->
        :no_handler

      handler ->
        # The anyelement aggregate path prepends a 0x01 SOH control byte to the
        # serialized output, mirroring PostgREST's "-- TODO SOH" behavior
        # (CustomMediaSpec, case 1636).
        run_call.(
          fn call -> aggregate_sql(handler, "#{call} __r", "") end,
          fn %Postgrex.Result{rows: [[_value, rows]]} -> rows end
        )
        |> send_aggregate(conn, handler, &soh/1)
    end
  end

  # The handler aggregate over `from_sql` — a relation source or a function
  # call, already aliased so its rows bind to `__r`. `extra_cols` is appended
  # to the select list after the count: the response settings on a relation
  # read, nothing on a call (which reads them with `Bier.Guc.read/2`).
  defp aggregate_sql(handler, from_sql, extra_cols) do
    agg = "#{QE.quote_ident(handler.agg_schema)}.#{QE.quote_ident(handler.agg_name)}"
    "SELECT #{agg}(__r)::text, count(*)#{extra_cols} FROM #{from_sql}"
  end

  # Send the aggregate's serialized output, decorated by `transform`, as the
  # response body.
  defp send_aggregate(
         {:ok, %Postgrex.Result{rows: [[value, _rows]]}, guc},
         conn,
         handler,
         transform
       ),
       do: send_body(conn, content_type(handler.media_type), transform.(value), guc)

  defp send_aggregate({:ok, %Postgrex.Result{rows: []}, guc}, conn, handler, transform),
    do: send_body(conn, content_type(handler.media_type), transform.(""), guc)

  defp send_aggregate({:error, _} = err, _conn, _handler, _transform), do: err

  defp soh(value) when is_binary(value), do: <<0x01>> <> value
  defp soh(nil), do: <<0x01>>

  # ---- matching ------------------------------------------------------------

  defp relation_handler?(handler, %MediaType{} = mt, relation) do
    handler.arg_relation == relation.name and
      handler.arg_schema == relation.schema and
      mime_matches?(handler.media_type, mt)
  end

  defp anyelement_handler?(handler, %MediaType{} = mt) do
    handler.arg_type == "anyelement" and mime_matches?(handler.media_type, mt)
  end

  defp mime_matches?(_media_type, %MediaType{symbol: :any}), do: false
  defp mime_matches?(media_type, %MediaType{mime: mime}), do: media_type == mime

  @doc false
  # The media type a function is a handler for, or nil when it is none.
  # `mediaHandlers` (`SchemaCache.hs`) registers a routine only when
  # `NOT proretset` and its return type is the media domain itself, so a
  # set-returning function, and a function returning an array of the domain,
  # are ordinary calls. `format_type` renders the domain as `"name"` or
  # `schema."name"`: the name is the quoted identifier that ends the text.
  @spec handler_mime(map()) :: String.t() | nil
  def handler_mime(%{retset: false, ret_type: type}) when is_binary(type) do
    case Regex.run(~r/"([^"]*\/[^"]*)"\z/, type) do
      [_, mime] -> mime
      nil -> nil
    end
  end

  def handler_mime(_fn_def), do: nil

  # ---- responses -----------------------------------------------------------

  defp content_type("application/json"), do: "application/json; charset=utf-8"
  defp content_type(media_type), do: media_type

  # The handler's own Content-Type first, then whatever the routine set: its
  # headers replace the response's of the same name (`addHeadersIfNotIncluded`,
  # `Response.hs`), and its status the 200.
  defp send_body(conn, content_type, body, guc) do
    conn
    |> put_resp_header("content-type", content_type)
    |> Bier.Guc.put_headers(guc)
    |> send_resp(Bier.Guc.status(guc, 200), body)
  end

  defp octet(value) when is_binary(value), do: value
  defp octet(nil), do: ""
  defp octet(value), do: to_string(value)

  defp handlers(name), do: Bier.SchemaCache.media_handlers(name)
end
