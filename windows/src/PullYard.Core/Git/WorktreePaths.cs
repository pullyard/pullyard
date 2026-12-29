using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace PullYard.Core.Git;

public sealed record WorktreePlace(string Root, string Path, string Name);

public static class WorktreePaths
{
    private static readonly char[] Separators = { '/', '\\' };

    private static StringComparison Comparison => OperatingSystem.IsWindows() || OperatingSystem.IsMacOS() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    public static bool IsWsl(string path)
    {
        var p = path.Replace('/', '\\');
        return p.StartsWith(@"\\wsl$\", StringComparison.OrdinalIgnoreCase) || p.StartsWith(@"\\wsl.localhost\", StringComparison.OrdinalIgnoreCase);
    }

    public static WorktreePlace? Locate(string folder)
    {
        var places = new List<WorktreePlace>();
        foreach (var marker in new[] { "\\.claude\\worktrees\\", "/.claude/worktrees/" })
        {
            for (var i = folder.IndexOf(marker, StringComparison.OrdinalIgnoreCase); i >= 0; i = folder.IndexOf(marker, i + 1, StringComparison.OrdinalIgnoreCase))
            {
                var start = i + marker.Length;
                var end = folder.IndexOfAny(Separators, start);
                if (end < 0) end = folder.Length;
                if (end > start) places.Add(new WorktreePlace(folder[..i], folder[..end], folder[start..end]));
            }
        }
        places.AddRange(Siblings(folder));
        if (places.Count == 0) return null;
        return places.MaxBy(p => p.Path.Length)! with { Root = places.MinBy(p => p.Root.Length)!.Root };
    }

    private static IEnumerable<WorktreePlace> Siblings(string folder)
    {
        const string suffix = "-worktrees";
        for (var from = 0; from < folder.Length;)
        {
            var i = folder.IndexOf(suffix, from, StringComparison.OrdinalIgnoreCase);
            if (i < 0) yield break;
            var start = i + suffix.Length + 1;
            from = i + suffix.Length;
            if (start >= folder.Length || !Separators.Contains(folder[start - 1])) continue;
            var end = folder.IndexOfAny(Separators, start);
            if (end < 0) end = folder.Length;
            if (end == start) continue;
            var root = folder[..i];
            var git = System.IO.Path.Combine(root, ".git");
            if (Directory.Exists(git) || File.Exists(git)) yield return new WorktreePlace(root, folder[..end], folder[start..end]);
        }
    }

    public static bool IsWorktree(string folder) => Locate(folder) is not null;

    public static bool Exists(string path)
    {
        try
        {
            File.GetAttributes(path);
            return true;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            var root = System.IO.Path.GetPathRoot(System.IO.Path.GetFullPath(path));
            if (!string.IsNullOrEmpty(root) && !Directory.Exists(root)) throw new IOException($"{root} is not available");
            return false;
        }
    }

    public static bool IsLink(string path) => (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;

    public static string Clean(string path)
    {
        var p = OperatingSystem.IsWindows() ? path.Replace('/', '\\') : path;
        return System.IO.Path.TrimEndingDirectorySeparator(System.IO.Path.GetFullPath(p));
    }

    public static string Real(string path)
    {
        var full = Clean(path);
        var rest = new Stack<string>();
        var current = full;
        while (!Directory.Exists(current) && !File.Exists(current))
        {
            var parent = System.IO.Path.GetDirectoryName(current);
            if (string.IsNullOrEmpty(parent)) return full;
            rest.Push(System.IO.Path.GetFileName(current));
            current = parent;
        }
        var real = OperatingSystem.IsWindows() ? FinalPath(current) ?? current : ResolveLinks(current);
        foreach (var part in rest) real = System.IO.Path.Combine(real, part);
        return System.IO.Path.TrimEndingDirectorySeparator(real);
    }

    private static string ResolveLinks(string path)
    {
        for (var hops = 0; hops < 40; hops++)
        {
            var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
            var current = "/";
            var changed = false;
            for (var i = 0; i < parts.Length; i++)
            {
                current = System.IO.Path.Combine(current, parts[i]);
                FileSystemInfo info = Directory.Exists(current) ? new DirectoryInfo(current) : new FileInfo(current);
                if (info.LinkTarget is not { } target) continue;
                var baseDir = System.IO.Path.GetDirectoryName(current) ?? "/";
                path = System.IO.Path.GetFullPath(System.IO.Path.Combine(new[] { System.IO.Path.Combine(baseDir, target) }.Concat(parts.Skip(i + 1)).ToArray()));
                changed = true;
                break;
            }
            if (!changed) return path;
        }
        return path;
    }

    private static string? FinalPath(string path)
    {
        using var handle = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (handle.IsInvalid) return null;
        var buffer = new StringBuilder(1024);
        var length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
        if (length > buffer.Capacity)
        {
            buffer = new StringBuilder((int)length + 1);
            length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
        }
        if (length == 0 || length > buffer.Capacity) return null;
        var s = buffer.ToString();
        if (s.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) return @"\\" + s[8..];
        return s.StartsWith(@"\\?\") ? s[4..] : s;
    }

    public static uint ReparseTag(string path)
    {
        if (!OperatingSystem.IsWindows()) return 0xA000000C;
        var data = new byte[592];
        var handle = FindFirstFileW(path, data);
        if (handle == new IntPtr(-1)) throw new IOException($"{path} could not be read");
        FindClose(handle);
        return BitConverter.ToUInt32(data, 36);
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr FindFirstFileW(string name, [Out] byte[] data);

    [DllImport("kernel32.dll")]
    private static extern bool FindClose(IntPtr handle);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetFinalPathNameByHandleW(SafeFileHandle file, StringBuilder path, uint length, uint flags);

    public static bool Same(string a, string b) => string.Equals(Real(a), Real(b), Comparison);

    public static bool Inside(string root, string path)
    {
        var r = Real(root);
        var p = Real(path);
        return string.Equals(r, p, Comparison) || p.StartsWith(System.IO.Path.EndsInDirectorySeparator(r) ? r : r + System.IO.Path.DirectorySeparatorChar, Comparison);
    }
}
