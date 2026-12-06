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
    int Index)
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

/// <summary>
/// Reads a Java window's real component tree through the AWT hierarchy, by
/// attaching a small read-only Java agent (java-helper) to the target JVM.
///
/// Why: the Java Access Bridge only exposes AccessibleContexts, and custom
/// Swing containers (OutlookBar tabs, hand-painted panels) report zero
/// accessible children while their AWT tree is normal. Container.getComponents
/// walked on the EDT sees those components with their text and screen bounds.
/// The agent never mutates the application; it only dumps the tree to a file.
///
/// Everything here is best-effort: no JDK, attach disabled, timeout, parse
/// failure — all of it returns an empty list (and an error string for the
/// caller to surface) so the JAB path remains the fallback.
/// </summary>
public static class JavaAwt
{
    private static readonly object Gate = new();
    private const int AttachTimeoutMs = 15000;

    /// <summary>Reads the AWT component tree of one Java window.</summary>
    public static List<AwtNode> ReadTree(IntPtr hwnd, int pid, out string? error)
    {
        error = null;
        if (pid <= 0) return new List<AwtNode>();
        lock (Gate)
        {
            try
            {
                return ReadTreeLocked(hwnd, pid, out error);
            }
            catch (Exception ex)
            {
                error = ex.Message;
                Log.Warn("awt: tree walk failed", new { pid, error = ex.Message });
                return new List<AwtNode>();
            }
        }
    }

    private static List<AwtNode> ReadTreeLocked(IntPtr hwnd, int pid, out string? error)
    {
        error = null;
        var jar = EnsureHelperJar(out error);
        if (jar is null) return new List<AwtNode>();

        var (javaExe, useModules) = FindJavaExe(pid);
        if (javaExe is null)
        {
            error = "no java executable found for the target JVM";
            Log.Warn("awt: no java executable for attach", new { pid });
            return new List<AwtNode>();
        }

        var outFile = Path.Combine(Path.GetTempPath(), $"mrc-awt-{pid}-{Guid.NewGuid():N}.json");
        try
        {
            var psi = new ProcessStartInfo(javaExe)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
            };
            if (useModules) psi.ArgumentList.Add("--add-modules");
            if (useModules) psi.ArgumentList.Add("jdk.attach");
            psi.ArgumentList.Add("-cp");
            psi.ArgumentList.Add(jar);
            psi.ArgumentList.Add("McpAwtAttach");
            psi.ArgumentList.Add(pid.ToString());
            psi.ArgumentList.Add(jar);
            psi.ArgumentList.Add(outFile);

            using var proc = Process.Start(psi);
            if (proc is null)
            {
                error = "could not start the java attach process";
                return new List<AwtNode>();
            }
            if (!proc.WaitForExit(AttachTimeoutMs))
            {
                try { proc.Kill(entireProcessTree: true); } catch (Exception) { }
                error = $"java attach timed out after {AttachTimeoutMs} ms";
                Log.Warn("awt: attach timed out", new { pid });
                return new List<AwtNode>();
            }
            if (!File.Exists(outFile))
            {
                var stderr = "";
                try { stderr = proc.StandardError.ReadToEnd().Trim(); } catch (Exception) { }
                error = string.IsNullOrEmpty(stderr)
                    ? $"java attach exited {proc.ExitCode} without output"
                    : $"java attach failed: {Truncate(stderr, 300)}";
                Log.Warn("awt: attach produced no tree", new { pid, exit = proc.ExitCode });
                return new List<AwtNode>();
            }
            return ParseTree(File.ReadAllText(outFile, Encoding.UTF8), hwnd, out error);
        }
        finally
        {
            try { if (File.Exists(outFile)) File.Delete(outFile); } catch (Exception) { }
        }
    }

    /// <summary>Finds AWT components by name/class/control type in one window.</summary>
    public static List<AwtNode> Find(
        IntPtr hwnd, int pid, string? name, string? className, string? controlType, int max)
    {
        var hits = new List<AwtNode>();
        foreach (var node in ReadTree(hwnd, pid, out _))
        {
            if (hits.Count >= max) break;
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
        return hits;
    }

    private static List<AwtNode> ParseTree(string json, IntPtr hwnd, out string? error)
    {
        error = null;
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (root.TryGetProperty("error", out var err))
        {
            error = err.GetString();
            return new List<AwtNode>();
        }
        if (!root.TryGetProperty("windows", out var windows) || windows.GetArrayLength() == 0)
            return new List<AwtNode>();

        // Pick the window that is this hwnd: same physical rect (Java reports
        // logical pixels, so compare sizes and fall back to the largest).
        var target = ScreenGeometry.RectOf(hwnd.ToInt64());
        var chosen = -1;
        var chosenArea = -1L;
        var i = 0;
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
            i++;
        }
        if (chosen < 0 && windows.GetArrayLength() == 1)
            chosen = windows[0].GetProperty("index").GetInt32();
        if (chosen < 0) return new List<AwtNode>();

        var chosenWin = windows.EnumerateArray()
            .First(w => w.GetProperty("index").GetInt32() == chosen);
        var winW = chosenWin.GetProperty("width").GetInt32();
        var winH = chosenWin.GetProperty("height").GetInt32();
        var scale = (hwnd == IntPtr.Zero || winW <= 0) ? 1.0 : ScreenGeometry.ScaleOf(hwnd.ToInt64(), winW, winH);
        int MapX(int x) => scale == 1.0 ? x : (int)Math.Round(target.X + (x - chosenWin.GetProperty("x").GetInt32()) * scale);
        int MapY(int y) => scale == 1.0 ? y : (int)Math.Round(target.Y + (y - chosenWin.GetProperty("y").GetInt32()) * scale);
        int MapW(int w) => scale == 1.0 ? w : Math.Max(0, (int)Math.Round(w * scale));

        var nodes = new List<AwtNode>();
        if (!root.TryGetProperty("nodes", out var arr)) return nodes;
        foreach (var n in arr.EnumerateArray())
        {
            if (n.GetProperty("w").GetInt32() != chosen) continue;
            nodes.Add(new AwtNode(
                n.GetProperty("cls").GetString() ?? "",
                n.GetProperty("name").GetString() ?? "",
                n.GetProperty("text").GetString() ?? "",
                n.GetProperty("accName").GetString() ?? "",
                n.GetProperty("accRole").GetString() ?? "",
                MapX(n.GetProperty("x").GetInt32()),
                MapY(n.GetProperty("y").GetInt32()),
                MapW(n.GetProperty("width").GetInt32()),
                MapH(n.GetProperty("height").GetInt32()),
                Math.Max(0, n.GetProperty("d").GetInt32()),
                n.GetProperty("visible").GetBoolean(),
                n.GetProperty("showing").GetBoolean(),
                n.GetProperty("enabled").GetBoolean(),
                nodes.Count));
        }
        return nodes;

        int MapH(int h) => scale == 1.0 ? h : Math.Max(0, (int)Math.Round(h * scale));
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
    /// the Attach API module matches). Falls back to JAVA_HOME / Program Files.
    /// </summary>
    private static (string? Exe, bool UseModules) FindJavaExe(int pid)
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
            var javaHomeDir = Path.GetDirectoryName(binDir) ?? "";
            var useModules = File.Exists(Path.Combine(javaHomeDir, "lib", "modules"));
            return (candidate, useModules);
        }
        return (null, false);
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
