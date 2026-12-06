import java.lang.reflect.Method;

/**
 * Directive launcher for McpAwtAgent: attach to a running JVM and load the
 * agent jar into it. Uses reflection only, so this class compiles for
 * Java 8 and runs on any attach-capable JVM: on JDK 9+ the caller adds
 * --add-modules jdk.attach; on Java 8 the caller puts lib/tools.jar on the
 * classpath. The agent walks the AWT component tree on the EDT and writes
 * JSON to the output path given as the agent option; this process only
 * performs the attach handshake.
 */
public class McpAwtAttach {
    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            System.err.println("usage: McpAwtAttach <pid> <agentJar> <options>");
            System.exit(2);
        }
        Class<?> vmClass = Class.forName("com.sun.tools.attach.VirtualMachine");
        Method attach = vmClass.getMethod("attach", String.class);
        Method loadAgent = vmClass.getMethod("loadAgent", String.class, String.class);
        Method detach = vmClass.getMethod("detach");
        Object vm = attach.invoke(null, args[0]);
        try {
            loadAgent.invoke(vm, args[1], args[2]);
        } finally {
            detach.invoke(vm);
        }
    }
}
