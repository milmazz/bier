defmodule Bier.RouterHostModuleCollisionTest.App.Router do
  @moduledoc false
  # Stands in for a router the host application defines itself — a Phoenix
  # app's `MyApp.Router`, say — next to which an instance named `MyApp` is
  # started.
  def defined_by_the_host?, do: true
end

defmodule Bier.RouterHostModuleCollisionTest do
  @moduledoc """
  Issue #184: an instance's router is generated as `<name>.Router`. The guard in
  `Bier.start_link/1` only looked at other live instances, so `name: MyApp` in
  an application that already has a `MyApp.Router` booted fine and silently
  replaced the host's module with Bier's.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @name Bier.RouterHostModuleCollisionTest.App
  @router Bier.RouterHostModuleCollisionTest.App.Router

  defp opts(name) do
    Bier.ConformanceServer.base_opts()
    |> Keyword.merge(
      name: name,
      router: [port: TestPorts.free_port(), scheme: :http],
      pool_size: 2
    )
  end

  test "a name whose router module the host already defines is refused" do
    assert Module.concat(@name, Router) == @router

    err = assert_raise ArgumentError, fn -> Bier.start_link(opts(@name)) end

    assert err.message =~ inspect(@name)
    assert err.message =~ "Bier.RouterHostModuleCollisionTest.App.Router"
    assert err.message =~ ":name"
  end

  test "and the host's module is left as it was" do
    catch_error(Bier.start_link(opts(@name)))

    assert @router.defined_by_the_host?()
  end

  # The guard must tell a foreign module from the one a previous run of the
  # same instance generated, which legitimately still exists.
  test "a router Bier generated itself does not count" do
    name = Bier.RouterHostModuleCollisionTest.Restarted

    start_supervised!({Bier, opts(name)})
    assert Code.ensure_loaded?(Module.concat(name, Router))
    :ok = stop_supervised!(name)

    start_supervised!({Bier, opts(name)})
  end
end
