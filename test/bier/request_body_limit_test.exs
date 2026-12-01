defmodule Bier.RequestBodyLimitTest do
  @moduledoc """
  A request body is read up to `server_max_body_size` and no further.

  `Bier.Plugs.ReadBody` replaces `Plug.Parsers` (the raw body is needed for CSV
  and octet-stream payloads) and with it dropped the 8 MB default every other
  Plug application gets: it looped on `{:more, …}` and concatenated until the
  body ended. It runs before authentication and before the target is resolved,
  for every method and path, so one unauthenticated `Transfer-Encoding: chunked`
  request with no end could grow the BEAM's heap — the host application's — until
  the node was killed.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @limit 1_000

  setup_all do
    %{
      limited: start_instance!("limited", server_max_body_size: @limit),
      default: start_instance!("default", []),
      unlimited: start_instance!("unlimited", server_max_body_size: nil)
    }
  end

  defp start_instance!(label, overrides) do
    port = TestPorts.free_port()
    name = :"body_limit_#{label}_#{System.unique_integer([:positive])}"

    opts =
      Bier.ConformanceServer.base_opts()
      |> Keyword.merge(
        [name: name, router: [port: port, scheme: :http], pool_size: 2, db_schemas: ["test"]] ++
          overrides
      )

    {:ok, pid} = Bier.start_link(opts)
    on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    TestPorts.wait_until_listening(port)
    %{port: port, base: "http://127.0.0.1:#{port}"}
  end

  # `sayhello(name text)` is `'Hello, ' || name`: a JSON body of any size that is
  # cheap to build and whose answer shows it was read whole.
  defp hello_body(bytes) do
    wrapper = byte_size(~s({"name":""}))
    ~s({"name":") <> String.duplicate("a", bytes - wrapper) <> ~s("})
  end

  defp post!(base, path, body, headers \\ []) do
    Req.request!(
      method: :post,
      url: base <> path,
      body: body,
      headers: [{"content-type", "application/json"} | headers],
      retry: false,
      decode_body: false
    )
  end

  defp assert_too_large(resp, limit) do
    assert resp.status == 413, "expected 413, got #{resp.status}: #{resp.body}"

    assert %{"code" => "BIER005", "message" => "Payload Too Large", "details" => details} =
             Bier.json_library().decode!(resp.body)

    assert details =~ Integer.to_string(limit)
    assert resp.headers["proxy-status"] == ["Bier; error=BIER005"]
  end

  describe "a body over the limit" do
    test "is refused with 413 BIER005", %{limited: %{base: base}} do
      resp = post!(base, "/rpc/sayhello", hello_body(@limit + 1))

      assert_too_large(resp, @limit)
    end

    test "is refused whatever the method and path — the read comes first",
         %{limited: %{base: base}} do
      for {method, path} <- [{:get, "/items"}, {:delete, "/no_such_table"}, {:put, "/"}] do
        resp =
          Req.request!(
            method: method,
            url: base <> path,
            body: String.duplicate("x", @limit + 1),
            retry: false,
            decode_body: false
          )

        assert_too_large(resp, @limit)
      end
    end

    # Closing a connection the client is still writing to resets it, and a
    # reset can discard a response the client has not read yet. So a body that
    # is over the limit by a little is read and thrown away first.
    test "up to twice the limit is discarded, and the connection stays usable",
         %{limited: %{port: port}} do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
      body = String.duplicate("x", 2 * @limit)

      :ok =
        :gen_tcp.send(sock, [
          "POST /rpc/sayhello HTTP/1.1\r\nhost: 127.0.0.1\r\n",
          "content-length: #{byte_size(body)}\r\n\r\n",
          body
        ])

      assert {:ok, first} = :gen_tcp.recv(sock, 0, 5_000)
      assert first =~ "HTTP/1.1 413"
      refute first =~ "connection: close"

      # The same connection serves the next request: nothing of the refused
      # body was left on it.
      :ok =
        :gen_tcp.send(sock, "GET /items?id=eq.1 HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n")

      assert {:ok, second} = :gen_tcp.recv(sock, 0, 5_000)
      assert second =~ "HTTP/1.1 200"
      assert second =~ ~s([{"id":1}])
      :gen_tcp.close(sock)
    end

    test "declared larger than that is refused unread, and the connection closed",
         %{limited: %{port: port}} do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

      # The headers only: the answer must not wait for a body this size.
      :ok =
        :gen_tcp.send(sock, [
          "POST /rpc/sayhello HTTP/1.1\r\nhost: 127.0.0.1\r\n",
          "content-length: #{2 * @limit + 1}\r\n\r\n"
        ])

      assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
      assert response =~ "HTTP/1.1 413"
      assert response =~ "connection: close"
      :gen_tcp.close(sock)
    end

    test "is refused mid-stream when it is chunked and announces no length",
         %{limited: %{port: port}} do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

      :ok =
        :gen_tcp.send(sock, [
          "POST /rpc/sayhello HTTP/1.1\r\nhost: 127.0.0.1\r\n",
          "content-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n"
        ])

      # Twice the limit, in chunks, and never the terminating zero chunk: the
      # response has to arrive while the body is still open.
      chunk = String.duplicate("x", 500)

      for _ <- 1..4 do
        :ok = :gen_tcp.send(sock, [Integer.to_string(500, 16), "\r\n", chunk, "\r\n"])
      end

      assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
      assert response =~ "HTTP/1.1 413"
      assert response =~ "connection: close"
      :gen_tcp.close(sock)
    end
  end

  describe "a body within the limit" do
    test "of exactly the limit is accepted", %{limited: %{base: base}} do
      body = hello_body(@limit)
      assert byte_size(body) == @limit

      resp = post!(base, "/rpc/sayhello", body)

      assert resp.status == 200, "got #{resp.status}: #{resp.body}"
      assert byte_size(resp.body) > @limit - 20
    end

    test "is read whole when it arrives chunked", %{limited: %{port: port}} do
      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)
      body = ~s({"name":"chunked"})

      :ok =
        :gen_tcp.send(sock, [
          "POST /rpc/sayhello HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\n",
          "content-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n",
          Integer.to_string(byte_size(body), 16),
          "\r\n",
          body,
          "\r\n0\r\n\r\n"
        ])

      assert {:ok, response} = :gen_tcp.recv(sock, 0, 5_000)
      assert response =~ "HTTP/1.1 200"
      assert response =~ "Hello, chunked"
      :gen_tcp.close(sock)
    end
  end

  describe "the default" do
    test "is 8 MB" do
      assert Bier.Config.new!([], Bier.schema()).server_max_body_size == 8_000_000
    end

    test "refuses a body larger than that", %{default: %{base: base}} do
      resp = post!(base, "/rpc/sayhello", hello_body(8_000_001))

      assert_too_large(resp, 8_000_000)
    end

    test "nil lifts the limit", %{unlimited: %{base: base}} do
      assert Bier.Config.new!([server_max_body_size: nil], Bier.schema()).server_max_body_size ==
               nil

      resp = post!(base, "/rpc/sayhello", hello_body(8_000_001))

      # The answer is the name with a greeting in front, so it was read whole.
      assert resp.status == 200, "got #{resp.status}"
      assert byte_size(resp.body) > 7_999_000
    end

    test "zero and negative sizes are rejected at boot" do
      for bad <- [0, -1, "8MB"] do
        assert_raise ArgumentError, fn ->
          Bier.Config.new!([server_max_body_size: bad], Bier.schema())
        end
      end
    end
  end

  describe "the standalone server" do
    alias Bier.CLI.Config

    test "BIER_SERVER_MAX_BODY_SIZE sets the limit" do
      {:ok, resolved} = Config.load(%{"BIER_SERVER_MAX_BODY_SIZE" => "1048576"}, nil, %{})

      assert Config.to_start_opts(resolved)[:server_max_body_size] == 1_048_576
    end

    test "0 lifts it" do
      {:ok, resolved} = Config.load(%{"BIER_SERVER_MAX_BODY_SIZE" => "0"}, nil, %{})
      opts = Config.to_start_opts(resolved)

      assert Keyword.has_key?(opts, :server_max_body_size)
      assert opts[:server_max_body_size] == nil
    end

    test "unset leaves Bier's default in place" do
      {:ok, resolved} = Config.load(%{}, nil, %{})

      refute Keyword.has_key?(Config.to_start_opts(resolved), :server_max_body_size)
    end

    test "anything else is a fatal config error" do
      for bad <- ["8MB", "-1", "", "1.5"] do
        assert {:error, message} = Config.load(%{"BIER_SERVER_MAX_BODY_SIZE" => bad}, nil, %{})
        assert message =~ "BIER_SERVER_MAX_BODY_SIZE"
      end
    end

    test "it is not a PostgREST key, so --dump-config does not print it" do
      {:ok, resolved} = Config.load(%{"BIER_SERVER_MAX_BODY_SIZE" => "1048576"}, nil, %{})
      {:ok, plain} = Config.load(%{}, nil, %{})

      assert IO.iodata_to_binary(Config.dump(resolved)) == IO.iodata_to_binary(Config.dump(plain))
    end
  end
end
