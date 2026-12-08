defmodule Bier.Mutation do
  @moduledoc """
  Write pipeline for `POST` / `PATCH` / `PUT` / `DELETE` on a relation.

  Mirrors PostgREST's mutation semantics:

    * `POST`   — `INSERT ... RETURNING`, optionally `ON CONFLICT` for upsert
      (`Prefer: resolution=merge-duplicates|ignore-duplicates`,
      `?on_conflict=`).
    * `PATCH`  — `UPDATE ... WHERE <filters> RETURNING`, honoring the request's
      column filters.
    * `DELETE` — `DELETE ... WHERE <filters> RETURNING`.
    * `PUT`    — single-row upsert keyed by the request's PK filter
      (`INSERT ... ON CONFLICT (<pk>) DO UPDATE`).

  Row values arrive as a JSON payload, bound once as the text the client sent
  and read into typed columns by Postgres' `json_to_record(set)`
  (`body_source/4`), so a string like `"{1,2,3}"` or a JSON array coerces to
  `integer[]` exactly as PostgREST does; user data is never interpolated.
  (`PATCH` still extracts each column from a re-encoded `jsonb` body,
  `set_clause/4`.) The `?columns=` param selects which payload
  keys become target columns (others are ignored); `Prefer: missing=default`
  fills the column DEFAULT for keys a row omits.

  The `Prefer: return=` token selects the response shape, and with it what the
  statement asks the database to return (`returning_sql/1`): nothing but a
  marker to count for `return=minimal` and for no preference — so a role that
  may write a table and not read it can still write it — and otherwise the
  columns `?select=` names plus the key, or every column. What is then read
  back from that is `returning/3`: the rows, the key for a `Location`, or
  only the count.
  `Preference-Applied` echoes the honored tokens in PostgREST's canonical order.
  """

  import Plug.Conn

  alias Bier.MediaType
  alias Bier.Plugs.ActionController
  alias Bier.Plugs.Warning
  alias Bier.QueryExecutor
  alias Bier.Render

  defmodule Write do
    @moduledoc false
    # Everything the execution/response pipeline needs to know about one write
    # request, bundled so it can be threaded as a single value instead of a
    # dozen positional arguments.
    #
    #   * `mutation`  — `:insert | :update | :delete | :put`, or
    #     `{:upsert, conflict_cols}`. `:put` and `{:upsert, _}` decide
    #     200-vs-201 by pre-existence (`existed?/3`).
    #   * `body`      — the request body (`Bier.Mutation.Body`), `nil` for a
    #     DELETE. The pre-existence probe reads it as the write does.
    #   * `ok_status` — the success status before GUC/pre-existence overrides.
    #   * `returning` — what is read back from the statement:
    #     `:representation`, `:key` or `:count` (`returning/3` below).
    defstruct [:config, :relation, :plan, :media, :pref, :mutation, :body, :ok_status, :returning]
  end

  defmodule Body do
    @moduledoc false
    # A write's request body.
    #
    #   * `rows`  — the decoded elements: their keys, the shape checks and
    #     PUT's match against the URL. Never written.
    #   * `raw`   — the JSON text bound as the statement's body parameter and
    #     read by PostgreSQL. `nil` only for a CSV or form body between
    #     `parse_body/2` and `with_raw/1`.
    #   * `shape` — `:object` or `:array`, what `raw` is at its top level.
    defstruct rows: [], raw: nil, shape: :array
  end

  @doc "Handle a mutation request after media negotiation."
  def handle(conn, config, relation, media) do
    case conn.method do
      "POST" -> insert(conn, config, relation, media)
      "PATCH" -> update(conn, config, relation, media)
      "PUT" -> put(conn, config, relation, media)
      "DELETE" -> delete(conn, config, relation, media)
      _ -> {:error, :method_not_allowed}
    end
  end

  @doc """
  The request-level checks of a relation request that do not need the relation:
  `:ok`, or the error the request fails with before its preferences are judged.

  Upstream runs these in `ApiRequest.userApiRequest`, ahead of the
  `handling=strict` guard (`Bier.Preferences.validate/1`): `getRanges` refuses a
  PUT carrying `limit`/`offset` (PGRST114) and `getPayload` parses the body of
  every mutation but a DELETE (PGRST102). A read has neither. `plan` is the
  parsed query string — the payload's shape rules depend on `?columns=`.
  """
  @spec validate_request(Plug.Conn.t(), map()) :: :ok | {:error, term()}
  def validate_request(%Plug.Conn{method: "PUT"}, plan) when plan.has_limit or plan.has_offset,
    do: {:error, :put_limit_offset}

  def validate_request(%Plug.Conn{method: method} = conn, plan)
      when method in ["POST", "PATCH", "PUT"] do
    with {:ok, _body} <- parse_body(conn, plan), do: :ok
  end

  def validate_request(_conn, _plan), do: :ok

  # ---- INSERT --------------------------------------------------------------

  defp insert(conn, config, relation, media) do
    with {:ok, plan} <- ActionController.parse(conn, config),
         {:ok, body} <- parse_body(conn, plan),
         {:ok, columns} <- resolve_columns(body_columns(conn, plan), body.rows, relation) do
      body = with_raw(body)
      pref = preferences(conn, relation, plan)

      # An empty payload (`[]`) is not special: the statement runs, inserts
      # nothing, and the role still needs the privilege to insert. It used to
      # be answered 201 without the database being asked (#180).
      mutation = insert_mutation(relation, plan, pref)
      write = %Write{write(config, relation, plan, media, pref, mutation, 201) | body: body}
      {sql, params} = insert_sql(relation, columns, body, plan, pref, returning_sql(write))
      run(conn, write, sql, params)
    end
  end

  # A plain insert is tagged `:insert`. An upsert (resolution honored) is tagged
  # `{:upsert, conflict_cols}` so `existed?/3` can detect whether every row
  # already existed (=> 200 instead of 201).
  defp insert_mutation(relation, plan, %{resolution: res}) when res != nil do
    {:upsert, conflict_columns(relation, plan)}
  end

  defp insert_mutation(_relation, _plan, _pref), do: :insert

  # ---- UPDATE --------------------------------------------------------------

  defp update(conn, config, relation, media) do
    with {:ok, plan} <- ActionController.parse(conn, config),
         {:ok, body} <- parse_body(conn, plan),
         {:ok, columns} <- resolve_columns(body_columns(conn, plan), body.rows, relation) do
      pref = preferences(conn, relation, plan)
      row = single_row(body.rows)

      # An empty object body (no columns) is a no-op: PostgREST returns 204 with
      # Content-Range */* and runs no UPDATE.
      if columns == [] do
        respond_empty_update(conn, pref)
      else
        {set_sql, body_sql, params} = set_clause(columns, row, relation, pref.missing)
        {where_sql, params} = where_clause(plan.filters, relation, params)
        write = write(config, relation, plan, media, pref, :update, 200)

        # `RETURNING` names the target explicitly (`returning_sql/1`): with a
        # FROM item in play a bare `*` would also project `pgrst_body`'s columns
        # into the CTE the representation query reads.
        sql =
          "UPDATE #{qrel(relation)} SET #{set_sql}#{body_sql}#{where_sql} " <>
            returning_sql(write)

        run(conn, write, sql, params)
      end
    end
  end

  # ---- DELETE --------------------------------------------------------------

  defp delete(conn, config, relation, media) do
    with {:ok, plan} <- ActionController.parse(conn, config) do
      pref = preferences(conn, relation, plan)
      {where_sql, params} = where_clause(plan.filters, relation, [])
      write = write(config, relation, plan, media, pref, :delete, 200)
      sql = "DELETE FROM #{qrel(relation)}#{where_sql} " <> returning_sql(write)
      run(conn, write, sql, params)
    end
  end

  # ---- PUT (single-row upsert) ---------------------------------------------

  defp put(conn, config, relation, media) do
    with {:ok, plan} <- ActionController.parse(conn, config),
         :ok <- validate_put(plan, relation),
         {:ok, body} <- parse_body(conn, plan),
         {:ok, columns} <- resolve_columns(body_columns(conn, plan), body.rows, relation),
         :ok <- put_match(plan, body.rows, relation) do
      body = with_raw(body)
      pref = preferences(conn, relation, plan)

      write = %Write{write(config, relation, plan, media, pref, :put, 200) | body: body}
      {sql, params} = upsert_sql(relation, columns, body, plan, pref, returning_sql(write))
      run(conn, write, sql, params)
    end
  end

  # PUT requires the filter to be exactly the PK columns with `eq`, no
  # limit/offset, and the table must have a PK.
  defp validate_put(plan, _relation) when plan.has_limit or plan.has_offset,
    do: {:error, :put_limit_offset}

  defp validate_put(_plan, %{primary_key: []}), do: {:error, :put_pk_filter}

  defp validate_put(plan, %{primary_key: pk}) do
    filter_cols =
      Enum.map(plan.filters, fn
        %{column: col, op: "eq", negate: false, json_path: []} -> col
        _ -> :__bad__
      end)

    if :__bad__ in filter_cols or Enum.sort(filter_cols) != Enum.sort(pk) do
      {:error, :put_pk_filter}
    else
      :ok
    end
  end

  # Whether exactly one element of a PUT's body names the URL's key.
  #
  # PostgREST does not reject a multi-element payload: `mutatePlanToQuery` hangs
  # the URL's primary-key `eq` filters off the INSERT's own SELECT as
  # `putConditions` (`QueryBuilder.hs#L125`), so payload elements whose key does
  # not match the URL are simply never written. It then requires the statement to
  # have affected exactly one row — `failPut` raises `PutMatchingPkError`
  # (PGRST115) for any other count (`MainTx.hs#L205-L214`). Bier does both: the
  # statement reads the whole body under the same conditions (`upsert_sql/6`),
  # and `enforce_put/2` refuses any count but one. This check answers PGRST115
  # before the database is asked, for a body that names the URL's key zero
  # times or more than once as it is decoded here.
  #
  # The MORE-THAN-ONCE half is an APPROXIMATION, not mirrored behavior (#102).
  # Upstream has no up-front check: it attempts every matching element and the
  # write itself fails — two elements carrying the same primary key hit the
  # unique index (`23505`), or `ON CONFLICT` collides with itself and raises
  # `21000`. Bier returns PGRST115 before touching the database, which is a
  # better-shaped error for the same request but a different SQLSTATE and
  # message. Nothing in the frozen suite pins that case; if a case ever does,
  # this is the branch to revisit.
  defp put_match(plan, rows, relation) do
    url_pk = Map.new(plan.filters, fn %{column: col, value: v} -> {col, v} end)

    case Enum.count(rows, &put_row_matches?(&1, relation.primary_key, url_pk)) do
      1 -> :ok
      _none_or_many -> {:error, :put_pk_mismatch}
    end
  end

  defp put_row_matches?(row, pk, url_pk) when is_map(row) do
    Enum.all?(pk, fn col -> same_value?(Map.get(row, col), Map.get(url_pk, col)) end)
  end

  defp put_row_matches?(_row, _pk, _url_pk), do: false

  # The URL filter value is always a string; the payload value is whatever JSON
  # carried, so compare on the rendered text (as the SQL comparison does after
  # the body column is coerced to the PK's type).
  #
  # A key the payload does not carry, or carries as null, matches nothing — in
  # SQL it is `NULL = '<url value>'`. Rendering it as the empty string made it
  # equal to `?id=eq.`, and the row was then written under a generated key for
  # a URL that names a different one (#180).
  defp same_value?(nil, _url), do: false
  defp same_value?(payload, url), do: text_value(payload) == text_value(url)

  defp text_value(value) when is_binary(value), do: value
  defp text_value(value) when is_number(value) or is_boolean(value), do: to_string(value)
  defp text_value(value), do: Bier.json_library().encode!(value)

  # ---- shared execution ----------------------------------------------------

  defp write(config, relation, plan, media, pref, mutation, ok_status) do
    %Write{
      config: config,
      relation: relation,
      plan: plan,
      media: media,
      pref: pref,
      mutation: mutation,
      ok_status: ok_status,
      returning: returning(pref, mutation_kind(mutation), relation)
    }
  end

  # What a write has to get back from the database, by what its response is
  # made of:
  #
  #   * `:representation` — `Prefer: return=representation`: the rows.
  #   * `:key` — an insert under `Prefer: return=headers-only`, into a relation
  #     that has a primary key: the key, for the `Location` header.
  #   * `:count` — everything else: how many rows were written, and no more.
  #
  # That is what is READ BACK. What the statement returns is `returning_sql/1`:
  # nothing for `return=minimal` and for no preference, and for the other two
  # the columns `?select=` names plus the key — upstream's
  # `inferColsEmbedNeeds readReq pkCols`, which it uses for `headers-only` as
  # much as for a representation. So `?select=nope` under `headers-only` is
  # the database's 42703 and writes nothing, as it is upstream.
  #
  # PostgREST's `mutatePlan` returns nothing for `return=minimal` and for no
  # preference (`returnings = []`, rendered as `RETURNING 1` by `returningF`).
  # Bier used to run `RETURNING *` and render every row as JSON whatever was
  # asked. That needs `SELECT` on every column, so a role with `INSERT` and
  # nothing else — the write-only table behind a contact form — was refused
  # with `42501`; and a `DELETE` of a large table built a JSON document of all
  # of it to throw away (#180).
  defp returning(%{return: :representation}, _kind, _relation), do: :representation
  defp returning(%{return: :headers_only}, :insert, %{primary_key: [_ | _]}), do: :key
  defp returning(_pref, _kind, _relation), do: :count

  # The statement's RETURNING clause. Every reference is qualified with the
  # target, which is also what keeps an UPDATE's `pgrst_body` columns out of it.
  defp returning_sql(%Write{pref: %{return: return}}) when return in [:minimal, :none],
    do: "RETURNING 1"

  defp returning_sql(%Write{relation: relation, plan: plan, pref: pref}) do
    case representation_columns(plan, relation, pref.return) do
      :all -> "RETURNING #{qrel(relation)}.*"
      columns -> "RETURNING " <> qualified_columns(relation, columns)
    end
  end

  defp qualified_columns(relation, columns),
    do: Enum.map_join(columns, ", ", &"#{qrel(relation)}.#{q(&1)}")

  # The columns a representation reads, when that can be told from the request
  # alone: a select list of plain columns (a JSON path or a cast is still its
  # column), ordered by plain columns. Then the role needs SELECT on those, the
  # key (upstream's `inferColsEmbedNeeds` adds it for the Location) and no
  # others.
  #
  # Everything else returns the whole row, as before: `*`, a computed field (a
  # function of the row), an aggregate, and any embed — the columns an embed
  # joins on are known only once its relationship is resolved.
  #
  # A selected name that is no column and no computed field is kept as it is
  # under `headers-only`: nothing reads the rows back there, so RETURNING is
  # the only place the database can refuse it (42703), as upstream's does. A
  # representation is read back, and its read reports the column itself.
  defp representation_columns(plan, relation, return) do
    real = MapSet.new(relation.columns, & &1.name)

    selectable =
      if return == :headers_only,
        do: fn name -> is_binary(name) and name not in relation.computed_columns end,
        else: &MapSet.member?(real, &1)

    with {:ok, selected} <- plain_columns(plan.select, selectable, &selected_column/1),
         {:ok, ordered} <- ordered_columns(plan, real, return),
         [_ | _] = columns <- Enum.uniq(selected ++ ordered ++ relation.primary_key) do
      columns
    else
      _ -> :all
    end
  end

  # The order shapes a body; with none to shape, it names no column to return.
  defp ordered_columns(_plan, _real, :headers_only), do: {:ok, []}

  defp ordered_columns(plan, real, _return),
    do: plain_columns(plan[:order] || [], &MapSet.member?(real, &1), &ordered_column/1)

  defp plain_columns(nodes, plain?, name) when is_list(nodes) do
    columns = Enum.map(nodes, name)
    if Enum.all?(columns, plain?), do: {:ok, columns}, else: :error
  end

  defp plain_columns(_nodes, _plain?, _name), do: :error

  defp selected_column(%{kind: :field, column: column}), do: column
  defp selected_column(_node), do: nil

  # A related order (`order=rel(col)`) carries `:relation`.
  defp ordered_column(%{relation: _}), do: nil
  defp ordered_column(%{column: column}), do: column
  defp ordered_column(_term), do: nil

  # Run the mutation. The statement is wrapped so that one round trip yields
  # the body (shaped by &select / embedding, when one was asked for), the count
  # of mutated rows for Content-Range, and the key for the Location header.
  #
  # The per-request auth context (role switch + request GUCs + db-pre-request)
  # is applied here exactly as it is for reads (`Bier.QueryExecutor.run/5`)
  # and RPC (`Bier.Rpc.exec/4`) — otherwise a write runs as the connecting role
  # with no `request.*` GUCs and no privilege check, a security gap (#73).
  defp run(conn, %Write{} = write, sql, params) do
    conn = Warning.record(conn, write.plan)
    relations = Bier.SchemaCache.relations(write.config.name)

    representation =
      Bier.ServerTiming.measure(:plan, fn ->
        QueryExecutor.build_representation(write.relation, write.plan, relations, {sql, params},
          format: MediaType.executor_format(write.media),
          returning: write.returning
        )
      end)

    # A select/embed shape the representation cannot render comes back as
    # `{:error, reason}`: PGRST127 for an aggregate inside a to-many spread,
    # PGRST108 for a filter on an unselected embed, PGRST118 for a related order
    # on a to-many. Thread it out to `FallbackController` so a mutation answers
    # with the same 400 the read path gives; matching on `{:ok, …}` raised a
    # MatchError and turned each of those into a 500.
    case representation do
      {:ok, wrapped, wparams} -> transact(conn, write, wrapped, wparams)
      {:error, _reason} = err -> err
    end
  end

  # The write itself, once the representation query is known to be renderable.
  defp transact(conn, %Write{} = write, wrapped, wparams) do
    pool = Bier.Registry.via(write.config.name, Postgrex)
    context = conn.assigns[:bier_auth]

    result =
      Bier.Cancellation.run(conn, write.config, fn ->
        Bier.ServerTiming.measure(:transaction, fn ->
          in_transaction(pool, context, write, wrapped, wparams)
        end)
      end)

    case result do
      {:ok, {:plan, rows}} -> Bier.Plan.render(conn, write.media, rows)
      {:ok, outcome} -> respond(conn, write, outcome)
      {:error, {:bier_rollback_ok, outcome}} -> respond(conn, write, outcome)
      {:error, :client_disconnected} = err -> err
      {:error, reason} -> map_write_error(context, reason)
    end
  end

  # `checked_out/1`: a pool with no connection to give RAISES out of
  # `Postgrex.transaction/3`; it is the request's error, to be answered.
  defp in_transaction(pool, context, write, wrapped, wparams) do
    QueryExecutor.checked_out(fn ->
      Postgrex.transaction(pool, fn tx -> run_execute(tx, context, write, wrapped, wparams) end)
    end)
  end

  # No auth configured for this request's schema: run the write as the
  # connecting role, unchanged.
  defp run_execute(tx, nil, write, wrapped, wparams),
    do: execute(tx, write, wrapped, wparams)

  # Auth configured: apply the role switch, request GUCs, and db-pre-request
  # hook before the write (mirrors `Bier.Auth.with_context/4` on the read/RPC
  # paths).
  defp run_execute(tx, context, write, wrapped, wparams) do
    Bier.Auth.with_context(tx, context, write.config, fn tx ->
      execute(tx, write, wrapped, wparams)
    end)
  end

  # `execute/4` threads the FULL `{:error, _}` tuple into `Postgrex.rollback/2`
  # (so the no-context path below can return `reason` unchanged as an
  # already-correctly-shaped `{:error, …}` term for `FallbackController`), so a
  # write-query failure surfaces here double-wrapped: `{:error,
  # %Postgrex.Error{}}`. A failure during the auth-context setup itself (role
  # switch / db-pre-request, raised from `Bier.Auth.with_context/4`) is NOT
  # double-wrapped. Match both shapes so an anonymous `42501` maps to 401
  # (mirroring the read/RPC paths) regardless of where in the transaction it
  # originated; anything else (including a Postgrex error with no auth
  # context) passes through unchanged.
  defp map_write_error(context, {:error, %Postgrex.Error{} = err}) when context != nil,
    do: Bier.Auth.map_error(context, err)

  defp map_write_error(context, %Postgrex.Error{} = err) when context != nil,
    do: Bier.Auth.map_error(context, err)

  defp map_write_error(_context, reason), do: reason

  # `application/vnd.pgrst.plan` asks for the write's plan INSTEAD of the write.
  # The statement is wrapped in `EXPLAIN` exactly as a read's or a call's is
  # (`Bier.Plan.explain_sql/2`; upstream's `mtSnippet` applies `explainF` to
  # every main statement alike), and `EXPLAIN` without `ANALYZE` plans without
  # executing, so nothing is written. It still runs inside the request's
  # transaction, so it is planned — and refused — as the request's role.
  # Nothing else of `execute/4` applies: there are no rows to cap or coerce,
  # and no pre-existence to probe.
  defp execute(tx, %Write{media: %MediaType{symbol: :plan} = media}, wrapped, wparams) do
    case Postgrex.query(tx, Bier.Plan.explain_sql(media, wrapped), wparams) do
      {:ok, %Postgrex.Result{rows: rows}} -> {:plan, rows}
      {:error, _} = err -> Postgrex.rollback(tx, err)
    end
  end

  # Run the wrapped representation query inside the per-request transaction and
  # collect the response payload: body/count/meta from the CTE, the PUT/upsert
  # pre-existence flag, and the response GUCs.
  defp execute(tx, %Write{} = write, wrapped, wparams) do
    cache? = write.config.db_prepared_statements

    # pg-safeupdate parity: when this table is configured "safe", an UPDATE
    # or DELETE without a filter must raise 21000.
    maybe_enable_safeupdate(tx, write)

    # For PUT, distinguish insert (201) from replace (200) by whether the PK
    # already existed before the upsert.
    existed = existed?(tx, write, cache?)

    # The request's main statement (log-query); the safeupdate guard and the
    # PUT-existence probe above are internal bookkeeping and stay unlogged.
    Bier.RequestLog.record(wrapped)

    case Postgrex.query(tx, wrapped, wparams, Bier.StatementCache.opts(cache?, wrapped)) do
      {:ok, %Postgrex.Result{rows: [[body, count, meta]]}} ->
        count = count || 0

        with :ok <- enforce_put(write.mutation, count),
             :ok <- enforce_max_affected(write.pref, count),
             :ok <- enforce_singular(write.media, count),
             # Read any response.headers / response.status GUC an INSTEAD OF
             # trigger set during the write, BEFORE the transaction ends
             # (the GUCs are transaction-local; a rollback would discard them).
             {:ok, guc} <- Bier.Guc.read(tx, cache?) do
          # The response is fully computed inside the transaction (the CTE's
          # RETURNING is already serialized into `body`). Under db-tx-end
          # :rollback we abort the transaction here, discarding the write but
          # returning the same response — see the conformance harness's
          # base_opts/0 (db_tx_end: :rollback) for why.
          outcome = %{body: body, count: count, meta: meta, existed: existed, guc: guc}
          finish_tx(tx, write.config, outcome)
        else
          {:error, _} = err -> Postgrex.rollback(tx, err)
        end

      {:error, _} = err ->
        Postgrex.rollback(tx, err)
    end
  end

  # End the per-request transaction. Under db-tx-end :rollback we abort it (the
  # response is already computed), so the write never persists; the transaction
  # then returns `{:error, {:bier_rollback_ok, payload}}`, handled above. Under
  # :commit we return the payload normally and the transaction commits.
  defp finish_tx(tx, %{db_tx_end: :rollback}, payload),
    do: Postgrex.rollback(tx, {:bier_rollback_ok, payload})

  defp finish_tx(_tx, _config, payload), do: payload

  # pg-safeupdate: tables whose name is in `config.db_safe_update_tables` get the
  # safeupdate guard for this transaction, so a filterless UPDATE/DELETE raises
  # SQLSTATE 21000 ("UPDATE/DELETE requires a WHERE clause"). We emulate the
  # extension with a session GUC check rather than loading it.
  defp maybe_enable_safeupdate(tx, %Write{config: config, relation: relation, plan: plan} = write) do
    kind = mutation_kind(write.mutation)

    if kind in [:update, :delete] and relation.name in safe_tables(config) and
         plan.filters == [] do
      verb = if kind == :delete, do: "DELETE", else: "UPDATE"
      raise_safeupdate(tx, verb)
    end

    :ok
  end

  defp raise_safeupdate(tx, verb) do
    sql = """
    DO $$ BEGIN
      RAISE SQLSTATE '21000' USING MESSAGE = '#{verb} requires a WHERE clause';
    END $$;
    """

    case Postgrex.query(tx, sql, []) do
      {:error, err} -> Postgrex.rollback(tx, {:error, err})
      _ -> :ok
    end
  end

  defp safe_tables(%{db_safe_update_tables: tables}) when is_list(tables), do: tables
  defp safe_tables(_config), do: []

  # Whether the rows a PUT or an upsert writes were all there before it, which
  # makes it a 200 where it would be a 201.
  #
  # A POST upsert: true only when EVERY element's conflict key already exists
  # (so nothing is inserted). One round trip whatever the body's size: the
  # probe reads the body through the same source the INSERT does
  # (`body_source/4`, so the key values cast exactly as they will on insert)
  # and ANDs a correlated EXISTS per element. The table gets an explicit alias
  # so `pgrst_body` can never resolve to it. Over no rows at all the answer is
  # true: nothing is there to be inserted, which is what `isInsertIfGTZero`
  # asks (an empty merge-duplicates upsert is a 200, case 1380).
  #
  # A PUT: whether the row the URL names exists, read from the URL's own key
  # filters.
  defp existed?(tx, %Write{mutation: {:upsert, [_ | _] = cols}} = write, cache?) do
    relation = write.relation

    predicate =
      Enum.map_join(cols, " AND ", fn col -> "_t.#{q(col)} = pgrst_body.#{q(col)}" end)

    sql =
      "SELECT COALESCE(bool_and(EXISTS(" <>
        "SELECT 1 FROM #{qrel(relation)} AS _t WHERE #{predicate}" <>
        ")), true) " <> body_source(write.body, cols, relation, defaults?: false)

    probe(tx, sql, [write.body.raw], cache?)
  end

  defp existed?(tx, %Write{mutation: :put} = write, cache?) do
    {where_sql, params} = where_clause(write.plan.filters, write.relation, [])
    sql = "SELECT EXISTS(SELECT 1 FROM #{qrel(write.relation)}#{where_sql})"
    probe(tx, sql, params, cache?)
  end

  defp existed?(_tx, _write, _cache?), do: false

  defp probe(tx, sql, params, cache?) do
    case Postgrex.query(tx, sql, params, Bier.StatementCache.opts(cache?, sql)) do
      {:ok, %Postgrex.Result{rows: [[exists]]}} ->
        exists

      # The probe casts the key values exactly as the write will, so a key that
      # does not cast fails here first. That error is the request's answer.
      # Swallowing it left the transaction aborted, and the write then reported
      # 25P02 "current transaction is aborted" as a 500.
      {:error, _reason} = error ->
        Postgrex.rollback(tx, error)
    end
  end

  # Normalize the mutation tag to its base kind.
  defp mutation_kind({:upsert, _cols}), do: :insert
  defp mutation_kind(kind), do: kind

  # `failPut` (`MainTx.hs`): a PUT's statement must write exactly one row. The
  # URL's key filters restrict the rows it reads from the body (`upsert_sql/6`),
  # so a body whose key PostgreSQL reads differently from the URL writes none.
  defp enforce_put(:put, count) when count != 1, do: {:error, :put_pk_mismatch}
  defp enforce_put(_mutation, _count), do: :ok

  # max-affected (PGRST124): with handling=strict and a max-affected cap, a
  # mutation affecting more rows than the cap is rejected (transaction rolled
  # back). handling=lenient (or no handling) ignores the cap.
  defp enforce_max_affected(%{handling: :strict, max_affected: cap}, count)
       when is_integer(cap) and count > cap do
    {:error, {:max_affected, count}}
  end

  defp enforce_max_affected(_pref, _count), do: :ok

  # Empty-object PATCH: no-op, 204, Content-Range */*, no body.
  defp respond_empty_update(conn, pref) do
    conn
    |> put_pref_applied(pref)
    |> put_resp_header("content-range", "*/*")
    |> send_resp(204, "")
  end

  # `failNotSingular` judges the rows the statement affected (`rsQueryTotal`),
  # whether or not they are returned.
  defp enforce_singular(%MediaType{symbol: :singular}, count) when count != 1,
    do: {:error, {:not_singular, count}}

  defp enforce_singular(_media, _count), do: :ok

  # ---- response shaping ----------------------------------------------------

  # PostgREST has ONE `actionResponse` clause per mutation kind
  # (`Response.hs#L85-L173`) and they differ in more than the body:
  #
  #   * only `MutationCreate` can emit a Location, and it prepends
  #     `Content-Length` to EVERY arm, including the empty ones (#L116);
  #   * `MutationSingleUpsert` (PUT) emits no `Content-Range` at all and its
  #     empty arm carries the `Preference-Applied` header ALONE (#L153-L154);
  #   * `MutationUpdate` / `MutationDelete` keep `Content-Range` on every arm but
  #     add `Content-Length` only on `Just Full` (#L133, #L167).
  #
  # Mirror that split rather than folding the four kinds into one builder.
  defp respond(conn, %Write{} = write, outcome) do
    case mutation_kind(write.mutation) do
      :insert -> respond_insert(conn, write, outcome)
      :update -> respond_update(conn, write, outcome)
      :delete -> respond_delete(conn, write, outcome)
      :put -> respond_put(conn, write, outcome)
    end
  end

  defp respond_insert(conn, %Write{pref: pref} = write, outcome) do
    %{count: count, meta: meta, existed: existed, guc: guc} = outcome

    conn
    |> put_insert_location(write.relation, pref, count, meta, guc)
    |> put_resp_header("content-range", "*/#{total_part(pref, count)}")
    |> put_pref_applied(pref)
    |> finish(write, outcome, Bier.Guc.status(guc, insert_status(pref, existed)), :always)
  end

  defp respond_update(conn, %Write{pref: pref} = write, outcome) do
    %{count: count, guc: guc} = outcome

    conn
    |> put_resp_header("content-range", update_range(count, pref))
    |> put_pref_applied(pref)
    |> finish(write, outcome, Bier.Guc.status(guc, full_or_204(pref, 200)), :full_only)
  end

  defp respond_delete(conn, %Write{pref: pref} = write, outcome) do
    %{count: count, guc: guc} = outcome

    conn
    |> put_resp_header("content-range", "*/#{total_part(pref, count)}")
    |> put_pref_applied(pref)
    |> finish(write, outcome, Bier.Guc.status(guc, full_or_204(pref, 200)), :full_only)
  end

  defp respond_put(conn, %Write{pref: pref} = write, outcome) do
    %{existed: existed, guc: guc} = outcome
    full_status = if existed, do: 200, else: 201

    conn
    |> put_pref_applied(pref)
    |> finish(write, outcome, Bier.Guc.status(guc, full_or_204(pref, full_status)), :full_only)
  end

  # The shared tail of all four clauses: `Just Full` renders the (shaped) rows
  # and adds Content-Type + Content-Length; every other representation sends an
  # empty body. `content_length` says whether the EMPTY arms still carry
  # `Content-Length: 0` — only `MutationCreate` does.
  #
  # Whatever a trigger left in `response.headers` goes on last, so that a header
  # it set replaces the response's own of that name (`addHeadersIfNotIncluded`,
  # `Response.hs`), as it does for a call.
  defp finish(conn, %Write{pref: %{return: :representation}} = write, outcome, status, _cl) do
    columns = ActionController.csv_columns(write.plan, write.relation)

    case Render.render(write.media, outcome.body, columns: columns) do
      {:ok, payload} ->
        conn
        |> put_resp_header("content-type", MediaType.content_type(write.media))
        |> put_resp_header("content-length", Integer.to_string(:erlang.iolist_size(payload)))
        |> Bier.Guc.put_headers(outcome.guc)
        |> send_resp(status, payload)

      {:error, _} = err ->
        err
    end
  end

  defp finish(conn, _write, outcome, status, :always) do
    conn
    |> put_resp_header("content-length", "0")
    |> Bier.Guc.put_headers(outcome.guc)
    |> send_resp(status, "")
  end

  defp finish(conn, _write, outcome, status, :full_only),
    do: conn |> Bier.Guc.put_headers(outcome.guc) |> send_resp(status, "")

  # `MutationCreate` degrades to 200 in exactly ONE case: a merge-duplicates
  # upsert that inserted nothing. `isInsertIfGTZero` tests
  # `preferResolution == Just MergeDuplicates` (`Response.hs#L104-L109`), so an
  # ignore-duplicates upsert stays 201 even when every row conflicted, and so
  # does a plain insert of zero rows.
  defp insert_status(%{resolution: :merge}, true), do: 200
  defp insert_status(_pref, _nothing_inserted?), do: 201

  # PATCH/PUT/DELETE answer 204 on every arm but `Just Full`
  # (`Response.hs#L134-L135`, #L153-L154, #L168-L169) — `return=headers-only` is
  # NOT special-cased there, it falls into the same catch-all as `return=minimal`.
  defp full_or_204(%{return: :representation}, full_status), do: full_status
  defp full_or_204(_pref, _full_status), do: 204

  # Content-Range: `MutationUpdate` reports a read-style range over the mutated
  # rows (`contentRangeH 0 (rsQueryTotal - 1)`, `Response.hs#L123`); insert and
  # delete use the `1 0` base, which always renders as `*` (#L100, #L161).
  defp update_range(count, pref) when count > 0,
    do: "0-#{count - 1}/#{total_part(pref, count)}"

  defp update_range(count, pref), do: "*/#{total_part(pref, count)}"

  defp total_part(%{count: :exact}, count), do: Integer.to_string(count)
  defp total_part(_pref, _count), do: "*"

  # Location, from the mutated row's PK. `locF` builds one only for an INSERT
  # with `return=headers-only`, and wraps it in
  # `CASE WHEN pg_catalog.count(_postgrest_t) = 1 THEN … ELSE <no location> END`
  # (`Statements.hs#L45-L52`) — a bulk insert evaluates the ELSE arm, so no
  # Location is emitted for anything but a single created row. A
  # trigger-supplied `response.headers` Location (already on `conn`) wins.
  defp put_insert_location(conn, relation, %{return: :headers_only}, 1, meta, guc) do
    with false <- guc_location?(guc),
         values when is_map(values) <- pk_values(meta) do
      query =
        Enum.map_join(relation.primary_key, "&", fn col ->
          url_encode(col) <> "=" <> location_filter(Map.get(values, col))
        end)

      put_resp_header(conn, "location", "/#{url_encode(relation.name)}?#{query}")
    else
      _ -> conn
    end
  end

  defp put_insert_location(conn, _relation, _pref, _count, _meta, _guc), do: conn

  # `locationF` renders each key column as `eq.<value>`, or `is.null`, and
  # `HTTP.renderSimpleQuery True` percent-encodes everything but letters,
  # digits and `-_.~` (`Response.hs`). The key used to go out as it was: a
  # space or an `&` in it made a URL that named another row or none, and a line
  # break made a header Plug refuses, a 500 after the row was written (#180).
  # The relation's name is encoded the same way, which upstream does not do.
  defp location_filter(nil), do: "is.null"
  defp location_filter(value), do: url_encode("eq.#{value}")

  defp url_encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  # True when the response.headers GUC supplied a Location header.
  defp guc_location?(%{headers: headers}) when is_list(headers) do
    Enum.any?(headers, fn {name, _v} -> String.downcase(name) == "location" end)
  end

  defp guc_location?(_), do: false

  defp pk_values(nil), do: nil

  defp pk_values(meta) when is_binary(meta) do
    case Bier.json_library().decode(meta) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp pk_values(_), do: nil

  # Echo the recognized Prefer tokens that were honored, in PostgREST's canonical
  # order (not request order).
  defp put_pref_applied(conn, %{applied: []}), do: conn

  defp put_pref_applied(conn, %{applied: tokens}) do
    put_resp_header(conn, "preference-applied", Enum.join(tokens, ", "))
  end

  # ---- preferences ---------------------------------------------------------

  # Each recognized `Prefer` token, keyed by the internal value it parses to.
  # The same tables drive both parsing (token -> value) and the
  # `Preference-Applied` echo (value -> token).
  @handling_tokens [strict: "handling=strict", lenient: "handling=lenient"]
  @resolution_tokens [
    merge: "resolution=merge-duplicates",
    ignore: "resolution=ignore-duplicates"
  ]
  @missing_tokens [default: "missing=default", null: "missing=null"]
  @count_tokens [exact: "count=exact", planned: "count=planned", estimated: "count=estimated"]
  @return_tokens [
    representation: "return=representation",
    headers_only: "return=headers-only",
    minimal: "return=minimal"
  ]

  # Parse `Prefer` into the response-affecting bits plus the ordered list of
  # honored tokens to echo via Preference-Applied. `relation` is needed to decide
  # whether an upsert resolution is honored (only when the table has a PK).
  defp preferences(conn, relation, plan) do
    raw = conn |> get_req_header("prefer") |> Enum.flat_map(&split_prefer/1)

    # A table with no PK (and no explicit `?on_conflict=`) silently ignores the
    # resolution preference — there is no conflict target to upsert on.
    has_conflict_target? =
      relation.primary_key != [] or is_list(plan[:on_conflict])

    resolution =
      if has_conflict_target?, do: parse_pref(raw, @resolution_tokens)

    pref = %{
      return: parse_pref(raw, @return_tokens) || :none,
      resolution: resolution,
      count: parse_pref(raw, @count_tokens),
      handling: parse_pref(raw, @handling_tokens),
      missing: parse_pref(raw, @missing_tokens),
      max_affected: parse_max_affected(raw)
    }

    Map.put(pref, :applied, applied_tokens(pref))
  end

  # `parsePrefs` walks the REQUEST tokens in order and returns the first that is
  # a known value for this preference — `head $ mapMaybe (flip Map.lookup $
  # prefMap vals) prefs` (`Preferences.hs#L165-L167`). So when a client repeats a
  # key the FIRST occurrence in the header wins ("If a preference is set more
  # than once, only the first is used", `Preferences.hs#L98-L111`), never the
  # order of the internal constructor list: `return=minimal, return=representation`
  # resolves to minimal even though `Full` is listed first upstream.
  defp parse_pref(raw, tokens) do
    values = Map.new(tokens, fn {value, token} -> {token, value} end)
    Enum.find_value(raw, &Map.get(values, &1))
  end

  defp parse_max_affected(raw) do
    Enum.find_value(raw, fn token ->
      with "max-affected=" <> n <- token,
           {v, ""} <- Integer.parse(n) do
        v
      else
        _ -> nil
      end
    end)
  end

  # Build the Preference-Applied token list in PostgREST's canonical `prefsVals`
  # order — resolution, missing, representation, count, transaction, handling,
  # timezone, max-affected (`Preferences.hs#L179-L188`) — never request order.
  # max-affected is echoed only with handling=strict (lenient drops it).
  defp applied_tokens(pref) do
    [
      applied_token(@resolution_tokens, pref.resolution),
      applied_token(@missing_tokens, pref.missing),
      applied_token(@return_tokens, pref.return),
      applied_token(@count_tokens, pref.count),
      applied_token(@handling_tokens, pref.handling),
      max_affected_token(pref.handling, pref.max_affected)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp applied_token(_tokens, nil), do: nil
  defp applied_token(tokens, value), do: Keyword.get(tokens, value)

  defp max_affected_token(:strict, n) when is_integer(n), do: "max-affected=#{n}"
  defp max_affected_token(_handling, _n), do: nil

  defp split_prefer(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # ---- body parsing --------------------------------------------------------

  # Returns `{:ok, %Body{}}` or an error tagging the kind of parse failure
  # (PGRST102 family). With an explicit `?columns=` the payload keys are not
  # validated for uniformity (extra/missing keys are ignored). A JSON body's
  # `raw` is the request body; a CSV or form body's is left `nil` for
  # `with_raw/1`.
  defp parse_body(conn, plan) do
    raw = conn.assigns[:bier_raw_body] || ""

    cond do
      content_type?(conn, "text/csv") -> parse_csv(raw)
      content_type?(conn, "application/x-www-form-urlencoded") -> parse_form_body(raw)
      true -> parse_json_body(raw, is_list(plan[:columns]))
    end
  end

  # `?columns=` is read beside a JSON body only. A CSV or form body arrives
  # already keyed, and its own keys are its columns (`getPayload`:
  # `(Just ProcessedJSON{payKeys}, _) -> payKeys`); narrowing it by `?columns=`
  # dropped the other fields of the body without a word.
  defp body_columns(conn, plan) do
    if content_type?(conn, "text/csv") or content_type?(conn, "application/x-www-form-urlencoded"),
      do: Map.put(plan, :columns, nil),
      else: plan
  end

  # `raw` for a CSV or form body: its rows, encoded once. It is built here,
  # after `resolve_columns/3` has accepted every key, and not in `parse_body/2`:
  # a header or field name that is not UTF-8 is refused by the column check
  # (PGRST204), and encoding it first would raise instead.
  defp with_raw(%Body{raw: nil, rows: rows} = body),
    do: %{body | raw: Bier.json_library().encode!(rows)}

  defp with_raw(%Body{} = body), do: body

  defp content_type?(conn, mime) do
    case get_req_header(conn, "content-type") do
      [value | _] -> String.contains?(String.downcase(value), mime)
      [] -> false
    end
  end

  # An `application/x-www-form-urlencoded` body (an HTML form POST) is ONE row
  # whose field names are the column names and whose values are all JSON strings:
  # `getPayload`'s MTUrlEncoded arm builds `HM.fromList $ (identity *** JSON.String)
  # <$> parseSimpleQuery reqBody` and takes the map's keys as the target columns
  # (`Payload.hs`). `parseSimpleQuery` decodes `+` to a space and resolves percent
  # escapes, and the HashMap keeps the last value of a repeated field — which is
  # exactly `URI.decode_query/1`.
  defp parse_form_body(raw) do
    row = URI.decode_query(raw)

    # The row is encoded as JSON for the statement (`with_raw/1`), and JSON is
    # UTF-8. A field NAME that is not UTF-8 is left for the column check to
    # refuse (PGRST204), like any other name that is not a column.
    if Enum.all?(row, fn {_name, value} -> String.valid?(value) end),
      do: {:ok, %Body{rows: [row], raw: nil, shape: :array}},
      else: {:error, :invalid_body_encoding}
  rescue
    ArgumentError -> {:error, :invalid_json}
  end

  defp parse_csv(""), do: {:error, :invalid_json}

  # `Bier.Csv` reads the body the way cassava reads it for PostgREST: quoted
  # fields, nothing trimmed, blank lines skipped. A body of blank lines only
  # has no header to name its columns.
  defp parse_csv(raw) do
    case Bier.Csv.parse(raw) do
      # cassava's header is `… <* endOfLine`: a header and nothing after it,
      # not even a line end, does not parse.
      {:ok, [_header_only]} = parsed ->
        if String.ends_with?(raw, ["\n", "\r"]),
          do: csv_records(parsed),
          else: {:error, :invalid_csv}

      parsed ->
        csv_records(parsed)
    end
  end

  defp csv_records({:ok, [header | data]}), do: csv_rows(header, data)
  defp csv_records({:ok, []}), do: {:error, :invalid_json}
  defp csv_records({:error, :invalid_csv} = error), do: error

  # Each record is zipped with the header (cassava's `toNamedRecord`: `V.zip
  # hdr v`), so a record's extra fields are dropped and a short record simply
  # lacks the trailing columns. What is refused is records that end up with
  # DIFFERENT columns (`payloadAttributes`, the "same number of fields"
  # PGRST102): rows that are all one field short are an insert of fewer
  # columns, not an error.
  defp csv_rows(columns, lines) do
    cond do
      lines |> Enum.map(&min(length(&1), length(columns))) |> Enum.uniq() |> length() > 1 ->
        {:error, :ragged_csv}

      # The rows are encoded as JSON for the statement (`with_raw/1`), and JSON
      # is UTF-8. (A header that is not UTF-8 goes on to the column check:
      # PGRST204.)
      not Enum.all?(lines, fn fields -> Enum.all?(fields, &String.valid?/1) end) ->
        {:error, :invalid_body_encoding}

      true ->
        {:ok, %Body{rows: Enum.map(lines, &csv_row(columns, &1)), raw: nil, shape: :array}}
    end
  end

  defp csv_row(columns, fields) do
    columns
    |> Enum.zip(fields)
    |> Map.new(fn {c, v} -> {c, csv_value(v)} end)
  end

  # `csvToJson`: the field `NULL` is a null. It is compared after the field is
  # read, so a quoted `"NULL"` is one too.
  defp csv_value("NULL"), do: nil
  defp csv_value(v), do: v

  # An EMPTY body is not an empty object: `getPayload` runs the raw bytes through
  # `JSON.decode`, and `maybe (Left "Empty or invalid json") Right $ JSON.decode
  # reqBody` (`Payload.hs`) turns the failure into the same generic PGRST102 a
  # malformed body gets. Only an RPC invocation substitutes `{}` for an empty
  # body (the `LBS.null reqBody && isProc` guard), and that path lives in
  # `Bier.Rpc`.
  defp parse_json_body("", _has_columns?), do: {:error, :invalid_json}

  defp parse_json_body(raw, has_columns?) do
    # The decoded body is only looked at (its shape, its keys); what is written
    # is `raw`, read by PostgreSQL. `Bier.JsonBody.decode/1` also holds a number
    # no float can (`1e400`).
    case Bier.JsonBody.decode(raw) do
      {:ok, obj} when is_map(obj) ->
        {:ok, %Body{rows: [obj], raw: raw, shape: :object}}

      {:ok, list} when is_list(list) ->
        # `?columns=` lifts the "same keys" rule, not the "objects" one: an
        # array of anything else is refused by `json_to_recordset` upstream
        # whether or not the columns are named. `[5]` with `?columns=qty` wrote
        # NULL.
        if Enum.all?(list, &is_map/1) and (has_columns? or uniform_keys?(list)) do
          {:ok, %Body{rows: list, raw: raw, shape: :array}}
        else
          {:error, :non_uniform}
        end

      _ ->
        {:error, :invalid_json}
    end
  end

  # Every element of a bulk array must be an object, and every object must have
  # the first one's keys (`payloadAttributes`, `Payload.hs`: PGRST102 "All
  # object keys must match" otherwise). An array of anything else — `[1, 2]`,
  # `["a"]` — fails the same check upstream; here `[1, 2]` raised and `[1]`
  # inserted a row of defaults.
  defp uniform_keys?([]), do: true

  defp uniform_keys?([first | rest]) when is_map(first) do
    keys = first |> Map.keys() |> MapSet.new()
    Enum.all?(rest, fn row -> is_map(row) and MapSet.new(Map.keys(row)) == keys end)
  end

  defp uniform_keys?(_not_objects), do: false

  defp single_row([row | _]), do: row
  defp single_row(_), do: %{}

  # ---- column resolution ---------------------------------------------------

  # Determine the target columns for a write. With `?columns=` the listed
  # columns are used (payload keys not listed are ignored); each must exist on
  # the relation or it is a PGRST204 error. Without it, the payload keys are the
  # columns (and each must exist).
  @doc false
  def resolve_columns(%{columns: cols}, _rows, relation) when is_list(cols) do
    validate_columns(cols, relation)
  end

  def resolve_columns(_plan, [], _relation), do: {:ok, []}

  # The rows' keys in first-seen order. Membership is a set lookup: testing each
  # key against the list built so far, and appending to that list, made this
  # rows × keys × keys — quadratic in the width of a payload the client chose.
  def resolve_columns(_plan, rows, relation) do
    {newest_first, _seen} =
      Enum.reduce(rows, {[], MapSet.new()}, fn row, acc ->
        keys = if is_map(row), do: Map.keys(row), else: []

        Enum.reduce(keys, acc, fn key, {cols, seen} ->
          if MapSet.member?(seen, key),
            do: {cols, seen},
            else: {[key | cols], MapSet.put(seen, key)}
        end)
      end)

    validate_columns(Enum.reverse(newest_first), relation)
  end

  defp validate_columns(cols, relation) do
    known = MapSet.new(relation.columns, & &1.name)

    case Enum.find(cols, &(not MapSet.member?(known, &1))) do
      nil -> {:ok, cols}
      bad -> {:error, {:unknown_column, bad, relation.name}}
    end
  end

  # ---- SQL building --------------------------------------------------------

  # The FROM clause a write reads its rows from: the request body, bound once
  # as `$1` and read by PostgreSQL (`fromJsonBodyF`, `SqlFragment.hs`). It
  # holds no value. `opts`: `defaults?` (`Prefer: missing=default`) and
  # `limit_one?` (an UPDATE, which reads one element of an array body).
  #
  # With no columns there is nothing to read, only rows to count: one for an
  # object, one per element of an array. Neither option applies there.
  defp body_source(%Body{shape: :object}, [], _relation, _opts),
    do: "FROM (SELECT ($1::text)::json AS json_data) pgrst_body"

  defp body_source(%Body{shape: :array}, [], _relation, _opts),
    do: "FROM json_array_elements(($1::text)::json) pgrst_body"

  defp body_source(%Body{shape: shape}, columns, relation, opts) do
    typed = Enum.map_join(columns, ", ", &"#{q(&1)} #{body_type(relation, &1)}")
    parsed = Enum.map_join(columns, ", ", &parsed_column(relation, &1))
    limit = if opts[:limit_one?] && shape == :array, do: " LIMIT 1", else: ""

    {payload, defaults, rows} =
      if opts[:defaults?],
        do: defaults_source(shape, columns, relation),
        else: plain_source(shape)

    "FROM (SELECT #{payload} AS json_data) pgrst_payload, #{defaults}" <>
      "LATERAL (SELECT #{parsed} FROM #{rows} AS _(#{typed})#{limit}) pgrst_body"
  end

  defp plain_source(:object),
    do: {"($1::text)::json", "", "json_to_record(pgrst_payload.json_data)"}

  defp plain_source(:array),
    do: {"($1::text)::json", "", "json_to_recordset(pgrst_payload.json_data)"}

  defp defaults_source(:object, columns, relation) do
    {"($1::text)::jsonb",
     "LATERAL (SELECT #{defaults_object(columns, relation)} || pgrst_payload.json_data AS val) " <>
       "pgrst_json_defs, ", "jsonb_to_record(pgrst_json_defs.val)"}
  end

  defp defaults_source(:array, columns, relation) do
    {"($1::text)::jsonb",
     "LATERAL (SELECT jsonb_agg(#{defaults_object(columns, relation)} || elem) AS val " <>
       "FROM jsonb_array_elements(pgrst_payload.json_data) elem) pgrst_json_defs, ",
     "jsonb_to_recordset(pgrst_json_defs.val)"}
  end

  # Only the columns that have a default; `jsonb_build_object()` is `{}`.
  defp defaults_object(columns, relation) do
    pairs =
      Enum.flat_map(columns, fn col ->
        case column_default(relation, col) do
          nil -> []
          default -> ["#{pg_literal(col)}, #{default}"]
        end
      end)

    "jsonb_build_object(#{Enum.join(pairs, ", ")})"
  end

  # A column with a `json AS <domain>` cast is read as `json` and parsed by
  # that function (upstream's `cfTransform`); every other column as its type.
  defp body_type(relation, col) do
    case QueryExecutor.write_rep_fn(relation, col) do
      {_schema, _name} -> "json"
      nil -> type_cast(column_type(relation, col))
    end
  end

  defp parsed_column(relation, col) do
    case QueryExecutor.write_rep_fn(relation, col) do
      {schema, name} -> "#{q(schema)}.#{q(name)}(#{q(col)}) AS #{q(col)}"
      nil -> q(col)
    end
  end

  # INSERT from the request body, read by `body_source/4`: PostgreSQL parses
  # each value as the column's type, so a JSON array reaches an array column,
  # an object a composite one, and a number keeps every digit it was sent with.
  #
  # With no columns to extract there is no select list, and each element of the
  # payload still becomes one row, of defaults — `fromJsonBodyF` reads them from
  # `json_array_elements` for exactly this (`QueryBuilder.hs`). So `{}` is one
  # row, `[{}, {}]` two and `[]` none, where `DEFAULT VALUES` was always one. A
  # conflict can only be skipped, there being no column to update it with.
  defp insert_sql(relation, [], %Body{} = body, plan, pref, returning) do
    conflict = on_conflict(relation, [], plan, if(pref.resolution, do: :ignore))
    source = body_source(body, [], relation, [])

    {"INSERT INTO #{qrel(relation)} SELECT #{source}#{conflict} " <> returning, [body.raw]}
  end

  defp insert_sql(relation, columns, %Body{} = body, plan, pref, returning) do
    cols = Enum.map_join(columns, ", ", &q/1)
    select = Enum.map_join(columns, ", ", &"pgrst_body.#{q(&1)}")
    source = body_source(body, columns, relation, defaults?: pref.missing == :default)
    conflict = on_conflict(relation, columns, plan, pref.resolution)

    {"INSERT INTO #{qrel(relation)} (#{cols}) SELECT #{select} #{source}#{conflict} " <> returning,
     [body.raw]}
  end

  # PUT: the INSERT above, restricted by the URL's key filters rendered against
  # `pgrst_body` (upstream's `putConditions`), and replacing the row on its
  # primary key. The conditions' parameters follow the body's `$1`.
  defp upsert_sql(relation, columns, %Body{} = body, plan, pref, returning) do
    cols = Enum.map_join(columns, ", ", &q/1)
    select = Enum.map_join(columns, ", ", &"pgrst_body.#{q(&1)}")
    source = body_source(body, columns, relation, defaults?: pref.missing == :default)
    {where_sql, params} = where_clause(plan.filters, relation, [body.raw], "pgrst_body")

    pk = relation.primary_key
    target = Enum.map_join(pk, ", ", &q/1)
    updates = update_set_excluded(columns, pk)

    sql =
      "INSERT INTO #{qrel(relation)} (#{cols}) SELECT #{select} #{source}#{where_sql} " <>
        "ON CONFLICT (#{target}) DO UPDATE SET #{updates} " <> returning

    {sql, params}
  end

  # The value written to `col`, read out of the jsonb source `src`. json/jsonb
  # columns keep their JSON structure (`->`); everything else is pulled as text
  # (`->>`) and cast to the column type so Postgres parses arrays/numbers/etc.
  #
  # `missing=default` substitutes the column DEFAULT for a key the payload omits.
  # `applyDefaults` is threaded into `fromJsonBodyF` for the Update plan exactly
  # as it is for Insert (`QueryBuilder.hs#L123` vs #L153), so the preference is
  # not insert-only: a PATCH whose `?columns=` names a column the JSON object
  # leaves out writes that column's DEFAULT rather than NULL.
  defp column_value_expr(col, relation, missing, src) do
    value_expr = extract_expr(col, column_type(relation, col), relation, src)

    case missing do
      :default ->
        default = column_default(relation, col) || "NULL"
        "CASE WHEN #{src} ? #{pg_literal(col)} THEN #{value_expr} ELSE #{default} END"

      _ ->
        value_expr
    end
  end

  # The expression pulling `col` out of the jsonb source `src` (the bound
  # payload's element `_e` on UPDATE).
  defp extract_expr(col, type, relation, src) do
    case QueryExecutor.write_rep_fn(relation, col) do
      # A DOMAIN with a `json AS <domain>` cast parses the raw JSON body value
      # through its cast function (cases 1811-1813); a plain `::<domain>` cast
      # would strip the domain to its base type and bypass the parser.
      {schema, name} ->
        "#{q(schema)}.#{q(name)}((#{src} -> #{pg_literal(col)})::json)"

      nil ->
        if json_type?(type) do
          "(#{src} -> #{pg_literal(col)})"
        else
          "(#{src} ->> #{pg_literal(col)})::#{type_cast(type)}"
        end
    end
  end

  defp json_type?(type) when is_binary(type), do: type in ["json", "jsonb"]
  defp json_type?(_), do: false

  defp on_conflict(_relation, _columns, _plan, nil), do: ""

  defp on_conflict(relation, _columns, plan, :ignore) do
    target = conflict_target(relation, plan)
    if target == "", do: " ON CONFLICT DO NOTHING", else: " ON CONFLICT (#{target}) DO NOTHING"
  end

  defp on_conflict(relation, columns, plan, :merge) do
    case conflict_target(relation, plan) do
      "" ->
        ""

      target ->
        target_cols = conflict_columns(relation, plan)
        " ON CONFLICT (#{target}) DO UPDATE SET #{update_set_excluded(columns, target_cols)}"
    end
  end

  # The conflict-target column list: `?on_conflict=` columns when given, else the
  # relation's PK.
  defp conflict_target(relation, plan) do
    conflict_columns(relation, plan) |> Enum.map_join(", ", &q/1)
  end

  defp conflict_columns(_relation, %{on_conflict: cols}) when is_list(cols) and cols != [],
    do: cols

  defp conflict_columns(relation, _plan), do: relation.primary_key

  # SET col = EXCLUDED.col for every inserted column not in the conflict target
  # (or for the target columns themselves when nothing else was inserted).
  defp update_set_excluded(columns, target_cols) do
    columns
    |> Enum.reject(&(&1 in target_cols))
    |> case do
      [] -> target_cols
      cols -> cols
    end
    |> Enum.map_join(", ", fn c -> "#{q(c)} = EXCLUDED.#{q(c)}" end)
  end

  # The `SET` list and the `FROM` item feeding it, for UPDATE. The payload is
  # bound as one jsonb parameter and decoded in a FROM subquery — the same
  # `fromJsonBodyF` source the insert path uses (`QueryBuilder.hs#L152-L153`
  # threads it into the update exactly as #L123 does into the insert) — so
  # `SET` only ever copies an already-parsed column out of `pgrst_body`.
  #
  # The indirection is load-bearing, not cosmetic. Inlining the value
  # expression into `SET` puts an IMMUTABLE parse function (a data
  # representation's `json AS <domain>` cast) on constant arguments once the
  # bound parameter is substituted, and the planner then FOLDS it — raising the
  # parse error while planning, before the target rows are known. Reading the
  # value from a set-returning `jsonb_array_elements` scan blocks that folding
  # (an SRF is never constant-folded) and leaves the parse where PostgREST puts
  # it: on the inner side of the join, evaluated only for rows that matched. A
  # PATCH carrying an unparsable value that matches no row is therefore a 200,
  # not a 400 (case 1835).
  #
  # `LIMIT 1` keeps the cross join single-rowed: PostgREST plans an update from
  # a single object (`includeLimitOne`).
  defp set_clause(columns, row, relation, missing) do
    payload = Bier.json_library().encode!(row)

    set =
      Enum.map_join(columns, ", ", fn col -> "#{q(col)} = pgrst_body.#{q(col)}" end)

    body =
      Enum.map_join(columns, ", ", fn col ->
        "#{column_value_expr(col, relation, missing, "_e")} AS #{q(col)}"
      end)

    from =
      " FROM (SELECT #{body} " <>
        "FROM jsonb_array_elements(jsonb_build_array($1::text::jsonb)) AS _e LIMIT 1) pgrst_body"

    {set, from, [payload]}
  end

  # WHERE built from the request's column filters, appended after `params`.
  #
  # Every reference is qualified with `alias_name`, by default the target's own
  # name — its implicit SQL alias — exactly as the read path renders filters
  # (`pgFmtField`). On UPDATE that is what keeps a filter on a column the
  # payload also writes (`?id=eq.1` with `{"id": …}`) unambiguous against the
  # `pgrst_body` FROM item. PUT names `pgrst_body` itself: its conditions
  # restrict the rows read from the body.
  defp where_clause(filters, relation, params, alias_name \\ nil)

  defp where_clause([], _relation, params, _alias_name), do: {"", params}

  defp where_clause(filters, relation, params, alias_name) do
    state = %QueryExecutor.State{
      relation: relation,
      alias_name: alias_name || relation.name,
      params: Enum.reverse(params),
      count: length(params)
    }

    {clauses, state} =
      Enum.map_reduce(filters, state, fn node, st -> QueryExecutor.render_node(node, st) end)

    {" WHERE " <> Enum.join(clauses, " AND "), Enum.reverse(state.params)}
  end

  # ---- helpers -------------------------------------------------------------

  # `QueryExecutor.value_type/1`: a domain over a built-in type is written
  # through its base type, so the assignment to the column is what enforces the
  # domain's modifier and constraints.
  defp column_type(relation, col) do
    case Enum.find(relation.columns, &(&1.name == col)) do
      %{} = column -> QueryExecutor.value_type(column)
      _ -> "text"
    end
  end

  defp column_default(relation, col) do
    case Enum.find(relation.columns, &(&1.name == col)) do
      %{default: default} when is_binary(default) -> default
      _ -> nil
    end
  end

  # A column type validated for use in a `::cast`. Types come from introspection
  # (`format_type(atttypid, atttypmod)`), so they are trusted (never
  # user-supplied), and still checked for shape by `QueryExecutor.quote_type/1`
  # — the same check a filter's cast goes through, so a type a column can be
  # filtered on is one it can be written to. Never pass a request's text
  # through this.
  #
  # The cast is to the type WITHOUT its modifier
  # (`QueryExecutor.unmodified_type/1`). `(_e ->> 'code')::character varying(3)`
  # is an explicit cast, which truncates an over-length value without a word:
  # `{"code": "abcdef"}` was stored as `abc` with a 201. Cast to the bare type,
  # the value reaches the column through an assignment, which enforces the
  # modifier and raises 22001 — as PostgREST's `json_to_recordset` does.
  defp type_cast(type), do: type |> QueryExecutor.unmodified_type() |> QueryExecutor.quote_type()

  defp qrel(relation), do: QueryExecutor.qrel(relation)
  defp q(ident), do: QueryExecutor.quote_ident(ident)
  defp pg_literal(str), do: QueryExecutor.pg_literal(str)
end
