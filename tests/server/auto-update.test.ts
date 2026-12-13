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
  agent = new FakeAgent({ url: svc.wsUrl, token: TOKEN, name: "AU-0", build: "pascal", onLog: () => {} });
  const welcome = await agent.start();
  expect(welcome.pascalLatestVersion).toBeUndefined();
  expect(welcome.pascalBinaryUrl).toBeUndefined();
});

test("a pascal agent gets the pascal channel and the hub serves the binary", async () => {
  dir = mkdtempSync(join(tmpdir(), "mrc-au-pascal-"));
  const pascalBinary = join(dir, "rc-agent-pascal.exe");
  await Bun.write(pascalBinary, "fake-pascal-binary");

  const svc = startWith({
    agentLatestVersion: "1.2.3",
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

  // and the hub really serves the pascal binary
  const res = await fetch(`http://127.0.0.1:${svc.port}/agent/pascal.exe`);
  expect(res.status).toBe(200);
  expect(await res.text()).toBe("fake-pascal-binary");
});

test("a legacy hello (no build) gets no update fields", async () => {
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

test("the old .NET endpoints are gone", async () => {
  const svc = startWith({});
  for (const path of ["/agent/latest.exe", "/agent/legacy.exe", "/agent/legacy-x86.exe"]) {
    const res = await fetch(`http://127.0.0.1:${svc.port}${path}`);
    expect(res.status).toBe(404);
  }
});
