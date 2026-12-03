defmodule WebWidget.Integration.AttachmentResponseTest do
  use ExUnit.Case, async: true
  alias WebWidget.Conversation.State
  alias WebWidget.Integration.Response

  test "live completion and restored history retain only bounded public attachment descriptors" do
    file = %{
      "name" => "proof.pdf",
      "mime_type" => "application/pdf",
      "size" => 17,
      "message_id" => "saved-message",
      "attachment_index" => 0,
      "downloadable" => true,
      "download_url" =>
        "https://zaq.example/channels/widget-files/1/conversation/saved-message/0",
      "materialization_handle" => "private",
      "attributes" => %{"source" => "private"}
    }

    response = %{
      protocol_version: 2,
      type: :message_complete,
      conversation_id: "conversation",
      message_id: "envelope",
      request_id: "request",
      payload: %{body: "Document", attachments: [file]}
    }

    assert {:ok, encoded} = Response.encode("response.message.complete", response, "widget")
    assert [descriptor] = encoded.payload.attachments
    assert descriptor.name == "proof.pdf"
    assert descriptor.message_id == "saved-message"
    refute Map.has_key?(descriptor, :download_url)
    refute Jason.encode!(encoded) =~ "private"

    state =
      State.apply_event(State.new(), %{
        type: "response.message.create",
        payload: %{id: "envelope", content: ""}
      })

    state = State.apply_event(state, encoded)
    assert hd(state.messages).attachments == [descriptor]

    history = %{
      response
      | type: :conversation_history,
        payload: %{
          messages: [
            %{
              message_id: "saved-message",
              role: "assistant",
              content: "Document",
              attachments: [file]
            }
          ]
        }
    }

    assert {:ok, encoded_history, _} = Response.history(history, "widget")
    assert hd(encoded_history.payload.messages).attachments == [descriptor]

    assert hd(State.apply_event(State.new(), encoded_history).messages).attachments == [
             descriptor
           ]
  end

  test "invalid indices and oversized lists reject a malformed host descriptor" do
    file = %{
      "name" => "proof",
      "mime_type" => "text/plain",
      "size" => 0,
      "message_id" => "saved",
      "attachment_index" => 128,
      "downloadable" => true
    }

    for attachments <- [[file], List.duplicate(%{file | "attachment_index" => 0}, 129)] do
      response = %{
        protocol_version: 2,
        type: :message_complete,
        conversation_id: "conversation",
        message_id: "envelope",
        payload: %{body: "Document", attachments: attachments}
      }

      assert {:error, :invalid_response} =
               Response.encode("response.message.complete", response, "widget")
    end
  end
end
