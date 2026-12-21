import { expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { VERSION } from "@mrc/shared/version";
import { loadConfig } from "../../server/src/config.ts";

/**
 * The deployment should need as few environment variables as possible: paths
 * derive from MRC_DATA_DIR, the OTA version comes from the build and the agent
 * binary is found on its own inside the image layout.
 */
test("paths derive from MRC_DATA_DIR", () => {
  const config = loadConfig({ MRC_DATA_DIR: "/app/server/data" });
  expect(config.dataDir).toBe("/app/server/data");
  expect(config.dbPath).toBe("/app/server/data/mcp.db");
  expect(config.auditPath).toBe("/app/server/data/audit.jsonl");
  expect(config.screenshotDir).toBe("/app/server/data/screenshots");
  expect(config.screenshotKeep).toBe(0);
  expect(config.screenshotUrlTtlSec).toBe(3600);
  expect(loadConfig({ MRC_SCREENSHOT_KEEP: "50" }).screenshotKeep).toBe(50);
  expect(loadConfig({ MRC_SCREENSHOT_URL_TTL_SEC: "120" }).screenshotUrlTtlSec).toBe(120);
  expect(() => loadConfig({ MRC_SCREENSHOT_URL_TTL_SEC: "0" })).toThrow("MRC_SCREENSHOT_URL_TTL_SEC");
});

test("the OTA version comes from the build, not from the environment", () => {
  expect(loadConfig({}).agentLatestVersion).toBe(VERSION);
  expect(loadConfig({ MRC_AGENT_LATEST_VERSION: "9.9.9" }).agentLatestVersion).toBe(VERSION);
});

test("the pascal binary is auto-detected next to the data directory", () => {
  const root = mkdtempSync(join(tmpdir(), "mrc-cfg-pascal-"));
  const dataDir = join(root, "server", "data");
  mkdirSync(join(root, "agent"), { recursive: true });
  mkdirSync(dataDir, { recursive: true });
  const binary = join(root, "agent", "rc-agent-pascal.exe");
  writeFileSync(binary, "fake-pascal-agent");

  expect(loadConfig({ MRC_DATA_DIR: dataDir }).agentPascalBinaryPath).toBe(binary);
});

test("no pascal binary means OTA stays off", () => {
  const root = mkdtempSync(join(tmpdir(), "mrc-cfg-empty-"));
  const dataDir = join(root, "server", "data");
  mkdirSync(dataDir, { recursive: true });
  expect(loadConfig({ MRC_DATA_DIR: dataDir }).agentPascalBinaryPath).toBe("");
});

test("the pascal build has its own auto-update settings", () => {
  const config = loadConfig({
    MRC_AGENT_PASCAL_BINARY_URL: "https://cdn.example/rc-agent-pascal.exe",
    MRC_AGENT_PASCAL_BINARY_UNC: "\\\\share\\Hermes\\rc-agent-pascal.exe",
    MRC_AGENT_PASCAL_BINARY_SHA256: "EF".repeat(32),
    MRC_AGENT_PASCAL_PATH: "/opt/rc-agent-pascal.exe",
  });
  expect(config.agentPascalBinaryUrl).toBe("https://cdn.example/rc-agent-pascal.exe");
  expect(config.agentPascalBinaryUnc).toBe("\\\\share\\Hermes\\rc-agent-pascal.exe");
  expect(config.agentPascalBinarySha256).toBe("ef".repeat(32));
  expect(config.agentPascalBinaryPath).toBe("/opt/rc-agent-pascal.exe");
});

test("pascal auto-update is off by default", () => {
  const config = loadConfig({});
  expect(config.agentPascalBinaryUrl).toBe("");
  expect(config.agentPascalBinaryUnc).toBe("");
  expect(config.agentPascalBinarySha256).toBe("");
  expect(config.agentPascalBinaryPath).toBe("");
});

test("explicit MRC_AGENT_PASCAL_PATH still wins", () => {
  const config = loadConfig({ MRC_AGENT_PASCAL_PATH: "/opt/rc-agent-pascal.exe" });
  expect(config.agentPascalBinaryPath).toBe("/opt/rc-agent-pascal.exe");
});
