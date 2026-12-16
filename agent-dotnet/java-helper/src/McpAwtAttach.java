import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.io.PrintWriter;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HashMap;
import java.util.Map;

/**
 * Directive launcher for McpAwtAgent: attach to a running JVM and load the
 * agent jar into it. Uses reflection only, so this class compiles for
 * Java 8 and runs on any attach-capable JVM: on JDK 9+ the caller adds
 * --add-modules jdk.attach; on Java 8 the caller puts lib/tools.jar on the
 * classpath. The agent walks the AWT component tree on the EDT and writes
 * JSON to the output path given as the agent option; this process only
 * performs the attach handshake.
 *
 * Modes:
 *  - one-shot: McpAwtAttach <pid> <agentJar> <options>
 *  - serve:    McpAwtAttach --serve <agentJar>
 *      Persistent launcher: ONE JVM stays alive and serves many attach
 *      operations over stdin/stdout, saving a JVM startup per operation
 *      (the attach + loadAgent handshake itself still happens per op,
 *      and the in-JVM agent still runs per op; nothing is cached inside
 *      the target JVM between operations). Protocol, one line per
 *      message, both directions base64 so any payload bytes survive:
 *        request:  base64("<pid>\t<mode>[\t<arg1>[\t<arg2>]]")
 *        response: "OK <base64 of the agent's JSON output file>" or
 *                  "ERR <base64 of the error message>"
 *      The line "QUIT" (or EOF) ends the loop. VirtualMachine handles
 *      are cached per pid and dropped/re-attached once on failure
 *      (target JVM restarted under the same pid string).
 */
public class McpAwtAttach {
    private static Method attachMethod;
    private static Method loadAgentMethod;
    private static Method detachMethod;
    private static final Map<String, Object> VMs = new HashMap<String, Object>();

    private static void ensureMethods() throws Exception {
        if (attachMethod != null) {
            return;
        }
        Class<?> vmClass = Class.forName("com.sun.tools.attach.VirtualMachine");
        attachMethod = vmClass.getMethod("attach", String.class);
        loadAgentMethod = vmClass.getMethod("loadAgent", String.class, String.class);
        detachMethod = vmClass.getMethod("detach");
    }

    public static void main(String[] args) throws Exception {
        if (args.length >= 2 && "--serve".equals(args[0])) {
            serve(args[1]);
            return;
        }
        if (args.length < 3) {
            System.err.println("usage: McpAwtAttach <pid> <agentJar> <options>");
            System.exit(2);
        }
        ensureMethods();
        Object vm = attachMethod.invoke(null, args[0]);
        try {
            loadAgentMethod.invoke(vm, args[1], args[2]);
        } finally {
            detachMethod.invoke(vm);
        }
    }

    private static Object vmFor(String pid) throws Exception {
        Object vm = VMs.get(pid);
        if (vm == null) {
            vm = attachMethod.invoke(null, pid);
            VMs.put(pid, vm);
        }
        return vm;
    }

    private static void dropVm(String pid) {
        Object vm = VMs.remove(pid);
        if (vm != null) {
            try {
                detachMethod.invoke(vm);
            } catch (Throwable ignored) {
            }
        }
    }

    private static void loadInto(String pid, String jar, String options) throws Exception {
        try {
            loadAgentMethod.invoke(vmFor(pid), jar, options);
        } catch (InvocationTargetException ite) {
            // Stale cached VM handle (target JVM restarted): drop it,
            // re-attach once, and retry the load a single time.
            dropVm(pid);
            loadAgentMethod.invoke(vmFor(pid), jar, options);
        }
    }

    private static void serve(String jar) throws Exception {
        ensureMethods();
        BufferedReader in = new BufferedReader(
                new InputStreamReader(System.in, StandardCharsets.UTF_8));
        PrintWriter out = new PrintWriter(
                new OutputStreamWriter(System.out, StandardCharsets.UTF_8), true);
        String line;
        while ((line = in.readLine()) != null) {
            line = line.trim();
            if (line.length() == 0) {
                continue;
            }
            if ("QUIT".equals(line)) {
                break;
            }
            String reply;
            try {
                String req = new String(Base64.getDecoder().decode(line), StandardCharsets.UTF_8);
                String[] f = req.split("\t", -1);
                String pid = f[0];
                String mode = f.length > 1 ? f[1] : "dump";
                File outFile = File.createTempFile("mrc-awt-" + pid + "-", ".json");
                StringBuilder opts = new StringBuilder();
                opts.append(outFile.getAbsolutePath()).append('\u0001').append(mode);
                if (f.length > 2) {
                    opts.append('\u0001').append(f[2]);
                }
                if (f.length > 3) {
                    opts.append('\u0001').append(f[3]);
                }
                loadInto(pid, jar, opts.toString());
                byte[] data = Files.readAllBytes(outFile.toPath());
                try {
                    outFile.delete();
                } catch (Throwable ignored) {
                }
                reply = "OK " + Base64.getEncoder().encodeToString(data);
            } catch (Throwable t) {
                Throwable cause = t instanceof InvocationTargetException && t.getCause() != null
                        ? t.getCause() : t;
                String msg = cause.getClass().getName() + ": " + cause.getMessage();
                if (msg.length() > 400) {
                    msg = msg.substring(0, 400);
                }
                reply = "ERR " + Base64.getEncoder().encodeToString(msg.getBytes(StandardCharsets.UTF_8));
            }
            out.println(reply);
            out.flush();
        }
        for (String pid : new ArrayList<String>(VMs.keySet())) {
            dropVm(pid);
        }
    }
}
