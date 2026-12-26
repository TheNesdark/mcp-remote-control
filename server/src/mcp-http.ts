/**
 * MCP over Streamable HTTP (LAN deployments).
 *
 * Same tools as the stdio face, served at POST/GET/DELETE /mcp through the
 * WebStandard transport (native Request/Response, works in Bun.serve).
 * Every request needs `Authorization: Bearer <MRC_TOKEN>`; otherwise 401.
 * The bearer is the shared server secret, so set a strong MRC_TOKEN and never
 * expose this port beyond the trusted LAN.
 *
 * Exception (public hostname deployments): when a Cloudflare Access
 * validator is configured, a valid Access JWT (Managed OAuth) is accepted
 * instead — as the Bearer token or in the `Cf-Access-Jwt-Assertion` header
 * Access forwards. The Bearer path stays for LAN clients (opencode); the
 * JWT path is what lets internet MCP clients (Gemini Custom Apps) in
 * through the edge without ever seeing the shared secret. See cf-access.ts.
 *
 * One McpServer + transport is created *per session* (the SDK's multi-session
 * pattern): a client POSTs `initialize` without an `Mcp-Session-Id` header and
 * gets a fresh session; later requests carry the header and are routed to
 * that session's transport. A single shared transport would instead lock the
 * endpoint to the first client and answer 400 "Server already initialized"
 * to everyone else, including the first client after a reconnect.
 */
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { WebStandardStreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js";
import { sameSecret } from "@mrc/shared/secret";
import type { AccessJwtValidation, AccessJwtValidator } from "./cf-access.ts";
import type { AuditLog } from "./audit.ts";
import type { Hub } from "./hub.ts";
import { logger } from "./log.ts";
import { createServerInfo } from "./server-info.ts";
import { registerTools } from "./tools/index.ts";

export const MCP_HTTP_PATH = "/mcp";
const SESSION_HEADER = "mcp-session-id";

export interface McpHttpOptions {
  version: string;
  screenshotDir: string;
  /** Newest screenshots to keep on disk (0 = keep everything). */
  screenshotKeep?: number;
  /** Base URL clients use to fetch saved screenshots (empty = relative only). */
  screenshotBaseUrl?: string;
  /** Lifetime in seconds of signed public screenshot URLs (default 1 hour). */
  screenshotUrlTtlSec?: number;
  /** Where agent_fs_share stores exported files. */
  filesDir?: string;
  /** Lifetime in seconds of signed public file URLs (default 1 hour). */
  fileUrlTtlSec?: number;
  /** Base URL clients use to view live streams (empty = relative only). */
  streamBaseUrl?: string;
  audit: AuditLog;
  bearerToken: string;
  /** Optional Cloudflare Access JWT validator (Managed OAuth edge auth). */
  cfAccess?: AccessJwtValidator;
}

interface McpSession {
  mcp: McpServer;
  transport: WebStandardStreamableHTTPServerTransport;
}

export interface McpHttpHandler {
  (req: Request): Promise<Response>;
  /** Close all live sessions (server shutdown). */
  close(): void;
}

export function createMcpHttpHandler(hub: Hub, opts: McpHttpOptions): McpHttpHandler {
  const sessions = new Map<string, McpSession>();

  const handler = (async (req: Request): Promise<Response> => {
    const auth = req.headers.get("authorization") ?? "";
    const bearer = auth.startsWith("Bearer ") ? auth.slice("Bearer ".length) : "";
    let authorized = bearer !== "" && sameSecret(bearer, opts.bearerToken);
    let accessEmail: string | undefined;
    if (!authorized && opts.cfAccess) {
      // Managed-OAuth clients send an opaque token as the bearer; Cloudflare
      // resolves it and forwards the signed Access JWT in this header.
      const jwtHeader = req.headers.get("cf-access-jwt-assertion") ?? "";
      const candidates: Array<{ source: "assertion" | "bearer"; token: string }> = [];
      if (jwtHeader !== "") candidates.push({ source: "assertion", token: jwtHeader });
      if (bearer !== "") candidates.push({ source: "bearer", token: bearer });
      let lastFailure: AccessJwtValidation | undefined;
      for (const candidate of candidates) {
        const result = await opts.cfAccess.validateDetailed(candidate.token);
        if (result.ok) {
          authorized = true;
          accessEmail = result.claims?.email;
          break;
        }
        lastFailure = result;
      }
      if (!authorized && lastFailure) {
        logger.warn("mcp http access jwt rejected", {
          source: jwtHeader !== "" ? "assertion" : "bearer",
          reason: lastFailure.reason,
          kid: lastFailure.claims?.kid,
          iss: lastFailure.claims?.iss,
          aud: lastFailure.claims?.aud,
          exp: lastFailure.claims?.exp,
          sub: lastFailure.claims?.sub,
          email: lastFailure.claims?.email,
        });
      }
    }
    if (!authorized) {
      return Response.json({ error: "unauthorized" }, { status: 401 });
    }

    const sessionId = req.headers.get(SESSION_HEADER);
    if (accessEmail !== undefined && sessionId === null) {
      logger.info("mcp http access jwt accepted", { email: accessEmail });
    }
    if (sessionId !== null) {
      const session = sessions.get(sessionId);
      if (!session) return Response.json({ error: "not found" }, { status: 404 });
      return session.transport.handleRequest(req);
    }

    // No session id: only `initialize` (a POST) may create one.
    if (req.method !== "POST") {
      return Response.json(
        { error: "missing or invalid mcp-session-id header" },
        { status: 400 },
      );
    }

    const mcp = new McpServer(createServerInfo(opts.version));
    registerTools(mcp, hub, {
      screenshotDir: opts.screenshotDir,
      screenshotKeep: opts.screenshotKeep,
      screenshotBaseUrl: opts.screenshotBaseUrl,
      screenshotUrlTtlSec: opts.screenshotUrlTtlSec,
      screenshotSigningKey: opts.bearerToken,
      filesDir: opts.filesDir,
      fileUrlTtlSec: opts.fileUrlTtlSec,
      streamBaseUrl: opts.streamBaseUrl,
      audit: opts.audit,
    });
    const transport = new WebStandardStreamableHTTPServerTransport({
      sessionIdGenerator: () => crypto.randomUUID(),
      onsessioninitialized: (id) => {
        sessions.set(id, { mcp, transport });
      },
      onsessionclosed: (id) => {
        sessions.delete(id);
        void mcp.close();
      },
    });
    transport.onclose = () => {
      if (transport.sessionId) sessions.delete(transport.sessionId);
    };
    await mcp.connect(transport);
    return transport.handleRequest(req);
  }) as McpHttpHandler;

  handler.close = () => {
    for (const session of sessions.values()) void session.mcp.close();
    sessions.clear();
  };
  return handler;
}
