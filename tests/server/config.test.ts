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
  expect(config.screenshotKeep).toBe(200);
  expect(loadConfig({ MRC_SCREENSHOT_KEEP: "50" }).screenshotKeep).toBe(50);
});

test("the OTA version comes from the build, not from the environment", () => {
  expect(loadConfig({}).agentLatestVersion).toBe(VERSION);
  expect(loadConfig({ MRC_AGENT_LATEST_VERSION: "9.9.9" }).agentLatestVersion).toBe(VERSION);
});

test("the agent binary is auto-detected next to the data directory", () => {
  const root = mkdtempSync(join(tmpdir(), "mrc-cfg-"));
  const dataDir = join(root, "server", "data");
  mkdirSync(join(root, "agent"), { recursive: true });
  mkdirSync(dataDir, { recursive: true });
  const binary = join(root, "agent", "rc-agent.exe");
  writeFileSync(binary, "fake-agent");

  expect(loadConfig({ MRC_DATA_DIR: dataDir }).agentBinaryPath).toBe(binary);
});

test("the legacy binaries are auto-detected next to the data directory", () => {
  const root = mkdtempSync(join(tmpdir(), "mrc-cfg-legacy-"));
  const dataDir = join(root, "server", "data");
  mkdirSync(join(root, "agent"), { recursive: true });
  mkdirSync(dataDir, { recursive: true });
  const x64 = join(root, "agent", "rc-agent-win7-x64.exe");
  const x86 = join(root, "agent", "rc-agent-win7-x86.exe");
  writeFileSync(x64, "fake-agent-x64");
  writeFileSync(x86, "fake-agent-x86");

  const config = loadConfig({ MRC_DATA_DIR: dataDir });
  expect(config.agentBinaryPathLegacy).toBe(x64);
  expect(config.agentBinaryPathLegacyX86).toBe(x86);
});

test("no agent binary means OTA stays off", () => {
  const root = mkdtempSync(join(tmpdir(), "mrc-cfg-empty-"));
  const dataDir = join(root, "server", "data");
  mkdirSync(dataDir, { recursive: true });
  expect(loadConfig({ MRC_DATA_DIR: dataDir }).agentBinaryPath).toBe("");
});

test("explicit MRC_AGENT_BINARY_PATH still wins", () => {
  const config = loadConfig({ MRC_AGENT_BINARY_PATH: "/opt/rc-agent.exe" });
  expect(config.agentBinaryPath).toBe("/opt/rc-agent.exe");
});

test("the legacy build has its own auto-update settings", () => {
  const config = loadConfig({
    MRC_AGENT_BINARY_URL_LEGACY: "https://cdn.example/rc-agent-legacy.exe",
    MRC_AGENT_BINARY_UNC_LEGACY: "\\\\share\\Hermes\\rc-agent-win7-x64.exe",
    MRC_AGENT_BINARY_SHA256_LEGACY: "AB".repeat(32),
    MRC_AGENT_BINARY_PATH_LEGACY: "/opt/rc-agent-legacy.exe",
    MRC_AGENT_BINARY_URL_LEGACY_X86: "https://cdn.example/rc-agent-legacy-x86.exe",
    MRC_AGENT_BINARY_UNC_LEGACY_X86: "\\\\share\\Hermes\\rc-agent-win7-x86.exe",
    MRC_AGENT_BINARY_SHA256_LEGACY_X86: "CD".repeat(32),
    MRC_AGENT_BINARY_PATH_LEGACY_X86: "/opt/rc-agent-legacy-x86.exe",
  });
  expect(config.agentBinaryUrlLegacy).toBe("https://cdn.example/rc-agent-legacy.exe");
  expect(config.agentBinaryUncLegacy).toBe("\\\\share\\Hermes\\rc-agent-win7-x64.exe");
  expect(config.agentBinarySha256Legacy).toBe("ab".repeat(32));
  expect(config.agentBinaryPathLegacy).toBe("/opt/rc-agent-legacy.exe");
  expect(config.agentBinaryUrlLegacyX86).toBe("https://cdn.example/rc-agent-legacy-x86.exe");
  expect(config.agentBinaryUncLegacyX86).toBe("\\\\share\\Hermes\\rc-agent-win7-x86.exe");
  expect(config.agentBinarySha256LegacyX86).toBe("cd".repeat(32));
  expect(config.agentBinaryPathLegacyX86).toBe("/opt/rc-agent-legacy-x86.exe");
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

test("legacy auto-update is off by default", () => {
  const config = loadConfig({});
  expect(config.agentBinaryUrlLegacy).toBe("");
  expect(config.agentBinaryUncLegacy).toBe("");
  expect(config.agentBinarySha256Legacy).toBe("");
  expect(config.agentBinaryPathLegacy).toBe("");
  expect(config.agentBinaryUrlLegacyX86).toBe("");
  expect(config.agentBinaryUncLegacyX86).toBe("");
  expect(config.agentBinarySha256LegacyX86).toBe("");
  expect(config.agentBinaryPathLegacyX86).toBe("");
});
