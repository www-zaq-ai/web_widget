defmodule WebWidget.Router do
  @moduledoc """
  Mounts the widget with its own isolated browser session and CSRF pipeline.

      import WebWidget.Router
      web_widget("/widget")

  The macro serves the dependency's built assets at `/web_widget/assets/`.
  Do not wrap this macro in a host pipeline that fetches the session.
  Mount the matching scoped socket with `WebWidget.Endpoint.web_widget_socket/1`.
  """

  defmacro web_widget(prefix \\ "/widget", opts \\ []) do
    {prefix, mount} =
      WebWidget.Mount.macro!(
        Macro.expand(prefix, __CALLER__),
        Macro.expand(opts, __CALLER__),
        :widget
      )

    session = String.to_atom("web_widget_#{__CALLER__.line}")

    quote do
      alias Phoenix.LiveView.Router, as: LiveViewRouter
      require LiveViewRouter
      import Phoenix.LiveView.Router, only: [fetch_live_flash: 2]

      if unquote(mount.scope) != "/" and Phoenix.Router.scoped_path(__MODULE__, "/") != "/" do
        raise ArgumentError,
              "scoped web_widget must be mounted outside another Phoenix path scope"
      end

      assets = unquote(mount.assets_path)
      registered = Module.get_attribute(__MODULE__, :web_widget_assets_registered) || []

      unless assets in registered do
        Module.put_attribute(__MODULE__, :web_widget_assets_registered, [assets | registered])

        scope "/", alias: false do
          get unquote(mount.assets_path) <> "/*path",
              WebWidget.Static,
              [at: unquote(String.replace_suffix(mount.assets_path, "/assets", ""))],
              as: nil,
              private: %{plug_skip_csrf_protection: true}
        end
      end

      pipeline unquote(session) do
        plug :accepts, ["html", "json"]
        plug WebWidget.Embedding.Session
        plug :fetch_live_flash
        plug :protect_from_forgery
        plug :put_secure_browser_headers
        plug WebWidget.Embedding.FramePolicy
      end

      scope unquote(prefix),
        alias: false,
        private: %{web_widget_mount: unquote(Macro.escape(mount))} do
        pipe_through unquote(session)

        get "/:widget_id/session", WebWidget.Embedding.SessionBootstrap, [],
          private: %{web_widget_session_bootstrap: true}

        post "/:widget_id/files/:conversation_id/:message_id/:attachment_index",
             WebWidget.Embedding.Download,
             [], private: %{web_widget_download_prefix: unquote(prefix)}

        LiveViewRouter.live_session unquote(session),
          layout: false,
          root_layout: {WebWidgetWeb.Layouts, :widget} do
          LiveViewRouter.live("/:widget_id", WebWidgetWeb.WidgetLive)
        end

        get "/", WebWidget.Embedding.Unavailable, []
        get "/*path", WebWidget.Embedding.Unavailable, []
      end
    end
  end

  @doc "Mounts signed backend controls in a separate API pipeline."
  defmacro web_widget_api(prefix \\ "/widget-api", opts \\ []) do
    {prefix, mount} =
      WebWidget.Mount.macro!(
        Macro.expand(prefix, __CALLER__),
        Macro.expand(opts, __CALLER__),
        :api
      )

    quote do
      if unquote(mount.scope) != "/" and Phoenix.Router.scoped_path(__MODULE__, "/") != "/" do
        raise ArgumentError,
              "scoped web_widget_api must be mounted outside another Phoenix path scope"
      end

      scope unquote(prefix),
        alias: false,
        private: %{web_widget_mount: unquote(Macro.escape(mount))} do
        post "/:widget_id/disconnect", WebWidget.Integration.ControlAPI, :disconnect
      end
    end
  end
end
