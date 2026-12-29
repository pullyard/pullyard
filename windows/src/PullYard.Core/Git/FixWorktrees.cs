namespace PullYard.Core.Git;

public enum FixPlace { Isolated, Main, Existing }

public sealed record FixWorktrees(string PullRequestPath, bool PullRequestExists, IReadOnlyList<WorktreeEntry> Others)
{
    public static List<WorktreeEntry> Choices(IReadOnlyList<WorktreeEntry> list, string clone, string pullRequestPath, Func<string, bool>? exists = null) =>
        list.Skip(1)
            .Where(e => !e.Bare && !e.Prunable && (exists ?? Directory.Exists)(e.Path) && !WorktreePaths.Same(e.Path, clone) && !WorktreePaths.Same(e.Path, pullRequestPath))
            .ToList();

    public static async Task<FixWorktrees> Load(string clone, int number, GitRunner? git = null, CancellationToken ct = default)
    {
        var (path, exists) = await PRWorktrees.Target(clone, number, git, ct).ConfigureAwait(false);
        try
        {
            return new FixWorktrees(path, exists, Choices(await WorktreeList.Load(clone, git, ct).ConfigureAwait(false), clone, path));
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return new FixWorktrees(path, exists, Array.Empty<WorktreeEntry>());
        }
    }

    public static async Task<bool> IsUsable(string clone, string path, GitRunner? runner = null, CancellationToken ct = default)
    {
        var git = runner ?? GitRunner.Shared;
        try
        {
            if (!Directory.Exists(path) || WorktreeList.Find(await WorktreeList.Load(clone, git, ct).ConfigureAwait(false), path) is null) return false;
            var top = await git.Run(path, new[] { "rev-parse", "--show-toplevel" }, null, ct).ConfigureAwait(false);
            return top.Ok && top.Out.Trim() is { Length: > 0 } answer && WorktreePaths.Same(answer, path);
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    public static string Prompt(string prompt, string path) => $"You are working in the git worktree `{path}`. Run commands and edit files there.\n\n{prompt}";
}
