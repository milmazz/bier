# Property-based tests for `Bier.QueryParser` — implementation plan

This is a work order for the agent (or person) who implements it. It is
repo-only, like `docs/CONFORMANCE_IMPL.md`: it is not shipped in the Hex
package and is not an ExDoc extra. Delete it in the commit that completes
phase 3, or sooner if the maintainer says so.

## Why

The conformance suite pins what PostgREST v16.6 does on the 860 inputs someone
wrote down. It says nothing about the inputs nobody wrote down. Property-based
testing generates those inputs and checks invariants that must hold for all of
them, against the real Elixir code, at a small fraction of the cost of formal
verification. `Bier.QueryParser` is the first target because it is pure (no
database, no process state), it is the first code to touch client-controlled
bytes, and its output decides what reaches SQL.

This is the first step of a longer exploration of formal methods in Bier.
Model checking and proof assistants are explicitly out of scope here.

## Status of this plan

The properties below were derived by reading `lib/bier/query_parser.ex.exs`.
**Nothing in this plan has been executed**: the session that wrote it had no
Elixir toolchain. Every expected shape and boundary marked "confirm" must be
checked against the code before it is asserted. Where the code and this plan
disagree, the code is right about what Bier does today; see "When a property
fails" for deciding whether Bier is right.

## Ground rules

- **Frozen ground truth stays frozen.** Do not edit `spec/**`,
  `test/conformance/**` or `test/support/**`. Adding a new file under
  `test/bier/` is the existing pattern for non-conformance tests and is what
  this plan asks for.
- **Never edit `lib/bier/query_parser.ex` directly.** If a property exposes a
  bug, fix the `lib/bier/query_parser.ex.exs` template, run `mix gen.parsers`,
  and commit both files.
- **Do not weaken a property to make it pass** without recording why (see
  "When a property fails").
- **Every CI gate must stay green**: `mix precommit`, including all 855 active
  conformance cases.
- No model identifiers in commits, code comments or PR text.

## Setup (phase 0)

1. Add the dependency in `mix.exs`, keeping the list's existing ordering:

   ```elixir
   {:stream_data, "~> 1.1", only: :test}
   ```

   Run `mix deps.get` and commit the `mix.lock` change. `mix precommit` starts
   with `deps.unlock --check-unused`, so the lock file must be exact.

2. Update `.formatter.exs`. `check all … do` and `gen all … do` only format
   without parentheses if the formatter imports StreamData's rules, and the
   file has no `import_deps` today. Add `import_deps: [:stream_data]` and
   confirm `mix format --check-formatted` passes. The dependency is
   `only: :test`, so also confirm `mix format` still works in the `:dev`
   environment; if it cannot find the dependency there, widen the dependency
   to `only: [:dev, :test]`.

3. Create `test/bier/query_parser_property_test.exs`:

   ```elixir
   defmodule Bier.QueryParserPropertyTest do
     use ExUnit.Case, async: true
     use ExUnitProperties

     alias Bier.QueryParser, as: P
   end
   ```

   Give it a `@moduledoc` in the style of the neighbouring test files (what is
   being pinned and why), since Credo runs in strict mode over `test/`.

4. Confirm Credo accepts the file (`mix credo --strict`). Generators are
   private functions in the test module; move them to
   `test/support/` only if a second property file ever needs them — and note
   that `test/support/` currently holds the frozen conformance harness, so a
   new, clearly separate file there needs the maintainer's agreement first.

## Generators

Two generators carry most of the properties.

```elixir
# Grammar-adjacent noise. Far better at finding crashes than random bytes,
# because it keeps landing on the parser's metacharacters.
defp noise do
  [
    ~w|( ) , . : " ! -> ->> { } [ ] :: * \\ not and or eq in is asc desc|,
    ["a", "b_1", "tasks", "42", " ", "é", "😀"]
  ]
  |> List.flatten()
  |> member_of()
  |> list_of(max_length: 30)
  |> map(&Enum.join/1)
end

# A plain unquoted identifier with no spaces or hyphens, so it is valid in
# every position (select, filter key, order).
defp ident do
  gen all head <- member_of(Enum.concat([?a..?z, ?A..?Z, [?_]])),
          tail <- string(Enum.concat([?a..?z, ?0..?9, [?_]]), max_length: 10) do
    <<head>> <> tail
  end
end
```

`ident/0` must not generate the reserved keys (`select order limit offset
on_conflict columns and or not`, the `@reserved` attribute in the template)
when it is used as a filter column; filter them out with `filter/2` or prefix
the generated name.

## The precondition: valid UTF-8

`Bier.Plugs.ActionController` runs `Bier.QueryString.validate/1` before it
calls the parser, and answers an undecodable query string with the 500
`PGRSTX00` envelope. The parser therefore only ever sees query strings whose
percent-decoded form is valid UTF-8, and parts of it depend on that:
`split_top_commas/1` calls `String.to_charlist/1` and `split_key/1` matches
`<<c::utf8, …>>`, both of which raise on an invalid sequence.

So the contract the properties pin is: **for every query string that
`Bier.QueryString.validate/1` accepts, the parser does not raise.** Generate
only such inputs, or discard the others with `filter/2` on `validate/1`. Do
not "fix" the parser to tolerate invalid UTF-8 as part of this work; that
would be a behaviour change with no upstream counterpart.

## Properties

Numbered as in the discussion that produced this plan. Each becomes one
`property` (or a small `describe` block).

### P1 — Totality

For any query string that passes `Bier.QueryString.validate/1`,
`P.parse_request/1` returns `{:ok, %{}}` or `{:error, _}` and never raises.

```elixir
property "parse_request returns a tagged tuple for any decodable query string" do
  check all key <- one_of([member_of(~w(select order limit offset and or columns on_conflict)), noise()]),
            val <- noise() do
    qs = URI.encode_www_form(key) <> "=" <> URI.encode_www_form(val)
    result = P.parse_request(qs)
    assert match?({:ok, %{}}, result) or match?({:error, _}, result)
  end
end
```

Add two variants:

- several `key=value` pairs joined with `&`, including repeated keys;
- raw, unencoded noise as the whole query string (so `&`, `=`, `+` and `%`
  land in structural positions), filtered through `validate/1`.

Apply the same totality check to the public leaf functions that take a
string: `parse_select_tree/1`, `parse_json_path/1`, `split_op_value/1`,
`parse_embed_parts/1`, `split_agg_call/1`, `parse_scalar_select/1`,
`parse_filter_expr/2`, `parse_order_term/1`, `split_alias/1`,
`peel_agg_cast/1`, `logic_prefix/1`, `embed?/1`, `aggregate?/1`. One property
that picks a function at random is enough.

### P2 — Splitters are lossless

Both splitters only ever remove their separator, so for every valid string:

```elixir
property "split_top_commas loses nothing" do
  check all s <- noise() do
    assert s |> P.split_top_commas() |> Enum.join(",") == s
  end
end

property "split_key loses nothing" do
  check all s <- noise() do
    assert s |> P.split_key() |> Enum.join(".") == s
  end
end
```

### P3 — Splitters respect nesting and quotes

Generate a non-empty list of segments, each of which contains no *top-level*
comma: a plain identifier, a balanced group (`t(x,y)`, `c->{k,v}`, `a[1,2]`),
or a double-quoted value containing a comma (`"p,q"`). Join with `,` and
assert `P.split_top_commas/1` returns exactly the generated list.

Do the analogous thing for `P.split_key/1` with segments that are plain
identifiers or quoted names containing a dot (`"a.dotted.column"`), joined
with `.`.

Note the two functions read quoting differently, and the template says so:
`split_top_commas/1` toggles on every `"`, while `split_key/1` honours a
backslash escape inside quotes. Keep each generator inside the dialect of the
function it feeds; do not generate escaped quotes for `split_top_commas/1`
unless you first confirm the intended behaviour.

### P4 — Filter values are opaque

Whatever follows the operator must come back byte for byte. This is the
security-relevant property: a value is data and is never reinterpreted by the
parser (see `docs/injection_safety.md` for what happens to it afterwards).

```elixir
property "a filter's value round-trips verbatim" do
  check all col <- ident(),
            op <- member_of(~w(eq neq gt gte lt lte like ilike)),
            negate <- boolean(),
            value <- noise() do
    opval = if(negate, do: "not.", else: "") <> op <> "." <> value

    assert {:ok, %{column: ^col, op: ^op, negate: ^negate, value: ^value}} =
             P.parse_filter_expr(col, opval)
  end
end
```

Confirm before asserting more:

- the `json_path` value for a plain column (expected `[]`);
- the `modifier` value when no quantifier is present (expected `nil`);
- which operators the grammar accepts (read the `split_op_value` combinator;
  extend the `member_of` list to all of them that take a free-form value);
- whether a value that itself begins with something operator-like (`not.`,
  `(any)`) is still returned verbatim. If it is not, that is expected grammar,
  and the generator should exclude it with a comment saying why.

Then lift it to the whole request: `parse_request("col=op.value")` (value
form-encoded) yields a plan whose `:filters` carries the same value. Confirm
the shape of `plan.filters` first.

### P5 — Round-trip from a generated plan (phase 3)

There is no printer in `lib/`, so the test carries a small one. Generate a
tree, print it, parse it, and compare.

- **Select**: columns, `alias:column`, `column::cast`, json paths
  (`col->a->>b`), and embeds `rel(…)` nested to depth 3 at most. Print to
  `select=…`, parse with `P.parse_request/1`, and compare `plan.select` to the
  generated tree. Read `parse_select_tree/1` first and generate *its* node
  shapes directly, so that the comparison is plain equality.
- **Order**: `col[.asc|.desc][.nullsfirst|.nullslast]`, comma-joined. Compare
  with `plan.order`. Confirm the node shape from `parse_order_term/1`.
- **Limit and offset**: non-negative integers round-trip through
  `limit=`/`offset=`. Confirm what negative and non-numeric values return
  before asserting anything about them.

Start with the smallest tree (plain columns only), get it green, then add one
construct at a time. The printer is a second statement of the grammar, so a
failure may be the printer's fault; check that first.

Leave out of the first version: aggregates, spreads (`...rel`), hints
(`rel!hint`), `!inner`/`!left`, embedded filters/order/limit, and logic trees.
List whatever is left out in the test's `@moduledoc`.

### P6 — The nesting bound is exact

```elixir
property "select nests up to max_nesting and no further" do
  check all depth <- integer(1..(P.max_nesting() + 8)) do
    qs = "select=" <> String.duplicate("a(", depth) <> "b" <> String.duplicate(")", depth)

    case P.parse_request(qs) do
      {:ok, _} -> assert depth <= P.max_nesting()
      {:error, {:nesting_too_deep, "select"}} -> assert depth > P.max_nesting()
    end
  end
end
```

Reading `deeper_than_max?/2`, a `(` met at depth `>= @max_nesting` is refused,
so depth 32 is accepted and 33 is refused. Confirm by running it. Add the same
property for a logic tree (`and=(or(and(…)))`); confirm the key the error
names and what a well-formed innermost group looks like.
`test/bier/request_parsing_cost_test.exs` covers the *cost* of nesting, not
the boundary; do not duplicate it.

### P7 — Metamorphic properties

These compare two parses with each other and need no oracle.

- **Parameter order.** For a set of parameters with *distinct* keys, every
  permutation yields the same result (`decode_query/1` builds a map). Repeated
  keys are order-sensitive by design; keep them out of this property.
- **Encoding.** Percent-encoding every byte of a value (`%XX` for each byte)
  yields the same result as the minimally encoded form.
- **Independence.** Adding an unrelated filter `zzz=eq.1` to a request that
  parses successfully changes `:filters` only: `:select`, `:order`, `:limit`,
  `:offset`, `:columns` and `:on_conflict` are unchanged.

### P8 — Agreement with a reference model

`valid_identifier?/1` documents its own regular expression. Check the
generated parser against it:

```elixir
property "valid_identifier? agrees with its documented regex" do
  check all s <- one_of([ident(), noise()]) do
    assert P.valid_identifier?(s) == Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_ -]*\z/, s)
  end
end
```

Note `\A…\z`, not `^…$`: `$` would accept a trailing newline.

## Phases and commits

| Phase | Content | Commit |
| --- | --- | --- |
| 0 | Dependency, formatter, empty test module | `test: add stream_data and the QueryParser property test module` |
| 1 | P1, P2, P4, P8 | `test: QueryParser totality, lossless splitters, opaque filter values` |
| 2 | P3, P6, P7 | `test: QueryParser splitter structure, nesting bound, metamorphic properties` |
| 3 | P5; delete this plan | `test: QueryParser select/order round-trip` |

One commit per phase at least; a `lib/` fix found along the way gets its own
commit (`fix: …`) with the shrunk counterexample as a plain `test` in the same
file, so the regression stays pinned even if the generator changes.

Run `mix precommit` before each push.

## When a property fails

StreamData prints a shrunk counterexample. Work out which of three things it
is, in this order:

1. **The property or generator is wrong.** The most likely case, especially
   for P3 and P5. Fix the test. If the fix narrows a generator, leave a
   comment saying which inputs are excluded and why.
2. **The parser raises** on input that `Bier.QueryString.validate/1` accepts.
   That is a bug by this plan's own contract: a client can turn it into a 500.
   Fix the template so it returns `{:error, _}`, regenerate, add the
   counterexample as a regression test, and check which HTTP status and
   envelope the request now produces. PostgREST answers malformed parameters
   with 400 `PGRST100`; if the new error does not already map there in
   `Bier.Plugs.FallbackController`, say so in the PR rather than inventing a
   mapping.
3. **The parser returns a result the property says is wrong, without
   raising.** Do not change `lib/` on the property's authority alone. The
   authority is PostgREST v16.6: look for a conformance case in `spec/cases/`
   that covers the input, then at upstream's `ApiRequest/QueryParams.hs`. If
   upstream agrees with Bier, the property is wrong (case 1). If upstream
   disagrees with Bier, open a GitHub issue with the counterexample, exclude
   the input from the generator with a comment naming the issue, and leave the
   behaviour change for its own reviewed PR.

## Keeping the suite fast and reproducible

- StreamData takes its seed from ExUnit's; a failure prints the seed, and
  `mix test --seed N` reproduces it.
- Default is 100 runs per property. Raise the cheap string properties (P1, P2,
  P8) to a few hundred with `max_runs:`; keep the whole file under about two
  seconds.
- Do not add a time-based or environment-based run count. CI and local runs
  must check the same thing.

## Done when

- `test/bier/query_parser_property_test.exs` holds P1–P8, each with a comment
  or doc line stating the invariant in words.
- `mix precommit` is green; the conformance count is unchanged (855 active
  cases pass).
- No file under `spec/`, `test/conformance/` or `test/support/` changed.
- Any `lib/` change is in the `.ex.exs` template *and* the regenerated `.ex`,
  has a regression test, and has a `CHANGELOG.md` entry under "Unreleased".
- Any generator exclusion that hides a suspected Bier/PostgREST discrepancy
  names a tracking issue.
- `CLAUDE.md`'s "Test layout" section mentions the property tests in one or
  two sentences, and this plan file is deleted.

## Out of scope

- Property tests for other modules. Good next candidates, each for its own
  plan: the SQL builders in `Bier.QueryExecutor` and `Bier.Embed` (user input
  only ever reaches SQL as a bound parameter; identifiers are always quoted),
  and `Bier.Jwt.RoleClaim` against a simple reference evaluator.
- Lean, TLA+, Quint or any other formal-methods tooling.
- Any change to parser behaviour beyond turning a raise into an error tuple.
