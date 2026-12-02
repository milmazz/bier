# Auth, Boot and CORS Follow-ups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the JWT-key, secrets-in-reports, standalone-server and CORS follow-ups of the #194 review: misread key documents become boot errors, secrets stay out of child specs and `inspect/1`, the standalone server resolves its connection the way libpq does, and a bare `OPTIONS` is no longer treated as a CORS request.

**Architecture:** Two new boot-only validators join `Bier.Config.new/2` beside the PEM and `oct` rules, backed by two small predicates on `Bier.JWT.Keys`. `Bier.child_spec/1` takes over the closure `Bier.Application` already uses for the standalone child. `Bier.CLI.Config.connection_opts/2` stays the single place both standalone connections are resolved, and gains `PGSSLMODE`, the application-env database and an explicit last resort. `Bier.Plugs.Cors.apply_cors/3` stops adding actual-request headers to an `OPTIONS`.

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
4. **A child spec printed by Erlang's `~p`** (SASL reports with the default Erlang formatter), not only by `inspect/1`: no secret. Task 4.
5. **A bare `OPTIONS` with an `Origin` on an instance with no allow-list**: no `Access-Control-Allow-Origin: *` or `Access-Control-Expose-Headers` from the CORS layer either. Task 7.

## What was checked upstream

- `Config.hs` `parseSecret` (v16.6, L594-L605): a text that decodes as neither `JwkSet` nor `Jwk` is an HS256 key; only that text form is held to 32 bytes. Tasks 1 and 2 are therefore Bier-only and boot-only, like `validate_jwt_secret_not_pem/1`.
- jose-jwt `Jose/Jwk.hs` (0.10.0, 0.11.0; PostgREST allows `>= 0.9.6 && < 0.12`): `JwkData` has no `key_ops` member and `canDecodeJws` reads only `use`, `kid` and `alg`. Upstream ignores `key_ops`.
- wai-cors `Network.Wai.Middleware.Cors.cors` (0.2.7; PostgREST allows `>= 0.2.5 && < 0.3`) with PostgREST's `corsIgnoreFailures = True` (`Cors.hs`): on `OPTIONS`, a missing `Access-Control-Request-Method` makes `preflightHeaders` fail, and the failure is `runApp`, with no header added.
- `Response.hs` `respondInfo` (v16.6, L236-L239): the application's own `OPTIONS` answer carries `Access-Control-Allow-Origin: *`. Bier's does not. That is outside #193 and **not changed here**; Task 7's assertions tolerate either.
- db_connection: `DBConnection.SensitiveData` exists from 2.10.0 (options crossing from pool to connection), but `DBConnection.child_spec/2` wraps the options only from 2.10.3. `postgrex` 0.20 and 0.21 require `db_connection ~> 2.1`, 0.22 and later `~> 2.9`, so raising Bier's bound forces no Postgrex upgrade.

---

### Task 1: A JWK document that does not parse is a boot error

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
- `docs/guides/configuration.md`: a paragraph after the PEM one (L453-L458); a `jwt_secret` row in the Validators table quoting the message's first sentence; add the rule to both lists of Bier-only rules (L735-L739, L760-L765).
- `CHANGELOG.md`: an "Upgrading from 0.4" bullet ("**A `jwt_secret` that looks like a JWK or JWK Set but is not one is a boot error**: behind a byte-order mark, a bare array of keys, or JSON that does not parse. It was used as an HMAC secret, text and all.") and a `### Fixed` entry citing #195.

- [ ] **Step 8: Commit**

```bash
git add lib/bier/jwt/keys.ex lib/bier/config.ex test/bier/jwt_keys_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(jwt): refuse a JWK document that does not parse instead of using it as an HMAC secret"
```

---

### Task 2: A JWK or JWK Set with no usable key is a boot error

**Decision: an error, not a warning.** With a secret configured and no key built, every token is a 401; no working deployment authenticates in that state. A warning scrolls past at boot, and the two neighboring rules (PEM, short `oct` key) are errors for the same class of mistake. A set with at least one usable key keeps booting, so "an entry that is not a usable JWK is skipped, not fatal" (`test/bier/jwt_keys_test.exs:54`) stands. `Keys.build/1` still never fails: the rule lives in `Bier.Config`.

**Files:**
- Modify: `lib/bier/jwt/keys.ex` (new function; `build/1` doc L67-L71)
- Modify: `lib/bier/config.ex:181-206`, new validator
- Modify: `docs/guides/configuration.md` (L444-L446, Validators), `CHANGELOG.md`
- Test: `test/bier/jwt_keys_test.exs`

**Interfaces:**
- Consumes: `Bier.JWT.Keys.jwk_document?/1` (Task 1), `Bier.JWT.Keys.build/1`.
- Produces: `Bier.JWT.Keys.empty?(Bier.JWT.Keys.t()) :: boolean()`: true when no key was built.
- Produces: `Bier.Config.validate_jwt_secret_usable_key(String.t() | nil) :: :ok | {:error, String.t()}`.

- [ ] **Step 1: Write the failing tests** in a new `describe "a JWK or JWK Set with no usable key is refused at boot"`

```elixir
@padding %{"comment" => "padding past the 32-byte minimum"}

test "a single JWK of an unknown type, or missing a member" do
  for jwk <- [%{"kty" => "nope"}, %{"kty" => "EC", "crv" => "P-256"}] do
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
```

- [ ] **Step 2: Run them and watch the first three fail**

Run: `mix test test/bier/jwt_keys_test.exs`
Expected: the three refusal tests FAIL on `{:ok, %Bier.Config{}}`; the other two PASS.

- [ ] **Step 3: Add `Bier.JWT.Keys.empty?/1`** in `lib/bier/jwt/keys.ex` (`entries == []`), with `@doc` and `@spec`.

- [ ] **Step 4: Add `Bier.Config.validate_jwt_secret_usable_key/1`**

`{:error, …}` when `Keys.jwk_document?(secret)` and `Keys.empty?(Keys.build(secret))`; `:ok` otherwise, `nil` included. The error text is exactly:

```
The JWT secret is a JWK or a JWK Set with no usable signing key, so every token would be rejected. A key is skipped when its "kty" is unknown, when a member it needs is missing or malformed, or when it is marked "use": "enc".
```

- [ ] **Step 5: Wire it into `Bier.Config.new/2` after `validate_jwt_secret_oct_keys/1`** (L202). After, not before: "an empty key is refused at boot" (`test/bier/jwt_keys_test.exs:118`) expects the `oct` message for `"k": ""` whether or not `:jose` builds that key.

- [ ] **Step 6: Run the tests**

Run: `mix test test/bier/jwt_keys_test.exs test/bier/review/jwt_keys_adversary_test.exs test/bier/review/jwt_keys_request_path_test.exs`
Expected: PASS, including "an empty set verifies nothing, and its text is never an HMAC secret" (it calls `JWT.verify/3` with the text, which never reaches `Bier.Config`).

- [ ] **Step 7: Document it**

- `lib/bier/jwt/keys.ex`: in the moduledoc's JWK Set bullet and in `build/1`'s doc, say `Bier.Config` refuses at boot a document that yields no key; `build/1` itself still returns keys that verify nothing.
- `docs/guides/configuration.md` L444-L446: replace "a set with no usable key verifies nothing" with the boot error; add the Validators row and extend both Bier-only lists.
- `CHANGELOG.md`: "Upgrading from 0.4" bullet ("**A JWK or JWK Set in `jwt_secret` with no usable key is a boot error.** It booted, and every token was a 401.") and a `### Fixed` entry citing #195.

- [ ] **Step 8: Commit**

```bash
git add lib/bier/jwt/keys.ex lib/bier/config.ex test/bier/jwt_keys_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(jwt): refuse at boot a JWK or JWK Set that holds no usable key"
```

---

### Task 3: Pin `kid` selection and the ignored `key_ops`

Tests and documentation only. `Keys.for_alg/3` (`lib/bier/jwt/keys.ex:117-122`) is unchanged: both open questions on #182 stay open, and these tests pin today's answer to each.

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

In `Keys.for_alg/3`, replace the `kid` condition with `true`: "the key the kid names is the one tried" must FAIL on its third assertion. Replace it with `kid == nil or kid == key_id`: the two "without a kid" tests must FAIL. Run `git checkout lib/bier/jwt/keys.ex` and confirm `git status` shows no change to it.

- [ ] **Step 5: Add the decision to the `Bier.JWT.Keys` moduledoc**, after the `kid` bullet: `"key_ops"` is not read, as in jose-jwt, whose `canDecodeJws` consults `use`, `alg` and `kid` only; a key that must not verify tokens is marked `"use": "enc"`.

- [ ] **Step 6: Commit**

```bash
git add test/bier/jwt_keys_test.exs lib/bier/jwt/keys.ex
git commit -m "test(jwt): pin how a kid chooses a key, and that key_ops is ignored as upstream"
```

---

### Task 4: `Bier.child_spec/1` keeps the options out of the spec

`Bier.start_link/1` validates the keyword options and hands the supervisor a `%Bier.Config{}`, whose `Inspect` hides the secrets; the only plain copy is the `[opts]` in the child spec's `start`. `Bier.Application.standalone_child/1` (L46-L48) already replaces it with a closure. Moving that closure into `child_spec/1` covers every host and lets the standalone path reuse it. A closure rather than a struct with a redacted `Inspect`: a fun is opaque to Erlang's `~p` as well. The fun is defined in `Bier`, the same hot-upgrade trade-off #194 accepted for `Bier.Application`.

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
git add lib/bier.ex lib/bier/application.ex test/bier/child_spec_secrets_test.exs CHANGELOG.md
git commit -m "fix(boot): keep an instance's options out of Bier.child_spec/1"
```

---

### Task 5: Require the db_connection that wraps the pool's options

**Decision: raise the bound** rather than document the gap. A host on an older lock gets the plain password in its pool's child spec, and nothing tells it.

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
git add lib/bier/config.ex test/bier/config_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(config): keep the ssl options out of the configuration's inspect output"
```

---

### Task 7: A bare `OPTIONS` with an `Origin` is not a CORS request

**Blocked on decision 17 of the [index](2026-12-01-open-bugs-index.md). Do not execute this task until it is answered.** Today the CORS plug gives a bare `OPTIONS` an `Access-Control-Allow-Origin` (`*` on an instance with no allow-list, the echoed origin otherwise), so a browser can read the answer. Upstream's middleware adds nothing, but its application then adds `Access-Control-Allow-Origin: *` itself (`respondInfo`). This task removes the plug's header and Bier's application adds none, so on its own it leaves a browser unable to read any `OPTIONS` answer, on every instance. It is only correct together with the `*` that decision 17 is about. If the answer is to add the `*`, add a step that sends it from the application's `OPTIONS` answer and tighten Steps 2 and 3 to assert it; if the answer is to leave it out, drop this task and keep only Step 4 (the #199 rename).

`Bier.Plugs.Cors.apply_cors/3` (`lib/bier/plugs/cors.ex:99-122`) gives every allowed-origin request that is not a preflight the actual-request headers, a bare `OPTIONS` included. wai-cors adds those only on a method other than `OPTIONS`. Two existing tests assert today's behavior and change with the fix. Upstream's application then answers with `Access-Control-Allow-Origin: *` of its own (`respondInfo`); Bier's does not, and this task does not add it, so the assertions below say "not the echoed origin" rather than "absent".

**Files:**
- Modify: `lib/bier/plugs/cors.ex:99-122` and its moduledoc (L36-L39)
- Modify: `lib/bier/plugs/vary.ex` (moduledoc L52-L58), `CHANGELOG.md`
- Test: `test/bier/review/cors_adversary_test.exs:288` (un-skip), `test/bier/cors_preflight_test.exs:117-138`, `test/bier/vary_origin_test.exs:98-104`

**Interfaces:**
- `Bier.Plugs.Cors.preflight?/1` keeps its meaning (`OPTIONS` with `Access-Control-Request-Method`); `Bier.Plugs.Vary` relies on it.

- [ ] **Step 1: Un-skip the adversary test.** Delete `@tag skip: "milmazz/bier#193"` at `test/bier/review/cors_adversary_test.exs:288`.

- [ ] **Step 2: Add the wildcard case** to the same `describe` in that file

```elixir
test "nor on an instance with no allow-list", %{open: open} do
  resp = request!(:options, open <> "/items", [{"origin", "http://anywhere.example"}])

  assert resp.status == 200
  assert Map.drop(cors_headers(resp), ["access-control-allow-origin"]) == %{}
  assert [_methods] = resp.headers["allow"]
end
```

- [ ] **Step 3: Correct the two tests that pin the old behavior**

`test/bier/cors_preflight_test.exs:131-138`, replace the last assertion:

```elixir
test "an OPTIONS that is not a preflight is the application's answer, with no CORS header of the middleware's",
     %{base: base} do
  resp = options!(base, "/items", [{"origin", @origin}])

  assert resp.status == 200
  assert [methods] = resp.headers["allow"]
  assert methods =~ "GET"
  refute resp.headers["access-control-allow-origin"] == [@origin]
  refute Map.has_key?(resp.headers, "access-control-allow-credentials")
  refute Map.has_key?(resp.headers, "access-control-expose-headers")
end
```

`test/bier/vary_origin_test.exs:98-104`: move the test into `describe "everything else keeps the bare v16 default"` as

```elixir
test "an OPTIONS that is not a preflight is not a CORS response", %{base: base} do
  resp = request!(:options, base, "/items", [{"origin", @allowed}])

  assert resp.status == 200
  refute resp.headers["access-control-allow-origin"] == [@allowed]
  assert vary(resp) == [@default]
end
```

- [ ] **Step 4: Say what the test at `cors_preflight_test.exs:117` checks** (#199). A refused preflight goes on to the application, so the origin does get the application's 404; the name claimed otherwise. Replace it with:

```elixir
test "an origin outside the allowlist gets the application's own answer for a function, with no CORS header",
     %{base: base} do
  resp = preflight!(base, "/rpc/sayhello", "POST", "http://elsewhere.example")

  assert resp.status == 404
  assert for({name, _} <- resp.headers, String.starts_with?(name, "access-control-"), do: name) == []
end
```

- [ ] **Step 5: Run the three files and watch four tests fail**

Run: `mix test test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs`
Expected: FAIL in the un-skipped test and the three from Steps 2 and 3, each on a header the CORS plug still adds (`access-control-allow-credentials`, `access-control-expose-headers`, or the echoed origin). The renamed test of Step 4 PASSES.

- [ ] **Step 6: Change `Bier.Plugs.Cors.apply_cors/3`** so the actual-request branch (`put_allow_origin/3` plus `Access-Control-Expose-Headers`) is taken only when `conn.method != "OPTIONS"`. An `OPTIONS` is then either a preflight the policy accepts or passed on untouched; a missing `Access-Control-Request-Method` falls into the existing last clause.

- [ ] **Step 7: Run the three files, then the conformance CORS cases**

Run: `mix test test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs` then `mix test --only area:config`
Expected: PASS; the CORS cases 1702, 1703, 1704, 1742 and 1743 are in that area (a case's area is the first segment of its `feature`).

- [ ] **Step 8: Docs and changelog**

- `Bier.Plugs.Cors` moduledoc: extend the "A preflight wai-cors does NOT accept" paragraph with the `OPTIONS` that names no method.
- `Bier.Plugs.Vary` moduledoc: a fourth bare case, the `OPTIONS` that is not a preflight.
- `CHANGELOG.md`: `### Fixed` citing #193; "Upgrading from 0.4": "**An `OPTIONS` with an `Origin` and no `Access-Control-Request-Method` is not a CORS request**: it gets the application's answer (`Allow`) without `Access-Control-Allow-Origin`, `-Credentials` or `-Expose-Headers`, and without `Origin` in `Vary`."

- [ ] **Step 9: Commit**

```bash
git add lib/bier/plugs/cors.ex lib/bier/plugs/vary.ex test/bier/review/cors_adversary_test.exs test/bier/cors_preflight_test.exs test/bier/vary_origin_test.exs CHANGELOG.md
git commit -m "fix(cors): leave an OPTIONS that names no requested method to the application"
```

---

### Task 8: The standalone server honors `PGSSLMODE`

libpq's environment variables "select default connection parameter values, which will be used … if no value is directly specified by the calling code", and `PGSSLMODE` "behaves the same as the sslmode connection parameter" (libpq documentation, "Environment Variables"). So `PGSSLMODE` applies only when `db-uri` names no `sslmode`, and a `db-uri` that names one wins whatever it names. Merging an `ssl: true` from the environment under the URI's options would get the second half wrong, since `sslmode=disable` yields no option today (`sslmode_opts/1`, `lib/bier/cli/config.ex:860-861`).

**Files:**
- Modify: `lib/bier/cli/config.ex:780-800` (`connection_opts/2`), `:841-861` (`uri_opts/1`, `query_opts/1`), `:867-884` (`conninfo_opts/1`)
- Modify: `docs/guides/configuration.md` (L196, L579-L599), `CHANGELOG.md`
- Test: `test/bier/review/pool_fallbacks_adversary_test.exs:26` (un-skip), `test/bier/cli/pool_connection_fallbacks_test.exs`

**Interfaces:**
- `Bier.CLI.Config.connection_opts(map(), map()) :: keyword()` keeps its signature. `ssl: true` is in the result when the effective mode (the `db-uri`'s `sslmode`, else `env["PGSSLMODE"]`) is `require`, `verify-ca` or `verify-full`; otherwise the result has no `:ssl` key at all, as `test/bier/cli/config_test.exs:285` requires. An empty `PGSSLMODE` counts as unset, like the other `PG*` variables.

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

- [ ] **Step 4: Implement in `lib/bier/cli/config.ex`.** Have the two `db-uri` parsers report the raw `sslmode` they found instead of translating it, and let `connection_opts/2` call `sslmode_opts/1` once on `uri_sslmode || env["PGSSLMODE"]`. Update `connection_opts/2`'s `@doc`.

- [ ] **Step 5: Run the CLI tests**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli`
Expected: PASS, "sslmode still reaches the pool" included.

- [ ] **Step 6: Docs and changelog**

- `docs/guides/configuration.md`: name `PGSSLMODE` in the `ssl` row (L196), in the list of variables (L580-L581) and in the `sslmode` paragraph (L592-L599), with the precedence.
- `CHANGELOG.md`: `### Fixed` citing #193; "Upgrading from 0.4": "**The standalone server reads `PGSSLMODE`** when `db-uri` names no `sslmode`. `require`, `verify-ca` and `verify-full` turn TLS on, with the verification `sslmode=` gets: a deployment that has the variable set and has been connecting in plaintext will now need a certificate the operating system trusts, or `sslmode=disable` in `db-uri`."

- [ ] **Step 7: Commit**

```bash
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

- [ ] **Step 3: Implement** in `put_default_database/1`, and correct the comment at L792-L794 to cover the database.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/review/pool_fallbacks_adversary_test.exs test/bier/cli/pool_connection_fallbacks_test.exs`
Expected: PASS; "a db-uri without a database name: both use the user name, as libpq does" unchanged.

- [ ] **Step 5: Docs and changelog**

- `docs/guides/configuration.md:579-590`: the application environment's `database` sits with its `hostname` and `port`, ahead of the user name.
- `CHANGELOG.md`, "Upgrading from 0.4", the bullet #194 omitted: "**The standalone server's pool resolves `db-uri` the way libpq does** (#184). What the value leaves out comes from `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER` and `PGPASSWORD`, and a missing database name is the user name. It used to be `localhost`, `5432` and the database `bier`, so a deployment whose `db-uri` names no database, or that has `PG*` variables set for another tool, can now reach a different database. Name the host, port and database in `db-uri` to pin them." Then a `### Fixed` entry for the application-env database, citing #195.

- [ ] **Step 6: Commit**

```bash
git add lib/bier/cli/config.ex test/bier/review/pool_fallbacks_adversary_test.exs docs/guides/configuration.md CHANGELOG.md
git commit -m "fix(cli): take the database from the application environment before the user name"
```

---

### Task 10: Both standalone connections are given one database when nothing names one (unverified in #195)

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

- [ ] **Step 3: Implement** the last resort in `put_default_database/1`.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/cli test/bier/application_test.exs test/bier/review/pool_fallbacks_adversary_test.exs`
Expected: PASS.

- [ ] **Step 5: Docs and changelog.** `docs/guides/configuration.md:585-590`: the `bier` default now reaches the configuration read as well, which is what makes "the two always reach the same database" true. `CHANGELOG.md` `### Fixed`, citing #195.

- [ ] **Step 6: Commit**

```bash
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

- [ ] **Step 3: Implement in `Bier.CLI.boot/2`.** Trap exits around `Bier.start_link(opts)`. On `{:ok, _pid}` restore the flag before sleeping, so that the instance going down later still ends the process through the link. On `{:error, reason}` call `emit("", ["Bier could not start: ", inspect(reason), "\n"], 1)`. `inspect/1`, not `Exception.format_exit/1`: the latter spreads the reason over several lines.

- [ ] **Step 4: Run the tests**

Run: `mix test test/bier/cli/boot_failure_test.exs test/bier/cli_test.exs`
Expected: PASS.

- [ ] **Step 5: Changelog.** `### Fixed`: "The `bier` executable reports a listener that cannot bind as one line on stderr and exits 1; it ended on an uncaught error (#195)."

- [ ] **Step 6: Commit**

```bash
git add lib/bier/cli.ex test/bier/cli/boot_failure_test.exs CHANGELOG.md
git commit -m "fix(cli): report a failed start as a fatal message instead of an uncaught exit"
```

---

## Before opening the pull request

- [ ] Run `mix test test/conformance/conformance_test.exs`. Expected: 0 failures, 5 excluded (855 passed).
- [ ] Run `mix precommit`. Expected: every gate passes.
- [ ] Confirm no `@tag skip: "milmazz/bier#193"` remains on the two tests this plan owns: `grep -n "bier#193" test/bier/review/cors_adversary_test.exs test/bier/review/pool_fallbacks_adversary_test.exs` prints nothing.
- [ ] In the pull request description, list the three decisions a maintainer may overrule (Task 2 error versus warning; Task 5 raising the bound; Task 6 hiding the whole `ssl` field), the `key_ops` finding of Task 3, and, for Tasks 10 and 11, whether each reproduced.
