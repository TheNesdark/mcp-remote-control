/**
 * Delivers stored screenshots over the MCP HTTP face so a client on another
 * machine can pull the file onto its own disk:
 *
 *   curl -H "Authorization: Bearer <MRC_TOKEN>" \
 *        http://<server>:8788/screenshots/<file> -o shot.png
 *
 * Auth accepts the bearer header or `?token=` (convenient from a browser /
 * one-off curl). Only files sitting directly inside the screenshot directory
 * are served; separators and `..` are rejected.
 *
 * Files whose name contains an unguessable random token segment
 * (`shot-<stamp>-<random>.<ext>`) are also served without auth so that a
 * public downloadUrl works from Gemini/chat. The link additionally carries
 * an expiry and an HMAC signature (`exp` + `sig`, keyed with MRC_TOKEN), so
 * a leaked URL stops working after `MRC_SCREENSHOT_URL_TTL_SEC` seconds.
 */
import { createHmac } from "node:crypto";
import { extname, join, resolve, sep } from "node:path";
import { sameSecret } from "@mrc/shared/secret";
import type { AccessJwtValidator } from "./cf-access.ts";

export const SCREENSHOT_HTTP_PREFIX = "/screenshots/";

/** Default lifetime of a signed public screenshot link (1 hour). */
export const DEFAULT_SCREENSHOT_URL_TTL_SEC = 3600;

const CONTENT_TYPES: Record<string, string> = {
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".mp4": "video/mp4",
  ".avi": "video/x-msvideo",
};

/** Filenames generated with an embedded random token are unguessable URLs. */
const PUBLIC_SHOT_RE = /^shot-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-([A-Za-z0-9_-]{20,})\.[a-z0-9]+$/;

function publicTokenOf(name: string): string | null {
  const m = PUBLIC_SHOT_RE.exec(name);
  return m?.[1] ?? null;
}

function shareSignature(name: string, expiresAtSec: number, signingKey: string): string {
  return createHmac("sha256", signingKey).update(`${name}\n${expiresAtSec}`).digest("base64url");
}

export interface ScreenshotShareUrlOptions {
  /** Base URL of the MCP HTTP face (no trailing slash), e.g. https://mcp.example. */
  baseUrl: string;
  /** basename(localPath), e.g. shot-2026-12-21_00-00-00-<token>.png. */
  fileName: string;
  /** Random token embedded in the file name. */
  shareToken: string;
  /** HMAC key; the server uses MRC_TOKEN so rotating it revokes old links. */
  signingKey: string;
  /** Link lifetime in seconds. */
  ttlSec: number;
  /** Injectable clock for tests. */
  nowMs?: number;
}

/**
 * Build a public, expiring screenshot URL: `?t=<shareToken>&exp=<unix>&sig=<hmac>`.
 * The handler verifies all three before serving without auth.
 */
export function createScreenshotShareUrl(opts: ScreenshotShareUrlOptions): { url: string; expiresAt: string } {
  const nowMs = opts.nowMs ?? Date.now();
  const ttlSec = Math.max(1, Math.floor(opts.ttlSec));
  const expiresAtSec = Math.floor(nowMs / 1000) + ttlSec;
  const sig = shareSignature(opts.fileName, expiresAtSec, opts.signingKey);
  const url =
    `${opts.baseUrl}${SCREENSHOT_HTTP_PREFIX}${encodeURIComponent(opts.fileName)}` +
    `?t=${encodeURIComponent(opts.shareToken)}&exp=${expiresAtSec}&sig=${encodeURIComponent(sig)}`;
  return { url, expiresAt: new Date(expiresAtSec * 1000).toISOString() };
}

function publicShareStatus(
  url: URL,
  name: string,
  fileToken: string | null,
  signingKey: string,
  nowMs: number,
): "ok" | "expired" | "invalid" {
  if (fileToken === null) return "invalid";
  const t = url.searchParams.get("t");
  if (t === null || !sameSecret(t, fileToken)) return "invalid";
  const expRaw = url.searchParams.get("exp");
  const sig = url.searchParams.get("sig");
  if (expRaw === null || sig === null || !/^\d+$/.test(expRaw)) return "invalid";
  const expiresAtSec = Number(expRaw);
  if (!Number.isSafeInteger(expiresAtSec)) return "invalid";
  if (!sameSecret(sig, shareSignature(name, expiresAtSec, signingKey))) return "invalid";
  return expiresAtSec * 1000 <= nowMs ? "expired" : "ok";
}

async function authorized(req: Request, url: URL, token: string, cfAccess?: AccessJwtValidator): Promise<boolean> {
  const header = req.headers.get("authorization") ?? "";
  const bearer = header.startsWith("Bearer ") ? header.slice("Bearer ".length) : "";
  if (bearer !== "" && sameSecret(bearer, token)) return true;
  const query = url.searchParams.get("token");
  if (query !== null && sameSecret(query, token)) return true;
  if (cfAccess) {
    const jwtHeader = req.headers.get("cf-access-jwt-assertion") ?? "";
    if (jwtHeader !== "" && (await cfAccess.validate(jwtHeader))) return true;
    if (bearer !== "" && (await cfAccess.validate(bearer))) return true;
  }
  return false;
}

export async function handleScreenshotRequest(
  req: Request,
  dir: string,
  token: string,
  cfAccess?: AccessJwtValidator,
  nowMs = Date.now(),
): Promise<Response> {
  if (req.method !== "GET" && req.method !== "HEAD") {
    return new Response("method not allowed", { status: 405, headers: { allow: "GET, HEAD" } });
  }
  const url = new URL(req.url);

  let name: string;
  try {
    name = decodeURIComponent(url.pathname.slice(SCREENSHOT_HTTP_PREFIX.length));
  } catch {
    return new Response("bad request", { status: 400 });
  }
  if (!name || name.includes("/") || name.includes("\\") || name.includes("..")) {
    return new Response("bad request", { status: 400 });
  }

  // Public-share screenshots: the filename carries an unguessable random
  // token and the URL must also carry a matching `exp` + HMAC `sig` (both
  // emitted in downloadUrl). The link stops working once it expires; files
  // can still be fetched with MRC_TOKEN or a valid Access JWT.
  const share = publicShareStatus(url, name, publicTokenOf(name), token, nowMs);
  if (share !== "ok" && !(await authorized(req, url, token, cfAccess))) {
    if (share === "expired") return Response.json({ error: "screenshot link expired" }, { status: 403 });
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }

  const root = resolve(dir);
  const full = resolve(join(root, name));
  if (!full.startsWith(root + sep)) {
    return new Response("bad request", { status: 400 });
  }

  const file = Bun.file(full);
  if (!(await file.exists())) return new Response("not found", { status: 404 });

  const contentType = CONTENT_TYPES[extname(name).toLowerCase()] ?? "application/octet-stream";
  return new Response(req.method === "HEAD" ? null : file, {
    headers: {
      "content-type": contentType,
      "content-length": String(file.size),
      "content-disposition": `attachment; filename="${name}"`,
      "cache-control": "no-store",
    },
  });
}
