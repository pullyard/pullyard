using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Util;

namespace PullYard.Core.Git;

public sealed record PRWorktree(string Path, string Branch, string Remote, string HeadOid, bool Reused, bool Dirty, int LocalCommits = 0, string? Warning = null, bool CanPush = true);

public sealed class GitException(string message) : Exception(message);

public static class PRWorktrees
{
    public static string NewPath(string main, int number) => System.IO.Path.Combine(WorktreePaths.Clean(main), ".claude", "worktrees", $"pr-{number}");

    public static string LegacyPath(string main, int number)
    {
        var full = WorktreePaths.Clean(main);
        var parent = System.IO.Path.GetDirectoryName(full) ?? full;
        return System.IO.Path.Combine(parent, System.IO.Path.GetFileName(full) + "-worktrees", $"pr-{number}");
    }

    public static string Branch(int number) => $"pullyard/pr-{number}";

    public static string PullRef(int number) => $"refs/pullyard/pr/{number}";

    public static string FetchRef(int number) => $"refs/pullyard/fetch/{number}";

    private static async Task<string> Ask(GitRunner git, string dir, CancellationToken ct, params string[] args)
    {
        var r = await git.Run(dir, args, null, ct).ConfigureAwait(false);
        return r.Ok ? r.Out.Trim() : throw new GitException($"git {GitRunner.Command(args)} failed: {r.Reason}");
    }

    public static Task<string> Git(IEnumerable<string> args, string dir, CancellationToken ct = default) => Ask(GitRunner.Shared, dir, ct, args.ToArray());

    public static string? Remote(RepoRef repo, string remotes)
    {
        var target = repo.Full.ToLowerInvariant();
        foreach (var line in remotes.Replace("\r", "").Split('\n'))
        {
            var parts = line.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 2 || parts[^1] == "(push)") continue;
            if (PointsTo(parts[1], target)) return parts[0];
        }
        return null;
    }

    private static bool PointsTo(string address, string target)
    {
        var url = address.Replace('\\', '/').ToLowerInvariant();
        if (url.EndsWith(".git")) url = url[..^4];
        return url.EndsWith("/" + target) || url.EndsWith(":" + target);
    }

    internal static bool PushesTo(RepoRef repo, string remote, string remotes)
    {
        var addresses = remotes.Replace("\r", "").Split('\n')
            .Select(l => l.Split(new[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries))
            .Where(p => p.Length > 2 && p[0] == remote && p[^1] == "(push)").ToList();
        return addresses.Count > 0 && addresses.All(p => PointsTo(p[1], repo.Full.ToLowerInvariant()));
    }

    private static async Task<string> MainRoot(string clone, IReadOnlyList<WorktreeEntry> list, GitRunner git, CancellationToken ct) =>
        await SessionWorktrees.OpenedRoot(clone, list[0].Path, git, ct).ConfigureAwait(false);

    private static async Task<bool> IsIntact(string path, GitRunner git, CancellationToken ct) =>
        File.Exists(System.IO.Path.Combine(path, ".git")) && WorktreePaths.Same(await Ask(git, path, ct, "rev-parse", "--show-toplevel").ConfigureAwait(false), path);

    private static async Task<int> Own(GitRunner git, string dir, string from, string head, int number, CancellationToken ct)
    {
        var args = new List<string> { "rev-list", "--count", from, "--not", head };
        if (await SessionWorktrees.RefSha(dir, PullRef(number), git, ct).ConfigureAwait(false) is not null) args.Add(PullRef(number));
        args.Add("--remotes");
        var answer = await Ask(git, dir, ct, args.ToArray()).ConfigureAwait(false);
        return int.TryParse(answer, out var n) ? n : throw new GitException($"git rev-list failed: unexpected answer {answer}");
    }

    private static async Task KeepCommits(GitRunner git, string dir, string from, string sha, string head, int number, CancellationToken ct)
    {
        if (await Own(git, dir, from, head, number, ct).ConfigureAwait(false) == 0) return;
        var saved = $"{Branch(number)}-saved-{sha[..Math.Min(7, sha.Length)]}";
        if (await WorktreeRemoval.Save(dir, saved, sha, git, ct).ConfigureAwait(false) is { } problem) throw new GitException($"git branch failed: {problem}");
    }

    public static async Task<PRWorktree> Prepare(string clone, RepoRef repo, int number, CancellationToken ct = default, GitRunner? runner = null, string? expectedHead = null)
    {
        try
        {
            return await PrepareLocked(clone, repo, number, expectedHead, (runner ?? GitRunner.Shared).WithoutHooks(), ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new GitException(e.Message);
        }
    }

    private static async Task<PRWorktree> PrepareLocked(string clone, RepoRef repo, int number, string? expectedHead, GitRunner git, CancellationToken ct)
    {
        var common = await SessionWorktrees.CommonDir(clone, git, ct).ConfigureAwait(false);
        using var gate = await SessionWorktrees.Lock(common, ct).ConfigureAwait(false);
        var list = await WorktreeList.Load(clone, git, ct).ConfigureAwait(false);
        var root = await MainRoot(clone, list, git, ct).ConfigureAwait(false);
        var path = NewPath(root, number);
        var legacy = LegacyPath(root, number);
        var roots = new[] { root, path, legacy };
        await GitFilters.Check(clone, roots, git, ct).ConfigureAwait(false);
        var remotes = await Ask(git, clone, ct, "remote", "-v").ConfigureAwait(false);
        var matched = Remote(repo, remotes);
        var remote = matched ?? "origin";
        var canPush = matched is not null && PushesTo(repo, remote, remotes);
        await Ask(git, clone, ct, "fetch", "--quiet", remote, $"+refs/pull/{number}/head:{FetchRef(number)}").ConfigureAwait(false);
        var head = await Ask(git, clone, ct, "rev-parse", "--verify", FetchRef(number) + "^{commit}").ConfigureAwait(false);
        if (matched is null && !string.Equals(head, expectedHead, StringComparison.OrdinalIgnoreCase))
            throw new GitException($"No remote of this clone points to {repo.Full}, and origin does not have the current commit of pull request #{number}. Add a remote for {repo.Full} or choose another clone.");
        var branch = Branch(number);
        if (IsLink(path)) throw new GitException($"{path} is a link. Remove it first.");
        foreach (var place in new[] { path, legacy })
        {
            if (WorktreeList.Find(list, place) is not { } entry) continue;
            if (IsLink(place)) throw new GitException($"{place} is a link. Remove it first.");
            if (WorktreePaths.Exists(place))
            {
                await GitFilters.Check(place, roots, git, ct).ConfigureAwait(false);
                return await Reuse(place, branch, remote, head, number, git, ct).ConfigureAwait(false) with { CanPush = canPush };
            }
            if (entry is { Detached: true, Head: { } sha }) await KeepCommits(git, clone, sha, sha, head, number, ct).ConfigureAwait(false);
            await Ask(git, clone, ct, "worktree", "remove", entry.Path).ConfigureAwait(false);
        }
        if (WorktreePaths.Exists(path)) throw new GitException($"{path} already exists and is not a worktree of this repository.");
        if (await SessionWorktrees.RefSha(clone, "refs/heads/" + branch, git, ct).ConfigureAwait(false) is { } tip)
            await KeepCommits(git, clone, "refs/heads/" + branch, tip, head, number, ct).ConfigureAwait(false);
        SessionWorktrees.Exclude(common);
        var add = await git.Run(clone, new[] { "worktree", "add", "--quiet", "-B", branch, path, head }, null, ct).ConfigureAwait(false);
        var warning = await SessionWorktrees.AddedDespite(add, clone, path, branch, head, git).ConfigureAwait(false) ? add.Reason : null;
        if (!add.Ok && warning is null) throw new GitException($"git worktree failed: {add.Reason}");
        await Ask(git, clone, ct, "update-ref", PullRef(number), head).ConfigureAwait(false);
        return new PRWorktree(path, branch, remote, head, false, false, Warning: warning, CanPush: canPush);
    }

    private static bool IsLink(string path) => WorktreePaths.Exists(path) && WorktreePaths.IsLink(path);

    private static async Task<bool> IsOn(string path, string branch, string head, GitRunner git, CancellationToken ct)
    {
        var symbolic = await git.Run(path, new[] { "symbolic-ref", "-q", "HEAD" }, null, ct).ConfigureAwait(false);
        if (symbolic is not ({ Ok: true } or { Outcome: GitOutcome.Exit, Code: 1 })) throw new GitException($"git symbolic-ref failed: {symbolic.Reason}");
        return symbolic.Out.Trim() == "refs/heads/" + branch && await Ask(git, path, ct, "rev-parse", "HEAD").ConfigureAwait(false) == head;
    }

    private static async Task<PRWorktree> Reuse(string path, string branch, string remote, string head, int number, GitRunner git, CancellationToken ct)
    {
        if (!await IsIntact(path, git, ct).ConfigureAwait(false)) throw new GitException($"{path} already exists and is not a worktree of this repository.");
        var dirty = true;
        var own = 0;
        try
        {
            own = await Own(git, path, "HEAD", head, number, ct).ConfigureAwait(false);
            var kept = own;
            if (await SessionWorktrees.RefSha(path, "refs/heads/" + branch, git, ct).ConfigureAwait(false) is not null)
                kept = Math.Max(kept, await Own(git, path, "refs/heads/" + branch, head, number, ct).ConfigureAwait(false));
            var status = await WorktreeSafety.Ask(git, path, "for changed files", ct, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none").ConfigureAwait(false);
            dirty = status.Trim().Length > 0
                || (await WorktreeSafety.Hidden(path, git, ct).ConfigureAwait(false)).Count > 0
                || await WorktreeSafety.Operation(path, git, ct).ConfigureAwait(false) is not null;
            own = kept;
        }
        catch (Exception e) when (e is GitException or WorktreeCheckException or FormatException)
        {
            dirty = true;
        }
        if (!dirty && own == 0 && !await IsOn(path, branch, head, git, ct).ConfigureAwait(false)) await Ask(git, path, ct, "checkout", "--quiet", "--no-overwrite-ignore", "-B", branch, head).ConfigureAwait(false);
        var current = await Ask(git, path, ct, "rev-parse", "HEAD").ConfigureAwait(false);
        if (current == head) await Ask(git, path, ct, "update-ref", PullRef(number), head).ConfigureAwait(false);
        return new PRWorktree(path, branch, remote, current, true, dirty, own);
    }

    public static async Task<(string Path, bool Exists)> Target(string clone, int number, GitRunner? runner = null, CancellationToken ct = default)
    {
        var git = runner ?? GitRunner.Shared;
        try
        {
            var list = await WorktreeList.Load(clone, git, ct).ConfigureAwait(false);
            var root = await MainRoot(clone, list, git, ct).ConfigureAwait(false);
            foreach (var place in new[] { NewPath(root, number), LegacyPath(root, number) })
                if (Directory.Exists(place) && !IsLink(place) && WorktreeList.Find(list, place) is not null) return (place, true);
            return (NewPath(root, number), false);
        }
        catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException)
        {
            return (NewPath(clone, number), false);
        }
    }

    public static async Task<string?> Existing(string clone, int number, CancellationToken ct = default) =>
        await Target(clone, number, null, ct).ConfigureAwait(false) is { Exists: true } found ? found.Path : null;

    public static async Task Remove(string clone, int number, CancellationToken ct = default)
    {
        if (await Existing(clone, number, ct).ConfigureAwait(false) is not { } path) throw new GitException("The worktree was not found.");
        try
        {
            var use = new WorktreeUse();
            var report = await WorktreeSafety.Inspect(path, use, null, ct).ConfigureAwait(false);
            if (report.HasChanges) throw new GitException("The worktree has uncommitted changes. Commit or discard them first.");
            var result = await WorktreeRemoval.Remove(report, false, use, ct: ct).ConfigureAwait(false);
            if (!result.Removed) throw new GitException($"The worktree was not removed: {result.Outcome} {result.Detail}".TrimEnd());
        }
        catch (WorktreeCheckException e)
        {
            throw new GitException(e.Message);
        }
    }

    public static string Adapt(string prompt, PRWorktree worktree, PullRequestDetail pr, RepoRef repo)
    {
        var shortHead = worktree.HeadOid.Length > 12 ? worktree.HeadOid[..12] : worktree.HeadOid;
        var note = $"You are working in an isolated git worktree at {worktree.Path} on local branch {worktree.Branch}, checked out at the pull request head {shortHead}. Do not run `gh pr checkout` and do not switch branches; my main checkout is not affected.";
        if (worktree.Dirty) note += " The worktree already has uncommitted changes from an earlier session; keep them unless they conflict with this task.";
        if (worktree.LocalCommits > 0) note += $" The worktree has {worktree.LocalCommits} local {(worktree.LocalCommits == 1 ? "commit that is" : "commits that are")} not on the pull request; do not reset or drop {(worktree.LocalCommits == 1 ? "it" : "them")}.";
        var output = prompt;
        var checkout = new[] { FixPrompt.CheckoutStep(pr.Number), FixPromptExtractor.CheckoutNote(pr.Number) };
        if (checkout.FirstOrDefault(c => output.Contains(c)) is { } hit)
            output = output.Replace(hit, hit.StartsWith("Before starting") ? "Before starting: " + note : note);
        else
            output = note + "\n\n" + output;
        var push = PushRule.AskFirst(pr, repo) ?? (!worktree.CanPush ? $"ask me before pushing: no remote of this clone pushes to {repo.Full}" : PushRule.IsPlain(pr.HeadRefName)
            ? $"`git push {worktree.Remote} HEAD:{pr.HeadRefName}`"
            : "ask me before pushing: the branch name has unusual characters, so do not put it in a command");
        return output.Replace("(`git push`)", $"({push})");
    }
}
