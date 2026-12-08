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
- A JSON `null` for a `json` or `jsonb` column: `json_to_record` makes it SQL NULL. Bier stored the JSON value `null`. Tests in Tasks 3 and 4.
- `Prefer: missing=default` with a default that has a side effect (`nextval`): the default is now computed for every element, also for one that carries the key. Test in Task 3.
- A CSV header or a form field name that is not UTF-8: it must still be the column check's 400 `PGRST204`, not a crash while the rows are encoded. `test/bier/review/csv_adversary_test.exs:211-213` pins it; Task 3 Step 3 says where the encode goes.

The complete list of what a client can see change is under "What a client can see change" in Decisions. A call's statement also plans differently after Task 2; see "Known cost" there, which is a question for the maintainer.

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

**Known cost: a call's arguments are subqueries.** This is a question for the maintainer, listed in the index as Decision 18. The impact was not measured; what follows is from reading.

- What is lost. PostgreSQL does not inline a set-returning SQL function whose arguments contain a sub-select: `inline_set_returning_function` (`src/backend/optimizer/util/clauses.c` L5372-5383 at `REL_17_STABLE`) returns early when `contain_subplans((Node *) fexpr->args)`, "partly for implementation reasons … and partly because they're likely to be expensive". Today a scalar JSON argument is `($n::text)::<type>` (`lib/bier/rpc.ex:939-942`), which that rule lets through; after Task 2 every JSON-body argument is `(SELECT "a" FROM json_to_record(…) AS _("a" <type>))`, which it does not. So `POST /rpc/<sql setof fn>` with a JSON body is planned as a function scan with the request's filters applied on top, where the function's query could be inlined and the filters pushed into it. A structured argument, or any argument of a `json`/`jsonb` parameter, is already a subquery today (`{:json_value, _}`, `lib/bier/rpc.ex:916-924`), so the loss is for calls whose arguments are all scalars. GET and form calls are not touched.
- The body is also parsed once per argument (each subquery runs `json_to_record` over the whole body), where upstream parses it once.
- The alternative is upstream's shape: one `json_to_record(…) AS _(…) pgrst_body` FROM item and `LATERAL "s"."fn"("a" => pgrst_body."a")`, whose arguments are plain column references. It is not taken here because the call is not rendered in one place: `build_call_args/1` hands `{arg_sql, params}` to `run/4` for a `void` routine (`SELECT fn(…)`, `lib/bier/rpc.ex:503-518`), to `result_sql/3`, which puts the call in a select list or a FROM clause by return kind (`lib/bier/rpc.ex:732-786`), to `QueryExecutor.build_function/7` as `{:prebuilt, sql, params}`, and to the statement a media handler is built around (`run_media_call/6`, `lib/bier/rpc.ex:487-499`). Those are four functions building the three positions named above. A FROM item would change what each of them receives and how each builds its statement.
- Values are the same either way. Only the plan differs.

**An array body on a call** reads its first element with `(($1::text)::json) -> 0`, which keeps that element's text. Upstream uses `json_to_recordset … LIMIT 1` after refusing an array whose elements do not share their keys (`payloadAttributes`); Bier has no such check on a call, and `json_to_recordset` would refuse a later element that is not an object. `-> 0` gives upstream's answer wherever upstream accepts the body and Bier's present answer elsewhere.

**CSV and form bodies are encoded after the column check.** `parse_body/2` returns their `%Body{}` with `raw: nil`, and `with_raw/1` (Task 3 Step 3) fills it in once `resolve_columns/3` has accepted every key. A CSV header or form field name that is not UTF-8 is let through parsing on purpose (`lib/bier/mutation.ex:942-944`, `:986-987`) and refused by the column check as 400 `PGRST204`; `JSON.encode!/1` raises `ErlangError` on such a key (checked on OTP 29), so encoding inside `parse_body/2`, which `validate_request/2` also calls, would answer 500. `test/bier/review/csv_adversary_test.exs:211-213` pins the 400. A JSON body's `raw` is the request body and is set by `parse_json_body/2`.

**What a client can see change.** All of it is toward upstream. Each line has an "Upgrading from 0.4" bullet in the task named.

| Change | Before | After | Task |
|---|---|---|---|
| A JSON value that is not an array for a `VARIADIC` parameter | a one-element list | 400 `22P02` | 2 |
| A JSON string for a `VARIADIC` parameter (`{"parts": "{a,b}"}`) | one element, the string | read by the array type's input function: two elements, or 400 `22P02` if it is not an array literal | 2 |
| A `json` parameter or column | re-serialized text | the body's own text (not under `missing=default`, which reads `jsonb`) | 2, 3 |
| A key written twice in an object | first value | last value | 3 |
| JSON `null` for a `json`/`jsonb` column | the JSON value `null` (`(_e -> 'col')`, `lib/bier/mutation.ex:1184-1185`) | SQL NULL: `col=is.null` matches it, a `NOT NULL` column refuses it (`23502`) | 3, 4 |
| `missing=default`, a listed column with a default | computed only for an element without the key (`CASE WHEN _e ? 'col'`, `lib/bier/mutation.ex:1163-1166`) | computed for every element, then replaced by the element's value; a `nextval` default advances once per element | 3 |
| `PUT`, elements that do not match the URL | never sent to PostgreSQL | read by `json_to_recordset` like the others, so a value that does not cast is a 400 | 3 |
| `PUT` whose statement does not write exactly one row | written | 400 `PGRST115` | 3 |
| `PATCH` with an array body, elements after the first | never sent | read by `json_to_recordset` before `LIMIT 1` takes the first, so a value that does not cast is a 400 | 4 |
| `PATCH` with `[]` and `?columns=` | NULL into every matched row | no row changes | 4 |

Under `missing=default` the default's value also reaches the column by way of `jsonb` (`jsonb_build_object` then `jsonb_to_record`) instead of being assigned directly, as upstream's does.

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
| PATCH | same source; for an array body with `LIMIT 1`, so it updates from its first element. An object body is one row already and gets no `LIMIT` (see Task 4 Step 3) |
| CSV, form | rows encoded once with `Bier.json_library().encode!/1` by `with_raw/1`, after the column check; shape `:array`, same source |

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
-- INSERT, no columns: no column list and an empty select list, as today (lib/bier/mutation.ex:1106-1108)
INSERT INTO "s"."t" SELECT <source>[ ON CONFLICT … DO NOTHING] RETURNING …
-- UPDATE (never built with no columns: update/4 answers 204 first, lib/bier/mutation.ex:126-127)
UPDATE "s"."t" SET "a" = pgrst_body."a" <source; for an array body, LIMIT 1 after the column definition list> WHERE … RETURNING …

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
| `test/bier/review/rpc_adversary_test.exs` | un-skip four tests, add four, and one check that is kept only if it shows a difference (Task 2 Step 6) |
| `test/bier/review/mutation_adversary_test.exs` | un-skip six tests, add six, one table |
| `docs/injection_safety.md`, `docs/guides/api.md`, `CHANGELOG.md` | follow the statements |

---

### Task 1: `Bier.JsonBody.decode/1`

**The executor's brief must include**, besides Global Constraints: "A body the decoder cannot hold" from Decisions.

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
  # What the number decodes to is OTP's normalized token, which nothing may
  # rely on: only that it is there, and is not a float.
  assert {:ok, %{"id" => 2, "label" => label}} =
           Bier.JsonBody.decode(~s({"id": 2, "label": 1.5e400}))

  assert is_binary(label)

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

`Bier.json_library().decode(raw)` first; its `{:ok, term}` is the answer. On `{:error, _}`, call `JSON.decode(raw, :ok, float: fun)` where `fun` returns `String.to_float(token)` or, on `ArgumentError`, `token` itself. `{term, :ok, ""}` is `{:ok, term}`; anything else returns the first error. OTP hands `fun` a normalized token, not the body's own text (`1e400` arrives as `"1.0e400"`; checked on OTP 29), so nothing may read a number back out of the decoded term. `JSON.decode/3` consumes whitespace after the value, so a body that ends in a line break still leaves `""` (checked on OTP 29). The module is a helper: `@moduledoc false`, as `Bier.Csv` has (`lib/bier/csv.ex:2`), followed by a comment that says why it exists (the body is decoded to learn its keys, never to carry its values, #192) and that the second decode runs only for a body the first refused.

- [ ] **Step 4: Run it to see it pass**

Run: `mix test test/bier/json_body_test.exs`
Expected: all 3 pass (`Result: 3 passed`).

- [ ] **Step 5: Commit**

```bash
mix format
git add lib/bier/json_body.ex test/bier/json_body_test.exs
git commit -m "fix(body): read the keys of a JSON body whose numbers no float can hold"
```

---

### Task 2: A call reads its arguments from the body as it was sent

Covers the three call tests of #192's "json parameters" section, its call test for numbers, and the #196 item.

**The executor's brief must include**, besides Global Constraints, these parts of Decisions: "How it is bound", "What still needs the decoded body", "Types", "Calls keep `build_call_args/1`'s contract", "Known cost: a call's arguments are subqueries", "An array body on a call", the two "call argument" lines of "Statement shapes", and the Task 2 rows of "What a client can see change".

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

The second assertion is the other half of the same change: the string `"{a,b}"` was one element (the answer was `{a,b}`), and is now the array literal it spells, two elements.

One more fixture, for a check and not yet for a test (Steps 2 and 6), after `describe_jdoc`:

```elixir
"CREATE FUNCTION #{@schema}.poly_type(x anyelement) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT pg_typeof(x)::text $$",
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

Before changing any code, note what `POST /rpc/poly_type` with the body `{"x": "a"}` answers (a throwaway test that prints `resp.status` and `resp.body` will do). From reading; not run: 200 `"text"`, because the argument is `($1::text)::anyelement` today. If the routine is not found (404), or the fixture makes `setup_all` or the instance's boot fail, drop the fixture and skip the check in Step 6.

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
Expected: 0 failures. `mix test test/conformance/conformance_test.exs` reports `Result: 855 passed, 5 excluded`.

The `poly_type` check: ask again what `POST /rpc/poly_type` with `{"x": "a"}` answers. From reading; not run: an error from PostgreSQL, because the argument is now read through `AS _("x" anyelement)` and a column definition list takes no pseudo-type. Upstream builds the same `json_to_record` statement (`callPlanToQuery`), so that would be its answer too.
- If the answer changed from the one noted in Step 2: replace the throwaway test with one in `describe "a JSON number argument"` that asserts the new status and `code`, and add the Upgrading sentence named in Step 7.
- If it did not change: delete the fixture and the throwaway test, and write nothing about it.

- [ ] **Step 7: Documentation and changelog**

- `docs/injection_safety.md`, the `Rpc`, `call_arg/2` paragraph (134-143): a JSON body is bound once, as `$1`, and each argument is `json_to_record(($1::text)::json) AS _("name" <argtype>)` with the name through `quote_ident/1` and the type through `quote_type/1`; the `pgrst_v` wrapper is gone. Line 121 ("interpolates argument types verbatim") stays true for the query-string and form clauses only: say so.
- `docs/injection_safety.md:123-124`, in the same range: the sentence "(The set-returning RPC path routes its arguments through `QueryExecutor.bind/3`.)" is already untrue at `c7df69d`. A call returning SETOF relation renders its arguments in `call_arg/2` like every other call and hands them to `QueryExecutor.build_function/7` as `{:prebuilt, sql, params}` (`prebuilt_args/1`, `lib/bier/rpc.ex:973-976`; `build_function_args/2`, `lib/bier/query_executor.ex:590-591`). Replace the sentence with that.
- `docs/guides/api.md:762-769`: every value is read by PostgreSQL from the body as written. A number keeps every digit, a `json` parameter receives the client's text (key order, spacing), a string is read by the parameter type's input function (so `"{1,2,3}"` still works), and a `VARIADIC` parameter takes a JSON array.
- `CHANGELOG.md`, `## Unreleased`, `### Fixed`: one entry for #192's call items and the #196 item. Under "Upgrading from 0.4":
  - a JSON value that is not an array for a `VARIADIC` parameter is a 400 `22P02` (it was taken as a one-element list);
  - a JSON string for a `VARIADIC` parameter is read as the array literal it spells: `{"parts": "{a,b}"}` was one element and is two, and a string that is no array literal is a 400 `22P02`;
  - a `json` parameter receives the body's own text where it received a re-serialized one;
  - only if the `poly_type` check in Step 6 showed a change: a scalar for a parameter of a polymorphic type (`anyelement`) is refused, with the status and code observed there.
- If the maintainer has not answered Decision 18 (the index) by the time the PR is opened, the PR description says what "Known cost" in Decisions says: a `POST` call with a JSON body to a set-returning SQL function is no longer inlined.

- [ ] **Step 8: Commit**

```bash
mix format
git add lib/bier/rpc.ex test/bier/review/rpc_adversary_test.exs docs/injection_safety.md docs/guides/api.md CHANGELOG.md
git commit -m "fix(rpc): read a call's arguments from the JSON body as it was sent (#192, #196)"
```

---

### Task 3: INSERT, upsert and PUT write from the body as it was sent

**The executor's brief must include**, besides Global Constraints, these parts of Decisions: "How it is bound", "What still needs the decoded body", "A body the decoder cannot hold", "Types", "CSV and form bodies are encoded after the column check", "Interactions on a write", "Statement shapes" (all but the two "call argument" lines), and the Task 3 rows of "What a client can see change".

**Files:**
- Modify: `lib/bier/mutation.ex`: `Write` (41-54), `insert/4` (90-104), `insert_mutation/4` (109-113), `update/4` (117-143, its `parse_body` result only), `put/4` (159-172), `put_row/3` (215-222), `execute/4` (464-503), `put_existed?/4` and `all_rows_exist?/5` (547-595), `mutation_kind/1` (598-600), `parse_body/2` (905-913), `parse_form_body/1` (939-950), `csv_rows/2` (981-994), `parse_json_body/2` (1013-1034), `insert_sql/6` (1103-1127), `upsert_sql/6` (1130-1144), `row_select_exprs/3` (1147-1149), `where_clause/3` (1279-1293)
- Modify: `docs/injection_safety.md:145-154`, `CHANGELOG.md`
- Test: `test/bier/review/mutation_adversary_test.exs`

**Interfaces:**
- Consumes: `Bier.JsonBody.decode/1` (Task 1).
- Produces, inside `Bier.Mutation`:
  - `%Bier.Mutation.Body{rows: [map()], raw: binary() | nil, shape: :object | :array}`. `rows` are the decoded elements, used for keys and PUT's match and never written. `raw` is the JSON text bound as the statement's body parameter. `shape` is what `raw` is at its top level. `raw` is `nil` in one place only: a CSV or form body between `parse_body/2` and `with_raw/1`. Every statement is built from a body whose `raw` is a binary.
  - `parse_body(conn, plan) :: {:ok, %Body{}} | {:error, term()}`.
  - `with_raw(%Body{}) :: %Body{}`, which encodes a CSV or form body's rows into `raw` and returns a JSON body as it is. Called after `resolve_columns/3`.
  - `body_source(%Body{}, columns :: [String.t()], relation, opts :: keyword()) :: String.t()`, the "write source" under "Statement shapes", starting at `FROM`. `opts`: `defaults?: boolean()` and `limit_one?: boolean()`. This task never passes `limit_one?`; Task 4 does.
  - `%Write{}` has a `:body` field (`nil` for DELETE).
  - `write.mutation` is `:insert | :update | :delete | :put | {:upsert, conflict_cols}`. The decoded rows are no longer in the tag.
  - `where_clause(filters, relation, params, alias_name \\ nil)`, where `nil` means the relation's own name (Step 5 shows the head).
  - `resolve_columns/3` keeps its signature and takes `body.rows` (`test/bier/request_parsing_cost_test.exs` calls it).

- [ ] **Step 1: Un-skip five tests and add four**

In `test/bier/review/mutation_adversary_test.exs`, delete the `@tag skip: "milmazz/bier#192"` lines at 810, 822, 843, 867 and 875. Leave the one above `test "a JSON array for an array column, on PATCH"` (line 858) for Task 4.

One table, for the defaults test. In `setup_all`, after the `amounts` table (line 46):

```elixir
"CREATE TABLE #{@schema}.tickets (id int PRIMARY KEY, n serial, label text)",
```

and in `setup`, add it to the `TRUNCATE` list so that `RESTART IDENTITY` resets its sequence (line 103):

```elixir
"#{@schema}.uniq, #{@schema}.amounts, #{@schema}.arrs, #{@schema}.tickets RESTART IDENTITY CASCADE",
```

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

A new `describe "a JSON null in a JSON body"`, after `describe "a number in a JSON body"`:

```elixir
test "a JSON null for a jsonb column is SQL NULL", %{base: base, db: db} do
  # `json_to_record`: "A JSON null value is converted to an SQL null in all
  # cases."
  status!(write!(:post, base, "/items", nil, raw: ~s({"id": 60, "meta": null})), 201)
  assert count(db, "items", "id = 60 AND meta IS NULL") == 1
end
```

In `describe "missing=default with columns="`:

```elixir
test "evaluates a listed column's default for every element", %{base: base, db: db} do
  # `jsonb_build_object('n', nextval(…)) || elem` (`fromJsonBodyF`): the
  # default is computed for each element, and a value the element carries
  # then replaces it. The third element gets the sequence's third value.
  raw = ~s([{"id": 1, "n": 100}, {"id": 2, "n": 200}, {"id": 3}])

  status!(
    write!(:post, base, "/tickets?columns=id,n", nil, raw: raw, prefer: "missing=default"),
    201
  )

  %{rows: rows} = Postgrex.query!(db, "SELECT n FROM #{@schema}.tickets ORDER BY id", [])
  assert rows == [[100], [200], [3]]
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 9 failures. The last two are predicted from reading the statement Bier builds today; neither was run:
- "reaches a numeric column with every digit it was sent with" and the `missing=default` digits test: the amount read back has lost digits.
- "that no float can hold is still a JSON number…": 400 `PGRST102`.
- "a JSON array for an array column, on POST", "nested JSON arrays…", "a JSON object for a composite column…": 400 `22P02`.
- "a key written twice…": the row is written as id 50.
- "a JSON null for a jsonb column is SQL NULL": the count is 0. The row is there, holding the JSON value `null`: `extract_expr/4` reads a `jsonb` column with `(_e -> 'meta')` (`lib/bier/mutation.ex:1184-1185`), which is not SQL NULL.
- "evaluates a listed column's default for every element": `[[100], [200], [1]]`. Today the default sits in the `ELSE` of a `CASE WHEN _e ? 'n'` (`lib/bier/mutation.ex:1163-1166`), so only the third element calls `nextval`.

If either of the last two passes on unmodified code, the reading was wrong: stop and report it, because the matching line of "What a client can see change" and its Upgrading bullet are then wrong too.

- [ ] **Step 3: `Body`, `parse_body/2` returning it, and `with_raw/1`**

Define `Bier.Mutation.Body` beside `Write`, with the fields `rows`, `raw` and `shape`. `parse_json_body/2` decodes with `Bier.JsonBody.decode/1` and returns `%Body{rows: rows, raw: raw, shape: shape}` where `raw` is the request body and `shape` is `:object` for a decoded map, `:array` for a list; its checks and its three error results are unchanged. `parse_form_body/1` and `csv_rows/2` return `%Body{rows: rows, raw: nil, shape: :array}`: they do NOT encode. Callers read `body.rows` where they read `rows`; `update/4` does so too and is otherwise untouched until Task 4. `validate_request/2` (81-84) needs no change and, as today, encodes nothing.

The encode is its own function:

```elixir
# `raw` for a CSV or form body: its rows, encoded once. It is built here,
# after `resolve_columns/3` has accepted every key, and not in `parse_body/2`:
# a header or field name that is not UTF-8 is refused by the column check
# (PGRST204), and encoding it first would raise instead.
defp with_raw(%Body{raw: nil, rows: rows} = body),
  do: %{body | raw: Bier.json_library().encode!(rows)}

defp with_raw(%Body{} = body), do: body
```

`insert/4` and `put/4` call it as the first line inside their `with … do`, so after `resolve_columns/3` has returned `{:ok, columns}` (and, in `put/4`, after `put_match/3`): `body = with_raw(body)`. Everything after that line (`insert_sql/6`, `upsert_sql/6`, the `%Write{}`'s `:body`, and through it `existed?/3`) gets that body. Task 4 does the same in `update/4`.

Why the order matters: `test/bier/review/csv_adversary_test.exs:211-213` posts a CSV whose header is `id,n<0xFF>me` and asserts a 400 with an envelope. Today that is `validate_columns/2`'s `{:unknown_column, …}` (PGRST204), reached before anything is encoded. `JSON.encode!([%{<<0xFF>> => "a"}])` raises `ErlangError` (`{:invalid_byte, 255}`, checked on OTP 29), which nothing here rescues: `parse_form_body/1` rescues `ArgumentError` only. Once the column check has passed, every key is the name of a column of the relation, and every value was already checked with `String.valid?/1` by `parse_form_body/1` and `csv_rows/2`.

- [ ] **Step 4: `body_source/4`**

Renders the "write source" shapes under "Statement shapes". It contains no value: the body is `$1` in every form. In full, with its helpers:

```elixir
# The FROM clause a write reads its rows from: the request body, bound once
# as `$1` and read by PostgreSQL (`fromJsonBodyF`, `SqlFragment.hs`). It
# holds no value. `opts`: `defaults?` (`Prefer: missing=default`) and
# `limit_one?` (an UPDATE, which reads one element of an array body).
#
# With no columns there is nothing to read, only rows to count: one for an
# object, one per element of an array. Neither option applies there.
defp body_source(%Body{shape: :object}, [], _relation, _opts),
  do: "FROM (SELECT ($1::text)::json AS json_data) pgrst_body"

defp body_source(%Body{shape: :array}, [], _relation, _opts),
  do: "FROM json_array_elements(($1::text)::json) pgrst_body"

defp body_source(%Body{shape: shape}, columns, relation, opts) do
  typed = Enum.map_join(columns, ", ", &"#{q(&1)} #{body_type(relation, &1)}")
  parsed = Enum.map_join(columns, ", ", &parsed_column(relation, &1))
  limit = if opts[:limit_one?] && shape == :array, do: " LIMIT 1", else: ""

  {payload, defaults, rows} =
    if opts[:defaults?],
      do: defaults_source(shape, columns, relation),
      else: plain_source(shape)

  "FROM (SELECT #{payload} AS json_data) pgrst_payload, #{defaults}" <>
    "LATERAL (SELECT #{parsed} FROM #{rows} AS _(#{typed})#{limit}) pgrst_body"
end

defp plain_source(:object),
  do: {"($1::text)::json", "", "json_to_record(pgrst_payload.json_data)"}

defp plain_source(:array),
  do: {"($1::text)::json", "", "json_to_recordset(pgrst_payload.json_data)"}

defp defaults_source(:object, columns, relation) do
  {"($1::text)::jsonb",
   "LATERAL (SELECT #{defaults_object(columns, relation)} || pgrst_payload.json_data AS val) " <>
     "pgrst_json_defs, ", "jsonb_to_record(pgrst_json_defs.val)"}
end

defp defaults_source(:array, columns, relation) do
  {"($1::text)::jsonb",
   "LATERAL (SELECT jsonb_agg(#{defaults_object(columns, relation)} || elem) AS val " <>
     "FROM jsonb_array_elements(pgrst_payload.json_data) elem) pgrst_json_defs, ",
   "jsonb_to_recordset(pgrst_json_defs.val)"}
end

# Only the columns that have a default; `jsonb_build_object()` is `{}`.
defp defaults_object(columns, relation) do
  pairs =
    Enum.flat_map(columns, fn col ->
      case column_default(relation, col) do
        nil -> []
        default -> ["#{pg_literal(col)}, #{default}"]
      end
    end)

  "jsonb_build_object(#{Enum.join(pairs, ", ")})"
end

# A column with a `json AS <domain>` cast is read as `json` and parsed by
# that function (upstream's `cfTransform`); every other column as its type.
defp body_type(relation, col) do
  case QueryExecutor.write_rep_fn(relation, col) do
    {_schema, _name} -> "json"
    nil -> type_cast(column_type(relation, col))
  end
end

defp parsed_column(relation, col) do
  case QueryExecutor.write_rep_fn(relation, col) do
    {schema, name} -> "#{q(schema)}.#{q(name)}(#{q(col)}) AS #{q(col)}"
    nil -> q(col)
  end
end
```

It uses what is in the module at `c7df69d`: `q/1` (1330), `pg_literal/1` (1331), `column_type/2` (1300-1305), `column_default/2` (1307-1312), `type_cast/1` (1327) and `QueryExecutor.write_rep_fn/2`. The code was passed through `Code.format_string!/1`; it was not compiled, since `Body` does not exist yet.

`limit_one?` adds `LIMIT 1` for an array body only, and means nothing in the two no-columns clauses: an UPDATE is never built with no columns (`update/4` answers 204 first, lines 126-127). Task 4 Step 3 says why an object body gets no `LIMIT`.

- [ ] **Step 5: `insert_sql/6` and `upsert_sql/6` over the source**

`insert_sql/6` keeps its two clauses. With no columns there is no column list and the select list is empty, as today:

```elixir
defp insert_sql(relation, [], %Body{} = body, plan, pref, returning) do
  conflict = on_conflict(relation, [], plan, if(pref.resolution, do: :ignore))
  source = body_source(body, [], relation, [])

  {"INSERT INTO #{qrel(relation)} SELECT #{source}#{conflict} " <> returning, [body.raw]}
end

defp insert_sql(relation, columns, %Body{} = body, plan, pref, returning) do
  cols = Enum.map_join(columns, ", ", &q/1)
  select = Enum.map_join(columns, ", ", &"pgrst_body.#{q(&1)}")
  source = body_source(body, columns, relation, defaults?: pref.missing == :default)
  conflict = on_conflict(relation, columns, plan, pref.resolution)

  {"INSERT INTO #{qrel(relation)} (#{cols}) SELECT #{select} #{source}#{conflict} " <> returning,
   [body.raw]}
end
```

The conflict clause (`on_conflict/4`) is unchanged; it starts with a space or is empty.

`upsert_sql(relation, columns, %Body{} = body, plan, pref, returning) :: {sql, params}` is the second clause's statement with PUT's conditions after the source and its own conflict clause: `INSERT INTO … (<cols>) SELECT <select> <source><where> ON CONFLICT (<pk>) DO UPDATE SET <updates> RETURNING …`, where `{where, params} = where_clause(plan.filters, relation, [body.raw], "pgrst_body")`. The conditions' parameters follow the body from `$2`, and `params` is what the function returns. `ON CONFLICT (<pk>) DO UPDATE SET …` is unchanged, with the key now read from `relation.primary_key` instead of a `pk` argument, and so is its `defaults?: pref.missing == :default`. Without `?columns=`, `columns` holds every key column here, because `put_match/3` passes only for a row that carries them all. With a `?columns=` that leaves a key column out, the conditions name a column the source does not have, which is PostgreSQL's 42703; today such a request tries to insert a row without its key. From reading; not run. Upstream does not read `?columns=` on a `PUT` (`getPayload`, `Payload.hs` L84-88), and neither side is changed here. Delete `row_select_exprs/3`.

`where_clause` gains its fourth argument through a bodiless head. A default cannot refer to another argument, and a function with several clauses declares its defaults once:

```elixir
defp where_clause(filters, relation, params, alias_name \\ nil)

defp where_clause([], _relation, params, _alias_name), do: {"", params}

defp where_clause(filters, relation, params, alias_name) do
  state = %QueryExecutor.State{
    relation: relation,
    alias_name: alias_name || relation.name,
    params: Enum.reverse(params),
    count: length(params)
  }

  {clauses, state} =
    Enum.map_reduce(filters, state, fn node, st -> QueryExecutor.render_node(node, st) end)

  {" WHERE " <> Enum.join(clauses, " AND "), Enum.reverse(state.params)}
end
```

`update/4` and `delete/4` keep calling it with three arguments, and so does the `:put` probe of Step 7.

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
Expected: 0 failures; one `#192` skip left, the one above `test "a JSON array for an array column, on PATCH"`, beside the `#193` ones.

Run: `mix test test/bier/review/csv_adversary_test.exs`
Expected: 0 failures. "bytes that are not UTF-8 are refused with an envelope, in a header too" (lines 203-216) is the one that fails with a 500 if `raw` is encoded before the column check (Step 3).

Run: `mix test`
Expected: 0 failures, the conformance file at `Result: 855 passed, 5 excluded`. Cases to watch if anything fails: 1353 (empty object), 1361 and 1396 (`missing=default`), 1385 and 1397 (PUT), 1811-1813 (write representations), and `test/bier/review/csv_adversary_test.exs`.

- [ ] **Step 9: Documentation and changelog**

- `docs/injection_safety.md`, the `Bier.Mutation` paragraph (145-154): the body is bound as `($1::text)::json` (or `::jsonb` under `missing=default`) and read by `json_to_record(set)` with a column definition list built from `quote_ident/1` and `type_cast/1`; the column DEFAULT and its `pg_literal/1` key are the only catalog text interpolated; PUT's conditions go through `QueryExecutor.render_node/2`. Note that `set_clause/4` still extracts with `extract_expr/4` (Task 4 removes the note).
- `CHANGELOG.md`, `### Fixed`: numbers keep their digits on a write; a JSON array or object is written to an array or composite column; `1e400` is accepted. Under "Upgrading from 0.4", one bullet for each Task 3 row of "What a client can see change":
  - a `json` column stores the body's own text (key order, spacing) except under `missing=default`;
  - a key written twice in an object is its last value;
  - a JSON `null` written to a `json` or `jsonb` column is SQL NULL, where it was stored as the JSON value `null`: `col=is.null` now matches such a row, and a `NOT NULL` column refuses it (`23502`). Rows written before the upgrade keep the JSON `null`;
  - under `Prefer: missing=default`, the default of every column named in `?columns=` is computed for every element of the body, also for an element that carries the key (its value then replaces the default). A `nextval` default advances its sequence once per element, so a bulk insert that supplies its own keys leaves a gap;
  - a `PUT` whose statement does not write exactly one row is a 400 `PGRST115`;
  - a `PUT` with an array body has every element read by PostgreSQL, also those the URL does not name, so a value that does not cast in one of them is a 400 where it was ignored.

- [ ] **Step 10: Commit**

```bash
mix format
git add lib/bier/mutation.ex test/bier/review/mutation_adversary_test.exs docs/injection_safety.md CHANGELOG.md
git commit -m "fix(mutation): write INSERT, upsert and PUT rows from the body as it was sent (#192)"
```

---

### Task 4: PATCH updates from the body as it was sent

**The executor's brief must include**, besides Global Constraints: the "Interfaces" block of Task 3 and its Step 4 (`body_source/4` as written there), and these parts of Decisions: "How it is bound", "Types", "CSV and form bodies are encoded after the column check", "Interactions on a write", the "write source" and UPDATE lines of "Statement shapes", and the Task 4 rows of "What a client can see change".

**Files:**
- Modify: `lib/bier/mutation.ex`: `@moduledoc` (16-21), `update/4` (117-143), `single_row/1` (1050-1051), `column_value_expr/4` (1160-1171), `extract_expr/4` (1175-1190), `json_type?/1` (1192-1193), `set_clause/4` and its comment (1236-1271)
- Modify: `docs/injection_safety.md:145-154`, `CHANGELOG.md`
- Test: `test/bier/review/mutation_adversary_test.exs`

**Interfaces:**
- Consumes: `%Body{}`, `parse_body/2`, `with_raw/1`, and `body_source/4` with its `limit_one?:` option, which puts ` LIMIT 1` after the column definition list of an array body (all Task 3).
- Produces: `set_clause(columns, %Body{}, relation, missing) :: {set_sql, from_sql, params}`. This task is the only caller that passes `limit_one?: true`.

- [ ] **Step 1: Un-skip the PATCH test and add two**

In `test/bier/review/mutation_adversary_test.exs`, delete the last `@tag skip: "milmazz/bier#192"`, the one above `test "a JSON array for an array column, on PATCH"`. It was line 858 at `c7df69d`; Task 3 moved it.

In `describe "missing=default with columns="`:

```elixir
test "an empty array with columns= updates nothing", %{base: base, db: db} do
  # `json_to_recordset` of `[]` has no row to update from (`mutatePlanToQuery`).
  status!(write!(:patch, base, "/items?id=eq.1&columns=name", nil, raw: "[]"), 204)
  assert count(db, "items", "id = 1 AND name = 'one'") == 1
end
```

In `describe "a JSON null in a JSON body"` (added by Task 3):

```elixir
test "a JSON null for a jsonb column is SQL NULL, on PATCH", %{base: base, db: db} do
  status!(write!(:patch, base, "/items?id=eq.1", nil, raw: ~s({"meta": null})), 204)
  assert count(db, "items", "id = 1 AND meta IS NULL") == 1
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 3 failures.
- "a JSON array for an array column, on PATCH": 400 `22P02`.
- "an empty array with columns= updates nothing": the count is 0, the name was set to NULL.
- "a JSON null for a jsonb column is SQL NULL, on PATCH": the count is 0. From reading; not run: `set_clause/4` still extracts with `extract_expr/4`, whose `(_e -> 'meta')` is the JSON value `null`. If it passes on unmodified code, stop and report it, as for its POST twin in Task 3.

- [ ] **Step 3: `set_clause/4` over the source**

`set_clause(columns, %Body{} = body, relation, missing)` returns the same `SET` list (`"col" = pgrst_body."col"`), `" " <> body_source(body, columns, relation, defaults?: missing == :default, limit_one?: true)` as the FROM item, and `[body.raw]`. `update/4` passes the body and no longer calls `single_row/1`: after `resolve_columns/3` it takes `body = with_raw(body)`, as `insert/4` does, so a CSV or form `PATCH` has its `raw` before `set_clause/4` reads it. The `columns == []` branch (204, no statement) stays first and needs no `raw`. Delete `single_row/1`, `column_value_expr/4`, `extract_expr/4` and `json_type?/1`.

What `limit_one?: true` renders, by the body's shape (`body_source/4`, Task 3 Step 4):

- An array body: `json_to_recordset(…) AS _(…) LIMIT 1`. The update reads the first element, as `single_row/1` did. This `LIMIT` is Bier's: upstream passes `includeLimitOne = False` for an update (`QueryBuilder.hs` L173) and joins every element.
- An object body: no `LIMIT`. `json_to_record` returns one row, so there is nothing to cut, and the statement is upstream's.

Why the object form has none, from reading; not run. Today's statement puts `LIMIT 1` on both. PostgreSQL does not flatten a subquery that has a `LIMIT` (`is_simple_subquery`, `src/backend/optimizer/prep/prepjointree.c` L1737 at `REL_17_STABLE`), so the `pgrst_body` subquery is scanned as a unit and a column's parse function (a `json AS <domain>` cast) runs whenever that scan produces its row. Whether that happens before a target row is found is the planner's choice of join order. Without the `LIMIT` the subquery can be flattened into the `UPDATE`, the parse function becomes part of the `UPDATE`'s own target list, and it is computed only for rows the join produces: none, when no row matches. That is what case 1835 asks for (an unparsable value that matches no row is a 200), and Step 4 checks it.

Rewrite the comment above `set_clause/4` so that it says only this:

- The value written is a column of the `json_to_record` / `json_to_recordset` scan over the bound body, never a constant, so a column's IMMUTABLE parse function is not evaluated while the statement is planned. (`json_to_record` is STABLE and returns a composite; `pull_up_constant_function`, `prepjointree.c` L2022-2023, leaves such a function alone.)
- An object body is read without a `LIMIT`, as upstream reads it. An array body is read with `LIMIT 1`, which is Bier's: upstream passes `includeLimitOne = False` and joins every element.
- Case 1835 depends on the parse not running when no row matches.

The present comment says that upstream plans an update from a single object (`includeLimitOne`), which is the opposite of `QueryBuilder.hs` L173, and that the parse sits "on the inner side of the join", which the statement does not guarantee. Keep neither.

- [ ] **Step 4: Run the file, then every gate**

Run: `mix test test/bier/review/mutation_adversary_test.exs`
Expected: 0 failures, no `#192` skip left in `test/` (`grep -rn 'bier#192' test` prints nothing).

Run: `mix test --only area:domain_representations`
Expected: 0 failures. This is the check on case 1835 (`PATCH /datarep_todos_computed?id=eq.2001&columns=label_color` with `"label_color": "invalid"`: 200). From reading; not run: it passes, because the body is an object and the parse is in the `UPDATE`'s target list. If it answers 400 instead:
1. Read the statement from the query log and run it under `EXPLAIN (VERBOSE)` with the case's two parameters. Find the node whose `Output` holds the parse function.
2. If it is a scan of `pgrst_body` below the join, the subquery was not flattened. Try `LIMIT 1` on the object form as well (drop `&& shape == :array` in `body_source/4`), which is the shape of the statement at `c7df69d`, and run the area again.
3. If the case still fails, stop and report it with both plans. Do not edit the case, and do not catch the error in Elixir.

Whichever shape passes, the comment above `set_clause/4` and the PATCH row of "Interactions on a write" must describe that one.

Run: `mix precommit`
Expected: every gate passes; the conformance file is `Result: 855 passed, 5 excluded`. Cases to watch: 1311 (PATCH), 1396 (`missing=default` on PATCH), 1835 (above), and `test/bier/review/csv_adversary_test.exs` ("PATCH takes its values from a CSV row", which now goes through `with_raw/1`).

- [ ] **Step 5: Documentation and changelog**

- `lib/bier/mutation.ex` `@moduledoc`, lines 16-21: row values are read by PostgreSQL from the request body itself, bound once.
- `docs/injection_safety.md`: drop the `extract_expr/4` note left by Task 3.
- `CHANGELOG.md`: add PATCH to the Task 3 entry, and to its Upgrading bullet about JSON `null` (it holds for a `PATCH` from this task on). Under "Upgrading from 0.4", one bullet for each Task 4 row of "What a client can see change":
  - a `PATCH` whose body is `[]` with `?columns=` changes no row (it set those columns to NULL);
  - a `PATCH` with an array body still updates from the first element, but every element is read by PostgreSQL first, so a value that does not cast in a later element is a 400 where it was ignored.

- [ ] **Step 6: Commit**

```bash
mix format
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
