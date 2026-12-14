/**
 * agent_devices: consolidated device tool (operation: problems).
 * Native SetupAPI/CM job listing present devices with a nonzero problem
 * code (Device Manager ! marks: no driver, cannot start, disabled, ...).
 */
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerJobTool } from "./job-tool.ts";

export interface DevicesArgs {
  agent: string;
  operation: "problems";
}

export function registerAgentDevices(server: McpServer, hub: Hub, audit: AuditLog | null = null): void {
  registerJobTool<DevicesArgs>(server, hub, audit, {
    name: "agent_devices",
    title: "List problem devices (Device Manager ! marks) on a remote agent",
    description:
      "Lists present PnP devices whose problem code is nonzero (drivers not installed, cannot start, " +
      "disabled, needs restart, ...), with instance id, class, problem code/name and raw status. " +
      "Use it before opening Device Manager blind on a remote machine. Healthy machines return total=0.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z.enum(["problems"]).describe("problems = devices with a nonzero problem code."),
    },
    options: {
      op: "agent_devices_problems",
      jobType: "devices.problems",
      buildParams: () => ({}),
      buildResult: (outcome) => JSON.parse(outcome.stdout || "{}") as Record<string, unknown>,
    },
  });
}
