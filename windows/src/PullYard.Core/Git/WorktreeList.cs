namespace PullYard.Core.Git;

public sealed record WorktreeEntry(string Path, string? Head, string? Branch, bool Detached, bool Bare, string? Locked, bool Prunable, bool Main)
{
    public string Name => System.IO.Path.GetFileName(Path.TrimEnd('/', '\\'));
}

public static class WorktreeList
{
    public static List<WorktreeEntry> Parse(string porcelain)
    {
        var result = new List<WorktreeEntry>();
        string? path = null, head = null, branch = null, locked = null;
        bool detached = false, bare = false, prunable = false;
        void Flush()
        {
            if (path is not null) result.Add(new WorktreeEntry(path, head, branch, detached, bare, locked, prunable, result.Count == 0));
            path = head = branch = locked = null;
            detached = bare = prunable = false;
        }
        foreach (var line in porcelain.Replace("\r", "").Split('\n'))
        {
            if (line.Length == 0)
            {
                Flush();
                continue;
            }
            var space = line.IndexOf(' ');
            var key = space < 0 ? line : line[..space];
            var value = space < 0 ? "" : line[(space + 1)..];
            switch (key)
            {
                case "worktree":
                    Flush();
                    path = value;
                    break;
                case "HEAD": head = value; break;
                case "branch": branch = value.StartsWith("refs/heads/") ? value["refs/heads/".Length..] : value; break;
                case "detached": detached = true; break;
                case "bare": bare = true; break;
                case "locked": locked = value; break;
                case "prunable": prunable = true; break;
            }
        }
        Flush();
        return result;
    }

    public static async Task<List<WorktreeEntry>> Load(string dir, GitRunner? git = null, CancellationToken ct = default)
    {
        var r = await (git ?? GitRunner.Shared).Run(dir, new[] { "worktree", "list", "--porcelain" }, null, ct).ConfigureAwait(false);
        if (!r.Ok) throw new GitException($"git worktree failed: {r.Reason}");
        var list = Parse(r.Out);
        if (list.Count == 0) throw new GitException("git worktree failed: no worktrees listed");
        return list.Select(e => e with { Path = WorktreePaths.Clean(e.Path) }).ToList();
    }

    public static WorktreeEntry? Find(IEnumerable<WorktreeEntry> entries, string path) => entries.FirstOrDefault(e => WorktreePaths.Same(e.Path, path));
}
