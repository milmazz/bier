# Realtime Follow-ups (events endpoint and WAL consumer) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close what the review of #194 left open in the realtime feature: a subscriber that can lose the epoch of its cursors, a slot-retry message that is not tied to the timer that sent it, restart damping that stops at five seconds, an acknowledged LSN one byte past the server's, and four test gaps.

**Architecture:** No new process and no new client-visible frame. The consumer puts the epoch into every reset it sends and the Buffer publishes it as the value of its own `Bier.Registry` entry, so a subscriber never makes a call to learn it. The slot retry carries a token. Damping becomes a minimum interval between stream starts instead of a delay that a five-second lifetime switches off. The acknowledged LSN changes only if a test on a live slot shows that the server records a flushed position other than the one it sent; a manual fast shutdown of a throwaway server decides only what the changelog says about shutdown.

**Tech Stack:** Elixir 1.20 / OTP 29, Postgrex 0.23.0 (`Postgrex.ReplicationConnection`), Bandit, ExUnit against PostgreSQL 15–18 with `wal_level=logical`.

**Spec:** GitHub issues in `milmazz/bier`: #197 (all), #193 (section "Realtime (from reading; no test)" only), #199 (the in-flight broadcast filter, the epoch re-read on `stream_restarted`, restart damping on PostgreSQL 18+, the `keepalive_reuse_test.exs:52` timing). Read each with `gh issue view <n>`. Also read the comment on #185 (`gh issue view 185 --comments`): its five questions and its "Not done" / "Reported only" items are **not** decided here. The documented contract is `docs/guides/realtime_events.md`.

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
- Commits are conventional (`fix(wal): …`, `fix(events): …`, `test: …`, `docs: …`), one per task, and signed (the SSH signing key must be loaded in the agent).
- One branch and one pull request per plan.

## Review Focus

Conditions the issues imply but do not name. Each has its test in the task that owns the code.

- **A server (or a proxy in front of it) that reports no usable system identifier and timeline.** The reset then carries `nil`; a connected subscriber keeps streaming, with `id:`s that have no `@…` suffix, and does not crash. Test in Task 1.
- **A subscriber that registers while the Buffer is between a crash and its restart** (no Buffer registered). Reading the epoch answers "unknown" instead of exiting; the restart's own reset then supplies it. Test in Task 1.
- **A real consumer restart, end to end.** The consumer forgets its epoch on every connect; the reset a registered process receives must carry the server's actual `{system_id, timeline}`, not the forgotten `nil`. Test in Task 1.
- **A slot creation that fails after the retry fired** (`max_replication_slots` exhausted while the feed restarts). The fired token is spent: replaying it does nothing, and the new retry has a new one. Test in Task 2.
- **A database outage that outlasts the pending wait.** On reconnect the slot is created at once; the wait is a deadline, not a duration that starts over on every reconnect. Test in Task 3.

---

## Before the first task

- Branch `fix/realtime-followups` from `main`. `ssh-add -l` lists the signing key. `git submodule update --init` has run.
- Line numbers are as of `main` at `c7df69d`. Dependencies were read at the locked versions (`deps/postgrex` 0.23.0).
- Every `mix test …` command reloads the fixture database first (the `mix test` alias), so run one at a time, against a PostgreSQL with `wal_level=logical`. The suite finds it through the `PG*` variables `Bier.ConformanceServer.base_opts/0` reads (`PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD`, `PGDATABASE`): `PGHOST=… PGPORT=… PGUSER=… PGPASSWORD=… mix test <path>`.
- Run `mix format` before every commit. Several snippets below are wider than the formatter's line limit once they sit inside a module, and `format --check-formatted` is a gate of `mix precommit`: left to the end, it fails after the per-task commits are made.
- **What a task's brief must carry.** A task is executed from its own text, the Global Constraints and this section. Where it leans on another section of this plan, the line "Brief" under its heading names it: hand those sections to the executor too.
- No file is shared with the other four plans except `CHANGELOG.md`. Task 1 adds one bullet under `### Fixed` of `## Unreleased`, `- **Realtime, the follow-ups** (#197). …`; Tasks 3 and 4 append their sentence to it. Task 1 also adds a bullet under `### Added`. Task 3 also adds a bullet to "Upgrading from 0.4" and edits one sentence of the existing `- **Realtime** (#185).` bullet under `### Fixed`.
- **PostgreSQL versions.** CI runs 15, 16, 17 and 18. Existing tests that need one version ask the server while the module compiles and tag the test, so it reports as skipped and never as green with nothing asserted: a `Postgrex.start_link/1` probe, `SELECT current_setting('server_version_num')::int`, then `@tag skip: <reason string or false>` (`test/bier/wal/stream_failure_backoff_test.exs:84-97`, `test/bier/wal/authorize_lock_free_test.exs`). **No test in this plan needs that**: Task 3's integration test kills the walsender, which ends a stream on every version, and Task 5's test makes no write after the publication is dropped, so the stream does not fail on any version. The existing drop-the-publication test stays as it is, skipped on 18+.
- `test/support/sse_test_client.ex` and `test/support/wal_test_helpers.ex` are frozen: use `recv_until/4`, `wait_until/2`, `streaming_slots/2`, `wait_wal_streaming/2`, do not change them.

## What reading settled

1. **`{:bier_wal_reset, …}` has one sender and one receiver.** `Bier.Wal.Consumer` sends it from three places (`consumer.ex:283-284` `"stream_restarted"`, `:462-468` `"transaction_too_large"`, `:514-520` `"history_evicted"`); `Bier.Events` receives it in `loop/6` (`events.ex:601`) and `drain/0` (`:804`). `Bier.Wal.Buffer` sends no message; the reset a *resuming* client gets is the return value of `Buffer.replay_after/5`, not this message. The epoch is read in two places, both through `wal_epoch/2` (`events.ex:443-449`): at registration (`:348`) and on `stream_restarted` (`:640-643`).
2. **The message never leaves the node.** `Bier.Events.Registry` is a local `Registry` and the consumer sends to the pids it returns. Sender and receivers therefore always run the same release, and a rolling deploy across nodes cannot mix shapes (what crosses nodes is the cursor, whose format this plan does not touch). The one way to mix them is a hot code upgrade inside a running node, which Bier does not ship (no appup): a subscriber still in the old `loop/6` would leave a new-shape reset unmatched in its mailbox. So no compatibility clause for the old shape is kept.
3. **Postgrex and the retry timer.** A message Postgrex does not know reaches the consumer's `handle_info/2` (`replication_connection.ex:588-598`). A `{:query, …}` returned from it runs `Protocol.handle_simple(query, opts, s.protocol)` (`:734-735`); with the database down `s.protocol` is `nil` (`:544-547`, until the next successful `Protocol.connect/1`) and `handle_simple/3`'s head (`protocol.ex:1279`, `%{buffer: buffer} = s`) does not match: the process crashes. On a streaming connection the same return only logs `received query while stream is already in progress` (`:747-748`). **What could not be confirmed:** that a stale `:bier_wal_retry_slot` can exist. The socket is passive outside a stream (`protocol.ex:10`; `Protocol.checkin/1` is called only at `replication_connection.ex:633` and `:693`), so while a retry timer is pending nothing delivers a disconnect: a lost connection is found by the retry's own query, by which time `retry_timer` is already `nil`. Task 2 is therefore an invariant made explicit (the code comment at `consumer.ex:230-232` already claims it), not a reproduced outage, and its tests are at callback level.
4. **The standby status update.** PostgreSQL's protocol documentation ("Streaming Replication Protocol", `protocol-replication.html`) defines the keepalive's position as "The current end of WAL on the server" and each of the reply's three positions as "The location of the last WAL byte + 1" (received / flushed / applied). Both are end pointers, so the value to send back is `wal_end` itself; `wal_end + 1` is one byte past it. `WalSndDone` (`src/backend/replication/walsender.c`, `REL_17_STABLE`) lets a walsender exit at shutdown only when `WalSndCaughtUp && sentPtr == replicatedPtr && !pq_is_send_pending()`, and `WalSndKeepalive` sends `sentPtr`. The `+ 1` comes from the example in Postgrex's own documentation (`replication_connection.ex:98`). Nothing here was run. Two things are therefore still predictions, and Task 4 checks them in this order: that the server records a flushed position one byte past the one it sent (a test on a live slot, which decides the code change), and that a fast shutdown waits because of it (a manual check on a throwaway server, which decides one changelog sentence).
5. **A dropped publication on PostgreSQL 18+.** `LoadPublications` (`src/backend/replication/pgoutput/pgoutput.c`, `REL_18_STABLE`) skips a missing publication with `WARNING: skipped loading publication "…"`. The walsender sends that to the client as a NoticeResponse, and Postgrex's copy loop discards every message it does not name (`protocol.ex:1384`), so the consumer cannot see it. The one detection that exists is the schema reload: `Bier.Wal.notify_recheck/1` re-runs `Bier.Wal.Authorize.columns/4`, which finds no publication and revokes. See Task 5 and "Not planned".
6. **#197's suggested damping rule does not fix its own example.** "Clear the backoff only when the stream outlived `max(5s, 2 × current backoff)`": a feed that fails every six seconds never has a backoff to double, because a six-second stream already clears it. Task 3 uses a different rule.

---

### Task 1: A reset names the epoch, and the epoch is read without a call

Covers #197 "a subscriber silently loses the epoch if the Buffer call fails" and #199 "the live epoch re-read on `stream_restarted` has no test".

**Brief:** Global Constraints, "Before the first task", "What reading settled" items 1 and 2, and the first three bullets of "Review Focus".

Two decisions. (a) **Every** reset carries the epoch, not only `stream_restarted`: one shape, one `receive` clause, and a test that refutes "any reset" keeps meaning that. (b) At registration the subscriber still needs the epoch once, before any reset. It reads it from the Buffer's `Bier.Registry` entry, a lock-free lookup that cannot time out. The lookup finds nothing only while no Buffer is registered, and then either the feed was given up on (the subscriber is closed by the `feed_stopped?/1` check that follows, `events.ex:362`) or the Buffer is being restarted, the consumer with it (`:rest_for_one`), and the restart's reset brings the epoch before any event of the new stream. The cursor format is unchanged, so #185's question 5 is not touched.

**Files:**
- Modify: `lib/bier/registry.ex` (two functions)
- Modify: `lib/bier/wal/buffer.ex` — `epoch/1` (78), `init/1` (147-165), `handle_call({:new_generation, epoch}, …)` (168-182), delete `handle_call(:epoch, …)` (185)
- Modify: `lib/bier/wal/consumer.ex` — the three sends (283-284, 462-468, 514-520)
- Modify: `lib/bier/events.ex` — comment (340-343), `wal_epoch/2` (443-449), `loop/6` (601-602), `deliver_reset/7` (629-652), `drain/0` (804)
- Modify: `CHANGELOG.md`
- Test: `test/bier/wal/consumer_epoch_test.exs`, `test/bier/wal/buffer_epoch_test.exs`, `test/bier/wal/cursor_epoch_http_test.exs`, and the old-shape assertions listed in Step 7

**Interfaces:**
- Produces: `{:bier_wal_reset, reason :: String.t(), epoch :: Bier.Wal.Cursor.epoch()}`, the only reset message. `reason` is `"stream_restarted"`, `"transaction_too_large"` or `"history_evicted"`; `epoch` is the consumer's `state.epoch` at the time it sends.
- Produces: `Bier.Wal.Buffer.epoch(name) :: Bier.Wal.Cursor.epoch()`. Never exits; `nil` when the epoch is unknown or no Buffer is registered.
- Produces: `Bier.Registry.fetch_value(Bier.name(), role()) :: {:ok, value()} | :error` and `Bier.Registry.put_value(Bier.name(), role(), value()) :: :ok` (the caller must be the process registered under that key).

- [ ] **Step 1: Write the failing tests**

`test/bier/wal/consumer_epoch_test.exs`:

```elixir
test "a restart is announced with the epoch of the new stream", %{name: name, state: state} do
  :ok = Bier.Events.Registry.register_table(name, {"api", "orders"}, nil)
  {:query, _sql, connected} = Consumer.handle_connect(state)
  {:query, _sql, identified} = Consumer.handle_result(identified("3"), connected)
  {:stream, _sql, [], _streaming} = Consumer.handle_result([%Postgrex.Result{}], identified)

  assert_received {:bier_wal_reset, "stream_restarted", {7_412_345_678_901_234_567, 3}}
end
```

`test/bier/wal/buffer_epoch_test.exs`:

```elixir
test "the epoch is read without asking the Buffer process" do
  name = start!()
  Buffer.new_generation(name, {7, 3})
  buffer = Bier.Registry.whereis(name, Buffer)
  :sys.suspend(buffer)

  try do
    assert Buffer.epoch(name) == {7, 3}
  after
    :sys.resume(buffer)
  end
end

test "with no Buffer registered the epoch reads as unknown" do
  assert Buffer.epoch(:"buffer_epoch_absent_#{System.unique_integer([:positive])}") == nil
end
```

`test/bier/wal/cursor_epoch_http_test.exs`: return `name: name` from `setup`, and add the helper and three tests below. The helper waits for the setup's own (closed) subscriber to be gone first, so the pid it returns is the new connection's. That subscriber only notices its socket is closed when a heartbeat write fails (two heartbeats of 50 ms, from reading), so the wait gets the 500 retries `wait_wal_streaming/2` uses, not `wait_until/1`'s one second.

```elixir
# Table subscribers of the instance other than `others`.
defp subscribers(name, others), do: Bier.Events.Registry.table_subscribers(name) -- others

defp subscribe(port, name, others \\ []) do
  SSETestClient.wait_until(fn -> subscribers(name, others) == [] end, 500)
  sock = SSETestClient.connect_sse(port, "/events?table=orders")
  SSETestClient.recv_until(sock, ~r/: connected/)
  SSETestClient.wait_until(fn -> subscribers(name, others) != [] end)
  [subscriber] = subscribers(name, others)
  {sock, subscriber}
end

defp id_of(raw), do: Regex.run(~r/id: ([^\n]+)\n/, raw) |> List.last()

test "a reset on another epoch changes a connected subscriber's ids", ctx do
  {sock, subscriber} = subscribe(ctx.port, ctx.name)

  # Straight to the subscriber: the Buffer still holds the server's real
  # epoch, so only the message can have supplied this one.
  send(subscriber, {:bier_wal_reset, "stream_restarted", {42, 7}})
  insert(ctx.db, "third")
  raw = SSETestClient.recv_until(sock, ~r/"note":"third"/)

  assert raw =~ ~s(event: bier:reset\ndata: {"reason":"stream_restarted"})
  assert String.ends_with?(id_of(raw), "@42:7")
end

test "a reset that names no epoch leaves the ids without one", ctx do
  {sock, subscriber} = subscribe(ctx.port, ctx.name)

  send(subscriber, {:bier_wal_reset, "stream_restarted", nil})
  insert(ctx.db, "third")
  raw = SSETestClient.recv_until(sock, ~r/"note":"third"/)

  assert raw =~ "event: bier:reset"
  refute id_of(raw) =~ "@"
end

test "a subscriber that connects while the Buffer cannot answer still names the epoch", ctx do
  table = {@schema, "orders"}
  SSETestClient.wait_until(fn -> subscribers(ctx.name, []) == [] end, 500)
  :ok = Bier.Events.Registry.register_table(ctx.name, table, nil)
  insert(ctx.db, "captured")
  assert_receive {:bier_wal_event, ^table, _cursor, %{kind: :insert}} = event, 5_000

  buffer = Bier.Registry.whereis(ctx.name, Bier.Wal.Buffer)
  :sys.suspend(buffer)

  raw =
    try do
      {sock, subscriber} = subscribe(ctx.port, ctx.name, [self()])
      send(subscriber, event)
      SSETestClient.recv_until(sock, ~r/id: [^\n]+\n/, "", 2_000)
    after
      :sys.resume(buffer)
    end

  [_position, epoch] = String.split(ctx.id, "@")
  assert String.ends_with?(id_of(raw), "@" <> epoch)
end
```

- [ ] **Step 2: Run them and watch each fail**

Run: `mix test test/bier/wal/consumer_epoch_test.exs test/bier/wal/buffer_epoch_test.exs test/bier/wal/cursor_epoch_http_test.exs`

Expected, on unmodified code:
- consumer test: no message matches; the mailbox holds `{:bier_wal_reset, "stream_restarted"}`.
- first Buffer test: `(exit) … {:timeout, {GenServer, :call, …}}` after five seconds. Second: `(exit) … :noproc`.
- the two reset tests: no `bier:reset` frame (the subscriber does not match the message) and an `id:` ending in the server's real epoch.
- the suspended-Buffer test: `recv_until` flunks after 2,000 ms with no `id:` line; the subscriber is still inside `Buffer.epoch/1`.

- [ ] **Step 3: Add `fetch_value/2` and `put_value/3` to `Bier.Registry`**

`fetch_value/2` is `Registry.lookup/2` on the key `via/2` builds; `put_value/3` is `Registry.update_value/3` and returns `:ok`. Both need a `@doc` (`docs --warnings-as-errors`).

- [ ] **Step 4: Publish the epoch from the Buffer**

In `lib/bier/wal/buffer.ex`: `init/1` keeps `name: conf.name` in its state; `handle_call({:new_generation, epoch}, …)` calls `Bier.Registry.put_value(state.name, __MODULE__, epoch)` before it replies, so the value is in place before the consumer sends its reset; `epoch/1` becomes `fetch_value/2` mapped to the epoch or `nil`. Delete the `:epoch` call clause. `state.epoch` stays: `other_epoch?/2` reads it.

- [ ] **Step 5: Send the epoch with every reset**

In `lib/bier/wal/consumer.ex`, the three sends become `{:bier_wal_reset, "stream_restarted", state.epoch}`, `{:bier_wal_reset, "transaction_too_large", state.epoch}` and `{:bier_wal_reset, "history_evicted", state.epoch}`.

- [ ] **Step 6: Take the epoch from the message in `Bier.Events`**

- `loop/6`: the clause is `{:bier_wal_reset, reset_reason, epoch}` and passes `%{sub | epoch: epoch}` on, for every reason. No clause for the two-element shape remains.
- `deliver_reset/7`: no Buffer read; it writes the frame and loops.
- `wal_epoch/2`: the second clause is `Buffer.epoch(name)` with no `catch`.
- `drain/0`: `{:bier_wal_reset, _reason, _epoch}`.
- Rewrite the comments at 340-343 and 629-636 to say where the epoch now comes from.

- [ ] **Step 7: Move the existing assertions to the new shape**

A pattern left in the old shape does not fail: a `refute` passes for the wrong reason and an `assert_receive` times out. Change each:

| File | Lines | New pattern |
|---|---|---|
| `test/bier/wal/consumer_stream_retry_test.exs` | 121, 129 | `{:bier_wal_reset, "stream_restarted", _epoch}` |
| same | 122, 126, 130 | `{:bier_wal_reset, _reason, _epoch}` |
| `test/bier/wal/consumer_slot_retry_test.exs` | 36 | `{:bier_wal_reset, _reason, _epoch}` |
| `test/bier/wal/consumer_drop_guard_test.exs` | 44 | `{:bier_wal_reset, "transaction_too_large", nil}` |
| `test/bier/wal/consumer_test.exs` | 112 | `{:bier_wal_reset, "stream_restarted", {_system_id, _timeline}}` |
| same | 137 | `{:bier_wal_reset, "transaction_too_large", _epoch}` |
| `test/bier/wal/supervision_test.exs` | 124 | `{:bier_wal_reset, "stream_restarted", {_system_id, _timeline}}` |
| same | 260 | `{:bier_wal_reset, _reason, _epoch}` |
| `test/bier/wal/stream_failure_backoff_test.exs` | 71, 111 | `{:bier_wal_reset, "stream_restarted", _epoch}` |

The two `{_system_id, _timeline}` patterns are the Review Focus test for a real restart: a `nil` epoch fails them.

- [ ] **Step 8: Run the realtime tests**

Run: `mix test test/bier/wal test/bier/events test/bier/events_http_test.exs test/bier/events_stream_test.exs`
Expected: PASS, including `Bier.Wal.EventsHttpTest` "a transaction beyond events_max_tx_events resets the live stream…", which sends a non-restart reset through the new shape end to end.

- [ ] **Step 9: `CHANGELOG.md`**

Add under `### Fixed` of `## Unreleased`: `- **Realtime, the follow-ups** (#197). A table subscriber that connected while the ring buffer was slow to answer issued `id:`s without the cluster and timeline until the next restart; the epoch now travels with every reset and is read without a call.`

`Bier.Registry` is a documented module and Step 3 gives both new functions a `@doc`, so they are public API. Add under `### Added` of `## Unreleased`: `- `Bier.Registry.fetch_value/2` and `Bier.Registry.put_value/3` read and replace the value stored with an instance-scoped process's registry entry (#197).` (If the maintainer would rather keep them internal, they get `@doc false` in Step 3 and this bullet is left out; say which in the pull request description.)

- [ ] **Step 10: Commit**

Run `mix format` first.

```bash
git add lib/bier/registry.ex lib/bier/wal/buffer.ex lib/bier/wal/consumer.ex lib/bier/events.ex test/bier/wal CHANGELOG.md
git commit -m "fix(events): carry the epoch in every reset and read it without a call"
```

---

### Task 2: A slot retry is honored only by the timer that sent it

Covers #197 "a retry timer that has already fired survives the disconnect" and the same observation in #193. See "What reading settled", item 3, for what is and is not established.

**Brief:** Global Constraints, "Before the first task", "What reading settled" item 3, and the fourth bullet of "Review Focus".

**Files:**
- Modify: `lib/bier/wal/consumer.ex` — `init/1` (101), `schedule_slot_retry/2` (233-236), `cancel_slot_retry/1` (238-239), `handle_info/2` (333-334), comment (230-232)
- Test: `test/bier/wal/consumer_slot_retry_test.exs`, `test/bier/wal/consumer_stream_retry_test.exs`

**Interfaces:**
- Produces: the retry message `{:bier_wal_retry_slot, token :: reference()}`, with `token = make_ref()` per timer.
- Produces: state field `retry_timer :: nil | {timer :: reference(), token :: reference()}`. Task 3 reads the timer with `Process.read_timer/1`.

- [ ] **Step 1: Write the failing tests** in `test/bier/wal/consumer_slot_retry_test.exs`

The first two bind whatever the timer delivers, so they fail on today's code for the behavior, not for the message's shape.

```elixir
defp fire_retry(%{retry_timer: {_timer, token}} = state),
  do: Consumer.handle_info({:bier_wal_retry_slot, token}, state)

test "a retry that fired before the connection was lost is ignored while it is down", %{state: state} do
  {:noreply, failed} = Consumer.handle_result(%Postgrex.Error{message: "out of slots"}, state)
  assert_receive stale, 2_000

  # The connection is lost with that message still unhandled. Postgrex has no
  # connection now: a {:query, …} from here crashes it (protocol.ex:1279).
  {:noreply, down} = Consumer.handle_disconnect(failed)
  assert {:noreply, ^down} = Consumer.handle_info(stale, down)
end

test "a retry left over from the previous connection does not replace the new one", %{state: state} do
  {:noreply, failed} = Consumer.handle_result(%Postgrex.Error{message: "out of slots"}, state)
  assert_receive stale, 2_000

  {:noreply, down} = Consumer.handle_disconnect(failed)
  {:query, "IDENTIFY_SYSTEM", up} = Consumer.handle_connect(down)
  {:noreply, pending} = Consumer.handle_result(%Postgrex.Error{message: "still"}, up)

  assert {:noreply, ^pending} = Consumer.handle_info(stale, pending)
  assert {:query, sql, _state} = fire_retry(pending)
  assert sql =~ "CREATE_REPLICATION_SLOT"
end

test "a token is honored once", %{state: state} do
  {:noreply, failed} = Consumer.handle_result(%Postgrex.Error{message: "out of slots"}, state)
  {_timer, token} = failed.retry_timer

  assert {:query, _sql, asked} = Consumer.handle_info({:bier_wal_retry_slot, token}, failed)
  assert asked.retry_timer == nil
  assert {:noreply, ^asked} = Consumer.handle_info({:bier_wal_retry_slot, token}, asked)

  {:noreply, again} = Consumer.handle_result(%Postgrex.Error{message: "still"}, asked)
  assert {_timer, fresh} = again.retry_timer
  assert fresh != token
  assert {:noreply, ^again} = Consumer.handle_info({:bier_wal_retry_slot, token}, again)
end
```

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/wal/consumer_slot_retry_test.exs`
Expected: the first two fail with the right-hand side `{:query, "CREATE_REPLICATION_SLOT bier_… TEMPORARY LOGICAL pgoutput NOEXPORT_SNAPSHOT", %{…}}`: the stale message asks for a slot. The third fails on `{_timer, token} = failed.retry_timer` (the field is a bare timer reference).

- [ ] **Step 3: Tag the retry in `lib/bier/wal/consumer.ex`**

- `schedule_slot_retry(state, backoff) :: state`: cancels any pending retry, then stores `{Process.send_after(self(), {:bier_wal_retry_slot, token}, backoff), token}`.
- `cancel_slot_retry/1`: matches `%{retry_timer: {timer, _token}}`.
- `handle_info({:bier_wal_retry_slot, token}, %{retry_timer: {_timer, token}} = state)` creates the slot with `retry_timer: nil`. Every other message, including a `{:bier_wal_retry_slot, _}` whose token is not the pending one and the old bare atom, falls to the existing catch-all `{:noreply, state}`.
- Rewrite the comment at 230-232: `Process.cancel_timer/1` does not take back a message already delivered; the token is what makes a late one harmless.

- [ ] **Step 4: Move the existing tests to the new message**

- `consumer_slot_retry_test.exs:43`: `assert_receive {:bier_wal_retry_slot, _token}, 2_000`.
- `consumer_slot_retry_test.exs:51-61` ("each retry mints a fresh slot name") calls `handle_info/2` on a state with no retry pending, which is now ignored. Reach each retry through a failed creation instead: `Consumer.handle_result(%Postgrex.Error{message: "x"}, state)` then `fire_retry/1`, twice; the assertions on `slot` and the SQL stay.
- `consumer_stream_retry_test.exs`: add the same `fire_retry/1`; lines 82, 88, 90, 102, 125 become `fire_retry(<that state>)`; lines 79, 81, 141, 142 match `{:bier_wal_retry_slot, _token}`.

- [ ] **Step 5: Run the callback tests**

Run: `mix test test/bier/wal/consumer_slot_retry_test.exs test/bier/wal/consumer_stream_retry_test.exs test/bier/wal/consumer_epoch_test.exs`
Expected: PASS.

- [ ] **Step 6: Commit** (no `CHANGELOG.md` entry: nothing a client or operator can observe changes)

Run `mix format` first.

```bash
git add lib/bier/wal/consumer.ex test/bier/wal/consumer_slot_retry_test.exs test/bier/wal/consumer_stream_retry_test.exs
git commit -m "fix(wal): honor a slot retry only from the timer that is pending"
```

---

### Task 3: Streams are kept apart by an interval, not delayed below five seconds

Covers #197 "restart damping is all-or-nothing at five seconds" and #199 "restart damping has no integration test on PostgreSQL 18+".

**Brief:** Global Constraints, "Before the first task", "What reading settled" item 6, the last bullet of "Review Focus", and the "Interfaces" blocks of Tasks 1 and 2 (the reset's shape, the `retry_timer` field, and `fire_retry/1`, which Task 2 added to `consumer_stream_retry_test.exs`).

**The rule.** `stream_backoff` becomes the minimum interval between the start of one stream and the start of the next.

1. When a stream that had started ends after living `L` ms: if `L >= 60_000`, `stream_backoff` and `stream_not_before` are cleared (`nil`). Otherwise `stream_backoff = next_backoff(stream_backoff)` (unchanged function: 500, then double, capped at 30,000, less a random 1..20%) and `stream_not_before = stream_started_at + stream_backoff`.
2. When the connection is lost with no stream running, both stand.
3. After each connect, once the epoch is known: `wait = stream_not_before - now`. If there is no `stream_not_before` or `wait <= 0`, the slot is created at once; otherwise the retry is scheduled in `wait` ms.

`@stable_stream_ms` becomes `60_000` (twice the ceiling: at that lifetime the wait is already zero for every interval, so clearing changes no delay, only ends the escalation).

One stream's end, by the interval in force before it and how long it lived:

| Interval before | Lived | Interval after | Wait before the next slot | Today |
|---|---|---|---|---|
| none | 0.2 s | 500 | 300 ms | 500 ms |
| none | 6 s | 500 | 0 | 0, and nothing remembered |
| 500 | 0.2 s | 800–999 | 600–799 ms | 800–999 ms |
| 20,000 | 6 s | 24,000–29,999 | 18,000–23,999 ms | 0, interval cleared |
| 20,000 | 45 s | 24,000–29,999 | 0 | 0, interval cleared |
| 20,000 | 60 s | none | 0 | 0, interval cleared |
| any, no stream had started | — | unchanged | what is left of the wait | the whole delay again |

A feed that keeps failing with the same lifetime settles at:

| Fails after | Today: one `stream_restarted` every | New: one every |
|---|---|---|
| 1 s | 25–31 s | 24–30 s |
| 6 s | 6 s | 24–30 s (reached at the 7th to 10th failure) |
| 29 s | 29 s | 29–30 s |
| 45 s | 45 s | 45 s |
| 61 s | 61 s | 61 s |

So a slower failure never restarts more often than a faster one. The interval after the n-th consecutive short stream is at least 500, 800, 1,280, 2,048, 3,277, 5,244, 8,391, 13,426, 21,482, 24,000 ms.

Each stream that starts still announces itself once. Whether that should be one reset per outage instead is #185's question 1 and is not decided here; if it is answered the other way, the announcement in `handle_result/2` changes and this rule stands. While a feed waits, `GET /ready/wal` keeps answering 200, as the guide already says; #185 lists that under "Reported only" and this task does not change it.

What a crash forgets: `stream_backoff` and `stream_not_before` are fields of the consumer's state. Postgrex keeps that state across a reconnect (`reconnect_or_stop/4`, `replication_connection.ex:763-781`), which is what the rule rests on. A crash of the consumer, or of the Buffer (`:rest_for_one` restarts the consumer with it), starts a process that knows neither, and its first stream starts at once. That path is bounded only by `Bier.Wal.Supervisor`'s budget (five restarts in thirty seconds, `lib/bier/wal/supervisor.ex:48-49`): a feed that crashes less often than that is restarted, with a reset for every subscriber, on every crash. That is so today and this task does not change it.

**Files:**
- Modify: `lib/bier/wal/consumer.ex` — `@stable_stream_ms` and its comment (46-51), `init/1` (96-101), `identified/1` (138-151), the comment above `handle_disconnect/1` (200-205), `handle_disconnect/1` (207-218), `stream_backoff/1` (220-228)
- Modify: `docs/guides/realtime_events.md:244-255`, `CHANGELOG.md`
- Test: `test/bier/wal/consumer_stream_retry_test.exs`, `test/bier/wal/stream_failure_backoff_test.exs`

**Interfaces:**
- Consumes: `retry_timer :: nil | {timer, token}` and `fire_retry/1` (Task 2); `{:bier_wal_reset, "stream_restarted", epoch}` (Task 1).
- Produces: state field `stream_not_before :: nil | integer()` (monotonic milliseconds). `stream_backoff :: nil | pos_integer()` keeps its name.

- [ ] **Step 1: Write the failing callback tests** in `test/bier/wal/consumer_stream_retry_test.exs`

```elixir
# The state a slot can be created on, whether the reconnect waited or not.
defp slot_query({:query, _sql, state}), do: state
defp slot_query({:noreply, waiting}), do: waiting |> fire_retry() |> slot_query()

defp live_then_fail(reconnect, ms),
  do: reconnect |> slot_query() |> start_stream_on_slot() |> aged(ms) |> fail_stream()

test "a stream that outlived the interval is restarted at once, and still counts", %{state: state} do
  assert {:query, sql, restarted} = state |> start_stream() |> aged(6_000) |> fail_stream()
  assert sql =~ "CREATE_REPLICATION_SLOT"
  assert restarted.stream_backoff == 500
end

test "a feed that fails every six seconds ends up waiting", %{state: state} do
  sixth = Enum.reduce(1..6, connect(state), fn _n, reconnect -> live_then_fail(reconnect, 6_000) end)

  assert {:noreply, waiting} = live_then_fail(sixth, 6_000)
  assert waiting.stream_backoff >= 8_391
  {timer, _token} = waiting.retry_timer
  assert Process.read_timer(timer) > 2_000
  assert Process.read_timer(timer) <= 24_000
end

test "the wait is what is left of the interval, counted from the stream's start", %{state: state} do
  streaming = state |> start_stream() |> aged(200)

  assert {:noreply, waiting} = fail_stream(streaming)
  assert waiting.stream_backoff == 500
  assert waiting.stream_not_before == streaming.stream_started_at + 500
  {timer, _token} = waiting.retry_timer
  assert Process.read_timer(timer) <= 300
end

test "fifty-nine seconds is not yet a stream that lasted", %{state: state} do
  streaming = %{start_stream(state) | stream_backoff: 20_000} |> aged(59_000)

  assert {:query, _sql, restarted} = fail_stream(streaming)
  assert restarted.stream_backoff in 24_000..29_999
end

test "a connection that stays lost past the wait gets its slot at once", %{state: state} do
  {:noreply, waiting} = state |> start_stream() |> fail_stream()
  overdue = %{waiting | stream_not_before: System.monotonic_time(:millisecond) - 1}

  assert {:query, sql, _state} = fail_stream(overdue)
  assert sql =~ "CREATE_REPLICATION_SLOT"
end
```

Also add `assert restarted.stream_not_before == nil` to "a stream that lasted is restarted at once, and ends the escalation" (line 108), and `assert again.stream_not_before == waiting.stream_not_before` to "a disconnect while waiting cancels the pending retry" (line 143).

- [ ] **Step 2: Run them and watch them fail**

Run: `mix test test/bier/wal/consumer_stream_retry_test.exs`
Expected on unmodified code: "outlived the interval" fails with `nil == 500`; "every six seconds" fails because the seventh reconnect answers `{:query, …}`; "what is left" and the two added assertions fail on the missing `stream_not_before` key; "fifty-nine seconds" fails with `stream_backoff` `nil`; "stays lost past the wait" fails to build `overdue` (no such key).

- [ ] **Step 3: Implement the rule in `lib/bier/wal/consumer.ex`**

`@stable_stream_ms` becomes `60_000`, and `init/1` adds `stream_not_before: nil` beside `stream_backoff: nil`.

`handle_disconnect/1` and the function that replaces `stream_backoff/1` (rules 1 and 2). The lifetime is read from `stream_started_at` before that field is cleared, and `next_backoff/1` is the existing function, unchanged:

```elixir
@impl true
def handle_disconnect(state) do
  cancel_slot_retry(state)
  {backoff, not_before} = stream_interval(state)

  {:noreply,
   %{
     state
     | tx: nil,
       retry_timer: nil,
       stream_started_at: nil,
       stream_backoff: backoff,
       stream_not_before: not_before
   }}
end

# No stream was running (the connection was lost while waiting for, or
# creating, a slot): nothing new was learned, the interval and the time the
# next stream may start both stand.
defp stream_interval(%{stream_started_at: nil} = state),
  do: {state.stream_backoff, state.stream_not_before}

# A stream ended. One that ran for `@stable_stream_ms` ends the escalation;
# any other raises the interval, counted from that stream's START.
defp stream_interval(%{stream_started_at: started_at, stream_backoff: backoff}) do
  if System.monotonic_time(:millisecond) - started_at >= @stable_stream_ms do
    {nil, nil}
  else
    backoff = next_backoff(backoff)
    {backoff, started_at + backoff}
  end
end
```

`identified/1` (rule 3). `schedule_slot_retry/2` is the function Task 2 left, which cancels a pending retry and stores the new timer with its token:

```elixir
defp identified(%{stream_not_before: nil} = state), do: create_slot(state)

defp identified(%{stream_not_before: not_before, stream_backoff: backoff} = state) do
  wait = not_before - System.monotonic_time(:millisecond)

  if wait <= 0 do
    create_slot(state)
  else
    Logger.warning(
      "Bier WAL consumer for #{inspect(state.conf.name)}: the replication stream did not " <>
        "last; starting the next one in #{wait}ms (streams are being kept #{backoff}ms apart)"
    )

    {:noreply, schedule_slot_retry(state, wait)}
  end
end
```

Rewrite the comments at 46-51, 96-98, 134-137 and 200-205 to state the rule, including what a crash forgets (above).

- [ ] **Step 4: Run the callback tests**

Run: `mix test test/bier/wal/consumer_stream_retry_test.exs test/bier/wal/consumer_slot_retry_test.exs`
Expected: PASS.

- [ ] **Step 5: Add the integration test that runs on every PostgreSQL version** to `test/bier/wal/stream_failure_backoff_test.exs`

It ends each stream by terminating its walsender, which works on 15 through 18. No `skip` tag. Add `import Bier.SSETestClient, only: [wait_until: 2]`.

```elixir
# The slot of this instance that is streaming and was not seen before. Slot
# names are minted per attempt, so a name tells one stream from the next —
# and from a killed one PostgreSQL still lists for a moment.
defp await_new_stream(db, name, seen) do
  wait_until(fn -> not MapSet.subset?(streaming_slots(db, name), seen) end, 500)
  [slot] = db |> streaming_slots(name) |> MapSet.difference(seen) |> MapSet.to_list()
  slot
end

defp kill_stream(db, slot) do
  Postgrex.query!(
    db,
    "SELECT pg_terminate_backend(active_pid) FROM pg_replication_slots WHERE slot_name = $1",
    [slot]
  )
end

defp reset_at do
  assert_receive {:bier_wal_reset, "stream_restarted", _epoch}, 5_000
  System.monotonic_time(:millisecond)
end

@tag capture_log: true
test "streams killed as they start are restarted further and further apart", %{db: db, name: name} do
  table = {@schema, "orders"}
  :ok = Bier.Events.Registry.register_table(name, table, nil)

  first = await_new_stream(db, name, MapSet.new())
  kill_stream(db, first)
  t1 = reset_at()

  second = await_new_stream(db, name, MapSet.new([first]))
  kill_stream(db, second)
  t2 = reset_at()

  third = await_new_stream(db, name, MapSet.new([first, second]))
  kill_stream(db, third)
  t3 = reset_at()

  # The second failure in a row keeps starts 800–999 ms apart, the third
  # 1,280–1,997 ms. Only lower bounds, and half of each interval is allowed
  # for when this process got to read its clock: undamped, a restart takes
  # tens of milliseconds. The second bound is still more than the 500 ms a
  # delay that never grew would give. The exact intervals are pinned through
  # the callbacks (`Bier.Wal.ConsumerStreamRetryTest`).
  assert t2 - t1 >= 400
  assert t3 - t2 >= 800

  wait_until_delivered(db, table)
end
```

`t1` is not asserted on. How long the first stream had lived when it was killed depends on how fast `setup` and the first poll ran, so its successor starts anywhere between at once and 500 ms after the first stream's start. The interval after that first failure is 500 ms either way, which is why the next two are the second and third in a row.

- [ ] **Step 6: Run it, then check that it bites**

Run: `mix test test/bier/wal/stream_failure_backoff_test.exs`
Expected: PASS (one skipped on PostgreSQL 18+: the existing publication test).

This test closes a gap, so it also passes before Step 3. Prove it can fail: temporarily make `identified/1` call `create_slot(state)` unconditionally, run it, and see `t2 - t1 >= 400` fail. The difference is predicted to be tens of milliseconds (the comment above `handle_disconnect/1` records 37 restarts a second observed on PostgreSQL 17 before any damping); if it comes out near the bound instead, the bounds do not discriminate on this server: say so in the pull request description rather than moving them. Restore the function; `git diff lib/` shows only Step 3's change.

- [ ] **Step 7: Rewrite the guide's paragraph** (`docs/guides/realtime_events.md:244-255`, from "A stream that fails *after* it started" through "many times a second.", which ends in the middle of line 255)

> A stream that fails *after* it started is restarted too, but streams are kept apart. Each stream that ends before it has run for a minute raises the interval between one stream's start and the next: 500ms, then doubling to a 30s ceiling. Only the part of that interval the stream did not live through is waited. A stream that dies at once is restarted after the whole interval; a feed that fails every six seconds ends up restarted every 24 to 30 seconds; a stream that had already outlived the interval is restarted at once, like any dropped connection. A stream that runs for a minute clears the interval. Each wait is logged as a warning. What ends a stream early is, for example, a `START_REPLICATION` the server refuses, a connection something between Bier and PostgreSQL cuts on a schedule, or, before PostgreSQL 18, a publication dropped under a running feed, which then fails on every change it decodes. Every stream that does start is announced with `stream_restarted`, because whatever changed between two streams is gone; the interval is what keeps a feed that cannot stay up from turning that into a reset, and a re-bootstrapping `GET` from every subscriber, every few seconds.

The sentences that follow ("Such a feed is not given up on…") stay.

- [ ] **Step 8: `CHANGELOG.md`**

The damping is already in `## Unreleased`, and its five-second threshold was never released: the `- **Realtime** (#185).` bullet under `### Fixed` holds the sentence `A replication stream that keeps failing right after it starts is restarted on a backoff instead of dozens of times a second.` (`CHANGELOG.md:158-159`; the bullet starts at 148). State the rule once:

- In that #185 bullet, replace the sentence with: `A replication stream that keeps failing is restarted on a backoff instead of dozens of times a second (the rule is in the "Realtime, the follow-ups" entry).`
- Append to the "Realtime, the follow-ups" bullet: `Starts of the replication stream are kept an interval apart (500 ms doubling to 30 s) until a stream has run for a minute, and only the part of the interval a stream did not live through is waited. As first written for #185, and never released, the damping stopped at five seconds: a stream that kept failing after more than that was restarted at once every time, with a reset for every subscriber.`

Add under "Upgrading from 0.4": `- **A replication stream that ends less than a minute after it started is no longer always restarted at once.** While that keeps happening, stream starts are kept 500 ms apart, doubling to 30 s; table subscribers receive nothing during a wait and a `stream_restarted` reset when the stream is back. A connection to PostgreSQL that something cuts on a schedule shorter than about 30 seconds shows up as such waits: see the warning in the log. (Cut between 30 seconds and a minute after it started, a stream is restarted at once and nothing is logged.)`

- [ ] **Step 9: Commit**

Run `mix format` first.

```bash
git add lib/bier/wal/consumer.ex test/bier/wal/consumer_stream_retry_test.exs test/bier/wal/stream_failure_backoff_test.exs docs/guides/realtime_events.md CHANGELOG.md
git commit -m "fix(wal): keep stream starts an interval apart until a stream lasts a minute"
```

---

### Task 4: The acknowledged LSN (unverified in #197)

`ack_lsn/2` (`lib/bier/wal/consumer.ex:593`) answers a keepalive with `wal_end + 1`. By the protocol documentation the correct value is `wal_end` ("What reading settled", item 4). Nothing about it has been observed, so the task starts with two observations, and they decide different things:

- **A test on a live slot decides the code change.** PostgreSQL shows what it holds for a replication connection in `pg_stat_replication` (documented in `monitoring-stats.html`): `sent_lsn`, the position it has sent, and `flush_lsn`, the flushed position the client last reported. From reading, not run: the consumer answers every keepalive with one byte more than the position in it (`consumer.ex:370-373`), so the server holds a flushed position one byte past the one it sent, and the two are never equal. That those are the two values a walsender compares before it exits at shutdown (item 4) is the reason the check is worth making; `pg_stat_get_wal_senders` in `src/backend/replication/walsender.c` is where to read which variables the view shows. If the test passes on unmodified code, the item does not reproduce and the task is dropped, as the Global Constraints say.
- **A manual fast shutdown decides one changelog sentence.** The harm #197 names is that `pg_ctl stop -m fast` waits on Bier's replication connection. That needs a server that can be stopped: a throwaway container, never the server the suite uses. It is evidence for what the changelog says about shutdown and nothing else. A session that cannot run it (no Docker, or one that may not leave its worktree) still does the rest of the task.

This task adds no status update on a timer (#185, "Not done").

**Brief:** Global Constraints, "Before the first task", and "What reading settled" item 4.

**Files:**
- Test: `test/bier/wal/standby_status_test.exs` (one test, two helpers)
- Modify (only if Step 2 reproduces): `lib/bier/wal/consumer.ex:563-594`, `test/bier/wal/consumer_status_test.exs:35,41`, `CHANGELOG.md`

- [ ] **Step 1: Write the reproduction** in `test/bier/wal/standby_status_test.exs`

Add below `assert_catches_up/2` (the helpers use `@within_ms`, which is defined above it). The poll is bounded and sleeps only between samples, as the file's own `wait_until_confirmed/4` does; the join and the slot-name prefix are the ones `Bier.WalTestHelpers.streaming_slots/2` uses.

```elixir
# The server's record of the instance's replication connection: the position
# it has sent, and how many bytes past it the flushed position the consumer
# last reported is (`nil` before the first report).
defp sent_and_flushed_ahead(db, name) do
  %{rows: rows} =
    Postgrex.query!(
      db,
      """
      SELECT sr.sent_lsn::text, (sr.flush_lsn - sr.sent_lsn)::bigint
      FROM pg_stat_replication sr
      JOIN pg_replication_slots rs ON rs.active_pid = sr.pid
      WHERE rs.slot_name LIKE $1
      """,
      ["bier_#{:erlang.phash2(name)}_%"]
    )

  rows
end

defp wait_until_flushed_is_sent(db, name, deadline) do
  seen = sent_and_flushed_ahead(db, name)

  cond do
    match?([[_sent, 0]], seen) ->
      :ok

    System.monotonic_time(:millisecond) > deadline ->
      flunk(
        "the server never held a flushed position equal to the one it sent in " <>
          "#{div(@within_ms, 1000)} seconds; last [sent_lsn, flush_lsn - sent_lsn]: " <>
          inspect(seen)
      )

    true ->
      Process.sleep(250)
      wait_until_flushed_is_sent(db, name, deadline)
  end
end

# The position a keepalive carries and the flushed position a status update
# reports are both end pointers (PostgreSQL's "Streaming Replication
# Protocol"): reported back unchanged, the server holds one value for both.
@tag timeout: 60_000
test "the flushed position the server holds is the one it sent", %{db: db} do
  name = boot(db)

  # WAL the feed skips, as in `assert_catches_up/2`: the server reports its
  # new position in a keepalive, and the answer to it is what is under test.
  Postgrex.query!(
    db,
    "INSERT INTO #{@schema}.unpublished SELECT FROM generate_series(1, 100)",
    []
  )

  wait_until_flushed_is_sent(db, name, System.monotonic_time(:millisecond) + @within_ms)
end
```

- [ ] **Step 2: Run it and read the outcome**

Run: `mix test test/bier/wal/standby_status_test.exs`

None of the rows below has been seen; the first is the prediction.

| What you see | What it means |
|---|---|
| The new test fails after 20 seconds and its message ends in `[["<lsn>", 1]]`: the flushed position is one byte past the sent one. The two existing tests pass. | Reproduces. Go on to Step 3. |
| The new test fails and the message ends in a negative number. | The last sample was taken while new WAL was on its way. Run it again; a second negative number is the fourth row. |
| The new test passes on unmodified code. | The item does not reproduce. Delete the test, comment on #197 (the PostgreSQL version, and that the server held `flush_lsn = sent_lsn`), make no commit and skip the remaining steps. |
| The new test fails with `[]`, with `nil` in place of the number, or with a negative number twice. | The reproduction is wrong, not necessarily the item: the server did not report its position to an idle feed the way this test assumes. Delete the test, leave `ack_lsn/2` as it is, put the message in the pull request description, post nothing on #197, and skip the remaining steps. |

- [ ] **Step 3: See what a fast shutdown does, on a throwaway server** (evidence for the changelog only; unmodified `ack_lsn/2`)

If the session cannot run Docker, may not download an image, or may not run a command outside its worktree, do none of this step: it is the last row of the table at its end.

```bash
docker run -d --platform linux/amd64 --name bier-ack-check -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres -p 55432:5432 postgis/postgis:17-3.5 -c wal_level=logical
```

`docker run` pulls the image if the machine does not have it (it is the one CI uses, `.github/workflows/elixir.yml`). The image starts a temporary server to initialise the cluster and then restarts. When `docker logs bier-ack-check` shows `PostgreSQL init process complete; ready for start up.` followed by `database system is ready to accept connections`:

```bash
docker exec bier-ack-check psql -U postgres -c "CREATE SCHEMA ack_check" -c "CREATE TABLE ack_check.t (id serial PRIMARY KEY)" -c "CREATE PUBLICATION ack_check_pub FOR TABLE ack_check.t"
```

A schema of its own, not `public`: the image may have PostGIS installed there, and the introspection reads only the exposed schemas (`WHERE pn.nspname = ANY($1)`, `lib/bier/introspection.ex:265`), so this keeps whatever `public` holds out of the check.

The script below listens on port 4999. `lsof -nP -iTCP:4999 -sTCP:LISTEN` must print nothing before it starts; if something holds the port, use another free one in the script and in the checks of Step 4.

Write this script outside the repository (the session's scratch directory) and start `mix run <path>/ack_check.exs` from the repository as a background command. **Keep what stops it**: the background task's handle, or the pid (`mix run <path>/ack_check.exs & echo $!`). Step 4 needs it.

```elixir
{:ok, _pid} =
  Bier.start_link(
    name: AckCheck,
    hostname: "localhost",
    port: 55432,
    database: "postgres",
    username: "postgres",
    password: "postgres",
    db_schemas: ["ack_check"],
    db_channel_enabled: false,
    events_publication: "ack_check_pub",
    router: [port: 4999, scheme: :http]
  )

Process.sleep(:infinity)
```

Confirm the consumer is attached: `docker exec bier-ack-check psql -U postgres -Atc "SELECT slot_name, active FROM pg_replication_slots"` prints one line `bier_<number>_<hex>|t`.

Stop the server the fast way, and note whether `pg_ctl` returns within seconds or prints `server does not shut down` after 60:

```bash
docker exec -u postgres bier-ack-check pg_ctl stop -m fast -t 60 -D /var/lib/postgresql/data
```

(The `docker exec` may itself end with status 137: its container went away under it.)

- [ ] **Step 4: Stop the consumer, read the outcome, remove the container**

Stop the `mix run` process first, with what Step 3 kept (stop the background task, or `kill <pid>`), and confirm it is gone: `lsof -nP -iTCP:4999 -sTCP:LISTEN` prints nothing. If it still prints a line, the PID in that line holds the port: `kill` it and check again. A process left running reattaches, with the code it was compiled from, to whatever next listens on port 55432.

Then:

```bash
docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' bier-ack-check
docker logs --tail 20 bier-ack-check
```

| What you see | What it means |
|---|---|
| `pg_ctl` returned within a few seconds; the container is `exited 0` and the log goes from `received fast shutdown request` to `database system is shut down`. | A fast shutdown did not wait. The code change stands on Step 2. Leave the shutdown sentence out of the changelog (Step 8), comment on #197 with the PostgreSQL version and the commands' output, and skip Step 7. |
| `pg_ctl` printed `server does not shut down` after 60 seconds and the log stopped after `received fast shutdown request`; once the `mix run` process was stopped, the container became `exited 0` within seconds. | The shutdown waited on Bier's connection. Step 7 repeats this on the fixed code. |
| `pg_ctl` timed out and the container is still `running` a minute after the `mix run` process is gone. | Something else holds the shutdown. Leave the shutdown sentence out, record what the log shows on #197, and skip Step 7. |
| Step 3 could not be run (no Docker, no download, or a session that may not leave its worktree). | Go on with Steps 5 and 6: the code change does not depend on this check. Leave the shutdown sentence out, say in the pull request description that the fast shutdown was not tried, post nothing on #197, and skip Step 7. |

Last, if the container exists: `docker rm -f bier-ack-check`.

- [ ] **Step 5: Pin the value** in `test/bier/wal/consumer_status_test.exs`

Lines 35 and 41 become:

```elixir
assert %{written: 1_000, flushed: 1_000, applied: 1_000} = decode(status)
```

Run: `mix test test/bier/wal/consumer_status_test.exs`
Expected: two failures, the right-hand side showing `written: 1001, flushed: 1001, applied: 1001`.

- [ ] **Step 6: Acknowledge `wal_end`**

`ack_lsn(%{tx: nil}, wal_end)` returns `wal_end`. Add to the comment above it: the reply's positions are end pointers ("the last WAL byte + 1"), the keepalive's `wal_end` already is one, and reported back unchanged the server holds the same value for what it sent and what was flushed (`pg_stat_replication`), which is what Step 1's test pins. Name `WalSndDone` there only if Step 4's second row was seen.

Run: `mix test test/bier/wal/consumer_status_test.exs test/bier/wal/standby_status_test.exs`
Expected: PASS, the test from Step 1 included (from reading; not run). The two older tests of `standby_status_test.exs` compare `confirmed_flush_lsn >=` the flush position, which the exact value still satisfies.

If the test from Step 1 still fails, do not loosen it. Its message says how far the flushed position is from the sent one: the keepalive then carries a position other than the one the view shows as sent, and the reproduction was not what it claimed to be. Revert Steps 5 and 6, delete the test, put the message in the pull request description, post nothing on #197, and stop.

- [ ] **Step 7: Repeat the fast shutdown on the fixed code** (only after the second row of Step 4's table)

Steps 3 and 4 again, in full: a new container, `lsof` showing port 4999 free before the second `mix run` (which compiles the fixed code), the process stopped and the port confirmed free again before the outcome is read, and the container removed at the end.

Expected: the first row of the table. If it is the second row again, the wait has a cause other than the extra byte. The code change stays, because Step 2 is its reason; leave the shutdown sentence out and record the result on #197.

- [ ] **Step 8: `CHANGELOG.md` and commit**

Append to the "Realtime, the follow-ups" bullet, by what was seen:

- Step 4 showed the wait and Step 7 showed it gone: `The WAL consumer acknowledged one byte past the server's end of WAL, which made a fast shutdown of PostgreSQL wait for Bier to disconnect.`
- Every other case: `The WAL consumer acknowledged one byte past the server's end of WAL; it now reports the position the server sent.`

Before committing, where Step 3 was run: no `mix run` process from this task is alive (`lsof -nP -iTCP:4999 -sTCP:LISTEN` prints nothing) and `docker ps -a --filter name=bier-ack-check` lists no container. Run `mix format`.

```bash
git add lib/bier/wal/consumer.ex test/bier/wal/consumer_status_test.exs test/bier/wal/standby_status_test.exs CHANGELOG.md
git commit -m "fix(wal): acknowledge the server's end of WAL, not one byte past it"
```

---

### Task 5: Pin and document what a dropped publication does

#197's last item is not fixed here (see "Not planned"). What exists already is not tested and not written down: on every PostgreSQL version, the schema reload after the drop closes the table subscribers, and that is the operator's remedy on 18+, where nothing else happens.

**Brief:** Global Constraints, "Before the first task", "What reading settled" item 5, the first row of "Not planned", and Step 7 of Task 3 (the guide paragraph this task's paragraph follows).

**Files:**
- Modify: `docs/guides/realtime_events.md` (one paragraph after the one Task 3 rewrote)
- Test: `test/bier/wal/stream_failure_backoff_test.exs`

**Interfaces:**
- Consumes: `Bier.reload_schema_cache/1` (synchronous, re-authorization included) and the existing `{:bier_wal_recheck, verdict}` message.

- [ ] **Step 1: Write the test**

```elixir
test "a dropped publication closes table subscribers at the next schema reload", %{db: db, name: name} do
  :ok = Bier.Events.Registry.register_table(name, {@schema, "orders"}, nil)

  Postgrex.query!(db, "DROP PUBLICATION #{@pub}", [])
  # No write follows, so the stream itself fails on no PostgreSQL version.
  :ok = Bier.reload_schema_cache(name)

  assert_received {:bier_wal_recheck, :revoked}
end
```

- [ ] **Step 2: Run it, then check that it bites**

Run: `mix test test/bier/wal/stream_failure_backoff_test.exs`
Expected: PASS. It pins present behavior. Comment out the `DROP PUBLICATION` line and run again: it must fail with `{:bier_wal_recheck, {:ok, %{…}}}` in the mailbox. Restore the line.

- [ ] **Step 3: Add the paragraph to the guide**

> From PostgreSQL 18 on, dropping the publication does not end the stream: PostgreSQL skips the missing publication with a warning in its own log, the feed delivers nothing, and Bier announces nothing. On every version, the next schema reload re-checks live subscriptions against the publication and closes them with `bier:closed` `revoked` (see [Connection lifecycle](#connection-lifecycle)), and a new `table=` request is refused with `404 BIER003`. Reload the schema cache (`NOTIFY pgrst, 'reload schema'`) after dropping or renaming the publication.

- [ ] **Step 4: Commit**

Run `mix format` first.

```bash
git add test/bier/wal/stream_failure_backoff_test.exs docs/guides/realtime_events.md
git commit -m "test: a dropped publication closes subscribers on the next schema reload"
```

---

### Task 6: Test the in-flight broadcast filter, and take the edge off the expiring token

Covers two items of #199. Tests only.

**Brief:** Global Constraints and "Before the first task". It leans on no other section.

**Files:**
- Test: `test/bier/events/keepalive_reuse_test.exs`

- [ ] **Step 1: Write the filter test**

```elixir
test "a broadcast for a channel or table this subscription never named is dropped", ctx do
  {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", ctx.port, [:binary, active: false], 1_000)
  on_exit(fn -> :gen_tcp.close(sock) end)

  request(sock, @chat, lasting_token())
  recv_until(sock, ": connected")
  wait_until(fn -> Bier.Events.Registry.subscriber_count(ctx.name, @chat) == 1 end)
  [{subscriber, _value}] = Registry.lookup(Bier.Events.Registry, {ctx.name, @chat})

  # What a broadcast looks like that was on its way to this process when an
  # earlier subscription of its connection ended. One sender, so the marker
  # is read after both.
  send(subscriber, {:bier_event, @jobs, "stray-notification"})
  send(subscriber, {:bier_wal_event, {"public", "never_subscribed"}, {{0, 1}, 0}, %{}})
  send(subscriber, {:bier_event, @chat, "marker"})

  stream = recv_until(sock, "data: marker")

  refute stream =~ "stray-notification"
  refute stream =~ "event: #{@jobs}"
  refute stream =~ "never_subscribed"
end
```

- [ ] **Step 2: Run it, then check that it bites**

Run: `mix test test/bier/events/keepalive_reuse_test.exs`
Expected: PASS. Then, in `lib/bier/events.ex`, temporarily replace `if channel in metadata.channels do` (587) with `if true do`: the test fails on `refute stream =~ "stray-notification"`. Restore it, and replace `if is_map_key(sub.columns, table_key) do` (594) with `if true do`: the test fails in `recv_until/2` (the subscriber raised a `KeyError` and the socket closed). Restore it. `git diff lib/` prints nothing.

- [ ] **Step 3: Move the expiring token away from both deadlines**

Line 52 signs `exp = now - 28`: with the 30-second skew the stream ends one to two seconds after signing, and `wait_until/1` polls up to one second for the registration. #199 suggests `now - 25`, but that ends the stream four to five seconds after signing, against `recv_until/2`'s five-second default deadline. Use three to four seconds, and give the read that waits for the end an explicit deadline:

```elixir
# Accepted now (inside the 30s skew allowance), expired three to four seconds
# from now: well after the one-second registration poll below.
defp expiring_token, do: sign_hs256(%{"exp" => System.system_time(:second) - 26}, @secret)
```

and in `subscribe_until_token_expires/3` (line 78): `ended = recv_until(sock, "0\r\n\r\n", "", 8_000)`.

- [ ] **Step 4: Run and commit**

Run: `mix test test/bier/events/keepalive_reuse_test.exs`
Expected: PASS, about six seconds longer than before.

Run `mix format` first.

```bash
git add test/bier/events/keepalive_reuse_test.exs
git commit -m "test: the in-flight broadcast filter, and a wider window for the expiring token"
```

---

## Before opening the pull request

- [ ] Run `mix test test/conformance/conformance_test.exs`. Expected: 0 failures, 5 excluded (855 passed).
- [ ] Run `mix precommit`. Expected: every gate passes.
- [ ] `grep -rnE "bier_wal_reset, [^,}]+\}" lib test` prints only prose (`{:bier_wal_reset, ...}` in two moduledocs), and `grep -rnE "[^{]:bier_wal_retry_slot" lib test` prints nothing: no two-element reset and no bare retry atom is left in a pattern or a send.
- [ ] In the pull request description: for Task 4, which row of each of its two tables was seen and on which PostgreSQL version (whether the flushed position was one byte past the sent one, and whether the fast shutdown was tried, waited, and stopped waiting after the fix); whether `Bier.Registry.fetch_value/2` and `put_value/3` are public or `@doc false`; the decisions a maintainer may overrule (every reset carries the epoch, not only `stream_restarted`; the epoch is read from the Buffer's registry entry; the interval rule and its one-minute threshold; no automatic detection of a dropped publication); and that Task 2 fixes an invariant no execution was found to break.

## Not planned

| Item | Issue | Why |
|---|---|---|
| Detecting a publication dropped under a running feed on PostgreSQL 18+ | #197 | Nothing reaches the consumer: the server's warning is a NoticeResponse that Postgrex's copy loop discards, and the replication connection cannot run a query while it streams. A cheap detection exists (an existence check on the API pool on a timer, or the reload re-check Task 5 pins), but what to do on detection is a contract change: the only announcement defined for "the publication is gone" is `bier:closed` `revoked`, and sending it on a timer would close subscribers that today survive a drop-and-recreate on PostgreSQL 17 and older, where the guide says the feed heals by itself. That needs a maintainer's decision, like the related "`/ready/wal` cannot see a feed that is alive but not streaming" (#185, reported only). |
| A crash of the listener `DynamicSupervisor` costs two instance restarts | #193 | Not in the events endpoint or the WAL consumer (`lib/bier.ex`, `lib/bier/http_server_starter.ex`), and it is the documented mechanism: `HttpServerStarter` stops so that its restart starts the listener again. It matters only after the listener itself crashed four times in five seconds, or the supervisor was killed by hand. A fix is a change to the instance's supervision tree (the two under one `:rest_for_one` supervisor with its own budget), and a test can pin it (kill the `DynamicSupervisor` twice within five seconds and assert the instance survives), so it can be planned if the maintainer wants the tree changed. |
| A `channel=` subscription needs a pool checkout, and it runs before the parameters are validated | #193 | The checkout is #194's fix (a subscription is admitted the way a read is) and costs what any authenticated read costs; reconnecting clients queueing on `pool_size` is the pool doing its job. Validating first would save the transaction only for requests that are refused anyway, which reconnecting clients do not send, and for `channel=` it would tell a token that `db-pre-request` refuses which channel names are on the allowlist. |
| Two back-to-back transactions near `events_max_tx_events` disconnect a subscriber that is reading | #193 | The mark (`events_max_tx_events` + 1,000) is the documented bound on what one connection may hold, and the client's recovery (reconnect, resume or reset) is the documented one. Any fixed mark has the same counterexample one transaction later; a rule that does not (measuring progress instead of depth, or delivering a transaction as one message) gives up the hard bound or changes the consumer-to-subscriber message. A design decision, not a fix a test can pin without making it. |
| #185's five questions, and its "Not done" and "Reported only" items | #185 | Not this plan's to decide. Tasks 1, 3 and 4 say where they come near one. |
