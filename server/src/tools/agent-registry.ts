/**
 * agent_registry: guarded registry access (operation: get | set | delete).
 * The agent only reaches HKCU\Software\* and HKLM\SOFTWARE\* subtrees;
 * anything else is rejected agent-side as well. Deleting a value is the
 * only destructive operation; keys themselves are never deleted.
 */
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { registerJobTool } from "./job-tool.ts";

export interface RegistryArgs {
  agent: string;
  operation: "get" | "set" | "delete";
  root?: "HKCU" | "HKLM";
  path: string;
  name: string;
  type?: "string" | "expand" | "dword";
  value?: string | number;
}

const JOB_BY_OP: Record<RegistryArgs["operation"], string> = {
  get: "registry.get",
  set: "registry.set",
  delete: "registry.delete",
};

export function registerAgentRegistry(server: McpServer, hub: Hub, audit: AuditLog | null = null): void {
  registerJobTool<RegistryArgs>(server, hub, audit, {
    name: "agent_registry",
    title: "Read or write a registry value on a remote agent (guarded to Software subtrees)",
    description:
      "Guarded registry access: only HKCU\\Software\\* and HKLM\\SOFTWARE\\* paths are reachable " +
      "(the agent rejects everything else). operation='get' returns the value type and data " +
      "(binary values as hex, capped). 'set' creates the key path if needed and writes a REG_SZ / " +
      "REG_EXPAND_SZ / REG_DWORD value. 'delete' removes one value (never keys). Use path relative " +
      "to the root, e.g. path='Software\\mrc-test', name='TestValue'.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z.enum(["get", "set", "delete"]).describe("get = read a value; set = write (creating the key); delete = remove one value."),
      root: z.enum(["HKCU", "HKLM"]).optional().describe("Registry hive (default HKCU)."),
      path: z.string().min(1).describe("Key path relative to the root, must start with Software\\ (e.g. Software\\mrc-test)."),
      name: z.string().min(1).describe("Value name."),
      type: z.enum(["string", "expand", "dword"]).optional().describe("(set) Value type: string (REG_SZ, default), expand (REG_EXPAND_SZ) or dword (REG_DWORD, value must be a number)."),
      value: z.union([z.string(), z.number()]).optional().describe("(set) New value: string for string/expand, integer for dword."),
    },
    options: {
      op: (args) => `agent_registry_${args.operation}`,
      jobType: (args) => JOB_BY_OP[args.operation] as never,
      validate: (args) => {
        if (args.operation === "set" && args.value === undefined)
          return "operation 'set': value is required";
        if (args.operation === "set" && args.type === "dword" && typeof args.value !== "number")
          return "operation 'set': value must be a number for type=dword";
        return null;
      },
      buildParams: (args) => ({
        root: args.root ?? "HKCU",
        path: args.path,
        name: args.name,
        ...(args.operation === "set"
          ? {
              type: args.type ?? "string",
              value: args.value,
            }
          : {}),
      }),
      buildResult: (outcome, args) =>
        args.operation === "get"
          ? (JSON.parse(outcome.stdout || "{}") as Record<string, unknown>)
          : { ok: true, ...(outcome.meta ?? {}) },
    },
  });
}
