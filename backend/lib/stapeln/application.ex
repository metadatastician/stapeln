# SPDX-License-Identifier: MPL-2.0
defmodule Stapeln.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The stores move their own files in when they start. These two are not
    # processes, and /tmp may be emptied before anything uses them.
    _ = Stapeln.VeriSimDB.audit_log_path()
    _ = Stapeln.NativeBridge.native_store()

    children = [
      StapelnWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:stapeln, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Stapeln.PubSub},
      Stapeln.StackStore,
      Stapeln.PipelineStore,
      Stapeln.Auth.UserStore,
      Stapeln.Auth.Password,
      Stapeln.SettingsStore,
      Stapeln.Firewall.PinholeManager,
      Stapeln.SimulationServer,
      {Task.Supervisor, name: Stapeln.TaskSupervisor},
      StapelnWeb.Endpoint
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Stapeln.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    StapelnWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
