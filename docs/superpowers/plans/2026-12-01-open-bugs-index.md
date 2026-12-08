# Open bugs: plan index

Written 2026-12-01 against `main` at `c7df69d` (the merge of #194).

This index covers every open issue that describes a defect: #190, #191, #192,
#193, #195, #196, #197, #198, the test gaps in #199, and what #194 left open in
#180, #182, #183, #184 and #185. The work is split into five plans, one per
area of the code, so that each can be executed, reviewed and merged on its own.

Covering an item does not mean fixing it. Three items of #184 are only listed,
under [Not planned](#not-planned), because no fix was designed for them here;
#184 stays open for those.

Three kinds of item are in the issues, and they are handled differently:

- **A defect with a known fix** is a task in one of the five plans.
- **A question only the maintainer can answer** is listed under
  [Decisions needed](#decisions-needed). No plan acts on an answer that has
  not been given. Two decisions touch a planned task: 17 holds back most of
  Task 7 of the auth plan, and 18 is about the statement Task 2 of plan 1
  writes. The others have no task yet; once one is answered, the work becomes
  a task in the plan that owns the code, or a plan of its own.
- **An item nobody could produce a failing test for, one whose fix is a design
  change, or one this pass designed no fix for** is listed under
  [Not planned](#not-planned) with the reason.

The plans were written by reading `main` and the PostgREST v16.6 source. No
test in them has been run yet: every "expected failure" is a prediction, and
the first step of each task is to check it. The rules for running them are
under [Executing these plans](#executing-these-plans).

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

The auth and realtime plans share no file under `lib/` or `test/` with the
other three or with each other, so they can run at any time, including in
parallel with plans 1–3. `CHANGELOG.md` is the one file all five plans edit:
each adds to `## Unreleased`, so the two independent plans conflict there and
nowhere else. `docs/guides/configuration.md` is edited only by the auth plan
and `docs/guides/realtime_events.md` only by the realtime plan;
`docs/guides/api.md` and `docs/injection_safety.md` are edited only inside the
sequential three. One answer changes this: under option (a) of decision 17,
Task 7 of the auth plan also edits `lib/bier/plugs/action_controller.ex`,
which Task 1 of plan 3 edits.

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
| #192 | Values keep their text; CSV and form bodies keep the current path | More than the fix, all of it toward upstream; the plan has the whole list under "What a client can see change". A non-array value for a `VARIADIC` parameter is a 400 `22P02`, and a JSON string for one is read as an array literal; a key written twice is its last value; `PATCH` with `[]` and `?columns=` changes no row; a `PUT` that does not write exactly one row is a 400 `PGRST115`; a JSON `null` for a `json` or `jsonb` column is SQL NULL, where it was stored as the JSON value `null`; under `missing=default` every listed default is computed for every element, where it was computed only for an element without the key, so a `nextval` default advances once per element; every element of an array body is read by `json_to_recordset`, also the ones a `PUT` or a `PATCH` does not use, so one whose value does not cast is a 400. And CSV and form bodies do not keep the current path: their rows are encoded once and read by the same statement. (JSON plan, "Decisions") |
| #191 | Remove the composite exclusion | Replaces it with upstream's `callable` rule. Only a function with a *named* composite parameter becomes a routine; removing the exclusion outright would add five paths to the `test` OpenAPI document. A same-named routine sharing that argument name becomes a 300 `PGRST203`. (Calls, Task 3) |
| #196 | An empty body when a media handler returns no rows | A set-returning function is not a media handler upstream, so it becomes an ordinary call answering a JSON array. Such a function answers its first row as bytes today. (Calls, Task 8) |
| #196 | Validate a `PGRST` raise's headers | Answers 500 `PGRST121` for a header that cannot be sent, which is a Bier choice, and for a value that is not a JSON string, which is upstream's rule. `{"X-Count": 1}` is sent as a header today. (Calls, Task 7) |
| #196 | Unverified: a `*/*`-domain function requested with a specific `Accept` may be a 406 | More than the comparison the issue points at: correcting it alone would hand the function requests it must not answer (a plan, the singular object) and break every such function whose domain is not over `bytea`. The task picks and renders the function's handler as upstream does (`negotiateContent`, `customFuncF`), and a client can see five things change. A `*/*`-domain function answers every accepted type but the vendored ones, so `Accept: application/json` or `text/csv` gets the value itself where it gets the JSON or CSV rendering today. A function returning a domain named after one media type (`"text/x-note"`) answers a request for that type, as that type, where the task reads today's answer as a 406. The same function no longer answers `Accept: */*` or a request with no `Accept`: that becomes the JSON rendering, where today it is the bytes as `application/octet-stream`. This is the one change here that the review of these plans added and nobody asked for; by the plan's reading upstream's own source has a `FIXME` on that behavior. To keep today's answer, say so before plan 2 starts: it is one clause of `served_by/3`, one test and one "Upgrading" sentence. A call with a `select` parameter is never answered by the function. The body is the value in the form of the domain's base type (text for a domain over `text`, `json` or `jsonb`), which adds a field, `ret_base_type`, to every routine in the schema cache. (Calls, Task 9) |
| #196 | A 416 drops the routine's `response.headers` and `response.status` | The headers are added, and a status the routine set replaces the 416: the answer is, for example, a 202 whose body is still the `PGRST103` range error, which is what upstream's `overrideStatusHeaders` gives. (Calls, Task 6) |
| #193 | A call has no fallback count like `run/5`'s for an empty page; upstream counts over the source CTE | The CTE, and not `run/5`'s remedy: a second statement would call a `VOLATILE` routine twice. Every counted call gets the new statement, not only one whose page is empty. If the task's reading on unmodified code shows what it predicts, a counted `limit=0` call also starts running its routine, once, where today it returns without running it; for a `VOLATILE` routine called by `POST` that is a write that starts happening. (Calls, Task 5) |
| #193 | A required `VARIADIC` parameter left out is a 404 `PGRST202` | Also the OpenAPI document marks a `VARIADIC` parameter that has no default as `required`: upstream's `is_required` feeds both, and Bier's two predicates change together. (Calls, Task 1) |
| #193 | `response.status = '202 Accepted'` is read as its leading decimal | Also a signed value is refused: `'+202'` is a 500 `PGRST112` where it is a 202 today, because upstream's `decimal` reads unsigned digits only. Both halves reach writes too: `Bier.Mutation` reads the `response.status` a trigger set through the same parser. (Calls, Task 4) |
| #193 | A column name may start with a digit or hold a non-ASCII letter | Also `$`, and the same for aliases, embedded relations and related orders, which share upstream's parser. Every codepoint from `0x80` up is taken as a letter, which is looser than upstream's Unicode `letter`: a name holding a non-letter such as `—` parses, and the client gets PostgreSQL's unknown-column error `42703` where upstream answers 400 `PGRST100`. (Reads and writes, Task 5) |
| #198 | Keep the first/last rule for a doubly named embed's limit and order | The value given under the alias wins, because the parsed plan no longer knows request order. Today it is whichever name sorts last. There is a second half, for nested embeds, where neither colliding path need be the canonical one: the path that is canonical at the first segment where they differ wins. That rule is Bier's own; upstream has none. (Reads and writes, Task 2) |
| #193 | A query parameter with no `=` is dropped from the filters | Also an empty segment, from a trailing `&` or a `&&`, which is a pair with no `=` and an empty key. The task predicts such a request is a 400 today and accepted after; if its test shows it is accepted already, nothing changes there. (Reads and writes, Task 6) |
| #193 | `missing=default` gives an omitted identity column its sequence value instead of NULL | Two consequences of where the default is evaluated, the statement plan 1 leaves: a sequence value is taken for every element, the ones that name their own id included, so such a request leaves gaps; and, if the task's third test holds, the request's role needs `USAGE` on the sequence even when every row names its id. The second is predicted from PostgreSQL's privilege rule and not run; if the test shows a 201, the task drops every mention of it. (Reads and writes, Task 8) |
| #195 | A boot error "or at least a warning" for a keyless JWK Set | A boot error. Also: the db_connection bound is raised to 2.10.3, the whole `ssl` value is hidden from `inspect/1`, and `PGSSLMODE` is honored when `db-uri` names no `sslmode`, which can turn TLS on for a deployment that has the variable set. (Auth, Tasks 2, 5, 6, 8) |
| #193 | A bare `OPTIONS` is not a CORS request | Blocked on decision 17, except the task's Step 1, the #199 rename of a test, which does not depend on the answer and is done in every state. Under answer (a) the task also adds the `*` to the application's `OPTIONS` answer, which #193 does not ask for. (Auth, Task 7) |
| #197, #199 | Carry the epoch in the `stream_restarted` reset; test the epoch re-read on `stream_restarted` | Every reset carries the epoch: the message is `{:bier_wal_reset, reason, epoch}` for `transaction_too_large` and `history_evicted` as well as `stream_restarted`, and no clause for the two-element shape is kept. The epoch a new subscriber needs before any reset is read from the Buffer's `Bier.Registry` entry instead of by a call to the Buffer, which adds two functions, `Bier.Registry.fetch_value/2` and `put_value/3`; the task documents them as public unless you say otherwise. The re-read #199 wanted tested is removed; the tests cover the epoch a reset carries instead. (Realtime, Task 1) |
| #197 | Clear the backoff after `max(5s, 2 × backoff)` | That rule never damps the issue's own example. The plan keeps stream starts an interval apart (500 ms doubling to 30 s) until a stream has run for a minute. (Realtime, Task 3) |
| #197 | Try one manual `pg_ctl stop -m fast`; if the shutdown waits, acknowledge `wal_end` | The code changes on a different observation: an automated test on a live slot that shows the server holding a flushed position one byte past the one it sent. If that reproduces, `wal_end` is acknowledged whether or not the fast shutdown was tried, and whether or not it waited; the manual run decides only one changelog sentence. (Realtime, Task 4) |
| #199 | `exp = now - 25` for the expiring token | `now - 26` with an explicit 8 s read deadline; `- 25` puts the expiry on the read's own 5 s deadline. (Realtime, Task 6) |

## Tasks that may be dropped

A task is on this list when its issue marks the item unverified, or when the
task's own text says its reproduction may pass on unmodified code. Each begins
with that reproduction; if it passes, the task, or the part of it named here,
ends in a comment on the issue. A passing test in any task that is not on this
list is a reason to stop, not to drop: see
[Executing these plans](#executing-these-plans).

- JSON body fidelity, Task 2, one test only: a string for a parameter whose
  type is a domain over `json` or `jsonb` (the #196 item, which the issue has
  "from reading; not run"). If that test passes, it and its two fixtures are
  deleted and the rest of the task goes on.
- Calls, Task 9: which requests a function returning a media-type domain
  answers. Its reproduction run has three outcomes, which the task's Step 2
  spells out. The task is dropped only when three of its tests pass on
  unmodified code: the `*/*` domain under a specific `Accept` (the #196
  item), a specific domain asked for its own type, and a specific domain
  asked with `Accept: */*`. The last is predicted to fail whatever the
  issue's item does, so expect the task to stay. If only the first passes,
  the task goes on and comments on #196 that its item did not reproduce.
- Reads and writes, Task 2: the doubly named embed.
- Reads and writes, Task 3, Steps 3 and 4 only: the empty-page count for
  GeoJSON and `count=estimated`. Step 5, the #199 assertion on the planned
  count query, is done either way.
- Auth, Tasks 10 and 11: the default database of the two standalone
  connections, and the executable's exit on a failed bind.
- Realtime, Task 4: the acknowledged LSN. Its reproduction is an automated
  test on a live slot (`test/bier/wal/standby_status_test.exs`), which polls
  `pg_stat_replication` until the flushed position the server holds equals
  the one it sent. If that passes on unmodified code, the task is dropped.
  The manual `pg_ctl stop -m fast` against a throwaway container is still in
  the task, but it decides only what the changelog says about shutdown.

Two that are not on the list:

- Calls, Task 7. #196 has the item "from reading; not run", but the task has
  no branch for a passing test, and the function it reads
  (`Bier.PgError.pgrst_headers/1`) passes every pair on through `to_string/1`.
  If its test passes, stop and report.
- Realtime, Task 2 is kept although no execution was found that produces a
  stale retry message: the crash is real once such a message exists, so the
  plan makes the invariant explicit and tests it at callback level.

## Decisions needed

No plan acts on any of these. Each entry gives the question, the options, and
a recommendation where the facts support one. Decision 17 holds back most of
a planned task, and decision 18 is about a task that is planned; each says so.

### Writes and schema selection (#180)

1. **A write falls back to `Accept-Profile` when `Content-Profile` is absent.**
   PostgREST reads only `Content-Profile` on `POST`/`PATCH`/`PUT`/`DELETE`, so
   `POST /items` with `Accept-Profile: v2` writes the default schema's `items`
   there and `v2.items` here. Removing the fallback fails the write cases of
   every non-default conformance area, because `test/support/http_case.ex`
   sends only `Accept-Profile`. `spec/HARNESS.md` §3 step 4 says a harness must
   send `Content-Profile` on writes, so the harness is the part that departs
   from the contract.

   `OPTIONS` is part of the question. `request_profile/1`
   (`lib/bier/plugs/action_controller.ex`) has two branches, `GET`/`HEAD` and
   everything else, so an `OPTIONS` is resolved like a write: `Content-Profile`
   first, then `Accept-Profile`. Upstream reads `Accept-Profile` on `OPTIONS`
   (`getSchema`, `ApiRequest.hs`: only the four write methods read
   `Content-Profile`), and `spec/HARNESS.md` has a harness send `Accept-Profile`
   there. Today the fallback is what makes an `OPTIONS` with `Accept-Profile`
   resolve as it does upstream, and Bier also honors a `Content-Profile` on
   `OPTIONS`, which upstream ignores.
   - (a) Edit `Bier.HttpCase` to send `Content-Profile` on writes, then remove
     the fallback. This is an edit to a frozen file, so it needs your approval.
     `OPTIONS` has to move to the `Accept-Profile` branch in the same change:
     with the fallback gone and `OPTIONS` left in the write branch, an
     `OPTIONS` carrying only `Accept-Profile` would resolve to the default
     schema. Moving it also ends the `Content-Profile`-on-`OPTIONS` divergence.
   - (b) Keep the fallback and document it as a Bier extension. `OPTIONS`
     stays as it is, including the `Content-Profile` it honors, unless it is
     moved to the `Accept-Profile` branch on its own, which this option allows
     and does not need.
   - (c) Keep the fallback only where `db_profile_default` is set, as #194
     did for `@profile_aliases` (item 2). No frozen file is edited: the
     conformance instance sets that option
     (`test/support/conformance_server.ex`), and it is a Bier-only option
     that the configuration guide lists as library-only, with no `PGRST_*`
     setting behind it. What it fixes: on
     every instance that does not set the option, a write reads only
     `Content-Profile`, as upstream. What it does not fix: an instance that
     sets the option keeps the divergence; the conformance suite still never
     sends `Content-Profile` on a write, so the upstream rule is pinned only by
     tests outside it; and the harness still departs from `spec/HARNESS.md`.
     `OPTIONS` moves to the `Accept-Profile` branch, as under (a).

   Recommendation: (a). A write that lands in a different schema than it does
   upstream is the kind of divergence a migration does not notice. If the edit
   to the frozen file is not wanted, (c) gives a deployment upstream's answer
   without it and leaves the harness as it is; (b) is the only one of the
   three that keeps the divergence for every instance. That removing the
   fallback fails the write cases is a prediction from reading the harness;
   nothing was run.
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
   #194. Upstream has no such mode: the role is the token's claim or
   `db-anon-role`, and with neither it answers 401 `PGRST302`, "Anonymous
   access is disabled" (`parseClaims`, `Auth/Jwt.hs`). The open question is
   whether this mode should need an explicit option. Recommendation: make it
   opt-in in the next release that already has breaking changes, not before.
6. **Without auth, a relation `GET` runs with no transaction, so it is not
   read-only.** With auth configured it is. Closing the gap wraps every
   unauthenticated read in `BEGIN` / `SET TRANSACTION` / `COMMIT`: three more
   round trips, by the comment above `read_mode/1`
   (`lib/bier/query_executor.ex:110-119`). Recommendation: keep as
   documented, and revisit with #128 (pipelining the request transaction),
   which removes the cost.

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
    Recommendation: ship it and say so in the upgrade notes. The second half
    is already done: "Upgrading from 0.4" in `CHANGELOG.md` has a bullet on
    the `id:` of a table event that tells an operator to finish upgrading
    every node first. What is left is the yes or no to the format itself.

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
      read `Allow`, as it can upstream. Two consequences:
      - An existing test flips. "an origin outside the allowlist" in
        `test/bier/cors_preflight_test.exs` (lines 108-114 at `c7df69d`)
        refutes `access-control-allow-origin` on the 200 `OPTIONS` answer for
        `/items`; with the `*` that header is there. Task 7 rewrites the
        test in its Step 5.
      - The `*` is sent from `respond_info/2` in
        `lib/bier/plugs/action_controller.ex`, which Task 1 of plan 3 also
        edits (`handle_get/4`). The auth plan then shares one file with plan
        3 and is no longer independent of it: whichever merges second
        rebases, in different functions of that file.
    - (b) Change neither, and close the #193 item as a kept divergence. Task
      7 then only records the divergence, in the README and the plug's
      moduledoc (its Step 12), and the skipped test for the #193 item stays
      skipped.

    Recommendation: (a). The answer holds only the `Allow` header, which is
    not worth protecting from other origins. The #194 description recommended
    leaving this alone, for the reason that with an allow-list configured it
    would not send `*` to other origins. That looked at the header alone.
    Taken with the #193 item, which takes the plug's headers off a bare
    `OPTIONS`, leaving the `*` out means no `OPTIONS` answer a browser can
    read, and what the `*` exposes is the list of methods.

    Task 7 of the auth plan is blocked until this is answered, except its
    Step 1, the #199 rename of a test in `cors_preflight_test.exs`, which
    does not depend on the answer and is done in every state.

### From the review of these plans

18. **Plan 1 writes each argument of a JSON-body call as a scalar subquery,
    and PostgreSQL does not inline a set-returning function whose arguments
    contain one.** Task 2 of the JSON body fidelity plan renders an argument
    as `"a" => (SELECT "a" FROM json_to_record(($1::text)::json) AS _("a"
    <type>))`, so that `build_call_args/1` keeps returning one argument string
    for every place Bier renders a call: three positions in SQL, built by
    four functions (the plan names them under "Known cost" in its Decisions).
    `inline_set_returning_function`
    (`src/backend/optimizer/util/clauses.c`, `REL_17_STABLE`) returns without
    inlining when `contain_subplans` finds a sub-select in the arguments. So
    for `POST /rpc/<fn>` with a JSON body, where `<fn>` is an SQL function the
    planner could inline, the function runs as written and the request's
    filters are applied to its result instead of being pushed into its query.
    Today a scalar value in the body is `($n::text)::<type>`, a cast of a
    parameter, and upstream's argument is a column of one joined item,
    `LATERAL fn("a" := pgrst_body."a")` (`callPlanToQuery`,
    `Query/QueryBuilder.hs`); neither holds a sub-select. Today's exception is
    a structured value, or any value for a `json`/`jsonb` parameter, which
    Bier already writes as a subquery since #176. Each argument's subquery
    also parses the body again. A call by query string or form keeps
    `($n::text)::<type>` under plan 1 and is not affected. All of this is from
    reading: no plan was compared and nothing was timed.
    - (a) Keep the plan's shape and accept the cost.
    - (b) Upstream's shape: one `pgrst_body` item in `FROM`, the call joined
      to it laterally, each argument a column of it. That changes every
      statement built around the call expression: the `SELECT fn(…)` that
      `run/4` writes for a `void` routine, the select list or `FROM` clause
      `result_sql/3` puts the call in, the `{:prebuilt, sql, params}` handed
      to `QueryExecutor.build_function/7`, and `run_media_call/6`, which
      hands the call to the statement `Bier.CustomMedia` builds for a media
      handler. Plan 2 edits that module (`maybe_rpc/4`, `run_media_fn/3`), so
      plans 1 and 2 would both have to change.

    No task waits on this: plan 1 is executed with (a) unless you answer
    otherwise before it starts, and its pull request then says what is lost
    (Task 2 has the step). No recommendation, because the cost is not
    known. What would settle it: `EXPLAIN (ANALYZE)` of the statement for a
    `POST /rpc/<fn>?<filter>`, in both shapes, where `<fn>` is a `STABLE` SQL
    function returning `SETOF` a large table and the filter is on an indexed
    column. If (a) scans the function's whole result where today's statement
    uses the index, that is the regression (b) removes.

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
| A request reads the schema cache more than once, so one in flight during a reload can resolve its target against one snapshot and plan against the next | #184 | No fix was designed in this pass. #194 left it and wrote the window into the moduledoc of `lib/bier/schema_cache.ex`; the issue's own direction is to read the cache once per request and thread it through. Task 9 of the reads and writes plan adds one more read, in `returning_sql/1`. #184 stays open for this. |
| The pool sends `search_path` as a startup parameter, which PgBouncer may refuse | #184 | No fix was designed in this pass. The issue has it as "plausible, not executed", and nothing here ran it either. #184 stays open for this. |
| `GET /ready` runs `SELECT 1` on the API pool for every request, and the admin listener binds the same host as the API | #184 | No fix was designed in this pass. Both are still as the issue describes them (`lib/bier/health.ex`, `admin_children/1` in `lib/bier.ex`); neither was reproduced as a failure. #184 stays open for this. |
| Detecting a publication dropped under a running feed on PostgreSQL 18+ | #197 | No signal reaches the consumer. A timer check is cheap, but closing subscribers on it changes the contract for PostgreSQL 17 and older, where a drop-and-recreate heals by itself. The realtime plan pins and documents the existing remedy, a schema reload. |
| A crash of the listener `DynamicSupervisor` costs two instance restarts | #193 | The documented mechanism. A fix restructures the instance's supervision tree. |
| A `channel=` subscription takes a pool checkout before its parameters are validated | #193 | The checkout is #194's fix. Validating first would let a token that `db-pre-request` refuses probe the channel allow-list. |
| Two back-to-back transactions near `events_max_tx_events` disconnect a reading subscriber | #193 | The mark is the documented bound; any fixed mark has the same counterexample. |
| `key_ops` is ignored | #195 | Upstream's jose-jwt ignores it too. The auth plan pins and documents it. |

## Found while planning, in no issue

The planners, and after them the reviewers of the plans, met these while
reading upstream. None is in a plan. Each was read, not run, unless it says
otherwise.

- **A call's array body whose elements do not share their keys** is a 400
  `PGRST102` upstream; Bier binds the first element.
- **A function with one unnamed `json` parameter, given a scalar body or an
  array of non-objects:** upstream hands it `[]` for the first and refuses the
  second; Bier hands over the body, and an existing test asserts that.
- **`PUT` under `Prefer: missing=default`** applies defaults here; upstream's
  PUT never does.
- **A `POST` body key that names no parameter of a `SETOF <relation>`
  function** is tolerated here; upstream answers 404.
- **A function returning a media-type domain declared over another domain, or
  over a type other than `bytea`, `text`, `json` and `jsonb`,** keeps the
  `::bytea` statement after Task 9 of the calls plan; upstream sends the
  value in PostgreSQL's binary form whatever the type.
- **An `anyelement` aggregate is not tried for a function returning a
  media-type domain,** before and after Task 9 of the calls plan; upstream's
  `lookupHandler` probes `(anyelement, type)` after the two handlers keyed by
  the routine.
- **A `PGRST` raise whose `DETAIL` has no `headers`, or a non-integer
  `status`,** is a `PGRST121` upstream; Bier is lenient.
- **Trigger functions** are listed as routines here; upstream excludes them.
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
- **An `OPTIONS` reads `Content-Profile`.** `request_profile/1`
  (`lib/bier/plugs/action_controller.ex`) treats every method but `GET` and
  `HEAD` as a write, so an `OPTIONS` that carries `Content-Profile` is
  answered for that schema. Upstream reads `Accept-Profile` on `OPTIONS`
  (`getSchema`, `ApiRequest.hs`). Decision 1 says what each of its options
  does to this.
- **A query parameter with no `=` on `/rpc/<fn>`** (`?flag`) is dropped
  upstream, like on a relation (`nonemptyParams`,
  `ApiRequest/QueryParams.hs`). `Bier.Rpc.reserved_query/1` and `parse_plan/3`
  re-encode the query string with `URI.encode_query/1`, which turns `flag`
  into `flag=` before the parser sees it, so Task 6 of the reads and writes
  plan fixes relations only. On a call it stays what it is today, a parameter
  with an empty value; no plan has a task for it.
- **`PATCH` with an array body** updates from its first element here, before
  and after plan 1: `single_row/1` takes it today, and Task 4 of plan 1
  writes `LIMIT 1` for an array body (and none for an object body, which is
  upstream's shape for an object). Upstream passes no limit for an update
  (`mutatePlanToQuery`, `Query/QueryBuilder.hs`) and joins every element.
- **Two tests skipped "by design"**
  (`test/bier/review/request_errors_adversary_test.exs:607` and `:620`): a
  status a function sets, or raises as `PT<nnn>`, that the server has no
  reason phrase for (299 or 420, for example) is refused here, as a 500
  `PGRST112` or a 500 that keeps the raise's envelope, where by the tests'
  own comments upstream sends any code (`decodeGucStatus`). The skip tags are
  the only record of the divergence; no issue tracks it and no plan un-skips
  them.

## Executing these plans

These rules were written in the description of the pull request that added
the plans (#200). They are repeated here so that they are on `main` with the
plans. Where a plan's text disagrees with this section, this section wins,
and the difference is named in that plan's pull request.

Execution starts only once the plans are on `main`.

### Before the first task

- Read this index, then `CLAUDE.md`, then the plan you are about to run from
  top to bottom, including "Global Constraints", "Review Focus" and the
  section it has under "Before you start", "Before the first task" or "Order
  and rebase".
- Look for the maintainer's answers to the decisions, in this index or in
  pull request #200. **Never act on a decision the maintainer has not
  answered, even where this index recommends an option.** Three decisions
  come near a task:
  - Decision 17. Without an answer, Task 7 of the auth plan is not executed,
    except its Step 1 (the #199 rename of a test), which is done in every
    state. The task's opening says which steps run in each of the three
    states: no answer, (a), (b).
  - Decision 18. No task waits on it: Task 2 of plan 1 is executed as written
    unless the answer, given before plan 1 starts, says otherwise.
  - Decision 1. No task depends on it.
- Check that a commit can be signed. Commits in this repository are
  SSH-signed, and `ssh-add -l` must list the key. If signing fails, stop and
  ask the maintainer to load the key. Never commit unsigned to get past it.
- Run `git submodule update --init`, and make sure a PostgreSQL with
  `wal_level=logical` is reachable. `mix test` drops and recreates the test
  database.

### Running a plan

One fresh subagent per task (`superpowers:subagent-driven-development`), with
a review of each task before the next one starts.

- **What a task's subagent is given.** The task's own text, the plan's
  "Global Constraints", and every section the task itself names for its
  brief: the line "Brief" under its heading, or in plan 1 the sentence "The
  executor's brief must include". A plan's own section on briefing (its
  "Before you start" or "Before the first task") adds to this and never
  takes away from it. For plan 3 the brief always includes "Order and
  rebase", whether or not the task names it. A task handed over without
  these is not the task the plan describes.
- **One plan, one branch, one pull request.** Each plan names its branch. Cut
  it from an up-to-date `main`.
- **Order.** JSON body fidelity, then calls, then reads and writes. Plan 2
  starts only after plan 1's pull request has merged, and plan 3 only after
  plan 2's. Auth and realtime may run at any point.
- **One suite run at a time per database server.** If auth or realtime runs
  alongside another plan, their test runs must not overlap on the same
  PostgreSQL.
- **Every fix starts with its test, seen failing.** Run the test before
  writing the fix and compare the failure with the one the task predicts.
  There are three outcomes:
  - It fails as predicted: go on.
  - It passes on unmodified code, and the task or step is listed under
    [Tasks that may be dropped](#tasks-that-may-be-dropped): comment on the
    issue that the item does not reproduce, with what was run, and drop what
    the list says may be dropped.
  - Anything else (it passes and is not on that list, or it fails for a
    different reason): stop that task and report to the maintainer. Do not
    change the test until it fails, and do not write the fix anyway. The
    plans were written without running anything, so this is the expected way
    for one to be wrong.
- **Frozen ground truth.** Nothing under `spec/`, `test/support/` or
  `test/conformance/` is edited. The conformance result stays
  `855 passed, 5 excluded` after every task.
- **The parser is generated.** Edit `lib/bier/query_parser.ex.exs`, run
  `mix gen.parsers`, commit both files.
- **Plan 3 first reconciles itself with what plans 1 and 2 left.** Its "Order
  and rebase" section lists the names it expects. Where the merged code
  differs, follow the code and note the difference in the pull request.

The three outcomes are for the test a fix starts from. Some tests in the
plans are something else, and are read as their task says: a guard the task
says passes before and after, a test that closes a gap in coverage and is
then shown to bite, or a check whose result decides only a sentence of the
changelog.

A plan may tell its executor to drop a fix when its test passes on unmodified
code. That instruction holds only for what
[Tasks that may be dropped](#tasks-that-may-be-dropped) names. Task 2 of plan
1 says to delete the domain test and its fixtures and go on if the test
passes; the list has that test, so the instruction stands, with the comment
on #196 it asks for. An instruction to drop anything the list does not have
is overruled by the third outcome: stop and report.

### Finishing a plan

- `mix precommit` passes.
- Open the pull request against `main`. Its description lists each task as
  done, dropped (with the link to the issue comment) or stopped (with the
  reason), and each behavior change a client could see.
- Use a closing keyword only for an issue the pull request finishes. #193,
  #196 and #199 are split over several plans, so no single pull request
  closes them: write "Part of #193" and name the items done. #184 is closed
  by none of these plans. Check every other issue's item list against the
  plan before closing it.
- Do not merge. The maintainer merges.

### What is in no plan

The decisions, the [Not planned](#not-planned) table and the items under
[Found while planning, in no issue](#found-while-planning-in-no-issue). If a
task turns out to need one of them, stop and report; do not widen the task.

## Out of scope

These open issues are not defects and are in no plan: #186 (documentation),
#187 (tests and CI), #189 and #128 (performance), #42 (the three pending
`status_text` cases) and #138 (a deliberate divergence).
