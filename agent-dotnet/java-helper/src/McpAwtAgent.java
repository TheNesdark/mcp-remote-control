import java.awt.Component;
import java.awt.Container;
import java.awt.Point;
import java.awt.Window;
import java.io.FileOutputStream;
import java.io.OutputStreamWriter;
import java.io.PrintWriter;
import java.nio.charset.StandardCharsets;
import javax.swing.JPasswordField;
import javax.swing.SwingUtilities;

/**
 * Read-only AWT tree walker, loaded into a running JVM through the Attach API
 * (see McpAwtAttach). It exists because the Java Access Bridge only exposes
 * the AccessibleContext hierarchy: custom Swing containers (OutlookBar tabs,
 * hand-painted panels) report zero accessible children while their AWT
 * component tree is perfectly normal. Walking Container.getComponents() on
 * the EDT sees the real components, with their real text and screen bounds.
 *
 * Output is one JSON document (UTF-8) at the path given as the agent option:
 * windows[] plus a flat nodes[] list, each node tagged with its window index.
 * Password field contents are never written out.
 */
public class McpAwtAgent {
    private static PrintWriter out;
    private static int windowIndex;
    private static int nodes;

    public static void agentmain(final String args) {
        try {
            out = new PrintWriter(new OutputStreamWriter(
                new FileOutputStream(args), StandardCharsets.UTF_8));
            Runnable dump = new Runnable() {
                public void run() { dumpAll(); }
            };
            if (SwingUtilities.isEventDispatchThread()) {
                dump.run();
            } else {
                SwingUtilities.invokeAndWait(dump);
            }
            out.flush();
            out.close();
        } catch (Throwable t) {
            try {
                if (out == null) {
                    out = new PrintWriter(new OutputStreamWriter(
                        new FileOutputStream(args), StandardCharsets.UTF_8));
                }
                out.println("{\"error\":" + jsonString(t.getClass().getName() + ": " + t.getMessage()) + ",\"windows\":[],\"nodes\":[]}");
                out.flush();
                out.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private static void dumpAll() {
        out.println("{\"windows\":[");
        boolean firstWindow = true;
        StringBuilder nodeLines = new StringBuilder();
        for (Window w : Window.getWindows()) {
            if (!w.isShowing()) continue;
            int idx = windowIndex++;
            if (!firstWindow) out.println(",");
            firstWindow = false;
            Point loc;
            try {
                loc = w.getLocationOnScreen();
            } catch (Throwable t) {
                loc = new Point(w.getX(), w.getY());
            }
            out.print("{\"index\":" + idx
                + ",\"class\":" + jsonString(w.getClass().getName())
                + ",\"title\":" + jsonString(titleOf(w))
                + ",\"x\":" + loc.x + ",\"y\":" + loc.y
                + ",\"width\":" + w.getWidth() + ",\"height\":" + w.getHeight() + "}");
            dump(w, 1, idx, nodeLines);
        }
        out.println("],\"nodes\":[" + nodeLines.toString() + "]}");
    }

    private static void dump(Component c, int depth, int win, StringBuilder nodesOut) {
        if (nodes++ > 6000 || depth > 40) return;
        if (nodesOut.length() > 0) nodesOut.append(",");
        int[] b = screenBounds(c);
        String accName = "";
        String accRole = "";
        try {
            javax.accessibility.AccessibleContext ac = c.getAccessibleContext();
            if (ac != null) {
                if (ac.getAccessibleName() != null) accName = ac.getAccessibleName();
                if (ac.getAccessibleRole() != null) accRole = ac.getAccessibleRole().toString();
            }
        } catch (Throwable ignored) {
        }
        nodesOut.append("\n{\"w\":").append(win)
            .append(",\"d\":").append(depth)
            .append(",\"cls\":").append(jsonString(c.getClass().getName()))
            .append(",\"name\":").append(jsonString(orEmpty(c.getName())))
            .append(",\"text\":").append(jsonString(cleanText(textOf(c))))
            .append(",\"accName\":").append(jsonString(cleanText(accName)))
            .append(",\"accRole\":").append(jsonString(accRole))
            .append(",\"x\":").append(b[0]).append(",\"y\":").append(b[1])
            .append(",\"width\":").append(b[2]).append(",\"height\":").append(b[3])
            .append(",\"visible\":").append(c.isVisible())
            .append(",\"showing\":").append(c.isShowing())
            .append(",\"enabled\":").append(c.isEnabled())
            .append("}");
        if (c instanceof Container) {
            for (Component child : ((Container) c).getComponents()) {
                dump(child, depth + 1, win, nodesOut);
            }
        }
    }

    /** Screen bounds: exact when showing, accumulated offsets when not. */
    private static int[] screenBounds(Component c) {
        try {
            Point p = c.getLocationOnScreen();
            return new int[]{p.x, p.y, c.getWidth(), c.getHeight()};
        } catch (Throwable ignored) {
            int x = 0, y = 0;
            for (Component p = c; p != null && !(p instanceof Window); p = p.getParent()) {
                x += p.getX();
                y += p.getY();
            }
            Window w = SwingUtilities.getWindowAncestor(c);
            if (w != null) {
                try {
                    Point wp = w.getLocationOnScreen();
                    x += wp.x;
                    y += wp.y;
                } catch (Throwable ignored2) {
                    if (w != null) { x += w.getX(); y += w.getY(); }
                }
            }
            return new int[]{x, y, c.getWidth(), c.getHeight()};
        }
    }

    private static String textOf(Component c) {
        if (c instanceof JPasswordField) return "<password>";
        try {
            java.lang.reflect.Method m = c.getClass().getMethod("getText");
            Object v = m.invoke(c);
            if (v instanceof String) {
                String s = (String) v;
                return s.length() > 500 ? s.substring(0, 500) : s;
            }
        } catch (Throwable ignored) {
        }
        return "";
    }

    private static String titleOf(Window w) {
        if (w instanceof java.awt.Frame) return orEmpty(((java.awt.Frame) w).getTitle());
        if (w instanceof java.awt.Dialog) return orEmpty(((java.awt.Dialog) w).getTitle());
        return "";
    }

    /** Swing buttons often carry HTML labels; the tree should show plain text. */
    private static String cleanText(String s) {
        if (s == null) return "";
        String t = s.replaceAll("(?s)<[^>]+>", " ");
        t = t.replace("&nbsp;", " ").replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">");
        return t.replaceAll("\\s+", " ").trim();
    }

    private static String orEmpty(String s) {
        return s == null ? "" : s;
    }

    private static String jsonString(String s) {
        StringBuilder sb = new StringBuilder("\"");
        for (int i = 0; i < s.length(); i++) {
            char ch = s.charAt(i);
            switch (ch) {
                case '"': sb.append("\\\""); break;
                case '\\': sb.append("\\\\"); break;
                case '\n': sb.append("\\n"); break;
                case '\r': sb.append("\\r"); break;
                case '\t': sb.append("\\t"); break;
                default:
                    if (ch < 0x20) sb.append(String.format("\\u%04x", (int) ch));
                    else sb.append(ch);
            }
        }
        return sb.append("\"").toString();
    }
}
