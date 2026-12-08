# Calls Follow-ups (`/rpc`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `/rpc` calls and their responses match PostgREST v16.6 on the nine divergences left by the reviews of #194, one per task: required `VARIADIC`, overload fallback, composite-argument routines, `response.status`, the exact count of a call, the 416, `PGRST` raise headers, set-returning functions over a media-type domain, and which requests a function returning a media-type domain answers.

**Architecture:** Each divergence is one decision in one function: which routines the schema cache holds (`Bier.Introspection.functions/2`), which overload a request resolves to (`Bier.Rpc`), how a call's statement counts (`Bier.QueryExecutor`), and what the response keeps (`Bier.Guc`, `Bier.Response`, `Bier.PgError`, `Bier.CustomMedia`). No new module and no new error shape; one new statement shape (Task 5) and one new field of a routine in the schema cache (`ret_base_type`, Task 9).

**Tech Stack:** Elixir 1.20 / OTP 29, Postgrex, Plug/Bandit, ExUnit + Req integration tests against PostgreSQL (`wal_level=logical`).

**Spec:** GitHub issues in `milmazz/bier` — #196 (all but its "Arguments" item), #191, #193 (section "Calls" only). Read them with `gh issue view <n>`. Upstream source: PostgREST tag `v16.6`, `src/library/PostgREST/…` (`gh api 'repos/PostgREST/postgrest/contents/src/library/PostgREST/<Path>.hs?ref=v16.6' -H "Accept: application/vnd.github.raw"`).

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
- Commits are conventional (`fix(rpc): …`, `test: …`, `docs: …`), one per task, and signed (the SSH signing key must be loaded in the agent).
- One branch and one pull request per plan.

## Review Focus

Inputs the issues imply but do not name. Each has its test in the task that owns the code.

- **A computed field written the usual way, with an unnamed parameter (`age(people)`)**, stays out of `/rpc` and the OpenAPI document after #191: upstream's `callable` rule drops it. Only the named form (`age(p people)`) becomes a routine. Test in Task 3.
- **A `VOLATILE` routine returning `SETOF <table>`, called by `POST` with `Prefer: count=exact`**, runs once: the count must not be a second statement that calls the routine again. Test in Task 5.
- **A computed field and a routine that share a name and an argument name** (`score(r items)`, `score(r int)`): `{"r": 5}` is a 300 `PGRST203` once both are in the cache, where it used to call the routine. Test in Task 3, and an "Upgrading from 0.4" bullet.
- **A header of a `PGRST` raise whose value is a number, `null`, an array or an object**: a 500 `PGRST121`, not a header and not a crash (`to_string/1` raises on a map). Test in Task 7.
- **`response.status = '+202'`**: `Integer.parse/1` takes the sign, upstream's `decimal` does not; reading the leading digits must not start accepting a signed value. Test in Task 4.
- **A function returning the `*/*` domain, asked for `application/vnd.pgrst.plan+json` or `application/vnd.pgrst.object+json`**: the vendored types are matched before any handler is looked up (`matchMT`), so the plan and the singular object stay what they are today. Fixing the comparison alone would hand both to the function. Test in Task 9.
- **A function returning a media-type domain that is not over `bytea`** (the frozen fixtures have them over `json`, `jsonb` and `text`): by PostgreSQL's cast rules there is no cast from `json` to `bytea` (from reading; not run), so the handler cannot run today's `::bytea` statement for it. Tests in Task 9, one domain over `text` and one over `json`.
- **A function returning a domain named after one media type, asked with `Accept: */*` or with none**: upstream does not give that request to the function. Test in Task 9, and an "Upgrading from 0.4" bullet.

---

## Before the first task

- This plan starts after the pull request of the **JSON body fidelity plan** (#192 and the #196 "Arguments" item) has merged: its branch is cut from an up-to-date `main` that holds that merge, not from the fidelity plan's branch. That plan rewrites how `Bier.Rpc` binds JSON-body argument values. Nothing here changes how a value is bound or cast. Tasks 1 and 2 edit overload resolution in `Bier.Rpc`: they give behavior and function names; line numbers for `lib/bier/rpc.ex` are as of `main` at `c7df69d` and will have moved.
- Branch `fix/calls-followups`, cut from that `main`. `ssh-add -l` lists the signing key. `git submodule update --init` has run.
- Every `mix test …` command reloads the fixture database first (the `mix test` alias), so run one at a time.
- Every commit step starts with `mix format`: the snippets in this plan were written by hand and not run through the formatter, and `mix precommit` checks `format --check-formatted`. On a tree that was formatted before the task, it touches only the files the task edited.
- Two phrases the tasks use are defined here, so an executor's brief for one task carries this section along with Global Constraints (each task's **Brief** line names what else it needs): **"the plan's block"** is the block of fixtures two bullets down, and **"the Calls bullet"** is the `CHANGELOG.md` bullet of the last bullet of this list.
- This plan is executed **before the reads and writes plan**, which is written against three things it leaves: `Response.out_of_bounds/4` (Task 6), `paged_statement/4` (Task 5) and the `Bier.Guc` changes of Tasks 4 and 7. Keep those names.
- Three files are shared with the other two plans and will conflict on rebase in a mechanical way: the fixture list in `setup_all` of `test/bier/review/rpc_adversary_test.exs` (add this plan's fixtures as one block at the end of the list, under a `# ---- calls follow-ups (#191, #193, #196) ----` comment), `CHANGELOG.md` (`## Unreleased`) and `docs/guides/api.md`. `CHANGELOG.md` is edited by the auth and realtime plans as well, under the same heading.
- `CHANGELOG.md`: Task 1 adds one bullet under `### Fixed` of `## Unreleased`, `- **Calls, the follow-ups** (#191, #193, #196). …`; every later task appends its sentence to that bullet. Tasks that say so also add a bullet to "Upgrading from 0.4".

## What reading upstream settled

These are the decisions the tasks rest on; each was read at tag `v16.6`.

1. **`funcsSqlQuery` (`SchemaCache.hs`) has no composite exclusion, but it has a `callable` column** the query filters on (`COALESCE(a.callable, true)`): a routine none of whose arguments is named is kept only when it has exactly one argument of type `bytea`, `json`, `jsonb`, `text` or `xml`. An argument list with any declared name counts as having no unnamed argument (`COUNT(*) - COUNT(name)` over `proargnames`, where an unnamed slot of a partly named list is `''`, not NULL). So `full_name(p people)` is a routine and `full_name(people)` is not.
2. **#191, check 1 (does a conformance case depend on these functions being absent?).** Queried on the loaded fixture database: the single-composite-argument functions are `always_true`, `anti_id`, `text_search_vector`, `computed_designers`, `computed_videogames` in `test`, all with an **unnamed** parameter, and `always_true`, `anti_id`, `text_search_vector`, `ov_json_agg`, `tsv_agg` in `config`, `domain_representations`, `mutations`, `operators`, `ordering`, `pagination`, `representations`, all with a parameter **named `r`**. The `openapi` cases read the documents of `test` (38), `openapi_no_comment` and `SCHEMA_v3` only; the `PGRST202` cases with a pinned hint are in `test`, `rpc` and `headers`. Under rule 1 the `test` functions stay out, and the named ones enter the cache of seven schemas where no case calls them, reads `paths`, or pins a hint. No case depends on the absence, **provided the exclusion is replaced by the `callable` rule and not just deleted** (deleting it would put five new `/rpc/*` paths into the `test` document). On that database the set the `callable` rule drops is exactly those five `test` functions.
3. **#191, check 2 (a computed field and a same-named routine).** Overloads live in one list per `{schema, name}` and are told apart by argument names (`matchesParams`, `Plan.hs`), never by type. A computed field and a routine with different argument names resolve independently. With the same argument name they are a 300 `PGRST203`, as upstream. Computed fields themselves come from a separate query (`query_computed/3`) and are unaffected.
4. **`is_required` is `idx <= pronargs - pronargdefaults`, variadic or not** (`funcsSqlQuery`); `matchesParams` and the OpenAPI document (`makeProcGetParam`, `makeProcSchema`, `Response/OpenAPI.hs`) both read it.
5. **`findProc` (`Plan.hs`)** partitions the overloads into those `matchesParams` accepts (the argument keys equal the required set plus any subset of the optional one) and, among the rest, those with a single unnamed parameter of the body's type. The second group is used when the first is empty.
6. **`mainCall` (`Query/Statements.hs`)** calls the routine once, in the `pgrst_source` CTE, and takes the exact count from `readPlanToCountQuery` over that CTE (filters and `!inner` embeds applied, range not).
7. **`actionResponse` for `CallReadPlan` (`Response.hs`)** runs `overrideStatusHeaders` on whatever status it computed, the 416 included: the routine's headers are added, and its `response.status`, when set, **replaces the 416**. `decodeGucStatus` is `fmap (Just . toEnum . fst) . decimal`: the leading unsigned digits, the rest dropped.
8. **A `PGRST` raise's headers are `getHeaders :: Map Text Text`** (`Error/Types.hs`): a value that is not a JSON string fails the `DETAIL` parse, which is the 500 `PGRST121` with `details: "Invalid JSON value for DETAIL: '<detail>'"`. Upstream does not check that a name or value can be sent; Bier must, and this plan answers the same `PGRST121` (a Bier choice, there is nothing upstream to match).
9. **`mediaHandlers` (`SchemaCache.hs`) registers a function as a media handler only when `NOT proretset`**, and only when its return type is the domain itself (`proc.prorettype = media_types.oid`; an array of the domain is another type). The handler is keyed by the routine and the domain's name, and the media type it answers as is that name, except that `*/*` resolves to `application/octet-stream`. Three more things about how it is picked and rendered, which Task 9 rests on:
   - **Picking (`negotiateContent`, `Plan/Negotiate.hs`).** The accepted types are tried in the client's order and the first one that some handler serves is the pick (`firstAcceptedPick`). `matchMT` takes the vendored types first: `application/vnd.pgrst.object+json` and the nulls-stripped array go to their built-in handlers with no lookup ("they cannot be overridden"), and a plan stays a plan — it borrows the handler of its `for` type but keeps the plan media type, so the answer is an `EXPLAIN`, never the function's bytes (with `db-plan-enabled` off a plan type matches nothing and the next accepted type is tried). Every other type goes to `lookupHandler`, which tries `(routine, */*)`, then `(routine, that type)`, then `(anyelement, that type)`. So a function returning the `*/*` domain answers every accepted type **but the vendored ones**; a function returning a domain named after one media type answers that type only — `Accept: */*`, or no `Accept`, falls through to the built-in `(anyelement, */*)` handler, which is JSON (the `FIXME` above `negotiateContent` says it should be otherwise and cites upstream's issue 3391).
   - **The default select.** `lookupHandler`'s two routine-keyed probes are behind `when' defaultSelect`, and `callReadPlan` (`Plan.hs`) passes `hasDefaultSelect` of the call's read plan: with a `?select=` other than `*` the function is not a handler for the request.
   - **Rendering.** The handler's body is the domain applied to the routine's value (`customFuncF`, `Query/SqlFragment.hs`: `"schema"."domain"(_postgrest_t.pgrst_scalar)`, a cast to the type it already has), and `standardRow` (`MainTx.hs`) reads that column as raw bytes. So the body is the value as PostgreSQL sends it: the bytes of a `bytea`, the text of a `text` or a `json`, and for `jsonb` its text behind a one-byte version header — the `0x01` that conformance case 1636 pins for an aggregate over a `jsonb` domain, which goes through the same column. The first half is read in upstream's source; that the column arrives in PostgreSQL's binary form is how its client library asks for results, corroborated by case 1636, not read in that library.

---

### Task 1: A `VARIADIC` parameter without a default is required

**Brief:** besides Global Constraints, give the executor "Before the first task" (this task creates the Calls bullet defined there) and item 4 of "What reading upstream settled".

Follows the fidelity plan (edits overload resolution in `Bier.Rpc`).

**Files:**
- Modify: `lib/bier/rpc.ex` — `named_match?/3` (391–402 at `c7df69d`)
- Modify: `lib/bier/openapi.ex:209-210` — `rpc_required?/1`
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (the `VARIADIC` paragraph, ~757)
- Test: `test/bier/review/rpc_adversary_test.exs:381` (un-skip), `test/bier/openapi_test.exs` (`p_var/2` at 850, one new test)

**Interfaces:**
- Consumes: `fn_def.args` entries `%{name, type, variadic?, has_default?}` from `Bier.Introspection.functions/2` (unchanged).
- Produces: nothing new. "Required" means `not has_default?` everywhere after this task.

- [ ] **Step 1: Un-skip and write the failing tests**

In `test/bier/review/rpc_adversary_test.exs`, delete the `@tag skip: "milmazz/bier#193"` line above `test "with no default is required"` (line 381). The test stays as written (`must_have(VARIADIC parts text[])`; `GET` and `POST {}` are 404 `PGRST202`; `?parts=a&parts=b` is `"a+b"`).

In `test/bier/openapi_test.exs`, `p_var/2` models case 1672's `variadic_param(VARIADIC v text[] DEFAULT '{}')` and must say so: change it to `p(name, type, true, true)`. Add to `describe "rpc path items (1670-1674)"`:

```elixir
test "a VARIADIC parameter without a default is required" do
  doc =
    build_fns([
      %{
        name: "must_have",
        comment: nil,
        volatility: :immutable,
        in_params: [p("parts", "text[]", true, false)]
      }
    ])

  assert %{"name" => "parts", "required" => true, "collectionFormat" => "multi"} =
           hd(doc["paths"]["/rpc/must_have"]["get"]["parameters"])

  assert hd(doc["paths"]["/rpc/must_have"]["post"]["parameters"])["schema"]["required"] ==
           ["parts"]
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs test/bier/openapi_test.exs`
Expected: 2 failures. Adversary: the status is 404 but `json(resp)["code"]` is `"42883"`, not `"PGRST202"` (PostgreSQL refused `must_have()`). OpenAPI: `"required" => false`.

- [ ] **Step 3: Change the two predicates**

`Bier.Rpc.named_match?/3`: the required set is every IN parameter with `has_default?: false`; drop `or a.variadic?`. `Bier.OpenAPI.rpc_required?/1`: `not p.has_default?`. Update both comments to cite `is_required` in `funcsSqlQuery`.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/review/rpc_adversary_test.exs test/bier/openapi_test.exs` — Expected: 0 failures.
Run: `mix test --only area:rpc`, then `mix test --only area:openapi` — Expected: 0 failures each (cases 1415–1417, 1442, 1672 use a variadic with a default).

- [ ] **Step 5: Changelog, guide, commit**

`CHANGELOG.md`: create the "Calls, the follow-ups" bullet with: a `VARIADIC` parameter with no default is required — leaving it out is a 404 `PGRST202` (it was PostgreSQL's `42883`) and the OpenAPI document marks it `required`. `docs/guides/api.md`: one sentence in the `VARIADIC` paragraph saying it may be left out only when it has a `DEFAULT`.

```bash
mix format
git add lib/bier/rpc.ex lib/bier/openapi.ex test/bier/review/rpc_adversary_test.exs test/bier/openapi_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): a VARIADIC parameter without a default is required"
```

---

### Task 2: Keys that fit no named overload fall through to the whole-body overload

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the plan's block" of fixtures and "the Calls bullet" are defined there) and item 5 of "What reading upstream settled".

Follows the fidelity plan (edits overload resolution in `Bier.Rpc`).

**Files:**
- Modify: `lib/bier/rpc.ex` — `resolve_overload/2` (320–362 at `c7df69d`), `named_choice/2`
- Modify: `CHANGELOG.md`
- Test: `test/bier/review/rpc_adversary_test.exs` (two fixtures, one test in `describe "overloads"`)

**Interfaces:**
- Consumes: `named_match?/3` as left by Task 1; `takes_body?/2`, `bind_unnamed/2`, `bind_named_args/2` as the fidelity plan leaves them.
- Produces: `resolve_overload/2` keeps its three results, `{:ok, fn_def, args} | {:ambiguous, candidates} | :error`.

- [ ] **Step 1: Write the failing test**

Fixtures, in the plan's block of `setup_all` (the block "Before the first task" defines, at the end of the fixture list of `test/bier/review/rpc_adversary_test.exs`):

```elixir
"CREATE FUNCTION #{@schema}.ov_empty() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'none' $$",
"CREATE FUNCTION #{@schema}.ov_empty(json) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'body:' || $1::text $$",
```

Test, in `describe "overloads"`:

```elixir
test "keys that fit no named overload fall through to the one that takes the whole body",
     %{base: base} do
  # `matchesParams` compares the whole key set: `ov_body(a)` does not match
  # {a, z} and `ov_empty()` does not match {k}, so `findProc` falls back.
  assert ok!(call_raw!(base, "ov_body", ~s({"a": 1, "z": 2}))) == ~s(body:{"a": 1, "z": 2})
  assert ok!(call_raw!(base, "ov_empty", ~s({"k": 1}))) == ~s(body:{"k": 1})

  # A named match still comes first, and a GET never binds a body.
  assert ok!(call_raw!(base, "ov_empty", "{}")) == "none"
  assert ok!(get!(base, "/rpc/ov_empty")) == "none"
end
```

- [ ] **Step 2: Run it and watch it fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs`
Expected: 1 failure, on the first assertion: `got 404` with code `PGRST202`.

- [ ] **Step 3: Move the extra-keys rule into the named match**

In `resolve_overload/2`, a named candidate is an overload for which `named_match?/3` holds **and** (the request has no key outside the overloads' parameter names, **or** the overload returns `SETOF <relation>`, whose leftover keys are filters). Only when that list is empty are the `takes_body?/2` overloads considered. Both lists keep the same outcome: one is the call, none is `:error`, several are `{:ambiguous, candidates}`. The second filter inside the `candidates ->` branch goes away; rewrite the comment there to say why the rule sits in the first filter.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/review/rpc_adversary_test.exs` — Expected: 0 failures (`"told apart by the name of the argument"` still answers 404 for `{a, b}`).
Run: `mix test --only area:rpc` — Expected: 0 failures (1433 and 1439 pin the not-found envelopes).

- [ ] **Step 5: Changelog, commit**

Append to the Calls bullet (the `CHANGELOG.md` bullet Task 1 created; "Before the first task"): with a whole-body overload beside named ones (`f(json)`, `f(a int)`), a body whose keys fit no named overload is passed to `f(json)`; it was a 404.

```bash
mix format
git add lib/bier/rpc.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md
git commit -m "fix(rpc): fall back to the whole-body overload when no named one fits"
```

---

### Task 3: A routine whose only argument is a named composite is a routine (#191)

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the plan's block" of fixtures and "the Calls bullet" are defined there), items 1 to 3 of "What reading upstream settled", and the first and third bullets of "Review Focus".

**Files:**
- Modify: `lib/bier/introspection.ex:267-275` (the `AND NOT (p.pronargs = 1 AND EXISTS …)` clause of `functions/2`) and the `@doc` of `functions/2`
- Modify: `CHANGELOG.md`, `docs/guides/api.md` ("Computed columns", ~81)
- Test: `test/bier/review/rpc_adversary_test.exs:284` (un-skip, five fixtures, one new `describe`), `test/bier/introspection_test.exs` (one test)

**Interfaces:**
- Consumes: nothing from earlier tasks. The object-to-composite binding the tests use is whatever the fidelity plan leaves; this task does not touch it.
- Produces: `Bier.Introspection.functions/2` returns the routines upstream's `callable` rule keeps. Its map shape is unchanged.

- [ ] **Step 1: Un-skip and write the failing tests**

Delete `@tag skip: "milmazz/bier#191"` (line 284) in `test/bier/review/rpc_adversary_test.exs`. Fixtures, in the plan's block:

```elixir
"CREATE FUNCTION #{@schema}.bag_n(#{@schema}.bag) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT ($1).n $$",
"CREATE FUNCTION #{@schema}.label(i #{@schema}.items) RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'item ' || (i).name $$",
"CREATE FUNCTION #{@schema}.label(prefix text, n int) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT prefix || n $$",
"CREATE FUNCTION #{@schema}.score(r #{@schema}.items) RETURNS int LANGUAGE sql STABLE AS $$ SELECT (r).id * 10 $$",
"CREATE FUNCTION #{@schema}.score(r int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT r $$",
```

New `describe`:

```elixir
describe "a routine whose only parameter is a composite" do
  test "is listed and callable when the parameter is named, and neither when it is not",
       %{base: base} do
    # `funcsSqlQuery`, `callable`: one unnamed argument must be bytea, json,
    # jsonb, text or xml.
    paths = json(get!(base, "/"))["paths"]

    assert Map.has_key?(paths, "/rpc/bag_desc")
    refute Map.has_key?(paths, "/rpc/bag_n")
    error!(call!(base, "bag_n", %{}), 404, "PGRST202")
  end

  test "a computed field is a routine too, beside a routine of the same name", %{base: base} do
    assert ok!(get!(base, "/items?select=id,label&id=eq.1")) ==
             [%{"id" => 1, "label" => "item one"}]

    assert ok!(call!(base, "label", %{i: %{id: 1, name: "one"}})) == "item one"
    assert ok!(call!(base, "label", %{prefix: "p", n: 1})) == "p1"
  end

  test "sharing its argument name with another overload is ambiguous", %{base: base} do
    # `matchesParams` compares names, not types.
    error!(call!(base, "score", %{r: 5}), 300, "PGRST203")

    assert ok!(get!(base, "/items?select=id,score&id=eq.2")) == [%{"id" => 2, "score" => 20}]
  end
end
```

In `test/bier/introspection_test.exs` (the frozen fixtures: `test.always_true(test.items)` is unnamed, `operators.always_true(r operators.items)` is named):

```elixir
test "functions/2 keeps a single composite argument only when it is named", %{conn: conn} do
  refute Map.has_key?(Bier.Introspection.functions(conn, ["test"]), {"test", "always_true"})

  assert [%{args: [%{name: "r"}]}] =
           Bier.Introspection.functions(conn, ["operators"])[{"operators", "always_true"}]
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs test/bier/introspection_test.exs`
Expected: 5 failures. The un-skipped test and `label`: `got 404` `PGRST202`. The listing test: `/rpc/bag_desc` is not in `paths`. `score`: `got 200`. Introspection: `nil` does not match the one-overload list.

- [ ] **Step 3: Replace the exclusion with upstream's `callable` rule**

In the `WHERE` of `functions/2`, replace the `AND NOT (…)` clause by:

```sql
AND (
  p.proargnames IS NOT NULL
  OR p.pronargs = 0
  OR (p.pronargs = 1 AND p.proargtypes[0] IN (
        'bytea'::regtype, 'json'::regtype, 'jsonb'::regtype, 'text'::regtype, 'xml'::regtype))
)
```

This is `COALESCE(a.callable, true)` of `funcsSqlQuery` written against `pg_proc` directly ("What reading upstream settled", 1). Replace the SQL comment and add the rule to the `@doc`. The statement still binds only `$1`: no `docs/injection_safety.md` change.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/review/rpc_adversary_test.exs test/bier/introspection_test.exs` — Expected: 0 failures.
Run: `mix test test/bier/request_errors_test.exs test/bier/computed_field_schema_test.exs test/bier/computed_field_search_path_test.exs` — Expected: 0 failures (their computed fields take an unnamed row and stay out).
Run: `mix test --only area:openapi`, then `mix test --only area:rpc` — Expected: 0 failures each.

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a function whose only argument is a named composite (`norm(p point3d)`, a computed field written `full_name(p people)`) is callable at `/rpc/<name>` and listed in the OpenAPI document; a routine none of whose arguments is named is in neither unless it takes the whole body. "Upgrading from 0.4" bullet: such functions appear under `/rpc` and in the document; a call naming an argument that such a function shares with a same-named routine is now a 300 `PGRST203`; a routine with only unnamed non-body arguments, which could never be called, is gone from the document. `docs/guides/api.md`, "Computed columns": one sentence — written with a named parameter the function is also a routine; written with an unnamed one, as in the example, it is only a computed column.

```bash
mix format
git add lib/bier/introspection.ex test/bier/review/rpc_adversary_test.exs test/bier/introspection_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): expose routines by PostgREST's callable rule, not by excluding composites"
```

---

### Task 4: `response.status` is read as its leading decimal

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the Calls bullet" is defined there, and it says the reads and writes plan is written against this task's `Bier.Guc` change), item 7 of "What reading upstream settled", and the fifth bullet of "Review Focus".

**Files:**
- Modify: `lib/bier/guc.ex:129-140` (`parse_status/1`) and the module's `@moduledoc`
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (the `response.status` paragraph, ~968)
- Test: `test/bier/review/rpc_adversary_test.exs:613` (un-skip, one new test)

**Interfaces:**
- Consumes / produces: `Bier.Guc.read/2` keeps returning `{:ok, %{headers, status}} | {:error, :bad_response_status_guc}`.
- `Bier.Guc.read/2` is not only a call's reader: `Bier.Mutation` reads a write's settings through it (`lib/bier/mutation.ex:488` at `c7df69d`), where a trigger sets them. `parse_status/1` is the one parser, so this task changes how a write's `response.status` is read too. The tests here go through a call; the changelog and the guide say both.

- [ ] **Step 1: Un-skip and write the failing tests**

Delete `@tag skip: "milmazz/bier#193"` above `test "the status is the leading decimal of the setting"` (line 613). Add beside it:

```elixir
test "a sign or a leading space is not a decimal", %{base: base} do
  # `Data.Text.Read.decimal` reads unsigned digits and nothing before them.
  for s <- ["+202", "-202", " 202"] do
    error!(call!(base, "set_status", %{s: s}), 500, "PGRST112")
  end
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs`
Expected: 2 failures. `'202 Accepted'`: `got 500` (`PGRST112`). `'+202'`: `got 202` (`Integer.parse/1` takes the sign).

- [ ] **Step 3: Rewrite `parse_status/1`**

The code is the leading run of ASCII digits of the setting (`~r/\A[0-9]+/`); whatever follows is dropped; no leading digit is `{:error, :bad_response_status_guc}`. The existing bounds stay: `100..599` and `sendable_status?/1`, else `PGRST112`.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/review/rpc_adversary_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures (`"teapot"` is still `PGRST112`).

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: `response.status` is read as its leading digits, for a call and for a write, so `'202 Accepted'` is 202 (it was a 500 `PGRST112`), and a signed value is refused (`'+202'` was 202). Same sentence in the guide's paragraph. "Upgrading from 0.4" bullet: a `response.status` written with a plus sign (`'+202'`) used to be taken as that status and is now a 500 `PGRST112`, as in PostgREST, whether a routine sets it or a trigger does on a write; write the digits alone. (`'-202'` and `' 202'` were already a `PGRST112`: `Integer.parse/1` reads the first as a number out of range and refuses the second.)

```bash
mix format
git add lib/bier/guc.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): read response.status as its leading decimal"
```

---

### Task 5: The exact count of a call is taken over what the routine returned

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the plan's block" of fixtures and "the Calls bullet" are defined there, and it says the reads and writes plan is written against `paged_statement/4`), item 6 of "What reading upstream settled", and the second bullet of "Review Focus".

**Files:**
- Modify: `lib/bier/query_executor.ex` — `State` (24–63), `build_function/7` (541–581), `build_simple/3` (843–871), `build_advanced/3` (938–1021), the comment in `run_function/6` (498–500), the `@moduledoc`
- Modify: `docs/injection_safety.md` ("Site-by-site"), `CHANGELOG.md`
- Test: `test/bier/review/embed_adversary_test.exs:377` (un-skip, two new tests), `test/bier/review/rpc_adversary_test.exs` (one fixture, one test), `test/bier/query_executor_count_test.exs:79-92`

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces: `State.count_source :: :window | :cte` (default `:window`); `defp paged_statement(inner_sql :: String.t(), row_expr :: String.t(), limit_sql :: String.t(), %State{}) :: String.t()`. `build_function/7` and `run_function/6` keep their signatures and results.

**The decision.** `run/5`'s remedy (a second `count(*)` statement when the page is empty) cannot be used for a call: it would run the routine twice, a second set of writes for a `VOLATILE` one. Upstream calls the routine once in a CTE and counts over it. So a counted call gets one statement of this shape, on both the flat and the embed path:

```sql
WITH _bier_cols AS (<the filtered, ordered projection over "schema"."fn"(<args>)>)
SELECT <aggregate> AS body,
       (SELECT count(*) FROM _bier_cols) AS full_count
FROM (SELECT <row> AS _bier_row FROM _bier_cols<limit/offset>) _postgrest_t
```

PostgreSQL evaluates a CTE once per statement however often it is referenced, and the page reads it in the order its `ORDER BY` produced (the same reliance `mainRead` has on `pgrst_source`). Relation reads keep the window count. A call with no count keeps today's statement.

- [ ] **Step 1: Un-skip and write the failing tests**

`test/bier/review/embed_adversary_test.exs`: delete `@tag skip: "milmazz/bier#193"` (line 377) and add to the same `describe`:

```elixir
test "of a call's result counts the rows its filters and !inner embeds keep", %{base: base} do
  assert total(get!(base, "/rpc/all_users?id=gt.1&limit=0", @exact)) == "2"
  assert total(get!(base, "/rpc/all_users?select=id,orders!inner(id)&limit=0", @exact)) == "2"
end

test "an offset past a call's last row names the real total", %{base: base} do
  resp = get!(base, "/rpc/all_users?offset=5", @exact)
  body = error!(resp, 416)

  assert body["code"] == "PGRST103"
  assert body["details"] == "An offset of 5 was requested, but there are only 3 rows."
  assert resp.headers["content-range"] == ["*/3"]
end
```

`test/bier/review/rpc_adversary_test.exs`, fixture, in the plan's block:

```elixir
"""
CREATE FUNCTION #{@schema}.note_items(what text) RETURNS SETOF #{@schema}.items
LANGUAGE plpgsql VOLATILE AS $$
BEGIN
  INSERT INTO #{@schema}.journal (note) VALUES (what);
  RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;
END $$
""",
```

and, in `describe "the call's transaction"`:

```elixir
test "an exact count runs the routine once", %{base: base, db: db} do
  resp =
    request!(:post, base <> "/rpc/note_items?limit=0",
      json: %{what: "once"},
      headers: [{"prefer", "count=exact"}]
    )

  assert resp.status == 200, "got #{resp.status}: #{resp.body}"
  assert resp.headers["content-range"] == ["*/3"]
  assert notes(db) == ["once"]
end
```

`test/bier/query_executor_count_test.exs`, `"RPC build honors the count mode"`: replace the last assertion by

```elixir
refute exact_sql =~ "OVER()"
assert exact_sql =~ "WITH _bier_cols AS ("
assert exact_sql =~ "(SELECT count(*) FROM _bier_cols) AS full_count"
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/review/embed_adversary_test.exs test/bier/review/rpc_adversary_test.exs test/bier/query_executor_count_test.exs`
Expected: 5 failures. The three `limit=0` totals are `"0"`. The 416's details say `only 0 rows` and its `Content-Range` is `*/0`. The built SQL still holds `OVER()`.

**One more reading, on this unmodified code.** The `note_items` test stops at its `Content-Range` line, so it does not show what the routine wrote. Run that one test once with the `content-range` assertion commented out, read the failure or the pass of `assert notes(db) == ["once"]`, and put the assertion back. Predicted, from reading; not run: `notes(db)` is `[]`. The page is `LIMIT 0`, PostgreSQL's Limit node returns without asking its input for a row, and the routine is that input: a `limit=0` call does not run the routine today, counted or not. After Step 3 the count reads the CTE, so a counted `limit=0` call runs the routine once, which is the test's last assertion and what upstream's statement does ("What reading upstream settled", 6: its count reads `pgrst_source`). Write down which of the two this reading showed; Step 5's "Upgrading from 0.4" bullet depends on it:

- `[]`, as predicted: the task makes a counted `limit=0` call run its routine where it did not. For a `VOLATILE` routine called by `POST` that is a write that starts happening. Step 5 adds the sentence marked for this case.
- `["once"]`: the routine already ran. Step 5 leaves that sentence out, and the comment in `run_function/6` must not claim otherwise.

- [ ] **Step 3: Add `count_source` and `paged_statement/4`**

Add `count_source: :window` to `State`. `build_function/7` sets `count_source: :cte`. Move the last two assignments of `build_simple/3` and `build_advanced/3` (`paged`, `sql`), identical but for their inner query and row expression, into `paged_statement/4`. With `full_count?: true` and `count_source: :cte` it renders the shape above; in every other case it renders exactly what the two functions render today. Rewrite the comment in `run_function/6` ("Empty RPC windows are not exercised") to say where the count comes from, and the `@moduledoc`'s paragraph on the window count to name the exception.

- [ ] **Step 4: Run and verify**

Run: the Step 2 command — Expected: 0 failures.
Run: `mix test test/bier/rpc_render_test.exs test/bier/plan_count_test.exs test/bier/rpc_setof_auth_test.exs` — Expected: 0 failures.
Run: `mix test --only area:rpc`, then `mix test --only area:pagination` — Expected: 0 failures each.

- [ ] **Step 5: Docs, changelog, commit**

`docs/injection_safety.md`, "Site-by-site": one sentence under the `QueryExecutor` entry — a counted call wraps its projection in the CTE `_bier_cols`, a fixed name, with the same bound parameters in the same order. Calls bullet: `Prefer: count=exact` on a call returning `SETOF <table>` counts what the routine returned when the page is empty. "Upgrading from 0.4" bullet: for such a call, `limit=0` used to answer 200 with a total of 0 (`Content-Range: */0`), and an offset at or past the last row a 416 saying "there are only 0 rows", also with `*/0`; both now carry the real total. An offset equal to the total is still a 416: only its total changes. If the reading in Step 2 showed `[]`, add: a counted `limit=0` call now runs the routine, once, where it used to return without running it, so a `VOLATILE` routine called that way by `POST` now does its writes.

```bash
mix format
git add lib/bier/query_executor.ex docs/injection_safety.md test/bier/review/embed_adversary_test.exs test/bier/review/rpc_adversary_test.exs test/bier/query_executor_count_test.exs CHANGELOG.md
git commit -m "fix(rpc): count a call's rows over its result, not over the page"
```

---

### Task 6: A 416 keeps the routine's `response.headers` and `response.status`

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the plan's block" of fixtures and "the Calls bullet" are defined there, and it says the reads and writes plan is written against `out_of_bounds/4`) and item 7 of "What reading upstream settled".

**Files:**
- Modify: `lib/bier/response.ex` — `render/7` (25–50), `out_of_bounds/3` (64–79)
- Modify: `CHANGELOG.md`
- Test: `test/bier/review/rpc_adversary_test.exs` (one fixture, one test)

**Interfaces:**
- Consumes: `Bier.Guc.put_headers/2`, `Bier.Guc.status/2` (unchanged). Independent of Task 5: an offset of 5 is out of bounds with either total.
- Produces: `defp out_of_bounds(conn, offset, total, guc)`, `guc` being `opts[:guc]` (`nil` on a relation read).

- [ ] **Step 1: Write the failing test**

Fixture, in the plan's block:

```elixir
"""
CREATE FUNCTION #{@schema}.h_setof_rel() RETURNS SETOF #{@schema}.items
LANGUAGE plpgsql STABLE AS $$
BEGIN
  PERFORM set_config('response.headers', '[{"X-One": "1"}]', true);
  RETURN QUERY SELECT * FROM #{@schema}.items ORDER BY id;
END $$
""",
```

Test, in `describe "response.headers and response.status"`:

```elixir
test "reach a 416 too", %{base: base} do
  exact = [{"prefer", "count=exact"}]

  resp = error!(get!(base, "/rpc/h_setof_rel?offset=5", exact), 416, "PGRST103")
  assert resp.headers["x-one"] == ["1"]

  # `overrideStatusHeaders` runs on the 416 like on any other response: a
  # status the routine set replaces it, and the body stays the range error.
  resp = get!(base, "/rpc/g_setof_rel?offset=5", exact)

  assert {resp.status, resp.headers["x-one"], resp.headers["cache-control"]} ==
           {202, ["1"], ["no-store"]}

  assert json(resp)["code"] == "PGRST103"
end
```

- [ ] **Step 2: Run it and watch it fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs`
Expected: 1 failure: `resp.headers["x-one"]` is `nil`.

- [ ] **Step 3: Thread the GUC values into `out_of_bounds/4`**

`render/7` passes `opts[:guc]`. `out_of_bounds/4` applies `Bier.Guc.put_headers(guc)` after its own `Content-Type` and `Content-Range`, and sends `Bier.Guc.status(guc, 416)`. Extend the comment above it with the `overrideStatusHeaders` reference.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/review/rpc_adversary_test.exs` — Expected: 0 failures.
Run: `mix test --only area:pagination`, then `mix test --only area:errors` — Expected: 0 failures each (1257, 1258, 1522, 1526 pin the relation 416).

- [ ] **Step 5: Changelog, commit**

Calls bullet: a call answered 416 keeps the headers the routine set, and its `response.status` when it set one. "Upgrading from 0.4" bullet: a routine returning `SETOF <table>` that sets `response.status`, asked with `Prefer: count=…` for an offset past its rows, used to answer 416; it now answers the status it set (a 202, say), with the same `PGRST103` body and `Content-Range`, as PostgREST does. A client that tells the range error by the 416 has to read the body's `code` for such a routine.

```bash
mix format
git add lib/bier/response.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md
git commit -m "fix(rpc): keep a routine's response headers and status on a 416"
```

---

### Task 7: The headers of a `PGRST` raise are validated

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the plan's block" of fixtures and "the Calls bullet" are defined there, and it says the reads and writes plan is written against this task's `Bier.Guc` change), item 8 of "What reading upstream settled", and the fourth bullet of "Review Focus".

**Files:**
- Modify: `lib/bier/guc.ex` — new `sendable_header?/2`, used by `collect_header_objects/2` (75–86)
- Modify: `lib/bier/pg_error.ex` — `handle("PGRST", pg)` (45–74), `pgrst_headers/1` (163–168), `parse_pgrst/2` (173–179)
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (the paragraph on raises, ~968–990)
- Create: `test/bier/pg_error_test.exs`
- Test: `test/bier/review/rpc_adversary_test.exs` (one fixture, one new `describe`)

**Interfaces:**
- Produces: `@spec Bier.Guc.sendable_header?(term(), term()) :: boolean()` (`@doc false`): both are binaries, the name is an RFC 9110 token, the value holds no CR, LF or NUL — today's `header_name?/1` and `header_value?/1`.
- Produces: `defp pgrst_headers(det_json :: map(), raw_detail :: binary()) :: {:ok, [{binary(), binary()}]} | {:error, binary()}`; `parse_pgrst/2` returns `{:ok, msg_json, det_json, headers} | {:error, details}`.
- `Bier.PgError.translate/1` keeps its `{status, body, headers, status_text} | nil` result. No `FallbackController` change: `PGRST121` is an envelope `translate/1` already builds.

- [ ] **Step 1: Write the failing tests**

`test/bier/pg_error_test.exs`:

```elixir
defmodule Bier.PgErrorTest do
  use ExUnit.Case, async: true

  @message ~s({"code":"X1","message":"m"})
  @hint "DETAIL must be a JSON object with obligatory keys: 'status', 'headers' and optional key: 'status_text'."

  defp raised(detail) do
    %Postgrex.Error{postgres: %{pg_code: "PGRST", message: @message, detail: detail}}
  end

  test "the headers of a PGRST raise are passed on when they can be sent" do
    detail = ~s({"status":418,"headers":{"X-Ok":"1"}})

    assert {418, %{"code" => "X1", "message" => "m"}, [{"X-Ok", "1"}], nil} =
             Bier.PgError.translate(raised(detail))
  end

  test "a header that cannot be sent makes the raise a PGRST121" do
    for headers <- [
          ~s({"X Bad":"v"}),
          ~s({"X:Bad":"v"}),
          ~s({"":"v"}),
          ~s({"X-Bad":"a\\r\\nX-Injected: 1"}),
          ~s({"X-Bad":"a\\u0000b"}),
          # `getHeaders :: Map Text Text`: only a JSON string is a value
          ~s({"X-Bad":1}),
          ~s({"X-Bad":null}),
          ~s({"X-Bad":["v"]}),
          ~s({"X-Bad":{"k":"v"}})
        ] do
      detail = ~s({"status":418,"headers":#{headers}})

      assert Bier.PgError.translate(raised(detail)) ==
               {500,
                %{
                  "code" => "PGRST121",
                  "message" => "Could not parse JSON in the \"RAISE SQLSTATE 'PGRST'\" error",
                  "details" => "Invalid JSON value for DETAIL: '#{detail}'",
                  "hint" => @hint
                }, [], nil}
    end
  end
end
```

`test/bier/review/rpc_adversary_test.exs`, fixture, in the plan's block:

```elixir
"""
CREATE FUNCTION #{@schema}.raise_headers(h text) RETURNS void LANGUAGE plpgsql STABLE AS $$
BEGIN
  RAISE sqlstate 'PGRST' USING
    message = '{"code":"X1","message":"m"}',
    detail = format('{"status":418,"headers":%s}', h);
END $$
""",
```

and a new `describe "a PGRST raise"`:

```elixir
test "sends its headers, and is a PGRST121 when one cannot be sent", %{base: base} do
  resp = call!(base, "raise_headers", %{h: ~s({"X-Ok": "1"})})
  assert {resp.status, resp.headers["x-ok"], json(resp)["code"]} == {418, ["1"], "X1"}

  for bad <- [~s({"X-Bad": "a\\r\\nX-Injected: 1"}), ~s({"X Bad": "v"}), ~s({"X-Bad": 1})] do
    resp = error!(call!(base, "raise_headers", %{h: bad}), 500, "PGRST121")
    assert resp.headers["x-injected"] in [nil, []]
  end
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/pg_error_test.exs test/bier/review/rpc_adversary_test.exs`
Expected: 2 failures. Unit: the first bad header comes back as `{418, …, [{"X Bad", "v"}], nil}` (and the object value raises `Protocol.UndefinedError`). HTTP: the line-break case is a 500 whose body is not the `PGRST121` envelope.

- [ ] **Step 3: Share the check and fail the parse**

`Bier.Guc`: add `sendable_header?/2` and call it from `collect_header_objects/2` in place of the two private predicates' conjunction. `Bier.PgError`: `pgrst_headers/2` returns `{:error, error_detail({:detail, raw_detail})}` when a pair of the `headers` object fails `Bier.Guc.sendable_header?/2`; `parse_pgrst/2` gains it as a fourth `with` clause, so the failure takes the existing `PGRST121` branch of `handle("PGRST", pg)` with the `DETAIL` hint. A missing or non-object `headers` stays `[]`, as today. Drop the `to_string/1` calls: both sides are binaries once checked.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/pg_error_test.exs test/bier/review/rpc_adversary_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures.
Run: `mix test --only area:errors` — Expected: 0 failures (1512–1514 and the `raise_sqlstate_test*` cases).

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a `PGRST` raise naming a header that cannot be sent (a space or colon in the name, a line break or NUL in the value) is a 500 `PGRST121`; it was a bare 500. "Upgrading from 0.4" bullet: a header value in a `PGRST` raise must be a JSON string, as in PostgREST — `{"headers": {"X-Count": 1}}` used to send `X-Count: 1` and is now a 500 `PGRST121`. One sentence in the guide.

```bash
mix format
git add lib/bier/guc.ex lib/bier/pg_error.ex test/bier/pg_error_test.exs test/bier/review/rpc_adversary_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): validate the headers of a PGRST raise"
```

---

### Task 8: A set-returning function over a media domain is an ordinary call

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the Calls bullet" is defined there; this task's fixtures go in its own new test file, not in "the plan's block") and item 9 of "What reading upstream settled".

The issue suggests an empty body for `rows: []`. Upstream never gets there: a set-returning function is not a media handler ("What reading upstream settled", 9), and a function that is not set-returning yields exactly one row. The same rule is missing from `Bier.Rpc.routine_producers/1`, where a `SETOF "application/octet-stream"` function returning two rows crashes in `result_body/2`.

**Files:**
- Modify: `lib/bier/custom_media.ex` — `maybe_rpc/4` (76–82), `media_domain?/1` (198–199, removed), new `handler_mime/1`
- Modify: `lib/bier/rpc.ex` — `routine_producers/1`, `return_media_type/1` (removed) (706–719 at `c7df69d`)
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (~976)
- Create: `test/bier/custom_media_functions_test.exs`

**Interfaces:**
- Produces: `@spec Bier.CustomMedia.handler_mime(map()) :: String.t() | nil` (`@doc false`). `nil` when `fn_def.retset` is true or the return type names no media type; otherwise the domain's name, unquoted and without its schema: the double-quoted identifier that **ends** `fn_def.ret_type` (`format_type` text such as `"*/*"`, `public."*/*"`, `"application/vnd.geo2+json"`) when it holds a `/`. The match is anchored at the end of the text (`\z` right after the closing quote): `"*/*"[]`, an array of the domain, is another type and names no media type, as upstream's join on the return type's own oid has it ("What reading upstream settled", 9). Task 9 consumes it.

- [ ] **Step 1: Write the failing tests**

Create `test/bier/custom_media_functions_test.exs`. It is booted the way `test/bier/rpc_response_gucs_test.exs` is, with one difference taken from `test/bier/review/rpc_adversary_test.exs`: the instance is started with `db_tx_end: :commit`. `Bier.ConformanceServer.base_opts/0` carries `db_tx_end: :rollback`, under which every request's transaction is rolled back, and this file's first HTTP test reads the row a call wrote. The `db` connection goes into the context for that reason too.

```elixir
defmodule Bier.CustomMediaFunctionsTest do
  @moduledoc """
  Functions returning a media-type domain (#196): which of them are media
  handlers, which requests a handler answers, and what it sends.

  Expected values are PostgREST v16.6's: `mediaHandlers` (`SchemaCache.hs`),
  `negotiateContent` (`Plan/Negotiate.hs`), `customFuncF`
  (`Query/SqlFragment.hs`).
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @schema "media_fn_test"

  setup_all do
    base = Bier.ConformanceServer.base_opts()

    conn_opts =
      base
      |> Keyword.take([:hostname, :port, :database, :username, :password])
      |> Keyword.put(:pool_size, 1)

    db = start_supervised!({Postgrex, conn_opts})

    for sql <- [
          "DROP SCHEMA IF EXISTS #{@schema} CASCADE",
          "CREATE SCHEMA #{@schema}"
          # … then the fixtures below, in the order given
        ] do
      Postgrex.query!(db, sql, [])
    end

    port = TestPorts.free_port()

    # `base_opts/0` rolls every request back; `none()` must leave its row.
    opts =
      Keyword.merge(base,
        name: :"media_fn_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: [@schema],
        db_tx_end: :commit
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)

    on_exit(fn ->
      if Process.alive?(pid), do: stop_instance(pid)
      {:ok, cleanup} = Postgrex.start_link(conn_opts)
      Postgrex.query!(cleanup, "DROP SCHEMA IF EXISTS #{@schema} CASCADE", [])
      GenServer.stop(cleanup)
    end)

    %{base: "http://127.0.0.1:#{port}", db: db}
  end

  setup %{db: db} do
    Postgrex.query!(db, "TRUNCATE #{@schema}.journal RESTART IDENTITY", [])
    :ok
  end

  # … the tests of Step 1 (and, later, of Task 9) go here

  defp request!(method, url, opts \\ []) do
    Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
  end

  defp notes(db) do
    Postgrex.query!(db, "SELECT note FROM #{@schema}.journal ORDER BY id", []).rows
    |> List.flatten()
  end

  # The instance is linked to the process that started it, which is gone by
  # the time `on_exit` runs.
  defp stop_instance(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
```

Fixtures, after the two statements above (the `public."*/*"` and `public."application/octet-stream"` domains come with the conformance fixtures):

```elixir
"CREATE TABLE #{@schema}.journal (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, note text)",
~s|CREATE DOMAIN #{@schema}."text/x-note" AS bytea|,
"""
CREATE FUNCTION #{@schema}.none() RETURNS SETOF public."*/*" LANGUAGE plpgsql VOLATILE AS $$
BEGIN
  INSERT INTO #{@schema}.journal (note) VALUES ('ran');
  RETURN;
END $$
""",
"""
CREATE FUNCTION #{@schema}.two() RETURNS SETOF public."*/*" LANGUAGE sql STABLE AS
$$ SELECT convert_to(x, 'UTF8')::public."*/*" FROM unnest(ARRAY['a', 'b']) x $$
""",
"""
CREATE FUNCTION #{@schema}.two_octets() RETURNS SETOF public."application/octet-stream"
LANGUAGE sql STABLE AS
$$ SELECT convert_to(x, 'UTF8')::public."application/octet-stream" FROM unnest(ARRAY['a', 'b']) x $$
""",
"""
CREATE FUNCTION #{@schema}.page() RETURNS public."*/*" LANGUAGE plpgsql STABLE AS $$
BEGIN
  PERFORM set_config('response.headers', '[{"Content-Type": "text/html; charset=utf-8"}]', true);
  RETURN convert_to('<h1>hello</h1>', 'UTF8');
END $$
""",
"""
CREATE FUNCTION #{@schema}.plain() RETURNS public."*/*" LANGUAGE sql STABLE AS
$$ SELECT convert_to('bytes', 'UTF8')::public."*/*" $$
""",
"""
CREATE FUNCTION #{@schema}.note() RETURNS #{@schema}."text/x-note" LANGUAGE sql STABLE AS
$$ SELECT convert_to('a note', 'UTF8')::#{@schema}."text/x-note" $$
"""
```

Tests for this task:

```elixir
describe "handler_mime/1" do
  test "reads the domain's name out of format_type's text" do
    mime = &Bier.CustomMedia.handler_mime(%{retset: &2, ret_type: &1})

    assert mime.(~s("*/*"), false) == "*/*"
    assert mime.(~s(public."application/vnd.geo2+json"), false) == "application/vnd.geo2+json"
    assert mime.("integer", false) == nil
    assert mime.(~s("*/*"), true) == nil

    # An array of the domain is another type: `mediaHandlers` joins on the
    # return type's own oid.
    assert mime.(~s("*/*"[]), false) == nil
    assert mime.(~s(public."application/octet-stream"[]), false) == nil
  end
end

describe "a set-returning function over a media domain is an ordinary call" do
  test "returning no rows is an empty array, and its write stands", %{base: base, db: db} do
    resp = request!(:post, base <> "/rpc/none", json: %{})

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
    assert resp.body == "[]"
    assert notes(db) == ["ran"]
  end

  test "returning rows is a JSON array of them", %{base: base} do
    resp = request!(:get, base <> "/rpc/two")

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
    assert Bier.json_library().decode!(resp.body) == ["\\x61", "\\x62"]
  end

  test "registers no octet-stream handler", %{base: base} do
    resp =
      request!(:get, base <> "/rpc/two_octets", headers: [{"accept", "application/octet-stream"}])

    assert resp.status == 406, "got #{resp.status}: #{resp.body}"
    assert Bier.json_library().decode!(resp.body)["code"] == "PGRST107"
  end
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/custom_media_functions_test.exs`
Expected: 4 failures. `handler_mime/1` is undefined. `none`: `got 500` (`CaseClauseError` in `run_media_fn/3`). The test stops at its status line; the journal row is there all the same, because the instance commits and the crash comes after the transaction — which is the issue's "after its transaction committed", and why the test's last line can hold once the status does. Under `base_opts/0`'s `db_tx_end: :rollback` it never could: the row would be rolled back before and after the fix. `two`: the body is `a` under `application/octet-stream`. `two_octets`: `got 500` (`FunctionClauseError` in `result_body/2`).

- [ ] **Step 3: Add `handler_mime/1` and use it in both places**

`handler_mime/1` reads the name with a pattern anchored at the end of the text, such as `~r/"([^"]*\/[^"]*)"\z/`, so that nothing may follow the closing quote. `Bier.CustomMedia.maybe_rpc/4` takes the function-handler path when `handler_mime(fn_def)` is not `nil`, and the aggregate path otherwise; delete `media_domain?/1`. `Bier.Rpc.routine_producers/1` adds `:octet` when `Bier.CustomMedia.handler_mime(fn_def) == "application/octet-stream"`; delete `return_media_type/1` (it also misread a name holding a dot). Both comments cite `NOT proretset` in `mediaHandlers`.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/custom_media_functions_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures.
Run: `mix test --only area:content_negotiation` — Expected: 0 failures (1622, 1623, 1636, 1638).

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a `SETOF` function over a media-type domain that returned no rows was a bare 500 after its transaction had committed. "Upgrading from 0.4" bullet: such a function is no longer a media handler, as in PostgREST — it answers a JSON array of its rows, where it used to answer its first row as `application/octet-stream`; return the domain itself, not a set of it, to serve bytes. One sentence in the guide.

```bash
mix format
git add lib/bier/custom_media.ex lib/bier/rpc.ex test/bier/custom_media_functions_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): a set-returning function is not a media handler"
```

---

### Task 9: A function returning the `*/*` domain answers any `Accept` (unverified in #196)

**Brief:** besides Global Constraints, give the executor "Before the first task" ("the Calls bullet" is defined there), item 9 of "What reading upstream settled" with its three sub-items, the last three bullets of "Review Focus", and Step 1 of Task 8 (the test file, its `setup_all` and its fixtures, which this task extends).

The issue marks this item unverified, so the reproduction decides whether the task exists. From reading: `fn_def.ret_type` is `format_type` text, `"*/*"` with its quotes (checked on the fixture database), so the first clause of `any_or_matches?/2` matches no real return type, and the second matches only through its `mt.symbol == :any`. Today a function returning any media-type domain is its own handler exactly when the request accepts `*/*` (or sends no `Accept`); every other request goes on to `Bier.Rpc.run/4` and the built-in producers, where `text/html` is a 406.

Making the two clauses compare the domain's name is not the fix: it would answer some requests the function must not answer and break others. What upstream does is item 9 of "What reading upstream settled"; four things follow from it, each with a test below.

- **The vendored types never reach the function.** `any_or_matches?(_conn, "*/*")` holding for every request would hand `Accept: application/vnd.pgrst.plan+json` and `application/vnd.pgrst.object+json` to a `*/*`-domain function, and answer its bytes where today's answer, and upstream's, is an `EXPLAIN` and the singular object. `Bier.MediaType.parse_accept/1` tells them apart by the struct's `symbol`: `:plan`, `:singular` and `:array_strip`.
- **A domain that is not over `bytea`.** The handler's statement is `SELECT <call>::bytea`. The frozen fixtures have functions returning media-type domains over `json`, `jsonb` and `text` (`public."application/json"`, `public."application/vnd.geo2+json"`, `public."text/tab-separated-values"`), and Task 3 makes more of them routines. Predicted from PostgreSQL's cast rules, not run: there is no cast from `json` or `jsonb` to `bytea`, so matching such a function by its own type would turn today's answer to `Accept: application/json` (the built-in JSON) into an error. The handler has to send what upstream sends for the domain's base type, and `fn_def` does not carry that type today.
- **`Accept: */*` on a domain named after one media type.** Upstream gives that request to the built-in JSON handler, not to the function; today's second clause gives it to the function.
- **`?select=`.** Upstream's function handler is out of the negotiation when the request has a non-default select.

**Files:**
- Modify: `lib/bier/introspection.ex` — `functions/2` (238–283: one column, the `@doc`), `build_function/1` (285–349)
- Modify: `lib/bier/custom_media.ex` — `maybe_rpc/4` (76–82, as Task 8 leaves it), `run_media_fn/3` (111–129), `any_or_matches?/2` (202–207, replaced)
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (~976)
- Test: `test/bier/custom_media_functions_test.exs`, `test/bier/introspection_test.exs` (one test)

**Interfaces:**
- Consumes: `Bier.CustomMedia.handler_mime/1`, the test file and the fixtures `page`, `plain`, `note` from Task 8.
- Produces: `fn_def.ret_base_type :: String.t() | nil` in every routine `Bier.Introspection.functions/2` returns: the `format_type` text of the type a returned domain is declared over (`"bytea"`, `"text"`, `"json"`, `"jsonb"`, …), `nil` when the return type is not a domain. One level only: for a domain over a domain it is the inner domain's name.
- `Bier.Rpc.routine_producers/1` is not touched.

- [ ] **Step 1: Write the reproduction tests**

Two more domains and two more functions, at the end of the fixture list of `test/bier/custom_media_functions_test.exs` (after `note`): a domain over `text` and one over `json`, to go with `note`'s over `bytea`.

```elixir
~s|CREATE DOMAIN #{@schema}."text/x-memo" AS text|,
~s|CREATE DOMAIN #{@schema}."application/x-doc+json" AS json|,
"""
CREATE FUNCTION #{@schema}.memo() RETURNS #{@schema}."text/x-memo" LANGUAGE sql STABLE AS
$$ SELECT 'a memo'::#{@schema}."text/x-memo" $$
""",
"""
CREATE FUNCTION #{@schema}.doc() RETURNS #{@schema}."application/x-doc+json" LANGUAGE sql STABLE AS
$$ SELECT '{"a": 1}'::#{@schema}."application/x-doc+json" $$
"""
```

Five tests. The expected values are upstream's by item 9 of "What reading upstream settled"; none of them was run, here or against PostgREST.

```elixir
describe "a function returning a media domain" do
  test "the */* domain answers any Accept", %{base: base} do
    resp = request!(:get, base <> "/rpc/page", headers: [{"accept", "text/html"}])

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.body == "<h1>hello</h1>"
    assert resp.headers["content-type"] == ["text/html; charset=utf-8"]

    # CustomMediaSpec: "app/bingo" is accepted and answered as octet-stream.
    # `(routine, */*)` is looked up before the built-in handler of a type, so
    # application/json and text/csv get the bytes too.
    for accept <- ["app/bingo", "application/json", "text/csv"] do
      resp = request!(:get, base <> "/rpc/plain", headers: [{"accept", accept}])

      assert {resp.status, resp.body, resp.headers["content-type"]} ==
               {200, "bytes", ["application/octet-stream"]}
    end
  end

  test "the */* domain does not take the vendored types", %{base: base} do
    # `matchMT`: these keep their own handlers, "they cannot be overridden".
    object = [{"accept", "application/vnd.pgrst.object+json"}]
    resp = request!(:get, base <> "/rpc/plain", headers: object)

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"

    assert resp.headers["content-type"] ==
             ["application/vnd.pgrst.object+json; charset=utf-8"]

    assert Bier.json_library().decode!(resp.body) == "\\x6279746573"

    plan = [{"accept", "application/vnd.pgrst.plan+json"}]
    resp = request!(:get, base <> "/rpc/plain", headers: plan)

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert hd(resp.headers["content-type"]) =~ "application/vnd.pgrst.plan+json"
    assert [%{"Plan" => _}] = Bier.json_library().decode!(resp.body)
  end

  test "the function is not the handler when the request has a select", %{base: base} do
    # `lookupHandler`: both routine-keyed probes are behind `when' defaultSelect`.
    resp = request!(:get, base <> "/rpc/page?select=x", headers: [{"accept", "text/html"}])

    assert resp.status == 406, "got #{resp.status}: #{resp.body}"
    assert Bier.json_library().decode!(resp.body)["code"] == "PGRST107"
  end

  test "a specific domain answers its own media type, as that type", %{base: base} do
    # The body is the value as PostgreSQL sends it: a bytea's bytes, a text's
    # text, a json's text as it was written.
    for {function, type, body} <- [
          {"note", "text/x-note", "a note"},
          {"memo", "text/x-memo", "a memo"},
          {"doc", "application/x-doc+json", ~s({"a": 1})}
        ] do
      resp = request!(:get, base <> "/rpc/" <> function, headers: [{"accept", type}])

      assert {resp.status, resp.body, resp.headers["content-type"]} == {200, body, [type]}
    end
  end

  test "a specific domain does not answer */*, which is the built-in JSON", %{base: base} do
    # `lookupHandler`: nothing is keyed `(routine, */*)` for this function, so
    # `*/*` falls through to `(anyelement, */*)`.
    for headers <- [[], [{"accept", "*/*"}]] do
      resp = request!(:get, base <> "/rpc/note", headers: headers)

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
      assert Bier.json_library().decode!(resp.body) == "\\x61206e6f7465"
    end

    # The first accepted type that anything serves is the pick.
    resp = request!(:get, base <> "/rpc/note", headers: [{"accept", "text/html, text/x-note"}])
    assert {resp.status, resp.body} == {200, "a note"}

    json_first = [{"accept", "application/json, text/x-note"}]
    resp = request!(:get, base <> "/rpc/note", headers: json_first)
    assert resp.headers["content-type"] == ["application/json; charset=utf-8"]
  end
end
```

In `test/bier/introspection_test.exs`, on the frozen fixtures (`test.ret_any_mt()` returns `public."*/*"`, over `bytea`; `test.tsv_final` returns `public."text/tab-separated-values"`, over `text`; `test.geo2json_final` returns `public."application/vnd.geo2+json"`, over `jsonb`; `test.get_lines()` returns `SETOF test.lines`):

```elixir
test "functions/2 carries the base type of a returned domain", %{conn: conn} do
  fns = Bier.Introspection.functions(conn, ["test"])

  assert [%{ret_base_type: "bytea"}] = fns[{"test", "ret_any_mt"}]
  assert [%{ret_base_type: "text"}] = fns[{"test", "tsv_final"}]
  assert [%{ret_base_type: "jsonb"}] = fns[{"test", "geo2json_final"}]
  assert [%{ret_base_type: nil}] = fns[{"test", "get_lines"}]
end
```

- [ ] **Step 2: Run them on the code as it stands**

Run: `mix test test/bier/custom_media_functions_test.exs test/bier/introspection_test.exs`
Expected if the item reproduces, from reading; not run: 4 failures, and the other two new tests pass.

- "the */* domain answers any Accept": `got 406` (`PGRST107`), on `text/html`. This is #196's item.
- "a specific domain answers its own media type": `{406, …}` for `note`.
- "a specific domain does not answer */*": the `Content-Type` is `application/octet-stream` (and the body `a note`): today the request goes to the function.
- The introspection test: the maps have no `ret_base_type`.
- "does not take the vendored types" and "not the handler when the request has a select" **pass**: they pin what the code answers today, and must still pass after Step 3, which is what they are for. If one of them fails here, the expected value in this plan is wrong, not the code: correct it to what the unmodified code answers, and say so in the pull request.

What the run decides:

- **The first test fails.** The item reproduces. Go on to Step 3.
- **The first test passes, and the fourth or the fifth fails.** The `*/*` half does not reproduce and the rest does. Keep the task and go on to Step 3; comment on #196 with the first test and its result, saying its item did not reproduce; in Step 5, leave the 406 out of the changelog sentence.
- **The first, fourth and fifth all pass.** Nothing here reproduces. Comment on #196 with the tests and their result, remove this task's fixtures and tests (the introspection test included), and skip to Task 10.

- [ ] **Step 3: Pick and render as upstream's function handler does**

Three edits. Nothing here changes which functions are handlers (Task 8's `handler_mime/1`).

**The base type.** In the `SELECT` list of `Bier.Introspection.functions/2`, right after `format_type(p.prorettype, NULL) AS ret_type,`:

```sql
CASE WHEN ret_t.typtype = 'd' THEN format_type(ret_t.typbasetype, NULL) END AS ret_base_type,
```

`build_function/1` matches the row by position: add `ret_base_type` right after `ret_type` in its pattern, and `ret_base_type: ret_base_type` to the map. Add the field to the `@doc`. The statement still binds only `$1`.

**Who answers.** `maybe_rpc/4` hands the domain's name on, and `any_or_matches?/2` gives way to upstream's walk over the accepted types:

```elixir
def maybe_rpc(conn, config, fn_def, run_call) do
  case handler_mime(fn_def) do
    nil -> run_rpc_aggregate(conn, config, run_call)
    mime -> run_media_fn(conn, config, fn_def, mime, run_call)
  end
end

# `negotiateContent` (`Plan/Negotiate.hs`): the accepted types are tried in
# the client's order, and the first one that anything serves is the pick. The
# function is a candidate only under the default select (`when' defaultSelect`).
defp function_handler?(conn, config, mime) do
  accepts = Negotiation.accept(conn) |> MediaType.parse_accept()

  default_select?(conn) and
    Enum.find_value(accepts, &served_by(&1, mime, config.db_plan_enabled)) == :function
end

# `matchMT`: the vendored types keep their own handlers ("they cannot be
# overridden"). A plan is one of them while the plan is enabled, and matches
# nothing when it is not.
defp served_by(%MediaType{symbol: symbol}, _mime, _plan?)
     when symbol in [:singular, :array_strip],
     do: :builtin

defp served_by(%MediaType{symbol: :plan}, _mime, plan?), do: if(plan?, do: :builtin)

# `lookupHandler`: `(routine, */*)` answers any other type, `(routine, type)`
# its own …
defp served_by(%MediaType{}, "*/*", _plan?), do: :function
defp served_by(%MediaType{mime: mime}, mime, _plan?), do: :function

# … and `(anyelement, type)` is a built-in handler for these four.
defp served_by(%MediaType{symbol: symbol}, _mime, _plan?)
     when symbol in [:any, :json, :csv, :geojson],
     do: :builtin

defp served_by(%MediaType{}, _mime, _plan?), do: nil
```

`:plan`, `:singular` and `:array_strip` are the symbols `Bier.MediaType.decode/1` gives `application/vnd.pgrst.plan[+json|+text]`, `application/vnd.pgrst.object[+json]` and `application/vnd.pgrst.array+json;nulls=stripped`; the bare array type decodes to `:json`. `:builtin` and no match both end in `:no_handler`, so `Bier.Rpc.run/4` answers as it does today: the plan, the singular object, JSON, CSV, or the 406. `default_select?/1` is the module's own, the one `maybe_relation/3` uses: any `select` parameter counts as not default.

**What it sends.** `run_media_fn/3` becomes `run_media_fn/5`, taking `config` and `mime`. It returns `:no_handler` unless `function_handler?(conn, config, mime)`, and otherwise runs `media_fn_sql/2` where it ran `"SELECT #{call}::bytea"`, and sends `media_fn_body/2` of the value as `media_fn_type/1` of the domain:

```elixir
# The handler answers as its domain's name; `*/*` resolves to octet-stream
# (`resolved_media_type` in `mediaHandlers`).
defp media_fn_type("*/*"), do: "application/octet-stream"
defp media_fn_type(mime), do: content_type(mime)

# Upstream sends the value as PostgreSQL's binary protocol carries it
# (`customFuncF`, `standardRow`): for `text` and `json` that is their text,
# for `jsonb` its text behind the `0x01` of case 1636. Any other base type
# keeps the statement this function always ran, which is right for `bytea`.
defp media_fn_sql(call, base) when base in ["text", "json", "jsonb"],
  do: "SELECT #{call}::text"

defp media_fn_sql(call, _base), do: "SELECT #{call}::bytea"

defp media_fn_body("jsonb", value) when is_binary(value), do: soh(value)
defp media_fn_body(_base, value), do: octet(value)
```

`base` is `fn_def.ret_base_type`. `content_type/1`, `soh/1` and `octet/1` are the module's own. A header the routine set still replaces the `Content-Type` (`send_body/4`). Rewrite the comments in `run_media_fn` and the paragraph of the `@moduledoc` on function handlers to say which requests the function answers and why. No `docs/injection_safety.md` change: that document has no entry for this statement, and the new one differs from it by a constant cast.

Two limits, to say in the code's comments and not to fix here. A domain over another domain, or over a type other than these four, keeps the `::bytea` statement: nothing changes for it. And an `anyelement` aggregate is still not tried for a function returning a media-type domain, which upstream's third probe would do.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/custom_media_functions_test.exs test/bier/introspection_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures.
Run: `mix test --only area:content_negotiation`, then `mix test --only area:rpc`, then `mix test --only area:openapi` — Expected: 0 failures each. Case 1622 (`Accept: application/octet-stream` on a function returning that domain) is now answered by the function's handler where `Bier.Rpc`'s `:octet` producer answered it; from reading, the response it pins is the same.

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a function returning the `*/*` domain answers whatever the request accepts, the vendored types aside (`application/vnd.pgrst.object+json`, the nulls-stripped array, `application/vnd.pgrst.plan`): a type Bier does not produce itself, such as `text/html`, was a 406. A function returning a domain named after a media type answers a request for that type, as that type; that was a 406 too, unless Bier produces the type itself. The body is the value as PostgreSQL holds it: the bytes of a `bytea`, the text of a `text`, `json` or `jsonb`.

"Upgrading from 0.4" bullet, three sentences, each a request that was answered before and is answered differently now, as in PostgREST:

- A function returning the `*/*` domain, asked with `Accept: application/json` or `text/csv`, used to answer the JSON or CSV rendering of its value (`"\\x6279…"`); it now answers the value itself, as `application/octet-stream` or the `Content-Type` the function set.
- A function returning a domain named after one media type (`"image/png"`), asked with `Accept: */*` or with no `Accept`, used to answer its bytes as `application/octet-stream`; that request is now the JSON rendering. Ask for the type by name, or return the `*/*` domain.
- A call with a `select` parameter is never answered by the function's own handler: it is rendered by the built-in producers, whatever the function returns.

Guide (~976): add "whatever the request's `Accept`, the vendored media types aside" to the sentence on the `*/*` domain, and one sentence saying a function returning a domain named after a media type answers a request that names that type.

```bash
mix format
git add lib/bier/introspection.ex lib/bier/custom_media.ex test/bier/custom_media_functions_test.exs test/bier/introspection_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): pick and render a media-domain function's handler as PostgREST does"
```

---

### Task 10: Gates and pull request

**Brief:** besides Global Constraints, give the executor "Before the first task" and, for the pull request's body, the titles of Tasks 1 to 9 with what each task's Step 5 put in `CHANGELOG.md`.

**Files:** none.

- [ ] **Step 1: No skip tag of this plan is left**

Run: `grep -n 'skip: "milmazz/bier#19[136]"' test/bier/review/rpc_adversary_test.exs test/bier/review/embed_adversary_test.exs`
Expected: no output (at `c7df69d` these were lines 284, 381 and 613 of the first file and 377 of the second; the #192 tags belong to the fidelity plan).

- [ ] **Step 2: Every gate**

Run: `mix precommit`
Expected: every step passes. The last step is one ExUnit run of the whole suite, so its summary is the whole suite's and not the `855 passed, 5 excluded` of Global Constraints, which is what the conformance file prints when run alone. From reading ExUnit's formatter in the pinned Elixir 1.20 (`ex_unit/cli_formatter.ex`, `print_summary/2`); not run: the line is `Result: <n> passed, <k> skipped, 5 excluded`, where `<n>` counts every test that ran in every file, `, <k> skipped` is there only while skip tags of the plans not yet merged remain in `test/bier/review/`, and a failing run reads `Result: <a>/<b> passed` with a `Failed:` line under it. What to read in it: no `Failed:` line, and `5 excluded` — `test/test_helper.exs` excludes only `:pending`, the tag of the five conformance cases the suite does not run. For the figure of Global Constraints itself, run `mix test test/conformance/conformance_test.exs`: `Result: 855 passed, 5 excluded`.

- [ ] **Step 3: Open the pull request**

One PR from `fix/calls-followups`, titled `fix(rpc): calls follow-ups (#191, #193, #196)`. Its body lists the nine behaviors and every "Upgrading from 0.4" bullet the tasks added, and says #191 is closed by it. On the two issues it does not close, it says where they stand. #196: nothing is left once this merges (its "Arguments" item was the fidelity plan's), unless Task 9 was dropped, in which case the body links the comment on #196. #193: this plan covers its "Calls" section only; its "Requests" and "Writes" items belong to the reads and writes plan, its "CORS" and "Standalone server" items to the auth plan, and its "Realtime" items to the realtime plan — three plans, as the index's table has it. If Task 9 was done, the body also names the two limits its Step 3 left in the code (a domain over another domain; no `anyelement` aggregate for a function returning a media-type domain), so that they get an issue.
