defmodule Bier.Wal.CursorEpochTest do
  @moduledoc """
  Issue #185: a cursor was a WAL position and nothing else, so it could not
  say which history that position belonged to. After a failover to a standby
  that was behind, or a point-in-time restore, the same positions are issued
  again for different changes, and a client resuming with a cursor from
  before was served from the middle of the new history without being told.

  A cursor now also carries the timeline it was issued on, as a suffix:
  `X/Y.N@T`. One without the suffix — every cursor issued up to v0.4.0 — still
  parses, and means "timeline unknown".

  The Buffer's side of this is `Bier.Wal.BufferEpochTest`; the consumer's,
  `Bier.Wal.ConsumerEpochTest`; the endpoint's, `Bier.Wal.CursorEpochHttpTest`.
  """
  use ExUnit.Case, async: true

  alias Bier.Wal.Cursor

  @cursor {{0x1A, 0x2B3C40}, 2}

  test "a cursor is rendered with the timeline it was issued on" do
    assert Cursor.encode(@cursor, 3) == "1A/2B3C40.2@3"
  end

  test "without a known timeline it is rendered as before" do
    assert Cursor.encode(@cursor, nil) == "1A/2B3C40.2"
    assert Cursor.encode(@cursor) == "1A/2B3C40.2"
  end

  test "the timeline is read back" do
    assert Cursor.parse_with_epoch("1A/2B3C40.2@3") == {:ok, @cursor, 3}
    assert Cursor.parse_with_epoch("1A/2B3C40.2@4294967295") == {:ok, @cursor, 0xFFFF_FFFF}
  end

  test "a cursor issued before timelines were recorded still parses" do
    assert Cursor.parse_with_epoch("1A/2B3C40.2") == {:ok, @cursor, nil}
    assert Cursor.parse("1A/2B3C40.2") == {:ok, @cursor}
  end

  test "parse/1 reads the position of either form" do
    assert Cursor.parse("1A/2B3C40.2@3") == {:ok, @cursor}
  end

  test "a malformed timeline is not a cursor" do
    for bad <- [
          "1A/2B3C40.2@",
          "@3",
          "1A/2B3C40.2@0",
          "1A/2B3C40.2@-1",
          "1A/2B3C40.2@+1",
          "1A/2B3C40.2@3@3",
          "1A/2B3C40.2@4294967296",
          "1A/2B3C40.2@3x",
          "1A/2B3C40.2@ 3",
          "1A/2B3C40@3.2"
        ] do
      assert Cursor.parse_with_epoch(bad) == :error, "expected #{inspect(bad)} to be rejected"
      assert Cursor.parse(bad) == :error, "expected #{inspect(bad)} to be rejected"
    end
  end
end
