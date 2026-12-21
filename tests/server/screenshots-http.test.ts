import { expect, test } from "bun:test";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loadConfig, screenshotBaseUrl, streamBaseUrl } from "../../server/src/config.ts";
import {
  createScreenshotShareUrl,
  handleScreenshotRequest,
  SCREENSHOT_HTTP_PREFIX,
} from "../../server/src/screenshots-http.ts";

const TOKEN = "test-token-123";
const IMAGE = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3]);

async function setup(): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "mrc-shots-"));
  await Bun.write(join(dir, "agent-PC.png"), IMAGE);
  return dir;
}

const url = (path: string) => `http://192.168.1.192:8788${path}`;

test("serves a stored screenshot with the bearer token", async () => {
  const dir = await setup();
  const res = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png`), {
    headers: { authorization: `Bearer ${TOKEN}` },
  }), dir, TOKEN);
  expect(res.status).toBe(200);
  expect(res.headers.get("content-type")).toBe("image/png");
  expect(res.headers.get("content-disposition")).toContain("agent-PC.png");
  expect(new Uint8Array(await res.arrayBuffer())).toEqual(IMAGE);
});

test("serves with ?token= as an alternative to the header", async () => {
  const dir = await setup();
  const res = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png?token=${TOKEN}`)), dir, TOKEN);
  expect(res.status).toBe(200);
});

test("answer HEAD without a body but with content-length", async () => {
  const dir = await setup();
  const res = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png`), {
    method: "HEAD",
    headers: { authorization: `Bearer ${TOKEN}` },
  }), dir, TOKEN);
  expect(res.status).toBe(200);
  expect(res.headers.get("content-length")).toBe(String(IMAGE.length));
  expect((await res.arrayBuffer()).byteLength).toBe(0);
});

test("rejects a missing or wrong token", async () => {
  const dir = await setup();
  const anon = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png`)), dir, TOKEN);
  expect(anon.status).toBe(401);
  const wrong = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png?token=nope`)), dir, TOKEN);
  expect(wrong.status).toBe(401);
});

const SHOT_TOKEN = "A".repeat(24);
const SHOT_NAME = `shot-2026-12-21_00-00-00-${SHOT_TOKEN}.png`;
const SHARE_NOW = Date.UTC(2026, 11, 21, 12, 0, 0);

async function setupShared(): Promise<{ dir: string; shareUrl: string; expiresAt: string }> {
  const dir = mkdtempSync(join(tmpdir(), "mrc-shots-share-"));
  await Bun.write(join(dir, SHOT_NAME), IMAGE);
  const { url: shareUrl, expiresAt } = createScreenshotShareUrl({
    baseUrl: "http://192.168.1.192:8788",
    fileName: SHOT_NAME,
    shareToken: SHOT_TOKEN,
    signingKey: TOKEN,
    ttlSec: 60,
    nowMs: SHARE_NOW,
  });
  return { dir, shareUrl, expiresAt };
}

test("serves a signed public screenshot link until it expires", async () => {
  const { dir, shareUrl, expiresAt } = await setupShared();
  expect(expiresAt).toBe(new Date(SHARE_NOW + 60_000).toISOString());
  expect(shareUrl).toContain("?t=");
  expect(shareUrl).toContain("&exp=");
  expect(shareUrl).toContain("&sig=");

  const res = await handleScreenshotRequest(new Request(shareUrl), dir, TOKEN, undefined, SHARE_NOW + 59_000);
  expect(res.status).toBe(200);
  expect(new Uint8Array(await res.arrayBuffer())).toEqual(IMAGE);
});

test("rejects an expired public screenshot link with 403 unless authenticated", async () => {
  const { dir, shareUrl } = await setupShared();
  const afterExpiry = SHARE_NOW + 60_000;
  const expired = await handleScreenshotRequest(new Request(shareUrl), dir, TOKEN, undefined, afterExpiry);
  expect(expired.status).toBe(403);
  expect(await expired.json()).toEqual({ error: "screenshot link expired" });

  const authed = await handleScreenshotRequest(
    new Request(shareUrl, { headers: { authorization: `Bearer ${TOKEN}` } }),
    dir,
    TOKEN,
    undefined,
    afterExpiry,
  );
  expect(authed.status).toBe(200);
});

test("rejects tampered, mismatched or legacy public screenshot links", async () => {
  const { dir, shareUrl } = await setupShared();
  const tamperedExp = new URL(shareUrl);
  tamperedExp.searchParams.set("exp", String(Number(tamperedExp.searchParams.get("exp")) + 3600));
  expect((await handleScreenshotRequest(new Request(tamperedExp.toString()), dir, TOKEN, undefined, SHARE_NOW)).status).toBe(401);

  const tamperedSig = new URL(shareUrl);
  tamperedSig.searchParams.set("sig", "x".repeat(43));
  expect((await handleScreenshotRequest(new Request(tamperedSig.toString()), dir, TOKEN, undefined, SHARE_NOW)).status).toBe(401);

  const wrongShareToken = new URL(shareUrl);
  wrongShareToken.searchParams.set("t", "B".repeat(24));
  expect((await handleScreenshotRequest(new Request(wrongShareToken.toString()), dir, TOKEN, undefined, SHARE_NOW)).status).toBe(401);

  const legacy = `${url(`${SCREENSHOT_HTTP_PREFIX}${SHOT_NAME}`)}?t=${SHOT_TOKEN}`;
  expect((await handleScreenshotRequest(new Request(legacy), dir, TOKEN, undefined, SHARE_NOW)).status).toBe(401);
});

test("rejects path traversal and encoded separators", async () => {  const dir = await setup();
  for (const name of ["%2e%2e%2fsecret.png", "sub%2fshot.png", "..%5Csecret.png"]) {
    const res = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}${name}`), {
      headers: { authorization: `Bearer ${TOKEN}` },
    }), dir, TOKEN);
    expect(res.status).toBe(400);
  }
});

test("returns 404 for an unknown file and 405 for other methods", async () => {
  const dir = await setup();
  const missing = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}nope.png`), {
    headers: { authorization: `Bearer ${TOKEN}` },
  }), dir, TOKEN);
  expect(missing.status).toBe(404);

  const post = await handleScreenshotRequest(new Request(url(`${SCREENSHOT_HTTP_PREFIX}agent-PC.png`), {
    method: "POST",
    headers: { authorization: `Bearer ${TOKEN}` },
  }), dir, TOKEN);
  expect(post.status).toBe(405);
});

test("screenshotBaseUrl prefers MRC_PUBLIC_URL and drops the trailing slash", () => {
  const config = loadConfig({ MRC_PUBLIC_URL: "http://192.168.1.192:8788/", MRC_HOST: "0.0.0.0" } as NodeJS.ProcessEnv);
  expect(config.publicUrl).toBe("http://192.168.1.192:8788");
  expect(screenshotBaseUrl(config)).toBe("http://192.168.1.192:8788");
});

test("screenshotBaseUrl derives from a concrete bind host + MCP port", () => {
  const config = loadConfig({ MRC_HOST: "192.168.1.192", MRC_MCP_HTTP_PORT: "8788" } as NodeJS.ProcessEnv);
  expect(screenshotBaseUrl(config)).toBe("http://192.168.1.192:8788");
});

test("screenshotBaseUrl is empty when the bind address is a wildcard", () => {
  const config = loadConfig({ MRC_HOST: "0.0.0.0", MRC_MCP_HTTP_PORT: "8788" } as NodeJS.ProcessEnv);
  expect(screenshotBaseUrl(config)).toBe("");
});

test("streamBaseUrl rewrites an explicit public port to the main hub port", () => {
  const config = loadConfig({ MRC_PUBLIC_URL: "http://192.168.1.192:8788/", MRC_HOST: "0.0.0.0" } as NodeJS.ProcessEnv);
  expect(streamBaseUrl(config)).toBe("http://192.168.1.192:8787");
});

test("streamBaseUrl derives from a concrete bind host + main port", () => {
  const config = loadConfig({ MRC_HOST: "192.168.1.192", MRC_MCP_HTTP_PORT: "8788" } as NodeJS.ProcessEnv);
  expect(streamBaseUrl(config)).toBe("http://192.168.1.192:8787");
});

test("streamBaseUrl keeps a port-less public URL (proxy on 80/443) verbatim", () => {
  const config = loadConfig({ MRC_PUBLIC_URL: "https://hub.example.com" } as NodeJS.ProcessEnv);
  expect(streamBaseUrl(config)).toBe("https://hub.example.com");
});

test("streamBaseUrl is empty when the bind address is a wildcard", () => {
  const config = loadConfig({ MRC_HOST: "0.0.0.0", MRC_MCP_HTTP_PORT: "8788" } as NodeJS.ProcessEnv);
  expect(streamBaseUrl(config)).toBe("");
});
