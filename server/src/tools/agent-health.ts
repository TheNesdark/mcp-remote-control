/**
 * agent_health: consolidated Windows health tool (operation: update).
 * Backed by the agent's health.windows job: pending Windows Updates,
 * reboot-required flag, and Defender real-time/antivirus state with the
 * last signature update and scan times. The Update search can take a
 * while on a cold machine, hence the long timeout.
 */
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerJobTool } from "./job-tool.ts";

export interface HealthArgs {
  agent: string;
  operation: "update";
}

export function registerAgentHealth(server: McpServer, hub: Hub, audit: AuditLog | null = null): void {
  registerJobTool<HealthArgs>(server, hub, audit, {
    name: "agent_health",
    title: "Windows Update and Defender health on a remote agent",
    description:
      "Reports pending Windows Updates (count + first titles), whether a reboot is required to finish " +
      "installing them, and Defender state: real-time protection and antivirus enabled, last signature " +
      "update, last quick/full scan end times (null when unavailable, e.g. no Defender on the machine). " +
      "The update search can take 30-120s on a cold machine.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z.enum(["update"]).describe("update = pending updates + reboot flag + Defender state."),
    },
    options: {
      op: "agent_health_update",
      jobType: "health.windows",
      timeoutMs: () => 240_000,
      buildParams: () => ({}),
      buildResult: (outcome) => JSON.parse(outcome.stdout || "{}") as Record<string, unknown>,
    },
  });
}
