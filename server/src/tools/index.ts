import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerAgentSessions, registerAgentSoftware, registerAgentTime } from "./agent-diagnostics.ts";
import { registerAgentEventLog } from "./agent-eventlog.ts";
import { registerAgentExec } from "./agent-exec.ts";
import { registerAgentFs } from "./agent-fs.ts";
import { registerAgentFsShare } from "./agent-fs-share.ts";
import { registerAgentInfo } from "./agent-info.ts";
import { registerAgentDiagnose } from "./agent-diagnose.ts";
import { registerAgentSettings } from "./agent-settings.ts";
import { registerAgentJobs } from "./agent-jobs.ts";
import { registerAgentMessage } from "./agent-message.ts";
import { registerAgentNet } from "./agent-net.ts";
import { registerAgentPower } from "./agent-power.ts";
import { registerAgentDevices } from "./agent-devices.ts";
import { registerAgentHealth } from "./agent-health.ts";
import { registerAgentPrinters } from "./agent-printers.ts";
import { registerAgentPs } from "./agent-ps.ts";
import { registerAgentRegistry } from "./agent-registry.ts";
import { registerAgentRestart } from "./agent-restart.ts";
import { registerAgentScreenshot } from "./agent-screenshot.ts";
import { registerAgentStream } from "./agent-stream.ts";
import { registerAgentCuaTools } from "./agent-cua.ts";
import { registerAgentServices } from "./agent-services.ts";
import { registerAgentNative } from "./agent-native.ts";
import { registerAgentsList } from "./agents-list.ts";
import { DEFAULT_FILE_URL_TTL_SEC } from "../files-http.ts";
import { DEFAULT_SCREENSHOT_URL_TTL_SEC } from "../screenshots-http.ts";

export interface ToolsOptions {
  /** Where agent_screenshot saves pulled images. */
  screenshotDir: string;
  /** Where agent_fs_share saves exported files. */
  filesDir?: string;
  /** Lifetime in seconds of signed public file URLs (default 1 hour). */
  fileUrlTtlSec?: number;
  /** Newest screenshots to keep on disk (0 = keep everything). */
  screenshotKeep?: number;
  /** Base URL clients use to fetch those images (empty = relative path only). */
  screenshotBaseUrl?: string;
  /** Lifetime in seconds of signed public screenshot URLs (default 1 hour). */
  screenshotUrlTtlSec?: number;
  /** HMAC secret for those URLs (the server passes its MRC_TOKEN). */
  screenshotSigningKey?: string;
  /** Base URL clients use to view live streams (empty = relative path only). */
  streamBaseUrl?: string;
  /** Audit trail every tool call is recorded in. */
  audit: AuditLog;
}

/**
 * Register every MCP tool exposed by the server.
 *
 * Several former one-shot tools were consolidated behind an `operation`
 * selector (agent_fs[_transfer], agent_ps, agent_net, agent_services,
 * agent_jobs, and agent_exec's async flag); the audit trail keeps recording
 * the original per-operation names.
 */
export function registerTools(server: McpServer, hub: Hub, options: ToolsOptions): void {
  const {
    audit,
    screenshotDir,
    screenshotKeep,
    screenshotBaseUrl,
    screenshotUrlTtlSec,
    screenshotSigningKey,
    streamBaseUrl,
    filesDir,
    fileUrlTtlSec,
  } = options;
  const ttlSec = screenshotUrlTtlSec ?? DEFAULT_SCREENSHOT_URL_TTL_SEC;
  const signingKey = screenshotSigningKey ?? "";
  registerAgentsList(server, hub, audit);
  registerAgentExec(server, hub, audit);
  registerAgentJobs(server, hub, audit);
  registerAgentFs(server, hub, audit);
  if (filesDir) {
    registerAgentFsShare(server, hub, {
      filesDir,
      baseUrl: screenshotBaseUrl ?? "",
      signingKey,
      defaultTtlSec: fileUrlTtlSec ?? DEFAULT_FILE_URL_TTL_SEC,
      audit,
    });
  }
  registerAgentInfo(server, hub, audit);
  registerAgentDiagnose(server, hub, audit);
  registerAgentSettings(server, hub, audit);
  registerAgentPs(server, hub, audit);
  registerAgentRestart(server, hub, audit);
  registerAgentScreenshot(server, hub, screenshotDir, audit, screenshotBaseUrl ?? "", screenshotKeep ?? 0, signingKey, ttlSec);
  registerAgentStream(server, hub, audit, streamBaseUrl ?? screenshotBaseUrl ?? "");
  registerAgentCuaTools(server, hub, audit, {
    screenshotDir,
    screenshotBaseUrl: screenshotBaseUrl ?? "",
    screenshotSigningKey: signingKey,
    screenshotUrlTtlSec: ttlSec,
  });
  registerAgentServices(server, hub, audit);
  registerAgentEventLog(server, hub, audit);
  registerAgentNet(server, hub, audit);
  registerAgentPower(server, hub, audit);
  registerAgentMessage(server, hub, audit);
  registerAgentDevices(server, hub, audit);
  registerAgentHealth(server, hub, audit);
  registerAgentPrinters(server, hub, audit);
  registerAgentSoftware(server, hub, audit);
  registerAgentTime(server, hub, audit);
  registerAgentSessions(server, hub, audit);
  registerAgentRegistry(server, hub, audit);
  registerAgentNative(server, hub, audit);
}
