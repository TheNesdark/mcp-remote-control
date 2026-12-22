import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createFileShareUrl, handleFileRequest, makeStoredFileName } from "../server/src/files-http.ts";

describe("files-http", () => {
  let dir = "";
  const secret = "test-secret-token-12345";
  const nowMs = 1_700_000_000_000;
  let storedName = "";
  let shareToken = "";

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), "mrc-files-test-"));
    const made = makeStoredFileName("/opt/data/genoma-pdf/HC_1889970_2026-12-07_CONTROL.pdf", nowMs);
    storedName = made.storedName;
    shareToken = made.shareToken;
    await writeFile(join(dir, storedName), "PDF-BYTES");
  });

  afterAll(async () => {
    if (dir) await rm(dir, { recursive: true, force: true });
  });

  test("serves file with valid signed URL and original filename", async () => {
    const { url } = createFileShareUrl({
      baseUrl: "https://mcp.example.com",
      storedName,
      shareToken,
      signingKey: secret,
      ttlSec: 3600,
      nowMs,
    });
    const res = await handleFileRequest(new Request(url), dir, secret, undefined, nowMs + 10_000);
    expect(res.status).toBe(200);
    expect(res.headers.get("content-type")).toBe("application/pdf");
    expect(res.headers.get("content-disposition")).toContain("HC_1889970_2026-12-07_CONTROL.pdf");
    expect(await res.text()).toBe("PDF-BYTES");
  });

  test("rejects expired signed URL with 403", async () => {
    const { url } = createFileShareUrl({
      baseUrl: "https://mcp.example.com",
      storedName,
      shareToken,
      signingKey: secret,
      ttlSec: 60,
      nowMs,
    });
    const res = await handleFileRequest(new Request(url), dir, secret, undefined, nowMs + 61_000);
    expect(res.status).toBe(403);
  });

  test("rejects tampered signature with 401", async () => {
    const { url } = createFileShareUrl({
      baseUrl: "https://mcp.example.com",
      storedName,
      shareToken,
      signingKey: secret,
      ttlSec: 3600,
      nowMs,
    });
    const bad = url.replace(/sig=[^&]+/, "sig=tampered");
    const res = await handleFileRequest(new Request(bad), dir, secret, undefined, nowMs);
    expect(res.status).toBe(401);
  });

  test("rejects path traversal with 400", async () => {
    const req = new Request(`https://mcp.example.com/files/..%2Fsecret.txt?token=${secret}`);
    const res = await handleFileRequest(req, dir, secret, undefined, nowMs);
    expect(res.status).toBe(400);
  });
});
