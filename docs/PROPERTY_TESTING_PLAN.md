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

The properties below were derived by reading `lib/bier/query_parser.ex.exs`,
by a session that had no Elixir toolchain. A second pass then ran them against
the parser (Elixir 1.20 / OTP 29, StreamData 1.4.0) at the PR's base commit:

- the sample properties for P1, P2, P4, P6 and P8 compile and pass as written
  at 3,000 runs each;
- throwaway versions of P3, P5 and P7 pass at 2,000 to 5,000 runs;
- 750,000 generated strings fed to every public function that takes one, and
  to `parse_request/1` in five shapes, raised nothing on valid UTF-8.

What that pass established is written into the sections below as
**Confirmed**. It also found that several of the original generators could not
reach what their properties were meant to test; those are corrected here, and
every snippet added in the correction was run as it appears. What is still
marked "confirm" was not run. `mix test`, `mix docs` and
`mix precommit` were **not** run in that pass (no database); phase 0 still has
to show them green.

Where the code and this plan disagree, the code is right about what Bier does
today; see "When a property fails" for deciding whether Bier is right.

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
   {:stream_data, "~> 1.1", only: [:dev, :test]}
   ```

   `:dev` is required, not optional (**confirmed**): step 2 makes the
   formatter read the dependency, and with `only: :test` every `mix format`
   in `:dev` stops with `Unknown dependency :stream_data given to
   :import_deps`. CI's format step runs in `:dev`, and so does
   `mix gen.parsers`, which ends in `format`. `mix precommit` runs in `:test`
   and would not show the failure. Do not copy `runtime: false` from the
   tooling dependencies next to it: the tests call into StreamData at run
   time.

   Run `mix deps.get` and commit the `mix.lock` change. `mix precommit` starts
   with `deps.unlock --check-unused`, so the lock file must be exact.

2. Update `.formatter.exs`. `check all … do` and `gen all … do` only format
   without parentheses if the formatter imports StreamData's rules
   (**confirmed**: without them the formatter rewrites every one to
   `check all(…) do`), and the file has no `import_deps` today. Add
   `import_deps: [:stream_data]`, then run `mix format --check-formatted`
   twice: plainly (`:dev`, what CI runs) and with `MIX_ENV=test` (what
   `mix precommit` runs). Both must pass.

3. Create `test/bier/query_parser_property_test.exs`:

   ```elixir
   defmodule Bier.QueryParserPropertyTest do
     use ExUnit.Case, async: true
     use ExUnitProperties

     alias Bier.QueryParser, as: P
   end
   ```

   Give it a `@moduledoc` in the style of the neighbouring test files (what is
   being pinned and why). That is the convention of `test/bier/`, not a gate:
   `.credo.exs` analyses `lib/` and `config/` only, so Credo never reads this
   file.

4. Generators are private functions in the test module; move them to
   `test/support/` only if a second property file ever needs them — and note
   that `test/support/` currently holds the frozen conformance harness, so a
   new, clearly separate file there needs the maintainer's agreement first.

5. Running the file needs the same setup as the rest of the suite, although
   the parser itself needs none of it: the `mix test` alias loads the fixture
   database first and `test/test_helper.exs` boots the conformance server. So
   `mix test test/bier/query_parser_property_test.exs` wants a reachable
   Postgres and the `spec/` submodule, and two `mix test` runs must not
   overlap (they share the database and its roles).

## Generators

Two generators carry most of the properties. Both only ever produce valid
UTF-8, and neither produces `&`, `=`, `+`, `%`, a bare `-`, an uppercase
letter after the first character, or a newline. Three properties need exactly
those and get generators of their own: `raw_qs/0` (P1), `logic_value/0` (P1)
and the identifier alphabet (P8).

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

`ident/0` on its own will practically never land on a word the grammar gives
meaning to, and those are the names worth trying. Mix them in:

```elixir
@keywords ~w(asc desc nullsfirst nullslast count sum avg max min is in eq
             null true any all inner left)

defp kw_ident, do: frequency([{3, ident()}, {1, member_of(@keywords)}])
```

**Confirmed**: every one of these parses as a plain column name in `select`,
in `order` and as a filter key, so `kw_ident/0` can replace `ident/0` in P4,
P5 and P7 without exclusions (the reserved keys above still excepted for
filter keys).

```elixir
# A query string with its structure left raw: separators, pluses and
# percent-escapes land wherever the generator puts them, including escapes
# that are malformed (`%zz`, `%2`) or that decode to invalid UTF-8 (`%E9`,
# a lone `%C3`). Not every result passes `validate/1`; see P1.
defp raw_qs do
  [
    ~w(& = + % %2 %zz %25 %26 %3D %2B %C3%A9 %E9 %C3),
    ~w(select order limit offset and or not . , \( \) " : eq a b_1 42),
    ["é", " "]
  ]
  |> List.flatten()
  |> member_of()
  |> list_of(max_length: 30)
  |> map(&Enum.join/1)
end

# A logic tree's value has to start with `(` and end with `)` to get past
# `strip_outer_parens/1`; plain noise does so about once in a thousand.
defp logic_value, do: map(noise(), &("(" <> &1 <> ")"))
```

## The precondition: valid UTF-8

`Bier.Plugs.ActionController` runs `Bier.QueryString.validate/1` before it
calls the parser, and answers an undecodable query string with the 500
`PGRSTX00` envelope. The parser therefore only ever sees query strings whose
percent-decoded form is valid UTF-8, and parts of it depend on that:
`split_top_commas/1` calls `String.to_charlist/1`, and `split_key/1` and
`peel_quoted/2` match `<<c::utf8, …>>`, all of which raise on an invalid
sequence. **Confirmed**: those three are the raise sites random bytes find,
and through them `parse_select_tree/1`, `parse_order_term/1`, `split_alias/1`,
`parse_scalar_select/1`, `aggregate?/1` and `parse_filter_expr/2` raise too
(for example `parse_request("select=%E9")`, which `validate/1` refuses). The
RPC path runs the same check in `Bier.Rpc` before it parses.

So the contract the properties pin is: **for every query string that
`Bier.QueryString.validate/1` accepts, the parser does not raise.** Feed the
parser only such inputs. Where a generator can produce the others (`raw_qs/0`),
write the property as an implication rather than a `filter/2`, which gives up
with `FilterTooNarrowError` when too many inputs in a row are refused:

```elixir
if Bier.QueryString.validate(qs) == :ok, do: assert_total(P.parse_request(qs))
```

Do not "fix" the parser to tolerate invalid UTF-8 as part of this work; that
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

**Confirmed**: this passes. It is also shallow where it matters most. Of
100,000 `and=<noise>` requests none parsed (105 values even had the `(…)`
shape), and the key list cannot produce an embed-scoped key at all, so the
logic-tree and embed code (`parse_logic_group/1`, `parse_embed_filter/2`,
`pg_embed_orders/1`, `pg_embed_paged/3`) is hardly reached. Those functions
are private, so the leaf property below does not reach them either. Add three
variants:

- **Logic and embed keys.** Keys from `and or not.and not.or t.and t.or
  t.not.and t.not.or t.order t.limit t.offset` (and the same under a
  generated relation name), with `logic_value/0` as the value for the logic
  keys;
- **Several pairs** joined with `&`, including the same key twice (a repeated
  embed logic key has crashed before; see the comment above
  `reduce_embed_filters/1`);
- **Raw structure.** `raw_qs/0` as the whole query string, under the
  implication on `validate/1` shown above.

Tighten the assertion as well. Any `{:error, _}` passes the sample above, but
the reason is what `Bier.Plugs.FallbackController` has to render, and an
unknown one would fall through to a 500. **Confirmed** as the complete set
seen over 300,000 generated requests, each with a `FallbackController` clause:
`:unprocessable_filter`, `:bad_logic`, `:bad_limit`, `:bad_offset`,
`:negative_limit`, `:blank_columns`, `{:select_parse, _, _, _}`,
`{:order_parse, _, _, _}` and `{:nesting_too_deep, _}`. The template can also
return `{:logic_parse, _}`, which the run did not reach. Assert that the
reason is one of these ten. **Confirmed**: with that assertion the first and
third variants pass at 20,000 runs each; about a sixth of the logic and embed
requests parse, and `validate/1` refuses a little over half of what `raw_qs/0`
produces, which is why that one is an implication.

Check the public leaf functions that take a string too: `parse_select_tree/1`,
`parse_json_path/1`, `split_op_value/1`, `parse_embed_parts/1`,
`split_agg_call/1`, `parse_scalar_select/1`, `parse_filter_expr/2`,
`parse_order_term/1`, `split_alias/1`, `peel_agg_cast/1`, `logic_prefix/1`,
`embed?/1`, `aggregate?/1`, `order_error/1`. For these the check is only that
the call returns: they do not share a return shape (`:error`, `nil`, booleans
and bare 2-tuples are all normal), so do not assert the tagged tuple. Call
every function on each generated string rather than one picked at random; it
costs a few microseconds.

### P2 — Splitters are lossless

Both splitters only ever remove their separator, so for every valid string
the join restores the input. This is true by construction today (**confirmed**,
including `""`, which splits to `[""]`, and unbalanced input); the property is
a guard against a rewrite that starts trimming or dropping, not a search for a
bug.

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

**Confirmed**: both properties hold for the segments described. Two things the
generators above stay clear of, on purpose:

- an unmatched `)` takes the depth below zero, and no later comma splits
  (`split_top_commas("a),b")` is `["a),b"]`);
- an escaped quote followed by a comma: `select="a\",b"` is a parse error,
  while `select="a,b"` and `select="a\"b"` both parse. See "Leads to check
  against PostgREST".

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

**Confirmed**, so assert all of it:

- `json_path` is `[]` for a plain column and `modifier` is `nil` when no
  quantifier is present;
- the value is returned verbatim whatever it starts with: `eq.not.1` has the
  value `not.1`, `eq.(any).1` has `(any).1`, `eq.` has `""`. No generator
  exclusion is needed, and the property also holds with `string(:utf8)` as
  the value;
- there is no operator list at this level. `op_name` is any run of `a-z`, so
  `zzz.v` parses with `op: "zzz"`; whether the operator exists is decided
  later. Generate the operator as `string(?a..?z, min_length: 1)` rather than
  from a list, minus `not`, which is peeled off as the negation
  (`not.not.eq.1` is `negate: true, op: "not", value: "eq.1"`);
- the quantifier form `op(mod).value` (`eq(any).{1,2}`, `fts(english).cat`)
  puts `mod` in `modifier` and still returns the value verbatim. Add it.

Then lift it to the whole request, which is where the property has content:
`parse_request("col=op.value")` (value passed through
`URI.encode_www_form/1`) yields a plan whose `:filters` is a list holding the
same map `parse_filter_expr/2` returns, value included. **Confirmed**, also
for values containing `&`, `=`, `+` and `%`.

The property stops at logic trees. Inside a group the members are split on
commas and trimmed, so `and=(a.eq.%20x%20)` gives the value `" x"`: the
trailing space is gone. Do not extend P4 to `and`/`or` values as it stands.

### P5 — Round-trip from a generated plan (phase 3)

There is no printer in `lib/`, so the test carries a small one. Generate a
tree, print it, parse it, and compare.

- **Select**: columns, `alias:column`, `column::cast`, json paths
  (`col->a->>b`), and embeds `rel(…)` nested to depth 3 at most. Print to
  `select=…`, parse with `P.parse_request/1`, and compare `plan.select` to the
  generated tree. Generate the parser's node shapes directly, so that the
  comparison is plain equality. **Confirmed** shapes:

  ```elixir
  %{kind: :field, alias: nil | name, cast: nil | type, column: name,
    json_path: [{:arrow | :arrow_text, key}]}

  %{kind: :embed, alias: nil | name, target: name, hint: nil, join: nil,
    spread: false, empty: false, select: [node]}
  ```

  The star has three spellings, so leave it out of the first version or print
  each one deliberately: `select=*` and an absent or empty `select` give
  `[:star]`; `r(*)` gives `select: [%{kind: :star}]`; `r()` gives
  `select: [:star]` with `empty: true`. Whitespace around a field is trimmed,
  so the printer must not add any.
- **Order**: `col[.asc|.desc][.nullsfirst|.nullslast]`, comma-joined. Compare
  with `plan.order`. **Confirmed** node shape:
  `%{column: name, json_path: [], dir: :asc | :desc, nulls: :default | :first | :last}`.
  `a` and `a.asc` parse to the same node, so the printer may print either; the
  modifiers only parse in that order (`a.nullsfirst.desc` is an error).
- **Limit and offset**: non-negative integers round-trip through
  `limit=`/`offset=` (**confirmed**, with no upper bound: a 23-digit value
  comes back as that integer, and `05` as `5`). Outside that the two differ,
  so assert nothing symmetric: `limit=-1` is `{:error, :negative_limit}` but
  `offset=-1` is `{:ok, %{offset: nil}}`; `abc`, `1.5`, `+5` and a leading
  space are `:bad_limit` / `:bad_offset`; an empty value is `nil`. Each
  presence is recorded in `has_limit` / `has_offset`.

Start with the smallest tree (plain columns only), get it green, then add one
construct at a time. The printer is a second statement of the grammar, so a
failure may be the printer's fault; check that first.

Leave out of the first version: aggregates, spreads (`...rel`), hints
(`rel!hint`), `!inner`/`!left`, embedded filters/order/limit, and logic trees.
List whatever is left out in the test's `@moduledoc`.

### P6 — The nesting bound is exact

The plain boundary is already pinned, and not by this file: the "nesting is
limited" block of `test/bier/request_parsing_cost_test.exs` asserts that
`select=a(a(…b))` parses at `max_nesting/0` and is refused one deeper, that a
logic tree does the same, and which key the error names for `and`, `or`,
`not.and`, `not.or`, `tasks.or` and `tasks.not.and`. Do not repeat it. (A
property over `integer(1..40)` would also be the weaker test: in 100 runs it
misses 32 or 33 about one time in seven.)

What nothing pins is the rule itself, on input that is not a neat tower of
embeds. `deeper_than_max?/2` is one pass over the value: `(` adds one, `)`
subtracts one but never below zero, every other byte is ignored, and the
parameter is refused when a `(` is met with the count already at
`@max_nesting`. State that as a model in the test and check the parser
against it:

```elixir
defp model_too_deep?(value) do
  value
  |> String.graphemes()
  |> Enum.reduce_while(0, fn
    "(", depth -> if depth >= P.max_nesting(), do: {:halt, :deep}, else: {:cont, depth + 1}
    ")", depth -> {:cont, max(depth - 1, 0)}
    _other, depth -> {:cont, depth}
  end) == :deep
end

defp parens do
  [{6, constant("(")}, {2, constant(")")}, {2, constant("a")}, {1, constant(",")}, {1, constant("\"")}]
  |> frequency()
  |> list_of(max_length: 120)
  |> map(&Enum.join/1)
end

property "a select is refused for nesting exactly when the model says so" do
  check all value <- parens() do
    refused? =
      match?(
        {:error, {:nesting_too_deep, "select"}},
        P.parse_request("select=" <> URI.encode_www_form(value))
      )

    assert refused? == model_too_deep?(value)
  end
end
```

**Confirmed**: this holds at 5,000 runs for `select` and, with the key
changed, for `and`, `or`, `not.and`, `t.or` and `t.not.and`; about a fifth of
the generated values are refused, so both sides are exercised. It pins three
things the example tests do not: parentheses inside quotes count (33 of them
in a quoted column name are refused, 32 parse), a `)` at depth zero is not
credit, and siblings do not add up (`a(b),a(b),…` forty times parses). Add
the converse as its own property: for a plain filter key, no value is ever
refused for nesting.

Generate one nested parameter per request. With two that are both too deep,
the key the error names is whichever the parameter map yields first.

### P7 — Metamorphic properties

These compare two parses with each other and need no oracle.

- **Parameter order.** For a set of parameters with *distinct* keys, every
  permutation yields the same result (`decode_query/1` builds a map, so this
  is true by construction; it guards a rewrite). Repeated keys are
  order-sensitive by design; keep them out of this property.
- **Encoding.** Percent-encoding every byte of a value (`%XX` for each byte)
  yields the same result as the minimally encoded form, where "minimally
  encoded" means `URI.encode_www_form/1` (a raw `+` is a space). The same
  holds for the key.
- **Independence.** Adding an unrelated filter `zzz=eq.1` to a request that
  parses successfully changes `:filters` only. Compare
  `Map.delete(plan, :filters)` on both sides rather than listing keys: the
  plan also carries `embed_filters`, `embed_orders`, `embed_limits`,
  `embed_offsets`, `has_limit` and `has_offset`. Do not assert where in
  `:filters` the new filter lands. A request that does not parse returns the
  same error with the filter added.
- **Repeated keys.** What the first bullet leaves out has rules of its own,
  stated in the template above `first_value/1`: the first `select`,
  `columns` and `on_conflict` count, the last `limit` and `offset` count, and
  every occurrence of a filter or a logic tree applies. One property each:
  appending a second occurrence changes the plan exactly as the rule says.

**Confirmed**: the first three hold at 5,000 runs each, with parameters drawn
from `select`, `order`, `limit`, `offset`, `and`, `columns`, filters and
noise; the fourth holds at 2,000 runs for each of the rules named.

### P8 — Agreement with a reference model

`valid_identifier?/1` documents its own regular expression. Check the
generated parser against it:

```elixir
property "valid_identifier? agrees with its documented regex" do
  alphabet = Enum.concat([?a..?z, ?A..?Z, ?0..?9, [?_, ?\s, ?-, ?\n, ?., ?", ?é]])

  check all s <- one_of([string(alphabet, max_length: 12), string(:ascii, max_length: 12)]) do
    assert P.valid_identifier?(s) == Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_ -]*\z/, s)
  end
end
```

Note `\A…\z`, not `^…$`: `$` would accept a trailing newline.

The generator is the point. `ident/0` and `noise/0` cannot tell the two sides
apart where they could differ: of 20,000 strings from them, no valid
identifier contained a hyphen or an uppercase letter after the first
character, 11 contained a space, and none ended in a newline. **Confirmed**:
with the alphabet above the property holds at 20,000 runs.

## Phases and commits

| Phase | Content | Commit |
| --- | --- | --- |
| 0 | Dependency, formatter, empty test module | `test: add stream_data and the QueryParser property test module` |
| 1 | P1, P2, P4, P8 | `test: QueryParser totality, lossless splitters, opaque filter values, identifier model` |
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

## Leads to check against PostgREST

The pass that ran this plan met two results that look wrong and were **not**
compared with upstream. Neither is known to be a bug. Each is a case 3 above:
settle it against a conformance case or `QueryParams.hs` before anything in
`lib/` changes, and until then keep the input out of the generators with a
comment.

- **An empty pair.** A trailing, leading or doubled `&` makes the request
  fail: `select=a&`, `&id=eq.1` and `id=eq.1&&select=a` are all
  `{:error, :unprocessable_filter}`, because the empty pair becomes a filter
  on the key `""`. A bare key (`id=eq.1&foo`) fails the same way. `raw_qs/0`
  produces these constantly; that is fine for P1, which only asks for no
  raise, but a property that compares plans must not treat them as no-ops.
- **An escaped quote before a comma.** `select="a\",b"` is a parse error,
  while `select="a,b"` and `select="a\"b"` parse to the columns `a,b` and
  `a"b`. `split_top_commas/1` toggles on the `"` of `\"` and splits inside
  the quoted name; `peel_quoted/2` and `split_key/1` honour the escape.

## Keeping the suite fast and reproducible

- StreamData takes its seed from ExUnit's; a failure prints the seed, and
  `mix test --seed N` reproduces it.
- Default is 100 runs per property. Raise the cheap string properties (P1, P2,
  P8) to a few hundred with `max_runs:`; keep the whole file under about two
  seconds. There is room: one `parse_request/1` on generated noise takes about
  ten microseconds, and the six sample properties at 3,000 runs each finished
  in under a tenth of a second.
- Do not add a time-based or environment-based run count. CI and local runs
  must check the same thing.

## Done when

- `test/bier/query_parser_property_test.exs` holds P1–P8, each with a comment
  or doc line stating the invariant in words.
- `mix precommit` is green; the conformance count is unchanged (855 active
  cases pass). `mix format --check-formatted` also passes in `:dev`, which is
  where CI runs it and `mix precommit` does not.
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
  and `Bier.JWT.RoleClaim` against a simple reference evaluator.
- Lean, TLA+, Quint or any other formal-methods tooling.
- Any change to parser behaviour beyond turning a raise into an error tuple.
