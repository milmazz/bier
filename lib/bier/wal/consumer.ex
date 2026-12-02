defmodule Bier.Wal.Consumer do
  @moduledoc """
  The per-instance logical-replication consumer.

  Creates a TEMPORARY pgoutput slot against the operator's publication and
  streams it, assembling each transaction and delivering it at Commit: the
  events go into `Bier.Wal.Buffer` (for `Last-Event-ID` replay) and out to
  live subscribers via `Bier.Events.Registry`. Because the slot is
  temporary, a (re)start begins at the current LSN: once the new slot
  actually exists the Buffer generation is bumped and subscribers get an
  explicit `{:bier_wal_reset, ...}` rather than a silent gap — once per
  successful restart, never per failed slot-creation attempt. Transactions
  larger than `events_max_tx_events`, or carrying more than 64 MiB of decoded
  column values, are dropped the same announced way
  (`"transaction_too_large"`).

  A `TRUNCATE` can name several relations at once; `Bier.Wal.Render.data/3`
  renders one event per relation (`%{kind: :truncate, relation: rel}`,
  singular), so `deliver/4` fans a decoded truncate out into one event per
  member relation — each with its own cursor sequence and table key — and
  the per-transaction event cap counts every fanned-out event, not the
  single wire message.

  Every event is keyed by exactly the relation pgoutput names, and this
  process never queries the catalog to second-guess it. That is what makes
  partitioned tables safe (#140): under `publish_via_partition_root = true`
  PostgreSQL names a partition tree's published ancestor itself, resolved
  as of each change, while a lookup against the CURRENT catalog would
  misroute rows written before an ATTACH or DETACH that bier happened to
  decode after it. It also keeps the feed independent of the instance's
  query pool.
  """

  use Postgrex.ReplicationConnection

  require Logger

  alias Bier.Events.Registry, as: Events
  alias Bier.Wal.{Buffer, Pgoutput}

  # Companion ceiling to `events_max_tx_events`, in accumulated payload
  # bytes. Not configurable: it is a process-heap backstop, not a tuning
  # knob — `events_max_tx_events` is the knob operators reason about.
  @max_tx_bytes 64 * 1024 * 1024

  # A stream that ran at least this long was a working stream; one that ended
  # sooner is treated as failing, and its successor is delayed (see
  # `handle_disconnect/1`). Long enough to catch a stream that dies on its
  # first change, short enough that a connection dropped now and then is
  # still restarted at once.
  @stable_stream_ms 5_000

  def start_link(%Bier.Config{} = conf) do
    {pg_opts, _} =
      Keyword.split(Bier.postgrex_opts(conf), [
        :hostname,
        :port,
        :database,
        :username,
        :password,
        :ssl
      ])

    Postgrex.ReplicationConnection.start_link(
      __MODULE__,
      conf,
      pg_opts ++
        [
          auto_reconnect: true,
          # Postgrex defaults this to true, which runs the whole
          # connect/CREATE_REPLICATION_SLOT/START_REPLICATION chain inside
          # `init/1` with no timeout. CREATE_REPLICATION_SLOT ... LOGICAL
          # must reach a consistent decoding point, so it blocks until every
          # in-flight transaction finishes — minutes, on a busy database.
          # That would block this child's `start_link`, hence
          # `Bier.Wal.Supervisor`, hence the instance supervisor, hence
          # `Bier.start_link/1` and the host application's whole boot. The
          # WAL feed is strictly additive; it must never be able to hold the
          # API's boot hostage. Connect asynchronously and
          # let the existing auto_reconnect path handle failures.
          sync_connect: false,
          name: Bier.Registry.via(conf.name, __MODULE__)
        ]
    )
  end

  @impl true
  def init(conf) do
    {:ok,
     %{
       conf: conf,
       registry: %{},
       tx: nil,
       slot: nil,
       slot_backoff: nil,
       # When the current stream was started (monotonic ms), and how long to
       # wait before starting the next one if it does not last — see
       # `handle_disconnect/1`.
       stream_started_at: nil,
       stream_backoff: nil,
       retry_timer: nil,
       # The system identifier and timeline of the server this connection
       # reached, asked for on every connect — see `handle_connect/1`.
       epoch: nil,
       confirmed: 0
     }}
  end

  @impl true
  def handle_connect(state) do
    # A real (re)connect: start the slot-creation backoff over, and discard
    # any transaction the previous session was midway through assembling.
    # The new session's first data message is always a Begin, which would
    # overwrite `tx` anyway — but only once a slot exists, and until then a
    # partial transaction (up to `events_max_tx_events` events, or 64 MiB of
    # values) would sit on this process's heap for the whole length of an
    # arbitrarily long backoff. Its rows can never be delivered: a temporary
    # slot restarts at the current LSN, so the transaction is never resent.
    # `registry` stays: pgoutput re-sends every Relation per walsender
    # session before any row that needs it.
    #
    # The first thing asked of a new connection is which timeline its server
    # is on. This connection may have reached a different server than the
    # last one did — a standby promoted after a failover, a restored copy —
    # and that server may hand out, for other changes, the very LSNs clients
    # already hold as cursors. The timeline is what tells the two histories
    # apart (`Bier.Wal.Cursor`), so it is asked of the replication connection
    # itself, never of the API pool, which may be attached elsewhere while a
    # failover is in progress. Forgotten here first: the previous
    # connection's answer says nothing about this one.
    {:query, "IDENTIFY_SYSTEM", %{state | slot_backoff: nil, tx: nil, epoch: nil}}
  end

  # With the epoch known (or not: see `epoch/1`), go on to the slot.
  #
  # A stream that just failed is not restarted at once (see
  # `handle_disconnect/1`): the slot is created when the delay is over.
  defp identified(state) do
    case state.stream_backoff do
      nil ->
        create_slot(state)

      backoff ->
        Logger.warning(
          "Bier WAL consumer for #{inspect(state.conf.name)}: the replication stream ended " <>
            "within #{div(@stable_stream_ms, 1000)}s of starting — restarting it in #{backoff}ms"
        )

        {:noreply, schedule_slot_retry(state, backoff)}
    end
  end

  # `IDENTIFY_SYSTEM` answers one row of text values. Anything else — a
  # server or proxy that answers differently — leaves the timeline unknown,
  # which costs the cursor its epoch and nothing more: resume then works as
  # it did before cursors carried one.
  #
  # The epoch is the system identifier AND the timeline. The timeline alone
  # tells a promoted standby from its old primary, but every cluster starts at
  # timeline 1: after a cutover to another cluster (blue/green, `pg_upgrade`, a
  # restored dump) a cursor from the old one would name the "same" timeline and
  # be resumed from the middle of an unrelated history.
  defp epoch(%Postgrex.Result{rows: [[system_id, timeline | _rest]]}) do
    case {positive(system_id), positive(timeline)} do
      {nil, timeline} -> timeline
      {_system_id, nil} -> nil
      {system_id, timeline} -> {system_id, timeline}
    end
  end

  defp epoch(_result), do: nil

  defp positive(text) do
    case Integer.parse(to_string(text)) do
      {number, ""} when number > 0 -> number
      _other -> nil
    end
  end

  # The same discard, at the moment the connection is lost. `handle_connect/1`
  # only runs after a SUCCESSFUL reconnect: through a database outage
  # postgrex keeps retrying `connect` on its backoff without calling it, so
  # clearing `tx` there alone would keep the partial transaction on the heap
  # for the whole outage. The reset in `handle_connect/1` stays as cheap
  # insurance: it costs nothing and keeps a fresh session from ever starting
  # with leftover state, whatever path led to it.
  #
  # This is also where a stream that did not last is noticed. A stream error
  # (a `START_REPLICATION` the server refuses, or, before PostgreSQL 18, a
  # publication dropped under a running feed, which then fails on every change
  # it decodes) lands here and
  # postgrex reconnects IMMEDIATELY — its `:reconnect_backoff` only covers a
  # failing `connect`. `handle_connect/1` used to create a new slot just as
  # immediately, so a stream that kept failing cycled at connection-setup
  # speed: a slot, a Buffer generation bump and a `stream_restarted` pushed at
  # every subscriber per cycle (37 a second were observed), each of which the
  # documented client contract answers with a bootstrapping `GET`. The guard
  # in `handle_result/2` below only ever covered a failing slot CREATION.
  #
  # So a stream that ended within `@stable_stream_ms` of starting earns the
  # next attempt a delay, on the same escalating backoff slot creation uses;
  # one that lasted clears it, and is restarted at once like any dropped
  # connection. Each stream that does start is still announced — the changes
  # between two streams are gone, and subscribers have to be told — but the
  # announcements are now as far apart as the attempts.
  @impl true
  def handle_disconnect(state) do
    cancel_slot_retry(state)

    {:noreply,
     %{
       state
       | tx: nil,
         retry_timer: nil,
         stream_started_at: nil,
         stream_backoff: stream_backoff(state)
     }}
  end

  # No stream was running (the connection was lost while waiting for, or
  # creating, a slot): nothing new was learned, the delay stands.
  defp stream_backoff(%{stream_started_at: nil, stream_backoff: backoff}), do: backoff

  defp stream_backoff(%{stream_started_at: started_at, stream_backoff: backoff}) do
    if System.monotonic_time(:millisecond) - started_at < @stable_stream_ms,
      do: next_backoff(backoff),
      else: nil
  end

  # One retry outstanding at a time: a second timer, left over from a
  # connection that has since been replaced, would ask for a slot on a
  # connection that is already streaming.
  defp schedule_slot_retry(state, backoff) do
    cancel_slot_retry(state)
    %{state | retry_timer: Process.send_after(self(), :bier_wal_retry_slot, backoff)}
  end

  defp cancel_slot_retry(%{retry_timer: nil}), do: :ok
  defp cancel_slot_retry(%{retry_timer: timer}), do: Process.cancel_timer(timer)

  # Minted fresh on every attempt, never in init/1: the slot is TEMPORARY
  # and tied to the connection that created it, so reusing a name minted
  # once for the whole process would collide (`42710 slot already exists`)
  # if a reconnect races the server reaping the previous connection's slot.
  #
  # Slot names are CLUSTER-global, so `phash2(name)` + a VM-local counter is
  # not enough: two nodes running the same release with the same instance
  # name against the same database hash identically and both start their
  # unique_integer sequence low, so they readily mint the same name. Random
  # bytes make the name unique across nodes; the hashed instance name is
  # kept only so an operator can grep `pg_replication_slots` back to an
  # instance.
  defp create_slot(state) do
    slot =
      "bier_#{:erlang.phash2(state.conf.name)}_" <>
        Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    {:query, "CREATE_REPLICATION_SLOT #{slot} TEMPORARY LOGICAL pgoutput NOEXPORT_SNAPSHOT",
     %{state | slot: slot}}
  end

  # The answer to `handle_connect/1`'s `IDENTIFY_SYSTEM`, told apart from a
  # slot creation's by its columns.
  @impl true
  def handle_result(
        [%Postgrex.Result{columns: ["systemid", "timeline" | _columns]} = result],
        state
      ),
      do: identified(%{state | epoch: epoch(result)})

  def handle_result(results, state) when is_list(results) do
    # The slot now exists, so this is a real restart rather than another
    # failed attempt at one: history restarts at the current LSN, announce
    # it. Deliberately here and NOT in `handle_connect/1` — a persistently
    # failing CREATE_REPLICATION_SLOT (`max_replication_slots` exhausted, a
    # name collision) is retried on `auto_reconnect`'s ~500ms backoff, and
    # bumping/broadcasting per ATTEMPT would push `bier:reset` at every
    # subscriber twice a second. The documented client contract answers each
    # one with a fresh bootstrapping `GET`, so that turns a slot outage into
    # a request storm. One reset per successful restart, none per failure.
    Buffer.new_generation(state.conf.name, state.epoch)

    for pid <- Events.table_subscribers(state.conf.name),
        do: send(pid, {:bier_wal_reset, "stream_restarted"})

    {:stream,
     "START_REPLICATION SLOT #{state.slot} LOGICAL 0/0 " <>
       "(proto_version '1', publication_names '#{publication_names(state.conf)}')", [],
     %{state | slot_backoff: nil, stream_started_at: System.monotonic_time(:millisecond)}}
  end

  # CREATE_REPLICATION_SLOT failed (e.g. max_replication_slots exhausted, or
  # a name collision).
  #
  # Deliberately NOT `{:disconnect, error}`: postgrex's `:reconnect_backoff`
  # is only armed when `Protocol.connect/1` itself fails. A disconnect after
  # a SUCCESSFUL connect routes through `reconnect_or_stop/4`, which posts an
  # immediate internal `{:connect, :reconnect}` event — so a persistently
  # failing slot creation would spin connect → CREATE → fail → connect at
  # full connection-setup rate, hundreds of times a second, exhausting
  # `max_connections` and starving the instance's own query pool. That turns
  # a misconfigured WAL feed into a REST outage.
  #
  # Instead keep the (working) connection and retry the query itself on an
  # exponential backoff. `max_replication_slots` exhausted is the most
  # likely cause and it clears on its own once a slot frees up.
  def handle_result(%Postgrex.Error{} = error, state) do
    backoff = next_backoff(state.slot_backoff)

    Logger.error(
      "Bier WAL consumer for #{inspect(state.conf.name)} failed to create its replication " <>
        "slot: #{Exception.message(error)} — retrying in #{backoff}ms"
    )

    {:noreply, schedule_slot_retry(%{state | slot_backoff: backoff}, backoff)}
  end

  # pgoutput reads `publication_names` as a list of SQL identifiers
  # (`SplitIdentifierString`): an unquoted name is folded to lower case, and
  # whitespace ends it. The boot check and `Bier.Wal.Authorize` compare
  # `pg_publication.pubname` with the configured name exactly, so the stream
  # has to ask for exactly that name too — double-quoted. Left bare,
  # `events_publication: "BierEvents"` passed boot and authorized
  # subscriptions against "BierEvents" while the stream asked for
  # `bierevents`: no such publication (the stream fails on its first change)
  # or, worse, a different one with a different table set. Both were observed
  # on PostgreSQL 17. `Bier.Config` already refuses the characters that could
  # not be written here: `"`, `'`, `\`, a comma and NUL.
  defp publication_names(%Bier.Config{events_publication: publication}),
    do: ~s("#{publication}")

  @impl true
  def handle_info(:bier_wal_retry_slot, state), do: create_slot(%{state | retry_timer: nil})
  def handle_info(_message, state), do: {:noreply, state}

  # 500ms doubling to a 30s ceiling, with jitter so N instances that lost
  # their slots together don't retry in lockstep.
  @initial_backoff 500
  @max_backoff 30_000
  defp next_backoff(nil), do: @initial_backoff

  defp next_backoff(previous) do
    ceiling = min(previous * 2, @max_backoff)
    ceiling - :rand.uniform(div(ceiling, 5))
  end

  @impl true
  def handle_data(<<?w, _start::64, _end::64, _clock::64, payload::binary>>, state) do
    {event, registry} = Pgoutput.decode(payload, state.registry)
    {:noreply, handle_event(event, %{state | registry: registry})}
  end

  # A keepalive carries the server's end of WAL. Every one is answered with a
  # standby status update, whether or not its "reply requested" flag is set.
  #
  # The server sets that flag from `wal_sender_timeout` alone: once half of it
  # has passed without hearing from the client (30s at the default), and
  # never when the timeout is disabled. But it also sends keepalives WITHOUT
  # the flag, which is how it reports WAL the stream had nothing to deliver
  # from (seen on PostgreSQL 17 after writes to an unpublished table, with
  # the timeout at its default and disabled alike). Answering only the
  # flagged ones left the slot's `confirmed_flush_lsn`, and so the WAL the
  # server must keep, to that timeout: measured there, the slot caught up
  # with skipped WAL after 30 seconds at the default, and not at all (45
  # seconds and counting) with `wal_sender_timeout = 0`. Answered, it
  # catches up at once in both.
  #
  # The answer never asks for a reply itself, so the two sides cannot ping
  # each other forever.
  def handle_data(<<?k, wal_end::64, _clock::64, _reply_requested>>, state) do
    ack = ack_lsn(state, wal_end)
    {:noreply, [<<?r, ack::64, ack::64, ack::64, now()::64, 0>>], state}
  end

  # CopyDone: Postgres ended the replication stream gracefully (e.g. the
  # slot was invalidated, or the server is shutting down). Reconnect rather
  # than idling on a connection that will never stream again.
  def handle_data(:done, state) do
    Logger.warning(
      "Bier WAL consumer for #{inspect(state.conf.name)} lost its replication stream " <>
        "(CopyDone); reconnecting"
    )

    {:disconnect, "replication stream ended (CopyDone)"}
  end

  # Any other frame (future protocol additions, or a bug upstream) — log and
  # keep the connection alive rather than crashing the process. Only the
  # frame's tag and size are logged, never its bytes: an unrecognised frame
  # can still carry row data, and this is the one place that would put it in
  # an operator's log file.
  def handle_data(other, state) do
    Logger.warning(
      "Bier WAL consumer for #{inspect(state.conf.name)} received an unexpected " <>
        "replication frame: #{describe_frame(other)}"
    )

    {:noreply, state}
  end

  defp describe_frame(<<tag, rest::binary>>),
    do: "tag #{inspect(<<tag>>)}, #{byte_size(rest) + 1} bytes"

  defp describe_frame(other) when is_binary(other), do: "empty frame"
  defp describe_frame(other), do: inspect(other)

  defp handle_event(%{kind: :begin}, state),
    do: %{state | tx: %{events: [], count: 0, bytes: 0, overflow: false, tables: MapSet.new()}}

  defp handle_event(
         %{kind: :commit, lsn: lsn, end_lsn: end_lsn, commit_at: commit_at},
         %{tx: tx} = state
       )
       when tx != nil do
    deliver(state, tx, lsn, commit_at)
    %{state | tx: nil, confirmed: raw_lsn(end_lsn)}
  end

  defp handle_event(%{kind: kind} = event, %{tx: tx} = state)
       when kind in [:insert, :update, :delete, :truncate] and tx != nil do
    tables = event_tables(event)
    weight = length(tables)
    bytes = event_bytes(event)
    tx = %{tx | tables: Enum.reduce(tables, tx.tables, &MapSet.put(&2, &1))}

    cond do
      tx.overflow ->
        %{state | tx: tx}

      # `events_max_tx_events` bounds the COUNT, but a transaction can blow
      # the process heap long before it trips: 9_999 updates to a table with
      # a 1MB text column is ~10GB accumulated under a 10_000-event cap. Cap
      # accumulated payload bytes too, and trip the same announced
      # `transaction_too_large` degradation on either limit.
      tx.count + weight > state.conf.events_max_tx_events or
          tx.bytes + bytes > @max_tx_bytes ->
        # Drop what was accumulated: `deliver/4`'s overflow clause discards
        # it anyway, and holding it for the rest of an arbitrarily long
        # transaction is exactly the heap growth this guard exists to stop.
        %{state | tx: %{tx | overflow: true, events: [], bytes: 0}}

      true ->
        %{
          state
          | tx: %{
              tx
              | events: [event | tx.events],
                count: tx.count + weight,
                bytes: tx.bytes + bytes
            }
        }
    end
  end

  # relation/type/origin/message frames, or data outside a tx: no-op.
  defp handle_event(_event, state), do: state

  defp deliver(state, %{overflow: true, tables: tables}, _lsn, _commit_at) do
    table_keys = MapSet.to_list(tables)
    forget(state, table_keys)

    for table_key <- table_keys,
        do:
          Events.broadcast_table(
            state.conf.name,
            table_key,
            {:bier_wal_reset, "transaction_too_large"}
          )

    :ok
  end

  defp deliver(_state, %{events: []}, _lsn, _commit_at), do: :ok

  defp deliver(state, %{events: events}, lsn, commit_at) do
    entries =
      events
      |> Enum.reverse()
      |> Enum.flat_map(&expand(&1, commit_at))
      |> Enum.with_index()
      |> Enum.map(fn {{table_key, event}, seq} -> {{lsn, seq}, table_key, event} end)

    retain(state, entries)

    for {cursor, table_key, event} <- entries,
        do:
          Events.broadcast_table(
            state.conf.name,
            table_key,
            {:bier_wal_event, table_key, cursor, event}
          )

    :ok
  end

  # Buffering is best-effort; LIVE delivery is not. If the Buffer call
  # fails — a timeout, or the Buffer dying mid-call in the instant before
  # `Bier.Wal.Supervisor`'s `:rest_for_one` restarts this process along with
  # it — letting the `GenServer.call` exit propagate would crash this
  # process on its own account, spending the WAL supervisor's restart budget
  # and resetting every subscriber. Announce the lost history for the
  # affected tables instead and keep streaming: resume degrades to a reset,
  # which is the contract, rather than a silent gap or a crash.
  defp retain(state, entries) do
    Buffer.append(state.conf.name, entries)
  catch
    :exit, _reason ->
      Logger.warning(
        "Bier WAL consumer for #{inspect(state.conf.name)} could not buffer a " <>
          "transaction (buffer unavailable); resume history for the affected " <>
          "tables is announced as lost"
      )

      for table_key <- entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq() do
        Events.broadcast_table(
          state.conf.name,
          table_key,
          {:bier_wal_reset, "history_evicted"}
        )
      end

      :ok
  end

  # The same guard for the drop an oversized transaction asks for. A Buffer
  # that cannot answer is either gone — and its history with it, which the
  # restart that follows announces — or busy, in which case the request is
  # still in its mailbox and the drop happens late. Neither is worth this
  # process, and the subscribers are told `transaction_too_large` either way.
  defp forget(state, table_keys) do
    Buffer.drop(state.conf.name, table_keys)
  catch
    :exit, _reason ->
      Logger.warning(
        "Bier WAL consumer for #{inspect(state.conf.name)} could not drop the history " <>
          "of an oversized transaction's tables (buffer unavailable)"
      )

      :ok
  end

  # Truncate touches several relations at once; fan a copy out per table so
  # each delivered event matches Render's singular `%{kind: :truncate,
  # relation: rel}` shape and gets its own cursor sequence.
  defp expand(%{kind: :truncate, relations: relations}, commit_at) do
    for rel <- relations,
        do: {{rel.schema, rel.table}, %{kind: :truncate, relation: rel, commit_at: commit_at}}
  end

  defp expand(%{relation: rel} = event, commit_at) do
    [{{rel.schema, rel.table}, Map.put(event, :commit_at, commit_at)}]
  end

  # The table keys an accumulated event touches, for cap/overflow accounting.
  # A truncate names N relations at once and is weighed accordingly, so
  # cap/overflow accounting counts the fanned-out events, not the single
  # wire message.
  defp event_tables(%{kind: :truncate, relations: relations}),
    do: Enum.map(relations, &{&1.schema, &1.table})

  defp event_tables(%{relation: rel}), do: [{rel.schema, rel.table}]

  # What to confirm in a standby status update. Outside a transaction
  # everything up to the server's `wal_end` has been decoded and fanned out,
  # so confirming it is both safe and necessary (it is what lets the server
  # release WAL). BETWEEN Begin and Commit it is not: `wal_end` is the
  # server's end of WAL, arbitrarily ahead of the transaction bier is still
  # assembling, so confirming it would ack rows that have not been delivered.
  # Confirm the last completed transaction's end LSN instead.
  #
  # This is currently belt-and-braces — the slot is TEMPORARY, so bier never
  # resumes from it and a too-eager ack could only cost WAL retention, not
  # data. It stops being belt-and-braces the moment the planned persistent-slot
  # opt-in lands: acking undelivered WAL there is a silent gap, exactly what
  # the feature's reset contract promises never to produce.
  #
  # Note for that feature (#153): `confirmed` is 0 only until the first
  # Commit after init/1, and it is NOT reset on reconnect (postgrex keeps the
  # module state across auto_reconnect, and handle_disconnect/1 and
  # handle_connect/1 reset only `tx` and `slot_backoff` — clearing `tx`
  # means a keepalive that lands before the new session's first Begin acks
  # `wal_end`, never a stale `confirmed` from a transaction the old session
  # abandoned). So inside the first transaction of a fresh stream this acks
  # either 0 or the previous stream's last end LSN. Both are server-side
  # no-ops: walsender ignores a flush position of InvalidXLogRecPtr, and
  # LogicalConfirmReceivedLocation never moves `confirmed_flush` backwards —
  # an under-ack costs at most WAL retention until the first Commit, never
  # data (the over-ack above is the dangerous direction). For an accurate
  # `pg_stat_replication.flush_lsn`, a persistent-slot implementation should
  # still seed `confirmed` on every (re)connect from the slot's
  # `consistent_point` (CREATE_REPLICATION_SLOT) or `confirmed_flush_lsn`
  # (reuse).
  defp ack_lsn(%{tx: nil}, wal_end), do: wal_end + 1
  defp ack_lsn(%{confirmed: confirmed}, _wal_end), do: confirmed

  # The decoder hands LSNs back as {hi, lo}; the wire wants the 64-bit int.
  defp raw_lsn({hi, lo}), do: hi * 0x1_0000_0000 + lo

  # A cheap upper bound on an event's payload: pgoutput delivers every value
  # as text (or :unchanged_toast / nil), so summing the binaries is both
  # accurate enough for a guard and O(columns) on data already in hand.
  defp event_bytes(%{kind: :truncate}), do: 0

  defp event_bytes(event) do
    values_bytes(Map.get(event, :row)) + values_bytes(Map.get(event, :old))
  end

  defp values_bytes(nil), do: 0

  defp values_bytes(values) do
    Enum.reduce(values, 0, fn
      {_name, value}, acc when is_binary(value) -> acc + byte_size(value)
      _other, acc -> acc
    end)
  end

  @epoch DateTime.to_unix(~U[2000-01-01 00:00:00Z], :microsecond)
  defp now, do: System.os_time(:microsecond) - @epoch
end
