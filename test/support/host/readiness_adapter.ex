defmodule WebWidget.TestHost.ReadinessAdapter do
  @moduledoc false

  defdelegate child_specs(endpoint, config), to: Bandit.PhoenixAdapter

  # Vary the observed bind without requiring IPv6 support on the test machine.
  def server_info(endpoint, scheme) do
    with {:ok, {ip, port}} <- Bandit.PhoenixAdapter.server_info(endpoint, scheme) do
      {:ok, {endpoint.config(:readiness_test_bind, ip), port}}
    end
  end

  def run(request) do
    respond = Req.Request.get_private(request, :readiness_test_reply)
    respond.(request)
  end
end
