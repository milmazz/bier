defmodule Bier.StatementCache do
  @moduledoc false

  # Query options for Postgrex's per-connection prepared-statement cache
  # (`db_prepared_statements`, PostgREST db-prepared-statements, issue #127).
  #
  # `cache_statement:` makes Postgrex prepare the statement once per connection
  # under the given name and reuse it while the SQL text matches, skipping the
  # parse step on every repeat. DDL that invalidates a cached plan surfaces once
  # as SQLSTATE 0A000 and Postgrex drops the entry, so the next request
  # re-prepares cleanly.
  #
  # The name is one of a FIXED number of slots, chosen by a hash of the SQL. It
  # was a SHA-1 of the SQL — one name per distinct text, kept by every pool
  # connection and its backend for as long as the connection lived. But the
  # text is largely the request's: an alias, a JSON-path key, the arity of an
  # `in` list, a literal LIMIT or OFFSET. So the number of names was the
  # client's to choose, and each one was a prepared statement held on the
  # database server and an entry in Postgrex's cache, with nothing to evict
  # either: a crawler paging through a table added one per page, and a loop
  # varying an alias added them as fast as it could send requests.
  #
  # With slots there is nothing to evict, because nothing accumulates. Two
  # statements that land in the same slot replace each other: Postgrex compares
  # the cached entry's SQL before reusing a name (`cached_query/2`), and on a
  # mismatch closes the old statement and prepares the new one under it. So a
  # shared slot costs a re-parse — what running without the cache costs — and
  # can never run the wrong statement. A connection holds at most `@slots`
  # statements however many distinct texts it is asked to run.
  #
  # 512 slots leave a few dozen hot statement shapes almost always in slots of
  # their own (the usual case for an API), while bounding the worst case to a
  # few megabytes of prepared statements per backend.
  @slots 512

  @doc "The number of statement names — the most one connection ever holds."
  @spec slots() :: pos_integer()
  def slots, do: @slots

  @doc """
  Query options to append to a hot-path `Postgrex.query/4` call: a
  `cache_statement:` name — the SQL's slot — when enabled, nothing when
  disabled.
  """
  @spec opts(boolean(), iodata()) :: keyword()
  def opts(true, sql) do
    slot = :erlang.phash2(IO.iodata_to_binary(sql), @slots)
    [cache_statement: "bier_" <> Integer.to_string(slot)]
  end

  def opts(false, _sql), do: []
end
