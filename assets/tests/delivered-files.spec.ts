import { expect, test, type Page } from "@playwright/test";
import { readFile } from "node:fs/promises";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import path from "node:path";
import { build } from "vite";

let javascript: string;
let css: string;
let server: Server;
let origin: string;

test.beforeAll(async () => {
  const components = path.resolve(import.meta.dirname, "../react-components");
  const entry = path.join(components, "__delivered_files_fixture.tsx");
  const source = await readFile(path.join(components, "web-widget.tsx"), "utf8");
  const fixture = `
    import { createRoot } from "react-dom/client";
    import { acceptIdentityToken } from "../js/widget-bootstrap";
    acceptIdentityToken("fixture-token");
    const files = Array.from({ length: 16 }, (_, index) => ({
      name: "report-" + index + ".pdf", mime_type: "application/pdf", size: 1024,
      message_id: "answer", attachment_index: index, downloadable: true,
    }));
    function Fixture() {
      const runtime = useExternalStoreRuntime({
        messages: [{ id: "answer", role: "assistant", content: "Files", attachments: files }],
        isRunning: false, convertMessage: message => convertMessage(message, "Failed"), onNew: async () => {},
      });
      const theme = new URLSearchParams(location.search).get("theme") || "light";
      return <I18n.Provider value={{ locale: "en", strings: new Proxy({}, { get: (_, key) => key }) }}>
        <FileSession.Provider value={{ pageId: "fixture-page", conversationId: "conversation" }}>
          <AssistantRuntimeProvider runtime={runtime}>
            <div className="zaq-widget" data-theme={theme} style={{ padding: 24, colorScheme: theme }}>
              <ThreadPrimitive.Messages components={{ AssistantMessage: DeliveredAttachments, UserMessage: () => null }} />
            </div>
          </AssistantRuntimeProvider>
        </FileSession.Provider>
      </I18n.Provider>;
    }
    createRoot(document.getElementById("root")).render(<Fixture />);
  `;
  const result = await build({
    configFile: false, logLevel: "silent", publicDir: false,
    define: { "process.env.NODE_ENV": JSON.stringify("production") },
    esbuild: { jsx: "automatic" },
    resolve: { dedupe: ["react", "react-dom"] },
    plugins: [{ name: "attachment-fixture", load: id => id === entry ? source + fixture : undefined,
      resolveId: id => id === entry ? entry : undefined }],
    build: { write: false, lib: { entry, name: "AttachmentFixture", cssFileName: "attachment-fixture", formats: ["iife"] } },
  });
  const output = (Array.isArray(result) ? result[0] : result) as { output: { type: string; code?: string }[] };
  javascript = output.output.find(file => file.type === "chunk")!.code!;
  css = (await Promise.all(["app.css", "web-widget.css"].map(name =>
    readFile(path.resolve(import.meta.dirname, "../../priv/static/assets", name), "utf8")))).join("\n");
  server = createServer((request, response) => {
    const index = request.url?.split("/").pop();
    response.writeHead(200, { "content-type": "application/octet-stream",
      "content-disposition": 'attachment; filename="report-' + index + '.pdf"' });
    response.end("Private attachment " + index);
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  origin = "http://127.0.0.1:" + (server.address() as AddressInfo).port;
});

test.afterAll(async () => {
  if (server?.listening) await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
});

async function fixture(page: Page, options: { theme?: string; sessionGate?: Promise<void> } = {}) {
  const requests: { path: string; fields: Record<string, string> }[] = [];
  let sessions = 0;
  const errors: string[] = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.route(origin + "/**", async route => {
    const request = route.request();
    const pathname = new URL(request.url()).pathname;
    if (pathname === "/fixture.js") return route.fulfill({ contentType: "application/javascript", body: javascript });
    if (pathname === "/fixture.css") return route.fulfill({ contentType: "text/css", body: css });
    if (pathname.endsWith("/session")) {
      sessions++;
      await options.sessionGate;
      return route.fulfill({ contentType: "application/json", headers: { "cache-control": "no-store" }, body: JSON.stringify({ csrf_token: "fixture-csrf" }) }).catch(() => {});
    }
    if (pathname.includes("/files/")) {
      const fields = Object.fromEntries(new URLSearchParams(request.postData() || ""));
      requests.push({ path: pathname, fields });
      const index = pathname.split("/").pop();
      // WebKit needs a real HTTP attachment response to emit its native download event.
      if (fields.preview !== "1") return route.continue();
      return route.fulfill({ contentType: "text/plain", body: "Private attachment " + index });
    }
    return route.fulfill({ contentType: "text/html", body: '<!doctype html><link rel="stylesheet" href="/fixture.css"><div id="root"></div><script src="/fixture.js"></script>' });
  });
  await page.goto(origin + "/attachment-fixture?theme=" + (options.theme || "light"));
  await expect(page.locator('[data-slot="message-attachments"]'), errors.join("\n")).toHaveCount(3);
  return { requests, errors, sessions: () => sessions };
}

test("the same-line count expands inline to two rows plus half a third row without a popup", async ({ page }, testInfo) => {
  const state = await fixture(page);
  for (const width of [760, 390]) {
    await page.setViewportSize({ width, height: 800 });
    const inline = page.locator(".zaq-delivered-attachments > .zaq-attachment-grid");
    await expect(inline.getByRole("listitem")).toHaveCount(3);
    const inlineRows = await inline.getByRole("listitem").evaluateAll(items => items.map(item => item.getBoundingClientRect().y));
    expect(new Set(inlineRows).size).toBe(1);
    expect(await inline.evaluate(element => getComputedStyle(element).gridTemplateColumns.split(" ").length)).toBe(3);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    if (width === 760) await page.screenshot({ path: testInfo.outputPath("assistant-ui-files.png") });
    const more = page.getByRole("button", { name: "More files (13)", exact: true });
    await expect(more).toHaveText("+13");
    await expect(more).not.toHaveAttribute("aria-haspopup");
    const rowBounds = (await inline.boundingBox())!;
    const controlBounds = (await more.boundingBox())!;
    expect(controlBounds.x).toBeGreaterThanOrEqual(rowBounds.x + rowBounds.width);
    expect(controlBounds.y).toBeGreaterThanOrEqual(rowBounds.y);
    expect(controlBounds.y + controlBounds.height).toBeLessThanOrEqual(rowBounds.y + rowBounds.height);
    await more.click();
    await expect(more).toHaveAttribute("aria-expanded", "true");
    await expect(page.getByRole("dialog")).toHaveCount(0);
    const grid = page.locator(".zaq-attachment-grid-expanded");
    await expect(grid.getByRole("listitem")).toHaveCount(16);
    const layout = await grid.evaluate(element => {
      const viewport = element.getBoundingClientRect();
      const visible = Array.from(element.children).filter(child => {
        const bounds = child.getBoundingClientRect();
        return bounds.top >= viewport.top - 0.5 && bounds.bottom <= viewport.bottom + 0.5;
      });
      const partial = Array.from(element.children).filter(child => {
        const bounds = child.getBoundingClientRect();
        return bounds.top < viewport.bottom && bounds.bottom > viewport.bottom;
      });
      const thirdRow = element.children[6].getBoundingClientRect();
      return { columns: getComputedStyle(element).gridTemplateColumns.split(" ").length,
        visible: visible.length, partial: partial.length, thirdRowFraction: (viewport.bottom - thirdRow.top) / thirdRow.height,
        scrollable: element.scrollHeight > element.clientHeight, scrollTop: element.scrollTop };
    });
    expect(layout).toMatchObject({ columns: 3, visible: 6, partial: 3, scrollable: true, scrollTop: 0 });
    expect(layout.thirdRowFraction).toBeCloseTo(0.5, 2);
    await page.screenshot({ path: testInfo.outputPath(width === 760 ? "assistant-ui-expanded.png" : "assistant-ui-expanded-mobile.png") });
    await grid.evaluate(element => { element.scrollTop = element.scrollHeight; });
    await expect(grid.getByRole("button", { name: /^report-15\.pdf/ })).toBeInViewport();
    await more.click();
    await expect(more).toHaveAttribute("aria-expanded", "false");
    await expect(inline.getByRole("listitem")).toHaveCount(3);
    expect(await inline.evaluate(element => element.scrollTop)).toBe(0);
  }
  expect(state.requests).toEqual([]);
  expect(state.errors).toEqual([]);
});

test("assistant-ui preview loads authenticated content after its portal mounts and restores focus", async ({ page }, testInfo) => {
  const state = await fixture(page);
  await page.getByRole("button", { name: "More files (13)", exact: true }).click();
  for (const index of [7, 2]) {
    const trigger = page.getByRole("button", { name: new RegExp("^report-" + index + "\\.pdf") });
    await trigger.click();
    const dialog = page.getByRole("dialog", { name: "Preview report-" + index + ".pdf", exact: true });
    await expect(dialog).toBeVisible();
    await expect(page.frameLocator(".zaq-file-preview-frame").locator("body")).toContainText("Private attachment " + index);
    expect(state.requests.at(-1)).toEqual({
      path: "/attachment-fixture/files/conversation/answer/" + index,
      fields: { token: "fixture-token", page_id: "fixture-page", _csrf_token: "fixture-csrf", preview: "1" },
    });
    await expect(dialog.getByRole("button", { name: "Download report-" + index + ".pdf", exact: true })).toBeEnabled();
    if (index === 7) await page.screenshot({ path: testInfo.outputPath("assistant-ui-preview.png") });
    await dialog.getByRole("button", { name: "Close preview", exact: true }).click();
    await expect(dialog).toHaveCount(0);
    await expect(trigger).toBeFocused();
  }
  expect(state.errors).toEqual([]);
});

test("closing the library preview cancels pending authentication without submitting a stale file", async ({ page }) => {
  let release!: () => void;
  const gate = new Promise<void>(resolve => { release = resolve; });
  const state = await fixture(page, { sessionGate: gate });
  await page.getByRole("button", { name: "More files (13)", exact: true }).click();
  await page.getByRole("button", { name: /^report-0\.pdf/ }).click();
  await expect.poll(state.sessions).toBe(1);
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog", { name: /^Preview / })).toHaveCount(0);
  release();
  await page.getByRole("button", { name: /^report-1\.pdf/ }).click();
  await expect(page.frameLocator(".zaq-file-preview-frame").locator("body")).toContainText("Private attachment 1");
  expect(state.requests.map(request => request.path)).toEqual(["/attachment-fixture/files/conversation/answer/1"]);
  expect(state.errors).toEqual([]);
});

test("the supplied dialog download action saves through the authenticated POST flow", async ({ page }) => {
  const state = await fixture(page);
  await page.getByRole("button", { name: "More files (13)", exact: true }).click();
  await page.getByRole("button", { name: /^report-3\.pdf/ }).click();
  await expect(page.frameLocator(".zaq-file-preview-frame").locator("body")).toContainText("Private attachment 3");
  const dialog = page.getByRole("dialog", { name: "Preview report-3.pdf", exact: true });
  const saved = page.waitForEvent("download");
  await dialog.getByRole("button", { name: "Download report-3.pdf", exact: true }).click();
  const download = await saved;
  expect(download.suggestedFilename()).toBe("report-3.pdf");
  expect(await download.failure()).toBeNull();
  expect(state.requests.at(-1)).toEqual({ path: "/attachment-fixture/files/conversation/answer/3",
    fields: { token: "fixture-token", page_id: "fixture-page", _csrf_token: "fixture-csrf" } });
  await expect(dialog).toBeVisible();
  expect(state.errors).toEqual([]);
});

test("each file card downloads directly without opening preview", async ({ page }) => {
  const state = await fixture(page);
  const card = page.getByRole("listitem").filter({ has: page.getByRole("button", { name: /^report-1\.pdf/ }) });
  const saved = page.waitForEvent("download");
  await card.getByRole("button", { name: "Download report-1.pdf", exact: true }).click();
  const download = await saved;
  expect(download.suggestedFilename()).toBe("report-1.pdf");
  expect(await download.failure()).toBeNull();
  expect(state.requests).toEqual([{ path: "/attachment-fixture/files/conversation/answer/1",
    fields: { token: "fixture-token", page_id: "fixture-page", _csrf_token: "fixture-csrf" } }]);
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(page.locator(".zaq-file-preview-frame")).toHaveCount(0);
  expect(state.errors).toEqual([]);
});

test("the library preview inherits the widget theme and fits a narrow viewport", async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 600 });
  await fixture(page, { theme: "dark" });
  await page.getByRole("button", { name: "More files (13)", exact: true }).click();
  await page.getByRole("button", { name: /^report-0\.pdf/ }).click();
  const dialog = page.getByRole("dialog", { name: "Preview report-0.pdf", exact: true });
  await expect(dialog).toBeVisible();
  expect(await dialog.evaluate(element => getComputedStyle(element).colorScheme)).toBe("dark");
  const bounds = (await dialog.boundingBox())!;
  expect(bounds.x).toBeGreaterThanOrEqual(0);
  expect(bounds.x + bounds.width).toBeLessThanOrEqual(390);
  expect(bounds.y).toBeGreaterThanOrEqual(0);
  expect(bounds.y + bounds.height).toBeLessThanOrEqual(600);
});
