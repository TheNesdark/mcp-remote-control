/**
 * agent_cua_*: computer-use tools backed by the Windows agent's own CUA engine
 * (agent-dotnet/src/Cua.cs, the FlaUI/UIA3 port; no external driver).
 *
 * One MCP tool = one `cua` job = one engine invocation. The engine is
 * stateless: get_window_state returns bounds, click/scroll use absolute
 * screen points, type/press target a window and steal its foreground first.
 *
 * Destructive tools require `confirm: true`; the engine enforces the same
 * gate again (defense in depth, it refuses runs without confirm=true).
 */
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { createHash, randomBytes } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { basename, join } from "node:path";
import { SCREENSHOT_EMBED_MAX_BYTES } from "./agent-screenshot.ts";
import { z } from "zod";
import { auditToolCall, type AuditLog } from "../audit.ts";
import type { Hub } from "../hub.ts";
import { createScreenshotShareUrl, DEFAULT_SCREENSHOT_URL_TTL_SEC, SCREENSHOT_HTTP_PREFIX } from "../screenshots-http.ts";
import { scheduleScreenshotPrune } from "../screenshots-retention.ts";
import { downloadFile } from "../transfers.ts";
import { registerJobTool, type JobToolDef } from "./job-tool.ts";
import { toolError, toolJson } from "./util.ts";

const TIMEOUT_MAX = 115_000;

const windowIdSchema = z.number().int().positive().optional().describe("HWND in decimal, from agent_cua_list_windows.");
const pidSchema = z.number().int().positive().optional().describe("Fallback target: the process's biggest on-screen window.");

/** Args bag every MRC_CUA tool receives; extra keys pass through to the sidecar CLI. */
interface CuaArgsBag {
  agent: string;
  timeoutMs?: number;
  window_id?: number;
  pid?: number;
  confirm?: boolean;
  /** Element-oriented tools (FlaUI criteria). */
  name?: string;
  automation_id?: string;
  class_name?: string;
  control_type?: string;
  nth?: number;
  near_x?: number;
  near_y?: number;
  filter?: string;
  whole_desktop?: boolean;
  value?: string;
  text?: string;
  keys?: string;
  action?: string;
  x?: number;
  y?: number;
  from_x?: number;
  from_y?: number;
  to_x?: number;
  to_y?: number;
  from_name?: string;
  from_automation_id?: string;
  to_name?: string;
  to_automation_id?: string;
  jab_index?: number;
  awt_index?: number;
  parent_awt_index?: number;
  operation?: string;
  method_name?: string;
  method_desc?: string;
  delegate_class?: string;
  delegate_method?: string;
  snippet_source?: string;
  patches?: string;
  path?: string;
  spec?: unknown;
  component?: unknown;
  property?: string;
  /** "off" skips the Java Access Bridge for this call. */
  bridge?: string;
  /** Where to read a value from. */
  width?: number;
  height?: number;
  /** Images (base64 PNG) for the clipboard. */
  image_base64?: string;
  /** Local files to put in the clipboard. */
  paths?: string[];
  /** Java element to wait for. */
  timeout_ms?: number;
  poll_ms?: number;
  until_gone?: boolean;
}

/** Strip the routing fields: the remaining args go verbatim to the sidecar CLI. */
function cuaArgs(args: object): Record<string, string | number | boolean | string[]> {
  const out: Record<string, string | number | boolean | string[]> = {};
  for (const [key, value] of Object.entries(args as Record<string, unknown>)) {
    if (key === "agent" || key === "timeoutMs" || value === undefined || value === null) continue;
    out[key] = value as string | number | boolean | string[];
  }
  return out;
}

function registerCuaJobTool(
  server: McpServer,
  hub: Hub,
  audit: AuditLog,
  def: {
    name: string;
    title: string;
    description: string;
    inputSchema: Record<string, unknown>;
    sidecarTool: string;
    validate?: (args: CuaArgsBag) => string | null;
  },
): void {
  registerJobTool<CuaArgsBag>(server, hub, audit, {
    name: def.name,
    title: def.title,
    description: def.description,
    inputSchema: def.inputSchema as JobToolDef<CuaArgsBag>["inputSchema"],
    options: {
      op: def.name,
      jobType: "cua",
      validate: def.validate ? (args) => def.validate?.(args) ?? null : undefined,
      timeoutMs: (args) => args.timeoutMs,
      buildParams: (args) => ({ tool: def.sidecarTool, args: cuaArgs(args) }),
      // Retry only idempotent operations on transient transport resets:
      // a lost response may mean the job already ran on the agent.
      retries: (args) => {
        const op = (args as { operation?: string }).operation ?? "";
        if (def.sidecarTool === "panel")
          return ["show", "hide", "setProp", "hotpatch", "hotpatchRestore", "hotpatchReapply", "probeClass"].includes(op) ? 1 : 0;
        if (["list_windows", "get_window_state", "find_element", "read_value", "table_read"].includes(def.sidecarTool))
          return 2;
        if (def.sidecarTool === "set_value") return 1;
        return 0;
      },
      buildResult: (outcome) => ({
        jobId: outcome.jobId,
        ...(outcome.meta ?? {}),
      }),
      // The agent reports failures with a code and a hint; they are more
      // useful than the bare message.
      buildFailure: (outcome) => {
        const meta = (outcome.meta ?? {}) as { error?: unknown; steps?: unknown };
        if (meta.error) return { ok: false, error: meta.error, steps: meta.steps ?? [] };
        return { ok: false, error: outcome.error ?? `${def.sidecarTool} failed` };
      },
    },
  });
}

const CONFIRM_HINT = "Pass confirm: true to acknowledge this tool drives the real mouse/keyboard.";

export function registerAgentCuaTools(
  server: McpServer,
  hub: Hub,
  audit: AuditLog,
  opts: {
    screenshotDir: string;
    screenshotBaseUrl?: string;
    screenshotSigningKey?: string;
    screenshotUrlTtlSec?: number;
  },
): void {
  const timeoutSchema = z.number().int().positive().max(TIMEOUT_MAX).optional().describe("Sidecar/job timeout in ms.");
  const bridgeSchema = z
    .enum(["on", "off"])
    .optional()
    .describe(
      "Set to 'off' to skip the Java Access Bridge for this call. Some applications crash the JVM when " +
        "the bridge walks their tree; with 'off' the agent uses UIA3 and coordinates only.",
    );

  const confirmSchema = z.boolean().describe(CONFIRM_HINT);
  const targetError = (args: object): string | null => {
    const a = args as { window_id?: number; pid?: number };
    return a.window_id || a.pid ? null : "provide window_id (from agent_cua_list_windows) or pid";
  };

  // -- read-only -----------------------------------------------------------

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_list_windows",
    title: "List on-screen windows via the CUA engine",
    description:
      "Top-level on-screen windows of the agent's desktop, with HWND, pid, process, class, title and screen " +
      "bounds. Pass a window's hwnd to the other agent_cua_* tools.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "list_windows",
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_get_window_state",
    title: "Render a window's accessibility tree (CUA engine)",
    description:
      "ControlView tree of one window: role, name, AutomationId, pid and a screen rect per element. Those " +
      "rects are the coordinates agent_cua_click / agent_cua_scroll expect. With include_screenshot the " +
      "sidecar also saves a PNG of the window and returns its remote path (fetchable with agent_fs_download).",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      window_id: windowIdSchema,
      bridge: bridgeSchema,
      pid: pidSchema,
      max_elements: z.number().int().min(10).max(300).optional().describe("Element cap (default 80)."),
      filter: z.string().max(256).optional().describe("Only return tree lines containing this text (case-insensitive), e.g. 'Invima' — useful on windows with more elements than the cap."),
      include_screenshot: z.boolean().optional().describe("Also capture the window as a PNG."),
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "get_window_state",
    validate: targetError,
  });

  // -- screenshot (sidecar saves a PNG; hub pulls it via chunked transfer) --

  registerAgentCuaScreenshot(server, hub, audit, opts);

  // -- native browser control + screen recording -----------------------------

  registerAgentCuaRecord(server, hub, audit, opts);
  registerAgentCuaBrowser(server, hub, audit);

  // -- input (destructive, confirm-gated) -----------------------------------

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_click",
    title: "Click the mouse via the CUA engine",
    description:
      "Steal the foreground for the target window, move the cursor to an absolute screen point (see the " +
      "element rects from agent_cua_get_window_state) and press a mouse button. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      x: z.number().int().describe("Absolute screen X."),
      y: z.number().int().describe("Absolute screen Y."),
      window_id: windowIdSchema,
      pid: pidSchema,
      button: z.enum(["left", "right", "middle"]).optional().describe("Default left."),
      double_click: z.boolean().optional(),
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "click",
    validate: (args) => targetError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_type_text",
    title: "Type text via the CUA engine",
    description:
      "Steal the foreground for the target window and type text through SendInput unicode packets - no " +
      "SendKeys brace syntax, every character goes verbatim. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      text: z.string().min(1).max(4096).describe("Text to type (typed exactly)."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "type_text",
    validate: (args) => targetError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_press_key",
    title: "Press a key via the CUA engine",
    description:
      "Steal the foreground for the target window and press a key (enter, esc, tab, backspace, space, del, " +
      "home, end, pageup, pagedown, arrows, f1-f12, single letters/digits), optionally with ctrl/shift/alt/win " +
      "modifiers. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      key: z.string().min(1).max(16).describe("Key name or a single character."),
      modifiers: z.string().max(32).optional().describe("Comma/plus-separated: ctrl, shift, alt, win."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "press_key",
    validate: (args) => targetError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_scroll",
    title: "Scroll the mouse wheel via the CUA engine",
    description:
      "Move the cursor to an absolute screen point and spin the wheel. ticks is the number of wheel notches; " +
      "negative scrolls down. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      x: z.number().int().describe("Absolute screen X."),
      y: z.number().int().describe("Absolute screen Y."),
      ticks: z.number().int().min(-100).max(100).describe("Wheel notches; negative = down."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "scroll",
    validate: (args) => targetError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  // -- focus (no side effects beyond z-order) --------------------------------

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_focus",
    title: "Bring a window to the foreground via the CUA engine",
    description:
      "Force a window to the foreground (AttachThreadInput plus the ALT trick) exactly as every input " +
      "agent_cua_* tool does before sending input. Useful to validate targeting without clicking.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      window_id: windowIdSchema,
      pid: pidSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "focus",
    validate: targetError,
  });

  // -- element-oriented (FlaUI): find/invoke/set_value/wait_for/table_read -----

  const elementCriteria = {
    bridge: bridgeSchema,
    name: z.string().max(256).optional().describe("Substring of the element name (case-insensitive)."),
    automation_id: z.string().max(256).optional().describe("Substring of the AutomationId."),
    class_name: z.string().max(256).optional().describe("Substring of the window class name."),
    control_type: z.string().max(64).optional().describe("Exact UIA control type (e.g. Button, Edit, DataItem)."),
    nth: z.number().int().min(0).max(50).optional().describe("Which match to use (default 0)."),
    near_x: z.number().int().optional().describe("Optional screen X: matches are ordered by distance of their centre to (near_x, near_y), nearest first."),
    near_y: z.number().int().optional().describe("Optional screen Y (see near_x)."),
    whole_desktop: z.boolean().optional().describe("Search the whole desktop instead of one window."),
    jab_index: z
      .number()
      .int()
      .min(0)
      .max(4000)
      .optional()
      .describe(
        "Index in the Java Access Bridge tree (from agent_cua_get_window_state on a Java app, or the 'index' " +
          "field of a Java match). Java text fields carry no accessible name of their own, so this is the " +
          "reliable handle for them.",
      ),
    awt_index: z
      .number()
      .int()
      .min(0)
      .max(8000)
      .optional()
      .describe(
        "Index in the AWT component tree (the 'awt_index' field of an AWT match from find_element). " +
          "Addresses real Swing components the bridge cannot see (OutlookBar tabs, custom panels, " +
          "tree rows); invoke presses them inside the target JVM and set_value writes/selects on them.",
      ),
  };
  const criteriaError = (args: object): string | null => {
    const a = args as Record<string, unknown>;
    return a.name || a.automation_id || a.class_name || a.control_type || a.jab_index !== undefined || a.awt_index !== undefined || a.near_x !== undefined
      ? null
      : "provide at least one of name, automation_id, class_name, control_type, jab_index, awt_index, near_x";
  };

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_find_element",
    title: "Find a UI element and return its rect (CUA engine)",
    description:
      "Locates a control by name / automation id / class name / control type and returns its identity, " +
      "bounds and centre click point. Use it instead of guessing coordinates: the returned click_point feeds " +
      "agent_cua_click directly, and the identity feeds agent_cua_invoke / agent_cua_set_value. Searches one " +
      "window (window_id/pid) or the whole desktop with whole_desktop.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      ...elementCriteria,
      max_results: z.number().int().min(1).max(200).optional().describe("Match cap (default 20)."),
      window_id: windowIdSchema,
      pid: pidSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "find_element",
    validate: criteriaError,
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_invoke",
    title: "Activate a UI element through UIA (CUA engine)",
    description:
      "Activates a control through its UIA pattern (InvokePattern) instead of clicking a point, so it keeps " +
      "working when the window moved or scrolled. Falls back to a real click on the element centre when the " +
      "control exposes no InvokePattern. Selects the element with the same criteria as agent_cua_find_element; " +
      "for Java components found via AWT (awt_index) it presses inside the target JVM. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      ...elementCriteria,
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "invoke",
    validate: (args) => criteriaError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_set_value",
    title: "Write a value into a UI field through UIA (CUA engine)",
    description:
      "Sets the value of a field without stealing focus or clicking it (TextBox.Text, or the generic " +
      "ValuePattern). More reliable than typing character by character. Selects the element with the same " +
      "criteria as agent_cua_find_element. Java components: pass jab_index (bridge) or awt_index (writes " +
      "or selects by item text inside the JVM). Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      value: z.string().max(4096).describe("Value to write."),
      ...elementCriteria,
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "set_value",
    validate: (args) => criteriaError(args) ?? (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_wait_for",
    title: "Wait for a UI element to appear or disappear (CUA engine)",
    description:
      "Blocks until an element matching the criteria appears (default) or disappears (until_gone: true), " +
      "polling until timeout_ms. Replaces fixed sleeps: wait for the dialog, the row, the 'Ready' label. " +
      "Read-only.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      ...elementCriteria,
      timeout_ms: z.number().int().min(200).max(120_000).optional().describe("Wait budget in ms (default 15000)."),
      until_gone: z.boolean().optional().describe("Wait for the element to disappear instead."),
      poll_ms: z.number().int().min(50).max(5000).optional().describe("Poll interval (default 250)."),
      window_id: windowIdSchema,
      pid: pidSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "wait_for",
    validate: criteriaError,
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_table_read",
    title: "Read a table/grid as rows of cells (CUA engine)",
    description:
      "Reads a grid or list as rows of cell strings. Uses the UIA GridPattern when the app exposes it " +
      "(Excel, most datagrids), falls back to walking DataItem/ListItem children for ListView-style " +
      "tables, and reads Swing JTables through the AWT helper on Java windows. Point it at the table " +
      "with window_id/pid or narrow it with the element criteria. Read-only.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      ...elementCriteria,
      max_rows: z.number().int().min(1).max(5000).optional().describe("Row cap (default 200)."),
      max_cells: z.number().int().min(1).max(50_000).optional().describe("Cell cap (default 5000)."),
      window_id: windowIdSchema,
      pid: pidSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "table_read",
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_clipboard_set",
    title: "Put text on the clipboard (CUA engine)",
    description:
      "Preloads the clipboard with text so a paste (Ctrl+V) — the most reliable desktop input path — can be " +
      "used instead of typing character by character. Pair with agent_cua_press_key key=ctrl+v. Requires " +
      "confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      text: z.string().max(100_000).describe("Text to place on the clipboard."),
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "clipboard_set",
    validate: (args) => (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_clipboard_get",
    title: "Read the clipboard (CUA engine)",
    description:
      "Returns the text currently on the clipboard. This is the extraction path for apps that expose no " +
      "usable UIA tree: select everything and copy inside the app, then read the content here. Read-only.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      include_image: z.boolean().optional().describe("Also return the image of the clipboard, as base64 PNG."),
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "clipboard_get",
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_clipboard_set_image",
    title: "Put an image in the clipboard (CUA engine)",
    description:
      "Puts an image (base64 PNG) in the clipboard, so an application can paste it. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      image_base64: z.string().max(20_000_000).describe("The image, as base64 PNG."),
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "clipboard_set_image",
    validate: (args) => (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_clipboard_set_files",
    title: "Put files in the clipboard (CUA engine)",
    description:
      "Puts local files in the clipboard the way the explorer does it, so an application can paste them. " +
      "Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      paths: z.array(z.string().max(1024)).min(1).describe("Paths of the files, on the agent's machine."),
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "clipboard_set_files",
    validate: (args) => (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_read_value",
    title: "Read the value of a field (CUA engine)",
    description:
      "Reads what a field holds. A Java field does not expose its text (the bridge can only write), so the " +
      "agent focuses it, selects everything, copies and reads the clipboard, putting back whatever was there " +
      "before. Point it at the field with x/y or with the element criteria. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      x: z.number().int().optional().describe("X of the field to read (absolute screen pixels)."),
      y: z.number().int().optional().describe("Y of the field to read (absolute screen pixels)."),
      ...elementCriteria,
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "read_value",
    validate: (args) => (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_jab_wait_for",
    title: "Wait for an element of a Java application (CUA engine)",
    description:
      "Blocks until an element of a Java application appears (default) or disappears (until_gone: true). " +
      "The UIA wait_for cannot see Swing applications, this one goes through the Java Access Bridge. Read-only.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      name: z.string().max(256).optional().describe("Substring of the element name."),
      window_id: windowIdSchema,
      bridge: bridgeSchema,
      pid: pidSchema,
      timeout_ms: z.number().int().min(200).max(120_000).optional().describe("Wait budget in ms (default 15000)."),
      until_gone: z.boolean().optional().describe("Wait for the element to disappear instead."),
      poll_ms: z.number().int().min(100).max(5000).optional().describe("Poll interval (default 400)."),
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "jab_wait_for",
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_window",
    title: "Control a window by handle (CUA engine)",
    description:
      "Closes, minimizes, maximizes, restores or moves/resizes a window identified by window_id. Useful to " +
      "put windows in a reproducible layout before clicking or recording, and to dismiss windows that expose " +
      "no usable UIA tree. move takes x/y and optional width/height (current size when omitted). Requires " +
      "confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      action: z.enum(["close", "minimize", "maximize", "restore", "move"]).describe("What to do with the window."),
      window_id: z.number().int().positive().describe("HWND in decimal, from agent_cua_list_windows."),
      x: z.number().int().optional().describe("move: target X."),
      y: z.number().int().optional().describe("move: target Y."),
      width: z.number().int().positive().optional().describe("move: width (keeps current when omitted)."),
      height: z.number().int().positive().optional().describe("move: height (keeps current when omitted)."),
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "window",
    validate: (args) => {
      if (!args.confirm) return "requires confirm: true";
      if (args.action === "move" && (args.x === undefined || args.y === undefined)) return "move requires x and y";
      return null;
    },
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_panel",
    title: "Dock or remove a control panel inside a Java window (CUA engine)",
    description:
      "Adds (operation=show) a small MCP control panel inside the target Java window — at the bottom of " +
      "the SUMINISTRO internal frame when it is open, otherwise the main frame — or removes it " +
      "(operation=hide). The panel is data-driven: pass spec {host, components:[{type: label|field|button|" +
      "checkbox, name, text, action:{kind, arg}}]} to build your own buttons/fields at runtime, with " +
      "actions clickText / setField (AccName=value or =@fieldName) / commit (focus+Enter a field, needed " +
      "before Buscar in Genoma search panels) / selectTab / openLeaf / chain (semicolon-separated). " +
      "operation=add hot-adds one component into a Genoma container " +
      "(parent_awt_index + component), remove takes it back out (awt_index), and setProp changes " +
      "text/visible/enabled/width/height/size/x/y of a live component — all temporary and reversible, no app rebuild. " +
      "operation=hotpatch hot-edits CODE: it retransfuses one already-loaded method's body (ASM transform of " +
      "the original bytecode, schema untouched, original backed up) into a delegation to a static MCP helper " +
      "(delegate_class/delegate_method, signature static void m(Object, Object[])) — no Genoma rebuild, no " +
      "restart; hotpatchRestore (path = the backup dir returned) puts the original bytecode back. " +
      "Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z
        .enum(["show", "hide", "add", "remove", "setProp", "hotpatch", "hotpatchRestore", "hotpatchReapply", "probeClass"])
        .describe("show docks the panel (optional spec), hide removes it, add hot-adds a component, remove deletes one, setProp changes text/visible/enabled, hotpatch replaces one loaded method body with an MCP delegate, hotpatchRestore rolls it back."),
      spec: z
        .object({
          host: z.string().optional().describe("'suministro' (default) or 'main'."),
          components: z
            .array(
              z.object({
                type: z.string().optional().describe("label | field | button | checkbox (default button)."),
                name: z.string().optional(),
                text: z.string().optional(),
                action: z
                  .object({
                    kind: z.string().describe("clickText | setField | selectTab | openLeaf | chain | none."),
                    arg: z.string().optional(),
                  })
                  .optional(),
              }),
            )
            .optional(),
        })
        .optional()
        .describe("Custom panel content for operation=show; omit for the built-in default panel."),
      component: z
        .object({
          type: z.string().optional(),
          name: z.string().optional(),
          text: z.string().optional(),
          action: z.object({ kind: z.string(), arg: z.string().optional() }).optional(),
        })
        .optional()
        .describe("Component to add (operation=add)."),
      parent_awt_index: z.number().int().min(0).max(8000).optional().describe("add: destination container node."),
      awt_index: z.number().int().min(0).max(8000).optional().describe("remove/setProp: target node."),
      property: z.string().optional().describe("setProp: text | visible | enabled | width | height | size | x | y."),
      value: z.string().optional().describe("setProp: new value."),
      class_name: z.string().optional().describe("hotpatch: fully-qualified loaded class, e.g. General.Llamadas."),
      method_name: z.string().optional().describe("hotpatch: method to replace, e.g. grabarRegistro."),
      method_desc: z.string().optional().describe("hotpatch: JVM descriptor (default ()V). Only zero-arg void methods are supported for delegation."),
      patches: z.string().optional().describe("hotpatch: several entries in ONE retransformation, newline-separated class|method|desc|delegateClass|delegateMethod (required when patching more than one method of a class, otherwise later patches would drop earlier ones)."),
      snippet_source: z.string().max(20000).optional().describe("hotpatch (optional): Java source of the delegate class (same package as the patched class, static void run(Object, Object[])). Compiled in the target JVM and defined hot — new logic ships as data, no MCP redeploy."),
      delegate_class: z.string().optional().describe("hotpatch: static helper class in the MCP agent, e.g. McpAwtAgent."),
      delegate_method: z.string().optional().describe("hotpatch: static helper method, signature (Object, Object[]) -> void."),
      path: z.string().optional().describe("hotpatch: backup base dir on the target machine (default %TEMP%\\mrc-hotpatch-backups). hotpatchRestore: backup dir returned by hotpatch."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "panel",
    validate: (args) => {
      if (!args.confirm) return "requires confirm: true";
      if (args.operation === "add" && (args.parent_awt_index === undefined || !args.component))
        return "add requires parent_awt_index and component";
      if ((args.operation === "remove" || args.operation === "setProp") && args.awt_index === undefined)
        return `${args.operation} requires awt_index`;
      if (args.operation === "setProp" && !args.property) return "setProp requires property";
      if (args.operation === "hotpatch" && !args.patches && (!args.class_name || !args.method_name || !args.delegate_class || !args.delegate_method))
        return "hotpatch requires class_name, method_name, delegate_class and delegate_method (or patches)";
      if (args.operation === "hotpatchRestore" && !args.path)
        return "hotpatchRestore requires path (backup dir returned by hotpatch)";
      return null;
    },
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_send_hotkey",
    title: "Send a keyboard shortcut in one step (CUA engine)",
    description:
      "Presses an atomic chord such as ctrl+s, alt+f4 or ctrl+shift+t: modifiers are held while the final " +
      "key goes down and released after, which is what menus expect. Optionally focuses a window first with " +
      "window_id/pid. Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      keys: z.string().min(1).max(64).describe("Chord, e.g. \"ctrl+s\" or \"ctrl+shift+t\"."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "send_hotkey",
    validate: (args) => (args.confirm ? null : "requires confirm: true"),
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_drag",
    title: "Drag between two points or elements (CUA engine)",
    description:
      "Presses, moves and releases the mouse between two points - sliders, reordering rows, selecting text, " +
      "dragging files. Each end is either from_x/from_y and to_x/to_y, or an element named by " +
      "from_name/from_automation_id and to_name/to_automation_id, which resolves to that element's centre. " +
      "Requires confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      from_x: z.number().int().optional(),
      from_y: z.number().int().optional(),
      to_x: z.number().int().optional(),
      to_y: z.number().int().optional(),
      from_name: z.string().max(256).optional().describe("Start element name (alternative to from_x/from_y)."),
      from_automation_id: z.string().max(256).optional(),
      to_name: z.string().max(256).optional().describe("End element name (alternative to to_x/to_y)."),
      to_automation_id: z.string().max(256).optional(),
      button: z.enum(["left", "right", "middle"]).optional().describe("Default left."),
      whole_desktop: z.boolean().optional().describe("Resolve element names on the whole desktop."),
      window_id: windowIdSchema,
      pid: pidSchema,
      confirm: confirmSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "drag",
    validate: (args) => {
      if (!args.confirm) return "requires confirm: true";
      const hasFrom = (args.from_x !== undefined && args.from_y !== undefined) || args.from_name || args.from_automation_id;
      const hasTo = (args.to_x !== undefined && args.to_y !== undefined) || args.to_name || args.to_automation_id;
      if (!hasFrom || !hasTo) return "drag requires from_/to_ coordinates or element names at both ends";
      return null;
    },
  });

  registerCuaJobTool(server, hub, audit, {
    name: "agent_cua_element_screenshot",
    title: "Capture a single UI element (CUA engine)",
    description:
      "Captures one control (a panel, a table, a chart) to a PNG/JPEG on the agent and returns its path " +
      "(fetch it with agent_fs_download). Scoped evidence instead of a full-monitor screenshot. Selects the " +
      "element with the same criteria as agent_cua_find_element. Read-only.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      ...elementCriteria,
      format: z.enum(["png", "jpeg"]).optional().describe("Default png."),
      quality: z.number().int().min(1).max(100).optional().describe("JPEG quality (default 85)."),
      window_id: windowIdSchema,
      pid: pidSchema,
      timeoutMs: timeoutSchema,
    },
    sidecarTool: "element_screenshot",
    validate: criteriaError,
  });
}

/**
 * Screenshot needs a real transfer: the sidecar saves a PNG on the remote disk
 * and the hub pulls it via fs transfer (the same flow the legacy
 * agent_screenshot meta.path results used).
 */
function registerAgentCuaScreenshot(
  server: McpServer,
  hub: Hub,
  audit: AuditLog,
  opts: {
    screenshotDir: string;
    screenshotBaseUrl?: string;
    screenshotSigningKey?: string;
    screenshotUrlTtlSec?: number;
  },
): void {
  const { screenshotDir, screenshotBaseUrl } = opts;
  const screenshotSigningKey = opts.screenshotSigningKey ?? "";
  const screenshotUrlTtlSec = opts.screenshotUrlTtlSec ?? DEFAULT_SCREENSHOT_URL_TTL_SEC;
  interface Args {
    agent: string;
    window_id?: number;
    pid?: number;
    timeoutMs?: number;
  }
  server.registerTool(
    "agent_cua_screenshot",
    {
      title: "Screenshot via the CUA engine (full screen or one window)",
      description:
        "Capture the agent's primary monitor, or a single window, through the CUA engine sidecar and store it " +
        "under the server's screenshot directory. The remote file is pulled with a chunked, sha256-verified " +
        "transfer - never inlined in hub frames. Over stdio the image is embedded when small enough; over the " +
        "HTTP face fetch it via downloadUrl instead.",
      inputSchema: {
        agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
        window_id: z.number().int().positive().optional().describe("HWND in decimal to capture; omit for the full screen."),
        pid: z.number().int().positive().optional().describe("Fallback target: the process's biggest on-screen window."),
        timeoutMs: z.number().int().positive().max(TIMEOUT_MAX).optional().describe("Sidecar/job timeout in ms."),
        async: z.boolean().optional().describe("Return a jobId immediately instead of waiting (auto for clips > 8s to survive the proxy's ~10s idle cut)."),
      },
    },
    async (raw) => {
      const args = raw as unknown as Args;
      const startedAt = Date.now();
      const auditCall = (ok: boolean, error?: string, extra?: Record<string, unknown>): void => {
        auditToolCall(audit, { op: "agent_cua_screenshot", agent: args.agent, params: args, startedAt, ok, ...extra, error });
      };
      const fail = (error: string) => {
        auditCall(false, error);
        return toolJson({ ok: false, error }, true);
      };
      try {
        const sidecarArgs: Record<string, number> = {
          ...(args.window_id ? { window_id: args.window_id } : {}),
          ...(args.pid ? { pid: args.pid } : {}),
        };
        const outcome = await hub.request(args.agent, "cua", { tool: "screenshot", args: sidecarArgs }, args.timeoutMs, {
          op: "agent_cua_screenshot",
          params: args,
        });
        if (!outcome.ok) return fail(outcome.error ?? "cua screenshot failed");
        const meta = (outcome.meta ?? {}) as { path?: unknown };
        const remotePath = typeof meta.path === "string" ? meta.path : "";
        if (!remotePath) return fail("cua screenshot failed: sidecar returned no path");

        await mkdir(screenshotDir, { recursive: true });
        const stamp = new Date().toISOString().replace(/[:.]/g, "-").replace("T", "_").slice(0, 19);
        const token = randomBytes(18).toString("base64url");
        const localPath = join(screenshotDir, `shot-${stamp}-${token}.png`);
        let bytes: Buffer;
        try {
          const transfer = await downloadFile(hub, args.agent, remotePath, localPath, { timeoutMs: args.timeoutMs });
          bytes = Buffer.from(await Bun.file(localPath).arrayBuffer());
          if (bytes.length !== transfer.bytes) return fail("cua screenshot failed: size mismatch after transfer");
        } catch (err) {
          return fail(`cua screenshot failed: transfer error (${err instanceof Error ? err.message : String(err)})`);
        }

        const sha256 = createHash("sha256").update(bytes).digest("hex");
        // Keep the directory bounded: drop everything older than the newest N.
        scheduleScreenshotPrune(screenshotDir, 0);
        const fileName = basename(localPath);
        const share = screenshotBaseUrl && screenshotSigningKey
          ? createScreenshotShareUrl({
              baseUrl: screenshotBaseUrl,
              fileName,
              shareToken: token,
              signingKey: screenshotSigningKey,
              ttlSec: screenshotUrlTtlSec,
            })
          : null;
        const downloadPath = `${SCREENSHOT_HTTP_PREFIX}${fileName}`;
        // Always embed when small enough so MCP vision clients (e.g. Gemini)
        // can see the image; also return a downloadUrl for human download.
        const embed = bytes.length <= SCREENSHOT_EMBED_MAX_BYTES;
        const payload = {
          ok: true,
          agent: args.agent,
          format: "png",
          localPath,
          bytes: bytes.length,
          sha256,
          embedded: embed,
          downloadPath,
          shareToken: token,
          ...(share ? { downloadUrl: share.url, downloadUrlExpiresAt: share.expiresAt } : {}),
        };

        const content: Array<{ type: "text"; text: string } | { type: "image"; data: string; mimeType: string }> = [];
        if (embed) content.push({ type: "image", data: bytes.toString("base64"), mimeType: "image/png" });
        content.push({ type: "text", text: JSON.stringify(payload, null, 2) });
        auditCall(true, undefined, { bytes: bytes.length });
        return { content };
      } catch (err) {
        auditCall(false, err instanceof Error ? err.message : String(err));
        return toolError(err);
      }
    },
  );
}

// --------------------------------------------------------------------- record

/**
 * agent_cua_record: the sidecar captures the primary monitor for a bounded
 * duration and encodes it on the agent (ffmpeg/h264 when present, motion-JPEG
 * AVI otherwise); the hub then pulls the finished file with a chunked,
 * sha256-verified transfer and serves it under /screenshots/ like images.
 */
function registerAgentCuaRecord(
  server: McpServer,
  hub: Hub,
  audit: AuditLog,
  opts: { screenshotDir: string; screenshotBaseUrl?: string },
): void {
  interface Args extends CuaArgsBag {
    operation?: "start" | "stop" | "status";
    duration_sec?: number;
    fps?: number;
    timeoutMs?: number;
    confirm?: boolean;
    async?: boolean;
  }
  const { screenshotDir, screenshotBaseUrl } = opts;

  /** Pulls the finished clip from the agent into the screenshot dir. */
  async function fetchClip(
    agent: string,
    remotePath: string,
    timeoutMs: number | undefined,
  ): Promise<{ localPath: string; bytes: number; sha256: string; downloadPath: string }> {
    const ext = remotePath.toLowerCase().endsWith(".mp4") ? ".mp4" : ".avi";
    await mkdir(screenshotDir, { recursive: true });
    const stamp = new Date().toISOString().replace(/[:.]/g, "-").replace("T", "_").slice(0, 19);
    const localPath = join(screenshotDir, `rec-${stamp}${ext}`);
    const transfer = await downloadFile(hub, agent, remotePath, localPath, {
      timeoutMs: Math.max(timeoutMs ?? 0, 150_000),
    });
    const bytes = Buffer.from(await Bun.file(localPath).arrayBuffer());
    if (bytes.length !== transfer.bytes) throw new Error("size mismatch after transfer");
    const sha256 = createHash("sha256").update(bytes).digest("hex");
    const downloadPath = `${SCREENSHOT_HTTP_PREFIX}${basename(localPath)}`;
    return { localPath, bytes: bytes.length, sha256, downloadPath };
  }

  server.registerTool(
    "agent_cua_record",
    {
      title: "Record a screen clip via the CUA engine",
      description:
        "Records the agent's primary monitor and encodes it on the agent (MP4/h264 with ffmpeg, else a " +
        "motion-JPEG .avi). Three modes: (1) fixed length — pass duration_sec (1-600, default 10) and the clip " +
        "is that long; (2) open-ended — operation 'start' begins recording and returns immediately, operation " +
        "'stop' ends it and returns the clip, which is EXACTLY as long as your workflow took (use this instead " +
        "of guessing a duration); (3) operation 'status' reports how the open recording is doing. The hub pulls " +
        "the finished file with a sha256-verified transfer and returns downloadPath. Requires confirm: true.",
      inputSchema: {
        agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
        operation: z
          .enum(["start", "stop", "status"])
          .optional()
          .describe("Open-ended recording: 'start' begins (returns at once), 'stop' ends and returns the clip, 'status' reports progress. Omit for a fixed-length clip."),
        duration_sec: z.number().int().min(1).max(600).optional().describe("Fixed-length clip length in seconds (default 10). Ignored with operation."),
        fps: z.number().int().min(1).max(10).optional().describe("Frames per second (default 4)."),
        window_id: windowIdSchema.describe("Record only this window's rect (from agent_cua_list_windows); omit for the whole primary monitor."),
        confirm: z.boolean().describe("Record the screen: pass true to acknowledge."),
        timeoutMs: z.number().int().positive().max(TIMEOUT_MAX).optional().describe("Sidecar/job timeout in ms."),
        async: z.boolean().optional().describe("Return a jobId immediately instead of waiting (auto for clips > 8s to survive the proxy's ~10s idle cut)."),
      },
    },
    async (raw) => {
      const args = raw as unknown as Args;
      const startedAt = Date.now();
      const auditCall = (ok: boolean, error?: string, extra?: Record<string, unknown>): void => {
        auditToolCall(audit, { op: "agent_cua_record", agent: args.agent, params: args, startedAt, ok, ...extra, error });
      };
      const fail = (error: string) => {
        auditCall(false, error);
        return toolJson({ ok: false, error }, true);
      };
      if (args.confirm !== true) return fail("agent_cua_record requires confirm: true (the clip records the whole screen)");

      const sidecarArgs: Record<string, number | boolean | string> = { confirm: true };
      if (args.fps) sidecarArgs.fps = args.fps;
      if (args.window_id) sidecarArgs.window_id = args.window_id;

      // ---- open-ended mode: start / stop / status ---------------------------
      if (args.operation) {
        if (args.operation === "start") {
          if (args.duration_sec) sidecarArgs.duration_sec = args.duration_sec;
        }
        if (args.operation !== "stop") {
          // start/status return at once, so a plain blocking request is fine.
          try {
            const outcome = await hub.request(
              args.agent,
              "record",
              { ...sidecarArgs, operation: args.operation },
              args.timeoutMs,
              { op: "agent_cua_record", params: args },
            );
            if (!outcome.ok) return fail(outcome.error ?? `cua record ${args.operation} failed`);
            auditCall(true, undefined, { operation: args.operation });
            return toolJson({ jobId: outcome.jobId, ...(outcome.meta ?? {}) });
          } catch (err) {
            auditCall(false, err instanceof Error ? err.message : String(err));
            return toolError(err);
          }
        }
        // stop: the agent encodes then answers; an async job keeps the HTTP
        // face from idling while a long clip encodes.
        let handle: ReturnType<typeof hub.requestAsync>;
        try {
          handle = hub.requestAsync(args.agent, "record", { ...sidecarArgs, operation: "stop" }, args.timeoutMs, {
            op: "agent_cua_record",
            params: args,
          });
        } catch (err) {
          auditCall(false, err instanceof Error ? err.message : String(err));
          return toolError(err);
        }
        void handle.promise.then(async (outcome) => {
          if (!outcome.ok) return;
          const meta = (outcome.meta ?? {}) as { path?: unknown };
          const remotePath = typeof meta.path === "string" ? meta.path : "";
          if (!remotePath) return;
          try {
            const clip = await fetchClip(args.agent, remotePath, args.timeoutMs);
            hub.updateRetainedOutcome(handle.jobId, {
              ...outcome,
              meta: {
                ...outcome.meta,
                ...clip,
                downloaded: true,
                ...(screenshotBaseUrl ? { downloadUrl: `${screenshotBaseUrl}${clip.downloadPath}` } : {}),
              },
            });
          } catch {
            // Leave the outcome as-is (agent-side path still reported).
          }
        });
        auditCall(true, undefined, { operation: "stop", jobId: handle.jobId });
        return toolJson({
          ok: true,
          agent: args.agent,
          jobId: handle.jobId,
          state: "running",
          note: "encoding the clip; poll with agent_jobs (status). When meta.downloaded is true, read meta.localPath / meta.downloadPath / meta.sha256.",
        });
      }

      // ---- fixed-length mode -----------------------------------------------
      const duration = args.duration_sec ?? 10;
      const useAsync = args.async === true || duration > 8;

      if (useAsync) {
        // Long clips cannot block the HTTP face: a proxy in front of it cuts
        // idle streams after ~10s, and capture alone takes `duration` seconds.
        // Start the job in the background, return a jobId immediately, and
        // pull the finished file into the screenshot dir when it settles.
        if (args.duration_sec) sidecarArgs.duration_sec = args.duration_sec;
        let handle: ReturnType<typeof hub.requestAsync>;
        try {
          handle = hub.requestAsync(args.agent, "record", sidecarArgs, args.timeoutMs, {
            op: "agent_cua_record",
            params: args,
          });
        } catch (err) {
          auditCall(false, err instanceof Error ? err.message : String(err));
          return toolError(err);
        }
        // Background: the agent's `record` job may return while encoding is
        // still running (split mode). Poll `record.status` until done, then
        // pull the finished file and attach its local path / sha256 to the
        // retained job outcome so the client sees them when polling agent_jobs.
        void handle.promise.then(async (outcome) => {
          if (!outcome.ok) return;
          let statusOutcome = outcome;
          let meta = (statusOutcome.meta ?? {}) as { path?: unknown; done?: unknown };
          const deadline = Date.now() + 300_000;
          while (meta.done !== true && Date.now() < deadline) {
            await new Promise((r) => setTimeout(r, 1_500));
            try {
              const polled = await hub.request(args.agent, "record.status", {}, args.timeoutMs, {
                op: "agent_cua_record",
                params: args,
                internal: true,
              });
              if (!polled.ok) break;
              statusOutcome = polled;
              meta = (statusOutcome.meta ?? {}) as { path?: unknown; done?: unknown };
            } catch {
              break;
            }
          }
          if (meta.done !== true) return; // still encoding; client keeps polling
          const remotePath = typeof meta.path === "string" ? meta.path : "";
          if (!remotePath) return;
          try {
            const clip = await fetchClip(args.agent, remotePath, args.timeoutMs);
            hub.updateRetainedOutcome(handle.jobId, {
              ...statusOutcome,
              meta: {
                ...(statusOutcome.meta ?? {}),
                ...meta,
                ...clip,
                downloaded: true,
                ...(screenshotBaseUrl ? { downloadUrl: `${screenshotBaseUrl}${clip.downloadPath}` } : {}),
              },
            });
          } catch {
            // Leave the outcome as-is (agent-side path still reported).
          }
        });

        auditCall(true, undefined, { async: true, jobId: handle.jobId });
        return toolJson({
          ok: true,
          agent: args.agent,
          jobId: handle.jobId,
          state: "running",
          note: "recording in progress; poll with agent_jobs (status). When meta.downloaded is true, read meta.localPath / meta.downloadPath / meta.sha256.",
        });
      }

      try {
        if (args.duration_sec) sidecarArgs.duration_sec = args.duration_sec;
        const outcome = await hub.request(args.agent, "record", sidecarArgs, args.timeoutMs, {
          op: "agent_cua_record",
          params: args,
        });
        if (!outcome.ok) return fail(outcome.error ?? "cua record failed");
        const meta = (outcome.meta ?? {}) as { path?: unknown; encoder?: unknown; frames?: unknown; fps?: unknown };
        const remotePath = typeof meta.path === "string" ? meta.path : "";
        if (!remotePath) return fail("cua record failed: sidecar returned no path");
        let clip: { localPath: string; bytes: number; sha256: string; downloadPath: string };
        try {
          clip = await fetchClip(args.agent, remotePath, args.timeoutMs);
        } catch (err) {
          return fail(`cua record failed: transfer error (${err instanceof Error ? err.message : String(err)})`);
        }
        const payload = {
          ok: true,
          agent: args.agent,
          localPath: clip.localPath,
          bytes: clip.bytes,
          sha256: clip.sha256,
          encoder: meta.encoder ?? "unknown",
          frames: meta.frames,
          fps: meta.fps,
          duration_sec: args.duration_sec ?? 10,
          downloadPath: clip.downloadPath,
          ...(screenshotBaseUrl ? { downloadUrl: `${screenshotBaseUrl}${clip.downloadPath}` } : {}),
        };
        auditCall(true, undefined, { bytes: clip.bytes });
        return toolJson(payload);
      } catch (err) {
        auditCall(false, err instanceof Error ? err.message : String(err));
        return toolError(err);
      }
    },
  );
}

// -------------------------------------------------------------------- browser

/**
 * agent_cua_browser: control of the browser the USER already runs, over the
 * Chrome DevTools Protocol of their real profile. On Chrome 136+ the user
 * enables chrome://inspect -> "Allow remote debugging" once (first touch of a
 * tab asks "Allow debugging?" once); on older Chrome (109 on Windows 7, where
 * that page does not exist) operation=enable relaunches the browser with the
 * debugging port instead. Reads use the DOM directly (url, text, tabs); click
 * resolves link/button text inside the page. agent_cua_get_window_state +
 * agent_cua_click remain the fallback for browsers without CDP (Firefox) and
 * non-browser windows.
 */
function registerAgentCuaBrowser(server: McpServer, hub: Hub, audit: AuditLog): void {
  interface Args {
    agent: string;
    operation: "state" | "open" | "navigate" | "text" | "tabs" | "click" | "search" | "enable";
    browser?: "chrome" | "msedge";
    url?: string;
    max_chars?: number;
    match?: string;
    nth?: number;
    target_id?: string;
    port?: number;
    confirm?: boolean;
    timeoutMs?: number;
  }
  const MUTATING = new Set(["open", "navigate", "click", "search", "enable"]);

  registerJobTool<Args>(server, hub, audit, {
    name: "agent_cua_browser",
    title: "Control the user's live browser (Chrome DevTools Protocol)",
    description:
      "Drives the browser the USER runs (their real profile, tabs and logins) through its DevTools-Protocol " +
      "port: state (url/title/text preview), tabs (list with target_id), text (page innerText), open (new " +
      "tab at url), navigate (current tab to url), click (nth enabled link/button whose text contains " +
      "`match`), enable (make the browser debuggable). Setup: on Chrome 136+ turn 'Allow remote " +
      "debugging' on at chrome://inspect/#remote-debugging once (the first touch of each tab then shows " +
      "an 'Allow debugging?' prompt the user accepts once); on older Chrome (109 on Windows 7, no such " +
      "page) run enable first, which closes and relaunches the browser with --remote-debugging-port. " +
      "Firefox is not supported - for it use agent_cua_get_window_state + agent_cua_click. " +
      "open/navigate/click/enable require confirm: true.",
    inputSchema: {
      agent: z.string().min(1).describe("Agent id or unique name from agents_list."),
      operation: z.enum(["state", "open", "navigate", "text", "tabs", "click", "search", "enable"]).describe("Browser operation to run."),
      browser: z.enum(["chrome", "msedge"]).optional().describe("Which browser to attach to (default: the one with debugging enabled)."),
      url: z.string().max(2048).optional().describe("http(s) or file:// URL for open/navigate."),
      max_chars: z.number().int().min(200).max(40_000).optional().describe("text: page text cap (default 8000)."),
      match: z.string().min(1).max(120).optional().describe("click: substring of the link/button text."),
      nth: z.number().int().min(0).max(50).optional().describe("click: which match to use (default 0)."),
      target_id: z.string().min(1).max(64).optional().describe("Target id (or prefix) from tabs to drive a specific tab."),
      port: z.number().int().min(1024).max(65535).optional().describe("enable: port to launch the browser with (default 9222)."),
      confirm: z.boolean().optional().describe("Required true for open/navigate/click/enable."),
      timeoutMs: z.number().int().positive().max(TIMEOUT_MAX).optional().describe("Job timeout in ms."),
    },
    options: {
      op: (args) => `agent_cua_browser_${args.operation}`,
      jobType: "browser",
      validate: (args) => {
        if (MUTATING.has(args.operation) && args.confirm !== true) return CONFIRM_HINT;
        if ((args.operation === "navigate" || args.operation === "open") &&
            !/^https?:\/\//i.test(args.url ?? "") && !(args.url ?? "").toLowerCase().startsWith("file://")) {
          return `${args.operation} requires a full http(s):// or file:// url`;
        }
        if (args.operation === "click" && !args.match) return "click requires 'match' (substring of a link/button text)";
        if (args.operation === "search" && !args.match) return "search requires 'match' (the query to type)";
        return null;
      },
      timeoutMs: (args) => args.timeoutMs,
      buildParams: (args) => ({
        operation: args.operation,
        ...(args.browser ? { browser: args.browser } : {}),
        ...(args.url ? { url: args.url } : {}),
        ...(args.max_chars ? { max_chars: args.max_chars } : {}),
        ...(args.match ? { match: args.match } : {}),
        ...(args.nth !== undefined ? { nth: args.nth } : {}),
        ...(args.target_id ? { target_id: args.target_id } : {}),
        ...(args.port ? { port: args.port } : {}),
        // enable is re-checked inside the agent (it closes and relaunches the
        // browser), so the gate travels with the job; the other operations are
        // gated here only.
        ...(args.operation === "enable" && args.confirm ? { confirm: true } : {}),
      }),
      buildResult: (outcome) => ({ jobId: outcome.jobId, ...(outcome.meta ?? {}) }),
    },
  });
}

