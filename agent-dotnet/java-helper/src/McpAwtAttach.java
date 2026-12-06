import com.sun.tools.attach.VirtualMachine;

/**
 * Directive launcher for McpAwtAgent: attach to a running JVM and load the
 * agent jar into it. The agent walks the AWT component tree and writes JSON
 * to the output path given as the agent option; this process only performs
 * the attach handshake. Run with the target JVM's own java executable so the
 * Attach API module matches the target:
 *   java --add-modules jdk.attach -cp mcp-awt-helper.jar McpAwtAttach <pid> <agentJar> <outFile>
 */
public class McpAwtAttach {
    public static void main(String[] args) throws Exception {
        if (args.length < 3) {
            System.err.println("usage: McpAwtAttach <pid> <agentJar> <outFile>");
            System.exit(2);
        }
        VirtualMachine vm = VirtualMachine.attach(args[0]);
        try {
            vm.loadAgent(args[1], args[2]);
        } finally {
            vm.detach();
        }
    }
}
