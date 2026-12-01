defmodule Bier.AuthContextCoverageTest do
  @moduledoc """
  Every statement a request runs must run inside that request's auth context:
  the role switch, the `request.*` GUCs and `db-pre-request`. Issue #108 closed
  this for `SETOF <relation>` RPCs; the paths below were still issuing a bare
  `Postgrex.query/3` on the pool, so they ran as the pool's connecting role:

    * the `count(*)` behind `Prefer: count=exact` on an empty page, and the
      `EXPLAIN` behind `count=planned` / `count=estimated`;
    * the `EXPLAIN` behind `Accept: application/vnd.pgrst.plan` on a relation;
    * a custom media type handler — the aggregate over a relation, the
      aggregate over an RPC's result, and a function returning a media domain;
    * the `db-root-spec` function, which did not authenticate the request at
      all.

  What that meant depends on what the connecting role may do, so there are two
  instances here, one for each direction of the failure:

    * `privileged` — the pool connects as the suite's superuser, as
      `Bier.ConformanceServer` does. Outside the context a statement inherits
      everything: an anonymous request read a table the anon role has no
      `SELECT` on, and `db-pre-request` never ran. These tests fail pre-fix
      with a 200.
    * `unprivileged` — the pool connects as a `NOINHERIT` login role holding
      nothing but membership in the request roles, the deployment the
      authentication tutorial describes. Outside the context a statement has no
      privileges at all, so requests the anon role is entitled to failed with
      `42501`. These tests fail pre-fix with a 403.

  The conformance suite cannot see either: it serves these features from the
  no-auth instance.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @secret "reallyreallyreallyreallyverysafe"
  @role "bier_auth_context_test_role"
  @password "bier_auth_context_pw"

  @tsv "text/tab-separated-values"
  @plan "application/vnd.pgrst.plan+json"
  @geo2 "application/vnd.geo2+json"

  setup_all do
    base = Bier.ConformanceServer.auth_opts()
    superuser = Keyword.take(base, [:hostname, :port, :database, :username, :password])

    create_role!(superuser)

    privileged =
      start_instance!(base, "privileged",
        db_schemas: ["test"],
        db_pre_request: "test.switch_role",
        db_root_spec: "root"
      )

    unprivileged =
      start_instance!(base, "unprivileged",
        username: @role,
        password: @password,
        db_schemas: ["test"],
        db_pre_request: nil,
        db_root_spec: "root"
      )

    on_exit(fn ->
      for {pid, _base} <- [privileged, unprivileged], Process.alive?(pid) do
        Supervisor.stop(pid)
      end

      drop_role(superuser)
    end)

    %{privileged: elem(privileged, 1), unprivileged: elem(unprivileged, 1)}
  end

  defp start_instance!(base, label, overrides) do
    port = TestPorts.free_port()
    name = :"auth_context_#{label}_#{System.unique_integer([:positive])}"

    # A small pool: the suite's shared instances already hold most of the
    # server's connection slots, and the unprivileged role cannot use the ones
    # reserved for superusers.
    opts =
      Keyword.merge(
        base,
        [name: name, router: [port: port, scheme: :http], pool_size: 2] ++ overrides
      )

    {:ok, pid} = Bier.start_link(opts)
    TestPorts.wait_until_listening(port)
    {pid, "http://localhost:#{port}"}
  end

  # A login role that owns nothing and inherits nothing: all it can do is
  # switch to the request roles, which is exactly what PostgREST's
  # `authenticator` is.
  defp create_role!(superuser) do
    {:ok, conn} = Postgrex.start_link(superuser ++ [pool_size: 1])

    try do
      Postgrex.query!(conn, "DROP ROLE IF EXISTS #{@role}", [])
      Postgrex.query!(conn, "CREATE ROLE #{@role} LOGIN NOINHERIT PASSWORD '#{@password}'", [])

      Postgrex.query!(
        conn,
        "GRANT postgrest_test_anonymous, postgrest_test_author TO #{@role}",
        []
      )
    after
      GenServer.stop(conn)
    end
  end

  # Best-effort, like the role cleanup in `Bier.CLI.DbSettingsTest` (#152): it
  # runs after the tests have passed, and `setup_all` drops the role again
  # before the next run anyway.
  defp drop_role(superuser) do
    {:ok, conn} = Postgrex.start_link(superuser ++ [pool_size: 1])

    try do
      Postgrex.query(conn, "DROP ROLE IF EXISTS #{@role}", [])
    after
      GenServer.stop(conn)
    end
  catch
    _kind, _reason -> :ok
  end

  defp jwt(claims) do
    {_meta, token} =
      @secret
      |> JOSE.JWK.from_oct()
      |> JOSE.JWT.sign(%{"alg" => "HS256"}, claims)
      |> JOSE.JWS.compact()

    token
  end

  defp bearer(claims), do: {"authorization", "Bearer " <> jwt(claims)}

  defp get!(base, path, headers \\ []) do
    Req.request!(
      method: :get,
      url: base <> path,
      headers: headers,
      retry: false,
      decode_body: false
    )
  end

  defp decode!(body), do: Bier.json_library().decode!(body)

  defp assert_denied_as_anonymous(resp) do
    assert resp.status == 401, "expected 401, got #{resp.status}: #{resp.body}"
    assert ["Bearer"] = resp.headers["www-authenticate"]
    assert %{"code" => "42501"} = decode!(resp.body)
  end

  defp assert_pre_request_ran(resp) do
    assert resp.status == 400, "expected 400, got #{resp.status}: #{resp.body}"
    assert %{"code" => "P0001", "message" => "Disabled ID --> 3"} = decode!(resp.body)
  end

  describe "a relation's custom media handler runs as the request's role" do
    test "an anonymous read of a table the anon role cannot SELECT is denied",
         %{privileged: base} do
      resp = get!(base, "/projects", [{"accept", @tsv}])

      assert_denied_as_anonymous(resp)
      refute resp.body =~ "Windows 7"
    end

    test "an authenticated read is denied as the JWT's role (403, not 401)",
         %{privileged: base} do
      resp =
        get!(base, "/projects", [{"accept", @tsv}, bearer(%{"role" => "postgrest_test_author"})])

      assert resp.status == 403
      refute Map.has_key?(resp.headers, "www-authenticate")
      assert %{"code" => "42501"} = decode!(resp.body)
    end

    test "db-pre-request runs", %{privileged: base} do
      resp = get!(base, "/projects", [{"accept", @tsv}, bearer(%{"id" => 3})])

      assert_pre_request_ran(resp)
    end
  end

  describe "a relation's plan runs as the request's role" do
    test "an anonymous plan of a table the anon role cannot SELECT is denied",
         %{privileged: base} do
      resp = get!(base, "/projects", [{"accept", @plan}])

      assert_denied_as_anonymous(resp)
    end

    test "db-pre-request runs", %{privileged: base} do
      resp = get!(base, "/items", [{"accept", @plan}, bearer(%{"id" => 3})])

      assert_pre_request_ran(resp)
    end

    test "a plan the anon role is entitled to is served", %{unprivileged: base} do
      resp = get!(base, "/items", [{"accept", @plan}])

      assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
      assert [content_type] = resp.headers["content-type"]
      assert content_type =~ "application/vnd.pgrst.plan+json"
      assert [%{"Plan" => _}] = decode!(resp.body)
    end
  end

  describe "an RPC's custom media handler runs as the request's role" do
    test "db-pre-request runs before a function returning a media domain",
         %{privileged: base} do
      resp = get!(base, "/rpc/ret_any_mt", [{"accept", "*/*"}, bearer(%{"id" => 3})])

      assert_pre_request_ran(resp)
    end

    test "db-pre-request runs before an aggregate over the result", %{privileged: base} do
      resp = get!(base, "/rpc/get_lines", [{"accept", @geo2}, bearer(%{"id" => 3})])

      assert_pre_request_ran(resp)
    end

    test "an anonymous aggregate over a table the anon role cannot SELECT is denied",
         %{privileged: base} do
      resp = get!(base, "/rpc/get_lines", [{"accept", @geo2}])

      assert_denied_as_anonymous(resp)
    end

    test "a function the anon role may execute is served", %{unprivileged: base} do
      resp = get!(base, "/rpc/ret_any_mt", [{"accept", "*/*"}])

      assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
      assert resp.headers["content-type"] == ["application/octet-stream"]
      assert resp.body == "any"
    end
  end

  describe "the db-root-spec function runs as the request's role" do
    test "a token that fails verification is rejected", %{privileged: base} do
      resp = get!(base, "/", [{"authorization", "Bearer not.a.jwt"}])

      assert resp.status == 401
      assert %{"code" => "PGRST301"} = decode!(resp.body)
    end

    test "db-pre-request runs", %{privileged: base} do
      resp = get!(base, "/", [bearer(%{"id" => 3})])

      assert_pre_request_ran(resp)
    end

    test "HEAD authenticates too", %{privileged: base} do
      resp =
        Req.request!(
          method: :head,
          url: base <> "/",
          headers: [{"authorization", "Bearer not.a.jwt"}],
          retry: false
        )

      assert resp.status == 401
    end

    test "the anon role is served the function it may execute", %{unprivileged: base} do
      resp = get!(base, "/")

      assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
      assert is_map(decode!(resp.body))
    end
  end

  describe "counts run as the request's role" do
    test "count=exact on an empty page", %{unprivileged: base} do
      resp = get!(base, "/items?id=eq.999999", [{"prefer", "count=exact"}])

      assert resp.status == 200, "expected 200, got #{resp.status}: #{resp.body}"
      assert resp.body == "[]"
      assert resp.headers["content-range"] == ["*/0"]
    end

    test "count=planned", %{unprivileged: base} do
      resp = get!(base, "/items", [{"prefer", "count=planned"}])

      assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
      assert [range] = resp.headers["content-range"]
      assert range =~ ~r"^0-\d+/\d+$"
    end

    test "count=estimated", %{unprivileged: base} do
      resp = get!(base, "/items", [{"prefer", "count=estimated"}])

      assert resp.status in [200, 206], "got #{resp.status}: #{resp.body}"
      assert [range] = resp.headers["content-range"]
      assert range =~ ~r"^0-\d+/\d+$"
    end

    test "a plain read still works", %{unprivileged: base} do
      resp = get!(base, "/items?id=eq.1")

      assert resp.status == 200
      assert decode!(resp.body) == [%{"id" => 1}]
    end
  end
end
