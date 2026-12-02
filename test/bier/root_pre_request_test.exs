defmodule Bier.RootPreRequestTest do
  @moduledoc """
  `db-pre-request` runs for the generated OpenAPI document too (#183).

  Upstream builds the root document inside the request's transaction like any
  other action: `mainTx` runs `mqTxVars` and `mqPreReq` for every `Db` plan,
  the `MayUseDb InspectPlan` of `GET /` included, and only then reads what the
  role may see (`MainTx.hs`). Bier verified the JWT and built the document
  without opening that transaction, so a request the hook refuses everywhere
  else was still handed the description of the API — and a role the hook
  switches to was not the role the document was filtered by.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @secret "reallyreallyreallyreallyverysafe"

  setup_all do
    # `id` 1 switches to postgrest_test_author; `id` 3 raises
    # `Disabled ID --> 3`.
    %{base: start_instance("test.switch_role")}
  end

  defp start_instance(hook) do
    port = TestPorts.free_port()

    opts =
      Bier.ConformanceServer.auth_opts()
      |> Keyword.merge(
        name: :"root_pre_request_#{System.unique_integer([:positive])}",
        router: [port: port, scheme: :http],
        pool_size: 2,
        db_schemas: ["test"],
        openapi_mode: "follow-privileges",
        db_pre_request: hook
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: stop_instance(pid) end)
    TestPorts.wait_until_listening(port)
    "http://127.0.0.1:#{port}"
  end

  defp jwt(claims) do
    {_meta, token} =
      @secret
      |> JOSE.JWK.from_oct()
      |> JOSE.JWT.sign(%{"alg" => "HS256"}, claims)
      |> JOSE.JWS.compact()

    token
  end

  defp root!(base, method, claims) do
    headers = if claims, do: [{"authorization", "Bearer " <> jwt(claims)}], else: []

    Req.request!(
      method: method,
      url: base <> "/",
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp paths(resp) do
    assert resp.status == 200, "got #{resp.status}: #{resp.body}"
    resp.body |> Bier.json_library().decode!() |> Map.fetch!("paths") |> Map.keys()
  end

  test "a request the hook refuses gets the hook's error, not the document", %{base: base} do
    resp = root!(base, :get, %{"id" => 3})

    assert resp.status == 400, "got #{resp.status}: #{String.slice(resp.body, 0, 200)}"

    assert %{"code" => "P0001", "message" => "Disabled ID --> 3"} =
             Bier.json_library().decode!(resp.body)

    assert root!(base, :head, %{"id" => 3}).status == 400
  end

  test "a request the hook lets through gets the document", %{base: base} do
    assert "/items" in paths(root!(base, :get, nil))
    assert root!(base, :head, nil).status == 200
  end

  test "the document is the one the role the hook switched to may see", %{base: base} do
    # `authors_only` is granted to postgrest_test_author and not to the anon
    # role; the token carries no role, and the hook switches on its `id`.
    refute "/authors_only" in paths(root!(base, :get, nil))
    refute "/authors_only" in paths(root!(base, :get, %{"id" => 9}))
    assert "/authors_only" in paths(root!(base, :get, %{"id" => 1}))
  end

  # The hook is called by the name the operator gave it. Without a schema it
  # is found through the transaction's `search_path`, which leads with the
  # request's schema on every path (`iSchema : configDbExtraSearchPath`) — the
  # root included, where the context used to carry no schema and the hook that
  # works for `GET /items` was a 404 `42883` for `GET /`.
  test "a hook named without its schema is found, as it is for a relation" do
    base = start_instance("switch_role")

    items = Req.get!(base <> "/items?limit=1", retry: false, decode_body: false)
    assert items.status == 200, "got #{items.status}: #{items.body}"

    assert "/items" in paths(root!(base, :get, nil))
    assert "/authors_only" in paths(root!(base, :get, %{"id" => 1}))
    assert root!(base, :get, %{"id" => 3}).status == 400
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
