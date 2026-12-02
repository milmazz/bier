defmodule Bier.Health do
  @moduledoc """
  Health checks backing the per-instance admin endpoints.

  `ready?/1` reports whether a named `Bier` instance can serve requests: its
  schema cache must have been loaded AND its Postgrex pool must answer a trivial
  query. The schema-cache check runs first and short-circuits, so a name with no
  cache returns `false` without touching (a possibly absent) connection pool.
  "Loaded" means an introspection completed, whatever it found: an instance
  whose exposed schemas hold only functions is ready.

  `wal_feed/1` reports on the WAL change feed separately. The feed is strictly
  additive — when it is given up on, the API and `channel=` streams keep
  serving — so it is deliberately not part of `ready?/1`: folding it in would
  have an orchestrator drain an instance that can still answer every request
  but a `table=` subscription.
  """

  alias Bier.Registry

  @doc """
  Returns `true` when the instance `name` is ready to serve requests:
  the schema cache has been loaded and the database answers `SELECT 1`.
  """
  @spec ready?(Bier.name()) :: boolean()
  def ready?(name) do
    schema_cache_loaded?(name) and database_responsive?(name)
  end

  @doc """
  The state of the instance `name`'s WAL change feed:

    * `:not_configured` — the instance has no `events_publication` (or is not
      running), so there is no feed to report on;
    * `:running` — the feed is configured and has not been given up on. A
      feed that is momentarily restarting or reconnecting still counts: its
      subscribers are told with a `bier:reset`, and it comes back by itself;
    * `:stopped` — the feed exhausted its restart budget and was given up on
      (`Bier.Wal.feed_stopped?/1`). Every `table=` subscription is refused
      with `503 BIER004` until the instance is restarted.

  Reads the instance's registered config and one `:persistent_term`; it never
  touches the database.
  """
  @spec wal_feed(Bier.name()) :: :running | :stopped | :not_configured
  def wal_feed(name) do
    case Registry.fetch_config(name) do
      {:ok, %Bier.Config{events_publication: publication}} when is_binary(publication) ->
        if Bier.Wal.feed_stopped?(name), do: :stopped, else: :running

      _ ->
        :not_configured
    end
  end

  defp schema_cache_loaded?(name) do
    Bier.SchemaCache.loaded?(name)
  end

  defp database_responsive?(name) do
    case Postgrex.query(Registry.via(name, Postgrex), "SELECT 1", []) do
      {:ok, _result} -> true
      {:error, _reason} -> false
    end
  rescue
    DBConnection.ConnectionError -> false
    Postgrex.Error -> false
  catch
    :exit, _ -> false
  end
end
