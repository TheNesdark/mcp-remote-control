import { afterEach, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FakeAgent } from "../../scripts/fake-agent.ts";
import { testServerConfig } from "../../scripts/test-utils.ts";
import { createService, type Service } from "../../server/src/service.ts";

const TOKEN = "auto-update-token";
let service: Service | null = null;
let agent: FakeAgent | null = null;
let dir = "";

afterEach(() => {
  agent?.stop();
  agent = null;
  service?.close();
  service = null;
  if (dir) rmSync(dir, { recursive: true, force: true });
  dir = "";
});

function startWith(overrides: Record<string, unknown>): Service {
  service = createService(testServerConfig(TOKEN, overrides as never));
  return service;
}

test("welcome omits update fields when the server publishes nothing", async () => {
  const svc = startWith({});
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-0", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.latestAgentVersion).toBeUndefined();
  expect(welcome.agentBinaryUrl).toBeUndefined();
});

test("welcome advertises the published agent version and binary", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-srv-"));
  const binary = join(dir, "rc-agent.exe");
  await Bun.write(binary, "fake-windows-binary");

  const svc = startWith({
    agentLatestVersion: "0.9.0",
    agentBinaryPath: binary,
    agentBinarySha256: "c".repeat(64),
  });

  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-1", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.latestAgentVersion).toBe("0.9.0");
  expect(welcome.agentBinaryUrl).toBe("/agent/latest.exe");
  expect(welcome.agentBinarySha256).toBe("c".repeat(64));

  // and the hub really serves it
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/latest.exe`);
  expect(res.status).toBe(200);
  expect(await res.text()).toBe("fake-windows-binary");
});

test("the sha256 is computed from the binary when MRC_AGENT_BINARY_SHA256 is unset", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-sha-"));
  const binary = join(dir, "rc-agent.exe");
  const content = "rebuilt-on-every-deploy";
  await Bun.write(binary, content);

  const svc = startWith({ agentLatestVersion: "0.9.0", agentBinaryPath: binary });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-3", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinarySha256).toBe(createHash("sha256").update(content).digest("hex"));
});

test("the binary endpoint 404s when no build is configured", async () => {
  const svc = startWith({});
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/latest.exe`);
  expect(res.status).toBe(404);
});

test("an absolute MRC_AGENT_BINARY_URL overrides the local endpoint", async () => {
  const svc = startWith({
    agentLatestVersion: "0.9.0",
    agentBinaryUrl: "https://cdn.example/rc-agent.exe",
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-2", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinaryUrl).toBe("https://cdn.example/rc-agent.exe");
});

test("welcome advertises a UNC path so same-LAN agents copy from the share", async () => {
  const svc = startWith({
    agentLatestVersion: "1.0.9",
    agentBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-109.exe",
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-4", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinaryUnc).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-109.exe");
});

test("a {version} placeholder in the UNC is filled with the announced version", async () => {
  const svc = startWith({
    agentLatestVersion: "1.0.9",
    agentBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-{version}.exe",
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-5", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinaryUnc).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-1.0.9.exe");
});

test("no UNC is advertised when MRC_AGENT_BINARY_UNC is unset", async () => {
  const svc = startWith({ agentLatestVersion: "1.0.9" });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-6", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinaryUnc).toBeUndefined();
});

test("welcome advertises the legacy source apart from the net8 binary", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-legacy-"));
  const binary = join(dir, "rc-agent-win7-x64.exe");
  const binaryX86 = join(dir, "rc-agent-win7-x86.exe");
  await Bun.write(binary, "fake-legacy-binary");
  await Bun.write(binaryX86, "fake-legacy-x86-binary");
  await Bun.write(join(dir, "rc-agent.exe"), "fake-net8-binary");

  startWith({
    agentLatestVersion: "1.0.9",
    agentBinaryPath: join(dir, "rc-agent.exe"),
    agentBinaryUncLegacy: "\\\\192.168.1.191\\Hermes\\rc-agent-win7-x64.exe",
    agentBinaryPathLegacy: binary,
    agentBinaryPathLegacyX86: binaryX86,
  });

  agent = new FakeAgent({ url: service!.wsUrl, token: TOKEN, name: "AU-7", onLog: () => {} });
  const welcome = await agent.start();
  // net8 source stays as usual...
  expect(welcome.agentBinaryUrl).toBe("/agent/latest.exe");
  // ...and the legacy build has its own URL, UNC and hash.
  expect(welcome.agentBinaryUrlLegacy).toBe("/agent/legacy.exe");
  expect(welcome.agentBinaryUncLegacy).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-win7-x64.exe");
  expect(welcome.agentBinarySha256Legacy).toBe(
    createHash("sha256").update("fake-legacy-binary").digest("hex"),
  );
  expect(welcome.agentBinaryUrlLegacyX86).toBe("/agent/legacy-x86.exe");
  expect(welcome.agentBinarySha256LegacyX86).toBe(
    createHash("sha256").update("fake-legacy-x86-binary").digest("hex"),
  );

  const res = await fetch(`http://127.0.0.1:${service!.port}/agent/legacy.exe`);
  expect(res.status).toBe(200);
  expect(await res.text()).toBe("fake-legacy-binary");
  const resX86 = await fetch(`http://127.0.0.1:${service!.port}/agent/legacy-x86.exe`);
  expect(resX86.status).toBe(200);
  expect(await resX86.text()).toBe("fake-legacy-x86-binary");
});

test("the legacy endpoint 404s when no legacy build is configured", async () => {
  const svc = startWith({});
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/legacy.exe`);
  expect(res.status).toBe(404);
});

test("a pascal agent gets the pascal channel only, never the .NET fields", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-pascal-"));
  const dotnetBinary = join(dir, "rc-agent.exe");
  const pascalBinary = join(dir, "rc-agent-pascal.exe");
  await Bun.write(dotnetBinary, "fake-net8-binary");
  await Bun.write(pascalBinary, "fake-pascal-binary");

  const svc = startWith({
    agentLatestVersion: "1.2.3",
    agentBinaryPath: dotnetBinary,
    agentBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent.exe",
    agentPascalBinaryPath: pascalBinary,
    agentPascalBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-pascal.exe",
  });

  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-P1", build: "pascal", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.pascalLatestVersion).toBe("1.2.3");
  expect(welcome.pascalBinaryUrl).toBe("/agent/pascal.exe");
  expect(welcome.pascalBinaryUnc).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-pascal.exe");
  expect(welcome.pascalBinarySha256).toBe(
    createHash("sha256").update("fake-pascal-binary").digest("hex"),
  );
  // The .NET channel must not leak into a pascal welcome.
  expect(welcome.latestAgentVersion).toBeUndefined();
  expect(welcome.agentBinaryUrl).toBeUndefined();
  expect(welcome.agentBinaryUnc).toBeUndefined();
  expect(welcome.agentBinarySha256).toBeUndefined();

  // and the hub really serves the pascal binary
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/pascal.exe`);
  expect(res.status).toBe(200);
  expect(await res.text()).toBe("fake-pascal-binary");
});

test("a .NET agent never sees the pascal fields", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-pascal2-"));
  const pascalBinary = join(dir, "rc-agent-pascal.exe");
  await Bun.write(pascalBinary, "fake-pascal-binary");

  const svc = startWith({
    agentLatestVersion: "1.2.3",
    agentPascalBinaryPath: pascalBinary,
    agentPascalBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-pascal.exe",
  });

  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-P2", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.latestAgentVersion).toBe("1.2.3");
  expect(welcome.pascalLatestVersion).toBeUndefined();
  expect(welcome.pascalBinaryUrl).toBeUndefined();
  expect(welcome.pascalBinaryUnc).toBeUndefined();
  expect(welcome.pascalBinarySha256).toBeUndefined();
});

test("a {version} placeholder in the pascal UNC is filled with the announced version", async () => {
  const svc = startWith({
    agentLatestVersion: "1.0.9",
    agentPascalBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-pascal-{version}.exe",
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-P3", build: "pascal", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.pascalLatestVersion).toBe("1.0.9");
  expect(welcome.pascalBinaryUnc).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-pascal-1.0.9.exe");
  // UNC-only publish: no HTTP endpoint is advertised.
  expect(welcome.pascalBinaryUrl).toBeUndefined();
});

test("the pascal sha256 is ignored when the hub does not serve the binary", async () => {
  const svc = startWith({
    agentLatestVersion: "1.0.9",
    agentPascalBinaryUnc: "\\\\192.168.1.191\\Hermes\\rc-agent-pascal.exe",
    agentPascalBinarySha256: "a".repeat(64),
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-P4", build: "pascal", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.pascalBinarySha256).toBeUndefined();
});

test("the pascal endpoint 404s when no pascal build is configured", async () => {
  const svc = startWith({});
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/pascal.exe`);
  expect(res.status).toBe(404);
});

test("a {version} placeholder in the legacy UNC is filled with the announced version", async () => {
  const svc = startWith({
    agentLatestVersion: "1.0.9",
    agentBinaryUncLegacy: "\\\\192.168.1.191\\Hermes\\rc-agent-{version}-win7.exe",
  });
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-8", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.agentBinaryUncLegacy).toBe("\\\\192.168.1.191\\Hermes\\rc-agent-1.0.9-win7.exe");
});
