defmodule Bier.Rpc do
  @moduledoc """
  Dispatches `/rpc/<fn>` calls across the function return kinds PostgREST
  supports: set-of-relation, set-of-scalar, scalar, scalar array, composite,
  record / TABLE / OUT-params, void, and the special single-unnamed-parameter
  functions whose argument is the raw request body (scalar / json).

  Resolution mirrors PostgREST:

    * the function is looked up in the `Accept-Profile`/`Content-Profile`
      schema (overloads are dispatched by the supplied argument names);
    * GET/HEAD invoke STABLE/IMMUTABLE procs as reads (a VOLATILE proc raises
      `25006` inside the read-only transaction and maps to 405);
    * POST binds args from the JSON body (an array body binds only its first
      object); a single unnamed json/jsonb parameter receives the whole body;
    * unsupported methods (PATCH/PUT/DELETE) are rejected with PGRST101 (405);
    * an unresolvable proc/signature returns PGRST202 (404) with PostgREST's
      hint/details, qualified by the request's active schema.

  Content negotiation runs first (`Bier.Negotiation`), so an Accept that no
  producer can satisfy yields 406 / PGRST107 before any SQL runs.
  """

  import Plug.Conn

  alias Bier.MediaType
  alias Bier.Negotiation
  alias Bier.Pagination
  alias Bier.Plugs.ActionController
  alias Bier.Plugs.Warning
  alias Bier.QueryExecutor
  alias Bier.QueryParser
  alias Bier.Render
  alias Bier.Response

  # Reserved query params that shape the result rather than bind arguments.
  @reserved ~w(select order limit offset on_conflict columns and or not)

  @doc """
  Resolve and run an RPC in the (already resolved) profile `schema`.

  The `Prefer` header is parsed with the same reader the relation path uses: a
  call plans as a `CallReadPlan`, and `responsePreferences` masks only the
  mutation-only preferences, passing count/handling/timezone through for every
  plan (`Response.hs#L296`). So an RPC echoes `Preference-Applied: count=exact`
  exactly like `GET /items` does — even for `count=planned`, which has no effect
  on a call — while `return=` is never echoed. The header goes on the request
  conn before the routine runs, so every success shape (setof, scalar, octet,
  void) carries it and an error path, which answers from the untouched conn in
  `Bier.Plugs.ActionController`, does not.
  """
  def dispatch(conn, config, schema, fn_name) do
    # The query string is decoded after the method resolved to an invocation
    # (PGRST101 wins) and before the routine is looked up — where upstream's
    # `QueryParams.parse` sits; see `Bier.QueryString`.
    with :ok <- check_method(conn),
         :ok <- Bier.QueryString.validate(conn.query_string),
         {:ok, supplied} <- supplied_args(conn),
         :ok <- strict_preferences(conn, config) do
      prefs = Bier.Preferences.read(conn)
      functions = Bier.SchemaCache.functions(config.name)
      overloads = Map.get(functions, {schema, fn_name}, [])

      case resolve_overload(overloads, supplied) do
        {:ok, fn_def, args} ->
          with :ok <- check_max_affected(prefs, fn_def) do
            cap = strict_max_affected(prefs)

            conn
            |> Bier.Preferences.put_applied(prefs.applied ++ max_affected_applied(cap))
            # Stash the requested zone for `exec/6` to apply inside the call's
            # transaction. Echoing `timezone=` in Preference-Applied without
            # applying it would claim a preference we did not honor.
            |> Plug.Conn.assign(:bier_timezone, prefs.timezone)
            # And the cap, for the same transaction to enforce once the call
            # has run (`result_check/3`).
            |> Plug.Conn.assign(:bier_max_affected, cap)
            |> run_resolved(config, fn_def, args)
          end

        {:ambiguous, candidates} ->
          {:error, {:rpc_ambiguous, candidates}}

        :error ->
          {:error,
           {:rpc_not_found, not_found(conn, schema, fn_name, supplied, overloads, functions)}}
      end
    end
  end

  # The `handling=strict` guard for a call (`Bier.Preferences.validate/1`).
  # Since v16.5 upstream raises PGRST122 while the request is parsed
  # (`ApiRequest.userApiRequest`), so it precedes the routine lookup — a strict
  # request with an invalid preference to an unknown function is the 400, not a
  # PGRST202 (case 1586) — and follows the rest of the request parse: the
  # payload (`supplied_args/1`, above), `QueryParams.parse` and `getRanges`.
  #
  # Which query parameters are arguments is only known once the routine is
  # resolved, so the parse that must outrank the guard is limited to the
  # reserved parameters, whose meaning no routine can change. It only runs when
  # the guard is about to reject the request — the one situation where the
  # order of the two errors is observable; `parse_plan/3` still parses the
  # whole query string for every request that gets past the guard.
  defp strict_preferences(conn, config) do
    with {:error, {:invalid_prefs, _details}} = invalid <- Bier.Preferences.validate(conn),
         {:ok, plan} <- QueryParser.parse_request(reserved_query(conn)),
         {:ok, _plan} <- Pagination.apply_window(plan, conn, config.db_max_rows) do
      invalid
    end
  end

  defp reserved_query(conn) do
    conn.query_string
    |> URI.query_decoder()
    |> Enum.filter(fn {k, _v} -> k in @reserved end)
    |> URI.encode_query()
  end

  # PGRST128: `max-affected` caps how many rows a statement may affect, which is
  # only meaningful for a routine that can return more than one. PostgREST
  # decides this in `callReadPlan`, before the routine runs —
  # `failMaxAffectedRpcReturnsSingle (Just (PreferMaxAffected _), Just Strict)
  # rout = if funcReturnsSingle rout then Left …` (`Plan.hs#L238`) — and
  # `funcReturnsSingle` is true for EVERY non-set return type, `void` included
  # (`Routine.hs#L102-105`, #L122-124). `handling=lenient` (or no handling)
  # leaves the preference inert, exactly as it does on a mutation.
  defp check_max_affected(%{max_affected: cap, handling: :strict}, fn_def)
       when is_integer(cap) do
    if returns_set?(fn_def), do: :ok, else: {:error, :max_affected_rpc_single}
  end

  defp check_max_affected(_prefs, _fn_def), do: :ok

  defp returns_set?(%{retset: retset}), do: retset == true

  # The cap a call must honor: `max-affected` counts only under
  # `handling=strict` (`failExceedsMaxAffectedPref`, `MainTx.hs`).
  defp strict_max_affected(%{max_affected: cap, handling: :strict}) when is_integer(cap), do: cap
  defp strict_max_affected(_prefs), do: nil

  # A call keeps `max-affected` among its response preferences
  # (`responsePreferences`, `Response.hs`: `CallReadPlan{} -> preferMaxAffected`)
  # and `prefAppliedHeader` echoes it last, and only under `handling=strict`.
  defp max_affected_applied(nil), do: []
  defp max_affected_applied(cap), do: ["max-affected=#{cap}"]

  @doc """
  Resolve the routine an `OPTIONS /rpc/<fn>` request targets.

  PostgREST's `ActRoutineInfo` runs the same `callReadPlan` resolution a read
  invocation does (`ApiRequest.getAction` hands OPTIONS an `InvRead` method), so
  the overload is picked from the query-string argument names and an
  unresolvable signature is the usual PGRST202. Only the resolved routine is
  returned: the info response needs nothing but its volatility.
  """
  @spec resolve_routine(Plug.Conn.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def resolve_routine(conn, config, schema, fn_name) do
    functions = Bier.SchemaCache.functions(config.name)
    overloads = Map.get(functions, {schema, fn_name}, [])

    with :ok <- Bier.QueryString.validate(conn.query_string),
         {:ok, supplied} <- supplied_args(conn) do
      case resolve_overload(overloads, supplied) do
        {:ok, fn_def, _args} ->
          # `failMaxAffectedRpcReturnsSingle` lives inside `callReadPlan`, which
          # `ActRoutineInfo`'s `InvRead True` invocation traverses too — so the
          # OPTIONS path rejects the same combination a GET would, rather than
          # answering `Allow` for a request the invocation would refuse. The
          # `handling=strict` guard is another matter: since v16.5 it sits in
          # `userApiRequest`, whose info actions "don't apply preferences", so
          # an invalid preference is not judged here (cf. case 1590).
          with :ok <- check_max_affected(Bier.Preferences.read(conn), fn_def), do: {:ok, fn_def}

        {:ambiguous, candidates} ->
          {:error, {:rpc_ambiguous, candidates}}

        :error ->
          {:error,
           {:rpc_not_found, not_found(conn, schema, fn_name, supplied, overloads, functions)}}
      end
    end
  end

  # ---- method validation ---------------------------------------------------

  defp check_method(%Plug.Conn{method: m}) when m in ["GET", "HEAD", "POST"], do: :ok

  defp check_method(%Plug.Conn{method: m}) do
    {:error, {:rpc_invalid_method, m}}
  end

  # ---- argument collection -------------------------------------------------

  # Collect the caller-supplied argument values, keyed by name. Values are kept
  # as `{:scalar, string}` or `{:list, [string]}` (repeated GET params / form
  # fields), or as `{:body, raw, at}` for a key of a JSON body, which is read
  # from the raw body itself. The special `:single_unnamed` value carries the
  # raw POST body. The second element of the {:ok, ...} tuple is the *reserved*
  # query params (the query string with arg params removed) for shaping setof
  # results.
  # OPTIONS resolves the routine through the same read-invocation path PostgREST
  # uses for it (`ActRoutineInfo … (InvRead True)`), so its arguments come from
  # the query string like a GET's.
  defp supplied_args(%Plug.Conn{method: m} = conn) when m in ["GET", "HEAD", "OPTIONS"] do
    args =
      conn.query_string
      |> URI.query_decoder()
      |> Enum.reject(fn {k, _v} -> k in @reserved end)
      |> repeated_args()

    {:ok, args}
  end

  defp supplied_args(%Plug.Conn{method: "POST"} = conn) do
    raw = conn.assigns[:bier_raw_body] || ""

    cond do
      # An application/octet-stream body is NOT JSON: it is bound verbatim as the
      # whole single-unnamed parameter (e.g. a bytea function), with the raw bytes
      # passed through a real bound parameter (case 1622).
      octet_stream?(conn) ->
        {:ok, %{__body__: {:single_unnamed_raw, raw}}}

      # `text/plain` and `text/xml` are the other two whole-body content types
      # (`hasSingleUnnamedParam`, `Plan.hs`): the body is the value of a single
      # unnamed `text` / `xml` parameter, as text.
      kind = text_body_kind(conn) ->
        {:ok, %{__body__: {:single_unnamed_text, raw, kind}}}

      # An application/x-www-form-urlencoded invocation binds its arguments from
      # the form body through the same DirectArgs path a GET uses —
      # `(Inv, MTUrlEncoded) -> DirectArgs $ maybe mempty (toRpcParams proc .
      # payArray) iPayload` (`Plan.hs#L222`) — so a field repeated in the body
      # feeds a VARIADIC parameter exactly as a repeated query parameter does
      # (case 1442). There is no whole-body fallback: the form fields ARE the
      # named arguments.
      form_urlencoded?(conn) ->
        {:ok, raw |> URI.query_decoder() |> repeated_args()}

      raw == "" ->
        {:ok, %{}}

      true ->
        json_body_args(raw)
    end
  end

  # A JSON invocation binds the body object's top-level keys as named arguments,
  # and keeps the raw body around as the single-unnamed-json/jsonb fallback.
  # The decoded body only says which keys there are: each argument's value is
  # read by PostgreSQL from the body as it was sent (`call_arg/2`).
  defp json_body_args(raw) do
    case Bier.JsonBody.decode(raw) do
      {:ok, map} when is_map(map) ->
        {:ok, body_object_args(map, raw, :object)}

      # An array body binds only its first object (PostgREST RpcSpec L860).
      {:ok, [first | _]} when is_map(first) ->
        {:ok, body_object_args(first, raw, :first)}

      {:ok, _other} ->
        # Non-object body: only consumable by a single unnamed json param.
        {:ok, %{__body__: {:single_unnamed, raw}}}

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  # Fold `{key, value}` pairs into the supplied-argument map, collapsing a key
  # that repeats into a `{:list, …}` in occurrence order. `URI.query_decoder/1`
  # applies the same `+`-to-space and percent-decoding `parseSimpleQuery` does,
  # so a query string and a form body fold identically.
  #
  # A repeated key's values are collected newest-first and reversed once at the
  # end. Appending each one copied the whole list per repetition — quadratic in
  # a key that a form body can repeat as often as the body has room for.
  @doc false
  def repeated_args(pairs) do
    pairs
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.update(acc, k, {:scalar, v}, fn
        {:scalar, prev} -> {:list, [v, prev]}
        {:list, newest_first} -> {:list, [v | newest_first]}
      end)
    end)
    |> Map.new(fn
      {k, {:list, newest_first}} -> {k, {:list, Enum.reverse(newest_first)}}
      scalar -> scalar
    end)
  end

  defp octet_stream?(conn), do: content_type?(conn, "application/octet-stream")

  defp text_body_kind(conn) do
    cond do
      content_type?(conn, "text/plain") -> "text"
      content_type?(conn, "text/xml") -> "xml"
      true -> nil
    end
  end

  defp form_urlencoded?(conn), do: content_type?(conn, "application/x-www-form-urlencoded")

  defp content_type?(conn, mime) do
    case get_req_header(conn, "content-type") do
      [value | _] -> String.contains?(String.downcase(value), mime)
      [] -> false
    end
  end

  # `at` says where the keys are: `:object` for an object body, `:first` for
  # the first element of an array body.
  defp body_object_args(map, raw, at) do
    map
    |> Map.new(fn {k, _v} -> {k, {:body, raw, at}} end)
    |> Map.put(:__body__, {:single_unnamed, raw})
  end

  # ---- overload resolution -------------------------------------------------

  # Pick the overload whose IN parameters can be satisfied by the supplied named
  # args, or (failing that) the single-unnamed-json overload that swallows the
  # whole body. Returns the bound arg list for the SQL call.
  defp resolve_overload(overloads, supplied) do
    all_named = Map.drop(supplied, [:__body__])

    # Keys that name an argument of some overload bind args; the rest are result
    # filters/shaping (handled by the read plan for setof functions). Restrict the
    # candidate arg set to known param names so a filter like `id=gt.1` on a
    # no-arg setof function does not block resolution.
    all_params =
      overloads
      |> Enum.flat_map(fn fn_def -> Enum.map(fn_def.args, & &1.name) end)
      |> MapSet.new()

    named = Map.take(all_named, MapSet.to_list(all_params))
    named_keys = MapSet.new(Map.keys(named))
    extra_keys = MapSet.difference(MapSet.new(Map.keys(all_named)), all_params)

    body = supplied[:__body__]
    no_extra_keys? = MapSet.size(extra_keys) == 0

    # `findProc` (`Plan.hs`): the overloads whose named parameters the request
    # satisfies come first; only when there is none does a single unnamed
    # parameter take the whole body. Either way, more than one candidate is not
    # a choice to make for the client — it is a 300 PGRST203.
    #
    # Leftover non-param keys are result filters only for a setof/table
    # relation result; for scalar/composite returns an unknown param is an
    # unresolvable signature, matching PostgREST — `matchesParams` compares the
    # whole key set, so such a request matches NO named overload. The rule sits
    # in this first filter, before the candidates are counted: two overloads
    # that both lack the argument are not a choice between them, and a body
    # whose keys fit no named overload falls through to the whole-body one.
    named_candidates =
      Enum.filter(overloads, fn fn_def ->
        named_match?(fn_def, named_keys, body) and
          (no_extra_keys? or fn_def.ret_kind == :setof_rel)
      end)

    case named_candidates do
      [] ->
        case Enum.filter(overloads, &takes_body?(&1, body)) do
          [fn_def] -> {:ok, fn_def, [bind_unnamed(fn_def, body)]}
          [] -> :error
          candidates -> {:ambiguous, candidates}
        end

      candidates ->
        named_choice(candidates, named)
    end
  end

  defp named_choice([match], named), do: {:ok, match, bind_named_args(match, named)}
  defp named_choice(several, _named), do: {:ambiguous, several}

  # A single unnamed parameter takes the whole body only when its type is the
  # body's own (`hasSingleUnnamedParam`): JSON into `json`/`jsonb`, `text/plain`
  # into `text`, `text/xml` into `xml`, `application/octet-stream` into `bytea`.
  defp takes_body?(_fn_def, nil), do: false
  defp takes_body?(%{single_unnamed?: false}, _body), do: false
  defp takes_body?(%{args: [%{type: type}]}, body), do: type in body_types(body)
  defp takes_body?(_fn_def, _body), do: false

  defp body_types({:single_unnamed, _raw}), do: ["json", "jsonb"]
  defp body_types({:single_unnamed_raw, _raw}), do: ["bytea"]
  defp body_types({:single_unnamed_text, _raw, kind}), do: [kind]

  # An overload matches when every supplied key is one of its IN params and every
  # required (no-default) IN param is supplied.
  #
  # A body that is one whole value (`text/plain`, `text/xml`, octet-stream) is
  # not an argument list, so a routine WITHOUT parameters is not a match for it
  # (`matchesParams`: `null params` requires the content type not to be one of
  # those three) — otherwise such a POST would run it and drop the body.
  defp named_match?(%{args: []}, _named_keys, body)
       when is_tuple(body) and elem(body, 0) != :single_unnamed,
       do: false

  defp named_match?(fn_def, named_keys, _body) do
    param_names = MapSet.new(fn_def.args, & &1.name)

    # `is_required` in `funcsSqlQuery` is `idx <= pronargs - pronargdefaults`,
    # variadic or not: a VARIADIC parameter without a default must be sent.
    required =
      fn_def.args
      |> Enum.reject(& &1.has_default?)
      |> MapSet.new(& &1.name)

    not fn_def.single_unnamed? and
      MapSet.subset?(named_keys, param_names) and
      MapSet.subset?(required, named_keys)
  end

  defp bind_named_args(fn_def, named) do
    fn_def.args
    |> Enum.filter(fn a -> Map.has_key?(named, a.name) end)
    |> Enum.map(fn a ->
      {a.name, a.type, a.variadic?, coerce_value(a, Map.fetch!(named, a.name))}
    end)
  end

  defp bind_unnamed(fn_def, {:single_unnamed, raw}) do
    [arg] = fn_def.args
    {arg.name, arg.type, false, {:raw, raw}}
  end

  # An octet-stream body bound to a single unnamed parameter (e.g. bytea): pass
  # the raw bytes through a real bound parameter so binary content is preserved.
  defp bind_unnamed(fn_def, {:single_unnamed_raw, raw}) do
    [arg] = fn_def.args
    {arg.name, arg.type, false, {:param, raw}}
  end

  # A `text/plain` or `text/xml` body: the text itself, cast to the parameter.
  defp bind_unnamed(fn_def, {:single_unnamed_text, raw, _kind}) do
    [arg] = fn_def.args
    {arg.name, arg.type, false, {:raw, raw}}
  end

  # Normalize a supplied value to a binding instruction.
  #   * a key of a JSON body: read by PostgreSQL from the body itself
  #     (`call_arg/2`), whatever the parameter's type.
  #   * variadic arg: always a list of strings.
  #   * scalar arg: a single string (repeated GET params -> last wins).
  defp coerce_value(_arg, {:body, _raw, _at} = value), do: value
  defp coerce_value(%{variadic?: true}, {:list, list}), do: {:list, list}
  defp coerce_value(%{variadic?: true}, {:scalar, v}), do: {:list, [v]}
  defp coerce_value(_arg, {:list, list}), do: {:scalar, List.last(list)}
  defp coerce_value(_arg, {:scalar, v}), do: {:scalar, v}

  # ---- running the resolved function ---------------------------------------

  defp run_resolved(conn, config, fn_def, args) do
    run_call = &run_media_call(conn, config, fn_def, args, &1, &2)

    case Bier.CustomMedia.maybe_rpc(conn, config, fn_def, run_call) do
      :no_handler -> run(conn, config, fn_def, args)
      result -> result
    end
  end

  # A custom media handler's statement is built around the call itself
  # (`to_sql` turns the call expression into the statement), so it runs the way
  # every other call does — through `exec/6`: inside the request's auth context
  # (role, `request.*` GUCs, `db-pre-request`), in the call's transaction mode,
  # under the client-disconnect watcher, and with the request's arguments bound.
  # It used to be a bare query on the pool that called the routine with no
  # arguments.
  #
  # `rows` tells how many rows the routine returned from the handler's result,
  # for the one rule that can still fail such a call: `Prefer: max-affected`,
  # which upstream applies to every call whatever renders it
  # (`failExceedsMaxAffectedPref`, `MainTx.hs`). It was echoed in
  # `Preference-Applied` and not enforced here.
  defp run_media_call(conn, config, fn_def, args, to_sql, rows) do
    pool = Bier.Registry.via(config.name, Postgrex)
    {arg_sql, params} = build_call_args(args)
    sql = to_sql.("#{qfn(fn_def)}(#{arg_sql})")
    cap = conn.assigns[:bier_max_affected]

    check =
      if returns_set?(fn_def) and is_integer(cap),
        do: fn result -> check_rows(rows.(result), false, cap) end,
        else: fn _result -> :ok end

    exec(pool, conn, fn_def, sql, params, check)
  end

  # void -> 204, no body, no Content-Type. response.headers / response.status
  # GUCs the function set still apply (e.g. set_cookie_twice emits Set-Cookie).
  defp run(conn, config, %{ret_kind: :void} = fn_def, args) do
    pool = Bier.Registry.via(config.name, Postgrex)
    {arg_sql, params} = build_call_args(args)
    sql = "SELECT #{qfn(fn_def)}(#{arg_sql})"

    case exec(pool, conn, fn_def, sql, params) do
      {:ok, _result, guc} ->
        conn
        |> delete_resp_header("content-type")
        |> Bier.Guc.put_headers(guc)
        |> send_resp(Bier.Guc.status(guc, 204), "")

      {:error, _} = err ->
        err
    end
  end

  # SETOF <exposed relation> -> table-valued source: select/filter/limit shaping
  # and Content-Range, via the existing read pipeline.
  defp run(conn, config, %{ret_kind: :setof_rel} = fn_def, args) do
    relations = Bier.SchemaCache.relations(config.name)

    case Map.fetch(relations, {fn_def.ret_schema, fn_def.ret_relation}) do
      {:ok, ret_rel} ->
        with {:ok, media} <-
               Negotiation.resolve(conn, ActionController.read_producers(config)),
             {:ok, plan} <- parse_plan(conn, config, fn_def) do
          conn
          |> Warning.record(plan)
          |> run_setof_rel(config, fn_def, ret_rel, args, plan, media, relations)
        end

      :error ->
        {:error, :rpc_unsupported}
    end
  end

  # Everything else: scalar / scalar-array / setof-scalar / composite /
  # record / OUT params. We render the function result as JSON ourselves,
  # plus whatever media type the routine itself registers a handler for.
  defp run(conn, config, fn_def, args) do
    producers = ActionController.read_producers(config) ++ routine_producers(fn_def)

    with {:ok, media} <- Negotiation.resolve(conn, producers) do
      pool = Bier.Registry.via(config.name, Postgrex)
      {arg_sql, params} = build_call_args(args)
      from = "#{qfn(fn_def)}(#{arg_sql})"

      run_call(conn, pool, fn_def, from, params, media)
    end
  end

  defp run_call(conn, pool, fn_def, from, params, %MediaType{symbol: :plan} = media) do
    explain(conn, pool, fn_def, media, fn ->
      {:ok, result_sql(fn_def, from, MediaType.for_symbol(:json)), params}
    end)
  end

  defp run_call(conn, pool, fn_def, from, params, media) do
    sql = result_sql(fn_def, from, media)
    check = result_check(conn, fn_def, media)

    case exec(pool, conn, fn_def, sql, params, &check.(result_body(&1, fn_def))) do
      {:ok, result, guc} -> render_result(conn, fn_def, result_body(result, fn_def), media, guc)
      {:error, _} = err -> err
    end
  end

  defp result_body(%Postgrex.Result{rows: [[body]]}, _fn_def), do: body
  defp result_body(%Postgrex.Result{rows: []}, fn_def), do: empty_body(fn_def)

  # The rules that can still fail a call AFTER it has run, as a function from
  # the result body to `:ok` or the error. Upstream applies them inside the
  # call's transaction and condemns it (`MainTx.hs`, `actionResult` for
  # `CallReadPlan`: `failNotSingular`, then `failExceedsMaxAffectedPref`), so a
  # call that is answered 406 or 400 leaves nothing written. They are judged on
  # the row count, which only a set-returning routine has more than one of: a
  # scalar or composite return is one row by construction, and `max-affected`
  # on one was refused before the call (PGRST128).
  defp result_check(conn, fn_def, media) do
    cap = conn.assigns[:bier_max_affected]
    singular? = match?(%MediaType{symbol: :singular}, media)

    if returns_set?(fn_def) and (singular? or is_integer(cap)) do
      fn body -> check_rows(Response.row_count(body), singular?, cap) end
    else
      fn _body -> :ok end
    end
  end

  defp check_rows(rows, true, _cap) when rows != 1, do: {:error, {:not_singular, rows}}

  defp check_rows(rows, _singular?, cap) when is_integer(cap) and rows > cap,
    do: {:error, {:max_affected, rows}}

  defp check_rows(_rows, _singular?, _cap), do: :ok

  # `application/vnd.pgrst.plan` over a call. Upstream has no RPC-specific plan
  # code: `mtSnippet` wraps the WHOLE statement — the routine invocation
  # included — in `explainF`, and it does so for `mainCall` exactly as it does
  # for `mainRead` (`Query/Statements.hs`), so both call paths funnel through
  # here. The explained statement is the JSON-bodied one, matching what
  # `Bier.Plan` already explains for a relation read whatever the plan's `for=`
  # target says.
  #
  # `EXPLAIN` without `ANALYZE` plans but does not execute, so the routine
  # itself never runs — which is also why this can share the ordinary `exec/6`
  # transaction (role switch, request GUCs, pre-request hook, cancellation)
  # without a VOLATILE routine tripping the GET path's read-only transaction.
  defp explain(conn, pool, fn_def, media, build) do
    with {:ok, sql, params} <- Bier.ServerTiming.measure(:plan, build) do
      case exec(pool, conn, fn_def, Bier.Plan.explain_sql(media, sql), params) do
        {:ok, %Postgrex.Result{rows: rows}, _guc} -> Bier.Plan.render(conn, media, rows)
        {:error, _} = err -> err
      end
    end
  catch
    {:bad_request, _} = err -> {:error, err}
    {:embed_error, _} = err -> {:error, err}
    {:embed_error_raw, reason} -> {:error, reason}
  end

  # A plan asks for the shaped read query itself, built but not run.
  defp run_setof_rel(
         conn,
         config,
         fn_def,
         ret_rel,
         args,
         plan,
         %MediaType{symbol: :plan} = media,
         relations
       ) do
    pool = Bier.Registry.via(config.name, Postgrex)
    count_mode = Pagination.call_count_mode(conn)
    exec_args = prebuilt_args(args)

    explain(conn, pool, fn_def, media, fn ->
      QueryExecutor.build_function(
        fn_def,
        ret_rel,
        exec_args,
        plan,
        relations,
        :json,
        count_mode
      )
    end)
  end

  # The :setof_rel read itself, once media/plan have resolved: the function
  # call becomes the FROM source of the shaped read, run under the
  # client-disconnect watcher AND the per-request auth context (role switch,
  # request GUCs, db-pre-request) like any relation read — issue #108.
  defp run_setof_rel(conn, config, fn_def, ret_rel, args, plan, media, relations) do
    pool = Bier.Registry.via(config.name, Postgrex)
    count_mode = Pagination.call_count_mode(conn)
    exec_args = prebuilt_args(args)

    result =
      Bier.Cancellation.run(conn, config, fn ->
        QueryExecutor.run_function(pool, fn_def, ret_rel, exec_args, plan,
          count_mode: count_mode,
          relations: relations,
          auth: ActionController.auth_setup(conn, config),
          format: MediaType.executor_format(media),
          statement_cache: config.db_prepared_statements,
          # The same transaction every other call gets (`exec/6`): its mode,
          # `Prefer: timezone`, `db_tx_end`, and the rules that can still fail
          # the call once it has run.
          tx: tx_mode(conn, fn_def),
          timezone: conn.assigns[:bier_timezone],
          rollback: config.db_tx_end == :rollback,
          check: result_check(conn, fn_def, media)
        )
      end)

    case result do
      {:ok, %{body: body, count: count} = read} ->
        columns = ActionController.csv_columns(plan, ret_rel)

        Response.render(conn, body, count, plan, count_mode, media,
          columns: columns,
          rows: read[:rows],
          guc: read[:guc]
        )

      other ->
        other
    end
  end

  # The producers a routine adds on top of the generally-available read set.
  #
  # `initialMediaHandlers` — PostgREST's entire built-in handler map — holds
  # exactly `*/*`, application/json, text/csv and application/geo+json
  # (`SchemaCache.hs#L1016-L1021`); application/octet-stream is NOT among them.
  # A routine registers a handler for it by RETURNING the DOMAIN named after the
  # mime (`SchemaCache.hs#L1080-L1086`), which is the only way it becomes
  # negotiable on a call: a routine returning plain `bytea` — or, as in case
  # 1623, plain `integer` — is not negotiable as octet-stream, and neither is a
  # routine merely because its result is scalar. Aggregate-registered media
  # types are served earlier, by `Bier.CustomMedia`.
  defp routine_producers(fn_def) do
    if return_media_type(fn_def) == "application/octet-stream", do: [:octet], else: []
  end

  # The mime a routine's return-type DOMAIN names, or nil when the return type
  # is not a mime-named domain. `format_type` renders the domain as
  # `schema."name"` (or bare `"name"` when the schema is in the search path), so
  # strip the qualification and the identifier quotes before testing the shape.
  defp return_media_type(%{ret_type: type}) when is_binary(type) do
    name = type |> String.split(".") |> List.last() |> String.trim("\"")
    if String.contains?(name, "/"), do: name
  end

  defp return_media_type(_fn_def), do: nil

  # ---- result SQL shapes ---------------------------------------------------
  #
  # The media-specific shapes come first, then the return-kind ones: upstream
  # picks the body expression by media type (`handlerF`) and only then lets the
  # routine's return kind pick the branch inside it (`asJsonF`, `asCsvF` over
  # whatever `_postgrest_t` the call produced — `Query/Statements.hs` `mainCall`),
  # so every return kind gets a real CSV rather than a JSON body wearing a CSV
  # `Content-Type` (#119).

  # An octet-stream scalar result returns the raw bytes (cast to bytea), not a
  # JSON encoding (cases 1622/1623).
  defp result_sql(_fn_def, from, %MediaType{symbol: :octet}),
    do: "SELECT (#{from})::bytea"

  # geo+json: aggregate the result rows into a FeatureCollection via
  # ST_AsGeoJSON over the row record; a result without a geometry column
  # raises 22023 at execution, mirroring PostgREST.
  defp result_sql(fn_def, from, %MediaType{symbol: :geojson}) do
    inner =
      case fn_def.ret_kind do
        kind when kind in [:setof_record, :composite] -> "SELECT * FROM #{from}"
        _scalar -> "SELECT #{from} AS _v"
      end

    "SELECT json_build_object('type', 'FeatureCollection', 'features', " <>
      "coalesce(json_agg(ST_AsGeoJSON(t)::json), '[]'))::text FROM (#{inner}) t"
  end

  # CSV over a row-shaped result — setof-record and single composite alike. No
  # exposed relation backs an anonymous `TABLE(...)`/OUT-params return, so
  # nothing supplies an ordered column list and `Bier.Render` used to fall back
  # to the sorted keys of a decoded row. Rendering the rows as ordered
  # `[key, value]` pairs carries the routine's declared column order (and the
  # exact cell text) out of PostgreSQL instead (#110) — the same expression the
  # relation reads use.
  defp result_sql(%{ret_kind: kind}, from, %MediaType{symbol: :csv})
       when kind in [:setof_record, :composite],
       do: csv_pairs_sql("SELECT * FROM #{from}")

  # CSV over a scalar / set-of-scalar result. The returned value has no column
  # name of its own, so upstream's CSV header picks up the alias the call query
  # gave it: `callPlanToQuery` wraps the call as `(SELECT fn(…) pgrst_scalar)
  # pgrst_call` (`QueryBuilder.hs`), and `asCsvHeaderF` reads the source CTE's
  # `json_object_keys`. So a scalar comes back as a one-column CSV headed
  # `pgrst_scalar` — verified by running upstream's own `asCsvF` against
  # PostgreSQL.
  defp result_sql(_fn_def, from, %MediaType{symbol: :csv}),
    do: csv_pairs_sql("SELECT #{from} AS pgrst_scalar")

  # Array-of-objects for setof-record / multi-OUT setof. Wrapping the call in a
  # `(SELECT * FROM fn())` subquery keeps `t` a proper composite row even for a
  # single OUT/TABLE column (a bare `FROM fn() t` collapses to the scalar).
  defp result_sql(%{ret_kind: :setof_record}, from, media),
    do: "SELECT #{agg_body("t", media)} FROM (SELECT * FROM #{from}) t"

  # Array-of-scalars for setof-scalar.
  defp result_sql(%{ret_kind: :setof_scalar}, from, media),
    do: "SELECT #{agg_body("t._v", media)} FROM (SELECT #{from} AS _v) t"

  # Single object for a composite / OUT-params single-row return.
  defp result_sql(%{ret_kind: :composite}, from, media),
    do: "SELECT #{single_body("t", media)} FROM (SELECT * FROM #{from}) t"

  # Bare scalar (incl. scalar arrays) -> JSON value of the single returned value.
  defp result_sql(_fn_def, from, media),
    do: "SELECT #{single_body("_v", media)} FROM (SELECT #{from} AS _v) t"

  defp csv_pairs_sql(source) do
    "SELECT coalesce(json_agg(#{QueryExecutor.csv_row_pairs("t")}), '[]')::text " <>
      "FROM (#{source}) t"
  end

  # The array aggregate for the two set-returning shapes, with `nulls=stripped`
  # applied in SQL (`json_strip_nulls`, upstream's `addNullsToSnip`) rather than
  # by re-encoding in `Bier.Render` — a decode/encode round trip loses JSON key
  # order and the exact numeric text PostgreSQL emitted (#109).
  defp agg_body(row, media),
    do: "coalesce(#{strip("json_agg(#{row})", media)}, '[]')::text"

  # The single-row aggregate, which is upstream's expression rather than a
  # `to_jsonb`: `asJsonF`/`asJsonSingleF` build the `returnsScalar` and
  # `returnsSingleComposite` branches as `json_agg(_postgrest_t…)->0`, and
  # `addNullsToSnip` wraps *those* in `json_strip_nulls` too — so
  # `nulls=stripped` applies to a scalar/composite return, which it silently did
  # not before (#119).
  #
  # Going through `json` rather than `jsonb` matters for the same reason #109
  # kept the array bodies out of Elixir: `jsonb` sorts object keys and pads them
  # with spaces, so a `json`-returning routine came back as `{"a": null, "b": 1}`
  # where PostgreSQL (and upstream) say `{"b":1,"a":null}`. It also settles the
  # NULL case — `to_jsonb` is strict, so a routine returning SQL NULL produced a
  # NULL body, while an aggregate over that row yields the JSON text `null`.
  defp single_body(row, media),
    do: "coalesce(#{strip("json_agg(#{row})->0", media)}, 'null')::text"

  defp strip(snippet, %MediaType{params: %{strip: true}}),
    do: "json_strip_nulls(#{snippet})"

  defp strip(snippet, _media), do: snippet

  defp empty_body(%{ret_kind: kind}) when kind in [:setof_record, :setof_scalar], do: "[]"
  defp empty_body(_), do: "null"

  # ---- rendering -----------------------------------------------------------

  # setof results render as a (possibly paginated) array with Content-Range.
  defp render_result(conn, %{ret_kind: kind} = _fn_def, body, media, guc)
       when kind in [:setof_record, :setof_scalar] do
    count_mode = Pagination.call_count_mode(conn)
    count = if count_mode == :none, do: 0, else: Response.row_count(body)

    Response.render(conn, body, count, %{offset: 0}, count_mode, media, guc: guc)
  end

  # scalar / composite render as a single value/object. A singular Accept on a
  # scalar still returns the bare value (the scalar is the single object).
  defp render_result(conn, _fn_def, body, %MediaType{symbol: :octet}, guc) do
    conn
    |> put_resp_header("content-type", "application/octet-stream")
    |> Bier.Guc.put_headers(guc)
    |> send_resp(Bier.Guc.status(guc, 200), octet_body(body))
  end

  # CSV: `result_sql/3` built the body as the ordered `[key, value]` pairs of
  # the result row, so `Bier.Render` writes it exactly as it does for a relation
  # read. Before #119 this clause did not exist and the JSON body went out under
  # the CSV `Content-Type`. The row count is fixed at one here, so the body goes
  # through `Bier.Render` directly rather than through `Bier.Response`, which
  # would re-derive `Content-Range` from a body that is no longer a row array.
  defp render_result(conn, _fn_def, body, %MediaType{symbol: :csv} = media, guc) do
    case Render.render(media, body, columns: []) do
      {:ok, out} -> send_single(conn, out, media, guc)
      {:error, _} = err -> err
    end
  end

  defp render_result(conn, _fn_def, body, media, guc),
    do: send_single(conn, body, media, guc)

  defp send_single(conn, body, media, guc) do
    count_mode = Pagination.call_count_mode(conn)
    out = body_for(conn, body)

    # The function's headers go on last: one it set replaces the response's own
    # of that name, `Content-Type` included (`addHeadersIfNotIncluded`,
    # `Response.hs`). They used to go on first, and lose (#183).
    conn
    |> put_resp_header("content-type", MediaType.content_type(media))
    |> maybe_scalar_content_range(count_mode)
    |> put_resp_header("content-length", Integer.to_string(byte_size(out)))
    |> Bier.Guc.put_headers(guc)
    |> send_resp(Bier.Guc.status(guc, 200), out)
  end

  # A scalar/composite result is one row: PostgREST always emits a read-style
  # Content-Range for it — `0-0/*` by default, `0-0/1` when a count preference
  # supplies the total (live-verified against 14.12; frozen case 1403).
  defp maybe_scalar_content_range(conn, :none),
    do: put_resp_header(conn, "content-range", Pagination.content_range(0, 1, nil))

  defp maybe_scalar_content_range(conn, _count_mode),
    do: put_resp_header(conn, "content-range", Pagination.content_range(0, 1, 1))

  defp body_for(%Plug.Conn{method: "HEAD"}, _body), do: ""
  defp body_for(_conn, body), do: body

  defp octet_body(value) when is_binary(value), do: value
  defp octet_body(nil), do: ""
  defp octet_body(value), do: to_string(value)

  # ---- SQL building --------------------------------------------------------

  # Build the positional `$n` argument list for the function call, applying
  # VARIADIC / keyword-call syntax. Variadic args are bound as a typed array.
  #
  # A JSON body is bound once, as `$1`, and every argument taken from it reads
  # its own key from that one parameter; the other arguments number from `$2`.
  defp build_call_args(args) do
    {initial, start} =
      case Enum.find_value(args, &body_raw/1) do
        nil -> {[], 1}
        raw -> {[raw], 2}
      end

    {parts, {params, _idx}} = Enum.map_reduce(args, {initial, start}, &call_arg/2)
    {Enum.join(parts, ", "), Enum.reverse(params)}
  end

  defp body_raw({_name, _type, _variadic?, {:body, raw, _at}}), do: raw
  defp body_raw(_arg), do: nil

  # A key of a JSON body: `json_to_record` reads it from the body as the client
  # wrote it and converts it to the parameter's type, as upstream does for the
  # whole body (`callPlanToQuery`). A number keeps every digit, an array becomes
  # an array of any dimension, an object a composite, a string is read by the
  # type's input function, `json` keeps the client's text, and JSON `null` is
  # SQL NULL. Each argument is a scalar subquery over the one bound body, so the
  # call can be rendered wherever `build_call_args/1`'s callers put it.
  defp call_arg({name, type, variadic?, {:body, _raw, at}}, {params, idx}) do
    column = QueryExecutor.quote_ident(name)

    sql =
      "(SELECT #{column} FROM json_to_record(#{body_json(at)}) " <>
        "AS _(#{column} #{QueryExecutor.quote_type(cast_type(type))}))"

    prefix = if variadic?, do: "VARIADIC ", else: ""
    {prefix <> keyword_call(name, sql), {params, idx}}
  end

  # Bind the values as a `text[]` parameter and cast THAT to the parameter's
  # array type, so PostgreSQL converts each element. A bare `$n::integer[]`
  # types the parameter itself as `integer[]`, and the driver then has to
  # encode strings as integers, which it refuses to do (`VARIADIC v int[]` was
  # a 500).
  defp call_arg({name, type, true = _variadic?, value}, {params, idx}) do
    {:list, list} = ensure_list(value)

    {"VARIADIC " <> keyword_call(name, "($#{idx}::text[])::#{cast_type(type)}"),
     {[Enum.map(list, &text_param/1) | params], idx + 1}}
  end

  # Raw binary (octet-stream) bound through a real parameter and cast to the
  # arg type (e.g. bytea), preserving the exact bytes.
  defp call_arg({name, type, _variadic?, {:param, raw}}, {params, idx}) do
    {keyword_call(name, "$#{idx}::#{cast_type(type)}"), {[raw | params], idx + 1}}
  end

  # Bind the scalar value as a text parameter and cast it to the arg type
  # server-side: `($n::text)::<type>` pins the parameter itself to text (so the
  # raw string encodes as-is) and the outer cast is PostgreSQL's I/O-conversion
  # cast — the same coercion, and the same errors, as an unknown
  # `'<escaped>'::<type>` literal. Binding keeps the SQL text identical across
  # calls that differ only in argument values, so the `db_prepared_statements`
  # cache is effective (mirrors `QueryExecutor.bind/3`).
  defp call_arg({name, type, _variadic?, value}, {params, idx}) do
    {keyword_call(name, "($#{idx}::text)::#{cast_type(type)}"),
     {[text_param(scalar_value(value)) | params], idx + 1}}
  end

  # An array body is read from its first element; `-> 0` keeps that element's
  # text as the client wrote it.
  defp body_json(:object), do: "($1::text)::json"
  defp body_json(:first), do: "(($1::text)::json) -> 0"

  # The type an argument is cast to. `format_type/2` names a `char(n)` or
  # `bit(n)` parameter by its bare name, which as a cast target means a length
  # of ONE: `by_country(code char(3))` was handed `U` for `USA`. Upstream maps
  # both to their varying forms in `funcsSqlQuery` ("convert types that ignore
  # the length and accept any value till maximum size"). `unmodified_type/1`,
  # which the column casts already go through, has the same effect by way of
  # `varbit` and `bpchar` — the unbounded forms of the same types (#176, #177).
  defp cast_type(type), do: QueryExecutor.unmodified_type(type)

  defp text_param(value), do: to_string(value)

  # An unnamed parameter (single-unnamed json/jsonb body) binds positionally;
  # named params use keyword-call syntax.
  defp keyword_call(name, value) when name in ["", nil], do: value
  defp keyword_call(name, value), do: "#{QueryExecutor.quote_ident(name)} => #{value}"

  defp ensure_list({:list, list}), do: {:list, list}
  defp ensure_list({:scalar, v}), do: {:list, [v]}
  defp ensure_list({:raw, v}), do: {:list, [v]}

  defp scalar_value({:scalar, v}), do: v
  defp scalar_value({:raw, v}), do: v
  defp scalar_value({:list, list}), do: List.last(list)

  # The call's arguments for `QueryExecutor.build_function/7`, rendered here so
  # that a call returning SETOF relation binds them exactly as every other call
  # does (variadics, JSON values, NULLs).
  defp prebuilt_args(args) do
    {arg_sql, params} = build_call_args(args)
    {:prebuilt, arg_sql, params}
  end

  # ---- helpers -------------------------------------------------------------

  # Run the call inside its transaction and read the PostgREST response GUCs
  # (response.headers / response.status) the function may have set, before the
  # transaction ends. Returns `{:ok, result, guc}` or `{:error, reason}` (the GUC
  # read may itself fail with PGRST111/PGRST112).
  #
  # The transaction is `QueryExecutor.in_request_context/4`'s: the request's
  # auth context, the mode `tx_mode/2` picks, `Prefer: timezone`, and
  # `db_tx_end`. `check` runs on the result before the transaction ends, and an
  # error from it rolls the call back — see `result_check/3`.
  defp exec(pool, conn, fn_def, sql, params, check \\ fn _result -> :ok end) do
    config = instance_config(conn)
    auth = ActionController.auth_setup(conn, config)
    cache? = config.db_prepared_statements

    context = [
      tx: tx_mode(conn, fn_def),
      timezone: conn.assigns[:bier_timezone],
      rollback: config.db_tx_end == :rollback,
      statement_cache: cache?
    ]

    call = fn tx -> query_then_read_gucs(tx, sql, params, check, cache?) end

    outcome =
      Bier.Cancellation.run(conn, config, fn ->
        Bier.ServerTiming.measure(:transaction, fn ->
          QueryExecutor.in_request_context(pool, auth, context, call)
        end)
      end)

    case outcome do
      {:ok, {result, guc}} -> {:ok, result, guc}
      {:error, _reason} = error -> error
    end
  end

  defp query_then_read_gucs(tx, sql, params, check, cache?) do
    Bier.RequestLog.record(sql)

    with {:ok, result} <- Postgrex.query(tx, sql, params, Bier.StatementCache.opts(cache?, sql)),
         :ok <- check.(result),
         {:ok, guc} <- Bier.Guc.read(tx, cache?) do
      {:ok, {result, guc}}
    end
  end

  # `txMode` (`Plan.hs`, `callReadPlan`): a GET or HEAD invocation is read-only
  # whatever the routine, so a VOLATILE one raises 25006 (mapped to 405); a
  # POST is read-only for a STABLE or IMMUTABLE routine and read-write for a
  # VOLATILE one.
  defp tx_mode(%Plug.Conn{method: method}, _fn_def) when method in ["GET", "HEAD"],
    do: :read_only

  defp tx_mode(_conn, %{volatility: :volatile}), do: :read_write
  defp tx_mode(_conn, _fn_def), do: :read_only

  defp instance_config(conn) do
    Bier.Registry.config(conn.assigns.supervisor_name)
  end

  defp parse_plan(conn, config, fn_def) do
    # Strip only the function's actual argument params from the query string
    # before parsing the read plan; remaining params (e.g. `id=gt.1`) are result
    # filters/select/order/limit/offset operating on the returned rows.
    arg_keys = MapSet.new(fn_def.args, & &1.name)

    reserved_qs =
      conn.query_string
      |> URI.query_decoder()
      |> Enum.reject(fn {k, _v} -> MapSet.member?(arg_keys, k) end)
      |> URI.encode_query()

    Bier.ServerTiming.measure(:parse, fn ->
      with {:ok, plan} <- QueryParser.parse_request(reserved_qs),
           {:ok, plan} <- Pagination.apply_window(plan, conn, config.db_max_rows),
           {:ok, plan} <- Bier.Embed.validate_aggregates(plan, config.db_aggregates_enabled) do
        Bier.Embed.resolve_target_names(plan, config.url_use_legacy_target_names)
      end
    end)
  end

  # Build the PGRST202 not-found envelope (`Error.hs#L246-L272`). The function
  # is qualified with the request's active schema (`Error.hs#L249` builds
  # `qi <> "." <> procName` from the resolved profile), mirror label or not —
  # the same active-schema rule PGRST205 follows (cases 1360/1368/1373,
  # spec >= v16.0.0-suite.3).
  #
  # `argumentKeys` is a Set upstream, so the supplied names are reported sorted.
  # `fmtPrms` renders them as a parenthesized list in the message and as
  # " with parameter(s) …" in the details, and collapses BOTH to
  # " without parameters" when nothing was supplied (case 1443). A JSON
  # invocation also searched the whole-body (single unnamed json/jsonb) overload
  # and says so (case 1439); a text/xml/octet-stream invocation binds no named
  # arguments at all — `onlySingleParams` — so it names the parameter's type
  # instead and carries no hint.
  defp not_found(conn, schema, fn_name, supplied, overloads, functions) do
    named = supplied |> Map.drop([:__body__]) |> Map.keys() |> Enum.sort()
    func = "#{schema}.#{fn_name}"
    single_body = single_body_param(conn)

    %{
      code: "PGRST202",
      message:
        "Could not find the function #{func}#{message_params(named, single_body)}" <>
          " in the schema cache",
      details:
        "Searched for the function #{func}#{details_params(named, single_body, conn)}," <>
          " but no matches were found in the schema cache.",
      hint: not_found_hint(schema, fn_name, overloads, named, functions, single_body)
    }
  end

  # `onlySingleParams`: a POST whose Content-Type is one of the three
  # single-unnamed-parameter body types (Error.hs#L253-L258).
  @single_body_types [
    {"text/plain", "text"},
    {"text/xml", "xml"},
    {"application/octet-stream", "bytea"}
  ]

  defp single_body_param(%Plug.Conn{method: "POST"} = conn) do
    Enum.find_value(@single_body_types, fn {mime, kind} ->
      if content_type?(conn, mime), do: kind
    end)
  end

  defp single_body_param(_conn), do: nil

  defp message_params(_named, kind) when is_binary(kind), do: ""
  defp message_params([], nil), do: " without parameters"
  defp message_params(named, nil), do: "(" <> Enum.join(named, ", ") <> ")"

  defp details_params(_named, kind, _conn) when is_binary(kind),
    do: " with a single unnamed #{kind} parameter"

  defp details_params(named, nil, conn), do: fmt_params(named) <> json_body_tail(conn)

  defp fmt_params([]), do: " without parameters"
  defp fmt_params([one]), do: " with parameter #{one}"
  defp fmt_params(named), do: " with parameters " <> Enum.join(named, ", ")

  # A JSON invocation searched the single-unnamed-json/jsonb overload too. The
  # request media type defaults to application/json when the POST carries no
  # Content-Type, exactly as `iContentMediaType` does.
  defp json_body_tail(%Plug.Conn{method: "POST"} = conn) do
    if get_req_header(conn, "content-type") == [] or content_type?(conn, "application/json"),
      do: " or with a single unnamed json/jsonb parameter",
      else: ""
  end

  defp json_body_tail(_conn), do: ""

  # `noRpcHint` (`Error.hs#L372`) has two arms, chosen by whether the name
  # matched any routine at all. With no same-named overload it fuzzy-matches the
  # PROC NAME against the requested schema's routines, keeping the single best
  # above `getFuzzyHint`'s 0.75 minimum score (`Error.hs#L397-L403`) — case
  # 1443. With same-named overloads it keeps the name and hints the closest
  # parameter list among them (case 1433). `onlySingleParams` suppresses the
  # hint entirely.
  @rpc_hint_min_score 0.75

  defp not_found_hint(_schema, _fn_name, _overloads, _named, _functions, kind)
       when is_binary(kind),
       do: nil

  defp not_found_hint(schema, fn_name, [], _named, functions, nil) do
    candidates = for {{^schema, name}, _overloads} <- functions, do: name

    case Bier.Fuzzy.best_match(fn_name, candidates, @rpc_hint_min_score) do
      nil -> nil
      match -> "Perhaps you meant to call the function #{schema}.#{match}"
    end
  end

  defp not_found_hint(schema, fn_name, overloads, named, _functions, nil) do
    hint_signature(schema, fn_name, overloads, named)
  end

  # The closest real signature for an existing function name, rendered as
  # `<schema>.<fn>(arg, arg)`. PostgREST only hints when an overload shares at
  # least one parameter name with what was supplied (e.g. add_them(a,b) for a
  # call carrying a, b, smthelse); a wholly-disjoint signature gets no hint.
  # `listToText` sorts the parameter list it renders.
  defp hint_signature(schema, fn_name, overloads, named_keys) do
    supplied = MapSet.new(named_keys)

    candidate =
      Enum.find(overloads, fn fn_def ->
        params = MapSet.new(fn_def.args, & &1.name)
        not MapSet.disjoint?(params, supplied)
      end)

    case candidate do
      nil ->
        nil

      fn_def ->
        arg_names = fn_def.args |> Enum.map(& &1.name) |> Enum.sort() |> Enum.join(", ")
        "Perhaps you meant to call the function #{schema}.#{fn_name}(#{arg_names})"
    end
  end

  defp qfn(%{schema: schema, name: name}), do: "#{q(schema)}.#{q(name)}"

  defp q(ident), do: "\"" <> String.replace(ident, "\"", "\"\"") <> "\""
end
