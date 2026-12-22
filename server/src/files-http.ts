/**
 * Delivers exported agent files over the MCP HTTP face so a client (browser,
 * Gemini chat, curl) can download files of any size directly from the hub
 * without pushing base64 bytes through the LLM context:
 *
 *   https://<hub>/files/<storedName>?t=<shareToken>&exp=<unix>&sig=<hmac>
 *
 * Exact mirror of screenshots-http.ts:
 * - Only files directly inside `filesDir` are served (no `/`, `\`, `..`).
 * - Stored filenames embed an unguessable random token segment:
 *     file-<YYYY-MM-DD_HH-MM-SS>-<random20+>-<safeName>
 * - Public download requires matching `t`, non-expired `exp`, and valid
 *   HMAC-SHA256 `sig` (keyed with `MRC_TOKEN`).
 * - Authorized requests (Bearer `MRC_TOKEN`, `?token=`, or valid Cloudflare
 *   Access JWT) can always fetch files directly as well.
 */
import { createHmac, randomBytes } from "node:crypto";
import { extname, join, resolve, sep } from "node:path";
import { sameSecret } from "@mrc/shared/secret";
import type { AccessJwtValidator } from "./cf-access.ts";

export const FILE_HTTP_PREFIX = "/files/";

/** Default lifetime of a signed public file download link (1 hour). */
export const DEFAULT_FILE_URL_TTL_SEC = 3600;

const CONTENT_TYPES: Record<string, string> = {
  ".pdf": "application/pdf",
  ".zip": "application/zip",
  ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  ".xls": "application/vnd.ms-excel",
  ".csv": "text/csv; charset=utf-8",
  ".tsv": "text/tab-separated-values; charset=utf-8",
  ".txt": "text/plain; charset=utf-8",
  ".log": "text/plain; charset=utf-8",
  ".sql": "text/plain; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".xml": "application/xml; charset=utf-8",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  ".mp4": "video/mp4",
};

const PUBLIC_FILE_RE = /^file-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-([A-Za-z0-9_-]{24})-(.+)$/;

function publicTokenOf(name: string): string | null {
  const m = PUBLIC_FILE_RE.exec(name);
  return m?.[1] ?? null;
}

function downloadFileNameOf(storedName: string): string {
  const m = PUBLIC_FILE_RE.exec(storedName);
  return m?.[2] || storedName;
}

function shareSignature(name: string, expiresAtSec: number, signingKey: string): string {
  return createHmac("sha256", signingKey).update(`${name}\n${expiresAtSec}`).digest("base64url");
}

function stamp(nowMs: number): string {
  const d = new Date(nowMs);
  const pad = (n: number) => String(n).padStart(2, "0");
  return (
    `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}` +
    `_${pad(d.getUTCHours())}-${pad(d.getUTCMinutes())}-${pad(d.getUTCSeconds())}`
  );
}

export function sanitizeFileName(raw: string): string {
  const base = raw.split(/[/\\]/).pop() ?? "file";
  const cleaned = base.replace(/[^A-Za-z0-9._-]+/g, "_").replace(/^\.+/, "").slice(0, 120);
  return cleaned || "file";
}

export function makeStoredFileName(originalName: string, nowMs = Date.now()): {
  storedName: string;
  shareToken: string;
  safeName: string;
} {
  const shareToken = randomBytes(18).toString("base64url");
  const safeName = sanitizeFileName(originalName);
  const storedName = `file-${stamp(nowMs)}-${shareToken}-${safeName}`;
  return { storedName, shareToken, safeName };
}

export interface FileShareUrlOptions {
  baseUrl: string;
  storedName: string;
  shareToken: string;
  signingKey: string;
  ttlSec: number;
  nowMs?: number;
}

export function createFileShareUrl(opts: FileShareUrlOptions): { url: string; expiresAt: string } {
  const nowMs = opts.nowMs ?? Date.now();
  const ttlSec = Math.max(1, Math.floor(opts.ttlSec));
  const expiresAtSec = Math.floor(nowMs / 1000) + ttlSec;
  const sig = shareSignature(opts.storedName, expiresAtSec, opts.signingKey);
  const base = opts.baseUrl.replace(/\/+$/, "");
  const url =
    `${base}${FILE_HTTP_PREFIX}${encodeURIComponent(opts.storedName)}` +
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
  if (fileToken === null || !signingKey) return "invalid";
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

export async function handleFileRequest(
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
    name = decodeURIComponent(url.pathname.slice(FILE_HTTP_PREFIX.length));
  } catch {
    return new Response("bad request", { status: 400 });
  }
  if (!name || name.includes("/") || name.includes("\\") || name.includes("..")) {
    return new Response("bad request", { status: 400 });
  }

  const share = publicShareStatus(url, name, publicTokenOf(name), token, nowMs);
  if (share !== "ok" && !(await authorized(req, url, token, cfAccess))) {
    if (share === "expired") return Response.json({ error: "file link expired" }, { status: 403 });
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }

  const root = resolve(dir);
  const full = resolve(join(root, name));
  if (!full.startsWith(root + sep)) {
    return new Response("bad request", { status: 400 });
  }

  const file = Bun.file(full);
  if (!(await file.exists())) return new Response("not found", { status: 404 });

  const downloadName = downloadFileNameOf(name);
  const contentType = CONTENT_TYPES[extname(downloadName).toLowerCase()] ?? "application/octet-stream";
  return new Response(req.method === "HEAD" ? null : file, {
    headers: {
      "content-type": contentType,
      "content-length": String(file.size),
      "content-disposition": `attachment; filename="${downloadName}"`,
      "cache-control": "no-store",
    },
  });
}
