defmodule Bier.Wal.Authorize do
  @moduledoc """
  Subscribe-time authorization for WAL table subscriptions.

  One query answers, for every requested table: is it in the publication,
  is RLS enabled, and which columns can the role SELECT. A table fails when
  it is missing from the publication, has RLS enabled (v1 refuses rather
  than leaks — per-event RLS is future work), or leaves the role zero
  visible columns. All failures share ONE error shape so the endpoint cannot
  be used as an existence oracle (the #81 lesson): callers can't distinguish
  "doesn't exist" from "exists but you can't see it".

  A table is subscribable exactly when pgoutput will NAME it: when
  `pg_publication_tables` would list it for the publication. That one test
  is right for both kinds of table this admits, ordinary (`relkind = 'r'`)
  and partitioned (`'p'`); views, materialized views and foreign tables fail
  the same uniform way.

    * With `publish_via_partition_root = true`, PostgreSQL reports every
      change of a partition tree as its topmost PUBLISHED ancestor, and the
      view lists exactly that ancestor — the root, or an intermediate level
      when only that level is published — and none of the partitions under
      it, which pgoutput never names either. So the ancestor is admitted
      and its partitions are refused rather than admitted and left silent.
    * With `publish_via_partition_root = false` (the default), pgoutput
      names only leaf partitions, and the view lists only leaves: every
      partitioned table is refused, every published leaf is subscribable as
      the ordinary table it is.

  Bier never second-guesses the naming from the catalog: pgoutput resolves
  it as of each change, which the current catalog cannot do across an
  ATTACH or DETACH.

  ## The view's rule, without the view

  The view itself is NOT what the query reads (#164). From PostgreSQL 16 on
  it opens every table it lists, so it waits on any `ACCESS EXCLUSIVE` lock
  held on a published relation — a long `ALTER TABLE`, a `VACUUM FULL`, an
  `ATTACH`/`DETACH PARTITION` — and while it waited, every `table=` request
  of the instance waited with it on an API pool connection, whichever table
  it asked for. The query applies the view's rule to the catalogs instead,
  which takes no relation lock (`pg_partition_ancestors()` does not either):

    * A relation is NAMED BY the publication when `pg_publication_rel`
      lists it, or it is publishable (permanent, not a system relation) and
      `pg_publication_namespace` lists its schema. `FOR ALL TABLES` covers
      every publishable relation, less the ones a PostgreSQL 19
      `EXCEPT (TABLE …)` clause excludes — which `pg_publication_rel` also
      records, flagged `prexcept`.
    * `publish_via_partition_root = false`: an ordinary table is published
      when it, or any partitioned ancestor of it, is named — a named
      partitioned table stands for all its leaves, and an excluded one takes
      all its leaves with it. Partitioned tables themselves never are.
    * `publish_via_partition_root = true`: a table, ordinary or
      partitioned, is published when it is named and no ancestor of it is
      — the topmost named ancestor speaks for everything under it. Under
      `FOR ALL TABLES` only relations that are not partitions count.

  `Bier.Wal.AuthorizeLockFreeTest` compares that rule with the view's own
  answer, shape by shape — the root, an intermediate level, a leaf, each
  alone and combined, `TABLES IN SCHEMA` with relatives in another schema,
  `FOR ALL TABLES`, plain inheritance, column lists and row filters, and on
  PostgreSQL 19 the `EXCEPT` forms — under both `publish_via_partition_root`
  settings. CI runs it on PostgreSQL 15, 16 and 17; the same comparison was
  run by hand on 18 and 19 when the rule was written. It speaks only for the
  shapes it lists: a release that adds a new kind of publication needs a
  shape added there, and the rule checked against it.

  One exception is deliberate and older than the rule: without
  `publish_via_partition_root` the view also lists a FOREIGN-table
  partition of a named partitioned table. It has no WAL and pgoutput never
  names it, so it stays refused.

  The query runs inside a short transaction of its own, only so that it can
  carry a server-side `statement_timeout` (`@budget_ms`): four round trips
  rather than one, on a path taken once per subscription.

  A partitioned table's privileges, RLS flag and column grants are its OWN,
  the way querying it is: a grant on a partition does not open the root,
  and RLS on a partition alone does not close it.

  The role must also be one the authenticator may actually assume. Every
  other endpoint gets that check from Postgres for free, because
  `Bier.Auth` applies the role with `set_config('role', …)` and a
  non-member fails `42501 permission denied to set role`. Nothing here ever
  switches role — the check is a catalog lookup — so `pg_has_role(…,
  'MEMBER')` has to reproduce it explicitly. Without it a JWT naming a role
  the authenticator cannot assume (a role claim sourced from a
  user-editable field, say) would be refused by `GET /orders` and accepted
  by `GET /events?table=orders`, which is the wrong way round.
  """

  @type table_key :: {String.t(), String.t()}

  # FirstNormalObjectId: relations below it are PostgreSQL's own and never
  # published (`is_publishable_class`).
  @first_normal_oid 16_384

  # Server-side budget for the one query. It is a handful of catalog lookups
  # — milliseconds — so anything near this is pathological, and must cost the
  # caller a bounded wait rather than an API pool connection for the client's
  # whole timeout.
  @budget_ms 5_000

  # Only ever LOWERS the timeout: an operator who set a stricter
  # `statement_timeout` on the role, the database or the server keeps it
  # (`0` there means "none", so the budget applies). `pg_settings.setting`
  # is in milliseconds.
  @set_budget """
  SELECT set_config(
           'statement_timeout',
           LEAST(NULLIF(setting::bigint, 0), #{@budget_ms})::text,
           true)
  FROM pg_settings WHERE name = 'statement_timeout'
  """

  @sql """
  SELECT t.schema, t.table,
         COALESCE(m.published, false) AS published,
         COALESCE(c.relrowsecurity, false) AS rls,
         COALESCE(cols.names, '{}') AS selectable
  FROM unnest($2::text[], $3::text[]) AS t("schema", "table")
  LEFT JOIN pg_class c
         ON c.relname = t."table"
        AND c.relnamespace = to_regnamespace(quote_ident(t."schema"))
        AND c.relkind = ANY('{r,p}')
  -- Publication membership from the catalogs alone: see the moduledoc for
  -- the rule and for why `pg_publication_tables` is not read here.
  LEFT JOIN LATERAL (
    SELECT CASE WHEN p.pubviaroot
                THEN bool_or(l.self AND l.member) AND NOT bool_or(NOT l.self AND l.member)
                ELSE c.relkind = 'r'
                     AND (bool_or(l.named)
                          OR (bool_or(l.self AND l.all_tables) AND NOT bool_or(l.excepted)))
           END AS published
    FROM pg_publication p
    -- `c` itself and every partitioned ancestor above it.
    CROSS JOIN LATERAL (
      SELECT x.oid = c.oid AS self, f.named, f.all_tables, r.excepted,
             (f.named OR (f.all_tables AND NOT x.relispartition AND NOT r.excepted)) AS member
      FROM (SELECT c.oid AS relid
            UNION
            SELECT a.relid FROM pg_partition_ancestors(c.oid) a) line
      JOIN pg_class x ON x.oid = line.relid
      CROSS JOIN LATERAL (
        SELECT x.relpersistence = 'p' AND x.oid >= #{@first_normal_oid} AS publishable
      ) q
      -- PostgreSQL 19 added `pg_publication_rel.prexcept`: a row can now
      -- EXCLUDE its relation (`FOR ALL TABLES EXCEPT (TABLE …)`) rather than
      -- list it. Read through `to_jsonb` so the same statement still parses
      -- on the releases that have no such column.
      CROSS JOIN LATERAL (
        SELECT COALESCE(bool_or(NOT e.excepted), false) AS listed,
               COALESCE(bool_or(e.excepted), false) AS excepted
        FROM pg_publication_rel pr
        CROSS JOIN LATERAL (
          SELECT COALESCE((to_jsonb(pr) ->> 'prexcept')::boolean, false) AS excepted
        ) e
        WHERE pr.prpubid = p.oid AND pr.prrelid = x.oid
      ) r
      CROSS JOIN LATERAL (
        SELECT (r.listed
                OR (q.publishable
                    AND EXISTS (SELECT 1 FROM pg_publication_namespace pn
                                WHERE pn.pnpubid = p.oid AND pn.pnnspid = x.relnamespace)))
                 AS named,
               (p.puballtables AND q.publishable) AS all_tables
      ) f
    ) l
    WHERE p.pubname = $1
    GROUP BY p.oid
  ) m ON c.oid IS NOT NULL
  LEFT JOIN LATERAL (
    SELECT array_agg(a.attname ORDER BY a.attnum) AS names
    FROM pg_attribute a
    WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
      AND has_column_privilege(COALESCE($4, current_user), c.oid, a.attname, 'SELECT')
  ) cols ON c.oid IS NOT NULL
        AND ($4 IS NULL OR pg_has_role(current_user, $4::name, 'MEMBER'))
  """

  @doc """
  Checks whether `role` may subscribe to `tables` (each a `{schema, table}`
  pair) via `publication`. `role: nil` means "the connection's own user" —
  the semantics the API already has when auth is not applicable.

  Returns `{:ok, %{table_key => MapSet.t(colname)}}` only when every
  requested table is published, has RLS disabled, and leaves the role at
  least one SELECT-able column. Otherwise returns
  `{:error, {:events_unknown_table, "schema.table"}}` naming one offending
  table — the same shape regardless of which gate failed.
  """
  @spec check(term(), String.t() | nil, String.t(), [table_key()]) ::
          {:ok, %{table_key() => MapSet.t(String.t())}}
          | {:error, {:events_unknown_table, String.t()}}
  def check(pool, role, publication, tables) do
    authorized = columns(pool, role, publication, tables)

    # Scanned in REQUEST order, not result order: the response names the
    # first table the client asked for that failed, and the query carries no
    # ORDER BY (the planner may return the unnest join however it likes).
    case Enum.find(tables, &(not is_map_key(authorized, &1))) do
      nil -> {:ok, authorized}
      {schema, table} -> {:error, {:events_unknown_table, schema <> "." <> table}}
    end
  end

  @doc """
  The SELECT-able columns per table, for the tables that pass every gate —
  a table that fails any of them is simply absent from the map.

  This is `check/4` without the all-or-nothing verdict, so one query can
  answer for the union of several subscribers' tables and each subscriber's
  own verdict be derived from the result. `check/4` is written in terms of
  it.
  """
  @spec columns(term(), String.t() | nil, String.t(), [table_key()]) ::
          %{table_key() => MapSet.t(String.t())}
  def columns(pool, role, publication, tables) do
    {schemas, names} = Enum.unzip(tables)

    # A transaction only to scope the budget (`SET LOCAL`); a query that
    # outruns it raises `Postgrex.Error` (`57014 query_canceled`) like any
    # other database error here, which both callers already handle.
    {:ok, rows} =
      Postgrex.transaction(
        pool,
        fn conn ->
          Postgrex.query!(conn, @set_budget, [])
          Postgrex.query!(conn, @sql, [publication, schemas, names, role]).rows
        end,
        # One client-side deadline covers the checkout queue and all four
        # round trips, so it is kept well clear of the server budget: the
        # server's own cancel (`57014`) should be what ends a slow query, not
        # a dropped connection.
        timeout: @budget_ms * 2
      )

    for [schema, table, true, false, selectable] <- rows,
        selectable != [],
        into: %{},
        do: {{schema, table}, MapSet.new(selectable)}
  end
end
