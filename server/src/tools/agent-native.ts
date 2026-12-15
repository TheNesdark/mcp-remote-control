/**
 * agent_job: generic dispatch to any native agent job by type, and
 * agent_wake: Wake-on-LAN magic packet for a (possibly offline) machine.
 *
 * agent_job exists so the native Pascal jobs (services/tasks/eventlog/
 * disk/updates/clipboard/net/terminal/fs.stat) are reachable without a
 * dedicated MCP tool each; the exec-based legacy tools keep working as
 * before. It grants nothing exec does not already grant on that agent.
 */
import { createSocket } from "node:dgram";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import { JOB_TYPES, type JobType } from "@mrc/shared";
import { auditToolCall, type AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerJobTool } from "./job-tool.ts";
import { toolError, toolJson } from "./util.ts";

export interface AgentJobArgs {
  agent: string;
  job: JobType;
  params?: Record<string, unknown>;
}

export interface AgentWakeArgs {
  agent: string;
  mac?: string;
}

const VIRTUAL_ADAPTER = /vmware|virtualbox|hyper-v|virtual|loopback|tap|vpn|wi-fi direct/i;

function normalizeMac(raw: string | undefined): string | undefined {
  if (!raw) return undefined;
  const hex = raw.replace(/[^0-9A-Fa-f]/g, "").toUpperCase();
  if (hex.length !== 12) return undefined;
  return hex.match(/.{2}/g)!.join(":");
}

function pickMac(adapters: Array<{ mac?: string; description?: string }>): string | undefined {
  const usable = adapters.filter((a) => a.mac);
  return (usable.find((a) => !VIRTUAL_ADAPTER.test(a.description ?? "")) ?? usable[0])?.mac;
}

export function registerAgentNative(server: McpServer, hub: Hub, audit: AuditLog | null = null): void {
  registerJobTool<AgentJobArgs>(server, hub, audit, {
    name: "agent_job",
    title: "Run a native agent job by type",
    description:
      "Dispatch any native agent job by `job` type with a `params` object and return its JSON result. " +
      "Native (PowerShell-free) jobs and params: services.list {filter?,state?:running|stopped|paused|active|inactive,limit?}, " +
      "services.start/stop {name}, tasks.list {filter?,limit?}, eventlog.query {log?:System|Application|Security,count?,level?:error|warning|information|all}, " +
      "disk.health {}, updates.pending {} (reboot/volume pending flags), clipboard.get {}, clipboard.set {text}, " +
      "net.info {} (adapters with MACs), fs.stat {path}, terminal.open {shell?:cmd|powershell|pwsh} -> {sessionId}, " +
      "terminal.write {sessionId,data,newline?}, terminal.read {sessionId,waitMs?,consume?}, terminal.close {sessionId}. " +
      "Older job types (exec, fs.*, printers.*, registry.*, ...) are accepted too.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      job: z.enum(JOB_TYPES).describe("Native job type to run on the agent."),
      params: z.record(z.string(), z.unknown()).optional().describe("Job parameters (see description)."),
    },
    options: {
      op: (args) => `agent_job_${args.job}`,
      jobType: (args) => args.job,
      buildParams: (args) => args.params ?? {},
      buildResult: (outcome) => {
        const text = outcome.stdout ?? "";
        try {
          const parsed = JSON.parse(text) as unknown;
          if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
            const base = parsed as Record<string, unknown>;
            return outcome.meta && Object.keys(outcome.meta).length > 0 ? { ...base, meta: outcome.meta } : base;
          }
          return { value: parsed, meta: outcome.meta ?? {} };
        } catch {
          return { stdout: text, stderr: outcome.stderr || undefined, meta: outcome.meta ?? {} };
        }
      },
    },
  });

  server.registerTool(
    "agent_wake",
    {
      title: "Wake a remote machine via Wake-on-LAN",
      description:
        "Send a Wake-on-LAN magic packet for an agent's machine so a powered-off or sleeping PC boots. " +
        "Uses the MACs the agent advertised at hello (or a fresh net.info lookup while it is online); " +
        "pass `mac` explicitly to override. The machine needs WoL enabled in BIOS/NIC settings and to be on " +
        "the same /24 broadcast domain (or a router WoL relay). Note the hub must have seen the agent " +
        "connect at least once since the Pascal agent that advertises MACs was deployed.",
      inputSchema: {
        agent: z.string().min(1).describe("Agent id or unique name from agents_list (offline agents are OK if their MAC is known)."),
        mac: z.string().optional().describe("Explicit MAC (AA:BB:CC:DD:EE:FF); overrides the advertised one."),
      },
    },
    async (args: AgentWakeArgs) => {
      const startedAt = Date.now();
      const fail = (error: string) => {
        if (audit) auditToolCall(audit, { op: "agent_wake", agent: args.agent, params: args, startedAt, ok: false, error });
        return toolJson({ ok: false, error }, true);
      };

      let record;
      try {
        record = hub.resolve(args.agent);
      } catch (err) {
        return toolError(err);
      }

      let mac = normalizeMac(args.mac);
      if (!mac && record.online) {
        try {
          const outcome = await hub.request(record.agentId, "net.info", {}, 15000, {
            op: "agent_wake_netinfo",
            params: { agent: args.agent },
          });
          if (outcome.ok) {
            const parsed = JSON.parse(outcome.stdout || "{}") as { adapters?: Array<{ mac?: string; description?: string }> };
            const adapters = parsed.adapters ?? [];
            const all = adapters.map((a) => a.mac).filter((m): m is string => Boolean(m));
            if (all.length > 0) hub.setMacs(record.agentId, all);
            mac = normalizeMac(pickMac(adapters));
          }
        } catch {
          // Fall back to the MACs cached from the hello.
        }
      }
      if (!mac) mac = normalizeMac(pickMac(record.macs.map((m) => ({ mac: m }))));
      if (!mac) {
        return fail(
          `no MAC known for '${record.name}': it must connect once with a MAC-advertising agent build, or pass mac explicitly`,
        );
      }

      const macBytes = mac.split(":").map((h) => parseInt(h, 16));
      const packet = Buffer.alloc(102, 0xff);
      for (let i = 0; i < 16; i++) {
        macBytes.forEach((b, j) => {
          packet[6 + i * 6 + j] = b;
        });
      }
      const targets = new Set<string>(["255.255.255.255"]);
      if (/^\d+\.\d+\.\d+\.\d+$/.test(record.remoteAddr)) {
        targets.add(`${record.remoteAddr.split(".").slice(0, 3).join(".")}.255`);
      }

      const socket = createSocket("udp4");
      try {
        await new Promise<void>((resolveSend, rejectSend) => {
          socket.once("error", rejectSend);
          socket.bind(0, () => {
            socket.setBroadcast(true);
            let pending = targets.size;
            for (const target of targets) {
              socket.send(packet, 0, packet.length, 9, target, (err) => {
                if (err) rejectSend(err);
                else if (--pending <= 0) resolveSend();
              });
            }
          });
        });
      } catch (err) {
        socket.close();
        return fail(`wake packet send failed: ${err instanceof Error ? err.message : String(err)}`);
      }
      socket.close();

      if (audit) auditToolCall(audit, { op: "agent_wake", agent: args.agent, params: args, startedAt, ok: true });
      return toolJson({
        ok: true,
        agent: record.name,
        agentId: record.agentId,
        mac,
        sentTo: [...targets],
        port: 9,
        note: "Wake-on-LAN magic packet sent. A WoL-enabled machine usually boots within a minute; BIOS/NIC WoL settings still apply.",
      });
    },
  );
}
