defmodule Bier.CorsPreflightTest do
  @moduledoc """
  A CORS preflight is answered by the CORS plug, not by whatever the path
  resolves to (#181).

  A preflight is a question about the SERVER — may this origin send that method
  with those headers? — and carries nothing of the request it precedes: no
  body, no profile header, no arguments. Upstream's wai-cors middleware answers
  a valid one with 200 before the application runs. Bier set the headers and let
  the request fall through to target resolution, so the answer depended on
  things a preflight cannot say: `OPTIONS /rpc/<fn>` for a function with a
  required argument was a 404, and the browser then refused to send the POST.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @origin "http://example.com"

  setup_all do
    port = TestPorts.free_port()
    name = :"cors_preflight_#{System.unique_integer([:positive])}"

    # base_opts allows http://example.com and http://example2.com.
    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        name: name,
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test", "v1"],
        events_channels: ["orders"]
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: stop_instance(pid) end)
    TestPorts.wait_until_listening(port)
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp options!(base, path, headers) do
    Req.request!(
      method: :options,
      url: base <> path,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp preflight!(base, path, method \\ "POST", origin \\ @origin) do
    options!(base, path, [
      {"origin", origin},
      {"access-control-request-method", method},
      {"access-control-request-headers", "content-type, authorization"}
    ])
  end

  defp assert_answered(resp) do
    assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
    assert resp.body == ""
    assert resp.headers["access-control-allow-origin"] == [@origin]
    assert resp.headers["access-control-allow-credentials"] == ["true"]

    assert resp.headers["access-control-allow-methods"] ==
             ["GET, POST, PATCH, PUT, DELETE, OPTIONS, HEAD"]

    assert [allowed] = resp.headers["access-control-allow-headers"]
    assert allowed =~ "content-type"
    assert resp.headers["access-control-max-age"] == ["86400"]
    # It is the CORS answer, not the path's: no method list of the target.
    refute Map.has_key?(resp.headers, "allow")
    # ...and still a response of this server, logged and labelled like any other.
    assert [server] = resp.headers["server"]
    assert server =~ "bier/"
  end

  describe "a valid preflight is answered 200 whatever the path" do
    test "an RPC whose arguments a preflight cannot carry", %{base: base} do
      # `sayhello(name text)`: the argument is required, and it comes in the body.
      assert_answered(preflight!(base, "/rpc/sayhello"))
    end

    test "a relation that only exists in another schema", %{base: base} do
      # A preflight carries no Accept-Profile / Content-Profile.
      assert_answered(preflight!(base, "/children", "PATCH"))
    end

    test "the events endpoint", %{base: base} do
      assert_answered(preflight!(base, "/events", "GET"))
    end

    test "a relation, the root, and a path that names nothing", %{base: base} do
      for path <- ["/items", "/", "/no_such_relation", "/rpc/no_such_function", "/a/b/c"] do
        assert_answered(preflight!(base, path))
      end
    end

    test "for every method the policy lists", %{base: base} do
      for method <- ~w(GET POST PATCH PUT DELETE OPTIONS HEAD) do
        assert_answered(preflight!(base, "/items", method))
      end
    end
  end

  describe "what is not a valid preflight goes on to the application, as before" do
    test "an origin outside the allowlist", %{base: base} do
      resp = preflight!(base, "/items", "POST", "http://elsewhere.example")

      assert resp.status == 200
      refute Map.has_key?(resp.headers, "access-control-allow-origin")
      assert [_methods] = resp.headers["allow"]
    end

    test "an origin outside the allowlist does not learn that a function is missing its arguments",
         %{base: base} do
      resp = preflight!(base, "/rpc/sayhello", "POST", "http://elsewhere.example")

      refute Map.has_key?(resp.headers, "access-control-allow-origin")
    end

    test "a method the policy does not list", %{base: base} do
      resp = preflight!(base, "/items", "TRACE")

      assert [_methods] = resp.headers["allow"]
      refute Map.has_key?(resp.headers, "access-control-allow-methods")
    end

    test "an OPTIONS that is not a preflight still describes its target", %{base: base} do
      resp = options!(base, "/items", [{"origin", @origin}])

      assert resp.status == 200
      assert [methods] = resp.headers["allow"]
      assert methods =~ "GET"
      assert resp.headers["access-control-allow-origin"] == [@origin]
    end

    test "and still reports a target that does not exist", %{base: base} do
      assert options!(base, "/no_such_relation", []).status == 404
    end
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
