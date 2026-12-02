defmodule Bier.HttpServerStarter do
  @moduledoc """
  Loads the schema cache, builds the instance's router and starts its API
  listener — all of it in `init/1`, so `Bier.start_link/1` returns only once
  the port accepts connections, and a listener that cannot bind (the port is in
  use, `server_host` does not resolve, the socket path cannot be created) is an
  error from `start_link/1` rather than a crash loop in a supervisor the host
  application was already told is up.

  The listener is a child of the instance's `DynamicSupervisor`, not of this
  process, and the two are restarted independently (the instance supervisor is
  `:one_for_one`). This process keeps them consistent:

    * it monitors that `DynamicSupervisor` and stops when it goes down. A
      restarted `DynamicSupervisor` comes back with no children, so without
      this the instance would have no API listener while `/live` and `/ready`
      still answered 200; stopping gets this process restarted, and its
      `init/1` starts the listener again;
    * when it is itself restarted while the listener is still running, it
      leaves that listener alone. The listener dispatches to the router by
      module name, and `init/1` has just rebuilt that module, so there is
      nothing to rebind — and a second bind of the same port could only fail.
  """
  use GenServer

  def start_link(%Bier.Config{name: name} = conf) do
    GenServer.start_link(__MODULE__, conf, name: Bier.Registry.via(name, __MODULE__))
  end

  @impl GenServer
  def init(%Bier.Config{name: name, db_schemas: schemas} = conf) do
    conn = Bier.Registry.via(name, Postgrex)

    # The request pipeline resolves {schema, relation} on every request, so
    # the introspection snapshot lives in persistent_term (read-mostly),
    # keyed by the instance name — see Bier.SchemaCache. The catch-all router
    # forwards everything to ActionController.
    cache = Bier.SchemaCache.load!(name, conn, schemas, conf.db_extra_search_path)

    {:module, plug, _binary, _} = Bier.RouterBuilder.build(conf, cache.relations)

    listeners = GenServer.whereis(Bier.Registry.via(name, DynamicSupervisor))

    case ensure_listener(listeners, conf, plug) do
      :ok ->
        {:ok, %{conf: conf, plug: plug, listeners: Process.monitor(listeners)}}

      {:error, reason} ->
        {:stop, {:listener_failed, reason}}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{listeners: ref} = state) do
    {:stop, {:shutdown, :listener_supervisor_down}, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp ensure_listener(listeners, conf, plug) do
    case DynamicSupervisor.which_children(listeners) do
      [] -> start_listener(listeners, conf, plug)
      [_running] -> :ok
    end
  end

  defp start_listener(listeners, conf, plug) do
    child = {
      Bandit,
      # PostgREST does not compress responses and always emits a
      # `Content-Length`. Disabling Bandit's content-encoding keeps parity
      # (Bandit otherwise strips Content-Length and adds `Vary:
      # Accept-Encoding`, even when it does not actually compress).
      [scheme: conf.router[:scheme], plug: plug, http_options: [compress: false]] ++
        Bier.Config.tls_opts(conf) ++ listen_opts(conf)
    }

    with {:ok, _pid} <- DynamicSupervisor.start_child(listeners, child) do
      chmod_unix_socket(conf)
    end
  end

  # server-unix-socket replaces the TCP listener with a Unix domain socket
  # (Bandit requires port 0 for :local addresses). A stale socket file from a
  # previous run would fail the bind, so it is removed first — PostgREST does
  # the same. Otherwise bind the configured server-host address.
  defp listen_opts(%Bier.Config{server_unix_socket: path}) when is_binary(path) do
    _ = File.rm(path)
    [ip: {:local, path}, port: 0]
  end

  defp listen_opts(%Bier.Config{} = conf) do
    [ip: Bier.Config.host_address(conf.server_host), port: conf.router[:port]]
  end

  # Apply server-unix-socket-mode to the freshly bound socket file. The mode
  # string was validated at boot (Bier.Config), so parse failure here is
  # impossible; File.chmod! keeps any OS-level failure loud.
  defp chmod_unix_socket(%Bier.Config{server_unix_socket: path} = conf) when is_binary(path) do
    {:ok, mode} = Bier.Config.parse_socket_mode(conf.server_unix_socket_mode)
    File.chmod!(path, mode)
  end

  defp chmod_unix_socket(_conf), do: :ok
end
