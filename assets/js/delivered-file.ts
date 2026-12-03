export type AttachmentReference = { name?: string; message_id: string; attachment_index: number; downloadable: boolean };
type DownloadRequest = { pageId?: string | null; conversationId?: string | null; attachment: AttachmentReference; currentToken: () => string | null };
type DownloadOptions = {
  csrf: (signal: AbortSignal) => Promise<string>;
  onUnavailable: () => void;
  onDispose?: (cleanup: () => void) => void;
  signal?: AbortSignal;
  document?: Document;
  location?: Pick<Location, "origin" | "pathname">;
};

/** Hand the authenticated response to the browser download manager without reading file bytes. */
export async function downloadDeliveredFile(request: DownloadRequest, options: DownloadOptions): Promise<() => void> {
  return submitDeliveredFile(request, options);
}

/** Preview in a caller-owned frame using the same authenticated form transport. */
export async function previewDeliveredFile(request: DownloadRequest, frame: HTMLIFrameElement, options: DownloadOptions): Promise<() => void> {
  return submitDeliveredFile(request, options, frame);
}

async function submitDeliveredFile(request: DownloadRequest, options: DownloadOptions, previewFrame?: HTMLIFrameElement): Promise<() => void> {
  const { attachment, pageId, conversationId } = request;
  if (!pageId || !conversationId || !attachment.downloadable || !attachment.message_id ||
      !Number.isInteger(attachment.attachment_index) || attachment.attachment_index < 0 || attachment.attachment_index > 127) {
    throw new Error("File unavailable");
  }
  const doc = options.document || document;
  const address = options.location || location;
  const controller = new AbortController();
  const cancel = () => controller.abort();
  options.signal?.addEventListener("abort", cancel, { once: true });
  if (options.signal?.aborted) controller.abort();
  const prerequisiteTimeout = setTimeout(() => controller.abort(), 10_000);
  let csrf: string;
  try { csrf = await options.csrf(controller.signal); }
  finally { clearTimeout(prerequisiteTimeout); options.signal?.removeEventListener("abort", cancel); }
  if (controller.signal.aborted) throw new Error("File unavailable");
  const token = request.currentToken();
  if (!token || !csrf) throw new Error("File unavailable");

  const target = previewFrame?.name || `widget-download-${crypto.randomUUID()}`;
  const frame = previewFrame || doc.createElement("iframe");
  frame.name = target;
  if (!previewFrame) {
    frame.hidden = true;
    frame.setAttribute("aria-hidden", "true");
  }
  const form = doc.createElement("form");
  form.hidden = true;
  form.method = "post";
  form.target = target;
  form.action = `${address.origin}${address.pathname.replace(/\/$/, "")}/files/${encodeURIComponent(conversationId)}/${encodeURIComponent(attachment.message_id)}/${attachment.attachment_index}`;
  const fields: HTMLInputElement[] = [];
  const body: Record<string, string> = { token, page_id: pageId, _csrf_token: csrf };
  if (previewFrame) body.preview = "1";
  for (const [name, value] of Object.entries(body)) {
    const input = doc.createElement("input");
    input.type = "hidden";
    input.name = name;
    input.value = value;
    form.append(input);
    fields.push(input);
  }
  let settled = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const cleanup = () => {
    if (settled) return;
    settled = true;
    clearTimeout(timer);
    frame.onload = null;
    if (previewFrame) frame.src = "about:blank";
    else frame.remove();
    form.remove();
    for (const input of fields) input.value = "";
    options.onDispose?.(cleanup);
  };
  frame.onload = () => {
    // Attachment responses leave the target document untouched; an HTML denial loads here.
    try {
      if (frame.contentDocument?.URL === "about:blank") return;
      if (previewFrame && !frame.contentDocument?.querySelector("[data-widget-download-error]")) return;
    } catch { if (previewFrame) return; }
    options.onUnavailable();
    if (!previewFrame) cleanup();
  };
  if (!previewFrame) timer = setTimeout(cleanup, 60_000);
  try {
    if (previewFrame) (previewFrame.parentElement || doc.body).append(form);
    else doc.body.append(frame, form);
    form.submit();
  } catch (error) {
    cleanup();
    throw error;
  } finally {
    // Credentials live only in the submitted body, never in LiveView props or a persistent form.
    form.remove();
    for (const input of fields) input.value = "";
  }
  return cleanup;
}
