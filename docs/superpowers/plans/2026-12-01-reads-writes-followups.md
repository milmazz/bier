# Reads and Writes Follow-ups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the read, filter, embed, count and write-payload divergences from PostgREST v16.6 that issues #190, #198, #193 ("Requests" and "Writes") and one item of #199 list.

**Architecture:** Nine independent fixes, each in the module that owns the behavior: the read statement gains upstream's two `response_*` columns (no extra round trip), `Bier.Embed.rekey` merges instead of overwriting, the empty-page count keys on the window count, the generated parser's name grammar becomes upstream's `pFieldName`, and three write rules (scalar body, identity default, embed `RETURNING`) follow `Payload.hs`, `SchemaCache.hs` and `inferColsEmbedNeeds`. No new modules; two new public helpers (`Bier.Guc.parse/2`, `Bier.Embed.source_join_columns/3`).

**Tech Stack:** Elixir 1.20 / OTP 29, Postgrex, Plug/Bandit, `nimble_parsec` (dev-only, via `mix gen.parsers`), ExUnit + Req against a local PostgreSQL (PostGIS, `wal_level=logical`).

**Spec:** GitHub issues in `milmazz/bier`, read with `gh issue view <n>`: **#190** (all), **#198** (all), **#193** (sections "Requests" and "Writes" only), **#199** (only "The planned count under `!inner` and null tests is asserted only by status"). Upstream source at tag `v16.6`: `gh api 'repos/PostgREST/postgrest/contents/src/library/PostgREST/<Path>.hs?ref=v16.6' -H "Accept: application/vnd.github.raw"`.

## Global Constraints

- Target behavior is PostgREST v16.6. A claim about what upstream does is checked against its source at tag `v16.6` (`src/library/PostgREST/…`), never recalled.
- `spec/`, `test/support/` and `test/conformance/` are frozen ground truth: never edited. The conformance result must stay `855 passed, 5 excluded`.
- Every fix starts with a test that fails for the stated reason, watched failing before the fix is written. A skipped test in `test/bier/review/` that names the issue is un-skipped instead of duplicated.
- An item an issue marks "unverified" starts with its reproduction test. If that test passes on unmodified code, the item does not reproduce: say so in a comment on the issue and drop the task.
- `lib/bier/query_parser.ex` is generated. Edit `lib/bier/query_parser.ex.exs`, run `mix gen.parsers`, commit both files.
- Every value that reaches SQL is a bound parameter; identifiers go through `quote_ident/1` and catalog types through `quote_type/1`. `docs/injection_safety.md` is updated when a statement's shape changes.
- Responses are serialized through `Bier.json_library/0`. New error shapes are clauses of `Bier.Plugs.FallbackController.call/2`.
- `mix precommit` passes before the PR is opened (unused deps, format, `hex.audit`, `compile --warnings-as-errors`, `credo --strict`, `docs --warnings-as-errors`, test). It needs a reachable PostgreSQL with `wal_level=logical`; suite runs are serial, one at a time per database server.
- A client-visible change gets an entry under `## Unreleased` in `CHANGELOG.md`, and a bullet under "Upgrading from 0.4" when a working client or deployment could see a difference.
- Commits are conventional (`fix(embed): …`, `test: …`, `docs: …`), one per task, and signed (the SSH signing key must be loaded in the agent).
- Run `mix format` before every commit (each commit step starts with it). Several snippets below are wider than the formatter's line limit once they sit inside a module (the long `test "…", %{…} do` heads and one-line `assert`s of Tasks 1, 5 and 9, for instance), and `format --check-formatted` is a gate of `mix precommit`: left to Task 10, it fails after the per-task commits are made.
- One branch and one pull request per plan.
- A task handed to a fresh agent is briefed with this section plus the sections its **Brief** line names. Line numbers are as of `c7df69d`; where the two plans executed before this one have moved the code, the task names the function, test or sentence to find.

## Review Focus

Inputs the issues imply but none of their tests exercise, most likely first. Each has its test in the task named.

- A read answered **416** (offset past the end, `Prefer: count=exact`) while a pre-request hook set headers: the hook's headers are still on the response (`overrideStatusHeaders` runs after the 416 is chosen, `Response.hs`). Task 1.
- An **alias or an embedded relation** whose name starts with a digit or a non-ASCII letter (`select=ä:name`, `select=übersicht(id)`), and a `$` in any name: upstream uses the same `pFieldName` for all of them, so they parse like the column case. Task 5.
- `?select&select=id` and `?columns` (a **reserved parameter with no `=`**): the first occurrence decides (`L.lookup`), so the parameter is absent, not blank. Task 6.
- `PATCH` with a body of `null`: no columns, so a no-op 204 that changes nothing, not a 400. Task 7.
- A write whose `select` names an **embed that does not exist**: still 400 `PGRST200` with nothing written, now that `RETURNING` is computed from the embeds. Task 9.

## Order and rebase

The JSON body fidelity plan (#192) is executed before this one and this branch is rebased on it. Tasks 7, 8 and 9 touch `lib/bier/mutation.ex`; they name functions and behavior, and every line number for that file is "as of `main` at `c7df69d`": locate the function by name after the rebase. This plan changes nothing about how written values are carried or cast. All other line numbers are also as of `c7df69d`.

The fidelity plan also moves two things later tasks point at:

- **`test/bier/review/mutation_adversary_test.exs`.** It adds tests to this file (inside `describe "PUT"` and `"missing=default with columns="` among others), so the `@tag skip: "milmazz/bier#193"` lines Tasks 5, 8 and 9 remove are no longer at the line numbers given. Each task names the test the tag sits above: find it by that name.
- **`docs/injection_safety.md`, the `Bier.Mutation` paragraph.** The fidelity plan rewrites it. Task 8 adds to what it says about the column DEFAULT: find the paragraph by topic, not by the sentence quoted from `c7df69d`.

The calls plan is executed before this one too, and its tasks change code Tasks 1, 3, 4 and 8 are written against. Read these before starting:

- **The 416.** The calls plan's Task 6 already turns `Response.out_of_bounds/3` into `out_of_bounds/4`, which applies `Bier.Guc.put_headers/2` and `Bier.Guc.status(guc, 416)`. Task 1 here does not write that again: it only passes `guc:` from `handle_get/4`, and its "they are on a 416 too" test covers the read.
- **The final `SELECT` of a read.** The calls plan's Task 5 moves the last two assignments of `build_simple/3` and `build_advanced/3` (`paged`, `sql`) into `paged_statement/4`. That function has two branches: the CTE branch, taken only with `full_count?: true` and `count_source: :cte` (a counted call), and the other one, which renders exactly what the two functions render at `c7df69d` in every other case, whatever `full_count?` is. Task 1 adds the two GUC columns in that second, non-CTE branch when `response_gucs?` is set: a read with no `Prefer: count` goes through it too and needs them. Only `build/5` sets the flag and it never sets `count_source: :cte`, so the CTE branch is never taken with it.
- **`Bier.Guc`.** The calls plan rewrites the private `parse_status/1` (its Task 4) and adds `sendable_header?/2` (its Task 7). The split of `read/2` into the query and `parse/2` keeps both as they are.
- **`lib/bier/custom_media.ex`.** The calls plan's Tasks 8 and 9 edit it before Task 1 here does: `maybe_rpc/4` changes, `media_domain?/1` is removed and `handler_mime/1` is added (its Task 8); `run_media_fn/3` becomes `run_media_fn/5`, `any_or_matches?/2` gives way to `function_handler?/3` and `served_by/3`, and three `media_fn_*` helpers are added (its Task 9, if it was not dropped). They do not touch the three functions Task 1 edits or reads (`run_relation_aggregate/4`, `aggregate_sql/2`, `send_aggregate/4`), but every line number for the file has moved: find them by name.
- **`lib/bier/query_executor.ex` and `lib/bier/introspection.ex`.** The calls plan adds a field to `State` and `paged_statement/4` to the first, and edits `functions/2` in the second (its Task 3 changes which routines the query returns; its Task 9 adds a column, `ret_base_type`, and the matching field in `build_function/1`), so the line numbers Tasks 3 and 4 give for `resolve_count/8`, `build_count_query/3`, `@introspected_type` and `@request_cast`, and the ones Task 8 gives for `query_columns/2`, have moved. Find each by name.
- **`test/bier/query_executor_count_test.exs`** is edited by the calls plan's Task 5 and by Tasks 1 and 3 here. Line numbers for it are as of `c7df69d`.
- **`docs/guides/api.md`.** The calls plan edits the paragraph on `response.status` / `response.headers` (around line 968 at `c7df69d`) in four of its tasks. Task 1 here replaces one sentence of that paragraph, quoted in its Step 7: find it by its text.

Within this plan: Task 2 adds a `describe` to `test/bier/embed_followups_test.exs` before Task 3 works in the same file, Task 6 adds to the test file Task 5 creates, and Task 6 removes a line of `test/bier/review/request_errors_adversary_test.exs` above the one Task 7 removes. The tasks name what to find.

Branch: `fix/reads-writes-followups`, cut from `main` after the fidelity plan and the calls plan merge.

Files touched, by responsibility:

| File | Tasks | What changes |
| --- | --- | --- |
| `lib/bier/query_executor.ex` | 1, 3, 4 | read statement columns; `resolve_count`; `@introspected_type` |
| `lib/bier/guc.ex`, `lib/bier/custom_media.ex`, `lib/bier/plugs/action_controller.ex` | 1 | parse and apply the two GUC columns (`lib/bier/response.ex` is read, not changed: the calls plan already applies them on a 416) |
| `lib/bier/embed.ex` | 2, 9 | `rekey`; `source_join_columns/3` |
| `lib/bier/query_parser.ex.exs` (+ generated `.ex`) | 5, 6 | name grammar; `decode_query/1` |
| `lib/bier/mutation.ex` | 7, 9 | scalar body; `representation_columns` |
| `lib/bier/introspection.ex` | 8 | identity column default |

---

### Task 1: A relation read applies `response.headers` and `response.status` (#190)

Upstream: `mainRead` (`Query/Statements.hs`) selects `responseHeadersF AS response_headers, responseStatusF AS response_status` in the one statement, where `currentSettingF s = "nullif(current_setting('" <> s <> "', true), '')"` (`Query/SqlFragment.hs`); `actionResponse` for `WrappedReadPlan` passes them through `overrideStatusHeaders` after the 200/206/416 status is chosen (`Response.hs`).

**Brief:** Global Constraints; "Order and rebase" (all of the calls-plan list: this task edits code that plan moved); the first bullet of "Review Focus".

What exists: `QueryExecutor.build/5` (`lib/bier/query_executor.ex:765-792`) picks `build_simple/3` (843-871) or `build_advanced/3` (938-1021); at `c7df69d` both end in `SELECT <aggregate> AS body, <count> AS full_count FROM (…) _postgrest_t`, and once the calls plan has landed both get that tail from `paged_statement/4` (see "Order and rebase"). The same two builders also serve `build_function/7` (calls, which read the GUCs with `Bier.Guc.read/2`) and `build_representation/5` (writes, which select only `body`), so the columns are opt-in per caller. `read_result/7` (121-128) matches exactly `[[body, exact]]`. On the call path the parsed map reaches `Bier.Response.render/7` as `guc:` (`lib/bier/rpc.ex:687`, `:832` at `c7df69d`); reuse that option. With no auth configured there is no transaction and `db-pre-request` does not run at all; the read is one autocommitted statement, so only a function the statement itself calls can set the GUCs, and only columns of that same statement can see them.

**Files:**
- Modify: `lib/bier/query_executor.ex` (`State`, `build/5`, `paged_statement/4`, `read_result/7`, moduledoc statement shape, `run/5` doc and spec). `paged_statement/4` is the calls plan's; at `c7df69d` its body is the last two assignments of `build_simple/3` and `build_advanced/3`.
- Modify: `lib/bier/guc.ex` (`read/2`, lines 28-39 at `c7df69d`)
- Modify: `lib/bier/plugs/action_controller.ex:629-656` (`handle_get/4`)
- Read, do not change: `lib/bier/response.ex` (`render/7` and the calls plan's `out_of_bounds/4`)
- Modify: `lib/bier/custom_media.ex` (`run_relation_aggregate/4` and `aggregate_sql/2`, both call sites of the latter; lines 92-108 and 160-163 at `c7df69d`). `send_aggregate/4` is not changed.
- Create: `test/bier/read_response_gucs_test.exs`
- Modify: `test/bier/query_executor_count_test.exs`, and the two-column matches listed in Step 5
- Modify: `docs/injection_safety.md`, `docs/guides/api.md`, `CHANGELOG.md`

**Interfaces:**
- Produces: `Bier.Guc.parse(headers_raw :: String.t() | nil, status_raw :: String.t() | nil) :: {:ok, %{headers: [{String.t(), String.t()}], status: integer() | nil}} | {:error, :bad_response_headers_guc | :bad_response_status_guc}`. `Bier.Guc.read/2` becomes the query plus `parse/2`. (The calls plan changes how a status text is read; that lands in the private `parse_status/1` and is unaffected by this split.)
- Produces: `Bier.QueryExecutor.response_guc_columns() :: String.t()` (`@doc false`), exactly `nullif(current_setting('response.headers', true), '') AS response_headers, nullif(current_setting('response.status', true), '') AS response_status`.
- Produces: `Bier.QueryExecutor.run/5` returns `{:ok, %{body:, count:, rows:, guc: %{headers:, status:}}}`.
- Unchanged: `build_function/7` and `build_representation/5` statements keep their column lists.

- [ ] **Step 1: Write the failing integration test**

Create `test/bier/read_response_gucs_test.exs`, in the style of `test/bier/rpc_response_gucs_test.exs` (scratch schema, instances on free ports, `Req.request!(method:, url:, headers:, retry: false, decode_body: false)`, `stop_instance/1`). Schema `read_gucs_test`, with:

```sql
CREATE TABLE read_gucs_test.items (id int PRIMARY KEY, name text);
CREATE TABLE read_gucs_test.tags (id int PRIMARY KEY, item_id int REFERENCES read_gucs_test.items(id));
INSERT INTO read_gucs_test.items VALUES (1, 'one'), (2, 'two');
CREATE FUNCTION read_gucs_test.one() RETURNS int LANGUAGE sql STABLE AS $$ SELECT 1 $$;
CREATE FUNCTION read_gucs_test.stamp() RETURNS void LANGUAGE plpgsql AS $$
DECLARE want text := current_setting('request.headers', true)::json->>'x-want';
BEGIN
  IF want = 'status' THEN PERFORM set_config('response.status', '202', true);
  ELSIF want = 'bad-headers' THEN PERFORM set_config('response.headers', '{"X-Broken": 1}', true);
  ELSIF want = 'bad-status' THEN PERFORM set_config('response.status', 'nope', true);
  ELSIF want = 'vary' THEN PERFORM set_config('response.headers', '[{"Vary": "Accept, Prefer, X-Test-Vary"}]', true);
  ELSE PERFORM set_config('response.headers', '[{"Cache-Control": "no-store"}, {"X-Hook": "ran"}]', true);
  END IF;
END $$;
-- a computed column that sets a header: the only way on an instance with no auth
CREATE FUNCTION read_gucs_test.seen(read_gucs_test.items) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN PERFORM set_config('response.headers', '[{"X-Row-Seen": "yes"}]', true); RETURN true; END $$;
-- a relation media handler, shaped like test.tsv_agg (spec/fixtures/02_base.sql:1425-1446)
CREATE FUNCTION read_gucs_test.items_tsv_trans(state text, next read_gucs_test.items)
RETURNS public."text/tab-separated-values" LANGUAGE sql AS
$$ SELECT (state || next.id::text || E'\n')::public."text/tab-separated-values" $$;
CREATE AGGREGATE read_gucs_test.items_tsv(read_gucs_test.items) (
  initcond = '', stype = public."text/tab-separated-values", sfunc = read_gucs_test.items_tsv_trans);
GRANT USAGE ON SCHEMA read_gucs_test TO postgrest_test_anonymous;
GRANT SELECT ON ALL TABLES IN SCHEMA read_gucs_test TO postgrest_test_anonymous;
```

Two instances: `hooked` = `Bier.ConformanceServer.auth_opts()` merged with `db_schemas: ["read_gucs_test"], db_pre_request: "read_gucs_test.stamp"`; `plain` = `Bier.ConformanceServer.base_opts()` merged with `db_schemas: ["read_gucs_test"]` (no auth, so no transaction and no hook). Helper `get!(base, path, headers \\ [])`, `request!(base, method, path, headers)`.

```elixir
test "a pre-request hook's headers are on a relation GET and HEAD, as on a call", %{hooked: base} do
  for method <- [:get, :head] do
    resp = request!(base, method, "/items", [])
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.headers["cache-control"] == ["no-store"]
    assert resp.headers["x-hook"] == ["ran"]
  end

  assert get!(base, "/rpc/one").headers["x-hook"] == ["ran"]
end

test "on the embed (advanced) statement too", %{hooked: base} do
  resp = get!(base, "/items?select=id,tags(id)&order=id")
  assert resp.headers["x-hook"] == ["ran"]
  assert Bier.json_library().decode!(resp.body) == [%{"id" => 1, "tags" => []}, %{"id" => 2, "tags" => []}]
end

test "its status replaces the read's", %{hooked: base} do
  resp = get!(base, "/items?select=id&order=id", [{"x-want", "status"}])
  assert resp.status == 202
  assert Bier.json_library().decode!(resp.body) == [%{"id" => 1}, %{"id" => 2}]
end

test "a Vary it sets replaces the default", %{hooked: base} do
  assert get!(base, "/items", [{"x-want", "vary"}]).headers["vary"] == ["Accept, Prefer, X-Test-Vary"]
end

test "a value that is not a header list or a status fails the read", %{hooked: base} do
  for {want, code} <- [{"bad-headers", "PGRST111"}, {"bad-status", "PGRST112"}] do
    resp = get!(base, "/items", [{"x-want", want}])
    assert resp.status == 500, "#{want}: got #{resp.status}: #{resp.body}"
    assert %{"code" => ^code} = Bier.json_library().decode!(resp.body)
  end
end

test "they are on a 416 too", %{hooked: base} do
  resp = get!(base, "/items?offset=10", [{"prefer", "count=exact"}])
  assert resp.status == 416
  assert resp.headers["content-range"] == ["*/2"]
  assert resp.headers["x-hook"] == ["ran"]
end

test "a read through a relation media handler carries them", %{hooked: base} do
  resp = get!(base, "/items?order=id", [{"accept", "text/tab-separated-values"}])
  assert resp.status == 200, "got #{resp.status}: #{resp.body}"
  assert resp.body == "1\n2\n"
  assert resp.headers["x-hook"] == ["ran"]
end

test "with no auth, what a function of the read sets is read in the same statement", %{plain: base} do
  resp = get!(base, "/items?select=id,seen&order=id")
  assert resp.status == 200, "got #{resp.status}: #{resp.body}"
  assert resp.headers["x-row-seen"] == ["yes"]
  assert get!(base, "/items?select=id").headers["x-row-seen"] in [nil, []]
end
```

- [ ] **Step 2: Run it to verify it fails**

Run: `mix test test/bier/read_response_gucs_test.exs`
Expected: FAIL. Every test fails on the header or status assertion (`x-hook` is absent; statuses are 200), except the `/rpc/one` assertion inside the first test, which already holds.

- [ ] **Step 3: Add the statement-shape unit tests**

In `test/bier/query_executor_count_test.exs`:

```elixir
test "the read statement ends in the two response GUC columns", %{conn: conn, projects: projects, rels: rels} do
  for query <- ["id=gt.0&limit=2", "select=id,clients(id)&limit=2"] do
    {:ok, plan} = Bier.QueryParser.parse_request(query)
    {:ok, sql, params} = Bier.QueryExecutor.build(projects, plan, rels)

    assert sql =~ Bier.QueryExecutor.response_guc_columns()

    assert %Postgrex.Result{
             columns: ["body", "full_count", "response_headers", "response_status"],
             rows: [[_body, _count, nil, nil]]
           } = Postgrex.query!(conn, sql, params)
  end
end

test "a call's and a write's statements do not carry them", %{projects: projects, rels: rels} do
  {:ok, plan} = Bier.QueryParser.parse_request("select=id,name")
  fn_def = %{schema: "test", name: "getallprojects"}
  source = {"INSERT INTO \"test\".\"projects\" (\"name\") VALUES ($1) RETURNING *", ["x"]}

  {:ok, call_sql, _} = Bier.QueryExecutor.build_function(fn_def, projects, [], plan, rels, :json, :none)
  {:ok, write_sql, _} = Bier.QueryExecutor.build_representation(projects, plan, rels, source)

  refute call_sql =~ "response_headers"
  refute write_sql =~ "response_headers"
end
```

Run: `mix test test/bier/query_executor_count_test.exs` — Expected: the first test FAILS (`response_guc_columns/0` is undefined). The second passes before and after the change: it is a guard on the two statements that must not gain the columns, and it bites only if Step 4 sets the flag in the wrong place.

- [ ] **Step 4: Implement**

- `Bier.Guc.parse/2` in `lib/bier/guc.ex` (signature above); `read/2` keeps its query and calls it.
- `Bier.QueryExecutor`: add `response_gucs?: false` to `State`; `build/5` sets it `true` (nothing else does); `response_guc_columns/0`. In `paged_statement/4` (the calls plan's Task 5; it holds what were the last two assignments of `build_simple/3` and `build_advanced/3`), in the branch that is not the CTE one, append `", " <> response_guc_columns()` after `full_count_col(state)` when the flag is set. Do it whatever `full_count?` is: the tests of Step 1 send no `Prefer: count`, so they reach that branch with `full_count?: false`. Leave the CTE branch (`full_count?: true` with `count_source: :cte`) alone; `build/5` never sets `count_source: :cte`. If `paged_statement/4` does not exist, the calls plan has not merged: stop and report, this plan is ordered after it. Resulting shape:

  ```sql
  SELECT <aggregate> AS body, <count> AS full_count,
         nullif(current_setting('response.headers', true), '') AS response_headers,
         nullif(current_setting('response.status', true), '') AS response_status
  FROM (<paged>) _postgrest_t
  ```

- `read_result/7` matches `[[body, exact, headers_raw, status_raw]]`, runs `Bier.Guc.parse/2` before `resolve_count/8` (an error is returned as `{:error, reason}`, which rolls the read-only transaction back and reaches the existing `PGRST111`/`PGRST112` clauses), and puts `:guc` in the result map.
- `ActionController.handle_get/4` passes `guc: read[:guc]` to `Response.render/7`.
- `Response.render/7` hands `opts[:guc]` to `out_of_bounds/4`, which applies `Bier.Guc.put_headers/2` and `Bier.Guc.status(guc, 416)`. The calls plan has already done this (see "Order and rebase"); confirm it and change nothing in `lib/bier/response.ex`.
- `CustomMedia`: `aggregate_sql/2` becomes `aggregate_sql/3`, taking the extra select-list text and appending it after `count(*)`. It has two callers: `run_rpc_aggregate/3` passes `""` (a call reads its GUCs with `Bier.Guc.read/2`, and its statement must not change), `run_relation_aggregate/4` passes `", " <> QE.response_guc_columns()`. `send_aggregate/4` keeps matching a two-column row (`[[value, _rows]]`), which is what the call path still hands it, so `run_relation_aggregate/4` takes the two extra columns off before calling it. Its `case` becomes (traced against `run_relation_aggregate/4` and `send_aggregate/4` at `c7df69d`; not compiled):

  ```elixir
  |> case do
    {:ok, %Postgrex.Result{rows: [[value, rows, headers_raw, status_raw]]} = result} ->
      with {:ok, guc} <- Bier.Guc.parse(headers_raw, status_raw) do
        send_aggregate({:ok, %{result | rows: [[value, rows]]}, guc}, conn, handler, & &1)
      end

    {:error, _} = err ->
      err
  end
  ```

  An aggregate with no `GROUP BY` always returns one row, so the single-row match is total. A value that does not parse leaves `run_relation_aggregate/4` as `{:error, reason}` like its other errors, after the read's transaction has ended (it is read-only under an auth context, `query_in_context/5`, so there is nothing to undo). Delete the comment "A relation read does not carry the response GUCs."

- [ ] **Step 5: Widen the tests that match the read statement's row as two columns**

Change `rows: [[body, count]]` to `rows: [[body, count | _response_gucs]]` (keeping each test's own variable names) at: `test/bier/query_executor_count_test.exs:68` and `:71`, `test/bier/compact_json_test.exs:21`, `test/bier/geojson_test.exs:25` and `:60`, `test/bier/computed_field_schema_test.exs:157`, `test/bier/computed_field_search_path_test.exs:183`, `test/bier/embed_filter_type_test.exs:33`. Then `grep -rn "QueryExecutor.build(" test/` and confirm no other caller matches the row's width.

- [ ] **Step 6: Run the tests to verify they pass**

Run: `mix test test/bier/read_response_gucs_test.exs test/bier/query_executor_count_test.exs test/bier/compact_json_test.exs test/bier/geojson_test.exs test/bier/computed_field_schema_test.exs test/bier/computed_field_search_path_test.exs test/bier/embed_filter_type_test.exs test/bier/rpc_response_gucs_test.exs`
Expected: PASS.

If only "with no auth, …" still fails, the GUC columns were evaluated before the rows were produced. Do not add a second statement (with no transaction there is nothing left to read): stop and report, with the `EXPLAIN (VERBOSE)` of the statement.

Run: `mix test test/conformance/conformance_test.exs` — Expected: 0 failures (855 passed, 5 excluded). The `application/vnd.pgrst.plan` cases explain this statement; they must not move.

- [ ] **Step 7: Docs and changelog**

- `docs/injection_safety.md`, "Site-by-site": one sentence that the read statement's `response_headers` / `response_status` columns are fixed text with no request input.
- `docs/guides/api.md`, the paragraph on `response.status` and `response.headers` (line 980 at `c7df69d`; the calls plan edits the same paragraph, so find the sentence by its text). It says "They are not read on a plain relation `GET`.", which this task makes false. Replace that sentence with: "They are read on a relation `GET` and `HEAD` too, a 416 included: the read's one statement returns both settings, so what a `db_pre_request` hook sets, or a function the read itself calls (a computed column), is applied to the response." If the calls plan has reworded the sentence, replace whatever now says a relation read does not apply them.
- `CHANGELOG.md`, `## Unreleased` → `### Fixed`: a relation `GET`/`HEAD` applies `response.headers` and `response.status`, so a `db_pre_request` hook can set headers on reads (#190). "Upgrading from 0.4" bullet: a hook or a function a read calls that already sets `response.headers`/`response.status` now changes read responses, including their status.

- [ ] **Step 8: Commit**

```bash
mix format
git add lib/bier/query_executor.ex lib/bier/guc.ex lib/bier/custom_media.ex lib/bier/plugs/action_controller.ex test/bier docs/injection_safety.md docs/guides/api.md CHANGELOG.md
git commit -m "fix(read): apply response.headers and response.status to relation reads (#190)"
```

---

### Task 2: An embed named by its alias and by its relation name keeps both filters (#198)

#198 traced this by reading and never ran it: the test in Step 1 is its reproduction (see Global Constraints).

Upstream: `addFilters` folds every `(path, filter)` through `updateNode`, whose legacy `matchTarget` is `relName == target || relAlias == Just target` (`Plan.hs`), so both spellings land on one node and both filters are ANDed. `Bier.Embed.rekey/2` (`lib/bier/embed.ex:115-117`) is `Map.new` over rewritten paths, so one list overwrites the other.

For `order`, `limit` and `offset` there is nothing to concatenate. Upstream applies the first `order` in request order (`foldr addOrderToNode`) and has no defined rule for two spellings of a range (`HM.toList iRange`); the parsed plan is a map and no longer knows request order. Decision: on a collision the value given under the **canonical** name (the alias) wins. Today it is whichever key sorts last.

With nested embeds a collision can be between two paths neither of which is the canonical one. `resolve_level/3` rewrites each segment on its own, so for `select=id,a:orders(id,b:items(id))` the paths `a.items` and `orders.b` both become `["a", "b"]` while `a.b` is in the request nowhere. The rule is therefore stated per segment and is bier's own (upstream has none to follow): of the colliding paths, the one that uses the canonical name at the first segment where they differ wins. A path that is canonical throughout wins under that rule too, so it is the only rule.

**Brief:** Global Constraints only. Neither earlier plan edits `lib/bier/embed.ex` or this test file.

**Files:**
- Modify: `lib/bier/embed.ex:92-117` (`resolve_target_names/2`, `rekey`)
- Test: `test/bier/embed_followups_test.exs` (new `describe`, after "a filter on the name of an embedded resource")
- Modify: `CHANGELOG.md`

**Interfaces:**
- Produces: `defp rekey(map, rewrites, :concat | :canonical_wins)`; `resolve_target_names/2` calls it with `:concat` for `:embed_filters` and `:canonical_wins` for `:embed_orders`, `:embed_limits`, `:embed_offsets`. Public signature of `resolve_target_names/2` unchanged.

- [ ] **Step 1: Write the failing tests**

Fixture already in the file: user 1 has orders `(1,'a') (2,'b') (3,'c') (4,'d') (5,'e')`.

```elixir
describe "an embed named by its alias and by its relation name in one request" do
  test "applies the filters given under both names", %{base: base} do
    path =
      "/users?select=id,the_orders:orders(id,note)&id=eq.1" <>
        "&orders.id=gt.2&the_orders.note=in.(b,c)"

    # id > 2 alone is [3, 4, 5]; note in (b, c) alone is [2, 3].
    assert ok!(get!(base, path)) == [%{"id" => 1, "the_orders" => [%{"id" => 3, "note" => "c"}]}]
  end

  test "takes the limit given under the alias", %{base: base} do
    path =
      "/users?select=id,an_orders:orders(id)&id=eq.1" <>
        "&an_orders.order=id&an_orders.limit=2&orders.limit=1"

    assert ok!(get!(base, path)) == [%{"id" => 1, "an_orders" => [%{"id" => 1}, %{"id" => 2}]}]
  end

  # No request is sent: the rule is in `resolve_target_names/2`, which needs
  # only the parsed plan. Neither path is the canonical `a.b`.
  test "two spellings that are each half legacy: the one canonical at the outer level wins" do
    {:ok, plan} =
      Bier.QueryParser.parse_request(
        "select=id,a:orders(id,b:items(id))&a.items.limit=2&orders.b.limit=1"
      )

    {:ok, plan} = Bier.Embed.resolve_target_names(plan)
    assert plan.embed_limits == %{["a", "b"] => 2}
  end
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test test/bier/embed_followups_test.exs --only describe:"an embed named by its alias and by its relation name in one request"`
Expected: FAIL. The first returns `[2, 3]` (only the alias's filter survives); the second returns one order (`["orders"]` sorts after `["an_orders"]`, so the legacy name's limit wins). If both pass on unmodified code, comment on #198 and drop this task.

The third is predicted from reading, not run: it fails with `%{["a", "b"] => 1}`, because `Map.new/2` keeps the last key it enumerates and `["orders", "b"]` sorts after `["a", "items"]`. If it passes on unmodified code while the first two fail, the prediction about the plan's shape is wrong, not the rule: print `plan.embed_limits` before and after `resolve_target_names/1`, fix the test's expectation of the shape, and keep it.

- [ ] **Step 3: Implement `rekey/3` in `lib/bier/embed.ex`**

`:concat` joins the lists of every spelling; `:canonical_wins` keeps the value of the path that agrees with the rewritten path at the first segment where the colliding paths differ (the rule above; a path equal to its rewritten path always wins). Traced against `rekey/2` and the parser's maps at `c7df69d` (an `:embed_filters` value is a list of nodes; the other three hold one value per path); not compiled:

```elixir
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
    Enum.max_by(spellings, fn {path, _value} -> Enum.zip_with(path, canonical, &(&1 == &2)) end)

  value
end
```

Update the `resolve_target_names/2` doc with the collision rule (both halves: filters are ANDed, the rest goes to the more canonical spelling) and the note about request order above.

- [ ] **Step 4: Run to verify they pass**

Run: `mix test test/bier/embed_followups_test.exs test/bier/review/embed_adversary_test.exs test/bier/embed_alias_test.exs`
Expected: PASS.

- [ ] **Step 5: Changelog and commit**

`CHANGELOG.md` → `### Fixed`: both filters apply when an embed is addressed by alias and by relation name (#198); when its `order`, `limit` or `offset` is given under both names, the one given under the alias is used (it was whichever name sorted last). "Upgrading from 0.4" bullet: such a request now returns fewer embedded rows, and one that gives a `limit`, `offset` or `order` under both names can return a different page of them.

```bash
mix format
git add lib/bier/embed.ex test/bier/embed_followups_test.exs CHANGELOG.md
git commit -m "fix(embed): keep the filters of an embed named by alias and by relation (#198)"
```

---

### Task 3: The count of an empty page, for GeoJSON and `count=estimated`; the planned count query asserted by shape (#198, #199)

#198 traced the count item by reading; Step 1 is its reproduction.

`resolve_count/8` (`lib/bier/query_executor.ex:309-353`) runs the fallback `exact_count/5` only when `mode == :exact` and `body == "[]"`. A GeoJSON empty page is `{"type" : "FeatureCollection", "features" : []}`, and `:estimated` has no fallback. The statement's second column is `coalesce(max(_postgrest_t._bier_full_count), 0)` under both modes: it is 0 exactly when the page has no rows.

The #199 item is a test gap, not a bug: the planned count is asserted only by `status in [200, 206]` (`test/bier/embed_followups_test.exs:403-410`, `test/bier/review/embed_adversary_test.exs:343-357`).

**Brief:** Global Constraints; "Order and rebase" (the calls plan moves `lib/bier/query_executor.ex` and edits `test/bier/query_executor_count_test.exs`; Task 2 adds a `describe` to `test/bier/embed_followups_test.exs`).

**Files:**
- Modify: `lib/bier/query_executor.ex` (`resolve_count/8`, lines 309-353 at `c7df69d`)
- Test: `test/bier/embed_followups_test.exs` (`describe "the exact count of a page with no rows"`, line 363 at `c7df69d`), `test/bier/query_executor_count_test.exs`
- Modify: `CHANGELOG.md`

**Interfaces:**
- Changes: `resolve_count/8` branches on the window count: `resolve_count(conn, relation, plan, relations, mode, opts, body, 0) when mode in [:exact, :estimated]` takes `exact_count/5` and, for `:estimated`, feeds that total to the existing estimate rule in place of `exact`. The body is returned as it is. The `body == "[]"` clause is removed.
- Unchanged: `build_count_query/3`, the `:estimated` rule itself (`est` when `max_rows` is set and `est > max_rows`, else the exact count).

- [ ] **Step 1: Write the failing tests**

In `test/bier/embed_followups_test.exs`, add a relation with a geometry column to the `setup_all` statement list (PostGIS is installed by `spec/fixtures/04_postgis.sql`; a relation without one answers `22023` as soon as a row is rendered):

```elixir
"CREATE TABLE #{@schema}.places (id int PRIMARY KEY, spot geometry(Point, 4326))",
"INSERT INTO #{@schema}.places VALUES (1, 'SRID=4326;POINT(1 2)'), (2, 'SRID=4326;POINT(3 4)')",
```

Then, inside `describe "the exact count of a page with no rows"` (it has `@count` and `total/1`; `users` holds 3 rows):

```elixir
test "is taken for a GeoJSON page", %{base: base} do
  geojson = [{"accept", "application/geo+json"} | @count]

  assert total(get!(base, "/places", geojson)) == "2"

  resp = get!(base, "/places?limit=0", geojson)
  assert total(resp) == "2"
  assert json(resp) == %{"type" => "FeatureCollection", "features" => []}
end

test "is taken when the count is estimated and the estimate is not used", %{base: base} do
  estimated = [{"prefer", "count=estimated"}]

  assert total(get!(base, "/users?limit=0", estimated)) == "3"
  assert total(get!(base, "/users?id=gt.1&limit=0", estimated)) == "2"
  assert total(get!(base, "/users?select=id,orders!inner(id)&limit=0", estimated)) == "2"
end

# `total/1` refuses a 416, so this one reads the response itself.
test "an offset past the end of a GeoJSON read names the real total", %{base: base} do
  resp = get!(base, "/places?offset=5", [{"accept", "application/geo+json"} | @count])

  assert resp.status == 416, "got #{resp.status}: #{resp.body}"
  assert resp.headers["content-range"] == ["*/2"]
  assert json(resp)["details"] == "An offset of 5 was requested, but there are only 2 rows."
end
```

- [ ] **Step 2: Run to verify they fail**

Run: `mix test test/bier/embed_followups_test.exs --only describe:"the exact count of a page with no rows"`
Expected: FAIL, the first two new tests with `"0"` on the left of a `limit=0` assertion (the unpaged `/places` total already holds). If they pass on unmodified code, comment on #198 and drop Steps 3-4.

The third is predicted from reading, not run: status 416 already (`Bier.Pagination.out_of_bounds?/3` is true for an offset of 5, no rows and a total of 0), failing on `content-range`, which is `*/0`. If it is not a 416 today, report what it is before going on: the "Upgrading from 0.4" bullet of Step 6 describes this response.

- [ ] **Step 3: Implement the `resolve_count/8` change described under Interfaces**

- [ ] **Step 4: Run to verify they pass**

Run: `mix test test/bier/embed_followups_test.exs test/bier/review/embed_adversary_test.exs test/bier/plan_count_test.exs`
Expected: PASS.

- [ ] **Step 5: Assert the planned count's query by shape (#199)**

In `test/bier/query_executor_count_test.exs`:

```elixir
test "the query a count is taken over keeps what drops a row", %{projects: projects, rels: rels} do
  count_sql = fn query ->
    {:ok, plan} = Bier.QueryParser.parse_request(query)
    {:ok, plan} = Bier.Embed.resolve_target_names(plan)
    {:ok, sql, _params} = Bier.QueryExecutor.build_count_query(projects, plan, rels)
    sql
  end

  assert count_sql.("select=id,clients!inner(id)") =~ "EXISTS (SELECT 1 FROM"
  assert count_sql.("select=id,clients()&clients=is.null") =~ ~r/\(SELECT count\(\*\) FROM .+\) = 0/
  assert count_sql.("select=id,clients()&clients=not.is.null") =~ ~r/\(SELECT count\(\*\) FROM .+\) > 0/

  assert count_sql.("select=id,clients()&or=(clients.is.null,id.eq.1)") =~
           ~r/\(SELECT count\(\*\) FROM .+\) = 0 OR /

  refute count_sql.("select=id,clients(id)") =~ "EXISTS"
end
```

This passes on unmodified code. Prove it bites: in `build_count_query/3` (`lib/bier/query_executor.ex:411-428` at `c7df69d`) temporarily pass `""` instead of `inner_where` to `combine_where/2`, run `mix test test/bier/query_executor_count_test.exs`, see the first assertion FAIL, and restore the line.

- [ ] **Step 6: Changelog and commit**

`CHANGELOG.md` → `### Fixed`: the total of an empty page is counted for `application/geo+json` and under `Prefer: count=estimated` (#198); it was `*/0`. "Upgrading from 0.4" bullet: a page with no rows of a GeoJSON read under `Prefer: count=exact`, and of any read under `count=estimated`, now carries the real total in `Content-Range` (`*/N`, it was `*/0`); when that page is empty because the offset is past the end, the 416's `Content-Range` and its `details` name that total too ("there are only N rows", it was 0). A client that read `*/0` as "the relation is empty" sees a different number. (The 416 half is what Step 1's third test pins.)

```bash
mix format
git add lib/bier/query_executor.ex test/bier/embed_followups_test.exs test/bier/query_executor_count_test.exs CHANGELOG.md
git commit -m "fix(count): count an empty GeoJSON or estimated page; pin the planned count query (#198, #199)"
```

---

### Task 4: `@introspected_type` is anchored at the ends of the string (#198)

`@introspected_type` (`lib/bier/query_executor.ex:1765`) is `~r/^(?:…)+$/u`; `$` also matches before a final line break, so `"text\n"` passes. `@request_cast` (line 1720) already uses `\A…\z`. Catalog text only: hardening, not client-visible, no changelog entry.

**Brief:** Global Constraints; "Order and rebase" (both earlier plans have moved the lines of the two files below: find the attribute and the quoted regex by name).

**Files:**
- Modify: `lib/bier/query_executor.ex` (`@introspected_type`, line 1765 at `c7df69d`)
- Modify: `docs/injection_safety.md` (the copy of that regex it quotes, line 106 at `c7df69d`)
- Test: `test/bier/quote_type_test.exs`

**Interfaces:** `quote_type/1` unchanged in signature.

- [ ] **Step 1: Write the failing test**

In `describe "quote_type/1 rejects everything else"`:

```elixir
test "a trailing line break" do
  for type <- ["text\n", "numeric(4,2)\n", "\"MyType\"\n"] do
    assert catch_throw(QueryExecutor.quote_type(type)) == {:bad_request, :bad_cast}
  end
end
```

In `describe "quote_type/1 accepts legitimate types"`:

```elixir
test "a quoted name that holds a line break" do
  assert QueryExecutor.quote_type("\"a\nb\"") == "\"a\nb\""
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `mix test test/bier/quote_type_test.exs`
Expected: FAIL in "a trailing line break" (nothing is thrown); the quoted-name test passes before and after.

- [ ] **Step 3: Replace `^` with `\A` and `$` with `\z` in `@introspected_type`, and in the copy quoted in `docs/injection_safety.md`**

- [ ] **Step 4: Run to verify it passes**

Run: `mix test test/bier/quote_type_test.exs test/bier/cast_injection_test.exs test/bier/review/types_adversary_test.exs`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
mix format
git add lib/bier/query_executor.ex docs/injection_safety.md test/bier/quote_type_test.exs
git commit -m "fix(security): anchor the introspected type check at the ends of the string (#198)"
```

---

### Task 5: Unquoted names may start with a digit and hold non-ASCII letters and `$` (#193)

Upstream (`ApiRequest/QueryParams.hs`): `pFieldName = pQuotedValue <|> sepByDash pIdentifier`, `pIdentifier = T.strip . toS <$> many1 pIdentifierChar`, `pIdentifierChar = letter <|> digit <|> oneOf "_ $"`, with Parsec's Unicode `letter`. Its doctest: `P.parse pFieldName "" "123"` is `Right "123"`. The same parser names aliases, embedded relations (`pRelationSelect`) and related orders (`pOrder`). The issue names digits and non-ASCII letters; `$` is in the same character class and is fixed with them.

What exists (`lib/bier/query_parser.ex.exs`): `identifier` (lines 47-53) is `[A-Za-z_][A-Za-z0-9_ -]*`, ASCII only, and backs `valid_identifier?/1` (1109-1118), which gates every unquoted column in `parse_field_ref/1` (1419-1432) and `parse_related_order_term/3` (1646-1657). `name_token` (60-63), `embed_head` (165-172) and `related_head` (216-222) start with `[A-Za-z_]`. The file's standing convention (`@word_or_space_char`, line 38) accepts every codepoint from `0x80` up as a letter; keep it rather than adding a Unicode-property check. That is looser than `isAlpha` (a non-letter such as `—` is accepted and then fails as an unknown column, `42703`, instead of `PGRST100`), which is safe because every name is rendered through `quote_ident/1`.

**Brief:** Global Constraints; "Order and rebase" (the fidelity plan's note on `test/bier/review/mutation_adversary_test.exs`); the second bullet of "Review Focus". Neither earlier plan edits `lib/bier/query_parser.ex.exs`, so its line numbers hold.

**Files:**
- Modify: `lib/bier/query_parser.ex.exs:34-63`, `:165-172`, `:216-222`, `:1109-1118`, and the comment above `word_or_space?/1` (`:1160-1164`)
- Regenerate: `lib/bier/query_parser.ex`
- Create: `test/bier/query_parser_followups_test.exs`
- Modify: `test/bier/review/mutation_adversary_test.exs` (remove the four `@tag skip: "milmazz/bier#193"` above the tests Step 2 names; lines 679, 687, 709 and 717 at `c7df69d`, moved since by the fidelity plan)
- Modify: `test/bier/request_parsing_cost_test.exs`, `CHANGELOG.md`

**Interfaces:**
- Produces (template attributes): `@name_start_char [?A..?Z, ?a..?z, ?0..?9, ?_, ?$, 0x80..0x10FFFF]`; `@word_or_space_char` gains `?$`.
- `identifier` = `utf8_char(@name_start_char)` then `repeat(utf8_char(@name_start_char ++ [?\s, ?-]))`. `name_token`, `embed_head`, `related_head` start with `utf8_char(@name_start_char)`.
- `valid_identifier?/1` keeps its signature; its `@doc` states the new class.
- Unchanged: `word_or_space?/1` (line 1165), the hand-written test of a JSON path key. It is not a name, the issue does not name it, and it does not gain `$`. Its comment says it matches "the combinator-level char class `@word_or_space_char`", which stops being true when that class gains `?$`: reword the comment to say the function takes the same letters, digits, `_`, space and codepoints above ASCII as the name class, and not its `$`.

- [ ] **Step 1: Write the failing unit tests**

Create `test/bier/query_parser_followups_test.exs` (`use ExUnit.Case, async: true`, `alias Bier.QueryParser`):

```elixir
describe "an unquoted field name (upstream's pFieldName)" do
  test "may start with a digit and hold a non-ASCII letter or a $" do
    for name <- ["1", "123abc", "größe", "ñandú", "total$", "$price"] do
      assert {:ok, %{select: [%{kind: :field, column: ^name}]}} =
               QueryParser.parse_request("select=" <> name)

      assert {:ok, %{order: [%{column: ^name, dir: :desc}]}} =
               QueryParser.parse_request("order=" <> name <> ".desc")

      assert {:ok, %{filters: [%{column: ^name, op: "eq", value: "x"}]}} =
               QueryParser.parse_request(name <> "=eq.x")

      assert {:ok, %{filters: [%{logic: :or, children: [%{column: ^name}, %{column: "id"}]}]}} =
               QueryParser.parse_request("or=(" <> name <> ".eq.x,id.eq.1)")
    end
  end

  test "the quoted form still names the same columns" do
    assert {:ok, %{select: [%{column: "1"}, %{column: "größe"}]}} =
             QueryParser.parse_request(~s(select="1","größe"))
  end

  test "as an alias, an embedded relation and a related order" do
    assert {:ok, %{select: [%{kind: :field, alias: "1st", column: "name"}]}} =
             QueryParser.parse_request("select=1st:name")

    assert {:ok, %{select: [%{kind: :field, alias: "ä", column: "name"}]}} =
             QueryParser.parse_request("select=ä:name")

    assert {:ok, %{select: [%{kind: :embed, target: "übersicht", alias: nil}]}} =
             QueryParser.parse_request("select=übersicht(id)")

    assert {:ok, %{order: [%{relation: "übersicht", column: "id", dir: :desc}]}} =
             QueryParser.parse_request("order=übersicht(id).desc")
  end

  test "a name may still not start with a dash" do
    assert {:error, _} = QueryParser.parse_request("select=-a")
    assert {:error, _} = QueryParser.parse_request("order=-a.desc")
    assert {:error, _} = QueryParser.parse_request("-a=eq.1")
  end
end
```

- [ ] **Step 2: Un-skip the four integration tests**

Remove the `@tag skip` lines above "a column named 1, unquoted, in a write's select", "… in a read's select, order and filter", "a non-ASCII column name, unquoted, in a write's select" and "… in a read's select, order and filter" in `test/bier/review/mutation_adversary_test.exs`.

- [ ] **Step 3: Run to verify they fail**

Run: `mix test test/bier/query_parser_followups_test.exs test/bier/review/mutation_adversary_test.exs`
Expected: FAIL. The first and third unit tests get `{:error, …}`; the four un-skipped tests get status 400 (`PGRST100`). "the quoted form" and "a name may still not start with a dash" pass before and after.

- [ ] **Step 4: Change the grammar in `lib/bier/query_parser.ex.exs` as under Interfaces (the `word_or_space?/1` comment included), then regenerate**

Run: `mix gen.parsers` then `mix compile --warnings-as-errors`
Expected: `lib/bier/query_parser.ex` changes; no warnings.

- [ ] **Step 5: Guard the parsing-cost budget**

In `test/bier/request_parsing_cost_test.exs`, `describe "parsing is linear in"`:

```elixir
test "the length of a field name, ASCII or not" do
  assert_linear(fn n -> "select=" <> String.duplicate("ö", n) end, &QueryParser.parse_request/1)
  assert_linear(fn n -> String.duplicate("9", n) <> "=eq.1" end, &QueryParser.parse_request/1)
  assert_linear(fn n -> "order=" <> String.duplicate("$", n) <> ".desc" end, &QueryParser.parse_request/1)
end
```

It is a guard: it passes before the change (the names are refused in one pass) and must pass after.

- [ ] **Step 6: Run to verify everything passes**

Run: `mix test test/bier/query_parser_followups_test.exs test/bier/request_parsing_cost_test.exs test/bier/review/mutation_adversary_test.exs test/bier/review/request_errors_adversary_test.exs`
Expected: PASS (the tests still tagged `skip` for #192/#193 stay skipped).

Run: `mix test test/conformance/conformance_test.exs` — Expected: 0 failures (855 passed, 5 excluded).

- [ ] **Step 7: Changelog and commit**

`CHANGELOG.md` → `### Fixed`: a column, alias or embedded relation whose name starts with a digit, or holds a non-ASCII letter or `$`, can be named without quotes in `select`, `order` and filters (#193).

```bash
mix format
git add lib/bier/query_parser.ex.exs lib/bier/query_parser.ex test/bier/query_parser_followups_test.exs test/bier/request_parsing_cost_test.exs test/bier/review/mutation_adversary_test.exs CHANGELOG.md
git commit -m "fix(parser): accept digit-leading, non-ASCII and \$ names unquoted (#193)"
```

---

### Task 6: A query parameter with no `=` is not a parameter (#193)

Upstream (`QueryParams.parse`): `nonemptyParams = mapMaybe (\(k, v) -> (k,) <$> v) qParams` feeds the filters, logic trees, orders, limits and offsets, so a key with no value is in none of them. `select`, `columns` and `on_conflict` are `lookupParam needle = toS <$> join (L.lookup needle qParams)`: the first occurrence decides, and a valueless one makes the parameter absent. `qsCanonical` keeps the key with an empty value (doctest: `"a=1&c=3&b=2&d"` → `"a=1&b=2&c=3&d="`).

What exists: `decode_query/1` (`lib/bier/query_parser.ex.exs:403-426`) records a valueless pair as `""` (`Map.put_new(acc, key, [""])`), which `pg_filters/1` then fails to parse as a filter: 400. `Content-Location` needs no change: `canonical_query/1` (`lib/bier/plugs/action_controller.ex:583-591`) builds it from `URI.query_decoder/1` and already emits `flag=`.

**Brief:** Global Constraints; the third bullet of "Review Focus". Neither earlier plan edits the parser template or `test/bier/review/request_errors_adversary_test.exs`. This task adds to `test/bier/query_parser_followups_test.exs`, which Task 5 creates: if Task 5 was dropped or has not run, create the file with the header Task 5 Step 1 gives (`use ExUnit.Case, async: true`, `alias Bier.QueryParser`).

**Files:**
- Modify: `lib/bier/query_parser.ex.exs:400-426` (`decode_query/1` and its comment)
- Regenerate: `lib/bier/query_parser.ex`
- Modify: `test/bier/query_parser_followups_test.exs` (created in Task 5)
- Modify: `test/bier/review/request_errors_adversary_test.exs` (remove the `@tag skip` above "is not a filter, and is in the canonical query with an empty value", line 254)
- Modify: `CHANGELOG.md`

**Interfaces:**
- `decode_query/1` keeps its return shape (key → value, or list of values in request order). New rule: a pair with no `=` is recorded as `nil` while reducing; in the closing pass over keys, `select`, `columns` and `on_conflict` keep only their first occurrence and the key is dropped when that is `nil`; every other key drops its `nil`s and is dropped when none is left. One pass over the pairs and one over the keys, as today.
- Consequence for callers: `plan.has_limit` / `plan.has_offset` (`Map.has_key?(params, …)`) are false for a valueless `limit` / `offset`, as upstream's ranges are.
- Consequence for an empty segment: `String.split(qs, "&")` yields `""` for a trailing `&` and for the middle of `&&`, and `String.split("", "=", parts: 2)` is `[""]`, so an empty segment is a pair with no `=` whose key is `""`. Under the new rule it is dropped like any other. Upstream drops it as well: `parseQueryReplacePlus` (`http-types`, `Network/HTTP/Types/URI.hs`, read at that library's default branch, not at the version v16.6 builds against) yields no pair for what follows a trailing `&` and `("", Nothing)` for the middle of `&&`, which `nonemptyParams` discards. Step 1 has the test; what such a request does today is a prediction there.
- Not changed here, and in no plan: a valueless parameter on `/rpc/…`. `Bier.Rpc.parse_plan/3` and `reserved_query/1` re-encode the query string with `URI.encode_query/1`, which turns `flag` into `flag=` before `parse_request/1` sees it, so on a call it keeps its present behavior (it is read as a parameter with an empty value). Upstream drops it there too (`nonemptyParams` is the same code for a call). The difference is recorded in the plans' index under "Found while planning, in no issue".

- [ ] **Step 1: Write the failing unit tests**

Add to `test/bier/query_parser_followups_test.exs`:

```elixir
describe "a parameter with no = sign" do
  test "is not a filter, a logic tree, an order or a range" do
    assert {:ok, %{select: [%{column: "id"}], filters: [], order: [%{column: "id"}]}} =
             QueryParser.parse_request("select=id&order=id&flag")

    assert {:ok, %{filters: [], order: [], limit: nil, has_limit: false, embed_limits: limits}} =
             QueryParser.parse_request("and&order&limit&tags.limit")

    assert limits == %{}
  end

  test "does not take a later occurrence with it" do
    assert {:ok, %{filters: [%{column: "id", op: "eq", value: "1"}]}} =
             QueryParser.parse_request("id&id=eq.1")
  end

  test "as the first select, columns or on_conflict, leaves the parameter absent" do
    assert {:ok, %{select: [:star]}} = QueryParser.parse_request("select&select=id")
    assert {:ok, %{columns: nil}} = QueryParser.parse_request("columns&columns=a")
    assert {:ok, %{on_conflict: nil}} = QueryParser.parse_request("on_conflict")
  end

  test "is not the same as an empty value" do
    assert {:error, :unprocessable_filter} = QueryParser.parse_request("flag=")
    assert {:error, :blank_columns} = QueryParser.parse_request("columns=")
  end

  # An empty segment is a pair with no `=` and an empty key.
  test "an empty segment, from a trailing or a doubled &, is no parameter either" do
    assert {:ok, %{select: [%{column: "id"}], filters: []}} =
             QueryParser.parse_request("select=id&")

    assert {:ok, %{filters: [%{column: "id", op: "eq", value: "1"}], order: [%{column: "id"}]}} =
             QueryParser.parse_request("id=eq.1&&order=id")
  end
end
```

- [ ] **Step 2: Un-skip the integration test**

Remove the `@tag skip: "milmazz/bier#193"` above "is not a filter, and is in the canonical query with an empty value" in `test/bier/review/request_errors_adversary_test.exs` (line 254; `GET /items?select=id&order=id&flag` → ids `[1, 2, 3]`, `Content-Location: /items?flag=&order=id&select=id`).

- [ ] **Step 3: Run to verify they fail**

Run: `mix test test/bier/query_parser_followups_test.exs test/bier/review/request_errors_adversary_test.exs`
Expected: FAIL. The first two unit tests return `{:error, :unprocessable_filter}`; `columns&columns=a` returns `{:error, :blank_columns}` (the `select` and `on_conflict` lines of that test already hold, a blank value being read as absent for those two); the integration test gets 400. "is not the same as an empty value" passes before and after.

"an empty segment, …" is predicted from reading, not run: both lines return `{:error, :unprocessable_filter}` today, by the same path as `flag` (the empty key is recorded with the value `""` and `parse_filter_expr("", "")` is `:error`). Note what it does, because Step 6's changelog entry depends on it: if it fails as predicted, a trailing or doubled `&` is a 400 today and this task makes it accepted; if it passes on unmodified code, such a request is already accepted and the changelog clause about it is left out.

- [ ] **Step 4: Implement the `decode_query/1` rule under Interfaces, then `mix gen.parsers`**

`check_nesting/1` and every `pg_*` reader must never see a `nil` value: the closing pass removes them all.

- [ ] **Step 5: Run to verify they pass**

Run: `mix test test/bier/query_parser_followups_test.exs test/bier/request_parsing_cost_test.exs test/bier/review/request_errors_adversary_test.exs test/bier/request_errors_test.exs`
Expected: PASS.

- [ ] **Step 6: Changelog and commit**

`CHANGELOG.md` → `### Fixed`: a query parameter with no `=` (`?select=id&flag`) is ignored instead of refused as a filter, and `Content-Location` lists it as `flag=` (#193). Only if Step 3 showed the empty-segment test failing on unmodified code, add: "The same goes for an empty one: a query string that ends in `&`, or holds `&&`, was a 400 and is now read without it." It is a 400 turned into a success, so it needs no "Upgrading from 0.4" bullet.

```bash
mix format
git add lib/bier/query_parser.ex.exs lib/bier/query_parser.ex test/bier/query_parser_followups_test.exs test/bier/review/request_errors_adversary_test.exs CHANGELOG.md
git commit -m "fix(parser): ignore a query parameter that has no value (#193)"
```

---

### Task 7: A JSON body that is `null` or a scalar holds no rows (#193)

**Follows the JSON body fidelity plan (#192).** That plan rewrites how a JSON body becomes source rows; this task changes one classification and nothing about how values are carried. After the rebase, find the place that classifies the decoded body (on `c7df69d`: `parse_json_body/2`, `lib/bier/mutation.ex:1013-1034`, whose last clause `_ -> {:error, :invalid_json}` covers both a decode failure and a scalar).

Upstream (`ApiRequest/Payload.hs`, `payloadAttributes`): an array, an object, and `_ -> Just emptyPJArray` ("truncate everything else to an empty array"). That applies when `?columns=` is absent; with `?columns=` the body is `RawJSON` and is not classified at all. What PostgreSQL makes of a raw scalar there belongs to the fidelity plan: leave that branch exactly as that plan leaves it.

**Brief:** Global Constraints; "Order and rebase" (the fidelity plan's paragraph: this task edits what that plan leaves in `lib/bier/mutation.ex`); the fourth bullet of "Review Focus".

**Files:**
- Modify: `lib/bier/mutation.ex` (the JSON body classification; `parse_json_body/2` today)
- Modify: `test/bier/review/request_errors_adversary_test.exs` (remove the `@tag skip` above "a scalar is no rows at all", line 584 at `c7df69d` and one line up once Task 6 has removed its own tag; add two tests)
- Modify: `CHANGELOG.md`

**Interfaces:**
- Behavior: without `?columns=`, a body that decodes to `null`, a number, a string or a boolean is the empty list of rows. After the fidelity plan that value is `%Bier.Mutation.Body{rows: [], raw: "[]", shape: :array}`: `raw` must be the text `[]`, not the request's own text, because the statement reads `raw` with `json_array_elements`, which refuses a scalar. An empty body and a body that is not JSON remain `{:error, :invalid_json}` (PGRST102). An array of non-objects remains `{:error, :non_uniform}`.
- This is the JSON branch only. A CSV or form body is not classified here, and nothing in this task depends on when the fidelity plan fills in their `raw` (in `parse_body/2`, or later, after the column check): for a JSON body `raw` is set where the body is classified, and wherever that is after the rebase, a `null` or scalar body's `raw` is the text `[]` from the moment its `%Body{}` exists.
- Consumes: nothing from other tasks. Downstream is the existing empty-payload path: `POST` runs the insert over no rows (201), `PATCH` has no columns (`respond_empty_update/2`, 204), `PUT` matches no row (`:put_pk_mismatch`).

- [ ] **Step 1: Un-skip and extend**

Remove the `@tag skip` above "a scalar is no rows at all" (`POST /items` with `null`, `1`, `"a"`, `true` → 201 each, table still 3 rows). Add beside it:

```elixir
test "and a PATCH of one changes nothing", %{base: base, db: db} do
  resp =
    request!(:patch, base <> "/items?id=eq.1",
      body: "null",
      headers: [{"content-type", "application/json"}]
    )

  assert resp.status == 204, "got #{resp.status}: #{resp.body}"
  assert count(db, "items", "id = 1 AND name = 'one' AND qty = 10") == 1
end

test "an empty body and a body that is not JSON are still refused", %{base: base} do
  for body <- ["", "nul", "{"] do
    resp =
      request!(:post, base <> "/items",
        body: body,
        headers: [{"content-type", "application/json"}]
      )

    assert resp.status == 400, "#{inspect(body)}: got #{resp.status}: #{resp.body}"
    assert decode!(resp.body)["code"] == "PGRST102"
  end
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `mix test test/bier/review/request_errors_adversary_test.exs`
Expected: FAIL in "a scalar is no rows at all" and "and a PATCH of one changes nothing" with status 400; the third test passes before and after.

- [ ] **Step 3: Implement the classification under Interfaces**

- [ ] **Step 4: Run to verify it passes**

Run: `mix test test/bier/review/request_errors_adversary_test.exs test/bier/review/mutation_adversary_test.exs test/bier/mutation_followups_test.exs`
Expected: PASS.

- [ ] **Step 5: Changelog and commit**

`CHANGELOG.md` → `### Fixed`: a write whose JSON body is `null` or a scalar writes no rows (201 on `POST`, 204 on `PATCH`) instead of answering 400 (#193).

```bash
mix format
git add lib/bier/mutation.ex test/bier/review/request_errors_adversary_test.exs CHANGELOG.md
git commit -m "fix(mutation): read a null or scalar JSON body as no rows (#193)"
```

---

### Task 8: `missing=default` fills an identity column from its sequence (#193)

Upstream (`SchemaCache.hs`, the `columns` CTE): the column default is

```sql
CASE
  WHEN (t.typbasetype != 0) AND (ad.adbin IS NULL) THEN pg_get_expr(t.typdefaultbin, 0)
  WHEN a.attidentity  = 'd' THEN format('nextval(%L)', seq.objid::regclass)
  WHEN a.attgenerated = 's' THEN null
  ELSE pg_get_expr(ad.adbin, ad.adrelid)::text
END
```

with `LEFT JOIN pg_depend seq ON seq.refobjid = a.attrelid and seq.refobjsubid = a.attnum and seq.deptype = 'i'`. Only `GENERATED BY DEFAULT` (`'d'`); `GENERATED ALWAYS` gets no default there either.

What exists: `Bier.Introspection.query_columns/2` (`lib/bier/introspection.ex:555`) computes `default` as `COALESCE(pg_get_expr(ad.adbin, ad.adrelid), <domain default>)` (lines 573-579); an identity column has no `pg_attrdef` row, so it is `nil`, and the write statement falls back to `NULL` (`column_default/2` and `column_value_expr/4` in `lib/bier/mutation.ex` on `c7df69d`). The fix is in introspection only. **Follows the fidelity plan** in one respect: it must survive the rebase as long as the `missing=default` branch still splices the column's introspected `default`; if that plan moved the default elsewhere, apply the identity rule where the default is now read.

**Brief:** Global Constraints; "Order and rebase" (the fidelity plan's two notes, and the calls plan's on `lib/bier/introspection.ex`).

**Files:**
- Modify: `lib/bier/introspection.ex` (`query_columns/2`, the `default` expression; lines 573-579 at `c7df69d`, moved since by the calls plan's edit of `functions/2`)
- Modify: `test/bier/review/mutation_adversary_test.exs` (remove the `@tag skip` above "an identity column's default is its sequence", line 581 at `c7df69d`, moved since by the fidelity plan; add two tests)
- Modify: `docs/injection_safety.md` (the `Bier.Mutation` paragraph), `docs/guides/api.md` (the `Prefer: missing=default` paragraph), `CHANGELOG.md`

**Interfaces:**
- The column map's `default` for a `GENERATED BY DEFAULT AS IDENTITY` column becomes `nextval('<sequence regclass>')`. SQL shape of the new, last `COALESCE` argument (a correlated subquery, so it can never duplicate a column row the way a join could):

  ```sql
  CASE WHEN a.attidentity = 'd' THEN (
    SELECT format('nextval(%L)', dep.objid::regclass)
    FROM pg_depend dep
    WHERE dep.refclassid = 'pg_class'::regclass AND dep.refobjid = a.attrelid
      AND dep.refobjsubid = a.attnum
      AND dep.classid = 'pg_class'::regclass AND dep.deptype = 'i'
    LIMIT 1) END
  ```

- Unchanged: the OpenAPI document. `Bier.OpenApi.Types.default/2` already omits a default that is not a number on an integer column (`lib/bier/openapi/types.ex:72-117`), which is what a `serial` column's `nextval(…)` gets today.

- [ ] **Step 1: Un-skip and extend**

Remove the `@tag skip` above "an identity column's default is its sequence" (`POST /autos?columns=id,name,kind` with `[{"name": "a"}]`, `Prefer: missing=default, return=representation` → `[%{"id" => 1, "name" => "a", "kind" => "std"}]`). Add in the same `describe`:

```elixir
test "a row that names the identity column keeps its value", %{base: base} do
  resp =
    write!(:post, base, "/autos?columns=id,name,kind", [%{id: 50, name: "b"}, %{name: "c"}],
      prefer: "missing=default, return=representation"
    )

  # The defaults object is built for every element, so the row that names its
  # id still takes a value from the sequence: the second row gets 2, not 1.
  assert json(status!(resp, 201)) == [
           %{"id" => 50, "name" => "b", "kind" => "std"},
           %{"id" => 2, "name" => "c", "kind" => "std"}
         ]
end
```

The `2` holds for the statement the fidelity plan leaves (`jsonb_build_object('id', nextval(…)) || elem`, upstream's shape; checked on PostgreSQL 17 with a scratch sequence). If this task is ever run on code that reads the default lazily, the value is `1`.

A third test, for what the same statement asks of the request's role. `nextval` written in a statement checks the sequence privilege (`USAGE` or `UPDATE`), which an identity column's own default does not, and the defaults object calls it for every element. Predicted from that rule, not run:

```elixir
test "the request's role needs USAGE on the identity sequence", %{anon: anon, db: db} do
  Postgrex.query!(db, "GRANT INSERT, SELECT ON #{@schema}.autos TO #{@role}", [])

  post = fn ->
    write!(:post, anon, "/autos?columns=id,name,kind", [%{id: 60, name: "d"}],
      prefer: "missing=default, return=representation"
    )
  end

  try do
    # The row names its id; the sequence is read all the same.
    assert json(status!(post.(), 401))["code"] == "42501"

    Postgrex.query!(db, "GRANT USAGE ON SEQUENCE #{@schema}.autos_id_seq TO #{@role}", [])
    assert json(status!(post.(), 201)) == [%{"id" => 60, "name" => "d", "kind" => "std"}]
  after
    Postgrex.query!(db, "REVOKE ALL ON #{@schema}.autos FROM #{@role}", [])
    Postgrex.query!(db, "REVOKE ALL ON SEQUENCE #{@schema}.autos_id_seq FROM #{@role}", [])
  end
end
```

`autos_id_seq` is the name PostgreSQL gives the sequence of `autos.id`; if the `GRANT` says it does not exist, read the name with `SELECT pg_get_serial_sequence('adv_mut.autos', 'id')`.

- [ ] **Step 2: Run to verify it fails**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: FAIL in the first two with status 400, code `23502` (null value in column "id"). The third fails on its first assertion with 201: with no default for the column, nothing reads the sequence.

- [ ] **Step 3: Add the identity branch to the `default` expression in `query_columns/2`**

- [ ] **Step 4: Run to verify it passes**

Run: `mix test test/bier/review/mutation_adversary_test.exs test/bier/introspection_test.exs test/bier/openapi_test.exs test/bier/openapi_v3_test.exs`
Expected: PASS.

If only the third test of Step 1 fails, and it fails with 201 where it expects 401, the prediction about the sequence privilege is wrong for this statement: change the test to assert the 201, and leave every mention of `USAGE` out of Step 5's guide sentence and changelog bullet. Any other failure of it is a failure of the fix.

- [ ] **Step 5: Docs, changelog, commit**

- `docs/injection_safety.md`, the `Bier.Mutation` paragraph: where it says that the column DEFAULT `missing=default` uses is catalog text interpolated into the statement, add that for an identity column the text is `nextval('<sequence>')`, built in the catalog query by `format('%L')` over the sequence's `regclass`. At `c7df69d` that is the sentence "The only verbatim interpolation is the column DEFAULT used by `missing=default`"; the fidelity plan has rewritten the paragraph since, so find the statement by its topic and do not expect those words.
- `docs/guides/api.md`, the paragraph that starts "`Prefer: missing=default` (with `?columns=`) fills a payload row's omitted column with its table DEFAULT" (line 602 at `c7df69d`): add that for a `GENERATED BY DEFAULT AS IDENTITY` column the default is the next value of its sequence, and that the request's role then needs `USAGE` on that sequence (what Step 1's third test pins; see Step 4 if it did not hold). Upstream's column default is the same `nextval(…)` text (`SchemaCache.hs`, above), so the requirement is expected of it as well; that was not run against a PostgREST.
- `CHANGELOG.md` → `### Fixed`: `Prefer: missing=default` with `?columns=` gives an omitted `GENERATED BY DEFAULT AS IDENTITY` column its next sequence value instead of NULL (#193). "Upgrading from 0.4" bullet: when `?columns=` names an identity column under `Prefer: missing=default`, a value is taken from its sequence for every element of the body, the ones that give the column their own value included, so such a request leaves gaps in the sequence (Step 1's second test: the row after an explicit `50` gets `2`), and the request's role needs `USAGE` on the sequence even when every row names its id (this clause only if Step 1's third test held). Both follow from the statement the fidelity plan leaves, which builds the defaults object for every element; that plan's own bullet says the same of a `serial` column's `nextval` default.

```bash
mix format
git add lib/bier/introspection.ex test/bier/review/mutation_adversary_test.exs docs/injection_safety.md docs/guides/api.md CHANGELOG.md
git commit -m "fix(mutation): missing=default takes an identity column's sequence (#193)"
```

---

### Task 9: A representation that embeds returns the columns it needs, not every column (#193)

Upstream (`Plan.hs`, `inferColsEmbedNeeds readReq pkCols`): `*` when `*` is selected; otherwise the selected fields, plus for each embed of the root the source-side columns of its relationship (`fst <$> cols` for O2M, M2O and O2O; `junColsSource` for M2M), plus the primary key; `*` as soon as one embed is a computed relationship.

What exists (`lib/bier/mutation.ex` on `c7df69d`): `returning_sql/1` (288-296) asks `representation_columns/3` (315-330), which answers `:all` for any select node that is not a plain field, so any embed means `RETURNING <rel>.*` and the role needs `SELECT` on every column. The relationship of an embed is resolved by the private `Bier.Embed.resolve_relationship/3` (`lib/bier/embed.ex:1190`), whose result carries `join_cond`: `{:direct, [{child_col, source_col}]}`, `{:via, [{junction_col, source_col}], target_pairs}` or `:computed`. **Follows the fidelity plan** only by proximity: these two functions are not payload handling, but line numbers will have moved.

**Brief:** Global Constraints; "Order and rebase" (the fidelity plan's paragraph and its note on `test/bier/review/mutation_adversary_test.exs`); the fifth bullet of "Review Focus". Task 2 edits `lib/bier/embed.ex` too (`rekey`), in another part of the file.

**Files:**
- Modify: `lib/bier/embed.ex` (new public function beside `resolve_target_names/2`)
- Modify: `lib/bier/mutation.ex` (`returning_sql/1`, `representation_columns`, its comment block)
- Modify: `test/bier/review/mutation_adversary_test.exs` (remove the `@tag skip` above "can embed through a readable foreign key", line 774 at `c7df69d`, moved since by the fidelity plan; add tests)
- Modify: `docs/guides/api.md`, `CHANGELOG.md`

**Interfaces:**
- Produces: `Bier.Embed.source_join_columns(embed :: map(), source :: Bier.Introspection.Relation.t(), relations :: map()) :: {:ok, [String.t()]} | :all`. `{:ok, cols}` are the source relation's columns the embed joins on; `:all` for a computed relationship, and for an embed that does not resolve or is ambiguous (it never throws: `QueryExecutor.build_representation/5` reports that error before any statement is sent).
- Changes: `representation_columns(plan, relation, return, relations)`; `returning_sql/1` passes `Bier.SchemaCache.relations(write.config.name)`. Top-level `%{kind: :embed}` nodes (spreads included) contribute their `source_join_columns/3`; every other node is judged as today; one `:all` anywhere is `:all`. Result order: selected fields, embed join columns, ordered columns, primary key, de-duplicated.
- Unchanged: a related order (`order=rel(col)`), `*`, a computed field and an aggregate still mean `:all`.

- [ ] **Step 1: Un-skip and extend**

Remove the `@tag skip` above "can embed through a readable foreign key" (anon role, `POST /notes?select=id,items(name)` with `{"title": "a", "item_id": 1}` → 201 `[%{"id" => 1, "items" => %{"name" => "one"}}]`; the role may read `id, title, item_id` of `notes`, not `secret`). Add in `describe "a role with column privileges"`:

```elixir
test "can spread it, and embed on PATCH", %{anon: anon} do
  resp =
    write!(:post, anon, "/notes?select=title,...items(name)", %{title: "a", item_id: 2}, prefer: @rep)

  assert json(status!(resp, 201)) == [%{"title" => "a", "name" => "two"}]

  resp =
    write!(:patch, anon, "/notes?id=eq.1&select=title,items(name)", %{title: "b"}, prefer: @rep)

  assert json(status!(resp, 200)) == [%{"title" => "b", "items" => %{"name" => "two"}}]
end

test "an embed that does not exist is refused before anything is written", %{anon: anon, db: db} do
  resp = write!(:post, anon, "/notes?select=id,nope(x)", %{title: "a"}, prefer: @rep)

  assert json(status!(resp, 400))["code"] == "PGRST200"
  assert count(db, "notes") == 0
end
```

- [ ] **Step 2: Run to verify it fails**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: FAIL in the un-skipped test and in "can spread it, and embed on PATCH" with 401 `42501` (permission denied for table notes: `RETURNING notes.*` reads `secret`). "an embed that does not exist" passes before and after.

- [ ] **Step 3: Implement `Bier.Embed.source_join_columns/3`**

Wrap `resolve_relationship/3` in a `catch` for its `{:embed_error, _}` and `{:embed_error_raw, _}` throws; map `join_cond` as under Interfaces.

- [ ] **Step 4: Use it in `representation_columns` and `returning_sql/1`; rewrite the comment above `representation_columns` to state the `inferColsEmbedNeeds` rule**

- [ ] **Step 5: Run to verify it passes**

Run: `mix test test/bier/review/mutation_adversary_test.exs test/bier/mutation_followups_test.exs test/bier/mutation_auth_test.exs test/bier/embed_followups_test.exs`
Expected: PASS.

Run: `mix test test/conformance/conformance_test.exs` — Expected: 0 failures (855 passed, 5 excluded).

- [ ] **Step 6: Docs, changelog and commit**

`docs/guides/api.md`, the paragraph on `Prefer: return=representation` under the insert example (lines 560-564 at `c7df69d`; the calls plan edits other paragraphs of the guide, so find the sentence by its text). It says the representation "needs `SELECT` on what it returns: the columns `?select=` names (and the key) when those are plain columns, every column otherwise." The "otherwise" is no longer true of an embed. Replace that sentence with: "needs `SELECT` on what it returns: the columns `?select=` names and the key, and for each embedded resource the columns of the written table that its relationship joins on. It needs every column when `?select=` is absent or holds `*`, a computed field or an aggregate, when an embed goes through a computed relationship, and when the rows are ordered by a column of an embedded resource." Leave the rest of the paragraph as it is. The list is the `:all` cases of `representation_columns` after Step 4: check it against the code, not against this sentence.

`CHANGELOG.md` → `### Fixed`: a write's representation that embeds needs `SELECT` only on the selected columns, the embeds' join columns and the key, not on every column (#193).

```bash
mix format
git add lib/bier/embed.ex lib/bier/mutation.ex test/bier/review/mutation_adversary_test.exs docs/guides/api.md CHANGELOG.md
git commit -m "fix(mutation): narrow RETURNING for a representation that embeds (#193)"
```

---

### Task 10: Gates

**Brief:** Global Constraints only.

**Files:** none new.

- [ ] **Step 1: No test of this plan is still skipped**

Run: `grep -n "milmazz/bier#193" test/bier/review/mutation_adversary_test.exs test/bier/review/request_errors_adversary_test.exs`
Expected: no output. (The `#193` skips left in `embed_adversary_test.exs`, `rpc_adversary_test.exs`, `cors_adversary_test.exs` and `pool_fallbacks_adversary_test.exs` belong to other plans.)

- [ ] **Step 2: The generated parser is current**

Run: `mix gen.parsers` then `git status --short lib/bier/query_parser.ex`
Expected: no output.

- [ ] **Step 3: Every gate**

Run: `mix precommit`
Expected: every step passes; the conformance module reports 0 failures, 855 passed, 5 excluded.

- [ ] **Step 4: Open the pull request**

One PR from `fix/reads-writes-followups`. Its body lists, per issue, what closes: #190 and #198 entirely; #193 "Requests" and "Writes" (the issue stays open for its other sections); the one #199 item. For any task dropped because its reproduction passed on unmodified code, link the comment left on the issue.
