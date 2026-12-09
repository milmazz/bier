defmodule Bier.Embed do
  @moduledoc """
  Resource embedding (PostgREST `select=...,rel(...)`) for the read pipeline.

  Given the parsed select tree, the source `Relation`, its SQL alias, and the
  full introspection map, this module produces:

    * `build_row_select/7` — the named select list (`{expr, out_name}` pairs)
      for a derived table whose row record the executor aggregates with
      `json_agg`. Scalar fields, json-paths, casts, aggregates, computed
      columns, embeds (many-to-one / one-to-many / many-to-many / one-to-one /
      spread / computed relationships) are rendered here as correlated
      sub-queries or, for spread, pulled up through a `LEFT JOIN LATERAL`.
    * `inner_join_where/6` — the extra `WHERE` predicate that an `!inner` embed
      (or an embedded filter that implies inner) adds to the *source* query so
      rows whose embedding is empty are dropped.
    * `group_by/4` — the implicit `GROUP BY` clause when plain fields are mixed
      with aggregates, including the ones a to-one spread hoists up.
    * `validate_aggregates/2` — the `db-aggregates-enabled` gate (PGRST123).

  Relationship resolution walks the foreign keys discovered by
  `Bier.Introspection`, plus computed relationships (SETOF-returning functions).
  Disambiguation errors (`PGRST200` / `PGRST201`) are thrown as
  `{:embed_error, body}` and turned into responses by the controller.
  """

  alias Bier.Introspection.Relation
  alias Bier.QueryExecutor, as: QE

  defmodule Meta do
    @moduledoc false
    # What one level of the select list reports to the level above:
    #
    #   * `aggregated?` — an aggregate is applied HERE, so this level needs the
    #     implicit `GROUP BY` (PostgREST's `noSelectsAreAggregated &&
    #     noRelSelectsAreAggregated`). It is also what makes an aggregate under
    #     a to-many spread detectable, i.e. PGRST127.
    #   * `hoists` — `{out_name, agg}` pairs a to-one spread defers to its
    #     parent.
    #   * `group_terms` — the `GROUP BY` terms this level's columns contribute
    #     (`groupTermFromRelSelectField`): a spread's joined columns, a `*`'s
    #     expanded column list, and the source-side join columns a non-spread
    #     embed's correlated subquery reads. Plain fields of this level are
    #     still collected by `group_by/4` straight off the nodes. A column may
    #     contribute several terms (a composite foreign key), so `group` is a
    #     term, a list of them, or nil.
    #   * `spread_aliases` — `canonical embed name => LATERAL alias`, so a
    #     related `order=<spread>(<col>)` can read the joined column instead of
    #     building a correlated subquery the `GROUP BY` would then reject.
    #
    # A struct rather than a bare map so `%Meta{meta | …}` catches a typo'd key
    # at compile time. `hoists` and `group_terms` accumulate in reverse and are
    # flipped once by `finish_meta/1`. Declared up here because a nested module
    # must exist before the struct is expanded at its first use below.
    defstruct aggregated?: false, hoists: [], group_terms: [], spread_aliases: %{}
  end

  # The plan keys whose map is keyed by an embed path.
  @embed_path_keys [:embed_filters, :embed_orders, :embed_limits, :embed_offsets]

  @doc """
  Resolve the embed *target names* a request's filters, orders, limits and
  offsets used, rewriting each path to the embed's canonical name.

  PostgREST resolves `<target>.<...>` query params against the select tree with
  `matchTarget`, which under `url-use-legacy-target-names = true` accepts either
  the embed's alias or its relation name, and binds the param to the **first**
  matching node (`Plan.hs` `updateNode … find`). Both spellings are normalised
  here to `alias || relation`, the key the SQL builder routes on, so that:

    * an aliased embed still answers to its relation name (`tasks.name` for
      `the_tasks:tasks(...)`), and
    * embedding the same relation twice keeps the two filters apart — the plain
      node claims `tasks.` before the aliased node can (v16.0's "unexpected
      results when embedding and filtering the same table more than once" fix).

  When one embed is addressed by both spellings (`a.id=gt.2&orders.note=eq.x`
  for `a:orders(...)`), PostgREST's `addFilters` folds every filter into the
  same node, so the filters are ANDed. The same happens here. For `order`,
  `limit` and `offset` there is nothing to concatenate, and upstream has no
  rule for two spellings of a range; the parsed plan is a map and no longer
  knows request order. Bier's own rule: the value given under the canonical
  name (the alias) wins. With nested embeds the rule is per segment: of the
  colliding paths, the one that uses the canonical name at the first segment
  where they differ wins.

  Every legacy match is recorded in the plan's `:legacy_target_names` as a
  `{relation_name, alias}` pair (`relIsLegacyTargetNameMatch`), which
  `Bier.Plugs.Warning` turns into the deprecation `Warning` header.

  A target name that resolves to no node is a 400 PGRST108 (`updateNode`'s
  `NotEmbedded`), returned as `{:error, {:embed_not_selected, name}}` — or, when
  the name would have resolved under the legacy rule (i.e. it is the relation
  name of an *aliased* embed and `legacy?` is false),
  `{:error, {:embed_not_selected, name, alias}}`, which carries the
  alias-specific `details`/`hint` PostgREST builds from `findLegacyUsage`.
  """
  @spec resolve_target_names(map(), boolean()) ::
          {:ok, map()}
          | {:error,
             {:embed_not_selected, String.t()} | {:embed_not_selected, String.t(), String.t()}}
  def resolve_target_names(plan, legacy? \\ true) when is_map(plan) do
    paths =
      @embed_path_keys
      |> Enum.flat_map(&Map.keys(Map.get(plan, &1) || %{}))
      |> Enum.uniq()

    {rewrites, legacy} = resolve_level(Map.get(plan, :select), paths, legacy?)

    plan =
      @embed_path_keys
      |> Enum.reduce(plan, fn key, acc ->
        case Map.get(acc, key) do
          nil -> acc
          map -> Map.put(acc, key, rekey(map, rewrites, collision_rule(key)))
        end
      end)
      |> Map.put(:legacy_target_names, Enum.uniq(legacy))

    {:ok, plan}
  catch
    {:not_embedded, reason} -> {:error, reason}
  end

  @doc """
  The columns of `source` that the embed `embed` (a `%{kind: :embed}` select
  node) joins on, as `{:ok, columns}`: for a many-to-one, one-to-many or
  one-to-one relationship the source side of its foreign key, for a
  many-to-many one the columns the junction references in `source`
  (`junColsSource`). Upstream's `inferColsEmbedNeeds` (`Plan.hs`) adds them to
  a write's `RETURNING`, so the representation can join the written rows.

  `:all` for a computed relationship — a function of the whole row — and for
  an embed that resolves to no relationship or to several. It never throws:
  the representation's read reports that error (PGRST200 / PGRST201) before
  any statement is sent.
  """
  @spec source_join_columns(map(), Relation.t(), map()) :: {:ok, [String.t()]} | :all
  def source_join_columns(embed, %Relation{} = source, relations) do
    case resolve_relationship(embed, source, relations) do
      %{join_cond: {:direct, pairs}} -> {:ok, Enum.map(pairs, fn {_other, col} -> col end)}
      %{join_cond: {:via, jpairs, _tpairs}} -> {:ok, Enum.map(jpairs, fn {_jun, col} -> col end)}
      %{join_cond: :computed} -> :all
    end
  catch
    {:embed_error, _reason} -> :all
    {:embed_error_raw, _reason} -> :all
  end

  defp collision_rule(:embed_filters), do: :concat
  defp collision_rule(_key), do: :canonical_wins

  defp rekey(map, rewrites, on_collision) do
    map
    |> Enum.group_by(fn {path, _value} -> Map.get(rewrites, path, path) end)
    |> Map.new(fn
      {canonical, [{_path, value}]} -> {canonical, value}
      {canonical, spellings} -> {canonical, merge_spellings(spellings, canonical, on_collision)}
    end)
  end

  defp merge_spellings(spellings, _canonical, :concat),
    do: Enum.flat_map(spellings, fn {_path, value} -> value end)

  # `[true, false] > [false, true]`: lists compare element by element and
  # `false < true`, so the maximum is the path that is canonical at the first
  # segment where two of them differ.
  defp merge_spellings(spellings, canonical, :canonical_wins) do
    {_path, value} =
      Enum.max_by(spellings, fn {path, _value} ->
        Enum.zip_with(path, canonical, &(&1 == &2))
      end)

    value
  end

  @doc """
  Reject aggregate functions when `db-aggregates-enabled` is off.

  PostgREST's `validateAggFunctions` walks the *whole* read-plan tree and fails
  as soon as any node's select list carries an aggregate, so an aggregate
  nested in an embed — spread or not — is rejected exactly like a top-level
  one. It runs BEFORE `hoistSpreadAggFunctions` (`Plan.hs` L387-L389), which is
  what keeps a hoisted spread aggregate in scope: hoisting moves the aggregate
  off the child's select list, so a check running after it would let
  `?select=...projects(id.count())` through.
  """
  @spec validate_aggregates(map(), boolean()) :: {:ok, map()} | {:error, :aggregates_not_allowed}
  def validate_aggregates(plan, true), do: {:ok, plan}

  def validate_aggregates(plan, _enabled?) do
    if any_aggregate?(Map.get(plan, :select)) do
      {:error, :aggregates_not_allowed}
    else
      {:ok, plan}
    end
  end

  defp any_aggregate?(nodes) when is_list(nodes) do
    Enum.any?(nodes, fn
      %{kind: :agg} -> true
      %{kind: :embed} = e -> any_aggregate?(e.select)
      _ -> false
    end)
  end

  defp any_aggregate?(_nodes), do: false

  # Resolve one level of the select tree: group the paths by their head, hand
  # each group to the node that owns it, then recurse with the tails.
  defp resolve_level(nodes, paths, legacy?) when is_list(nodes) and paths != [] do
    paths
    |> Enum.group_by(&hd/1)
    |> Enum.reduce({%{}, []}, fn {head, group}, {rewrites, legacy} ->
      case owner(nodes, head, legacy?) do
        :none ->
          throw({:not_embedded, not_embedded(nodes, head, legacy?)})

        {node, canonical, legacy_match?} ->
          tails = for [_ | rest] <- group, rest != [], do: rest
          {child_rewrites, child_legacy} = resolve_level(child_nodes(node), tails, legacy?)

          rewrites =
            Enum.reduce(group, rewrites, fn [_ | rest] = path, acc ->
              Map.put(acc, path, [canonical | Map.get(child_rewrites, rest, rest)])
            end)

          {rewrites, legacy ++ legacy_pair(node, legacy_match?) ++ child_legacy}
      end
    end)
  end

  defp resolve_level(_nodes, _paths, _legacy?), do: {%{}, []}

  # The first node the target name resolves to, mirroring `find` over the
  # forest: a canonical (alias, else relation) match, or — only under the legacy
  # rule — an aliased node addressed by its relation name.
  defp owner(nodes, head, legacy?) do
    Enum.find_value(nodes, :none, fn
      %{kind: :embed} = e ->
        cond do
          canonical_name(e) == head -> {e, head, false}
          legacy? and e.target == head -> {e, canonical_name(e), true}
          true -> nil
        end

      _node ->
        nil
    end)
  end

  # The PGRST108 payload for an unresolvable target name. PostgREST's
  # `findLegacyUsage` re-runs the lookup under the legacy rule *only* when the
  # legacy rule is off; a name that then resolves must be the relation name of
  # an aliased embed, so the error names the alias to use instead. With the
  # legacy rule on there is nothing else to try and the plain form is used.
  defp not_embedded(nodes, head, false) do
    case owner(nodes, head, true) do
      {%{alias: al}, _canonical, true} when is_binary(al) -> {:embed_not_selected, head, al}
      _ -> {:embed_not_selected, head}
    end
  end

  defp not_embedded(_nodes, head, _legacy?), do: {:embed_not_selected, head}

  defp canonical_name(e), do: e.alias || e.target

  defp child_nodes(%{select: select}) when is_list(select), do: select
  defp child_nodes(_node), do: []

  defp legacy_pair(%{alias: al, target: target}, true) when is_binary(al), do: [{target, al}]
  defp legacy_pair(_node, _legacy_match?), do: []

  @doc """
  Build the named select list for a single row of `relation` (aliased as `al`),
  given the select `nodes`. Returns `{cols, laterals, meta, state}`: `cols` is a
  list of `{expr, out_name}` pairs (rendered with `render_cols/1`), `laterals` is
  a list of ` LEFT JOIN LATERAL (...) ON true` clauses contributed by spread
  embeds, and `meta` is what this level reports back to the one above it (see
  `Meta`). Aggregating the derived table's row record (instead of a
  `json_build_object` scalar, which spaces `"k" : v`) matches PostgREST's
  wire bytes — see issue #31. `embed_filters` maps embed paths to filter
  nodes. `qe` is the executor module (passed to avoid a compile cycle).

  `spread?` says whether these nodes belong to a **to-one spread** embed. Such a
  level does not aggregate: its aggregates are projected as bare operands and
  handed to the level above through `meta.hoists`, which is where they get
  applied — see `spread_entry/8`.
  """
  def build_row_select(
        nodes,
        %Relation{} = relation,
        al,
        embed_filters,
        state,
        qe,
        spread? \\ false
      ) do
    {entries, state} =
      Enum.flat_map_reduce(nodes, state, fn node, st ->
        build_node(node, relation, al, embed_filters, st, qe, spread?)
      end)

    {cols, laterals, meta} =
      Enum.reduce(entries, {[], [], %Meta{}}, fn
        {:col, expr, name, group, agg}, {cols, lats, %Meta{} = meta} ->
          {[{expr, name} | cols], lats, note_col(meta, name, group, agg)}

        {:lateral, sql}, {cols, lats, %Meta{} = meta} ->
          {cols, [sql | lats], meta}

        {:spread_alias, key, spr}, {cols, lats, %Meta{} = meta} ->
          {cols, lats, %Meta{meta | spread_aliases: Map.put(meta.spread_aliases, key, spr)}}
      end)

    {Enum.reverse(cols), Enum.reverse(laterals), finish_meta(meta), state}
  end

  # Every accumulator above prepends, so the built order is reversed exactly
  # once here rather than by appending per element. `group_terms` becomes SQL
  # text (`GROUP BY a, b`) and `hoists` is keyed by name, so neither depends on
  # the order — it is preserved to keep the generated SQL stable and diffable.
  defp finish_meta(%Meta{} = meta) do
    %Meta{meta | hoists: Enum.reverse(meta.hoists), group_terms: Enum.reverse(meta.group_terms)}
  end

  # Records one column's contribution into the level's `Meta`.
  defp note_col(%Meta{} = meta, name, group, agg) do
    meta = %Meta{meta | group_terms: Enum.reverse(List.wrap(group)) ++ meta.group_terms}

    case agg do
      :applied -> %Meta{meta | aggregated?: true}
      {:hoist, agg} -> %Meta{meta | hoists: [{name, agg} | meta.hoists]}
      nil -> meta
    end
  end

  @doc false
  # Render `{expr, out_name}` pairs as a SQL select list.
  def render_cols(cols) do
    Enum.map_join(cols, ", ", fn {expr, name} -> "#{expr} AS #{QE.quote_ident(name)}" end)
  end

  # ---- node dispatch -------------------------------------------------------

  defp build_node(node, relation, al, _ef, state, _qe, _spread?) when node == :star do
    {star_pairs(relation, al), state}
  end

  defp build_node(%{kind: :star}, relation, al, _ef, state, _qe, _spread?) do
    {star_pairs(relation, al), state}
  end

  defp build_node(%{kind: :field} = f, relation, al, _ef, state, _qe, _spread?) do
    name = f.alias || QE.json_output_name(f.column, f.json_path)
    expr = field_expr(f, relation, al)
    {[plain_col(expr, name)], state}
  end

  # `AGG(<field>)::<result cast>` — PostgREST's `pgFmtApplyAggregate agg aggCast
  # (pgFmtApplyCast cast (pgFmtTableCoerce table fld))`: the aggregated operand
  # is an ordinary select field (json path, read representation and *input* cast
  # included), and only the trailing cast applies to the aggregate's result.
  defp build_node(%{kind: :agg} = a, relation, al, _ef, state, _qe, false) do
    inner =
      case a.column do
        nil -> "#{a.fun}(*)"
        col -> "#{a.fun}(#{field_expr(agg_operand(a, col), relation, al)})"
      end

    {[{:col, apply_agg_cast(inner, a.cast), agg_name(a), nil, :applied}], state}
  end

  # The same aggregate one level inside a to-one spread: `hoistFromSelectFields`
  # strips the function (and its result cast) off the field and leaves the bare
  # operand behind, so the LATERAL projects a plain column and the parent
  # applies `AGG(...)` over the joined result. Aggregating in here instead would
  # run over the single joined row and be a no-op (`Plan.hs` L721-L733).
  #
  # A field-less `count()` has no operand to leave behind, so — exactly as
  # PostgREST's `cfFullRow` field does — it projects the whole row and the
  # parent counts that, which keeps a to-one embed that matched nothing (a NULL
  # composite from the outer join) out of the count.
  defp build_node(%{kind: :agg} = a, relation, al, _ef, state, _qe, true) do
    operand =
      case a.column do
        nil -> QE.quote_ident(al)
        col -> field_expr(agg_operand(a, col), relation, al)
      end

    {[{:col, operand, agg_name(a), nil, {:hoist, a}}], state}
  end

  # An empty-projection embed (`rel()`) establishes the relationship for null
  # filtering but contributes no key to the output row. It is still RESOLVED
  # first, for the PGRST200/PGRST201 `resolve_relationship/3` throws: `addRels`
  # (`Plan.hs` L602) runs `findRel` over every non-root node without reading its
  # select list, and `rsEmptyEmbed` only decides, later, how an already-resolved
  # embed renders. Short-circuiting before resolution answered an unresolvable
  # `bogus()` with a 200, or under a spread with a phantom-column 42703
  # (cases 11141-11144, #161).
  defp build_node(%{kind: :embed, empty: true} = e, relation, _al, _ef, state, _qe, _spread?) do
    _ = resolve_relationship(e, relation, state.relations)
    {[], state}
  end

  defp build_node(%{kind: :embed} = e, relation, al, ef, state, qe, spread?) do
    rel = resolve_relationship(e, relation, state.relations)
    build_embed(e, rel, relation, al, ef, state, qe, spread?)
  end

  # A column that carries no aggregate and no GROUP BY term of its own.
  defp plain_col(expr, name), do: {:col, expr, name, nil, nil}

  # PostgREST's `addAliases`/`fieldAliasForSpreadAgg`: an unaliased aggregate is
  # keyed by its function name, which is also the label Postgres would give the
  # column.
  defp agg_name(agg), do: agg.alias || agg.fun

  # `pgFmtApplyAggregate agg aggCast` — only the trailing cast applies to the
  # aggregate's *result*; the operand's own `::cast` is already in `expr`.
  defp apply_agg(expr, agg), do: apply_agg_cast("#{agg.fun}(#{expr})", agg.cast)

  defp apply_agg_cast(expr, nil), do: expr
  defp apply_agg_cast(expr, cast), do: QE.apply_cast(expr, cast)

  defp agg_operand(a, col),
    do: %{column: col, json_path: a.json_path, cast: a.input_cast}

  # `*` expands to the relation's whole column list, and each of those columns
  # groups itself: paired with an aggregate they are ordinary ungrouped columns
  # as far as Postgres is concerned, so without the terms the query is rejected
  # with `42803` (#145). PostgREST reaches the same place by expanding `*` in
  # the plan before `groupF` runs over the resulting fields.
  defp star_pairs(relation, al) do
    Enum.map(relation.columns, fn c ->
      expr = star_col_expr(relation, al, c.name)
      {:col, expr, c.name, expr, nil}
    end)
  end

  # ---- scalar field expr ---------------------------------------------------

  defp field_expr(%{column: col} = f, relation, al) do
    base =
      if col in relation.computed_columns do
        QE.computed_field_call(relation, col, al)
      else
        QE.column_expr_aliased(col, f.json_path, al, relation)
      end

    # Apply the column's read representation before any explicit `::cast`,
    # unless a json path navigates into the value (then the base value is used).
    base = if f.json_path == [], do: QE.apply_read_rep(base, relation, col), else: base
    if f.cast, do: QE.apply_cast(base, f.cast), else: base
  end

  # Column value for a `*` expansion, applying the column's read representation.
  defp star_col_expr(relation, al, col) do
    QE.apply_read_rep(col_expr(al, col), relation, col)
  end

  # ---- embed rendering -----------------------------------------------------

  defp build_embed(e, rel, source, src_alias, ef, state, qe, spread?) do
    %{relation: target, kind: kind, join_cond: join} = rel

    depth = state.embed_depth + 1
    child_alias = target |> from_alias(rel, depth) |> inner_alias(src_alias)
    out_name = e.alias || rel.embed_key

    # PostgREST's `relAggAlias` (`Plan.hs` L541):
    # `qiName (relTable r) <> "_" <> fromMaybe relName relAlias <> "_" <> show depth`
    # — the SOURCE table's name, the embed as the request spelled it (alias
    # wins), and the node's depth in the read plan. It is only ever an internal
    # identifier, so bier reproduces the formula for one reason: it is the name
    # Postgres quotes back when a spread's projection references a column the
    # LATERAL under that alias does not project, and case 11139 pins that
    # message verbatim (`column factories_processes_1.process_costs does not
    # exist`).
    agg_alias = "#{source.name}_#{canonical_name(e)}_#{depth}"

    # Every parameter this subtree binds from here on is bound INTO the SQL it
    # is about to build, and `QE.bind/3` is a strict stack: prepend the value,
    # increment the counter, never renumber. So this pair is exactly the prefix
    # to rewind to if that SQL is thrown away — which is what a spread merging
    # no columns does below.
    binds = {state.count, state.params}

    # Filter/order/limit/offset keys have already been resolved to this embed's
    # canonical name by `resolve_target_names/2` (which is where the alias vs
    # relation-name spellings are reconciled), so routing is an exact match.
    segments = [embed_segment(e, rel)]

    {own_filters, deeper_filters} = pop_embed_filters(ef, segments)

    # A filter of this embed whose column names one of ITS OWN embeds is a null
    # filter on that nested resource (`child.grandchild=not.is.null`), not a
    # column of `target`. `addNullEmbedFilters` recurses into the whole forest,
    # so the rewrite is applied at every depth (case 1194).
    own_filters = rewrite_null_embed_filters(own_filters, e.select, deeper_filters)

    {own_order, deeper_orders} = pop_embed_orders(state.embed_orders, segments)
    {own_limit, deeper_limits} = pop_embed_paged(state.embed_limits, segments)
    {own_offset, deeper_offsets} = pop_embed_paged(state.embed_offsets, segments)

    # `db-max-rows` bounds every node of the read tree, not only its root:
    # `treeRestrictRange` maps `nodeRestrictRange maxRows` over the whole
    # `ReadPlanTree` (`Plan.hs` L563-L568). `state.max_rows` is nil where it does
    # not apply — unconfigured, or the representation a write returns (#179).
    own_limit = restrict_limit(own_limit, state.max_rows)

    # Descend into the child scope (the embed's own relation + the embed-keyed
    # orders/limits/offsets routed deeper), then restore the parent scope —
    # only the parameter accumulator and embed sequence survive the descent.
    saved =
      Map.take(state, [:relation, :embed_depth, :embed_orders, :embed_limits, :embed_offsets])

    child_scope = %{
      state
      | relation: target,
        embed_depth: depth,
        embed_orders: deeper_orders,
        embed_limits: deeper_limits,
        embed_offsets: deeper_offsets
    }

    # Only a TO-ONE spread defers its aggregates upward; a to-many spread and a
    # plain JSON embed both aggregate in place (`Plan.hs` L755-L757).
    to_one_spread? = e.spread and kind == :one

    {child_cols, child_laterals, child_meta, state} =
      build_row_select(
        e.select,
        target,
        child_alias,
        deeper_filters,
        child_scope,
        qe,
        to_one_spread?
      )

    check_to_many_spread_agg(e, kind, child_meta)

    # An `!inner` embedding NESTED inside this one propagates its filter up to
    # here as well: a child row whose own inner embedding is empty is dropped
    # from the array, which is what makes a two-level `!inner` chain shrink
    # every level instead of only the deepest one (case 1192).
    {nested_inner, state} =
      inner_join_clauses(e.select, target, child_alias, deeper_filters, state, qe)

    # `own_filters` target the embed's own columns (e.g. `tasks.id=gte.5`), so
    # they must render while `state.relation` is still `target` — a coltype
    # lookup against the (already-restored) parent relation would silently
    # fall back to `:text` and bind a raw string where Postgres expects the
    # column's real type (e.g. integer), causing a Postgrex encode error (#72).
    {where_sql, state} =
      build_embed_where(join, own_filters, nested_inner, child_alias, src_alias, state, qe)

    state = struct!(state, saved)

    {order_sql, state} =
      build_order_advanced(
        own_order,
        e.select,
        target,
        child_alias,
        state,
        qe,
        child_meta.spread_aliases
      )

    page_sql = paginate_sql(own_limit, own_offset)

    from = from_clause(target, child_alias, rel, src_alias)
    lateral_sql = Enum.join(child_laterals, "")
    child_select = child_select_list(child_cols)

    # `readPlanToQuery` emits `groupF` at every level, not just the root: an
    # embed that mixes plain fields with an aggregate needs its own implicit
    # GROUP BY inside the subquery. A to-one spread never has one — its
    # aggregates were hoisted out, leaving nothing to group by.
    {group_sql, having} = group_by(e.select, child_alias, target, child_meta)

    inner_base =
      "SELECT #{child_select} FROM #{from}#{lateral_sql}#{where_sql}" <>
        group_sql <> having <> order_sql

    # `generateSpreadSelectFields`'s `JsonEmbed` branch (`Plan.hs` L716) names one
    # spread field after every embedded relation UNCONDITIONALLY — it never
    # consults the `rsEmptyEmbed` flag L693-L697 computes for the non-spread
    # path. So a nested EMPTY embed still puts its name in the spread's
    # projection while contributing no column to the LATERAL that projection
    # reads from, and the reference dangles (case 11139). The `Spread` branch
    # (L718) splices the nested spread's own field list instead, which for an
    # empty nested spread is `[]` — so that spelling really does contribute
    # nothing (case 11140).
    phantoms = if e.spread, do: spread_phantom_fields(e.select), else: []

    cond do
      # A spread that merges no columns contributes nothing at all, so it emits
      # no LATERAL — the same answer `build_node/7` gives the literally-empty
      # parens list (`...rel()`, parser `empty: true`, case 11138). The two
      # spellings reach this differently: `...rel()` short-circuits at the node,
      # while a spread whose projection is made up entirely of nested empty
      # SPREADS (`...processes(...process_costs())`, case 11140) is
      # `empty: false` at the outer node and only turns out to project nothing
      # once its children have been built. Which is why the decision is here and
      # not up beside that short-circuit: the emptiness is not knowable before
      # the descent, and the descent is also what resolves the relationship
      # (PGRST200) and pops this embed's filters, neither of which may be
      # skipped.
      #
      # Keeping the join is what is unsafe: with no `child_cols` there are no
      # `json_agg`s, and the aggregate list is the only thing making the `:many`
      # subquery an aggregate query — one that returns exactly one row over zero
      # rows. `SELECT  FROM (…)` is legal SQL that is not an aggregate query, so
      # the join would return one row per child and multiply the parent rows
      # (#154).
      #
      # Dropping it is safe because a spread's LATERAL is a pure column source:
      # it is always a LEFT JOIN, so it never filters (`!inner` propagates
      # through the parent's `EXISTS` clauses in `inner_join_clauses/6`, built
      # separately from this select list), and the alias it registers is read
      # only by spread order terms (`spread_order_expr/3`), which have no column
      # here to name — `spread_col_name/2` only matches `%{kind: :field}` nodes,
      # precisely the nodes whose absence makes `child_cols` empty.
      #
      # `child_meta` is discardable for the same reason: every hoist and every
      # `:applied` flag on it originates from a `{:col, …}` entry, so an empty
      # `child_cols` implies an empty `Meta`. `inner_base` is not — it carries
      # the binds this subtree made on the way down, which have to be rewound
      # with it, or Postgrex is handed a parameter the final statement no longer
      # mentions (and, with a root filter alongside, a `$2` with no `$1`).
      e.spread and child_cols == [] and phantoms == [] ->
        {count, params} = binds
        {[], %{state | count: count, params: params}}

      e.spread ->
        spread_entry(
          kind,
          %{
            cols: child_cols,
            phantoms: phantoms,
            key: canonical_name(e),
            alias: agg_alias
          },
          child_meta,
          inner_base,
          page_sql,
          state,
          spread?
        )

      true ->
        empty_inner = "SELECT 1 FROM #{from}#{where_sql}#{order_sql}"
        sub = json_embed_expr(kind, child_cols, inner_base, empty_inner, page_sql)
        {[{:col, sub, out_name, source_join_terms(join, src_alias), nil}], state}
    end
  end

  # PostgREST's `fromAlias` for an embedded node (`Plan.hs` L583):
  # `newAlias = Just (qiName (relForeignTable r) <> "_" <> show depth)` — the
  # embedded table's name and the node's DEPTH, root 0. Like `relAggAlias` it is
  # an internal identifier that leaks into user-facing errors: it qualifies every
  # column the embed selects, so an unknown one comes back as `column
  # factories_1.banana does not exist` (case 1531). A per-request counter made
  # that name depend on unrelated sibling embeds (1532) and on nothing about
  # nesting (1533), #162. Two sibling embeds of the same table at one depth
  # share the alias, harmlessly: each lives in its own subquery.
  #
  # The many-to-many branch (`Plan.hs` L590) sets no alias at all — "m2m does
  # internal implicit joins that don't need aliasing" — so the subquery reads
  # the bare table and the message names it unaliased (case 1534).
  defp from_alias(target, %{via: {_jrel, _}}, _depth), do: target.name
  defp from_alias(target, _rel, depth), do: "#{target.name}_#{depth}"

  # An embed's subquery correlates its own alias with the alias of the row it
  # hangs off, so the two must differ — and they need not: an embed of `items`
  # at depth 1 is `items_1`, which is also a perfectly good name for the root
  # relation, and then `"items_1"."id" = "items_1"."item_id"` compares the
  # embedded table with itself. Upstream never meets this because it refers to
  # the root by its schema-qualified name rather than by an alias. On a clash
  # the embed's alias grows a trailing underscore; `<alias>_j`, the name
  # `from_clause/4` gives a junction, is kept clear of the outer alias too
  # (#179).
  defp inner_alias(candidate, outer) when candidate == outer or candidate <> "_j" == outer,
    do: inner_alias(candidate <> "_", outer)

  defp inner_alias(candidate, _outer), do: candidate

  # Embed internals go through jsonb (to_jsonb / json_agg(to_jsonb(…))):
  # PostgREST renders embedded objects jsonb-style — `": "` spacing and jsonb
  # key normalization — while parent rows stay compact. Live-verified against
  # PostgREST 14.12 (spec §0). An all-empty child select (only empty embeds,
  # e.g. `rel(sub())`) still renders `{}` rows, as json_build_object() did — the
  # jsonb wrapper over the `_bier_empty_row` placeholder column would produce
  # `{"_bier_empty_row": {}}`, so it is special-cased to a bare `'{}'::json`.
  defp json_embed_expr(:one, [], _inner_base, empty_inner, _page_sql),
    do: "(SELECT '{}'::json FROM (#{empty_inner} LIMIT 1) _bier_c)"

  defp json_embed_expr(:many, [], _inner_base, empty_inner, page_sql),
    do:
      "COALESCE((SELECT json_agg('{}'::json) FROM (#{empty_inner}#{page_sql}) _bier_c), '[]'::json)"

  defp json_embed_expr(:one, _cols, inner_base, _empty_inner, _page_sql),
    do: "(SELECT to_jsonb(_bier_c) FROM (#{inner_base} LIMIT 1) _bier_c)"

  defp json_embed_expr(:many, _cols, inner_base, _empty_inner, page_sql) do
    "COALESCE((SELECT json_agg(to_jsonb(_bier_c)) " <>
      "FROM (#{inner_base}#{page_sql}) _bier_c), '[]'::json)"
  end

  # A child select that projects no columns (e.g. every node is an empty
  # embed) still renders `{}` rows, as json_build_object() did.
  defp child_select_list([]), do: "'{}'::json AS _bier_empty_row"
  defp child_select_list(cols), do: render_cols(cols)

  # Spread merges the embedded resource's columns into the parent row.
  # PostgREST implements this by pulling the child's columns up through a
  # LEFT JOIN LATERAL, so a missing to-one row contributes NULL columns (the
  # keys stay present, value null) with no COALESCE template needed. A to-many
  # spread aggregates each child column into a JSON array under its key
  # (PostgREST v12.1 semantics).
  #
  # Aggregates the child hoisted (`child_meta.hoists`) are applied HERE, over
  # the joined column — `hoistIntoRelSelectFields` + `pgFmtSpreadSelectItem`.
  # Unless this level is itself a to-one spread, in which case they ride one
  # more level up under the same name, which is what makes a chain of nested
  # spreads aggregate at the outermost level ("we hoist until we reach the root
  # node, or until we reach a ReadPlan that will be embedded a JSON object or
  # JSON array"). Every column that is NOT aggregated becomes a `GROUP BY` term
  # for this level (`groupTermFromRelSelectField`).
  #
  # `spread.cols` and `spread.phantoms` are never BOTH empty here: a spread that
  # merges nothing at all emits no LATERAL, and `build_embed/8` takes that case
  # before this is called (#154). `phantoms` are the spread fields a nested
  # empty embed names without projecting (see `spread_phantom_fields/1`): they
  # join the parent's reference list but not the LATERAL's projection, which is
  # exactly the dangling reference PostgREST emits and Postgres rejects with
  # `42703` (case 11139). Reaching here on phantoms alone leaves the `:many`
  # aggregate list empty, so that LATERAL is no longer an aggregate query and
  # would multiply the parent rows (#154) — which never shows, because the
  # dangling reference fails the statement at parse analysis, before a row is
  # read.
  defp spread_entry(kind, spread, child_meta, inner_base, page_sql, state, spread?) do
    %{cols: child_cols, phantoms: phantoms, key: key, alias: agg_alias} = spread
    spr = QE.quote_ident(agg_alias)

    lateral =
      case kind do
        :one ->
          " LEFT JOIN LATERAL (#{inner_base} LIMIT 1) #{spr} ON true"

        :many ->
          aggs =
            Enum.map_join(child_cols, ", ", fn {_expr, name} ->
              q = QE.quote_ident(name)
              "COALESCE(json_agg(_bier_s.#{q}), '[]'::json) AS #{q}"
            end)

          " LEFT JOIN LATERAL (SELECT #{aggs} FROM (#{inner_base}#{page_sql}) _bier_s) " <>
            "#{spr} ON true"
      end

    hoists = Map.new(child_meta.hoists)

    cols =
      Enum.map(child_cols, fn {_expr, name} ->
        ref = "#{spr}.#{QE.quote_ident(name)}"

        case {Map.fetch(hoists, name), spread?} do
          {{:ok, agg}, true} -> {:col, ref, name, nil, {:hoist, agg}}
          {{:ok, agg}, false} -> {:col, apply_agg(ref, agg), name, nil, :applied}
          {:error, _} -> {:col, ref, name, ref, nil}
        end
      end)

    phantom_cols =
      Enum.map(phantoms, fn name ->
        ref = "#{spr}.#{QE.quote_ident(name)}"
        {:col, ref, name, ref, nil}
      end)

    {cols ++ phantom_cols ++ [{:lateral, lateral}, {:spread_alias, key, spr}], state}
  end

  # The spread fields a nested EMPTY embed contributes without projecting a
  # column for them — PostgREST's `relSelectToSpread` (`Plan.hs` L714-L719):
  #
  #   * its `JsonEmbed` branch (L716) emits a field named after the embed
  #     unconditionally, `rsEmptyEmbed` or not, so `...processes(process_costs())`
  #     references a column the LATERAL never projects and Postgres answers
  #     `42703` (case 11139);
  #   * its `Spread` branch (L718) splices the nested spread's own field list,
  #     which is `[]` for an empty one — so `...processes(...process_costs())`
  #     contributes nothing and stays a 200 (case 11140).
  #
  # A non-empty embed is absent from both lists: it projects a real column into
  # `child_cols` under the same name, so its spread reference resolves.
  #
  # The `spread: true` clause is load-bearing and must stay ordered first: a
  # nested empty spread is BOTH `spread: true` and `empty: true`, and letting
  # the second clause claim it would emit a phantom for `...process_costs()`
  # and break 11140. It contributes nothing of its own, though — a nested
  # spread's own phantoms already reach this projection through `phantom_cols`
  # above, so recursing into `e.select` here would name them a second time,
  # where `Plan.hs` L718 splices them exactly once.
  defp spread_phantom_fields(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      %{kind: :embed, spread: true} -> []
      %{kind: :embed, empty: true} = e -> [canonical_name(e)]
      _node -> []
    end)
  end

  defp spread_phantom_fields(_nodes), do: []

  # PGRST127: an aggregate under a one-to-many / many-to-many spread — its own
  # (`anyAggSel`) or one a nested to-one spread hoisted into it
  # (`anyAggRelSel`) — is rejected outright rather than aggregated over the
  # json_agg'd array, where the result would be meaningless
  # (`addToManyOrderSelects`).
  defp check_to_many_spread_agg(%{spread: true}, :many, %Meta{aggregated?: true}),
    do: throw({:embed_error_raw, :agg_in_to_many_spread})

  defp check_to_many_spread_agg(_e, _kind, _child_meta), do: :ok

  defp from_clause(target, child_alias, %{via: nil, join_cond: jc}, _src) when jc != :computed do
    "#{QE.qrel(target)} #{QE.quote_ident(child_alias)}"
  end

  defp from_clause(target, child_alias, %{via: {jrel, _}}, _src) do
    jalias = child_alias <> "_j"

    "#{QE.qrel(jrel)} #{QE.quote_ident(jalias)}, #{QE.qrel(target)} #{QE.quote_ident(child_alias)}"
  end

  defp from_clause(_target, child_alias, %{computed: {fn_schema, fn_name}}, src_alias) do
    "#{QE.quote_ident(fn_schema)}.#{QE.quote_ident(fn_name)}(#{QE.quote_ident(src_alias)}) #{QE.quote_ident(child_alias)}"
  end

  # ---- embed WHERE ---------------------------------------------------------

  defp build_embed_where(join, own_filters, extra, child_alias, src_alias, state, qe) do
    join_sql = render_join(join, child_alias, src_alias)

    {filt_sql, state} = render_filters(own_filters, child_alias, state, qe)

    combined =
      ([join_sql, filt_sql] ++ extra)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" AND ")

    where = if combined == "", do: "", else: " WHERE " <> combined
    {where, state}
  end

  defp render_filters([], _alias, state, _qe), do: {"", state}

  defp render_filters(filters, alias_name, state, qe) do
    prev = state.alias_name

    {clauses, st} =
      Enum.map_reduce(filters, %{state | alias_name: alias_name}, &qe.render_node(&1, &2))

    {Enum.join(clauses, " AND "), %{st | alias_name: prev}}
  end

  # Join predicate linking child to source.
  defp render_join({:direct, pairs}, child_alias, src_alias) do
    Enum.map_join(pairs, " AND ", fn {ccol, scol} ->
      "#{col_expr(child_alias, ccol)} = #{col_expr(src_alias, scol)}"
    end)
  end

  defp render_join({:via, jpairs, tpairs}, child_alias, src_alias) do
    jalias = child_alias <> "_j"

    j =
      Enum.map(jpairs, fn {jcol, scol} ->
        "#{col_expr(jalias, jcol)} = #{col_expr(src_alias, scol)}"
      end)

    t =
      Enum.map(tpairs, fn {jcol, tcol} ->
        "#{col_expr(jalias, jcol)} = #{col_expr(child_alias, tcol)}"
      end)

    Enum.join(j ++ t, " AND ")
  end

  defp render_join(:computed, _child_alias, _src_alias), do: ""

  # The SOURCE-side columns an embed's correlated subquery reads from the outer
  # query. Paired with an aggregate they have to be grouped, or Postgres
  # rejects the whole statement with "subquery uses ungrouped column ... from
  # outer query" (`42803`, #145). PostgREST renders embeds as LATERALs and
  # groups by the join alias (`groupTermFromRelSelectField (JsonEmbed …)`);
  # bier renders a correlated subquery, so the equivalent terms are the outer
  # columns that subquery correlates on — the same ones `render_join/3` puts on
  # the source side of the join predicate.
  defp source_join_terms({:direct, pairs}, src_alias),
    do: Enum.map(pairs, fn {_ccol, scol} -> col_expr(src_alias, scol) end)

  defp source_join_terms({:via, jpairs, _tpairs}, src_alias),
    do: Enum.map(jpairs, fn {_jcol, scol} -> col_expr(src_alias, scol) end)

  # A computed relationship passes the whole source row to the function, so the
  # row itself is the grouping term.
  defp source_join_terms(:computed, src_alias), do: [QE.quote_ident(src_alias)]

  # ---- inner join propagation ---------------------------------------------

  @doc """
  Builds the WHERE predicate added to the *source* query for `!inner` embeds.

  The propagation is recursive: an `!inner` embed nested inside another one
  contributes its own `EXISTS` inside the outer one, so a filter N levels down
  drops non-matching rows at every level of the chain (case 1192).
  """
  def inner_join_where(nodes, %Relation{} = relation, al, embed_filters, state, qe) do
    {clauses, state} = inner_join_clauses(nodes, relation, al, embed_filters, state, qe)

    where =
      case clauses do
        [] -> ""
        list -> " WHERE " <> Enum.join(list, " AND ")
      end

    {where, state}
  end

  # The `!inner` EXISTS clauses contributed by one level of the select tree.
  # Only an explicit `!inner` propagates an embedded filter to its parent
  # (dropping parents with no matching child); the default (left) join applies
  # the filter to the embedded rows only and keeps every parent row, with an
  # empty array where nothing matches (case 1182 vs 1181).
  defp inner_join_clauses(nodes, %Relation{} = relation, al, embed_filters, state, qe) do
    Enum.flat_map_reduce(nodes, state, fn
      %{kind: :embed, join: :inner} = e, st ->
        rel = resolve_relationship(e, relation, st.relations)
        {own, deeper} = pop_embed_filters(embed_filters, [embed_segment(e, rel)])
        {sql, st2} = exists_clause(e, rel, al, own, deeper, st, qe)
        {[sql], st2}

      _other, st ->
        {[], st}
    end)
  end

  @doc """
  Rewrite every filter leaf whose column names one of `select`'s embeds into a
  null-filter on that embedded resource (`<embed>=is.null` /
  `<embed>=not.is.null`).

  This is PostgREST's `addNullEmbedFilters` (`Plan.hs` L959-L972): it recurses
  through `CoercibleExpr` before rewriting leaves, so a null filter may sit
  inside an `and=()`/`or=()` group and two embeds can be OR-ed against each
  other (case 1195); and it recurses into the whole read-plan forest, so the
  rewrite applies at every nesting depth (case 1194).

  The embed's OWN filters (`<embed>.<col>=…`, taken from `embed_filters`) are
  carried on the rewritten node because PostgREST evaluates the null test
  against the embed's *post-filter* aggregate — the embedded filter lives
  inside the embed's LEFT JOIN LATERAL and shrinks the aggregate first, so an
  embed whose rows were all filtered out aggregates to NULL (cases 1198/1199).
  """
  def rewrite_null_embed_filters(filters, select, embed_filters)
      when is_list(filters) and is_list(select) do
    Enum.map(filters, &rewrite_null_node(&1, select, embed_filters))
  end

  def rewrite_null_embed_filters(filters, _select, _embed_filters), do: filters

  defp rewrite_null_node(%{logic: _, children: children} = node, select, embed_filters) do
    %{node | children: Enum.map(children, &rewrite_null_node(&1, select, embed_filters))}
  end

  # Only `is.null`, negated or not, is a test on the embed: upstream matches
  # `OpExpr b (Is IsNull)` and leaves every other filter alone (`_ -> Right
  # flt`, `Plan.hs` L1036-L1038) — a filter on a COLUMN of that name. That
  # matters whenever the embed is named by its foreign key column
  # (`select=client_id(*)&client_id=eq.1`), where treating the filter as a null
  # test silently answered the wrong rows, and it is what makes `rel=eq.5` the
  # `42703` it is upstream instead of a quiet `rel=is.null` (#179).
  defp rewrite_null_node(%{column: col, json_path: [], op: "is"} = f, select, embed_filters) do
    with true <- String.downcase(f.value) == "null",
         %{} = e <- find_embed_node(select, col) do
      {own, deeper} = pop_embed_filters(embed_filters, [e.alias || e.target])

      %{
        embed_null: e,
        # `is.null` keeps the rows with no related row, `not.is.null` the rest.
        present?: f.negate,
        filters: rewrite_null_embed_filters(own, e.select, deeper)
      }
    else
      _ -> f
    end
  end

  defp rewrite_null_node(node, _select, _embed_filters), do: node

  @doc """
  Render a node produced by `rewrite_null_embed_filters/3` against the current
  scope (`state.relation` / `state.alias_name`).

  A correlated scalar `count(*)` subquery cannot be pulled up into a semi/anti
  join, so the parent scan order is preserved (matching PostgREST's
  LATERAL-based null filtering, whose row order the frozen cases pin). `> 0`
  keeps parents that HAVE a surviving related row; `= 0` keeps those with none.
  """
  def render_null_embed(%{embed_null: e, present?: present?, filters: filters}, state, qe) do
    source = state.relation
    rel = resolve_relationship(e, source, state.relations)
    %{relation: target, join_cond: join} = rel

    seq = state.embed_seq + 1
    state = %{state | embed_seq: seq}

    child_alias =
      inner_alias("#{embed_alias(target.name, e.alias)}_n#{seq}", state.alias_name)

    join_sql = render_join(join, child_alias, state.alias_name)
    from = from_clause(target, child_alias, rel, state.alias_name)

    # The embed's own filters address the TARGET's columns, so they must render
    # with `state.relation` set to the target (see the #72 note in build_embed).
    {filt_sql, state} =
      render_filters(filters, child_alias, %{state | relation: target}, qe)

    state = %{state | relation: source}

    cond_sql = [join_sql, filt_sql] |> Enum.reject(&(&1 == "")) |> Enum.join(" AND ")
    where = if cond_sql == "", do: "", else: " WHERE " <> cond_sql
    count_sql = "(SELECT count(*) FROM #{from}#{where})"

    {if(present?, do: "#{count_sql} > 0", else: "#{count_sql} = 0"), state}
  end

  # An embed answers to its alias when it has one, and to its target only when
  # it has none: `find (\\ReadPlan{relName, relAlias} -> fld == fromMaybe
  # relName relAlias)` (`Plan.hs` L1035). Matching either let
  # `select=a:orders(*),orders:posts(*)&orders=is.null` test the wrong embed.
  defp find_embed_node(select, name) do
    Enum.find(select, fn
      %{kind: :embed} = e -> (e.alias || e.target) == name
      _ -> false
    end)
  end

  defp exists_clause(e, rel, src_alias, own_filters, deeper_filters, state, qe) do
    %{relation: target, join_cond: join} = rel

    seq = state.embed_seq + 1
    state = %{state | embed_seq: seq}
    child_alias = inner_alias("#{embed_alias(target.name, e.alias)}_x#{seq}", src_alias)

    join_sql = render_join(join, child_alias, src_alias)

    # Render the embed's own filters (and any nested `!inner` propagation) in
    # the TARGET's scope, so column types resolve against the embedded relation.
    source = state.relation
    own_filters = rewrite_null_embed_filters(own_filters, e.select, deeper_filters)
    {filt_sql, state} = render_filters(own_filters, child_alias, %{state | relation: target}, qe)

    {nested, state} =
      inner_join_clauses(e.select, target, child_alias, deeper_filters, state, qe)

    state = %{state | relation: source}

    from = from_clause(target, child_alias, rel, src_alias)

    cond_sql =
      ([join_sql, filt_sql] ++ nested) |> Enum.reject(&(&1 == "")) |> Enum.join(" AND ")

    sql =
      "EXISTS (SELECT 1 FROM #{from}" <>
        if(cond_sql == "", do: "", else: " WHERE " <> cond_sql) <> ")"

    {sql, state}
  end

  # ---- order (advanced) ----------------------------------------------------

  @doc """
  Builds an `ORDER BY` clause for the aliased pipeline, supporting plain columns,
  json paths, computed columns (`schema.fn(alias)`), and related ordering
  (`order=<rel>(<col>)`), which orders by a column of a to-one embedded resource
  via a correlated scalar subquery.

  Related ordering validates against the request's `select` tree: the named
  relation must be embedded (else PGRST108) and must be to-one (else PGRST118).
  """
  def build_order_advanced(terms, select, relation, al, state, qe, spread_aliases \\ %{})

  def build_order_advanced([], _select, _relation, _al, state, _qe, _spread_aliases),
    do: {"", state}

  def build_order_advanced(terms, select, relation, al, state, qe, spread_aliases) do
    {clauses, state} =
      Enum.map_reduce(terms, state, fn term, st ->
        build_order_term(term, select, relation, al, st, qe, spread_aliases)
      end)

    {" ORDER BY " <> Enum.join(clauses, ", "), state}
  end

  # Related order term: order by a column of a to-one embedded resource.
  defp build_order_term(
         %{relation: rel_name} = term,
         select,
         relation,
         al,
         state,
         qe,
         spr_aliases
       ) do
    embed = find_order_embed(select, rel_name)

    if embed == nil do
      throw({:embed_error_raw, {:embed_not_selected, rel_name}})
    end

    rel = resolve_relationship(embed, relation, state.relations)

    if rel.kind != :one do
      throw({:embed_error_raw, {:related_order_not_to_one, relation.name, rel_name}})
    end

    case spread_order_expr(embed, term, spr_aliases) do
      nil -> correlated_order_term(term, rel, al, state, qe)
      expr -> {expr <> dir_nulls(term), state}
    end
  end

  # Computed-column / plain order term.
  defp build_order_term(%{column: col} = term, _select, relation, al, state, qe, _spr_aliases) do
    expr =
      if col in relation.computed_columns do
        QE.computed_field_call(relation, col, al)
      else
        qe.column_expr_aliased(col, term.json_path, al, relation)
      end

    {expr <> dir_nulls(term), state}
  end

  # A spread embed is already pulled up through a LATERAL, so PostgREST orders
  # by the joined column (`addRelatedOrders` rewrites the term's relation to the
  # embed's `relAggAlias`). Reading it off the join instead of re-deriving it is
  # what keeps the term groupable: a correlated subquery would reference the
  # PARENT's key column, which the implicit GROUP BY does not carry, and
  # Postgres would reject the whole query (cases 11115/11117).
  #
  # nil when the ordered column is not among the ones the LATERAL projects,
  # leaving the correlated subquery to answer for it as before.
  defp spread_order_expr(embed, term, spread_aliases) do
    with spr when is_binary(spr) <- Map.get(spread_aliases, canonical_name(embed)),
         name when is_binary(name) <- spread_col_name(embed.select, term) do
      "#{spr}.#{QE.quote_ident(name)}"
    else
      _ -> nil
    end
  end

  defp spread_col_name(select, term) when is_list(select) do
    Enum.find_value(select, fn
      %{kind: :field, column: col, json_path: jp} = f
      when col == term.column and jp == term.json_path ->
        f.alias || QE.json_output_name(col, jp)

      _ ->
        nil
    end)
  end

  defp spread_col_name(_select, _term), do: nil

  defp correlated_order_term(term, rel, al, state, qe) do
    %{relation: target, join_cond: join} = rel
    child_alias = inner_alias("#{target.name}_o#{state.embed_seq + 1}", al)
    state = %{state | embed_seq: state.embed_seq + 1}

    join_sql = render_join(join, child_alias, al)
    from = from_clause(target, child_alias, rel, al)
    col_expr = qe.column_expr_aliased(term.column, term.json_path, child_alias, target)

    where = if join_sql == "", do: "", else: " WHERE " <> join_sql
    sub = "(SELECT #{col_expr} FROM #{from}#{where} LIMIT 1)"

    {sub <> dir_nulls(term), state}
  end

  defp dir_nulls(term) do
    dir = if term.dir == :desc, do: " DESC", else: " ASC"
    nulls = order_nulls(term.nulls)
    dir <> nulls
  end

  defp order_nulls(:first), do: " NULLS FIRST"
  defp order_nulls(:last), do: " NULLS LAST"
  defp order_nulls(:default), do: ""

  # Find the embed node a related-order term refers to. The order key uses the
  # embed's alias when aliased, otherwise the relation name (case 1212/1215).
  defp find_order_embed(select, name) do
    Enum.find(select, fn
      %{kind: :embed} = e -> (e.alias || e.target) == name or e.target == name
      _ -> false
    end)
  end

  # ---- group by ------------------------------------------------------------

  @doc """
  When the select mixes plain fields with aggregates, returns the implicit
  `GROUP BY` clause; otherwise `{"", ""}`.

  `meta` is what `build_row_select/7` reported for the same level: it says
  whether an aggregate is applied here at all (a spread's hoisted aggregate
  counts, and is the only thing that makes `?select=...rel(x.sum()),y` group)
  and carries the terms the spread columns contribute. `groupF` emits nothing
  when either half is missing — no aggregate, or nothing to group by (the
  aggregates-only spread of case 11116, which collapses to one row).
  """
  def group_by(nodes, al, relation, %Meta{} = meta) do
    plain =
      Enum.filter(nodes, fn
        %{kind: :field} -> true
        _ -> false
      end)

    terms =
      Enum.map(plain, &QE.column_expr_aliased(&1.column, &1.json_path, al, relation)) ++
        meta.group_terms

    if meta.aggregated? and terms != [] do
      {" GROUP BY " <> Enum.join(terms, ", "), ""}
    else
      {"", ""}
    end
  end

  # ---- relationship resolution --------------------------------------------

  defp resolve_relationship(e, source, relations) do
    candidates = candidate_relationships(source, e.target, e.hint, relations)

    case candidates do
      [one] ->
        one

      [] ->
        throw({:embed_error, no_relationship_error(source, e.target, e.hint, relations)})

      many ->
        throw({:embed_error, ambiguous_error(source, e.target, many)})
    end
  end

  defp candidate_relationships(source, target_name, hint, relations) do
    all =
      m2o_candidates(source, target_name, relations) ++
        o2m_candidates(source, target_name, relations) ++
        referenced_side_candidates(source, target_name, relations) ++
        Enum.sort_by(m2m_candidates(source, target_name, relations), & &1.constraint) ++
        computed_candidates(source, target_name, relations)

    case hint do
      nil -> all
      _ -> Enum.filter(all, &hint_matches?(&1, hint))
    end
  end

  defp hint_matches?(c, hint), do: hint in c.hint_names

  # A SELF-relationship: one foreign key from a table to itself, which is two
  # relationships between the same pair of tables — the many-to-one side (the
  # row I point at) and the one-to-many side (the rows pointing at me). Naming
  # the table cannot tell them apart, so `findRel` (`Plan.hs` L687-L698) settles
  # it by convention instead of answering PGRST201 for every self-reference:
  #
  #   * no hint — the TABLE name selects the one-to-many side, the referencing
  #     COLUMN the many-to-one side (cases 11157, 11160);
  #   * with a hint — the target must be the table, and the hint must be the
  #     referencing column of a one-to-many relationship (cases 11158, 11159).
  #     The many-to-one side is not reachable through a hint at all, and neither
  #     is either side through the constraint name.
  #
  # Upstream leaves one-to-one and many-to-many self-relationships unresolved
  # (the `TODO` at `Plan.hs` L686). A self foreign key that is also UNIQUE is
  # resolved here by the same two rules rather than not at all.
  defp fk_into?(fk, relation) do
    fk.ref_schema == relation.schema and fk.ref_relation == relation.name
  end

  # The column a single-column foreign key constrains (`columns`) or references
  # (`ref_columns`), as a zero-or-one element list: `matchFKSingleCol` /
  # `matchFKRefSingleCol` only ever match a single-column key.
  defp single_col([col]), do: [col]
  defp single_col(_cols), do: []

  # Many-to-one / one-to-one (parent side): source has an FK to target. The
  # embed target may be named by the referenced relation, the FK constraint name
  # (1122), or the FK column name (1123); in the latter two the embed key is the
  # name the client used.
  #
  # A foreign key whose target is not in the schema cache — it references a
  # table of a schema that is not exposed, `api.profiles.user_id ->
  # auth.users` — is not a relationship at all: upstream's `removeInternal`
  # (`SchemaCache.hs`) drops every relationship whose foreign table is outside
  # the exposed schemas, so `findRel` finds none and answers PGRST200. It used
  # to reach the SQL builder with no relation and crash there (#179).
  #
  # Upstream is stricter still: `findRel` looks relationships up under
  # `(origin, schema)` (`Plan.hs`), the schema being the FOREIGN table's, so a
  # foreign key between two EXPOSED schemas is not embeddable there either.
  # Here it is, as it always was.
  defp m2o_candidates(source, target_name, relations) do
    source.foreign_keys
    |> Enum.filter(&(m2o_target?(&1, source, target_name) and cached?(&1, relations)))
    |> Enum.map(fn fk ->
      target = Map.fetch!(relations, {fk.ref_schema, fk.ref_relation})
      pairs = Enum.zip(fk.columns, fk.ref_columns) |> Enum.map(fn {src, ref} -> {ref, src} end)

      embed_key =
        if fk.ref_relation == target_name, do: fk.ref_relation, else: target_name

      %{
        relation: target,
        kind: :one,
        cardinality: "many-to-one",
        join_cond: {:direct, pairs},
        via: nil,
        embed_key: embed_key,
        constraint: fk.constraint,
        hint_names: m2o_hint_names(fk, fk_into?(fk, source)),
        rel_desc:
          "#{fk.constraint} using #{source.name}(#{Enum.join(fk.columns, ", ")}) and #{fk.ref_relation}(#{Enum.join(fk.ref_columns, ", ")})"
      }
    end)
  end

  # Whether the relation a foreign key (or a computed relationship) leads to is
  # one this instance exposes.
  defp cached?(%{ref_schema: schema, ref_relation: name}, relations),
    do: Map.has_key?(relations, {schema, name})

  # The many-to-one side of a self-relationship answers to its column only.
  defp m2o_target?(fk, source, target_name) do
    if fk_into?(fk, source) do
      target_name in fk.columns
    else
      fk.ref_relation == target_name or fk.constraint == target_name or
        target_name in fk.columns
    end
  end

  # A column hint is matched against BOTH ends of the foreign key
  # (`matchFKSingleCol || matchFKRefSingleCol`, `Plan.hs` L720-L721): the
  # referencing column, and — single-column keys only — the column it
  # references (`/capital?select=country!id(name)`, case 11163).
  defp m2o_hint_names(_fk, true), do: []

  defp m2o_hint_names(fk, false),
    do: [fk.constraint, fk.ref_relation | fk.columns] ++ single_col(fk.ref_columns)

  # One-to-many / one-to-one (child side): target has an FK to source.
  defp o2m_candidates(source, target_name, relations) do
    case Map.get(relations, {source.schema, target_name}) do
      nil ->
        []

      target ->
        target.foreign_keys
        |> Enum.filter(&fk_into?(&1, source))
        |> Enum.map(fn fk ->
          hint_names = o2m_hint_names(fk, target_name, fk_into?(fk, target))
          referencing_candidate(fk, source, target, target_name, hint_names)
        end)
    end
  end

  # The one-to-many side of a self-relationship takes the referencing column as
  # its only hint; any other pair of tables also takes the constraint and the
  # referenced column.
  defp o2m_hint_names(fk, _target_name, true), do: single_col(fk.columns)

  defp o2m_hint_names(fk, target_name, false),
    do: [fk.constraint, target_name | fk.columns] ++ single_col(fk.ref_columns)

  # The same child-side relationships, reached WITHOUT naming the child table:
  # `matchConstraint target` and `matchFKSingleCol target` (`Plan.hs`
  # L708-L712) compare the target with the constraint name and with the
  # relationship's own-side column whatever the cardinality, so from the
  # REFERENCED table the target may be the constraint, or the column the
  # foreign key points at — `/country?select=name,id(name)` embeds `capital`
  # under the key `id` (case 11161). Both spellings are refused when the
  # foreign table is a view (`not relFTableIsView`), never apply to a
  # self-relationship (the self branch above) and, since a hint requires the
  # target to be the table name, never combine with one.
  #
  # A table that IS named by the target is left to `o2m_candidates/3`, which
  # already lists every foreign key it holds into `source`: upstream's `findRel`
  # is one filter over the relationships, so a foreign key whose constraint
  # happens to carry its table's name (`capital`, on `capital`) is still one
  # relationship, not an ambiguity between two copies of itself (#179).
  defp referenced_side_candidates(source, target_name, relations) do
    for {{schema, _name}, %Relation{kind: :table} = target} <- relations,
        schema == source.schema,
        target.name != source.name,
        target.name != target_name,
        fk <- target.foreign_keys,
        fk_into?(fk, source),
        fk.constraint == target_name or fk.ref_columns == [target_name] do
      referencing_candidate(fk, source, target, target_name, [])
    end
    |> Enum.sort_by(&{&1.relation.name, &1.constraint})
  end

  # The relationship from `source` to a `target` holding the foreign key `fk`
  # that references it.
  defp referencing_candidate(fk, source, target, embed_key, hint_names) do
    kind = if fk.unique?, do: :one, else: :many

    %{
      relation: target,
      kind: kind,
      cardinality: if(kind == :one, do: "one-to-one", else: "one-to-many"),
      join_cond: {:direct, Enum.zip(fk.columns, fk.ref_columns)},
      via: nil,
      embed_key: embed_key,
      constraint: fk.constraint,
      hint_names: hint_names,
      rel_desc:
        "#{fk.constraint} using #{source.name}(#{Enum.join(fk.ref_columns, ", ")}) and #{target.name}(#{Enum.join(fk.columns, ", ")})"
    }
  end

  # Many-to-many: a junction J has an FK to source and an FK to target.
  defp m2m_candidates(source, target_name, relations) do
    case Map.get(relations, {source.schema, target_name}) do
      nil ->
        []

      target ->
        relations
        |> Map.values()
        |> Enum.reject(&(&1.schema != source.schema or &1.name in [source.name, target.name]))
        |> Enum.flat_map(&junction_candidates(&1, source, target, target_name))
    end
  end

  # All m2m relationships routed through one junction relation: the cartesian
  # product of its FKs into `source` with its FKs into `target`.
  defp junction_candidates(jrel, source, target, target_name) do
    fks_to_source =
      Enum.filter(
        jrel.foreign_keys,
        &(&1.ref_relation == source.name and &1.ref_schema == source.schema)
      )

    fks_to_target =
      Enum.filter(
        jrel.foreign_keys,
        &(&1.ref_relation == target.name and &1.ref_schema == target.schema)
      )

    for fs <- fks_to_source, ft <- fks_to_target do
      jpairs = Enum.zip(fs.columns, fs.ref_columns)
      tpairs = Enum.zip(ft.columns, ft.ref_columns)

      %{
        relation: target,
        kind: :many,
        cardinality: "many-to-many",
        join_cond: {:via, jpairs, tpairs},
        via: {jrel, ft},
        embed_key: target_name,
        constraint: jrel.name,
        hint_names: [jrel.name, target_name, fs.constraint, ft.constraint],
        rel_desc:
          "#{jrel.name} using #{fs.constraint}(#{Enum.join(fs.columns, ", ")}) and #{ft.constraint}(#{Enum.join(ft.columns, ", ")})"
      }
    end
  end

  # Computed relationships: a SETOF-returning function f(source) -> target.
  defp computed_candidates(source, target_name, relations) do
    source.computed_relations
    |> Enum.filter(&(&1.name == target_name and cached?(&1, relations)))
    |> Enum.map(fn cr ->
      target = Map.fetch!(relations, {cr.ref_schema, cr.ref_relation})
      kind = if cr.rows == 1 or cr.rows == 1.0, do: :one, else: :many

      %{
        relation: target,
        kind: kind,
        cardinality: if(kind == :one, do: "many-to-one", else: "one-to-many"),
        join_cond: :computed,
        via: nil,
        # The function's own schema, not the source relation's — the two need
        # not agree (#100).
        computed: {cr.fn_schema, cr.name},
        embed_key: target_name,
        constraint: cr.name,
        hint_names: [cr.name],
        rel_desc: "#{cr.name} computed"
      }
    end)
  end

  # ---- embed filter routing ------------------------------------------------

  defp embed_segment(e, rel), do: e.alias || rel.embed_key || e.target

  # Split embed-keyed orders between this embed (`own`, accumulated with `++`)
  # and deeper embeds (re-keyed by the remaining path).
  defp pop_embed_orders(embed_orders, segments) do
    pop_embed_routed(embed_orders, segments, [], fn own, terms -> own ++ terms end)
  end

  # Like `pop_embed_orders`, but each embed path maps to a single integer (limit
  # or offset). Returns `{own_value | nil, deeper_map}`.
  defp pop_embed_paged(embed_paged, segments) do
    pop_embed_routed(embed_paged, segments, nil, fn _own, value -> value end)
  end

  # Route each `{path, value}` entry: a single-segment path naming this embed is
  # merged into `own` via `merge`; a longer path naming this embed is re-keyed by
  # its tail for the child scope; anything else is dropped.
  defp pop_embed_routed(entries, segments, initial, merge) do
    Enum.reduce(entries, {initial, %{}}, fn {path, value}, {own, deeper} = acc ->
      case {path, List.first(path) in segments} do
        {[_head], true} -> {merge.(own, value), deeper}
        {[_head | rest], true} when rest != [] -> {own, Map.put(deeper, rest, value)}
        _ -> acc
      end
    end)
  end

  defp restrict_limit(limit, nil), do: limit
  defp restrict_limit(nil, max_rows), do: max_rows
  defp restrict_limit(limit, max_rows), do: min(limit, max_rows)

  defp paginate_sql(limit, offset) do
    limit_sql = if is_integer(limit), do: " LIMIT #{limit}", else: ""
    offset_sql = if is_integer(offset) and offset > 0, do: " OFFSET #{offset}", else: ""
    limit_sql <> offset_sql
  end

  defp pop_embed_filters(embed_filters, segments) do
    pop_embed_routed(embed_filters, segments, [], fn own, nodes -> own ++ nodes end)
  end

  # ---- error envelopes -----------------------------------------------------

  defp no_relationship_error(source, target_name, hint, relations) do
    hint_clause = if hint, do: " using the hint '#{hint}'", else: ""

    %{
      status: 400,
      body: %{
        code: "PGRST200",
        message:
          "Could not find a relationship between '#{source.name}' and '#{target_name}' in the schema cache",
        details:
          "Searched for a foreign key relationship between '#{source.name}' and '#{target_name}'#{hint_clause} in the schema '#{source.schema}', but no matches were found.",
        hint: no_rel_between_hint(source, target_name, relations)
      }
    }
  end

  # PGRST200's `hint` is `noRelBetweenHint` (`Error.hs#L276` -> `#L320`), and it
  # is NOT derived from the request's own `!hint` — it is a fuzzy suggestion
  # drawn from the schema cache, with two branches selected by `isJust
  # findParent` (`Error.hs#L322`):
  #
  #   * the origin IS a key of the relationships map — it participates in at
  #     least one relationship — so the near miss is assumed to be the CHILD,
  #     and the suggestion comes from `fuzzySetOfChildren`, the foreign tables
  #     of that origin's own relationships (`Error.hs#L328`), rendered with the
  #     CHILD in the second slot (`Error.hs#L323`, case 1530);
  #   * the origin is NOT a key — it has no relationships at all, so no child
  #     could have resolved — and the suggestion is a near-miss PARENT drawn
  #     from `fuzzySetOfParents`, the map's keys in this schema
  #     (`Error.hs#L327`), rendered with the ORIGIN in the second slot
  #     (`Error.hs#L324`, cases 1527/1529).
  #
  # Both branches go through plain `Fuzzy.get`/`getOne`, whose minimum score is
  # fuzzyset-0.2.4's default 0.33 — markedly more permissive than the 0.75
  # `getFuzzyHint` gate PGRST205's table hint uses (`Error.hs#L400`).
  #
  # SINGLE-SCHEMA ASSUMPTION. Upstream's map is keyed
  # `(QualifiedIdentifier, Schema)` whose second component is the FOREIGN
  # table's schema, not the origin's (`Relationship.hs#L64`,
  # `SchemaCache.hs#L203`), so `Error.hs#L327`'s `snd p == schema` selects the
  # relationships pointing INTO `schema`. The reconstruction below filters on
  # the origin's schema instead. The two agree whenever a relationship stays
  # inside one schema, which is every shape the suite exercises; under
  # multi-schema `db_schemas` with cross-schema foreign keys they can disagree
  # on both the branch selector and the candidate set. No case pins it.
  @no_rel_hint_min_score 0.33

  defp no_rel_between_hint(source, target_name, relations) do
    case origin_children(source, relations) do
      [] -> suggestion(source.name, relationship_origins(source.schema, relations))
      children -> suggestion(target_name, children)
    end
  end

  # Both branches score the very name they then quote back, so one renderer
  # serves both: `<match> instead of <term>`.
  defp suggestion(term, candidates) do
    case best_relation_match(term, candidates) do
      nil -> nil
      match -> "Perhaps you meant '#{match}' instead of '#{term}'."
    end
  end

  # `fuzzySetOfChildren` (`Error.hs#L328`) is only ever consulted after an exact
  # hit has been ruled out: `Fuzzy.get` short-circuits on a name already in the
  # set and returns it alone with score 1.0, which `headMay [snd k | k <- …,
  # fst k < 1.0]` (`Error.hs#L331`) then drops — so an embed naming a relation
  # that really is related yields no suggestion at all (case 1124). The parent
  # branch cannot normally reach that guard: a name in `fuzzySetOfParents` is a
  # key of the map, and the branch only runs when the origin is not — modulo
  # case-folding, since the comparison below downcases both sides and
  # upstream's `exactSet` is keyed on `Text.toLower` too (`FuzzySet.hs#L398`).
  # Two relations differing only in case would let upstream short-circuit to a
  # suggestion where this returns nil; no fixture spells that.
  defp best_relation_match(term, candidates) do
    normalized = String.downcase(term)

    if Enum.any?(candidates, &(String.downcase(&1) == normalized)) do
      nil
    else
      Bier.Fuzzy.best_match(term, candidates, @no_rel_hint_min_score)
    end
  end

  # The foreign table of every relationship `source` takes part in —
  # `fuzzySetOfChildren` is `qiName (relForeignTable c)` (`Error.hs#L328`).
  #
  # Note the `computed` arm collects `cr.ref_relation`, the table the function
  # RETURNS, while `computed_candidates/3` resolves an embed against `cr.name`,
  # the function itself. That is deliberate, not a slip: `relForeignTable` on a
  # `ComputedRelationship` is the returned table (`Relationship.hs#L31`), so
  # upstream genuinely suggests a name you cannot embed by. Do not "fix" it
  # toward `cr.name` — it would break fidelity.
  #
  # An empty list is also how this answers `findParent` (`Error.hs#L322`): a
  # relation with no relationships is not a key of the map.
  defp origin_children(source, relations) do
    junctions =
      Enum.filter(relations, fn {_key, rel} -> references?(rel, source) end)

    # Only relations in the cache: a foreign key that leaves the exposed schemas
    # is not a relationship (`m2o_candidates/3`), and its target's name is not
    # this API's to suggest.
    m2o = for fk <- source.foreign_keys, cached?(fk, relations), do: fk.ref_relation
    o2m = Enum.map(junctions, fn {_key, rel} -> rel.name end)

    computed =
      for cr <- source.computed_relations, cached?(cr, relations), do: cr.ref_relation

    m2m =
      for {_key, rel} <- junctions,
          fk <- rel.foreign_keys,
          {fk.ref_schema, fk.ref_relation} != {source.schema, source.name},
          cached?(fk, relations),
          do: fk.ref_relation

    Enum.uniq(m2o ++ o2m ++ computed ++ m2m)
  end

  # The keys of the relationships map, approximated as every relation in
  # `schema` holding a foreign key, referenced by one, or carrying a computed
  # relationship. Upstream's `snd p == schema` filter (`Error.hs#L327`) keys on
  # the FOREIGN table's schema — see the single-schema note above.
  defp relationship_origins(schema, relations) do
    referenced =
      for {_key, rel} <- relations,
          fk <- rel.foreign_keys,
          into: MapSet.new(),
          do: {fk.ref_schema, fk.ref_relation}

    for {{^schema, name}, rel} <- relations,
        rel.foreign_keys != [] or rel.computed_relations != [] or
          MapSet.member?(referenced, {schema, name}),
        do: name
  end

  defp references?(rel, source) do
    Enum.any?(
      rel.foreign_keys,
      &(&1.ref_schema == source.schema and &1.ref_relation == source.name)
    )
  end

  # `compressedRel` and `relHint` (`Error.hs` L414-L449) describe each candidate
  # by its own FOREIGN TABLE — `qiName relTable <> " with " <> qiName
  # relForeignTable`, and `'<relForeignTable>!<constraint>'` — not by the name
  # the request used, which need not be a table at all: `/users?select=id(*)`
  # names the column two other tables reference. Only the `message` and the
  # hint's opening quote the request's own spelling. A hint built from that
  # spelling (`'id!orders_user_id_fkey'`) cannot be followed, since a hint
  # requires the target to be the table (#179).
  defp ambiguous_error(source, target_name, candidates) do
    details =
      Enum.map(candidates, fn c ->
        %{
          cardinality: c.cardinality,
          relationship: c.rel_desc,
          embedding: "#{source.name} with #{c.relation.name}"
        }
      end)

    suggestions =
      Enum.map_join(candidates, ", ", fn c -> "'#{c.relation.name}!#{c.constraint}'" end)

    %{
      status: 300,
      body: %{
        code: "PGRST201",
        message:
          "Could not embed because more than one relationship was found for '#{source.name}' and '#{target_name}'",
        hint:
          "Try changing '#{target_name}' to one of the following: #{suggestions}. Find the desired relationship in the 'details' key.",
        details: details
      }
    }
  end

  # ---- small helpers -------------------------------------------------------

  defp embed_alias(name, nil), do: name
  defp embed_alias(_name, al), do: al

  defp col_expr(al, col), do: "#{QE.quote_ident(al)}.#{QE.quote_ident(col)}"
end
