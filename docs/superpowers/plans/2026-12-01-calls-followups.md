# Calls Follow-ups (`/rpc`) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `/rpc` calls and their responses match PostgREST v16.6 on the nine divergences left by the reviews of #194: overload fallback, required `VARIADIC`, composite-argument routines, `response.status`, the exact count of a call, the 416, `PGRST` raise headers, and functions returning a media-type domain.

**Architecture:** Each divergence is one decision in one function: which routines the schema cache holds (`Bier.Introspection.functions/2`), which overload a request resolves to (`Bier.Rpc`), how a call's statement counts (`Bier.QueryExecutor`), and what the response keeps (`Bier.Guc`, `Bier.Response`, `Bier.PgError`, `Bier.CustomMedia`). No new module and no new error shape; one new statement shape (Task 5).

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

---

## Before the first task

- This plan is rebased on the **JSON body fidelity plan** (#192 and the #196 "Arguments" item), which rewrites how `Bier.Rpc` binds JSON-body argument values. Nothing here changes how a value is bound or cast. Tasks 1 and 2 edit overload resolution in `Bier.Rpc`: they give behavior and function names; line numbers for `lib/bier/rpc.ex` are as of `main` at `c7df69d` and will have moved.
- Branch `fix/calls-followups`. `ssh-add -l` lists the signing key. `git submodule update --init` has run.
- Every `mix test …` command reloads the fixture database first (the `mix test` alias), so run one at a time.
- This plan is executed **before the reads and writes plan**, which is written against three things it leaves: `Response.out_of_bounds/4` (Task 6), `paged_statement/4` (Task 5) and the `Bier.Guc` changes of Tasks 4 and 7. Keep those names.
- Three files are shared with the other two plans and will conflict on rebase in a mechanical way: the fixture list in `setup_all` of `test/bier/review/rpc_adversary_test.exs` (add this plan's fixtures as one block at the end of the list, under a `# ---- calls follow-ups (#191, #193, #196) ----` comment), `CHANGELOG.md` (`## Unreleased`) and `docs/guides/api.md`.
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
9. **`mediaHandlers` (`SchemaCache.hs`) registers a function as a media handler only when `NOT proretset`.** The handler's media type is the domain's name, except that `*/*` resolves to `application/octet-stream`. `lookupHandler` (`Plan/Negotiate.hs`) tries `(routine, */*)` first for every accepted type, so a function returning the `*/*` domain answers any `Accept`.

---

### Task 1: A `VARIADIC` parameter without a default is required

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
git add lib/bier/rpc.ex lib/bier/openapi.ex test/bier/review/rpc_adversary_test.exs test/bier/openapi_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): a VARIADIC parameter without a default is required"
```

---

### Task 2: Keys that fit no named overload fall through to the whole-body overload

Follows the fidelity plan (edits overload resolution in `Bier.Rpc`).

**Files:**
- Modify: `lib/bier/rpc.ex` — `resolve_overload/2` (320–362 at `c7df69d`), `named_choice/2`
- Modify: `CHANGELOG.md`
- Test: `test/bier/review/rpc_adversary_test.exs` (two fixtures, one test in `describe "overloads"`)

**Interfaces:**
- Consumes: `named_match?/3` as left by Task 1; `takes_body?/2`, `bind_unnamed/2`, `bind_named_args/2` as the fidelity plan leaves them.
- Produces: `resolve_overload/2` keeps its three results, `{:ok, fn_def, args} | {:ambiguous, candidates} | :error`.

- [ ] **Step 1: Write the failing test**

Fixtures, in the plan's block of `setup_all`:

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

Append to the Calls bullet: with a whole-body overload beside named ones (`f(json)`, `f(a int)`), a body whose keys fit no named overload is passed to `f(json)`; it was a 404.

```bash
git add lib/bier/rpc.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md
git commit -m "fix(rpc): fall back to the whole-body overload when no named one fits"
```

---

### Task 3: A routine whose only argument is a named composite is a routine (#191)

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
git add lib/bier/introspection.ex test/bier/review/rpc_adversary_test.exs test/bier/introspection_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): expose routines by PostgREST's callable rule, not by excluding composites"
```

---

### Task 4: `response.status` is read as its leading decimal

**Files:**
- Modify: `lib/bier/guc.ex:129-140` (`parse_status/1`) and the module's `@moduledoc`
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (the `response.status` paragraph, ~968)
- Test: `test/bier/review/rpc_adversary_test.exs:613` (un-skip, one new test)

**Interfaces:**
- Consumes / produces: `Bier.Guc.read/2` keeps returning `{:ok, %{headers, status}} | {:error, :bad_response_status_guc}`.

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

Calls bullet: `response.status` is read as its leading digits, so `'202 Accepted'` is 202 (it was a 500 `PGRST112`), and a signed value is refused (`'+202'` was 202). Same sentence in the guide's paragraph.

```bash
git add lib/bier/guc.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): read response.status as its leading decimal"
```

---

### Task 5: The exact count of a call is taken over what the routine returned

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

`test/bier/review/rpc_adversary_test.exs`, fixture:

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

- [ ] **Step 3: Add `count_source` and `paged_statement/4`**

Add `count_source: :window` to `State`. `build_function/7` sets `count_source: :cte`. Move the last two assignments of `build_simple/3` and `build_advanced/3` (`paged`, `sql`), identical but for their inner query and row expression, into `paged_statement/4`. With `full_count?: true` and `count_source: :cte` it renders the shape above; in every other case it renders exactly what the two functions render today. Rewrite the comment in `run_function/6` ("Empty RPC windows are not exercised") to say where the count comes from, and the `@moduledoc`'s paragraph on the window count to name the exception.

- [ ] **Step 4: Run and verify**

Run: the Step 2 command — Expected: 0 failures.
Run: `mix test test/bier/rpc_render_test.exs test/bier/plan_count_test.exs test/bier/rpc_setof_auth_test.exs` — Expected: 0 failures.
Run: `mix test --only area:rpc`, then `mix test --only area:pagination` — Expected: 0 failures each.

- [ ] **Step 5: Docs, changelog, commit**

`docs/injection_safety.md`, "Site-by-site": one sentence under the `QueryExecutor` entry — a counted call wraps its projection in the CTE `_bier_cols`, a fixed name, with the same bound parameters in the same order. Calls bullet: `Prefer: count=exact` on a call returning `SETOF <table>` counts what the routine returned when the page is empty. "Upgrading from 0.4" bullet: for such a call, `limit=0` or an offset at the end used to report a total of 0 (`Content-Range: */0`), and an offset past the end a 416 saying "there are only 0 rows"; both now carry the real total.

```bash
git add lib/bier/query_executor.ex docs/injection_safety.md test/bier/review/embed_adversary_test.exs test/bier/review/rpc_adversary_test.exs test/bier/query_executor_count_test.exs CHANGELOG.md
git commit -m "fix(rpc): count a call's rows over its result, not over the page"
```

---

### Task 6: A 416 keeps the routine's `response.headers` and `response.status`

**Files:**
- Modify: `lib/bier/response.ex` — `render/7` (25–50), `out_of_bounds/3` (64–79)
- Modify: `CHANGELOG.md`
- Test: `test/bier/review/rpc_adversary_test.exs` (one fixture, one test)

**Interfaces:**
- Consumes: `Bier.Guc.put_headers/2`, `Bier.Guc.status/2` (unchanged). Independent of Task 5: an offset of 5 is out of bounds with either total.
- Produces: `defp out_of_bounds(conn, offset, total, guc)`, `guc` being `opts[:guc]` (`nil` on a relation read).

- [ ] **Step 1: Write the failing test**

Fixture:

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

Calls bullet: a call answered 416 keeps the headers the routine set, and its `response.status` when it set one.

```bash
git add lib/bier/response.ex test/bier/review/rpc_adversary_test.exs CHANGELOG.md
git commit -m "fix(rpc): keep a routine's response headers and status on a 416"
```

---

### Task 7: The headers of a `PGRST` raise are validated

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

`test/bier/review/rpc_adversary_test.exs`, fixture:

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
git add lib/bier/guc.ex lib/bier/pg_error.ex test/bier/pg_error_test.exs test/bier/review/rpc_adversary_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): validate the headers of a PGRST raise"
```

---

### Task 8: A set-returning function over a media domain is an ordinary call

The issue suggests an empty body for `rows: []`. Upstream never gets there: a set-returning function is not a media handler ("What reading upstream settled", 9), and a function that is not set-returning yields exactly one row. The same rule is missing from `Bier.Rpc.routine_producers/1`, where a `SETOF "application/octet-stream"` function returning two rows crashes in `result_body/2`.

**Files:**
- Modify: `lib/bier/custom_media.ex` — `maybe_rpc/4` (76–82), `media_domain?/1` (198–199, removed), new `handler_mime/1`
- Modify: `lib/bier/rpc.ex` — `routine_producers/1`, `return_media_type/1` (removed) (706–719 at `c7df69d`)
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (~976)
- Create: `test/bier/custom_media_functions_test.exs`

**Interfaces:**
- Produces: `@spec Bier.CustomMedia.handler_mime(map()) :: String.t() | nil` (`@doc false`). `nil` when `fn_def.retset` is true or the return type names no media type; otherwise the domain's name, unquoted and without its schema: the last double-quoted identifier of `fn_def.ret_type` (`format_type` text such as `"*/*"`, `public."*/*"`, `"application/vnd.geo2+json"`) when it holds a `/`. Task 9 consumes it.

- [ ] **Step 1: Write the failing tests**

Create `test/bier/custom_media_functions_test.exs` as `Bier.CustomMediaFunctionsTest`, booted the way `test/bier/rpc_response_gucs_test.exs` is (`setup_all`, `Bier.ConformanceServer.base_opts()`, a free port, `db_schemas: [@schema]`, the schema dropped in `on_exit`, `stop_instance/1`), with `@schema "media_fn_test"`, the `db` connection in the context, a `setup` that runs `TRUNCATE #{@schema}.journal`, and these helpers:

```elixir
defp request!(method, url, opts \\ []) do
  Req.request!([method: method, url: url, retry: false, decode_body: false] ++ opts)
end

defp notes(db) do
  Postgrex.query!(db, "SELECT note FROM #{@schema}.journal ORDER BY id", []).rows
  |> List.flatten()
end
```

Fixtures (the `public."*/*"` and `public."application/octet-stream"` domains come with the conformance fixtures):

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
Expected: 4 failures. `handler_mime/1` is undefined. `none`: `got 500` (`CaseClauseError` in `run_media_fn/3`; the journal row is there). `two`: the body is `a` under `application/octet-stream`. `two_octets`: `got 500` (`FunctionClauseError` in `result_body/2`).

- [ ] **Step 3: Add `handler_mime/1` and use it in both places**

`Bier.CustomMedia.maybe_rpc/4` takes the function-handler path when `handler_mime(fn_def)` is not `nil`, and the aggregate path otherwise; delete `media_domain?/1`. `Bier.Rpc.routine_producers/1` adds `:octet` when `Bier.CustomMedia.handler_mime(fn_def) == "application/octet-stream"`; delete `return_media_type/1` (it also misread a name holding a dot). Both comments cite `NOT proretset` in `mediaHandlers`.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/custom_media_functions_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures.
Run: `mix test --only area:content_negotiation` — Expected: 0 failures (1622, 1623, 1636, 1638).

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a `SETOF` function over a media-type domain that returned no rows was a bare 500 after its transaction had committed. "Upgrading from 0.4" bullet: such a function is no longer a media handler, as in PostgREST — it answers a JSON array of its rows, where it used to answer its first row as `application/octet-stream`; return the domain itself, not a set of it, to serve bytes. One sentence in the guide.

```bash
git add lib/bier/custom_media.ex lib/bier/rpc.ex test/bier/custom_media_functions_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): a set-returning function is not a media handler"
```

---

### Task 9: A function returning the `*/*` domain answers any `Accept` (unverified in #196)

The issue marks this item unverified, so the reproduction decides whether the task exists. From reading: `fn_def.ret_type` is `format_type` text, `"*/*"` with its quotes (checked on the fixture database), so neither clause of `any_or_matches?/2` can match a real return type and only `Accept: */*` reaches the handler.

**Files:**
- Modify: `lib/bier/custom_media.ex` — `run_media_fn/3` (111–129), `any_or_matches?/2` (202–207)
- Modify: `CHANGELOG.md`, `docs/guides/api.md` (~976)
- Test: `test/bier/custom_media_functions_test.exs`

**Interfaces:**
- Consumes: `Bier.CustomMedia.handler_mime/1` and the fixtures `page`, `plain`, `note` from Task 8.
- Produces: nothing other tasks use.

- [ ] **Step 1: Write the reproduction test**

```elixir
describe "a function returning a media domain" do
  test "the */* domain answers any Accept", %{base: base} do
    resp = request!(:get, base <> "/rpc/page", headers: [{"accept", "text/html"}])

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.body == "<h1>hello</h1>"
    assert resp.headers["content-type"] == ["text/html; charset=utf-8"]

    # CustomMediaSpec: "app/bingo" is accepted and answered as octet-stream.
    resp = request!(:get, base <> "/rpc/plain", headers: [{"accept", "app/bingo"}])

    assert {resp.status, resp.body, resp.headers["content-type"]} ==
             {200, "bytes", ["application/octet-stream"]}
  end

  test "a specific domain answers its own media type, as that type", %{base: base} do
    resp = request!(:get, base <> "/rpc/note", headers: [{"accept", "text/x-note"}])

    assert {resp.status, resp.body, resp.headers["content-type"]} ==
             {200, "a note", ["text/x-note"]}
  end
end
```

- [ ] **Step 2: Run it on the code as it stands**

Run: `mix test test/bier/custom_media_functions_test.exs`
Expected if the item reproduces: 2 failures, both `got 406` (`PGRST107`).
**If the first test passes:** the item does not reproduce. Comment on #196 with the test and its result, remove both tests, and skip to Task 10. (If only the second fails, keep the task for the specific-domain half and say in the comment that the `*/*` half did not reproduce.)

- [ ] **Step 3: Compare the domain's name, and answer as its type**

`run_media_fn/3` passes `handler_mime(fn_def)` to `any_or_matches?/2`, whose two clauses then compare what they were written to compare. The `Content-Type` it sends is `application/octet-stream` for `*/*` and the domain's own name otherwise, through the module's `content_type/1` (`resolved_media_type` in `mediaHandlers`); a header the routine set still replaces it.

- [ ] **Step 4: Run and verify**

Run: `mix test test/bier/custom_media_functions_test.exs test/bier/rpc_response_gucs_test.exs` — Expected: 0 failures.
Run: `mix test --only area:content_negotiation` — Expected: 0 failures.

- [ ] **Step 5: Changelog, guide, commit**

Calls bullet: a function returning the `*/*` domain is served whatever the `Accept` (it was a 406 for anything but `*/*`), and one returning a domain named after a media type answers a request for that type, as that type. Guide: add "whatever the request's `Accept`" to the sentence on the `*/*` domain.

```bash
git add lib/bier/custom_media.ex test/bier/custom_media_functions_test.exs CHANGELOG.md docs/guides/api.md
git commit -m "fix(rpc): match a media-domain function by the domain's name"
```

---

### Task 10: Gates and pull request

**Files:** none.

- [ ] **Step 1: No skip tag of this plan is left**

Run: `grep -n 'skip: "milmazz/bier#19[136]"' test/bier/review/rpc_adversary_test.exs test/bier/review/embed_adversary_test.exs`
Expected: no output (at `c7df69d` these were lines 284, 381 and 613 of the first file and 377 of the second; the #192 tags belong to the fidelity plan).

- [ ] **Step 2: Every gate**

Run: `mix precommit`
Expected: every step passes; the conformance summary reads `855 passed, 5 excluded`.

- [ ] **Step 3: Open the pull request**

One PR from `fix/calls-followups`, titled `fix(rpc): calls follow-ups (#191, #193, #196)`. Its body lists the nine behaviors, says #191 is closed by it, and says which items of #193 and #196 remain for the other two plans (and, if Task 9 was dropped, links the comment on #196).
