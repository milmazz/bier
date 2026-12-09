# Contributing to Bier

Thanks for your interest in Bier! This guide collects the project-specific
rules that are easy to trip over; the [README](README.md) covers the
architecture and [`docs/CONFORMANCE_IMPL.md`][conformance-impl] covers the
conformance build in depth.

Everything below assumes a git checkout — several files it refers to
(`mise.toml`, `spec/`, `docs/CONFORMANCE_IMPL.md`) are repository-only and are
not part of the published package or documentation.

[conformance-impl]: https://github.com/milmazz/bier/blob/main/docs/CONFORMANCE_IMPL.md

## Toolchain

Elixir/OTP versions are pinned in `mise.toml` (Elixir 1.20 / OTP 29), matching
CI. `mix.exs` declares the lower bound at `~> 1.18`. With
[mise](https://mise.jdx.dev) installed:

```sh
mise install
mix deps.get
git submodule update --init   # fetch the spec/ conformance submodule
```

A local PostgreSQL (17+), reachable at `localhost:5432` by default, is
required for the test suite. The PostGIS extension must be installed as
well — the fixture chain's `spec/fixtures/04_postgis.sql` depends on it (CI
uses the `postgis/postgis` images). Connection parameters come from the
standard `PG*` environment variables (`PGHOST`, `PGPORT`, `PGDATABASE`,
`PGUSER`, `PGPASSWORD`), which default to `localhost`, `5432`, a database
named `bier_test` and your own user name. The fixture loader, the
conformance instances and the CLI conformance cases all read the same
variables, so a run can be pointed at another database
(`PGDATABASE=bier_test_b mix test`) or another server.

To run the suite from two checkouts at the same time, give each its
own **server** (`PGPORT`): a separate database on one server keeps the
fixture data apart, but not the rest. The suite drops and recreates roles
with fixed names (`postgrest_test_*`, `bier_db_settings_test_role`, the CLI
cases' own), which belong to the whole server, and its replication slots
and connections count against server-wide limits. With the Docker recipe
below, that is a second container with its own `--name` and host port
(`-p 5433:5432`, then `PGPORT=5433`).

The WAL change-feed tests (`test/bier/wal/`) additionally need
`wal_level=logical` on that instance — it defaults to `replica` and cannot
be changed without a restart:

```sh
psql -c "ALTER SYSTEM SET wal_level = logical;"
pg_ctl restart   # or: brew services restart postgresql / systemctl restart postgresql
```

CI does the same on its `postgres` service container: an `ALTER SYSTEM`
followed by a restart, before the suite runs (see
`.github/workflows/elixir.yml`).

If you would rather not install PostgreSQL and PostGIS locally, the image CI
uses runs the whole suite, with logical WAL passed as a server flag:

```sh
docker run -d --name bier-test-pg -p 5432:5432 \
  -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres \
  postgis/postgis:17-3.5 -c wal_level=logical

PGHOST=localhost PGPORT=5432 PGUSER=postgres PGPASSWORD=postgres mix test
```

CI runs the same suite on PostgreSQL 17 to 19; the other versions are the
same image under a `<postgres>-<postgis>` tag (`18-3.6`, `19-3.7`).

The image is published for `linux/amd64` only; on an Apple Silicon Mac add
`--platform linux/amd64` to `docker run`, and expect the suite to take
roughly twice as long under emulation.

## Running the suite

```sh
mix test                                  # loads the fixture DB, runs everything
mix test test/path/to/file_test.exs:LINE  # a single test
mix test --only area:operators            # one conformance area
```

`mix test` is aliased to `["bier.fixtures.load", "test"]`: it force-drops
(terminating every session still attached, including one you have open in
`psql`) and recreates the test database (`bier_test`, or `PGDATABASE`) and
runs the `spec/` submodule's
numbered fixture chain (`spec/fixtures/01_roles.sql` through
`07_analyze.sql`) before running, so it is always safe to re-run.

## The golden rule: `test/**` and `spec/**` are frozen

The conformance suite (860 cases in `spec/`, executed by
`test/conformance/conformance_test.exs`) encodes real PostgREST v16.6
behavior, with each case citing its upstream source. It is **ground truth**:

* Fix `lib/` to match the cases — never edit `test/**` or `spec/**`.
* If a case looks wrong, re-check the cited PostgREST source before assuming
  the test is at fault.

`spec/` is a git submodule of
[`milmazz/postgrest-conformance`](https://github.com/milmazz/postgrest-conformance),
so the freeze above is absolute here: there is no in-repo escape hatch for it
at all. Case/behavior changes and fixture edits happen **upstream**, in that
repo, through its own reviewed process — never as part of a bier PR.

## Generated code

`lib/bier/query_parser.ex` is **generated** from its
`lib/bier/query_parser.ex.exs` template. Edit the template, run
`mix gen.parsers`, and commit both the template and the regenerated `.ex`.
Never edit the generated `.ex` directly. Credo analyzes the template
(the file you edit) but skips the generated output.

## Before you push

Run all of CI's gates with one command:

```sh
mix precommit
```

It is an alias (see `mix.exs`) for the individual gates, in order:

```sh
mix deps.unlock --check-unused
mix format --check-formatted
mix hex.audit
mix compile --warnings-as-errors
mix credo --strict
mix docs --warnings-as-errors
mix test --warnings-as-errors
```

CI runs the same steps individually (not the alias) so each gate reports its
result separately. The test step is `mix test --warnings-as-errors` with no tolerated
baseline: the suite passes today, and any failure, or any compiler warning in
the test files, fails the job.

## Style

* `mix format` settles formatting arguments; Credo (`.credo.exs`) settles the
  rest. Both run in CI.
* Serialize JSON through `Bier.json_library()`, never by calling a JSON
  module directly, so host applications can swap the encoder.
* New error shapes belong in `Bier.Plugs.FallbackController` as additional
  `call/2` clauses, not inline in the controllers.
* Public modules carry a `@moduledoc` explaining *why* the module exists and
  which PostgREST behavior it mirrors; keep that bar for new code.
