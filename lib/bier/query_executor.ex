defmodule Bier.QueryExecutor do
  @moduledoc """
  Turns a parsed request plan (`Bier.QueryParser.parse_request/1`) plus a target
  relation into ONE parameterized SQL statement that returns the result set as
  JSON text, then executes it through the per-instance Postgrex pool.

  The shape mirrors PostgREST:

      SELECT coalesce(json_agg(_postgrest_t), '[]')::text AS body,
             count(*) OVER() AS full_count,
             nullif(current_setting('response.headers', true), '') AS response_headers,
             nullif(current_setting('response.status', true), '') AS response_status
      FROM ( SELECT <select-list> FROM <schema>.<relation>
             WHERE <filters> ORDER BY <order> LIMIT <l> OFFSET <o> ) _postgrest_t;

  The window count (`count(*) OVER()`) is emitted only for `Prefer: count=exact|estimated`,
  avoiding a WindowAgg materialization when not needed (`:none` and `:planned` modes).

  The last two columns are the response settings a `db-pre-request` hook or a
  function the read calls may have set (`response_guc_columns/0`), read in the
  same statement as `mainRead` does. Only a relation read carries them: a call
  and a write's representation keep `body` and the count alone.

  A call returning `SETOF <relation>` with `Prefer: count=exact` or
  `count=estimated` is the exception: its
  projection is the CTE `_bier_cols`, the page and `(SELECT count(*) FROM
  _bier_cols)` both read it, and the routine runs once. The count of an empty
  page cannot come from a second statement there, as it does for a relation
  read, because that statement would call the routine again.

  User-supplied values are always passed as bound parameters (`$1`, `$2`, …);
  identifiers (columns) are validated by the parser and quoted here.
  """

  alias Bier.Embed
  alias Bier.Introspection.Relation

  defmodule State do
    @moduledoc false
    # Threads the parameter accumulator + relation through SQL building.
    # `relations` is the full introspection map (for embedding resolution),
    # `alias_name` is the SQL alias of the current relation.
    defstruct params: [],
              count: 0,
              relation: nil,
              relations: %{},
              alias_name: nil,
              embed_seq: 0,
              # Depth of the node currently being built, root = 0. PostgREST
              # bakes it into the alias it gives an embed's LATERAL
              # (`Plan.hs` L541), and that alias is what a dangling spread
              # reference names in its `42703` message (case 11139).
              embed_depth: 0,
              embed_orders: %{},
              embed_limits: %{},
              embed_offsets: %{},
              # `db-max-rows`, as the bound of every embedded resource's window
              # (the top-level one is already in `plan.limit`). Nil when it is
              # not configured, and for the representation a write returns,
              # which upstream leaves unrestricted (`treeRestrictRange`).
              max_rows: nil,
              # The name the top-level FROM source answers to when it carries no
              # alias of ours (`alias_name: nil`): a set-returning function call
              # is implicitly named after the function.
              implicit_alias: nil,
              # When set, the FROM source for the top-level query (e.g. a mutation
              # CTE name) instead of the relation's qualified name.
              from_override: nil,
              # Output aggregation: :json (a JSON array) or :geojson (a GeoJSON
              # FeatureCollection built with ST_AsGeoJSON).
              format: :json,
              # Whether the query must carry the full (pre-LIMIT) row count via
              # `count(*) OVER()`. Only `Prefer: count=exact|estimated` consume
              # it; emitting it unconditionally forces the whole filtered set
              # through a WindowAgg before LIMIT, defeating top-N plans.
              full_count?: true,
              # Where that count is taken, when `full_count?` is on. `:window`
              # is the window above, and a relation read recovers the total of
              # an empty page with a second `count(*)` statement. A call cannot:
              # that statement would run the routine again. `:cte` calls it
              # once, in the CTE `_bier_cols`, and counts over it
              # (`paged_statement/4`).
              count_source: :window,
              # Whether the statement ends in the `response.headers` and
              # `response.status` columns (`response_guc_columns/0`). Only a
              # relation read (`build/5`) sets it: a call reads the settings
              # with `Bier.Guc.read/2` in its transaction, and a write's
              # representation is wrapped by its own statement.
              response_gucs?: false
  end

  @doc """
  Build and run the read query.

  Options:

    * `:count_mode` — `:none` (default) / `:exact` / `:planned` / `:estimated`.
      Controls how the total row count (for `Content-Range`) is computed.
    * `:max_rows` — server `db-max-rows`; used by `:estimated` to decide when to
      fall back to an exact count.
    * `:format` — `:json` (default) or `:geojson` (aggregate the rows into a
      GeoJSON FeatureCollection via `ST_AsGeoJSON`; requires postgis).

  Returns `{:ok, result}` or `{:error, reason}`, `result` being a map of
  `body` (JSON text), `count`, `rows` (`n` or `nil`) and
  `guc` (`%{headers: [{name, value}], status: integer | nil}`).
  `rows` is the number of rows in `body` when the statement itself counted
  them, which it does unless the count window is on (`count=exact|estimated`);
  `nil` leaves it to the caller to find out. `guc` is what the request left in
  `response.headers` / `response.status` (`Bier.Guc.parse/2`), for
  `Bier.Response.render/7`; a value that does not parse is
  `{:error, :bad_response_headers_guc | :bad_response_status_guc}`.
  """
  @spec run(conn :: term(), Relation.t(), map(), map(), keyword()) ::
          {:ok,
           %{
             body: String.t(),
             count: non_neg_integer(),
             rows: non_neg_integer() | nil,
             guc: %{headers: [{String.t(), String.t()}], status: integer() | nil}
           }}
          | {:error, term()}
  def run(conn, %Relation{} = relation, plan, relations \\ %{}, opts \\ []) do
    count_mode = Keyword.get(opts, :count_mode, :none)
    timezone = Keyword.get(opts, :timezone)
    auth = Keyword.get(opts, :auth)
    format = Keyword.get(opts, :format, :json)
    cache? = Keyword.get(opts, :statement_cache, false)

    with {:ok, sql, params} <-
           Bier.ServerTiming.measure(:plan, fn ->
             build(relation, plan, relations, format, count_mode)
           end) do
      Bier.ServerTiming.measure(:transaction, fn ->
        Bier.RequestLog.record(sql)

        # The count queries `resolve_count/8` may add run on `db` too — the
        # same transaction, hence the same role, GUCs and `db-pre-request` as
        # the read they count.
        context = [timezone: timezone, statement_cache: cache?, tx: read_mode(auth)]

        statement_in_context(conn, {sql, params}, auth, context, fn db, result ->
          read_result(db, result, relation, plan, relations, count_mode, opts)
        end)
      end)
    end
  end

  # A read's transaction is read-only (`WrappedReadPlan … SQL.Read`, `Plan.hs`)
  # wherever it has one. Under an auth context it always does, and the mode
  # rides in the preamble at no cost. Without one, a read is a single
  # autocommitted statement, and making it read-only would mean wrapping every
  # read in BEGIN / SET TRANSACTION / COMMIT — three more round trips to
  # protect an instance on which every request already runs as the connecting
  # role. That is left as it is.
  defp read_mode(nil), do: nil
  defp read_mode(_auth), do: :read_only

  # The response settings are parsed before anything else runs: a value that is
  # not a header list or a status fails the read (`PGRST111` / `PGRST112`), and
  # its transaction, read-only, is rolled back.
  defp read_result(
         db,
         %Postgrex.Result{rows: [[body, exact, headers_raw, status_raw]]},
         relation,
         plan,
         rels,
         mode,
         opts
       ) do
    with {:ok, guc} <- Bier.Guc.parse(headers_raw, status_raw),
         {:ok, result} <- resolve_count(db, relation, plan, rels, mode, opts, body, exact || 0) do
      {:ok,
       result
       |> Map.put(:rows, page_rows(mode in [:exact, :estimated], exact || 0))
       |> Map.put(:guc, guc)}
    end
  end

  defp read_result(_db, %Postgrex.Result{rows: []}, _relation, _plan, _rels, _mode, _opts),
    do: {:ok, %{body: "[]", count: 0, rows: 0, guc: %{headers: [], status: nil}}}

  # The statement's second column is `count(*)` over the page unless the count
  # window replaced it with the total (`full_count_col/1`). Handing it on spares
  # `Bier.Response` decoding the whole body just to count its rows (#180).
  # The flag says whether that window is on.
  defp page_rows(false, counted), do: counted
  defp page_rows(true, _total), do: nil

  @doc """
  Run one statement inside the request's context and return its result.

  `auth` is the `{context, config}` tuple the action controller threads into the
  execution layer, or `nil` when the instance has no auth configured. With it,
  the statement runs in a transaction that
  first applies the role switch, the `request.*` GUCs and `db-pre-request`
  (`Bier.Auth.with_context/4`), and a `42501` under the anon role is re-mapped
  to the 401 envelope. Without it, the statement runs on the pool as the
  connecting role, which is then the only role there is.

  Every statement a request issues goes through this, `run/5`, `run_function/6`
  or the transactions in `Bier.Rpc` and `Bier.Mutation`. A bare
  `Postgrex.query/3` on the pool skips the role switch: under a privileged
  connecting role it reads what the request's role may not, and under an
  unprivileged one it fails requests that role is entitled to (#108).

  The statement is a READ: under an auth context its transaction is read-only.

  Options: `:timezone` (a `Prefer: timezone` value, applied
  transaction-locally) and `:statement_cache`.
  """
  @spec query_in_context(term(), String.t(), [term()], {map(), map()} | nil, keyword()) ::
          {:ok, Postgrex.Result.t()} | {:error, term()}
  def query_in_context(pool, sql, params, auth, opts \\ []) do
    context = Keyword.put_new(opts, :tx, read_mode(auth))

    statement_in_context(pool, {sql, params}, auth, context, fn _db, result ->
      {:ok, result}
    end)
  end

  # Run one statement on a connection that carries the request's context, then
  # hand that same connection and the result to `then` — so whatever `then`
  # runs next (a count query, a check that may still fail the request) is
  # inside the same transaction.
  defp statement_in_context(pool, {sql, params}, auth, context, then) do
    cache? = Keyword.get(context, :statement_cache, false)

    in_request_context(pool, auth, context, fn db ->
      with {:ok, result} <-
             Postgrex.query(db, sql, params, Bier.StatementCache.opts(cache?, sql)) do
        then.(db, result)
      end
    end)
  end

  @doc """
  Call `fun` with a connection that carries the request's context, and return
  what it returns (`{:ok, value}` or `{:error, reason}`).

  `context` says what the request needs of its transaction:

    * `:timezone` — a `Prefer: timezone` value, set transaction-locally;
    * `:tx` — `:read_only`, `:read_write`, or `nil` when the request has no
      need of a transaction for its own sake;
    * `:rollback` — `true` to end the transaction by rolling it back even
      though `fun` succeeded (`db_tx_end: :rollback`): `fun`'s value is still
      returned, and nothing it wrote persists;
    * `:statement_cache` — whether the setup statements may be cached.

  With no auth context and none of those, `fun` gets the pool itself and each
  statement autocommits. Otherwise it gets a transaction that has already
  applied the auth context and the mode. An `{:error, reason}` from `fun` rolls
  the transaction back and is returned unchanged, except that a Postgres error
  under an auth context is mapped the way `Bier.Auth.map_error/2` maps it. So
  anything `fun` checks before returning — a row count against a cap, a result
  that must be singular — still decides whether the request's writes stand.

  Public for `Bier.Rpc`, whose calls need the same transaction.
  """
  @spec in_request_context(term(), {map(), map()} | nil, keyword(), (term() -> term())) ::
          {:ok, term()} | {:error, term()}
  def in_request_context(pool, auth, context, fun) do
    if is_nil(auth) and no_transaction_needed?(context) do
      fun.(pool)
    else
      transact(pool, auth, context, fun)
    end
  end

  defp no_transaction_needed?(context) do
    is_nil(context[:timezone]) and is_nil(context[:tx]) and context[:rollback] != true
  end

  defp transact(pool, auth, context, fun) do
    cache? = Keyword.get(context, :statement_cache, false)

    result =
      checked_out(fn ->
        Postgrex.transaction(pool, fn tx ->
          with :ok <- begin_context(tx, auth, context[:tx]),
               :ok <- set_local_timezone(tx, context[:timezone], cache?),
               {:ok, value} <- fun.(tx) do
            end_transaction(tx, value, context[:rollback] == true)
          else
            {:error, reason} -> Postgrex.rollback(tx, reason)
          end
        end)
      end)

    case {result, auth} do
      {{:error, {:bier_rollback_ok, value}}, _auth} -> {:ok, value}
      {{:error, %Postgrex.Error{} = err}, {context, _config}} -> Bier.Auth.map_error(context, err)
      {other, _auth} -> other
    end
  end

  @doc """
  Run `fun` — a `Postgrex.transaction/3` call — and turn a failed checkout into
  an error value.

  `Postgrex.query/4` RETURNS `{:error, %DBConnection.ConnectionError{}}` when
  the pool has no connection to give, but `Postgrex.transaction/3` RAISES it.
  Once an instance has auth configured every request runs in a transaction, so
  a saturated pool raised in the request process: a bare 500 with no envelope,
  and neither the PGRST001 log line nor the `[:bier, :pool, :checkout_timeout]`
  counter that `Bier.Plugs.FallbackController` owes such a failure.
  """
  @spec checked_out((-> term())) :: term()
  def checked_out(fun) do
    fun.()
  rescue
    error in DBConnection.ConnectionError -> {:error, error}
  end

  # `db_tx_end: :rollback`: the response is already computed, so the
  # transaction is aborted with it in hand (upstream's `optionalRollback`).
  defp end_transaction(tx, value, true), do: Postgrex.rollback(tx, {:bier_rollback_ok, value})
  defp end_transaction(_tx, value, false), do: value

  # The mode and the auth context, in that order: under a context the mode is
  # part of its preamble statement; without one a read-only transaction says so
  # in a statement of its own.
  defp begin_context(tx, nil, :read_only) do
    case Postgrex.query(tx, "SET TRANSACTION READ ONLY", []) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp begin_context(_tx, nil, _mode), do: :ok

  defp begin_context(tx, {context, config}, mode) do
    Bier.Auth.with_context(tx, context, config, fn _tx -> :ok end, read_only: mode == :read_only)
  end

  # `Prefer: timezone=<value>` shifts timestamptz rendering. PostgREST v16.0 no
  # longer screens the value against pg_timezone_names — PostgreSQL is the judge,
  # so a value it rejects (an unknown zone, a leap-seconds offset) must surface
  # as its own SQLSTATE 22023 error rather than raising. `set_config/3` with
  # is_local = true is transaction-scoped like SET LOCAL, but takes the value as
  # a bind parameter — the header value never enters SQL text.
  @doc """
  Apply `Prefer: timezone` to an open transaction. Public so the RPC path
  (`Bier.Rpc`) applies it through the same statement and the same error shape
  rather than duplicating it.
  """
  @spec set_local_timezone(term(), String.t() | nil, boolean()) :: :ok | {:error, term()}
  def set_local_timezone(tx, timezone, cache? \\ false)

  def set_local_timezone(_tx, nil, _cache?), do: :ok

  def set_local_timezone(tx, timezone, cache?) do
    sql = "SELECT set_config('timezone', $1, true)"

    case Postgrex.query(tx, sql, [timezone], Bier.StatementCache.opts(cache?, sql)) do
      {:ok, _result} -> :ok
      {:error, _err} = error -> error
    end
  end

  defp resolve_count(_conn, _rel, _plan, _rels, :none, _opts, body, exact) do
    {:ok, %{body: body, count: exact}}
  end

  # The window query carries `count(*) OVER()`, computed over the full filtered
  # set (window functions run before LIMIT/OFFSET) — so for a non-empty window
  # it already holds the exact total. When the window is empty (e.g. an offset
  # past the last row, or `limit=0`), no rows survive to carry the count and it
  # reads 0 whatever the body looks like (`[]`, or a GeoJSON collection with no
  # features), so we run a dedicated `count(*)` over the unlimited filtered set
  # to recover the real total. `:estimated` falls back to the exact count when
  # the estimate is not used, so it needs the same total.
  defp resolve_count(conn, relation, plan, relations, mode, opts, body, 0)
       when mode in [:exact, :estimated] do
    cache? = Keyword.get(opts, :statement_cache, false)

    case exact_count(conn, relation, plan, relations, cache?) do
      {:ok, total} when mode == :exact -> {:ok, %{body: body, count: total}}
      {:ok, total} -> estimated_count(conn, relation, plan, relations, opts, body, total)
      {:error, _} = err -> err
    end
  end

  defp resolve_count(_conn, _rel, _plan, _rels, :exact, _opts, body, exact) do
    {:ok, %{body: body, count: exact}}
  end

  defp resolve_count(conn, relation, plan, relations, :planned, _opts, body, _exact) do
    case planned_count(conn, relation, plan, relations) do
      {:ok, est} -> {:ok, %{body: body, count: est}}
      {:error, _} = err -> err
    end
  end

  defp resolve_count(conn, relation, plan, relations, :estimated, opts, body, exact) do
    estimated_count(conn, relation, plan, relations, opts, body, exact)
  end

  defp estimated_count(conn, relation, plan, relations, opts, body, exact) do
    max_rows = Keyword.get(opts, :max_rows)

    case planned_count(conn, relation, plan, relations) do
      {:ok, est} ->
        # PostgREST returns the planner estimate only when it exceeds max-rows;
        # otherwise it returns the exact count. With no max-rows configured the
        # estimate is small enough that exact and estimate coincide for the
        # conformance fixtures, so prefer exact for determinism.
        count =
          if is_integer(max_rows) and est > max_rows, do: est, else: exact

        {:ok, %{body: body, count: count}}

      {:error, _} = err ->
        err
    end
  end

  # Exact `count(*)` over the filtered query (no limit/offset/order).
  defp exact_count(conn, relation, plan, relations, cache?) do
    {:ok, inner_sql, params} = build_count_query(relation, plan, relations)
    count_sql = "SELECT count(*) FROM (#{inner_sql}) _bier_count"
    Bier.RequestLog.record(count_sql)

    case Postgrex.query(conn, count_sql, params, Bier.StatementCache.opts(cache?, count_sql)) do
      {:ok, %Postgrex.Result{rows: [[n]]}} -> {:ok, n || 0}
      {:error, _} = err -> err
    end
  end

  # Planner row estimate for the filtered query, ignoring limit/offset (mirrors
  # PostgREST's planned/estimated count which counts the unlimited query).
  defp planned_count(conn, relation, plan, relations) do
    {:ok, sql, params} = build_count_query(relation, plan, relations)
    explain_sql = "EXPLAIN (FORMAT JSON) " <> sql
    Bier.RequestLog.record(explain_sql)

    case Postgrex.query(conn, explain_sql, params) do
      {:ok, %Postgrex.Result{rows: [[explain]]}} ->
        {:ok, extract_plan_rows(explain)}

      {:error, _} = err ->
        err
    end
  end

  defp extract_plan_rows(explain) when is_list(explain) do
    case explain do
      [%{"Plan" => %{"Plan Rows" => rows}} | _] -> rows
      _ -> 0
    end
  end

  defp extract_plan_rows(explain) when is_binary(explain) do
    case Bier.json_library().decode(explain) do
      {:ok, decoded} -> extract_plan_rows(decoded)
      _ -> 0
    end
  end

  defp extract_plan_rows(_), do: 0

  @doc false
  # The query a count is taken over: `SELECT 1 FROM <rel> WHERE …`, with no
  # select list, order or limit/offset. It runs as `count(*)` for an exact count
  # whose page came back empty, and under EXPLAIN for a planned one.
  #
  # It has to count the rows the read returns, so everything that DROPS a
  # top-level row is here, as in `readPlanToCountQuery` (`QueryBuilder.hs`): the
  # request's filters, a null test on an embedded resource (`[NOT] EXISTS`,
  # wherever in an `and`/`or` tree it sits) and every `!inner` embed (`EXISTS`,
  # with the embed's own filters). It used to drop the null tests it could see
  # and ignore `!inner` — a total larger than the set being paged — and render
  # a null test nested in `or=()` as a column, a `42703` (#179).
  def build_count_query(%Relation{} = relation, plan, relations) do
    al = relation.name
    select = plan[:select] || []
    embed_filters = plan[:embed_filters] || %{}
    state = %State{relation: relation, relations: relations, alias_name: al}

    filters = Embed.rewrite_null_embed_filters(plan[:filters] || [], select, embed_filters)
    {where_sql, state} = build_where_aliased(filters, al, state)

    {inner_where, state} =
      Embed.inner_join_where(select, relation, al, embed_filters, state, __MODULE__)

    sql =
      "SELECT 1 FROM #{qrel(relation)} #{quote_ident(al)}" <>
        combine_where(where_sql, inner_where)

    {:ok, sql, Enum.reverse(state.params)}
  end

  @doc """
  Build the row source a custom media handler aggregates over.

  A relation-scoped handler is an aggregate over the relation's whole ROW type,
  so its projection is always the default select list (an explicit `?select=`
  takes the handler out of negotiation entirely — see `Bier.CustomMedia`). Only
  the request's filters, order and limit/offset window narrow the set.

  The rows are projected as the whole-row reference `__t`, so the derived table
  has a single column carrying the relation's composite type and the aggregate's
  argument type still matches; a bare `SELECT *` would degrade it to `record`.
  """
  @spec build_media_source(Relation.t(), map()) :: {:ok, String.t(), [term()]}
  def build_media_source(%Relation{} = relation, plan) do
    state = %State{relation: relation, alias_name: nil}
    {where_sql, state} = build_where(plan[:filters] || [], state)
    {limit_sql, state} = build_limit(plan, state)
    order_sql = build_order(plan[:order] || [], relation, "__t")

    sql = "SELECT __t FROM #{qrel(relation)} __t" <> where_sql <> order_sql <> limit_sql
    {:ok, sql, Enum.reverse(state.params)}
  end

  @doc """
  Build and run a read query whose source is a set-returning function
  (`/rpc/<fn>`), called with the parsed `args` (a list of `{name, type, value}`).

  Only the flat read shape is supported (select / filters / order / limit /
  offset / count) — enough for the GET RPC pagination cases. The function's
  returned relation supplies the column set for `select` and column filters.

  Options accept `:format` — `:json` (default) or `:geojson` (aggregate the
  rows into a GeoJSON FeatureCollection via `ST_AsGeoJSON`), mirroring `run/5` —
  and `:auth`, the `{context, config}` tuple that makes the call run inside the
  per-request auth transaction (`SET LOCAL ROLE`, `request.*` GUCs,
  `db-pre-request`) exactly like a relation read. Without it the statement would
  execute as the pool's connecting role — issue #108.

  A call always runs in a transaction, described by `:tx` (`:read_only` or
  `:read_write`), `:rollback` (`db_tx_end: :rollback`) and `:timezone`; see
  `in_request_context/4`. `:check` is a function from the result body to `:ok`
  or `{:error, reason}`, run before the transaction ends: an error rolls the
  call back, which is how a result that is not singular, or affects more rows
  than `max-affected` allows, leaves nothing written (#175).
  """
  @spec run_function(term(), map(), Relation.t(), [tuple()], map(), keyword()) ::
          {:ok, %{body: String.t(), count: non_neg_integer()}} | {:error, term()}
  def run_function(conn, fn_def, %Relation{} = ret_relation, args, plan, opts \\ []) do
    count_mode = Keyword.get(opts, :count_mode, :none)
    relations = Keyword.get(opts, :relations, %{})
    format = Keyword.get(opts, :format, :json)
    auth = Keyword.get(opts, :auth)
    check = Keyword.get(opts, :check, fn _body -> :ok end)

    context =
      opts
      |> Keyword.take([:statement_cache, :timezone, :rollback])
      |> Keyword.put(:tx, Keyword.get(opts, :tx, :read_write))

    try do
      case Bier.ServerTiming.measure(:plan, fn ->
             build_function(fn_def, ret_relation, args, plan, relations, format, count_mode)
           end) do
        {:ok, sql, params} ->
          Bier.ServerTiming.measure(:transaction, fn ->
            Bier.RequestLog.record(sql)

            statement_in_context(conn, {sql, params}, auth, context, fn db, result ->
              # A counted call's total is the statement's own second column:
              # `count(*)` over the CTE that called the routine, taken before
              # the range, so an empty page (`limit=0`, an offset past the
              # last row) still carries it. There is no second statement, as
              # there is for a relation read: it would run the routine again.
              # The CTE is read for the count, so a counted `limit=0` call
              # runs the routine, as upstream's does. planned/estimated take
              # the same exact count.
              outcome = function_result(result, count_mode)

              # The routine's `response.headers` / `response.status` are
              # transaction-local, so they are read here, before it ends. A
              # call returning SETOF relation used not to read them at all,
              # unlike every other kind of call (#183).
              with :ok <- check.(outcome.body),
                   {:ok, guc} <- Bier.Guc.read(db, Keyword.get(opts, :statement_cache, false)) do
                {:ok, Map.put(outcome, :guc, guc)}
              end
            end)
          end)

        {:error, _} = err ->
          err
      end
    catch
      {:bad_request, _} = err -> {:error, err}
      {:embed_error, _} = err -> {:error, err}
      {:embed_error_raw, reason} -> {:error, reason}
    end
  end

  defp function_result(%Postgrex.Result{rows: [[body, exact_count]]}, count_mode) do
    %{
      body: body,
      count: count_for(count_mode, exact_count || 0),
      rows: page_rows(count_mode != :none, exact_count || 0)
    }
  end

  defp function_result(%Postgrex.Result{rows: []}, _count_mode),
    do: %{body: "[]", count: 0, rows: 0}

  defp count_for(:none, _exact), do: 0
  defp count_for(_mode, exact), do: exact

  @doc false
  # RPC reads consume the count for every non-:none mode (`count_for/2`
  # returns it for :exact/:planned/:estimated alike), so gate on :none only.
  # It is taken over the CTE that calls the routine (`count_source: :cte`).
  def build_function(fn_def, ret_relation, args, plan, relations, format, count_mode \\ :none) do
    # Bind the function arguments first so their params lead the parameter list;
    # the function call becomes the FROM source for the read builder.
    {arg_sql, arg_state} = build_function_args(args, %State{relation: ret_relation})
    from = "#{quote_ident(fn_def.schema)}.#{quote_ident(fn_def.name)}(#{arg_sql})"

    # Route the projection through the embed-capable read builders so a function
    # whose result set is embedded (e.g. `/rpc/fn?select=...,children(...)`)
    # resolves the embedding against `ret_relation`'s foreign keys, exactly like
    # a table read. The function call is threaded in via `from_override`.
    #
    # The simple (flat) path leaves the function call unaliased and renders bare
    # column references, so `alias_name` must be nil there. The advanced path
    # aliases the FROM with the relation name and qualifies every column with it,
    # so `alias_name` is the relation name. Pick accordingly.
    advanced? = advanced_select?(plan.select, ret_relation) or advanced_order?(plan, ret_relation)

    state = %State{
      relation: ret_relation,
      relations: relations,
      alias_name: if(advanced?, do: ret_relation.name, else: nil),
      embed_orders: plan[:embed_orders] || %{},
      embed_limits: plan[:embed_limits] || %{},
      embed_offsets: plan[:embed_offsets] || %{},
      max_rows: plan[:max_rows],
      implicit_alias: fn_def.name,
      from_override: from,
      params: arg_state.params,
      count: arg_state.count,
      format: format,
      full_count?: count_mode != :none,
      count_source: :cte
    }

    with :ok <- validate_embed_filters(plan) do
      if advanced? do
        build_advanced(ret_relation, plan, state)
      else
        build_simple(ret_relation, plan, state)
      end
    end
  end

  # Named function arguments rendered as `"name" => $n` keyword-call syntax, with
  # each value bound as a typed literal so Postgres coerces it to the arg type.
  defp build_function_args([], state), do: {"", state}

  # Arguments `Bier.Rpc` has already rendered (`"name" => <expr>` over `$1…$n`)
  # with their parameters in order: they lead the statement's parameter list,
  # and the read builder numbers its own after them.
  defp build_function_args({:prebuilt, sql, params}, state),
    do: {sql, %{state | params: Enum.reverse(params), count: length(params)}}

  defp build_function_args(args, state) do
    {parts, state} =
      Enum.map_reduce(args, state, fn {name, type, value}, st ->
        {ph, st} = bind(value, type, st)
        {"#{quote_ident(name)} => #{ph}", st}
      end)

    {Enum.join(parts, ", "), state}
  end

  # The FROM source for the top-level query: a CTE override (used by the
  # mutation representation path) or the relation's qualified name.
  defp from_source(relation, %State{from_override: nil}), do: qrel(relation)
  defp from_source(_relation, %State{from_override: src}), do: src

  # The FROM source carrying the relation's own name as its SQL alias, so every
  # column reference is qualified the way PostgREST's `pgFmtField` writes it
  # (`"<rel>"."<col>"`). That qualification is observable: Postgres reports an
  # unknown column of a qualified reference as `column <rel>.<col> does not
  # exist` (case 1819) rather than `column "<col>" does not exist`. A plain
  # relation source already carries that alias implicitly; a `from_override`
  # (the mutation representation's `pgrst_source` CTE) needs it spelled out.
  # `alias_name` is nil only on the flat RPC path, whose set-returning call is
  # left unaliased and whose columns are rendered bare.
  defp aliased_from(relation, %State{alias_name: nil} = state), do: from_source(relation, state)

  defp aliased_from(relation, %State{alias_name: al} = state),
    do: "#{from_source(relation, state)} #{quote_ident(al)}"

  @doc """
  Build a representation query whose source is a mutation CTE.

  `source_sql` is the `INSERT/UPDATE/DELETE ... RETURNING *` statement; its
  bound params are `source_params` (in `$1..$n` order). The returned SQL wraps
  the source in a CTE named `pgrst_source` and renders `plan.select` (with
  embedding) over it.

  `opts` accepts `:format` — `:json` (default) or `:geojson` (aggregate the
  representation into a GeoJSON FeatureCollection via `ST_AsGeoJSON`), mirroring
  `run/5` — and `:returning`, which says what `source_sql` returns and so what
  can be read back from it:

    * `:representation` (default) — the rows: `body` is rendered, `meta` is not;
    * `:key` — the primary key columns: `meta` is rendered, `body` is not;
    * `:count` — `RETURNING 1`: neither is.

  The result is a single row `{body, count, meta}` where:

    * `body`  — the JSON-array representation shaped by `plan.select`, or NULL,
    * `count` — the number of mutated rows,
    * `meta`  — a JSON object of the first row's primary key columns, each as
      text, used to build the `Location` header; or NULL.

  The representation is BUILT whatever is returned, and only then discarded:
  PostgREST plans the read half of a mutation before it knows the preference,
  so a `?select=` naming an embed that does not exist is refused even under
  `return=minimal`. A column that does not exist is not — that would be the
  database's error, and the read is never sent to it (`prepareWrite`:
  "prevent using any of the column names in ?select= when no response is
  returned from the CTE").
  """
  def build_representation(
        %Relation{} = relation,
        plan,
        relations,
        {source_sql, source_params},
        opts \\ []
      ) do
    cte = "pgrst_source"

    state = %State{
      relation: relation,
      relations: relations,
      alias_name: relation.name,
      embed_orders: plan[:embed_orders] || %{},
      embed_limits: plan[:embed_limits] || %{},
      embed_offsets: plan[:embed_offsets] || %{},
      from_override: cte,
      params: Enum.reverse(source_params),
      count: length(source_params),
      format: Keyword.get(opts, :format, :json),
      # Only `body` is selected out of the representation subquery; the mutated
      # row count comes from the `(SELECT count(*) FROM pgrst_source)` sibling.
      full_count?: false
    }

    try do
      with :ok <- validate_embed_filters(plan) do
        # The request's filters are the mutation statement's own WHERE clause, so
        # the representation must not re-apply them over the CTE. `order` is a
        # different matter: PostgREST plans a mutation as a `MutateReadPlan`
        # whose read half is an ordinary ReadPlan rendered over `pgrst_source`,
        # and `readPlanToQuery` emits its ORDER BY there — so `?order=` shapes a
        # `return=representation` body exactly as it shapes a GET (case 1230).
        #
        # And no range at all: `addRanges` leaves a mutation's read plan alone
        # (`ActDb (ActRelationMut _ _) -> Right rReq`, `Plan.hs`), the embedded
        # resources' ranges included, and `treeRestrictRange` skips it too. A
        # write's `limit`, `offset` and `db-max-rows` cut the body to a part of
        # the rows that were written.
        repr_plan = %{plan | filters: [], limit: nil, offset: nil}
        state = %{state | embed_limits: %{}, embed_offsets: %{}}

        result =
          if advanced_select?(plan.select, relation) or advanced_order?(plan, relation) do
            build_advanced(relation, repr_plan, state)
          else
            build_simple(relation, repr_plan, state)
          end

        returning = Keyword.get(opts, :returning, :representation)
        {sql, params} = write_statement(returning, relation, {source_sql, source_params}, result)
        {:ok, sql, params}
      end
    catch
      {:embed_error, _} = err -> {:error, err}
      {:embed_error_raw, reason} -> {:error, reason}
    end
  end

  # The whole statement of a write: its source as the `pgrst_source` CTE, and
  # one row of `{body, count, meta}` read back from it. `read` is the built
  # representation, `{:ok, sql, params}`; where nothing of it is returned it
  # was only built to be validated, and its own binds go with it.
  defp write_statement(:representation, _relation, {source_sql, _}, {:ok, read_sql, params}) do
    sql =
      "WITH pgrst_source AS (#{source_sql}) " <>
        "SELECT (SELECT body FROM (#{read_sql}) _bier_repr) AS body, " <>
        "(SELECT count(*) FROM pgrst_source) AS count, NULL::text AS meta"

    {sql, params}
  end

  defp write_statement(:key, relation, {source_sql, source_params}, _read) do
    sql =
      "WITH pgrst_source AS (#{source_sql}) " <>
        "SELECT NULL::text AS body, (SELECT count(*) FROM pgrst_source) AS count, " <>
        "(#{build_meta_select(relation)}) AS meta"

    {sql, source_params}
  end

  defp write_statement(:count, _relation, {source_sql, source_params}, _read) do
    sql =
      "WITH pgrst_source AS (#{source_sql}) " <>
        "SELECT NULL::text AS body, (SELECT count(*) FROM pgrst_source) AS count, " <>
        "NULL::text AS meta"

    {sql, source_params}
  end

  # A JSON object carrying the first mutated row's PK values, for the Location
  # header. NULL when the relation has no primary key. Each value is the
  # column's TEXT, as `locationF`'s `json_each_text` gives it, so a key of any
  # type lands in the URL the way PostgreSQL writes it.
  defp build_meta_select(%Relation{primary_key: pk}) do
    pk_obj =
      case pk do
        [] ->
          "NULL::jsonb"

        cols ->
          pairs =
            Enum.map_join(cols, ", ", fn c -> "#{pg_literal(c)}, _s.#{quote_ident(c)}::text" end)

          "(SELECT jsonb_build_object(#{pairs}) FROM pgrst_source _s LIMIT 1)"
      end

    "SELECT #{pk_obj}::text"
  end

  @doc false
  def build(relation, plan, relations \\ %{}, format \\ :json, count_mode \\ :none)

  def build(%Relation{} = relation, plan, relations, format, count_mode) do
    state = %State{
      relation: relation,
      relations: relations,
      alias_name: relation.name,
      embed_orders: plan[:embed_orders] || %{},
      embed_limits: plan[:embed_limits] || %{},
      embed_offsets: plan[:embed_offsets] || %{},
      max_rows: plan[:max_rows],
      format: format,
      full_count?: count_mode in [:exact, :estimated],
      response_gucs?: true
    }

    try do
      with :ok <- validate_embed_filters(plan) do
        if advanced_select?(plan.select, relation) or advanced_order?(plan, relation) do
          build_advanced(relation, plan, state)
        else
          build_simple(relation, plan, state)
        end
      end
    catch
      {:embed_error, _} = err -> {:error, err}
      {:embed_error_raw, reason} -> {:error, reason}
    end
  end

  # Every embedded-resource filter (`<rel>.<col>=op.value`, `<rel>.or=(...)`,
  # `<rel>=is.null`) must target a resource embedded in the `select` parameter.
  # A filter whose path head names no top-level embed is a 400 PGRST108.
  defp validate_embed_filters(%{embed_filters: ef, select: select}) when map_size(ef) > 0 do
    names = embed_filter_names(select)

    Enum.reduce_while(ef, :ok, fn {[head | _], _nodes}, :ok ->
      if MapSet.member?(names, head),
        do: {:cont, :ok},
        else: {:halt, {:error, {:embed_not_selected, head}}}
    end)
  end

  defp validate_embed_filters(_plan), do: :ok

  # The select tree needs the row-object builder when it references embeds,
  # aggregates, spread, computed columns, or mixes `*` with explicit fields.
  defp advanced_select?([:star], _relation), do: false

  defp advanced_select?(nodes, relation) when is_list(nodes) do
    computed = relation.computed_columns

    Enum.any?(nodes, fn
      %{kind: :embed} -> true
      %{kind: :agg} -> true
      %{kind: :field, column: col} -> col in computed
      _ -> false
    end)
  end

  defp advanced_select?(_, _relation), do: false

  # An order clause needs the aliased (advanced) path when it references a
  # computed column or a related (to-one embedded) resource, or when there are
  # embed orders to thread into embedded resources.
  defp advanced_order?(plan, relation) do
    computed = relation.computed_columns

    related_or_computed? =
      Enum.any?(plan.order || [], fn
        %{relation: _} -> true
        %{column: col} -> col in computed
      end)

    related_or_computed? or map_size(plan[:embed_orders] || %{}) > 0
  end

  # ---- simple (flat) path --------------------------------------------------

  defp build_simple(relation, plan, state) do
    {select_sql, state} = build_select(plan.select, relation, state)
    {where_sql, state} = build_where(plan.filters, state)
    order_sql = build_order(plan.order, relation, state.alias_name || state.implicit_alias)
    {limit_sql, state} = build_limit(plan, state)

    # `_bier_cols` projects ONLY the named select-list (filtered, ordered) — no
    # count column. Its row RECORD is threaded bare through the paged layer, so
    # the outer `json_agg` renders PostgREST's exact wire bytes: compact row
    # objects separated by `, \n `; `json_build_object` would space `"k" : v`,
    # `to_jsonb` would space `{"k": v}`, and pre-rendering with `to_json` would
    # drop the newline separator. The full-count window is a SIBLING of the row
    # (not embedded then removed with the jsonb `-` operator, which the earlier
    # attempt tripped on), and runs over the unlimited filtered set so it is the
    # exact total before LIMIT/OFFSET. See issues #17 and #31.
    cols =
      "SELECT #{select_sql} FROM #{aliased_from(relation, state)}" <> where_sql <> order_sql

    sql = paged_statement(cols, row_json(state.format), limit_sql, state)

    {:ok, sql, Enum.reverse(state.params)}
  end

  # The statement around a projection (`inner_sql`, filtered and ordered): its
  # rows, `row_expr` each, are paged by `limit_sql` and aggregated into the
  # body, with the count beside it.
  #
  # A counted call takes its count over what the routine returned, as
  # `mainCall` does over `pgrst_source` (`Query/Statements.hs`): the projection
  # is the CTE `_bier_cols`, which PostgreSQL evaluates once however often it
  # is referenced, so the routine runs once; the page reads the CTE in the
  # order its ORDER BY produced, and the count reads all of it, range not
  # applied. A relation read, and a call with no count, keep the window
  # (`count(*) OVER()` when counted).
  #
  # A relation read (`response_gucs?`) also selects the two response settings
  # (`response_guc_columns/0`).
  defp paged_statement(inner_sql, row_expr, limit_sql, %State{
         full_count?: true,
         count_source: :cte,
         format: format
       }) do
    "WITH _bier_cols AS (#{inner_sql}) " <>
      "SELECT #{aggregate_body(format)} AS body, " <>
      "(SELECT count(*) FROM _bier_cols) AS full_count " <>
      "FROM (SELECT #{row_expr} AS _bier_row FROM _bier_cols#{limit_sql}) _postgrest_t"
  end

  defp paged_statement(inner_sql, row_expr, limit_sql, %State{} = state) do
    paged =
      "SELECT #{row_expr} AS _bier_row#{window_count_col(state)} " <>
        "FROM (#{inner_sql}) _bier_cols" <> limit_sql

    "SELECT #{aggregate_body(state.format)} AS body, " <>
      "#{full_count_col(state)}#{response_gucs_col(state)} " <>
      "FROM (#{paged}) _postgrest_t"
  end

  defp response_gucs_col(%State{response_gucs?: true}), do: ", " <> response_guc_columns()
  defp response_gucs_col(%State{}), do: ""

  @doc false
  # The `response.headers` and `response.status` settings, as the last two
  # columns of a relation read's statement: `responseHeadersF` and
  # `responseStatusF` of upstream's `mainRead` (`Query/Statements.hs`), with
  # `currentSettingF`'s `nullif(…, '')` (`Query/SqlFragment.hs`). They are
  # read in the statement itself because with no auth configured a read has no
  # transaction, so a second statement would not see what the read's own
  # functions set. Fixed text, no request input. `Bier.CustomMedia` appends
  # them to a relation media handler's aggregate too.
  @spec response_guc_columns() :: String.t()
  def response_guc_columns do
    "nullif(current_setting('response.headers', true), '') AS response_headers, " <>
      "nullif(current_setting('response.status', true), '') AS response_status"
  end

  # GeoJSON (Accept: application/geo+json) renders each row with PostGIS's
  # `ST_AsGeoJSON(record)` — the geometry column becomes the Feature's geometry
  # and the remaining columns its properties — and the aggregate is wrapped in a
  # FeatureCollection, mirroring PostgREST's asGeoJsonF. A relation without a
  # geometry column raises SQLSTATE 22023 "geometry column is missing" (400).
  # Both the simple and advanced paths render through this expression; the
  # advanced path's derived table carries embeds as jsonb columns, which
  # ST_AsGeoJSON places into `properties`. The `:json` case projects the bare
  # record so the outer `json_agg` renders it (compact rows, `, \n ` row
  # separators — PostgREST aggregates its derived table the same way).
  defp row_json(:geojson), do: "ST_AsGeoJSON(_bier_cols)::json"
  defp row_json(_format), do: "_bier_cols"

  defp aggregate_body(:geojson) do
    "json_build_object('type', 'FeatureCollection', 'features', " <>
      "coalesce(json_agg(_postgrest_t._bier_row), '[]'))::text"
  end

  # `nulls=stripped` wraps the aggregate in `json_strip_nulls`, which is where
  # PostgREST puts it too (`addNullsToSnip`, `SqlFragment.hs`). Doing it here
  # rather than in `Bier.Render` keeps the body a single pass-through string, so
  # JSON key order and the exact numeric text PostgreSQL emitted both survive
  # (#109). Note it strips recursively, nested objects included — same as
  # upstream.
  defp aggregate_body(:json_strip),
    do: "coalesce(json_strip_nulls(json_agg(_postgrest_t._bier_row)), '[]')::text"

  defp aggregate_body(:csv),
    do: "coalesce(json_agg(#{csv_row_pairs("_postgrest_t._bier_row")}), '[]')::text"

  defp aggregate_body(_format), do: "coalesce(json_agg(_postgrest_t._bier_row), '[]')::text"

  @doc false
  # A row rendered for CSV: the ordered `[key, value]` pairs of its JSON object,
  # with every value as the text PostgreSQL itself produced.
  #
  # CSV cannot rely on JSON object key order once a body has been decoded into
  # Elixir maps (which are unordered), and re-rendering a decoded number loses
  # its lexical form — `5.00` becomes `5.0` (#110). `json_each_text` over
  # `to_json(<row>)` solves both without needing a column list: the pairs come
  # out in row-type order (`json`, not `jsonb`, preserves it) and `value` is the
  # exact text. A JSON null value stays SQL NULL here and renders as an empty
  # cell, unchanged. `Bier.Render` still owns the RFC-4180 quoting — deliberately
  # not PostgreSQL's `record_out` escaping, which upstream's `asCsvF` inherits
  # (it backslash-escapes and leaves embedded newlines unquoted).
  def csv_row_pairs(row) do
    "(SELECT coalesce(json_agg(json_build_array(_bier_e.key, _bier_e.value) " <>
      "ORDER BY _bier_e.ord), '[]') " <>
      "FROM json_each_text(to_json(#{row})) WITH ORDINALITY AS _bier_e(key, value, ord))"
  end

  defp window_count_col(%State{full_count?: true}),
    do: ", count(*) OVER() AS _bier_full_count"

  defp window_count_col(%State{}), do: ""

  # Without the window, `full_count` degrades to the page-row count — callers
  # on the no-window modes ignore it (Response derives page rows from the body).
  defp full_count_col(%State{full_count?: true}),
    do: "coalesce(max(_postgrest_t._bier_full_count), 0) AS full_count"

  defp full_count_col(%State{}), do: "count(*) AS full_count"

  # ---- advanced (embed/aggregate/spread) path ------------------------------

  defp build_advanced(relation, plan, state) do
    al = state.alias_name
    aliased_from = "#{from_source(relation, state)} #{quote_ident(al)}"

    # A filter leaf whose column names a selected embed is a null-filter on that
    # embedded resource (semi/anti-join), not a real column filter. The rewrite
    # reaches leaves nested in `and=()`/`or=()` groups and carries each embed's
    # own filters into the test, so the null test sees the embed's *post-filter*
    # aggregate (PostgREST's `addNullEmbedFilters`).
    column_filters =
      Embed.rewrite_null_embed_filters(plan.filters, plan.select, plan.embed_filters || %{})

    {cols, laterals, meta, state} =
      Embed.build_row_select(
        plan.select,
        relation,
        al,
        plan.embed_filters || %{},
        state,
        __MODULE__
      )

    {where_sql, state} = build_where_aliased(column_filters, al, state)

    {inner_where, state} =
      Embed.inner_join_where(
        plan.select,
        relation,
        al,
        plan.embed_filters || %{},
        state,
        __MODULE__
      )

    where_sql = combine_where(where_sql, inner_where)

    {group_sql, having} = Embed.group_by(plan.select, al, relation, meta)

    {order_sql, state} =
      Embed.build_order_advanced(
        plan.order,
        plan.select,
        relation,
        al,
        state,
        __MODULE__,
        meta.spread_aliases
      )

    {limit_sql, state} = build_limit(plan, state)

    # Project the named select list (embeds as correlated jsonb columns, spread
    # via LATERAL) into a derived table and thread the ROW RECORD through the
    # paged layer — json_agg over a record renders PostgREST's exact bytes
    # (compact rows, `, \n ` separators), and ST_AsGeoJSON consumes the same
    # record (issue #63). json_build_object would space `"k" : v` (issue #31).
    # Same shape as build_simple: order inside, count window + LIMIT/OFFSET one
    # level up. An empty projection (`select=rel()`) has no columns to select
    # from, so the derived table gets a dummy row: the plain-JSON shape renders
    # it as `{}` directly, but geo+json must still route it through
    # `row_json/1` so ST_AsGeoJSON sees the dummy record and raises 22023 (no
    # geometry column), matching PostgREST instead of emitting a non-Feature.
    {select_list, row_expr} =
      case {cols, state.format} do
        {[], f} when f in [:json, :json_strip, :csv] -> {"1 AS _bier_dummy", "'{}'::json"}
        {[], _} -> {"1 AS _bier_dummy", row_json(state.format)}
        _ -> {Embed.render_cols(cols), row_json(state.format)}
      end

    inner =
      "SELECT #{select_list} FROM #{aliased_from}#{Enum.join(laterals, "")}" <>
        where_sql <> group_sql <> having <> order_sql

    sql = paged_statement(inner, row_expr, limit_sql, state)

    {:ok, sql, Enum.reverse(state.params)}
  end

  # The set of names an embed filter (or embed null-filter) may target: each
  # top-level embed node's alias and its target relation name.
  defp embed_filter_names(select) do
    select
    |> Enum.flat_map(fn
      %{kind: :embed} = e -> [e.alias, e.target]
      _ -> []
    end)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp combine_where("", inner), do: inner
  defp combine_where(w, ""), do: w
  defp combine_where(" WHERE " <> a, " WHERE " <> b), do: " WHERE (#{a}) AND (#{b})"

  # ---- select (simple) -----------------------------------------------------

  # `select=*` expands to an explicit projection only when the relation has at
  # least one data-representation column, so each such column's `<domain> AS json`
  # cast is applied (case 1803). Otherwise `*` is kept verbatim (cheapest path).
  defp build_select([:star], relation, state) do
    if Enum.any?(relation.columns, &(&1.data_rep != nil)) do
      sql =
        relation.columns
        |> Enum.map_join(", ", fn c ->
          ref = qualified_column_expr(c.name, [], state)
          "#{apply_read_rep(ref, relation, c.name)} AS #{quote_ident(c.name)}"
        end)

      {sql, state}
    else
      {"*", state}
    end
  end

  defp build_select(fields, relation, state) do
    {Enum.map_join(fields, ", ", &render_select_field(&1, relation, state)), state}
  end

  defp render_select_field(%{kind: :star}, _relation, _state), do: "*"

  defp render_select_field(
         %{column: col, alias: al, cast: cast, json_path: path},
         relation,
         state
       ) do
    # Qualified with the relation's SQL alias, exactly like the WHERE clause
    # (`render_filter/2`) — see `aliased_from/2`.
    expr = qualified_column_expr(col, path, state)
    # The read representation is applied first; an explicit `::cast` (case 1805)
    # then operates on the already-formatted JSON value.
    expr = if path == [] and relation, do: apply_read_rep(expr, relation, col), else: expr
    expr = if cast, do: apply_cast(expr, cast), else: expr
    out_name = al || json_output_name(col, path)
    "#{expr} AS #{quote_ident(out_name)}"
  end

  # Output column name PostgREST uses for a json-path select. The key is the last
  # path segment *when it is a textual key*; a trailing numeric array index does
  # NOT name the output column, so the base column name is used instead. E.g.
  # `data->>0` => `data`, `settings->foo->>bar` => `bar`, `data->1->>x` => `x`.
  def json_output_name(col, []), do: col

  def json_output_name(col, path) do
    {_kind, key} = List.last(path)

    if Regex.match?(~r/^-?\d+$/, key), do: col, else: key
  end

  # ---- where ---------------------------------------------------------------

  defp build_where([], state), do: {"", state}

  defp build_where(filters, state) do
    {clauses, state} =
      Enum.map_reduce(filters, state, fn node, st -> render_node(node, st) end)

    {" WHERE " <> Enum.join(clauses, " AND "), state}
  end

  # Aliased variant: filters reference the given relation alias. Public so the
  # embed builder can render WHERE clauses for nested relations.
  def build_where_aliased([], _al, state), do: {"", state}

  def build_where_aliased(filters, al, state) do
    prev = state.alias_name
    {clauses, state} = Enum.map_reduce(filters, %{state | alias_name: al}, &render_node(&1, &2))
    {" WHERE " <> Enum.join(clauses, " AND "), %{state | alias_name: prev}}
  end

  # A null filter on an embedded resource, produced by
  # `Embed.rewrite_null_embed_filters/3`; it renders as a correlated
  # semi/anti-join over the embed's own (already filtered) rows.
  def render_node(%{embed_null: _} = node, state) do
    Embed.render_null_embed(node, state, __MODULE__)
  end

  def render_node(%{logic: op, negate: neg, children: children}, state) do
    {parts, state} = Enum.map_reduce(children, state, &render_node/2)
    joiner = if op == :and, do: " AND ", else: " OR "
    inner = "(" <> Enum.join(parts, joiner) <> ")"
    {if(neg, do: "NOT " <> inner, else: inner), state}
  end

  def render_node(%{column: _} = filter, state) do
    render_filter(filter, state)
  end

  # ---- single column filter -> SQL ----------------------------------------

  defp render_filter(%{op: op} = f, state) do
    col_expr = qualified_column_expr(f.column, f.json_path, state)
    {sql, state} = operator_sql(op, col_expr, f, state)
    sql = if f.negate, do: "NOT (#{sql})", else: sql
    {sql, state}
  end

  # Column expression qualified by the current relation alias, when present.
  # A computed field (a function over the relation's composite type) is a
  # first-class filter target in PostgREST, so it is rendered as the qualified
  # call `<schema>.<fn>(<row>)` — the same expression the select list uses —
  # instead of a column reference (case 10228).
  def qualified_column_expr(col, path, %State{alias_name: al, relation: rel}) do
    cond do
      computed_field?(rel, col) ->
        column_expr_base(computed_field_call(rel, col, al || rel.name), path, rel, col)

      al == nil ->
        column_expr(col, path, rel)

      true ->
        column_expr_aliased(col, path, al, rel)
    end
  end

  defp computed_field?(%Relation{computed_columns: computed}, col), do: col in computed
  defp computed_field?(_rel, _col), do: false

  @doc """
  Renders the call to computed field `col` over the row identified by `row`.

  Qualified with the schema the **function** lives in, which is not necessarily
  `rel.schema` — PostgREST only requires the function to be in an exposed schema
  or on the extra search path, so a computed field may extend a relation in a
  different schema. Qualifying with the relation's schema instead calls the
  wrong function, or none (#100).

  This is the single renderer for all three call sites (filter targets here,
  select list and ORDER BY in `Bier.Embed`) so they cannot drift apart.

  PostgREST renders this *unqualified* — `"alias"."fn"`, resolved by Postgres
  functional notation (`tbl.f` is `f(tbl)`) plus `search_path` — and once
  `db_extra_search_path` is actually applied (#105) matching it becomes
  possible. Deliberately not done: `search_path` is order-dependent, so
  same-named fields in different schemas would resolve by position and shift
  with config. That is the context-inference #100 was about, and the explicit
  form gives identical results. See #106 before changing this.
  """
  @spec computed_field_call(Relation.t(), String.t(), String.t()) :: String.t()
  def computed_field_call(%Relation{} = rel, col, row) do
    fn_schema = Map.get(rel.computed_column_schemas, col, rel.schema)
    "#{quote_ident(fn_schema)}.#{quote_ident(col)}(#{quote_ident(row)})"
  end

  @doc """
  The Postgres **base** type of a request field — a column's declared type with
  its DOMAIN chain resolved (`cfBaseType`), or a computed field's return type.
  `nil` when the relation does not know the name.
  """
  def field_base_type(%Relation{} = rel, col) do
    cond do
      computed_field?(rel, col) ->
        Map.get(rel.computed_column_types, col)

      c = Enum.find(rel.columns, &(&1.name == col)) ->
        Map.get(c, :base_type) || c.type

      true ->
        nil
    end
  end

  def field_base_type(_rel, _col), do: nil

  # A quantifier is read only after the operators that take one (`pOperation`,
  # `QueryParams.hs`: `quantOperator` is eq, gte, gt, lte, lt, like, ilike,
  # match, imatch). Anywhere else the `(` does not parse: `in(any).(1,2)`,
  # `neq(any).{1}` and `is(all).null` are a 400 PGRST100 upstream. They were
  # run with the quantifier dropped — `PATCH /t?id=in(any).(1,2)` wrote. The
  # full-text operators take a language in the same place.
  @quantified ~w(eq gt gte lt lte like ilike match imatch)
  @with_language ~w(fts plfts phfts wfts)

  defp operator_sql(op, _col, %{modifier: modifier}, _state)
       when not is_nil(modifier) and op not in @quantified and op not in @with_language,
       do: unknown_quantifier()

  # is.null / is.not_null / is.true / is.false / is.unknown
  defp operator_sql("is", col, f, state) do
    case String.downcase(f.value) do
      "null" -> {"#{col} IS NULL", state}
      "not_null" -> {"#{col} IS NOT NULL", state}
      "true" -> {"#{col} IS TRUE", state}
      "false" -> {"#{col} IS FALSE", state}
      "unknown" -> {"#{col} IS NOT DISTINCT FROM NULL", state}
      _ -> throw({:bad_request, :is_value})
    end
  end

  # Comparison operators
  defp operator_sql(op, col, f, state) when op in ~w(eq neq gt gte lt lte) do
    case f.modifier do
      nil ->
        {ph, state} = bind_filter_value(f, dequote(f.value), state)
        {"#{col} #{cmp(op)} #{ph}", state}

      quant when quant in ["any", "all"] ->
        # eq(any).{...} -> col = ANY('{...}'::coltype[])
        {ph, state} = bind(f.value, array_of(coltype(f, state)), state)
        {"#{col} #{cmp(op)} #{String.upcase(quant)}(#{ph})", state}

      _other ->
        unknown_quantifier()
    end
  end

  # IN
  defp operator_sql("in", col, f, state) do
    values = parse_in_list(f.value)

    {phs, state} =
      Enum.map_reduce(values, state, fn v, st ->
        bind_filter_value(f, v, st)
      end)

    case phs do
      [] -> {"false", state}
      _ -> {"#{col} IN (#{Enum.join(phs, ", ")})", state}
    end
  end

  # LIKE / ILIKE (with `*` -> `%`)
  defp operator_sql(op, col, f, state) when op in ~w(like ilike) do
    case f.modifier do
      nil ->
        {ph, state} = bind(like_value(f.value), :text, state)
        {"#{col} #{like_sql(op)} #{ph}", state}

      # The value is PostgreSQL's own array literal, as it is for `eq(any)`:
      # `pgFmtFilter` hands it over as it came, `*` mapped to `%` across the
      # whole of it. Splitting it on commas and quoting each piece again, which
      # this used to do, kept a quoted element's quotes as part of its text
      # (`{"a,b*",c*}` looked for a name starting with a `"`) (#180).
      quant when quant in ["any", "all"] ->
        {ph, state} = bind(String.replace(f.value, "*", "%"), array_of(:text), state)
        {"#{col} #{like_sql(op)} #{String.upcase(quant)}(#{ph})", state}

      _other ->
        unknown_quantifier()
    end
  end

  # ~ / ~* regex
  defp operator_sql(op, col, f, state) when op in ~w(match imatch) do
    sql_op = if op == "match", do: "~", else: "~*"

    case f.modifier do
      nil ->
        {ph, state} = bind(f.value, :text, state)
        {"#{col} #{sql_op} #{ph}", state}

      quant when quant in ["any", "all"] ->
        {ph, state} = bind(f.value, array_of(:text), state)
        {"#{col} #{sql_op} #{String.upcase(quant)}(#{ph})", state}

      _other ->
        unknown_quantifier()
    end
  end

  # IS DISTINCT FROM
  defp operator_sql("isdistinct", col, f, state) do
    {ph, state} = bind(f.value, coltype(f, state), state)
    {"#{col} IS DISTINCT FROM #{ph}", state}
  end

  # Full text search
  defp operator_sql(op, col, f, state) when op in ~w(fts plfts phfts wfts) do
    fn_name =
      case op do
        "fts" -> "to_tsquery"
        "plfts" -> "plainto_tsquery"
        "phfts" -> "phraseto_tsquery"
        "wfts" -> "websearch_to_tsquery"
      end

    {ph, state} = bind(f.value, :text, state)

    query =
      case f.modifier do
        nil -> "#{fn_name}(#{ph})"
        lang -> "#{fn_name}(#{pg_literal(lang)}::regconfig, #{ph})"
      end

    {"#{fts_operand(col, f, state)} @@ #{query}", state}
  end

  # Array/range structural operators. Cast the bound param to the column type.
  defp operator_sql(op, col, f, state) when op in ~w(cs cd ov sl sr nxr nxl adj) do
    {ph, state} = bind(f.value, coltype(f, state), state)
    {"#{col} #{range_op(op)} #{ph}", state}
  end

  defp operator_sql(_op, _col, _f, _state), do: throw({:bad_request, :unknown_operator})

  # `eq(foo).1`: the only quantifiers are `any` and `all` (`pQuantifier`,
  # `QueryParams.hs`); anything else is a filter that does not parse.
  defp unknown_quantifier, do: throw({:bad_request, :unknown_operator})

  # `fts` does not require a tsvector operand: PostgREST sets `cfToTsVector` on
  # the field of every fts-family filter whose BASE type is not already
  # `tsvector` and `pgFmtField` then emits `to_tsvector(<field>)` around it. The
  # exemption keys on the base type, so a DOMAIN over tsvector (however deeply
  # nested) and a computed field returning tsvector are both left alone (cases
  # 10229/10230/10228), while text and jsonb columns are wrapped (10220/10221).
  # A `(language)` modifier configures the coercion as well as the tsquery
  # constructor — it is consumed twice (cases 10222/10223).
  defp fts_operand(col_sql, f, state) do
    if fts_base_type(f, state) == "tsvector" do
      col_sql
    else
      case f.modifier do
        nil -> "to_tsvector(#{col_sql})"
        lang -> "to_tsvector(#{pg_literal(lang)}::regconfig, #{col_sql})"
      end
    end
  end

  # A json path yields text/jsonb, never tsvector, so it always coerces.
  defp fts_base_type(%{json_path: [_ | _]}, _state), do: nil
  defp fts_base_type(%{column: col}, %State{relation: rel}), do: field_base_type(rel, col)

  defp cmp("eq"), do: "="
  defp cmp("neq"), do: "<>"
  defp cmp("gt"), do: ">"
  defp cmp("gte"), do: ">="
  defp cmp("lt"), do: "<"
  defp cmp("lte"), do: "<="

  defp like_sql("like"), do: "LIKE"
  defp like_sql("ilike"), do: "ILIKE"

  defp range_op("cs"), do: "@>"
  defp range_op("cd"), do: "<@"
  defp range_op("ov"), do: "&&"
  defp range_op("sl"), do: "<<"
  defp range_op("sr"), do: ">>"
  defp range_op("nxr"), do: "&<"
  defp range_op("nxl"), do: "&>"
  defp range_op("adj"), do: "-|-"

  defp like_value(v), do: v |> dequote() |> String.replace("*", "%")

  # PostgREST allows a filter literal to be wrapped in double quotes to protect
  # the reserved characters `( ) , .` inside the value; the quotes are stripped
  # before the value is used (AndOrParamsSpec "eq/like can have quotes", cases
  # 1171/1172). Only a fully-wrapped `"..."` is unquoted; an inner `""` escape is
  # collapsed to a single `"`.
  defp dequote(<<?", _::binary>> = v) do
    if String.length(v) >= 2 and String.ends_with?(v, "\"") do
      v |> String.slice(1..-2//1) |> String.replace("\"\"", "\"")
    else
      v
    end
  end

  defp dequote(v), do: v

  # ---- order ---------------------------------------------------------------

  # Every term is qualified with the name the FROM source answers to (`qualifier`),
  # as `pgFmtOrderTerm` does. A bare `ORDER BY "name"` is resolved against the
  # OUTPUT columns first, so `select=name:full_name&order=name` sorted by
  # `full_name`, the column the alias renamed, instead of by `name` (#179).
  defp build_order([], _relation, _qualifier), do: ""

  defp build_order(terms, relation, qualifier) do
    " ORDER BY " <>
      Enum.map_join(terms, ", ", fn t ->
        dir = if t.dir == :desc, do: " DESC", else: " ASC"
        order_column(t, relation, qualifier) <> dir <> order_nulls(t.nulls)
      end)
  end

  defp order_column(t, relation, nil), do: column_expr(t.column, t.json_path, relation)

  defp order_column(t, relation, qualifier),
    do: column_expr_aliased(t.column, t.json_path, qualifier, relation)

  defp order_nulls(:first), do: " NULLS FIRST"
  defp order_nulls(:last), do: " NULLS LAST"
  defp order_nulls(:default), do: ""

  # ---- limit / offset ------------------------------------------------------

  defp build_limit(plan, state) do
    {limit_sql, state} =
      case plan.limit do
        nil -> {"", state}
        n -> {" LIMIT #{n}", state}
      end

    {offset_sql, state} =
      case plan.offset do
        nil -> {"", state}
        0 -> {"", state}
        n -> {" OFFSET #{n}", state}
      end

    {limit_sql <> offset_sql, state}
  end

  # ---- parameter binding ---------------------------------------------------

  # Render a user value for SQL.
  #
  #   * For text/untyped comparisons we use a real bound parameter (`$n`).
  #   * When the value must carry a Postgres type (ranges, arrays, numeric/typed
  #     comparisons, quantifier arrays), we emit `($n::text)::<type>` — the
  #     inner cast pins the parameter's inferred type to text (a bare
  #     `$n::<type>` would make PostgreSQL type the parameter itself, and the
  #     driver would then have to binary-encode the raw string as that type),
  #     and the outer cast coerces it server-side via PostgreSQL's
  #     I/O-conversion casts, which accept exactly the same input (and raise
  #     exactly the same errors) as an unknown `'<v>'::<type>` literal.
  #     Binding instead of inlining keeps the SQL text identical across
  #     requests that differ only in filter values, which is what makes the
  #     `db_prepared_statements` cache (and PostgreSQL's plan cache)
  #     effective — and it is what PostgREST executes (`"id" = $1`). Only the
  #     (validated) column type is templated into the SQL.
  def bind(value, type, %State{} = state) when type in [nil, :text] do
    n = state.count + 1
    {"$#{n}", %{state | count: n, params: [to_param(value) | state.params]}}
  end

  #
  #     The type is cast WITHOUT its modifier (`unmodified_type/1`): the value
  #     is to be compared as the client sent it, not as it would be stored.
  def bind(value, type, %State{} = state) do
    n = state.count + 1

    {"($#{n}::text)::#{quote_type(unmodified_type(type))}",
     %{state | count: n, params: [to_param(value) | state.params]}}
  end

  @doc """
  A catalog type (`format_type(atttypid, atttypmod)`) with its modifier removed:
  `character varying(3)` → `character varying`, `numeric(10,2)[]` → `numeric[]`,
  `timestamp(3) without time zone` → `timestamp without time zone`.

  This is the type to cast a request's value to. An EXPLICIT cast to a type
  with a modifier coerces the value to the modifier without complaint — it
  truncates a string, rounds a number, drops bits — so casting to
  `character varying(3)` would compare `abcdef` as `abc`, and store it as `abc`
  too. Cast to the bare type, a value is compared as sent; and when it is
  written, it reaches the column through an assignment, which enforces the
  modifier and raises (`22001`, `22003`, `22026`) when the value does not fit —
  what PostgREST's `json_to_recordset` does through the type's input function.

  Two bare names do not mean "any length": `character` is `character(1)` and
  `bit` is `bit(1)`. Those become `bpchar` and `varbit`, which compare with and
  assign to their fixed-length forms as expected. A parenthesis inside a quoted
  type name is part of the name, not a modifier.
  """
  @spec unmodified_type(String.t()) :: String.t()
  def unmodified_type(type) when is_binary(type) do
    case drop_modifiers(type, [], false) do
      "character" <> rest when rest == "" or binary_part(rest, 0, 1) == "[" -> "bpchar" <> rest
      "bit" <> rest when rest == "" or binary_part(rest, 0, 1) == "[" -> "varbit" <> rest
      "interval " <> fields -> "interval" <> array_suffix(fields)
      bare -> bare
    end
  end

  # `interval hour`, `interval day to second`: the fields restriction is a
  # modifier written without parentheses, and a cast to it drops the rest of
  # the value (`02:03:04` compared as `02:00:00`).
  defp array_suffix(fields) do
    case :binary.match(fields, "[") do
      {at, _} -> binary_part(fields, at, byte_size(fields) - at)
      :nomatch -> ""
    end
  end

  # Copy `type`, skipping each `( … )` that is outside double quotes. A doubled
  # quote inside a quoted name toggles twice, so it reads as still inside.
  defp drop_modifiers(<<?", rest::binary>>, acc, quoted?),
    do: drop_modifiers(rest, [?" | acc], not quoted?)

  defp drop_modifiers(<<?(, rest::binary>>, acc, false) do
    case :binary.split(rest, ")") do
      [_modifier, after_modifier] -> drop_modifiers(after_modifier, acc, false)
      [_unclosed] -> drop_modifiers(rest, [?( | acc], false)
    end
  end

  defp drop_modifiers(<<char, rest::binary>>, acc, quoted?),
    do: drop_modifiers(rest, [char | acc], quoted?)

  defp drop_modifiers(<<>>, acc, _quoted?), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  # `nil` is SQL NULL (a JSON `null` RPC argument), never the empty string
  # `to_string/1` would make of it.
  defp to_param(nil), do: nil
  defp to_param(value) when is_binary(value), do: value
  defp to_param(value), do: to_string(value)

  # ---- helpers -------------------------------------------------------------

  # The Postgres type of a filter's left-hand-side expression. With a json path,
  # the type follows the last arrow: `->>` yields text, `->` yields jsonb — so a
  # comparison value binds/casts to that, NOT to the json/jsonb column's base
  # type (cases 1173/1174/1176/1179). Without a path it is the column type.
  defp coltype(%{json_path: [_ | _] = path}, %State{}) do
    case List.last(path) do
      {:arrow_text, _} -> :text
      {:arrow, _} -> "jsonb"
    end
  end

  # A computed field has a type too — its function's return type. Treating it
  # as text bound a bare `$n`, which PostgreSQL then typed from the function
  # (`age(people) > $1` makes `$1` an integer) and the driver could not encode
  # the request's string as.
  defp coltype(%{column: col}, %State{relation: rel}) do
    case Enum.find(rel.columns, &(&1.name == col)) do
      %{} = column -> value_type(column)
      _ -> computed_type(rel, col)
    end
  end

  @doc """
  The type a request's value for `column` is cast to.

  For a DOMAIN over a built-in type that is the base type, not the domain. An
  explicit cast to a domain applies the modifier of its base type without a
  word, exactly as a cast to `varchar(3)` does, so `code=eq.abcdef` on a
  `varchar(3)` domain matched `abc` and an insert stored `abc`: #177 over
  again, one level down. Cast to the bare base type, a value is compared as
  sent, and on a write it reaches the column through an assignment to the
  domain, which enforces the modifier and the domain's own constraints.
  `base_type` is the column's own type for everything else.
  """
  @spec value_type(map()) :: String.t()
  def value_type(%{base_type: base}) when is_binary(base), do: base
  def value_type(%{type: type}), do: type

  defp computed_type(%Relation{computed_column_types: types}, col) when is_map(types),
    do: Map.get(types, col, :text)

  defp computed_type(_rel, _col), do: :text

  # Bind a comparison value for filter `f`. When the filter's column is a DOMAIN
  # with a `text AS <domain>` cast (a data representation), the raw query-string
  # value is parsed through that function (`textfn($n)`) instead of being coerced
  # to the column type — a plain `'<v>'::<domain>` cast would strip the domain to
  # its base type and bypass the parser (cases 1808/1810). Without a text parser
  # the value reaches the base type as usual (case 1809 errors on the base type).
  defp bind_filter_value(%{column: col, json_path: []} = _f, value, %State{relation: rel} = state)
       when not is_nil(rel) do
    case text_rep_fn(rel, col) do
      {schema, name} ->
        {ph, state} = bind(value, :text, state)
        {"#{quote_ident(schema)}.#{quote_ident(name)}(#{ph})", state}

      nil ->
        bind(value, coltype(%{column: col}, state), state)
    end
  end

  defp bind_filter_value(f, value, state) do
    bind(value, coltype(f, state), state)
  end

  defp array_of(:text), do: "text[]"
  defp array_of(type) when is_binary(type), do: type <> "[]"
  defp array_of(_), do: "text[]"

  # `relation` is mandatory on purpose: it is what decides whether a json path
  # addresses the column directly or through `to_jsonb/1` (PostgREST's
  # `cfToJson`). A default would let a new call site silently fall back to the
  # pre-v16 behavior of never converting; omitting it is a compile error
  # instead. Pass nil explicitly when the relation genuinely is not known.
  def column_expr(col, path, relation),
    do: column_expr_base(quote_ident(col), path, relation, col)

  def column_expr_aliased(col, path, al, relation),
    do: column_expr_base("#{quote_ident(al)}.#{quote_ident(col)}", path, relation, col)

  defp column_expr_base(base_col, [], _relation, _col), do: base_col

  defp column_expr_base(base_col, path, relation, col) do
    {init, [last]} = Enum.split(path, length(path) - 1)

    base =
      Enum.reduce(init, json_base(base_col, relation, col), fn {_kind, key}, acc ->
        "#{acc}->#{pg_literal_or_index(key)}"
      end)

    {kind, key} = last
    arrow = if kind == :arrow_text, do: "->>", else: "->"
    "(#{base}#{arrow}#{pg_literal_or_index(key)})"
  end

  # PostgREST's `cfToJson` (Plan.resolveTypeOrUnknown): a json path is applied
  # to the bare column only when the column's nominal type is already
  # `json`/`jsonb` — that keeps json indexes usable (PostgREST#2594). Every
  # other type (composite, array, tsvector, …) is converted first, so
  # `to_jsonb(col)->key` addresses a composite field or an array item with the
  # same arrow syntax (SqlFragment.pgFmtField). A column the relation does not
  # know (or an unknown relation) keeps the bare reference.
  defp json_base(base_col, nil, _col), do: base_col

  defp json_base(base_col, relation, col) do
    type =
      if computed_field?(relation, col) do
        Map.get(relation.computed_column_types, col)
      else
        case Enum.find(relation.columns, &(&1.name == col)) do
          %{type: type} -> type
          nil -> nil
        end
      end

    case type do
      nil -> base_col
      t when t in ["json", "jsonb"] -> base_col
      _other -> "to_jsonb(#{base_col})"
    end
  end

  defp pg_literal_or_index(key) do
    if Regex.match?(~r/^-?\d+$/, key), do: key, else: pg_literal(key)
  end

  # PostgREST's `pListVal` keeps every element it parses, blanks included, and
  # only the *wholly* empty list — the single blank element `[""]` produced by
  # `in.()` / `in.(   )` — collapses to `= ANY('{}')` (SqlFragment `In vals`).
  # A blank beside real values therefore survives into the array literal and is
  # rejected by the column type (`22P02`, case 10205 vs 10200-10204).
  defp parse_in_list(value) do
    value
    |> String.trim()
    |> strip_parens()
    |> split_csv()
    |> Enum.map(&unquote_value/1)
    |> case do
      [""] -> []
      list -> list
    end
  end

  defp strip_parens("(" <> rest) do
    if String.ends_with?(rest, ")"), do: String.slice(rest, 0..-2//1), else: rest
  end

  defp strip_parens(s), do: s

  defp split_csv(""), do: []

  defp split_csv(str) do
    str
    |> Bier.QueryParser.split_top_commas()
    |> Enum.map(&String.trim/1)
  end

  defp unquote_value(<<?", _::binary>> = v) do
    if String.ends_with?(v, "\""), do: String.slice(v, 1..-2//1), else: v
  end

  defp unquote_value(v), do: v

  def qrel(%Relation{schema: schema, name: name}) do
    "#{quote_ident(schema)}.#{quote_ident(name)}"
  end

  def quote_ident(ident) do
    "\"" <> String.replace(ident, "\"", "\"\"") <> "\""
  end

  # A request's cast: a type name that starts with a letter or underscore and
  # continues with letters, digits, `_`, spaces, `.` (a schema-qualified type),
  # `[`/`]` (an array) and fully-formed digit-list modifiers (`(4,2)`). No `"`:
  # a single unbalanced double quote would flip the quoting of everything after
  # it in the statement, turning the next quoted identifier — an alias a
  # request can fill with arbitrary text — into raw SQL.
  @request_cast ~r/\A[A-Za-z_](?:[A-Za-z0-9_ \[\].]|\(\d+(?:,\d+)*\))*\z/

  @doc """
  Apply a request's `select=<field>::<type>` cast to `expr`.

  The cast is the one piece of a `select` that reaches the statement as text
  rather than as a quoted identifier or a bound parameter, so two things have
  to hold, and both do here:

    * the type is validated against `@request_cast`, which admits no double
      quote, no quote of any other kind, no comment and no statement
      terminator, and parentheses only as a digit-list modifier;
    * it is rendered as `CAST(<expr> AS <type>)` — upstream's
      `pgFmtApplyCast` shape — never as an open-ended `<expr>::<type>` suffix.
      Inside `CAST( … AS … )` PostgreSQL's grammar accepts a type name and
      nothing else, and the closing parenthesis is ours, so whatever follows
      the type name in the request (`text from pg_roles union all select …`
      is all letters and spaces) is a syntax error instead of more SQL.

  Throws `{:bad_request, :bad_cast}` (HTTP 400) for anything else. Types that
  come from the catalog, not from a request, go through `quote_type/1`.
  """
  @spec apply_cast(String.t(), String.t()) :: String.t()
  def apply_cast(expr, type) when is_binary(type) do
    if Regex.match?(@request_cast, type) do
      "CAST(#{expr} AS #{type})"
    else
      throw({:bad_request, :bad_cast})
    end
  end

  # An INTROSPECTED type (`format_type/2` output reaching `bind/3`): array,
  # range, qualified and quoted forms, plus a type modifier (`numeric(4,2)`,
  # `character varying(255)`, `timestamp(3) without time zone`). It is trusted
  # catalog output, validated for shape anyway. A `(...)` group is allowed only
  # as a fully-formed digit list — `(\d+(,\d+)*)`. Never pass a request's cast
  # through here: this admits a quoted name, and the result is rendered as an
  # open `::<type>` suffix — see `apply_cast/2`.
  #
  # A quoted name is taken whole, whatever is between its quotes (`""` being a
  # quote): `format_type` quotes every name that is not plain lower-case ASCII,
  # so `"my-status"`, `"größe"` and `"with$dollar"` all arrive that way, and a
  # quoted identifier cannot end before its closing quote. The check used to
  # allow the quote character and then refuse what such names contain, which
  # made every filter on a column of such a type a 400 (#180).
  @introspected_type ~r/\A(?:"(?:[^"]|"")*"|[A-Za-z0-9_ \[\].]|\(\d+(?:,\d+)*\))+\z/u

  def quote_type(type) do
    if Regex.match?(@introspected_type, type) do
      type
    else
      throw({:bad_request, :bad_cast})
    end
  end

  def pg_literal(str) do
    "'" <> String.replace(str, "'", "''") <> "'"
  end

  # ---- data representations ------------------------------------------------

  @doc """
  The read-representation cast function (`<domain> AS json`) for a column, as a
  `{schema, function}` tuple, or `nil` when the column has no such cast.

  PostgREST applies this cast in the SELECT list so the column's JSON output is
  produced by the user-defined representation rather than the base type's
  default rendering. PostgreSQL strips a domain to its base type for a plain
  `CAST(col AS json)`, so the cast function is invoked by name instead.
  """
  def read_rep_fn(rel, col) do
    case Enum.find(rel.columns, &(&1.name == col)) do
      %{data_rep: %{read: {_, _} = fn_ref}} -> fn_ref
      _ -> nil
    end
  end

  @doc """
  The query-string filter parser (`text AS <domain>`) for a column, as a
  `{schema, function}` tuple, or `nil`. When present, a filter value is parsed
  through this function before comparison (cases 1808/1810).
  """
  def text_rep_fn(rel, col) do
    case Enum.find(rel.columns, &(&1.name == col)) do
      %{data_rep: %{text: {_, _} = fn_ref}} -> fn_ref
      _ -> nil
    end
  end

  @doc """
  The body-value parser (`json AS <domain>`) for a column, as a
  `{schema, function}` tuple, or `nil`. When present, a JSON body value is
  parsed through this function on write (cases 1811-1813).
  """
  def write_rep_fn(rel, col) do
    case Enum.find(rel.columns, &(&1.name == col)) do
      %{data_rep: %{write: {_, _} = fn_ref}} -> fn_ref
      _ -> nil
    end
  end

  @doc """
  Wrap a column value expression in its read-representation cast function when
  the column has one, so its JSON output uses the registered representation.
  Returns `expr` unchanged when there is no read cast. The result is a `json`
  value (which `to_jsonb`/`json_build_object` embed directly).
  """
  def apply_read_rep(expr, rel, col) do
    case read_rep_fn(rel, col) do
      {schema, name} -> "#{quote_ident(schema)}.#{quote_ident(name)}(#{expr})"
      nil -> expr
    end
  end
end
