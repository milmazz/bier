# Open bugs: plan index

Written 2026-12-01 against `main` at `c7df69d` (the merge of #194).

This index covers every open issue that describes a defect: #190, #191, #192,
#193, #195, #196, #197, #198, the test gaps in #199, and what #194 left open in
#180, #182, #183, #184 and #185. The work is split into five plans, one per
area of the code, so that each can be executed, reviewed and merged on its own.

Three kinds of item are in the issues, and they are handled differently:

- **A defect with a known fix** is a task in one of the five plans.
- **A question only the maintainer can answer** is listed under
  [Decisions needed](#decisions-needed). No plan has a task for it. Once it is
  answered, it becomes a task in the plan named beside it.
- **An item nobody could produce a failing test for, or whose fix is a design
  change,** is listed under [Not planned](#not-planned) with the reason.

The plans were written by reading `main` and the PostgREST v16.6 source. No
test in them has been run yet: every "expected failure" is a prediction, and
the first step of each task is to check it.

## Plans and order

| Order | Plan | Issues | Starts after |
|---|---|---|---|
| 1 | [JSON body fidelity](2026-12-01-json-body-fidelity.md) | #192; the "Arguments" item of #196 | — |
| 2 | [Calls](2026-12-01-calls-followups.md) | #191; the rest of #196; the "Calls" items of #193 | plan 1 |
| 3 | [Reads and writes](2026-12-01-reads-writes-followups.md) | #190; #198; the "Requests" and "Writes" items of #193; the planned-count item of #199 | plans 1 and 2 |
| any | [Auth, boot and CORS](2026-12-01-auth-boot-followups.md) | #195; the "CORS" and "Standalone server" items of #193; three items of #199 | — |
| any | [Realtime](2026-12-01-realtime-followups.md) | #197; the "Realtime" items of #193; four items of #199 | — |

Plan 1 goes first because it changes how a JSON request body reaches SQL, and
both the call path (`lib/bier/rpc.ex`) and the write path
(`lib/bier/mutation.ex`) are built on that. Plans 2 and 3 are written against
the code as plan 1 leaves it.

Plan 2 goes before plan 3 because both change the 416 response, the final
`SELECT` of a read in `lib/bier/query_executor.ex`, and `lib/bier/guc.ex`.
Plan 3 names what it expects plan 2 to have left, under "Order and rebase".

The auth and realtime plans share no code with the other three or with each
other, so they can run at any time, including in parallel with plans 1–3. All
five add entries to `CHANGELOG.md`, and several edit
`docs/guides/configuration.md` or `docs/guides/api.md`, so expect small merge
conflicts there.

Each plan is one branch and one pull request. Every plan carries the same
"Global Constraints" section; the two that matter most are that nothing under
`spec/`, `test/support/` or `test/conformance/` is edited, and that every fix
starts from a test that was run and seen to fail.

The plans have 4, 10, 10, 11 and 6 tasks, in the order of the table.

## Where a plan departs from its issue

Reading the code and upstream's source showed that some fixes the issues
suggest are wrong, or change more than the issue says. Each of these is a
choice you may overrule; the plan named has the reasoning.

| Issue | What the issue says | What the plan does |
|---|---|---|
| #192 | Values keep their text | Also four behavior changes toward upstream: a non-array value for a `VARIADIC` parameter is a 400 `22P02`; a key written twice is its last value; `PATCH` with `[]` and `?columns=` changes no row; a `PUT` that does not write exactly one row is a 400 `PGRST115`. (JSON plan, "Review Focus") |
| #191 | Remove the composite exclusion | Replaces it with upstream's `callable` rule. Only a function with a *named* composite parameter becomes a routine; removing the exclusion outright would add five paths to the `test` OpenAPI document. A same-named routine sharing that argument name becomes a 300 `PGRST203`. (Calls, Task 3) |
| #196 | An empty body when a media handler returns no rows | A set-returning function is not a media handler upstream, so it becomes an ordinary call answering a JSON array. Such a function answers its first row as bytes today. (Calls, Task 8) |
| #196 | Validate a `PGRST` raise's headers | Answers 500 `PGRST121` for a header that cannot be sent, which is a Bier choice, and for a value that is not a JSON string, which is upstream's rule. `{"X-Count": 1}` is sent as a header today. (Calls, Task 7) |
| #193 | A fallback count for an empty call page | One statement with a CTE, as upstream. A second statement would call a `VOLATILE` routine twice. (Calls, Task 5) |
| #198 | Keep the first/last rule for a doubly named embed's limit and order | The value given under the alias wins, because the parsed plan no longer knows request order. (Reads and writes, Task 2) |
| #195 | A boot error "or at least a warning" for a keyless JWK Set | A boot error. Also: the db_connection bound is raised to 2.10.3, the whole `ssl` value is hidden from `inspect/1`, and `PGSSLMODE` is honored when `db-uri` names no `sslmode`, which can turn TLS on for a deployment that has the variable set. (Auth, Tasks 2, 5, 6, 8) |
| #193 | A bare `OPTIONS` is not a CORS request | Blocked on decision 17. (Auth, Task 7) |
| #197 | Clear the backoff after `max(5s, 2 × backoff)` | That rule never damps the issue's own example. The plan keeps stream starts an interval apart (500 ms doubling to 30 s) until a stream has run for a minute. (Realtime, Task 3) |
| #199 | `exp = now - 25` for the expiring token | `now - 26` with an explicit 8 s read deadline; `- 25` puts the expiry on the read's own 5 s deadline. (Realtime, Task 6) |

## Tasks that may be dropped

These start from an item an issue marks unverified, or one that was only
traced by reading. Each begins with a reproduction; if that passes on
unmodified code, the task ends in a comment on the issue.

- Calls, Task 9: a `*/*`-domain function requested with a specific `Accept`.
- Reads and writes, Tasks 2 and 3: the doubly named embed, and the empty-page
  count for GeoJSON and `count=estimated`.
- Auth, Tasks 10 and 11: the default database of the two standalone
  connections, and the executable's exit on a failed bind.
- Realtime, Task 4: the acknowledged LSN. Its reproduction is a manual
  `pg_ctl stop -m fast` against a throwaway container, not a test.
- Realtime, Task 2 is kept although no execution was found that produces a
  stale retry message: the crash is real once such a message exists, so the
  plan makes the invariant explicit and tests it at callback level.

## Decisions needed

None of these is planned. Each entry gives the question, the options, and a
recommendation.

### Writes and schema selection (#180)

1. **A write falls back to `Accept-Profile` when `Content-Profile` is absent.**
   PostgREST reads only `Content-Profile` on `POST`/`PATCH`/`PUT`/`DELETE`, so
   `POST /items` with `Accept-Profile: v2` writes the default schema's `items`
   there and `v2.items` here. Removing the fallback fails the write cases of
   every non-default conformance area, because `test/support/http_case.ex`
   sends only `Accept-Profile`. `spec/HARNESS.md` §3 step 4 says a harness must
   send `Content-Profile` on writes, so the harness is the part that departs
   from the contract.
   - (a) Edit `Bier.HttpCase` to send `Content-Profile` on writes, then remove
     the fallback. This is an edit to a frozen file, so it needs your approval.
   - (b) Keep the fallback and document it as a Bier extension.

   Recommendation: (a). A write that lands in a different schema than it does
   upstream is the kind of divergence a migration does not notice.
2. **`@profile_aliases ~w(headers multi)`** now applies only where
   `db_profile_default` is set. Removing it needs the conformance instance to
   declare those labels itself, which is the same kind of harness edit.
   Recommendation: decide together with item 1.

### JWT keys (#182)

3. **A text `jwt_secret` verifies HS384 and HS512 as well as HS256.** PostgREST
   allows HS256 only for a text secret. Narrowing it refuses tokens that verify
   today. Recommendation: keep, and say so in the configuration guide.
4. **A key without a `kid` is tried for a token that names one.** jose-jwt
   refuses that pairing, which under a text secret refuses every token that
   carries a `kid`. Recommendation: keep. The auth plan adds the missing test
   for the present behavior (#199), so changing the answer later means changing
   that test.

### Requests without auth (#183)

5. **With neither `jwt_secret` nor `db_anon_role`, every request runs as the
   connecting role.** A boot warning and the documentation are in place since
   #194. The open question is whether this mode should need an explicit
   option. Recommendation: make it opt-in in the next release that already
   has breaking changes, not before.
6. **Without auth, a relation `GET` runs with no transaction, so it is not
   read-only.** With auth configured it is. Closing the gap costs one
   `BEGIN`/`COMMIT` round trip on every unauthenticated read. Recommendation:
   keep as documented, and revisit with #128 (pipelining the request
   transaction), which removes the cost.

### Boot and the schema cache (#184)

7. **`db_channel` containing a `"`.** Not a bug at the locked Postgrex 0.23.0;
   `mix.exs` allows `~> 0.20`. Either raise the lower bound and drop the
   `events_channels` "no double quotes" rule, or keep both. Recommendation:
   keep both.
8. **Introspection in one `REPEATABLE READ READ ONLY` transaction.** Stronger
   than upstream, which runs `READ COMMITTED READ ONLY`. Recommendation: do it.
   It is small, and it removes a class of half-applied-migration snapshots.
9. **A `NOTIFY` sent before the first `LISTEN` is lost.** The same window
   exists upstream. Closing it costs one more introspection per boot and
   changes `test/bier/schema_cache_reload_test.exs`. Recommendation: accept the
   window.
10. **Concurrent schema cache reloads.** No failing test could be written
    without adding a seam between "introspect" and "swap". Recommendation:
    defer until there is a report.

### Realtime (#185)

11. **One `bier:reset` per restarted stream, not per outage.** Restarts are
    damped (500 ms doubling to 30 s). Recommendation: accept. The realtime plan
    changes when the backoff clears (#197), which lowers the number of resets
    for a feed that fails slowly.
12. **The oldest supported PostgreSQL.** `Bier.Wal.Authorize` rechecks with
    `pg_has_role(…, 'MEMBER')`, which is true for a membership the role cannot
    `SET ROLE` to. `'SET'` exists from PostgreSQL 16. CI runs 15 to 18.
    Options: make 16 the floor and use `'SET'`, or keep 15 and choose the
    privilege by server version. Recommendation: choose by server version.
13. **Replication granted through role membership** (RDS `rds_replication`).
    The boot preflight requires `rolreplication OR rolsuper`, which is the
    stock server's rule. Options: also accept membership in a configurable
    role, or make the preflight a warning. Recommendation: a configurable role.
14. **`table=` with a token whose role cannot be assumed is a 403 `42501`**,
    where every other table refusal on the endpoint is the same 404.
    Recommendation: keep. It agrees with `GET /<table>` for the same token.
15. **The resume cursor's format changed** (`X/Y.N@<system id>:<timeline>`) and
    is already merged. A v0.4.0 node handed a new cursor starts at the live
    head with no reset, which matters only in a rolling upgrade.
    Recommendation: ship it and say so in the upgrade notes.

### From the #194 description

16. **Foreign keys between two exposed schemas embed here and not upstream.**
    Recommendation: keep, and document as a Bier extension.
17. **The application's `OPTIONS` answer carries no
    `Access-Control-Allow-Origin: *`.** Upstream's `respondInfo` always sends
    it. This one blocks a planned task: #193 asks that a bare `OPTIONS` (an
    `Origin`, no `Access-Control-Request-Method`) stop getting the CORS plug's
    headers, as upstream's middleware does. Today that plug is the only thing
    that lets a browser read an `OPTIONS` answer. Removing it without adding
    the `*` leaves no instance whose `OPTIONS` a browser can read.
    - (a) Add the `*` to the `OPTIONS` answer and take the plug's headers off
      a bare `OPTIONS`. Full parity. An origin outside the allow-list can then
      read `Allow`, as it can upstream.
    - (b) Change neither, and close the #193 item as a kept divergence.

    Recommendation: (a). The answer holds only the `Allow` header, which is
    not worth protecting from other origins. Task 7 of the auth plan is marked
    blocked until this is answered.

## Not planned

| Item | Issue | Why |
|---|---|---|
| A status update on a timer | #185 | Answering every keepalive fixed both cases that could be produced. |
| Re-running authorization after a subscriber registers | #185 | No test could produce the race. |
| A table stays `:wrapped` after an oversized transaction until its next write | #185 | Reported only; no wrong output follows from it. |
| `/ready/wal` cannot see a feed that is alive but not streaming | #185 | Needs a liveness signal the consumer does not have; a feature, not a fix. |
| `Bier.JwtCache` keys base64 variants of one token separately | #182 | Costs a cache entry, never a wrong answer. |
| The "Retrying." in the `PGRST002` text | #184 | Pinned by `spec/`; the guide says Bier does not retry. |
| Fail-fast when PostgreSQL is unreachable at boot | #184 | Deliberate, and documented since #194. |
| Detecting a publication dropped under a running feed on PostgreSQL 18+ | #197 | No signal reaches the consumer. A timer check is cheap, but closing subscribers on it changes the contract for PostgreSQL 17 and older, where a drop-and-recreate heals by itself. The realtime plan pins and documents the existing remedy, a schema reload. |
| A crash of the listener `DynamicSupervisor` costs two instance restarts | #193 | The documented mechanism. A fix restructures the instance's supervision tree. |
| A `channel=` subscription takes a pool checkout before its parameters are validated | #193 | The checkout is #194's fix. Validating first would let a token that `db-pre-request` refuses probe the channel allow-list. |
| Two back-to-back transactions near `events_max_tx_events` disconnect a reading subscriber | #193 | The mark is the documented bound; any fixed mark has the same counterexample. |
| `key_ops` is ignored | #195 | Upstream's jose-jwt ignores it too. The auth plan pins and documents it. |

## Found while planning, in no issue

The planners met these while reading upstream. None is in a plan. Each was
read, not run, unless it says otherwise.

- **A call's array body whose elements do not share their keys** is a 400
  `PGRST102` upstream; Bier binds the first element.
- **A function with one unnamed `json` parameter, given a scalar body or an
  array of non-objects:** upstream hands it `[]` for the first and refuses the
  second; Bier hands over the body, and an existing test asserts that.
- **`PUT` under `Prefer: missing=default`** applies defaults here; upstream's
  PUT never does.
- **A `POST` body key that names no parameter of a `SETOF <relation>`
  function** is tolerated here; upstream answers 404.
- **`Accept: */*` on a function returning a specific media-type domain** runs
  the handler here; upstream answers JSON.
- **A `PGRST` raise whose `DETAIL` has no `headers`, or a non-integer
  `status`,** is a `PGRST121` upstream; Bier is lenient.
- **Trigger functions** are listed as routines here; upstream excludes them.
- **A media-type domain over `text`:** the handler statement casts to `bytea`,
  which reads backslash escapes.
- **The 416 boundary:** upstream refuses a range when `lower > total`, Bier
  when `offset >= total`. No conformance case pins the equal case.
- **`count=estimated` with `db-max-rows` unset** is `max(exact, planned)`
  upstream; Bier uses the exact count.
- **An empty page with a known total** is a 200 here where upstream's
  `rangeStatusHeader` gives 206.
- **`PS256`/`PS384`/`PS512` tokens** verify here; jose-jwt's `canDecodeJws`
  has no case for them, so upstream appears to refuse them. Only `Jwk.hs` was
  read.
- **The standalone server's application-env `username` and `password`** do not
  reach the in-database configuration read, so it and the pool can connect as
  different roles.

## Out of scope

These open issues are not defects and are in no plan: #186 (documentation),
#187 (tests and CI), #189 and #128 (performance), #42 (the three pending
`status_text` cases) and #138 (a deliberate divergence).
