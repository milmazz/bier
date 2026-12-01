defmodule Bier.Auth do
  @moduledoc """
  Per-request authentication context: JWT verification, role resolution, and the
  PostgREST request GUCs.

  PostgREST runs every request inside a transaction that first establishes the
  authenticated role and a set of `request.*` settings, then runs the main query.
  Concretely, before the query it applies (transaction-local, all via
  `set_config(name, value, true)` — upstream never issues `SET ROLE`):

    * `role` — the JWT `role` claim, else `db-anon-role`;
    * `request.jwt.claims` — the claims JSON;
    * `request.method` / `request.path`;
    * `request.headers` — JSON of lowercased headers;
    * `request.cookies` — JSON of cookie pairs;
    * `search_path` — `<request schema> : <db-extra-search-path>`, upstream's
      `searchPathSql` (`Query/PreQuery.hs`), the request's own schema first;
    * one `app.settings.<name>` per configured `app_settings` entry;

  and then runs the `db-pre-request` proc (if configured), which may itself
  `SET ROLE` or `RAISE` to abort the request.

  All the `set_config` calls are batched into ONE `SELECT` statement — a single
  network round trip — mirroring upstream, which pipelines its whole preamble.
  SQL functions then read the settings via `current_setting('request.…')`.

  Bier applies this context whenever auth is configured for the instance
  (`jwt_secret` or `db_anon_role`), for every exposed schema — matching
  PostgREST. When neither is set, requests run as the connecting role with no
  role switch or GUCs. `applicable?/1` encodes that gate.
  """

  alias Bier.JWT

  @type t :: %{
          role: String.t() | nil,
          anonymous?: boolean(),
          claims_json: String.t(),
          method: String.t(),
          path: String.t(),
          headers_json: String.t(),
          cookies_json: String.t(),
          # The request's resolved schema, stamped by
          # `Bier.Plugs.ActionController.maybe_auth/3` once the profile is known.
          # nil for the endpoints that have no relation target (SSE events).
          schema: String.t() | nil
        }

  @doc """
  True when the per-request auth context (role switch + request GUCs +
  pre-request hook) should be applied — i.e. when auth is configured
  (`jwt_secret` or `db_anon_role`). Mirrors PostgREST, where the authenticator
  connects and every request assumes a role whenever auth is set up.
  """
  @spec applicable?(Bier.Config.t()) :: boolean()
  def applicable?(config), do: config.jwt_secret != nil or config.db_anon_role != nil

  @doc """
  Resolve the auth context for a request, verifying the JWT.

  Returns `{:ok, context}` or `{:error, reason}` where `reason` is a JWT failure
  surfaced by `Bier.Plugs.FallbackController`.
  """
  @spec resolve(Plug.Conn.t(), Bier.Config.t()) :: {:ok, t()} | {:error, term()}
  def resolve(conn, config) do
    case verify(bearer_token(conn), config) do
      {:ok, :anonymous} ->
        build_context(conn, config, nil, anon_claims(config), true)

      {:ok, %{role: role, claims_json: claims_json}} ->
        build_context(conn, config, role, claims_json, false)

      {:error, reason} ->
        {:error, {:jwt, reason}}
    end
  end

  # JWT verification through the per-instance cache. JWT.precheck/2 is the
  # single source of truth for the nil/empty/no-secret gate (shared with
  # verify/4, which this module bypasses so it can interpose Bier.JwtCache
  # before the cacheable half); the per-request half (temporal/aud + role)
  # always runs — a cached token still expires on time.
  defp verify(token, config) do
    case JWT.precheck(token, config.jwt_secret) do
      {:ok, :anonymous} ->
        {:ok, :anonymous}

      {:ok, trimmed} ->
        with {:ok, claims, claims_json} <- decode(trimmed, config),
             {:ok, role} <-
               JWT.validate_claims(claims, config.jwt_aud, config.jwt_role_claim_path) do
          {:ok, %{role: role, claims_json: claims_json}}
        end

      {:error, _} = error ->
        error
    end
  end

  defp decode(token, config) do
    # The keys parsed once at boot (`Bier.Config`); the secret's text only for a
    # configuration built without them.
    decode_fun = fn -> JWT.decode_and_verify(token, config.jwt_keys || config.jwt_secret) end

    if Bier.JwtCache.enabled?(config) do
      Bier.JwtCache.fetch(config.name, token, decode_fun)
    else
      decode_fun.()
    end
  end

  defp build_context(conn, config, role, claims_json, token_anonymous?) do
    resolved_role = role || config.db_anon_role
    # A request is "anonymous" for error surfacing when it carried no usable role
    # (anon role assumed). 42501/EXECUTE-denied then surfaces as 401, vs 403 for
    # an authenticated role.
    anonymous? = token_anonymous? or is_nil(role)

    if is_nil(resolved_role) do
      # Anonymous request with anon role disabled -> PGRST302 (401).
      {:error, {:jwt, :anon_disabled}}
    else
      {:ok,
       %{
         role: resolved_role,
         anonymous?: anonymous?,
         claims_json: claims_json,
         method: conn.method,
         path: conn.request_path,
         headers_json: headers_json(conn),
         cookies_json: cookies_json(conn)
       }}
    end
  end

  @doc """
  Map a `Postgrex.Error` raised under the auth context to the error shape the
  fallback controller expects. A `42501` (insufficient privilege) on an
  anonymous request becomes a 401 with `WWW-Authenticate: Bearer`; on an
  authenticated role it stays a 403 (no header). Other errors pass through.
  """
  @spec map_error(t() | nil, term()) :: term()
  def map_error(%{anonymous?: true}, %Postgrex.Error{postgres: %{code: code}} = err)
      when code in [:insufficient_privilege] do
    {:error, {:auth_denied, err}}
  end

  def map_error(_context, err), do: {:error, err}

  # An authenticated (or anon) request carries the anon role in
  # request.jwt.claims.role when no token set one (case 1480).
  defp anon_claims(%{db_anon_role: nil}), do: "{}"

  defp anon_claims(%{db_anon_role: role}) do
    Bier.json_library().encode!(%{"role" => role})
  end

  @doc """
  Run `fun` (a 1-arity function receiving the transaction connection) inside a
  transaction that first applies the auth context and the optional pre-request
  hook. Returns the function's result (passed through `Postgrex.transaction/2`
  semantics) or an `{:error, …}` from the setup.

  The caller is responsible for ending the transaction (commit/rollback) inside
  `fun`, matching the existing read/mutation/rpc execution code.
  """
  @spec with_context(term(), t(), Bier.Config.t(), (term() -> any()), keyword()) ::
          {:ok, any()} | {:error, term()}
  def with_context(tx, context, config, fun, opts \\ []) do
    apply_preamble(tx, context, config, Keyword.get(opts, :read_only, false))
    run_pre_request(tx, config)
    fun.(tx)
  end

  # Apply the role + request GUCs + search_path + app.settings as ONE
  # `SELECT set_config(...), set_config(...), …` statement — a single round
  # trip, the way upstream pipelines its preamble. The role switch rides in the
  # same statement: `set_config('role', <role>, true)` is transaction-local and
  # is exactly what PostgREST executes (it never issues `SET ROLE`), so bad
  # roles fail with upstream's error shape. Every name and value is a bind
  # parameter; nothing is interpolated. A failure rolls the transaction back so
  # it surfaces as a `{:error, %Postgrex.Error{}}`.
  #
  # A read-only request makes its transaction read-only in the same statement:
  # `set_config('transaction_read_only', 'on', true)` is `SET TRANSACTION READ
  # ONLY`, and it leads the list so that everything after it — `db-pre-request`
  # included — already runs under it. That costs no round trip of its own.
  defp apply_preamble(tx, context, config, read_only?) do
    pairs = read_only_pair(read_only?) ++ guc_pairs(context, config)

    selects =
      pairs
      |> Enum.with_index()
      |> Enum.map_join(", ", fn {_pair, i} ->
        "set_config($#{2 * i + 1}, $#{2 * i + 2}, true)"
      end)

    params = Enum.flat_map(pairs, fn {name, value} -> [name, value] end)
    sql = "SELECT " <> selects

    run!(tx, sql, params, cache_opts(config, sql))
  end

  defp read_only_pair(true), do: [{"transaction_read_only", "on"}]
  defp read_only_pair(false), do: []

  defp guc_pairs(context, config) do
    [
      {"role", context.role},
      {"request.jwt.claims", context.claims_json},
      {"request.method", context.method},
      {"request.path", context.path},
      {"request.headers", context.headers_json},
      {"request.cookies", context.cookies_json}
    ] ++ search_path_pair(context, config) ++ app_settings_pairs(config)
  end

  # db-extra-search-path, applied transaction-locally with the *request's*
  # schema in front — upstream's `searchPathSql` composes
  # `iSchema : configDbExtraSearchPath` (`Query/PreQuery.hs`), and
  # `references/transactions.rst` documents it as "sets the search_path based on
  # db-schemas and db-extra-search-path". The list is pre-quoted by
  # `Bier.Config.search_path/1` (search_path takes an identifier list, so the
  # names cannot be bound one by one) and then bound as a single parameter.
  # Endpoints with no relation target (SSE events) leave the connection-level
  # default from `Bier.postgrex_opts/1` in place.
  defp search_path_pair(context, %{db_extra_search_path: extras}) do
    schemas = if context[:schema], do: [context.schema | extras], else: extras

    case Bier.Config.search_path(schemas) do
      nil -> []
      value -> [{"search_path", value}]
    end
  end

  # Configured app.settings.* values become transaction-local GUCs readable
  # via current_setting('app.settings.<name>'), set in sorted order for
  # determinism.
  defp app_settings_pairs(%{app_settings: settings}) do
    settings
    |> Enum.sort()
    |> Enum.map(fn {name, value} -> {"app.settings." <> name, value} end)
  end

  # The db-pre-request proc runs after role/GUC setup and before the main query.
  # It may SET LOCAL ROLE (switch_role) or RAISE; a RAISE rolls the transaction
  # back and propagates as a Postgres error (e.g. P0001/400).
  defp run_pre_request(_tx, %{db_pre_request: nil}), do: :ok

  defp run_pre_request(tx, %{db_pre_request: proc} = config) do
    sql = "SELECT #{qualify(proc)}()"
    run!(tx, sql, [], cache_opts(config, sql))
  end

  defp cache_opts(config, sql),
    do: Bier.StatementCache.opts(config.db_prepared_statements, sql)

  # Run a setup statement, rolling the transaction back (so the outer
  # transaction returns `{:error, …}`) on failure instead of raising.
  defp run!(tx, sql, params, opts) do
    case Postgrex.query(tx, sql, params, opts) do
      {:ok, _result} -> :ok
      {:error, reason} -> Postgrex.rollback(tx, reason)
    end
  end

  # `schema.proc` -> `"schema"."proc"`; an unqualified name is quoted as-is.
  defp qualify(proc) do
    case String.split(proc, ".", parts: 2) do
      [schema, name] -> "#{quote_ident(schema)}.#{quote_ident(name)}"
      [name] -> quote_ident(name)
    end
  end

  defp quote_ident(ident), do: "\"" <> String.replace(ident, "\"", "\"\"") <> "\""

  # ---- request inputs -----------------------------------------------------

  # The bytes Haskell's `Data.Char.isSpace` accepts in a header value.
  @auth_whitespace [" ", "\t", "\n", "\v", "\f", "\r"]

  @doc """
  Extract the bearer token (scheme-insensitive) from Authorization, or nil.

  Mirrors wai-extra's `extractBearerAuth`, which PostgREST's `userBearerAuth`
  calls: the scheme is everything up to the first whitespace, and the token is
  the rest with its leading whitespace dropped. A `Bearer` scheme with nothing
  after it is therefore an *empty* token (`""`, answered 401 `PGRST301`), not a
  missing one (`nil`, anonymous). The two must not be told apart by the
  trailing space: RFC 9110 §5.5 has servers strip it, and Bandit does from
  1.14.1, so `Authorization: Bearer ` arrives as a bare `Bearer`.
  """
  def bearer_token(conn) do
    with [value | _] <- Plug.Conn.get_req_header(conn, "authorization"),
         [scheme | rest] = :binary.split(value, @auth_whitespace),
         "bearer" <- String.downcase(scheme) do
      case rest do
        [] -> ""
        [token] -> String.trim_leading(token)
      end
    else
      _ -> nil
    end
  end

  # The request.headers GUC is a JSON object of lowercased header name -> value.
  # Multiple values for one header are joined with ", " (PostgREST behavior).
  #
  # A header value is bytes, not necessarily UTF-8 (HTTP allows obs-text), and
  # the GUC is JSON. Upstream decodes leniently, so a byte that is not UTF-8
  # becomes U+FFFD here too rather than failing the request in the encoder.
  defp headers_json(conn) do
    conn.req_headers
    |> Enum.reduce(%{}, fn {name, value}, acc ->
      key = String.downcase(name)
      value = lenient_utf8(value)

      Map.update(acc, key, value, fn existing -> existing <> ", " <> value end)
    end)
    |> Bier.json_library().encode!()
  end

  # request.cookies is a JSON object of parsed Cookie pairs.
  defp cookies_json(conn) do
    conn
    |> Plug.Conn.get_req_header("cookie")
    |> Enum.map(&lenient_utf8/1)
    |> Enum.flat_map(&parse_cookie_header/1)
    |> Map.new()
    |> Bier.json_library().encode!()
  end

  defp lenient_utf8(value) do
    if String.valid?(value), do: value, else: String.replace_invalid(value)
  end

  # Cookies are separated by `;` (PostgREST also tolerates the `;`-without-space
  # form, e.g. `a=1;b=2`). Split on `;`, then each pair on the first `=`.
  defp parse_cookie_header(value) do
    value
    |> String.split(";")
    |> Enum.flat_map(fn pair ->
      case String.split(String.trim(pair), "=", parts: 2) do
        [k, v] -> [{k, v}]
        _ -> []
      end
    end)
  end
end
