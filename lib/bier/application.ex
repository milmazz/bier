defmodule Bier.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias Bier.CLI.Config
  alias Bier.CLI.DbSettings

  @impl true
  def start(_type, _args) do
    children = [Bier.Registry, Bier.Events.Registry | standalone_children(System.get_env())]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Bier.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # When `BIER_STANDALONE` is set, boot one Bier instance from `PGRST_*` env via
  # the CLI config loader — this is how the release / Docker image runs Bier as a
  # standalone service. Inert otherwise, so the test suite and host apps that
  # embed Bier via `Bier.start_link/1` are unaffected. A fatal config problem
  # aborts boot with the message on stderr (fail fast, like PostgREST).
  @doc false
  def standalone_children(env) do
    case standalone_spec(env) do
      :none ->
        []

      {:ok, {Bier, opts}} ->
        [standalone_child(opts)]

      {:error, message} ->
        IO.puts(:stderr, message)
        System.halt(1)
    end
  end

  # `opts` holds the database password, the JWT secret and `app.settings.*` as
  # plain terms, and a child spec is something OTP prints: a supervisor's
  # progress and crash reports include the child's start arguments. So the
  # spec does not carry the options but a closure over them, which prints as
  # an opaque function.
  defp standalone_child(opts) do
    %{Bier.child_spec(opts) | start: {__MODULE__, :start_standalone, [fn -> opts end]}}
  end

  @doc false
  def start_standalone(opts) when is_function(opts, 0), do: Bier.start_link(opts.())

  # Pure decision split out from `standalone_children/1` so it is testable
  # without halting the VM: returns `:none`, `{:ok, child_spec}`, or
  # `{:error, message}`.
  @doc false
  def standalone_spec(env) do
    if env["BIER_STANDALONE"] in ["1", "true"] do
      # validated_start_opts runs Bier's own boot schema so values the parse
      # layer tolerates (e.g. db-max-rows=0) fail here with a message instead
      # of crashing Bier.start_link/1 mid-supervision-tree. Standalone boot is
      # PostgREST's run command, so the in-database config source applies here
      # exactly as it does on the escript's run path.
      with {:ok, resolved} <- Config.load(env, nil, %{}),
           {:ok, resolved} <- apply_db_settings(resolved, env),
           {:ok, opts} <- Config.validated_start_opts(resolved, env) do
        {:ok, {Bier, opts}}
      end
    else
      :none
    end
  end

  defp apply_db_settings(resolved, env) do
    with true <- resolved["db-config"],
         {:ok, db} <- DbSettings.fetch(resolved, env) do
      Config.load(env, nil, %{}, db)
    else
      false -> {:ok, resolved}
      {:error, _} = err -> err
    end
  end
end
