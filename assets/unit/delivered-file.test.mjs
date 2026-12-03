import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { transformWithEsbuild } from "vite";

const source = await readFile(new URL("../js/delivered-file.ts", import.meta.url), "utf8");
const { code } = await transformWithEsbuild(source, "delivered-file.ts");
const { downloadDeliveredFile } = await import(`data:text/javascript;base64,${Buffer.from(code).toString("base64")}`);
const request = { pageId: "page", conversationId: "conversation", currentToken: () => "current-proof", attachment: { name: "Source", message_id: "message/id", attachment_index: 0, downloadable: true } };

function browser() {
  const elements = [];
  const submitted = [];
  const document = { body: { append: (...nodes) => elements.push(...nodes) }, createElement: tag => ({ tag, children: [], contentDocument: { URL: "about:blank" }, append(node) { this.children.push(node); }, setAttribute() {}, remove() { this.removed = true; }, submit() { submitted.push({ action: this.action, target: this.target, method: this.method, fields: Object.fromEntries(this.children.map(node => [node.name, node.value])) }); } }) };
  return { document, elements, submitted, location: { origin: "https://widget.example", pathname: "/channels/widget/12" } };
}

test("native save POST uses the scoped iframe origin, current credentials and CSRF only in body", async () => {
  const env = browser();
  let token = "stale-proof";
  const cleanup = await downloadDeliveredFile({ ...request, currentToken: () => token }, { ...env, csrf: async () => { token = "renewed-proof"; return "csrf"; }, onUnavailable: () => assert.fail("unexpected denial") });
  try {
    const [posted] = env.submitted;
    assert.equal(posted.action, "https://widget.example/channels/widget/12/files/conversation/message%2Fid/0");
    assert.equal(posted.method, "post");
    assert.deepEqual(posted.fields, { token: "renewed-proof", page_id: "page", _csrf_token: "csrf" });
    assert.equal(env.elements[0].name, posted.target);
    assert.equal(env.elements[1].removed, true);
    assert.ok(env.elements[1].children.every(input => input.value === ""));
    assert.ok(!posted.action.includes("proof"));
  } finally { cleanup(); }
});

test("disposal removes retained cleanup handles and credential field values", async () => {
  const env = browser();
  const pending = new Set();
  const cleanup = await downloadDeliveredFile(request, { ...env, csrf: async () => "csrf", onUnavailable() {}, onDispose: cleanup => pending.delete(cleanup) });
  pending.add(cleanup);
  assert.equal(pending.size, 1);
  cleanup();
  assert.equal(pending.size, 0);
  assert.ok(env.elements[1].children.every(input => input.value === ""));
});

test("an inaccessible error target also surfaces failure instead of disappearing silently", async () => {
  const env = browser();
  let denied = 0;
  await downloadDeliveredFile(request, { ...env, csrf: async () => "csrf", onUnavailable: () => denied++ });
  const frame = env.elements[0];
  frame.contentDocument = null;
  frame.onload();
  assert.equal(denied, 1);
  assert.equal(frame.removed, true);
});

test("denied HTML stays in the private target and surfaces safe feedback without replacing chat", async () => {
  const env = browser();
  let denied = 0;
  const cleanup = await downloadDeliveredFile(request, { ...env, csrf: async () => "csrf", onUnavailable: () => denied++ });
  const frame = env.elements[0];
  frame.onload();
  assert.equal(denied, 0);
  frame.contentDocument.URL = env.submitted[0].action;
  frame.onload();
  assert.equal(denied, 1);
  assert.equal(frame.removed, true);
  cleanup();
});

test("missing session or invalid attachment references never submit a file request", async () => {
  for (const invalid of [{ pageId: null }, { conversationId: null }, { currentToken: () => null }, { attachment: { ...request.attachment, downloadable: false } }, { attachment: { ...request.attachment, attachment_index: -1 } }]) {
    const env = browser();
    await assert.rejects(downloadDeliveredFile({ ...request, ...invalid }, { ...env, csrf: async () => "csrf", onUnavailable() {} }), /File unavailable/);
    assert.equal(env.submitted.length, 0);
  }
});

test("preview reuses authenticated POST into its caller-owned frame and cancels on close", async () => {
  const { previewDeliveredFile } = await import(`data:text/javascript;base64,${Buffer.from(code).toString("base64")}`);
  const env = browser();
  const frame = env.document.createElement("iframe");
  frame.contentDocument.querySelector = () => null;
  let denied = 0;
  const cleanup = await previewDeliveredFile(request, frame, { ...env, csrf: async () => "csrf", onUnavailable: () => denied++ });
  assert.equal(env.submitted[0].fields.preview, "1");
  assert.equal(env.submitted[0].fields.token, "current-proof");
  assert.equal(env.submitted[0].target, frame.name);
  assert.ok(!env.elements.includes(frame));
  frame.contentDocument.URL = env.submitted[0].action;
  frame.onload();
  assert.equal(denied, 0);
  frame.contentDocument.querySelector = () => ({});
  frame.onload();
  assert.equal(denied, 1);
  assert.notEqual(frame.removed, true);
  cleanup();
  assert.equal(frame.src, "about:blank");
});

test("closing preview while CSRF is pending prevents a stale submission", async () => {
  const { previewDeliveredFile } = await import(`data:text/javascript;base64,${Buffer.from(code).toString("base64")}`);
  const env = browser();
  const frame = env.document.createElement("iframe");
  const controller = new AbortController();
  let release;
  const pending = previewDeliveredFile(request, frame, { ...env, signal: controller.signal, csrf: async () => new Promise(resolve => { release = resolve; }), onUnavailable() {} });
  controller.abort();
  release("csrf");
  await assert.rejects(pending, /File unavailable/);
  assert.equal(env.submitted.length, 0);
});

const { createElement } = await import("react");
const { renderToStaticMarkup } = await import("react-dom/server");
const { AssistantRuntimeProvider, ThreadPrimitive, useExternalStoreRuntime } = await import("@assistant-ui/react");
const widgetSource = await readFile(new URL("../react-components/web-widget.tsx", import.meta.url), "utf8");
async function componentModule(name) {
  let source;
  let filename;
  for (const extension of ["tsx", "ts"]) {
    filename = `${name}.${extension}`;
    try { source = await readFile(new URL(`../react-components/assistant-ui/${filename}`, import.meta.url), "utf8"); break; } catch (error) { if (error.code !== "ENOENT") throw error; }
  }
  if (!source) throw new Error(`Missing component ${name}`);
  const result = await transformWithEsbuild(source, filename, { jsx: "automatic" });
  let code = result.code;
  for (const [, specifier] of [...code.matchAll(/from "([^"]+)"/g)]) {
    const resolved = specifier.startsWith("./") ? await componentModule(specifier.slice(2)) : import.meta.resolve(specifier);
    code = code.replaceAll(JSON.stringify(specifier), JSON.stringify(resolved));
  }
  return "data:text/javascript;base64," + Buffer.from(code).toString("base64");
}
const attachmentModule = await componentModule("message-attachment");
const buttonModule = await componentModule("button");
const moduleUrl = code => "data:text/javascript;base64," + Buffer.from(["react/jsx-runtime", "react", "@assistant-ui/react", "lucide-react"].reduce((code, name) => code.replaceAll(JSON.stringify(name), JSON.stringify(import.meta.resolve(name))), code)).toString("base64");
const presentation = widgetSource.slice(widgetSource.indexOf("function DeliveredAttachments("), widgetSource.indexOf("function MessageDate("));
const icon = widgetSource.slice(widgetSource.indexOf("function ActivityIcon("));
const harnessSource = [
  'import { createContext, useContext, useEffect, useId, useLayoutEffect, useRef, useState } from "react";',
  'import { useAuiState } from "@assistant-ui/react";',
  'import { DownloadIcon, Loader2Icon } from "lucide-react";',
  `import { MessageAttachments } from ${JSON.stringify(attachmentModule)};`,
  `import { Button } from ${JSON.stringify(buttonModule)};`,
  'const FileSession = createContext({});',
  'const useI18n = () => ({ locale: "en", strings: new Proxy({}, { get: (_, key) => key }) });',
  presentation, icon, 'export { DeliveredAttachments };',
].join("\n");
const { code: presentationCode } = await transformWithEsbuild(harnessSource, "attachment-presentation.tsx", { jsx: "automatic" });
const { DeliveredAttachments } = await import(moduleUrl(presentationCode));

function AttachmentHarness({ attachments }) {
  const runtime = useExternalStoreRuntime({
    messages: [{ id: "answer", role: "assistant", content: "Files", attachments }],
    isRunning: false,
    convertMessage: message => ({
      id: message.id, role: "assistant", content: [{ type: "text", text: message.content }],
      metadata: { custom: { attachments: message.attachments } },
      status: { type: "complete", reason: "stop" },
    }),
    onNew: async () => {},
  });
  return createElement(AssistantRuntimeProvider, { runtime },
    createElement(ThreadPrimitive.Messages, { components: { AssistantMessage: DeliveredAttachments, UserMessage: () => null } }));
}

test("assistant-ui displays up to three inline files and offers More for the remaining files", () => {
  for (const count of [0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 12, 13, 15, 24, 128]) {
    const attachments = Array.from({ length: count }, (_, index) => ({
      name: index + "-" + "long".repeat(20) + ".pdf", mime_type: "application/pdf", size: 12,
      message_id: "answer", attachment_index: index, downloadable: true,
    }));
    const html = renderToStaticMarkup(createElement(AttachmentHarness, { attachments }));
    assert.equal((html.match(/data-slot="message-attachments"/g) || []).length, Math.min(count, 3));
    assert.equal((html.match(/<button /g) || []).length, 2 * Math.min(count, 3) + (count > 3 ? 1 : 0));
    let previous = -1;
    for (const file of attachments.slice(0, 3)) {
      const at = html.indexOf('title="' + file.name + '"');
      assert.ok(at > previous);
      previous = at;
      assert.ok(html.includes('aria-label="Preview ' + file.name + '"'));
      assert.ok(html.includes('aria-label="Download ' + file.name + '"'));
    }
    if (count > 3) {
      assert.ok(html.includes('aria-label="More files (' + (count - 3) + ')"'));
      assert.doesNotMatch(html, /aria-haspopup|role="dialog"|attachment-drawer/);
      assert.ok(html.includes(">+" + (count - 3) + "</button>"));
      assert.match(html, /aria-expanded="false"/);
    } else assert.doesNotMatch(html, /aria-haspopup|More files/);
  }
});

test("assistant-ui supplies image, document and generic file presentation without file URLs", () => {
  for (const [mime_type, icon] of [["application/pdf", "file-text"], ["text/plain", "file-text"], ["application/vnd.google-apps.document", "file"], ["image/png", "image"], ["application/json", "braces"], ["audio/mpeg", "music"], ["video/mp4", "video"], ["application/octet-stream", "file"]]) {
    const html = renderToStaticMarkup(createElement(AttachmentHarness, { attachments: [{
      name: "Delivered file", mime_type, size: 1024,
      message_id: "answer", attachment_index: 7, downloadable: true,
    }] }));
    assert.match(html, new RegExp("lucide-" + icon + '(?: |")'));
    assert.ok(html.includes("1,024 byte"));
    assert.doesNotMatch(html, /href=|data:|blob:|\/files\//);
  }
});

test("unavailable attachments retain metadata as noninteractive assistant-ui items", () => {
  for (const size of [null, 0]) {
    const html = renderToStaticMarkup(createElement(AttachmentHarness, { attachments: [{
      name: "Missing.pdf", mime_type: "application/pdf", size,
      message_id: "answer", attachment_index: 0, downloadable: false,
    }] }));
    assert.match(html, /data-slot="message-attachments"/);
    assert.ok(html.includes("Missing.pdf"));
    assert.ok(html.includes("File unavailable"));
    assert.doesNotMatch(html, /<button|aria-label="Download /);
    assert.ok(html.includes(size === null ? "application/pdf" : "0 byte"));
  }
});
