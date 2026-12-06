# Auth, Boot and CORS Follow-ups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the JWT-key, secrets-in-reports, standalone-server and CORS follow-ups of the #194 review: misread key documents become boot errors, secrets stay out of child specs and `inspect/1`, and the standalone server resolves its connection the way libpq does. One more change is **blocked on Decision 17 of the [index](2026-12-01-open-bugs-index.md)** and happens only if it is answered (a): a bare `OPTIONS` is no longer treated as a CORS request, and the application's `OPTIONS` answer carries `Access-Control-Allow-Origin: *` (Task 7).

**Architecture:** Two new boot-only validators join `Bier.Config.new/2` beside the PEM and `oct` rules, backed by two small predicates on `Bier.JWT.Keys`, whose `jwk_entry/1` also stops building a key from a JWK that lacks a member. `Bier.child_spec/1` takes over the closure `Bier.Application` already uses for the standalone child. `Bier.CLI.Config.connection_opts/2` stays the single place both standalone connections are resolved, and gains `PGSSLMODE`, the application-env database and an explicit last resort. Only under answer (a) of Decision 17: `Bier.Plugs.Cors.apply_cors/3` stops adding actual-request headers to an `OPTIONS`, and `respond_info/2` in `Bier.Plugs.ActionController` adds the `*`.

**Tech Stack:** Elixir 1.20 / OTP 29, NimbleOptions, `:jose`, Postgrex / db_connection, Plug / Bandit, ExUnit (+ Req).

**Spec:** GitHub issues in `milmazz/bier`, read with `gh issue view <n>`:
- #195, all of it.
- #193, sections "CORS" and "Standalone server" only.
- #199, three items only: choosing a key by `kid`; `test/bier/cors_preflight_test.exs:117`; `test/bier/child_spec_secrets_test.exs`.

Not in this plan: the two product decisions on #182 (HS384/HS512 under a text secret; a key without a `kid` for a token that names one) and the four questions on #184. Current behavior stands and Task 3 pins it.

**Branch:** `fix/auth-boot-followups`. Line numbers in the tasks are as of `main` at `c7df69d`.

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
- Commits are conventional (`fix(jwt): …`, `test: …`, `docs: …`), one per task, and signed (the SSH signing key must be loaded in the agent).
- One branch and one pull request per plan.

## Review Focus

Inputs the issues imply but do not spell out. Each is pinned by a test in the task named.

1. **A key document that fails to parse for a reason other than a byte-order mark or a bare array** (a file cut short, a trailing comma): a boot error like the other two, not an HMAC secret. Task 1.
2. **A text secret that starts with `{` or `[`, or that contains `"kty"` further in** (a generated password): still boots and still verifies HS256. Task 1.
3. **`sslmode=disable` in `db-uri` with `PGSSLMODE=require` in the environment**, in both the URI and the keyword/value form: the URI wins and the connection stays plain. Task 8.
4. **The spec `Bier.child_spec/1` returns, printed by Erlang's `~p`** (SASL reports with the default Erlang formatter), not only by `inspect/1`: no secret. Task 4. This is about that one spec, the one a host's supervisor holds. Outside it, and not changed by this plan: the children inside an instance take `%Bier.Config{}` as their start argument and the pool's spec holds a `%DBConnection.SensitiveData{}`, both of which hide their fields through the `Inspect` protocol only, so `~p` prints them in full; and the `LISTEN` and replication connections are started with the options of `Bier.postgrex_opts/1` (`lib/bier/schema_cache_listener.ex:96`, `lib/bier/events/listener.ex:71`, `lib/bier/wal/consumer.ex:55`), outside any child spec.
5. **A bare `OPTIONS` with an `Origin` on an instance with no allow-list**: no `Access-Control-Expose-Headers` from the CORS layer either, and the only `Access-Control-Allow-Origin` is the application's own `*`. Task 7, under answer (a) of Decision 17 only.

## Before you start

- Branch `fix/auth-boot-followups` from `main`. The plan was written against `main` at `c7df69d`, and every line number in it is as of that commit. Dependencies were read at the locked versions (`deps/jose` 1.11.13, `deps/db_connection` 2.10.3, `deps/postgrex` 0.23.0).
- `ssh-add -l` must list the signing key before the first commit: every commit is signed.
- `git submodule update --init` has run, so `spec/` holds the conformance cases.
- A PostgreSQL is reachable, with `wal_level=logical` for the full suite. Every `mix test …` command reloads the fixture database first (the `mix test` alias), so run one at a time. The suite finds the server through the `PG*` variables `Bier.ConformanceServer.base_opts/0` reads (`PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`): `PGHOST=… PGPORT=… PGUSER=… PGPASSWORD=… mix test <path>`.
- Run `mix format` before every commit; each commit step starts with it. Several snippets below are wider than the formatter's line limit once they sit inside a module, and `format --check-formatted` is a gate of `mix precommit`: left to the end, it fails after the per-task commits are made.
- **What a task's brief must carry.** A task is executed from its own text, the Global Constraints and this section. Where it leans on another section of this plan, the line "Brief" under its heading names it: hand those sections to the executor too.
- **Task 7 is blocked on Decision 17 of the index.** Its first step (a test rename, #199) runs whatever the answer and has its own commit. The rest runs only under answer (a). The task's opening paragraph says which steps run in each of the three states.
- Shared files: `CHANGELOG.md` (`## Unreleased`) is edited by every plan; expect small conflicts there. `docs/guides/configuration.md` is edited by this plan only. No `lib/` file is shared with the other four plans, **unless Decision 17 is answered (a)**: Task 7 then edits `respond_info/2` in `lib/bier/plugs/action_controller.ex`, a file the reads-and-writes plan also edits (`handle_get/4`). The two hunks are far apart, so the conflict, if any, is mechanical.
- What was run while this plan was reviewed, and nothing else: read-only probes of `:jose` through its compiled beams (`elixir -pa _build/test/lib/jose/ebin`), listed in "What was checked upstream" and in Task 2. No test of this plan has been run; every "expected" result of a `mix test` step is a prediction.

## What was checked upstream

- `Config.hs` `parseSecret` (v16.6, L594-L605): a text that decodes as neither `JwkSet` nor `Jwk` is an HS256 key; only that text form is held to 32 bytes. Tasks 1 and 2 are therefore Bier-only and boot-only, like `validate_jwt_secret_not_pem/1`.
- jose-jwt `Jose/Jwk.hs` (0.10.0, 0.11.0; PostgREST allows `>= 0.9.6 && < 0.12`): `JwkData` has no `key_ops` member and `canDecodeJws` reads only `use`, `kid` and `alg`. Upstream ignores `key_ops`.
- wai-cors `Network.Wai.Middleware.Cors.cors` (0.2.7; PostgREST allows `>= 0.2.5 && < 0.3`) with PostgREST's `corsIgnoreFailures = True` (`Cors.hs`): on `OPTIONS`, a missing `Access-Control-Request-Method` makes `preflightHeaders` fail, and the failure is `runApp`, with no header added.
- `Response.hs` `respondInfo` (v16.6, L236-L239): the application's own `OPTIONS` answer carries `Access-Control-Allow-Origin: *`, on every 200 answer, whether or not the request has an `Origin`. Bier's does not (`respond_info/2`, `lib/bier/plugs/action_controller.ex:443-448`, sets `allow` and `content-length` only, and nothing else in `lib/` writes an `access-control-*` header outside `Bier.Plugs.Cors`). Whether Bier adds it is Decision 17 of the index. Task 7 is blocked on it: under answer (a) the task adds the `*` and asserts it, under answer (b) neither the plug nor the application changes.
- No conformance case sends an `OPTIONS` with an `Origin` and no `Access-Control-Request-Method` (the three `OPTIONS` cases with an `Origin`, 1702, 1703 and 1742, are preflights), and no `OPTIONS` case lists `Access-Control-Allow-Origin` under `headers_absent`. The suite is indifferent to both halves of Task 7.
- db_connection: `DBConnection.SensitiveData` exists from 2.10.0 (options crossing from pool to connection), but `DBConnection.child_spec/2` wraps the options only from 2.10.3 (at the `v2.10.0` and `v2.10.2` tags it is `pool.child_spec({conn_mod, opts})`). `postgrex` 0.20 and 0.21 require `db_connection ~> 2.1`, 0.22 and later `~> 2.9`, so raising Bier's bound forces no Postgrex upgrade.
- `:jose` 1.11.13, the locked version (`deps/jose/src/jwk/jose_jwk_kty_ec.erl:73-74` and `:408-409`, `jose_jwk_kty_rsa.erl:541-542`): `JOSE.JWK.from_map/1` does **not** raise for an `EC` or `RSA` JWK that lacks a member. It returns a key whose point or modulus is undefined, so the `rescue` in `Bier.JWT.Keys.jwk_entry/1` never fires for one and `build/1` lists it as a key; it verifies nothing only because `Bier.JWT.verifies?/3` rescues later. Probed with the compiled beams (run, read-only): `from_map/1` builds a key from `%{"kty" => "EC", "crv" => "P-256"}`, `%{"kty" => "EC"}`, an EC key without `y`, without `crv` or with an unknown `crv`, and from `%{"kty" => "RSA", "e" => "AQAB"}`, `%{"kty" => "RSA"}` and an RSA key without `e`; `JOSE.JWK.thumbprint/1` raises on every one of them (`FunctionClauseError` for the EC ones, `ArithmeticError` for the RSA ones). `from_map/1` itself raises for an `oct` key without `k`, an `OKP` key without `x` or `crv`, and an RSA `n` that is not base64url. Task 2 uses the thumbprint.

---

### Task 1: A JWK document that does not parse is a boot error

**Brief:** "What was checked upstream", the `parseSecret` bullet.

**Files:**
- Modify: `lib/bier/jwt/keys.ex` (moduledoc L12-L23; new function beside `jwks/1`, L103-L110)
- Modify: `lib/bier/config.ex:181-206` (`new/2`), new validator after `validate_jwt_secret_oct_keys/1` (L309-L320)
- Modify: `docs/guides/configuration.md` (JWT section L433-L458; Validators L734-L768), `CHANGELOG.md`
- Test: `test/bier/jwt_keys_test.exs`

**Interfaces:**
- Produces: `Bier.JWT.Keys.jwk_document?(binary()) :: boolean()`: true when `build/1` reads the secret as a JWK or a JWK Set (`jwks/1` is not `nil`). Task 2 uses it.
- Produces: `Bier.Config.validate_jwt_secret_jwk_document(String.t() | nil) :: :ok | {:error, String.t()}`.

**The rule.** Refused: a secret that `Keys.jwk_document?/1` says is text, whose first byte after an optional UTF-8 byte-order mark (`EF BB BF`) and ASCII whitespace is `{` or `[`, and which contains `"kty"` or `"keys"` (the double quotes included). Still accepted: a text that only starts with a bracket, a text that mentions a member name without starting with a bracket, and a JSON object with neither member. PostgREST accepts all of these as text and a generated password can start with a bracket; it takes both signs together to say "this was meant to be a key document". The match is on bytes (no `u` regex flag): after `jwt_secret_is_base64` the secret need not be UTF-8.

- [ ] **Step 1: Write the failing tests** in a new `describe "a JWK document that does not parse is refused at boot"`

```elixir
@bom "\uFEFF"

test "a JWK Set behind a byte-order mark" do
  secret = @bom <> jwk_set([public(ec_key())])

  assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
  assert message =~ "cannot be read as one"
  assert message =~ "byte-order mark"
end

test "a bare JSON array of JWKs" do
  secret = json([public(ec_key()), public(ec_key())])

  assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
  assert message =~ ~s({"keys": [...]})
end

test "a document cut short, with a trailing comma, or a JWK behind a mark and whitespace" do
  set = jwk_set([public(ec_key())])

  for secret <- [
        binary_part(set, 0, byte_size(set) - 2),
        String.replace_suffix(set, "]}", ",]}"),
        @bom <> "\n " <> json(public(ec_key()))
      ] do
    assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
    assert message =~ "cannot be read as one"
  end
end

test "under jwt_secret_is_base64, on the decoded document" do
  secret = Base.encode64(@bom <> jwk_set([public(ec_key())]))

  assert {:error, message} =
           Bier.Config.new([jwt_secret: secret, jwt_secret_is_base64: true], Bier.schema())

  assert message =~ "cannot be read as one"
end

test "a text secret that starts with a bracket, or mentions a member name, still boots" do
  for secret <- [
        "{" <> String.duplicate("p", 40) <> "}",
        "[" <> String.duplicate("p", 40),
        ~s(a passphrase that says "kty" and "keys" somewhere past its start),
        json(%{"note" => "an object with neither member is text", "pad" => "pppppppp"})
      ] do
    assert {:ok, conf} = Bier.Config.new([jwt_secret: secret], Bier.schema())
    token = sign(JOSE.JWK.from_oct(secret), "HS256")
    assert {:ok, _claims, _json} = JWT.decode_and_verify(token, conf.jwt_keys)
  end
end

test "a JWK Set with leading whitespace is still a JWK Set" do
  signing = ec_key()
  secret = "\n  " <> jwk_set([public(signing)])

  assert {:ok, conf} = Bier.Config.new([jwt_secret: secret], Bier.schema())
  assert {:ok, _claims, _json} = JWT.decode_and_verify(sign(signing, "ES256"), conf.jwt_keys)
end
```

- [ ] **Step 2: Run them and watch the first four fail**

Run: `mix test test/bier/jwt_keys_test.exs`
Expected: the four refusal tests FAIL with a `{:ok, %Bier.Config{}}` that does not match `{:error, message}`; the last two PASS already and must keep passing.

- [ ] **Step 3: Add `Bier.JWT.Keys.jwk_document?/1`** in `lib/bier/jwt/keys.ex`, as `jwks(secret) != nil`, with a `@doc` and `@spec`.

- [ ] **Step 4: Add `Bier.Config.validate_jwt_secret_jwk_document/1`** in `lib/bier/config.ex`

`nil` is `:ok`. The error text is exactly:

```
The JWT secret looks like a JWK or a JWK Set but cannot be read as one, so it would be used as a shared HMAC secret. Configure one JSON object: a JWK (with "kty") or a JWK Set ({"keys": [...]}). Remove a leading byte-order mark, and wrap a bare array of keys in {"keys": [...]}.
```

Its `@doc` follows `validate_jwt_secret_not_pem/1`'s: what it refuses and why, what it still accepts, "Bier-only and boot-only: PostgREST's `parseSecret` reads such a text as an HMAC secret, so the CLI parse layer (`--dump-config`) does not run it."

- [ ] **Step 5: Wire it into `Bier.Config.new/2`** after the second `validate_jwt_secret_not_pem/1` (L201) and before `validate_jwt_secret_oct_keys/1` (L202), so it sees the secret as it will be used.

- [ ] **Step 6: Run the tests**

Run: `mix test test/bier/jwt_keys_test.exs test/bier/review/jwt_keys_adversary_test.exs test/bier/config_test.exs`
Expected: PASS.

- [ ] **Step 7: Document it**

- `lib/bier/jwt/keys.ex` moduledoc: after the "never an HMAC secret" paragraph, one paragraph saying a text that looks like a key document but is neither form is refused by `Bier.Config` at boot, while `build/1` given such a text directly still reads it as an HMAC key.
- `docs/guides/configuration.md`: a paragraph after the PEM one (L453-L458); a `jwt_secret` row in the Validators table quoting the message's first sentence; add the rule to both lists of Bier-only rules (L735-L739, L760-L765). The paragraph ends with one sentence on what the rule does not see, since it looks only at a text that starts with `{` or `[`: "A key document wrapped in quotes, encoded as UTF-16, or given as base64 without `jwt_secret_is_base64` is not recognized and is still read as an HMAC secret."
- `CHANGELOG.md`: an "Upgrading from 0.4" bullet ("**A `jwt_secret` that looks like a JWK or JWK Set but is not one is a boot error**: behind a byte-order mark, a bare array of keys, or JSON that does not parse. It was used as an HMAC secret, text and all.") and a `### Fixed` entry citing #195.

- [ ] **Step 8: Commit**

```bash
mix format
git add lib/bier/jwt/keys.ex lib/bier/config.ex test/bier/jwt_keys_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(jwt): refuse a JWK document that does not parse instead of using it as an HMAC secret"
```

---

### Task 2: A JWK or JWK Set with no usable key is a boot error

**Decision: an error, not a warning.** With a secret configured and no key built, every token is a 401; no working deployment authenticates in that state. A warning scrolls past at boot, and the two neighboring rules (PEM, short `oct` key) are errors for the same class of mistake. A set with at least one usable key keeps booting, so "an entry that is not a usable JWK is skipped, not fatal" (`test/bier/jwt_keys_test.exs:54`) stands. `Keys.build/1` still never fails: the rule lives in `Bier.Config`.

**Brief:** "What was checked upstream", the `:jose` bullet.

**"No key was built" needs `jwk_entry/1` to change first.** `Keys.jwk_entry/1` (`lib/bier/jwt/keys.ex:124-138`) relies on `JOSE.JWK.from_map/1` raising for a key it cannot read. For an `EC` or `RSA` JWK that lacks a member it does not raise: it returns a key with an undefined point or modulus, `build/1` lists it, and "no key was built" is then false for exactly the documents this task is about (`{"kty": "EC", "crv": "P-256"}`, an RSA key whose `n` was left out). So `jwk_entry/1` gains a check that the key is whole, a `JOSE.JWK.thumbprint/1` round trip inside its existing `rescue`. Chosen over a list of required members per `kty` because `:jose` already knows which members each type needs, the curves included.

Probes that were run for this choice, read-only, with the `:jose` 1.11.13 beams (`elixir -pa _build/test/lib/jose/ebin`); the `jwk_entry/1` of Step 4 was probed as a copy of `Bier.JWT.Keys` using the standard library's `JSON`, not through `Bier.Config`:

- Still a key, the thumbprint succeeds: a public and a private key of `EC` (P-256; public P-384 and P-521 too), of `RSA` (2048) and of `OKP` (`Ed25519`; public `Ed448` too); an `oct` key; an EC key carrying `kid`, `use`, `alg` and `key_ops`; the conformance suite's RSA key (`test/support/conformance_server.ex:181`), alone and in a set.
- `{"kty": "oct", "k": ""}` is still a key (the thumbprint succeeds and `oct_jwk_sizes/1` still returns `[0]`), so "an empty key is refused at boot" keeps its `oct` message.
- No longer a key, the thumbprint raises: `{"kty": "EC", "crv": "P-256"}`, `{"kty": "EC"}`, an EC key without `y`, without `crv` or with an unknown `crv`; `{"kty": "RSA", "e": "AQAB"}`, `{"kty": "RSA"}` and an RSA key without `e`.
- Every secret of Step 1's three refusal tests is then a key document with no entry, and the set of "one usable key beside unusable ones" has exactly one.

**What this cannot see.** A key whose members are all present and well-formed but wrong (one character of an RSA `n` changed to another base64url character) is a usable key that verifies nothing. No check short of a token can tell it from the right key; such a document still boots. The guide says so (Step 8).

**Files:**
- Modify: `lib/bier/jwt/keys.ex` (`jwk_entry/1` and the comment above it, L124-L138; new function; moduledoc L14-L16; `build/1` doc L67-L71)
- Modify: `lib/bier/config.ex:181-206`, new validator
- Modify: `docs/guides/configuration.md` (L444-L446, Validators), `CHANGELOG.md`
- Test: `test/bier/jwt_keys_test.exs`

**Interfaces:**
- Consumes: `Bier.JWT.Keys.jwk_document?/1` (Task 1), `Bier.JWT.Keys.build/1`.
- Changes: `Bier.JWT.Keys.build/1` and `oct_jwk_sizes/1` no longer count a JWK that `:jose` reads but cannot use (an `EC` or `RSA` key lacking a member). Such a key verified nothing before; now it is not listed.
- Produces: `Bier.JWT.Keys.empty?(Bier.JWT.Keys.t()) :: boolean()`: true when no key was built.
- Produces: `Bier.Config.validate_jwt_secret_usable_key(String.t() | nil) :: :ok | {:error, String.t()}`.

- [ ] **Step 1: Write the failing tests** in a new `describe "a JWK or JWK Set with no usable key is refused at boot"`

```elixir
@padding %{"comment" => "padding past the 32-byte minimum"}

test "a single JWK of an unknown type, or missing a member" do
  for jwk <- [
        %{"kty" => "nope"},
        %{"kty" => "EC", "crv" => "P-256"},
        %{"kty" => "RSA", "e" => "AQAB"}
      ] do
    secret = json(Map.merge(jwk, @padding))

    assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
    assert message =~ "no usable signing key"
  end
end

test "a set of encryption keys only, of unusable entries only, or of nothing" do
  for keys <- [[public(ec_key(), %{"use" => "enc"})], ["not a key", %{"kty" => "nope"}], []] do
    secret = json(Map.put(@padding, "keys", keys))

    assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
    assert message =~ "no usable signing key"
  end
end

test "a keys member that is not a list" do
  secret = json(%{"keys" => public(ec_key())})

  assert {:error, message} = Bier.Config.new([jwt_secret: secret], Bier.schema())
  assert message =~ "no usable signing key"
end

test "one usable key beside unusable ones still boots, and verifies" do
  signing = ec_key()

  secret =
    jwk_set(["not a key", %{"kty" => "nope"}, public(ec_key(), %{"use" => "enc"}), public(signing)])

  assert {:ok, conf} = Bier.Config.new([jwt_secret: secret], Bier.schema())
  assert {:ok, _claims, _json} = JWT.decode_and_verify(sign(signing, "ES256"), conf.jwt_keys)
end

test "a text secret is not judged by this rule" do
  assert {:ok, _conf} = Bier.Config.new([jwt_secret: String.duplicate("s", 32)], Bier.schema())
end

# Guards Step 4: checking that a key is whole must not drop one that is.
test "a usable key of every type is still built, public or private" do
  for {key, alg} <- [
        {ec_key(), "ES256"},
        {rsa_key(), "RS256"},
        {JOSE.JWK.generate_key({:okp, :Ed25519}), "EdDSA"}
      ],
      map <- [public(key), elem(JOSE.JWK.to_map(key), 1)] do
    assert [_key] = JWT.Keys.for_alg(JWT.Keys.build(json(map)), alg)
  end
end
```

- [ ] **Step 2: Run them and watch the first three fail**

Run: `mix test test/bier/jwt_keys_test.exs`
Expected: the three refusal tests FAIL on `{:ok, %Bier.Config{}}`; the other three PASS.

- [ ] **Step 3: Add `Bier.JWT.Keys.empty?/1`** in `lib/bier/jwt/keys.ex` (`entries == []`), with `@doc` and `@spec`.

- [ ] **Step 4: Make `jwk_entry/1` skip a key that is not whole.** In `lib/bier/jwt/keys.ex`, replace the comment at L124-L126 and the middle clause (L129-L136); the `"use" => "enc"` clause above it and the catch-all below it stay.

```elixir
  # A JWK that is not a usable key yields no entry. `:jose` raises for some of
  # them (an `oct` key without `k`, an `OKP` key without `x`, a member that is
  # not base64url). For an `EC` or `RSA` key that lacks a member it does not:
  # `JOSE.JWK.from_map/1` returns a key with an undefined point or modulus,
  # which would be listed and then fail every verification. Taking the key's
  # thumbprint needs every member the type requires, so it raises for those
  # too, and such a key is skipped here rather than counted as one.
  defp jwk_entry(%{"use" => "enc"}), do: []

  defp jwk_entry(%{"kty" => kty} = jwk) do
    case @algs_by_kty do
      %{^kty => algs} ->
        key = JOSE.JWK.from_map(jwk)
        _thumbprint = JOSE.JWK.thumbprint(key)
        [{key, own_algs(jwk, algs), key_id(jwk)}]

      _unknown_kty ->
        []
    end
  rescue
    _error -> []
  end
```

`build/1` runs when the configuration is validated; it also runs on a `Bier.JWT.verify/3` call given the secret's text, where the thumbprint adds one SHA-256 per key.

- [ ] **Step 5: Add `Bier.Config.validate_jwt_secret_usable_key/1`** in `lib/bier/config.ex`, after `validate_jwt_secret_oct_keys/1`

`{:error, …}` when `Keys.jwk_document?(secret)` and `Keys.empty?(Keys.build(secret))`; `:ok` otherwise, `nil` included. The error text is exactly:

```
The JWT secret is a JWK or a JWK Set with no usable signing key, so every token would be rejected. A key is skipped when its "kty" is unknown, when a member it needs is missing or malformed, or when it is marked "use": "enc".
```

```elixir
  @spec validate_jwt_secret_usable_key(String.t() | nil) :: :ok | {:error, String.t()}
  def validate_jwt_secret_usable_key(nil), do: :ok

  def validate_jwt_secret_usable_key(secret) when is_binary(secret) do
    if Keys.jwk_document?(secret) and Keys.empty?(Keys.build(secret)) do
      {:error,
       ~s|The JWT secret is a JWK or a JWK Set with no usable signing key, so every token would be | <>
         ~s|rejected. A key is skipped when its "kty" is unknown, when a member it needs is missing or | <>
         ~s|malformed, or when it is marked "use": "enc".|}
    else
      :ok
    end
  end
```

Its `@doc` follows `validate_jwt_secret_oct_keys/1`'s: what it refuses, that it takes the secret as it will be used, that a text secret is not judged here, and "Bier-only and boot-only: PostgREST has no such check, so the CLI parse layer (`--dump-config`) does not run it."

- [ ] **Step 6: Wire it into `Bier.Config.new/2` after `validate_jwt_secret_oct_keys/1`** (L202), as the last of the secret's rules. The order changes no result: the `oct` rule fails only for a key that was built, and a built key makes this rule pass, so the two never both fail. In particular `{"kty": "oct", "k": ""}` is a key `:jose` builds (probed: see above), so "an empty key is refused at boot" (`test/bier/jwt_keys_test.exs:118`) keeps the `oct` message wherever this rule sits.

- [ ] **Step 7: Run the tests**

Run: `mix test test/bier/jwt_keys_test.exs test/bier/review/jwt_keys_adversary_test.exs test/bier/review/jwt_keys_request_path_test.exs test/bier/jwt_test.exs`
Expected: PASS, including "an empty set verifies nothing, and its text is never an HMAC secret" (it calls `JWT.verify/3` with the text, which never reaches `Bier.Config`) and "an entry that is not a usable JWK is skipped, not fatal" (its `{"kty": "EC", "crv": "P-256"}` entry is now skipped when the keys are built instead of failing at verification). If a refusal test still fails for one element, print `Bier.JWT.Keys.build(secret)` for it: the prediction that the thumbprint raises for that shape is from the probes above, not from a run of this suite.

- [ ] **Step 8: Document it**

- `lib/bier/jwt/keys.ex`: in the moduledoc's JWK Set bullet and in `build/1`'s doc, say `Bier.Config` refuses at boot a document that yields no key; `build/1` itself still returns keys that verify nothing.
- `docs/guides/configuration.md` L444-L446: replace "a set with no usable key verifies nothing" with the boot error, and add: "A key whose members are all present but wrong (a mistyped modulus that is still valid base64url) cannot be told from the right key: it boots and verifies nothing." Add the Validators row and extend both Bier-only lists.
- `CHANGELOG.md`: "Upgrading from 0.4" bullet ("**A JWK or JWK Set in `jwt_secret` with no usable key is a boot error.** It booted, and every token was a 401.") and a `### Fixed` entry citing #195.

- [ ] **Step 9: Commit**

```bash
mix format
git add lib/bier/jwt/keys.ex lib/bier/config.ex test/bier/jwt_keys_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(jwt): refuse at boot a JWK or JWK Set that holds no usable key"
```

---

### Task 3: Pin `kid` selection and the ignored `key_ops`

Tests and documentation only. `Keys.for_alg/3` (`lib/bier/jwt/keys.ex:117-122`) is unchanged: both open questions on #182 stay open, and these tests pin today's answer to each.

**Brief:** "What was checked upstream", the jose-jwt bullet.

**Files:**
- Modify: `lib/bier/jwt/keys.ex` (moduledoc L35-L44)
- Test: `test/bier/jwt_keys_test.exs`

**Interfaces:** none.

- [ ] **Step 1: Add a signing helper** next to `sign/2` in `test/bier/jwt_keys_test.exs`: `sign(jwk, alg, kid)`, identical but with the header `%{"alg" => alg, "kid" => kid}`.

- [ ] **Step 2: Write the tests** in a new `describe "a token's kid chooses among the keys"`

```elixir
test "the key the kid names is the one tried" do
  a = ec_key()
  b = ec_key()
  secret = jwk_set([public(a, %{"kid" => "a"}), public(b, %{"kid" => "b"})])

  assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(sign(a, "ES256", "a"), secret, nil)
  assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(sign(b, "ES256", "b"), secret, nil)
  # Signed by b but named for a: only a is tried, and a did not sign it.
  assert {:error, :jwt_invalid} = JWT.verify(sign(b, "ES256", "a"), secret, nil)
end

test "a token with no kid is tried against every key" do
  b = ec_key()
  secret = jwk_set([public(ec_key(), %{"kid" => "a"}), public(b, %{"kid" => "b"})])

  assert {:ok, _} = JWT.verify(sign(b, "ES256"), secret, nil)
end

# The divergence from jose-jwt recorded on #182: `keyIdCompatible` refuses a
# token that names a kid against a key that names none.
test "a key without a kid is still tried for a token that names one" do
  b = ec_key()
  secret = jwk_set([public(ec_key(), %{"kid" => "a"}), public(b)])

  assert {:ok, _} = JWT.verify(sign(b, "ES256", "rotated-2026"), secret, nil)
end

test "so a token that carries a kid verifies under a text secret" do
  secret = "reallyreallyreallyreallyverysafe"
  token = sign(JOSE.JWK.from_oct(secret), "HS256", "any-kid")

  assert {:ok, %{role: "postgrest_test_author"}} = JWT.verify(token, secret, nil)
end
```

and, in `describe "each key carries the algorithms of its own type"`:

```elixir
# jose-jwt's JwkData has no key_ops member and canDecodeJws reads only use,
# kid and alg, so PostgREST does not consult it. Neither does Bier (#195).
test "key_ops is not consulted" do
  signing = ec_key()
  secret = json(public(signing, %{"key_ops" => ["encrypt"]}))

  assert {:ok, _} = JWT.verify(sign(signing, "ES256"), secret, nil)
end
```

- [ ] **Step 3: Run them**

Run: `mix test test/bier/jwt_keys_test.exs`
Expected: PASS (they pin existing behavior).

- [ ] **Step 4: Show each `kid` test can fail**, then restore the file

In `Keys.for_alg/3`, replace the `kid` condition with `true`: "the key the kid names is the one tried" must FAIL on its third assertion. Replace it with `kid == nil or kid == key_id`: "a key without a kid is still tried for a token that names one" and "so a token that carries a kid verifies under a text secret" must FAIL, while "a token with no kid is tried against every key" still passes (its token names no `kid`, so the first half of the condition admits every key). Run `git checkout lib/bier/jwt/keys.ex` and confirm `git status` shows no change to it.

- [ ] **Step 5: Add the decision to the `Bier.JWT.Keys` moduledoc**, after the `kid` bullet: `"key_ops"` is not read, as in jose-jwt, whose `canDecodeJws` consults `use`, `alg` and `kid` only; a key that must not verify tokens is marked `"use": "enc"`.

- [ ] **Step 6: Commit**

```bash
mix format
git add test/bier/jwt_keys_test.exs lib/bier/jwt/keys.ex
git commit -m "test(jwt): pin how a kid chooses a key, and that key_ops is ignored as upstream"
```

---

### Task 4: `Bier.child_spec/1` keeps the options out of the spec

`Bier.start_link/1` validates the keyword options and hands the supervisor a `%Bier.Config{}`, whose `Inspect` hides the secrets; the only plain copy is the `[opts]` in the child spec's `start`. `Bier.Application.standalone_child/1` (L46-L48) already replaces it with a closure. Moving that closure into `child_spec/1` covers every host and lets the standalone path reuse it. A closure rather than a struct with a redacted `Inspect`: a fun is opaque to Erlang's `~p` as well. The fun is defined in `Bier`, the same hot-upgrade trade-off #194 accepted for `Bier.Application`.

That guarantee is about this one spec, the one a host's supervisor holds and reports on. It does not reach inside the instance, and this task does not try to: the instance's own children take the `%Bier.Config{}` as their start argument and the pool's spec holds a `%DBConnection.SensitiveData{}` (Task 5), and both hide their fields through `Inspect` only, so a report formatted with `~p` prints them in full. The `LISTEN` and replication connections are started with the password and `ssl` options of `Bier.postgrex_opts/1`, outside any child spec; what Postgrex keeps of them in those processes' state was not read. All of that predates this plan and is outside #195.

**Brief:** "Review Focus", item 4.

**Files:**
- Modify: `lib/bier.ex:684-689` (`child_spec/1`), new `start_sealed/1`
- Modify: `lib/bier/application.ex:27-51` (drop `standalone_child/1` and `start_standalone/1`)
- Modify: `CHANGELOG.md`
- Test: `test/bier/child_spec_secrets_test.exs`

**Interfaces:**
- Produces: `Bier.child_spec(Keyword.t()) :: Supervisor.child_spec()` returning `%{id: name, type: :supervisor, start: {Bier, :start_sealed, [fun]}}` where `fun.()` is the options given.
- Produces: `Bier.start_sealed((-> Keyword.t())) :: Supervisor.on_start()`, `@doc false`, which calls `start_link(fun.())`. `Bier.start_link/1` is unchanged.

- [ ] **Step 1: Write the failing tests** in a new `describe "an embedded instance"`

```elixir
@opts [
  name: :child_spec_secrets_embedded,
  password: @password,
  jwt_secret: @jwt_secret,
  app_settings: %{"api_key" => "s3cr3t-app-setting"}
]

test "the spec a host's supervisor holds prints no password, JWT secret or app setting" do
  spec = Supervisor.child_spec({Bier, @opts}, [])
  erlang = ~c"~p" |> :io_lib.format([spec]) |> IO.iodata_to_binary()

  for printed <- [printed(spec), erlang] do
    refute printed =~ @password
    refute printed =~ @jwt_secret
    refute printed =~ "s3cr3t-app-setting"
  end

  assert %{id: :child_spec_secrets_embedded, type: :supervisor} = spec
end

test "and an instance started through it gets every option" do
  name = :"child_spec_secrets_#{System.unique_integer([:positive])}"

  start_supervised!(
    {Bier,
     Keyword.merge(Bier.ConformanceServer.base_opts(),
       name: name,
       router: [port: TestPorts.free_port(), scheme: :http],
       pool_size: 2,
       jwt_secret: @jwt_secret
     )}
  )

  assert Bier.Registry.config(name).jwt_secret == @jwt_secret
end
```

- [ ] **Step 2: Run them and watch the first fail**

Run: `mix test test/bier/child_spec_secrets_test.exs`
Expected: the first test FAILS on `refute printed =~ @password` (the spec's `start` holds the options); the second PASSES.

- [ ] **Step 3: Change `Bier.child_spec/1` and add `Bier.start_sealed/1`** in `lib/bier.ex`. Keep `super/1` for the rest of the spec and the `id` override; move the comment from `lib/bier/application.ex:41-45` here.

- [ ] **Step 4: Make `Bier.Application.standalone_children/1` return `[Bier.child_spec(opts)]`** and delete `standalone_child/1` and `start_standalone/1`.

- [ ] **Step 5: Run the tests**

Run: `mix test test/bier/child_spec_secrets_test.exs test/bier/application_test.exs test/bier/listener_start_test.exs`
Expected: PASS. "and still starts the instance with exactly the validated options" keeps passing as written: it asserts a one-argument exported function and a zero-arity fun that returns the options, not the module that owns them.

- [ ] **Step 6: Changelog.** `### Fixed`: "`Bier.child_spec/1` no longer carries the options in the clear: `{Bier, password: …, jwt_secret: …}` in a host's supervision tree printed both in that supervisor's reports (#195)." "Upgrading from 0.4": "`Bier.child_spec/1`'s `start` is `{Bier, :start_sealed, [fun]}`; code that read the options back out of the spec has to call the fun."

- [ ] **Step 7: Commit**

```bash
mix format
git add lib/bier.ex lib/bier/application.ex test/bier/child_spec_secrets_test.exs CHANGELOG.md
git commit -m "fix(boot): keep an instance's options out of Bier.child_spec/1"
```

---

### Task 5: Require the db_connection that wraps the pool's options

**Decision: raise the bound** rather than document the gap. A host on an older lock gets the plain password in its pool's child spec, and nothing tells it.

**Brief:** "What was checked upstream", the db_connection bullet.

**Files:**
- Modify: `mix.exs:156-159`
- Modify: `CHANGELOG.md`
- Test: `test/bier/child_spec_secrets_test.exs` (moduledoc L12-L16; `describe "the Postgrex pool"`)

**Interfaces:** none.

- [ ] **Step 1: Write the failing test** in `describe "the Postgrex pool"`

```elixir
# The test above passes on whatever the lockfile holds. This one is about
# what a host application is allowed to resolve.
test "mix.exs requires a db_connection that wraps the pool's options (2.10.3)" do
  {:db_connection, requirement} = List.keyfind(Mix.Project.config()[:deps], :db_connection, 0)

  refute Version.match?("2.10.2", requirement)
  assert Version.match?("2.10.3", requirement)
  assert Version.match?("2.11.0", requirement)
end
```

- [ ] **Step 2: Run it and watch it fail**

Run: `mix test test/bier/child_spec_secrets_test.exs`
Expected: FAIL on `refute Version.match?("2.10.2", requirement)`, the requirement being `"~> 2.7"`.

- [ ] **Step 3: Set the requirement to `"~> 2.10 and >= 2.10.3"`** in `mix.exs` and extend the comment above it: 2.7 for `DBConnection.get_connection_metrics/1`, 2.10.3 because that is the first release whose `child_spec/2` wraps the connection options in `DBConnection.SensitiveData`. Not `"~> 2.10.3"`, which would refuse 2.11.

- [ ] **Step 4: Run the test and the dependency gate**

Run: `mix test test/bier/child_spec_secrets_test.exs` then `mix deps.unlock --check-unused`
Expected: PASS; no output from the second, and `git status` shows `mix.lock` unchanged (it already holds 2.10.3).

- [ ] **Step 5: Update the test file's moduledoc** (L12-L16): the pool's spec is clean because `mix.exs` requires 2.10.3, not because the lockfile happens to hold it.

- [ ] **Step 6: Changelog.** "Upgrading from 0.4": "**db_connection 2.10.3 or later is required.** Earlier releases put the pool's options, the database password included, in its child spec. Run `mix deps.update db_connection`." Cite #195.

- [ ] **Step 7: Commit**

```bash
mix format
git add mix.exs test/bier/child_spec_secrets_test.exs CHANGELOG.md
git commit -m "fix(deps): require db_connection 2.10.3, which keeps the pool's options out of its child spec"
```

---

### Task 6: `inspect/1` of the configuration does not print `ssl:`

**Decision: hide the whole field.** An Erlang `:ssl` option list can hold a secret under several keys (`password`, `key`, `certs_keys`, `srp_identity`); a list of keys to redact would be one more thing to keep current. The cost is that `ssl: true` / `false` no longer shows either.

**Files:**
- Modify: `lib/bier/config.ex:89-96`
- Modify: `docs/guides/configuration.md` (after L253), `CHANGELOG.md`
- Test: `test/bier/config_test.exs` (`describe "inspect/1 never prints the secrets"`, L276)

**Interfaces:** none.

- [ ] **Step 1: Write the failing test**

```elixir
test "nor the passphrase of a client key given in ssl:" do
  tls = [cacertfile: "/etc/bier/ca.pem", keyfile: "/etc/bier/client.key", password: "s3cr3t-key-passphrase"]
  conf = Bier.Config.new!([ssl: tls], Bier.schema())

  refute inspect(conf, limit: :infinity, printable_limit: :infinity) =~ "s3cr3t-key-passphrase"
  assert conf.ssl == tls
  assert Bier.postgrex_opts(conf)[:ssl] == tls
end
```

- [ ] **Step 2: Run it and watch it fail**

Run: `mix test test/bier/config_test.exs`
Expected: FAIL on the `refute`.

- [ ] **Step 3: Add `:ssl` to the `except:` list of `@derive {Inspect, …}`** at `lib/bier/config.ex:96`, and one sentence to the comment above it saying why.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/config_test.exs test/bier/ssl_option_test.exs`
Expected: PASS.

- [ ] **Step 5: Docs and changelog.** One sentence in `docs/guides/configuration.md` after the keyword-form paragraph (L251-L253): the `ssl` value is left out when the configuration is inspected. `CHANGELOG.md` `### Fixed`, citing #195.

- [ ] **Step 6: Commit**

```bash
mix format
git add lib/bier/config.ex test/bier/config_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(config): keep the ssl options out of the configuration's inspect output"
```

---

### Task 7 (BLOCKED on Decision 17): A bare `OPTIONS` with an `Origin` is not a CORS request

**Blocked on Decision 17 of the [index](2026-12-01-open-bugs-index.md).** Which steps run depends on the maintainer's answer, and there are three states:

- **No answer yet:** run **Step 1 only** (the #199 test rename, with its own commit). Leave everything else, the `@tag skip: "milmazz/bier#193"` at `test/bier/review/cors_adversary_test.exs:288` included, and say in the pull request description that the rest of Task 7 waits on Decision 17.
- **Answer (a), add the `*` and take the plug's headers off a bare `OPTIONS`:** run **Step 1, then Steps 2 to 11**. Skip Step 12.
- **Answer (b), change neither:** run **Step 1, then Step 12**. Skip Steps 2 to 11. The adversary test stays skipped: it records what upstream does.

Why the block. Today the CORS plug gives a bare `OPTIONS` (an `Origin`, no `Access-Control-Request-Method`) an `Access-Control-Allow-Origin` (`*` on an instance with no allow-list, the echoed origin otherwise), so a browser can read the answer. Upstream's middleware adds nothing to such a request, but its application then adds `Access-Control-Allow-Origin: *` itself (`respondInfo`). Bier's application adds none (`respond_info/2`). Removing the plug's headers without adding the `*` would leave a browser unable to read any `OPTIONS` answer, on every instance, so the two changes go together or not at all. Never run Step 7 without Step 8.

`Bier.Plugs.Cors.apply_cors/3` (`lib/bier/plugs/cors.ex:99-122`) gives every allowed-origin request that is not a preflight the actual-request headers, a bare `OPTIONS` included. wai-cors adds those only on a method other than `OPTIONS`. Under (a), three existing tests assert today's behavior and change with the fix (Steps 4 and 5).

**Under (a) this plan is no longer file-independent of the reads-and-writes plan.** Step 8 edits `respond_info/2` in `lib/bier/plugs/action_controller.ex` (L443-L448); that plan edits `handle_get/4` in the same file (L629-L656). The hunks do not overlap, so whichever branch merges second rebases mechanically, but the auth plan no longer "shares no file under `lib/`" with the sequential three; the index names this exception under its plan table.

**Brief:** "What was checked upstream", the wai-cors, `respondInfo` and conformance-case bullets; Decision 17 of the index, with the maintainer's answer.

**Files:**
- Every state. Test: `test/bier/cors_preflight_test.exs:117-122`
- Under (a). Modify: `lib/bier/plugs/cors.ex:99-122` and its moduledoc (L36-L39)
- Under (a). Modify: `lib/bier/plugs/action_controller.ex:443-448` (`respond_info/2`) and the comment at L390-L395
- Under (a). Modify: `lib/bier/plugs/vary.ex` (moduledoc L52-L58), `CHANGELOG.md`
- Under (a). Test: `test/bier/review/cors_adversary_test.exs:288` (un-skip), `test/bier/cors_preflight_test.exs:109-115` and `:131-138`, `test/bier/vary_origin_test.exs:98-104`
- Under (b). Modify: `lib/bier/plugs/cors.ex` (moduledoc), `README.md` ("Deliberate divergences from PostgREST", L444)

**Interfaces:**
- `Bier.Plugs.Cors.preflight?/1` keeps its meaning (`OPTIONS` with `Access-Control-Request-Method`); `Bier.Plugs.Vary` relies on it.
- Under (a): every 200 `OPTIONS` answer of the application (relation, routine, root) carries `Access-Control-Allow-Origin: *`, with or without an `Origin` on the request, as `respondInfo` does. An error answer to an `OPTIONS` (a 404 for an unknown relation) does not: upstream's errors do not pass through `respondInfo`, and Bier's go through `Bier.Plugs.FallbackController`, not `respond_info/2`.

- [ ] **Step 1 (every state): Say what the test at `cors_preflight_test.exs:117` checks** (#199). A refused preflight goes on to the application, so the origin does get the application's 404; the name claimed otherwise. Replace it with:

```elixir
test "an origin outside the allowlist gets the application's own answer for a function, with no CORS header",
     %{base: base} do
  resp = preflight!(base, "/rpc/sayhello", "POST", "http://elsewhere.example")

  assert resp.status == 404
  assert for({name, _} <- resp.headers, String.starts_with?(name, "access-control-"), do: name) == []
end
```

Run: `mix test test/bier/cors_preflight_test.exs`
Expected: PASS. It pins existing behavior, and it holds under either answer: a 404 never carries the `*`.

```bash
mix format
git add test/bier/cors_preflight_test.exs
git commit -m "test(cors): name what the out-of-list preflight test for a function checks"
```

**Stop here until Decision 17 is answered. Under (b) go to Step 12.**

- [ ] **Step 2 (a): Un-skip the adversary test and make it exact.** In `test/bier/review/cors_adversary_test.exs`, delete `@tag skip: "milmazz/bier#193"` at L288 and replace the test's last assertion (`Map.drop(cors_headers(resp), ["access-control-allow-origin"]) == %{}`), so that its body reads:

```elixir
  resp = request!(:options, listed <> "/items", [{"origin", @origin}])

  assert resp.status == 200

  # The one CORS header left is the application's own (`respondInfo`), the
  # same for every origin.
  assert cors_headers(resp) == %{"access-control-allow-origin" => ["*"]},
         inspect(cors_headers(resp))
```

Keep the comment above the request.

- [ ] **Step 3 (a): Add the wildcard case** to the same `describe` in that file

```elixir
test "nor on an instance with no allow-list", %{open: open} do
  resp = request!(:options, open <> "/items", [{"origin", "http://anywhere.example"}])

  assert resp.status == 200
  assert cors_headers(resp) == %{"access-control-allow-origin" => ["*"]}
  assert [_methods] = resp.headers["allow"]
end
```

- [ ] **Step 4 (a): Correct the two tests that pin the old behavior**

`test/bier/cors_preflight_test.exs:131-138`, replace the test with:

```elixir
test "an OPTIONS that is not a preflight is the application's answer, with no CORS header of the middleware's",
     %{base: base} do
  resp = options!(base, "/items", [{"origin", @origin}])

  assert resp.status == 200
  assert [methods] = resp.headers["allow"]
  assert methods =~ "GET"
  assert resp.headers["access-control-allow-origin"] == ["*"]
  refute Map.has_key?(resp.headers, "access-control-allow-credentials")
  refute Map.has_key?(resp.headers, "access-control-expose-headers")
end
```

`test/bier/vary_origin_test.exs:98-104`: move the test into `describe "everything else keeps the bare v16 default"` as

```elixir
test "an OPTIONS that is not a preflight is not a CORS response", %{base: base} do
  resp = request!(:options, base, "/items", [{"origin", @allowed}])

  assert resp.status == 200
  assert resp.headers["access-control-allow-origin"] == ["*"]
  assert vary(resp) == [@default]
end
```

- [ ] **Step 5 (a): Flip the test the `*` contradicts, and pin the `*` itself**

`test/bier/cors_preflight_test.exs:109-115` reads today:

```elixir
test "an origin outside the allowlist", %{base: base} do
  resp = preflight!(base, "/items", "POST", "http://elsewhere.example")

  assert resp.status == 200
  refute Map.has_key?(resp.headers, "access-control-allow-origin")
  assert [_methods] = resp.headers["allow"]
end
```

The refused preflight goes on to the application, whose 200 answer now carries the `*`, as upstream's does. This is the consequence Decision 17 (a) names: an origin outside the allow-list can read `Allow`. Replace it with:

```elixir
test "an origin outside the allowlist gets the application's answer, which names every origin",
     %{base: base} do
  resp = preflight!(base, "/items", "POST", "http://elsewhere.example")

  assert resp.status == 200
  assert [_methods] = resp.headers["allow"]
  # Nothing of the middleware's: no credentials, no preflight answer.
  assert resp.headers["access-control-allow-origin"] == ["*"]
  refute Map.has_key?(resp.headers, "access-control-allow-credentials")
  refute Map.has_key?(resp.headers, "access-control-allow-methods")
end
```

and add, in the same `describe`:

```elixir
# `respondInfo` adds the header to every OPTIONS answer; it does not look at
# the request's Origin.
test "the application's OPTIONS answer names every origin, with or without an Origin",
     %{base: base} do
  for headers <- [[], [{"origin", @origin}], [{"origin", "http://elsewhere.example"}]] do
    resp = options!(base, "/items", headers)

    assert resp.status == 200
    assert resp.headers["access-control-allow-origin"] == ["*"], inspect(headers)
  end
end
```

No other test in the suite asserts on an `access-control-*` header (only these three files mention one), and the adversary tests for refused preflights use a path that answers 404 and already drop `access-control-allow-origin` before comparing, so they are unaffected.

- [ ] **Step 6 (a): Run the three files and watch six tests fail**

Run: `mix test test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs`
Expected: FAIL in six tests. The un-skipped test (the plug's echoed origin, `access-control-allow-credentials` and `access-control-expose-headers`), the wildcard case of Step 3 (`access-control-expose-headers`) and the two tests of Step 4 (the echoed origin where `*` is expected) fail on what the CORS plug still adds; the two tests of Step 5 fail on the missing `*` (`nil`). The renamed test of Step 1 PASSES.

- [ ] **Step 7 (a): Change `Bier.Plugs.Cors.apply_cors/3`** (`lib/bier/plugs/cors.ex:99-122`) so the actual-request branch is taken only for a method other than `OPTIONS`. Only the second condition and the last comment change:

```elixir
  defp apply_cors(conn, origin, allowed) do
    cond do
      not allowed_origin?(origin, allowed) ->
        # Origin not in the allowlist: emit no Access-Control-Allow-Origin header.
        conn

      conn.method != "OPTIONS" ->
        conn
        |> put_allow_origin(origin, allowed)
        |> put_resp_header("access-control-expose-headers", @expose_headers)

      requested_method(conn) in @preflight_methods ->
        conn
        |> put_allow_origin(origin, allowed)
        |> put_resp_header("access-control-allow-methods", @allow_methods)
        |> put_allow_headers()
        |> put_resp_header("access-control-max-age", @max_age)
        |> put_private(:bier_cors_preflight, true)

      true ->
        # An OPTIONS that names no requested method, or one outside the
        # policy: not a CORS request. It goes on to the application untouched.
        conn
    end
  end
```

An `OPTIONS` is then either a preflight the policy accepts or passed on untouched: with no `Access-Control-Request-Method`, `requested_method/1` is `nil`, which is in no list. `preflight?/1` stays; `Bier.Plugs.Vary` calls it.

- [ ] **Step 8 (a): Add the `*` to the application's `OPTIONS` answer.** `respond_info/2` (`lib/bier/plugs/action_controller.ex:443-448`) builds every 200 `OPTIONS` answer (its three callers are `dispatch_relation_info/3`, `dispatch_schema_info/2` and `dispatch_routine_info/3`), and nothing else does, so the header goes there and on that answer only:

```elixir
  defp respond_info(conn, allow) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("allow", allow)
    |> put_resp_header("content-length", "0")
    |> send_resp(200, "")
  end
```

Extend the comment at L390-L395, which says the `Allow` header is the answer's only payload: `respondInfo` also sends `Access-Control-Allow-Origin: *`, whatever the request's `Origin`. A preflight the CORS plug accepts never reaches this function (`Bier.Plugs.Cors.answer_preflight/1` halts before dispatch), so its echoed origin is not overwritten.

- [ ] **Step 9 (a): Run the three files, then the conformance suite**

Run: `mix test test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs` then `mix test test/conformance/conformance_test.exs`
Expected: PASS; 0 failures, 5 excluded. The whole suite rather than one area: the CORS cases (1702, 1703, 1704, 1742, 1743) are in `config`, but the `OPTIONS` cases the new header rides on (1019, 1031 to 1034, 1582, 1590, 1757, 1768, 1769) are spread over several areas. From reading the cases, none lists the header as absent.

- [ ] **Step 10 (a): Docs and changelog**

- `Bier.Plugs.Cors` moduledoc: extend the "A preflight wai-cors does NOT accept" paragraph (L36-L39) with the `OPTIONS` that names no method, and say that the application's own `OPTIONS` answer carries `Access-Control-Allow-Origin: *` (`respondInfo`).
- `Bier.Plugs.Vary` moduledoc (L52-L58): under the wildcard case, say that the `*` of an `OPTIONS` answer is the application's and is that case too.
- `CHANGELOG.md`, `### Fixed`: "An `OPTIONS` with an `Origin` and no `Access-Control-Request-Method` was answered as a CORS request by the CORS layer. It is now left to the application, whose `OPTIONS` answer carries `Access-Control-Allow-Origin: *`, as PostgREST's does (#193)."
- `CHANGELOG.md`, "Upgrading from 0.4": "**An `OPTIONS` answer carries `Access-Control-Allow-Origin: *`**, for every origin and with or without an `Origin` header. An `OPTIONS` that is not a preflight (no `Access-Control-Request-Method`) no longer gets the echoed origin, `Access-Control-Allow-Credentials` or `Access-Control-Expose-Headers`, and its `Vary` no longer names `Origin`. So an origin outside `server_cors_allowed_origins` can read the `Allow` header of an `OPTIONS` answer, and a browser will not expose the answer to a script that sent the `OPTIONS` with credentials. Preflights, and every method other than `OPTIONS`, are answered as before."

- [ ] **Step 11 (a): Commit**

```bash
mix format
git add lib/bier/plugs/cors.ex lib/bier/plugs/action_controller.ex lib/bier/plugs/vary.ex test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs CHANGELOG.md
git commit -m "fix(cors): leave an OPTIONS that names no requested method to the application, which answers for every origin"
```

- [ ] **Step 12 (b only): Record the kept divergence.** No code changes, and no `CHANGELOG.md` entry: nothing a client can observe changes.

- `Bier.Plugs.Cors` moduledoc, after the "A preflight wai-cors does NOT accept" paragraph: "An `OPTIONS` that carries an `Origin` but no `Access-Control-Request-Method` is treated here as an actual request: it gets `Access-Control-Allow-Origin` (with `Access-Control-Allow-Credentials` for a listed origin) and `Access-Control-Expose-Headers`. wai-cors adds nothing to such a request, and PostgREST's application then answers `Access-Control-Allow-Origin: *` itself (`respondInfo`). Bier's `OPTIONS` answer sets no CORS header of its own, so the plug's headers are what lets a browser read it. A deliberate divergence, see #193."
- `README.md`, "Deliberate divergences from PostgREST" (L444): one paragraph in the form of its neighbors, saying the same.
- `test/bier/review/cors_adversary_test.exs:288` stays skipped and unedited.

```bash
mix format
git add lib/bier/plugs/cors.ex README.md
git commit -m "docs(cors): record that a bare OPTIONS keeps the CORS plug's headers"
```

---

### Task 8: The standalone server honors `PGSSLMODE`

**Brief:** "Review Focus", item 3.

libpq's environment variables "select default connection parameter values, which will be used … if no value is directly specified by the calling code", and `PGSSLMODE` "behaves the same as the sslmode connection parameter" (libpq documentation, "Environment Variables"). So `PGSSLMODE` applies only when `db-uri` names no `sslmode`, and a `db-uri` that names one wins whatever it names. Merging an `ssl: true` from the environment under the URI's options would get the second half wrong, since `sslmode=disable` yields no option today (`sslmode_opts/1`, `lib/bier/cli/config.ex:860-861`).

**Files:**
- Modify: `lib/bier/cli/config.ex:780-800` (`connection_opts/2`), `:841-861` (`uri_opts/1`, `query_opts/1`), `:867-884` (`conninfo_opts/1`)
- Modify: `docs/guides/configuration.md` (L196, L579-L599), `CHANGELOG.md`
- Test: `test/bier/review/pool_fallbacks_adversary_test.exs:26` (un-skip), `test/bier/cli/pool_connection_fallbacks_test.exs`

**Interfaces:**
- `Bier.CLI.Config.connection_opts(map(), map()) :: keyword()` keeps its signature. `ssl: true` is in the result when the effective mode (the `db-uri`'s `sslmode`, else `env["PGSSLMODE"]`) is `require`, `verify-ca` or `verify-full`; otherwise the result has no `:ssl` key at all, as `test/bier/cli/config_test.exs:285` requires. An empty `PGSSLMODE` counts as unset, like the other `PG*` variables, and an empty `sslmode=` in `db-uri` counts as naming none, like the other empty fields the parsers drop (what libpq does with an empty `sslmode=` was not checked).

- [ ] **Step 1: Un-skip the adversary test.** Delete `@tag skip: "milmazz/bier#193"` at `test/bier/review/pool_fallbacks_adversary_test.exs:26`.

- [ ] **Step 2: Write the precedence tests** in `test/bier/cli/pool_connection_fallbacks_test.exs`, with two helpers at the top of the module

```elixir
defp pool_ssl(env) do
  {:ok, {Bier, opts}} = Bier.Application.standalone_spec(env)
  opts[:ssl]
end

defp config_read_ssl(env) do
  {:ok, resolved} = Config.load(env, nil, %{})
  Config.connection_opts(resolved, env)[:ssl]
end

@uri "postgresql://alice@db.example.com/shop"

test "PGSSLMODE fills in for a db-uri that names no sslmode, for the pool and the configuration read" do
  for mode <- ~w(require verify-ca verify-full) do
    env = env(%{"PGRST_DB_URI" => @uri, "PGSSLMODE" => mode})

    assert pool_ssl(env) == true, mode
    assert config_read_ssl(env) == true, mode
  end
end

test "a db-uri that names an sslmode wins over PGSSLMODE, whatever it names" do
  off = env(%{"PGRST_DB_URI" => @uri <> "?sslmode=disable", "PGSSLMODE" => "require"})
  on = env(%{"PGRST_DB_URI" => @uri <> "?sslmode=require", "PGSSLMODE" => "disable"})

  assert pool_ssl(off) in [nil, false]
  assert config_read_ssl(off) in [nil, false]
  assert pool_ssl(on) == true
end

test "the same for a keyword/value db-uri" do
  conninfo = "host=db.example.com dbname=shop user=alice"
  off = env(%{"PGRST_DB_URI" => conninfo <> " sslmode=disable", "PGSSLMODE" => "verify-full"})
  on = env(%{"PGRST_DB_URI" => conninfo, "PGSSLMODE" => "verify-full"})

  assert pool_ssl(off) in [nil, false]
  assert pool_ssl(on) == true
end

test "disable, allow, prefer and an empty PGSSLMODE leave the connection plain" do
  for mode <- ["disable", "allow", "prefer", ""] do
    assert pool_ssl(env(%{"PGRST_DB_URI" => @uri, "PGSSLMODE" => mode})) in [nil, false], mode
  end
end
```

- [ ] **Step 3: Run both files and watch them fail**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli/pool_connection_fallbacks_test.exs`
Expected: FAIL in the un-skipped test (`conf.ssl` is `false`), in the first test of Step 2, and on the `on` assertion of the keyword/value test. The other two PASS already and guard the fix.

- [ ] **Step 4: Implement in `lib/bier/cli/config.ex`.** The two `db-uri` parsers report the raw `sslmode` they found instead of translating it, and `connection_opts/2` calls `sslmode_opts/1` once on `uri_sslmode || env["PGSSLMODE"]`.

The parsers carry the mode as a private `:sslmode` entry of the keyword list they already return. `connection_opts/2` is the only caller of `db_uri_opts/1` and pops the entry before anything else sees the list, so no `:sslmode` key reaches `Bier.Config.new/2` (NimbleOptions would refuse an unknown key) or Postgrex. The default `postgresql://` goes through `db_uri_opts/1`'s first clause, which returns `[]`: nothing to pop, so `PGSSLMODE` applies.

In `connection_opts/2` (L781-L800), keep `from_env` and the comment as they are and replace the pipeline below them:

```elixir
    # `:sslmode` is the mode the db-uri itself names, carried by the parsers
    # for this function alone: it is popped here and never returned. libpq's
    # PGSSLMODE is a default, so it applies only when the db-uri names none.
    {uri_sslmode, from_uri} = Keyword.pop(db_uri_opts(resolved["db-uri"]), :sslmode)

    from_env
    |> Keyword.merge(from_uri)
    |> Keyword.put_new(:hostname, Application.get_env(:bier, :hostname, "localhost"))
    |> Keyword.put_new(:port, Application.get_env(:bier, :port, 5432))
    |> put_default_database()
    |> Kernel.++(sslmode_opts(uri_sslmode || env["PGSSLMODE"]))
```

In `query_opts/1` (L853-L854) and at the end of `conninfo_opts/1` (L883), replace `sslmode_opts(…)` with a new `raw_sslmode/1` (the comment at L851-L852 stays above `query_opts/1`):

```elixir
  defp query_opts(nil), do: []
  defp query_opts(query), do: query |> URI.decode_query() |> Map.get("sslmode") |> raw_sslmode()

  # An empty `sslmode=` names no mode, like the other empty fields the
  # parsers drop.
  defp raw_sslmode(mode) when mode in [nil, ""], do: []
  defp raw_sslmode(mode), do: [sslmode: mode]
```

```elixir
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Kernel.++(raw_sslmode(pairs["sslmode"]))
```

`sslmode_opts/1` (L860-L861) is unchanged: it already returns `[]` for `nil`, for an empty string and for `disable`, `allow` and `prefer`, which is what leaves the result without an `:ssl` key. Update `connection_opts/2`'s `@doc` ("`sslmode` rides along as `ssl:`") to name `PGSSLMODE` and the precedence.

- [ ] **Step 5: Run the CLI tests**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli`
Expected: PASS, "sslmode still reaches the pool" included.

- [ ] **Step 6: Docs and changelog**

- `docs/guides/configuration.md`: name `PGSSLMODE` in the `ssl` row (L196), in the list of variables (L580-L581) and in the `sslmode` paragraph (L592-L599), with the precedence.
- `CHANGELOG.md`: `### Fixed` citing #193; "Upgrading from 0.4": "**The standalone server reads `PGSSLMODE`** when `db-uri` names no `sslmode`. `require`, `verify-ca` and `verify-full` turn TLS on, with the verification `sslmode=` gets: a deployment that has the variable set and has been connecting in plaintext will now need a certificate the operating system trusts, or `sslmode=disable` in `db-uri`."

- [ ] **Step 7: Commit**

```bash
mix format
git add lib/bier/cli/config.ex test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli/pool_connection_fallbacks_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(cli): honor PGSSLMODE when db-uri names no sslmode"
```

---

### Task 9: The application-env database applies before the user-name fallback

`connection_opts/2` falls back to `config :bier, hostname:` and `port:` before `localhost` and `5432`, but `put_default_database/1` (`lib/bier/cli/config.ex:809-814`) goes straight to the user name. One order for all three: `db-uri`, then the `PG*` variable, then the application environment, then libpq's built-in default. This task also adds the "Upgrading" bullet #194 left out for the resolution it introduced.

**Files:**
- Modify: `lib/bier/cli/config.ex:780-814`
- Modify: `docs/guides/configuration.md:579-590`, `CHANGELOG.md`
- Test: `test/bier/review/pool_fallbacks_adversary_test.exs` (it is `async: false` and already holds the hostname counterpart)

**Interfaces:**
- `Bier.CLI.Config.connection_opts/2`: `:database` is the `db-uri`'s, else `PGDATABASE`, else `Application.get_env(:bier, :database)`, else the resolved user name. Task 10 adds the last resort.

- [ ] **Step 1: Write the failing tests**

```elixir
defp with_app_env(key, value) do
  previous = Application.fetch_env(:bier, key)
  Application.put_env(:bier, key, value)

  on_exit(fn ->
    case previous do
      {:ok, was} -> Application.put_env(:bier, key, was)
      :error -> Application.delete_env(:bier, key)
    end
  end)
end

test "an application-env database applies before the user-name fallback, for both connections" do
  with_app_env(:database, "from_app_env")
  env = env(%{"PGRST_DB_URI" => "postgresql://app:secret@db.internal"})
  {:ok, resolved} = Config.load(env, nil, %{})

  assert Config.connection_opts(resolved, env)[:database] == "from_app_env"
  assert pool_opts(env).database == "from_app_env"
end

test "PGDATABASE and the db-uri still win over it" do
  with_app_env(:database, "from_app_env")
  uri = "postgresql://app:secret@db.internal"

  assert pool_opts(env(%{"PGRST_DB_URI" => uri, "PGDATABASE" => "from_pg"})).database == "from_pg"

  assert pool_opts(env(%{"PGRST_DB_URI" => uri <> "/from_uri", "PGDATABASE" => "from_pg"})).database ==
           "from_uri"
end
```

- [ ] **Step 2: Run them and watch the first fail**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs`
Expected: the first FAILS with `"app"` (the user name) where `"from_app_env"` is expected; the second PASSES.

- [ ] **Step 3: Implement** in `put_default_database/1` (L809-L814 before Task 8, which adds lines above it), and correct the comment in `connection_opts/2` that starts "The last resort is what an embedded instance would use" (L792-L794) to cover the database.

```elixir
  # libpq falls back to the user name for a missing database name. The
  # application environment's `database` comes first, as its `hostname` and
  # `port` do for the host and the port.
  defp put_default_database(opts) do
    case Application.get_env(:bier, :database) || opts[:username] do
      nil -> opts
      database -> Keyword.put_new(opts, :database, database)
    end
  end
```

`Keyword.put_new/3` leaves a database the `db-uri` or `PGDATABASE` named alone. With neither a configured database nor a user name the result still has no `:database`; that is Task 10.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli/pool_connection_fallbacks_test.exs`
Expected: PASS; "a db-uri without a database name: both use the user name, as libpq does" unchanged.

- [ ] **Step 5: Docs and changelog**

- `docs/guides/configuration.md:579-590`: the application environment's `database` sits with its `hostname` and `port`, ahead of the user name.
- `CHANGELOG.md`, "Upgrading from 0.4", the bullet #194 omitted: "**The standalone server's pool resolves `db-uri` the way libpq does** (#184). What the value leaves out comes from `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER` and `PGPASSWORD`, then from the application environment (`config :bier, hostname:`, `port:`, `database:`), then `localhost`, `5432` and, for a missing database name, the user name. It used to be the application environment's `hostname`, `port` and `database` when set, else `localhost`, `5432` and the database `bier`. So a deployment whose `db-uri` names no database, or that has `PG*` variables set for another tool, can now reach a different database. Name the host, port and database in `db-uri` to pin them."
- `CHANGELOG.md`, "Upgrading from 0.4", a second bullet, for this task's own change: "**On the standalone server, `config :bier, database:` applies before the user-name fallback**, when neither `db-uri` nor `PGDATABASE` names a database, for the pool and for the in-database configuration read alike. In 0.4 the pool used it and the configuration read used the user name, so the two could reach different databases."
- `CHANGELOG.md`, a `### Fixed` entry for the application-env database, citing #195.

- [ ] **Step 6: Commit**

```bash
mix format
git add lib/bier/cli/config.ex test/bier/review/pool_fallbacks_adversary_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(cli): take the database from the application environment before the user name"
```

---

### Task 10: Both standalone connections are given one database when nothing names one (unverified in #195)

**Brief:** Task 9, whole: this task edits the `put_default_database/1` Task 9 leaves behind and runs its tests. If Task 9 was not done, do it first.

From reading: with neither a user nor a database in `db-uri`, the `PG*` variables or the application environment, `connection_opts/2` returns no `:database`. The pool then gets `Bier.schema/0`'s default (`bier`), and the in-database configuration read (`Bier.CLI.DbSettings.connect_opts/2`) gets none. Not run; Step 2 decides.

**Files:**
- Modify: `lib/bier/cli/config.ex:809-814`
- Modify: `docs/guides/configuration.md:585-590`, `CHANGELOG.md`
- Test: `test/bier/cli/pool_connection_fallbacks_test.exs`

**Interfaces:**
- Consumes: Task 9's order.
- `Bier.CLI.Config.connection_opts/2` always returns a `:database`: the last resort is the `database` default of `Bier.schema/0`, read from the schema rather than repeated as a literal.

- [ ] **Step 1: Write the reproduction test**

```elixir
test "nothing names a user or a database: both are still given the same one" do
  env = env(%{})

  assert config_read_target(env)[:database] == "bier"
  assert pool_target(env) == config_read_target(env)
end
```

- [ ] **Step 2: Run it on unmodified code**

Run: `mix test test/bier/cli/pool_connection_fallbacks_test.exs`
Expected: FAIL on the first assertion, `nil == "bier"`. **If it passes, the item does not reproduce:** comment on #195 with the command and its output, delete the test, and skip the rest of this task.

- [ ] **Step 3: Implement** the last resort in `put_default_database/1`, on top of Task 9's version of it:

```elixir
  # libpq falls back to the user name for a missing database name. The
  # application environment's `database` comes first, as its `hostname` and
  # `port` do for the host and the port. When nothing names a database or a
  # user, both connections get the default an embedded instance's pool has,
  # so the configuration read and the pool cannot differ.
  defp put_default_database(opts) do
    default = Bier.schema()[:database][:default]
    database = Application.get_env(:bier, :database) || opts[:username] || default

    Keyword.put_new(opts, :database, database)
  end
```

`Bier.schema()[:database][:default]` is the schema's own expression, `env(:database, "bier")` (`lib/bier.ex:113-117`), that is `Application.get_env(:bier, :database, "bier")`. It overlaps the lookup Task 9 put first: when the application environment names a database, the first term already returned it, so `default` is only ever reached as `"bier"`. The first term stays because the order matters: the configured database has to come before the user name, and the schema default after it.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/cli test/bier/application_test.exs test/bier/review/pool_fallbacks_adversary_test.exs`
Expected: PASS, Task 9's two tests and "a db-uri without a database name: both use the user name, as libpq does" included.

- [ ] **Step 5: Docs and changelog.**

- `docs/guides/configuration.md:585-590`: the `bier` default now reaches the configuration read as well, which is what makes "the two always reach the same database" true.
- `CHANGELOG.md` `### Fixed`, citing #195.
- `CHANGELOG.md`, "Upgrading from 0.4": "**With no database and no user named anywhere** (`db-uri`, `PGDATABASE`, `PGUSER`, the application environment), **the standalone server's in-database configuration read connects to the database `bier`**, the pool's default. It was given no database name." The pool's own target does not change in that case. What the read did without a name was not established (from reading; not run: Postgrex 0.23.0's `Postgrex.Utils.default_opts/1` then puts `database: nil`, and `Bier.CLI.DbSettings.fetch/2` rescues an `ArgumentError`), so the bullet says only what Bier now passes. If Step 2 did not reproduce, the task was dropped and there is no bullet.

- [ ] **Step 6: Commit**

```bash
mix format
git add lib/bier/cli/config.ex test/bier/cli/pool_connection_fallbacks_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(cli): give the configuration read the pool's default database"
```

---

### Task 11: A failed bind ends the `bier` executable with one fatal line (unverified in #195)

`Bier.CLI.boot/2` (`lib/bier/cli.ex:210-220`) does `{:ok, _pid} = Bier.start_link(opts)`. Since #194 a listener that cannot bind makes `start_link/1` return `{:error, reason}`, and the failed supervisor is linked to the caller (which is why `test/bier/listener_start_test.exs:37-41` traps exits). So the process should end on an uncaught exit or a `MatchError`, not on the one-line message other boot errors get. Not run; Step 2 decides. `boot/2` halts or sleeps forever, so the reproduction runs it in a child VM.

**Files:**
- Modify: `lib/bier/cli.ex:210-220`
- Modify: `CHANGELOG.md`
- Create: `test/bier/cli/boot_failure_test.exs`

**Interfaces:**
- `Bier.CLI.main/1` on a start failure: writes `Bier could not start: <inspect(reason)>` and a newline to stderr, exits 1.
- `Bier.CLI.main/1` when the instance stops after a successful start: writes `Bier stopped: <inspect(reason)>` and a newline to stderr, exits 1. Before, the process ended through the link on a raw exit, and not at all for the reason `:normal`.

- [ ] **Step 1: Write the reproduction test**

```elixir
defmodule Bier.CLI.BootFailureTest do
  @moduledoc """
  Issue #195: a listener that cannot bind is an error from `Bier.start_link/1`
  since #194. The `bier` executable has to report it like any other boot
  error, not die on the match that expected `{:ok, pid}`.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  # `Bier.CLI.main/1` halts the VM or blocks forever, so it runs in its own.
  defp run_cli(env) do
    System.cmd("mix", ["run", "--no-compile", "--no-deps-check", "-e", "Bier.CLI.main([])"],
      env: [{"MIX_ENV", "test"} | env],
      stderr_to_stdout: true
    )
  end

  defp database_env do
    base = Bier.ConformanceServer.base_opts()

    for {var, key} <- [PGHOST: :hostname, PGPORT: :port, PGDATABASE: :database, PGUSER: :username, PGPASSWORD: :password],
        value = base[key],
        do: {Atom.to_string(var), to_string(value)}
  end

  test "a port already in use ends the boot with one fatal line" do
    port = TestPorts.free_port()
    {:ok, squatter} = :gen_tcp.listen(port, ip: {0, 0, 0, 0})
    on_exit(fn -> :gen_tcp.close(squatter) end)

    {output, status} =
      run_cli([
        {"PGRST_DB_CONFIG", "false"},
        {"PGRST_DB_SCHEMAS", "test"},
        {"PGRST_SERVER_PORT", Integer.to_string(port)} | database_env()
      ])

    assert status == 1
    refute output =~ "** (MatchError)"
    refute output =~ "** (EXIT from"
    assert output =~ "Bier could not start: "
    assert output =~ "eaddrinuse"
  end
end
```

- [ ] **Step 2: Run it on unmodified code**

Run: `mix test test/bier/cli/boot_failure_test.exs`
Expected: FAIL. Read `output` and note in the commit message which way the process died: the VM's banner for an uncaught `MatchError` or exit (a `refute` fails), or a non-zero exit with nothing but Logger reports (only the `Bier could not start: ` assertion fails). Both are the raw exit the issue describes. **The item does not reproduce only if `output` already ends in one line of the CLI's own that names the bind failure:** then comment on #195 with the output, delete the file, and skip the rest of this task.

- [ ] **Step 3: Implement in `Bier.CLI.boot/2`** (`lib/bier/cli.ex:210-220`). The process traps exits before it starts the instance and keeps trapping: a failed start comes back as `{:error, reason}` instead of killing the caller, and afterwards the process waits for the instance's own exit instead of sleeping. Restoring the flag after a successful start would leave a window in which an exit that had already arrived stays in the mailbox unread.

```elixir
  defp boot(resolved, env) do
    case Config.validated_start_opts(resolved, env) do
      {:ok, opts} ->
        {:ok, _} = Application.ensure_all_started(:bier)

        # The instance is linked to this process. Trapping exits turns a start
        # that fails (a port already in use) into the `{:error, reason}`
        # `Bier.start_link/1` returns, and the instance going down later into
        # a message, so both end in one line on stderr instead of a raw exit.
        Process.flag(:trap_exit, true)

        case Bier.start_link(opts) do
          {:ok, pid} -> await_stop(pid)
          {:error, reason} -> emit("", ["Bier could not start: ", inspect(reason), "\n"], 1)
        end

      {:error, message} ->
        emit("", [message, "\n"], 1)
    end
  end

  defp await_stop(pid) do
    receive do
      {:EXIT, ^pid, reason} -> emit("", ["Bier stopped: ", inspect(reason), "\n"], 1)
    end
  end
```

`inspect/1`, not `Exception.format_exit/1`: the latter spreads the reason over several lines. `Process.sleep(:infinity)` goes: the `receive` is what blocks now. The `await_stop/1` branch is not covered by a test, since it halts the VM only once a running instance dies; the test of Step 1 covers the `{:error, reason}` branch.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/cli/boot_failure_test.exs test/bier/cli_test.exs`
Expected: PASS.

- [ ] **Step 5: Changelog.** `### Fixed`: "The `bier` executable reports a listener that cannot bind as one line on stderr and exits 1; it ended on an uncaught error. An instance that stops after it started is reported the same way (#195)."

- [ ] **Step 6: Commit**

```bash
mix format
git add lib/bier/cli.ex test/bier/cli/boot_failure_test.exs CHANGELOG.md
git commit -m "fix(cli): report a failed start as a fatal message instead of an uncaught exit"
```

---

## Before opening the pull request

- [ ] Run `mix test test/conformance/conformance_test.exs`. Expected: 0 failures, 5 excluded (855 passed).
- [ ] Run `mix precommit`. Expected: every gate passes.
- [ ] Confirm the `@tag skip: "milmazz/bier#193"` this plan owns are gone. Task 8's, in every state: `grep -n "bier#193" test/bier/review/pool_fallbacks_adversary_test.exs` prints nothing. Task 7's, only if Decision 17 was answered (a): `grep -n "bier#193" test/bier/review/cors_adversary_test.exs` prints nothing. With no answer, or under answer (b), that second file keeps its tag and the test stays skipped: say so in the pull request description rather than removing it.
- [ ] In the pull request description, state:
  - **Task 7's state**: which of the three it was run in (no answer to Decision 17, (a), (b)) and so which of its steps are in the branch. With no answer, only the test rename is, and the "CORS" item of #193 stays open, waiting on the decision. Under (a), that the branch also edits `lib/bier/plugs/action_controller.ex`, which the reads-and-writes plan edits too.
  - **The four decisions a maintainer may overrule**: Task 2, a boot error rather than a warning; Task 5, raising the `db_connection` bound; Task 6, hiding the whole `ssl` field; Task 8, `PGSSLMODE` in the environment can now turn TLS on for a standalone deployment whose `db-uri` names no `sslmode` (an "Upgrading from 0.4" bullet says so).
  - **What Task 2 changes besides the validator**: `Bier.JWT.Keys.jwk_entry/1` no longer builds a key from an `EC` or `RSA` JWK that lacks a member, so such an entry of a set is dropped at boot instead of being tried on every request and failing there.
  - The `key_ops` finding of Task 3.
  - The two "Upgrading from 0.4" bullets of Tasks 9 and 10 (the application-env database before the user name; the configuration read's last resort).
  - For Tasks 10 and 11, whether each reproduced.
