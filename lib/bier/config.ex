defmodule Bier.Config do
  @moduledoc """
  Defines and validates the internal configuration needed by `Bier` processes.

  The options given to `Bier.start_link/1` are validated via `new!/2` using the
  internal schema, if the given options are valid, the configuration will be
  wrapped in a #{__MODULE__} struct, which subsequently will be stored in the
  `Bier.Registry`. Internal modules will also consume this configuration to work
  properly.
  """

  alias Bier.JWT.Keys
  alias Bier.JWT.RoleClaim

  # Schemas PostgREST v16.0 refuses to expose through `db-schemas`
  # (Config.hs parseDbSchemas).
  @restricted_db_schemas ~w(pg_catalog information_schema)

  @typedoc """
  Options given to `Bandit`
  """
  @type router_opts :: [
          port: pos_integer(),
          scheme: :http | :https,
          keyfile: String.t(),
          certfile: String.t()
        ]

  @type t :: %__MODULE__{
          name: module(),
          router: router_opts(),
          hostname: String.t(),
          port: pos_integer(),
          database: String.t(),
          username: String.t() | nil,
          password: String.t() | nil,
          ssl: boolean() | keyword(),
          pool_size: pos_integer(),
          db_pool_max_idletime: pos_integer() | nil,
          server_host: String.t(),
          server_unix_socket: String.t() | nil,
          server_unix_socket_mode: String.t(),
          openapi_server_proxy_uri: String.t() | nil,
          app_settings: %{optional(String.t()) => String.t()},
          db_schemas: [String.t(), ...],
          db_profile_default: String.t() | nil,
          db_profile_schemas: [String.t()] | nil,
          db_schema_aliases: %{optional(String.t()) => String.t()},
          db_anon_role: String.t() | nil,
          db_extra_search_path: [String.t()],
          db_aggregates_enabled: boolean(),
          db_max_rows: pos_integer() | nil,
          db_max_rows_by_schema: %{optional(String.t()) => pos_integer()},
          db_plan_enabled: boolean(),
          db_prepared_statements: boolean(),
          client_error_verbosity: String.t(),
          db_tx_end: :commit | :rollback,
          db_safe_update_tables: [String.t()],
          db_pre_request: String.t() | nil,
          db_channel: String.t(),
          db_channel_enabled: boolean(),
          jwt_secret: String.t() | nil,
          jwt_keys: Keys.t() | nil,
          jwt_secret_is_base64: boolean(),
          jwt_aud: String.t() | nil,
          jwt_role_claim_path: RoleClaim.t(),
          jwt_cache_max_entries: integer(),
          server_cors_allowed_origins: String.t() | nil,
          url_use_legacy_target_names: boolean(),
          cancel_on_disconnect: boolean(),
          server_max_body_size: pos_integer() | nil,
          server_timing_enabled: boolean(),
          server_trace_header: String.t() | nil,
          log_level: :crit | :error | :warn | :info | :debug,
          log_query: boolean(),
          openapi_mode: String.t(),
          openapi_security_active: boolean(),
          openapi_version: String.t(),
          db_root_spec: String.t() | nil,
          admin_server_port: pos_integer() | nil,
          events_channels: [String.t()],
          events_path: String.t(),
          events_heartbeat_interval: pos_integer(),
          events_publication: String.t() | nil,
          events_buffer_size: pos_integer(),
          events_max_tx_events: pos_integer()
        }

  # The struct is the supervisor's registered value, every child's start
  # argument and several GenServers' state, so OTP inspects it into the log
  # whenever one of them fails to start or crashes — a port already in use at
  # boot is enough. Nothing that prints it may print the secrets.
  # `app_settings` is on the list because `app.settings.*` is where an API's
  # own secrets conventionally live, and `jwt_keys` because the key built from
  # an HMAC secret is that secret.
  @derive {Inspect, except: [:password, :jwt_secret, :jwt_keys, :app_settings]}
  defstruct [
    :router,
    :hostname,
    :port,
    :database,
    :username,
    :password,
    :db_anon_role,
    :db_max_rows,
    :db_pre_request,
    :jwt_secret,
    :jwt_keys,
    :jwt_aud,
    :server_cors_allowed_origins,
    :db_profile_default,
    :db_profile_schemas,
    :server_trace_header,
    :db_root_spec,
    :admin_server_port,
    :server_unix_socket,
    :openapi_server_proxy_uri,
    :db_pool_max_idletime,
    :events_publication,
    name: Bier,
    server_host: "!4",
    server_unix_socket_mode: "660",
    app_settings: %{},
    ssl: false,
    openapi_mode: "follow-privileges",
    openapi_security_active: false,
    openapi_version: "2.0",
    pool_size: 10,
    db_schemas: ["public"],
    db_extra_search_path: ["public"],
    db_max_rows_by_schema: %{},
    db_schema_aliases: %{},
    db_aggregates_enabled: false,
    db_plan_enabled: false,
    db_prepared_statements: true,
    client_error_verbosity: "verbose",
    db_tx_end: :commit,
    db_safe_update_tables: [],
    db_channel: "pgrst",
    db_channel_enabled: true,
    url_use_legacy_target_names: true,
    cancel_on_disconnect: true,
    server_max_body_size: 8_000_000,
    server_timing_enabled: false,
    log_level: :error,
    log_query: false,
    jwt_secret_is_base64: false,
    jwt_role_claim_path: [{:name, :dot, "role"}],
    jwt_cache_max_entries: 1000,
    events_channels: [],
    events_path: "events",
    events_heartbeat_interval: 15_000,
    events_buffer_size: 1024,
    events_max_tx_events: 10_000
  ]

  @doc """
  Validates the given options based on the internal schema definition

  In case the given options are valid, it returns a `Bier.Config` struct,
  otherwise it will raise an exception.
  """
  @spec new!(Keyword.t(), Keyword.t()) :: t() | no_return()
  def new!(opts, schema) do
    case new(opts, schema) do
      {:ok, conf} -> conf
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  Non-raising variant of `new!/2`: validates the given options against the
  schema plus the semantic validators and returns `{:ok, config}` or
  `{:error, message}`. The standalone/CLI boot path uses this to turn a bad
  config into a clean fatal message instead of a raised exception.

  "Non-raising" covers validation failures, not a malformed `schema` argument:
  a schema that omits a key this function reads still raises.
  """
  @spec new(Keyword.t(), Keyword.t()) :: {:ok, t()} | {:error, String.t()}
  def new(opts, schema) do
    with {:ok, conf} <- validate_schema(opts, schema),
         :ok <- validate_router_tls(conf[:router]),
         :ok <- validate_port("server-port", get_in(conf, [:router, :port])),
         :ok <- validate_port("admin-server-port", conf[:admin_server_port]),
         :ok <-
           validate_admin_server_port(conf[:admin_server_port], get_in(conf, [:router, :port])),
         :ok <- validate_db_schemas(Keyword.fetch!(conf, :db_schemas)),
         :ok <- validate_jwt_secret(conf[:jwt_secret]),
         :ok <- validate_jwt_secret_not_pem(conf[:jwt_secret]),
         :ok <- validate_jwt_aud(conf[:jwt_aud]),
         :ok <- validate_db_channel(conf[:db_channel]),
         :ok <- validate_socket_mode(Keyword.get(conf, :server_unix_socket_mode, "660")),
         :ok <- validate_proxy_uri(conf[:openapi_server_proxy_uri]),
         :ok <- validate_events_channels(Keyword.get(conf, :events_channels, [])),
         :ok <- validate_events_path(Keyword.get(conf, :events_path, "events")),
         :ok <- validate_events_publication(conf[:events_publication]),
         {:ok, conf} <- decode_jwt_secret(conf),
         # Again on the secret as it will be used: `jwt-secret-is-base64` over a
         # PEM key is the same key.
         :ok <- validate_jwt_secret_not_pem(conf[:jwt_secret]),
         :ok <- validate_jwt_secret_oct_keys(conf[:jwt_secret]),
         {:ok, conf} <- parse_jwt_role_claim_key(conf) do
      {:ok, struct!(__MODULE__, build_jwt_keys(conf))}
    end
  end

  # Build the verification keys once, from the secret as it will be used (after
  # any base64 decoding), so that verifying a token never parses the secret
  # again — the counterpart of PostgREST's `decodeJWKS`, which fills
  # `configJWKS` when the configuration is read. `jwt_secret` keeps the text:
  # whether auth is configured at all is still asked of it.
  defp build_jwt_keys(conf) do
    case conf[:jwt_secret] do
      nil -> conf
      secret -> Keyword.put(conf, :jwt_keys, Keys.build(secret))
    end
  end

  # jwt-secret-is-base64: decode the configured secret before use, exactly like
  # PostgREST's decodeSecret (Config.hs#L479-L488): URL-safe chars normalized
  # (`-`->`+`, `_`->`/`, `.`->`=`), whitespace stripped, then a strict base64
  # decode; failure is fatal (conformance case 1718). PostgREST checks the
  # 32-byte minimum on the raw (pre-decode) text, hence decoding after
  # validate_jwt_secret above.
  defp decode_jwt_secret(conf) do
    case {Keyword.get(conf, :jwt_secret_is_base64, false), conf[:jwt_secret]} do
      {true, secret} when is_binary(secret) ->
        case decode_base64_secret(secret) do
          {:ok, decoded} -> {:ok, Keyword.put(conf, :jwt_secret, decoded)}
          {:error, _} = err -> err
        end

      _other ->
        {:ok, conf}
    end
  end

  @doc """
  Decode a base64 `jwt-secret` (jwt-secret-is-base64), accepting URL-safe
  characters the way PostgREST does. Shared with the CLI so `--dump-config`
  rejects an undecodable secret identically (case 1718).
  """
  @spec decode_base64_secret(String.t()) :: {:ok, binary()} | {:error, String.t()}
  def decode_base64_secret(secret) do
    normalized =
      secret
      |> String.replace(".", "=")
      |> String.replace("-", "+")
      |> String.replace("_", "/")
      |> String.trim()

    case Base.decode64(normalized) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, "the jwt-secret is not valid base64"}
    end
  end

  # jwt-role-claim-key: parse the JSON Path once at boot and carry only the
  # parsed path in the struct (per-request role extraction never re-parses; the
  # raw text can be reconstructed with RoleClaim.dump/1). An invalid expression
  # is fatal with PostgREST's message (conformance case 1711).
  defp parse_jwt_role_claim_key(conf) do
    case RoleClaim.parse(Keyword.get(conf, :jwt_role_claim_key, "$.role")) do
      {:ok, path} ->
        {:ok,
         conf |> Keyword.delete(:jwt_role_claim_key) |> Keyword.put(:jwt_role_claim_path, path)}

      {:error, _} = err ->
        err
    end
  end

  defp validate_schema(opts, schema) do
    case NimbleOptions.validate(opts, schema) do
      {:ok, conf} -> {:ok, conf}
      {:error, %NimbleOptions.ValidationError{} = error} -> {:error, Exception.message(error)}
    end
  end

  @doc """
  A symmetric (text) JWT secret must be at least 32 bytes long — PostgREST
  counts the secret's octets (`BS.length` in Config.hs), not characters, so
  Bier does too. `nil` (no secret configured) is allowed. Mirrors PostgREST
  conformance case 1708.
  """
  @spec validate_jwt_secret(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_jwt_secret(nil), do: :ok

  def validate_jwt_secret(secret) when is_binary(secret) do
    if byte_size(secret) >= 32 do
      :ok
    else
      {:error, "The JWT secret must be at least 32 characters long."}
    end
  end

  @doc """
  An HMAC key given as a `"kty": "oct"` JWK — on its own or in a JWK Set — must
  be at least 32 bytes long, like a text secret. `validate_jwt_secret/1` cannot
  see it: that measures the secret's text, and the JSON around a key is always
  longer than 32 bytes, so `{"kty":"oct","k":""}` passed and anyone could sign a
  token with the empty key.

  Takes the secret as it will be used, after any `jwt-secret-is-base64`
  decoding. A text secret is not judged here. Bier-only and boot-only, like
  `validate_jwt_secret_not_pem/1`.
  """
  @spec validate_jwt_secret_oct_keys(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_jwt_secret_oct_keys(nil), do: :ok

  def validate_jwt_secret_oct_keys(secret) when is_binary(secret) do
    if Enum.all?(Keys.oct_jwk_sizes(secret), &(&1 >= 32)) do
      :ok
    else
      {:error,
       ~s|The JWT secret holds an "oct" JWK whose key ("k") is shorter than 32 bytes. | <>
         "An HMAC key must be at least 32 bytes long."}
    end
  end

  @doc """
  A PEM-encoded key is not a form `jwt-secret` takes. Nothing would reject it
  on its own: a text that is neither a JWK nor a JWK Set is an HMAC secret, so
  a PEM public key would boot cleanly and Bier would then accept HS256 tokens
  signed *with the public key's text* — which is public. Refusing it at boot,
  with a pointer at the JWK form, turns that silent misconfiguration into a
  message.

  The test is for a line that opens a PEM block (`-----BEGIN <LABEL>-----`),
  which no JWK has; a byte-order mark or a text preamble before the first
  block does not hide it. The same key without its armor — a DER public key or
  certificate, as bytes or as base64 in either alphabet — is refused too, and
  the check runs again on the secret after `jwt-secret-is-base64` decoding.
  Bier-only and boot-only — PostgREST has no such check, so the CLI parse
  layer (`--dump-config`) does not run it, like the `db-schemas` emptiness
  rules.
  """
  @spec validate_jwt_secret_not_pem(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_jwt_secret_not_pem(nil), do: :ok

  def validate_jwt_secret_not_pem(secret) when is_binary(secret) do
    if pem_armor?(secret) or der_public_key?(secret) do
      {:error,
       "The JWT secret is a PEM-encoded key, which is not supported: it would be used as a " <>
         "shared HMAC secret. Convert the key to a JWK (a JSON object with \"kty\") or a " <>
         "JWK Set and configure that as jwt-secret."}
    else
      :ok
    end
  end

  # The same key without its PEM armor: the base64 of a DER public key or
  # certificate, which is how some identity providers hand a realm's key out
  # (`MIIBIjANBgkq…`). Text that base64-decodes to a well-formed
  # SubjectPublicKeyInfo, RSAPublicKey or X.509 certificate is not a shared
  # secret anyone chose.
  #
  # The secret is tried as it stands too: `jwt-secret-is-base64` over such a
  # value leaves the DER bytes themselves. And in both base64 alphabets, padded
  # or not, since either is published.
  defp der_public_key?(secret) do
    Enum.any?([secret | base64_decodings(secret)], fn der ->
      Enum.any?([:SubjectPublicKeyInfo, :RSAPublicKey, :Certificate], &der?(&1, der))
    end)
  end

  defp base64_decodings(secret) do
    text = String.replace(secret, ~r/\s/, "")

    for decode <- [&Base.decode64/2, &Base.url_decode64/2],
        {:ok, decoded} <- [decode.(text, padding: false)],
        do: decoded
  end

  # A PEM block opens with `-----BEGIN <LABEL>-----` at the start of a line.
  # What may stand before the first block is not part of the key: whitespace,
  # a byte-order mark, the attributes `openssl` prints above it. A secret that
  # merely holds `-----BEGIN` somewhere in a line is still a secret.
  defp pem_armor?(secret),
    do: Regex.match?(~r/^(?:\xEF\xBB\xBF)?[ \t]*-----BEGIN [A-Z0-9 ]+-----/m, secret)

  defp der?(type, der) do
    is_tuple(:public_key.der_decode(type, der))
  rescue
    _error -> false
  catch
    _kind, _reason -> false
  end

  @doc """
  `jwt-aud` may be any plain string, but a value containing ':' must parse as a
  valid absolute URI. Mirrors PostgREST conformance case 1709.
  """
  @spec validate_jwt_aud(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_jwt_aud(nil), do: :ok

  def validate_jwt_aud(aud) when is_binary(aud) do
    if not String.contains?(aud, ":") or valid_uri?(aud) do
      :ok
    else
      {:error, "jwt-aud should be a string or a valid URI"}
    end
  end

  # Mirrors PostgREST's `isURI` (Network.URI): any absolute RFC 3986 URI is
  # valid, including opaque URIs / URNs (scheme, no authority) like
  # "urn:example:audience". A host is NOT required.
  defp valid_uri?(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: scheme}} when is_binary(scheme) and scheme != "" -> true
      _ -> false
    end
  end

  @doc """
  `db-channel` must be a non-empty channel name of at most 63 bytes (the
  Postgres identifier limit) and must not contain a null byte.
  `Postgrex.Notifications.listen/3` enforces both the length bound and the
  null-byte restriction at runtime by raising — validating at boot turns a
  would-be listener crash-loop into a fast `ArgumentError`. Library-enforced
  (PostgREST does not validate this key), like the admin-port collision rule.
  """
  @spec validate_db_channel(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_db_channel(nil), do: :ok

  def validate_db_channel(channel) when is_binary(channel) do
    cond do
      channel == "" -> {:error, "db-channel cannot be empty"}
      byte_size(channel) > 63 -> {:error, "db-channel cannot exceed 63 bytes"}
      String.contains?(channel, <<0>>) -> {:error, "db-channel cannot contain null bytes"}
      true -> :ok
    end
  end

  @doc """
  Parse a socket-mode value the way PostgREST does (Haskell's `readOct`): the
  longest leading run of octal digits is the value — so `"599"` reads as `5`
  (range error) while `"800"` has no octal prefix at all — and the result must
  lie between `0o600` and `0o777`. Returns the integer file mode for
  `File.chmod/2`.

  `key` names the config key the value came from. PostgREST v16.0 applies the
  same `parseSocketFileMode` to `server-unix-socket-mode` and the new
  `admin-server-unix-socket-mode`, building both failure messages from the key
  (Config.hs `parseSocketFileMode`), so the caller decides which key is
  reported. Mirrors conformance cases 1714/1715 (server) and 1738 (admin).
  """
  @spec parse_socket_mode(String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def parse_socket_mode(mode, key \\ "server-unix-socket-mode") when is_binary(mode) do
    case Integer.parse(mode, 8) do
      {value, _rest} when value >= 0o600 and value <= 0o777 ->
        {:ok, value}

      {_value, _rest} ->
        {:error, "Invalid #{key}: needs to be between 600 and 777"}

      :error ->
        {:error, "Invalid #{key}: not an octal"}
    end
  end

  @doc "Boolean-style wrapper over `parse_socket_mode/2` for the validation chain."
  @spec validate_socket_mode(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate_socket_mode(mode, key \\ "server-unix-socket-mode") do
    with {:ok, _value} <- parse_socket_mode(mode, key), do: :ok
  end

  @doc """
  `db-schemas` may not expose Postgres' own catalog schemas. PostgREST v16.0
  rejects `pg_catalog` and `information_schema` while parsing the key — after
  the comma split, so a restricted name anywhere in the list aborts startup
  (Config.hs `parseDbSchemas`). v14.12 accepted them and failed per request
  instead. Mirrors conformance cases 1733/1734.

  The list must also be non-empty, and no entry may be blank. Neither rule has
  an upstream counterpart: PostgREST takes `db-schemas` as a comma-separated
  string (`Config.hs parseDbSchemas`; `spec/spec/config.yaml` types it
  `comma-separated-nonempty`) which cannot express an empty list, and
  `parseDbSchemas` rejects only the catalog names above. Bier takes a real
  list, and the first entry is the default schema.

  Without these clauses an empty list aborts boot inside
  `Bier.SchemaCache.load!/4` — `Bier.Introspection.run/3` is guarded
  `schemas != []`, so introspection dies with a bare `FunctionClauseError`
  logged as a PGRST002 schema-cache-load failure, and the first-entry reads on
  the request path (`hd/1` in `Bier.Events`, `[schema | _]` matches in
  `Bier.Plugs.ActionController`) are never reached. A blank entry is worse: it
  passes introspection, so the instance boots and silently serves a broken
  default schema. Failing here names the cause instead.

  Both rules are boot-only. They are deliberately not run by the CLI parse
  layer, which must keep printing whatever was parsed for `--dump-config` —
  see `Bier.CLI.Config.validated_start_opts/1`. Only the catalog-name rule is
  a parse-layer fatal upstream, pinned by conformance cases 1733/1734.
  """
  @spec validate_db_schemas([String.t()]) :: :ok | {:error, String.t()}
  def validate_db_schemas([]), do: {:error, "db-schemas cannot be empty"}

  def validate_db_schemas(schemas) when is_list(schemas) do
    case Enum.find(schemas, &(String.trim(&1) == "")) do
      nil -> validate_db_schemas_restricted(schemas)
      _blank -> {:error, "db-schemas entries cannot be empty"}
    end
  end

  @doc """
  The catalog-name half of `validate_db_schemas/1`, on its own.

  This is the only `db-schemas` rule PostgREST enforces while parsing, so it is
  the only one the CLI parse layer may run: conformance cases 1733/1734 pin it
  as a `--dump-config` fatal. The emptiness and blank-entry rules are Bier-only
  and boot-only — running them here would make `--dump-config` exit non-zero on
  input upstream prints without complaint.
  """
  @spec validate_db_schemas_restricted([String.t()]) :: :ok | {:error, String.t()}
  def validate_db_schemas_restricted(schemas) when is_list(schemas) do
    case Enum.find(schemas, &(&1 in @restricted_db_schemas)) do
      nil -> :ok
      schema -> {:error, "db-schemas does not allow schema: '#{schema}'"}
    end
  end

  @doc """
  `openapi-server-proxy-uri` must be an absolute http(s) URI with a host —
  PostgREST's `isMalformedProxyUri` check. `nil` (not configured) is allowed.
  Mirrors conformance case 1716.
  """
  @spec validate_proxy_uri(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_proxy_uri(nil), do: :ok

  def validate_proxy_uri(uri) when is_binary(uri) do
    case URI.new(uri) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        :ok

      _other ->
        {:error, "Malformed proxy uri, a correct example: https://example.com:8443/basePath"}
    end
  end

  @doc """
  Translate a `server-host` value into a `:gen_tcp` bind address. PostgREST's
  key is a Warp `HostPreference`: `"*"`/`"*4"`/`"!4"` bind any IPv4 interface
  and `"*6"`/`"!6"` any IPv6 one (the IPv4-vs-IPv6 *preference* the `*` forms
  express has no counterpart in a single bind call). Anything else is an IP
  literal or a host name resolved at boot; an unresolvable name raises, which
  surfaces as a boot failure.
  """
  @spec host_address(String.t()) :: :inet.socket_address()
  def host_address(host) when host in ["*", "*4", "!4"], do: {0, 0, 0, 0}
  def host_address(host) when host in ["*6", "!6"], do: {0, 0, 0, 0, 0, 0, 0, 0}

  def host_address(host) when is_binary(host) do
    chars = String.to_charlist(host)

    with {:error, _} <- :inet.parse_address(chars),
         {:error, _} <- :inet.getaddr(chars, :inet),
         {:error, _} <- :inet.getaddr(chars, :inet6) do
      raise ArgumentError, "server-host #{inspect(host)} is not a bindable address"
    else
      {:ok, address} -> address
    end
  end

  @doc """
  Render a list of schema names as a `search_path` GUC value: each name quoted
  as an identifier, comma-separated — PostgREST's `escapeIdentList`
  (`Query/PreQuery.hs`). `search_path` takes an identifier *list*, so the names
  cannot be bound individually; the value is pre-quoted here and then bound as
  a single parameter (or sent as a connection parameter).

  Duplicates are dropped, keeping first position: the request's schema leads and
  an extra-search-path entry naming the same schema must not shift it. Returns
  `nil` for an empty list, which callers read as "leave `search_path` alone".
  """
  @spec search_path([String.t()]) :: String.t() | nil
  def search_path([]), do: nil

  def search_path(schemas) when is_list(schemas) do
    schemas
    |> Enum.uniq()
    |> Enum.map_join(", ", &(~s(") <> String.replace(&1, ~s("), ~s("")) <> ~s(")))
  end

  @doc """
  `admin-server-port` must differ from the main server port. Mirrors PostgREST
  (test_cli.py:test_server_port_and_admin_port_same_value; conformance case
  1717). NimbleOptions validates fields independently, so this cross-field
  check lives here, shared by `new!/2` and the CLI. Either port may be `nil`
  when not configured.
  """
  @spec validate_admin_server_port(pos_integer() | nil, pos_integer() | nil) ::
          :ok | {:error, String.t()}
  def validate_admin_server_port(admin_port, server_port) do
    if not is_nil(admin_port) and admin_port == server_port do
      {:error, "admin-server-port cannot be the same as server-port"}
    else
      :ok
    end
  end

  @doc """
  A listener port has to be a TCP port, 1 to 65535. The option types only say
  "positive integer", so `router: [port: 70_000]` used to pass validation and
  fail when the listener tried to bind. `key` is the PostgREST spelling the
  message names (`server-port` for `router[:port]`). Library-enforced and
  boot-only: PostgREST parses any integer and fails at bind time, so the CLI
  parse layer (`--dump-config`) does not run it.
  """
  @spec validate_port(String.t(), integer() | nil) :: :ok | {:error, String.t()}
  def validate_port(_key, nil), do: :ok
  def validate_port(_key, port) when port in 1..65_535, do: :ok
  def validate_port(key, port), do: {:error, "#{key} must be between 1 and 65535, got: #{port}"}

  @doc """
  `router: [scheme: :https]` can only be served with a private key and a
  certificate, so both `keyfile` and `certfile` must be given, as absolute
  paths (Bandit resolves a relative one against an `otp_app`, which Bier has no
  option for). Without this check the instance booted and then crash-looped:
  Bandit refuses to start a TLS listener it has no key for, and it is started
  only after `Bier.start_link/1` has returned. Whether the files exist and hold
  what they should is left to Bandit, which reads them when the listener
  starts. Library-enforced; the standalone server always serves `:http`.
  """
  @spec validate_router_tls(router_opts() | nil) :: :ok | {:error, String.t()}
  def validate_router_tls(router) do
    if is_list(router) and router[:scheme] == :https do
      validate_tls_files(router[:keyfile], router[:certfile])
    else
      :ok
    end
  end

  defp validate_tls_files(keyfile, certfile) when is_nil(keyfile) or is_nil(certfile) do
    {:error,
     "router scheme :https needs both router[:keyfile] and router[:certfile] " <>
       "(the PEM files holding the private key and the certificate)"}
  end

  defp validate_tls_files(keyfile, certfile) do
    case Enum.find([keyfile: keyfile, certfile: certfile], fn {_key, path} ->
           Path.type(path) != :absolute
         end) do
      nil -> :ok
      {key, path} -> {:error, "router[:#{key}] must be an absolute path, got: #{inspect(path)}"}
    end
  end

  @doc """
  The Bandit options that carry the TLS key and certificate of a
  `scheme: :https` router; empty for `:http`, whatever else was given. Shared
  by the API listener and the admin listener, which is started with the same
  scheme.
  """
  @spec tls_opts(t()) :: keyword()
  def tls_opts(%__MODULE__{router: router}) do
    if router[:scheme] == :https, do: Keyword.take(router, [:keyfile, :certfile]), else: []
  end

  @doc """
  Each `events-channels` entry must be a usable Postgres notification channel
  name: non-empty, at most 63 bytes (the identifier limit), no null bytes, no
  double quotes (`Postgrex.Notifications.listen/3` wraps the name in double
  quotes without escaping) and no line breaks (the name is written as the SSE
  `event:` field). Validated at boot so a bad entry is a fast
  `ArgumentError` instead of a listener crash-loop. Bier-specific key.
  """
  @spec validate_events_channels([String.t()]) :: :ok | {:error, String.t()}
  def validate_events_channels(channels) when is_list(channels) do
    Enum.find_value(channels, :ok, fn channel ->
      case validate_channel_name(channel) do
        :ok -> nil
        {:error, _} = err -> err
      end
    end)
  end

  defp validate_channel_name(channel) do
    cond do
      channel == "" ->
        {:error, "events-channels entries cannot be empty"}

      byte_size(channel) > 63 ->
        {:error, "events-channels entries cannot exceed 63 bytes"}

      String.contains?(channel, <<0>>) ->
        {:error, "events-channels entries cannot contain null bytes"}

      String.contains?(channel, "\"") ->
        {:error, "events-channels entries cannot contain double quotes"}

      String.contains?(channel, ["\r", "\n"]) ->
        # The channel name is written as the frame's `event:` field. A line
        # break ends that field for an SSE parser, so whatever followed it
        # would be read as fields of its own — `"chat\nevent: bier:closed"`
        # as the stream's own control event.
        {:error, "events-channels entries cannot contain line breaks"}

      String.starts_with?(channel, "bier:") ->
        # The `bier:` prefix is how the SSE stream spells its own control
        # frames (`event: bier:reset`, `event: bier:closed`). A channel
        # allowed to claim it could emit a frame a client would read as a
        # control message, with an app-controlled `data:` payload behind it.
        {:error, "events-channels entries cannot start with the reserved \"bier:\" prefix"}

      true ->
        :ok
    end
  end

  @doc """
  `events-publication` names an operator-created `PUBLICATION`. Replication
  commands take no bind parameters, so `Bier.Wal.Consumer` has to interpolate
  the name into `START_REPLICATION ... (publication_names '<name>')`, and
  two characters are legal in a quoted PostgreSQL identifier but not
  survivable there: a single quote breaks out of the literal, and a COMMA is
  that option's list separator, so `CREATE PUBLICATION "a,b"` — which
  PostgreSQL accepts — would be read as the two publications `a` and `b`.

  Operator config rather than user input, so this is a guard against a
  legal-but-unstreamable name failing confusingly at runtime instead of at
  boot, not a defence against an attacker.
  """
  @spec validate_events_publication(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_events_publication(nil), do: :ok

  def validate_events_publication(publication) when is_binary(publication) do
    cond do
      publication == "" ->
        {:error, "events-publication cannot be empty"}

      byte_size(publication) > 63 ->
        {:error, "events-publication cannot exceed 63 bytes"}

      String.contains?(publication, [<<0>>, "\"", "'", "\\", ","]) ->
        {:error, "events-publication cannot contain quotes, backslashes, commas, or null bytes"}

      true ->
        :ok
    end
  end

  @doc """
  `events-path` is the reserved top-level path segment for the SSE endpoint,
  so it must be non-empty and must not contain `/`.
  """
  @spec validate_events_path(String.t()) :: :ok | {:error, String.t()}
  def validate_events_path(path) when is_binary(path) do
    cond do
      path == "" ->
        {:error, "events-path cannot be empty"}

      String.contains?(path, "/") ->
        {:error, "events-path must be a single path segment (no '/')"}

      true ->
        :ok
    end
  end
end
