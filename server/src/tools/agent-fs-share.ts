import { join } from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { auditToolCall, type AuditLog } from "../audit.ts";
import { createFileShareUrl, DEFAULT_FILE_URL_TTL_SEC, makeStoredFileName } from "../files-http.ts";
import type { Hub } from "../hub.ts";
import { downloadFile } from "../transfers.ts";
import { toolError, toolJson } from "./util.ts";

export interface AgentFsShareOptions {
  filesDir: string;
  baseUrl: string;
  signingKey: string;
  defaultTtlSec?: number;
  audit: AuditLog;
}

export function registerAgentFsShare(server: McpServer, hub: Hub, opts: AgentFsShareOptions): void {
  const defaultTtlSec = opts.defaultTtlSec ?? DEFAULT_FILE_URL_TTL_SEC;

  server.registerTool(
    "agent_fs_share",
    {
      description:
        "Pull a file of any size (up to 1 GiB, SHA-256 verified) from a remote agent onto the MCP hub and return a temporary HMAC-signed HTTPS downloadUrl for the user/chat.",
      inputSchema: {
        agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
        path: z.string().min(1).describe("Absolute path of the file on the remote agent."),
        ttlSec: z
          .number()
          .int()
          .min(60)
          .max(86400)
          .optional()
          .describe("Link lifetime in seconds (default MRC_FILE_URL_TTL_SEC, typically 3600)."),
        timeoutMs: z.number().int().positive().max(3_600_000).optional(),
      },
    },
    async (args) => {
      const startedAt = Date.now();
      try {
        const { storedName, shareToken, safeName } = makeStoredFileName(args.path);
        const localPath = join(opts.filesDir, storedName);
        const transferred = await downloadFile(hub, args.agent, args.path, localPath, {
          timeoutMs: args.timeoutMs,
        });
        const effectiveTtl = args.ttlSec ?? defaultTtlSec;
        const { url, expiresAt } = createFileShareUrl({
          baseUrl: opts.baseUrl,
          storedName,
          shareToken,
          signingKey: opts.signingKey,
          ttlSec: effectiveTtl,
        });
        auditToolCall(opts.audit, {
          op: "fs.share",
          agent: args.agent,
          params: { path: args.path, storedName, ttlSec: effectiveTtl },
          startedAt,
          ok: true,
          bytes: transferred.bytes,
        });
        return toolJson({
          ok: true,
          agent: args.agent,
          remotePath: args.path,
          fileName: safeName,
          bytes: transferred.bytes,
          sha256: transferred.sha256,
          downloadUrl: url,
          expiresAt,
          ttlSec: effectiveTtl,
        });
      } catch (err) {
        auditToolCall(opts.audit, {
          op: "fs.share",
          agent: args.agent,
          params: { path: args.path },
          startedAt,
          ok: false,
          error: err instanceof Error ? err.message : String(err),
        });
        return toolError(err);
      }
    },
  );
}
