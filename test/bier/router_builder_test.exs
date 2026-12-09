defmodule Bier.RouterBuilderTest do
  @moduledoc """
  A restarted `Bier.HttpServerStarter` rebuilds `<name>.Router` in place. That
  redefinition is deliberate, so it must not print the compiler's "redefining
  module" warning into the host application's output.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  test "rebuilding a router prints no redefinition warning" do
    name = :"router_builder_#{System.unique_integer([:positive])}"
    conf = %Bier.Config{name: name}

    assert {:module, module, _, _} = Bier.RouterBuilder.build(conf, nil)
    assert Bier.RouterBuilder.generated?(module)

    stderr =
      capture_io(:stderr, fn ->
        assert {:module, ^module, _, _} = Bier.RouterBuilder.build(conf, nil)
      end)

    assert stderr == ""
    assert module.__bier_router__() == name
  end
end
