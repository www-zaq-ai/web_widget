defmodule WebWidget.Integration.CitationSourcesTest do
  use ExUnit.Case, async: true

  import WebWidget.TestIntegration.ChatHost, only: [apply_host: 3]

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
      %{"index" => 8, "type" => "document", "label" => <<255>>},
      %{"index" => 9_007_199_254_740_992, "type" => "memory"},
      %{"index" => 9_007_199_254_740_991, "type" => "memory"},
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
             %{index: 3, type: "document", label: "Third.pdf"},
             %{index: 9_007_199_254_740_991, type: "memory"}
           ]
  end

  test "malformed collections are ignored even when a message already has sources" do
    edited =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_edit, %{body: "See [1]", sources: [@document]})

    for invalid <- [nil, "Guide.pdf", %{"index" => 1}, [@memory | :invalid]] do
      ignored = apply_host(edited, :message_complete, %{body: "Answer", sources: invalid})

      assert [%{content: "Answer", status: "complete", sources: [%{index: 1}]}] = ignored.messages
    end
  end

  test "failed responses replace sources and settle tool snapshots without duplicating partial text" do
    edited =
      State.new()
      |> apply_host(:message_create, %{body: ""})
      |> apply_host(:message_edit, %{body: "See [1]", sources: [@document]})

    failed =
      apply_host(edited, :message_failed, %{
        body: "See [1] and [2].\n\nThe answer reached the output limit.",
        sources: [@document, @memory],
        tool_steps: [
          %{
            "id" => "search",
            "kind" => "tool",
            "name" => "Search",
            "sequence" => 1,
            "state" => "failed"
          }
        ]
      })

    assert [
             %{
               status: "failed",
               content: "",
               error: "See [1] and [2].\n\nThe answer reached the output limit.",
               sources: [%{index: 1}, %{index: 2}],
               steps: [%{id: "search", state: "failed"}]
             }
           ] = failed.messages

    assert apply_host(failed, :message_edit, %{body: "Late edit", sources: []}) == failed
  end

  test "a failure without cited text preserves the preview, and sources can be preserved or cleared" do
    initial = apply_host(State.new(), :message_create, %{body: ""})
    edited = apply_host(initial, :message_edit, %{body: "See [1]", sources: [@document]})
    failed = %{body: "Unable to finish."}

    assert [%{content: "", sources: []}] = apply_host(initial, :message_failed, failed).messages

    assert [%{content: "See [1]", sources: [%{index: 1}]}] =
             apply_host(edited, :message_failed, failed).messages

    assert [%{content: "See [1]", sources: []}] =
             apply_host(edited, :message_failed, Map.put(failed, :sources, [])).messages
  end

  test "creates, steps and user history do not carry citation updates" do
    created = apply_host(State.new(), :message_create, %{body: "", sources: [@memory]})
    assert [%{sources: []}] = created.messages

    edited = apply_host(created, :message_edit, %{body: "See [1]", sources: [@document]})
    assert apply_host(edited, :message_step, %{tool_steps: [], sources: [@memory]}) == edited

    response = %{
      protocol_version: 2,
      type: :conversation_history,
      conversation_id: "chat",
      payload: %{
        messages: [
          %{message_id: "saved", position: 1, role: "user", content: "Hi", sources: [@memory]}
        ]
      }
    }

    assert {:ok, encoded, [1]} = Response.history(response, "12")
    assert [row] = encoded.payload.messages
    refute Map.has_key?(row, :sources)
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
end
