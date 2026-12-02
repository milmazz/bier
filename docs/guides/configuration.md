# Configuration

Every setting a `Bier` instance understands — database connection, exposed
schemas, JWT verification, OpenAPI, admin endpoints, and so on — is declared
once, in `Bier.schema/0` (a [NimbleOptions][] schema). That schema is the
single source of truth; everything else described on this page is a
different way of feeding values into it.

This page covers: the three ways to set an option, the full option table,
`PGRST_DB_URI` parsing, standalone/CLI boot, the cross-field validators that
can reject a configuration at boot, and schema-cache reload. Examples use the
brewery setup from the tutorials (`db_schemas: ["api"]`,
`db_anon_role: "web_anon"`).

[NimbleOptions]: https://hexdocs.pm/nimble_options
[RFC 9535]: https://www.rfc-editor.org/rfc/rfc9535

## The three configuration surfaces

### 1. Keyword options to `Bier.start_link/1`

The primary surface when embedding Bier as a supervised child. Options are
validated by `Bier.Config.new!/2` against `Bier.schema/0`; an invalid value
raises `ArgumentError` at boot.

```elixir
children = [
  {Bier,
   name: MyApp.Bier,
   router: [port: 4040, scheme: :http],
   database: "brewery_dev",
   username: "authenticator",
   password: "secret",
   db_schemas: ["api"],
   db_anon_role: "web_anon"}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

### 2. Application environment

Every key's default in `Bier.schema/0` is sourced from `Application.get_env/3`
under the `:bier` app (via a small `env/2` helper), so anything you would
otherwise pass to `start_link/1` can instead live in `config/*.exs`:

```elixir
# config/config.exs
config :bier,
  hostname: "localhost",
  database: "brewery_dev",
  db_schemas: ["api"],
  db_anon_role: "web_anon"
```

`start_link/1` opts always take precedence over the application-env default
for the same key — the env value only fills in keys you did not pass
explicitly. This surface has no notion of `:name` or `:router`, since those
are inherently per-instance.

### 3. `PGRST_*` environment variables (standalone/CLI only)

This surface exists **only** on the standalone code path: the `bier` escript
and the release's `BIER_STANDALONE=1` boot (see
[Standalone boot](#standalone-boot) below). A host application embedding
`Bier.start_link/1` directly never reads `PGRST_*` — that translation layer
lives entirely in `Bier.CLI.Config`.

`Bier.CLI.Config` resolves each key from, in order:

1. **flags** — a `%{kebab-key => raw}` override map accepted by the
   `Config.load/3` API itself;
2. **db** — the in-database config source: `pgrst.*` role settings, see
   [In-database configuration](#in-database-configuration) below;
3. **env** — the key's `PGRST_*` variable (or a deprecated alias's own
   `PGRST_*` variable);
4. **file** — the same key (or alias) read from an optional config file;
5. **default** — the key's built-in default.

Each spelling (canonical key, then any deprecated alias) is checked as a
*complete* source — its own env var, then its own file key — before moving to
the next spelling. So a canonical file key still beats a deprecated alias's
env var, matching PostgREST's `optWithAlias` behavior. The `flags` and `db`
sources use canonical keys only.

> #### The shipped `bier` binary never populates `flags` {: .info}
> Every call site in `Bier.CLI` and `Bier.Application` passes an **empty**
> flags map — the escript has no per-key command-line flags today (only
> `--dump-config`, `-e`/`--example`, `-v`, `-h`, and the positional
> config-file path). `flags` is there for programmatic callers of
> `Config.load/3`; on the shipped binary the top live source is **db**.

### In-database configuration

Settings attached to the connecting role in PostgreSQL are a configuration
source of their own, and they **outrank both the environment and the config
file**:

```sql
ALTER ROLE authenticator SET pgrst.db_max_rows = '1000';
ALTER ROLE authenticator IN DATABASE brewery_dev SET pgrst.db_schemas = 'api';
```

This is on by default. `db-config` (`PGRST_DB_CONFIG`, default `true`) is the
gate: with it `true`, both standalone boot paths — the escript's `run` action
and the release's `BIER_STANDALONE=1` boot — read the role's `pgrst.*`
settings before starting the server, and `--dump-config` reads them too, so
what it prints is what the server would run with. Set it to `false` to ignore
the database entirely and resolve from flags/env/file/default only.

Cluster-wide (`ALTER ROLE …`) and per-database (`ALTER ROLE … IN DATABASE …`)
settings are both read, with the per-database value winning. Only keys on
PostgREST's reloadable whitelist are honored — notably `db-uri` and the
`server-*` bind settings are **not**, since the server would have to already
be connected and listening to read them.

The practical consequence: if a `PGRST_*` environment variable seems to have
no effect, check for an `ALTER ROLE … SET pgrst.*` on the connecting role,
because that is what is winning.

## Option reference

Types: `atom`, `string`, `string | nil`, `boolean`, `pos_integer` (integer
≥ 1), `[string]` (list of strings), `%{string => string}` / `%{string =>
pos_integer}` (string-keyed maps). A `—` in the `PGRST_*` column means the
option has no PostgREST equivalent and is Bier/library-only (it cannot be
set from the standalone/CLI surface at all).

### Instance & web endpoint

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `name` | `atom` | `Bier` | — (library-only; also the registry key and `<name>.Router` module name — boot refuses a name whose `<name>.Router` is a module the host application already defines, or one a running instance owns) |
| `router[:port]` | `pos_integer` | `4040` | `PGRST_SERVER_PORT` (default `3000` for the standalone binary) |
| `router[:scheme]` | `:http \| :https` | `:http` | — (the CLI translation always emits `scheme: :http`; `:https` is only reachable via `start_link/1` opts or app env) |
| `router[:keyfile]` | `string` | — | — (library-only; required with `scheme: :https`) |
| `router[:certfile]` | `string` | — | — (library-only; required with `scheme: :https`) |
| `admin_server_port` | `pos_integer \| nil` | `nil` | `PGRST_ADMIN_SERVER_PORT` |
| `server_host` | `string` | `"!4"` | `PGRST_SERVER_HOST` |
| `server_unix_socket` | `string \| nil` | `nil` | `PGRST_SERVER_UNIX_SOCKET` |
| `server_unix_socket_mode` | `string` | `"660"` | `PGRST_SERVER_UNIX_SOCKET_MODE` |
| `server_max_body_size` | `pos_integer \| nil` | `8_000_000` | — (Bier-only; the standalone server reads `BIER_SERVER_MAX_BODY_SIZE`) |

`router[:scheme]` is `:http` by default — like PostgREST, Bier expects a
reverse proxy to terminate TLS. To have Bier terminate it, pass `:https`
together with the PEM files to serve:

```elixir
{Bier,
 name: MyApp.Bier,
 router: [
   port: 4443,
   scheme: :https,
   keyfile: "/etc/bier/tls/key.pem",
   certfile: "/etc/bier/tls/cert.pem"
 ]}
```

Both paths are required with `:https` and must be absolute; boot fails with a
message otherwise (see [Validators](#validators)). The files themselves are
read by Bandit when the listener starts. With `:https` the admin listener is
served over TLS with the same key and certificate, and the generated OpenAPI
document advertises `https`. `keyfile` and `certfile` are ignored for `:http`.

`admin_server_port`, when set, starts a second Bandit listener serving `/live`,
`/ready` and `/ready/wal` (see the [Observability guide](observability.md)); it must
differ from `router[:port]` (see [Validators](#validators)).

`server_max_body_size` is the largest request body, in bytes, Bier will read.
A larger one is refused with `413 BIER005`, and nothing beyond the limit is
ever held in memory. A body whose `Content-Length` is at most twice the limit
is read and discarded before the answer is sent, so a client that is still
uploading reliably receives it and the connection stays usable; one declared
larger than that, or a chunked body that runs past the limit, is not read any
further and (on HTTP/1.1) the connection is closed with the response, which a
client still sending may see as a reset. The body is read
before the request is authenticated and before its target is resolved, for
every method, so this is the bound on what any client can make the server
hold in memory per request. The default is the 8 MB `Plug.Parsers` gives
every Plug application. `nil` lifts the limit, which is how PostgREST behaves;
do that only behind a proxy that enforces a limit of its own. It is not a
PostgREST key, so it has no `PGRST_*` variable, no config-file or in-database
spelling and no line in `--dump-config`: the standalone server takes it from
`BIER_SERVER_MAX_BODY_SIZE` (a number of bytes, `0` for no limit; anything
else is a boot error).

### Postgres connection & pool

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `hostname` | `string` | `"localhost"` | via `PGRST_DB_URI` (host component) |
| `port` | `pos_integer` | `5432` | via `PGRST_DB_URI` (port component) |
| `database` | `string` | `"bier"` | via `PGRST_DB_URI` (path component) |
| `username` | `string \| nil` | `nil` | via `PGRST_DB_URI` (userinfo) |
| `password` | `string \| nil` | `nil` | via `PGRST_DB_URI` (userinfo) |
| `ssl` | `boolean \| keyword` | `false` | via `PGRST_DB_URI` (`sslmode=require\|verify-ca\|verify-full` → `true`; the keyword form is library-only) |
| `pool_size` | `pos_integer` | `10` | `PGRST_DB_POOL` |
| `db_pool_max_idletime` | `pos_integer \| nil` | `nil` (defaults to `30` on the standalone binary) | `PGRST_DB_POOL_MAX_IDLETIME` (alias `db-pool-timeout` / `PGRST_DB_POOL_TIMEOUT`) |
| `db_prepared_statements` | `boolean` | `true` | `PGRST_DB_PREPARED_STATEMENTS` |
| `cancel_on_disconnect` | `boolean` | `true` | — (Bier-only; PostgREST cannot do this — postgrest#699) |

There is no `PGRST_DB_HOST`-style variable — the whole connection is set from
one `PGRST_DB_URI`, exactly as in PostgREST (see the `PGRST_DB_URI` section
below). `cancel_on_disconnect` cancels the in-flight query at the PostgreSQL
backend when the HTTP client disconnects mid-request (`Bier.Cancellation`;
emits `[:bier, :query, :cancelled]`); set it to `false` to let such queries
run to completion. `db_pool_max_idletime` maps onto DBConnection's
`:idle_interval`.
`nil` is the default for `Bier.start_link/1` and application env, and it
defers to the driver default; the standalone/CLI surface instead defaults this
key to `30` when it is not overridden.

**PostgreSQL has to be reachable at boot.** `Bier.start_link/1` loads the
schema cache before it returns, so with the database down, still starting, or
refusing the credentials, it fails: the instance supervisor does not start,
and neither — unless its supervisor is told to tolerate that — does the
application that lists `{Bier, …}` as a child. There is no background retry
and no "serve 503 until the database appears" mode; order the startup (or
rely on the orchestrator restarting the application) instead. The failure is
logged as `PGRST002` (see the [Observability guide](observability.md)), whose
message ends in PostgREST's "Retrying." even though Bier does not. The
standalone server fails the same way, with the reason on stderr and a
non-zero exit status. Only boot is fail-fast: a running instance survives a database
outage — requests fail while it lasts, the pool and the `LISTEN` connections
reconnect on their own, and `/ready` reports `503` in the meantime.

`ssl` decides whether, and how, Bier's database connections — the pool, the
`LISTEN` connections and the replication connection — use TLS:

* `false` (the default): plain TCP.
* `true`: TLS, verifying the server's certificate against the operating
  system's trust store **and** checking its host name. That is libpq's
  `verify-full` against public CAs; a server whose certificate comes from a
  private CA, or is self-signed, is refused.
* a keyword list: TLS with those Erlang `:ssl` client options, merged over
  certificate verification and the host-name check — but **not** over the
  operating system's trust store, which only `true` adds. So verification
  stays on unless the list turns it off, and a list has to say what to verify
  against: name a CA (`cacertfile:` / `cacerts:`) or set
  `verify: :verify_none`. This is how to trust a private CA, or to encrypt
  without verifying:

  ```elixir
  # verify against a private CA (the host name is still checked)
  {Bier, ssl: [cacertfile: "/etc/bier/db-ca.pem"], …}

  # encrypt only — libpq's `sslmode=require`
  {Bier, ssl: [verify: :verify_none], …}
  ```

The keyword form exists only for `Bier.start_link/1` and application env. The
standalone server has just `sslmode` to go on, and maps it to the boolean —
see [`PGRST_DB_URI`](#pgrst_db_uri) for what that leaves out.

Every pool and `LISTEN` connection sends three session parameters in its
startup packet, where they outrank a role's or a database's own defaults
(`ALTER ROLE … SET`): `timezone` is `UTC`; `search_path` is the
`db_extra_search_path` list (left out when that list is empty); and
`standard_conforming_strings` is `on`, because the string literals Bier
writes into SQL are only correct with it on. A connection pooler placed in
front of PostgreSQL has to let those three through.

`db_prepared_statements` caches the hot-path statements (the auth preamble,
reads, mutations, RPC) as named prepared statements on each pool connection,
skipping the parse step when a query shape repeats — the same behavior (and
default) as PostgREST's `db-prepared-statements`. Set it to `false` when
connecting through a transaction-mode pooler such as PgBouncer, which cannot
track session-scoped prepared statements.

The cache is bounded: each connection holds at most 512 prepared statements,
however many distinct statements it is asked to run. A statement's name is one
of 512 slots, chosen by a hash of its SQL, and two statements that land in the
same slot replace each other — which costs a re-parse, never a wrong result.
That matters because much of a statement's text comes from the request (an
alias, the size of an `in` list, a literal `limit` or `offset`), so without a
bound a client could make every connection, and its PostgreSQL backend,
accumulate statements for as long as the connection lived. The cost of the
bound is that a workload with far more than a few hundred statement shapes in
constant use — or one that pages deep with ever-changing `offset` values —
re-parses more often than it would with an unbounded cache.

### Schema & relation exposure

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `db_schemas` | `[string]` | `["public"]` | `PGRST_DB_SCHEMAS` (alias `db-schema` / `PGRST_DB_SCHEMA`) |
| `db_anon_role` | `string \| nil` | `nil` | `PGRST_DB_ANON_ROLE` |
| `db_extra_search_path` | `[string]` | `["public"]` | `PGRST_DB_EXTRA_SEARCH_PATH` |
| `db_max_rows` | `pos_integer \| nil` | `nil` | `PGRST_DB_MAX_ROWS` (alias `max-rows` / `PGRST_MAX_ROWS`) |
| `db_plan_enabled` | `boolean` | `false` | `PGRST_DB_PLAN_ENABLED` |
| `db_tx_end` | `:commit \| :rollback` | `:commit` | `PGRST_DB_TX_END` |
| `db_pre_request` | `string \| nil` | `nil` | `PGRST_DB_PRE_REQUEST` (alias `pre-request` / `PGRST_PRE_REQUEST`) |
| `db_profile_default` | `string \| nil` | `nil` | — (library-only) |
| `db_profile_schemas` | `[string] \| nil` | `nil` | — (library-only) |
| `db_schema_aliases` | `%{string => string}` | `%{}` | — (library-only) |
| `db_max_rows_by_schema` | `%{string => pos_integer}` | `%{}` | — (library-only) |
| `db_safe_update_tables` | `[string]` | `[]` | — (library-only) |

`db_schemas` is ordered and must be non-empty with no blank entry; the first
entry is the default schema for requests without an
`Accept-Profile`/`Content-Profile` header. `db_tx_end` accepts
PostgREST's `PGRST_DB_TX_END` values `commit`, `commit-allow-override`,
`rollback`, and `rollback-allow-override` on the standalone surface — the
`-allow-override` variants collapse onto their base mode (`:commit` /
`:rollback`) since Bier does not yet support the per-request `Prefer`
override. `db_profile_default`, `db_profile_schemas`, `db_schema_aliases`,
`db_max_rows_by_schema`, and `db_safe_update_tables` are Bier-only knobs for
multi-schema profile routing, per-schema row caps, and safe-update emulation —
they have no `PGRST_*` counterpart and cannot be set from the standalone
binary.

`db_max_rows` caps the rows of a read at every level: the top-level resource
and each embedded resource, however deeply nested (PostgREST's `db-max-rows`).
It does not bound the representation a write returns, at any level.

`db_extra_search_path` is applied in two places. Every pooled connection
starts with `search_path` set to the configured extras, so schemas listed here
resolve unqualified even on instances with no auth configured. When auth *is*
configured, the request transaction replaces it with the request's own schema
followed by the extras — PostgREST's `iSchema : db-extra-search-path`. An
instance with no auth serving a non-default `Accept-Profile` therefore keeps
just the extras on the path; Bier fully qualifies every identifier it
generates, so this only affects unqualified references inside your own function
and view bodies.

> Note: there is no `db_auth_schemas` option. Authentication (JWT
> verification / role resolution) applies uniformly to every schema listed in
> `db_schemas` when `jwt_secret` is configured — schemas are not individually
> opted in or out of auth.

### Request & response semantics

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `client_error_verbosity` | `"verbose" \| "minimal"` | `"verbose"` | `PGRST_CLIENT_ERROR_VERBOSITY` |
| `url_use_legacy_target_names` | `boolean` | `true` | `PGRST_URL_USE_LEGACY_TARGET_NAMES` |
| `db_aggregates_enabled` | `boolean` | `false` | `PGRST_DB_AGGREGATES_ENABLED` |

`client_error_verbosity` selects the
shape of the error envelope: `verbose` emits `{code, message, details, hint}`
(all four keys always present), `minimal` emits `{code, message}` only — the
`details` and `hint` members are *omitted*, not nulled. It applies to every
error the request pipeline renders, database errors included, and to the 416
range body the read path builds inline; status, `Content-Type` and
`Proxy-Status` are unaffected.

`url_use_legacy_target_names` decides how a filter/order/limit prefix
resolves against an *aliased* embed. Left at `true` (the PostgREST default),
`select=the_beers:beers(...)&beers.order=…` still resolves and the response
carries a deprecation `Warning: 299 …` header naming the replacement; set it
to `false` and the alias becomes the only accepted spelling, with the
relation name answered by 400 `PGRST108`. See
[Resource embedding](api.md#resource-embedding).

`db_aggregates_enabled` gates the aggregate functions (`count`, `sum`, `avg`,
`min`, `max`) in a request's `select`. It is **off by default**, as upstream
has it: with it off, any aggregate — including one nested in an embed or a
spread — is answered 400 `PGRST123`, because an unprivileged caller can
otherwise turn one request into an arbitrarily expensive scan. Turn it on to
serve them. Like every other key on upstream's `dbSettingsNames` list, it is
settable from the in-database config source as well. See
[Aggregates](api.md#aggregates).

### Realtime events (SSE)

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `events_channels` | `[string]` | `[]` | — (Bier-only; PostgREST has no equivalent) |
| `events_path` | `string` | `"events"` | — (Bier-only) |
| `events_heartbeat_interval` | `pos_integer` | `15_000` | — (Bier-only) |
| `events_publication` | `string \| nil` | `nil` | — (Bier-only) |
| `events_buffer_size` | `pos_integer` | `1024` | — (Bier-only) |
| `events_max_tx_events` | `pos_integer` | `10_000` | — (Bier-only) |

The SSE endpoint is off until `events_channels` lists at least one channel
or `events_publication` names an operator-created publication. The latter
turns the endpoint into a WAL change feed as well as a NOTIFY bridge:
`events_publication` names the publication to stream, `events_buffer_size`
bounds the per-table `Last-Event-ID` resume window, and
`events_max_tx_events` caps how many events a single transaction may
contribute before it is dropped and an explicit reset is announced (a fixed,
non-configurable 64 MiB cap on a transaction's decoded column values applies
alongside it). The two interact: a resume cannot reach back across a
transaction that put more than `events_buffer_size` events on one table, and
a subscriber is disconnected as too far behind once more than
`events_max_tx_events` + 1,000 messages are waiting for it. See the
[Realtime events guide](realtime_events.md#limits).

### Schema-cache reload options

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `db_channel` | `string` | `"pgrst"` | `PGRST_DB_CHANNEL` |
| `db_channel_enabled` | `boolean` | `true` | `PGRST_DB_CHANNEL_ENABLED` |

See [Schema-cache reload](#schema-cache-reload) below.

### JWT / authentication

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `jwt_secret` | `string \| nil` | `nil` | `PGRST_JWT_SECRET` |
| `jwt_aud` | `string \| nil` | `nil` | `PGRST_JWT_AUD` |
| `jwt_secret_is_base64` | `boolean` | `false` | `PGRST_JWT_SECRET_IS_BASE64` (alias `secret-is-base64` / `PGRST_SECRET_IS_BASE64`) |
| `jwt_role_claim_key` | `string` | `"$.role"` | `PGRST_JWT_ROLE_CLAIM_KEY` (alias `role-claim-key` / `PGRST_ROLE_CLAIM_KEY`) |
| `jwt_cache_max_entries` | `integer` | `1000` | `PGRST_JWT_CACHE_MAX_ENTRIES` |

> #### With neither `jwt_secret` nor `db_anon_role`, there is no authentication {: .warning}
>
> Both default to `nil`, and an instance left that way applies no auth
> context at all (`Bier.Auth.applicable?/1`): every request runs as the role
> the pool connected with, with that role's full privileges; an
> `Authorization` header is ignored — not verified, not rejected;
> `db_pre_request` never runs, since it runs inside the auth context; and no
> `request.*` setting is populated; and a relation `GET` is a single
> autocommitted statement rather than a read-only transaction, so a function
> the read calls (a volatile computed column, say) is free to write. The
> listener meanwhile binds every IPv4
> interface by default (`server_host`). This is a supported mode — a trusted
> network, or a connecting role that is itself the whole policy — but it is
> also exactly what a forgotten setting looks like, so Bier logs a warning
> when an instance boots in it. Setting either option switches the auth
> context on for every exposed schema: with `db_anon_role`, requests without
> a token run as that role; with `jwt_secret`, a token's role claim selects
> the role, and without `db_anon_role` a request that carries no token is
> answered `401`.

Bier verifies both symmetric and asymmetric JWTs through `:jose`
(`Bier.JWT`): HS256/384/512 (HMAC) as well as RS256/384/512, ES256/384/512,
PS256/384/512, and EdDSA. What a token is verified against is decided by the
shape of `jwt_secret`, not by the token's own `alg` header:

* a **JWK Set** (a JSON object with a `keys` list) contributes every key it
  lists, and a token is accepted when any one of them verifies it — so a set
  can hold the old and the new key during a rotation, or an identity
  provider's whole published document;
* a single **JWK** (a JSON object with `kty`) is one key;
* any other value is the text of an HMAC secret.

Each key verifies only the algorithms of its own type: a `kty: "oct"` key
HS256/384/512, an `RSA` key RS\*/PS\*, an `EC` key ES\*, an `OKP` key EdDSA.
This keeps a public JWK from ever being usable as an HMAC key (rejecting
alg-confusion attempts), also inside a set that holds an `oct` key, and
`alg: none` is rejected outright. An entry of a set that is not a usable key
is skipped; a set with no usable key verifies nothing. The keys are built
once, when the configuration is validated (`Bier.JWT.Keys`).

An `oct` key is held to the minimum a text secret is: its key (`k`, decoded)
must be at least 32 bytes, on its own or in a set. Boot refuses a shorter
one — `"k": ""` from a template whose variable was never set is a key anyone
can sign with.

A **PEM**-encoded key (`-----BEGIN PUBLIC KEY-----` …) is not accepted: it is
neither JSON form, so it would be read as an HMAC secret and tokens signed
with the public key's own text would verify. Boot refuses it, with or without
its armor (the DER as base64 in either alphabet, or as the bytes
`jwt_secret_is_base64` decodes to); convert the key to a JWK and configure
that instead.

`jwt_role_claim_key` is an [RFC 9535][] JSON Path into the decoded claims,
e.g. `$.role` (default), `$["https://example.com/roles"][0]`, or
`$.roles[?search(@, "^app_")]`. Every expression starts with the root
identifier `$`.

The syntax PostgREST used before v16 — a leading dot instead of `$`, as in
`.role`, `."https://example.com/roles"[0]` or `.roles[?(@ ^== "app_")]` — is
still accepted, as upstream does since v16.2, but it is **deprecated**: a
value the RFC 9535 parser rejects is retried with the old grammar (keys,
quoted keys, indexes, and one trailing `==`/`!=`/`^==`/`==^`/`*==` string
filter), the role is its first match, and boot logs a deprecation `WARNING`
(also written to stderr by `--dump-config`). A value neither grammar accepts
aborts startup.

Bier implements the subset those values need — root, dotted and bracketed name
selectors, integer indexes (negative ones counting from the end), and a single
comparison or `search()` filter. Descendant segments (`..`), wildcards,
slices, comma-separated selectors and the `&&`/`||`/`!` combinators are
rejected (`Bier.JWT.RoleClaim`).

`jwt_cache_max_entries` caps the per-instance cache of JWT verification
results; `0` or less disables it. Signature verification and claims decoding
are cached, while `exp`/`nbf`/`aud` validation still runs on every request,
so a cached token still expires on time.

See [Validators](#validators) for the constraints on all five.

### CORS, tracing & logging

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `server_cors_allowed_origins` | `string \| nil` | `nil` | `PGRST_SERVER_CORS_ALLOWED_ORIGINS` |
| `server_timing_enabled` | `boolean` | `false` | `PGRST_SERVER_TIMING_ENABLED` |
| `server_trace_header` | `string \| nil` | `nil` | `PGRST_SERVER_TRACE_HEADER` |
| `log_level` | `:crit \| :error \| :warn \| :info \| :debug` | `:error` | `PGRST_LOG_LEVEL` |
| `log_query` | `boolean` | `false` | `PGRST_LOG_QUERY` |

`server_cors_allowed_origins` is a comma-separated allow-list. See the
[Observability guide](observability.md) for what `server_timing_enabled` and
`server_trace_header` actually add to a response. `log_query` logs the SQL
executed for each request, gated by the same `log_level` status filter as the
access log.

### OpenAPI

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `openapi_mode` | `"follow-privileges" \| "ignore-privileges" \| "disabled"` | `"follow-privileges"` | `PGRST_OPENAPI_MODE` |
| `db_root_spec` | `string \| nil` | `nil` | `PGRST_DB_ROOT_SPEC` (alias `root-spec` / `PGRST_ROOT_SPEC`) |
| `openapi_server_proxy_uri` | `string \| nil` | `nil` | `PGRST_OPENAPI_SERVER_PROXY_URI` |
| `openapi_security_active` | `boolean` | `false` | `PGRST_OPENAPI_SECURITY_ACTIVE` |
| `openapi_version` | `"2.0" \| "3.0"` | `"2.0"` | — (Bier-only) |

`openapi_mode: "disabled"` makes the root endpoint return `404 PGRST126`
instead of a generated document. `db_root_spec` names a DB function whose
result replaces the generated document entirely. `openapi_version: "3.0"`
serves an OpenAPI 3.0.3 translation of the same content — a Bier extension,
since PostgREST has no OpenAPI 3.x emitter (postgrest#932).

### App settings (custom GUCs)

| Option | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `app_settings` | `%{string => string}` | `%{}` | `PGRST_APP_SETTINGS_<NAME>` (one variable per setting) |

Each entry becomes `app.settings.<name>`, a transaction-local GUC set on
every request that runs with the auth context; SQL reads it via
`current_setting('app.settings.<name>')`. On the standalone surface, an
env var `PGRST_APP_SETTINGS_ANTHEM='...'` sets `app.settings.anthem`, and a
config-file line `app.settings.anthem = "..."` sets the same key — the env
var wins on a name collision. Via `start_link/1` opts or app env, pass a
plain map:

```elixir
config :bier, app_settings: %{"anthem" => "Rocky Top"}
```

### Standalone-only keys

Two more `PGRST_*` keys exist on the standalone surface without a
`Bier.schema/0` option behind them, because they govern how configuration is
*resolved* rather than how the server behaves:

| Key | Type | Default | `PGRST_*` var |
| --- | --- | --- | --- |
| `db-config` | `boolean` | `true` | `PGRST_DB_CONFIG` |
| `db-pool` | `pos_integer` | `10` | `PGRST_DB_POOL` (feeds `pool_size`) |

`db-config` is the in-database configuration gate — see
[In-database configuration](#in-database-configuration).

### Accepted but inert

Three PostgREST keys are parsed, type-checked and echoed by `--dump-config`,
but have **no effect** on the running server, because the behavior behind them
is not implemented:

* `server-reuseport` — Bier does not set `SO_REUSEPORT` on the listener.
* `admin-server-unix-socket`, `admin-server-unix-socket-mode` — the admin
  listener is TCP-only (`admin-server-port`).

They are accepted so that a PostgREST config file or environment can be
pointed at Bier unedited. A key that is *not* in this page's tables is
ignored, as it is by PostgREST: it neither fails the boot nor appears in
`--dump-config`, so a misspelled key is silently without effect — check the
dump when a setting does not seem to apply.

## `PGRST_DB_URI`

`PGRST_DB_URI` is the only way to set the database connection from the
standalone/CLI surface — there is no per-field `PGRST_DB_HOST` etc. Bier
accepts both libpq forms PostgREST does:

* a **URI**: `postgresql://user:pass@host:5432/dbname?sslmode=require`
  (`postgres://` is also accepted);
* a **keyword/value conninfo string**: `host=... port=... dbname=... user=... password=... sslmode=...`
  (whitespace-separated `key=value` pairs; single-quoted values have their
  quotes stripped — libpq's full quoting/escaping is not modeled).

Whatever the value leaves out is filled the way libpq fills it, since that is
what PostgREST connects through: first from the `PGHOST`, `PGPORT`,
`PGDATABASE`, `PGUSER` and `PGPASSWORD` environment variables, then
`localhost` and `5432` for the host and port (or the `:bier` application
environment's `hostname` / `port`, when set), and the user name for a missing
database name. One difference from libpq: a `PGHOST` that names a Unix-socket
directory is ignored, since Bier has no option for one. The default, `postgresql://` (an empty URI), carries no fields,
so with it the whole connection comes from those variables; only when no
database name and no user name can be found does Bier's own `database`
default (`bier`) apply. The same resolution is used for the connection that
reads the [in-database configuration](#in-database-configuration) at boot and
for the pool that serves the API, so the two always reach the same database.

Of the URI's query parameters, only `sslmode` maps onto anything Bier exposes:
`require`, `verify-ca`, and `verify-full` all set `ssl: true` (Bier does not
separately model libpq's certificate-verification depth); `disable`,
`allow`, and `prefer` leave `ssl` at its default (`false`) — Postgrex offers
no non-retrying "opportunistic TLS" mode to express `allow`/`prefer`
precisely. A password embedded in the URI (`p%40ss`) is percent-decoded
before use, since `@`/`:` inside a raw password would otherwise be read as
URI delimiters.

> #### TLS on the standalone server is verify-full or nothing {: .warning}
>
> `ssl: true` is stricter than two of the three modes that select it. It
> verifies the server's certificate against the operating system's trust
> store and checks the host name, which is what libpq does for `verify-full`
> with a public CA — but libpq's `require` does not, by default, verify the
> certificate at all, and `verify-ca` does not check the host name. So
> `sslmode=require` against a
> server with a self-signed or private-CA certificate connects with libpq and
> PostgREST, and is **refused** by Bier. It fails closed: the connection is
> never made unverified. `sslrootcert`, `sslcert` and `sslkey` are not read.
> A deployment that needs a private CA, a client certificate or encryption
> without verification has to embed Bier and pass `ssl:` a keyword list (see
> [Postgres connection & pool](#postgres-connection-pool)); there is no
> `PGRST_*` spelling for it.

```sh
PGRST_DB_URI="postgresql://authenticator:secret@localhost:5432/brewery_dev?sslmode=require"
```

## Standalone boot

Bier is primarily a library embedded via `Bier.start_link/1`, but it can also
run as a **standalone server** — no host application, configured entirely
from `PGRST_*` — for parity testing against a real PostgREST deployment or
for simple drop-in use.

### `BIER_STANDALONE`

`Bier.Application.start/2` (the OTP `mod:` callback) always starts
`Bier.Registry`. It additionally boots one `Bier` instance from the process
environment when `BIER_STANDALONE` is `"1"` or `"true"`:

```sh
BIER_STANDALONE=1 \
PGRST_DB_URI="postgresql://authenticator:secret@localhost:5432/brewery_dev" \
PGRST_DB_SCHEMAS="api" \
PGRST_DB_ANON_ROLE="web_anon" \
_build/prod/rel/bier/bin/bier start
```

Without `BIER_STANDALONE` (the default), `Bier.Application` starts only the
registry, so embedding Bier in a host app via `start_link/1` is unaffected.
A fatal config problem (e.g. a JWT secret shorter than 32 bytes) is printed
to stderr and the VM halts — the standalone boot path runs every value
through `Bier.CLI.Config.validated_start_opts/1`, which is `Bier.Config`'s
full boot-time schema, not the looser rules `--dump-config` tolerates.

### Release

```sh
MIX_ENV=prod mix release
```

builds a self-contained release named `bier` (`_build/prod/rel/bier`,
`releases.bier` in `mix.exs`, `include_executables_for: [:unix]`). Its
`bin/bier start` boots the OTP application; combined with
`BIER_STANDALONE=1` this is the invocation shown above.

### Docker

The repository's `Dockerfile` is a multi-stage build (compile stage on
`hexpm/elixir`, runtime stage on `debian:bookworm-slim`) that produces the
same release and bakes in `ENV BIER_STANDALONE=1` and
`ENV PGRST_SERVER_PORT=3000`, with `ENTRYPOINT ["/app/bin/bier"]` /
`CMD ["start"]`:

```sh
docker build -t bier .

docker run --rm -p 3000:3000 \
  -e PGRST_DB_URI="postgresql://authenticator:secret@db:5432/brewery_dev" \
  -e PGRST_DB_SCHEMAS="api" \
  -e PGRST_DB_ANON_ROLE="web_anon" \
  bier
```

### The `bier` CLI (escript)

`mix escript.build` (via `escript: [main_module: Bier.CLI]` in `mix.exs`)
produces a `./bier` executable — the same `Bier.CLI` core the release's
`bin/bier` and the conformance suite's `kind: cli` cases drive. Its argv
grammar: an optional positional `CONFIG_FILE` path (any argument not
starting with `-`) plus these flags:

| Flag | Effect |
| --- | --- |
| `--dump-config` | Resolve config (flags/env/file/default) and print it as `key = value` lines, sorted, without starting a server |
| `-e`, `--example` | Print an example config file — every implemented key at its default, loadable as-is |
| `-v`, `--version` | Print `bier <version>` |
| `-h`, `--help` | Print usage |
| (none) | Boot: validate and start one `Bier` instance, then block |

`--version`/`--help`/`--example` answer before any config is even read, so a
broken `PGRST_*` value or missing config file never masks them.
`--dump-config` uses the parse layer's more permissive rules (it must be able
to echo whatever was parsed, even a value the boot schema would reject); the
default boot action instead runs `Bier.CLI.Config.validated_start_opts/1`, so
a value `--dump-config` prints happily (e.g. `db-max-rows = 0`) can still be
a fatal boot error.

```sh
PGRST_DB_SCHEMAS=api PGRST_DB_ANON_ROLE=web_anon ./bier --dump-config
./bier --example > bier.conf
./bier bier.conf --dump-config
./bier --help
```

#### Config file format

`Bier.CLI.ConfigFile` parses the PostgREST-compatible subset: one
`key = value` line per setting (kebab-case keys, matching the `PGRST_*`
spellings with `PGRST_` stripped and underscores turned to dashes), `#`
comments (a whole line, or trailing a value), blank lines ignored,
double-quoted strings with `\"` escapes, and bare `true`/`false`/integers
parsed as such — anything else is kept as text.

```text
## brewery.conf
db-uri = "postgresql://authenticator:secret@localhost:5432/brewery_dev"
db-schemas = "api"
db-anon-role = "web_anon"
server-port = 3000
app.settings.anthem = "Rocky Top"
```

Supported `PGRST_*` keys mirror the [Option reference](#option-reference)
tables above (plus their deprecated aliases and the three
[accepted-but-inert](#accepted-but-inert) keys); anything else is ignored.

## Validators

Beyond per-field type checking (`Bier.schema/0`'s NimbleOptions types),
`Bier.Config.new/2` and `Bier.CLI.Config.load/3` share most cross-field/semantic
validators. They are not identical: `db_channel`, the three `events_*` rules,
the `db_schemas` non-emptiness rule, the `jwt_secret` PEM and `oct` key
length rules and the port range rule run only on the library boot path, so the CLI reports those at
`start_link/1` rather than at config load — which is what keeps
`--dump-config` printing whatever it parsed.

| Validator | Rule | Rejected with |
| --- | --- | --- |
| `jwt_secret` | A configured secret must be **≥ 32 bytes** (`byte_size/1` — octets, not characters) | `"The JWT secret must be at least 32 characters long."` |
| `jwt_secret` | Must not be a PEM-encoded key: a value with a line that opens a PEM block (`-----BEGIN <LABEL>-----`), or a DER public key or certificate, as bytes or as base64 in either alphabet. Checked again after `jwt_secret_is_base64` decoding | `"The JWT secret is a PEM-encoded key, which is not supported: …"` |
| `jwt_secret` | An `"oct"` JWK, on its own or in a JWK Set, must hold a key (`k`) of **≥ 32 bytes**. Checked after `jwt_secret_is_base64` decoding | `"The JWT secret holds an \"oct\" JWK whose key (\"k\") is shorter than 32 bytes. …"` |
| `jwt_aud` | Any string is accepted, unless it contains `:`, in which case it must parse as an absolute URI (a scheme is required; a host is not) | `"jwt-aud should be a string or a valid URI"` |
| `jwt_secret_is_base64` | When `true`, `jwt_secret` must decode as base64 after URL-safe normalization (`-`→`+`, `_`→`/`, `.`→`=`, whitespace stripped) | `"the jwt-secret is not valid base64"` |
| `jwt_role_claim_key` | Must parse as an RFC 9535 JSON Path in the supported subset — rooted at `$`, dotted/bracketed name selectors, `[n]` indices, one comparison or `search()` filter — or, failing that, as the deprecated pre-v16 leading-dot syntax (accepted with a boot warning) | `"failed to parse role-claim-key value (<input>)"` |
| `db_schemas` | Must be non-empty; no entry may be `pg_catalog` or `information_schema` | `"db-schemas cannot be empty"` / `"db-schemas does not allow schema: '<name>'"` |
| `server_unix_socket_mode` | The longest leading run of octal digits (Haskell `readOct` semantics — so `"599"` reads as `5`, `"800"` has no octal prefix at all) must fall within `0o600`..`0o777`; checked at boot even with no socket configured | `"...needs to be between 600 and 777"` or `"...not an octal"` |
| `openapi_server_proxy_uri` | Must be an absolute `http`/`https` URI with a non-empty host | `"Malformed proxy uri, a correct example: https://example.com:8443/basePath"` |
| `admin_server_port` | When set, must differ from `router[:port]` (`server-port`) | `"admin-server-port cannot be the same as server-port"` |
| `router[:port]`, `admin_server_port` | Must be a TCP port, 1 to 65535 | `"server-port must be between 1 and 65535, got: <n>"` / `"admin-server-port must be …"` |
| `router` | With `scheme: :https`, both `keyfile` and `certfile` must be given, as absolute paths | `"router scheme :https needs both router[:keyfile] and router[:certfile] …"` / `"router[:keyfile] must be an absolute path, got: …"` |
| `db_channel` | Non-empty, ≤ 63 bytes (the Postgres identifier limit), no null byte | `"db-channel cannot be empty"` / `"...cannot exceed 63 bytes"` / `"...cannot contain null bytes"` |
| `events_channels` | Each entry non-empty, ≤ 63 bytes, no null byte, no double quote, no line break, and not claiming the reserved `bier:` prefix | `"events-channels entries cannot be empty"` / `"...cannot exceed 63 bytes"` / `"...cannot contain null bytes"` / `"...cannot contain double quotes"` / `"...cannot contain line breaks"` / `"events-channels entries cannot start with the reserved \"bier:\" prefix"` |
| `events_publication` | Non-empty identifier, ≤ 63 bytes, no quotes, backslashes, commas, or null bytes | `"events-publication cannot be empty"` / `"...cannot exceed 63 bytes"` / `"events-publication cannot contain quotes, backslashes, commas, or null bytes"` |
| `events_path` | Non-empty, and a single path segment (no `/`) | `"events-path cannot be empty"` / `"events-path must be a single path segment (no '/')"` |

Every rule above except `db_channel`, the `events_*` rules, the
`db_schemas` non-emptiness/blank-entry rules, the `jwt_secret` PEM and `oct`
key length rules, the `router` TLS rule and the port range rule reproduces
PostgREST's own validation (PostgREST reads a PEM text as an HMAC secret
without comment, holds only a text secret to the 32-byte minimum, does not
terminate TLS, and leaves an out-of-range port to fail at bind time). `db_channel`'s length/null-byte rule is Bier-only — PostgREST does not validate this key itself; Bier
validates it at boot because `Postgrex.Notifications.listen/3` would
otherwise raise the same violation at connect time, turning a configuration
mistake into a crash loop instead of a clean startup failure.

## Schema-cache reload

Bier introspects the database once, at boot, and serves every request from
that in-memory snapshot (`Bier.SchemaCache`, held in `:persistent_term`).
Two options and one function govern keeping it current after a DDL change:

* `db_channel` (default `"pgrst"`) — the Postgres `NOTIFY`/`LISTEN` channel
  name;
* `db_channel_enabled` (default `true`) — whether the instance opens a
  dedicated `Bier.SchemaCacheListener` connection that `LISTEN`s on that
  channel and reloads on notification. Disabling it saves one DB connection
  per instance.

```sql
NOTIFY pgrst, 'reload schema';
```

reloads the cache without restarting the instance — the same trigger
PostgREST answers via `NOTIFY`/`SIGUSR1`. Programmatically, from Elixir:

```elixir
Bier.reload_schema_cache(MyApp.Bier)
```

does the same thing on demand and works regardless of `db_channel_enabled`.
A failed reload (introspection error) leaves the previous snapshot serving —
the swap only happens after a fully successful load. A `'reload config'`
payload is accepted and logged but is a no-op: Bier's configuration is
supplied by the host application (or by `PGRST_*` on the standalone surface),
not reloadable from inside Postgres.

To reload automatically on every DDL change, install PostgREST's event
trigger against whichever channel `db_channel` names:

```sql
CREATE OR REPLACE FUNCTION public.pgrst_watch() RETURNS event_trigger
  LANGUAGE plpgsql
  AS $$
BEGIN
  NOTIFY pgrst, 'reload schema';
END;
$$;

CREATE EVENT TRIGGER pgrst_watch
  ON ddl_command_end
  EXECUTE PROCEDURE public.pgrst_watch();
```
