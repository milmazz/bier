defmodule Bier.NoAuthWarningTest do
  @moduledoc """
  Issue #183: with neither `jwt_secret` nor `db_anon_role` — the defaults — an
  instance applies no auth context at all: every request runs as the role the
  pool connected with, a presented token is not even looked at, and
  `db_pre_request` never runs. That is deliberate (`Bier.Auth.applicable?/1`),
  but it was said only in a moduledoc. An instance that boots this way now says
  so in the log.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Bier.TestPorts

  @moduletag :integration

  defp boot_log(extra) do
    name = :"no_auth_warning_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: TestPorts.free_port(), scheme: :http],
        pool_size: 2
      )
      |> Keyword.merge(extra)

    log =
      capture_log([level: :warning], fn ->
        {:ok, pid} = Bier.start_link(opts)
        stop_instance(pid)
      end)

    {name, log}
  end

  test "an instance with neither jwt_secret nor db_anon_role warns at boot" do
    {name, log} = boot_log(jwt_secret: nil, db_anon_role: nil)

    assert log =~ "[warning]"
    assert log =~ inspect(name)
    assert log =~ "jwt_secret"
    assert log =~ "db_anon_role"
    assert log =~ "connecting role"
  end

  test "it names the consequences: tokens are ignored, and so is db_pre_request" do
    {_name, log} =
      boot_log(jwt_secret: nil, db_anon_role: nil, db_pre_request: "auth.switch_role")

    assert log =~ "token"
    assert log =~ "db_pre_request"
  end

  test "no warning once a JWT secret is configured" do
    {_name, log} = boot_log(jwt_secret: "reallyreallyreallyreallyverysafe")

    refute log =~ "db_anon_role"
  end

  test "no warning once an anonymous role is configured" do
    {_name, log} = boot_log(db_anon_role: "postgrest_test_anonymous")

    refute log =~ "jwt_secret"
  end

  # The instance is linked to the process that started it, and that process is
  # gone by the time `on_exit` runs: the instance may be alive when asked and
  # already stopped when told to stop.
  defp stop_instance(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _reason -> :ok
  end
end
