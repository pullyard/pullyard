using PullYard.Core.Api;
using PullYard.Core.Git;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class PRWorktreeSafetyTests : WorktreeSandbox
{
    private readonly RepoRef repo = new("o", "r");
    private const string Branch = "pullyard/pr-7";

    private Task<PRWorktree> Prepare(GitRunner? git = null) => PRWorktrees.Prepare(Clone, repo, 7, runner: git);

    private async Task<string> MovePullRequest(bool force = false)
    {
        await Git(Origin, "checkout", "--quiet", "feature");
        if (force) await Git(Origin, "reset", "--quiet", "--hard", "main");
        await Commit(Origin, force ? "f.txt" : "c.txt", "c", "more");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        await Git(Origin, "checkout", "--quiet", "main");
        return await Git(Origin, "rev-parse", "feature");
    }

    [Fact]
    public async Task UnpushedCommitSurvivesReopening()
    {
        await Setup();
        var wt = await Prepare();
        await Commit(wt.Path, "mine.txt", "mine", "mine");
        var mine = await Git(wt.Path, "rev-parse", "HEAD");
        await MovePullRequest();
        var again = await Prepare();
        Assert.Equal((mine, 1, false), (again.HeadOid, again.LocalCommits, again.Dirty));
        Assert.Equal(mine, await Git(Clone, "rev-parse", Branch));
        await Git(wt.Path, "push", "--quiet", "origin", "HEAD:refs/heads/kept");
        Assert.Equal(await Git(Origin, "rev-parse", "feature"), (await Prepare()).HeadOid);
    }

    [Fact]
    public async Task CommitOnThePullBranchSurvivesWhileAnotherBranchIsCheckedOut()
    {
        await Setup();
        var wt = await Prepare();
        var head = wt.HeadOid;
        await Commit(wt.Path, "mine.txt", "mine", "mine");
        var mine = await Git(wt.Path, "rev-parse", "HEAD");
        await Git(wt.Path, "checkout", "--quiet", "-b", "side", head);
        await MovePullRequest();
        Assert.Equal(1, (await Prepare()).LocalCommits);
        Assert.Equal(mine, await Git(Clone, "rev-parse", Branch));
        Assert.Equal("side", await Git(wt.Path, "branch", "--show-current"));
    }

    [Fact]
    public async Task ForcePushedPullRequestMovesACleanWorktree()
    {
        await Setup();
        await Prepare();
        var head = await MovePullRequest(force: true);
        var again = await Prepare();
        Assert.Equal((head, 0, true), (again.HeadOid, again.LocalCommits, again.Reused));
        Assert.Equal(head, await Git(Clone, "rev-parse", PRWorktrees.PullRef(7)));
    }

    [Fact]
    public async Task FailedCheckLeavesTheWorktreeAsItIs()
    {
        await Setup();
        var wt = await Prepare();
        await MovePullRequest();
        foreach (var command in new[] { "rev-list", "status", "ls-files" })
            foreach (var failure in new[] { GitResult.TimedOut, GitResult.Exited(1, "x"), GitResult.NotStarted("x") })
            {
                var git = new GitRunner { Hook = (_, a) => a[0] == command ? failure : null };
                Assert.Equal(wt.HeadOid, (await Prepare(git)).HeadOid);
            }
        Assert.Equal(wt.HeadOid, await Git(wt.Path, "rev-parse", "HEAD"));
    }

    [Fact]
    public async Task HiddenEditsAndIgnoredFilesAreNotOverwritten()
    {
        await Setup();
        var wt = await Prepare();
        await Git(wt.Path, "update-index", "--assume-unchanged", "b.txt");
        File.WriteAllText(Path.Combine(wt.Path, "b.txt"), "hidden");
        Assert.True((await Prepare()).Dirty);
        Assert.Equal("hidden", File.ReadAllText(Path.Combine(wt.Path, "b.txt")));
        await Git(wt.Path, "update-index", "--no-assume-unchanged", "b.txt");
        await Git(wt.Path, "checkout", "--quiet", "--", "b.txt");
        File.WriteAllText(Path.Combine(wt.Path, ".env"), "SECRET=1");
        await Git(Origin, "checkout", "--quiet", "feature");
        await Commit(Origin, ".env", "theirs", "env");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        await Assert.ThrowsAsync<GitException>(() => Prepare());
        Assert.Equal("SECRET=1", File.ReadAllText(Path.Combine(wt.Path, ".env")));
    }

    [Fact]
    public async Task LeftoverBranchWithACommitIsSavedFirst()
    {
        await Setup();
        await Git(Clone, "checkout", "--quiet", "-b", Branch);
        await Commit(Clone, "mine.txt", "mine", "mine");
        var mine = await Git(Clone, "rev-parse", "HEAD");
        await Git(Clone, "checkout", "--quiet", "main");
        var wt = await Prepare();
        Assert.Equal(await Git(Origin, "rev-parse", "feature"), wt.HeadOid);
        Assert.Equal(mine, await Git(Clone, "rev-parse", $"{Branch}-saved-{mine[..7]}"));
    }

    [Fact]
    public async Task MissingFolderClearsOnlyItsOwnEntry()
    {
        await Setup();
        var wt = await Prepare();
        var other = await SessionWorktrees.Create(Clone, "other");
        await Git(wt.Path, "checkout", "--quiet", "--detach");
        await Commit(wt.Path, "loose.txt", "x", "loose");
        var loose = await Git(wt.Path, "rev-parse", "HEAD");
        Directory.Delete(wt.Path, true);
        Directory.Move(other.Path, other.Path + "-away");
        var again = await Prepare();
        Assert.False(again.Reused);
        Assert.Equal(loose, await Git(Clone, "rev-parse", $"{Branch}-saved-{loose[..7]}"));
        Directory.Move(other.Path + "-away", other.Path);
        Assert.Equal(other.Branch, await Git(other.Path, "branch", "--show-current"));
        Assert.Equal("", await Git(other.Path, "status", "--porcelain"));
    }

    [Fact]
    public async Task LegacyFolderIsReusedAndCanBeRemoved()
    {
        await Setup();
        var legacy = PRWorktrees.LegacyPath(Clone, 7);
        await Git(Clone, "fetch", "--quiet", "origin", "pull/7/head");
        await Git(Clone, "worktree", "add", "--quiet", "-B", Branch, legacy, "FETCH_HEAD");
        Assert.Equal(legacy, await PRWorktrees.Existing(Clone, 7));
        var wt = await Prepare();
        Assert.Equal((legacy, true), (wt.Path, wt.Reused));
        Assert.False(Directory.Exists(PRWorktrees.NewPath(Clone, 7)));
        var use = new WorktreeUse();
        var report = await WorktreeSafety.Inspect(legacy, use);
        Assert.Equal((null, 7, 0), (report.Block, report.PullRequest, report.OwnCommits));
        Assert.True((await WorktreeRemoval.Remove(report, false, use)).BranchDeleted);
        Assert.Null(await SessionWorktrees.RefSha(Clone, PRWorktrees.PullRef(7), GitRunner.Shared));
    }

    [Fact]
    public async Task RemovingKeepsUnpushedPullRequestCommits()
    {
        await Setup();
        var wt = await Prepare();
        await Commit(wt.Path, "mine.txt", "mine", "mine");
        var mine = await Git(wt.Path, "rev-parse", "HEAD");
        await PRWorktrees.Remove(Clone, 7);
        Assert.False(Directory.Exists(wt.Path));
        Assert.Equal(mine, await Git(Clone, "rev-parse", Branch));
        Assert.Equal(mine, await Git(Clone, "rev-parse", $"{(await Reopened(mine))}"));
    }

    private async Task<string> Reopened(string mine)
    {
        await Prepare();
        return $"{Branch}-saved-{mine[..7]}";
    }

    [Fact]
    public async Task ForeignAndBrokenFoldersStopTheStart()
    {
        await Setup();
        var path = PRWorktrees.NewPath(Clone, 7);
        Directory.CreateDirectory(path);
        File.WriteAllText(Path.Combine(path, "x"), "x");
        var error = await Assert.ThrowsAsync<GitException>(() => Prepare());
        Assert.Equal($"{path} already exists and is not a worktree of this repository.", error.Message);
        Directory.Delete(path, true);
        await Prepare();
        File.Delete(Path.Combine(path, ".git"));
        await MovePullRequest();
        await Assert.ThrowsAsync<GitException>(() => Prepare());
        Assert.Equal("main", await Git(Clone, "branch", "--show-current"));
    }

    [Fact]
    public async Task TwoPullRequestsAtOnceDoNotMix()
    {
        await Setup();
        await Git(Origin, "checkout", "--quiet", "-b", "second", "main");
        await Commit(Origin, "second.txt", "2", "second");
        await Git(Origin, "update-ref", "refs/pull/8/head", "second");
        await Git(Origin, "checkout", "--quiet", "main");
        var both = await Task.WhenAll(Prepare(), PRWorktrees.Prepare(Clone, repo, 8));
        Assert.Equal(await Git(Origin, "rev-parse", "feature"), both[0].HeadOid);
        Assert.Equal(await Git(Origin, "rev-parse", "second"), both[1].HeadOid);
    }
}
