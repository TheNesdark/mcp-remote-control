import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "bun:test";

/**
 * Regression guard for the hotpatch ASM transform: emitting the delegate
 * call into the underlying writer during visitCode once produced
 * max_stack=0 (VerifyError at retransform time). This test runs the real
 * McpAwtAgent.transformMethodBody over a sample class and asserts the
 * patched method has stack>=2. Skipped when no JDK/helper build exists.
 */
const repoRoot = join(import.meta.dir, "..", "..");
const helperClasses = join(repoRoot, "agent-dotnet/java-helper/build/classes");
const asmJar = join(repoRoot, "agent-dotnet/java-helper/lib/asm-9.7.jar");
const hasToolchain =
  existsSync(join(helperClasses, "McpAwtAgent.class")) &&
  existsSync(asmJar) &&
  spawnSync("javac", ["-version"], { encoding: "utf8" }).status === 0;

const RUNNER = `
import java.io.File;
import java.lang.reflect.Method;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.*;
import java.util.*;

public class Runner {
  public static void main(String[] a) throws Exception {
    URL[] urls = { new File(a[0]).toURI().toURL(), new File(a[1]).toURI().toURL() };
    try (URLClassLoader cl = new URLClassLoader(urls, ClassLoader.getSystemClassLoader())) {
      Class<?> agent = Class.forName("McpAwtAgent", true, cl);
      Method m = agent.getMethod("transformMethodBody", byte[].class, String.class, Map.class);
      Map<String, String[]> patches = new HashMap<>();
      patches.put("Test#foo#()V", new String[] { "Delegate", "wrap" });
      byte[] patched = (byte[]) m.invoke(null, Files.readAllBytes(Paths.get(a[2])), "Test", patches);
      Path out = Paths.get(a[3]);
      Files.createDirectories(out);
      Files.write(out.resolve("Test.class"), patched);
      System.out.println("TRANSFORM_OK");
    }
  }
}
`;

describe.skipIf(!hasToolchain)("hotpatch ASM transform", () => {
  test(
    "replacement body gets max_stack>=2 (no VerifyError regression)",
    () => {
      const dir = mkdtempSync(join(tmpdir(), "hotpatch-test-"));
      writeFileSync(
        join(dir, "Test.java"),
        "public class Test { private void foo() { System.out.println(42); } " +
          "public static void main(String[] a) { new Test().foo(); } }\n",
      );
      writeFileSync(join(dir, "Runner.java"), RUNNER);
      const cp = `${asmJar}`;
      let r = spawnSync("javac", ["-cp", cp, "-d", dir, join(dir, "Test.java")], { encoding: "utf8" });
      expect(r.status).toBe(0);
      r = spawnSync("javac", ["-cp", `${helperClasses}:${asmJar}`, "-d", dir, join(dir, "Runner.java")], {
        encoding: "utf8",
      });
      expect(r.stderr).not.toContain("error:");
      expect(r.status).toBe(0);
      const outDir = join(dir, "out");
      r = spawnSync(
        "java",
        ["-cp", `${dir}:${helperClasses}:${asmJar}`, "Runner", helperClasses, asmJar, join(dir, "Test.class"), outDir],
        { encoding: "utf8" },
      );
      expect(r.stdout).toContain("TRANSFORM_OK");
      r = spawnSync("javap", ["-v", "-p", "-cp", outDir, "Test"], { encoding: "utf8" });
      expect(r.stdout).toMatch(/private void foo\(\);[\s\S]*?stack=[2-9]/);
    },
    60000,
  );
});
