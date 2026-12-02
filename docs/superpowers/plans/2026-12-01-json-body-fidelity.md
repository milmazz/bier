# JSON Body Fidelity Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A value in a JSON request body reaches PostgreSQL as the client wrote it, on writes and on calls, instead of being decoded to Elixir terms and encoded again.

**Architecture:** The raw body `Bier.Plugs.ReadBody` already keeps in `conn.assigns[:bier_raw_body]` is bound once, as text, and PostgreSQL reads each column or argument out of it with `json_to_record` / `json_to_recordset` and a typed column definition list — upstream's `fromJsonBodyF`. The body is still decoded in Elixir, but only to learn its shape and keys; a new `Bier.JsonBody.decode/1` does that and does not fail on a number no float can hold. CSV and form bodies have no JSON text of their own: their rows are encoded once, as today, and go through the same statement.

**Tech Stack:** Elixir 1.20 / OTP 29, Postgrex, PostgreSQL 17 (`json_to_record`, `json_to_recordset`, `jsonb_to_record`, `jsonb_to_recordset`), ExUnit, Req.

**Spec:** GitHub issue `milmazz/bier#192` (`gh issue view 192 --repo milmazz/bier`), plus one item of `milmazz/bier#196`, section "Arguments": "A string for a parameter whose type is a domain over `json`/`jsonb` is cast from text". Upstream sources checked at tag `v16.6`: `fromJsonBodyF` (`Query/SqlFragment.hs` L344-387), `mutatePlanToQuery` and `callPlanToQuery` (`Query/QueryBuilder.hs` L130-222), `callReadPlan` and `mutatePlan` (`Plan.hs` L230-253, L1108-1152), `getPayload` (`ApiRequest/Payload.hs`), `failPut` (`MainTx.hs` L230-234).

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

Inputs the issue implies and its skipped tests do not exercise, most likely first. Each has a test in the task named.

- `Prefer: missing=default`: the body is read as `jsonb` there (upstream's `includeDefaults` branch). A number must still keep every digit, and an omitted key its default. Test in Task 3.
- An array body on a call: only its first element is bound, and that element is read as written too. Test in Task 2.
- A JSON value that is not an array for a `VARIADIC` parameter (`{"v": 5}`): PostgreSQL's 400 `22P02`, as upstream. Bier took it as a one-element list. Test in Task 2.
- `PATCH` with the body `[]` and `?columns=`: there is no element to update from, so no row changes. Bier wrote NULL into every matched row. Test in Task 4.
- A JSON object that writes a key twice (`{"id": 1, "id": 2}`): PostgreSQL reads the last one, the decoded form holds the first. A `PUT` must not write a row the URL does not name. Test in Task 3.

---

## Before you start

- Branch `fix/192-json-body-fidelity` off `main`. One pull request for the four tasks.
- `ssh-add -l` must list the signing key before the first commit.
- `mix test` drops and recreates the test database on every run, so run one command at a time. The database comes from the environment (`PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, as in `.github/workflows/elixir.yml`).
- Line numbers are those of `main` at `c7df69d`.

## Decisions

**Where the raw body is.** `Bier.Plugs.ReadBody.call/2` (`lib/bier/plugs/read_body.ex:44`) assigns it to `conn.assigns[:bier_raw_body]`. Two functions read it: `Bier.Mutation.parse_body/2` (`lib/bier/mutation.ex:905`) and `Bier.Rpc.supplied_args/1` (`lib/bier/rpc.ex:214`). Nothing else changes hands: both already have the bytes and throw them away after decoding.

**How it is bound.** As a text parameter cast in SQL, `($1::text)::json`. A parameter typed `json` would make Postgrex encode an Elixir term, which is the round trip being removed. `json` keeps the text as it is; `jsonb` is used only where upstream uses it (`missing=default`).

**What still needs the decoded body.** For a write: whether the body is an object or an array, that every element is an object, the uniform-keys check, the column list when there is no `?columns=`, and PUT's key match against the URL. For a call: whether the body is an object, an array whose first element is an object, or anything else, and the names of its top-level keys. Every decode failure keeps its envelope: `:invalid_json` and `:non_uniform` (400 `PGRST102`), `:invalid_body_encoding`, `:ragged_csv`, `:invalid_csv` are produced by the same branches as today.

**A body the decoder cannot hold.** `JSON.decode/1` fails on `1e400` (`{:error, {:unexpected_sequence, …}}`): OTP's decoder calls `binary_to_float/1`. `Bier.JsonBody.decode/1` (Task 1) tries the configured library first and, only if that fails, decodes again with the standard library's `JSON.decode/3` and a `:float` decoder that returns the number's text when it is not a float. The value is never used for writing, so its form does not matter; a body that is not JSON fails both times and keeps its first error.

**Types.** A write's column is typed as it is cast today: `type_cast(column_type(relation, col))` (`lib/bier/mutation.ex:1300-1327`), which is `QueryExecutor.value_type/1` (a domain over a built-in type is read through its base type), then `unmodified_type/1`, then `quote_type/1`. A column with a `json AS <domain>` cast (`QueryExecutor.write_rep_fn/2`) is typed `json` and read through that function, as upstream's `cfTransform` is. A call's argument is typed `QueryExecutor.quote_type(cast_type(type))` (`cast_type/1`, `lib/bier/rpc.ex:951`). Names go through `quote_ident/1`.

**Calls keep `build_call_args/1`'s contract.** Upstream joins one `json_to_record` item laterally to the call. Bier renders the call in three positions (`SELECT fn(…)`, `FROM fn(…)`, and as `QueryExecutor.build_function/7`'s `{:prebuilt, sql, params}`), so each argument is instead a scalar subquery over the one bound body. The result is the same value per argument, and `{arg_sql, params}` stays what every caller expects.

**An array body on a call** reads its first element with `(($1::text)::json) -> 0`, which keeps that element's text. Upstream uses `json_to_recordset … LIMIT 1` after refusing an array whose elements do not share their keys (`payloadAttributes`); Bier has no such check on a call, and `json_to_recordset` would refuse a later element that is not an object. `-> 0` gives upstream's answer wherever upstream accepts the body and Bier's present answer elsewhere.

**Interactions on a write.**

| Request | Source |
|---|---|
| object body | `json_to_record`, one row |
| array body, bulk insert | `json_to_recordset`, a row per element |
| `?columns=` | names the column definition list; a key an element omits is NULL |
| `Prefer: missing=default` | `jsonb` branch: each element is merged over an object of the columns' defaults, then read with `jsonb_to_record(set)` |
| no columns (`{}`, `[{}, {}]`, `[]`) | one row per element, no column read |
| upsert (`on_conflict`, `resolution=`) | same source; the conflict clause is unchanged; the pre-existence probe reads the same source |
| PUT | same source, restricted by the URL's key filters rendered against `pgrst_body` (upstream's `putConditions`); the statement must affect exactly one row (upstream's `failPut`) |
| PATCH | same source with `LIMIT 1`: an array updates from its first element |
| CSV, form | rows encoded once with `Bier.json_library().encode!/1`, shape `:array`, same source |

**Statement shapes.** `<body>` is `($1::text)::json`, or `($1::text)::jsonb` in the defaults branch. `<typed>` is `"col" <type>, …`. `<parsed>` is `"col"`, or `"schema"."fn"("col") AS "col"` for a column with a write representation.

```sql
-- write source, no defaults
FROM (SELECT ($1::text)::json AS json_data) pgrst_payload,
LATERAL (SELECT <parsed> FROM json_to_record(pgrst_payload.json_data) AS _(<typed>)) pgrst_body
-- array body: json_to_recordset in place of json_to_record

-- write source, missing=default, object body
FROM (SELECT ($1::text)::jsonb AS json_data) pgrst_payload,
LATERAL (SELECT jsonb_build_object('qty', 0, 'kind', 'std'::text) || pgrst_payload.json_data AS val) pgrst_json_defs,
LATERAL (SELECT <parsed> FROM jsonb_to_record(pgrst_json_defs.val) AS _(<typed>)) pgrst_body
-- array body: the middle item is
--   LATERAL (SELECT jsonb_agg(jsonb_build_object(…) || elem) AS val
--            FROM jsonb_array_elements(pgrst_payload.json_data) elem) pgrst_json_defs
-- and the last reads jsonb_to_recordset

-- write source, no columns
FROM (SELECT ($1::text)::json AS json_data) pgrst_body      -- object body: one row
FROM json_array_elements(($1::text)::json) pgrst_body       -- array body: a row per element

-- INSERT
INSERT INTO "s"."t" ("a", "b") SELECT pgrst_body."a", pgrst_body."b" <source>[ WHERE <put conditions>][ ON CONFLICT …] RETURNING …
-- UPDATE
UPDATE "s"."t" SET "a" = pgrst_body."a" <source with LIMIT 1 after the column definition list> WHERE … RETURNING …

-- call argument, object body / array body
[VARIADIC ]"a" => (SELECT "a" FROM json_to_record(($1::text)::json) AS _("a" <type>))
[VARIADIC ]"a" => (SELECT "a" FROM json_to_record((($1::text)::json) -> 0) AS _("a" <type>))
```

The defaults object lists only the columns that have a default; `jsonb_build_object()` with no arguments is `{}`. The default's text comes from the catalog (`column_default/2`, `lib/bier/mutation.ex:1307`) and its key through `pg_literal/1`, as today.

## File structure

| File | Change |
|---|---|
| `lib/bier/json_body.ex` | new: `Bier.JsonBody.decode/1`, the decode that learns a body's keys |
| `lib/bier/rpc.ex` | JSON-body arguments are read from the bound body |
| `lib/bier/mutation.ex` | `Body` struct; the write source; INSERT, upsert, PUT, the pre-existence probe, then UPDATE |
| `test/bier/json_body_test.exs` | new unit test |
| `test/bier/review/rpc_adversary_test.exs` | un-skip four tests, add four |
| `test/bier/review/mutation_adversary_test.exs` | un-skip six tests, add three |
| `docs/injection_safety.md`, `docs/guides/api.md`, `CHANGELOG.md` | follow the statements |

---

### Task 1: `Bier.JsonBody.decode/1`

**Files:**
- Create: `lib/bier/json_body.ex`
- Test: `test/bier/json_body_test.exs`

**Interfaces:**
- Consumes: `Bier.json_library/0`.
- Produces: `Bier.JsonBody.decode(binary()) :: {:ok, term()} | {:error, term()}`. Tasks 2 and 3 call it in place of `Bier.json_library().decode/1` for a request body. Nothing calls it after this task alone.

- [ ] **Step 1: Write the failing test**

`test/bier/json_body_test.exs`, `use ExUnit.Case, async: true`:

```elixir
test "decodes what the configured library decodes, to the same terms" do
  assert Bier.JsonBody.decode(~s({"a": [1, 2.5, null, "x"]})) ==
           {:ok, %{"a" => [1, 2.5, nil, "x"]}}

  assert Bier.JsonBody.decode(~s( [{"a": 1}]\n)) == {:ok, [%{"a" => 1}]}
end

test "a number no float can hold does not fail the body" do
  assert Bier.JsonBody.decode(~s({"id": 2, "label": 1.5e400})) ==
           {:ok, %{"id" => 2, "label" => "1.5e400"}}

  assert {:ok, [%{"n" => n}]} = Bier.JsonBody.decode(~s([{"n": -1e999}]))
  assert is_binary(n)
end

test "what is not JSON is an error, with or without such a number in it" do
  for raw <- ["", "{", ~s({"a": 1} x), ~s({"a": 1e}), ~s({"a": 01}), ~s({"a": 1e400} x)] do
    assert {:error, _} = Bier.JsonBody.decode(raw), "accepted: #{inspect(raw)}"
  end

  assert {:error, _} = Bier.JsonBody.decode(<<"{\"a\": \"", 0xFF, "\"}">>)
end
```

- [ ] **Step 2: Run it to see it fail**

Run: `mix test test/bier/json_body_test.exs`
Expected: FAIL, `Bier.JsonBody.decode/1 is undefined (module Bier.JsonBody is not available)`.

- [ ] **Step 3: Implement `Bier.JsonBody.decode/1` in `lib/bier/json_body.ex`**

`Bier.json_library().decode(raw)` first; its `{:ok, term}` is the answer. On `{:error, _}`, call `JSON.decode(raw, :ok, float: fun)` where `fun` returns `String.to_float(token)` or, on `ArgumentError`, `token` itself. `{term, :ok, ""}` is `{:ok, term}`; anything else returns the first error. OTP hands `fun` a normalized token, not the body's own text (`1e400` arrives as `"1.0e400"`; checked on OTP 29), so nothing may read a number back out of the decoded term. The `@moduledoc` says why the module exists (the body is decoded to learn its keys, never to carry its values, #192) and that the second decode runs only for a body the first refused.

- [ ] **Step 4: Run it to see it pass**

Run: `mix test test/bier/json_body_test.exs`
Expected: 3 tests, 0 failures.

- [ ] **Step 5: Commit**

```bash
git add lib/bier/json_body.ex test/bier/json_body_test.exs
git commit -m "fix(body): read the keys of a JSON body whose numbers no float can hold"
```

---

### Task 2: A call reads its arguments from the body as it was sent

Covers the three call tests of #192's "json parameters" section, its call test for numbers, and the #196 item.

**Files:**
- Modify: `lib/bier/rpc.ex:249-265` (`json_body_args/1`), `:309-313` (`body_object_args/2`), `:434-461` (`coerce_value/2`, `to_text/1`), `:895-942` (`build_call_args/1`, `call_arg/2`)
- Modify: `docs/injection_safety.md:120-143`, `docs/guides/api.md:762-769`, `CHANGELOG.md`
- Test: `test/bier/review/rpc_adversary_test.exs`

**Interfaces:**
- Consumes: `Bier.JsonBody.decode/1` (Task 1).
- Produces, inside `Bier.Rpc`: a top-level key of a JSON body is supplied as `{:body, raw, at}`, with `raw :: binary()` the request body and `at :: :object | :first`. It replaces `{:json, value}`. `{:json_value, value}` and `to_text/1` are removed. `build_call_args/1` still returns `{arg_sql :: String.t(), params :: list()}`; with a JSON body `params` is `[raw]`. `resolve_overload/2`, `named_match?/3`, `takes_body?/2` and `bind_unnamed/2` are not touched.

- [ ] **Step 1: Un-skip the four tests and add the fixtures and tests**

In `test/bier/review/rpc_adversary_test.exs`, delete the `@tag skip: "milmazz/bier#192"` lines at 293, 316, 332 and 368. Leave the `#191` and `#193` tags.

Add to the `setup_all` statement list, after `text_echo` (line 88):

```elixir
"CREATE DOMAIN #{@schema}.jdoc AS jsonb",
"""
CREATE FUNCTION #{@schema}.describe_jdoc(data #{@schema}.jdoc) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
$$ SELECT jsonb_build_object('type', jsonb_typeof(data::jsonb), 'value', data::jsonb) $$
""",
```

In `describe "a json or jsonb parameter"` (the #196 item):

```elixir
test "whose type is a domain over jsonb receives a string as a JSON string", %{base: base} do
  assert ok!(call!(base, "describe_jdoc", %{data: "hello"})) ==
           %{"type" => "string", "value" => "hello"}

  assert ok!(call!(base, "describe_jdoc", %{data: "123"})) ==
           %{"type" => "string", "value" => "123"}
end
```

In `describe "a JSON number argument"`:

```elixir
test "that no float can hold is still a JSON number", %{base: base} do
  assert ok!(call_raw!(base, "text_echo", ~s({"t": 1e400}))) == "1e400"
end

test "in an array body is read from the first element, as written", %{base: base} do
  assert ok!(call_raw!(base, "num_text", ~s([{"n": 0.10}, {"n": 2}]))) == "0.10"
end
```

In `describe "a variadic parameter"`:

```elixir
test "given a JSON value that is not an array is PostgreSQL's error", %{base: base} do
  # `json_to_record … AS _(v integer[])`: "expected JSON array". A string is
  # read by the array type's input function, so its own literal still works.
  error!(call!(base, "plus_all", %{v: 5}), 400, "22P02")
  assert ok!(call!(base, "must_have", %{parts: "{a,b}"})) == "a+b"
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `mix test test/bier/review/rpc_adversary_test.exs`
Expected: 8 failures, each for its own reason:
- "for a parameter that is not an array is the JSON text": `[1,"two"]`, not `[1, "two"]`.
- "of type json receives the value as it was written": `{"a":2,"b":1}`.
- "reaches a numeric parameter with every digit it was sent with": digits lost.
- "of jsonb takes each element as the JSON value it is": 400 `22P02`.
- the domain test: 400 for `"hello"`. If this test passes on unmodified code, the #196 item does not reproduce: delete the test and the two fixtures, say so in a comment on #196, and go on.
- "that no float can hold": 400 `PGRST102`.
- "in an array body": `0.1`.
- "given a JSON value that is not an array": 200.

- [ ] **Step 3: Supply the body's keys as `{:body, raw, at}`**

`json_body_args/1` decodes with `Bier.JsonBody.decode/1` and keeps its four branches and their results' shapes. `body_object_args/3` takes `(map, raw, at)` and maps every key to `{:body, raw, at}`: `:object` for an object body, `:first` for an array whose first element is an object. `:__body__` stays `{:single_unnamed, raw}`.

- [ ] **Step 4: Pass the value through `coerce_value/2`**

One clause, first: `coerce_value(_arg, {:body, _raw, _at} = value)` returns `value`. Delete the six `{:json, _}` clauses (lines 437-440, 444, 450-454) and `to_text/1` (458-461). The `{:list, _}` and `{:scalar, _}` clauses, which serve query strings and form bodies, stay.

- [ ] **Step 5: Render a body argument in `call_arg/2`, and bind the body once in `build_call_args/1`**

A `call_arg/2` clause for `{name, type, variadic?, {:body, _raw, at}}`, placed before the variadic clause at line 905 (which matches any value and would crash on this one), replaces the `{:json_value, value}` clause (916-924). It renders the "call argument" shape under "Statement shapes", through `keyword_call/2`, with `VARIADIC ` in front when `variadic?`. It always refers to `$1` and adds no parameter.

`build_call_args/1`: when any argument's value is `{:body, raw, _}`, `raw` is the first parameter and the other clauses number from `$2`; otherwise it is unchanged.

- [ ] **Step 6: Run the file, then the suite**

Run: `mix test test/bier/review/rpc_adversary_test.exs`
Expected: 0 failures; the two skipped tests left are #191 and #193.

Run: `mix test`
Expected: 0 failures. `mix test test/conformance/conformance_test.exs` reports `860 tests, 0 failures, 5 excluded`.

- [ ] **Step 7: Documentation and changelog**

- `docs/injection_safety.md`, the `Rpc`, `call_arg/2` paragraph (134-143): a JSON body is bound once, as `$1`, and each argument is `json_to_record(($1::text)::json) AS _("name" <argtype>)` with the name through `quote_ident/1` and the type through `quote_type/1`; the `pgrst_v` wrapper is gone. Line 121 ("interpolates argument types verbatim") stays true for the query-string and form clauses only: say so.
- `docs/guides/api.md:762-769`: every value is read by PostgreSQL from the body as written. A number keeps every digit, a `json` parameter receives the client's text (key order, spacing), a string is read by the parameter type's input function (so `"{1,2,3}"` still works), and a `VARIADIC` parameter takes a JSON array.
- `CHANGELOG.md`, `## Unreleased`, `### Fixed`: one entry for #192's call items and the #196 item. Under "Upgrading from 0.4": a JSON value that is not an array for a `VARIADIC` parameter is a 400 `22P02` (it was taken as a one-element list), and a `json` parameter receives the body's own text where it received a re-serialized one.

- [ ] **Step 8: Commit**

```bash
git add lib/bier/rpc.ex test/bier/review/rpc_adversary_test.exs docs/injection_safety.md docs/guides/api.md CHANGELOG.md
git commit -m "fix(rpc): read a call's arguments from the JSON body as it was sent (#192, #196)"
```

---

### Task 3: INSERT, upsert and PUT write from the body as it was sent

**Files:**
- Modify: `lib/bier/mutation.ex`: `Write` (41-54), `insert/4` (90-104), `insert_mutation/4` (109-113), `update/4` (117-143, its `parse_body` result only), `put/4` (159-172), `put_row/3` (215-222), `execute/4` (464-503), `put_existed?/4` and `all_rows_exist?/5` (547-595), `mutation_kind/1` (598-600), `parse_body/2` (905-913), `parse_form_body/1` (939-950), `csv_rows/2` (981-994), `parse_json_body/2` (1013-1034), `insert_sql/6` (1103-1127), `upsert_sql/6` (1130-1144), `row_select_exprs/3` (1147-1149), `where_clause/3` (1279-1293)
- Modify: `docs/injection_safety.md:145-154`, `CHANGELOG.md`
- Test: `test/bier/review/mutation_adversary_test.exs`

**Interfaces:**
- Consumes: `Bier.JsonBody.decode/1` (Task 1).
- Produces, inside `Bier.Mutation`:
  - `%Bier.Mutation.Body{rows: [map()], raw: binary(), shape: :object | :array}`. `rows` are the decoded elements, used for keys and PUT's match and never written. `raw` is the JSON text bound as the statement's body parameter. `shape` is what `raw` is at its top level.
  - `parse_body(conn, plan) :: {:ok, %Body{}} | {:error, term()}`.
  - `body_source(%Body{}, columns :: [String.t()], relation, opts :: keyword()) :: String.t()`, the "write source" under "Statement shapes", starting at `FROM`. `opts`: `defaults?: boolean()`. Task 4 adds `limit_one?:`.
  - `%Write{}` has a `:body` field (`nil` for DELETE).
  - `write.mutation` is `:insert | :update | :delete | :put | {:upsert, conflict_cols}`. The decoded rows are no longer in the tag.
  - `where_clause(filters, relation, params, alias_name \\ relation.name)`.
  - `resolve_columns/3` keeps its signature and takes `body.rows` (`test/bier/request_parsing_cost_test.exs` calls it).

- [ ] **Step 1: Un-skip five tests and add two**

In `test/bier/review/mutation_adversary_test.exs`, delete the `@tag skip: "milmazz/bier#192"` lines at 810, 822, 843, 867 and 875. Leave line 858 (PATCH) for Task 4.

In `describe "a number in a JSON body"`:

```elixir
test "keeps every digit under missing=default, where the body is read as jsonb", %{base: base} do
  raw = ~s([{"id": 5, "amount": 12345678901234567890.123456789}, {"id": 6}])

  status!(
    write!(:post, base, "/amounts?columns=id,amount,label", nil,
      raw: raw,
      prefer: "missing=default"
    ),
    201
  )

  assert get!(base, "/amounts?select=amount&id=eq.5").body ==
           ~s([{"amount":12345678901234567890.123456789}])

  assert json(get!(base, "/amounts?select=amount,label&id=eq.6")) ==
           [%{"amount" => nil, "label" => nil}]
end
```

In `describe "PUT"`:

```elixir
test "a key written twice is the last one, as PostgreSQL reads it", %{base: base, db: db} do
  status!(write!(:post, base, "/items", nil, raw: ~s({"id": 50, "id": 51, "name": "dup"})), 201)
  assert count(db, "items", "id = 51 AND name = 'dup'") == 1

  # The URL names row 1 and the body, read by PostgreSQL, names row 2:
  # `failPut` (`MainTx.hs`), nothing written.
  resp = write!(:put, base, "/items?id=eq.1", nil, raw: ~s({"id": 1, "id": 2, "name": "twice"}))
  assert json(status!(resp, 400))["code"] == "PGRST115"
  assert count(db, "items", "name = 'twice'") == 0
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 7 failures:
- "reaches a numeric column with every digit it was sent with" and the `missing=default` test: the amount read back has lost digits.
- "that no float can hold is still a JSON number…": 400 `PGRST102`.
- "a JSON array for an array column, on POST", "nested JSON arrays…", "a JSON object for a composite column…": 400 `22P02`.
- "a key written twice…": the row is written as id 50.

- [ ] **Step 3: `Body`, and `parse_body/2` returning it**

Define `Bier.Mutation.Body` beside `Write`. `parse_json_body/2` decodes with `Bier.JsonBody.decode/1` and returns `%Body{rows: rows, raw: raw, shape: shape}` where `raw` is the request body and `shape` is `:object` for a decoded map, `:array` for a list; its checks and its three error results are unchanged. `parse_form_body/1` and `csv_rows/2` return `%Body{rows: rows, raw: Bier.json_library().encode!(rows), shape: :array}`. Callers read `body.rows` where they read `rows`; `update/4` does so too and is otherwise untouched until Task 4. `validate_request/2` (81-84) needs no change.

- [ ] **Step 4: `body_source/4`**

Renders the "write source" shapes from `body.shape`, `columns` and `opts[:defaults?]`: the no-columns forms when `columns == []`, the `jsonb` forms when `defaults?`, the `json` forms otherwise. Types and names as under "Types". It contains no value: the body is `$1` in every form.

- [ ] **Step 5: `insert_sql/6` and `upsert_sql/6` over the source**

`insert_sql(relation, columns, %Body{} = body, plan, pref, returning) :: {sql, [body.raw]}` with `defaults?: pref.missing == :default`. The conflict clause (`on_conflict/4`) is unchanged, including `DO NOTHING` when there are no columns.

`upsert_sql(relation, columns, %Body{} = body, plan, pref, returning) :: {sql, params}` adds PUT's conditions after the source: `where_clause(plan.filters, relation, [body.raw], "pgrst_body")`, whose parameters follow the body from `$2`. `ON CONFLICT (<pk>) DO UPDATE SET …` is unchanged, with the key now read from `relation.primary_key` instead of a `pk` argument, and so is its `defaults?: pref.missing == :default`. Delete `row_select_exprs/3`.

- [ ] **Step 6: PUT's match and the one-row rule**

`put_row/3` becomes `put_match(plan, rows, relation) :: :ok | {:error, :put_pk_mismatch}`: the same test, without returning the row. In `execute/4`, first in the `with` at line 483: `:ok <- enforce_put(write.mutation, count)`, where `enforce_put(:put, count)` with `count != 1` is `{:error, :put_pk_mismatch}` and everything else is `:ok`. The existing `else` branch rolls the transaction back.

- [ ] **Step 7: The pre-existence probe reads the body and the URL**

Replace `put_existed?/4` and `all_rows_exist?/5` with `existed?(tx, %Write{}, cache?) :: boolean()`:

```sql
-- {:upsert, [_ | _] = conflict_cols}, bound [write.body.raw]
SELECT COALESCE(bool_and(EXISTS(SELECT 1 FROM "s"."t" AS _t WHERE _t."k" = pgrst_body."k" AND …)), true)
<body_source(write.body, conflict_cols, relation, defaults?: false)>

-- :put, bound with where_clause's parameters
SELECT EXISTS(SELECT 1 FROM "s"."t"<where_clause(write.plan.filters, relation, [])>)
```

`{:upsert, []}` and every other mutation are `false`. A failed probe still rolls back with its error (lines 588-593). `insert_mutation/3` returns `{:upsert, conflict_columns(relation, plan)}`; `put/4` tags `:put`; `mutation_kind/1` and the `Write` comment follow. Callers set the body with `%Write{write(…) | body: body}`; `write/7` keeps its arity.

- [ ] **Step 8: Run the file, then the suite**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 0 failures; one `#192` skip left (line 858) beside the `#193` ones.

Run: `mix test`
Expected: 0 failures, the conformance file at `860 tests, 0 failures, 5 excluded`. Cases to watch if anything fails: 1353 (empty object), 1361 and 1396 (`missing=default`), 1385 and 1397 (PUT), 1811-1813 (write representations), and `test/bier/review/csv_adversary_test.exs`.

- [ ] **Step 9: Documentation and changelog**

- `docs/injection_safety.md`, the `Bier.Mutation` paragraph (145-154): the body is bound as `($1::text)::json` (or `::jsonb` under `missing=default`) and read by `json_to_record(set)` with a column definition list built from `quote_ident/1` and `type_cast/1`; the column DEFAULT and its `pg_literal/1` key are the only catalog text interpolated; PUT's conditions go through `QueryExecutor.render_node/2`. Note that `set_clause/4` still extracts with `extract_expr/4` (Task 4 removes the note).
- `CHANGELOG.md`, `### Fixed`: numbers keep their digits on a write; a JSON array or object is written to an array or composite column; `1e400` is accepted. Under "Upgrading from 0.4": a `json` column stores the body's own text (key order, spacing) except under `missing=default`; a key written twice in an object is its last value; a `PUT` whose statement does not write exactly one row is a 400 `PGRST115`.

- [ ] **Step 10: Commit**

```bash
git add lib/bier/mutation.ex test/bier/review/mutation_adversary_test.exs docs/injection_safety.md CHANGELOG.md
git commit -m "fix(mutation): write INSERT, upsert and PUT rows from the body as it was sent (#192)"
```

---

### Task 4: PATCH updates from the body as it was sent

**Files:**
- Modify: `lib/bier/mutation.ex`: `@moduledoc` (16-21), `update/4` (117-143), `single_row/1` (1050-1051), `column_value_expr/4` (1160-1171), `extract_expr/4` (1175-1190), `json_type?/1` (1192-1193), `set_clause/4` and its comment (1236-1271)
- Modify: `docs/injection_safety.md:145-154`, `CHANGELOG.md`
- Test: `test/bier/review/mutation_adversary_test.exs`

**Interfaces:**
- Consumes: `%Body{}`, `parse_body/2`, `body_source/4` (Task 3).
- Produces: `body_source/4` takes `limit_one?: boolean()`, which puts ` LIMIT 1` after the column definition list. `set_clause(columns, %Body{}, relation, missing) :: {set_sql, from_sql, params}`.

- [ ] **Step 1: Un-skip the PATCH test and add one**

Delete the `@tag skip: "milmazz/bier#192"` at line 858 of `test/bier/review/mutation_adversary_test.exs`.

In `describe "missing=default with columns="`:

```elixir
test "an empty array with columns= updates nothing", %{base: base, db: db} do
  # `json_to_recordset` of `[]` has no row to update from (`mutatePlanToQuery`).
  status!(write!(:patch, base, "/items?id=eq.1&columns=name", nil, raw: "[]"), 204)
  assert count(db, "items", "id = 1 AND name = 'one'") == 1
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 2 failures. "a JSON array for an array column, on PATCH": 400 `22P02`. "an empty array with columns= updates nothing": the count is 0, the name was set to NULL.

- [ ] **Step 3: `set_clause/4` over the source**

`set_clause(columns, %Body{} = body, relation, missing)` returns the same `SET` list (`"col" = pgrst_body."col"`), `" " <> body_source(body, columns, relation, defaults?: missing == :default, limit_one?: true)` as the FROM item, and `[body.raw]`. `update/4` passes the body and no longer calls `single_row/1`. Delete `single_row/1`, `column_value_expr/4`, `extract_expr/4` and `json_type?/1`.

Rewrite the comment above `set_clause/4`: the parse stays on the inner side of the join because the value is a column of a `json_to_record` scan (case 1835 depends on it); and `LIMIT 1` is Bier's, since upstream passes `includeLimitOne = False` for an update (`QueryBuilder.hs` L173) and joins every element. The present comment says the opposite.

- [ ] **Step 4: Run the file, then every gate**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 0 failures, no `#192` skip left in `test/` (`grep -rn 'bier#192' test` prints nothing).

Run: `mix precommit`
Expected: every gate passes; the conformance file is `860 tests, 0 failures, 5 excluded`. Cases to watch: 1311 (PATCH), 1396 (`missing=default` on PATCH), 1835 (an unparsable value that matches no row is a 200).

- [ ] **Step 5: Documentation and changelog**

- `lib/bier/mutation.ex` `@moduledoc`, lines 16-21: row values are read by PostgreSQL from the request body itself, bound once.
- `docs/injection_safety.md`: drop the `extract_expr/4` note left by Task 3.
- `CHANGELOG.md`: add PATCH to the Task 3 entry. Under "Upgrading from 0.4": a `PATCH` whose body is `[]` with `?columns=` changes no row (it set those columns to NULL).

- [ ] **Step 6: Commit**

```bash
git add lib/bier/mutation.ex test/bier/review/mutation_adversary_test.exs docs/injection_safety.md CHANGELOG.md
git commit -m "fix(mutation): update from the body as it was sent (#192)"
```

---

## Not in this plan

- A call whose array body has elements with different keys. Upstream refuses it (`payloadAttributes`, 400 `PGRST102`); Bier binds the first element, before and after this plan.
- What a function with a single unnamed `json` parameter receives for a body that is a JSON scalar or an array of non-objects. Upstream's `payloadAttributes` replaces the first with `[]` and refuses the second; Bier hands over the body. Unchanged.
- `PUT` under `Prefer: missing=default`. Upstream's PUT plan never applies defaults (`Plan.hs` L1126, `False`); Bier does, before and after.
- Skipping the decode when `?columns=` is given, as upstream does (`RawJSON`). Bier still decodes, so an invalid body stays a `PGRST102` there.
- Query-string and form arguments of a call. They are not JSON and keep `($n::text)::<type>`.
