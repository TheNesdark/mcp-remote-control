import java.awt.BorderLayout;
import java.awt.Component;
import java.awt.Container;
import java.awt.FlowLayout;
import java.awt.Frame;
import java.awt.Point;
import java.awt.Rectangle;
import java.awt.Window;
import java.awt.event.ActionEvent;
import java.awt.event.ActionListener;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStreamWriter;
import java.io.PrintWriter;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import javax.tools.Diagnostic;
import javax.tools.DiagnosticCollector;
import javax.tools.JavaCompiler;
import javax.tools.JavaFileObject;
import javax.tools.StandardJavaFileManager;
import javax.tools.ToolProvider;
import java.security.ProtectionDomain;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;
import javax.accessibility.AccessibleContext;
import javax.swing.AbstractButton;
import javax.swing.BorderFactory;
import javax.swing.BoxLayout;
import javax.swing.JButton;
import javax.swing.JComboBox;
import javax.swing.JDialog;
import javax.swing.JFrame;
import javax.swing.JLabel;
import javax.swing.JMenu;
import javax.swing.JMenuBar;
import javax.swing.JMenuItem;
import javax.swing.JPanel;
import javax.swing.JPasswordField;
import javax.swing.JScrollPane;
import javax.swing.JTabbedPane;
import javax.swing.JTable;
import javax.swing.JTextField;
import javax.swing.JTree;
import javax.swing.SwingUtilities;
import javax.swing.table.DefaultTableModel;
import javax.swing.table.TableModel;
import javax.swing.tree.TreePath;

/**
 * Read-only AWT tree walker (plus the small set of actions the CUA tools
 * need), loaded into a running JVM through the Attach API
 * (see McpAwtAttach). It exists because the Java Access Bridge only exposes
 * the AccessibleContext hierarchy: custom Swing containers (OutlookBar
 * tabs, hand-painted panels) report zero accessible children while their
 * AWT component tree is perfectly normal. Walking Container.getComponents()
 * on the EDT sees the real components, with their real text and bounds.
 *
 * Agent option format (loadAgent options): outFile [\u0001 mode [\u0001 arg1
 * [\u0001 arg2]]] where mode is dump (default), invoke, setText, or table.
 * invoke/setText/table take arg1 = flat node index within the window given
 * by arg2... see below: arg1 is "windowOrdinal:flatIndex" for invoke and
 * setText (setText arg2 is the base64 value), and "windowOrdinal:flatIndex:
 * maxRows" for table. Output is one JSON document (UTF-8).
 * Password field contents are never written out, and the only mutations
 * are the controller-requested button presses, text writes, combo
 * selections and tree-row activations the CUA tools explicitly ask for.
 */
public class McpAwtAgent {
    private static final int MAX_NODES = 8000;
    private static PrintWriter out;

    private static class Rec {
        Component comp;
        int treeRow = -1;
        int depth;
        String path;
        int[] bounds;
    }

    private static class WinRec {
        int ordinal;
        Window window;
        final List<Rec> recs = new ArrayList<Rec>();
    }

    private static Instrumentation INSTRUMENTATION;

    public static void agentmain(final String args) {
        runAgent(args);
    }

    public static void agentmain(final String args, Instrumentation inst) {
        INSTRUMENTATION = inst;
        runAgent(args);
    }

    private static void runAgent(final String args) {
        String[] parts = args.split("\u0001", -1);
        final String outFile = parts[0];
        final String mode = parts.length > 1 ? parts[1] : "dump";
        final String arg1 = parts.length > 2 ? parts[2] : "";
        final String arg2 = parts.length > 3 ? parts[3] : "";
        try {
            out = new PrintWriter(new OutputStreamWriter(
                new FileOutputStream(outFile), StandardCharsets.UTF_8));
            Runnable job = new Runnable() {
                public void run() { execute(mode, arg1, arg2); }
            };
            boolean direct = "patchDelegate".equals(mode) || "patchRestore".equals(mode)
                || "probeClass".equals(mode) || "snippetPatch".equals(mode);
            if (direct || SwingUtilities.isEventDispatchThread()) {
                job.run();
            } else {
                SwingUtilities.invokeAndWait(job);
            }
            out.flush();
            out.close();
        } catch (Throwable t) {
            Throwable cause = t instanceof InvocationTargetException && t.getCause() != null
                ? t.getCause() : t;
            try {
                if (out == null) {
                    out = new PrintWriter(new OutputStreamWriter(
                        new FileOutputStream(outFile), StandardCharsets.UTF_8));
                }
                out.println("{\"ok\":false,\"error\":"
                    + jsonString(cause.getClass().getName() + ": " + cause.getMessage())
                    + ",\"windows\":[],\"nodes\":[]}");
                out.flush();
                out.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private static void execute(String mode, String arg1, String arg2) {
        List<WinRec> wins = collectWindows();
        if ("invoke".equals(mode)) {
            doInvoke(wins, arg1);
        } else if ("setText".equals(mode)) {
            String value = arg2.length() == 0 ? ""
                : new String(Base64.getDecoder().decode(arg2), StandardCharsets.UTF_8);
            doSetText(wins, arg1, value);
        } else if ("table".equals(mode)) {
            doTable(wins, arg1);
        } else if ("panel".equals(mode)) {
            String host = arg1.length() == 0 ? "suministro" : arg1;
            String spec = arg2.length() == 0 ? null : decodeB64(arg2);
            doShowPanel(wins, host, spec);
        } else if ("panelClose".equals(mode)) {
            doHidePanel(wins);
        } else if ("addComp".equals(mode)) {
            doAddComp(wins, arg1, decodeB64(arg2));
        } else if ("removeComp".equals(mode)) {
            doRemoveComp(wins, arg1);
        } else if ("setProp".equals(mode)) {
            doSetProp(wins, arg1, arg2);
        } else if ("patchDelegate".equals(mode)) {
            doPatchDelegate(arg1, arg2);
        } else if ("snippetPatch".equals(mode)) {
            doSnippetPatch(arg1, arg2);
        } else if ("probeClass".equals(mode)) {
            doProbeClass(arg1, arg2);
        } else if ("patchRestore".equals(mode)) {
            doPatchRestore(arg1);
        } else {
            dumpJson(wins);
        }
    }

    // ---- modes ---------------------------------------------------------

    private static void doInvoke(List<WinRec> wins, String arg) {
        Rec rec = resolve(wins, arg);
        if (rec == null) { fail("no such node: " + arg); return; }
        Component c = rec.comp;
        String action = "none";
        if (rec.treeRow >= 0 && c instanceof JTree) {
            JTree tree = (JTree) c;
            TreePath p = tree.getPathForRow(rec.treeRow);
            if (p != null) {
                tree.setSelectionPath(p);
                tree.scrollPathToVisible(p);
                tree.requestFocusInWindow();
                pressEnterKey();
                action = "tree-select-enter";
            }
        } else if (c instanceof AbstractButton) {
            ((AbstractButton) c).doClick();
            action = "doClick";
        } else if (c instanceof JComboBox) {
            ((JComboBox) c).showPopup();
            action = "showPopup";
        } else {
            int[] b = rec.bounds != null ? rec.bounds : screenBounds(c);
            if (b[2] > 0 && b[3] > 0 && robotClick(b[0] + b[2] / 2, b[1] + b[3] / 2)) {
                action = "robot-click";
            }
        }
        out.println("{\"ok\":true,\"action\":" + jsonString(action) + ",\"windows\":[],\"nodes\":[]}");
    }

    private static void doSetText(List<WinRec> wins, String arg, String value) {
        Rec rec = resolve(wins, arg);
        if (rec == null) { fail("no such node: " + arg); return; }
        Component c = rec.comp;
        if (c instanceof JComboBox) {
            JComboBox combo = (JComboBox) c;
            Object match = null;
            for (int i = 0; i < combo.getItemCount(); i++) {
                Object item = combo.getItemAt(i);
                if (item != null && cleanText(String.valueOf(item)).equalsIgnoreCase(value.trim())) {
                    match = item;
                    break;
                }
            }
            if (match == null && combo.isEditable() && combo.getEditor() != null) {
                combo.getEditor().setItem(value);
            } else {
                combo.setSelectedItem(match != null ? match : value);
            }
            out.println("{\"ok\":true,\"action\":\"combo-select\",\"windows\":[],\"nodes\":[]}");
            return;
        }
        if (c instanceof javax.swing.text.JTextComponent) {
            ((javax.swing.text.JTextComponent) c).setText(value);
            out.println("{\"ok\":true,\"action\":\"setText\",\"windows\":[],\"nodes\":[]}");
            return;
        }
        fail("component does not accept text: " + c.getClass().getName());
    }

    private static void doTable(List<WinRec> wins, String arg) {
        String[] p = arg.split(":", -1);
        int winOrd = p.length > 0 ? parseInt(p[0], -1) : -1;
        int flat = p.length > 1 ? parseInt(p[1], -1) : -1;
        int maxRows = p.length > 2 ? parseInt(p[2], 200) : 200;
        Rec rec = resolve(wins, winOrd, flat);
        if (rec == null || !(rec.comp instanceof JTable)) {
            fail("no JTable at node: " + arg);
            return;
        }
        JTable table = (JTable) rec.comp;
        TableModel model = table.getModel();
        int cols = model.getColumnCount();
        int rows = model.getRowCount();
        int take = Math.min(rows, Math.max(0, maxRows));
        StringBuilder sb = new StringBuilder();
        sb.append("{\"ok\":true,\"columns\":[");
        for (int c = 0; c < cols; c++) {
            if (c > 0) sb.append(",");
            sb.append(jsonString(cleanText(String.valueOf(model.getColumnName(c)))));
        }
        sb.append("],\"rowCount\":").append(rows)
          .append(",\"truncated\":").append(rows > take)
          .append(",\"rows\":[");
        for (int r = 0; r < take; r++) {
            if (r > 0) sb.append(",");
            sb.append("[");
            for (int c = 0; c < cols; c++) {
                if (c > 0) sb.append(",");
                Object v = model.getValueAt(r, c);
                String s = v == null ? "" : String.valueOf(v);
                if (s.length() > 500) s = s.substring(0, 500);
                sb.append(jsonString(s));
            }
            sb.append("]");
        }
        sb.append("],\"windows\":[],\"nodes\":[]}");
        out.println(sb.toString());
    }

    // ---- tree collection ------------------------------------------------

    private static List<WinRec> collectWindows() {
        List<WinRec> wins = new ArrayList<WinRec>();
        int ord = 0;
        for (Window w : Window.getWindows()) {
            if (!w.isShowing()) continue;
            WinRec wr = new WinRec();
            wr.ordinal = ord++;
            wr.window = w;
            collect(w, 1, "", wr);
            wins.add(wr);
        }
        return wins;
    }

    private static void collect(Component c, int depth, String path, WinRec wr) {
        if (wr.recs.size() >= MAX_NODES || depth > 40) return;
        Rec r = new Rec();
        r.comp = c;
        r.treeRow = -1;
        r.depth = depth;
        r.path = path;
        r.bounds = screenBounds(c);
        wr.recs.add(r);
        if (c instanceof JTree) {
            JTree tree = (JTree) c;
            int rows = 0;
            try {
                rows = tree.getRowCount();
            } catch (Throwable ignored) {
            }
            for (int row = 0; row < rows; row++) {
                Rectangle rb = null;
                try {
                    rb = tree.getRowBounds(row);
                } catch (Throwable ignored) {
                }
                if (rb == null) continue;
                Rec tr = new Rec();
                tr.comp = c;
                tr.treeRow = row;
                tr.depth = depth + 1;
                tr.path = path + "/" + row + "r";
                int[] tb = r.bounds;
                tr.bounds = new int[]{tb[0] + rb.x, tb[1] + rb.y, rb.width, rb.height};
                wr.recs.add(tr);
            }
        }
        if (c instanceof Container) {
            Component[] kids = ((Container) c).getComponents();
            for (int i = 0; i < kids.length; i++) {
                String childPath = path.length() == 0 ? String.valueOf(i) : path + "/" + i;
                collect(kids[i], depth + 1, childPath, wr);
            }
        }
    }

    private static Rec resolve(List<WinRec> wins, String arg) {
        String[] p = arg.split(":", -1);
        int winOrd = p.length > 0 ? parseInt(p[0], -1) : -1;
        int flat = p.length > 1 ? parseInt(p[1], -1) : -1;
        return resolve(wins, winOrd, flat);
    }

    private static Rec resolve(List<WinRec> wins, int winOrd, int flat) {
        for (WinRec wr : wins) {
            if (wr.ordinal == winOrd && flat >= 0 && flat < wr.recs.size()) {
                return wr.recs.get(flat);
            }
        }
        return null;
    }

    // ---- dump serialization ----------------------------------------------

    private static void dumpJson(List<WinRec> wins) {
        StringBuilder sb = new StringBuilder();
        sb.append("{\"helperVersion\":\"1.0.88\",\"windows\":[");
        boolean firstWin = true;
        for (WinRec wr : wins) {
            if (!firstWin) sb.append(",");
            firstWin = false;
            Window w = wr.window;
            Point loc;
            try {
                loc = w.getLocationOnScreen();
            } catch (Throwable t) {
                loc = new Point(w.getX(), w.getY());
            }
            sb.append("{\"index\":").append(wr.ordinal)
              .append(",\"class\":").append(jsonString(w.getClass().getName()))
              .append(",\"title\":").append(jsonString(titleOf(w)))
              .append(",\"x\":").append(loc.x).append(",\"y\":").append(loc.y)
              .append(",\"width\":").append(w.getWidth())
              .append(",\"height\":").append(w.getHeight())
              .append(",\"dialog\":").append(w instanceof java.awt.Dialog)
              .append(",\"modal\":").append(w instanceof java.awt.Dialog
                  && ((java.awt.Dialog) w).isModal())
              .append("}");
        }
        sb.append("],\"nodes\":[");
        boolean firstNode = true;
        for (WinRec wr : wins) {
            for (Rec r : wr.recs) {
                if (!firstNode) sb.append(",");
                firstNode = false;
                boolean isRow = r.treeRow >= 0;
                String label = isRow ? treeRowLabel((JTree) r.comp, r.treeRow) : "";
                String accName = label;
                String accRole = "tree item";
                String text = label;
                if (!isRow) {
                    accName = "";
                    accRole = "";
                    try {
                        AccessibleContext ac = r.comp.getAccessibleContext();
                        if (ac != null) {
                            if (ac.getAccessibleName() != null) accName = ac.getAccessibleName();
                            if (ac.getAccessibleRole() != null) accRole = ac.getAccessibleRole().toString();
                        }
                    } catch (Throwable ignored) {
                    }
                    text = textOf(r.comp);
                }
                int[] b = r.bounds != null ? r.bounds : screenBounds(r.comp);
                sb.append("{\"w\":").append(wr.ordinal)
                  .append(",\"d\":").append(r.depth)
                  .append(",\"cls\":").append(jsonString(r.comp.getClass().getName()))
                  .append(",\"name\":").append(jsonString(orEmpty(r.comp.getName())))
                  .append(",\"path\":").append(jsonString(r.path))
                  .append(",\"row\":").append(r.treeRow)
                  .append(",\"text\":").append(jsonString(cleanText(text)))
                  .append(",\"accName\":").append(jsonString(cleanText(accName)))
                  .append(",\"accRole\":").append(jsonString(accRole))
                  .append(",\"x\":").append(b[0]).append(",\"y\":").append(b[1])
                  .append(",\"width\":").append(b[2]).append(",\"height\":").append(b[3])
                  .append(",\"visible\":").append(r.comp.isVisible())
                  .append(",\"showing\":").append(r.comp.isShowing())
                  .append(",\"enabled\":").append(r.comp.isEnabled())
                  .append("}");
            }
        }
        sb.append("]}");
        out.println(sb.toString());
    }

    private static String treeRowLabel(JTree tree, int row) {
        try {
            TreePath p = tree.getPathForRow(row);
            if (p == null) return "";
            Object last = p.getLastPathComponent();
            return last == null ? "" : String.valueOf(last);
        } catch (Throwable t) {
            return "";
        }
    }

    // ---- embedded panel --------------------------------------------------
    // A small control panel docked at the bottom of the target app's main
    // frame (added to its content pane, so the app's own layout manager
    // sizes it and nothing else is disturbed). Its buttons drive the app
    // through the same component search this agent uses for dumps/actions.
    // Removing it is panelClose (or its own "Cerrar panel" button); it does
    // not persist across an app restart.

    private static void doShowPanel(List<WinRec> wins, String hostWanted, String spec) {
        // Preferred host: the SUMINISTRO internal frame itself (the panel
        // becomes a temporary south strip inside that Genoma panel, added
        // at runtime and removed by panelClose / its own Cerrar button).
        // hostWanted "main" forces the main frame instead.
        Container content = null;
        String host = hostWanted;
        if (!"main".equalsIgnoreCase(hostWanted)) {
            content = findSuministroContent(wins);
            host = "suministro";
        }
        if (content == null) {
            Window target = null;
            long bestArea = -1;
            for (WinRec wr : wins) {
                if (wr.window instanceof JFrame) {
                    long area = (long) wr.window.getWidth() * wr.window.getHeight();
                    if (area > bestArea) { bestArea = area; target = wr.window; }
                }
            }
            if (target == null) { fail("no showing JFrame to dock the panel into"); return; }
            content = ((JFrame) target).getContentPane();
            host = "main-frame";
        }
        hidePanel();
        JPanel panel = spec == null ? buildPanel() : buildPanelFromSpec(spec);
        panel.setPreferredSize(new java.awt.Dimension(540, 150));
        content.add(panel, BorderLayout.SOUTH);
        content.revalidate();
        content.repaint();
        // The host layout may not be BorderLayout (Genoma's internal frames
        // ignore SOUTH and leave the panel at 0x0): pin explicit bounds at
        // the bottom-right of the content area so it is actually visible.
        int cw = content.getWidth();
        int ch = content.getHeight();
        if (cw > 0 && ch > 0) {
            panel.setBounds(Math.max(0, cw - 560), Math.max(0, ch - 170), 540, 150);
            panel.setVisible(true);
            content.revalidate();
            content.repaint();
        }
        out.println("{\"ok\":true,\"action\":\"panel-show\",\"host\":" + jsonString(host)
            + ",\"windows\":[],\"nodes\":[]}");
    }

    private static Container findSuministroContent(List<WinRec> wins) {
        for (WinRec wr : wins) {
            for (Rec r : wr.recs) {
                if (r.comp instanceof javax.swing.JInternalFrame) {
                    javax.swing.JInternalFrame f = (javax.swing.JInternalFrame) r.comp;
                    String t = f.getTitle();
                    if (t != null && t.trim().equalsIgnoreCase("SUMINISTRO")) {
                        return f.getContentPane();
                    }
                }
            }
        }
        return null;
    }

    private static JPanel buildPanel() {
        final JLabel estado = new JLabel("Listo");
        estado.setName("mcpPanelEstado");
        final JTextField termino = new JTextField(24);
        termino.setName("mcpPanelTermino");

        JButton bParam = new JButton("Ir a Parametrización");
        bParam.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                estado.setText(clickButtonByText("Parametrización")
                    ? "Parametrización: OK" : "No encontrado: Parametrización");
            }
        });
        JButton bSuministro = new JButton("Abrir Suministro");
        bSuministro.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                estado.setText(openTreeLeaf("Suministro")
                    ? "Suministro: seleccionado" : "No encontrado: Suministro");
            }
        });
        JButton bBuscar = new JButton("Buscar medicamento");
        bBuscar.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                String t = termino.getText().trim();
                if (t.length() == 0) {
                    estado.setText("Escribe un medicamento");
                    return;
                }
                selectTabByTitle("BÚSQUEDA");
                boolean campo = setFieldByAccName("Nombre", t);
                boolean boton = clickButtonByText("Buscar");
                estado.setText(campo && boton ? "Buscando: " + t : "No se pudo completar la búsqueda");
            }
        });
        JButton bCerrar = new JButton("Cerrar panel");
        bCerrar.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                hidePanel();
            }
        });

        JPanel panel = new JPanel();
        panel.setName("mcpPanel");
        panel.setLayout(new BoxLayout(panel, BoxLayout.Y_AXIS));
        panel.setBorder(BorderFactory.createTitledBorder("Panel MCP (agente)"));
        JLabel titulo = new JLabel("Control de esta ventana — el panel se quita con Cerrar");
        titulo.setName("mcpPanelTitulo");
        panel.add(titulo);
        JPanel fila1 = new JPanel();
        fila1.add(new JLabel("Medicamento:"));
        fila1.add(termino);
        fila1.add(bBuscar);
        panel.add(fila1);
        JPanel fila2 = new JPanel();
        fila2.add(bParam);
        fila2.add(bSuministro);
        fila2.add(bCerrar);
        panel.add(fila2);
        panel.add(estado);
        return panel;
    }

    private static boolean hidePanel() {
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if ("mcpPanel".equals(r.comp.getName())) {
                    Container parent = r.comp.getParent();
                    if (parent != null) {
                        parent.remove(r.comp);
                        parent.revalidate();
                        parent.repaint();
                    }
                    return true;
                }
            }
        }
        return false;
    }

    private static boolean clickButtonByText(String text) {
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if (r.treeRow >= 0 || !(r.comp instanceof AbstractButton)) continue;
                String acc = cleanText(accNameOf(r.comp));
                String txt = cleanText(textOf(r.comp));
                if (acc.equalsIgnoreCase(text) || txt.equalsIgnoreCase(text)) {
                    ((AbstractButton) r.comp).doClick();
                    return true;
                }
            }
        }
        return false;
    }

    private static boolean openTreeLeaf(String label) {
        // Prefer a row in a tree that is actually showing (the module
        // trees of inactive OutlookBar pages hold rows with the same
        // labels; activating those opens nothing visible).
        JTree fallbackTree = null;
        TreePath fallbackPath = null;
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if (r.treeRow < 0 || !(r.comp instanceof JTree)) continue;
                if (!label.equalsIgnoreCase(treeRowLabel((JTree) r.comp, r.treeRow))) continue;
                JTree tree = (JTree) r.comp;
                TreePath p = tree.getPathForRow(r.treeRow);
                if (p == null) continue;
                if (tree.isShowing()) return activateTreeRow(tree, p);
                if (fallbackTree == null) { fallbackTree = tree; fallbackPath = p; }
            }
        }
        return fallbackTree != null && activateTreeRow(fallbackTree, fallbackPath);
    }

    private static boolean activateTreeRow(JTree tree, TreePath p) {
        tree.setSelectionPath(p);
        tree.scrollPathToVisible(p);
        tree.requestFocusInWindow();
        try { Thread.sleep(250); } catch (Throwable ignored) { }
        pressEnterKey();
        return true;
    }

    private static boolean selectTabByTitle(String title) {
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if (!(r.comp instanceof JTabbedPane)) continue;
                JTabbedPane tabs = (JTabbedPane) r.comp;
                for (int i = 0; i < tabs.getTabCount(); i++) {
                    String t = tabs.getTitleAt(i);
                    if (t != null && t.trim().equalsIgnoreCase(title)) {
                        tabs.setSelectedIndex(i);
                        return true;
                    }
                }
            }
        }
        return false;
    }

    private static boolean setFieldByAccName(String accName, String value) {
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if (!(r.comp instanceof javax.swing.text.JTextComponent)) continue;
                if (r.comp instanceof JPasswordField) continue;
                if (accName.equalsIgnoreCase(cleanText(accNameOf(r.comp)))) {
                    ((javax.swing.text.JTextComponent) r.comp).setText(value);
                    return true;
                }
            }
        }
        return false;
    }

    private static String accNameOf(Component c) {
        try {
            AccessibleContext ac = c.getAccessibleContext();
            return ac != null && ac.getAccessibleName() != null ? ac.getAccessibleName() : "";
        } catch (Throwable t) {
            return "";
        }
    }

    // ---- spec-driven panel & hot component edits -------------------------
    // The panel is described by data (one component per line:
    // type|name|text|actionKind|actionArg, backslash-escaped), so new
    // panels and tweaks ship as MCP calls — no helper rebuild, no app
    // restart. Button actions are mini-specs executed against the app:
    //   clickText:<button text>                 press a button by text
    //   setField:<accName>=<value|@fieldName>   write a field by accessible name
    //   selectTab:<title>                       activate a tab by title
    //   openLeaf:<tree label>                   select tree row + Enter
    //   chain:<a>;<b>;...                       run actions in order
    //   none
    // addComp/removeComp/setProp apply the same idea to existing Genoma
    // panels: add a component into a container, remove one, or change
    // text/visible/enabled of one — all live, all reversible.

    private static void doHidePanel(List<WinRec> wins) {
        boolean found = hidePanel();
        out.println("{\"ok\":true,\"action\":\"panel-hide\",\"found\":" + found + ",\"windows\":[],\"nodes\":[]}");
    }

    private static JPanel buildPanelFromSpec(String spec) {
        JPanel panel = new JPanel();
        panel.setName("mcpPanel");
        panel.setLayout(new BoxLayout(panel, BoxLayout.Y_AXIS));
        panel.setBorder(BorderFactory.createTitledBorder("Panel MCP (agente)"));
        final JLabel estado = new JLabel("Listo");
        estado.setName("mcpPanelEstado");
        for (String line : spec.split("\n")) {
            if (line.trim().length() == 0) continue;
            Component c = buildComponent(parseLine(line), estado);
            if (c != null) panel.add(c);
        }
        panel.add(estado);
        return panel;
    }

    private static Component buildComponent(final String[] f, final JLabel estado) {
        String type = f.length > 0 ? f[0] : "";
        final String name = f.length > 1 ? f[1] : "";
        String text = f.length > 2 ? f[2] : "";
        final String kind = f.length > 3 ? f[3] : "none";
        final String arg = f.length > 4 ? f[4] : "";
        if ("label".equals(type)) {
            JLabel l = new JLabel(text);
            l.setName(name);
            l.setAlignmentX(Component.LEFT_ALIGNMENT);
            return l;
        }
        if ("field".equals(type)) {
            JTextField tf = new JTextField(text, 24);
            tf.setName(name);
            tf.setMaximumSize(new java.awt.Dimension(Short.MAX_VALUE, 28));
            return tf;
        }
        if ("checkbox".equals(type)) {
            final javax.swing.JCheckBox cb = new javax.swing.JCheckBox(text);
            cb.setName(name);
            cb.addActionListener(new ActionListener() {
                public void actionPerformed(ActionEvent e) {
                    estado.setText(executeActionSpec(kind, arg));
                }
            });
            return cb;
        }
        // default: button
        JButton b = new JButton(text);
        if (name.length() > 0) b.setName(name);
        b.setAlignmentX(Component.LEFT_ALIGNMENT);
        b.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                estado.setText(executeActionSpec(kind, arg));
            }
        });
        return b;
    }

    private static String executeActionSpec(String kind, String arg) {
        String k = kind == null ? "none" : kind.trim();
        String a = arg == null ? "" : arg;
        try {
            if (k.length() == 0 || "none".equals(k)) return "OK";
            if ("chain".equals(k)) {
                StringBuilder sb = new StringBuilder();
                for (String sub : a.split(";")) {
                    int colon = sub.indexOf(':');
                    String sk = colon < 0 ? sub.trim() : sub.substring(0, colon).trim();
                    String sa = colon < 0 ? "" : sub.substring(colon + 1);
                    if (sb.length() > 0) sb.append(" · ");
                    sb.append(executeActionSpec(sk, sa));
                }
                return sb.toString();
            }
            if ("clickText".equals(k)) {
                return clickButtonByText(a) ? "Clic: " + a : "No encontrado: " + a;
            }
            if ("setField".equals(k)) {
                int eq = a.indexOf('=');
                if (eq < 0) return "setField sin '='";
                String acc = a.substring(0, eq).trim();
                String val = a.substring(eq + 1);
                if (val.startsWith("@")) {
                    val = findFieldTextByName(val.substring(1).trim());
                }
                return setFieldByAccName(acc, val) ? "Campo " + acc + ": OK" : "Campo no encontrado: " + acc;
            }
            if ("commit".equals(k)) {
                // Focus the field and press Enter: several Genoma search
                // fields only commit their value to the search bean on
                // Enter/focusLost, so a programmatic setText alone leaves
                // the Buscar button searching with the previous term.
                for (WinRec wr : collectWindows()) {
                    for (Rec r : wr.recs) {
                        if (r.comp instanceof javax.swing.text.JTextComponent
                                && !(r.comp instanceof JPasswordField)
                                && a.equalsIgnoreCase(cleanText(accNameOf(r.comp)))) {
                            r.comp.requestFocusInWindow();
                            try { Thread.sleep(150); } catch (Throwable ignored) { }
                            pressEnterKey();
                            return "Commit: " + a;
                        }
                    }
                }
                return "Sin campo: " + a;
            }
            if ("selectTab".equals(k)) {
                return selectTabByTitle(a) ? "Pestaña: " + a : "Sin pestaña: " + a;
            }
            if ("openLeaf".equals(k)) {
                return openTreeLeaf(a) ? "Árbol: " + a : "Sin fila: " + a;
            }
            return "Acción desconocida: " + k;
        } catch (Throwable t) {
            return "Error: " + t.getMessage();
        }
    }

    private static String findFieldTextByName(String name) {
        for (WinRec wr : collectWindows()) {
            for (Rec r : wr.recs) {
                if (name.equals(r.comp.getName()) && r.comp instanceof javax.swing.text.JTextComponent) {
                    return ((javax.swing.text.JTextComponent) r.comp).getText();
                }
            }
        }
        return "";
    }

    private static void doAddComp(List<WinRec> wins, String arg, String line) {
        Rec parent = resolve(wins, arg);
        if (parent == null || !(parent.comp instanceof Container)) {
            fail("parent is not a container: " + arg);
            return;
        }
        if (parent.comp instanceof JTree || parent.comp instanceof javax.swing.JTabbedPane) {
            // Adding children to trees/tabbed panes via Container.add is not
            // meaningful; refuse rather than corrupt their models.
            fail("refusing to add into a tree/tabbed pane: " + arg);
            return;
        }
        final JLabel dummyEstado = new JLabel();
        Component nc = buildComponent(parseLine(line), dummyEstado);
        if (nc == null) { fail("bad component spec"); return; }
        Container pc = (Container) parent.comp;
        if (pc.getLayout() instanceof BorderLayout) {
            pc.add(nc, BorderLayout.SOUTH);
        } else {
            pc.add(nc);
        }
        pc.revalidate();
        pc.repaint();
        // Parents with a null/custom layout leave the new component at
        // 0x0: give it its preferred size pinned to the bottom-right.
        if (nc.getWidth() == 0 || nc.getHeight() == 0) {
            java.awt.Dimension pref = nc.getPreferredSize();
            int pw = Math.max(pref.width, 120);
            int ph = Math.max(pref.height, 26);
            int px = Math.max(0, pc.getWidth() - pw - 8);
            int py = Math.max(0, pc.getHeight() - ph - 8);
            nc.setBounds(px, py, pw, ph);
            nc.setVisible(true);
            pc.revalidate();
            pc.repaint();
        }
        int newIndex = -1;
        List<WinRec> after = collectWindows();
        for (WinRec wr : after) {
            for (int i = 0; i < wr.recs.size(); i++) {
                if (wr.recs.get(i).comp == nc) { newIndex = i; break; }
            }
            if (newIndex >= 0) break;
        }
        out.println("{\"ok\":true,\"action\":\"addComp\",\"index\":" + newIndex + ",\"windows\":[],\"nodes\":[]}");
    }

    private static void doRemoveComp(List<WinRec> wins, String arg) {
        Rec rec = resolve(wins, arg);
        if (rec == null) { fail("no such node: " + arg); return; }
        Container parent = rec.comp.getParent();
        if (parent == null) { fail("component has no parent"); return; }
        parent.remove(rec.comp);
        parent.revalidate();
        parent.repaint();
        out.println("{\"ok\":true,\"action\":\"removeComp\",\"windows\":[],\"nodes\":[]}");
    }

    private static void doSetProp(List<WinRec> wins, String arg, String propArg) {
        Rec rec = resolve(wins, arg);
        if (rec == null) { fail("no such node: " + arg); return; }
        if (rec.treeRow >= 0) { fail("tree rows have no settable properties"); return; }
        int eq = propArg.indexOf('=');
        if (eq < 0) { fail("setProp expects key=value"); return; }
        String key = propArg.substring(0, eq).trim();
        String value = decodeB64(propArg.substring(eq + 1));
        Component c = rec.comp;
        int targetW = -1;
        int targetH = -1;
        boolean directBounds = false;
        if ("text".equals(key)) {
            if (c instanceof AbstractButton) ((AbstractButton) c).setText(value);
            else if (c instanceof JLabel) ((JLabel) c).setText(value);
            else if (c instanceof javax.swing.text.JTextComponent)
                ((javax.swing.text.JTextComponent) c).setText(value);
            else { fail("component has no text property: " + c.getClass().getName()); return; }
        } else if ("visible".equals(key)) {
            c.setVisible(Boolean.parseBoolean(value.trim()));
        } else if ("enabled".equals(key)) {
            c.setEnabled(Boolean.parseBoolean(value.trim()));
        } else if ("width".equals(key) || "height".equals(key) || "size".equals(key)) {
            java.awt.Dimension pref = c.getPreferredSize();
            int w = pref.width;
            int h = pref.height;
            if ("width".equals(key)) {
                w = parseInt(value.trim(), -1);
            } else if ("height".equals(key)) {
                h = parseInt(value.trim(), -1);
            } else {
                String[] wh = value.trim().toLowerCase().split("x|,", -1);
                if (wh.length == 2) { w = parseInt(wh[0], -1); h = parseInt(wh[1], -1); }
            }
            if (w <= 0 || h <= 0) { fail("bad size value: " + value); return; }
            if ("width".equals(key) && c.getHeight() > 0) h = c.getHeight();
            if ("height".equals(key) && c.getWidth() > 0) w = c.getWidth();
            java.awt.Dimension dim = new java.awt.Dimension(w, h);
            c.setPreferredSize(dim);
            c.setMinimumSize(dim);
            c.setMaximumSize(dim);
            c.setSize(w, h);
            targetW = w;
            targetH = h;
            directBounds = true;
        } else if ("x".equals(key) || "y".equals(key)) {
            int pos = parseInt(value.trim(), -1);
            if (pos < 0) { fail("bad position value: " + value); return; }
            if ("x".equals(key)) c.setBounds(pos, c.getY(), c.getWidth(), c.getHeight());
            else c.setBounds(c.getX(), pos, c.getWidth(), c.getHeight());
            directBounds = true;
        } else if ("dx".equals(key) || "dy".equals(key)) {
            int delta = parseInt(value.trim(), 0);
            if ("dx".equals(key)) c.setBounds(c.getX() + delta, c.getY(), c.getWidth(), c.getHeight());
            else c.setBounds(c.getX(), c.getY() + delta, c.getWidth(), c.getHeight());
            directBounds = true;
        } else {
            fail("unknown property: " + key + " (supported: text, visible, enabled, width, height, size, x, y, dx, dy)");
            return;
        }
        Container parent = c.getParent();
        if (directBounds) {
            // Size/position changes apply bounds directly WITHOUT
            // revalidating: Genoma's fixed-cell layouts restore the old
            // geometry on every validate pass, so the change is pinned
            // as-is (temporary, until the app lays out again) — min/pref/
            // max are set above so a later layout pass that honors them
            // keeps it too.
            if (targetW > 0) c.setBounds(c.getX(), c.getY(), targetW, targetH);
            if (parent != null) parent.repaint();
        } else if (parent != null) {
            parent.revalidate();
            parent.doLayout();
            Container grandParent = parent.getParent();
            if (grandParent != null) grandParent.doLayout();
            parent.repaint();
        }
        out.println("{\"ok\":true,\"action\":\"setProp\",\"width\":" + c.getWidth()
            + ",\"height\":" + c.getHeight() + ",\"windows\":[],\"nodes\":[]}");
    }

    // ---- hot code patching (Instrumentation retransformation)-----------
    // patchDelegate replaces the BODY of one already-loaded method with a
    // single delegation to a static helper in this agent, transforming the
    // ORIGINAL bytecode with ASM: the class schema (fields/methods) is
    // untouched, so the JVM accepts it. Genoma itself is never recompiled
    // or restarted; the original bytecode is backed up first and
    // patchRestore puts it back. spec = class|method|desc|delegateClass|
    // delegateMethod where the delegate is static void m(Object, Object[]).

    // Replaces the bodies of the methods listed in patchByKey
    // ("class#method#desc" -> [delegateInternalName, delegateMethod]) with
    // a straight-line delegation to a static helper. Public for tests.
    // No COMPUTE_* flags: original StackMap frames/maxs of untouched
    // methods are preserved verbatim. (COMPUTE_MAXS combined with emitting
    // into the underlying writer during visitCode produced max_stack=0 ->
    // VerifyError; the replacement body needs stack=2, set in visitMaxs.)
    public static byte[] transformMethodBody(byte[] buf, final String className,
            final Map<String, String[]> patchByKey) {
        ClassReader cr = new ClassReader(buf);
        ClassWriter cw = new ClassWriter(cr, 0);
        ClassVisitor cv = new ClassVisitor(Opcodes.ASM9, cw) {
            @Override
            public MethodVisitor visitMethod(int acc, String name, String desc,
                    String sig, String[] exc) {
                MethodVisitor mv = super.visitMethod(acc, name, desc, sig, exc);
                final String[] deleg = patchByKey.get(className + "#" + name + "#" + desc);
                if (deleg == null) return mv;
                final String delegateInternal = deleg[0];
                final String delegateMethod = deleg[1];
                int argSlots = 0;
                for (Type t : Type.getArgumentTypes(desc)) argSlots += t.getSize();
                final int neededLocals =
                    ((acc & Opcodes.ACC_STATIC) == 0 ? 1 : 0) + argSlots;
                return new MethodVisitor(Opcodes.ASM9, mv) {
                    @Override
                    public void visitCode() {
                        super.visitCode();
                        mv.visitVarInsn(Opcodes.ALOAD, 0);
                        mv.visitInsn(Opcodes.ACONST_NULL);
                        mv.visitMethodInsn(Opcodes.INVOKESTATIC, delegateInternal,
                            delegateMethod, "(Ljava/lang/Object;[Ljava/lang/Object;)V", false);
                        mv.visitInsn(Opcodes.RETURN);
                    }
                    @Override public void visitFrame(int t, int nl, Object[] l, int nt, Object[] s) { }
                    @Override public void visitInsn(int op) { }
                    @Override public void visitIntInsn(int op, int v) { }
                    @Override public void visitVarInsn(int op, int v) { }
                    @Override public void visitTypeInsn(int op, String t) { }
                    @Override public void visitFieldInsn(int op, String o, String n, String d) { }
                    @Override public void visitMethodInsn(int op, String o, String n, String d, boolean i) { }
                    @Override public void visitInvokeDynamicInsn(String n, String d, org.objectweb.asm.Handle h, Object... a) { }
                    @Override public void visitJumpInsn(int op, org.objectweb.asm.Label l) { }
                    @Override public void visitLabel(org.objectweb.asm.Label l) { }
                    @Override public void visitLdcInsn(Object v) { }
                    @Override public void visitIincInsn(int v, int i) { }
                    @Override public void visitTableSwitchInsn(int min, int max, org.objectweb.asm.Label d, org.objectweb.asm.Label... l) { }
                    @Override public void visitLookupSwitchInsn(org.objectweb.asm.Label d, int[] k, org.objectweb.asm.Label[] l) { }
                    @Override public void visitMultiANewArrayInsn(String d, int n) { }
                    @Override public void visitTryCatchBlock(org.objectweb.asm.Label s, org.objectweb.asm.Label e, org.objectweb.asm.Label h, String t) { }
                    @Override public void visitLocalVariable(String n, String d, String s, org.objectweb.asm.Label a, org.objectweb.asm.Label b, int i) { }
                    @Override public void visitLineNumber(int ln, org.objectweb.asm.Label s) { }
                    @Override public void visitMaxs(int a, int b) {
                        super.visitMaxs(2, Math.max(b, neededLocals));
                    }
                };
            }
        };
        cr.accept(cv, 0);
        return cw.toByteArray();
    }

    // snippetPatch: compile a Java source snippet IN THIS JVM (the target
    // app runs on a JDK), define it in the target class's loader/package
    // via MethodHandles.privateLookupIn(...).defineClass, then apply the
    // normal patchDelegate transform delegating to it. arg2 is
    // backupBase + \u0002 + base64(source). The snippet class must live in
    // the SAME package as the patched class and expose the delegate
    // method from the spec (static void m(Object, Object[])). New logic
    // ships as data (the source) — no agent redeploy needed to change it.
    // NOTE: patches are in-memory only; nothing reapplies them
    // automatically when the target app restarts.
    private static void doSnippetPatch(String spec, String arg2) {
        String[] parts = arg2.split("\u0002", -1);
        if (parts.length != 2) {
            fail("snippetPatch arg2 expects backupBase + \\u0002 + base64(source)");
            return;
        }
        String backupBase = parts[0];
        String source;
        try {
            // parts[1] is a FILE path on this machine (attach options are
            // length-limited; the caller writes the source to a temp file).
            java.io.File srcFile = new File(parts[1]);
            if (srcFile.isFile()) {
                source = new String(Files.readAllBytes(srcFile.toPath()), StandardCharsets.UTF_8);
            } else {
                source = new String(Base64.getDecoder().decode(parts[1]), StandardCharsets.UTF_8);
            }
            if (source.startsWith("\uFEFF")) source = source.substring(1);
        } catch (Throwable t) {
            fail("snippet source unreadable: " + causeChain(t));
            return;
        }
        String firstLine = spec.split("\n", -1)[0].trim();
        String[] p0 = firstLine.split("\\|", -1);
        if (p0.length != 5) {
            fail("snippetPatch spec expects class|method|desc|delegateClass|delegateMethod per line");
            return;
        }
        String targetClassName = p0[0];
        String snippetClassName = p0[3];
        java.util.List<Class<?>> copies = new java.util.ArrayList<Class<?>>();
        Class<?> target = null;
        if (INSTRUMENTATION != null) {
            for (Class<?> c : INSTRUMENTATION.getAllLoadedClasses()) {
                if (c.getName().equals(targetClassName)) {
                    copies.add(c);
                    if (target == null) target = c;
                }
            }
        }
        if (target == null) { fail("class not loaded: " + targetClassName); return; }
        byte[] snippetBytes;
        try {
            snippetBytes = compileSnippet(snippetClassName, source, target);
        } catch (Throwable t) {
            fail("snippet compile failed: " + causeChain(t));
            return;
        }
        try {
            // Reflective: privateLookupIn/defineClass are Java 9+ APIs and
            // this helper compiles with --release 8.
            // Define the snippet in EVERY loader that has a copy of the
            // target class: apps here run from several loaders (the app
            // loader and this agent's DefiningLoader), and a patched copy
            // can only resolve its delegate in its own loader. Defining
            // only in the first copy's loader leaves the running copy
            // failing with NoClassDefFoundError when the delegate fires.
            Method pli = java.lang.invoke.MethodHandles.class.getMethod("privateLookupIn",
                Class.class, java.lang.invoke.MethodHandles.Lookup.class);
            java.util.Set<ClassLoader> loaders = java.util.Collections.newSetFromMap(
                new java.util.IdentityHashMap<ClassLoader, Boolean>());
            int defined = 0;
            StringBuilder defineErrors = new StringBuilder();
            for (Class<?> copy : copies) {
                ClassLoader cl = copy.getClassLoader();
                if (!loaders.add(cl)) continue;
                try {
                    Object lookup = pli.invoke(null, copy,
                        java.lang.invoke.MethodHandles.lookup());
                    Method def = lookup.getClass().getMethod("defineClass", byte[].class);
                    def.invoke(lookup, snippetBytes);
                    defined++;
                } catch (Throwable t) {
                    String msg = causeChain(t);
                    if (msg.contains("duplicate class definition")) {
                        defined++;
                    } else {
                        defineErrors.append(cl).append(": ").append(msg).append("; ");
                    }
                }
            }
            if (defined == 0) {
                fail("snippet defineClass failed in all loaders: " + defineErrors);
                return;
            }
            // Initialize the snippet class in each loader that defined it.
            // Snippets may install themselves from a static block (deferred
            // to the EDT by the snippet), so hotpatching alone — with no
            // UI trigger button — is enough to apply a customization.
            for (ClassLoader cl : loaders) {
                if (cl == null) continue;
                try {
                    Class.forName(snippetClassName, true, cl);
                } catch (Throwable t) {
                    delegateLog("snippet init failed loader=" + cl + ": " + causeChain(t) + "\n");
                }
            }
        } catch (Throwable t) {
            fail("snippet defineClass failed: " + causeChain(t));
            return;
        }
        doPatchDelegate(spec, backupBase);
    }

    private static byte[] compileSnippet(String fqcn, String source, Class<?> target)
            throws Exception {
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        if (compiler == null) {
            throw new IllegalStateException(
                "no system Java compiler in this JVM (JRE without jdk.compiler?)");
        }
        String simple = fqcn.substring(fqcn.lastIndexOf('.') + 1);
        File dir = new File(System.getProperty("java.io.tmpdir"),
            "mrc-snippets/" + Math.abs(source.hashCode()) + "-" + simple);
        dir.mkdirs();
        File srcFile = new File(dir, simple + ".java");
        Files.write(srcFile.toPath(), source.getBytes(StandardCharsets.UTF_8));
        StringBuilder cp = new StringBuilder();
        String classPath = System.getProperty("java.class.path");
        if (classPath != null && classPath.length() > 0) cp.append(classPath);
        try {
            java.security.CodeSource cs = target.getProtectionDomain().getCodeSource();
            if (cs != null && cs.getLocation() != null) {
                if (cp.length() > 0) cp.append(File.pathSeparator);
                cp.append(new File(cs.getLocation().toURI()).getAbsolutePath());
            }
        } catch (Throwable ignored) {
        }
        try {
            java.security.CodeSource cs = McpAwtAgent.class.getProtectionDomain().getCodeSource();
            if (cs != null && cs.getLocation() != null) {
                if (cp.length() > 0) cp.append(File.pathSeparator);
                cp.append(new File(cs.getLocation().toURI()).getAbsolutePath());
            }
        } catch (Throwable ignored) {
        }
        DiagnosticCollector<JavaFileObject> diags = new DiagnosticCollector<JavaFileObject>();
        StandardJavaFileManager fm =
            compiler.getStandardFileManager(diags, null, StandardCharsets.UTF_8);
        Boolean ok;
        try {
            ok = compiler.getTask(null, fm, diags,
                Arrays.asList("-cp", cp.toString(), "-d", dir.getAbsolutePath(),
                    "-encoding", "UTF-8", "-proc:none"),
                null, fm.getJavaFileObjects(srcFile)).call();
        } finally {
            fm.close();
        }
        if (!Boolean.TRUE.equals(ok)) {
            StringBuilder sb = new StringBuilder();
            for (Diagnostic<? extends JavaFileObject> d : diags.getDiagnostics()) {
                sb.append("line ").append(d.getLineNumber()).append(": ")
                    .append(d.getMessage(null)).append("; ");
            }
            throw new IllegalStateException(sb.toString());
        }
        Path classFilePath = dir.toPath().resolve(
            fqcn.replace('.', File.separatorChar) + ".class");
        return Files.readAllBytes(classFilePath);
    }

    private static void doPatchDelegate(String spec, String backupBase) {
        if (INSTRUMENTATION == null) {
            fail("instrumentation not available (agent loaded without JVMTI capabilities)");
            return;
        }
        // spec may contain several newline-separated entries
        // (class|method|desc|delegateClass|delegateMethod), all applied in
        // ONE retransformation: successive retransform calls always start
        // from the ORIGINAL bytecode, so patching methods one call at a
        // time would silently drop earlier patches.
        final Map<String, String[]> patchByKey = new HashMap<String, String[]>();
        final List<String> classNames = new ArrayList<String>();
        for (String rawLine : spec.split("\n", -1)) {
            String line = rawLine.trim();
            if (line.length() == 0) continue;
            String[] p = line.split("\\|", -1);
            if (p.length != 5) {
                fail("patchDelegate spec expects class|method|desc|delegateClass|delegateMethod per line");
                return;
            }
            patchByKey.put(p[0] + "#" + p[1] + "#" + p[2],
                new String[] { p[3].replace('.', '/'), p[4] });
            if (!classNames.contains(p[0])) classNames.add(p[0]);
        }
        if (patchByKey.isEmpty()) { fail("patchDelegate spec is empty"); return; }
        final String className = classNames.get(0);
        final List<Class<?>> targets = new ArrayList<Class<?>>();
        for (Class<?> c : INSTRUMENTATION.getAllLoadedClasses()) {
            if (patchByKey.keySet().stream().anyMatch(k -> k.startsWith(c.getName() + "#"))) {
                targets.add(c);
            }
        }
        if (targets.isEmpty()) { fail("none of the classes are loaded: " + classNames); return; }
        for (Class<?> t : targets) {
            if (!INSTRUMENTATION.isModifiableClass(t)) {
                fail("class is not modifiable: " + t.getName() + " loader=" + t.getClassLoader());
                return;
            }
        }
        File base = new File(backupBase.length() == 0 ? "." : backupBase);
        File backupRoot = new File(base, String.valueOf(System.currentTimeMillis()));
        final File backupFile = new File(backupRoot,
            className.replace('.', File.separatorChar) + ".class");
        ClassFileTransformer transformer = new ClassFileTransformer() {
            public byte[] transform(ClassLoader loader, String cn, Class<?> c,
                    ProtectionDomain pd, byte[] buf) {
                if (c == null || !targets.contains(c)) return null;
                final File classBackup = new File(backupRoot,
                    c.getName().replace('.', File.separatorChar) + ".class");
                try {
                    classBackup.getParentFile().mkdirs();
                    Files.write(classBackup.toPath(), buf);
                } catch (Throwable ignored) {
                }
                byte[] patched = transformMethodBody(buf, c.getName(), patchByKey);
                try {
                    DefiningLoader child = new DefiningLoader(c.getClassLoader());
                    child.def(className, patched);
                    Files.write(new File(backupRoot, "diag.txt").toPath(),
                        ("childDefine=OK cn=" + cn + "\n").getBytes(StandardCharsets.UTF_8),
                        java.nio.file.StandardOpenOption.CREATE,
                        java.nio.file.StandardOpenOption.APPEND);
                } catch (Throwable t) {
                    try {
                        java.io.StringWriter sw2 = new java.io.StringWriter();
                        t.printStackTrace(new PrintWriter(sw2));
                        Files.write(new File(backupRoot, "diag.txt").toPath(),
                            ("childDefine=FAIL cn=" + cn + " err=" + causeChain(t) + "\nstack=\n" + sw2.toString())
                                .getBytes(StandardCharsets.UTF_8),
                            java.nio.file.StandardOpenOption.CREATE,
                            java.nio.file.StandardOpenOption.APPEND);
                    } catch (Throwable ignored2) {
                    }
                }
                try {
                    File patchedFile = new File(backupRoot,
                        "patched" + File.separator
                            + c.getName().replace('.', File.separatorChar) + ".class");
                    patchedFile.getParentFile().mkdirs();
                    Files.write(patchedFile.toPath(), patched);
                } catch (Throwable ignored) {
                }
                return patched;
            }
        };
        INSTRUMENTATION.addTransformer(transformer, true);
        try {
            INSTRUMENTATION.retransformClasses(targets.toArray(new Class<?>[0]));
        } catch (Throwable t) {
            try {
                backupRoot.mkdirs();
                String firstDelegate =
                    patchByKey.values().iterator().next()[0].replace('/', '.');
                String diag = "delegate=" + firstDelegate + " via target loader: "
                    + probeVia(firstDelegate, targets.get(0)) + "\nerror=" + causeChain(t) + "\n";
                if (t.getCause() != null && t.getCause().getMessage() != null) {
                    diag += "causeMsg=" + t.getCause().getMessage() + "\n";
                }
                java.io.StringWriter sw = new java.io.StringWriter();
                t.printStackTrace(new PrintWriter(sw));
                diag += "stack=\n" + sw.toString();
                Files.write(new File(backupRoot, "diag.txt").toPath(),
                    diag.getBytes(StandardCharsets.UTF_8),
                    java.nio.file.StandardOpenOption.CREATE,
                    java.nio.file.StandardOpenOption.APPEND);
            } catch (Throwable ignored) {
            }
            fail("retransform failed for " + className + ": " + causeChain(t));
            return;
        } finally {
            INSTRUMENTATION.removeTransformer(transformer);
        }
        StringBuilder loaders = new StringBuilder();
        for (Class<?> t : targets) {
            if (loaders.length() > 0) loaders.append(';');
            loaders.append(t.getClassLoader());
        }
        out.println("{\"ok\":true,\"action\":\"patchDelegate\",\"class\":"
            + jsonString(className) + ",\"methods\":" + patchByKey.size()
            + ",\"count\":" + targets.size()
            + ",\"loaders\":" + jsonString(loaders.toString())
            + ",\"backup\":" + jsonString(backupFile.getAbsolutePath())
            + ",\"windows\":[],\"nodes\":[]}");
    }

    // Diagnostic: is classToProbe visible from anchorClass's loader?
    private static void doProbeClass(String classToProbe, String anchorClass) {
        ClassLoader anchorLoader = null;
        String anchorLoaderName = "null";
        if (INSTRUMENTATION != null && anchorClass.length() > 0) {
            StringBuilder all = new StringBuilder();
            int matches = 0;
            for (Class<?> c : INSTRUMENTATION.getAllLoadedClasses()) {
                if (c.getName().equals(anchorClass)) {
                    matches++;
                    if (anchorLoader == null) anchorLoader = c.getClassLoader();
                    if (all.length() > 0) all.append(';');
                    String loc = "?";
                    try {
                        if (c.getProtectionDomain() != null
                                && c.getProtectionDomain().getCodeSource() != null) {
                            loc = String.valueOf(c.getProtectionDomain().getCodeSource().getLocation());
                        }
                    } catch (Throwable ignored) {
                    }
                    all.append("loader=").append(c.getClassLoader()).append(" loc=").append(loc);
                }
            }
            anchorLoaderName = matches + " copies: " + all.toString();
        }
        String viaAnchor = "no-anchor";
        try {
            Class<?> pc = Class.forName(classToProbe, false, anchorLoader);
            viaAnchor = "OK loader=" + pc.getClassLoader();
        } catch (Throwable t) {
            viaAnchor = "FAIL " + causeChain(t);
        }
        String viaSelf = "FAIL";
        try {
            Class<?> pc = Class.forName(classToProbe, false, McpAwtAgent.class.getClassLoader());
            viaSelf = "OK loader=" + pc.getClassLoader();
        } catch (Throwable t) {
            viaSelf = "FAIL " + causeChain(t);
        }
        out.println("{\"ok\":true,\"action\":\"probeClass\",\"class\":" + jsonString(classToProbe)
            + ",\"anchor\":" + jsonString(anchorClass)
            + ",\"anchorLoader\":" + jsonString(anchorLoaderName)
            + ",\"viaAnchor\":" + jsonString(viaAnchor)
            + ",\"viaSelf\":" + jsonString(viaSelf)
            + ",\"selfLoader\":" + jsonString(String.valueOf(McpAwtAgent.class.getClassLoader()))
            + ",\"windows\":[],\"nodes\":[]}");
    }

    private static void doPatchRestore(String backupRootPath) {
        if (INSTRUMENTATION == null) {
            fail("instrumentation not available (agent loaded without JVMTI capabilities)");
            return;
        }
        final File root = new File(backupRootPath);
        if (!root.isDirectory()) { fail("backup dir not found: " + backupRootPath); return; }
        final Map<String, byte[]> byName = new HashMap<String, byte[]>();
        try {
            collectClassFiles(root, root, byName);
        } catch (Throwable t) {
            fail("reading backups failed: " + causeChain(t));
            return;
        }
        if (byName.isEmpty()) { fail("no backed-up classes under " + backupRootPath); return; }
        List<Class<?>> targets = new ArrayList<Class<?>>();
        for (Class<?> c : INSTRUMENTATION.getAllLoadedClasses()) {
            if (byName.containsKey(c.getName())) targets.add(c);
        }
        if (targets.isEmpty()) { fail("none of the backed-up classes are loaded"); return; }
        ClassFileTransformer transformer = new ClassFileTransformer() {
            public byte[] transform(ClassLoader loader, String cn, Class<?> c,
                    ProtectionDomain pd, byte[] buf) {
                if (c == null) return null;
                byte[] orig = byName.get(c.getName());
                return orig;
            }
        };
        INSTRUMENTATION.addTransformer(transformer, true);
        try {
            INSTRUMENTATION.retransformClasses(targets.toArray(new Class<?>[0]));
        } catch (Throwable t) {
            fail("restore retransform failed: " + causeChain(t));
            return;
        } finally {
            INSTRUMENTATION.removeTransformer(transformer);
        }
        out.println("{\"ok\":true,\"action\":\"patchRestore\",\"count\":" + targets.size()
            + ",\"windows\":[],\"nodes\":[]}");
    }

    private static void collectClassFiles(File root, File dir, Map<String, byte[]> into)
            throws Exception {
        File[] files = dir.listFiles();
        if (files == null) return;
        for (File f : files) {
            if (f.isDirectory()) {
                collectClassFiles(root, f, into);
            } else if (f.getName().endsWith(".class")) {
                String rel = root.toPath().relativize(f.toPath()).toString();
                String name = rel.substring(0, rel.length() - 6)
                    .replace(File.separatorChar, '.');
                into.put(name, Files.readAllBytes(f.toPath()));
            }
        }
    }

    private static class DefiningLoader extends ClassLoader {
        DefiningLoader(ClassLoader parent) { super(parent); }
        Class<?> def(String n, byte[] b) { return defineClass(n, b, 0, b.length); }
    }

    private static String probeVia(String cn, Class<?> anchor) {
        try {
            Class<?> pc = Class.forName(cn, false, anchor.getClassLoader());
            return "OK loader=" + pc.getClassLoader();
        } catch (Throwable t) {
            return "FAIL " + causeChain(t);
        }
    }

    private static String causeChain(Throwable t) {
        StringBuilder sb = new StringBuilder();
        for (Throwable c = t; c != null; c = c.getCause()) {
            if (sb.length() > 0) sb.append(" <- ");
            sb.append(c.getClass().getName());
            if (c.getMessage() != null) sb.append(": ").append(c.getMessage());
            if (c.getCause() == c) break;
        }
        return sb.toString();
    }

    // Delegate for General.Llamadas.grabarRegistro()V: the original only
    // INSERTs a new g_llamadas row, so editing a loaded call never
    // persisted. This replacement UPDATEs the loaded row (empacado == 1,
    // Id from the grid model) and keeps the original INSERT for new calls.
    private static void delegateLog(String s) {
        try {
            File dir = new File(System.getProperty("java.io.tmpdir"), "mrc-hotpatch-backups");
            dir.mkdirs();
            Files.write(new File(dir, "mcp-delegate.log").toPath(),
                (s + "\n").getBytes(StandardCharsets.UTF_8),
                java.nio.file.StandardOpenOption.CREATE,
                java.nio.file.StandardOpenOption.APPEND);
        } catch (Throwable ignored) {
        }
    }

    public static void mcpLlamadasGrabarRegistro(Object self, Object[] args) {
        StringBuilder dlog = new StringBuilder("--- grabarRegistro delegate ---\n");
        try {
            Object frm = gf(self, "frmPersona");
            inv(frm, "grabar");
            Object consultas = gf(self, "consultas");
            Object xmt = gf(self, "xmt");
            int empacado = ((Number) gf(self, "empacado")).intValue();
            String[] lista = (String[]) gf(self, "listaServicios");
            Object cbo = gf(self, "cboServicio");
            int sel = ((Number) inv(cbo, "getSelectedIndex")).intValue();
            String idServicio = lista[sel];
            String numero = String.valueOf(inv(gf(self, "txtNumero"), "getText"));
            String recibe = String.valueOf(inv(gf(self, "txtRecibeLlamada"), "getText"));
            String detalle = String.valueOf(inv(gf(self, "txtDetalle"), "getText"));
            String idPersona = String.valueOf(inv(frm, "getIdPersona"));
            dlog.append("empacado=").append(empacado).append(" sel=").append(sel)
                .append(" idServicio=").append(idServicio).append(" idPersona=").append(idPersona)
                .append(" numero=").append(numero).append(" recibe=").append(recibe)
                .append(" detalle=").append(detalle).append("\n");
            Object txtNo = null;
            try {
                txtNo = Class.forName("Acceso.Principal").getField("txtNo").get(null);
            } catch (Throwable ignored) {
            }
            if (empacado == 1) {
                java.util.Map<String, String> gen = readGenericSpec();
                int idCol = 6;
                String sql = null;
                if (gen != null) {
                    try {
                        if (gen.get("idModeloCol") != null) {
                            idCol = Integer.parseInt(gen.get("idModeloCol").trim());
                        }
                    } catch (Throwable ignored) {
                    }
                    if (gen.get("sqlFile") != null) {
                        sql = readSqlTemplate(gen.get("sqlFile").trim());
                    }
                    if (sql == null && gen.get("sql") != null) {
                        sql = gen.get("sql").trim();
                    }
                }
                String idLlamada = loadedLlamadaId(self, txtNo, idCol);
                boolean fromGeneric = sql != null;
                if (sql == null) {
                    sql = readSqlTemplate("llamadas-update.sqltpl");
                }
                if (sql != null) {
                    sql = sql.replace("{idServicio}", idServicio)
                        .replace("{numero}", escSql(numero))
                        .replace("{recibe}", escSql(recibe))
                        .replace("{detalle}", escSql(detalle))
                        .replace("{idLlamada}", idLlamada)
                        .replace("{idPersona}", idPersona);
                    dlog.append(fromGeneric ? "usando spec generica (generic-spec.properties)\n"
                        : "usando plantilla llamadas-update.sqltpl\n");
                } else {
                    sql = "UPDATE g_llamadas SET Id_TipoServicio='" + idServicio
                        + "', Numero='" + escSql(numero)
                        + "', NbrePersonaContesta='" + escSql(recibe)
                        + "', Detalle='" + escSql(detalle)
                        + "' WHERE Id=" + idLlamada;
                }
                // ejecutarSQLId is the same execution path the original
                // INSERT uses successfully; ejecutaSQLUpdate returned 0
                // rows without a manually established connection.
                Object rowsUpd = inv(consultas, "ejecutarSQLId", sql);
                dlog.append("UPDATE idLlamada=").append(idLlamada).append(" rows=")
                    .append(rowsUpd).append(" sql=").append(sql).append("\n");
            } else {
                java.text.SimpleDateFormat fmt =
                    (java.text.SimpleDateFormat) gf(xmt, "formatoAMDH24");
                Object now = inv(xmt, "getFechaActual");
                String fecha = fmt.format((java.util.Date) now);
                Object dto = Class.forName("Acceso.Principal")
                    .getField("usuarioSistemaDTO").get(null);
                String idUsu = String.valueOf(inv(dto, "getIdUsuarioSistema"));
                String login = String.valueOf(inv(dto, "getLogin"));
                String sql = "INSERT INTO g_llamadas (FechaLlamada, Id_Persona, "
                    + "Id_TipoServicio, Numero, NbrePersonaContesta, Detalle, Fecha, "
                    + "Id_PersonaL, UsuarioS) VALUES('" + fecha + "','" + idPersona
                    + "','" + idServicio + "','" + escSql(numero) + "','"
                    + escSql(recibe) + "','" + escSql(detalle) + "','" + fecha
                    + "','" + idUsu + "','" + escSql(login) + "')";
                String newId = String.valueOf(inv(consultas, "ejecutarSQLId", sql));
                dlog.append("INSERT newId=").append(newId).append(" sql=").append(sql).append("\n");
                if (txtNo != null) inv(txtNo, "setText", newId);
            }
            inv(consultas, "cerrarConexionBd");
            inv(self, "mActulizarFechaFaltante");
            dlog.append("OK\n");
            delegateLog(dlog.toString());
        } catch (Throwable t) {
            java.io.StringWriter sw = new java.io.StringWriter();
            t.printStackTrace(new PrintWriter(sw));
            dlog.append("ERROR ").append(causeChain(t)).append("\n").append(sw.toString());
            delegateLog(dlog.toString());
            throw new RuntimeException("mcpLlamadasGrabarRegistro: " + causeChain(t), t);
        }
    }

    // Delegate for General.Llamadas.agregarFilaAlGrid()V: the original
    // validates fields and then refuses to save when Principal.txtNo is
    // not empty ("Llamada graba..."), which blocks editing a loaded call
    // before grabarRegistro() is ever reached. This replacement keeps the
    // field validations for NEW rows (empacado == 0) and, for a LOADED row
    // (empacado == 1), skips that guard and goes straight to grabar()
    // (whose grabarRegistro delegate UPDATEs the existing row).
    public static void mcpLlamadasAgregarFila(Object self, Object[] args) {
        StringBuilder dlog = new StringBuilder("--- agregarFilaAlGrid delegate ---\n");
        try {
            int empacado = ((Number) gf(self, "empacado")).intValue();
            Object xmt = gf(self, "xmt");
            Object txtFecha = gf(self, "txtFecha");
            dlog.append("empacado=").append(empacado).append("\n");
            if (inv(txtFecha, "getDate") == null) {
                inv(xmt, "mostrarMensaje", "Por favor digite una Fecha");
                inv(txtFecha, "requestFocus");
                dlog.append("abort: sin fecha\n");
                delegateLog(dlog.toString());
                return;
            }
            Object cboServicio = gf(self, "cboServicio");
            int selSer = ((Number) inv(cboServicio, "getSelectedIndex")).intValue();
            if (selSer < 0) {
                inv(xmt, "mostrarMensaje", "Por favor seleccione el Servicio por el cual Llama");
                inv(cboServicio, "requestFocus");
                dlog.append("abort: sin servicio\n");
                delegateLog(dlog.toString());
                return;
            }
            String numero = String.valueOf(inv(gf(self, "txtNumero"), "getText"));
            if (numero.isEmpty()) {
                inv(xmt, "mostrarMensaje", "Por favor escriba el número de Cita o Faltante");
                inv(gf(self, "txtNumero"), "requestFocus");
                dlog.append("abort: sin numero\n");
                delegateLog(dlog.toString());
                return;
            }
            if (String.valueOf(inv(gf(self, "txtRecibeLlamada"), "getText")).isEmpty()) {
                inv(xmt, "mostrarMensaje", "Por favor escriba el nombre de quien contesta la Llamada");
                inv(gf(self, "txtRecibeLlamada"), "requestFocus");
                dlog.append("abort: sin persona\n");
                delegateLog(dlog.toString());
                return;
            }
            if (String.valueOf(inv(gf(self, "txtDetalle"), "getText")).isEmpty()) {
                inv(xmt, "mostrarMensaje", "Por favor escriba un Detalle de la Llamada");
                inv(gf(self, "txtDetalle"), "requestFocus");
                dlog.append("abort: sin detalle\n");
                delegateLog(dlog.toString());
                return;
            }
            if (empacado != 1) {
                Object txtNo = Class.forName("Acceso.Principal").getField("txtNo").get(null);
                String no = String.valueOf(inv(txtNo, "getText"));
                if (!no.isEmpty()) {
                    inv(xmt, "mostrarMensaje", "Llamada grabada anteriormente");
                    dlog.append("abort: txtNo no vacio=").append(no).append("\n");
                    delegateLog(dlog.toString());
                    return;
                }
                String[] lista = (String[]) gf(self, "listaServicios");
                if ("7".equals(lista[selSer]) && "0".equals(numero)) {
                    inv(xmt, "mostrarMensaje", "Falta N° de Pendiente");
                    inv(gf(self, "txtNumero"), "requestFocus");
                    dlog.append("abort: servicio 7 sin numero\n");
                    delegateLog(dlog.toString());
                    return;
                }
            }
            inv(self, "grabar");
            Object tabs = gf(self, "jTabbedPane1");
            int tab = ((Number) inv(tabs, "getSelectedIndex")).intValue();
            if (tab == 1) inv(self, "mGrabarNovedad");
            dlog.append("OK grabar() tab=").append(tab).append("\n");
            delegateLog(dlog.toString());
        } catch (Throwable t) {
            java.io.StringWriter sw = new java.io.StringWriter();
            t.printStackTrace(new PrintWriter(sw));
            dlog.append("ERROR ").append(causeChain(t)).append("\n").append(sw.toString());
            delegateLog(dlog.toString());
            throw new RuntimeException("mcpLlamadasAgregarFila: " + causeChain(t), t);
        }
    }

    // Optional hot-editable SQL template (no redeploy needed to tweak it):
    // %TEMP%\mrc-hotpatch-backups\<name>, one SQL statement.
    private static String readSqlTemplate(String name) {
        try {
            File f = new File(new File(System.getProperty("java.io.tmpdir"),
                "mrc-hotpatch-backups"), name);
            if (!f.isFile()) return null;
            String s = new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8).trim();
            if (s.startsWith("\uFEFF")) s = s.substring(1).trim();
            return s.length() == 0 ? null : s;
        } catch (Throwable t) {
            return null;
        }
    }

    // Delegate for Acceso.Principal.mAnular()V: the original dispatch has
    // no branch for the Llamadas form, so Anular did nothing there. This
    // replacement deletes the selected llamada (loaded row) when the
    // active frame is General.Llamadas, and delegates to the original
    // MetodosBotones.mAnular() for every other module. The DELETE SQL is
    // hot-editable via %TEMP%\mrc-hotpatch-backups\llamadas-delete.sqltpl
    // ({idLlamada} placeholder), no agent change needed to tweak it.
    public static void mcpPrincipalAnular(Object self, Object[] args) {
        StringBuilder dlog = new StringBuilder("--- Principal.mAnular delegate ---\n");
        try {
            Class<?> principalCls = Class.forName("Acceso.Principal");
            Object desktop = principalCls.getField("PanelPpal").get(null);
            Object frame = inv(desktop, "getSelectedFrame");
            String frameClass = frame == null ? "null" : frame.getClass().getName();
            dlog.append("frame=").append(frameClass).append("\n");
            if (frame == null || !"General.Llamadas".equals(frameClass)) {
                Object mb = gf(self, "xmetodoBotones");
                inv(mb, "mAnular");
                dlog.append("fallback: comportamiento original\n");
                delegateLog(dlog.toString());
                return;
            }
            Object empObj = gf(frame, "empacado");
            int empacado = empObj instanceof Number ? ((Number) empObj).intValue() : 0;
            Object txtNo = principalCls.getField("txtNo").get(null);
            if (empacado != 1) {
                inv(gf(frame, "xmt"), "mostrarMensaje", "Seleccione una llamada para anular");
                dlog.append("abort: empacado=").append(empacado).append("\n");
                delegateLog(dlog.toString());
                return;
            }
            String idLlamada = loadedLlamadaId(frame, txtNo);
            int conf = javax.swing.JOptionPane.showConfirmDialog(
                (java.awt.Component) frame,
                "¿Anular (eliminar) la llamada seleccionada?",
                "Anular",
                javax.swing.JOptionPane.YES_NO_OPTION,
                javax.swing.JOptionPane.QUESTION_MESSAGE);
            dlog.append("idLlamada=").append(idLlamada).append(" confirm=").append(conf).append("\n");
            if (conf != javax.swing.JOptionPane.YES_OPTION) {
                delegateLog(dlog.toString());
                return;
            }
            String sql = readSqlTemplate("llamadas-delete.sqltpl");
            if (sql != null) {
                sql = sql.replace("{idLlamada}", idLlamada);
                dlog.append("usando plantilla llamadas-delete.sqltpl\n");
            } else {
                sql = "DELETE FROM g_llamadas WHERE Id=" + idLlamada;
            }
            Object consultas = gf(frame, "consultas");
            Object res = inv(consultas, "ejecutarSQLId", sql);
            inv(consultas, "cerrarConexionBd");
            inv(gf(frame, "txtNumero"), "setText", "");
            inv(gf(frame, "txtRecibeLlamada"), "setText", "");
            inv(gf(frame, "txtDetalle"), "setText", "");
            try {
                inv(gf(frame, "btnEmpacado"), "setSelected", Boolean.FALSE);
            } catch (Throwable ignored) {
            }
            setIntField(frame, "empacado", 0);
            if (txtNo != null) inv(txtNo, "setText", "");
            inv(frame, "cargarLlamadas");
            dlog.append("DELETE res=").append(res).append(" sql=").append(sql).append("\nOK\n");
            delegateLog(dlog.toString());
        } catch (Throwable t) {
            java.io.StringWriter sw = new java.io.StringWriter();
            t.printStackTrace(new PrintWriter(sw));
            dlog.append("ERROR ").append(causeChain(t)).append("\n").append(sw.toString());
            delegateLog(dlog.toString());
            throw new RuntimeException("mcpPrincipalAnular: " + causeChain(t), t);
        }
    }

    private static void setIntField(Object o, String name, int value) throws Exception {
        Class<?> c = o.getClass();
        while (c != null) {
            try {
                java.lang.reflect.Field f = c.getDeclaredField(name);
                f.setAccessible(true);
                f.setInt(o, value);
                return;
            } catch (NoSuchFieldException e) {
                c = c.getSuperclass();
            }
        }
        throw new NoSuchFieldException(name);
    }

    // Generic hot-editable spec for the delegates (key=value lines):
    // %TEMP%\mrc-hotpatch-backups\generic-spec.properties with optional
    // sqlFile=, sql=, idModeloCol=. Changing it needs no agent redeploy.
    private static java.util.Map<String, String> readGenericSpec() {
        try {
            File f = new File(new File(System.getProperty("java.io.tmpdir"),
                "mrc-hotpatch-backups"), "generic-spec.properties");
            if (!f.isFile()) return null;
            String content = new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8);
            if (content.startsWith("\uFEFF")) content = content.substring(1);
            java.util.Map<String, String> m = new java.util.HashMap<String, String>();
            for (String line : content.split("\\r?\\n")) {
                String t = line.trim();
                if (t.length() == 0 || t.startsWith("#")) continue;
                int eq = t.indexOf('=');
                if (eq > 0) m.put(t.substring(0, eq).trim(), t.substring(eq + 1).trim());
            }
            return m.isEmpty() ? null : m;
        } catch (Throwable t) {
            return null;
        }
    }

    private static String loadedLlamadaId(Object self, Object txtNo) throws Exception {
        return loadedLlamadaId(self, txtNo, 6);
    }

    private static String loadedLlamadaId(Object self, Object txtNo, int col) throws Exception {
        try {
            Object modelo = gf(self, "modelo");
            int fila = ((Number) gf(self, "fila")).intValue();
            Object v = ((javax.swing.table.DefaultTableModel) modelo).getValueAt(fila, col);
            if (v != null) {
                String s = String.valueOf(v).trim();
                if (s.matches("\\d+")) return s;
            }
        } catch (Throwable ignored) {
        }
        if (txtNo != null) {
            Object t = inv(txtNo, "getText");
            if (t != null && t.toString().trim().matches("\\d+")) return t.toString().trim();
        }
        throw new IllegalStateException("loaded Id_Llamada not found");
    }

    private static String escSql(String s) {
        return s == null ? "" : s.replace("'", "''");
    }

    private static Object gf(Object o, String field) throws Exception {
        Class<?> c = o.getClass();
        while (c != null) {
            try {
                java.lang.reflect.Field f = c.getDeclaredField(field);
                f.setAccessible(true);
                return f.get(o);
            } catch (NoSuchFieldException e) {
                c = c.getSuperclass();
            }
        }
        throw new NoSuchFieldException(field + " on " + o.getClass().getName());
    }

    private static Object inv(Object o, String name, Object... a) throws Exception {
        Class<?> c = o.getClass();
        while (c != null) {
            for (Method m : c.getDeclaredMethods()) {
                if (!m.getName().equals(name) || m.getParameterCount() != a.length) continue;
                try {
                    m.setAccessible(true);
                    return m.invoke(o, a);
                } catch (IllegalArgumentException e) {
                    // wrong overload, keep searching
                }
            }
            c = c.getSuperclass();
        }
        throw new NoSuchMethodException(name + " on " + o.getClass().getName());
    }

    private static String[] parseLine(String line) {
        List<String> fields = new ArrayList<String>();
        StringBuilder cur = new StringBuilder();
        boolean escaped = false;
        for (int i = 0; i < line.length(); i++) {
            char ch = line.charAt(i);
            if (escaped) {
                cur.append(ch == 'n' ? '\n' : ch);
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '|') {
                fields.add(cur.toString());
                cur.setLength(0);
            } else {
                cur.append(ch);
            }
        }
        fields.add(cur.toString());
        return fields.toArray(new String[0]);
    }

    private static String decodeB64(String s) {
        return new String(Base64.getDecoder().decode(s), StandardCharsets.UTF_8);
    }

    // ---- helpers -----------------------------------------------------------

    private static void pressEnterKey() {
        try {
            java.awt.Robot robot = new java.awt.Robot();
            robot.keyPress(java.awt.event.KeyEvent.VK_ENTER);
            robot.keyRelease(java.awt.event.KeyEvent.VK_ENTER);
        } catch (Throwable ignored) {
        }
    }

    private static boolean robotClick(int x, int y) {
        try {
            java.awt.Robot robot = new java.awt.Robot();
            robot.mouseMove(x, y);
            robot.mousePress(java.awt.event.InputEvent.BUTTON1_DOWN_MASK);
            robot.mouseRelease(java.awt.event.InputEvent.BUTTON1_DOWN_MASK);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    private static void fail(String message) {
        out.println("{\"ok\":false,\"error\":" + jsonString(message) + ",\"windows\":[],\"nodes\":[]}");
    }

    private static int parseInt(String s, int fallback) {
        try {
            return Integer.parseInt(s.trim());
        } catch (Throwable t) {
            return fallback;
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
                    x += w.getX();
                    y += w.getY();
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
