defmodule Bier.PortValidationTest do
  @moduledoc """
  Issue #184: a listener port above 65535 is not a port. The option type is
  `pos_integer`, so `router: [port: 70_000]` used to pass validation and fail
  only when the listener tried to bind.
  """
  use ExUnit.Case, async: true

  defp new(opts), do: Bier.Config.new(opts, Bier.schema())

  test "router[:port] above 65535 is refused" do
    assert {:error, message} = new(router: [port: 65_536, scheme: :http])
    assert message =~ "server-port"
    assert message =~ "65535"
    assert message =~ "65536"
  end

  test "admin_server_port above 65535 is refused" do
    assert {:error, message} = new(admin_server_port: 70_000)
    assert message =~ "admin-server-port"
    assert message =~ "65535"
  end

  test "the highest port is accepted for both" do
    assert {:ok, conf} = new(router: [port: 65_535, scheme: :http], admin_server_port: 65_534)
    assert conf.router[:port] == 65_535
    assert conf.admin_server_port == 65_534
  end

  test "start_link/1 raises it" do
    assert_raise ArgumentError, ~r/server-port/, fn ->
      Bier.start_link(name: __MODULE__.TooHigh, router: [port: 70_000, scheme: :http])
    end
  end
end
