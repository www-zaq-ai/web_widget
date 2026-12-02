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
