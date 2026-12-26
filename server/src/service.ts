import type { Server } from "bun";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { basename } from "node:path";
import { AGENT_PATH, MAX_FRAME_BYTES } from "@mrc/shared";
import { AuditLog } from "./audit.ts";
import { createCfAccessValidator } from "./cf-access.ts";
import { screenshotBaseUrl, streamBaseUrl, type ServerConfig } from "./config.ts";
import { Hub, type WsData } from "./hub.ts";
import { logger, setLogLevel } from "./log.ts";
import { createMcpHttpHandler, MCP_HTTP_PATH } from "./mcp-http.ts";
import { HOSPITAL_ICON_PNG_BYTES, HOSPITAL_ICON_SVG, HOSPITAL_ICON_SVG_DATA_URI, SERVER_NAME } from "./server-info.ts";
import { createRegistry, type TokenRegistry } from "./registry.ts";
import { FILE_HTTP_PREFIX, handleFileRequest } from "./files-http.ts";
import { handleScreenshotRequest, SCREENSHOT_HTTP_PREFIX } from "./screenshots-http.ts";
import { handleStreamRequest, STREAM_HTTP_PREFIX } from "./stream-http.ts";
import { Streams } from "./streams.ts";
import { scheduleScreenshotPrune } from "./screenshots-retention.ts";
import { AgentStore } from "./store.ts";

/** TLS material for Bun.serve; undefined keeps the plain ws://+http:// faces. */
function tlsOptions(config: ServerConfig): { cert: string; key: string } | undefined {
  if (!config.tlsCertPath && !config.tlsKeyPath) return undefined;
  if (!config.tlsCertPath || !config.tlsKeyPath) {
    throw new Error("MRC_TLS_CERT and MRC_TLS_KEY must be set together");
  }
  return {
    cert: Bun.file(config.tlsCertPath),
    key: Bun.file(config.tlsKeyPath),
  } as unknown as { cert: string; key: string };
}

/** Auto-update: path where the hub hands out the published Pascal agent binary. */
export const AGENT_PASCAL_BINARY_PATH = "/agent/pascal.exe";

export interface Service {  server: Server<WsData>;
  hub: Hub;
  store: AgentStore;
  registry: TokenRegistry;
  audit: AuditLog;
  config: ServerConfig;
  /** Live-stream broker (agent fan-out for /stream/<agent>). */
  streams: Streams;
  port: number;
  wsUrl: string;
  /** Actual MCP-HTTP port (0 when disabled) and URL. */
  mcpHttpPort: number;
  mcpHttpUrl: string;
  close(): void;
}

/** Start the websocket hub that remote agents connect to. */
export function createService(config: ServerConfig, version = "0.0.0"): Service {
  const startedAt = Date.now();
  setLogLevel(config.logLevel);
  const store = new AgentStore(config.dbPath);
  const registry = createRegistry(store, {
    legacyToken: config.token,
    allowLegacy: !config.requireDbTokens,
  });
  const audit = new AuditLog(config.auditPath);

  // Auto-update (Pascal only). HTTP route: the hub serves the binary
  // itself, so it can hash it and let the agent verify the download.
  // UNC route: the build lives on a share the hub cannot read, so no
  // hash is published there; a configured sha256 is only honoured when
  // it comes from the file the hub actually serves. Agents verify the
  // UNC download by the version stamped in the binary instead.
  const servesPascalBinary = Boolean(config.agentPascalBinaryPath);
  let agentPascalBinarySha256 = servesPascalBinary ? config.agentPascalBinarySha256 : "";
  if (servesPascalBinary && !agentPascalBinarySha256) {
    try {
      const buf = readFileSync(config.agentPascalBinaryPath);
      agentPascalBinarySha256 = createHash("sha256").update(buf).digest("hex");
      logger.info("computed pascal agent binary sha256 from file", {
        path: config.agentPascalBinaryPath,
        sha256: agentPascalBinarySha256,
      });
    } catch (err) {
      logger.warn("could not read pascal agent binary for sha256", {
        path: config.agentPascalBinaryPath,
        error: String(err),
      });
    }
  }
  if (!servesPascalBinary && config.agentPascalBinarySha256) {
    logger.warn(
      "ignoring MRC_AGENT_PASCAL_BINARY_SHA256: the hub does not serve the pascal binary, so the hash cannot be verified",
      { sha256: config.agentPascalBinarySha256 },
    );
  }

  const hub = new Hub({
    registry,
    audit,
    heartbeatIntervalMs: config.heartbeatIntervalMs,
    heartbeatTimeoutMs: config.heartbeatTimeoutMs,
    defaultJobTimeoutMs: config.defaultJobTimeoutMs,
    maxJobOutputBytes: config.maxJobOutputBytes,
    maxJobsPerAgent: config.maxJobsPerAgent,
    maxJobsPerMinute: config.maxJobsPerMinute,
    maxRetainedJobs: config.maxRetainedJobs,
    retainedJobTtlMs: config.retainedJobTtlMs,
    ...(config.agentLatestVersion
      ? {
          update: {
            ...(servesPascalBinary || config.agentPascalBinaryUrl || config.agentPascalBinaryUnc
              ? { pascalLatestVersion: config.agentLatestVersion }
              : {}),
            ...(servesPascalBinary || config.agentPascalBinaryUrl
              ? { pascalBinaryUrl: config.agentPascalBinaryUrl || AGENT_PASCAL_BINARY_PATH }
              : {}),
            ...(config.agentPascalBinaryUnc ? { pascalBinaryUnc: config.agentPascalBinaryUnc } : {}),
            ...(agentPascalBinarySha256 ? { pascalBinarySha256: agentPascalBinarySha256 } : {}),
            // Migration: announce the same Pascal binary to legacy (.NET)
            // hellos through the classic update fields so a .NET agent
            // replaces itself with Pascal via its own OTA. The Legacy
            // variants point at the same x64 binary (no X86 variant).
            ...(servesPascalBinary || config.agentPascalBinaryUrl || config.agentPascalBinaryUnc
              ? { latestVersion: config.agentLatestVersion }
              : {}),
            ...(servesPascalBinary || config.agentPascalBinaryUrl
              ? {
                  binaryUrl: config.agentPascalBinaryUrl || AGENT_PASCAL_BINARY_PATH,
                  binaryUrlLegacy: config.agentPascalBinaryUrl || AGENT_PASCAL_BINARY_PATH,
                }
              : {}),
            ...(config.agentPascalBinaryUnc
              ? { binaryUnc: config.agentPascalBinaryUnc, binaryUncLegacy: config.agentPascalBinaryUnc }
              : {}),
            ...(agentPascalBinarySha256
              ? { binarySha256: agentPascalBinarySha256, binarySha256Legacy: agentPascalBinarySha256 }
              : {}),
          },
        }
      : {}),
  });
  // Live streams: the broker sends stream.start/stop through the hub and the
  // hub routes the agent's frames back to it.
  const streams = new Streams({ send: (agentId, msg) => hub.sendToAgent(agentId, msg) });
  hub.setStreams(streams);
  hub.start();
  // Bound the screenshot directory from previous runs before serving anything.
  scheduleScreenshotPrune(config.screenshotDir, config.screenshotKeep);

  if (config.requireDbTokens) {
    logger.info("auth mode: per-agent tokens only (legacy shared token disabled)");
  } else if (config.usingDefaultToken) {
    logger.warn("auth mode: insecure development token accepted; enroll agents and set MRC_REQUIRE_DB_TOKENS=1 for production");
  } else {
    logger.info("auth mode: shared MRC_TOKEN accepted alongside enrolled per-agent tokens");
  }

  const server = Bun.serve<WsData>({
    hostname: config.host,
    port: config.port,
    // Bun's default idleTimeout (10s) resets sockets whose handler awaits
    // longer than that; the binary/stream routes can legitimately take
    // longer, so keep them open well past the max job timeout (115s).
    idleTimeout: 180,
    tls: tlsOptions(config),
    fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === AGENT_PATH) {
        const upgraded = srv.upgrade(req, { data: { agentId: null } satisfies WsData });
        if (upgraded) return undefined;
        return new Response("websocket upgrade failed", { status: 400 });
      }
      if (url.pathname === "/") {
        // Browsers get a download page for the agent binary (the download
        // also starts on its own); API/health clients keep getting JSON.
        if ((req.headers.get("accept") ?? "").includes("text/html")) {
          const online = hub.list().filter((a) => a.online).length;
          const html = `<!doctype html>
<html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${SERVER_NAME} — agente</title>
<link rel="icon" type="image/svg+xml" href="${HOSPITAL_ICON_SVG_DATA_URI}">
<style>body{font-family:system-ui,sans-serif;margin:3rem auto;max-width:34rem;padding:0 1rem;color:#1a1a1a}
a.btn{display:inline-block;background:#2563eb;color:#fff;text-decoration:none;padding:.7rem 1.2rem;border-radius:.5rem;font-weight:600}
code{background:#f0f0f0;padding:.1rem .3rem;border-radius:.25rem}</style></head>
<body><h1>${SERVER_NAME}</h1>
<p>Hub del agente — versión ${version} · agentes en línea: ${online}</p>
<p><a class="btn" id="download" href="${AGENT_PASCAL_BINARY_PATH}">Descargar agente (rc-agent-pascal.exe)</a></p>
<p>Ejecuta el archivo descargado: conecta solo a este hub (IP y token embebidos).
El nombre del agente será el de este equipo; para otro nombre usa el instalador
<code>INSTALAR-AGENTE-PASCAL.bat</code> de la carpeta compartida.</p>
<script>window.addEventListener("load",function(){var a=document.getElementById("download");if(a)a.click();});</script>
</body></html>`;
          return new Response(html, {
            headers: { "content-type": "text/html; charset=utf-8" },
          });
        }
        return Response.json({
          service: "mcp-remote-control",
          ok: true,
          agents: hub.list().length,
        });
      }
      // Rich health for Docker HEALTHCHECK / monitoring: no jobs, no auth.
      if (url.pathname === "/health") {
        const stats = hub.stats();
        return Response.json({
          ok: true,
          version,
          uptimeSec: Math.round((Date.now() - startedAt) / 1000),
          agents: stats.agents,
          jobs: stats.jobs,
          lastAgentSeenAt: stats.lastAgentSeenAt ? new Date(stats.lastAgentSeenAt).toISOString() : null,
        });
      }
      // Auto-update: hand out the published Pascal agent binary (opt-in via
      // MRC_AGENT_PASCAL_PATH). Unauthenticated by design: the file is a
      // public program, and the agents themselves still need a token.
      if (url.pathname === AGENT_PASCAL_BINARY_PATH && config.agentPascalBinaryPath) {
        const file = Bun.file(config.agentPascalBinaryPath);
        return new Response(file, {
          headers: {
            "content-type": "application/octet-stream",
            "content-disposition": `attachment; filename="${basename(config.agentPascalBinaryPath)}"`,
          },
        });
      }
      // Live MJPEG streams on the PUBLISHED port, so a LAN browser can watch
      // (the MCP face with the same route stays internal). Token-protected:
      // bearer header or ?token=, like the MCP face.
      if (url.pathname.startsWith(STREAM_HTTP_PREFIX)) {
        return handleStreamRequest(req, { hub, streams, token: config.token });
      }
      return new Response("not found", { status: 404 });
    },
    websocket: {
      maxPayloadLength: MAX_FRAME_BYTES,
      open: () => {
        // Nothing to do until the first `hello` frame arrives.
      },
      message: (ws, message) =>
        hub.handleMessage(ws, typeof message === "string" ? message : Buffer.from(message).toString("utf8")),
      close: (ws) => hub.handleClose(ws),
    },
  });

  const port = server.port ?? config.port;
  const secure = Boolean(tlsOptions(config));
  const scheme = secure ? "wss" : "ws";
  const httpScheme = secure ? "https" : "http";
  const wsUrl = `${scheme}://${config.host}:${port}${AGENT_PATH}`;
  logger.info("websocket hub listening", { url: wsUrl });

  // Optional second face: MCP over Streamable HTTP for LAN clients
  // (persistent server under systemd; opencode connects as a remote server).
  let mcpServer: Server<unknown> | null = null;
  let mcpHttpPort = 0;
  let mcpHttpUrl = "";
  let closeMcpSessions: (() => void) | null = null;
  if (config.mcpHttpPort > 0) {
    if (config.usingDefaultToken) {
      logger.error("serving MCP over HTTP with the insecure development token; set a strong MRC_TOKEN");
    }
    // Cloudflare Access JWT (Managed OAuth) for clients arriving through
    // the public hostname — Gemini Custom Apps and similar. Disabled when
    // either pin is empty; the shared LAN Bearer token always works.
    const cfAccess =
      config.cfAccessTeamDomain && config.cfAccessAud
        ? createCfAccessValidator({
            teamDomain: config.cfAccessTeamDomain,
            aud: config.cfAccessAud,
            allowedEmails: config.cfAccessAllowedEmails,
          })
        : undefined;
    if (cfAccess) {
      logger.info("cloudflare access jwt auth enabled for mcp http", {
        teamDomain: config.cfAccessTeamDomain,
        aud: `${config.cfAccessAud.slice(0, 8)}…`,
        allowedEmails: config.cfAccessAllowedEmails.length,
      });
    }
    const handleMcp = createMcpHttpHandler(hub, {
      version,
      screenshotDir: config.screenshotDir,
      screenshotKeep: config.screenshotKeep,
      screenshotBaseUrl: screenshotBaseUrl(config),
      screenshotUrlTtlSec: config.screenshotUrlTtlSec,
      filesDir: config.filesDir,
      fileUrlTtlSec: config.fileUrlTtlSec,
      streamBaseUrl: streamBaseUrl(config),
      audit,
      bearerToken: config.token,
      ...(cfAccess ? { cfAccess } : {}),
    });
    closeMcpSessions = handleMcp.close;
    mcpServer = Bun.serve({
      hostname: config.host,
      port: config.mcpHttpPort,
      // Tool calls await agent jobs (default 30s, up to 115s per tool).
      // Bun's default idleTimeout (10s) reset the socket mid-job, which
      // clients see as ECONNRESET even though the job completed fine.
      idleTimeout: 180,
      tls: tlsOptions(config),
      fetch(req) {
        const url = new URL(req.url);
        // Screenshot downloads for clients on other machines (token-protected;
        // also accepts a Cloudflare Access JWT when configured).
        if (url.pathname.startsWith(SCREENSHOT_HTTP_PREFIX)) {
          return handleScreenshotRequest(req, config.screenshotDir, config.token, cfAccess);
        }
        if (url.pathname.startsWith(FILE_HTTP_PREFIX)) {
          return handleFileRequest(req, config.filesDir, config.token, cfAccess);
        }
        if (url.pathname.startsWith(STREAM_HTTP_PREFIX)) {
          return handleStreamRequest(req, { hub, streams, token: config.token });
        }
        if (url.pathname === "/icon.svg" && req.method === "GET") {
          return new Response(HOSPITAL_ICON_SVG, {
            headers: {
              "content-type": "image/svg+xml; charset=utf-8",
              "cache-control": "public, max-age=86400",
            },
          });
        }
        if ((url.pathname === "/icon.png" || url.pathname === "/favicon.ico") && req.method === "GET") {
          return new Response(HOSPITAL_ICON_PNG_BYTES, {
            headers: {
              "content-type": "image/png",
              "cache-control": "public, max-age=86400",
            },
          });
        }
        if (
          url.pathname === MCP_HTTP_PATH &&
          (req.method === "POST" || req.method === "GET" || req.method === "DELETE")
        ) {
          return handleMcp(req);
        }
        return new Response("not found", { status: 404 });
      },
    });
    mcpHttpPort = mcpServer.port ?? config.mcpHttpPort;
    mcpHttpUrl = `${httpScheme}://${config.host}:${mcpHttpPort}${MCP_HTTP_PATH}`;
    logger.info("mcp http listening", { url: mcpHttpUrl });
  }

  return {
    server,
    hub,
    store,
    registry,
    audit,
    config,
    streams,
    port,
    wsUrl,
    mcpHttpPort,
    mcpHttpUrl,
    close() {
      hub.shutdown();
      void server.stop(true);
      if (mcpServer) void mcpServer.stop(true);
      closeMcpSessions?.();
      registry.close();
    },
  };
}
