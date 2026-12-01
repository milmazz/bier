defmodule Bier.RpcJsonNullTest do
  @moduledoc """
  A JSON `null` in an RPC body is SQL `NULL`, not the four-character string
  `null`.

  Body arguments are bound as text and cast to the parameter's type, and a
  non-string JSON value was rendered to text with the JSON encoder first — so
  `{"name": null}` reached a `text` parameter as the string `"null"` (silently
  wrong data) and any other type as a cast error (`invalid input syntax for
  type integer: "null"`).
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  setup_all do
    port = TestPorts.free_port()
    name = :"rpc_json_null_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test"]
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    TestPorts.wait_until_listening(port)
    %{base: "http://localhost:#{port}"}
  end

  defp call!(base, function, args) do
    Req.request!(
      method: :post,
      url: base <> "/rpc/" <> function,
      json: args,
      retry: false,
      decode_body: false
    )
  end

  # `sayhello(name text)` is `'Hello, ' || name`, which is NULL for a NULL name.
  test "a null text argument is NULL", %{base: base} do
    resp = call!(base, "sayhello", %{name: nil})

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.body == "null"
  end

  # `add_them(a integer, b integer)` is `a + b`.
  test "a null argument of another type is NULL, not a cast error", %{base: base} do
    resp = call!(base, "add_them", %{a: nil, b: 2})

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    assert resp.body == "null"
  end

  test "the string \"null\" is still a string", %{base: base} do
    resp = call!(base, "sayhello", %{name: "null"})

    assert resp.status == 200
    assert resp.body == ~s("Hello, null")
  end

  test "non-null arguments are unaffected", %{base: base} do
    assert call!(base, "add_them", %{a: 1, b: 2}).body == "3"
    assert call!(base, "sayhello", %{name: "World"}).body == ~s("Hello, World")
  end
end
