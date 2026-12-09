defmodule Bier.RouterBuilder do
  @moduledoc """
  Builds the per-instance router module.

  Unlike the legacy per-table approach, the router is now a thin catch-all: it
  forwards *every* request to `Bier.Plugs.ActionController`, which resolves the
  target `{schema, relation}` at request time from the path plus the
  `Accept-Profile`/`Content-Profile` headers. This is required to express
  PostgREST's schema selection (and `/rpc/*`) which a static route table cannot.

  The generated module is named `<instance_name>.Router` and rebuilt on every
  boot, so it is not checked in. It exports `__bier_router__/0` (the owning
  instance's name), which is how `generated?/1` — and through it the guard in
  `Bier.start_link/1` — tells a router Bier built from a module of the same
  name that the host application defines.
  """

  @doc """
  Whether `module` is a router this builder generated. `false` for a module
  that does not exist, and for one that exists but was defined by someone else.
  """
  @spec generated?(module()) :: boolean()
  def generated?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__bier_router__, 0)
  end

  @doc """
  Builds a `Plug.Router` module that dispatches everything to
  `Bier.Plugs.ActionController`, threading the instance name through `assigns`.
  """
  @spec build(Bier.Config.t(), term()) :: {:module, atom(), binary(), any()}
  def build(%Bier.Config{} = conf, _db_structure) do
    supervisor_name = conf.name

    content =
      quote location: :keep do
        use Plug.Router

        alias Bier.Plugs.ActionController
        alias Bier.Plugs.Cors

        plug(:match)

        # Tag the connection with its owning instance name first, so the
        # observability middleware (and the action controller) can resolve the
        # instance config from the registry.
        plug(:assign_instance)

        plug(Cors)

        plug(Bier.Plugs.Vary)

        plug(Bier.Plugs.Warning)

        plug(Bier.Plugs.Observability)

        # A CORS preflight the CORS plug accepted is answered by the server, not
        # by whatever its path resolves to. Here rather than in that plug so the
        # answer passes the observability middleware first: it is logged, and it
        # carries the `Server` header, like any other response.
        plug(:answer_preflight)

        plug(Bier.Plugs.ReadBody)

        plug(:dispatch)

        @doc false
        def __bier_router__, do: unquote(supervisor_name)

        defp assign_instance(conn, _opts) do
          Plug.Conn.assign(conn, :supervisor_name, unquote(supervisor_name))
        end

        defp answer_preflight(conn, _opts), do: Cors.answer_preflight(conn)

        match _ do
          ActionController.call(var!(conn), ActionController.init([]))
        end
      end

    module = Module.concat(conf.name, Router)

    # A restarted `Bier.HttpServerStarter` rebuilds the router in place, so the
    # module is redefined on purpose (the guard in `Bier.start_link/1` only
    # lets that happen to a router this builder generated). The compiler's
    # "redefining module" warning says nothing a host can act on, so drop it;
    # anything else the compiler reports is printed as usual.
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        Module.create(module, content, Macro.Env.location(__ENV__))
      end)

    for diagnostic <- diagnostics, not redefinition?(diagnostic) do
      Code.print_diagnostic(diagnostic)
    end

    result
  end

  defp redefinition?(%{severity: :warning, message: "redefining module " <> _}), do: true
  defp redefinition?(_diagnostic), do: false
end
