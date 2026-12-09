defmodule Bier.Plugs.ActionController do
  @moduledoc """
  Request-time controller for the read + mutation pipeline.

  Every request reaches this plug via the catch-all router. It:

    1. resolves the target `{schema, relation}` from the path + `Accept-Profile`
       / `Content-Profile` (default schema = first of `db_schemas`),
    2. negotiates the response media type against the `Accept` header,
    3. parses the query string with `Bier.QueryParser`,
    4. builds and runs one parameterized JSON query via `Bier.QueryExecutor`,
    5. renders the negotiated format (JSON / CSV / singular object /
       nulls-stripped / EXPLAIN plan) with a `Content-Range`.

  Anything that is not a successful `Plug.Conn` falls through to
  `Bier.Plugs.FallbackController`, which emits the PostgREST error envelope.
  """

  @behaviour Plug

  import Plug.Conn

  alias Bier.MediaType
  alias Bier.Mutation
  alias Bier.Negotiation
  alias Bier.OpenAPI.V3
  alias Bier.Pagination
  alias Bier.Plan
  alias Bier.Plugs.FallbackController
  alias Bier.Plugs.Warning
  alias Bier.QueryExecutor
  alias Bier.QueryParser
  alias Bier.Registry
  alias Bier.Response

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    name = conn.assigns.supervisor_name
    config = Registry.config(name)
    relations = Bier.SchemaCache.relations(name)

    case dispatch(conn, config, relations) do
      %Plug.Conn{} = conn -> conn
      error -> FallbackController.call(conn, error)
    end
  catch
    {:bad_request, _reason} -> FallbackController.call(conn, {:error, :unprocessable})
  end

  defp dispatch(conn, config, relations) do
    case conn.path_info do
      [] when conn.method == "OPTIONS" ->
        dispatch_schema_info(conn, config)

      [] ->
        dispatch_root(conn, config)

      ["rpc", segment] when conn.method == "OPTIONS" ->
        dispatch_routine_info(conn, config, routine_name(segment))

      _ when conn.method == "OPTIONS" ->
        dispatch_relation_info(conn, config, relations)

      ["rpc", segment] ->
        fn_name = routine_name(segment)

        with {:ok, schema, content_profile} <- resolve_profile(conn, config),
             {:ok, conn} <- maybe_auth(conn, config, schema) do
          conn
          |> maybe_content_profile(content_profile)
          |> assign(:bier_target, {schema, fn_name})
          |> Bier.Rpc.dispatch(config, schema, fn_name)
        end

      _ ->
        # The SSE events endpoint reserves its (configurable) segment while
        # either events_channels or events_publication is configured;
        # otherwise the segment resolves as a relation exactly as before.
        if Bier.Events.handles?(conn, config) do
          Bier.Events.handle(conn, config)
        else
          dispatch_relation(conn, config, relations)
        end
    end
  end

  # Resolve the per-request auth context (JWT verify + role + request GUCs) when
  # auth is configured for the instance. Stashes the context in
  # `conn.assigns.bier_auth` so the execution layer (reads/mutations/rpc) runs
  # its query inside a `SET LOCAL ROLE` + request.* GUC transaction. A JWT
  # verification failure short-circuits with the PostgREST error envelope.
  #
  # `schema` is the request's resolved profile schema; it rides on the context
  # because the transaction's `search_path` leads with it (`Bier.Auth`, #105).
  # Callers with no relation target (the SSE events endpoint) pass nil.
  @doc false
  def maybe_auth(conn, config, schema \\ nil) do
    if Bier.Auth.applicable?(config) do
      case Bier.ServerTiming.measure(:jwt, fn -> Bier.Auth.resolve(conn, config) end) do
        {:ok, context} -> {:ok, assign(conn, :bier_auth, Map.put(context, :schema, schema))}
        {:error, _} = err -> err
      end
    else
      {:ok, conn}
    end
  end

  # ---- root (`/`) ----------------------------------------------------------

  # The root path serves the OpenAPI document for `application/openapi+json` /
  # `application/json` / `*/*`. When auth is configured the root authenticates
  # the request (resolving the role from a bearer token, else the anon role) so
  # the generated document is filtered by that role's privileges; when auth is
  # not configured the full document is served unfiltered (role = nil). A token
  # present with no jwt-secret configured yields a 500 (PGRST300, the single line
  # logged at log-level=error, case 1764); an invalid token with a secret yields
  # a 401.
  defp dispatch_root(conn, config) do
    if conn.method in ["GET", "HEAD"] do
      with :ok <- root_query_encoding(conn, config), do: render_root(conn, config)
    else
      {:error, :method_not_allowed}
    end
  end

  # The root parses its query string like every other action, so an undecodable
  # one is the same PGRSTX00 (see `Bier.QueryString`). Upstream authenticates
  # before it parses; the root only authenticates while building the document,
  # so a request that is about to fail here is authenticated first and a
  # rejected token still outranks the decode failure.
  defp root_query_encoding(conn, config) do
    with {:error, _} = undecodable <- Bier.QueryString.validate(conn.query_string),
         {:ok, _context} <- root_doc_auth(conn, config) do
      undecodable
    end
  end

  # The root resource produces `[openapi, json, */*]` and ANY non-empty
  # intersection with the Accept list resolves it (`inspectPlan`, Plan.hs#L247-250):
  # the requested type is only a gate — a non-intersecting Accept (text/csv) is
  # the 406 of case 1653. The negotiated type is then DISCARDED for the
  # generated document, whose response hard-codes `toContentType MTOpenAPI`
  # (Response.hs#L208), so `Accept: application/json` still answers
  # `application/openapi+json; charset=utf-8` (case 1651). db-root-spec is the
  # exception: it makes the root a ResourceRoutine (ApiRequest.hs#L119-124), so
  # the function's value is served under the ordinary negotiated type (case 1682).
  defp render_root(conn, config) do
    case Negotiation.resolve(conn, [:openapi, :json]) do
      {:ok, media} ->
        cond do
          # openapi-mode = disabled: the root metadata endpoint is off (PGRST126).
          config.openapi_mode == "disabled" ->
            {:error, :openapi_disabled}

          # db-root-spec: serve the named DB function's JSON verbatim.
          config.db_root_spec ->
            conn
            |> put_resp_header("content-type", MediaType.content_type(media))
            |> root_spec_body(config)

          true ->
            conn
            |> put_resp_header(
              "content-type",
              MediaType.content_type(MediaType.for_symbol(:openapi))
            )
            |> generated_root_doc(config)
        end

      {:error, _} = err ->
        err
    end
  end

  defp generated_root_doc(conn, config) do
    with {:ok, context} <- root_doc_auth(conn, config),
         {:ok, role} <- root_doc_role(context, config) do
      doc = build_openapi_document(config, role)
      root_doc_body(conn, Bier.json_library().encode!(doc))
    end
  rescue
    # The privileges lookup behind `follow-privileges` names the request's role
    # to PostgreSQL, which raises for one that does not exist (a typo in
    # `db_anon_role`, a signed token naming an unknown role). That is the
    # request's error, with an envelope, like any other the database reports.
    # So is a pool with no connection to give for that lookup (PGRST001).
    error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # The request's auth context when auth is configured (a JWT verification
  # failure short-circuits with the error envelope); `nil` otherwise.
  defp root_doc_auth(conn, config) do
    if Bier.Auth.applicable?(config),
      do: Bier.Auth.resolve(conn, config),
      else: {:ok, nil}
  end

  # The role the document is filtered by. With no auth there is none, and
  # `nil` yields the full document.
  #
  # With a `db-pre-request` hook, the document is built the way every other
  # answer is: after the hook has run in the request's context (`mainTx` runs
  # `mqPreReq` for every `Db` plan, the root's `InspectPlan` included). So a
  # request the hook refuses gets the hook's error, not a description of the
  # API, and the role is whatever the hook left — it may switch it
  # (`SET LOCAL ROLE`), and upstream reads the accessible tables as that role.
  # The hook used not to run here at all (#183). Without one there is nothing
  # to run, and the token's role is the request's.
  defp root_doc_role(nil, _config), do: {:ok, nil}
  defp root_doc_role(context, %{db_pre_request: nil}), do: {:ok, context.role}

  #
  # The transaction's `search_path` leads with the schema the document
  # describes, as it does for every other action (`maybe_auth/3`): a hook named
  # without its schema, or one reading that schema's tables unqualified, is the
  # same hook here as on `GET /<relation>`.
  defp root_doc_role(context, config) do
    context = Map.put(context, :schema, hd(config.db_schemas))

    result =
      Bier.ServerTiming.measure(:transaction, fn ->
        QueryExecutor.query_in_context(
          Registry.via(config.name, Postgrex),
          "SELECT current_user::text",
          [],
          {context, config}
        )
      end)

    with {:ok, %Postgrex.Result{rows: [[role]]}} <- result, do: {:ok, role}
  end

  # GET / returns the body with its byte length; HEAD / returns no body and no
  # Content-Length (mirroring PostgREST OpenApiSpec.hs:22-29).
  defp root_doc_body(%{method: "HEAD"} = conn, _body), do: send_resp(conn, 200, "")

  defp root_doc_body(conn, body) do
    conn
    |> put_resp_header("content-length", Integer.to_string(byte_size(body)))
    |> send_resp(200, body)
  end

  # db-root-spec: `GET /` invokes `<default-schema>.<root-spec>()` and returns its
  # JSON body instead of the generated document (PostgREST ApiRequest.hs:120-122).
  #
  # It makes the root an ordinary routine call (a `ResourceRoutine` upstream), so
  # it is authenticated and run like one: the request's JWT is verified, and the
  # function executes inside the request's context — as the request's role,
  # after `db-pre-request` — not as the pool's connecting role. HEAD runs it too
  # and drops the body, so both methods are refused alike.
  defp root_spec_body(conn, config) do
    [schema | _] = config.db_schemas

    fun =
      "#{Bier.QueryExecutor.quote_ident(schema)}.#{Bier.QueryExecutor.quote_ident(config.db_root_spec)}"

    with {:ok, conn} <- maybe_auth(conn, config, schema) do
      Bier.ServerTiming.measure(:transaction, fn ->
        Bier.QueryExecutor.query_in_context(
          Registry.via(config.name, Postgrex),
          # A NULL result is the JSON `null`, as it is for any call.
          "SELECT coalesce((#{fun}())::text, 'null')",
          [],
          auth_setup(conn, config),
          # A call on GET/HEAD is read-only whether or not auth is configured;
          # left to the default, an instance without auth runs it as an
          # autocommitted statement and the routine may write.
          tx: :read_only
        )
      end)
      |> case do
        {:ok, %Postgrex.Result{rows: [[body]]}} -> root_doc_body(conn, body)
        {:error, _} = err -> err
      end
    end
  end

  # Builds the Swagger 2.0 document for the instance's default exposed schema,
  # honoring openapi-mode (follow-privileges filters by the request role's
  # privileges; ignore-privileges includes everything). Relations, functions,
  # and the schema comment come from the Bier.SchemaCache snapshot —
  # the same cache the request pipeline routes against — so the document never
  # advertises a relation the instance cannot serve. Only the per-role
  # privileges lookup depends on the request, and it is served from
  # Bier.PrivilegesCache (keyed by role + snapshot generation); the catalog is
  # queried once per role per schema-cache load. config.openapi_version toggles
  # the wire format: "2.0" (default) returns this Swagger document as-is; "3.0"
  # translates it through Bier.OpenAPI.V3.convert/1 before it is encoded.
  defp build_openapi_document(config, role) do
    schema = hd(config.db_schemas)
    cache = Bier.SchemaCache.get(config.name)

    relations =
      cache.relations
      |> Map.values()
      |> Enum.filter(&(&1.schema == schema))

    functions = Map.filter(cache.functions, fn {{s, _name}, _overloads} -> s == schema end)

    {relations, functions} =
      filter_by_mode(config, role, schema, relations, functions, cache.generation)

    doc =
      Bier.OpenAPI.build(%{
        relations: relations,
        functions: function_inputs(functions),
        schema_comment: cache.schema_comment,
        security_active?: config.openapi_security_active,
        proxy_uri: config.openapi_server_proxy_uri,
        server_scheme: config.router[:scheme],
        server_host: config.server_host,
        server_port: config.router[:port],
        docs_version: Bier.postgrest_docs_version()
      })

    # openapi_version: "3.0" serves an OpenAPI 3.0.3 translation of the same
    # content; "2.0" (default) stays the PostgREST-parity Swagger wire format.
    case config.openapi_version do
      "3.0" -> V3.convert(doc)
      _ -> doc
    end
  end

  defp filter_by_mode(config, role, schema, relations, functions, generation) do
    case config.openapi_mode do
      "ignore-privileges" ->
        {relations, functions}

      _follow_privileges when is_nil(role) ->
        {relations, functions}

      _follow_privileges ->
        pg = Registry.via(config.name, Postgrex)

        # Cached per {role, schema-cache generation}: a reload invalidates,
        # so the document tracks DDL/grant changes exactly as fast as the
        # rest of the snapshot does (issue #53 item 4).
        privs =
          Bier.PrivilegesCache.fetch(config.name, role, generation, fn ->
            Bier.Introspection.privileges(pg, [schema], role)
          end)

        rels =
          for r <- relations,
              %{select?: true} = grants <- [privs.relations[{r.schema, r.name}]] do
            %{r | methods: granted_methods(r, grants)}
          end

        fns =
          functions
          |> Enum.filter(fn {{s, n}, _overloads} ->
            match?(%{execute?: true}, privs.functions[{s, n}])
          end)
          |> Map.new()

        {rels, fns}
    end
  end

  # follow-privileges trims a table's advertised write methods to what the
  # role is granted (PostgREST OpenApiSpec). Views stay GET-only (kind default).
  defp granted_methods(%{kind: :table}, grants) do
    [:get] ++
      for {method, granted?} <- [
            post: grants.insert?,
            patch: grants.update?,
            delete: grants.delete?
          ],
          granted?,
          do: method
  end

  defp granted_methods(_view, _grants), do: nil

  # Flatten the introspection functions map (keyed by {schema,name} => [overloads])
  # into the builder's function-input list.
  defp function_inputs(functions) do
    functions
    |> Enum.flat_map(fn {_key, overloads} -> overloads end)
    |> Enum.map(fn ov ->
      %{name: ov.name, comment: ov.comment, volatility: ov.volatility, in_params: ov.args}
    end)
  end

  # ---- OPTIONS (the three "info" plans) -------------------------------------

  # PostgREST answers OPTIONS from a no-DB *info* plan whose only payload is the
  # `Allow` header: 200, empty body, `Content-Length: 0`, no `Content-Type`
  # (`Response.hs` `respondInfo`). Which plan runs is decided by the resource the
  # path resolves to — relation, routine, or the root schema — exactly as
  # `ApiRequest.getAction` does, so each shape gets its own `Allow` value and its
  # own not-found behavior.

  # A relation advertises the full mutating set (`ActRelationInfo`); an unknown
  # relation is a schema-cache miss, i.e. a 404 — the grammar accepts any single
  # segment, the lookup is what fails (`Response.hs` `RelInfoPlan`).
  @writeable_allow "OPTIONS,GET,HEAD,POST,PUT,PATCH,DELETE"

  # The root serves metadata only, so no mutating method is advertised
  # (`Response.hs` `SchemaInfoPlan`).
  @schema_info_allow "OPTIONS,GET,HEAD"

  # A routine's `Allow` is chosen purely by its volatility: a VOLATILE function
  # may only be invoked with POST, anything else is also reachable with GET/HEAD
  # (`Response.hs` `RoutineInfoPlan`).
  @volatile_routine_allow "OPTIONS,POST"
  @stable_routine_allow "OPTIONS,GET,HEAD,POST"

  defp dispatch_relation_info(conn, config, relations) do
    with {:ok, schema, _profile} <- resolve_profile(conn, config),
         :ok <- relation_query_encoding(conn),
         {:ok, _relation} <- resolve_relation(conn, schema, relations) do
      respond_info(conn, @writeable_allow)
    end
  end

  # `getResource` maps the empty path to the root routine when `db-root-spec`
  # names one, and to the schema resource otherwise; OPTIONS follows that split.
  defp dispatch_schema_info(conn, config) do
    case config.db_root_spec do
      nil ->
        with :ok <- Bier.QueryString.validate(conn.query_string),
             do: respond_info(conn, @schema_info_allow)

      fn_name ->
        dispatch_routine_info(conn, config, fn_name)
    end
  end

  defp dispatch_routine_info(conn, config, fn_name) do
    with {:ok, schema, _profile} <- resolve_profile(conn, config),
         {:ok, routine} <- Bier.Rpc.resolve_routine(conn, config, schema, fn_name) do
      respond_info(conn, routine_allow(routine))
    end
  end

  defp routine_allow(%{volatility: :volatile}), do: @volatile_routine_allow
  defp routine_allow(_routine), do: @stable_routine_allow

  defp respond_info(conn, allow) do
    conn
    |> put_resp_header("allow", allow)
    |> put_resp_header("content-length", "0")
    |> send_resp(200, "")
  end

  defp dispatch_relation(conn, config, relations) do
    with {:ok, schema, content_profile} <- resolve_profile(conn, config),
         {:ok, conn} <- maybe_auth(conn, config, schema),
         :ok <- relation_query_encoding(conn),
         :ok <- strict_preferences(conn, config),
         conn = maybe_content_profile(conn, content_profile),
         :ok <- reject_openapi_media(conn),
         {:ok, relation} <- resolve_relation(conn, schema, relations) do
      # Tag the resolved target so the observability span (`:bier_target`) can
      # report schema/relation on `[:bier, :request, :stop]`.
      conn = assign(conn, :bier_target, {relation.schema, relation.name})
      handle(conn.method, conn, config, relation)
    end
  end

  # The query string is decoded where upstream's `QueryParams.parse` sits in
  # `ApiRequest.userApiRequest`: once the path, schema and method have resolved
  # to an action, before the plan stage looks the relation up — so an
  # undecodable query string on an unknown relation is the PGRSTX00, not a 404
  # (see `Bier.QueryString`). `getResource` and `getAction` run first upstream,
  # so a path that is not a single segment (PGRST125) or a method no relation
  # action exists for (PGRST117) is left for the checks below to reject.
  @relation_methods ~w(GET HEAD POST PATCH PUT DELETE OPTIONS)

  defp relation_query_encoding(%Plug.Conn{path_info: [_segment], method: method} = conn)
       when method in @relation_methods,
       do: Bier.QueryString.validate(conn.query_string)

  defp relation_query_encoding(_conn), do: :ok

  # The `handling=strict` guard (`Bier.Preferences.validate/1`) for a relation
  # read or write. Since v16.5 upstream raises PGRST122 while the request is
  # parsed (`ApiRequest.userApiRequest`), not while it is planned, which fixes
  # its place on both sides:
  #
  #   * it runs BEFORE everything the plan stage decides — the relation lookup
  #     and media negotiation — so a strict request with an invalid preference
  #     against an unknown relation is the 400, not a 404 (cases 1585/1587);
  #   * it runs AFTER the rest of the request parse: `QueryParams.parse`
  #     (PGRST100), `getRanges` (PGRST103, PGRST114) and `getPayload` (PGRST102)
  #     all precede it, so each of those errors outranks it (case 1588).
  #
  # The request is only parsed here when the guard is about to reject it — the
  # one situation where the order of the two errors is observable; every other
  # request parses once, in its handler, as before. Like the query-string
  # decode above, it applies once `getResource`/`getAction` would have resolved
  # a relation action: OPTIONS (an info action, which applies no preferences —
  # case 1590) never reaches `dispatch_relation/3`, and a multi-segment path or
  # an unsupported method is left for the checks below to reject.
  @relation_db_methods ~w(GET HEAD POST PATCH PUT DELETE)

  defp strict_preferences(%Plug.Conn{path_info: [_segment], method: method} = conn, config)
       when method in @relation_db_methods do
    with {:error, {:invalid_prefs, _details}} = invalid <- Bier.Preferences.validate(conn),
         {:ok, plan} <- QueryParser.parse_request(conn.query_string),
         {:ok, plan} <- Pagination.apply_window(plan, conn, config.db_max_rows),
         :ok <- Mutation.validate_request(conn, plan) do
      invalid
    end
  end

  defp strict_preferences(_conn, _config), do: :ok

  # The `application/openapi+json` producer is only available at the root path
  # (the OpenAPI document). PostgREST answers 406 for an openapi Accept on any
  # non-root path, regardless of whether the relation exists (OpenApiSpec.hs:31).
  # This is checked before relation resolution so an openapi request to a missing
  # relation is 406 (not 404). A request that also offers an acceptable producer
  # (e.g. `*/*` or `application/json`) ahead of openapi is honored normally.
  defp reject_openapi_media(conn) do
    accepts =
      conn
      |> Negotiation.accept()
      |> MediaType.parse_accept()

    if openapi_unacceptable?(accepts) do
      {:error, {:not_acceptable, Negotiation.accept(conn) || "*/*"}}
    else
      :ok
    end
  end

  # True when openapi is requested and no preceding entry is a generally-available
  # relation producer (`:json`, `:csv`, …) or a wildcard. Client order wins, so an
  # acceptable producer listed before openapi makes the request acceptable.
  defp openapi_unacceptable?(accepts) do
    Enum.reduce_while(accepts, false, fn mt, _ ->
      cond do
        mt.symbol == :openapi ->
          {:halt, true}

        mt.symbol in [:any, :json, :csv, :geojson, :octet, :text, :tsv, :singular, :array_strip] ->
          {:halt, false}

        true ->
          {:cont, false}
      end
    end)
  end

  # Echo the resolved schema in Content-Profile when a profile schema applies.
  # Set early so every downstream render (read/mutation/rpc) carries it.
  defp maybe_content_profile(conn, nil), do: conn

  defp maybe_content_profile(conn, profile),
    do: put_resp_header(conn, "content-profile", profile)

  # Content-Location is the canonical request URL: the path plus the query
  # parameters re-emitted in alphabetical (key) order. With no params the path is
  # emitted alone (no trailing `?`). PostgREST renders this on table GET reads
  # (QuerySpec L1234-1246).
  #
  # The query is upstream's `qsCanonical` (`QueryParams.hs`):
  # `HTTP.urlEncodeVars` over the DECODED pairs, sorted by key. So every byte
  # but an ASCII letter, a digit or `-_.~` is percent-encoded again, a key that
  # repeats lists its values under one name (`id=gt.1,lt.5`), and a key with no
  # value still gets its `=`. Emitting the decoded values as they were put a
  # `%0A` from a filter value into the header as a raw line feed, which Plug
  # refuses, so any such request was a 500 before it reached the database.
  # (Upstream encodes a non-ASCII byte as if it were a Latin-1 character; this
  # encodes the UTF-8 bytes as they are.)
  defp put_content_location(conn) do
    location =
      case canonical_query(conn.query_string) do
        "" -> conn.request_path
        qs -> conn.request_path <> "?" <> qs
      end

    put_resp_header(conn, "content-location", location)
  end

  defp canonical_query(""), do: ""

  defp canonical_query(query_string) do
    query_string
    |> URI.query_decoder()
    |> Enum.sort_by(fn {k, _v} -> k end)
    |> Enum.chunk_by(fn {k, _v} -> k end)
    |> Enum.map_join("&", fn [{k, _v} | _] = same_key ->
      url_encode(k) <> "=" <> Enum.map_join(same_key, ",", fn {_k, v} -> url_encode(v) end)
    end)
  end

  defp url_encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  # ---- handlers (relations) ------------------------------------------------

  defp handle(method, conn, config, relation) when method in ["GET", "HEAD"] do
    conn = put_content_location(conn)

    case Bier.CustomMedia.maybe_relation(conn, config, relation) do
      :no_handler ->
        with {:ok, media} <- Negotiation.resolve(conn, read_producers(config)) do
          handle_get(conn, config, relation, media)
        end

      result ->
        result
    end
  end

  defp handle(method, conn, config, relation) when method in ["POST", "PATCH", "PUT", "DELETE"] do
    with {:ok, media} <- Negotiation.resolve(conn, read_producers(config)) do
      Mutation.handle(conn, config, relation, media)
    end
  end

  defp handle(_method, _conn, _config, _relation), do: {:error, :method_not_allowed}

  defp handle_get(conn, config, relation, %MediaType{symbol: :plan} = media) do
    pool = Bier.Registry.via(config.name, Postgrex)

    with {:ok, plan} <- parse(conn, config) do
      conn
      |> Warning.record(plan)
      |> Plan.explain(pool, relation, plan, media, auth_setup(conn, config))
    end
  end

  defp handle_get(conn, config, relation, media) do
    pool = Bier.Registry.via(config.name, Postgrex)
    relations = Bier.SchemaCache.relations(config.name)
    count_mode = Pagination.count_mode(conn)
    config = effective_config(config, relation)

    with {:ok, prefs} <- Bier.Preferences.parse_read(conn),
         {:ok, plan} <- parse(conn, config),
         conn = Warning.record(conn, plan),
         {:ok, %{body: body, count: count} = read} <-
           Bier.Cancellation.run(conn, config, fn ->
             QueryExecutor.run(pool, relation, plan, relations,
               count_mode: count_mode,
               max_rows: config.db_max_rows,
               timezone: prefs.timezone,
               auth: auth_setup(conn, config),
               format: MediaType.executor_format(media),
               statement_cache: config.db_prepared_statements
             )
           end) do
      conn
      |> Bier.Preferences.put_applied(prefs.applied)
      |> Response.render(body, count, plan, count_mode, media,
        columns: csv_columns(plan, relation),
        rows: read[:rows],
        guc: read[:guc]
      )
    end
  end

  # The auth-context tuple `{context, config}` threaded into the execution layer,
  # or nil when the request schema does not require role-switching/GUCs.
  @doc false
  def auth_setup(conn, config) do
    case conn.assigns[:bier_auth] do
      nil -> nil
      context -> {context, config}
    end
  end

  # ---- target resolution ---------------------------------------------------

  # Area labels the conformance harness turns into a profile header but which are
  # NOT themselves a selectable multi-schema; they alias the default profile
  # schema (`db_profile_default`). `headers`/`multi` carry the MultipleSchemaSpec
  # cases whose default schema is v1.
  #
  # They are the harness's vocabulary, so they mean something only where that
  # routing is switched on — `db_profile_default`, a Bier-only option the
  # conformance instance sets. Everywhere else `Accept-Profile: multi` is what
  # it is upstream, a schema that is not exposed: 406 PGRST106, not a quiet
  # read of the default schema (#180).
  @profile_aliases ~w(headers multi)

  defp profile_alias?(profile, %{db_profile_default: default}) when is_binary(default),
    do: profile in @profile_aliases

  defp profile_alias?(_profile, _config), do: false

  # Resolve the target schema for relation/RPC lookup AND the schema name to echo
  # in `Content-Profile`. Returns `{:ok, schema, content_profile}` where
  # `content_profile` is nil when no profile should be echoed.
  @doc false
  def resolve_profile(conn, config) do
    [default | _] = config.db_schemas

    profile = request_profile(conn)
    aliases = config.db_schema_aliases || %{}

    cond do
      # A configured profile-label alias (e.g. `unicode` -> `تست`): resolve to the
      # mapped real schema. No Content-Profile is echoed (these cases don't
      # assert one and the schema name is exotic).
      is_binary(profile) and Map.has_key?(aliases, profile) ->
        {:ok, Map.fetch!(aliases, profile), nil}

      # No explicit profile, or an area-label alias: resolve in the default
      # schema. When a multi-schema default is configured (db_profile_default),
      # relations live in that area's own schema (e.g. `headers`) but the echoed
      # Content-Profile names the logical default (e.g. `v1`). Without that
      # model, PostgREST's rule applies: the resolved schema is echoed whenever
      # more than one schema is exposed (live-verified against 14.12).
      is_nil(profile) or profile_alias?(profile, config) ->
        schema = default_profile_schema(profile, config, default)
        {:ok, schema, config.db_profile_default || multi_schema_profile(schema, config)}

      # An explicit, exposed schema: resolve there and echo it verbatim.
      profile in config.db_schemas ->
        {:ok, profile, content_profile_for(profile, config)}

      true ->
        {:error, {:invalid_schema, profile, exposed_profiles(config)}}
    end
  end

  # An alias label that is itself an exposed schema (e.g. `headers`, whose
  # mirror schema physically holds the relations) resolves to that schema.
  # A pure label like `multi` is not a real schema — its data lives in the
  # default profile schema (e.g. `v1`), so resolve there.
  defp default_profile_schema(nil, _config, default), do: default

  defp default_profile_schema(profile, config, default) do
    if profile in config.db_schemas, do: profile, else: config.db_profile_default || default
  end

  defp request_profile(conn) do
    case conn.method do
      m when m in ["GET", "HEAD"] ->
        header(conn, "accept-profile")

      _ ->
        # Writes target the Content-Profile schema; fall back to Accept-Profile
        # so a write whose response schema is pinned (the conformance harness
        # sends only Accept-Profile) still resolves to that schema.
        header(conn, "content-profile") || header(conn, "accept-profile")
    end
  end

  # Echo Content-Profile for an explicit profile. When multi-schema profile
  # routing is configured (the MultipleSchemaSpec cases), only the configured
  # profile schemas are echoed — the conformance harness exposes every area
  # schema on one instance, but most areas' frozen cases were captured from
  # single-schema PostgREST configs that emit no Content-Profile. Without that
  # model, PostgREST's rule applies: the resolved schema is echoed whenever
  # more than one schema is exposed (live-verified against 14.12).
  defp content_profile_for(profile, %{db_profile_schemas: schemas}) when is_list(schemas) do
    if profile in schemas, do: profile, else: nil
  end

  defp content_profile_for(profile, config), do: multi_schema_profile(profile, config)

  # PostgREST omits Content-Profile when a single schema is exposed and echoes
  # the resolved schema when more than one is.
  defp multi_schema_profile(schema, %{db_schemas: [_, _ | _]}), do: schema
  defp multi_schema_profile(_schema, _config), do: nil

  defp exposed_profiles(%{db_profile_schemas: schemas}) when is_list(schemas), do: schemas
  defp exposed_profiles(_config), do: nil

  # PGRST205 qualifies the missing table with the request's active schema
  # (`Error.hs#L255` builds `qi <> "." <> relName` from the resolved profile),
  # even when that schema is an area mirror over `test` — upstream's specs show
  # `test.` only because their sole exposed schema is named `test`. Cases
  # 1360/1368/1373 pin this (spec >= v16.0.0-suite.3).
  defp resolve_relation(conn, schema, relations) do
    case conn.path_info do
      [segment] ->
        relation = decode_segment(segment)

        case Map.fetch(relations, {schema, relation}) do
          {:ok, rel} ->
            {:ok, rel}

          :error ->
            {:error,
             {:unknown_relation, schema, relation, table_hint(schema, relation, relations)}}
        end

      _ ->
        {:error, :invalid_path}
    end
  end

  # PGRST205's `hint` is a fuzzy suggestion, not a constant: `tableNotFoundHint`
  # (Error.hs#L286 -> #L386) looks the requested name up in the FuzzySet built
  # from the schema's relations and renders "Perhaps you meant the table
  # '<schema>.<match>'" only when the best match clears `getFuzzyHint`'s
  # `minScore` of 0.75 (Error.hs#L400). `details` stays null either way.
  @table_hint_min_score 0.75

  defp table_hint(schema, relation, relations) do
    candidates = for {{^schema, name}, _rel} <- relations, do: name

    case Bier.Fuzzy.best_match(relation, candidates, @table_hint_min_score) do
      nil -> nil
      match -> "Perhaps you meant the table '#{schema}.#{match}'"
    end
  end

  # ---- query plan ----------------------------------------------------------

  @doc false
  def parse(conn, config) do
    Bier.ServerTiming.measure(:parse, fn ->
      with {:ok, plan} <- QueryParser.parse_request(conn.query_string),
           {:ok, plan} <- Pagination.apply_window(plan, conn, config.db_max_rows),
           {:ok, plan} <- Bier.Embed.validate_aggregates(plan, config.db_aggregates_enabled) do
        Bier.Embed.resolve_target_names(plan, config.url_use_legacy_target_names)
      end
    end)
  end

  # Resolve the effective config for a relation read. PostgREST has a single
  # `db-max-rows`, but the conformance suite's `config` area needs a per-schema
  # cap (db-max-rows=2 only for the `config` schema) on the shared instance, so
  # a per-schema override replaces the global value when the resolved schema
  # matches `db_max_rows_by_schema`.
  defp effective_config(config, %{schema: schema}) do
    case Map.fetch(config.db_max_rows_by_schema || %{}, schema) do
      {:ok, max} -> %{config | db_max_rows: max}
      :error -> config
    end
  end

  defp effective_config(config, _relation), do: config

  # The available producers for a relation/RPC result set. Plan is gated on
  # db-plan-enabled. octet-stream and geo+json are not generally available
  # (they require specific handlers) and are negotiated only where supported.
  @doc false
  def relation_producers(config) do
    base = [:json, :csv, :singular, :array_strip]
    if config.db_plan_enabled, do: base ++ [:plan], else: base
  end

  # Relation reads (and, since #63, mutations) additionally offer
  # `application/geo+json` when the postgis extension is installed (its
  # rendering needs ST_AsGeoJSON). The producer is offered regardless of the
  # relation's columns; a relation without a geometry column fails at
  # execution with 22023 "geometry column is missing" (case 1618), mirroring
  # PostgREST.
  @doc false
  def read_producers(config) do
    producers = relation_producers(config)

    if Bier.SchemaCache.postgis?(config.name),
      do: producers ++ [:geojson],
      else: producers
  end

  # CSV column order: the names the select list gives its output, in order, or
  # `nil` when they cannot be told from the request alone — then `Bier.Render`
  # takes them from the rows themselves, in the order PostgreSQL gave them.
  #
  # Each node is named the way the query names it (`Bier.Embed.build_node/7`):
  # `*` is the relation's columns wherever it stands, a field its alias or else
  # its JSON path's last key, an aggregate its alias or else its function, an
  # embed its alias or else the name it was asked by. Only a spread is unknown
  # here: its columns are its target's.
  #
  # This used to keep plain fields alone, and to run an alias through the JSON
  # path naming. A list that leaves out a column of the rows drops it from the
  # CSV, and one that misnames a column prints it empty: `select=*,x` lost the
  # `*` columns, `x:data->>k` and `amount.sum()` printed empty cells under the
  # wrong header, and an embed beside a plain field was not there (#180).
  @doc false
  def csv_columns(plan, relation) do
    Enum.reduce_while(plan.select, [], fn node, names ->
      case output_names(node, relation) do
        :unknown -> {:halt, nil}
        more -> {:cont, names ++ more}
      end
    end)
  end

  defp output_names(:star, relation), do: Enum.map(relation.columns, & &1.name)
  defp output_names(%{kind: :star}, relation), do: Enum.map(relation.columns, & &1.name)

  defp output_names(%{kind: :field} = field, _relation),
    do: [field.alias || QueryExecutor.json_output_name(field.column, field.json_path)]

  defp output_names(%{kind: :agg} = agg, _relation), do: [agg.alias || agg.fun]
  defp output_names(%{kind: :embed, spread: true}, _relation), do: :unknown
  defp output_names(%{kind: :embed, empty: true}, _relation), do: []
  defp output_names(%{kind: :embed} = embed, _relation), do: [embed.alias || embed.target]
  defp output_names(_other, _relation), do: :unknown

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] -> value
      [] -> nil
    end
  end

  # Percent-decode a path segment (PostgREST decodes the relation/RPC name from
  # the URL path, so e.g. `%D9%85...` resolves to the unicode relation موارد).
  # The adapter does not decode `conn.path_info`, so do it here. Decoding is a
  # no-op for unencoded ASCII names.
  defp decode_segment(segment), do: URI.decode(segment)

  # A routine's name is percent-decoded like a relation's, so `/rpc/odd%20name`
  # reaches a function called `odd name`. A segment that does not decode to
  # valid UTF-8 cannot name anything; it is kept as sent, so the not-found
  # answer quotes what the client wrote.
  defp routine_name(segment) do
    decoded = decode_segment(segment)
    if String.valid?(decoded), do: decoded, else: segment
  end
end
