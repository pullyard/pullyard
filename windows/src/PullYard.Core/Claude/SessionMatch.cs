using System.Text;
using System.Text.Json;
using PullYard.Core.Util;

namespace PullYard.Core.Claude;

public sealed record SessionMatch(string? Folder, string Name)
{
    private static bool IsWindowsPath(string path) => path.StartsWith(@"\\", StringComparison.Ordinal) || (path.Length > 1 && path[1] == ':' && char.IsAsciiLetter(path[0]));

    private static List<string> Parts(string path)
    {
        var parts = new List<string>();
        foreach (var part in (IsWindowsPath(path) ? path.Replace('\\', '/') : path).Split('/', StringSplitOptions.RemoveEmptyEntries))
        {
            if (part == ".") continue;
            if (part != "..") parts.Add(part);
            else if (parts.Count > 0) parts.RemoveAt(parts.Count - 1);
        }
        return parts;
    }

    public bool Contains(string path)
    {
        var compare = OperatingSystem.IsLinux() && !IsWindowsPath(path) ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase;
        var own = Parts(path);
        if (own.Count == 0) return false;
        if (Folder is null) return Name.Length > 0 && own[^1].Equals(Name, StringComparison.OrdinalIgnoreCase);
        var clone = Parts(Folder);
        if (clone.Count == 0 || own.Count < clone.Count) return false;
        for (var i = 0; i < clone.Count - 1; i++)
            if (!own[i].Equals(clone[i], compare)) return false;
        var last = own[clone.Count - 1];
        return last.Equals(clone[^1], compare) || (own.Count > clone.Count && last.Equals(clone[^1] + "-worktrees", compare));
    }
}

public sealed record SessionChoice(ClaudeTab? Tab, ClaudeSessionInfo? Past)
{
    public string Title => (Tab?.Title ?? Past?.Title ?? "").Trim();
    public string Folder => Tab?.Folder ?? Past?.Cwd ?? "";
    public bool CanReceive => Tab is null ? Past is not null : Tab.Chat is not null;
    public string Key => Tab is null ? "past " + Past?.Id : "tab " + Tab.Id;
}

public static class SessionDestinations
{
    public const int PastLimit = 10;

    public static List<SessionChoice> Open(IEnumerable<ClaudeTab> tabs, SessionMatch match) =>
        tabs.OrderBy(t => match.Contains(t.Folder) ? 0 : 1).ThenByDescending(t => t.StartedAt).Select(t => new SessionChoice(t, null)).ToList();

    public static List<SessionChoice> Past(IEnumerable<ClaudeTab> tabs, IEnumerable<ClaudeProject> projects, SessionMatch match, Func<string, bool>? exists = null)
    {
        var open = tabs.Select(t => t.SessionId).ToHashSet();
        return projects.SelectMany(p => p.Sessions)
            .Where(s => !s.Archived && !open.Contains(s.Id) && match.Contains(s.Cwd))
            .DistinctBy(s => s.Id)
            .OrderByDescending(s => s.Modified)
            .Where(s => (exists ?? Directory.Exists)(s.Cwd))
            .Take(PastLimit)
            .Select(s => new SessionChoice(null, s))
            .ToList();
    }

    public static SessionChoice? Keep(SessionChoice? current, IReadOnlyList<SessionChoice> open, IReadOnlyList<SessionChoice> past)
    {
        if (current is null) return null;
        var now = open.Concat(past).FirstOrDefault(c => c.Key == current.Key);
        if (now is null && current.Past is { Id.Length: > 0 } session) now = open.FirstOrDefault(c => c.Tab?.SessionId == session.Id);
        return now is { CanReceive: true } ? now : null;
    }

    public static SessionChoice? Preselect(SessionChoice? current, IReadOnlyList<SessionChoice> open, IReadOnlyList<SessionChoice> past, SessionMatch match) =>
        Keep(current, open, past)
        ?? open.FirstOrDefault(c => c.CanReceive && match.Contains(c.Folder))
        ?? past.FirstOrDefault()
        ?? open.FirstOrDefault(c => c.CanReceive);

    public static string? LastMode(string file)
    {
        string? mode = null;
        try
        {
            using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            while (reader.ReadLine() is { } line)
            {
                if (!line.Contains("\"permissionMode\"", StringComparison.Ordinal)) continue;
                try
                {
                    using var json = JsonDocument.Parse(line);
                    if (json.RootElement.ValueKind == JsonValueKind.Object && !(json.RootElement.TryGetProperty("isSidechain", out var side) && side.ValueKind == JsonValueKind.True) && json.RootElement.TryGetProperty("permissionMode", out var value) && value.ValueKind == JsonValueKind.String)
                        mode = ResumeMode.Known(value.GetString());
                }
                catch (JsonException)
                {
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
        {
            return null;
        }
        return mode;
    }
}
