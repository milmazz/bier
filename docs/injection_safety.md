# Injection safety

How user-controlled input reaches SQL. Every request produces a single
parameterized statement, and every user *value* travels as a bound
parameter. This page consolidates the binding strategy that is otherwise
commented at each site (`Bier.QueryExecutor.bind/3`, `Bier.Rpc`'s
`call_arg/2`, and the SQL builders in `Bier.Mutation`), so security
reviewers can audit the model in one place.

## The rule

A user value is rendered in exactly one of two ways:

| Rendering | When | Where |
| --- | --- | --- |
| Bound parameter `$n` | The value's type is unconstrained (`nil`/`:text`): text comparisons, `like`/`ilike`, regex matches, full-text query strings, raw RPC bodies, whole mutation payloads | `QueryExecutor.bind/3` (first clause), `Rpc` variadic/octet args, `Mutation` payload binding |
| Text-pinned cast parameter `($n::text)::<type>` | The value must coerce to a Postgres type (ranges, arrays, numeric/typed comparisons, quantifier arrays, RPC scalar arguments) | `QueryExecutor.bind/3` (second clause), `Rpc`'s `call_arg/2` scalar clause |

Nothing of a request's *values* is ever interpolated into the SQL text.
`limit`/`offset` are integers produced by the query parser; JSON-path array
indices are interpolated only after matching `^-?\d+$`
(`pg_literal_or_index/1`); the full-text-search language modifier is the one
small-vocabulary exception, rendered as an escaped `'<lang>'::regconfig`
literal through `pg_literal/1`.

## Why the cast is in the SQL text

PostgreSQL coerces text into ranges, arrays, and other structured types via
its I/O-conversion casts, which require an *explicit* cast: `col && $1` with
a text parameter fails where `col && ($1::text)::int4range` succeeds. The
inner `::text` pins the parameter's inferred type to `text` (a bare
`$n::<type>` would make the server type the parameter itself, forcing the
driver to binary-encode the raw string as that type), and the outer cast
runs the same input-conversion code — accepting the same values and raising
the same errors — as an unknown `'<v>'::<type>` literal. The contexts that
need this:

* **Ranges and arrays** — the structural operators (`cs`, `cd`, `ov`, `sl`,
  `sr`, `nxr`, `nxl`, `adj`) cast the value to the introspected column type.
* **Typed comparisons** — `eq`/`gt`/… against a non-text column,
  `isdistinct`, and the `any`/`all` quantifier forms, which cast to
  `<coltype>[]`.
* **RPC arguments** — a function call argument must coerce to the declared
  argument type.

Binding instead of inlining also keeps the SQL text identical across
requests that differ only in their values, which is what makes
`db_prepared_statements` (and PostgreSQL's own plan cache) effective, and it
mirrors what PostgREST executes.

Only the cast after the parameter is templated — see below.

## Request casts

`select=col::type` is the one place a request names a type, and the type is
the one piece of a `select` that reaches the statement as text rather than as
a quoted identifier or a bound parameter. `QueryExecutor.apply_cast/2` is the
single funnel for it — a column's cast, an embedded column's, an aggregate's
operand and an aggregate's result — and it does two things, each of which is
needed:

**It validates the type against a charset with no quote in it:**

```elixir
~r/\A[A-Za-z_](?:[A-Za-z0-9_ \[\].]|\(\d+(?:,\d+)*\))*\z/
```

A type name that starts with a letter or underscore and continues with
letters, digits, `_`, spaces, `.` (a schema-qualified type), `[`/`]` (an
array) and digit-list modifiers. Anything else throws
`{:bad_request, :bad_cast}` (HTTP 400). There is no `'`, `;`, `-` or `/`, so
a cast cannot open a string, end the statement or start a comment — and there
is no `"`. That one matters most: a single unbalanced double quote flips the
quoting of everything after it in the statement, and the next quoted
identifier is an alias, which a quoted field name lets a request fill with
arbitrary text. That text would then sit *outside* quotes, as SQL. A type
whose name needs quoting cannot be named in a request cast.

Parentheses are admitted in exactly one shape: a **fully-formed digit list**,
`\(\d+(?:,\d+)*\)`. That is PostgreSQL's own type-modifier syntax, and it is
what lets `select=abv::numeric(4,2)` through (see the
[API reference](guides/api.md#horizontal-filtering)). Because the group's
contents are digits and commas, it cannot hold an expression —
`int4(version())` fails the match — and a parenthesis can never be left
unbalanced.

**It renders the cast as `CAST(<expr> AS <type>)`, never as `<expr>::<type>`.**
The charset alone is not enough: SQL keywords are letters and spaces, so
`text from pg_roles union all select null` passes it. As a `::` suffix that
text simply continues the statement. Inside `CAST( … AS … )` PostgreSQL's
grammar accepts a type name and nothing else, and the closing parenthesis is
Bier's — the request cannot supply one — so whatever follows the type name
is a syntax error (`42601`, HTTP 400) instead of more SQL. This is upstream's
`pgFmtApplyCast` shape.

Until v0.4.0 the request cast went through `quote_type/1` below and was
rendered as an open `::` suffix, which is the hole both rules close;
`Bier.CastInjectionTest` holds the payloads.

## Catalog types

A cast whose type comes from the catalog rather than from the request is
rendered as a `::type` suffix through `QueryExecutor.quote_type/1`:

```elixir
~r/\A(?:"(?:[^"]|"")*"|[A-Za-z0-9_ \[\].]|\(\d+(?:,\d+)*\))+\z/u
```

A quoted name is taken whole, whatever stands between its quotes (`""` being
a quote): `format_type` quotes every name that is not plain lower-case ASCII,
and a quoted identifier cannot end before its closing quote. Outside quotes
only the plain characters and a digit-list modifier pass.

That is the introspected column type reaching `bind/3` (`format_type` output:
`"my schema".mytype[]`, `timestamp without time zone`), where a quoted
name is legitimate and the text is PostgreSQL's own. The type is cast without
its modifier: `bind/3` passes it through `unmodified_type/1` first, so
`character varying(3)` reaches the cast as `character varying` and a value too
long for the column is refused by the column rather than cut by the cast.
`Mutation`'s `type_cast/1` does the same for a write's target columns, and
`Rpc`'s `call_arg/2` interpolates argument types verbatim from `pg_proc` in
every clause but one: query-string and form arguments, and a whole body bound
to a single unnamed parameter (octet-stream, `text/plain`, `text/xml`, JSON).
The exception is an argument read from a key of a JSON body, whose type goes
through `quote_type/1`.
None of the three ever sees a request's text — and none may: these charsets
admit `"`, and the suffix is open-ended. (A call returning `SETOF` a relation
renders its arguments in `call_arg/2` like every other call, and hands them to
`QueryExecutor.build_function/7` as `{:prebuilt, sql, params}` —
`prebuilt_args/1` in `Rpc`, `build_function_args/2` in `QueryExecutor`.)

## Site-by-site

**`QueryExecutor.bind/3`** — the single funnel for read-path filter values.
`nil`/`:text` types bind `$n`; everything else binds `($n::text)::<type>`.
`bind_filter_value/3` picks the type from the introspected column (or the
JSON-path arrow: `->>` is `:text`, `->` is `jsonb`), and `in` lists bind
each element individually. Domain columns with a `text` data representation
bind `$n` and parse it through the domain's cast function. A call returning
`SETOF <relation>` with `Prefer: count=exact` or `count=estimated` wraps its
projection in the CTE `_bier_cols`, a fixed name, with the same bound
parameters in the same order.

**`QueryExecutor` read statement** (`paged_statement/4`) — a relation read's
statement, and a relation media handler's aggregate (`Bier.CustomMedia`), end
in the `response_headers` / `response_status` columns
(`QueryExecutor.response_guc_columns/0`), which are fixed text with no request
input.

**`Rpc`, `call_arg/2`** — every argument value is a bound parameter. A JSON
body is bound once, as `$1`, the text the client sent, and each argument taken
from it is the scalar subquery
`(SELECT "name" FROM json_to_record(($1::text)::json) AS _("name" <argtype>))`
(for an array body, `json_to_record((($1::text)::json) -> 0)`, its first
element), with the name through `QueryExecutor.quote_ident/1` and the type
through `QueryExecutor.quote_type/1`; a `VARIADIC` parameter gets `VARIADIC `
in front. From a query string or a form body, a named scalar binds
`($n::text)::<argtype>` so Postgres coerces the raw string server-side, and a
variadic one binds its values as `($n::text[])::<argtype>`; a raw
octet-stream body binds `$n::<argtype>` (the driver sends the bytes as they
are). Argument names are rendered with `"name" => …` keyword-call syntax
through `QueryExecutor.quote_ident/1`, and the types come from `pg_proc`.

**`Bier.Mutation`** (`insert_sql`/`upsert_sql`/`body_source`/`set_clause`/
`where_clause`) — payload *values* never appear in the SQL text at all. An
INSERT, an upsert, a PUT and an UPDATE bind the body once, as `$1`, the text
the client sent (a CSV or form body: its rows encoded once as JSON), cast as
`($1::text)::json` — or `($1::text)::jsonb` under `missing=default` — and read
by `json_to_record`/`json_to_recordset` (`jsonb_to_record(set)` under
`missing=default`) with a column definition list `AS _("<col>" <type>, …)`
whose names go through `quote_ident/1` and whose types go through
`type_cast/1` (a column with a write-representation cast is read as `json`
and passed to that cast function). The only catalog text interpolated is the
column DEFAULT used by `missing=default`, merged in through
`jsonb_build_object('<col>', <default>, …)` with its key through
`pg_literal/1` — taken from `pg_catalog`, not the request. For an identity
column that text is `nextval('<sequence>')`, built in the catalog query by
`format('%L')` over the sequence's `regclass`. A PUT's conditions
are the URL's key filters, rendered against `pgrst_body` by
`where_clause/4`, which reuses `QueryExecutor.render_node/2`, so they and every
other mutation filter follow the read-path rules above. An UPDATE's
`set_clause/4` only copies each column out of that source
(`"<col>" = pgrst_body."<col>"`).

## Where `pg_literal/1` remains

`QueryExecutor.pg_literal/1` (single quotes, embedded `'` doubled — a
complete escape under `standard_conforming_strings`, the server default
since PostgreSQL 9.1 and never disabled by Bier) still renders a handful of
*structural* strings that are not request values: JSON-path object keys,
column names inside `jsonb_build_object`, and the full-text-search language
modifier (`'<lang>'::regconfig`).

## Identifiers

Every identifier — schema, relation, column, alias, RPC argument name — is
rendered through `QueryExecutor.quote_ident/1` (`"` doubled, wrapped in
`"…"`), including names that were validated against the schema cache anyway.
The per-request auth preamble (the role switch and the `request.*` GUCs) is
one parameterized `SELECT set_config($1, $2, true), …` statement — the role
travels as a bound value, never as SQL text.

## Future work

`Bier.Wal.Authorize` follows the same rule from outside the query builder:
the requested schema/table pairs and the subscriber's role are bound as
`$1..$4` into a `pg_catalog` lookup, never interpolated, and the schema name
reaches `to_regnamespace/1` through `quote_ident/1` so a name that is not a
valid identifier resolves to `NULL` (a uniform refusal) instead of raising
`invalid name syntax`. The one identifier that *is* interpolated anywhere in
the WAL path is `events_publication`, into `START_REPLICATION`'s
`publication_names` — replication commands accept no bind parameters — and
it is operator configuration validated at boot by
`Bier.Config.validate_events_publication/1`, never anything a request can
influence.

Because every untrusted value funnels through `bind/3`, `call_arg/2`, or the
bound-jsonb mutation payload, a property/fuzz test can target the model
directly: generate adversarial filter values (quotes, casts, `)`/`;`
splices) across operators and assert the built SQL parameterizes or escapes
them — anchoring this document in CI rather than in review.
