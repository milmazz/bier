defmodule Bier.NestingLimitHttpTest do
  @moduledoc """
  The nesting limit of `Bier.QueryParser` as a client sees it: a `select` or a
  logic tree nested deeper than `max_nesting/0` is a 400 `PGRST100`, on a
  relation and on an RPC alike, and one at the limit is still parsed. The cost
  side of the limit is in `Bier.RequestParsingCostTest`.
  """
  use ExUnit.Case, async: false

  alias Bier.QueryParser
  alias Bier.TestPorts

  @moduletag :integration

  setup_all do
    port = TestPorts.free_port()
    name = :"nesting_limit_#{System.unique_integer([:positive])}"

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
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp get!(base, path, params) do
    Req.request!(
      method: :get,
      url: base <> path,
      params: params,
      retry: false,
      decode_body: false
    )
  end

  defp nested(depth), do: String.duplicate("a(", depth) <> "b" <> String.duplicate(")", depth)

  defp assert_refused(resp, param) do
    assert resp.status == 400, "expected 400, got #{resp.status}: #{resp.body}"

    assert %{"code" => "PGRST100", "message" => message, "details" => details} =
             Bier.json_library().decode!(resp.body)

    assert message =~ param
    assert details =~ Integer.to_string(QueryParser.max_nesting())
  end

  test "a select nested too deep is a 400 on a relation", %{base: base} do
    resp = get!(base, "/projects", select: nested(QueryParser.max_nesting() + 1))

    assert_refused(resp, "select")
  end

  test "and on an RPC", %{base: base} do
    resp = get!(base, "/rpc/getallprojects", select: nested(QueryParser.max_nesting() + 1))

    assert_refused(resp, "select")
  end

  test "a logic tree nested too deep is a 400", %{base: base} do
    deep = String.duplicate("(", QueryParser.max_nesting() + 1) <> "id.eq.1"

    assert_refused(get!(base, "/projects", and: deep), "and")

    assert_refused(
      get!(base, "/projects", [{"clients.or", deep}, {"select", "id,clients(id)"}]),
      "clients.or"
    )
  end

  test "a 40 kB select of nothing but nesting is answered at once", %{base: base} do
    # Over HTTP/1.1 the request line caps the URL near 10 kB; this is the size
    # an HTTP/2 client could send, checked here through the parser's entry.
    select = nested(20_000)

    {microseconds, result} = :timer.tc(fn -> QueryParser.parse_request("select=" <> select) end)

    assert {:error, {:nesting_too_deep, "select"}} = result
    # It took 18 seconds. Refusing it is a single pass over 40 kB; a second is
    # three orders of magnitude of headroom, not a performance assertion.
    assert microseconds < 1_000_000

    # And over the wire, at a size the HTTP/1.1 request line still admits.
    resp = get!(base, "/projects", select: nested(1_000))
    assert_refused(resp, "select")
  end

  test "real nesting is untouched", %{base: base} do
    resp =
      get!(base, "/projects",
        select: "id,clients(id,projects(id,clients(id)))",
        or: "(id.eq.1,and(id.gt.1,or(id.lt.4,id.eq.5)))"
      )

    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
  end
end
