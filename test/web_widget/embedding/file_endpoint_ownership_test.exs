defmodule WebWidget.Embedding.FileEndpointOwnershipTest do
  use ExUnit.Case, async: true

  test "widget routes preserve session bootstrap and own only authenticated POST file transport" do
    for {router, prefix} <- [
          {WebWidgetWeb.Router, "/widget"},
          {WebWidget.TestHost.Router, "/support/chat"},
          {WebWidget.TestHost.ScopedRouter, "/channels/widget"}
        ] do
      file =
        Phoenix.Router.route_info(
          router,
          "GET",
          prefix <> "/12/files/conversation/message/0",
          "localhost"
        )

      assert file.plug == WebWidget.Embedding.Unavailable

      post =
        Phoenix.Router.route_info(
          router,
          "POST",
          prefix <> "/12/files/conversation/message/0",
          "localhost"
        )

      assert post.plug == WebWidget.Embedding.Download
      session = Phoenix.Router.route_info(router, "GET", prefix <> "/12/session", "localhost")
      assert session.plug == WebWidget.Embedding.SessionBootstrap
    end
  end
end
