defmodule WebWidget.Embedding.DownloadTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  alias WebWidget.Embedding.Download

  setup do
    %{tasks: start_supervised!(Task.Supervisor)}
  end

  test "inline preview allowlists the acquired MIME while normal downloads keep attachment disposition",
       %{tasks: tasks} do
    for {mime, allowed?} <- [
          {"application/pdf", true},
          {"image/png", true},
          {"text/plain; charset=utf-8", true},
          {"text/html", false},
          {"image/svg+xml", false},
          {"application/octet-stream", false}
        ] do
      {transfer, task} =
        source(tasks, [
          {:metadata, %{filename: "source", content_type: mime}},
          {:chunk, "bytes"},
          :complete
        ])

      conn =
        Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> true end, preview: true)

      if allowed? do
        assert conn.status == 200
        assert [disposition] = get_resp_header(conn, "content-disposition")
        assert disposition =~ "inline;"
        assert conn.resp_body == "bytes"
        assert Task.await(task) == :ok
      else
        assert conn.status == 403
        assert get_resp_header(conn, "content-disposition") == []
        refute conn.resp_body =~ "bytes"
        assert Task.yield(task) in [{:ok, :cancelled}, {:exit, :killed}]
      end
    end
  end

  test "native response preserves binary bytes and safe download headers", %{tasks: tasks} do
    bytes = <<0, 255, 10, 200>>
    {transfer, task} = source(tasks, [{:metadata, metadata()}, {:chunk, bytes}, :complete])
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> true end)
    assert conn.status == 200
    assert conn.resp_body == bytes
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "proof.bin"
    assert get_resp_header(conn, "content-length") == []
    assert Task.await(task) == :ok
  end

  test "empty success remains a native download and pre-byte failure does not commit headers", %{
    tasks: tasks
  } do
    {transfer, task} = source(tasks, [{:metadata, metadata()}, :complete])
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> true end)
    assert conn.status == 200
    assert conn.resp_body == ""
    assert get_resp_header(conn, "content-disposition") != []
    assert Task.await(task) == :ok

    {transfer, task} = source(tasks, [{:metadata, metadata()}, :failed])
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> true end)
    assert conn.status == 404
    assert conn.resp_body =~ "data-widget-download-error"
    assert get_resp_header(conn, "content-disposition") == []
    assert Task.await(task) == :ok
  end

  test "denied session cancels every announced source before acquiring file bytes", %{
    tasks: tasks
  } do
    {transfer, task} = source(tasks, [{:metadata, metadata()}, {:chunk, "secret"}, :complete])
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> false end)
    assert conn.status == 403
    assert get_resp_header(conn, "content-disposition") == []
    refute conn.resp_body =~ "secret"
    assert {:exit, :killed} = Task.yield(task)
  end

  test "session revocation after a chunk aborts the response and releases the source", %{
    tasks: tasks
  } do
    {transfer, task} =
      source(tasks, [
        {:metadata, metadata()},
        {:chunk, "first"},
        :revoke,
        {:chunk, "second"},
        :complete
      ])

    authorized? = fn ->
      receive do
        :session_revoked -> false
      after
        0 -> true
      end
    end

    assert_raise RuntimeError, "File unavailable", fn ->
      Download.stream(Plug.Test.conn(:post, "/files"), transfer, authorized?)
    end

    assert Task.await(task) == :cancelled
  end

  test "untrusted origin and query credentials cannot authenticate a POST" do
    conn = Plug.Test.conn(:post, "/files?token=secret&page_id=page", %{})
    conn = %{conn | path_params: %{}}
    conn = Download.call(conn, [])
    assert conn.status == 403
    refute conn.resp_body =~ "secret"
  end

  test "denial settles the dispatcher even before it announces a source", %{tasks: tasks} do
    owner = self()

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        receive do
          :never -> :ok
        end
      end)

    transfer = %{owner: owner, reference: make_ref(), dispatcher: task.pid}
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> false end)
    assert conn.status == 403
    assert {:exit, :killed} = Task.yield(task)
  end

  @tag timeout: 40_000
  test "first-byte timeout settles a dispatcher that never announces a source", %{tasks: tasks} do
    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        receive do
          :never -> :ok
        end
      end)

    transfer = %{owner: self(), reference: make_ref(), dispatcher: task.pid}
    conn = Download.stream(Plug.Test.conn(:post, "/files"), transfer, fn -> true end)
    assert conn.status == 404
    assert get_resp_header(conn, "content-disposition") == []
    assert {:exit, :killed} = Task.yield(task)
  end

  defp metadata, do: %{filename: "proof.bin", content_type: "application/octet-stream", size: 999}

  defp source(tasks, frames) do
    owner = self()
    reference = make_ref()

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        send(
          owner,
          {:web_attachment_stream, reference, "response.attachment.started",
           %{source: self(), guard: self()}}
        )

        emit(owner, reference, frames)
      end)

    {%{owner: owner, reference: reference, dispatcher: task.pid}, task}
  end

  defp emit(_owner, _reference, []), do: :ok

  defp emit(owner, reference, [:revoke | frames]) do
    send(owner, :session_revoked)
    emit(owner, reference, frames)
  end

  defp emit(owner, reference, [terminal]) when terminal in [:complete, :failed] do
    send(owner, {:web_attachment_stream, reference, "response.attachment.#{terminal}", nil})
    :ok
  end

  defp emit(owner, reference, [{type, value} | frames]) do
    send(
      owner,
      {:web_attachment_stream, reference, "response.attachment.#{type}",
       %{source: self(), value: value}}
    )

    receive do
      {:web_attachment_ack, ^reference, ^owner} -> emit(owner, reference, frames)
      {:web_attachment_cancel, ^reference, ^owner} -> :cancelled
    end
  end
end
