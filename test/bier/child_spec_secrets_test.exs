defmodule Bier.ChildSpecSecretsTest do
  @moduledoc """
  Issue #184 (residual secrets): v0.4.0 keeps the database password and the JWT
  secret out of `inspect/1` of `%Bier.Config{}`, but a child spec can still
  carry them as plain terms, and OTP prints a child spec whenever its
  supervisor reports on the child (visible with
  `config :logger, handle_sasl_reports: true`).

  The standalone server's `{Bier, opts}` child in `Bier.Application` did: its
  start arguments were all of the instance's options.

  The Postgrex pool's child spec, which the issue also names, does not at the
  DBConnection version this project locks (2.10.3): DBConnection wraps the
  connection options in `DBConnection.SensitiveData` before they become start
  arguments. The second describe block pins that, so a dependency change that
  brought the plain options back would be noticed.
  """
  use ExUnit.Case, async: false

  alias Bier.TestPorts

  @moduletag :integration

  @password "s3cr3t-db-password"
  @jwt_secret "s3cr3t-jwt-secret-of-at-least-32-bytes"

  defp printed(term), do: inspect(term, limit: :infinity, printable_limit: :infinity)

  describe "the standalone instance" do
    @env %{
      "BIER_STANDALONE" => "1",
      "PGRST_DB_CONFIG" => "false",
      "PGRST_DB_URI" => "postgresql://authenticator:#{@password}@db.internal:5432/app",
      "PGRST_JWT_SECRET" => @jwt_secret,
      "PGRST_APP_SETTINGS_API_KEY" => "s3cr3t-app-setting"
    }

    test "its child spec prints no password, JWT secret or app setting" do
      assert [spec] = Bier.Application.standalone_children(@env)

      refute printed(spec) =~ @password
      refute printed(spec) =~ @jwt_secret
      refute printed(spec) =~ "s3cr3t-app-setting"
    end

    test "and still starts the instance with exactly the validated options" do
      {:ok, {Bier, opts}} = Bier.Application.standalone_spec(@env)
      assert opts[:password] == @password
      assert opts[:jwt_secret] == @jwt_secret

      assert [%{id: Bier, type: :supervisor, start: {module, function, [arg]}}] =
               Bier.Application.standalone_children(@env)

      assert function_exported?(module, function, 1)
      assert is_function(arg, 0)
      assert arg.() == opts
    end
  end

  describe "the Postgrex pool" do
    test "the child spec of a running instance's pool prints none of its options" do
      name = :"child_spec_secrets_#{System.unique_integer([:positive])}"

      instance =
        start_supervised!(
          {Bier,
           Keyword.merge(Bier.ConformanceServer.base_opts(),
             name: name,
             router: [port: TestPorts.free_port(), scheme: :http],
             pool_size: 2
           )}
        )

      assert {:ok, spec} = :supervisor.get_childspec(instance, {name, Postgrex})

      # Not the value (the suite's password may equal its user name), the key:
      # no connection option is printed at all.
      refute printed(spec) =~ "password"
      refute printed(spec) =~ "hostname"
    end
  end
end
