defmodule Bier.Introspection do
  @moduledoc """
  Database introspection.

  Queries `pg_catalog` for the relations (tables and views) exposed across the
  configured `db_schemas`, along with their columns, primary keys, and foreign
  keys. Foreign keys are needed by the request pipeline for resource embedding.

  The result is a map keyed by `{schema, relation}` so the router/controller can
  resolve a request target in constant time:

      %{
        {"test", "items"} => %Bier.Introspection.Relation{
          schema: "test",
          name: "items",
          kind: :table | :view,
          columns: [%{name: "id", type: "bigint", pk?: true, notnull?: true, default: ...}, ...],
          primary_key: ["id"],
          foreign_keys: [%{columns: ["client_id"], ref_schema: "test", ref_relation: "clients", ref_columns: ["id"], constraint: "..."}]
        },
        ...
      }
  """

  defmodule Relation do
    @moduledoc "A single exposed relation (table or view) with its structure."

    @type column :: %{
            name: String.t(),
            type: String.t(),
            base_type: String.t(),
            pk?: boolean(),
            notnull?: boolean(),
            default: String.t() | nil,
            composite?: boolean(),
            data_rep: data_rep() | nil,
            comment: String.t() | nil,
            enum_labels: [String.t()] | nil,
            max_length: pos_integer() | nil
          }

    @typedoc """
    Data-representation cast functions for a DOMAIN-typed column (PostgREST
    "Data representations"). Each is a `{schema, function}` tuple or `nil`:

      * `read` — `CREATE CAST (<domain> AS json)`: domain value -> JSON output.
      * `write` — `CREATE CAST (json AS <domain>)`: JSON body value -> domain.
      * `text` — `CREATE CAST (text AS <domain>)`: query-string filter value ->
        domain (used to parse `col=eq.<raw>` predicates).
    """
    @type data_rep :: %{
            read: {String.t(), String.t()} | nil,
            write: {String.t(), String.t()} | nil,
            text: {String.t(), String.t()} | nil
          }

    @type foreign_key :: %{
            constraint: String.t(),
            columns: [String.t()],
            ref_schema: String.t(),
            ref_relation: String.t(),
            ref_columns: [String.t()],
            unique?: boolean()
          }

    @typedoc """
    HTTP methods the OpenAPI document advertises for this relation. `nil`
    (the introspection default) means "derive from `kind`": tables get the
    full set, views GET only. `openapi-mode = follow-privileges` overrides
    it with the methods the request role is actually granted.
    """
    @type methods :: [:get | :post | :patch | :delete] | nil

    @typedoc """
    Maps each computed field name to the schema its *function* lives in.

    That schema is not necessarily the relation's own: PostgREST only requires a
    computed field's function to sit in an exposed schema or on the extra search
    path, so `test.foo(other.bar)` is legal. Every call site qualifies the call
    with this schema rather than `schema` (see #100).
    """
    @type computed_schemas :: %{optional(String.t()) => String.t()}

    @type t :: %__MODULE__{
            schema: String.t(),
            name: String.t(),
            kind: :table | :view,
            columns: [column()],
            primary_key: [String.t()],
            foreign_keys: [foreign_key()],
            computed_columns: [String.t()],
            computed_column_types: %{optional(String.t()) => String.t()},
            computed_column_schemas: computed_schemas(),
            computed_relations: [map()],
            comment: String.t() | nil,
            methods: methods()
          }

    defstruct schema: nil,
              name: nil,
              kind: :table,
              columns: [],
              primary_key: [],
              foreign_keys: [],
              computed_columns: [],
              computed_column_types: %{},
              computed_column_schemas: %{},
              computed_relations: [],
              comment: nil,
              methods: nil
  end

  @type t :: %{optional({String.t(), String.t()}) => Relation.t()}

  @doc """
  Introspects `schemas` over the given Postgrex connection.

  `extra_search_path` is `db-extra-search-path`. It widens exactly one thing:
  where a computed field's *function* may live (see `query_computed/3`). Every
  other query — relations, columns, foreign keys, callable `/rpc/` routines —
  stays scoped to `schemas`, so an extra-path schema never becomes part of the
  exposed API surface.

  Returns a map keyed by `{schema, relation}`.
  """
  @spec run(conn :: term(), schemas :: [String.t()], extra_search_path :: [String.t()]) :: t()
  def run(conn, schemas, extra_search_path \\ [])

  def run(conn, schemas, extra_search_path) when is_list(schemas) and schemas != [] do
    relations = query_relations(conn, schemas)
    columns = query_columns(conn, schemas)
    foreign_keys = query_foreign_keys(conn, schemas)
    computed = query_computed(conn, schemas, extra_search_path)
    view_fks = infer_view_foreign_keys(conn, schemas, foreign_keys, relations)
    view_pks = infer_view_primary_keys(conn, schemas)

    columns_by_rel = Enum.group_by(columns, &{&1.schema, &1.relation})
    fks_by_rel = Enum.group_by(foreign_keys ++ view_fks, &{&1.schema, &1.relation})
    comp_cols_by_rel = Enum.group_by(computed.columns, &{&1.schema, &1.relation})
    comp_rels_by_rel = Enum.group_by(computed.relations, &{&1.schema, &1.relation})

    for {{schema, name}, {kind, rel_comment}} <- relations, into: %{} do
      cols =
        columns_by_rel
        |> Map.get({schema, name}, [])
        |> Enum.sort_by(& &1.position)
        |> Enum.map(fn c ->
          %{
            name: c.name,
            type: c.type,
            base_type: c.base_type,
            pk?: c.pk?,
            notnull?: c.notnull?,
            default: c.default,
            composite?: c.composite?,
            data_rep: c.data_rep,
            comment: Map.get(c, :comment),
            enum_labels: Map.get(c, :enum_labels),
            max_length: Map.get(c, :max_length)
          }
        end)

      pk =
        case cols |> Enum.filter(& &1.pk?) |> Enum.map(& &1.name) do
          [] -> Map.get(view_pks, {schema, name}, [])
          base_pk -> base_pk
        end

      fks =
        fks_by_rel
        |> Map.get({schema, name}, [])
        |> Enum.map(fn fk ->
          %{
            constraint: fk.constraint,
            columns: fk.columns,
            ref_schema: fk.ref_schema,
            ref_relation: fk.ref_relation,
            ref_columns: fk.ref_columns,
            unique?: fk.unique?
          }
        end)

      comp_col_defs = Map.get(comp_cols_by_rel, {schema, name}, [])
      comp_cols = Enum.map(comp_col_defs, & &1.name)
      comp_col_types = Map.new(comp_col_defs, &{&1.name, &1.base_type})
      comp_col_schemas = Map.new(comp_col_defs, &{&1.name, &1.fn_schema})

      comp_rels =
        comp_rels_by_rel
        |> Map.get({schema, name}, [])
        |> Enum.map(fn r ->
          %{
            name: r.name,
            fn_schema: r.fn_schema,
            ref_schema: r.ref_schema,
            ref_relation: r.ref_relation,
            rows: r.rows
          }
        end)

      {{schema, name},
       %Relation{
         schema: schema,
         name: name,
         kind: kind,
         columns: cols,
         primary_key: pk,
         foreign_keys: fks,
         computed_columns: comp_cols,
         computed_column_types: comp_col_types,
         computed_column_schemas: comp_col_schemas,
         computed_relations: comp_rels,
         comment: rel_comment
       }}
    end
  end

  @doc """
  Introspect callable `/rpc/<fn>` functions across `schemas`.

  Returns a map keyed by `{schema, function_name}` whose value is the **list of
  overloads** for that name (PostgREST dispatches an overloaded RPC by the
  supplied argument names). A function none of whose arguments is named is
  listed only when it takes no argument or one `bytea`, `json`, `jsonb`, `text`
  or `xml` argument, as in PostgREST (`callable`); so `full_name(p people)` is a
  routine and `full_name(people)` is not. Each overload carries:

    * `args` — ordered IN/INOUT/VARIADIC parameters with `name`, `type`, `mode`
      (`:in | :inout | :variadic`), `variadic?`, and `has_default?` (derived from
      `pronargdefaults` vs the trailing input args).
    * `out_args` — OUT/INOUT/TABLE columns (the result shape for record returns).
    * `ret_kind` / `ret_schema` / `ret_relation` / `ret_type` — return shape.
    * `ret_base_type` — when the return type is a domain, the `format_type`
      text of the type it is declared over (`"bytea"`, `"text"`, `"jsonb"`, …;
      one level only, so a domain over a domain gives the inner domain's name);
      `nil` otherwise.
    * `volatility` — `:immutable | :stable | :volatile` (GET is rejected for a
      volatile proc, which runs in a read-only transaction).
    * `single_unnamed?` — a single unnamed scalar/json IN parameter binds the
      raw request body positionally rather than as named args.
  """
  @spec functions(conn :: term(), schemas :: [String.t()]) :: %{
          optional({String.t(), String.t()}) => [map()]
        }
  def functions(conn, schemas) when is_list(schemas) and schemas != [] do
    sql = """
    SELECT
      pn.nspname AS schema,
      p.proname  AS name,
      COALESCE(p.proargnames, ARRAY[]::text[]) AS arg_names,
      COALESCE(p.proallargtypes::oid[], p.proargtypes::oid[]) AS all_arg_types,
      COALESCE(p.proargmodes, ARRAY[]::"char"[]) AS arg_modes,
      (
        SELECT array_agg(format_type(t, NULL) ORDER BY ord)
        FROM unnest(COALESCE(p.proallargtypes::oid[], p.proargtypes::oid[]))
             WITH ORDINALITY AS u(t, ord)
      ) AS all_arg_type_names,
      ret_n.nspname AS ret_schema,
      ret_rel.relname AS ret_relation,
      p.proretset AS retset,
      ret_t.typtype AS ret_typtype,
      format_type(p.prorettype, NULL) AS ret_type,
      CASE WHEN ret_t.typtype = 'd' THEN format_type(ret_t.typbasetype, NULL) END AS ret_base_type,
      p.pronargs AS nargs,
      p.pronargdefaults AS ndefaults,
      p.provolatile AS volatility,
      obj_description(p.oid, 'pg_proc') AS comment
    FROM pg_proc p
    JOIN pg_namespace pn ON pn.oid = p.pronamespace
    JOIN pg_type ret_t ON ret_t.oid = p.prorettype
    LEFT JOIN pg_class ret_rel ON ret_rel.oid = ret_t.typrelid
    LEFT JOIN pg_namespace ret_n ON ret_n.oid = ret_rel.relnamespace
    WHERE pn.nspname = ANY($1)
      AND p.prokind = 'f'
      -- PostgREST's `callable` rule (`funcsSqlQuery`): a routine with a named
      -- argument is kept; one with none is kept only when it takes no argument
      -- or one whole-body argument (bytea, json, jsonb, text, xml).
      AND (
        p.proargnames IS NOT NULL
        OR p.pronargs = 0
        OR (p.pronargs = 1 AND p.proargtypes[0] IN (
              'bytea'::regtype, 'json'::regtype, 'jsonb'::regtype,
              'text'::regtype, 'xml'::regtype))
      )
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    rows
    |> Enum.map(&build_function/1)
    |> Enum.group_by(fn fn_def -> {fn_def.schema, fn_def.name} end)
  end

  defp build_function([
         schema,
         name,
         arg_names,
         all_arg_types,
         arg_modes,
         all_arg_type_names,
         ret_schema,
         ret_relation,
         retset,
         ret_typtype,
         ret_type,
         ret_base_type,
         _nargs,
         ndefaults,
         volatility,
         comment
       ]) do
    type_names = all_arg_type_names || []
    n = length(all_arg_types || type_names)
    params = catalog_params(arg_names || [], arg_modes || [], type_names, n)

    in_params = Enum.filter(params, fn %{raw_mode: m} -> m in ["i", "b", "v"] end)
    out_params = Enum.filter(params, fn %{raw_mode: m} -> m in ["o", "b", "t"] end)

    n_in = length(in_params)
    default_from = n_in - (ndefaults || 0)

    args =
      in_params
      |> Enum.with_index()
      |> Enum.map(fn {p, idx} ->
        %{
          name: p.name,
          type: p.type,
          mode: mode_atom(p.raw_mode),
          variadic?: p.raw_mode == "v",
          has_default?: idx >= default_from
        }
      end)

    out_args =
      Enum.map(out_params, fn p -> %{name: p.name, type: p.type} end)

    ret_kind = ret_kind(retset, ret_typtype, ret_relation, ret_type, out_args)

    # A single unnamed IN parameter binds the body positionally (scalar / json).
    single_unnamed? =
      n_in == 1 and
        (match?([%{name: ""}], in_params) or match?([%{name: nil}], in_params))

    %{
      schema: schema,
      name: name,
      args: args,
      out_args: out_args,
      ret_schema: ret_schema,
      ret_relation: ret_relation,
      retset: retset,
      ret_kind: ret_kind,
      ret_type: ret_type,
      ret_base_type: ret_base_type,
      volatility: volatility_atom(volatility),
      single_unnamed?: single_unnamed?,
      comment: comment
    }
  end

  # Pair each catalog argument with its mode + name. Modes: i (IN), o (OUT),
  # b (INOUT), v (VARIADIC), t (TABLE column). When proargmodes is empty all
  # args are IN.
  defp catalog_params(arg_names, arg_modes, type_names, n) do
    for i <- 0..(n - 1)//1, n > 0 do
      %{
        name: Enum.at(arg_names, i) || "",
        type: Enum.at(type_names, i) || "text",
        raw_mode: Enum.at(arg_modes, i, "i") || "i"
      }
    end
  end

  defp mode_atom("b"), do: :inout
  defp mode_atom("v"), do: :variadic
  defp mode_atom(_), do: :in

  defp volatility_atom("i"), do: :immutable
  defp volatility_atom("s"), do: :stable
  defp volatility_atom(_), do: :volatile

  @doc """
  Introspect custom media-type handlers across `schemas`.

  PostgREST models a custom media type as a `DOMAIN` whose name is the MIME
  string, and a handler as an aggregate whose transition state type is that
  domain. The aggregate's first argument type is the relation (or `anyelement`)
  the handler applies to. Returns a list of handler maps.
  """
  @spec media_handlers(conn :: term(), schemas :: [String.t()]) :: [map()]
  def media_handlers(conn, schemas) when is_list(schemas) and schemas != [] do
    sql = """
    SELECT
      an.nspname AS agg_schema,
      ap.proname AS agg_name,
      dt.typname AS media_type,
      at_n.nspname AS arg_schema,
      at_rel.relname AS arg_relation,
      format_type(ap.proargtypes[0], NULL) AS arg_type,
      a.aggfinalfn <> 0 AS has_final
    FROM pg_aggregate a
    JOIN pg_proc ap ON ap.oid = a.aggfnoid
    JOIN pg_namespace an ON an.oid = ap.pronamespace
    JOIN pg_type st ON st.oid = a.aggtranstype
    JOIN pg_type dt ON dt.oid = st.oid AND dt.typtype = 'd'
    LEFT JOIN pg_type arg_t ON arg_t.oid = ap.proargtypes[0]
    LEFT JOIN pg_class at_rel ON at_rel.oid = arg_t.typrelid
    LEFT JOIN pg_namespace at_n ON at_n.oid = at_rel.relnamespace
    WHERE an.nspname = ANY($1)
      AND dt.typname LIKE '%/%'
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    for [agg_schema, agg_name, media_type, arg_schema, arg_relation, arg_type, has_final] <-
          rows do
      %{
        agg_schema: agg_schema,
        agg_name: agg_name,
        media_type: media_type,
        arg_schema: arg_schema,
        arg_relation: arg_relation,
        arg_type: arg_type,
        has_final: has_final
      }
    end
  end

  @doc """
  Per-role access map for `openapi-mode = follow-privileges`.

  Returns `%{relations: %{{schema, name} => %{select?, insert?, update?, delete?}},
  functions: %{{schema, name} => %{execute?}}}`. PostgreSQL resolves role
  membership, so a role inherits grants from roles it belongs to. Functions are
  aggregated across overloads (`execute?` is true when ANY overload is callable).
  """
  @spec privileges(conn :: term(), schemas :: [String.t()], role :: String.t()) ::
          %{relations: map(), functions: map()}
  def privileges(conn, schemas, role)
      when is_list(schemas) and schemas != [] and is_binary(role) do
    rel_sql = """
    SELECT n.nspname, c.relname,
           has_table_privilege($1, c.oid, 'SELECT'),
           has_table_privilege($1, c.oid, 'INSERT'),
           has_table_privilege($1, c.oid, 'UPDATE'),
           has_table_privilege($1, c.oid, 'DELETE')
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = ANY($2)
      AND c.relkind = ANY(ARRAY['r','v','m','f','p'])
    """

    relations =
      for [s, r, sel, ins, upd, del] <- Postgrex.query!(conn, rel_sql, [role, schemas]).rows,
          into: %{} do
        {{s, r}, %{select?: sel, insert?: ins, update?: upd, delete?: del}}
      end

    fn_sql = """
    SELECT n.nspname, p.proname,
           bool_or(has_function_privilege($1, p.oid, 'EXECUTE'))
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = ANY($2)
      AND p.prokind = 'f'
    GROUP BY n.nspname, p.proname
    """

    functions =
      for [s, f, exec] <- Postgrex.query!(conn, fn_sql, [role, schemas]).rows, into: %{} do
        {{s, f}, %{execute?: exec}}
      end

    %{relations: relations, functions: functions}
  end

  @doc """
  Whether the `postgis` extension is installed in the database.

  Gates the built-in `application/geo+json` producer: its rendering relies on
  PostGIS's `ST_AsGeoJSON`, so without the extension the media type is not
  offered (a geo+json Accept then yields 406 PGRST107).
  """
  @spec postgis?(conn :: term()) :: boolean()
  def postgis?(conn) do
    sql = "SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'postgis')"

    case Postgrex.query!(conn, sql, []).rows do
      [[installed]] -> installed
      _ -> false
    end
  end

  @doc "Returns the COMMENT on `schema`, or nil."
  @spec schema_comment(conn :: term(), schema :: String.t()) :: String.t() | nil
  def schema_comment(conn, schema) do
    sql = "SELECT obj_description(oid, 'pg_namespace') FROM pg_namespace WHERE nspname = $1"

    case Postgrex.query!(conn, sql, [schema]).rows do
      [[comment]] -> comment
      _ -> nil
    end
  end

  # Classify a function's return for the RPC pipeline.
  #
  #   * void                           -> :void (204)
  #   * SETOF <exposed relation>       -> :setof_rel (array, shaped/filtered)
  #   * SETOF record / TABLE(...)      -> :setof_record (array of OUT-keyed objs)
  #   * SETOF scalar                   -> :setof_scalar (array of scalars)
  #   * composite type / multi-OUT/INOUT (single row) -> :composite (one object)
  #   * single OUT/INOUT param         -> :composite (one object keyed by name)
  #   * plain scalar / scalar array    -> :scalar (bare value)
  defp ret_kind(_retset, _typtype, _ret_relation, "void", _out), do: :void

  defp ret_kind(true, "c", ret_relation, _ret_type, _out) when not is_nil(ret_relation),
    do: :setof_rel

  defp ret_kind(true, _typtype, _ret_relation, _ret_type, out) when out != [], do: :setof_record
  defp ret_kind(true, _typtype, _ret_relation, _ret_type, _out), do: :setof_scalar

  defp ret_kind(false, "c", _ret_relation, _ret_type, _out), do: :composite
  defp ret_kind(false, _typtype, _ret_relation, _ret_type, out) when out != [], do: :composite
  defp ret_kind(false, _typtype, _ret_relation, _ret_type, _out), do: :scalar

  # Tables (r), views (v), materialized views (m), foreign tables (f),
  # partitioned tables (p).
  defp query_relations(conn, schemas) do
    sql = """
    SELECT n.nspname AS schema, c.relname AS name, c.relkind AS kind,
           obj_description(c.oid, 'pg_class') AS comment
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = ANY($1)
      AND c.relkind = ANY(ARRAY['r','v','m','f','p'])
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    for [schema, name, kind, comment] <- rows, into: %{} do
      {{schema, name}, {relkind(kind), comment}}
    end
  end

  defp relkind("v"), do: :view
  defp relkind("m"), do: :view
  defp relkind(_), do: :table

  # Resolves every type OID to the type its DOMAIN chain ultimately bottoms out
  # in (a domain over a domain over … over a base type). PostgREST does the same
  # walk — `WITH RECURSIVE` below PG17, `pg_basetype()` from PG17 — because the
  # behaviors that key on a column's *base* type (the automatic `to_tsvector()`
  # coercion for `fts`, cases 10229/10230) must see through the whole chain.
  @base_types_cte """
  WITH RECURSIVE bier_base_types(oid, base_oid) AS (
    SELECT t.oid, t.oid FROM pg_type t WHERE t.typtype <> 'd'
    UNION ALL
    SELECT t.oid, b.base_oid
    FROM pg_type t
    JOIN bier_base_types b ON t.typbasetype = b.oid
    WHERE t.typtype = 'd'
  )
  """

  defp query_columns(conn, schemas) do
    sql =
      @base_types_cte <>
        """
        SELECT
          n.nspname AS schema,
          c.relname AS relation,
          a.attname AS name,
          format_type(a.atttypid, a.atttypmod) AS type,
          -- PostgREST's `cfBaseType`: the declared type, except that a DOMAIN whose
          -- (transitive) base type lives in pg_catalog is replaced by that base type.
          CASE
            WHEN at.typtype = 'd' AND bn.nspname = 'pg_catalog'
            THEN format_type(bt.base_oid, NULL)
            ELSE format_type(a.atttypid, a.atttypmod)
          END AS base_type,
          a.attnum AS position,
          a.attnotnull AS notnull,
          -- The column default; falling back to the DOMAIN's own default when the
          -- column itself has none (a DOMAIN ... DEFAULT applies to omitted columns
          -- under Prefer: missing=default, case 1814). A GENERATED BY DEFAULT identity
          -- column has no pg_attrdef row; its default is its sequence's nextval, as in
          -- PostgREST's `columns` CTE. A correlated subquery, so it can never
          -- duplicate a column row the way a join could.
          COALESCE(
            pg_get_expr(ad.adbin, ad.adrelid),
            CASE WHEN at.typtype = 'd' THEN pg_get_expr(at.typdefaultbin, 0) END,
            CASE WHEN a.attidentity = 'd' THEN (
              SELECT format('nextval(%L)', dep.objid::regclass)
              FROM pg_depend dep
              WHERE dep.refclassid = 'pg_class'::regclass AND dep.refobjid = a.attrelid
                AND dep.refobjsubid = a.attnum
                AND dep.classid = 'pg_class'::regclass AND dep.deptype = 'i'
              LIMIT 1) END
          ) AS default,
          COALESCE(pk.is_pk, false) AS is_pk,
          (at.typtype = 'c') AS is_composite,
          -- Data-representation cast functions (only for DOMAIN-typed columns):
          -- read = (<domain> AS json), write = (json AS <domain>),
          -- text = (text AS <domain>). Each is ARRAY[schema, function] or NULL.
          rd.fn AS read_fn,
          wr.fn AS write_fn,
          tx.fn AS text_fn,
          col_description(c.oid, a.attnum::int) AS comment,
          CASE WHEN at.typtype = 'e'
               THEN (SELECT array_agg(e.enumlabel ORDER BY e.enumsortorder)
                     FROM pg_enum e WHERE e.enumtypid = at.oid)
          END AS enum_labels,
          CASE WHEN at.typname IN ('bpchar','varchar') AND a.atttypmod > 4
               THEN a.atttypmod - 4
          END AS max_length
        FROM pg_attribute a
        JOIN pg_class c ON c.oid = a.attrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_type at ON at.oid = a.atttypid
        LEFT JOIN bier_base_types bt ON bt.oid = a.atttypid
        LEFT JOIN pg_type bpt ON bpt.oid = bt.base_oid
        LEFT JOIN pg_namespace bn ON bn.oid = bpt.typnamespace
        LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
        LEFT JOIN (
          SELECT i.indrelid, a2.attnum, true AS is_pk
          FROM pg_index i
          JOIN pg_attribute a2 ON a2.attrelid = i.indrelid AND a2.attnum = ANY(i.indkey)
          WHERE i.indisprimary
        ) pk ON pk.indrelid = a.attrelid AND pk.attnum = a.attnum
        LEFT JOIN LATERAL (
          SELECT ARRAY[pn.nspname, p.proname] AS fn
          FROM pg_cast ca
          JOIN pg_proc p ON p.oid = ca.castfunc
          JOIN pg_namespace pn ON pn.oid = p.pronamespace
          WHERE ca.castsource = a.atttypid AND ca.casttarget = 'pg_catalog.json'::regtype
            AND ca.castfunc <> 0 AND at.typtype = 'd'
          LIMIT 1
        ) rd ON true
        LEFT JOIN LATERAL (
          SELECT ARRAY[pn.nspname, p.proname] AS fn
          FROM pg_cast ca
          JOIN pg_proc p ON p.oid = ca.castfunc
          JOIN pg_namespace pn ON pn.oid = p.pronamespace
          WHERE ca.castsource = 'pg_catalog.json'::regtype AND ca.casttarget = a.atttypid
            AND ca.castfunc <> 0 AND at.typtype = 'd'
          LIMIT 1
        ) wr ON true
        LEFT JOIN LATERAL (
          SELECT ARRAY[pn.nspname, p.proname] AS fn
          FROM pg_cast ca
          JOIN pg_proc p ON p.oid = ca.castfunc
          JOIN pg_namespace pn ON pn.oid = p.pronamespace
          WHERE ca.castsource = 'pg_catalog.text'::regtype AND ca.casttarget = a.atttypid
            AND ca.castfunc <> 0 AND at.typtype = 'd'
          LIMIT 1
        ) tx ON true
        WHERE n.nspname = ANY($1)
          AND c.relkind = ANY(ARRAY['r','v','m','f','p'])
          AND a.attnum > 0
          AND NOT a.attisdropped
        """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    for [
          schema,
          relation,
          name,
          type,
          base_type,
          position,
          notnull,
          default,
          is_pk,
          is_composite,
          read_fn,
          write_fn,
          text_fn,
          comment,
          enum_labels,
          max_length
        ] <- rows do
      %{
        schema: schema,
        relation: relation,
        name: name,
        type: type,
        base_type: base_type,
        position: position,
        notnull?: notnull,
        default: default,
        pk?: is_pk,
        composite?: is_composite,
        data_rep: data_rep(read_fn, write_fn, text_fn),
        comment: comment,
        enum_labels: enum_labels,
        max_length: max_length
      }
    end
  end

  # Build the `data_rep` map for a column, or `nil` when the column has no
  # registered representation casts (i.e. it is not a DOMAIN with such casts).
  defp data_rep(nil, nil, nil), do: nil

  defp data_rep(read_fn, write_fn, text_fn) do
    %{read: fn_tuple(read_fn), write: fn_tuple(write_fn), text: fn_tuple(text_fn)}
  end

  defp fn_tuple([schema, name]), do: {schema, name}
  defp fn_tuple(_), do: nil

  defp query_foreign_keys(conn, schemas) do
    sql = """
    SELECT
      n.nspname AS schema,
      c.relname AS relation,
      con.conname AS constraint,
      (
        SELECT array_agg(att.attname ORDER BY u.ord)
        FROM unnest(con.conkey) WITH ORDINALITY AS u(attnum, ord)
        JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = u.attnum
      ) AS columns,
      fn.nspname AS ref_schema,
      fc.relname AS ref_relation,
      (
        SELECT array_agg(att.attname ORDER BY u.ord)
        FROM unnest(con.confkey) WITH ORDINALITY AS u(attnum, ord)
        JOIN pg_attribute att ON att.attrelid = con.confrelid AND att.attnum = u.attnum
      ) AS ref_columns,
      -- The FK is "unique" (=> one-to-one when embedded as parent's child) when
      -- the constrained columns are exactly covered by a unique index / PK on
      -- the source table.
      EXISTS (
        SELECT 1 FROM pg_index ix
        WHERE ix.indrelid = con.conrelid
          AND (ix.indisunique OR ix.indisprimary)
          AND (
            SELECT array_agg(k ORDER BY k) FROM unnest(ix.indkey::int[]) AS k
          ) = (
            SELECT array_agg(k::int ORDER BY k::int) FROM unnest(con.conkey) AS k
          )
      ) AS is_unique
    FROM pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_class fc ON fc.oid = con.confrelid
    JOIN pg_namespace fn ON fn.oid = fc.relnamespace
    WHERE con.contype = 'f'
      AND n.nspname = ANY($1)
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    for [schema, relation, constraint, columns, ref_schema, ref_relation, ref_columns, is_unique] <-
          rows do
      %{
        schema: schema,
        relation: relation,
        constraint: constraint,
        columns: columns,
        ref_schema: ref_schema,
        ref_relation: ref_relation,
        ref_columns: ref_columns,
        unique?: is_unique
      }
    end
  end

  # View foreign keys.
  #
  # PostgREST lets a view participate in embeddings by *inheriting* the foreign
  # keys of the base tables it draws from. We reconstruct this by mapping each
  # view column to the base-table column it projects (via `pg_rewrite`/
  # `pg_depend`), then for every base-table FK whose source columns are all
  # exposed under the same names by the view, we emit an equivalent FK keyed on
  # the view (keeping the original constraint name, as PostgREST does).
  defp infer_view_foreign_keys(conn, schemas, base_fks, relations) do
    sql = """
    SELECT DISTINCT
      sch.nspname  AS view_schema,
      v.relname    AS view_name,
      vcol.attname AS view_column,
      srcsch.nspname AS src_schema,
      src.relname  AS src_relation,
      scol.attname AS src_column
    FROM pg_rewrite r
    JOIN pg_class v ON v.oid = r.ev_class AND v.relkind IN ('v','m')
    JOIN pg_namespace sch ON sch.oid = v.relnamespace
    JOIN pg_depend d
      ON d.objid = r.oid
     AND d.classid = 'pg_rewrite'::regclass
     AND d.refclassid = 'pg_class'::regclass
     AND d.deptype = 'n'
    JOIN pg_class src ON src.oid = d.refobjid AND src.relkind IN ('r','p')
    JOIN pg_namespace srcsch ON srcsch.oid = src.relnamespace
    JOIN pg_attribute scol
      ON scol.attrelid = src.oid AND scol.attnum = d.refobjsubid AND scol.attnum > 0
    JOIN pg_attribute vcol
      ON vcol.attrelid = v.oid AND vcol.attname = scol.attname AND vcol.attnum > 0
    WHERE sch.nspname = ANY($1)
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    # Map: {view_schema, view_name, src_schema, src_relation} =>
    #        %{src_column => view_column}
    mapping =
      Enum.reduce(rows, %{}, fn [vsch, vname, vcol, ssch, srel, scol], acc ->
        key = {vsch, vname, ssch, srel}
        Map.update(acc, key, %{scol => vcol}, &Map.put(&1, scol, vcol))
      end)

    fks_by_src = Enum.group_by(base_fks, &{&1.schema, &1.relation})

    for {{vsch, vname, ssch, srel}, colmap} <- mapping,
        fk <- Map.get(fks_by_src, {ssch, srel}, []),
        Enum.all?(fk.columns, &Map.has_key?(colmap, &1)) do
      # When the referenced relation is exposed under the *view's own* schema
      # (the area-schema mirror case, e.g. `ordering.tasks` -> `ordering.projects`),
      # point the inferred FK there so embeddings resolve within the exposed
      # schema rather than dangling into the base `test` schema.
      {ref_schema, ref_relation} =
        if Map.has_key?(relations, {vsch, fk.ref_relation}) do
          {vsch, fk.ref_relation}
        else
          {fk.ref_schema, fk.ref_relation}
        end

      %{
        schema: vsch,
        relation: vname,
        constraint: fk.constraint,
        columns: Enum.map(fk.columns, &Map.fetch!(colmap, &1)),
        ref_schema: ref_schema,
        ref_relation: ref_relation,
        ref_columns: fk.ref_columns,
        # Inherit the base FK's uniqueness so a one-to-one base relationship
        # (e.g. a PK that is also an FK, like `trash_details.id`) stays one-to-one
        # when embedded through the mirror view.
        unique?: fk.unique?
      }
    end
  end

  # View primary keys.
  #
  # A view that projects every column of its base table's primary key (under the
  # same names) inherits that PK. PostgREST uses the base PK to build `Location`
  # headers and resolve PUT upserts against mirror views. We map each view column
  # to the base column it projects (via `pg_rewrite`/`pg_depend`), then for every
  # base PK whose columns are all exposed by the view, emit the view's PK as the
  # mapped view column names.
  #
  # The mapping is TRANSITIVE, like upstream's recursive `key_dependencies`
  # query: a view selecting from another view inherits the PK of whatever table
  # ultimately backs it, however many views deep the chain runs. Only the
  # OUTERMOST view is restricted to the exposed schemas — the chain may pass
  # through views the instance does not expose.
  defp infer_view_primary_keys(conn, schemas) do
    sql = """
    WITH RECURSIVE view_col_deps AS (
      SELECT DISTINCT
        v.oid        AS view_oid,
        vcol.attname AS view_column,
        src.oid      AS src_oid,
        src.relkind  AS src_kind,
        scol.attname AS src_column
      FROM pg_rewrite r
      JOIN pg_class v ON v.oid = r.ev_class AND v.relkind IN ('v','m')
      JOIN pg_depend d
        ON d.objid = r.oid
       AND d.classid = 'pg_rewrite'::regclass
       AND d.refclassid = 'pg_class'::regclass
       AND d.deptype = 'n'
      JOIN pg_class src ON src.oid = d.refobjid AND src.relkind IN ('r','p','v','m')
      JOIN pg_attribute scol
        ON scol.attrelid = src.oid AND scol.attnum = d.refobjsubid AND scol.attnum > 0
      JOIN pg_attribute vcol
        ON vcol.attrelid = v.oid AND vcol.attname = scol.attname AND vcol.attnum > 0
      WHERE src.oid <> v.oid
    ),
    base_cols AS (
      SELECT view_oid, view_column, src_oid AS base_oid, src_column AS base_column
      FROM view_col_deps
      WHERE src_kind IN ('r','p')
      UNION
      SELECT d.view_oid, d.view_column, b.base_oid, b.base_column
      FROM view_col_deps d
      JOIN base_cols b ON b.view_oid = d.src_oid AND b.view_column = d.src_column
      WHERE d.src_kind IN ('v','m')
    ),
    base_pk AS (
      SELECT i.indrelid AS base_oid, a.attname AS pk_column, k.ord
      FROM pg_index i
      JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord) ON true
      JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
      WHERE i.indisprimary
    )
    SELECT sch.nspname, v.relname, bc.view_column, bp.ord
    FROM base_cols bc
    JOIN pg_class v ON v.oid = bc.view_oid
    JOIN pg_namespace sch ON sch.oid = v.relnamespace
    JOIN base_pk bp ON bp.base_oid = bc.base_oid AND bp.pk_column = bc.base_column
    WHERE sch.nspname = ANY($1)
    ORDER BY sch.nspname, v.relname, bp.ord
    """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas])

    rows
    |> Enum.group_by(fn [vsch, vname, _col, _ord] -> {vsch, vname} end)
    |> Map.new(fn {key, group} ->
      cols =
        group
        |> Enum.sort_by(fn [_s, _n, _c, ord] -> ord end)
        |> Enum.map(fn [_s, _n, col, _ord] -> col end)
        |> Enum.uniq()

      {key, cols}
    end)
  end

  # Computed columns and computed relationships.
  #
  # A function `f(rel)` defined in one of the exposed schemas whose single
  # argument is the composite row type of an exposed relation is a "computed
  # member" of that relation:
  #
  #   * returns a scalar (non-set, non-composite) => computed column
  #   * returns SETOF <other relation> => computed relationship (ROWS estimate
  #     decides cardinality: ROWS 1 => many-to-one single object).
  #
  # A computed member has TWO schema identities and they need not agree: the
  # schema the FUNCTION lives in (`pronamespace`) and the schema of the
  # RELATION it extends (the first argument's `relnamespace`). PostgREST keys
  # the member by the relation and carries the function's schema separately
  # (`allComputedRels` selects `rel_table_schema` from the argument type and
  # the function's own namespace as `relFunction`), because the docs allow the
  # function to sit anywhere exposed or on the extra search path. Keying by the
  # function's schema instead would drop the member (no same-named relation in
  # that schema) or bind it to the wrong relation (#100), so `schema`/`relation`
  # below describe the argument relation and `fn_schema` the function.
  #
  # The two identities also get two different schema filters (#106). The
  # argument relation must be exposed (`$1`) — a computed member of a hidden
  # relation is not addressable. The function only has to be *reachable*
  # (`$2` = exposed schemas plus `db-extra-search-path`), which is what the docs
  # mean by "created in the exposed schema or in a schema in the extra search
  # path"; upstream's `allComputedRels` puts no schema filter on the function at
  # all and lets `search_path` sort it out. `$2` is ordered exposed-first so
  # `rank_fn_schemas/2` below can resolve a name defined in two reachable
  # schemas the way `search_path` order would have.
  defp query_computed(conn, schemas, extra_search_path) do
    fn_schemas = Enum.uniq(schemas ++ extra_search_path)

    sql =
      @base_types_cte <>
        """
        SELECT
          arg_n.nspname AS schema,
          arg_rel.relname AS relation,
          pn.nspname    AS fn_schema,
          p.proname     AS name,
          p.proretset   AS retset,
          ret_n.nspname AS ret_schema,
          ret_rel.relname AS ret_relation,
          p.prorows     AS rows,
          ret_t.typtype AS ret_typtype,
          -- The computed field's `cfBaseType` (same rule as a column's, below).
          CASE
            WHEN ret_t.typtype = 'd' AND ret_bn.nspname = 'pg_catalog'
            THEN format_type(ret_bt.base_oid, NULL)
            ELSE format_type(p.prorettype, NULL)
          END AS ret_base_type
        FROM pg_proc p
        JOIN pg_namespace pn ON pn.oid = p.pronamespace
        JOIN pg_type arg_t ON arg_t.oid = p.proargtypes[0]
        JOIN pg_class arg_rel ON arg_rel.oid = arg_t.typrelid
        JOIN pg_namespace arg_n ON arg_n.oid = arg_rel.relnamespace
        JOIN pg_type ret_t ON ret_t.oid = p.prorettype
        LEFT JOIN bier_base_types ret_bt ON ret_bt.oid = p.prorettype
        LEFT JOIN pg_type ret_bpt ON ret_bpt.oid = ret_bt.base_oid
        LEFT JOIN pg_namespace ret_bn ON ret_bn.oid = ret_bpt.typnamespace
        LEFT JOIN pg_class ret_rel ON ret_rel.oid = ret_t.typrelid
        LEFT JOIN pg_namespace ret_n ON ret_n.oid = ret_rel.relnamespace
        WHERE pn.nspname = ANY($2)
          AND p.pronargs = 1
          AND arg_t.typtype = 'c'
          AND arg_n.nspname = ANY($1)
        """

    %Postgrex.Result{rows: rows} = Postgrex.query!(conn, sql, [schemas, fn_schemas])

    {cols, rels} =
      rows
      |> rank_fn_schemas(fn_schemas)
      |> Enum.reduce({[], []}, fn
        [
          schema,
          relation,
          fn_schema,
          name,
          retset,
          ret_schema,
          ret_relation,
          nrows,
          ret_typtype,
          ret_base
        ],
        {cols, rels} ->
          cond do
            # SETOF composite that maps to a real relation => computed relationship
            retset and ret_typtype == "c" and ret_relation != nil ->
              {cols,
               [
                 %{
                   schema: schema,
                   relation: relation,
                   fn_schema: fn_schema,
                   name: name,
                   ref_schema: ret_schema,
                   ref_relation: ret_relation,
                   rows: nrows
                 }
                 | rels
               ]}

            # scalar, non-set => computed column
            not retset and ret_typtype != "c" ->
              {[
                 %{
                   schema: schema,
                   relation: relation,
                   fn_schema: fn_schema,
                   name: name,
                   base_type: ret_base
                 }
                 | cols
               ], rels}

            true ->
              {cols, rels}
          end
      end)

    %{columns: cols, relations: rels}
  end

  # Resolve a computed field name defined for the same relation in more than one
  # reachable schema. Upstream never has to: it renders the call unqualified and
  # lets `search_path` order decide. Bier carries the function's schema and
  # renders it explicitly, so the choice has to be made here — deliberately, and
  # the same way `search_path` would have: exposed schemas first (in
  # `db-schemas` order), then `db-extra-search-path` entries in their configured
  # order. `fn_schemas` is already in exactly that order.
  #
  # Rows are `[schema, relation, fn_schema, name | _]`; the winner is the
  # first survivor per `{arg schema, arg relation, name}`.
  defp rank_fn_schemas(rows, fn_schemas) do
    rank = fn_schemas |> Enum.with_index() |> Map.new()

    rows
    |> Enum.sort_by(fn [_schema, _relation, fn_schema | _] -> Map.get(rank, fn_schema, 0) end)
    |> Enum.uniq_by(fn [schema, relation, _fn_schema, name | _] -> {schema, relation, name} end)
  end
end
