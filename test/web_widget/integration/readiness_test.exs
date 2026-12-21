defmodule WebWidget.Integration.ReadinessTest do
  use ExUnit.Case, async: false

  alias WebWidget.Connector.RuntimeConfig
  alias WebWidget.Integration.{Readiness, RuntimeBuilder}
  alias WebWidget.Runtime
  alias WebWidget.TestIntegration.Host

  @endpoint WebWidget.TestHost.Endpoint
  @pubsub WebWidget.TestIntegration.PubSub
  @ipv6_wildcard {0, 0, 0, 0, 0, 0, 0, 0}
  @ipv6_loopback {0, 0, 0, 0, 0, 0, 0, 1}

  setup do
    previous_endpoint = Application.get_env(:web_widget, @endpoint)
    previous_req_options = Req.default_options()

    on_exit(fn ->
      restore(@endpoint, previous_endpoint)
      Req.default_options(previous_req_options)
    end)

    start_supervised!(Supervisor.child_spec({Phoenix.PubSub, name: @pubsub}, id: @pubsub))
    configure_endpoint()
    start_supervised!(@endpoint)

    WebWidget.TestInfrastructure.setup(
      pubsub_server: @pubsub,
      transport: [endpoint: @endpoint]
    )

    :ok
  end

  test "ready proves the actual scoped WebSocket with zero visitors and no protected work" do
    {id, _pid} = install()
    warm(id)
    assert {:ok, result} = RuntimeBuilder.status(id, timeout_ms: 2_000)
    assert result.protocol_version == 2
    assert result.status == :ready
    assert result.reason == nil
    assert Enum.all?(result.checks, fn {_, check} -> check == %{status: :ready, reason: nil} end)

    assert result.effective_settings == %{
             identity_issuer: %{value: "test-issuer", source: :connector},
             identity_audience: %{value: "test-audience", source: :connector},
             same_site: %{value: "Lax", source: :connector}
           }

    refute_receive {:ingress, _, _, _, _}
    refute_receive {:verified_scope, _}
    refute inspect(result) =~ "private-readiness-key"
    refute Map.has_key?(result, :pubsub_server)

    config = %{
      id: id,
      provider: :web_widget,
      settings: %{
        "identity_issuer" => "test-issuer",
        "identity_audience" => "test-audience",
        "same_site" => "Lax"
      }
    }

    assert {:ok, %{status: :ok, mode: "websocket"}} = WebWidget.HostAdapter.ingress_status(config)

    for {key, reason} <- [
          {"identity_issuer", :identity_settings_mismatch},
          {"identity_audience", :identity_settings_mismatch},
          {"same_site", :cookie_policy_mismatch}
        ] do
      desired = %{config | settings: Map.put(config.settings, key, "Changed")}

      assert {:ok, %{status: :error, reason: ^reason, effective_settings: installed}} =
               WebWidget.HostAdapter.ingress_status(desired)

      assert installed == result.effective_settings
    end

    assert Map.keys(result) |> Enum.sort() ==
             Enum.sort([
               :protocol_version,
               :status,
               :reason,
               :checks,
               :effective_settings,
               :verification
             ])
  end

  test "uses custom widget_path instead of BO /live" do
    {id, _} = install()
    integration(widget_path: "/support/chat", readiness: [endpoint: @endpoint])
    warm(id, "/support/chat")
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])

    integration(widget_path: "/not-mounted", readiness: [endpoint: @endpoint])
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.transport == %{status: :unknown, reason: :transport_unverifiable}
    assert result.status != :ready
  end

  test "automatically discovers the unique matching endpoint and actual HTTP listener" do
    {id, _} = install()
    integration(transport: [widget_path: "/support/chat", tls_options: []])
    assert {:ok, config} = WebWidget.Configuration.fetch()
    assert config.transport.endpoint == nil
    assert config.transport.scheme == :auto
    assert {:ok, %{status: :ready, verification: verification}} = RuntimeBuilder.status(id, [])

    assert verification == %{
             scope: :local,
             session_handshake: :verified,
             external_https: :not_checked
           }

    stop_supervised!(@endpoint)
    assert {:ok, %{checks: %{transport: %{status: :unknown}}}} = RuntimeBuilder.status(id, [])
    start_supervised!(@endpoint)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "multiple matching endpoints are ambiguous until explicitly selected" do
    {id, _} = install()
    integration(transport: [])

    assert {:ok, %{checks: %{transport: %{reason: :transport_unverifiable}}}} =
             RuntimeBuilder.status(id, [])

    integration(transport: [endpoint: @endpoint])
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  @tag :tmp_dir
  test "proxy TLS termination supports Secure cookies and WSS over an HTTP-only backend", %{
    tmp_dir: dir
  } do
    alias WebWidget.TestHost.TLSProxy
    {:ok, {_, backend_port}} = @endpoint.server_info(:http)
    {cert, key, ca} = TLSProxy.certificates(dir)

    proxy =
      start_supervised!({TLSProxy, backend_port: backend_port, certfile: cert, keyfile: key})

    port = TLSProxy.port(proxy)
    origin = "https://localhost:#{port}"

    integration(
      session: [],
      proxy: [
        trusted_proxies: [{127, 0, 0, 1}],
        public_origin: origin
      ],
      transport: [endpoint: @endpoint]
    )

    {id, _} = install(%{"same_site" => "None"})
    path = "/widget/#{id}"

    options = [
      connect_options: [hostname: "localhost", transport_opts: [cacertfile: ca]],
      headers: [{"host", "localhost:#{port}"}],
      retry: false
    ]

    url = "https://127.0.0.1:#{port}"

    assert %{status: 200, body: page} = Req.get!(url <> path, options)
    assert page =~ "web-widget-socket"
    headers = [{"origin", origin}, {"accept", "application/json"} | options[:headers]]
    bootstrap = Req.get!(url <> path <> "/session", Keyword.put(options, :headers, headers))
    assert bootstrap.status == 200
    [cookie] = Req.Response.get_header(bootstrap, "set-cookie")

    for attribute <- ["secure", "httponly", "samesite=none", "partitioned", "path=#{path}"] do
      assert String.downcase(cookie) =~ String.downcase(attribute)
    end

    cookie = hd(String.split(cookie, ";"))

    verified =
      Req.get!(
        url <> path <> "/session?verify=1",
        Keyword.put(options, :headers, [{"cookie", cookie} | headers])
      )

    assert verified.status == 200
    assert Req.Response.get_header(verified, "set-cookie") == []
    assert_websocket(port, ca, path, cookie, verified.body["csrf_token"], origin)
    assert_websocket(port, ca, path, cookie, "forged-csrf", origin, 403)

    assert_websocket(
      port,
      ca,
      path,
      cookie,
      verified.body["csrf_token"],
      "https://evil.example",
      403
    )

    assert {:error, _} = @endpoint.server_info(:https)

    assert {:ok, %{status: :ready, verification: verification}} = RuntimeBuilder.status(id, [])

    assert verification == %{
             scope: :local,
             session_handshake: :not_checked,
             external_https: :not_checked
           }

    # TLS reachability remains independently observable, not retained as local green evidence.
    stop_supervised!(TLSProxy)

    assert {:ok, %{status: :ready, verification: %{external_https: :not_checked}}} =
             RuntimeBuilder.status(id, [])

    assert %{status: 503, body: "https_required"} =
             Req.get!("http://127.0.0.1:#{backend_port}#{path}",
               headers: [host: "localhost"],
               retry: false
             )
  end

  test "trusted proxy local readiness supports host HTTPS redirects without following them" do
    integration(
      session: [],
      proxy: [trusted_proxies: [{127, 0, 0, 1}], public_origin: "https://localhost"],
      transport: [endpoint: @endpoint]
    )

    endpoint_options(readiness_test_fault: {:force_ssl, "localhost"})

    {id, _} = install(%{"same_site" => "None"})

    assert {:ok, %{status: :ready, verification: %{session_handshake: :not_checked}}} =
             RuntimeBuilder.status(id, [])

    endpoint_options(readiness_test_fault: {:force_ssl, "evil.example"})
    assert @endpoint.config(:readiness_test_fault) == {:force_ssl, "evil.example"}
    {:ok, {_, port}} = @endpoint.server_info(:http)

    direct =
      Req.get!("http://127.0.0.1:#{port}/widget/#{id}",
        headers: [host: "localhost"],
        redirect: false,
        retry: false
      )

    assert direct.status == 301
    assert Req.Response.get_header(direct, "location") == ["https://evil.example/widget/#{id}"]

    assert {:ok, %{checks: %{transport: %{reason: :transport_unverifiable}}}} =
             RuntimeBuilder.status(id, [])
  end

  defp assert_websocket(port, cert, path, cookie, csrf, origin, expected_status \\ 101) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, {127, 0, 0, 1}, port,
        mode: :passive,
        protocols: [:http1],
        hostname: "localhost",
        transport_opts: [cacertfile: String.to_charlist(cert)]
      )

    key = Base.encode64(:crypto.strong_rand_bytes(16))
    query = URI.encode_query(%{"_csrf_token" => csrf, "vsn" => "2.0.0"})

    headers = [
      {"host", "localhost:#{port}"},
      {"connection", "Upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-version", "13"},
      {"sec-websocket-key", key},
      {"cookie", cookie},
      {"origin", origin}
    ]

    {:ok, conn, ref} =
      Mint.HTTP.request(conn, "GET", path <> "/live/websocket?" <> query, headers, nil)

    try do
      {:ok, _, responses} = Mint.HTTP.recv(conn, 0, 2_000)
      assert {:status, ref, expected_status} in responses

      if expected_status == 101 do
        assert Enum.any?(responses, fn
                 {:headers, ^ref, response_headers} ->
                   expected =
                     Base.encode64(
                       :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
                     )

                   {"sec-websocket-accept", expected} in response_headers

                 _ ->
                   false
               end)
      end
    after
      Mint.HTTP.close(conn)
    end
  end

  test "page is cookie-free and bootstrap verification precedes the socket, using only session CSRF" do
    {id, _} = install()
    warm(id)
    endpoint_options(readiness_test_observer: self(), readiness_test_fault: :page_csrf)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
    path = "/widget/#{id}"
    session = path <> "/session"
    assert_receive {:readiness_request, ^path, "", false}
    assert_receive {:readiness_response, ^path, "", page_cookie}
    assert page_cookie == %{}
    assert_receive {:readiness_request, ^session, "", false}
    assert_receive {:readiness_response, ^session, "", %{path: ^path, same_site: "Lax"}}
    assert_receive {:readiness_request, ^session, "verify=1", true}
    assert_receive {:readiness_response, ^session, "verify=1", verified_cookie}
    assert verified_cookie == %{}
    endpoint_options(readiness_test_fault: :initial_csrf)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "failed session bootstrap or verification never falls back to page CSRF or rewrites cookies" do
    {id, _} = install()
    warm(id)

    for fault <- [
          :missing_cookie,
          :cookie_unavailable,
          :invalid_session_reply,
          :verification_cookie_write,
          :session_path,
          :cacheable_session,
          :invalid_content_type
        ] do
      endpoint_options(readiness_test_fault: fault)
      assert {:ok, result} = RuntimeBuilder.status(id, [])
      assert result.status == :unknown
      assert result.effective_settings.same_site == Readiness.unresolved()
    end
  end

  test "unexpected Partitioned attribute cannot be reported as an unpartitioned HTTP policy" do
    {id, _} = install()
    warm(id)
    endpoint_options(readiness_test_fault: :partitioned_extra)
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.cookie_policy == %{status: :unavailable, reason: :cookie_policy_mismatch}
  end

  test "invalid partitioning is rejected at init and endpoint edits cannot change process policy" do
    {id, _} = install()
    endpoint_options(web_widget_session: [partitioned: "invalid"])

    assert {:error, {:invalid_widget_configuration, :session, _}} =
             WebWidget.start_link(pubsub_server: @pubsub, session: [partitioned: "invalid"])

    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready
    assert result.effective_settings.same_site == %{value: "Lax", source: :connector}
  end

  test "session initialization and verification both obey the original total deadline" do
    {id, _} = install()
    warm(id)

    for stage <- [:bootstrap, :verification] do
      endpoint_options(readiness_test_gate: self(), readiness_test_gate_stage: stage)
      task = Task.async(fn -> RuntimeBuilder.status(id, timeout_ms: 200) end)
      assert_receive {:readiness_page, request}
      assert {:error, :check_timeout} = Task.await(task)
      send(request, :release_readiness_page)
    end
  end

  test "concurrent calls report each connector's installed identity, not application defaults" do
    {first, _} = install()

    {second, _} =
      install(%{"identity_issuer" => "second-issuer", "identity_audience" => "second-audience"})

    warm(first)
    warm(second)

    results =
      Task.async_stream([first, second, first, second], &RuntimeBuilder.status(&1, []),
        max_concurrency: 4,
        timeout: 3_000
      )
      |> Enum.to_list()

    for {{:ok, {:ok, result}}, id} <- Enum.zip(results, [first, second, first, second]) do
      assert result.status == :ready
      expected = if id == first, do: "test-issuer", else: "second-issuer"
      assert result.effective_settings.identity_issuer == %{value: expected, source: :connector}
    end

    assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))
  end

  test "a running endpoint with serving disabled is unavailable" do
    {id, _} = install()
    stop_supervised!(@endpoint)
    configure_endpoint(server: false)
    start_supervised!(@endpoint)
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.runtime.status == :ready
    assert result.checks.transport == %{status: :unavailable, reason: :transport_not_listening}
    assert result.status == :unavailable
  end

  test "BO WebSocket and widget longpoll do not substitute for a widget WebSocket" do
    {id, _} = install()
    endpoint = WebWidget.TestHost.UnscopedEndpoint
    previous = Application.get_env(:web_widget, endpoint)
    on_exit(fn -> restore(endpoint, previous) end)
    Application.put_env(:web_widget, endpoint, Application.fetch_env!(:web_widget, @endpoint))
    start_supervised!(endpoint)
    integration(readiness: [endpoint: endpoint])
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.transport == %{status: :unknown, reason: :transport_unverifiable}
    assert result.status != :ready
  end

  test "endpoint stop and restart recover without retained green" do
    {id, _} = install()
    warm(id)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
    stop_supervised!(@endpoint)
    assert {:ok, %{status: :unavailable}} = RuntimeBuilder.status(id, [])
    start_supervised!(@endpoint)
    warm(id)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "stopping only the listener does not mistake its living endpoint for readiness" do
    {id, _} = install()
    warm(id)
    endpoint_pid = Process.whereis(@endpoint)
    :ok = Supervisor.terminate_child(@endpoint, {@endpoint, :http})
    assert Process.whereis(@endpoint) == endpoint_pid

    assert {:ok, %{status: :unavailable, reason: :transport_not_listening}} =
             RuntimeBuilder.status(id, [])

    assert {:ok, _} = Supervisor.restart_child(@endpoint, {@endpoint, :http})
    warm(id)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "forged CSRF or a BO socket path cannot produce green" do
    {id, _} = install()
    warm(id)
    config = Application.fetch_env!(:web_widget, @endpoint)

    for fault <- [:csrf, :socket_path] do
      @endpoint.config_change(
        %{@endpoint => Keyword.put(config, :readiness_test_fault, fault)},
        []
      )

      assert {:ok, result} = RuntimeBuilder.status(id, [])
      assert result.checks.transport == %{status: :unknown, reason: :transport_unverifiable}
      assert result.status != :ready
      refute inspect(result) =~ "forged"
    end
  end

  test "removing one widget does not change a second widget on the same listener" do
    {first, _} = install()
    {second, _} = install()
    warm(second)
    stop_supervised!({Runtime, first})
    assert {:ok, %{reason: :runtime_not_registered}} = RuntimeBuilder.status(first, [])
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(second, [])
  end

  test "unresponsive runtime is bounded and resumes cleanly" do
    {id, pid} = install()
    :ok = :sys.suspend(pid)

    try do
      assert {:ok, %{reason: :runtime_unresponsive}} =
               RuntimeBuilder.status(id, timeout_ms: 1_000)

      assert {:error, :check_timeout} = RuntimeBuilder.status(id, timeout_ms: 20)
    after
      :sys.resume(pid)
    end

    warm(id)
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "missing PubSub is unavailable even though socket PubSub and listener are healthy" do
    {id, _} = install()
    warm(id)
    stop_supervised!(@pubsub)
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.transport.status == :ready
    assert result.checks.delivery == %{status: :unavailable, reason: :pubsub_unavailable}
    assert result.reason == :pubsub_unavailable
    start_supervised!(Supervisor.child_spec({Phoenix.PubSub, name: @pubsub}, id: @pubsub))
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "runtime replacement during the handshake cannot return stale green" do
    {id, _} = install()
    warm(id)
    gate_pages()
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, page}
    {:ok, public} = Runtime.fetch_widget(to_string(id))
    stop_supervised!({Runtime, id})

    start_supervised!(
      {Runtime,
       %{
         channel_config_id: id,
         sink_mfa: {__MODULE__, :unused, []},
         pubsub_server: @pubsub,
         widgets: [public]
       }}
    )

    send(page, :release_readiness_page)
    assert {:ok, %{status: :unavailable, reason: :runtime_not_registered}} = Task.await(task)
  end

  test "a stalled page request obeys the total budget and leaves no late result" do
    {id, _} = install()
    warm(id)
    gate_pages()

    task =
      Task.async(fn ->
        result = RuntimeBuilder.status(id, timeout_ms: 200)
        send(self(), :mailbox_barrier)
        assert_receive :mailbox_barrier
        refute_receive {_, _}, 20
        result
      end)

    assert_receive {:readiness_page, page}
    assert {:error, :check_timeout} = Task.await(task)
    send(page, :release_readiness_page)
  end

  test "enabling partitioning during probing cannot report the old HTTP policy as ready" do
    {id, _} = install()
    warm(id)
    gate_pages()
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, page}
    integration(session: [partitioned: true], transport: [endpoint: @endpoint])

    send(page, :release_readiness_page)
    assert {:ok, result} = Task.await(task)
    refute result.status == :ready
    assert result.verification.session_handshake == :not_checked
  end

  test "a serving topology edit cannot return a result for the old deployment" do
    {id, _} = install()
    warm(id)
    gate_pages()
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, page}
    integration(widget_path: "/support/chat", readiness: [endpoint: @endpoint])
    send(page, :release_readiness_page)
    assert {:ok, result} = Task.await(task)
    assert result.status == :unavailable
    assert result.reason == :runtime_not_registered
    assert result.checks.transport == %{status: :unknown, reason: :transport_unverifiable}
  end

  test "missing serving configuration is unknown, not the package or BO endpoint" do
    {id, _} = install()
    integration([])
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :unknown
    assert result.reason == :transport_unverifiable
    assert result.effective_settings.same_site == Readiness.unresolved()
  end

  test "invalid trusted configuration fails at startup without private terms or changing readiness" do
    {id, _} = install()

    assert {:error, {:invalid_widget_configuration, :transport, message}} =
             WebWidget.start_link(
               pubsub_server: @pubsub,
               transport: %{secret: "private-deployment-value"}
             )

    refute message =~ "private-deployment-value"
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready
    assert result.reason == nil
    refute inspect(result) =~ "private-deployment-value"
  end

  test "a suspended response PubSub worker is not ready" do
    {id, _} = install()
    warm(id)
    adapter = Module.concat(@pubsub, Adapter)
    :ok = :sys.suspend(adapter)

    try do
      assert {:ok, result} = RuntimeBuilder.status(id, [])
      assert result.checks.delivery == %{status: :unavailable, reason: :pubsub_unavailable}
    after
      :sys.resume(adapter)
    end
  end

  test "guarded HTTP feed is locally ready without downgrading None or claiming public HTTPS" do
    {id, _} = install(%{"same_site" => "None"})
    integration(public_url: "https://public.example", readiness: [endpoint: @endpoint])
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready
    assert result.reason == nil
    assert result.effective_settings.same_site == %{value: "None", source: :connector}

    assert result.verification == %{
             scope: :local,
             session_handshake: :not_checked,
             external_https: :not_checked
           }

    assert_guarded_http(id)
  end

  test "HTTP liveness needs neither a public URL, widget proxy nor force_ssl configuration" do
    for {same_site, session} <- [
          {"None", [partitioned: false]},
          {"Lax", [partitioned: true]},
          {"Strict", [partitioned: false, secure: true]}
        ] do
      integration(session: session, transport: [endpoint: @endpoint])
      {id, _} = install(%{"same_site" => same_site})
      assert {:ok, config} = WebWidget.Configuration.fetch()
      assert config.proxy == nil
      assert @endpoint.config(:force_ssl) == nil
      assert {:ok, result} = RuntimeBuilder.status(id, [])
      assert result.status == :ready
      assert result.effective_settings.same_site == %{value: same_site, source: :connector}
      assert result.verification.session_handshake == :not_checked
      assert result.verification.external_https == :not_checked
      assert_guarded_http(id)
    end
  end

  test "HTTP-only feed accepts a validated HTTPS redirect without a widget proxy" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})
    endpoint_options(readiness_test_fault: {:force_ssl, "localhost"})

    assert {:ok, %{status: :ready, verification: %{session_handshake: :not_checked}}} =
             RuntimeBuilder.status(id, [])

    for location <- [
          "https://evil.example/widget/#{id}",
          "https://localhost:8443/widget/#{id}",
          "https://localhost/other",
          "http://localhost/widget/#{id}",
          "https://localhost/widget/#{id}?extra=1",
          "https://localhost/widget/#{id}#fragment",
          "https://user@localhost/widget/#{id}"
        ] do
      endpoint_options(readiness_test_fault: {:redirect, location})
      assert {:ok, result} = RuntimeBuilder.status(id, [])
      refute result.status == :ready
      assert result.checks.transport.reason == :transport_unverifiable
    end

    endpoint_options(
      url: [host: "localhost", scheme: "https", port: 8443],
      readiness_test_fault: {:force_ssl, "localhost:8443"}
    )

    assert {:ok, %{status: :ready, verification: %{external_https: :not_checked}}} =
             RuntimeBuilder.status(id, [])
  end

  test "IPv6 wildcard falls back to IPv4 loopback for both guarded widget paths" do
    integration(session: [], transport: [endpoint: @endpoint, widget_path: "/support/chat"])
    {id, _} = install(%{"same_site" => "None"})
    report_bind(@ipv6_wildcard, readiness_test_fault: {:force_ssl, "localhost"})
    observe_readiness_requests(&ipv6_unavailable/1)
    {:ok, {_, port}} = @endpoint.server_info(:http)
    authority = "localhost:#{port}"
    path = "/support/chat/#{id}"
    session = path <> "/session"

    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready, inspect(result)
    assert result.checks.cookie_policy.status == :ready

    assert result.verification == %{
             scope: :local,
             session_handshake: :not_checked,
             external_https: :not_checked
           }

    assert_received {:readiness_request, "::1", ^port, ^path, [^authority], _}
    assert_received {:readiness_request, "127.0.0.1", ^port, ^path, [^authority], _}
    assert_received {:readiness_request, "127.0.0.1", ^port, ^session, [^authority], _}
    refute_received {:readiness_request, _, _, _, _, _}
  end

  test "fallback also uses IPv4 for a direct session handshake and WebSocket upgrade" do
    {id, _} = install()
    report_bind(@ipv6_wildcard)
    observe_readiness_requests(&ipv6_unavailable/1)
    path = "/widget/#{id}"
    session = path <> "/session"

    assert {:ok, %{status: :ready, verification: %{session_handshake: :verified}}} =
             RuntimeBuilder.status(id, [])

    assert_received {:readiness_request, "::1", _, ^path, _, _}
    assert_received {:readiness_request, "127.0.0.1", _, ^path, _, _}
    assert_received {:readiness_request, "127.0.0.1", _, ^session, _, _}
    assert_received {:readiness_request, "127.0.0.1", _, ^session, _, _}
    refute_received {:readiness_request, _, _, _, _, _}
  end

  test "explicit binds and non-address transport errors never trigger fallback" do
    {id, _} = install(%{"same_site" => "None"})
    path = "/widget/#{id}"

    for {bind, host, reason} <- [
          {@ipv6_loopback, "::1", :nxdomain},
          {{127, 0, 0, 1}, "127.0.0.1", :eaddrnotavail},
          {@ipv6_wildcard, "::1", :econnrefused},
          {@ipv6_wildcard, "::1", :timeout}
        ] do
      report_bind(bind)
      observe_readiness_requests(fn request -> {request, %Req.TransportError{reason: reason}} end)

      assert {:ok, result} = RuntimeBuilder.status(id, [])
      refute result.status == :ready
      assert_received {:readiness_request, ^host, _, ^path, _, _}
      refute_received {:readiness_request, _, _, _, _, _}
    end
  end

  test "an IPv6 page response never triggers fallback, even when later checks fail" do
    {id, _} = install(%{"same_site" => "None"})
    report_bind(@ipv6_wildcard)
    path = "/widget/#{id}"
    session = path <> "/session"

    redirect = fn path ->
      Req.Response.new(status: 301, headers: [{"location", "https://localhost" <> path}])
    end

    cookie_redirect =
      Req.Response.put_header(redirect.(path), "set-cookie", "_web_widget_session=unexpected")

    for {page_reply, session_reply, expected_status} <- [
          {redirect.(path), redirect.(session), :ready},
          {Req.Response.new(status: 404), nil, :unknown},
          {redirect.("/wrong-path"), nil, :unknown},
          {cookie_redirect, nil, :unknown},
          {redirect.(path), %Req.TransportError{reason: :eaddrnotavail}, :unknown}
        ] do
      observe_readiness_requests(fn request ->
        case request.url.path do
          ^path -> {request, page_reply}
          ^session -> {request, session_reply}
        end
      end)

      assert {:ok, result} = RuntimeBuilder.status(id, [])
      assert result.status == expected_status, inspect(result)
      assert_received {:readiness_request, "::1", _, ^path, _, _}

      if session_reply do
        assert_received {:readiness_request, "::1", _, ^session, _, _}
      end

      refute_received {:readiness_request, _, _, _, _, _}
    end
  end

  test "fallback revalidates the original bind even if the IPv4 dial address is unchanged" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})

    report_bind(@ipv6_wildcard,
      readiness_test_fault: {:force_ssl, "localhost"},
      readiness_test_gate: self(),
      readiness_test_gate_stage: :bootstrap
    )

    observe_readiness_requests(&ipv6_unavailable/1)
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, request}, 1_000
    report_bind({0, 0, 0, 0}, readiness_test_fault: {:force_ssl, "localhost"})
    send(request, :release_readiness_page)

    assert {:ok, result} = Task.await(task)
    assert result.checks.transport.reason == :transport_unverifiable
  end

  test "fallback uses the original readiness deadline" do
    {id, _} = install(%{"same_site" => "None"})
    report_bind(@ipv6_wildcard, readiness_test_gate: self())

    observe_readiness_requests(fn
      %{url: %{host: "::1"}} = request ->
        receive do
        after
          25 -> ipv6_unavailable(request)
        end

      request ->
        Req.Finch.run(request)
    end)

    task = Task.async(fn -> RuntimeBuilder.status(id, timeout_ms: 500) end)
    assert_receive {:readiness_request, "::1", _, _, _, initial_timeout}, 400
    assert_receive {:readiness_request, "127.0.0.1", _, _, _, fallback_timeout}, 400
    assert fallback_timeout < initial_timeout
    assert_receive {:readiness_page, request}, 400
    assert {:error, :check_timeout} = Task.await(task)
    send(request, :release_readiness_page)
  end

  test "guarded HTTP needs responding page and session boundaries, not arbitrary errors or cookies" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})

    for stage <- [:page, :bootstrap],
        {status, body, cookie?} <- [
          {404, "not_found", false},
          {500, "server_error", false},
          {503, "unrelated", false},
          {503, "https_required", true},
          {200, "https_required", false}
        ] do
      endpoint_options(readiness_test_fault: {:response, stage, status, body, cookie?})
      assert {:ok, result} = RuntimeBuilder.status(id, [])
      refute result.status == :ready
      assert result.checks.transport.reason == :transport_unverifiable
    end
  end

  test "guarded HTTP never hides stopped listeners, missing mounts or runtimes" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
    :ok = Supervisor.terminate_child(@endpoint, {@endpoint, :http})
    assert {:ok, %{reason: :transport_not_listening}} = RuntimeBuilder.status(id, [])
    assert {:ok, _} = Supervisor.restart_child(@endpoint, {@endpoint, :http})
    integration(session: [], transport: [endpoint: @endpoint, widget_path: "/not-mounted"])

    assert {:ok, %{checks: %{transport: %{reason: :transport_unverifiable}}}} =
             RuntimeBuilder.status(id, [])

    integration(session: [], transport: [endpoint: @endpoint])
    stop_supervised!({Runtime, id})
    assert {:ok, %{reason: :runtime_not_registered}} = RuntimeBuilder.status(id, [])
  end

  test "guarded HTTP observation is fenced against listener stop during probing" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})
    endpoint_options(readiness_test_gate: self(), readiness_test_gate_stage: :bootstrap)
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, request}
    :ok = Supervisor.terminate_child(@endpoint, {@endpoint, :http})
    send(request, :release_readiness_page)

    case Task.await(task) do
      {:ok, result} -> refute result.status == :ready
      {:error, reason} -> assert reason == :check_timeout
    end
  end

  test "guarded HTTP retains unprovable identity and desired policy mismatch diagnostics" do
    {config, hooks, opts} = Host.fixture()

    integration(
      session: [],
      identity_verifier: opts[:identity_verifier],
      transport: [endpoint: @endpoint]
    )

    {:ok, {spec, []}} = RuntimeConfig.prepare(config, hooks, opts)
    start_supervised!(spec)
    assert {:ok, result} = RuntimeBuilder.status(config.id, [])
    assert result.checks.transport.status == :ready

    assert result.checks.authentication == %{
             status: :unavailable,
             reason: :identity_not_configured
           }

    refute result.status == :ready
    refute_receive {:verified_scope, _}

    stop_supervised!({Runtime, config.id})
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})
    desired = %{id: id, provider: :web_widget, settings: %{"same_site" => "Lax"}}

    assert {:ok, %{status: :error, reason: :cookie_policy_mismatch}} =
             WebWidget.HostAdapter.ingress_status(desired)
  end

  test "guarded HTTP cannot return an observation for a replaced runtime" do
    integration(session: [], transport: [endpoint: @endpoint])
    {id, _} = install(%{"same_site" => "None"})
    gate_pages()
    task = Task.async(fn -> RuntimeBuilder.status(id, []) end)
    assert_receive {:readiness_page, request}
    {:ok, public} = Runtime.fetch_widget(to_string(id))
    stop_supervised!({Runtime, id})

    start_supervised!(
      {Runtime,
       %{
         channel_config_id: id,
         sink_mfa: {__MODULE__, :unused, []},
         pubsub_server: @pubsub,
         widgets: [public]
       }}
    )

    send(request, :release_readiness_page)
    assert {:ok, %{status: :unavailable, reason: :runtime_not_registered}} = Task.await(task)
  end

  defp assert_guarded_http(id) do
    {:ok, {_, port}} = @endpoint.server_info(:http)

    for path <- ["/widget/#{id}", "/widget/#{id}/session"] do
      response =
        Req.get!("http://127.0.0.1:#{port}" <> path,
          headers: [host: "localhost"],
          retry: false,
          redirect: false
        )

      assert {response.status, response.body} == {503, "https_required"}
      assert Req.Response.get_header(response, "set-cookie") == []
    end
  end

  @tag :tmp_dir
  test "HTTPS verifies the installed None/Secure policy over a real TLS WebSocket", %{
    tmp_dir: dir
  } do
    keyfile = Path.join(dir, "key.pem")
    certfile = Path.join(dir, "cert.pem")
    ca = Path.join(dir, "ca.pem")
    ca_key = Path.join(dir, "ca-key.pem")
    csr = Path.join(dir, "request.pem")
    extensions = Path.join(dir, "extensions.cnf")
    File.write!(extensions, "subjectAltName=DNS:localhost\n")

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-keyout",
          ca_key,
          "-out",
          ca,
          "-days",
          "1",
          "-subj",
          "/CN=Readiness Test CA"
        ],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "req",
          "-new",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-keyout",
          keyfile,
          "-out",
          csr,
          "-subj",
          "/CN=localhost"
        ],
        stderr_to_stdout: true
      )

    {_, 0} =
      System.cmd(
        "openssl",
        [
          "x509",
          "-req",
          "-in",
          csr,
          "-CA",
          ca,
          "-CAkey",
          ca_key,
          "-CAcreateserial",
          "-out",
          certfile,
          "-days",
          "1",
          "-extfile",
          extensions
        ],
        stderr_to_stdout: true
      )

    stop_supervised!(@endpoint)

    configure_endpoint(
      https: [ip: {127, 0, 0, 1}, port: 0, keyfile: keyfile, certfile: certfile],
      web_widget_session: []
    )

    start_supervised!(@endpoint)
    {id, _} = install(%{"same_site" => "None"})

    integration(
      session: [],
      readiness: [endpoint: @endpoint, scheme: :https, tls_options: [cacertfile: ca]]
    )

    {:ok, {_ip, port}} = @endpoint.server_info(:https)

    assert %{status: 200} =
             Req.get!("https://127.0.0.1:#{port}/widget/#{id}",
               headers: [host: "localhost"],
               connect_options: [hostname: "localhost", transport_opts: [cacertfile: ca]]
             )

    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready
    assert result.effective_settings.same_site == %{value: "None", source: :connector}

    endpoint_options(readiness_test_fault: :partitioned_missing)
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.checks.cookie_policy == %{status: :unavailable, reason: :cookie_policy_mismatch}

    integration(
      session: [partitioned: false],
      readiness: [endpoint: @endpoint, scheme: :https, tls_options: [cacertfile: ca]]
    )

    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])

    assert {:error, {:invalid_widget_configuration, :tls_options, _}} =
             WebWidget.start_link(
               pubsub_server: @pubsub,
               transport: [
                 endpoint: @endpoint,
                 scheme: :https,
                 tls_options: [verify: :verify_none]
               ]
             )

    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])

    integration(transport: [endpoint: @endpoint, tls_options: [cacertfile: ca]])

    assert {:ok, %{checks: %{transport: %{reason: :transport_unverifiable}}}} =
             RuntimeBuilder.status(id, [])

    integration(transport: [endpoint: @endpoint, scheme: :https, tls_options: [cacertfile: ca]])
    assert {:ok, %{status: :ready}} = RuntimeBuilder.status(id, [])
  end

  test "policy is connector-owned and omission is rejected, not inherited" do
    {config, hooks, opts} = Host.fixture()
    config = %{config | settings: Map.delete(config.settings, "same_site")}
    assert {:error, :missing_cookie_policy} = RuntimeConfig.prepare(config, hooks, opts)
    {id, _} = install()
    warm(id)
    assert {:ok, result} = RuntimeBuilder.status(id, [])
    assert result.status == :ready
    assert result.effective_settings.same_site == %{value: "Lax", source: :connector}
  end

  test "custom verifier is never invoked or represented as provable connector identity" do
    {config, hooks, opts} = Host.fixture()
    opts = Keyword.put(opts, :identity_source, :connector)

    integration(
      Keyword.take(opts, [:pubsub_server, :identity_verifier]) ++
        [readiness: [endpoint: @endpoint]]
    )

    {:ok, {spec, []}} = RuntimeConfig.prepare(config, hooks, opts)
    start_supervised!(spec)
    warm(config.id)
    assert {:ok, result} = RuntimeBuilder.status(config.id, [])

    assert result.checks.authentication == %{
             status: :unavailable,
             reason: :identity_not_configured
           }

    assert result.effective_settings.identity_issuer == Readiness.unresolved()
    refute_receive {:verified_scope, _}
  end

  test "only valid IDs and one bounded timeout option are accepted" do
    for id <- [nil, 0, -1, "42", true], opts <- [[], [timeout_ms: 2_000]] do
      assert {:error, :invalid_request} = RuntimeBuilder.status(id, opts)
    end

    for opts <- [
          nil,
          %{},
          [:bad],
          [timeout_ms: 0],
          [timeout_ms: 2_001],
          [timeout_ms: :infinity],
          [timeout_ms: 10, timeout_ms: 20],
          [endpoint: @endpoint]
        ] do
      assert {:error, :invalid_request} = RuntimeBuilder.status(42, opts)
    end
  end

  defp install(extra_settings \\ %{}) do
    {config, hooks, _opts} = Host.fixture()

    settings =
      Map.merge(
        %{"identity_issuer" => "test-issuer", "identity_audience" => "test-audience"},
        extra_settings
      )

    settings = Map.put_new(settings, "same_site", "Lax")

    config =
      Map.merge(config, %{token: String.duplicate("private-readiness-key", 3), settings: settings})

    opts = [pubsub_server: @pubsub, identity_verifier: :connector_key]
    {:ok, {spec, []}} = RuntimeConfig.prepare(config, hooks, opts)
    {config.id, start_supervised!(spec)}
  end

  defp configure_endpoint(overrides \\ []) do
    Application.put_env(
      :web_widget,
      @endpoint,
      Keyword.merge(
        [
          adapter: Bandit.PhoenixAdapter,
          url: [host: "localhost"],
          secret_key_base: String.duplicate("host", 16),
          live_view: [signing_salt: "host-live"],
          pubsub_server: WebWidget.PubSub,
          check_origin: ["//localhost"],
          web_widget_session: [partitioned: false],
          http: [ip: {127, 0, 0, 1}, port: 0],
          server: true
        ],
        overrides
      )
    )
  end

  defp integration(opts) do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()

    specs =
      for {{Runtime, _} = id, _, _, _} <- Supervisor.which_children(supervisor) do
        {:ok, spec} = :supervisor.get_childspec(supervisor, id)
        stop_supervised!(id)
        spec
      end

    WebWidget.TestInfrastructure.replace(
      Keyword.merge([pubsub_server: @pubsub, identity_verifier: :connector_key], opts)
    )

    Enum.each(specs, &start_supervised!/1)
  end

  defp gate_pages do
    endpoint_options(readiness_test_gate: self())
  end

  defp report_bind(bind, opts \\ []) do
    endpoint_options(
      [
        adapter: WebWidget.TestHost.ReadinessAdapter,
        readiness_test_bind: bind
      ] ++ opts
    )
  end

  defp observe_readiness_requests(respond) do
    observer = self()

    adapter = fn request ->
      send(observer, {
        :readiness_request,
        request.url.host,
        request.url.port,
        request.url.path,
        Req.Request.get_header(request, "host"),
        request.options.receive_timeout
      })

      respond.(request)
    end

    Req.default_options(
      adapter: WebWidget.TestHost.ReadinessAdapter,
      plugins: [&Req.Request.put_private(&1, :readiness_test_reply, adapter)]
    )
  end

  defp ipv6_unavailable(%{url: %{host: "::1"}} = request),
    do: {request, %Req.TransportError{reason: :nxdomain}}

  defp ipv6_unavailable(request), do: Req.Finch.run(request)

  defp endpoint_options(opts) do
    config = Application.fetch_env!(:web_widget, @endpoint)
    @endpoint.config_change(%{@endpoint => Keyword.merge(config, opts)}, [])
  end

  defp warm(id, prefix \\ "/widget") do
    {:ok, {_ip, port}} = @endpoint.server_info(:http)

    assert %{status: 200} =
             Req.get!("http://127.0.0.1:#{port}#{prefix}/#{id}",
               headers: [host: "localhost"],
               retry: false
             )
  end

  defp restore(key, nil), do: Application.delete_env(:web_widget, key)
  defp restore(key, value), do: Application.put_env(:web_widget, key, value)
end
