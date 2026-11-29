defmodule Bier.AdminServerTest do
  @moduledoc """
  Boots a dedicated Bier instance with an admin server against the test DB and
  exercises the health endpoints over HTTP. Not async: it binds real ports and
  runs DB introspection at boot.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  setup do
    api_port = TestPorts.free_port()
    admin_port = TestPorts.free_port()

    opts =
      [
        name: :"admin_it_#{System.unique_integer([:positive])}",
        router: [port: api_port, scheme: :http],
        admin_server_port: admin_port
      ] ++ Bier.ConformanceServer.base_opts()

    start_supervised!({Bier, opts})
    TestPorts.wait_until_listening(admin_port)

    %{admin_port: admin_port}
  end

  test "GET /live returns 200", %{admin_port: admin_port} do
    resp = Req.get!("http://127.0.0.1:#{admin_port}/live", retry: false)
    assert resp.status == 200
  end

  test "GET /ready returns 200 once the schema cache is populated", %{admin_port: admin_port} do
    resp = Req.get!("http://127.0.0.1:#{admin_port}/ready", retry: false)
    assert resp.status == 200
  end

  # #166: the WAL feed has its own readiness path, so `/ready` can keep
  # meaning "the API can serve". With no `events_publication` there is no
  # feed to report on, and the path does not exist (the running and
  # given-up-on answers are in Bier.Wal.SupervisionTest).
  test "GET /ready/wal returns 404 when no WAL feed is configured", %{admin_port: admin_port} do
    resp = Req.get!("http://127.0.0.1:#{admin_port}/ready/wal", retry: false)
    assert resp.status == 404
  end

  test "unknown admin paths return 404", %{admin_port: admin_port} do
    resp = Req.get!("http://127.0.0.1:#{admin_port}/nope", retry: false)
    assert resp.status == 404
  end
end
