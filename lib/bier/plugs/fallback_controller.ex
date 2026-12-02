defmodule Bier.Plugs.FallbackController do
  @moduledoc """
  Renders errors using PostgREST's JSON envelope `{code, message, details, hint}`
  and maps internal error reasons / Postgres `SQLSTATE`s to HTTP statuses and
  `PGRST*` codes.

  New error shapes should be added as additional `call/2` clauses rather than
  handled inline in `ActionController`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Bier.Plugs.Vary

  # The response headers a connection starts with, before any plug of the
  # router pipeline (CORS, the trace-header echo) or the controller touched it.
  @pristine_resp_headers %Plug.Conn{}.resp_headers

  @impl Plug
  def init(config), do: config

  @impl Plug
  # ---- embed resolution errors (PGRST200 / PGRST201) ----------------------
  def call(conn, {:error, {:embed_error, %{status: status, body: body}}}) do
    error(conn, status, body)
  end

  # ---- target resolution errors -------------------------------------------
  def call(conn, {:error, {:invalid_schema, schema, exposed}}) do
    error(conn, 406, %{
      code: "PGRST106",
      message: "Invalid schema: #{schema}",
      details: nil,
      hint: invalid_schema_hint(exposed)
    })
  end

  # `hint` is the fuzzy "Perhaps you meant …" suggestion computed at resolution
  # time (see `Bier.Plugs.ActionController`), nil when nothing scored high enough.
  def call(conn, {:error, {:unknown_relation, schema, relation, hint}}) do
    error(conn, 404, %{
      code: "PGRST205",
      message: "Could not find the table '#{schema}.#{relation}' in the schema cache",
      details: nil,
      hint: hint
    })
  end

  def call(conn, {:error, :invalid_path}) do
    error(conn, 404, %{
      code: "PGRST125",
      message: "Invalid path specified in request URL",
      details: nil,
      hint: nil
    })
  end

  def call(conn, {:error, :rpc_unsupported}) do
    error(conn, 404, %{
      code: "PGRST202",
      message: "Could not find the function in the schema cache",
      details: nil,
      hint: nil
    })
  end

  def call(conn, {:error, :openapi_disabled}) do
    error(conn, 404, %{
      code: "PGRST126",
      message: "Root endpoint metadata is disabled",
      details: nil,
      hint: nil
    })
  end

  # A fully-built PGRST202 not-found envelope (with hint/details) from the RPC
  # resolver.
  def call(conn, {:error, {:rpc_not_found, body}}) do
    error(conn, 404, body)
  end

  # More than one overload fits the request (`AmbiguousRpc`, `Error.hs`): 300,
  # naming each candidate as `schema.name(param => type, …)`. Choosing one for
  # the client would call a function it may not have meant.
  def call(conn, {:error, {:rpc_ambiguous, candidates}}) do
    signatures =
      Enum.map_join(candidates, ", ", fn fn_def ->
        params = Enum.map_join(fn_def.args, ", ", &"#{&1.name} => #{&1.type}")
        "#{fn_def.schema}.#{fn_def.name}(#{params})"
      end)

    error(conn, 300, %{
      code: "PGRST203",
      message: "Could not choose the best candidate function between: #{signatures}",
      details: nil,
      hint:
        "Try renaming the parameters or the function itself in the database " <>
          "so function overloading can be resolved"
    })
  end

  # PATCH/PUT/DELETE on /rpc/<fn> is unsupported (PGRST101, 405).
  def call(conn, {:error, {:rpc_invalid_method, method}}) do
    error(conn, 405, %{
      code: "PGRST101",
      message: "Cannot use the #{method} method on RPC",
      details: nil,
      hint: nil
    })
  end

  # ---- content negotiation: no acceptable media type (406 PGRST107) -------
  def call(conn, {:error, {:not_acceptable, accept}}) do
    error(conn, 406, %{
      code: "PGRST107",
      message: "None of these media types are available: #{accept}",
      details: nil,
      hint: nil
    })
  end

  # ---- singular plurality violation (406 PGRST116) ------------------------
  def call(conn, {:error, {:not_singular, rows}}) do
    error(conn, 406, %{
      code: "PGRST116",
      message: "Cannot coerce the result to a single JSON object",
      details: "The result contains #{rows} rows",
      hint: nil
    })
  end

  # ---- malformed CSV insert body (400 PGRST102) ---------------------------
  def call(conn, {:error, :ragged_csv}) do
    error(conn, 400, %{
      code: "PGRST102",
      message: "All lines must have same number of fields",
      details: nil,
      hint: nil
    })
  end

  # A CSV body whose quoting is not well-formed: a quote never closed, text
  # after a closing quote, a quote inside a bare field. Upstream answers with
  # cassava's own parse error as the message; the code and status are the same.
  def call(conn, {:error, :invalid_csv}) do
    error(conn, 400, %{
      code: "PGRST102",
      message: "The request body is not valid CSV",
      details: nil,
      hint: nil
    })
  end

  # ---- mutation body parse errors (400 PGRST102) --------------------------
  def call(conn, {:error, :invalid_json}) do
    error(conn, 400, %{
      code: "PGRST102",
      message: "Empty or invalid json",
      details: nil,
      hint: nil
    })
  end

  # A CSV or form body that is not UTF-8. A JSON one already fails to decode
  # (`:invalid_json`); these two are split on bytes and would only fail later,
  # when the rows are re-encoded as JSON for the statement.
  def call(conn, {:error, :invalid_body_encoding}) do
    error(conn, 400, %{
      code: "PGRST102",
      message: "The request body is not valid UTF-8",
      details: nil,
      hint: nil
    })
  end

  def call(conn, {:error, :non_uniform}) do
    error(conn, 400, %{
      code: "PGRST102",
      message: "All object keys must match",
      details: nil,
      hint: nil
    })
  end

  # ---- columns param errors -----------------------------------------------
  # A blank `?columns=` is a PGRST100 parse error.
  def call(conn, {:error, :blank_columns}) do
    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse columns parameter\"",
      details: nil,
      hint: nil
    })
  end

  # A `?columns=` (or payload key) referencing a column absent from the relation.
  def call(conn, {:error, {:unknown_column, column, relation}}) do
    error(conn, 400, %{
      code: "PGRST204",
      message: "Could not find the '#{column}' column of '#{relation}' in the schema cache",
      details: nil,
      hint: nil
    })
  end

  # ---- PUT upsert errors ---------------------------------------------------
  # limit/offset on PUT (PGRST114).
  def call(conn, {:error, :put_limit_offset}) do
    error(conn, 400, %{
      code: "PGRST114",
      message: "limit/offset querystring parameters are not allowed for PUT",
      details: nil,
      hint: nil
    })
  end

  # PUT filter is not exactly the PK columns with `eq` (PGRST105, 405).
  def call(conn, {:error, :put_pk_filter}) do
    error(conn, 405, %{
      code: "PGRST105",
      message: "Filters must include all and only primary key columns with 'eq' operators",
      details: nil,
      hint: nil
    })
  end

  # PUT payload PK differs from the URL PK (PGRST115).
  def call(conn, {:error, :put_pk_mismatch}) do
    error(conn, 400, %{
      code: "PGRST115",
      message: "Payload values do not match URL in primary key column(s)",
      details: nil,
      hint: nil
    })
  end

  # ---- invalid Prefer with handling=strict (400 PGRST122) -----------------
  def call(conn, {:error, {:invalid_prefs, details}}) do
    error(conn, 400, %{
      code: "PGRST122",
      message: "Invalid preferences given with handling=strict",
      details: details,
      hint: nil
    })
  end

  # ---- response.headers GUC malformed (500 PGRST111) ----------------------
  def call(conn, {:error, :bad_response_headers_guc}) do
    error(conn, 500, %{
      code: "PGRST111",
      message:
        "response.headers guc must be a JSON array composed of objects with a single key and a string value",
      details: nil,
      hint: nil
    })
  end

  # ---- response.status GUC invalid (500 PGRST112) -------------------------
  def call(conn, {:error, :bad_response_status_guc}) do
    error(conn, 500, %{
      code: "PGRST112",
      message: "response.status guc must be a valid status code",
      details: nil,
      hint: nil
    })
  end

  # ---- max-affected exceeded (400 PGRST124) -------------------------------
  def call(conn, {:error, {:max_affected, rows}}) do
    error(conn, 400, %{
      code: "PGRST124",
      message: "Query result exceeds max-affected preference constraint",
      details: "The query affects #{rows} rows",
      hint: nil
    })
  end

  # ---- max-affected on a routine that cannot return a set (400 PGRST128) ---
  # Raised by `Bier.Rpc` before the routine runs: `max-affected` with
  # `handling=strict` caps the rows a statement may affect, which a routine
  # returning a single value can never satisfy meaningfully.
  def call(conn, {:error, :max_affected_rpc_single}) do
    error(conn, 400, %{
      code: "PGRST128",
      message:
        "Function must return SETOF or TABLE when max-affected preference is used with handling=strict",
      details: nil,
      hint: nil
    })
  end

  # A request presents a JWT but the server has no secret configured to verify
  # it (PostgREST returns 500). Drives the log-level=error access-log case.
  def call(conn, {:error, :jwt_unconfigured}) do
    error(conn, 500, %{
      code: "PGRST301",
      message: "Server lacks JWT secret",
      details: nil,
      hint: nil
    })
  end

  # ---- JWT verification failures (Bier.Auth / Bier.JWT) -------------------
  # No JWT secret configured but a token was presented -> 500 PGRST300.
  def call(conn, {:error, {:jwt, :no_secret}}) do
    error(conn, 500, %{
      code: "PGRST300",
      message: "Server lacks JWT secret",
      details: nil,
      hint: nil
    })
  end

  # Anonymous access disabled (no db-anon-role) and no valid token -> 401 PGRST302.
  def call(conn, {:error, {:jwt, :anon_disabled}}) do
    error(
      conn,
      401,
      %{code: "PGRST302", message: "Anonymous access is disabled", details: nil, hint: nil},
      headers: [{"WWW-Authenticate", "Bearer"}]
    )
  end

  # Empty bearer token -> 401 PGRST301.
  def call(conn, {:error, {:jwt, :empty}}) do
    msg = "Empty JWT is sent in Authorization header"
    jwt_error(conn, "PGRST301", msg)
  end

  # Wrong number of JWT segments -> 401 PGRST301.
  def call(conn, {:error, {:jwt, {:parts, n}}}) do
    jwt_error(conn, "PGRST301", "Expected 3 parts in JWT; got #{n}")
  end

  # The three decode-stage failures PostgREST re-labels from jose (Auth/Jwt.hs
  # `jwtDecodeError`). All are 401 PGRST301 and are told apart by `details`:
  # `BadCrypto` carries none, `BadAlgorithm`/`KeyError` carry jose's message.

  # jose `BadCrypto`: the compact token could not be parsed at all.
  def call(conn, {:error, {:jwt, :bad_crypto}}) do
    jwt_error(conn, "PGRST301", "JWT cryptographic operation failed")
  end

  # jose `BadAlgorithm`: an unsecured (`alg: none`) token.
  def call(conn, {:error, {:jwt, {:bad_algorithm, details}}}) do
    jwt_error(conn, "PGRST301", "Wrong or unsupported encoding algorithm", details)
  end

  # jose `KeyError`: the token parsed, but no configured key verified it — a
  # wrong secret, a wrong key type, or an `alg` the key cannot decode.
  def call(conn, {:error, {:jwt, :jwt_invalid}}) do
    jwt_error(
      conn,
      "PGRST301",
      "No suitable key or wrong key type",
      "None of the keys was able to decode the JWT"
    )
  end

  # A verified token whose payload is not a JSON object -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :claims_parse_failed}}) do
    jwt_error(conn, "PGRST303", "Parsing claims failed")
  end

  # Expired token -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :expired}}) do
    jwt_error(conn, "PGRST303", "JWT expired")
  end

  # `nbf` more than 30s in the future -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :not_yet_valid}}) do
    jwt_error(conn, "PGRST303", "JWT not yet valid")
  end

  # `iat` more than 30s in the future -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :issued_at_future}}) do
    jwt_error(conn, "PGRST303", "JWT issued at future")
  end

  # Non-numeric exp/nbf/iat claim -> 401 PGRST303.
  def call(conn, {:error, {:jwt, {:claim_not_number, claim}}}) do
    jwt_error(conn, "PGRST303", "The JWT '#{claim}' claim must be a number")
  end

  # `aud` claim of the wrong JSON type -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :aud_not_string}}) do
    jwt_error(conn, "PGRST303", "The JWT 'aud' claim must be a string or an array of strings")
  end

  # Configured jwt-aud not matched by the token's `aud` -> 401 PGRST303.
  def call(conn, {:error, {:jwt, :not_in_audience}}) do
    jwt_error(conn, "PGRST303", "JWT not in audience")
  end

  # Any JWT failure the clauses above don't name -> 401 PGRST301, PostgREST's
  # `UnreachableDecodeError` rendering.
  def call(conn, {:error, {:jwt, _reason}}) do
    jwt_error(conn, "PGRST301", "JWT couldn't be decoded")
  end

  # A 42501 (or EXECUTE-denied) under the anonymous role surfaces as 401 with
  # WWW-Authenticate: Bearer (vs 403 for an authenticated role).
  def call(conn, {:error, {:auth_denied, %Postgrex.Error{postgres: pg}}}) do
    error(
      conn,
      401,
      %{
        "code" => "42501",
        "message" => pg[:message],
        "details" => pg[:detail],
        "hint" => pg[:hint]
      },
      headers: [{"WWW-Authenticate", "Bearer"}]
    )
  end

  def call(conn, {:error, :method_not_allowed}) do
    error(conn, 405, %{
      code: "PGRST117",
      message: "Unsupported HTTP method",
      details: nil,
      hint: nil
    })
  end

  # ---- undecodable query string (500 PGRSTX00) -----------------------------
  # Upstream does not *return* this error, it *throws* it: the strict UTF-8
  # decode of a query parameter raises inside the handler (`Bier.QueryString`),
  # and v16.6's `setOnExceptionResponse` renders the escaped exception as
  # `InternalServerErr (WarpServerError ex)` through the ordinary
  # `errorResponseFor` (App.hs `onWarpExceptionResponse`, PostgREST#5363) — so
  # the envelope, `Proxy-Status` and `client-error-verbosity` handling are the
  # usual ones. What differs is everything around it: the exception unwinds
  # past the CORS and trace-header middlewares too, so the response carries
  # none of what they (or the request's own handling so far) had added.
  def call(conn, {:error, {:undecodable_query, byte}}) do
    error(%{conn | resp_headers: @pristine_resp_headers}, 500, %{
      code: "PGRSTX00",
      message: Bier.QueryString.decode_error_message(byte),
      details: nil,
      hint: nil
    })
  end

  # ---- logic-tree parse error (PGRST100) ----------------------------------
  # An empty logic group (e.g. `or=()`) is a zero-arity error. PostgREST renders
  # the offending logic value wrapped in an extra paren pair and points at the
  # column where it expected a condition. For `or=()` the value is `()`, so the
  # rendered tree is `(())` and the failing column is 4 (len("()") + 2).
  def call(conn, {:error, {:logic_parse, raw}}) do
    column = byte_size(raw) + 2

    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse logic tree (#{raw})\" (line 1, column #{column})",
      details:
        "unexpected \")\" expecting field name (* or [a..z0..9_$]), negation operator (not) or logic operator (and, or)",
      hint: nil
    })
  end

  # ---- select parse error (PGRST100) --------------------------------------
  def call(conn, {:error, {:select_parse, select, detail, column}}) do
    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse select parameter (#{select})\" (line 1, column #{column})",
      details: detail,
      hint: nil
    })
  end

  # ---- select / logic tree nested too deep (PGRST100) ----------------------
  # Refused by `Bier.QueryParser` before the parameter is parsed: its parse cost
  # grows with the nesting depth, which is the client's to choose. Bier-only —
  # PostgREST sets no such limit — but it is a query-parameter parse failure
  # like its neighbors, so it carries their code.
  def call(conn, {:error, {:nesting_too_deep, param}}) do
    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse #{param} parameter\"",
      details:
        "Nesting deeper than #{Bier.QueryParser.max_nesting()} levels of parentheses " <>
          "is not supported",
      hint: nil
    })
  end

  # ---- request body over server_max_body_size (413 BIER005) ----------------
  # Raised by `Bier.Plugs.ReadBody`, which never holds more than the limit and
  # decides what becomes of the rest of the body (and so whether the response
  # carries `Connection: close`) before it gets here.
  def call(conn, {:error, {:payload_too_large, limit}}) do
    error(conn, 413, %{
      code: "BIER005",
      message: "Payload Too Large",
      details: "The request body exceeds the limit of #{limit} bytes",
      hint: "Send a smaller body, or have the operator raise server_max_body_size"
    })
  end

  # ---- order parse error (PGRST100) ---------------------------------------
  def call(conn, {:error, {:order_parse, term, detail, column}}) do
    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse order (#{term})\" (line 1, column #{column})",
      details: detail,
      hint: nil
    })
  end

  # ---- aggregates used while db-aggregates-enabled is off (400 PGRST123) ---
  def call(conn, {:error, :aggregates_not_allowed}) do
    error(conn, 400, %{
      code: "PGRST123",
      message: "Use of aggregate functions is not allowed",
      details: nil,
      hint: nil
    })
  end

  # ---- aggregate inside a to-many spread embed (400 PGRST127) -------------
  # `addToManyOrderSelects` rejects the combination outright rather than
  # aggregating in a context where the result would be meaningless.
  def call(conn, {:error, :agg_in_to_many_spread}) do
    error(conn, 400, %{
      code: "PGRST127",
      message: "Feature not implemented",
      details: "Aggregates are not implemented for one-to-many or many-to-many spreads.",
      hint: nil
    })
  end

  # ---- related order on a non-to-one relationship (PGRST118) --------------
  def call(conn, {:error, {:related_order_not_to_one, source, target}}) do
    error(conn, 400, %{
      code: "PGRST118",
      message: "A related order on '#{target}' is not possible",
      details: "'#{source}' and '#{target}' do not form a many-to-one or one-to-one relationship",
      hint: nil
    })
  end

  # ---- embedded resource referenced by a filter but not selected (PGRST108)
  def call(conn, {:error, {:embed_not_selected, resource}}) do
    error(conn, 400, %{
      code: "PGRST108",
      message: "'#{resource}' is not an embedded resource in this request",
      details: nil,
      hint: "Verify that '#{resource}' is included in the 'select' query parameter."
    })
  end

  # The same error for a name that is only addressable through the embed's
  # alias (`url-use-legacy-target-names = false`): v16.0 adds `details` and
  # points the `hint` at the alias to use instead (Error.hs L214/L220).
  def call(conn, {:error, {:embed_not_selected, resource, alias_name}}) do
    error(conn, 400, %{
      code: "PGRST108",
      message: "'#{resource}' is not an embedded resource in this request",
      details: "Target names are not allowed in filters if they have an alias",
      hint: "Change '#{resource}' to '#{alias_name}' in filters, orders or limits."
    })
  end

  # ---- pagination range errors (416 PGRST103) -----------------------------
  # A negative `limit` query param, rejected by the query parser before any
  # window is computed (NegativeLimit).
  def call(conn, {:error, :negative_limit}) do
    range_not_satisfiable(conn, range_details(:negative_limit))
  end

  # `isInvalidRange`: the top-level range (the Range header intersected with the
  # limit/offset window) came out empty. `Bier.Pagination` picks the reason the
  # way `InvalidRange` does — LowerGTUpper when the Range HEADER itself was
  # empty (`Range: 1-0`), NegativeLimit otherwise.
  def call(conn, {:error, {:invalid_range, reason}}) do
    range_not_satisfiable(conn, range_details(reason))
  end

  # A filter the executor could not render (an unknown operator or quantifier,
  # a bad `is` value), reported as a value rather than thrown: the call path
  # returning SETOF relation catches the throw to keep its own error shape.
  def call(conn, {:error, {:bad_request, _reason}}), do: call(conn, {:error, :unprocessable})

  # ---- query parsing errors (PGRST100) ------------------------------------
  def call(conn, {:error, reason})
      when reason in [
             :unprocessable,
             :unprocessable_filter,
             :order_bad_syntax,
             :bad_limit,
             :bad_offset,
             :bad_logic,
             :embed,
             :embed_unsupported
           ] do
    error(conn, 400, %{
      code: "PGRST100",
      message: "\"failed to parse filter\"",
      details: nil,
      hint: nil
    })
  end

  # ---- Postgres errors: SQLSTATE -> HTTP ----------------------------------
  # Full PostgREST `pgErrorStatus` mapping (incl. `PTxxx`/`PGRST` raises) lives
  # in `Bier.PgError`. A connection/client error (no `postgres` map) ⇒ 500.
  def call(conn, {:error, %Postgrex.Error{} = err}) do
    case Bier.PgError.translate(err) do
      # `status_text` (a custom HTTP reason phrase from a `PGRST` raise) is
      # carried by `PgError` but not emitted here: Bandit derives the reason
      # phrase from `Plug.Conn.Status` (configured in config/config.exs), and
      # Plug offers no per-response override. The conformance cases that assert
      # a custom reason phrase are tagged `:pending` (`status_text`).
      {status, body, headers, _status_text} ->
        error(conn, status, body, headers: headers)

      nil ->
        # No SQLSTATE means the client/connection failed, not the query — log
        # PostgREST's PGRST001 envelope (the pool reconnects on its own).
        Bier.ErrorLogger.database_client_error(conn.assigns[:supervisor_name], err)

        error(conn, 500, %{
          code: "PGRST",
          message: Exception.message(err),
          details: nil,
          hint: nil
        })
    end
  end

  # ---- pool/connection errors (PGRST001-class) ------------------------------
  # A `DBConnection.ConnectionError` surfacing here is a database-client
  # failure (lost connection, checkout dropped from the pool queue, …). The
  # response is the same opaque 500 the catch-all renders; out-of-band, the
  # PGRST001 envelope is logged and a queue timeout increments the
  # `[:bier, :pool, :checkout_timeout]` telemetry counter (see Bier.Telemetry).
  def call(conn, {:error, %DBConnection.ConnectionError{} = err}) do
    instance = conn.assigns[:supervisor_name]
    Bier.ErrorLogger.database_client_error(instance, err)

    if err.reason == :queue_timeout do
      Bier.Telemetry.pool_checkout_timeout(%{instance: instance})
    end

    error(conn, 500, %{
      code: "PGRST",
      message: "Internal Server Error",
      details: nil,
      hint: nil
    })
  end

  # ---- realtime events endpoint (Bier-specific BIER* codes) ----------------
  def call(conn, {:error, :events_missing_channel}) do
    error(conn, 400, %{
      code: "BIER002",
      message: "Missing channel or table query parameter",
      details: nil,
      hint:
        "Subscribe with ?channel=<name> or ?table=<name> " <>
          "(comma-separate or repeat for several)"
    })
  end

  def call(conn, {:error, {:events_unknown_channel, channel}}) do
    error(conn, 404, %{
      code: "BIER001",
      message: "Unknown event channel",
      details: "Channel '#{channel}' is not exposed",
      hint: "Expose it by adding the channel to events_channels"
    })
  end

  # Deliberately identical for a nonexistent table, an unpublished table, an
  # RLS-enabled table, and one the role has no SELECT-able column on: the
  # endpoint must not be usable as an existence/RLS oracle (see
  # `Bier.Wal.Authorize`).
  def call(conn, {:error, {:events_unknown_table, table}}) do
    error(conn, 404, %{
      code: "BIER003",
      message: "Unknown event table",
      details: "Table '#{table}' is not exposed",
      hint: "The table must be in the configured publication and readable by your role"
    })
  end

  # The WAL change feed was given up on (`Bier.Wal.Watcher`): a `table=`
  # subscription or a resume could only ever stream silence, so it is
  # refused before any byte of the stream is sent. 503, not 404: the table
  # is fine, the server's feed is not — and it names no table, so it is the
  # same for every request and cannot be used as an existence oracle.
  def call(conn, {:error, :events_feed_unavailable}) do
    error(conn, 503, %{
      code: "BIER004",
      message: "WAL feed unavailable",
      details: "The change feed stopped after repeated failures and was not restarted",
      hint: "Table subscriptions resume once the Bier instance is restarted"
    })
  end

  # ---- client disconnect (#82, Bier-specific) ------------------------------
  # The query was cancelled because the client went away mid-flight
  # (`Bier.Cancellation`). There is nobody to respond to, so this terminates
  # the request the way Bandit terminates any client closure: raising
  # `Bandit.TransportError{error: :closed}`, which Bandit does not log unless
  # the operator opts in (`log_client_closures`) and never writes to the dead
  # socket. The `[:bier, :query, :cancelled]` telemetry event is the
  # observability signal for these requests.
  def call(_conn, {:error, :client_disconnected}) do
    raise Bandit.TransportError,
      message: "Client disconnected while the query was running",
      error: :closed
  end

  # ---- catch-all -----------------------------------------------------------
  def call(conn, _other) do
    error(conn, 500, %{
      code: "PGRST",
      message: "Internal Server Error",
      details: nil,
      hint: nil
    })
  end

  # PGRST106 hint listing the exposed (profile-selectable) schemas in exposure
  # order, comma-separated and verbatim (special characters are not escaped).
  defp invalid_schema_hint(nil), do: nil
  defp invalid_schema_hint([]), do: nil

  defp invalid_schema_hint(schemas) when is_list(schemas),
    do: "Only the following schemas are exposed: " <> Enum.join(schemas, ", ")

  # PGRST301/PGRST303 carry a `WWW-Authenticate: Bearer error="invalid_token",
  # error_description="<message>"` header (PostgREST Auth error rendering). The
  # `error_description` is the message alone — `details`, when a decode error
  # carries one, appears only in the body.
  #
  # This is the one place an error string leaves `Bier.ErrorPayload`'s control,
  # so it does NOT get that module's invalid-UTF-8 scrub. Every `message`
  # reaching here is a literal (the only interpolations are an integer segment
  # count and an internal `exp`/`nbf`/`iat` claim name); keep it that way — a
  # client-derived message would put raw request bytes into a response header.
  defp jwt_error(conn, code, message, details \\ nil) do
    www = ~s(Bearer error="invalid_token", error_description="#{message}")

    error(
      conn,
      401,
      %{code: code, message: message, details: details, hint: nil},
      headers: [{"WWW-Authenticate", www}]
    )
  end

  # The two `RangeError` details strings (Error.hs#L204-L205).
  defp range_details(:negative_limit), do: "Limit should be greater than or equal to zero."

  defp range_details(:lower_gt_upper),
    do:
      "The lower boundary must be lower than or equal to the upper boundary in the Range header."

  defp range_not_satisfiable(conn, details) do
    error(conn, 416, %{
      code: "PGRST103",
      message: "Requested range not satisfiable",
      details: details,
      hint: nil
    })
  end

  defp error(conn, status, body, opts \\ []) do
    response = Bier.ErrorPayload.encode(body, verbosity(conn))
    code = body_code(body)
    status = sendable_status(status)

    conn
    |> Vary.mark_error()
    |> put_resp_content_type("application/json", "utf-8")
    |> put_resp_header("content-length", Integer.to_string(byte_size(response)))
    |> maybe_proxy_status(code)
    |> put_extra_headers(Keyword.get(opts, :headers, []))
    |> send_resp(status, response)
  end

  # A raise picks its own status (`PT<nnn>`, or the `status` of a `PGRST`
  # raise), and any number from 100 to 599 gets this far. One the server has no
  # reason phrase for cannot be written — the attempt raises, and the client
  # got a bare 500 with the raise's message, details and hint lost. The
  # envelope is answered as a 500 instead; `config :plug, :statuses` in the host
  # application makes such a status sendable.
  defp sendable_status(status) do
    if Bier.Guc.sendable_status?(status), do: status, else: 500
  end

  # Every PostgREST-originated error carries `Proxy-Status: PostgREST; error=<code>`
  # (Error.hs proxyStatusHeader). The code is the error envelope's `code`. Bier's
  # own BIER-prefixed codes (the realtime events endpoint) are not PostgREST's
  # to claim, so they carry `Proxy-Status: Bier; error=<code>` instead.
  defp maybe_proxy_status(conn, nil), do: conn

  defp maybe_proxy_status(conn, "BIER" <> _ = code),
    do: put_resp_header(conn, "proxy-status", "Bier; error=#{code}")

  defp maybe_proxy_status(conn, code),
    do: put_resp_header(conn, "proxy-status", "PostgREST; error=#{code}")

  defp put_extra_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, acc ->
      put_resp_header(acc, String.downcase(to_string(name)), to_string(value))
    end)
  end

  defp body_code(%{code: code}), do: code
  defp body_code(%{"code" => code}), do: code
  defp body_code(_), do: nil

  # `client-error-verbosity` is applied once, in `App.hs#L154`, to every error
  # the request pipeline produces. A request that never reached an instance
  # (no `:supervisor_name` assign) falls back to the default.
  defp verbosity(conn) do
    Bier.ErrorPayload.verbosity_for(conn.assigns[:supervisor_name])
  end
end
