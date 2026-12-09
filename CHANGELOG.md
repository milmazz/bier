# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

The follow-ups of the review that preceded v0.4.0 (#175–#185): requests that
were answered with the wrong rows, a bare 500 or the wrong status, none of
them pinned by a conformance case. Each was reproduced by a failing test
first and checked against PostgREST v16.6's source.

**Upgrading from 0.4.** These can change what a working client or deployment
sees:

- **A value too long for a `varchar(n)` or `char(n)` column is now refused
  with 400 `22001` on a write**, and a `numeric(p,s)` value is no longer
  rounded to the column's scale before a filter compares it. Both used to be
  cut to fit, silently. The same holds for a column whose type is a domain
  over such a type, and for a `char(n)` or `bit(n)` RPC parameter, which was
  cut to one character.
- **A PEM-encoded key in `jwt_secret` is a boot error**, with or without its
  armor (a DER public key or certificate as base64 in either alphabet
  included), behind a byte-order mark or a text preamble, and under
  `jwt_secret_is_base64` too. It was accepted and used as an HMAC secret, text
  and all. Convert the key to a JWK.
- **`router: [scheme: :https]` needs `keyfile` and `certfile`.** It could not
  start at all before; without them it is now a boot error.
- **`Bier.start_link/1` returns once the API port accepts connections, and
  fails if it cannot bind.** It used to return `{:ok, pid}` and fail
  afterwards, in a loop. A `router[:port]` or `admin_server_port` above 65535
  and a `<name>.Router` module the host application already defines are boot
  errors too.
- **The `id:` of a table event now ends in the cluster and timeline it was
  issued on: `1A/2B3C40.2@7412345678901234567:1`.** Treat the cursor as
  opaque. Cursors issued by v0.4.0 keep working, but a v0.4.0 node does not
  recognize the new form and starts such a client at the live head with no
  reset: finish upgrading every node before clients holding new cursors can
  reach an old one.
- **The events endpoint switches to the token's role whenever auth is
  configured.** A token naming a role the connecting role cannot assume is a
  403 `42501`, one naming a role that does not exist a 401 `22023` (it was a
  400 `42704` on `table=`); a channel-only subscription used to get a stream.
  A `table=` subscription is authorized as the role `db_pre_request` leaves
  when the hook switches roles, not as the token's: a request the hook
  downgrades no longer gets a stream of a table it cannot read. It costs one
  short transaction per subscription request.
- **A CSV request body is read as RFC 4180.** Fields are no longer trimmed, so
  `a, b` names a column called ` b`; a quoted field may hold commas and line
  breaks. Each record is zipped with the header, as in PostgREST: extra fields
  are dropped, records that are all short write fewer columns, and only
  records that disagree are refused. `?columns=` no longer narrows a CSV or
  form body.
- **The representation a write returns is every row it wrote.** `limit`,
  `offset`, an embed's `limit` and `db_max_rows` used to cut the body, and a
  singular response was judged on the cut body: a `PATCH` of three rows could
  commit and answer 200 with one object. `return=headers-only` now needs
  `SELECT` on the columns `?select=` names, like a representation.
- **`db_max_rows` now bounds every embedded resource**, not only the top-level
  rows.
- **A filter on the name of an embedded resource is a null test only for
  `is.null` / `not.is.null`.** Any other operator (`is.not_null` included) is
  a filter on a column of that name, a 400 `42703` if there is none. Every
  operator used to be read as `is.null`.
- **An embed filtered under both its alias and its relation name keeps both
  filters.** `select=the_orders:orders(...)&orders.id=gt.2&the_orders.note=in.(b,c)`
  returns fewer embedded rows than it did, and a request giving a `limit`,
  `offset` or `order` under both names can return a different page of them:
  the alias's is used.
- **A page with no rows of a GeoJSON read under `Prefer: count=exact`, and of
  any read under `count=estimated`, now carries the real total in
  `Content-Range`** (`*/N`; it was `*/0`). When that page is empty because the
  offset is past the end, the 416's `Content-Range` and its `details` name that
  total too ("there are only N rows"; it was 0). A client that read `*/0` as
  "the relation is empty" sees a different number. `?limit=0&offset=k` with
  `0 < k < N` saw a total of 0, so it was a 416; it is now a 200 with an empty
  body.
- **A CORS preflight from an allowed origin is answered 200 by the CORS layer**,
  whatever its path, with no `Allow` header.
- **A routine's `response.headers` now replace the response's own headers of
  the same name**, `Content-Type` included, and `response.status` is honored
  on every kind of call.
- Calls (`/rpc`): a `VOLATILE` function returning `SETOF <table>` is refused on
  `GET` with 405, like any other volatile function; a call under
  `db_tx_end: :rollback` is rolled back; a call that fails the singular check
  or `max-affected` no longer commits first; overloads a request does not tell
  apart are a 300 `PGRST203` instead of the first one found; a JSON array or
  object argument reaches the parameter as an array or a composite.
- **A JSON value that is not an array for a `VARIADIC` parameter is a 400
  `22P02`.** It was taken as a one-element list. JSON `null` for it is now a
  NULL array, where it was an array of one NULL (`{"parts": null}` for
  `join_all` answered `"∅"` and now answers `null`).
- **A JSON string for a `VARIADIC` parameter is read as the array literal it
  spells**: `{"parts": "{a,b}"}` was one element and is two, and a string
  that is no array literal is a 400 `22P02`.
- A `json` parameter receives the body's own text (key order, spacing, the
  spelling of a number) where it received a re-serialized one.
- A `json` column written by `POST`, `PUT` or `PATCH` stores the body's own
  text (key order, spacing) where it stored a re-serialized one, except under
  `Prefer: missing=default`, where the body is read as `jsonb`, and a column's
  `DEFAULT` reaches a `json` column through `jsonb` too, so a default's key
  order and spacing are not kept.
- A key written twice in an object of a `POST`, `PUT` or `PATCH` body, or of
  the body of a call (`/rpc`), is written, or passed, with its last value, as
  PostgreSQL reads it; it was the first (`{"t": "a", "t": "b"}` for a `text`
  parameter gave `a` and gives `b`). A
  `PUT` still matches the URL's key against the first occurrence before the
  write, so `PUT /items?id=eq.1` with `{"id": 2, "id": 1}` is a 400
  `PGRST115` (where PostgREST writes row 1), and `{"id": 1, "id": 2}` is a 400
  `PGRST115` too, because the statement then writes no row.
- **Functions whose only argument is a named composite now appear under
  `/rpc` and in the OpenAPI document**, and a call naming an argument that
  such a function shares with a same-named routine (`score(r items)` beside
  `score(r int)`, called with `{"r": 5}`) is a 300 `PGRST203`, where it used
  to call the routine. A routine none of whose arguments is named
  (`f(int, int)`), other than one taking the whole body, is gone from `/rpc`
  and from the document. It could be called only when every argument had a default, with
  no arguments; name an argument to keep it.
- **A computed column written with a named parameter is now a routine anyone
  who may execute it can call with a row of their own.** `secret(u users)`
  answers `POST /rpc/secret` with `{"u": {"id": 42}}`: a row the client wrote,
  not one a read of `users` returned and row-level security let through. A
  `SECURITY DEFINER` computed column, or one that trusts its row to be one the
  caller may read, then answers for any row; functions are executable by
  `PUBLIC` unless that is revoked. PostgREST does the same. To keep such a
  function a computed column only, drop its parameter's name
  (`secret(users)`); revoking `EXECUTE` takes the column away too.
- **A `VARIADIC` parameter with no default is required.** A call that leaves it
  out is a 404 `PGRST202`, where it was PostgreSQL's `42883`, and the OpenAPI
  document now marks the parameter `required`, which a client generated from
  the document sees.
- **A body whose keys fit no named overload is passed to the whole-body
  overload.** With `f(json)` beside `f(a int)`, a body such as `{"b": 1}` calls
  `f(json)`; it was a 404.
- **`response.status` is read as its leading digits**, as in PostgREST,
  whether a routine sets it or a trigger does on a write. `'202 Accepted'` is
  202, where it was a 500 `PGRST112`, and a value written with a plus sign
  (`'+202'`) is a 500 `PGRST112`, where it was taken as that status; write the
  digits alone.
- **The headers of a `PGRST` raise are checked as PostgREST checks them.** A
  header value must be a JSON string: `{"headers": {"X-Count": 1}}` used to
  send `X-Count: 1` and is now a 500 `PGRST121`. A header that cannot be sent
  (a space or colon in its name, a line break or NUL in its value) is a 500
  `PGRST121` too; it was a bare 500.
- **`Prefer: count=exact` or `count=estimated` on a call returning
  `SETOF <table>` names the real total when the page is empty.** `limit=0` used
  to answer 200 with a total of 0 (`Content-Range: */0`), and an offset at or
  past the total a 416 saying "there are only 0 rows", also with `*/0`; both
  now carry the real total. An offset equal to the total is still a 416: only
  its total changes. An offset short of the total with `limit=0`
  (`?offset=1&limit=0` over three rows) was such a 416 too, and is now a 200
  with `*/3`. A counted
  `limit=0` call now runs the routine, once, where it used to return without
  running it, so a `VOLATILE` routine called that way by `POST` now does its
  writes.
- **A call answered 416 keeps what the routine set.** A routine returning
  `SETOF <table>` that sets `response.status`, asked with `Prefer: count=…` for
  an offset past its rows, used to answer 416; it now answers the status it set
  (a 202, say), with the same `PGRST103` body and `Content-Range`, as
  PostgREST does. A client that tells the range error by the 416 has to read
  the body's `code` for such a routine.
- **A relation `GET`/`HEAD` applies `response.headers` and
  `response.status`.** A `db_pre_request` hook, or a function the read calls
  (a computed column), that already sets them now changes read responses: its
  headers replace the response's own of the same name (`Vary` and
  `Cache-Control` included), its status replaces the 200, 206 or 416, and a
  value that is not a header list or a status fails the read with a 500
  `PGRST111` / `PGRST112`. They used to be ignored on a read.
- **A JSON `null` written by `POST`, `PUT` or `PATCH` to a `json` or `jsonb`
  column is SQL NULL**, where it was stored as the JSON value `null`:
  `col=is.null` now matches such a row, and a `NOT NULL` column refuses it
  (`23502`). Rows written before the upgrade keep the JSON `null`.
- **Under `Prefer: missing=default`, the default of every column the write
  names (`?columns=`, or else the body's keys) is computed for every element
  of the body**, also for an element that carries the key (its value then
  replaces the default). A `nextval`
  default advances its sequence once per element, so a bulk insert that
  supplies its own keys leaves a gap.
- A `PUT` whose statement does not write exactly one row is a 400 `PGRST115`.
- A `PUT` with an array body has every element read by PostgreSQL, also those
  the URL does not name, so a value that does not cast in one of them is a
  400 where it was ignored.
- A `PUT` whose `?columns=` leaves out a key column is a 400 `42703`, where it
  was a 400 `23502`: the URL's key is matched against a column the body is
  not read for. PostgREST ignores `?columns=` on `PUT`.
- A `PATCH` whose body is `[]` with `?columns=` changes no row. It set those
  columns to NULL in every row it matched.
- A `PATCH` with an array body still updates from the first element, but
  every element is read by PostgreSQL first, so a value that does not cast in
  a later element is a 400 where it was ignored.
- A scalar for a parameter of a polymorphic type (`anyelement`) is refused
  with 400 `42P16`, as in PostgREST: a column definition list takes no
  pseudo-type. It used to be passed as `text`.
- **A call's body is read by its `Content-Type`, as in PostgREST.** JSON sent
  as `text/plain` (a way to avoid a CORS preflight) is no longer parsed as
  JSON: the body is the value of a single unnamed `text` parameter, and a 404
  `PGRST202` for a function without one. A JSON body is taken whole only by a
  single unnamed `json`/`jsonb` parameter; a function whose one unnamed
  parameter is of another type took it before, and is now a 404 `PGRST202`.
- **With auth configured, a `GET`/`HEAD` runs in a read-only transaction, the
  `db_pre_request` hook included** — a relation read, a call, and `GET /`. A
  hook that writes (an audit row, a rate-limit counter) now fails every read
  with 405 `25006`; have it write only when
  `current_setting('transaction_read_only') = 'off'`.
- `POST []` runs the insert, so the role needs `INSERT` on the table; an array
  of `n` empty objects inserts `n` rows of defaults, not one.
- `PUT /t?id=eq.` with a payload that carries no `id` is a 400 `PGRST115`.
- `Location` and `Content-Location` are percent-encoded.
- A repeated `select`, `columns`, `on_conflict`, `limit` or `offset` parameter
  is no longer a 500: the first `select`/`columns`/`on_conflict` and the last
  `limit`/`offset` win, as in PostgREST. A repeated `order` takes the first
  (it took the last). Repeated filters on an embedded resource are ANDed;
  only the last used to apply.
- A quantifier on an operator that takes none (`in(any)`, `neq(any)`,
  `is(all)`) is a 400 `PGRST100`; it was dropped and the filter run.
- A `response.status` the server has no reason phrase for is a 500 `PGRST112`
  raised before the transaction commits. It used to commit and then fail to
  write the response. A raise naming such a status (`PT<nnn>`, or the
  `status` of a `PGRST` raise) is answered as a 500 that keeps the raise's
  code, message, details and hint; it was a bare 500. Register non-standard
  codes with `config :plug, :statuses`.
- In a JWK Set, a key marked `"use": "enc"` verifies nothing, a key naming an
  `"alg"` verifies that algorithm only, and a key naming a `"kid"` is not
  tried for a token naming another.
- With `db_pre_request` set, `GET /` runs the hook before it answers.
- `Accept-Profile: multi` or `headers` is a 406 `PGRST106` unless
  `db_profile_default` is set.
- **A function returning a set of a media-type domain is no longer a media
  handler**, as in PostgREST. It answers a JSON array of its rows, where it
  used to answer its first row as `application/octet-stream`; return the
  domain itself, not a set of it, to serve bytes.
- **A function returning a media-type domain answers as in PostgREST.** A
  function returning the `*/*` domain, asked with `Accept: application/json`
  or `text/csv`, used to answer the JSON or CSV rendering of its value
  (`"\\x6279…"`); it now answers the value itself, as
  `application/octet-stream` or the `Content-Type` the function set. A
  function returning a domain named after one media type (`"image/png"`),
  asked with `Accept: */*` or with no `Accept`, used to answer its bytes as
  `application/octet-stream`; that request is now the JSON rendering. Ask for
  the type by name, or return the `*/*` domain. A call with a `select` other
  than `*` is never answered by the function's own handler: it is rendered by
  the built-in producers, whatever the function returns, which for a function
  returning the `application/octet-stream` domain still means its bytes when
  that type is asked for.
- **`Prefer: missing=default` with a `GENERATED BY DEFAULT AS IDENTITY` column
  among the write's columns takes a value from its sequence for every element
  of the body** (#193). The write's columns are those in `?columns=` or, with
  no `?columns=`, the body's keys, so `POST` (insert or upsert) and `PATCH`
  are both affected, including `{"id": 5, "name": "x"}` with no `?columns=`.
  The ones that give the column their own value are included, so such a
  request leaves gaps in the sequence (after a row that names `id` 50, the next
  row without one gets `2`). The request's role needs `USAGE` on the sequence
  even when every row names its id; without it the request is a `42501` (401,
  or 403 with a token).

### Changed

- CI runs the suite on PostgreSQL 17, 18 and 19; it no longer runs it on
  15 or 16.
- CI and `mix precommit` run the tests with `--warnings-as-errors`.
- Rebuilding an instance's router when its HTTP server starter restarts no
  longer prints the compiler's "redefining module" warning; the rebuild is
  deliberate. Any other compiler diagnostic is still printed.

### Added

- `router: [scheme: :https, keyfile: …, certfile: …]` serves the API, and the
  admin listener, over TLS (#184).
- `ssl:` accepts a keyword list of TLS options (`cacertfile`, `verify`,
  `server_name_indication`, …) as well as `true`/`false` (#184). The
  standalone server's `sslmode=` handling is unchanged: verify-full or
  nothing.
- A boot warning when neither `jwt_secret` nor `db_anon_role` is set: every
  request then runs as the connecting role, tokens are ignored and
  `db_pre_request` does not run (#183). The README and the configuration
  guide now say so, and that the database must be reachable at boot.

### Fixed

- **A write's representation that embeds reads only what it needs** (#193).
  With an embed in `?select=` (a spread included), `Prefer:
  return=representation` needs `SELECT` only on the selected columns, the
  columns of the written table each embed's relationship joins on, and the
  key, not on every column: a role with column privileges was refused with a
  `42501` (401, or 403 with a token). An embed through a computed
  relationship still reads every column.
- **`Prefer: missing=default` gives an identity column its sequence value**
  (#193). With `?columns=`, an omitted `GENERATED BY DEFAULT AS IDENTITY`
  column gets its next sequence value instead of NULL (a 400 `23502` on a
  primary key).
- **A JSON body that is `null` or a scalar holds no rows** (#193). A write
  whose JSON body is `null`, a number, a string or a boolean writes no rows
  (201 on `POST`, 204 on `PATCH`) instead of answering 400. An empty body and
  a body that is not JSON are still refused (`PGRST102`).
- **A query parameter with no `=`** (#193). `?select=id&flag` ignores `flag`
  instead of refusing it as a filter, and `Content-Location` lists it as
  `flag=`. The same goes for an empty one: a query string that ends in `&`, or
  holds `&&`, was a 400 and is now read without it.
- **Unquoted names** (#193). A column, alias or embedded relation whose name
  starts with a digit, or holds a non-ASCII letter or `$`, can be named
  without quotes in `select`, `order` and filters.
- **Calls, the follow-ups** (#191, #193, #196). A `VARIADIC` parameter with no
  default is required: leaving it out is a 404 `PGRST202` (it was
  PostgreSQL's `42883`), and the OpenAPI document marks it `required`.
  With a whole-body overload beside named ones (`f(json)`, `f(a int)`), a
  body whose keys fit no named overload is passed to `f(json)`; it was a 404.
  A function whose only argument is a named composite (`norm(p point3d)`, a
  computed field written `full_name(p people)`) is callable at `/rpc/<name>`
  and listed in the OpenAPI document; a routine none of whose arguments is
  named is in neither unless it takes the whole body (PostgREST's `callable`).
  `response.status` is read as its leading digits, for a call and for a write,
  so `'202 Accepted'` is 202 (it was a 500 `PGRST112`), and a signed value is
  refused (`'+202'` was 202).
  `Prefer: count=exact` (or `estimated`) on a call returning `SETOF <table>`
  counts what the routine returned, after the request's filters and `!inner`
  embeds, also when
  the page is empty (`limit=0`, an offset past the last row); it counted the
  page, 0. The routine still runs once: the count is taken in the same
  statement, not by a second one that would call it again. A call answered 416
  keeps the headers the routine set in `response.headers`, and its
  `response.status` when it set one, which replaces the 416.
  A `PGRST` raise naming a header that cannot be sent (a space or colon in
  the name, a line break or NUL in the value) is a 500 `PGRST121`; it was a
  bare 500.
  A `SETOF` function over a media-type domain that returned no rows was a
  bare 500 after its transaction had committed.
  A function returning the `*/*` domain answers whatever the request accepts,
  the vendored types aside (`application/vnd.pgrst.object+json`, the
  nulls-stripped array, `application/vnd.pgrst.plan`): a type Bier does not
  produce itself, such as `text/html`, was a 406. A function returning a domain
  named after a media type answers a request for that type, as that type; that
  was a 406 too, unless Bier produces the type itself. The body is the value as
  PostgreSQL holds it: the bytes of a `bytea`, the text of a `text` or `json`,
  and a `jsonb` value's text behind a `0x01` byte, as PostgREST sends it.
- **A relation `GET`/`HEAD` applies `response.headers` and `response.status`**
  (#190), so a `db_pre_request` hook can set headers, or the status, on a read
  as it can on a call. The read's one statement returns both settings, as
  PostgREST's does, so on an instance with no auth, where there is no
  transaction and no hook, a function the read itself calls (a computed
  column) can set them too. A read through a relation media handler and a read
  answered 416 carry them as well.
- **A JWK Set in `jwt_secret` verifies with any of its keys** (#182). Only the
  first was used, so a token signed by the second key — the normal state
  during a key rotation — was a 401. A symmetric JWK (`"kty": "oct"`) is an
  HMAC key for HS256/384/512; such a secret verified nothing before. Its key
  (`k`) must be at least 32 bytes, like a text secret, or boot fails. Each key
  verifies only the algorithms of its own type, and honors its own `use`,
  `alg` and `kid`. The secret is parsed once at boot rather than on every
  token that misses the cache.
- **Boot and lifecycle** (#184). `/ready` answered 503 forever on a database
  whose exposed schemas hold no tables or views. A failed bind (port in use,
  unresolvable `server_host`, unusable unix socket path) fails
  `Bier.start_link/1` instead of looping behind an `{:ok, pid}`, and the
  listener comes back after its supervisor restarts. A host-defined
  `<name>.Router` is refused rather than replaced. Every pool and `LISTEN`
  session sets `standard_conforming_strings = on` (#180). The standalone server resolves
  `db-uri` for its pool the way it already did for the in-database
  configuration read (`PG*` variables, the user name as the database), and
  its child spec no longer carries the database password and JWT secret in
  the clear.
- **Realtime** (#185). A channel subscription that ended on a kept-alive
  connection kept delivering: after `bier:closed` and a reopen on the same
  HTTP/1.1 connection every notification arrived twice, and behind a proxy
  that reuses connections the next client could receive events for channels
  it never asked for. A transaction of more than about 1,000 events
  disconnected that table's subscribers (the backlog mark is now
  `events_max_tx_events` + 1,000, and applies to `channel=` subscribers too,
  whose backlog was unbounded). `events_publication` is matched exactly,
  including case, by the replication stream: a name with upper-case letters
  passed the boot check and then streamed nothing, or a lower-case namesake.
  A replication stream that keeps failing right after it starts is restarted
  on a backoff instead of dozens of times a second. The WAL consumer confirms
  its position on every keepalive; it answered only when asked, which left
  WAL retention to `wal_sender_timeout`, and unbounded when that is `0`. A
  cursor from another cluster or timeline is answered with `bier:reset`
  instead of being resumed from the middle of a different history.
- **Calls settle inside their transaction** (#175). The singular check
  (`Accept: application/vnd.pgrst.object+json`) and `Prefer: max-affected` ran
  after a call had committed, so a `.rpc().single()` request that matched two
  rows wrote them and then answered 406. Both now fail the transaction.
  `max-affected` is enforced on set-returning routines and echoed in
  `Preference-Applied` — under a custom media handler too —
  `db_tx_end: :rollback` applies to calls, and `Prefer: timezone` to a call
  returning `SETOF <table>`.
- **`GET`/`HEAD` are read-only on every call path, and a transaction's mode
  follows the routine's volatility** (#183): `GET /rpc/<volatile function
  returning SETOF table>` executed and committed; `POST` to a `STABLE` or
  `IMMUTABLE` function ran read-write. A `db_root_spec` function is called
  read-only on `GET /`. With auth configured, relation reads are read-only
  too.
- **RPC arguments keep their JSON structure** (#176). A JSON array bound to an
  array parameter was a 400, a string bound to a `jsonb` parameter was a 400
  or arrived as a number, and a variadic parameter of a non-text type was a
  bare 500. Arguments are now bound the way `json_to_record` binds them.
  Overloads a request cannot tell apart answer 300 `PGRST203`; `text/plain`
  and `text/xml` bodies bind to a single unnamed parameter of that type; a
  routine's name is percent-decoded.
- **A call reads its arguments from the JSON body as it was sent** (#192,
  #196). The body was decoded in Elixir and re-encoded, which lost digits
  (`12345678901234567890.123456789` reached a `numeric` parameter as
  `12345678901234567000`, `0.10` as `0.1`), refused a number no float can hold
  (`1e400` was a 400 `PGRST102`), re-serialized an array, an object or the
  value for a `json` parameter (`[1, "two"]` reached a `text` parameter as
  `[1,"two"]`), and handed a `jsonb[]` variadic or a domain over `jsonb` a bare
  string where a JSON string was sent (a 400 `22P02`). The body is now bound
  once and each argument read from it by `json_to_record`, as in PostgREST.
- **`POST`, `PUT` and `PATCH` write the JSON body as it was sent** (#192).
  The body was decoded in Elixir and re-encoded, so a number lost digits
  (`12345678901234567890.123456789` reached a `numeric` column as
  `12345678901234567000`), a number no float can hold (`1e400`) was a 400
  `PGRST102`, and a JSON array or object for an array or composite column was
  a 400 `22P02`. The body is now bound once and read by
  `json_to_record`/`json_to_recordset`, as in PostgREST: numbers keep their
  digits, a JSON array reaches an array column (nested ones a
  multidimensional array) and an object a composite column, and `1e400` is
  accepted.
- **Request values are cast to the column's type without its modifier**
  (#177). `code=eq.abcdef` on a `varchar(3)` column matched the rows whose
  code is `abc` — on `DELETE` and `PATCH` too, where it changed a row the
  request did not name — and an insert stored `abc` with a 201.
- **Requests that crashed the request process are answered with an error
  envelope** (#178): a line break in a filter value
  (`Content-Location`), header bytes that are not UTF-8, a path that is not
  UTF-8, a repeated `select`/`limit`/`offset`/`columns`/`on_conflict`, an
  unknown quantifier (`eq(foo)`), a filter on a non-text computed field, a
  body of `[1, 2]`, a CSV or form value that is not UTF-8, a pool with no
  connection to give (`PGRST001`, on every path now), a failed upsert probe, a
  `db_root_spec` function returning NULL, and a role that does not exist. A
  `response.headers` value that cannot go on the wire is refused before the
  transaction commits, a second `Set-Cookie` included.
- **Embedding** (#179). A foreign key to a table outside `db_schemas` was a 500
  when embedded through; it is not a relationship (400 `PGRST200`). A foreign
  key whose constraint is named like its table was ambiguous with itself. A
  300 `PGRST201` names each candidate by its own table, so its hint can be
  followed. `db_max_rows` bounds embedded resources. A filter on an embed's
  name with any operator but `is.null` is a column filter — with the embed
  named by its foreign key column, `client_id=eq.1` used to return the rows
  with *no* client. A root relation named like its embed's alias (`items_1`
  embedding `items`) joined the embed to itself. The exact count of an empty
  page, and the planned count, ignored `!inner` and null tests on embeds.
  `order=name` with `select=name:full_name` sorted by the alias.
- **Writes return from the database only what the response needs** (#180). A
  role with `INSERT` and no `SELECT` could not insert: every write ran
  `RETURNING *` and rendered the rows, whatever `Prefer: return=` said.
  `return=minimal` now returns nothing; `headers-only` and a
  representation return the columns `?select=` names plus the key, and the
  columns an embed joins on; every column only for a `*` or absent select, a
  computed field, an aggregate, a computed relationship, or an order by an
  embedded resource's or computed field's column. `DELETE` no longer builds a
  JSON document of the rows it deleted in order to discard it.
- **CSV** (#180). The request reader could not read back Bier's own output
  (`1,"Smith, John"` was a 400). The response header lost the `*` columns when
  another field stood beside them, printed empty cells for an aliased JSON
  path or an aggregate, and left embedded resources out.
- **Writes, the rest** (#180): `POST []` checked no privilege; `PUT` matched a
  payload with no key; `Location` was not percent-encoded, and a key with a
  line break was a 500 after the row was written; a column whose type name
  needs quoting (`"my-status"`) could not be filtered on or written to;
  `like(any)` kept the quotes of a quoted array element as text.
- **CORS preflights** (#181). `OPTIONS /rpc/<fn>` for a function with a
  required argument was a 404, which made the browser refuse the `POST` that
  would have carried it; the same for a relation in another schema and for
  `/events`.
- **`db-pre-request` and the response GUCs** (#183). The generated OpenAPI
  document did not run the hook. `response.headers` / `response.status` were
  dropped by custom media handlers — a function returning the `*/*` domain was
  always `application/octet-stream` — and never read for a call returning
  `SETOF <table>`.
- **An embed named by its alias and by its relation name** (#198). Both
  filters apply (they were reduced to one); when its `order`, `limit` or
  `offset` is given under both names, the one given under the alias is used (it
  was whichever name sorted last).
- **The total of an empty page** (#198). It is counted for `application/geo+json`
  and under `Prefer: count=estimated`; it was `*/0`.

## v0.4.0 — 2026-11-30

**A security release: upgrade from any earlier version.** A review of the
whole codebase ahead of this release found a SQL injection through
`select=<col>::<type>`, several kinds of request that ran outside the
requesting role, and three ways for a client to exhaust the server's memory
or CPU. All are in every release since v0.1.0, all are fixed here, and the
details are under **Security** below. The conformance target also moves from
PostgREST v16.4 to **v16.6**.

**Upgrading from 0.3.** These can change what a working client or deployment
sees:

- **A request body larger than 8 MB is now refused with 413 `BIER005`.** There
  was no limit. Raise `server_max_body_size` (or, on the standalone server,
  `BIER_SERVER_MAX_BODY_SIZE`) for larger bulk loads; `nil` (`0`) restores the
  old behavior, which is only safe behind a proxy with a limit of its own.
- A `select` or an `and`/`or` logic tree nested deeper than 32 levels is now
  a 400 `PGRST100`.
- Each connection now keeps at most 512 prepared statements. A workload with
  more statement shapes than that in constant use re-parses more often.
- `Prefer: handling=strict` with an unrecognized preference is now a 400
  `PGRST122` on writes as well as reads; v0.3.0 performed the write.
- A self-referencing foreign key's constraint name no longer works as an
  embed target or hint, as in PostgREST v16.6. Embed by the table name (the
  one-to-many side) or the foreign-key column (the many-to-one side).
- A `select` cast naming a double-quoted type (`select=x::"MyType"`) is now a
  400.
- With auth configured, `db_root_spec` now authenticates the request and
  runs the function as the request's role, so that role needs `EXECUTE` on
  it.
- A WAL `table=` subscription now needs `USAGE` on the table's schema, and
  the events endpoint now runs `db_pre_request`.
- A JSON `null` RPC argument is now SQL `NULL`. A function that was being
  handed the string `"null"` will see the difference.

### Security

- **SQL injection through `select=<col>::<type>`.** The cast is the one part
  of a `select` that reaches the statement as text, and it was appended as an
  open `::<type>` suffix after a check that admitted spaces, dots and double
  quotes. SQL keywords are letters and spaces, so a cast could continue the
  statement — `::text from pg_roles union all select null` read any relation
  the request's role could read, in any schema, exposed or not — and one
  unbalanced `"` turned the following alias, which a quoted field name lets a
  request fill with arbitrary text, into SQL. It was reachable without
  authentication on any exposed relation, on plain columns, embedded columns
  and aggregates alike. Casts are now rendered as `CAST(<expr> AS <type>)`,
  as PostgREST renders them, so the type sits in a context only a type name
  can complete, and a request's cast may no longer contain a double quote.
  [Injection safety](docs/injection_safety.md#request-casts) has the full
  account.
- **Requests that ran outside the requesting role.** With `jwt_secret` or
  `db_anon_role` set, every statement is meant to run in a transaction that
  first switches to the request's role, sets the `request.*` GUCs and calls
  `db_pre_request`. Five kinds of statement were issued on the pool directly
  instead, as the role Bier connects with: the `count(*)` behind
  `Prefer: count=exact` on an empty page and the `EXPLAIN` behind
  `count=planned`/`estimated`; a relation's `application/vnd.pgrst.plan`; a
  custom media type handler over a relation; a custom media type handler on
  an RPC; and the `db_root_spec` function, which did not verify the request's
  JWT at all. Where the connecting role has privileges of
  its own — a table owner or superuser, as in the README's first example —
  that bypassed the role's grants and row-level security: an anonymous request
  could read a table through its custom media handler, and an exact count
  became an oracle over rows RLS hides. Where it has none — the `NOINHERIT`
  `authenticator` of the authentication tutorial — the same requests failed
  with 403 `42501` instead, so `count=exact` on any empty result, every
  `count=planned`, every relation plan and every custom media handler was
  broken there. All five now run inside the request's transaction. The
  conformance suite could not see this: it connects as a superuser and serves
  these features from an instance with no auth.
- **The events endpoint now runs `db_pre_request`.** It verified the JWT and
  opened no transaction, so a hook that refuses a request everywhere else —
  an API-key check, a revoked-token list — did not apply to
  `GET /events`. The hook now runs once, when the subscription is requested,
  inside the same auth context an API request gets, and what it raises is the
  response. An instance with no hook is unaffected.
- **WAL change feed: a `table=` subscription now requires `USAGE` on the
  table's schema.** The check asked whether the role may `SELECT` a column of
  the table with `has_column_privilege`, which reads the table's own ACL and
  nothing else. A role holding a table grant through
  `PUBLIC`, a shared group role or default privileges, but walled off by
  having no `USAGE` on the schema, was refused `GET /orders` and handed every
  row image by `GET /events?table=orders`. It is now refused both, with the
  same `404 BIER003`.
- **`Bier.Config` no longer prints its secrets.** The struct is the
  supervisor's registered value, every child's start argument and several
  processes' state, so OTP wrote it to the log — database password and JWT
  secret included — whenever one of them failed to start or crashed; a
  listener port already in use at boot was enough. `inspect/1` now omits
  `password`, `jwt_secret` and `app_settings`.
- **Request bodies are limited (`server_max_body_size`, 8 MB by default).**
  Bier reads the raw body itself, in place of `Plug.Parsers`, and with that
  had dropped the limit every other Plug application gets: it buffered
  whatever arrived, before authentication and before resolving the target,
  for every method and path. One unauthenticated chunked request with no end
  could grow the BEAM's heap — the host application's — without bound.
  A body over the limit is now refused with 413 `BIER005`, and nothing beyond
  the limit is held in memory: one declared at most twice the limit is read
  and discarded first, so a client still uploading receives the answer, and
  anything larger — or chunked with no declared end — is left unread and the
  connection closed. JSON bodies are also no longer decoded a second time into
  `conn.body_params`, which nothing read.
- **The prepared-statement cache is bounded.** With `db_prepared_statements`
  (the default), every distinct SQL text became a named statement that each
  pool connection, and its PostgreSQL backend, kept for as long as the
  connection lived — and much of the text is the request's: an alias, the
  size of an `in` list, a literal `limit` or `offset`. A crawler paging
  through a table added one statement per page; a loop varying an alias added
  them as fast as it could send requests, with nothing to evict them. A
  statement's name is now one of 512 slots chosen by a hash of
  its SQL, so a connection never holds more than 512; two statements sharing
  a slot replace each other, which costs a re-parse and can never run the
  wrong statement.
- **Parsing a request costs time in proportion to its size.** Several parsers
  re-read or re-copied what they had already seen, so their cost grew with
  the square of an input the client chose. A 10 kB URL of nested embeds
  (`select=a(a(a(…`) took over a second of CPU to parse, and a 40 kB one over
  HTTP/2 eighteen; nested logic trees, an `order` term of closing
  parentheses, an aggregate with many `::`, a repeated query-string key, a
  repeated RPC argument in a form body, and the column list of a bulk insert
  with very wide rows behaved the same way to a lesser degree. A `select` or
  logic tree may now nest at most 32 levels — one level is one embedded
  relationship or one `and`/`or` group — and the rest are linear.

### Changed

- `Prefer: handling=strict` with an unrecognized preference is rejected with
  400 `PGRST122` for `POST`, `PATCH`, `PUT` and `DELETE` as well as reads,
  and for the plan and custom media types; v0.3.0 performed the write. The
  guard also moved to where PostgREST v16.5 put it: before the relation
  lookup and media negotiation (so it is the 400, not a 404 `PGRST205` or a
  406 `PGRST107`), and after the rest of the request parse (so `PGRST100`,
  `PGRST103`, `PGRST114` and `PGRST102` outrank it). `OPTIONS /rpc/<fn>` no
  longer applies it.
- Self-referencing foreign keys resolve as in PostgREST v16.6. The table
  name selects the one-to-many side — it was a 300 `PGRST201`, both sides
  being candidates — and a hint, `table!fk_column(...)`, selects that side
  through one column; the foreign-key column as the target still selects the
  many-to-one side. The constraint name is no longer a target or a hint for a
  self-reference (now 400 `PGRST200`).
- The `Dockerfile` builds the standalone image on Elixir 1.20.5 / OTP 29.1,
  from the Elixir 1.20 / OTP 29 line the project pins and CI tests with (it
  was still on Elixir 1.19.5 / OTP 28.5).
- CI also runs the suite on PostgreSQL 18.

### Added

- `server_max_body_size` (default `8_000_000` bytes; `nil` for no limit): the
  largest request body an instance reads. A Bier extension with no PostgREST
  key, so the standalone server reads it from `BIER_SERVER_MAX_BODY_SIZE` (`0`
  for no limit) and `--dump-config` does not print it.
- A relation can be embedded from the table it references by the foreign
  key's constraint name or by the referenced column
  (`/country?select=name,id(name)`), and a hint may name the referenced
  column of a single-column foreign key (`/capital?select=country!id(name)`),
  as in PostgREST v16.6.
- A query string that is not valid UTF-8 once percent-decoded answers 500
  `PGRSTX00`, PostgREST's envelope for it, on relation requests, `/rpc/<fn>`
  and the root, instead of failing in whichever parser met the bytes first.

### Fixed

- A write requested with `Accept: application/vnd.pgrst.plan` is now
  explained instead of executed. With `db_plan_enabled`, the plan media type
  is offered to writes as well as reads, and the write path never looked at
  it: `DELETE /orders` with a plan `Accept` deleted every row and answered
  204, or returned the deleted rows labelled as a plan.
- A JSON `null` RPC argument is SQL `NULL`. `POST /rpc/f` with
  `{"note": null}` handed a `text` parameter the four-character string
  `null`, and failed any other type with `invalid input syntax … "null"`.
- A custom media type handler on an RPC is called with the request's
  arguments, read-only on `GET`/`HEAD`; it was called with none.
- `Bier.postgrest_version/0` returns `"16.6"`. It still said `"16.0"`.
- WAL change feed: a `table=` subscription request no longer waits behind a
  lock on a published table. Authorization decided publication membership
  by reading `pg_publication_tables`, which from PostgreSQL 16 on opens
  every table it lists, so one `ACCESS EXCLUSIVE` lock on any published
  relation — a long `ALTER TABLE`, a `VACUUM FULL`, an `ATTACH`/`DETACH
  PARTITION` — held every `GET /events?table=…` request of the instance,
  for any table, each on an API pool connection, until the lock was
  released or the query's 15s client timeout failed the request. Membership
  is now derived from the catalogs with the same rule, which takes no lock
  on any user table; a locked table is authorized like any other. The check
  also runs under a server-side `statement_timeout` of its own — 5s, or the
  operator's own setting when that is stricter — and answers `500`
  (`57014`) if it is ever exceeded, which only a lock on a system catalog
  could now cause. Which tables are subscribable is unchanged. On
  PostgreSQL 19, tables a `FOR ALL TABLES EXCEPT` publication excludes are
  refused, and left out of the boot-time partition warnings (#164).

### Conformance

- `spec/` bumped to `v16.6.0-suite.1`, which moves the upstream pin from
  PostgREST v16.4 to **v16.6** and takes the tree from 832 to 860 cases, with
  no fixture change: the escaped-exception `PGRSTX00` envelope (1535), the
  `handling=strict` guard's new place in the request (1585–1590), the
  remaining spread shapes (11145–11154), and self-referencing relationships
  and hint shapes (11155–11165). All 855 active cases pass.

## v0.3.0 — 2026-11-29

The headline is the **WAL change feed**: `GET /events?table=<name>` streams
typed row changes straight from PostgreSQL's write-ahead log, with cursor
resume, alongside the existing `NOTIFY` channels (see the
[Realtime tutorial](docs/tutorials/realtime.md) and the
[Realtime events guide](docs/guides/realtime_events.md)). The conformance
target also moves from PostgREST v16.0 to **v16.4**.

**Upgrading from 0.2.** Two changes can break a setup that worked:

- Aggregate functions in `select` are now off by default, as in PostgREST
  v16. Set `db_aggregates_enabled: true` (or
  `PGRST_DB_AGGREGATES_ENABLED=true`) to keep using them.
- `Bier.CLI.run/2` and two `Bier.Embed` functions changed shape. This only
  matters if you call those modules directly.

One behavior change is worth knowing about as well: an SSE subscription now
ends when the JWT that opened it expires, instead of living on indefinitely.
Details for all three are under **Changed** below.

### Added

- `db_aggregates_enabled` (PostgREST `db-aggregates-enabled`,
  `PGRST_DB_AGGREGATES_ENABLED`, default `false`): gates aggregate functions in
  a request's `select`. When off, any aggregate — including one inside a spread
  embed — is rejected with 400 `PGRST123`, matching PostgREST v16. When on,
  aggregates on a one-to-many or many-to-many spread are rejected with 400
  `PGRST127`. Settable from the environment, the config file and — as
  upstream's `dbSettingsNames` allows — the in-database config source.
- Aggregates inside spread embeds now hoist the enclosing `GROUP BY`, so
  `select=total:amount.sum(),...category(owner)` groups by the spread's columns
  instead of erroring or returning ungrouped rows.
- WAL change feed on the events endpoint: with `events_publication` naming an
  operator-created publication, `GET /events?table=<name>` streams typed
  INSERT/UPDATE/DELETE/TRUNCATE events with row images over SSE — no NOTIFY
  payload cap, no triggers. Frames carry an LSN cursor (`id:`) and reconnects
  resume via `Last-Event-ID` within a bounded in-memory window; anything the
  server can no longer replay is announced with an explicit `bier:reset`
  frame, never silently skipped. Subscriptions require SELECT on the table
  (column images are filtered per role) and a role the authenticator may
  actually assume; tables with RLS refuse subscription in this release. Boot
  fails fast (with remediation hints) unless `wal_level=logical`, the
  publication exists, and the role has REPLICATION. A response carrying a
  table subscription also sends `Connection: close` over HTTP/1.1 (the WAL
  stream can end at any time, unlike a NOTIFY-only response; the header is
  malformed in HTTP/2 and is omitted there). An unknown table, a view,
  materialized view or foreign table, and an unpublished, RLS-enabled,
  unexposed, or unprivileged table all refuse with the same 404
  (`BIER003`), so the endpoint cannot be used as an existence or privilege
  oracle. (The refusals are byte-identical but not time-identical:
  configuration-only refusals skip the database round trip the catalog
  checks cost, a gap that reveals only configuration.) A
  transaction over `events_max_tx_events`, or over a fixed 64 MiB of decoded
  column values, is dropped with a `transaction_too_large` reset.
- WAL change feed: partitioned tables can be subscribed through a
  publication created `WITH (publish_via_partition_root = true)` (#140).
  `GET /events?table=orders` on a partitioned `orders` streams changes from
  every partition, at any depth, named after `orders`. PostgreSQL reports
  them that way itself, resolved as of each change, so `ATTACH` and
  `DETACH PARTITION` take effect at their exact position in the stream.
  The partitioned table's own grants, column grants and RLS flag decide the
  subscription. Under that setting its leaf partitions are refused with
  `404 BIER003`, because PostgreSQL never names them. Without the setting
  it is the other way round: partitioned tables are refused and leaves stay
  subscribable as ordinary tables. In general, a table is published to the feed
  exactly when `pg_publication_tables` lists it.
  A cross-partition `UPDATE` arrives as `DELETE` then `INSERT`. PostgreSQL
  does not publish a `TRUNCATE` of a single partition in this mode. That gap
  cannot be announced per event, so it is documented and logged as a
  warning when the feed starts. A second warning at feed start names every
  partition whose `REPLICA IDENTITY` differs from its partitioned table's.
  `old` and `old_kind` are labelled and shaped from the partitioned table's
  identity, so such a mismatch silently produces wrong `old` data: for
  example, a `DEFAULT` partition under a `FULL` parent reports
  never-logged columns as `null`. Both warnings only read the catalogs,
  take no relation locks, and are skipped with a logged reason if they
  fail, so they can neither block nor fail boot.
- `GET /ready/wal` on the admin server reports on the WAL change feed alone:
  `200` while it runs, `503` once it has been given up on, `404` when the
  instance has no `events_publication`; `Bier.Health.wal_feed/1` is the same
  answer in code. `/ready` is unchanged and still means "the API can serve",
  so a stopped feed does not take a working instance out of rotation, while
  operators can alert on, or route `table=` subscriptions by, the feed itself
  (#166).
- `events_publication` is validated at boot: it must be a non-empty
  identifier of at most 63 bytes with no quotes, backslashes, or null bytes.
- `bier:` is a reserved `event:` prefix: `events_channels` entries claiming
  it are refused at boot, and a `table=` subscription naming such a table is
  refused like any other unavailable table. Without the reservation a
  channel or table could emit a frame a client reads as a control message.
- `db_schemas` is validated at boot: the list must be non-empty and no entry
  may be blank. An empty list previously aborted the schema-cache load with an
  opaque `FunctionClauseError` behind a PGRST002 log, and a blank entry booted
  a working instance whose default schema silently resolved nothing. Both are
  Bier-only rules — PostgREST's comma-separated `db-schemas` cannot express an
  empty list — so they run at boot only and `--dump-config` still prints
  whatever it parsed (#143).
- `jwt_role_claim_key` accepts the pre-v16 leading-dot JSPath syntax again
  (`.roles.user_role`, `."https://x"[0]`, `.roles[?(@ ^== "app_")]`), as
  PostgREST v16.2 ([PostgREST#5171][pgrst-5171]) does: a value the RFC 9535
  parser rejects falls back to the old grammar — keys, quoted keys, indexes and
  one trailing `==`/`!=`/`^==`/`==^`/`*==` string filter — and the role is the
  first match. Such a value logs a deprecation `WARNING` at boot (also written
  to stderr by `--dump-config`) and dumps with every key quoted
  (`."roles"."user_role"`). A value neither grammar accepts stays fatal.
- `jwt-cache-max-entries` can be set from the in-database config source
  (`ALTER ROLE … SET pgrst.jwt_cache_max_entries`), matching PostgREST v16.4
  ([PostgREST#5269][pgrst-5269]), whose `dbSettingsNames` previously listed a
  key no parser reads in its place.
- PGRST200 ("Could not find a relationship…") errors now carry PostgREST's fuzzy
  `hint`, which was previously always `null`. It is a suggestion computed off the
  schema cache rather than an echo of the request's own `!hint`: a near-miss child
  drawn from the origin's own relationships when the origin participates in any,
  and a near-miss parent drawn from the relationships map's keys when it does not
  (`Error.hs` L320-331). Both sit at fuzzyset's default 0.33 minimum score —
  markedly more permissive than the 0.75 gate PGRST205's table hint uses — with
  the exact-hit short-circuit and `< 1.0` guard reproduced, so an embed naming a
  relation that really is related still yields no hint (cases 1527/1529/1530).

### Changed

- **Breaking:** aggregate functions in `select` are now **disabled by default**.
  They were previously always available; PostgREST v16 defaults
  `db-aggregates-enabled` to off and answers 400 `PGRST123`, and Bier now
  matches. Set `db_aggregates_enabled: true` (or
  `PGRST_DB_AGGREGATES_ENABLED=true`) to restore the old behavior.
- **Breaking (API):** `Bier.CLI.run/2` performs the `--ready` health check
  itself and returns a result map like every other command, instead of handing
  the caller a `{:ready, url}` directive to probe. In `Bier.Embed`, `group_by`
  takes a fourth argument and `build_row_select` returns a 4-tuple carrying the
  aggregate metadata.
- SSE subscriptions are now bounded by their JWT's `exp` (with the same 30s
  skew allowance the request path uses) instead of living on indefinitely
  after the token that authorized them expired. The `[:bier, :events,
  :subscribe, :stop]` span reports this as `:reason` `:token_expired`.
- `BIER002`'s message and hint now mention `table=` alongside `channel=`.
- Subscriptions are re-authorized centrally after a schema reload — one
  query per distinct role over the union of that role's subscribed tables,
  rather than one per subscriber — so a reload applies immediately without
  queueing a checkout per subscriber against the connection pool.
- The WAL ring buffer stores each table's column metadata once instead of on
  every buffered entry. A DDL that changes a table's columns now invalidates
  that table's buffered history, so a client resuming across the change gets
  an announced `bier:reset` rather than rows labelled with the wrong
  columns.
- `Last-Event-ID` is validated more strictly: LSN halves must fit in 32
  bits, signs are rejected, and oversized input is refused before parsing.
  An unparseable cursor still just starts the stream at the live head.
- A stream the server ends on its own now says why first, with a terminal
  `event: bier:closed` frame (no `id:`) whose `reason` is `revoked` (the
  role's privileges were revoked), `token_expired` (the JWT reached its
  `exp`) or `feed_stopped` (the WAL feed was given up on, below), instead of
  closing silently. Without it a client could not tell any of these from a
  network drop, and `EventSource` reconnected into a refusal — any response
  other than `200 text/event-stream` is fatal to it — and stopped for good.
  Deliberately not `bier:reset`, which only ever means "history is gone"
  (#150).
- The WAL change feed runs under its own `Bier.Wal.Supervisor`
  (`:rest_for_one` over the ring buffer and the consumer, with its own restart
  budget of 5 in 30s) instead of directly under the instance supervisor.
  Consumer crashes no longer spend the instance's budget — a fourth within
  five seconds used to take the whole instance down, HTTP server included. A
  ring-buffer crash now restarts the consumer with it, so subscribers get a
  `stream_restarted` reset. Boot-time feed validation moved from
  `Bier.HttpServerStarter` into the new supervisor, still failing boot with
  the same remediation messages; with the database down at boot it is now the
  first step to fail, and logs the same `PGRST002` the schema-cache load
  does (#150).
- A feed that keeps crashing (a sixth restart within 30s) is given up on
  alone, with the API still serving — and announced rather than silent: it is
  logged at error level and emits the new `[:bier, :wal, :feed, :stopped]`
  telemetry event, every live subscription with a `table=` in it (including a
  mixed `channel=`+`table=` one) ends with `bier:closed` `feed_stopped`, and
  new `table=` subscriptions and `Last-Event-ID` resumes are refused with the
  new `503 BIER004` until the instance is restarted. `channel=` streams are
  unaffected, and the admin `/ready` endpoint does not reflect the feed
  (#150) — `/ready/wal` does (#166, under Added).
- A schema reload revokes a live table subscription only on a confirmed
  privilege loss. A role that was dropped (`42704`) still revokes; any other
  database error during the re-check (a statement timeout, a cancelled query,
  a failover) now keeps the subscription for the next reload to re-check,
  instead of closing every subscriber of that role (#150).

### Fixed

- A client resuming with `Last-Event-ID` after a consumer restart was told
  `bier:reset` `history_evicted`; it now gets `stream_restarted`, the same
  reason the live stream announces. On resume, `history_evicted` is reserved
  for a cursor from the current stream that a table's ring buffer has since
  lost; it is also still pushed live for the tables of a transaction the ring
  buffer was momentarily unable to record (#150).
- A `Last-Event-ID` resume whose ring buffer died mid-replay crashed the
  request after its `200` was sent; it now degrades to a `bier:reset`
  `stream_restarted` (#150).
- The WAL consumer discards a partially assembled transaction as soon as the
  replication connection drops (and again on reconnect), instead of holding it
  on its heap for the whole outage or backoff (#150).
- A spread embed whose columns fed an aggregate leaked a raw PostgreSQL
  `42803` (`must appear in the GROUP BY clause`) to the client.
- A `select` shape a mutation could not render — an aggregate inside a to-many
  spread (`PGRST127`), a filter on an unselected embed (`PGRST108`), a related
  order on a to-many (`PGRST118`) — raised a `MatchError` and answered 500. The
  mutation paths now return the same 400 the read path does.
- Only PostgREST's five aggregate functions (`avg`, `count`, `max`, `min`,
  `sum`) are accepted in `select`. Any other name parsed as an aggregate and
  reached SQL as a function call, so `?select=id.pg_sleep()` invoked it once per
  row; it is now a 400 `PGRST100` select parse error, as upstream gives.
- `--ready` distinguishes an unparseable admin-server URL (`invalid url`) from a
  refused connection, instead of collapsing every transport failure into
  `connection refused`.
- `--dump-config` no longer comes back empty when the database is momentarily
  out of connection slots: the in-database config read retries a checkout the
  pool dropped as backpressure, up to the acquisition deadline. An endpoint
  nothing is listening on still fails immediately, now naming the host and port.
- Request text that is not valid UTF-8 — a query parameter whose percent-escape
  decodes to invalid bytes (e.g. `?channel=%e2%28%a1`), or a `text/csv` body
  whose header row carries them with no escaping at all — no longer crashes the
  error response it triggers: the stdlib `JSON` encoder rejects non-UTF-8
  binaries outright, and an unknown channel/table/column echoes the client's own
  (invalid) input back in `message`/`details`. `Bier.ErrorPayload` — the single
  choke point every error body serializes through — now scrubs invalid byte
  sequences, in keys and in nested `details` structures alike, before encoding,
  instead of letting the request answer a raw 500 (#142).
- "Perhaps you meant" hints are no longer withheld for long names. A flat
  64-byte cap on the name being matched bounded the cost of scoring it
  against the schema cache, but it counted bytes where the score counts
  characters, and was sized for the 0.75 gate of the table and function
  hints: at the 0.33 gate of PGRST200's relationship hint, a multi-byte name
  or one past 64 characters got no hint where PostgREST gives one. The bound
  is now derived from the score itself, which cannot exceed
  `shorter / longer`: a candidate that cannot reach the gate is skipped
  without scoring, and a name past `63 / gate` characters (84 or 190) is
  scored against nothing. No hint PostgREST would give is dropped (#163).
- An empty bearer token (`Authorization: Bearer ` with nothing after the
  scheme) answers 401 `PGRST301` again under Bandit 1.14.1 and later. Bandit
  now strips trailing whitespace from HTTP/1 header values (RFC 9110 §5.5),
  so the header arrives as a bare `Bearer`, which Bier read as no token at
  all and served as the anonymous role. A `Bearer` scheme with no token is
  now an empty token however it is spelled, as in PostgREST, whose
  `extractBearerAuth` never depended on the trailing space (case 1455).
- A nested *empty embed* inside a spread (`...processes(process_costs())`) now
  answers 400 `42703` like PostgREST, instead of silently contributing nothing.
  `generateSpreadSelectFields`'s `JsonEmbed` branch names one spread field per
  embedded relation unconditionally, never consulting the `rsEmptyEmbed` flag the
  non-spread path computes, so the projection references a column the LATERAL
  never projects. The nested empty *spread* spelling
  (`...processes(...process_costs())`) takes the other branch and is unaffected,
  still answering 200 (cases 11139/11140). Spread LATERALs are now named with
  PostgREST's deterministic `<parent>_<relation>_<depth>` `relAggAlias` formula
  (`Plan.hs` L541), which is what the `42703` message quotes back.
- An empty embed (`rel()`) whose relationship does not resolve now answers
  400 `PGRST200`, like any other embed, instead of 200 — or, nested in a
  spread, a phantom-column `42703`. PostgREST resolves every embed before it
  looks at the embed's select list (cases 11141–11144, #161).
- An embed's internal table alias is now PostgREST's `<table>_<depth>`, and a
  many-to-many embed reads its bare table, so an unknown column inside an
  embed names the same relation upstream's `42703` does
  (`column factories_1.banana does not exist`) instead of a counter-based
  name that changed with unrelated sibling embeds (cases 1531–1534, #162).
- The in-database config read no longer overshoots its own acquisition
  deadline. Two shapes escaped it. An endpoint that accepts the TCP connection
  but never completes the Postgres handshake ran to ~15s against a 10s budget:
  the retry loop gave up on time, but tearing down the wedged connection waited
  on its handshake, capped only by the pool supervisor's 5s child shutdown. And
  a server that completes the handshake and then stalls ran to ~60s, because
  db_connection reads `:timeout` and `:checkout_retries` from the call options,
  not from the pool's start options, so one query ran on the 15s default and
  was retried three more times. The read now derives every bound from the same
  budget, passes the remaining budget at the query call site, and tears the
  pool down with `:brutal_kill`; both shapes finish in ~10-12s. The error also
  leads with the time actually spent rather than the ~1s queue drop of the last
  checkout (#149).

### Conformance

- `spec/` bumped to `v16.0.0-suite.5`, which adds the 39
  spread/aggregate cases 11100–11138 and the four `--ready` health-check cases
  1745–1748, then the seven cases the upstream v16.0 → v16.2 re-sync ranked —
  `db-aggregates-enabled` via the in-database config source (1749), the
  resolved-empty spread projections (11139–11140), and PGRST200's fuzzy parent
  hint (1527–1530) — taking the tree to 812 cases. Upstream's own `PIN` stays at
  PostgREST v16.0; the one v16.2 drift the re-sync found (case 1711,
  `jwt-role-claim-key` validation) is recorded upstream, not folded. Cases 1771
  and 11125 are recorded as deliberate divergences (#122, #138); 11125 pins
  upstream's tolerance of an unbalanced trailing `)` in `select`, which Bier
  rejects with 400 `PGRST100`.
- `spec/` bumped to `v16.4.0-suite.2`, which moves the upstream pin
  from PostgREST v16.0 to **v16.4** and takes the tree from 812 to 832 cases:
  the deprecated JSPath `jwt-role-claim-key` (11700–11706, 11819–11821, with
  1711 rewritten to a value neither grammar accepts), `jwt-cache-max-entries`
  via the in-database source (11707), the root document of a mixed-case schema
  (1690 — Bier already compared schema names as text rather than through an
  unquoted `::regnamespace` cast, so it needed only its harness variant), the
  unresolvable empty embeds (11141–11144) and the alias an embedded `42703`
  names (1531–1534). All 827 active cases pass.

[pgrst-5171]: https://github.com/PostgREST/postgrest/pull/5171
[pgrst-5269]: https://github.com/PostgREST/postgrest/pull/5269

## v0.2.0 — 2026-08-23

### Added

- `db_prepared_statements` (PostgREST `db-prepared-statements`,
  `PGRST_DB_PREPARED_STATEMENTS`, default `true`): the hot-path statements —
  the auth preamble, reads, mutations, and RPC — are cached as named prepared
  statements on each pool connection, skipping the parse step when a query
  shape repeats. Set it to `false` behind a transaction-mode pooler such as
  PgBouncer (#127).

### Changed

- Typed filter values and RPC scalar arguments are now bound as parameters
  (`($n::text)::<type>`) instead of being inlined as escaped literals
  (`'<v>'::<type>`). The server-side coercion — and every error it can
  raise — is identical (PostgreSQL I/O-conversion casts), the conformance
  suite is byte-for-byte unchanged, and it matches the SQL PostgREST
  executes (`"id" = $1`). This is what makes the statement cache effective:
  requests differing only in their values now share one SQL text (#127).

### Fixed

- PGRST205/PGRST202 not-found errors (and their "Perhaps you meant" hints)
  now qualify the missing table/function with the request's active schema,
  matching real PostgREST (`Error.hs` builds `qi <> "." <> name` from the
  resolved profile). Previously area-mirror schemas were reported as
  `test.<name>` — an assumption the conformance suite's oracle disproved.
  Conformance `spec/` bumped to `v16.0.0-suite.3`, which pins the corrected
  behavior (cases 1360/1368/1373).

## v0.1.0 — 2026-08-18

First release. Bier serves a RESTful API generated at boot from PostgreSQL
introspection, reproducing the request/response behavior of
[PostgREST](https://postgrest.org) v16.0.

### The API surface

- Reads with the full PostgREST query grammar: `select` (columns, aliases,
  casts, JSON paths, computed columns, aggregates), horizontal filters and
  the operator set, logical trees (`and`/`or`, negation, nesting),
  quantifiers, ordering, `limit`/`offset` and `Range` pagination, and
  resource embedding (many-to-one, one-to-many, many-to-many, `!inner`,
  spread, aliases, disambiguation).
- Mutations — `POST` insert, `PATCH` update, `PUT` single-row upsert,
  `DELETE` — with `Prefer: return=`, `resolution=`, `missing=default`,
  `handling=strict` and `max-affected=`.
- `/rpc/<function>` calls over `GET`/`HEAD`/`POST`, rendering every routine
  return kind (scalar, composite, `SETOF`, `TABLE(...)`, `void`).
- Every request compiled into a **single parameterized SQL statement** whose
  response bodies are byte-identical to PostgREST's, row separators and
  embedded-JSON internals included.
- Content negotiation across `application/json`, `text/csv`,
  `application/geo+json` (relations, mutations, RPC and embedded reads,
  wherever PostGIS is installed), the `vnd.pgrst.object`/`array` variants
  with `nulls=stripped`, and `vnd.pgrst.plan`.
- `Prefer: timezone=<tz>` for per-request `timestamptz` rendering, including
  numeric UTC offsets.
- A generated OpenAPI document at the root, with per-role privilege
  filtering, an opt-in OpenAPI 3.0.3 emitter (`openapi_version: "3.0"`, a
  Bier extension), and `db_root_spec` to replace it wholesale.

### Authentication

- JWT verification through JOSE: HS256/384/512, plus RS/ES/PS/EdDSA from a
  JWK or JWK Set, with the algorithm family decided by the key's shape rather
  than the token's `alg` header.
- Role switching and request-scoped GUCs (`request.jwt.claims`, headers,
  cookies, `app.settings.*`), applied as a single batched
  `SELECT set_config(…)` statement per request — one database round trip
  for the whole preamble, the same shape PostgREST executes.
- `jwt_role_claim_key` as an [RFC 9535][] JSON Path into the claims,
  `jwt_secret_is_base64`, `jwt_aud`, and a per-instance verification cache.
- `db_pre_request`, run inside the request transaction before the main query.

### Operations

- Multiple named instances per BEAM node, each with its own configuration,
  connection pool, runtime-built router, and Bandit server.
- Schema-cache reload over `LISTEN`/`NOTIFY` and `Bier.reload_schema_cache/1`;
  a failed reload leaves the previous snapshot serving.
- Standalone operation with no host application: PostgREST-compatible
  `PGRST_*` environment variables, a config-file parser, the in-database
  (`ALTER ROLE … SET pgrst.*`) configuration source, a `bier` escript with
  `--dump-config`/`--example`, a `mix release` target, and a Dockerfile.
- Observability: `:telemetry` events for requests, schema-cache loads, pool
  status, JWT cache and SSE; an Apache-combined access log gated by
  `log_level`, with optional `log_query`; `Server-Timing`; a trace-header
  passthrough; and `/live` + `/ready` on an optional admin listener.
- Query cancellation at the PostgreSQL backend when the HTTP client
  disconnects (`cancel_on_disconnect`, on by default) — something PostgREST
  cannot do.

### Beyond PostgREST

- **Realtime events**: a config-gated SSE endpoint bridging Postgres
  `LISTEN`/`NOTIFY` to browsers (`events_channels`, `events_path`,
  `events_heartbeat_interval`). PostgREST has no equivalent.
- **`Vary: Origin`** on CORS responses that echo the request's `Origin`, which
  upstream omits.
- **RFC 4180 CSV quoting**, where upstream emits malformed CSV for values
  containing quotes or newlines.
- **`Server: bier/<version>`** and an OpenAPI `info.version` reporting Bier's
  own version. The PostgREST dialect is advertised through the document's
  `externalDocs` instead.

The README's "Deliberate divergences from PostgREST" section is the
authoritative list; everything else is intended to match upstream byte for
byte.

[RFC 9535]: https://www.rfc-editor.org/rfc/rfc9535
