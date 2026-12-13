/**
 * agent_printers: consolidated printer tool (operation: list | jobs | pause |
 * resume | cancelJob | setDefault | testPage). Backed by native WinSpool
 * jobs on the Pascal agent (no PowerShell dependency, so it also works on
 * the Windows 7 machines without the PrintManagement cmdlets). Older agent
 * builds have no printers.* jobs and fail cleanly.
 */
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerJobTool } from "./job-tool.ts";

export interface PrintersArgs {
  agent: string;
  operation: "list" | "jobs" | "pause" | "resume" | "cancelJob" | "setDefault" | "testPage";
  printer?: string;
  jobId?: number;
  all?: boolean;
}

const JOB_BY_OP: Record<PrintersArgs["operation"], string> = {
  list: "printers.list",
  jobs: "printers.jobs",
  pause: "printers.pause",
  resume: "printers.resume",
  cancelJob: "printers.cancelJob",
  setDefault: "printers.setDefault",
  testPage: "printers.testPage",
};

export function registerAgentPrinters(server: McpServer, hub: Hub, audit: AuditLog | null = null): void {
  registerJobTool<PrintersArgs>(server, hub, audit, {
    name: "agent_printers",
    title: "Manage printers on a remote agent (list, jobs, pause/resume, cancel, default, test page)",
    description:
      "Printer administration on a remote Windows machine via the native spooler API. " +
      "operation='list' returns every installed printer (name, port, driver, shared/network, default, " +
      "decoded status flags and queued job count). 'jobs' lists the queue of one printer. " +
      "'pause'/'resume' hold or release a printer. 'cancelJob' cancels one job by jobId, or every " +
      "queued job with all=true. 'setDefault' makes a printer the default. 'testPage' submits the " +
      "standard Windows test page (printui /k) — it physically prints. Requires a Pascal agent " +
      "build with printers.* jobs.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z
        .enum(["list", "jobs", "pause", "resume", "cancelJob", "setDefault", "testPage"])
        .describe("list = inventory printers; jobs = queue of one printer; pause/resume = hold/release it; cancelJob = cancel a job (or all with all=true); setDefault = make it default; testPage = print the Windows test page."),
      printer: z.string().min(1).optional().describe("Printer name (required for every operation except list; testPage defaults to the system default printer)."),
      jobId: z.number().int().positive().optional().describe("(cancelJob) Job id to cancel."),
      all: z.boolean().optional().describe("(cancelJob) Cancel every queued job on the printer instead of one jobId."),
    },
    options: {
      op: (args) => `agent_printers_${args.operation}`,
      jobType: (args) => JOB_BY_OP[args.operation] as never,
      validate: (args) => {
        if (args.operation !== "list" && args.operation !== "testPage" && !args.printer)
          return `operation '${args.operation}': printer is required`;
        if (args.operation === "cancelJob" && args.jobId === undefined && args.all !== true)
          return "operation 'cancelJob': provide jobId or all=true";
        return null;
      },
      buildParams: (args) =>
        args.operation === "list"
          ? {}
          : {
              ...(args.printer !== undefined ? { printer: args.printer } : {}),
              ...(args.operation === "cancelJob" && args.jobId !== undefined ? { jobId: args.jobId } : {}),
            },
      buildResult: (outcome, args) =>
        args.operation === "list" || args.operation === "jobs"
          ? (JSON.parse(outcome.stdout || "{}") as Record<string, unknown>)
          : { ok: true, ...(outcome.meta ?? {}) },
    },
  });
}
