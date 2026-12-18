defmodule WebWidget.Integration.CitationSourcesTest do
  use ExUnit.Case, async: true

  alias WebWidget.Conversation.State
  alias WebWidget.Integration.Response

  @document %{"index" => 1, "type" => "document", "label" => "Guide.pdf"}
  @memory %{"index" => 2, "type" => "memory"}

  test "completion sources reach presentation state and match restored history" do
    done =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_complete, %{
        body: "See [1] and [2]",
        sources: [Map.put(@document, "path", "data_source/private/file-id"), @memory]
      })

    assert [
             %{
               status: "complete",
               sources: [
                 %{index: 1, type: "document", label: "Guide.pdf"},
                 %{index: 2, type: "memory"}
               ]
             }
           ] = done.messages

    refute inspect(done) =~ "data_source/private"

    response = %{
      protocol_version: 2,
      type: :conversation_history,
      conversation_id: "chat",
      payload: %{
        messages: [
          %{
            message_id: "saved",
            position: 2,
            role: "assistant",
            content: "See [1] and [2]",
            sources: [@document, @memory]
          }
        ]
      }
    }

    assert {:ok, encoded, [2]} = Response.history(response, "12")
    restored = State.apply_event(State.new(), encoded)
    assert hd(restored.messages).sources == hd(done.messages).sources
  end

  test "messages without sources present an empty list, live and restored" do
    done =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_complete, %{body: "Answer"})

    assert hd(done.messages).sources == []

    response = %{
      protocol_version: 2,
      type: :conversation_history,
      conversation_id: "chat",
      payload: %{messages: [%{message_id: "saved", position: 1, role: "user", content: "Hi"}]}
    }

    assert {:ok, encoded, [1]} = Response.history(response, "12")
    assert [%{sources: []}] = State.apply_event(State.new(), encoded).messages
  end

  test "a list replaces earlier sources, omission preserves them and an empty list clears them" do
    edited =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_edit, %{body: "See [1]", sources: [@document]})

    assert [%{index: 1}] = hd(edited.messages).sources

    preserved = apply_host(edited, :message_complete, %{body: "See [1]"})
    assert hd(preserved.messages).sources == hd(edited.messages).sources

    replaced = apply_host(edited, :message_complete, %{body: "See [2]", sources: [@memory]})
    assert [%{index: 2, type: "memory"}] = hd(replaced.messages).sources

    cleared = apply_host(edited, :message_complete, %{body: "Answer", sources: []})
    assert hd(cleared.messages).sources == []
  end

  test "invalid entries are dropped without rejecting the answer that carries them" do
    sources = [
      %{"index" => 3, "type" => "document", "label" => "Third.pdf"},
      %{"index" => 0, "type" => "document"},
      %{"index" => "2", "type" => "document"},
      %{"index" => 4, "type" => "web"},
      %{"index" => 5, "type" => "document", "label" => ""},
      %{"index" => 6, "type" => "document", "label" => String.duplicate("a", 257)},
      %{"index" => 7, "label" => "Untyped.pdf"},
      "data_source/private/file-id",
      @document,
      Map.put(@document, "label", "Duplicate.pdf")
    ]

    done =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_complete, %{body: "Answer", sources: sources})

    assert [%{content: "Answer", status: "complete", sources: kept}] = done.messages

    assert kept == [
             %{index: 1, type: "document", label: "Guide.pdf"},
             %{index: 3, type: "document", label: "Third.pdf"}
           ]

    for invalid <- [nil, "Guide.pdf", %{"index" => 1}] do
      ignored =
        State.new()
        |> apply_host(:message_create, %{body: ""})
        |> apply_host(:message_complete, %{body: "Answer", sources: invalid})

      assert [%{content: "Answer", status: "complete", sources: []}] = ignored.messages
    end
  end

  test "normalizing delivered sources again keeps them unchanged" do
    event = %{
      type: "response.message.complete",
      widget_id: "12",
      conversation_id: "chat",
      payload: %{id: "answer", content: "See [1] and [2]", sources: [@document, @memory]}
    }

    assert {:ok, normalized} = WebWidget.Protocol.Response.normalize(event)
    assert [%{label: "Guide.pdf"}, %{index: 2}] = normalized.payload.sources
    assert WebWidget.Protocol.Response.normalize(normalized) == {:ok, normalized}
  end

  defp apply_host(state, type, payload) do
    response = %{
      protocol_version: 2,
      type: type,
      conversation_id: "chat",
      message_id: "transport",
      payload: payload
    }

    event = "response." <> (type |> Atom.to_string() |> String.replace("_", "."))
    assert {:ok, encoded} = Response.encode(event, response, "12")
    State.apply_event(state, encoded)
  end
end
