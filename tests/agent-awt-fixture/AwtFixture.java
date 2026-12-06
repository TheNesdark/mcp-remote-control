import java.awt.BorderLayout;
import java.awt.event.ActionEvent;
import java.awt.event.ActionListener;
import javax.swing.JButton;
import javax.swing.JComboBox;
import javax.swing.JFrame;
import javax.swing.JLabel;
import javax.swing.JPanel;
import javax.swing.JScrollPane;
import javax.swing.JPasswordField;
import javax.swing.JTable;
import javax.swing.JTextField;
import javax.swing.JTree;
import javax.swing.SwingUtilities;
import javax.swing.tree.DefaultMutableTreeNode;
import javax.swing.tree.DefaultTreeModel;

/**
 * Regression fixture for the AWT control path (agent_cua_* on Java windows).
 * A small Swing app with the shapes that broke the bridge-only path:
 * a text field + password, a combo box, a button that reacts, a JTable
 * and a JTree with a "Suministro" leaf under Parametrización > Citas.
 *
 * Build & run (JDK 8+ sources, any JDK):
 *   javac --release 8 -d out AwtFixture.java
 *   jar --create --file awt-fixture.jar --main-class AwtFixture -C out .
 *   javaw -jar awt-fixture.jar
 * Then, from the MCP tools against that agent:
 *   agent_cua_get_window_state   -> nodes include Saludar, the combo, rows
 *   agent_cua_find_element name=Saludar -> via awt, actionable
 *   agent_cua_set_value awt_index=<field> value=tractor  (write inside JVM)
 *   agent_cua_invoke awt_index=<Saludar> -> status label changes
 *   agent_cua_set_value awt_index=<combo> value=HOSPITAL  (combo select)
 *   agent_cua_table_read window_id=<fixture hwnd> -> 3 rows, 3 columns
 *   agent_cua_find_element name=Suministro -> tree row node, invoke selects it
 */
public class AwtFixture {
    public static void main(String[] args) {
        SwingUtilities.invokeLater(new Runnable() {
            public void run() { build(); }
        });
    }

    private static void build() {
        JFrame frame = new JFrame("MCP AWT Fixture");
        frame.setDefaultCloseOperation(JFrame.EXIT_ON_CLOSE);
        frame.setSize(900, 620);

        final JTextField campo = new JTextField(18);
        campo.setName("campoNombre");
        final JPasswordField clave = new JPasswordField(12);
        clave.setName("campoClave");
        final JLabel estado = new JLabel("listo");
        estado.setName("etiquetaEstado");
        JButton saludar = new JButton("Saludar");
        saludar.addActionListener(new ActionListener() {
            public void actionPerformed(ActionEvent e) {
                estado.setText("Hola " + campo.getText());
            }
        });
        final JComboBox<String> combo = new JComboBox<String>(
            new String[]{"SEDE-A", "HOSPITAL", "Consulta Externa"});
        combo.setName("comboSede");

        JPanel top = new JPanel();
        top.add(new JLabel("Nombre:"));
        top.add(campo);
        top.add(new JLabel("Clave:"));
        top.add(clave);
        top.add(combo);
        top.add(saludar);
        top.add(estado);
        frame.add(top, BorderLayout.NORTH);

        Object[][] data = {
            {"14772", "7703038010302", "ACETAMINOFEN 60ML JARABE"},
            {"15993", "7702057061005", "ACETAMINOFEN + CODEINA 325/30MG"},
            {"20319", "77020570144401", "ACETAMINOFEN 500MG TAB"},
        };
        String[] cols = {"Id", "Codigo Barra", "Suministro"};
        JTable table = new JTable(data, cols);
        table.setName("tablaHistorico");
        frame.add(new JScrollPane(table), BorderLayout.CENTER);

        DefaultMutableTreeNode root = new DefaultMutableTreeNode("Parametrización");
        DefaultMutableTreeNode citas = new DefaultMutableTreeNode("Citas");
        citas.add(new DefaultMutableTreeNode("Clase de Cita"));
        citas.add(new DefaultMutableTreeNode("Suministro"));
        citas.add(new DefaultMutableTreeNode("Tipo Cita"));
        root.add(citas);
        DefaultMutableTreeNode inventario = new DefaultMutableTreeNode("Inventario");
        inventario.add(new DefaultMutableTreeNode("Bodega"));
        root.add(inventario);
        JTree tree = new JTree(new DefaultTreeModel(root));
        tree.setName("arbolParametrizacion");
        for (int i = 0; i < tree.getRowCount(); i++) tree.expandRow(i);
        frame.add(new JScrollPane(tree), BorderLayout.WEST);

        frame.setLocationRelativeTo(null);
        frame.setVisible(true);
    }
}
