# AWT control fixture

Regression fixture for the `agent_cua_*` AWT path on Java (Swing) windows:
button press, text write, combo selection, `JTable` read, and tree-row find
inside a running JVM, all through the attached helper agent
(`agent-dotnet/java-helper`).

## Build & run

```bat
javac --release 8 -d out AwtFixture.java
jar --create --file awt-fixture.jar --main-class AwtFixture -C out .
javaw -jar awt-fixture.jar
```

Needs a JDK (`javac`/`jar`); the fixture itself runs on any JRE 8+.

## Checks (agent_cua_* against the agent on that machine)

1. `agent_cua_get_window_state` on the fixture window — `engine` includes
   `awt`, `awt_count > 0`, nodes for the text field, combo, Saludar button,
   table and tree.
2. `agent_cua_find_element` name=`Saludar` → `via: awt`, actionable.
3. `agent_cua_set_value` with that field's `awt_index` → text lands in the
   field on the EDT.
4. `agent_cua_invoke` with Saludar's `awt_index` → status label changes.
5. `agent_cua_set_value` on the combo with `value=HOSPITAL` → combo selects it.
6. `agent_cua_table_read` on the window → `via: awt-table`, 3 rows x 3 cols.
7. `agent_cua_find_element` name=`Suministro` → tree row node
   (`control_type: TreeItem`); `agent_cua_invoke` on it selects the row.

Close the fixture window when done (the helper jar stays loaded in that JVM
only; nothing persists on the machine besides this source).
