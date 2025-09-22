defmodule AshReqllm.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      AshReqllmWeb.Telemetry,
      AshReqllm.Repo,
      {DNSCluster, query: Application.get_env(:ash_reqllm, :dns_cluster_query) || :ignore},
      {Oban,
       AshOban.config(
         Application.fetch_env!(:ash_reqllm, :ash_domains),
         Application.fetch_env!(:ash_reqllm, Oban)
       )},
      {Phoenix.PubSub, name: AshReqllm.PubSub},
      # Start a worker by calling: AshReqllm.Worker.start_link(arg)
      # {AshReqllm.Worker, arg},
      # Start to serve requests, typically the last entry
      AshReqllmWeb.Endpoint,
      {AshAuthentication.Supervisor, [otp_app: :ash_reqllm]}
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AshReqllm.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AshReqllmWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
