defmodule Bier.Events do
  @moduledoc """
  Request handler for the realtime events endpoint (`GET /<events_path>`).

  Bridges Postgres NOTIFY, and the WAL change feed, to Server-Sent Events:
  authenticates with the instance's standard JWT gate FIRST (a tokenless
  request on a JWT-protected instance is 401 regardless of subscription
  validity — this prevents an unauthenticated channel/table-enumeration
  oracle), then validates the requested `channel=` subscriptions against the
  `events_channels` allowlist and the requested `table=` subscriptions
  against `db_schemas` exposure and `Bier.Wal.Authorize` (publication
  membership + RLS + per-role column grants — the same uniform-refusal shape
  so the endpoint cannot be used as an existence oracle either), then holds
  the connection open inside the Bandit connection process, relaying
  `{:bier_event, channel, payload}`
  messages from `Bier.Events.Listener` and `{:bier_wal_event, ...}` /
  `{:bier_wal_reset, ...}` messages from `Bier.Wal.Consumer` (via
  `Bier.Events.Registry`) as SSE frames.

  Channel delivery is fire-and-forget (at-most-once): NOTIFY is ephemeral, so
  a `channel=` event fired while a client is disconnected is lost. Table
  delivery is different: `Bier.Wal.Buffer` retains a bounded ring of recent
  history per table, and a reconnecting client that sends `Last-Event-ID`
  (as a header, or a `last_event_id` query param for clients that cannot set
  arbitrary headers — the header wins when both are present) has it replayed
  before rejoining the live stream. A cursor the buffer can no longer honor
  gets an explicit `bier:reset` frame instead of a silent gap — reason
  `history_evicted` when the ring evicted or dropped it or a DDL changed
  the table's columns, `stream_restarted` when it is from before a bier
  (consumer) restart; a missing or malformed id just starts at the live
  head. Clients also get a `retry:` hint and periodic keepalive comments.

  A stream the server ends on its own — the role's privileges revoked, the
  token expired, the WAL feed given up on — ends with one terminal
  `bier:closed` frame naming the reason, and while the
  feed is given up on, table subscriptions and resumes are refused with
  `503 BIER004` before streaming.
  """

  import Plug.Conn

  alias Bier.Events.SSE
  alias Bier.Plugs.ActionController
  alias Bier.Wal.{Authorize, Buffer, Cursor, Render}

  # A subscriber that stops reading (a slow client, or a dead TCP peer the
  # OS hasn't noticed yet) lets WAL frames pile up in this process's own
  # mailbox. Past a high-water mark the connection is closed instead of
  # growing our heap unbounded; the client reconnects with `Last-Event-ID`
  # and replays from `Bier.Wal.Buffer`'s ring instead.
  #
  # The mark cannot be a fixed number. `Bier.Wal.Consumer` delivers a
  # committed transaction's events in one burst, so a subscriber that is
  # perfectly caught up holds the whole transaction in its mailbox the moment
  # it commits — up to `events_max_tx_events` messages, by the consumer's own
  # cap. A mark below that cap (it used to be 1,000, against a default cap of
  # 10,000) disconnects every subscriber of a table on any transaction
  # between the two sizes, however fast they read. So the mark is the cap
  # plus this much headroom for what arrives while the burst is drained.
  @queue_slack 1_000

  @doc false
  @spec high_water_mark(Bier.Config.t()) :: pos_integer()
  def high_water_mark(%{events_max_tx_events: max_tx_events}), do: max_tx_events + @queue_slack

  @doc false
  @spec queue_overloaded?(non_neg_integer()) :: boolean()
  def queue_overloaded?(mark) do
    {:message_queue_len, len} = Process.info(self(), :message_queue_len)
    len > mark
  end

  @doc """
  True when this request targets the events endpoint: the feature is enabled
  (a non-empty channel allowlist or a configured WAL publication) and the
  path is exactly the configured segment.
  """
  @spec handles?(Plug.Conn.t(), Bier.Config.t()) :: boolean()
  def handles?(%Plug.Conn{path_info: [segment]}, config) do
    # Relation resolution percent-decodes its segment too (see
    # `Bier.Plugs.ActionController`'s `decode_segment/1`); the events
    # reservation must agree, e.g. `/event%73` also matches `events_path`.
    (config.events_channels != [] or config.events_publication != nil) and
      URI.decode(segment) == config.events_path
  end

  def handles?(_conn, _config), do: false

  @doc """
  Handle a subscription request. Returns the streaming `Plug.Conn` (which
  only comes back once the client disconnects) or an `{:error, reason}` for
  `Bier.Plugs.FallbackController`.
  """
  @spec handle(Plug.Conn.t(), Bier.Config.t()) :: Plug.Conn.t() | {:error, term()}
  def handle(%Plug.Conn{method: "GET"} = conn, config) do
    with {:ok, conn} <- ActionController.maybe_auth(bearer_fallback(conn), config),
         {:ok, role} <- enter_auth_context(conn, config),
         {:ok, channels, tables} <- parse_subscriptions(conn, config),
         :ok <- authorize(channels, config),
         {:ok, columns} <- authorize_tables(conn, tables, config, role),
         :ok <- feed_available(tables, config),
         :ok <- negotiate(conn) do
      stream(conn, config, channels, tables, columns, role)
    end
  end

  def handle(_conn, _config), do: {:error, :method_not_allowed}

  # A subscription is a long-lived read, and it is admitted the way a read is:
  # by entering the request's auth context — the role switch, the `request.*`
  # GUCs and, when one is configured, `db-pre-request` — once, when the
  # subscription is requested. What that raises is the response, exactly as on
  # `GET /<relation>`. Nothing else on this endpoint opens the request's
  # transaction, which is why it has to be explicit.
  #
  # Two things are decided there and nowhere else here:
  #
  #   * whether the connecting role may become the token's role at all. A
  #     verified signature says who issued the token, not that this database
  #     lets the authenticator assume the role it names; a role that does not
  #     exist, or one the authenticator was never granted, fails the switch
  #     (`22023`, `42501`). `table=` subscriptions check membership in
  #     `Bier.Wal.Authorize`, but a `channel=` subscription touches the
  #     database nowhere else, so without this such a token was handed a
  #     stream;
  #   * whatever the operator's `db-pre-request` hook enforces: a revoked
  #     token, an API key, a downgraded role.
  #
  # The role it returns is the one the context ends in — the token's, or the
  # one the hook switched to (`SET LOCAL ROLE`). Every read runs as that role,
  # so it is the role a `table=` subscription is authorized as, now and on
  # every later recheck: judged by the token's role instead, a request the
  # hook had downgraded was refused `GET /orders` and still handed the table's
  # row images here.
  #
  # It costs one short transaction per subscription request on an instance with auth
  # configured. An instance with none (`Bier.Auth.applicable?/1`) has no
  # context to enter and pays nothing; its `nil` role is the connection's own.
  defp enter_auth_context(conn, config) do
    case ActionController.auth_setup(conn, config) do
      nil ->
        {:ok, nil}

      auth ->
        pool = Bier.Registry.via(config.name, Postgrex)

        with {:ok, %Postgrex.Result{rows: [[role]]}} <-
               Bier.QueryExecutor.query_in_context(pool, "SELECT current_user::text", [], auth),
             do: {:ok, role}
    end
  end

  # Collect every `channel`/`table` query param, each split on commas and
  # deduplicated. Repeated params and comma lists are equivalent. Tables
  # resolve to `{schema, name}`: an unqualified name resolves against the
  # first exposed schema, a qualified `schema.name` splits on the FIRST dot.
  # Subscriptions may be channels, tables, or both — only having neither is
  # the existing `:events_missing_channel` error.
  defp parse_subscriptions(conn, config) do
    params = URI.query_decoder(conn.query_string)

    channels = params |> collect("channel") |> Enum.uniq()

    tables =
      params
      |> collect("table")
      |> Enum.map(fn name ->
        case String.split(name, ".", parts: 2) do
          [table] -> {hd(config.db_schemas), table}
          [schema, table] -> {schema, table}
        end
      end)
      |> Enum.uniq()

    if channels == [] and tables == [] do
      {:error, :events_missing_channel}
    else
      {:ok, channels, tables}
    end
  end

  defp collect(params, key) do
    Enum.flat_map(params, fn
      {^key, value} -> String.split(value, ",", trim: true)
      _other -> []
    end)
  end

  defp authorize(channels, config) do
    case Enum.find(channels, &(&1 not in config.events_channels)) do
      nil -> :ok
      unknown -> {:error, {:events_unknown_channel, unknown}}
    end
  end

  defp authorize_tables(_conn, [], _config, _role), do: {:ok, %{}}

  # The refusals below are byte-identical, but they are not all equally
  # EXPENSIVE: the exposure/reserved-name gate and the `events_publication:
  # nil` gate answer with no database round trip of their own (the request
  # has made one already, in `enter_auth_context/2`, when auth is
  # configured), while the
  # publication/RLS/privilege gate costs one short transaction. A determined
  # observer can time the difference and learn which gate fired — that leaks
  # configuration (whether a schema is exposed, whether the feature is on),
  # never data or the existence of a table. Equalising it would mean issuing
  # a pointless query on the cheap paths; the trade is deliberate and
  # recorded here so the "one indistinguishable shape" claim is not read as
  # stronger than it is.
  #
  # `table=` may only reference schemas this instance actually exposes
  # (`db_schemas`) — a request naming an unexposed schema is refused before
  # any table is looked at (no further DB round trip, no publication check),
  # through the
  # SAME uniform shape as every other refusal below: the first offending
  # table in request order, so a qualified name still can't be used to
  # probe which schemas are configured.
  defp authorize_tables(conn, tables, config, role) do
    case Enum.find(tables, &refused_outright?(&1, config)) do
      {schema, table} -> {:error, {:events_unknown_table, schema <> "." <> table}}
      nil -> authorize_published_tables(conn, tables, config, role)
    end
  end

  # Refused before any database work, through the same uniform shape as
  # every other refusal: a schema this instance does not expose, or a table
  # whose name would claim the `bier:` prefix the stream reserves for its own
  # control frames (`event: bier:reset`, `event: bier:closed`).
  # `events_channels` is held to the same reservation in `Bier.Config`; this
  # is the half of it that cannot be checked at boot, because the name comes
  # from the database. A name holding a line break is refused for the same
  # reason: it is written as the frame's `event:` field, where a line break
  # starts a field of its own (`"orders\nevent: bier:closed"`).
  defp refused_outright?({schema, table}, config) do
    schema not in config.db_schemas or String.starts_with?(table, "bier:") or
      String.contains?(schema <> table, ["\r", "\n"])
  end

  # WAL table subscriptions require `events_publication`. `tables` is
  # guaranteed non-empty here (the `[]` clause on `authorize_tables/4`
  # precedes it), so naming the first REQUESTED table renders through the
  # exact same `{:events_unknown_table, "schema.table"}` shape and BIER003
  # envelope as an unpublished/RLS-enabled/unprivileged table — the client
  # only ever sees its own table name echoed back, the same way it would if
  # the publication were configured, so this still can't be used to learn
  # whether table subscriptions are enabled at all.
  defp authorize_published_tables(
         _conn,
         [{schema, table} | _],
         %{events_publication: nil},
         _role
       ),
       do: {:error, {:events_unknown_table, schema <> "." <> table}}

  defp authorize_published_tables(_conn, tables, config, role) do
    pool = Bier.Registry.via(config.name, Postgrex)
    Authorize.check(pool, role, config.events_publication, tables)
  rescue
    # A verified JWT can carry a role absent from pg_roles (`has_column_
    # privilege` then raises `undefined_object`); a checked-out connection
    # can also be lost/time out mid-check. Surface both through the ordinary
    # Postgrex/DBConnection error paths (FallbackController already maps
    # both) instead of crashing to a raw 500.
    error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # A subscription with any `table=` in it — and so every `Last-Event-ID`
  # resume, which only ever replays tables — is refused with `503 BIER004`
  # once the WAL feed has been given up on (`Bier.Wal.Watcher`): it could
  # only ever stream silence. Checked AFTER authorization, so the refusals
  # that say something about a table keep their uniform BIER003 shape and
  # ordering; this one says nothing about any table. Channel-only
  # subscriptions are NOTIFY, not the WAL feed, and are unaffected.
  defp feed_available([], _config), do: :ok

  defp feed_available(_tables, config) do
    if Bier.Wal.feed_stopped?(config.name), do: {:error, :events_feed_unavailable}, else: :ok
  end

  # The browser EventSource API cannot set request headers, so this endpoint
  # (only) also accepts the JWT as an `access_token` query param. The header
  # wins when both are present; the fallback is materialized as a synthetic
  # Authorization header so Bier.Auth stays the single verification path.
  defp bearer_fallback(conn) do
    with [] <- get_req_header(conn, "authorization"),
         token when is_binary(token) and token != "" <- access_token(conn) do
      put_req_header(conn, "authorization", "Bearer " <> token)
    else
      _ -> conn
    end
  end

  defp access_token(conn) do
    conn.query_string
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {"access_token", value} -> value
      _other -> nil
    end)
  end

  # The only producer here is text/event-stream; a missing Accept, a wildcard,
  # or text/* admits it. Anything else is PostgREST's 406 (PGRST107).
  defp negotiate(conn) do
    case get_req_header(conn, "accept") do
      [] ->
        :ok

      [accept | _] ->
        if accepts_event_stream?(accept), do: :ok, else: {:error, {:not_acceptable, accept}}
    end
  end

  defp accepts_event_stream?(accept) do
    accept
    |> String.split(",")
    |> Enum.map(fn entry -> entry |> String.split(";") |> hd() |> String.trim() end)
    |> Enum.any?(&(&1 in ["*/*", "text/*", "text/event-stream", ""]))
  end

  defp stream(conn, config, channels, tables, columns, role) do
    metadata = %{instance: config.name, channels: channels, tables: tables}
    start = Bier.Telemetry.events_subscribe_start(metadata)

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream; charset=utf-8")
      |> put_resp_header("cache-control", "no-store")
      # Stops buffering reverse proxies (nginx et al.) from absorbing frames.
      |> put_resp_header("x-accel-buffering", "no")
      |> put_recheckable_close_header(tables)
      |> send_chunked(200)

    case chunk(conn, SSE.preamble()) do
      {:ok, conn} ->
        schedule_token_expiry(conn)
        Enum.each(channels, &Bier.Events.Registry.register(config.name, &1))
        Enum.each(tables, &Bier.Events.Registry.register_table(config.name, &1, role))

        # The epoch is read AFTER registering. A stream restart sets the
        # Buffer's epoch before it announces itself to the registered
        # subscribers, so this process either reads the new one here or is
        # told to read it again (`deliver_reset/7`).
        sub = %{
          columns: columns,
          tables: tables,
          names: table_names(tables, config),
          epoch: wal_epoch(config.name, tables)
        }

        # Registration happens BEFORE replay, so an event landing while
        # history is being replayed is already queued in this process's
        # mailbox and gets delivered again by `loop/6` right after — an
        # accepted, documented at-least-once duplicate window (the client
        # dedupes by `id:`), not a gap.
        #
        # The feed flag is checked again AFTER registering: a give-up that
        # landed between `feed_available/2` and the registration above
        # announced itself to the subscribers registered at the time, which
        # did not include this one. `Bier.Wal.Watcher` sets the flag before
        # announcing, so a subscriber either was told or sees the flag here.
        if tables != [] and Bier.Wal.feed_stopped?(config.name) do
          close_with(conn, :feed_stopped, 0, start, metadata)
        else
          resume_then_loop(conn, config, sub, start, metadata)
        end

      {:error, reason} ->
        finish(conn, 0, start, Map.put(metadata, :reason, reason))
    end
  end

  defp resume_then_loop(conn, config, sub, start, metadata) do
    case resume(conn, config, sub) do
      {:live, conn, delivered} ->
        loop(conn, config, sub, delivered, start, metadata)

      {:error, reason, delivered} ->
        finish(conn, delivered, start, Map.put(metadata, :reason, reason))
    end
  end

  # Headers are flushed right here (send_chunked/2 below), before `loop/6`
  # learns why the stream eventually ends — so keepalive can't be decided
  # at `finish/4` time; it has to be declared once, up front. But only WAL
  # table subscribers can ever receive `{:bier_wal_recheck}` (pure NOTIFY
  # connections aren't registered in `table_subscribers/1` — see
  # `Bier.Wal.notify_recheck/1`), so a channel-only subscription has
  # nothing to gain from declaring the connection non-keepalive: it forces
  # a fresh TCP/TLS handshake on every reconnect of the already-shipped
  # NOTIFY endpoint for no benefit. Scope the header to `tables != []`.
  defp put_recheckable_close_header(conn, []), do: conn

  defp put_recheckable_close_header(conn, _tables) do
    # `connection` is a hop-by-hop header: RFC 9113 §8.2.2 makes any HTTP/2
    # message carrying one malformed, and Bandit passes plug response
    # headers through verbatim on h2 (only cookies are special-cased). A
    # browser `EventSource` against an instance on `scheme: :https` — where
    # Bandit advertises h2 via ALPN — would therefore reset the stream with
    # ERR_HTTP2_PROTOCOL_ERROR every time. Scope it to HTTP/1.1, the only
    # protocol where it is both legal and load-bearing.
    case get_http_protocol(conn) do
      :"HTTP/1.1" -> put_resp_header(conn, "connection", "close")
      _other -> conn
    end
  end

  # The `event:` field for each subscribed table: derived from the
  # RESOLVED schema, not from how the client spelled it — qualified iff
  # that schema differs from the instance's default, so a redundant
  # `table=<default_schema>.orders` still renders as unqualified `orders`.
  defp table_names(tables, config) do
    default = hd(config.db_schemas)

    Map.new(tables, fn {schema, table} = key ->
      {key, if(schema == default, do: table, else: schema <> "." <> table)}
    end)
  end

  # `Last-Event-ID` (header, then `last_event_id` query param fallback) is
  # resolved into either the live head or replayed history. Returns
  # `{:live, conn, delivered}` — `delivered` counts frames written here so
  # the caller's telemetry stays accurate whether resume replayed history,
  # sent a reset, or did neither — or `{:error, reason, delivered}` on a
  # write failure (mirrors the preamble's own `chunk/2` error shape).
  defp resume(conn, config, sub) do
    case last_event_id(conn) do
      nil ->
        {:live, conn, 0}

      raw ->
        case Cursor.parse_with_epoch(raw) do
          # A malformed id is not a protocol error; start at the live head.
          :error -> {:live, conn, 0}
          {:ok, cursor, epoch} -> replay(conn, config, sub, {cursor, epoch})
        end
    end
  end

  # The epoch the WAL feed is on (cluster and timeline), rendered into every `id:` this
  # subscriber is sent (`Bier.Wal.Cursor`). `nil` — an `id:` without one —
  # for a subscription with no tables, and when the Buffer cannot say.
  defp wal_epoch(_name, []), do: nil

  defp wal_epoch(name, _tables) do
    Buffer.epoch(name)
  catch
    :exit, _reason -> nil
  end

  # Nothing to replay for a channel-only subscription: skip the Buffer
  # entirely rather than calling `Buffer.generation/1`, which would crash
  # (no Buffer process exists) on an instance with WAL disabled entirely
  # (`events_publication: nil`) — the only shape a table-less `sub` can have,
  # since `authorize_tables/4` already refuses table subscriptions there.
  defp replay(conn, _config, %{tables: []}, _cursor), do: {:live, conn, 0}

  defp replay(conn, config, sub, {cursor, epoch}) do
    case replay_from_buffer(config.name, sub.tables, cursor, epoch) do
      # The Buffer says WHY it cannot resume, and that reason is passed
      # through verbatim: a client told `history_evicted` after a restart
      # would recover as if only its own subscription fell behind, when in
      # fact everything before the restart is gone (#150).
      {:reset, reason} ->
        payload = Bier.json_library().encode!(%{"reason" => reason})

        case chunk_or_halt(conn, SSE.frame("bier:reset", payload)) do
          {:live, conn} -> {:live, conn, 0}
          {:error, reason} -> {:error, reason, 0}
        end

      {:ok, entries} ->
        Enum.reduce_while(entries, {:live, conn, 0}, fn {c, table_key, event},
                                                        {:live, conn, delivered} ->
          allowed = Map.fetch!(sub.columns, table_key)
          json = Render.data(event, event.commit_at, allowed)
          name = Map.fetch!(sub.names, table_key)
          id = Cursor.encode(c, sub.epoch)
          frame = SSE.frame(name, Bier.json_library().encode!(json), id)

          case chunk_or_halt(conn, frame) do
            {:live, conn} -> {:cont, {:live, conn, delivered + 1}}
            {:error, reason} -> {:halt, {:error, reason, delivered}}
          end
        end)
    end
  end

  # `Buffer.replay_after/4` already degrades a Buffer that dies mid-replay
  # to an announced restart; the generation read that precedes it gets the
  # same treatment, so a Buffer between crash and restart (or gone for good
  # with a WAL supervisor that gave up) costs the client a `bier:reset`,
  # never a request that crashes after its 200 was sent.
  #
  # The cursor's epoch goes with it: a cursor issued in another epoch is a
  # position in another history, whatever the position (`Bier.Wal.Buffer`).
  defp replay_from_buffer(name, tables, cursor, epoch) do
    Buffer.replay_after(name, tables, cursor, Buffer.generation(name), epoch)
  catch
    :exit, _reason -> {:reset, "stream_restarted"}
  end

  defp chunk_or_halt(conn, iodata) do
    case chunk(conn, iodata) do
      {:ok, conn} -> {:live, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  # The browser EventSource API cannot set arbitrary headers on the FIRST
  # connect either, so this endpoint also accepts the resume cursor as a
  # `last_event_id` query param; browsers DO send `Last-Event-ID` on their
  # own automatic reconnects, so the header wins whenever both are present.
  defp last_event_id(conn) do
    case get_req_header(conn, "last-event-id") do
      [id | _] ->
        id

      [] ->
        conn.query_string
        |> URI.query_decoder()
        |> Enum.find_value(fn
          {"last_event_id", value} -> value
          _other -> nil
        end)
    end
  end

  # A subscription is one request that can outlive its own credential by
  # days: the JWT is verified at connect and never looked at again, so a
  # token that expired — or a user who was deprovisioned — would keep
  # receiving row images for as long as the socket stayed open. Every other
  # endpoint re-validates `exp` on every request; this is that check's
  # equivalent for a long-lived stream. The stream ends with a `bier:closed`
  # `token_expired` frame. An `EventSource` reconnect would resend the SAME
  # (expired) token, get the 401 it has been owed, and give up for good, so
  # a client has to open a NEW `EventSource` with a fresh token (and
  # `last_event_id=` to resume).
  #
  # `@token_skew_seconds` mirrors `Bier.JWT`'s own allowance, so the stream
  # closes at exactly the moment a fresh request with the same token would
  # start being refused. A subscription with no token, or a token with no
  # `exp`, has no deadline — the same semantics the request path gives them.
  @token_skew_seconds 30

  # Where the expiry timer's reference is kept, so `release/1` can cancel it.
  @token_timer {__MODULE__, :token_timer}

  defp schedule_token_expiry(conn) do
    with %{claims_json: claims_json} <- conn.assigns[:bier_auth],
         {:ok, %{"exp" => exp}} when is_number(exp) <- decode_claims(claims_json) do
      deadline = trunc((exp + @token_skew_seconds) * 1000) - System.system_time(:millisecond)
      timer = Process.send_after(self(), :bier_token_expired, max(deadline, 0))
      Process.put(@token_timer, timer)
    end

    :ok
  end

  defp decode_claims(claims_json) do
    case Bier.json_library().decode(claims_json) do
      {:ok, claims} when is_map(claims) -> {:ok, claims}
      _other -> :error
    end
  rescue
    _error -> :error
  end

  # Runs in the Bandit connection process, which can outlive the stream (see
  # `release/1`, which every exit from this loop goes through by way of
  # `finish/4`). A failed write (client gone) ends the
  # loop; detection of a silent disconnect is bounded by the heartbeat.
  # `sub` (`%{columns, tables, names, epoch}`) is the per-subscriber WAL
  # state: the column allowlist per table, the subscribed table keys, their
  # rendered `event:` names, and the epoch its cursors are stamped with. The
  # role authorization was checked against is not here: it is the value of
  # the subscriber's Registry entry, where a recheck reads it.
  defp loop(conn, config, sub, delivered, start, metadata) do
    receive do
      # Only what THIS subscription asked for is written. The connection process
      # can serve one subscription after another (`release/1`), and a broadcast
      # that was already on its way when the previous one unregistered may still
      # be in the mailbox when the next one starts reading it: an event for a
      # channel or table this subscriber never named is dropped, not delivered
      # to whoever holds the socket now.
      {:bier_event, channel, payload} ->
        if channel in metadata.channels do
          deliver_notification(conn, config, sub, delivered, start, metadata, {channel, payload})
        else
          loop(conn, config, sub, delivered, start, metadata)
        end

      {:bier_wal_event, table_key, cursor, event} ->
        if is_map_key(sub.columns, table_key) do
          wal_event = {table_key, cursor, event}
          deliver_wal_event(conn, config, sub, delivered, start, metadata, wal_event)
        else
          loop(conn, config, sub, delivered, start, metadata)
        end

      {:bier_wal_reset, reset_reason} ->
        deliver_reset(conn, config, sub, delivered, start, metadata, reset_reason)

      {:bier_wal_recheck, verdict} ->
        recheck(conn, config, sub, delivered, start, metadata, verdict)

      :bier_token_expired ->
        close_with(conn, :token_expired, delivered, start, metadata)

      # The WAL feed was given up on (`Bier.Wal.Watcher`). Only table
      # subscribers are told, and a subscription mixing `channel=` with
      # `table=` is closed too: its table half can never deliver again, and
      # a stream that silently became NOTIFY-only would be the one
      # degradation nobody announced. The client may reconnect channel-only.
      :bier_wal_feed_stopped ->
        close_with(conn, :feed_stopped, delivered, start, metadata)
    after
      config.events_heartbeat_interval ->
        case chunk(conn, SSE.heartbeat()) do
          {:ok, conn} ->
            loop(conn, config, sub, delivered, start, metadata)

          {:error, reason} ->
            finish(conn, delivered, start, Map.put(metadata, :reason, reason))
        end
    end
  end

  # `bier:reset` carries no `id:` — there is nothing to resume from a reset —
  # and the loop keeps running: the client stays subscribed across the
  # consumer's reconnect.
  #
  # A restarted stream may be a stream from another server (a failover, a
  # cutover), in another epoch. The consumer sends this message after the Buffer's new
  # generation, and before any event of it, so this is the moment to read the
  # epoch the following `id:`s are issued in.
  defp deliver_reset(conn, config, sub, delivered, start, metadata, reset_reason) do
    payload = Bier.json_library().encode!(%{"reason" => reset_reason})

    sub =
      if reset_reason == "stream_restarted",
        do: %{sub | epoch: wal_epoch(config.name, sub.tables)},
        else: sub

    case chunk(conn, SSE.frame("bier:reset", payload)) do
      {:ok, conn} ->
        loop(conn, config, sub, delivered, start, metadata)

      {:error, reason} ->
        finish(conn, delivered, start, Map.put(metadata, :reason, reason))
    end
  end

  # A NOTIFY for a subscribed channel. The same mailbox guard as WAL delivery
  # below: every message this process is sent counts toward one mailbox, and
  # a `channel=` subscriber that reads slower than notifications arrive would
  # otherwise queue them without limit. There is nothing to resume from — a
  # notification is at-most-once by contract — so the client simply
  # reconnects and carries on from the live head, as after any disconnect.
  defp deliver_notification(conn, config, sub, delivered, start, metadata, {channel, payload}) do
    if queue_overloaded?(high_water_mark(config)) do
      finish(conn, delivered, start, Map.put(metadata, :reason, :overloaded))
    else
      case chunk(conn, SSE.frame(channel, payload)) do
        {:ok, conn} ->
          loop(conn, config, sub, delivered + 1, start, metadata)

        {:error, reason} ->
          finish(conn, delivered, start, Map.put(metadata, :reason, reason))
      end
    end
  end

  # Split out of `loop/6`'s `{:bier_wal_event, ...}` clause to keep it
  # under credo's complexity threshold. A subscriber whose mailbox has
  # backed up past the high-water mark (`high_water_mark/1`) is cut loose
  # here, before rendering or writing anything: the client reconnects and
  # resumes via `Last-Event-ID` instead of this process growing its heap
  # forever behind a slow (or dead) peer.
  defp deliver_wal_event(conn, config, sub, delivered, start, metadata, wal_event) do
    {table_key, cursor, event} = wal_event

    if queue_overloaded?(high_water_mark(config)) do
      finish(conn, delivered, start, Map.put(metadata, :reason, :overloaded))
    else
      allowed = Map.fetch!(sub.columns, table_key)
      json = Render.data(event, event.commit_at, allowed)
      payload = Bier.json_library().encode!(json)
      name = Map.fetch!(sub.names, table_key)
      frame = SSE.frame(name, payload, Cursor.encode(cursor, sub.epoch))

      case chunk(conn, frame) do
        {:ok, conn} ->
          loop(conn, config, sub, delivered + 1, start, metadata)

        {:error, reason} ->
          finish(conn, delivered, start, Map.put(metadata, :reason, reason))
      end
    end
  end

  # A schema reload is the signal that privileges may have changed under a
  # live subscriber. `Bier.Wal.notify_recheck/1` re-runs the subscribe-time
  # check centrally — once per distinct role, against the union of that
  # role's tables — and pushes each subscriber the verdict, so this clause
  # only applies it. Doing the query here instead would mean one checkout
  # per subscriber against a pool of `pool_size` (default 10) every time
  # anything reloaded the schema cache.
  #
  # `{:ok, columns}` continues with the FRESH map: grants may merely have
  # narrowed (a partial-grant role losing one of several visible columns),
  # and reusing the remembered map would keep streaming a column the role
  # can no longer see. `:revoked` closes the stream rather than keep leaking
  # rows — after one terminal `bier:closed` frame saying so (see
  # `close_with/5`). `:keep` means the check could not be completed (a
  # transient database error or pool contention, not evidence of lost
  # privilege — see `Bier.Wal.notify_recheck/1`), so the subscription stands
  # and the next reload gets another chance.
  #
  # A pure NOTIFY connection (`sub.tables == []`) is never registered as a
  # table subscriber, so it cannot receive any of these.
  defp recheck(conn, config, sub, delivered, start, metadata, verdict) do
    case verdict do
      {:ok, columns} ->
        loop(conn, config, %{sub | columns: columns}, delivered, start, metadata)

      :keep ->
        loop(conn, config, sub, delivered, start, metadata)

      :revoked ->
        close_with(conn, :revoked, delivered, start, metadata)
    end
  end

  # Ends a stream the SERVER decided to end — `:revoked`, `:token_expired`,
  # `:feed_stopped` — with one terminal `bier:closed` frame naming why.
  #
  # A bare close is indistinguishable, from the client's side, from a
  # network drop, and `EventSource` answers a drop by reconnecting on its
  # own. Each of these reconnects is doomed: re-authorization fails (`404
  # BIER003`, or `401 22023` for a dropped role), the expired token is
  # resent (`401`), or the feed is gone (`503 BIER004`) — and `EventSource`
  # treats any response other than `200 text/event-stream` as fatal and
  # stops retrying FOR GOOD: a silently dead subscription that nothing short
  # of a page reload revives. The frame lets a client stop deliberately and
  # decide what to do next (a fresh token, a re-grant, an operator).
  #
  # `bier:closed`, deliberately NOT `bier:reset`: a reset means "history is
  # gone, re-bootstrap and keep listening" and the connection stays open
  # across it; this one means "this stream is over" and the connection
  # ends. No `id:` — there is nothing to resume from it. Best-effort: if the
  # write fails the client is already gone, and the stream ends either way,
  # so telemetry still reports the termination under `reason`.
  defp close_with(conn, reason, delivered, start, metadata) do
    payload = Bier.json_library().encode!(%{"reason" => Atom.to_string(reason)})

    conn =
      case chunk(conn, SSE.frame("bier:closed", payload)) do
        {:ok, conn} -> conn
        {:error, _reason} -> conn
      end

    finish(conn, delivered, start, Map.put(metadata, :reason, reason))
  end

  defp finish(conn, delivered, start, metadata) do
    release(metadata)
    Bier.Telemetry.events_subscribe_stop(start, delivered, metadata)
    conn
  end

  # Take the subscription out of the process that carried it. "The process
  # dies and its registry entries with it" is true of an HTTP/2 stream and of
  # a connection that was closed, but not of an HTTP/1.1 connection whose
  # stream ended cleanly: a `channel=`-only response sends no `Connection:
  # close`, so after a `bier:closed` Bandit keeps the connection — this very
  # process — for the next request. Left registered, it would go on receiving
  # every event of the old subscription; the client that reopens on the same
  # socket (as the guide tells it to after `token_expired`) would register a
  # second time and get each NOTIFY twice, and behind a proxy's connection
  # pool the next client on the socket would be sent channels it never asked
  # for.
  #
  # So: unregister, cancel the expiry timer, and drop what is already in the
  # mailbox for the subscription that just ended. A broadcast that looked the
  # entries up a moment before they were removed can still land afterwards;
  # between requests Bandit discards a message it does not know.
  defp release(%{instance: name, channels: channels, tables: tables}) do
    Enum.each(channels, &Bier.Events.Registry.unregister(name, &1))
    Enum.each(tables, &Bier.Events.Registry.unregister_table(name, &1))

    case Process.delete(@token_timer) do
      nil -> :ok
      timer -> Process.cancel_timer(timer)
    end

    drain()
  end

  defp drain do
    receive do
      {:bier_event, _channel, _payload} -> drain()
      {:bier_wal_event, _table_key, _cursor, _event} -> drain()
      {:bier_wal_reset, _reason} -> drain()
      {:bier_wal_recheck, _verdict} -> drain()
      :bier_token_expired -> drain()
      :bier_wal_feed_stopped -> drain()
    after
      0 -> :ok
    end
  end
end
