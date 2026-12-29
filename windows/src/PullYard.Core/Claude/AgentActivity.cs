using System.Text.RegularExpressions;
using PullYard.Core.Git;

namespace PullYard.Core.Claude;

public static class AgentActivity
{
    public const int Window = 80;

    private static readonly string[] PathKeys = { "file_path", "notebook_path", "path", "cwd" };
    private static readonly Regex CdRx = new("(?:^|[\\s;&|(])cd\\s+(?:/d\\s+)?(\"[^\"]+\"|'[^']+'|[^\\s;&|)]+)", RegexOptions.Compiled);
    private static readonly Regex DriveRx = new("^/([A-Za-z])(/|$)", RegexOptions.Compiled);

    public static IEnumerable<string> Paths(ToolItem tool, string folder)
    {
        foreach (var key in PathKeys)
            if (tool.Str(key) is { Length: > 0 } p) yield return Resolve(folder, p);
        var at = folder;
        foreach (Match m in CdRx.Matches(tool.Str("command") ?? ""))
        {
            at = Resolve(at, m.Groups[1].Value.Trim('"', '\''));
            yield return at;
        }
    }

    private static string Resolve(string folder, string path)
    {
        if (OperatingSystem.IsWindows()) path = DriveRx.Replace(path, m => m.Groups[1].Value + ":/");
        return Path.IsPathRooted(path) ? path : Path.Combine(folder, path);
    }

    public static bool WorksIn(IReadOnlyList<ChatItem> items, string folder, string worktree)
    {
        foreach (var tool in items.Skip(Math.Max(0, items.Count - Window)).OfType<ToolItem>())
        {
            if ((tool.Str("command") ?? "").Contains(worktree, StringComparison.OrdinalIgnoreCase)) return true;
            foreach (var path in Paths(tool, folder))
            {
                try
                {
                    if (WorktreePaths.Inside(worktree, path)) return true;
                }
                catch (Exception e) when (e is ArgumentException or IOException or NotSupportedException or UnauthorizedAccessException)
                {
                }
            }
        }
        return false;
    }
}
