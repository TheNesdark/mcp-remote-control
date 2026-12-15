/**
 * Wire protocol shared by the central server and the remote agents.
 *
 * One WebSocket text frame carries exactly one JSON message (see PLAN.md §2.3).
 * All protocol strings are English.
 */
import { z } from "zod";

export const PROTOCOL_VERSION = 1;
export const DEFAULT_WS_PORT = 8787;
export const AGENT_PATH = "/agent";
export const HEARTBEAT_INTERVAL_MS = 10_000;
/** A socket is considered dead after 3 missed heartbeats. */
export const HEARTBEAT_TIMEOUT_MS = 3 * HEARTBEAT_INTERVAL_MS;
/** Refuse frames larger than this. */
export const MAX_FRAME_BYTES = 1_048_576;
/** Job output kept in memory per stream before truncating. */
export const MAX_JOB_OUTPUT_BYTES = 1_048_576;

export const JOB_TYPES = [
  "exec",
  "fs.list",
  "fs.read",
  "fs.write",
  "fs.hash",
  "info",
  "ps.list",
  "ps.kill",
  "screenshot",
  "camera",
  "message",
  "restart",
  "cua",
  "browser",
  "record",
  "record.status",
  "diagnose",
  "settings",
  "printers.list",
  "printers.jobs",
  "printers.pause",
  "printers.resume",
  "printers.cancelJob",
  "printers.setDefault",
  "printers.testPage",
  "software.list",
  "devices.problems",
  "health.windows",
  "printers.add",
  "printers.remove",
  "registry.get",
  "registry.set",
  "registry.delete",
  "services.list",
  "services.start",
  "services.stop",
  "tasks.list",
  "eventlog.query",
  "disk.health",
  "updates.pending",
  "clipboard.get",
  "clipboard.set",
  "net.info",
  "terminal.open",
  "terminal.write",
  "terminal.read",
  "terminal.close",
  "fs.stat",
] as const;
export const JobType = z.enum(JOB_TYPES);
export type JobType = z.infer<typeof JobType>;

// ---------------------------------------------------------------------------
// File transfer limits
// ---------------------------------------------------------------------------

/** Hard cap for a single fs.read/fs.write chunk (base64 stays under the frame limit). */
export const FS_MAX_CHUNK_BYTES = 512 * 1024;
/** Default chunk used by the upload/download loops. */
export const FS_DEFAULT_CHUNK_BYTES = 256 * 1024;

// ---------------------------------------------------------------------------
// Job parameters
// ---------------------------------------------------------------------------

/** Shell used for `exec` jobs. `native` = cmd.exe on Windows, sh on POSIX. */
export const ShellType = z.enum(["native", "cmd", "powershell"]);
export type ShellType = z.infer<typeof ShellType>;

export const ExecParams = z.object({
  command: z.string().min(1),
  shell: ShellType.default("native"),
  cwd: z.string().min(1).optional(),
  env: z.record(z.string(), z.string()).optional(),
  stdin: z.string().optional(),
});
export type ExecParams = z.infer<typeof ExecParams>;

export const FsListParams = z.object({
  path: z.string().min(1),
  limit: z.number().int().positive().max(5_000).default(1_000),
});
export type FsListParams = z.infer<typeof FsListParams>;

export const FsReadParams = z.object({
  path: z.string().min(1),
  offset: z.number().int().nonnegative().default(0),
  length: z.number().int().positive().max(FS_MAX_CHUNK_BYTES).default(FS_DEFAULT_CHUNK_BYTES),
});
export type FsReadParams = z.infer<typeof FsReadParams>;

export const FsWriteParams = z.object({
  path: z.string().min(1),
  /** Payload chunk, always base64. */
  data: z.string(),
  mode: z.enum(["overwrite", "append"]).default("overwrite"),
  /** Create parent directories if missing. */
  mkdirs: z.boolean().default(false),
});
export type FsWriteParams = z.infer<typeof FsWriteParams>;

export const FsHashParams = z.object({
  path: z.string().min(1),
});
export type FsHashParams = z.infer<typeof FsHashParams>;

// ---------------------------------------------------------------------------
// Inventory / processes / screenshot
// ---------------------------------------------------------------------------

export const InfoParams = z.object({});
export type InfoParams = z.infer<typeof InfoParams>;

export const PS_SORTS = ["cpu", "mem", "pid", "name"] as const;
export const PsListParams = z.object({
  /** Case-insensitive substring match on process name or command line. */
  filter: z.string().optional(),
  top: z.number().int().positive().max(5_000).default(100),
  sort: z.enum(PS_SORTS).default("cpu"),
});
export type PsListParams = z.infer<typeof PsListParams>;

export const PsKillParams = z
  .object({
    pid: z.number().int().positive().optional(),
    /** Kill every process whose executable name matches (case-insensitive). */
    name: z.string().min(1).optional(),
    /** true = SIGKILL / taskkill /F; false = SIGTERM / taskkill without /F. */
    force: z.boolean().default(true),
    /** Kill the whole process tree rooted at each target. */
    tree: z.boolean().default(true),
  })
  .refine((value) => (value.pid === undefined) !== (value.name === undefined), {
    message: "provide exactly one of 'pid' or 'name'",
  });
export type PsKillParams = z.infer<typeof PsKillParams>;

export const SCREENSHOT_FORMATS = ["png", "jpeg"] as const;
/** Hard cap for a single screenshot payload, in bytes (agent capture + transfer). */
export const MAX_SCREENSHOT_BYTES = 20 * 1024 * 1024;
/**
 * Worst-case size of a base64-encoded screenshot plus JSON framing slack.
 * The agent streams the image in `job.output` chunks, so the server has to
 * allow more buffered output than a regular job (which is text-oriented).
 */
export const MAX_SCREENSHOT_BASE64_BYTES = Math.ceil((MAX_SCREENSHOT_BYTES * 4) / 3) + 16 * 1024;
export const ScreenshotParams = z.object({
  format: z.enum(SCREENSHOT_FORMATS).default("png"),
  /** JPEG quality (1-100); ignored for png. */
  quality: z.number().int().min(1).max(100).default(80),
});
export type ScreenshotParams = z.infer<typeof ScreenshotParams>;

export const RestartParams = z.object({
  /** Staged new binary (uploaded via agent_fs_transfer) to swap in before relaunch. */
  updatePath: z.string().min(1).optional(),
  /** Args for the relaunched process (defaults to the agent's own argv). */
  args: z.array(z.string().max(4096)).max(64).optional(),
});
export type RestartParams = z.infer<typeof RestartParams>;
// ---------------------------------------------------------------------------
// Own CUA engine (agent-dotnet/src/Cua.cs, the FlaUI/UIA3 port)
// ---------------------------------------------------------------------------

export const CUA_ARG = z.union([z.string().max(4096), z.number(), z.boolean()]);
export const CUA_ARGS = z.record(z.string().min(1).max(64), CUA_ARG);
export const CuaParams = z.object({
  /** Sidecar tool: list_windows, get_window_state, click, type_text, ... */
  tool: z.string().min(1).max(64),
  /** Flat string/number/boolean parameters forwarded verbatim to the sidecar CLI. */
  args: CUA_ARGS.default({}),
  /** Sidecar process timeout; the job still obeys the hub-level timeout. */
  timeoutMs: z.number().int().positive().max(120_000).optional(),
});
export type CuaParams = z.infer<typeof CuaParams>;

// ---------------------------------------------------------------------------
// Screen recording (agent-dotnet/src/Record.cs)
// ---------------------------------------------------------------------------

export const RecordParams = z.object({
  /**
   * Controls the capture window:
   * - undefined: record `duration_sec` seconds in one call (the original mode).
   * - "start": begin an open-ended recording and return immediately; the clip
   *   is only captured when "stop" arrives.
   * - "stop": end the open recording, encode it and return the finished clip.
   * - "status": report how long the open recording has been running.
   */
  operation: z.enum(["start", "stop", "status"]).optional(),
  duration_sec: z.number().int().min(1).max(600).optional(),
  fps: z.number().int().min(1).max(10).optional(),
  timeoutMs: z.number().int().positive().max(120_000).optional(),
});
export type RecordParams = z.infer<typeof RecordParams>;

// ---------------------------------------------------------------------------
// Live streaming (agent-dotnet/src/Stream.cs)
// ---------------------------------------------------------------------------

export const STREAM_SOURCES = ["screen", "camera"] as const;
export type StreamSource = (typeof STREAM_SOURCES)[number];

/**
 * Hard cap for the JPEG binary of one `stream.frame`. The agent base64-encodes
 * it inside a JSON frame, so staying well under MAX_FRAME_BYTES keeps the
 * WebSocket message valid with framing slack.
 */
export const MAX_STREAM_FRAME_BYTES = 512 * 1024;

/** Capture settings for one live stream (query params of /stream/<agent>). */
export const StreamSettings = z.object({
  source: z.enum(STREAM_SOURCES).default("screen"),
  fps: z.number().int().min(1).max(30).default(10),
  quality: z.number().int().min(1).max(100).default(60),
  /** Frames are scaled to this width at most (aspect kept, never upscaled). */
  maxWidth: z.number().int().min(160).max(4096).default(1600),
});
export type StreamSettings = z.infer<typeof StreamSettings>;

// ---------------------------------------------------------------------------
// Live-browser control over CDP (agent-dotnet/src/BrowserCdp.cs)
// ---------------------------------------------------------------------------

export const BrowserParams = z.object({
  operation: z.enum(["state", "open", "navigate", "text", "tabs", "click", "search"]),
  browser: z.enum(["chrome", "msedge"]).optional(),
  url: z.string().max(2048).optional(),
  max_chars: z.number().int().min(200).max(40_000).optional(),
  match: z.string().min(1).max(120).optional(),
  nth: z.number().int().min(0).max(50).optional(),
  /** Target id prefix from `tabs` to drive a specific tab. */
  target_id: z.string().min(1).max(64).optional(),
});
export type BrowserParams = z.infer<typeof BrowserParams>;


// ---------------------------------------------------------------------------
// Agent -> Server
// ---------------------------------------------------------------------------

export const HelloMsg = z.object({
  type: z.literal("hello"),
  proto: z.number().int().positive(),
  token: z.string().min(1),
  agentId: z.string().min(1).optional(),
  name: z.string().min(1).max(120),
  host: z.string().min(1),
  os: z.string().min(1),
  version: z.string().min(1),
  /** Which implementation this build is (absent = the .NET agent). */
  build: z.enum(["dotnet", "pascal"]).optional(),
  tags: z.array(z.string()).default([]),
  caps: z.array(z.string()).default([]),
  paused: z.boolean().default(false),
  /** Adapter MAC addresses (Pascal agents), so the hub can Wake-on-LAN the machine while it is offline. */
  macs: z.array(z.string().max(32)).max(64).default([]),
});

export const HeartbeatMsg = z.object({
  type: z.literal("heartbeat"),
  ts: z.number(),
  metrics: z
    .object({
      cpuPercent: z.number().optional(),
      memPercent: z.number().optional(),
      uptimeSec: z.number().optional(),
    })
    .optional(),
});

export const PresenceMsg = z.object({
  type: z.literal("presence"),
  paused: z.boolean(),
});

export const JobOutputMsg = z.object({
  type: z.literal("job.output"),
  jobId: z.string().min(1),
  stream: z.enum(["stdout", "stderr"]),
  seq: z.number().int().nonnegative(),
  data: z.string(),
  /** How to interpret `data` (default utf8). */
  encoding: z.enum(["utf8", "base64"]).default("utf8"),
});

export const JobResultMsg = z.object({
  type: z.literal("job.result"),
  jobId: z.string().min(1),
  ok: z.boolean(),
  exitCode: z.number().int().optional(),
  durationMs: z.number().nonnegative(),
  error: z.string().optional(),
  /** Structured per-job-type metadata (sizes, hashes, entries...). */
  meta: z.record(z.string(), z.unknown()).optional(),
});

/** One live-stream frame: a base64 JPEG that viewers render back-to-back. */
export const StreamFrameMsg = z.object({
  type: z.literal("stream.frame"),
  streamId: z.string().min(1),
  seq: z.number().int().nonnegative(),
  /** Base64 JPEG bytes (always JPEG for streaming). */
  data: z.string(),
  bytes: z.number().int().positive(),
});

export const StreamStateMsg = z.object({
  type: z.literal("stream.state"),
  streamId: z.string().min(1),
  status: z.enum(["started", "stopped", "error"]),
  error: z.string().optional(),
  fps: z.number().optional(),
});

export const AgentMsg = z.discriminatedUnion("type", [
  HelloMsg,
  HeartbeatMsg,
  PresenceMsg,
  JobOutputMsg,
  JobResultMsg,
  StreamFrameMsg,
  StreamStateMsg,
]);
export type AgentMsg = z.infer<typeof AgentMsg>;
export type HelloMsg = z.infer<typeof HelloMsg>;
export type HeartbeatMsg = z.infer<typeof HeartbeatMsg>;
export type PresenceMsg = z.infer<typeof PresenceMsg>;
export type JobOutputMsg = z.infer<typeof JobOutputMsg>;
export type JobResultMsg = z.infer<typeof JobResultMsg>;
export type StreamFrameMsg = z.infer<typeof StreamFrameMsg>;
export type StreamStateMsg = z.infer<typeof StreamStateMsg>;

// ---------------------------------------------------------------------------
// Server -> Agent
// ---------------------------------------------------------------------------

export const WelcomeMsg = z.object({
  type: z.literal("welcome"),
  agentId: z.string().min(1),
  serverTime: z.number(),
  heartbeatIntervalMs: z.number().int().positive(),
  /**
   * Migration source for legacy (.NET) hellos: the SAME published Pascal
   * binary, announced through the classic fields so a .NET agent replaces
   * itself with the Pascal build via its own OTA (download, sha256 and
   * stamped-version verification, swap, relaunch). The *Legacy variants
   * carry it too for net6/x64 agents; there is deliberately no *X86
   * variant because the Pascal binary is 64-bit only.
   */
  latestAgentVersion: z.string().min(1).optional(),
  agentBinaryUrl: z.string().min(1).optional(),
  agentBinaryUnc: z.string().min(1).optional(),
  agentBinarySha256: z.string().min(1).optional(),
  agentBinaryUrlLegacy: z.string().min(1).optional(),
  agentBinaryUncLegacy: z.string().min(1).optional(),
  agentBinarySha256Legacy: z.string().min(1).optional(),
  /**
   * Pascal build (agent-pascal, Free Pascal) auto-update source. Only
   * sent to agents whose hello carries `build: "pascal"`. The URL may be
   * a Windows UNC path instead (agents on the same LAN as the share copy
   * it directly, since the hub itself cannot read the share); the sha256
   * is verified by the agent before swapping when present.
   */
  pascalLatestVersion: z.string().min(1).optional(),
  pascalBinaryUrl: z.string().min(1).optional(),
  pascalBinaryUnc: z.string().min(1).optional(),
  pascalBinarySha256: z.string().min(1).optional(),
});

export const JobRequestMsg = z.object({
  type: z.literal("job.request"),
  jobId: z.string().min(1),
  jobType: JobType,
  params: z.unknown(),
  timeoutMs: z.number().int().positive(),
});

export const JobCancelMsg = z.object({
  type: z.literal("job.cancel"),
  jobId: z.string().min(1),
});

/** Ask an agent to start pushing frames for `streamId` (see StreamFrameMsg). */
export const StreamStartMsg = z.object({
  type: z.literal("stream.start"),
  streamId: z.string().min(1),
  source: z.enum(STREAM_SOURCES).default("screen"),
  fps: z.number().int().min(1).max(30).default(10),
  quality: z.number().int().min(1).max(100).default(60),
  maxWidth: z.number().int().min(160).max(4096).default(1600),
  /** Camera only: device name or 1-based index; absent = first device. */
  device: z.string().min(1).max(120).optional(),
});

export const StreamStopMsg = z.object({
  type: z.literal("stream.stop"),
  streamId: z.string().min(1),
});

export const PingMsg = z.object({
  type: z.literal("ping"),
  ts: z.number(),
});

export const ServerErrorMsg = z.object({
  type: z.literal("error"),
  code: z.string().min(1),
  message: z.string(),
});

export const ServerMsg = z.discriminatedUnion("type", [
  WelcomeMsg,
  JobRequestMsg,
  JobCancelMsg,
  StreamStartMsg,
  StreamStopMsg,
  PingMsg,
  ServerErrorMsg,
]);
export type ServerMsg = z.infer<typeof ServerMsg>;
export type WelcomeMsg = z.infer<typeof WelcomeMsg>;
export type JobRequestMsg = z.infer<typeof JobRequestMsg>;
export type JobCancelMsg = z.infer<typeof JobCancelMsg>;
export type StreamStartMsg = z.infer<typeof StreamStartMsg>;
export type StreamStopMsg = z.infer<typeof StreamStopMsg>;
export type PingMsg = z.infer<typeof PingMsg>;
export type ServerErrorMsg = z.infer<typeof ServerErrorMsg>;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

export type ParseResult<T> = { ok: true; msg: T } | { ok: false; error: string };

function parseWith<T>(schema: z.ZodType<T>, raw: string): ParseResult<T> {
  let json: unknown;
  try {
    json = JSON.parse(raw);
  } catch {
    return { ok: false, error: "invalid JSON" };
  }
  const res = schema.safeParse(json);
  if (!res.success) {
    const issue = res.error.issues[0];
    return {
      ok: false,
      error: issue ? `${issue.path.join(".") || "message"}: ${issue.message}` : "schema validation failed",
    };
  }
  return { ok: true, msg: res.data };
}

export function parseAgentMsg(raw: string): ParseResult<AgentMsg> {
  return parseWith(AgentMsg, raw);
}

export function parseServerMsg(raw: string): ParseResult<ServerMsg> {
  return parseWith(ServerMsg, raw);
}

export function encodeMsg(msg: AgentMsg | ServerMsg): string {
  return JSON.stringify(msg);
}

/** ws://host:8787 -> ws://host:8787/agent (custom paths are kept untouched). */
export function normalizeAgentUrl(raw: string): string {
  const url = new URL(raw);
  if (url.pathname === "" || url.pathname === "/") url.pathname = AGENT_PATH;
  return url.toString();
}
