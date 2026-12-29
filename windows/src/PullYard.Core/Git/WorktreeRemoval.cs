namespace PullYard.Core.Git;

public enum RemovalOutcome { Removed, Blocked, CheckFailed, Changed, SaveFailed, LinkFailed, InUse, RenameStuck, GitFailed, FilesLeft }

public sealed record RemovalResult(RemovalOutcome Outcome, string Detail = "", WorktreeReport? Report = null, string? SavedBranch = null, bool BranchDeleted = false, IReadOnlyList<string>? SavedLost = null)
{
    public IReadOnlyList<string> SavedLostBranches => SavedLost ?? Array.Empty<string>();
    public bool Removed => Outcome == RemovalOutcome.Removed;
}

public static class WorktreeRemoval
{
    internal static bool Move(string from, string to)
    {
        try
        {
            Directory.Move(from, to);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    public static async Task<RemovalResult> Remove(WorktreeReport seen, bool deleteChanges, WorktreeUse use, GitRunner? runner = null, bool? probe = null, CancellationToken ct = default)
    {
        using var gate = await SessionWorktrees.Lock(seen.CommonDir, ct).ConfigureAwait(false);
        GitRunner git;
        WorktreeReport now;
        try
        {
            git = (runner ?? GitRunner.Shared).WithoutHooks();
            now = await WorktreeSafety.Inspect(seen.Path, use, git, ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is WorktreeCheckException or GitException)
        {
            return new RemovalResult(RemovalOutcome.CheckFailed, e.Message);
        }
        if (now.Block is not null) return new RemovalResult(RemovalOutcome.Blocked, now.BlockDetail, now);
        if (now.Fingerprint != seen.Fingerprint || now.Fingerprint.Length == 0 || now.Operation != seen.Operation || now.Branch != seen.Branch || now.OwnCommits != seen.OwnCommits || !now.LostCommits.SequenceEqual(seen.LostCommits))
            return new RemovalResult(RemovalOutcome.Changed, Report: now);
        if (now.HasChanges && !(deleteChanges && now.FingerprintComplete)) return new RemovalResult(RemovalOutcome.Changed, Report: now);

        string? saved = null;
        if (now.SavedBranch is { } save)
        {
            var problem = await Save(now.Main, save, now.Head, git, ct).ConfigureAwait(false);
            if (problem is not null) return new RemovalResult(RemovalOutcome.SaveFailed, problem, now);
            saved = save;
        }
        var savedLost = new List<string>();
        foreach (var sha in now.LostTips)
        {
            var name = WorktreeReport.LostBranch(sha);
            var problem = await Save(now.Main, name, sha, git, ct).ConfigureAwait(false);
            if (problem is not null) return new RemovalResult(RemovalOutcome.SaveFailed, problem, now, saved, SavedLost: savedLost);
            savedLost.Add(name);
        }

        RemovalResult Result(RemovalOutcome outcome, string detail = "", WorktreeReport? report = null, bool deleted = false) => new(outcome, detail, report ?? now, saved, deleted, savedLost);

        async Task<RemovalResult?> Recheck(IReadOnlyList<string> unlinked)
        {
            WorktreeReport last;
            try
            {
                last = await WorktreeSafety.Inspect(now.Path, use, git, ct).ConfigureAwait(false);
            }
            catch (WorktreeCheckException e)
            {
                return Result(RemovalOutcome.CheckFailed, e.Message);
            }
            if (last.Block is not null) return Result(RemovalOutcome.Blocked, last.BlockDetail, last);
            var same = last.Head == now.Head && last.Branch == now.Branch && last.Operation == now.Operation && !last.LostCommits.Except(now.LostCommits).Any()
                && WorktreeSafety.Print(WorktreeSafety.Without(last.Marks, unlinked)) == WorktreeSafety.Print(WorktreeSafety.Without(now.Marks, unlinked));
            return same ? null : Result(RemovalOutcome.Changed, report: last);
        }

        IReadOnlyList<string> unlinked = Array.Empty<string>();
        await use.Release(now.Path).ConfigureAwait(false);
        if (probe ?? OperatingSystem.IsWindows())
        {
            var aside = now.Path + ".removing";
            if (WorktreePaths.Exists(aside) || !use.Move(now.Path, aside)) return Result(RemovalOutcome.InUse, now.Path);
            var back = false;
            for (var i = 0; i < 20 && !(back = use.Move(aside, now.Path)); i++) await Task.Delay(100, CancellationToken.None).ConfigureAwait(false);
            if (!back) return Result(RemovalOutcome.RenameStuck, $"{aside}\n{now.Path}");
            var (links, unread) = OutsideLinks(now.Path, use.ReparseTag);
            if (unread is not null) return Result(RemovalOutcome.LinkFailed, unread);
            if (links.Count > 0)
            {
                if (await Recheck(Array.Empty<string>()).ConfigureAwait(false) is { } early) return early;
                if (Unlink(links) is { } link) return Result(RemovalOutcome.LinkFailed, link);
                unlinked = links.Select(l => Path.GetRelativePath(now.Path, l).Replace('\\', '/')).ToList();
            }
        }
        if (await Recheck(unlinked).ConfigureAwait(false) is { } late) return late;

        var args = new List<string> { "-c", "status.showUntrackedFiles=all", "worktree", "remove" };
        if (now.HasChanges) args.Add("--force");
        args.Add(now.Path);
        var removed = await git.Run(now.Main, args, null, ct).ConfigureAwait(false);
        if (!removed.Ok)
        {
            var gone = await Unregistered(now, git).ConfigureAwait(false);
            if (gone && Directory.Exists(now.Path)) return Result(RemovalOutcome.FilesLeft, now.Path);
            return Result(RemovalOutcome.GitFailed, removed.Reason);
        }
        var deleted = now.DeletesBranch && await DeleteBranch(now, git).ConfigureAwait(false);
        return Result(RemovalOutcome.Removed, deleted: deleted);
    }

    internal static async Task<string?> Save(string dir, string branch, string sha, GitRunner git, CancellationToken ct = default)
    {
        try
        {
            if (await SessionWorktrees.RefSha(dir, "refs/heads/" + branch, git, ct).ConfigureAwait(false) == sha) return null;
        }
        catch (GitException e)
        {
            return e.Message;
        }
        var r = await git.Run(dir, new[] { "branch", "--no-track", branch, sha }, null, ct).ConfigureAwait(false);
        return r.Ok ? null : r.Reason;
    }

    private static async Task<bool> Unregistered(WorktreeReport report, GitRunner git)
    {
        try
        {
            return WorktreeList.Find(await WorktreeList.Load(report.Main, git).ConfigureAwait(false), report.Path) is null;
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    private static async Task<bool> DeleteBranch(WorktreeReport report, GitRunner git)
    {
        if (report.Branch is not { } branch) return false;
        try
        {
            var list = await WorktreeList.Load(report.Main, git).ConfigureAwait(false);
            if (list.Any(e => e.Branch == branch)) return false;
            if (await WorktreeSafety.Own(git, report.Main, branch, report.PullRequest, CancellationToken.None).ConfigureAwait(false) != 0) return false;
            var stashes = await WorktreeSafety.Ask(git, report.Main, "stashes", CancellationToken.None, "stash", "list", "--format=%gd%x09%gs").ConfigureAwait(false);
            if (WorktreeSafety.StashesOn(branch, stashes) > 0) return false;
        }
        catch (Exception e) when (e is GitException or WorktreeCheckException)
        {
            return false;
        }
        var r = await git.Run(report.Main, "update-ref", "-d", "refs/heads/" + branch, report.Head).ConfigureAwait(false);
        if (!r.Ok) return false;
        if (report.PullRequest is { } n) await git.Run(report.Main, "update-ref", "-d", PRWorktrees.PullRef(n)).ConfigureAwait(false);
        if (report.PullRequest is { } m) await git.Run(report.Main, "update-ref", "-d", PRWorktrees.FetchRef(m)).ConfigureAwait(false);
        return true;
    }

    internal const uint MountPoint = 0xA0000003;
    internal const uint SymbolicLink = 0xA000000C;

    internal static string? UnlinkOutside(string root, Func<string, uint> reparseTag)
    {
        var (links, unread) = OutsideLinks(root, reparseTag);
        return unread ?? Unlink(links);
    }

    private static string? Unlink(IEnumerable<string> links)
    {
        foreach (var link in links)
        {
            try
            {
                Directory.Delete(link, false);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                return link;
            }
        }
        return null;
    }

    private static (List<string> Links, string? Unread) OutsideLinks(string root, Func<string, uint> reparseTag)
    {
        var links = new List<string>();
        var folders = new Stack<string>();
        folders.Push(root);
        while (folders.Count > 0)
        {
            var folder = folders.Pop();
            try
            {
                foreach (var child in new DirectoryInfo(folder).EnumerateDirectories())
                {
                    var tag = (child.Attributes & FileAttributes.ReparsePoint) == 0 ? 0 : reparseTag(child.FullName);
                    if (tag == SymbolicLink) continue;
                    if (tag != MountPoint)
                    {
                        folders.Push(child.FullName);
                        continue;
                    }
                    if (child.LinkTarget is not { } target) return (links, child.FullName);
                    var full = Path.IsPathRooted(target) ? target : Path.Combine(folder, target);
                    if (!WorktreePaths.Inside(root, full)) links.Add(child.FullName);
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                return (links, folder);
            }
        }
        return (links, null);
    }
}
