defmodule WebWidget.Embedding.Download do
  @moduledoc """
  Authenticated native HTTP delivery for host-authorized attachment streams.

  Widget POSTs use the existing scoped cookie/CSRF pipeline and authenticate a
  fresh process-owned Runtime session. Hosts may reuse `stream/3` with their own
  session check; host identity and file authorization remain outside this module.
  """

  import Plug.Conn
  alias WebWidget.Runtime

  @timeout_ms 30_000
  def init(opts), do: opts

  def call(conn, _opts) do
    body = conn.body_params
    params = conn.path_params

    with true <- same_origin?(conn),
         token when is_binary(token) and byte_size(token) in 1..200_000 <- body["token"],
         page when is_binary(page) and byte_size(page) in 1..255 <- body["page_id"],
         {index, ""} when index in 0..127 <- Integer.parse(params["attachment_index"] || ""),
         {:ok, session} <- Runtime.authenticate(params["widget_id"], token, page),
         true <- session.page_id == page and is_map(session.binding_claims),
         {:ok, %{attachment_stream: transfer}} <-
           Runtime.dispatch(
             %{
               type: "attachment.download",
               request_id: Ecto.UUID.generate(),
               conversation_id: params["conversation_id"],
               params: %{message_id: params["message_id"], attachment_index: index}
             },
             session
           ) do
      stream(conn, transfer, fn -> Runtime.authorized?(session) end,
        preview: body["preview"] == "1"
      )
    else
      _ -> unavailable(conn, 403)
    end
  end

  @doc "Consumes a private host stream in its authenticated HTTP owner, rechecking before each write."
  @spec stream(Plug.Conn.t(), map(), (-> boolean())) :: Plug.Conn.t()
  def stream(conn, transfer, authorized?, opts \\ [])

  def stream(
        conn,
        %{owner: owner, reference: reference, dispatcher: dispatcher} = transfer,
        authorized?,
        opts
      )
      when owner == self() and is_reference(reference) and is_pid(dispatcher) and
             is_function(authorized?, 0) and is_list(opts) do
    monitor = Process.monitor(dispatcher)
    transfer = Map.put(transfer, :preview?, Keyword.get(opts, :preview, false) == true)

    try do
      if authorized?.(),
        do: receive_stream(conn, transfer, monitor, nil, authorized?),
        else: unavailable(conn, 403)
    after
      settle_dispatcher(dispatcher, monitor)
      Process.demonitor(monitor, [:flush])
    end
  end

  def stream(conn, _transfer, _authorized?, _opts), do: unavailable(conn, 403)

  defp settle_dispatcher(dispatcher, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^dispatcher, _} -> :ok
    after
      100 ->
        Process.exit(dispatcher, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^dispatcher, _} -> :ok
        after
          1_000 -> :ok
        end
    end
  end

  defp receive_stream(conn, %{reference: reference} = transfer, monitor, metadata, authorized?) do
    receive do
      {:web_attachment_stream, ^reference, "response.attachment.started", %{guard: guard}}
      when is_pid(guard) ->
        try do
          receive_stream(conn, transfer, monitor, metadata, authorized?)
        after
          send(guard, {:web_attachment_cancel, reference, self()})
        end

      {:web_attachment_stream, ^reference, "response.attachment.metadata",
       %{source: source, value: value}}
      when is_pid(source) and is_map(value) and is_nil(metadata) ->
        if authorized?.() and preview_allowed?(transfer, value) do
          value = preview_metadata(value, transfer.preview?)
          acknowledge(source, reference)
          receive_stream(conn, transfer, monitor, value, authorized?)
        else
          unavailable(conn, 403)
        end

      {:web_attachment_stream, ^reference, "response.attachment.chunk",
       %{source: source, value: bytes}}
      when is_pid(source) and is_binary(bytes) and byte_size(bytes) <= 65_536 and
             not is_nil(metadata) ->
        write_chunk(conn, transfer, monitor, metadata, authorized?, source, bytes)

      {:web_attachment_stream, ^reference, "response.attachment.complete", nil} ->
        complete_authorized(conn, metadata, authorized?)

      {:web_attachment_stream, ^reference, "response.attachment.failed", _} ->
        unavailable(conn, 404)

      {:DOWN, ^monitor, :process, _dispatcher, _reason} ->
        unavailable(conn, 404)
    after
      @timeout_ms -> unavailable(conn, 404)
    end
  end

  defp complete_authorized(conn, metadata, authorized?) do
    if metadata && authorized?.(), do: complete(conn, metadata), else: unavailable(conn, 404)
  end

  defp write_chunk(conn, transfer, monitor, metadata, authorized?, source, bytes) do
    if authorized?.() do
      conn =
        if conn.state == :chunked,
          do: conn,
          else: conn |> download_headers(metadata) |> send_chunked(200)

      case chunk(conn, bytes) do
        {:ok, conn} ->
          acknowledge(source, transfer.reference)
          receive_stream(conn, transfer, monitor, metadata, authorized?)

        {:error, _} ->
          conn
      end
    else
      unavailable(conn, 403)
    end
  end

  defp complete(%{state: :chunked} = conn, _metadata), do: conn
  defp complete(conn, metadata), do: conn |> download_headers(metadata) |> send_resp(200, "")

  defp acknowledge(source, reference), do: send(source, {:web_attachment_ack, reference, self()})

  defp download_headers(conn, metadata) do
    filename = safe_filename(metadata[:filename])
    disposition = if metadata[:inline?] == true, do: "inline", else: "attachment"

    conn
    |> private_headers()
    |> put_resp_header("content-type", safe_content_type(metadata[:content_type]))
    |> put_resp_header(
      "content-disposition",
      disposition <>
        "; filename=\"attachment\"; filename*=UTF-8''" <>
        URI.encode(filename, &URI.char_unreserved?/1)
    )
  end

  defp preview_allowed?(%{preview?: false}, _metadata), do: true

  defp preview_allowed?(_transfer, metadata),
    do:
      media_type(metadata[:content_type]) in [
        "application/pdf",
        "image/png",
        "image/jpeg",
        "image/gif",
        "image/webp",
        "text/plain",
        "text/markdown"
      ]

  defp preview_metadata(metadata, preview?) do
    type = safe_content_type(metadata[:content_type])

    type =
      if preview? and media_type(type) == "text/markdown",
        do: "text/plain; charset=utf-8",
        else: type

    metadata |> Map.put(:inline?, preview?) |> Map.put(:content_type, type)
  end

  defp media_type(value),
    do: value |> safe_content_type() |> String.split(";", parts: 2) |> hd() |> String.downcase()

  defp safe_filename(value) when is_binary(value) do
    name =
      value
      |> String.replace("\\", "/")
      |> Path.basename()
      |> String.replace(~r/[\x00-\x1F\x7F]/u, "_")
      |> String.slice(0, 200)

    if name in ["", ".", ".."], do: "attachment", else: name
  end

  defp safe_filename(_), do: "attachment"

  defp safe_content_type(value) when is_binary(value) do
    if byte_size(value) <= 255 and
         Regex.match?(
           ~r/\A[a-zA-Z0-9!#$&^_.+-]+\/[a-zA-Z0-9!#$&^_.+-]+(?:; charset=[a-zA-Z0-9_-]+)?\z/,
           value
         ), do: value, else: "application/octet-stream"
  end

  defp safe_content_type(_), do: "application/octet-stream"

  defp same_origin?(conn) do
    origin = URI.to_string(%URI{scheme: to_string(conn.scheme), host: conn.host, port: conn.port})
    get_req_header(conn, "origin") == [origin]
  end

  defp private_headers(conn),
    do:
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

  defp unavailable(%{state: :chunked}, _status), do: raise("File unavailable")

  defp unavailable(conn, status),
    do:
      conn
      |> private_headers()
      |> put_resp_content_type("text/html")
      |> send_resp(status, "<p data-widget-download-error>File unavailable</p>")
end
