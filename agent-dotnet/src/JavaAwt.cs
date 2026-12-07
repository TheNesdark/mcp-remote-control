using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using System.Text;
using System.Text.Json;

namespace Mrc.Agent;

/// <summary>One node of a Java AWT component tree (see java-helper).</summary>
public sealed record AwtNode(
    string ClassName,
    string Name,
    string Text,
    string AccName,
    string AccRole,
    int X,
    int Y,
    int Width,
    int Height,
    int Depth,
    bool Visible,
    bool Showing,
    bool Enabled,
    int Index,
    int WindowOrdinal,
    string Path,
    int TreeRow)
{
    /// <summary>
    /// What a caller would recognise the element by: the painted text first
    /// (button labels live there), then the accessible name, then the
    /// component name. Password contents are masked by the helper.
    /// </summary>
    public string DisplayName =>
        !string.IsNullOrWhiteSpace(Text) && Text != "<password>" ? Text :
        !string.IsNullOrWhiteSpace(AccName) ? AccName :
        !string.IsNullOrWhiteSpace(Text) ? Text :
        Name;

    /// <summary>UIA-ish control type derived from the accessible role.</summary>
    public string ControlType => AccRole switch
    {
        "push button" => "Button",
        "toggle button" => "Button",
        "tree item" => "TreeItem",
        "text" or "static text" => "Text",
        "password text" => "Edit",
        "text field" or "editable text" => "Edit",
        "combo box" => "ComboBox",
        "check box" => "CheckBox",
        "radio button" => "RadioButton",
        "label" => "Text",
        "list" or "list box" => "List",
        "table" => "Table",
        "tree" => "Tree",
        "panel" => "Pane",
        "dialog" or "frame" => "Window",
        "" => ClassName.Contains("Button") ? "Button" :
              ClassName.Contains("Label") ? "Text" :
              ClassName.Contains("TextField") || ClassName.Contains("TextArea") ? "Edit" :
              ClassName.Contains("ComboBox") ? "ComboBox" :
              ClassName.Contains("Tree") ? "Tree" :
              ClassName.Contains("Table") ? "Table" :
              ClassName.Contains("List") ? "List" :
              "Custom",
        _ => AccRole,
    };
}

/// <summary>One component of a spec-driven MCP panel (hot-customizable).</summary>
public sealed record PanelComponentSpec(string Type, string Name, string Text, string ActionKind, string ActionArg);

/// <summary>A Swing JTable read through the AWT helper.</summary>
public sealed record AwtTable(
    List<string> Columns,
    List<List<string>> Rows,
    int RowCount,
    bool Truncated);

/// <summary>
/// Reads a Java window's real component tree through the AWT hierarchy, by
/// attaching a small Java agent (java-helper) to the target JVM, and drives
/// components the same way (button press, text write, combo selection,
/// JTable reads).
///
/// Why: the Java Access Bridge only exposes AccessibleContexts, and custom
/// Swing containers (OutlookBar tabs, hand-painted panels) report zero
/// accessible children while their AWT tree is normal. Container.getComponents
/// walked on the EDT sees those components with their text and screen bounds.
///
/// Everything here is best-effort: no JDK, attach disabled, timeout, parse
/// failure — all of it returns an empty result (and an error string for the
/// caller to surface) so the JAB path remains the fallback.
/// </summary>
public static class JavaAwt
{
    private static readonly object Gate = new();
    private static readonly Dictionary<(int Pid, long Hwnd), (DateTime Expires, List<AwtNode> Nodes)> Cache = new();
    // PIDs whose JVM already loaded an older helper class (the system
    // classloader reuses it, so the new jar's agentmain never runs there):
    // dumps fall back to the v1 bare-path options, actions are refused
    // until the Java app restarts.
    private static readonly Dictionary<int, bool> LegacyHelperByPid = new();
    private static readonly TimeSpan CacheTtl = TimeSpan.FromSeconds(2);
    private const int AttachTimeoutMs = 20000;

    private static string? _lastError;
    private static DateTime? _lastAttachUtc;
    private static long _lastDurationMs;
    private static bool _lastOk;

    /// <summary>Snapshot for agent_diagnose: helper, last attach, cache.</summary>
    public static Dictionary<string, object?> Status()
    {
        lock (Gate)
        {
            return new Dictionary<string, object?>
            {
                ["helperEmbedded"] = HelperEmbedded(),
                ["helperJar"] = HelperJarPathIfExtracted(),
                ["lastError"] = _lastError,
                ["lastAttachUtc"] = _lastAttachUtc?.ToString("o"),
                ["lastDurationMs"] = _lastDurationMs,
                ["lastOk"] = _lastOk,
                ["cacheEntries"] = Cache.Count,
                ["legacyHelperPids"] = LegacyHelperByPid.Keys.OrderBy(p => p).ToList(),
            };
        }
    }

    private static bool HelperEmbedded() =>
        Assembly.GetExecutingAssembly().GetManifestResourceNames()
            .Contains("McpAwtHelper.jar");

    private static string? HelperJarPathIfExtracted()
    {
        try
        {
            var pattern = Path.Combine(Path.GetTempPath(), "mrc-awt-helper-*.jar");
            return Directory.EnumerateFiles(Path.GetTempPath(), "mrc-awt-helper-*.jar").FirstOrDefault();
        }
        catch (Exception)
        {
            return null;
        }
    }

    /// <summary>Reads the AWT component tree of one Java window (cached 2 s).</summary>
    public static List<AwtNode> ReadTree(IntPtr hwnd, int pid, out string? error)
    {
        error = null;
        if (pid <= 0) return new List<AwtNode>();
        lock (Gate)
        {
            var key = (pid, hwnd.ToInt64());
            if (Cache.TryGetValue(key, out var hit) && hit.Expires > DateTime.UtcNow)
                return hit.Nodes;
            try
            {
                var nodes = ReadTreeLocked(hwnd, pid, out error);
                if (nodes.Count > 0)
                    Cache[key] = (DateTime.UtcNow + CacheTtl, nodes);
                return nodes;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                _lastError = ex.Message;
                _lastOk = false;
                Log.Warn("awt: tree walk failed", new { pid, error = ex.Message });
                return new List<AwtNode>();
            }
        }
    }

    private static List<AwtNode> ReadTreeLocked(IntPtr hwnd, int pid, out string? error)
    {
        var json = RunHelper(pid, "dump", null, null, out error);
        if (json is null) return new List<AwtNode>();
        return ParseTree(json, hwnd, out error);
    }

    /// <summary>Presses a button / activates a tree row / clicks a component.</summary>
    public static (bool Ok, string? Error) Invoke(IntPtr hwnd, int pid, AwtNode node)
    {
        var json = RunHelper(pid, "invoke", $"{node.WindowOrdinal}:{node.Index}", null, out var error);
        InvalidateCache(pid);
        return ParseOk(json, error, "invoke");
    }

    /// <summary>Writes text into a field, or selects a combo box item by text.</summary>
    public static (bool Ok, string? Error) SetText(IntPtr hwnd, int pid, AwtNode node, string value)
    {
        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(value));
        var json = RunHelper(pid, "setText", $"{node.WindowOrdinal}:{node.Index}", b64, out var error);
        InvalidateCache(pid);
        return ParseOk(json, error, "setText");
    }

    /// <summary>Reads a Swing JTable's model rows through the helper.</summary>
    public static AwtTable? ReadTable(IntPtr hwnd, int pid, AwtNode node, int maxRows, out string? error)
    {
        var json = RunHelper(pid, "table", $"{node.WindowOrdinal}:{node.Index}:{Math.Max(0, maxRows)}", null, out error);
        InvalidateCache(pid);
        if (json is null) return null;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (!root.TryGetProperty("ok", out var ok) || !ok.GetBoolean())
            {
                error = root.TryGetProperty("error", out var e) ? e.GetString() : "table read failed";
                return null;
            }
            var columns = new List<string>();
            foreach (var c in root.GetProperty("columns").EnumerateArray())
                columns.Add(c.GetString() ?? "");
            var rows = new List<List<string>>();
            foreach (var r in root.GetProperty("rows").EnumerateArray())
            {
                var row = new List<string>();
                foreach (var cell in r.EnumerateArray()) row.Add(cell.GetString() ?? "");
                rows.Add(row);
            }
            return new AwtTable(columns, rows,
                root.GetProperty("rowCount").GetInt32(),
                root.TryGetProperty("truncated", out var t) && t.GetBoolean());
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return null;
        }
    }

    /// <summary>First Swing table in the window, if any.</summary>
    public static AwtNode? FindFirstTable(IntPtr hwnd, int pid)
    {
        foreach (var node in ReadTree(hwnd, pid, out _))
        {
            if (node.ClassName.Contains("JTable") || node.AccRole == "table")
                return node;
        }
        return null;
    }

    /// <summary>Finds AWT components by name/class/control type in one window.</summary>
    public static List<AwtNode> Find(
        IntPtr hwnd, int pid, string? name, string? className, string? controlType, int max,
        int? nearX = null, int? nearY = null)
    {
        var hits = new List<AwtNode>();
        foreach (var node in ReadTree(hwnd, pid, out _))
        {
            if (nearX is null && hits.Count >= max) break;
            if (nearX is not null && hits.Count >= 500) break;
            if (name is not null && !Fold(node.DisplayName).Contains(Fold(name)) &&
                !Fold(node.AccName).Contains(Fold(name)) && !Fold(node.Name).Contains(Fold(name)))
                continue;
            if (className is not null &&
                !node.ClassName.Contains(className, StringComparison.OrdinalIgnoreCase) &&
                !node.AccRole.Contains(className, StringComparison.OrdinalIgnoreCase))
                continue;
            if (controlType is not null &&
                !node.ControlType.Contains(controlType, StringComparison.OrdinalIgnoreCase) &&
                !node.AccRole.Contains(controlType, StringComparison.OrdinalIgnoreCase))
                continue;
            hits.Add(node);
        }
        if (nearX is not null && nearY is not null)
        {
            hits = hits
                .OrderBy(n =>
                {
                    long dx = (n.X + n.Width / 2) - nearX.Value;
                    long dy = (n.Y + n.Height / 2) - nearY.Value;
                    return dx * dx + dy * dy;
                })
                .Take(max)
                .ToList();
        }
        return hits;
    }

    /// <summary>
    /// Helper handshake + modal windows of a JVM (one dump attach):
    /// version reported by the loaded helper class and titles of modal
    /// dialogs, which block further attaches until dismissed.
    /// </summary>
    public static (string? Version, List<string> ModalWindows) HelperInfo(int pid)
    {
        var modals = new List<string>();
        if (pid <= 0) return (null, modals);
        var json = RunHelper(pid, "dump", null, null, out _);
        if (json is null) return (null, modals);
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var version = root.TryGetProperty("helperVersion", out var hv) ? hv.GetString() : null;
            if (root.TryGetProperty("windows", out var wins))
            {
                foreach (var w in wins.EnumerateArray())
                {
                    var modal = w.TryGetProperty("modal", out var m) && m.ValueKind == JsonValueKind.True;
                    if (!modal) continue;
                    var title = w.TryGetProperty("title", out var t) ? t.GetString() ?? "" : "";
                    modals.Add(title);
                }
            }
            return (version, modals);
        }
        catch (Exception)
        {
            return (null, modals);
        }
    }

    /// <summary>
    /// Docks the MCP panel inside the target app (SUMINISTRO frame if open
    /// and host asks for it). When comps is given, the panel is built from
    /// that spec at runtime — no helper rebuild needed to restyle it.
    /// </summary>
    public static (bool Ok, string? Error, string? Host) ShowPanel(
        IntPtr hwnd, int pid, string host, IReadOnlyList<PanelComponentSpec>? comps)
    {
        string? specB64 = comps is null
            ? null
            : Convert.ToBase64String(Encoding.UTF8.GetBytes(
                string.Join("\n", comps.Select(EncodePanelLine))));
        var json = RunHelper(pid, "panel", host, specB64, out var error);
        InvalidateCache(pid);
        var (ok, err) = ParseOk(json, error, "panel");
        string? hostOut = null;
        if (ok && json is not null)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("host", out var h)) hostOut = h.GetString();
            }
            catch (Exception) { }
        }
        return (ok, err, hostOut);
    }

    /// <summary>Removes the MCP panel docked by ShowPanel, if present.</summary>
    public static (bool Ok, string? Error) HidePanel(IntPtr hwnd, int pid)
    {
        var json = RunHelper(pid, "panelClose", null, null, out var error);
        InvalidateCache(pid);
        return ParseOk(json, error, "panelClose");
    }

    /// <summary>Adds a component spec into a Genoma container, live.</summary>
    public static (bool Ok, string? Error, int NewIndex) AddComponent(
        IntPtr hwnd, int pid, AwtNode parent, PanelComponentSpec comp)
    {
        var line = EncodePanelLine(comp);
        var b64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(line));
        var json = RunHelper(pid, "addComp", $"{parent.WindowOrdinal}:{parent.Index}", b64, out var error);
        InvalidateCache(pid);
        var (ok, err) = ParseOk(json, error, "addComp");
        var idx = -1;
        if (ok && json is not null)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("index", out var v)) idx = v.GetInt32();
            }
            catch (Exception) { }
        }
        return (ok, err, idx);
    }

    /// <summary>Removes a component (e.g. one added with AddComponent) live.</summary>
    public static (bool Ok, string? Error) RemoveComponent(IntPtr hwnd, int pid, AwtNode node)
    {
        var json = RunHelper(pid, "removeComp", $"{node.WindowOrdinal}:{node.Index}", null, out var error);
        InvalidateCache(pid);
        return ParseOk(json, error, "removeComp");
    }

    /// <summary>Sets text / visible / enabled / size / position on a live component.</summary>
    public static (bool Ok, string? Error, int ActualW, int ActualH) SetProp(IntPtr hwnd, int pid, AwtNode node, string key, string value)
    {
        var arg2 = key + "=" + Convert.ToBase64String(Encoding.UTF8.GetBytes(value));
        var json = RunHelper(pid, "setProp", $"{node.WindowOrdinal}:{node.Index}", arg2, out var error);
        InvalidateCache(pid);
        var (ok, err) = ParseOk(json, error, "setProp");
        var aw = -1;
        var ah = -1;
        if (ok && json is not null)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("width", out var wv)) aw = wv.GetInt32();
                if (doc.RootElement.TryGetProperty("height", out var hv)) ah = hv.GetInt32();
            }
            catch (Exception) { }
        }
        return (ok, err, aw, ah);
    }

    /// <summary>
    /// Hot-patches one already-loaded method (replaces its body with a
    /// delegation to a static helper in the agent) via Instrumentation
    /// retransformation. The original bytecode is backed up under
    /// backupBase; PatchRestore puts it back.
    /// </summary>
    public static (bool Ok, string? Error, string? Backup) PatchDelegate(
        int pid, string spec, string backupBase, string? snippetSource = null)
    {
        var hasSnippet = !string.IsNullOrEmpty(snippetSource);
        var mode = hasSnippet ? "snippetPatch" : "patchDelegate";
        string arg2 = backupBase;
        if (hasSnippet)
        {
            // Attach options are length-limited: ship the source as a file.
            var srcBytes = Encoding.UTF8.GetBytes(snippetSource!);
            var hash = Convert.ToHexString(
                System.Security.Cryptography.SHA256.HashData(srcBytes))[..12].ToLowerInvariant();
            var dir = Path.Combine(Path.GetTempPath(), "mrc-snippets");
            Directory.CreateDirectory(dir);
            var srcPath = Path.Combine(dir, "snippet-" + hash + ".java");
            File.WriteAllBytes(srcPath, srcBytes);
            arg2 = backupBase + "\u0002" + srcPath;
        }
        var json = RunHelper(pid, mode, spec, arg2, out var error);
        var (ok, err) = ParseOk(json, error, "patchDelegate");
        string? backup = null;
        if (ok && json is not null)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("backup", out var b)) backup = b.GetString();
            }
            catch (Exception) { }
        }
        if (ok) RecordPatch(spec, backup, snippetSource);
        return (ok, err, backup);
    }

    /// <summary>Diagnostic: class visibility from another class's loader.</summary>
    public static string? ProbeClass(int pid, string classToProbe, string anchorClass)
    {
        var json = RunHelper(pid, "probeClass", classToProbe, anchorClass, out _);
        return json;
    }

    /// <summary>Restores classes backed up by PatchDelegate.</summary>
    public static (bool Ok, string? Error) PatchRestore(int pid, string backupRoot)
    {
        var json = RunHelper(pid, "patchRestore", backupRoot, null, out var error);
        var (ok, err) = ParseOk(json, error, "patchRestore");
        if (ok) UnrecordPatches(backupRoot);
        return (ok, err);
    }

    // ---- patch registry (persisted so patches can be reapplied after
    // the target app restarts, without remembering specs by hand)--------

    private sealed class PatchRecord
    {
        public string Spec { get; set; } = "";
        public string Backup { get; set; } = "";
        // Snippet source when the patch delegated to a hot-compiled class;
        // persisted so a manual PatchReapply can redefine it after a
        // target-app restart. Never applied automatically on its own.
        public string Source { get; set; } = "";
    }

    private static string PatchRegistryPath() =>
        Path.Combine(Settings.LocalDir(), "hotpatches.json");

    private static List<PatchRecord> LoadPatchRegistry()
    {
        try
        {
            var file = PatchRegistryPath();
            if (!File.Exists(file)) return new List<PatchRecord>();
            return JsonSerializer.Deserialize<List<PatchRecord>>(File.ReadAllText(file))
                   ?? new List<PatchRecord>();
        }
        catch (Exception)
        {
            return new List<PatchRecord>();
        }
    }

    private static void SavePatchRegistry(List<PatchRecord> records)
    {
        try
        {
            var file = PatchRegistryPath();
            Directory.CreateDirectory(Path.GetDirectoryName(file)!);
            var tmp = file + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(records));
            File.Move(tmp, file, true);
        }
        catch (Exception ex)
        {
            Log.Warn("awt: saving patch registry failed", new { error = ex.Message });
        }
    }

    private static void RecordPatch(string spec, string? backup, string? source = null)
    {
        lock (Gate)
        {
            var records = LoadPatchRegistry();
            records.RemoveAll(r => r.Spec == spec);
            records.Add(new PatchRecord { Spec = spec, Backup = backup ?? "", Source = source ?? "" });
            SavePatchRegistry(records);
        }
    }

    private static void UnrecordPatches(string backupRoot)
    {
        lock (Gate)
        {
            var root = backupRoot.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            var records = LoadPatchRegistry();
            var before = records.Count;
            records.RemoveAll(r => r.Backup.StartsWith(root, StringComparison.OrdinalIgnoreCase));
            if (records.Count != before) SavePatchRegistry(records);
        }
    }

    /// <summary>Reapplies every recorded patch to the JVM of pid.</summary>
    public static (int Applied, int Failed, string? Error) PatchReapply(int pid)
    {
        List<PatchRecord> records;
        lock (Gate) records = LoadPatchRegistry();
        if (records.Count == 0) return (0, 0, "no recorded hotpatches");
        var applied = 0;
        var failed = 0;
        string? lastError = null;
        foreach (var rec in records)
        {
            var backupBase = Path.GetDirectoryName(Path.GetDirectoryName(
                Path.GetDirectoryName(rec.Backup) ?? "") ?? "") ?? Path.GetTempPath();
            // rec.Backup is ...\<base>\<ts>\<Class path>.class; three
            // levels up is the backupBase arg used originally.
            var (ok, err, _) = PatchDelegate(pid, rec.Spec, backupBase,
                string.IsNullOrEmpty(rec.Source) ? null : rec.Source);
            if (ok) applied++; else { failed++; lastError = err; }
        }
        return (applied, failed, failed > 0 ? lastError : null);
    }

    private static string EncodePanelLine(PanelComponentSpec c) =>
        string.Join("|", new[]
        {
            EscapePanelField(c.Type), EscapePanelField(c.Name), EscapePanelField(c.Text),
            EscapePanelField(c.ActionKind), EscapePanelField(c.ActionArg),
        });

    private static string EscapePanelField(string s) =>
        s.Replace("\\", "\\\\").Replace("|", "\\|").Replace("\r\n", "\n").Replace("\n", "\\n");

    private static (bool Ok, string? Error) ParseOk(string? json, string? runError, string mode)
    {
        if (json is null) return (false, runError ?? $"{mode} failed");
        // A dump-shaped answer to an action command means an older helper
        // class is already loaded in that JVM (system classloader reuse):
        // it interpreted the options as a plain dump. Say so clearly.
        if (!json.Contains("\"ok\"") && json.Contains("\"nodes\""))
            return (false, "this JVM already loaded an older AWT helper (dump only); restart the Java app to enable AWT actions");
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.TryGetProperty("ok", out var ok) && ok.GetBoolean()) return (true, null);
            var err = root.TryGetProperty("error", out var e) ? e.GetString() : $"{mode} failed";
            return (false, err);
        }
        catch (Exception ex)
        {
            return (false, ex.Message);
        }
    }

    private static void InvalidateCache(int pid)
    {
        lock (Gate)
        {
            foreach (var key in Cache.Keys.Where(k => k.Pid == pid).ToList())
                Cache.Remove(key);
        }
    }

    /// <summary>
    /// Runs the attach launcher for one helper command, with one legacy
    /// retry: a JVM that an older agent build already attached to reuses
    /// the old McpAwtAgent class (system classloader), which treats the
    /// whole option string as the output path and writes nothing for the
    /// current protocol. Retrying a dump with the bare path (v1 protocol)
    /// still works there and marks the PID as legacy (dump-only).
    /// </summary>
    private static string? RunHelper(int pid, string mode, string? arg1, string? arg2, out string? error)
    {
        bool legacy;
        lock (Gate) { legacy = LegacyHelperByPid.TryGetValue(pid, out var flagged) && flagged; }
        if (legacy && mode != "dump")
        {
            error = "this JVM was first attached with an older AWT helper (dump only); restart the Java app to enable AWT actions";
            return null;
        }
        var text = RunHelperOnce(pid, mode, arg1, arg2, legacy, out error);
        if (text is not null || legacy || mode != "dump") return text;
        var retry = RunHelperOnce(pid, mode, null, null, true, out var retryError);
        if (retry is not null)
        {
            lock (Gate) { LegacyHelperByPid[pid] = true; }
            Log.Warn("awt: legacy helper protocol worked for this JVM; dumps use it from now on", new { pid });
            error = null;
            return retry;
        }
        error = retryError ?? error;
        return null;
    }

    private static string? RunHelperOnce(int pid, string mode, string? arg1, string? arg2, bool legacyOptions, out string? error)
    {
        error = null;
        var stopwatch = Stopwatch.StartNew();
        string? outFile = null;
        try
        {
            var jar = EnsureHelperJar(out error);
            if (jar is null) { Track(false, error, stopwatch); return null; }

            var (javaExe, useModules, toolsJar) = FindJavaExe(pid);
            if (javaExe is null)
            {
                error = "no java executable found for the target JVM";
                Log.Warn("awt: no java executable for attach", new { pid });
                Track(false, error, stopwatch);
                return null;
            }

            outFile = Path.Combine(Path.GetTempPath(), $"mrc-awt-{pid}-{Guid.NewGuid():N}.json");
            var options = legacyOptions
                ? outFile
                : outFile + "\u0001" + mode +
                  (arg1 is null ? "" : "\u0001" + arg1) +
                  (arg2 is null ? "" : "\u0001" + arg2);

            var psi = new ProcessStartInfo(javaExe)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            if (useModules)
            {
                psi.ArgumentList.Add("--add-modules");
                psi.ArgumentList.Add("jdk.attach");
            }
            psi.ArgumentList.Add("-cp");
            psi.ArgumentList.Add(toolsJar is null ? jar : jar + ";" + toolsJar);
            psi.ArgumentList.Add("McpAwtAttach");
            psi.ArgumentList.Add(pid.ToString());
            psi.ArgumentList.Add(jar);
            psi.ArgumentList.Add(options);

            using var proc = Process.Start(psi);
            if (proc is null)
            {
                error = "could not start the java attach process";
                Track(false, error, stopwatch);
                return null;
            }
            if (!proc.WaitForExit(AttachTimeoutMs))
            {
                try { proc.Kill(entireProcessTree: true); } catch (Exception) { }
                error = $"java attach timed out after {AttachTimeoutMs} ms";
                Log.Warn("awt: attach timed out", new { pid, mode });
                Track(false, error, stopwatch);
                return null;
            }
            if (!File.Exists(outFile))
            {
                var stderr = "";
                try { stderr = proc.StandardError.ReadToEnd().Trim(); } catch (Exception) { }
                error = string.IsNullOrEmpty(stderr)
                    ? $"java attach exited {proc.ExitCode} without output"
                    : $"java attach failed: {Truncate(stderr, 300)}";
                Log.Warn("awt: attach produced no output", new { pid, mode, exit = proc.ExitCode });
                Track(false, error, stopwatch);
                return null;
            }
            var text = File.ReadAllText(outFile, Encoding.UTF8);
            Track(true, null, stopwatch);
            return text;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            Track(false, error, stopwatch);
            Log.Warn("awt: helper run failed", new { pid, mode, error = ex.Message });
            return null;
        }
        finally
        {
            try { if (outFile is not null && File.Exists(outFile)) File.Delete(outFile); }
            catch (Exception) { }
        }
    }

    private static void Track(bool ok, string? error, Stopwatch stopwatch)
    {
        _lastOk = ok;
        _lastError = ok ? null : error;
        _lastAttachUtc = DateTime.UtcNow;
        _lastDurationMs = stopwatch.ElapsedMilliseconds;
    }

    private static List<AwtNode> ParseTree(string json, IntPtr hwnd, out string? error)
    {
        error = null;
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (root.TryGetProperty("error", out var err) && err.ValueKind != JsonValueKind.Null)
        {
            // Action results carry no windows; a dump error lands here too.
            if (!root.TryGetProperty("windows", out var w0) || w0.GetArrayLength() == 0)
            {
                error = err.GetString();
                return new List<AwtNode>();
            }
        }
        if (!root.TryGetProperty("windows", out var windows) || windows.GetArrayLength() == 0)
            return new List<AwtNode>();

        // Pick the window that is this hwnd: same physical rect (Java reports
        // logical pixels, so compare sizes and fall back to the largest).
        var target = ScreenGeometry.RectOf(hwnd.ToInt64());
        var chosen = -1;
        var chosenArea = -1L;
        foreach (var w in windows.EnumerateArray())
        {
            var ww = w.GetProperty("width").GetInt32();
            var wh = w.GetProperty("height").GetInt32();
            var area = (long)ww * wh;
            var scaleOk = target.Width <= 0 ||
                (Math.Abs(ww - target.Width) <= 4 && Math.Abs(wh - target.Height) <= 4);
            if (scaleOk && area > chosenArea)
            {
                chosen = w.GetProperty("index").GetInt32();
                chosenArea = area;
            }
        }
        if (chosen < 0 && windows.GetArrayLength() == 1)
            chosen = windows[0].GetProperty("index").GetInt32();
        if (chosen < 0) return new List<AwtNode>();

        var chosenWin = windows.EnumerateArray()
            .First(w => w.GetProperty("index").GetInt32() == chosen);
        var winW = chosenWin.GetProperty("width").GetInt32();
        var winH = chosenWin.GetProperty("height").GetInt32();
        var winX = chosenWin.GetProperty("x").GetInt32();
        var winY = chosenWin.GetProperty("y").GetInt32();
        var scale = (hwnd == IntPtr.Zero || winW <= 0) ? 1.0 : ScreenGeometry.ScaleOf(hwnd.ToInt64(), winW, winH);
        int MapX(int x) => scale == 1.0 ? x : (int)Math.Round(target.X + (x - winX) * scale);
        int MapY(int y) => scale == 1.0 ? y : (int)Math.Round(target.Y + (y - winY) * scale);
        int MapW(int w) => scale == 1.0 ? w : Math.Max(0, (int)Math.Round(w * scale));
        int MapH(int h) => scale == 1.0 ? h : Math.Max(0, (int)Math.Round(h * scale));

        static string Str(JsonElement n, string name) =>
            n.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";
        static int Int(JsonElement n, string name, int fallback) =>
            n.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetInt32() : fallback;
        static bool Bool(JsonElement n, string name) =>
            n.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

        var nodes = new List<AwtNode>();
        if (!root.TryGetProperty("nodes", out var arr)) return nodes;
        foreach (var n in arr.EnumerateArray())
        {
            if (n.GetProperty("w").GetInt32() != chosen) continue;
            nodes.Add(new AwtNode(
                Str(n, "cls"),
                Str(n, "name"),
                Str(n, "text"),
                Str(n, "accName"),
                Str(n, "accRole"),
                MapX(Int(n, "x", 0)),
                MapY(Int(n, "y", 0)),
                MapW(Int(n, "width", 0)),
                MapH(Int(n, "height", 0)),
                Math.Max(0, Int(n, "d", 0)),
                Bool(n, "visible"),
                Bool(n, "showing"),
                Bool(n, "enabled"),
                nodes.Count,
                chosen,
                Str(n, "path"),
                Int(n, "row", -1)));
        }
        return nodes;
    }

    /// <summary>Extracts the embedded helper jar to %TEMP% (once per build).</summary>
    private static string? EnsureHelperJar(out string? error)
    {
        error = null;
        using var stream = Assembly.GetExecutingAssembly()
            .GetManifestResourceStream("McpAwtHelper.jar");
        if (stream is null)
        {
            error = "AWT helper jar is not embedded in this agent build (build requires a JDK)";
            Log.Warn("awt: helper jar not embedded");
            return null;
        }
        using var ms = new MemoryStream();
        stream.CopyTo(ms);
        var bytes = ms.ToArray();
        var hash = Convert.ToHexString(
            System.Security.Cryptography.SHA256.HashData(bytes))[..8].ToLowerInvariant();
        var path = Path.Combine(Path.GetTempPath(), $"mrc-awt-helper-{hash}.jar");
        if (!File.Exists(path) || new FileInfo(path).Length != bytes.Length)
        {
            var tmp = path + ".tmp";
            File.WriteAllBytes(tmp, bytes);
            File.Move(tmp, path, overwrite: true);
        }
        return path;
    }

    /// <summary>
    /// The java executable that belongs to the target JVM (same install, so
    /// the Attach API matches). Falls back to JAVA_HOME / Program Files.
    /// useModules means JDK 9+ (lib/modules present); otherwise tools.jar
    /// (Java 8) is returned for the launcher classpath when it exists.
    /// </summary>
    private static (string? Exe, bool UseModules, string? ToolsJar) FindJavaExe(int pid)
    {
        var candidates = new List<string>();
        try
        {
            var exe = Process.GetProcessById(pid).MainModule?.FileName;
            if (!string.IsNullOrEmpty(exe))
            {
                var dir = Path.GetDirectoryName(exe);
                if (!string.IsNullOrEmpty(dir))
                {
                    candidates.Add(Path.Combine(dir, "java.exe"));
                    candidates.Add(exe);
                }
            }
        }
        catch (Exception)
        {
            // fall through to the searched locations
        }
        var javaHome = Environment.GetEnvironmentVariable("JAVA_HOME");
        if (!string.IsNullOrEmpty(javaHome)) candidates.Add(Path.Combine(javaHome, "bin", "java.exe"));
        foreach (var root in new[]
                 {
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
                 })
        {
            if (string.IsNullOrEmpty(root)) continue;
            foreach (var sub in new[] { "Java", "Eclipse Adoptium", "Microsoft" })
            {
                var baseDir = Path.Combine(root, sub);
                if (!Directory.Exists(baseDir)) continue;
                foreach (var jdk in Directory.EnumerateDirectories(baseDir).OrderByDescending(d => d))
                    candidates.Add(Path.Combine(jdk, "bin", "java.exe"));
            }
        }

        foreach (var candidate in candidates)
        {
            if (string.IsNullOrEmpty(candidate) || !File.Exists(candidate)) continue;
            var binDir = Path.GetDirectoryName(candidate) ?? "";
            var homeDir = Path.GetDirectoryName(binDir) ?? "";
            var useModules = File.Exists(Path.Combine(homeDir, "lib", "modules"));
            var toolsJar = Path.Combine(homeDir, "lib", "tools.jar");
            return (candidate, useModules, File.Exists(toolsJar) ? toolsJar : null);
        }
        return (null, false, null);
    }

    /// <summary>Case/accent-insensitive comparison key for element names.</summary>
    public static string Fold(string s)
    {
        if (string.IsNullOrEmpty(s)) return "";
        var decomposed = s.Normalize(NormalizationForm.FormD);
        var sb = new StringBuilder(decomposed.Length);
        foreach (var ch in decomposed)
        {
            if (CharUnicodeInfo.GetUnicodeCategory(ch) != UnicodeCategory.NonSpacingMark)
                sb.Append(ch);
        }
        return string.Join(" ",
            sb.ToString().ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    private static string Truncate(string s, int max) =>
        s.Length <= max ? s : s[..max] + "...";
}
