#!/usr/bin/env node

import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const [url, ...markers] = process.argv.slice(2);
if (!url || markers.length === 0) {
  console.error("usage: browser-dom-smoke.mjs <url> <required-marker> [...]");
  process.exit(2);
}

const browserCandidates = [
  "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
  "C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe",
  "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
];
const browser = browserCandidates.find((candidate) => existsSync(candidate));
if (!browser) {
  console.error("No supported Chromium browser found");
  process.exit(2);
}

const profile = mkdtempSync(join(tmpdir(), "mochenke-browser-smoke-"));
const child = spawn(
  browser,
  [
    "--headless=new",
    "--disable-gpu",
    "--disable-background-networking",
    "--no-first-run",
    "--no-default-browser-check",
    "--remote-debugging-port=0",
    `--user-data-dir=${profile}`,
    "--lang=zh-CN",
    "about:blank",
  ],
  { stdio: "ignore", windowsHide: true },
);

const delay = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

async function waitForFile(path, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path)) {
      const value = readFileSync(path, "utf8").trim();
      if (value) return value;
    }
    await delay(200);
  }
  throw new Error(`Timed out waiting for ${path}`);
}

async function waitForPage(port, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(`http://127.0.0.1:${port}/json/list`);
      const targets = await response.json();
      const page = targets.find((target) => target.type === "page" && target.webSocketDebuggerUrl);
      if (page) return page;
    } catch {}
    await delay(200);
  }
  throw new Error("Timed out waiting for Chromium page target");
}

class CdpClient {
  constructor(websocketUrl) {
    this.socket = new WebSocket(websocketUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.events = [];
  }

  async connect() {
    await new Promise((resolve, reject) => {
      this.socket.addEventListener("open", resolve, { once: true });
      this.socket.addEventListener("error", reject, { once: true });
    });
    this.socket.addEventListener("message", (event) => {
      const message = JSON.parse(String(event.data));
      if (!message.id) {
        if (
          message.method === "Runtime.exceptionThrown" ||
          message.method === "Log.entryAdded" ||
          message.method === "Network.loadingFailed" ||
          (message.method === "Network.responseReceived" && message.params?.response?.status >= 400)
        ) {
          this.events.push(message);
        }
        return;
      }
      const pending = this.pending.get(message.id);
      if (!pending) return;
      this.pending.delete(message.id);
      if (message.error) pending.reject(new Error(message.error.message));
      else pending.resolve(message.result);
    });
  }

  request(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.socket.send(JSON.stringify({ id, method, params }));
    });
  }

  close() {
    this.socket.close();
  }
}

let client;
try {
  const devtoolsPortFile = join(profile, "DevToolsActivePort");
  const port = (await waitForFile(devtoolsPortFile, 20_000)).split(/\r?\n/)[0];
  const page = await waitForPage(port, 20_000);
  client = new CdpClient(page.webSocketDebuggerUrl);
  await client.connect();
  await client.request("Runtime.enable");
  await client.request("Log.enable");
  await client.request("Network.enable");
  await client.request("Page.enable");
  await client.request("Page.navigate", { url });

  const deadline = Date.now() + 70_000;
  let snapshot = { title: "", url: "", text: "" };
  while (Date.now() < deadline) {
    const result = await client.request("Runtime.evaluate", {
      expression: `JSON.stringify({
        title: document.title,
        url: location.href,
        text: (document.body && document.body.innerText) || "",
        readyState: document.readyState,
        bodyHtmlLength: document.body ? document.body.innerHTML.length : 0,
        resources: performance.getEntriesByType("resource")
          .filter((entry) => entry.name.includes("/assets/"))
          .map((entry) => ({ name: entry.name, duration: Math.round(entry.duration), size: entry.transferSize }))
          .slice(-30)
      })`,
      returnByValue: true,
    });
    snapshot = JSON.parse(result.result.value || "{}");
    if (markers.every((marker) => snapshot.text.includes(marker))) break;
    await delay(250);
  }

  const missing = markers.filter((marker) => !snapshot.text.includes(marker));
  if (missing.length > 0) {
    console.error(
      JSON.stringify({
        status: "failed",
        missing,
        title: snapshot.title,
        url: snapshot.url,
        text: snapshot.text.slice(0, 1000),
        readyState: snapshot.readyState,
        bodyHtmlLength: snapshot.bodyHtmlLength,
        resources: snapshot.resources,
        diagnostics: client.events.slice(-20),
      }),
    );
    process.exitCode = 1;
  } else {
    console.log(
      JSON.stringify({
        status: "passed",
        title: snapshot.title,
        url: snapshot.url,
        markers,
      }),
    );
  }
} catch (error) {
  console.error(String(error));
  process.exitCode = 1;
} finally {
  try {
    client?.close();
  } catch {}
  if (child.pid) {
    spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], {
      stdio: "ignore",
      windowsHide: true,
    });
  }
  try {
    rmSync(profile, { recursive: true, force: true });
  } catch {}
}
