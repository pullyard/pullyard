using PullYard.Core.Git;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class WorktreeRemovalTests : WorktreeSandbox
{
    private static readonly WorktreeUse Free = new();

    private async Task<SessionWorktree> Make(string title = "Fix login")
    {
        await Setup();
        return await SessionWorktrees.Create(Clone, title);
    }

    private static Task<WorktreeReport> Look(SessionWorktree wt, GitRunner? git = null) => WorktreeSafety.Inspect(wt.Path, Free, git);

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CleanWorktreeGoesWithItsBranch(bool probe)
    {
        var wt = await Make();
        var report = await Look(wt);
        Assert.Null(report.Block);
        Assert.False(report.HasChanges);
        Assert.Equal(0, report.OwnCommits);
        Assert.True(report.DeletesBranch);
        var result = await WorktreeRemoval.Remove(report, false, Free, probe: probe);
        Assert.True(result.Removed, result.Detail);
        Assert.True(result.BranchDeleted);
        Assert.False(Directory.Exists(wt.Path));
        Assert.False(await HasBranch(Clone, wt.Branch));
        Assert.Equal("", await Git(Clone, "status", "--porcelain"));
    }

    [Fact]
    public async Task OwnCommitKeepsTheBranch()
    {
        var wt = await Make();
        await Commit(wt.Path, "n.txt", "n", "mine");
        var report = await Look(wt);
        Assert.Equal(1, report.OwnCommits);
        Assert.False(report.DeletesBranch);
        Assert.True((await WorktreeRemoval.Remove(report, false, Free)).Removed);
        Assert.Equal(report.Head, await Git(Clone, "rev-parse", wt.Branch));
    }

    [Fact]
    public async Task CommitHeldElsewhereLetsTheBranchGo()
    {
        var wt = await Make();
        await Commit(wt.Path, "n.txt", "n", "mine");
        await Git(Clone, "branch", "keeper", wt.Branch);
        var report = await Look(wt);
        Assert.Equal(0, report.OwnCommits);
        Assert.True((await WorktreeRemoval.Remove(report, false, Free)).BranchDeleted);
        Assert.Equal(report.Head, await Git(Clone, "rev-parse", "keeper"));
    }

    [Fact]
    public async Task PushedCommitLetsTheBranchGoButOwnNamesStay()
    {
        var wt = await Make();
        await Commit(wt.Path, "n.txt", "n", "mine");
        await Git(wt.Path, "push", "--quiet", "origin", "HEAD:refs/heads/pushed");
        Assert.Equal(0, (await Look(wt)).OwnCommits);
        await Git(wt.Path, "checkout", "--quiet", "-b", "my-own-name");
        var report = await Look(wt);
        Assert.False(report.BranchIsOurs);
        var result = await WorktreeRemoval.Remove(report, false, Free);
        Assert.True(result.Removed);
        Assert.False(result.BranchDeleted);
        Assert.True(await HasBranch(Clone, "my-own-name"));
    }

    [Theory]
    [InlineData("new file")]
    [InlineData("edit")]
    [InlineData("staged")]
    [InlineData("deleted")]
    [InlineData("assume unchanged")]
    [InlineData("skip worktree")]
    public async Task ChangesNeedTheSecondButton(string kind)
    {
        var wt = await Make();
        var file = Path.Combine(wt.Path, "a.txt");
        switch (kind)
        {
            case "new file": File.WriteAllText(Path.Combine(wt.Path, "n.txt"), "n"); break;
            case "edit": File.WriteAllText(file, "changed"); break;
            case "staged":
                File.WriteAllText(file, "changed");
                await Git(wt.Path, "add", "a.txt");
                break;
            case "deleted": File.Delete(file); break;
            default:
                await Git(wt.Path, "update-index", kind == "skip worktree" ? "--skip-worktree" : "--assume-unchanged", "a.txt");
                File.WriteAllText(file, "hidden");
                break;
        }
        var report = await Look(wt);
        Assert.Equal(kind == "new file" ? "n.txt" : "a.txt", Assert.Single(report.Changed));
        Assert.True(report.FingerprintComplete);
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(report, false, Free)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
        Assert.True((await WorktreeRemoval.Remove(report, true, Free)).Removed);
        Assert.False(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task IgnoredFilesAreNamedAndBuildFoldersSummarised()
    {
        var wt = await Make();
        File.WriteAllText(Path.Combine(wt.Path, ".env"), "SECRET=1");
        Directory.CreateDirectory(Path.Combine(wt.Path, "node_modules", "x"));
        File.WriteAllText(Path.Combine(wt.Path, "node_modules", "x", "i.js"), "1");
        Directory.CreateDirectory(Path.Combine(wt.Path, "data"));
        File.WriteAllText(Path.Combine(wt.Path, "data", "db"), "1");
        var report = await Look(wt);
        Assert.False(report.HasChanges);
        Assert.Equal(new[] { ".env", "data/" }, report.Ignored.Order(StringComparer.Ordinal));
        Assert.True(report.BuildFiles);
        File.WriteAllText(Path.Combine(wt.Path, "data", "db"), "longer now");
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(report, false, Free)).Outcome);
        Assert.True((await WorktreeRemoval.Remove(await Look(wt), false, Free)).Removed);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task FileMadeAfterTheCheckIsKept(bool changed)
    {
        var wt = await Make();
        if (changed) File.WriteAllText(Path.Combine(wt.Path, "old.txt"), "o");
        var report = await Look(wt);
        File.WriteAllText(Path.Combine(wt.Path, "late.txt"), "late");
        var result = await WorktreeRemoval.Remove(report, changed, Free);
        Assert.Equal(RemovalOutcome.Changed, result.Outcome);
        Assert.Contains("late.txt", result.Report!.Changed);
        Assert.Equal("late", File.ReadAllText(Path.Combine(wt.Path, "late.txt")));
    }

    [Fact]
    public async Task GitRefusesAFileMadeInTheLastMoment()
    {
        var wt = await Make();
        await Git(Clone, "config", "status.showUntrackedFiles", "no");
        var report = await Look(wt);
        var late = Path.Combine(wt.Path, "late.txt");
        var git = new GitRunner { Hook = (_, a) => { if (a.Contains("remove")) File.WriteAllText(late, "late"); return null; } };
        var result = await WorktreeRemoval.Remove(report, false, Free, git);
        Assert.Equal(RemovalOutcome.GitFailed, result.Outcome);
        Assert.Equal("late", File.ReadAllText(late));
        Assert.True(await HasBranch(Clone, wt.Branch));
    }

    [Fact]
    public async Task StashIsNamedAndKeptWithTheBranch()
    {
        var wt = await Make();
        File.WriteAllText(Path.Combine(wt.Path, "a.txt"), "stashed");
        await Git(wt.Path, "stash", "push", "--quiet");
        var report = await Look(wt);
        Assert.Equal(1, report.Stashes);
        Assert.False(report.DeletesBranch);
        var result = await WorktreeRemoval.Remove(report, false, Free);
        Assert.True(result.Removed);
        Assert.True(await HasBranch(Clone, wt.Branch));
        Assert.Single((await Git(Clone, "stash", "list")).Split('\n'));
    }

    [Fact]
    public void StashSubjects()
    {
        const string list = "stash@{0}\tWIP on claude/x-1: abc base\nstash@{1}\tOn claude/x-1: note\nstash@{2}\tWIP on x-1: old git\nstash@{3}\tOn claude/x-12: other\nstash@{4}\tWIP on (no branch): z";
        Assert.Equal(3, WorktreeSafety.StashesOn("claude/x-1", list));
        Assert.Equal(1, WorktreeSafety.StashesOn("claude/x-12", list));
        Assert.Equal(0, WorktreeSafety.StashesOn("main", list));
    }

    [Fact]
    public async Task DetachedCommitGetsABranch()
    {
        var wt = await Make();
        await Git(wt.Path, "checkout", "--quiet", "--detach");
        await Commit(wt.Path, "n.txt", "n", "loose");
        var report = await Look(wt);
        Assert.Null(report.Branch);
        Assert.Equal(1, report.OwnCommits);
        Assert.Equal($"pullyard/saved-{wt.Name}-{report.Head[..7]}", report.SavedBranch);
        var failing = new GitRunner { Hook = (_, a) => a[0] == "branch" ? GitResult.TimedOut : null };
        Assert.Equal(RemovalOutcome.SaveFailed, (await WorktreeRemoval.Remove(report, false, Free, failing)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
        var result = await WorktreeRemoval.Remove(report, false, Free);
        Assert.True(result.Removed);
        Assert.Equal(report.Head, await Git(Clone, "rev-parse", report.SavedBranch!));
        Assert.True(await HasBranch(Clone, wt.Branch));
    }

    [Fact]
    public async Task UnfinishedRebaseCountsAsChanged()
    {
        var wt = await Make();
        await Commit(wt.Path, "a.txt", "mine", "mine");
        await Git(wt.Path, "checkout", "--quiet", "-b", "other", "HEAD~1");
        await Commit(wt.Path, "a.txt", "theirs", "theirs");
        await Assert.ThrowsAsync<InvalidOperationException>(() => Git(wt.Path, "rebase", wt.Branch));
        var report = await Look(wt);
        Assert.Equal("rebase", report.Operation);
        Assert.True(report.HasChanges);
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(report, false, Free)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task LockedOpenAndSubmoduleWorktreesAreBlocked()
    {
        var wt = await Make();
        await Git(Clone, "worktree", "lock", "--reason", "on a disk", wt.Path);
        var locked = await Look(wt);
        Assert.Equal((WorktreeBlock.Locked, "on a disk"), (locked.Block, locked.BlockDetail));
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(locked, true, Free)).Outcome);
        await Git(Clone, "worktree", "unlock", wt.Path);
        var clean = await Look(wt);
        var open = new WorktreeUse { SessionOpen = p => Task.FromResult(WorktreePaths.Same(p, wt.Path)) };
        Assert.Equal(WorktreeBlock.OpenSession, (await WorktreeSafety.Inspect(wt.Path, open)).Block);
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(clean, false, open)).Outcome);
        await Git(wt.Path, "submodule", "--quiet", "add", Origin, "mod");
        await Git(wt.Path, "commit", "--quiet", "-m", "mod");
        Assert.Equal(WorktreeBlock.Submodules, (await Look(wt)).Block);
        Assert.True(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task OnlyOurFoldersCanBeRemoved()
    {
        var wt = await Make();
        Assert.Equal(WorktreeBlock.NotRemovable, (await WorktreeSafety.Inspect(Clone, Free)).Block);
        var hand = Path.Combine(Root, "work", "hand");
        await Git(Clone, "worktree", "add", "--quiet", "-b", "hand", hand);
        Assert.Equal(WorktreeBlock.NotRemovable, (await WorktreeSafety.Inspect(hand, Free)).Block);
        Assert.Equal(WorktreeBlock.NotRemovable, (await WorktreeSafety.Inspect(wt.Path, new WorktreeUse { IsProject = _ => true })).Block);
        Assert.Equal(wt.Name, Assert.Single(await WorktreeSafety.Removable(Clone, Free)).Name);
        var plain = Path.Combine(Clone, ".claude", "worktrees", "plain");
        Directory.CreateDirectory(plain);
        Assert.Equal(WorktreeBlock.NotRemovable, (await WorktreeSafety.Inspect(plain, Free)).Block);
        if (OperatingSystem.IsWindows()) return;
        var link = Path.Combine(Clone, ".claude", "worktrees", "link");
        Directory.CreateSymbolicLink(link, wt.Path);
        Assert.Equal(WorktreeBlock.NotRemovable, (await WorktreeSafety.Inspect(link, Free)).Block);
    }

    [Fact]
    public async Task BrokenAndMissingWorktreesAreLeftAlone()
    {
        var wt = await Make();
        var seen = await Look(wt);
        var pointer = Path.Combine(wt.Path, ".git");
        var text = File.ReadAllText(pointer);
        File.Delete(pointer);
        Assert.Equal(WorktreeBlock.NotRemovable, (await Look(wt)).Block);
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        File.WriteAllText(pointer, "gitdir: " + Path.Combine(Root, "nowhere"));
        await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt));
        Assert.Equal(RemovalOutcome.CheckFailed, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        Assert.True(File.Exists(Path.Combine(wt.Path, "a.txt")));
        File.WriteAllText(pointer, text);
        Directory.Move(wt.Path, wt.Path + "-moved");
        await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt));
        Assert.True(await HasBranch(Clone, wt.Branch));
        Assert.Empty(await WorktreeSafety.Removable(Clone, Free));
    }

    [Fact]
    public async Task EveryFailedCheckDeletesNothing()
    {
        var wt = await Make();
        var seen = await Look(wt);
        var calls = new List<string>();
        var recorder = new GitRunner { Hook = (_, a) => { calls.Add(string.Join(' ', a)); return null; } };
        await Look(wt, recorder);
        Assert.True(calls.Count >= 15, string.Join('\n', calls));
        var failures = new[] { GitResult.Exited(128, "fatal: broken"), GitResult.TimedOut, GitResult.NotStarted("no git") };
        var turn = 0;
        foreach (var call in calls.Distinct())
        {
            var failure = failures[turn++ % failures.Length];
            var failing = new GitRunner { Hook = (_, a) => string.Join(' ', a) == call ? failure : null };
            await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt, failing));
            var result = await WorktreeRemoval.Remove(seen, true, Free, failing);
            Assert.True(result.Outcome == RemovalOutcome.CheckFailed, call);
            Assert.True(File.Exists(Path.Combine(wt.Path, "a.txt")), call);
            Assert.True(await HasBranch(Clone, wt.Branch), call);
        }
    }

    [Fact]
    public async Task UnclearAnswersDeleteNothing()
    {
        var wt = await Make();
        var seen = await Look(wt);
        foreach (var (command, answer) in new[]
                 {
                     ("rev-list", GitResult.Success("many\n")), ("rev-list", GitResult.Success("")), ("symbolic-ref", GitResult.Success("refs/tags/x\n")),
                     ("status", GitResult.Success("garbage\0")), ("status", GitResult.Success("", "warning: could not open directory 'x/': Permission denied\n")), ("ls-files", GitResult.Success("Habc\0"))
                 })
        {
            var git = new GitRunner { Hook = (_, a) => a[0] == command ? answer : null };
            await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt, git));
            Assert.Equal(RemovalOutcome.CheckFailed, (await WorktreeRemoval.Remove(seen, true, Free, git)).Outcome);
        }
        Assert.True(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task BranchThatMovedOrIsUsedElsewhereStays()
    {
        var wt = await Make();
        var report = await Look(wt);
        var tree = await Git(Clone, "rev-parse", "HEAD^{tree}");
        var newer = await Git(Clone, "commit-tree", tree, "-p", "HEAD", "-m", "newer");
        var git = new GitRunner();
        git.Hook = (dir, a) =>
        {
            if (a[0] == "update-ref" && a[1] == "-d") GitRunner.Shared.Run(dir, "update-ref", a[2], newer).Wait();
            return null;
        };
        var result = await WorktreeRemoval.Remove(report, false, Free, git);
        Assert.True(result.Removed);
        Assert.False(result.BranchDeleted);
        Assert.Equal(newer, await Git(Clone, "rev-parse", wt.Branch));

        var second = await SessionWorktrees.Create(Clone, "two");
        var shared = await Look(second);
        await Git(Clone, "checkout", "--quiet", "--ignore-other-worktrees", second.Branch);
        var kept = await WorktreeRemoval.Remove(shared, false, Free);
        Assert.True(kept.Removed);
        Assert.False(kept.BranchDeleted);
        Assert.True(await HasBranch(Clone, second.Branch));
    }

    [Fact]
    public async Task ProbeKeepsFoldersThatAreInUse()
    {
        var wt = await Make();
        var report = await Look(wt);
        var busy = new WorktreeUse { Move = (_, _) => false };
        Assert.Equal(RemovalOutcome.InUse, (await WorktreeRemoval.Remove(report, false, busy, probe: true)).Outcome);
        Assert.True(File.Exists(Path.Combine(wt.Path, "a.txt")));
        var stuck = new WorktreeUse { Move = (from, to) => !from.EndsWith(".removing") && WorktreeRemoval.Move(from, to) };
        var result = await WorktreeRemoval.Remove(report, false, stuck, probe: true);
        Assert.Equal(RemovalOutcome.RenameStuck, result.Outcome);
        Assert.Contains(wt.Path + ".removing", result.Detail);
        Assert.True(File.Exists(Path.Combine(wt.Path + ".removing", "a.txt")));
    }

    [Fact]
    public async Task JunctionsToTheOutsideAreUnlinkedNotFollowed()
    {
        if (OperatingSystem.IsWindows()) return;
        var wt = await Make();
        var outside = Path.Combine(Root, "outside");
        Directory.CreateDirectory(outside);
        File.WriteAllText(Path.Combine(outside, "keep.txt"), "keep");
        Directory.CreateDirectory(Path.Combine(wt.Path, "node_modules"));
        Directory.CreateSymbolicLink(Path.Combine(wt.Path, "node_modules", "out"), outside);
        Directory.CreateSymbolicLink(Path.Combine(wt.Path, "node_modules", "in"), Path.Combine(wt.Path, "sub"));
        Assert.Null(WorktreeRemoval.UnlinkOutside(wt.Path, _ => WorktreeRemoval.SymbolicLink));
        Assert.True(Directory.Exists(Path.Combine(wt.Path, "node_modules", "out")));
        Assert.Null(WorktreeRemoval.UnlinkOutside(wt.Path, _ => WorktreeRemoval.MountPoint));
        Assert.False(Directory.Exists(Path.Combine(wt.Path, "node_modules", "out")));
        Assert.True(Directory.Exists(Path.Combine(wt.Path, "node_modules", "in")));
        Assert.Equal("keep", File.ReadAllText(Path.Combine(outside, "keep.txt")));
    }

    [Fact]
    public async Task TooManyFilesCannotBeDeletedHere()
    {
        var wt = await Make();
        for (var i = 0; i <= WorktreeSafety.FingerprintLimit; i++) File.WriteAllText(Path.Combine(wt.Path, $"f{i}"), "");
        var report = await Look(wt);
        Assert.False(report.FingerprintComplete);
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(report, true, Free)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
    }
}
