defmodule Bier.SslOptionTest do
  @moduledoc """
  Issue #184: TLS to PostgreSQL was all or nothing. `ssl` took a boolean, and
  `true` means, in Postgrex, "verify the server against the operating system's
  trust store and check its host name" — so a server whose certificate comes
  from a private CA, or is self-signed, could not be connected to at all.
  `ssl` now also takes the keyword list of `:ssl` options Postgrex accepts.

  The test server does not speak TLS, so what is pinned here is the contract
  with Postgrex: the list reaches every connection Bier opens, untouched.
  """
  use ExUnit.Case, async: true

  @tls [cacertfile: "/etc/bier/private-ca.pem", verify: :verify_peer]

  defp config(opts), do: Bier.Config.new(opts, Bier.schema())

  test "a keyword list of TLS options is accepted and kept as given" do
    assert {:ok, conf} = config(ssl: @tls)
    assert conf.ssl == @tls
  end

  test "it is what the pool, and every connection derived from its options, is given" do
    {:ok, conf} = config(ssl: @tls)

    assert Bier.postgrex_opts(conf)[:ssl] == @tls
  end

  test "relaxing verification is expressible" do
    assert {:ok, conf} = config(ssl: [verify: :verify_none])
    assert Bier.postgrex_opts(conf)[:ssl] == [verify: :verify_none]
  end

  test "the booleans mean what they did" do
    assert {:ok, on} = config(ssl: true)
    assert Bier.postgrex_opts(on)[:ssl] == true

    assert {:ok, off} = config(ssl: false)
    assert Bier.postgrex_opts(off)[:ssl] == false

    assert {:ok, default} = config([])
    assert default.ssl == false
  end

  test "anything else is refused" do
    assert {:error, message} = config(ssl: "require")
    assert message =~ "ssl"
  end
end
