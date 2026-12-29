using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class WorktreeReviewTests : WorktreeSandbox
{
    private static readonly WorktreeUse Free = new();
    private readonly RepoRef repo = new("o", "r");

    private async Task<SessionWorktree> Make()
    {
        await Setup();
        return await SessionWorktrees.Create(Clone, "Fix login");
    }

    private static Task<WorktreeReport> Look(string path) => WorktreeSafety.Inspect(path, Free);

    private Task<PRWorktree> Prepare(GitRunner? git = null) => PRWorktrees.Prepare(Clone, repo, 7, runner: git);

    private static void Script(string path, string body)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, "#!/bin/sh\n" + body + "\n");
        if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(path, (UnixFileMode)0b111_101_101);
    }

    private static string Slashes(string path) => path.Replace('\\', '/');

    private static async Task AssertBlockedInside(SessionWorktree wt, WorktreeReport seen, string inner)
    {
        var report = await Look(wt.Path);
        Assert.Equal(WorktreeBlock.NestedRepository, report.Block);
        Assert.True(WorktreePaths.Same(inner, report.BlockDetail), report.BlockDetail);
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        Assert.Equal("only here", File.ReadAllText(Path.Combine(inner, "work.txt")));
    }

    [Fact]
    public async Task RegisteredWorktreeInsideBlocksRemoval()
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var inner = Path.Combine(wt.Path, ".claude", "worktrees", "inner");
        await Git(wt.Path, "worktree", "add", "--quiet", "-b", "inner", inner);
        File.WriteAllText(Path.Combine(inner, "work.txt"), "only here");
        await AssertBlockedInside(wt, seen, inner);
        var pointer = Path.Combine(inner, ".git");
        File.Move(pointer, pointer + "-away");
        await AssertBlockedInside(wt, seen, inner);
    }

    [Theory]
    [InlineData("data/clone")]
    [InlineData("node_modules/pkg/clone")]
    [InlineData("sub")]
    [InlineData("plain")]
    public async Task RepositoryInsideBlocksRemoval(string place)
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var inner = Path.Combine(wt.Path, place);
        Directory.CreateDirectory(inner);
        await Git(inner, "init", "--quiet", "-b", "main");
        await Commit(inner, "work.txt", "only here", "work");
        await AssertBlockedInside(wt, seen, inner);
    }

    [Fact]
    public async Task GitFileInsideABuildFolderBlocksRemoval()
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var inner = Path.Combine(wt.Path, "node_modules", "linked");
        await Git(Origin, "worktree", "add", "--quiet", "-b", "linked", inner);
        File.WriteAllText(Path.Combine(inner, "work.txt"), "only here");
        await AssertBlockedInside(wt, seen, inner);
    }

    [Fact]
    public async Task SessionInAnInnerWorktreeNeverPointsAtTheOuterOne()
    {
        var wt = await Make();
        var inner = Path.Combine(wt.Path, ".claude", "worktrees", "inner");
        await Git(wt.Path, "worktree", "add", "--quiet", "-b", "inner", inner);
        var place = WorktreePaths.Locate(Path.Combine(inner, "sub"));
        Assert.Equal((inner, "inner", Clone), (place!.Path, place.Name, place.Root));
        Assert.Equal(Clone, ClaudeSessionParser.ProjectRoot(inner));
        Assert.Equal(WorktreeBlock.NotRemovable, (await Look(place.Path)).Block);
        Assert.Equal(@"C:\r\.claude\worktrees\a\.claude\worktrees\b", WorktreePaths.Locate(@"C:\r\.claude\worktrees\a\.claude\worktrees\b\src")!.Path);
        var sibling = Path.Combine(wt.Path + "-worktrees", "pr-3");
        Assert.Equal(sibling, WorktreePaths.Locate(Path.Combine(wt.Path + "-worktrees", "pr-3", "src"))!.Path);
        Assert.True(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task UnfinishedScanIsAFailedCheck()
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var deep = Path.Combine(wt.Path, "node_modules", "pkg");
        Directory.CreateDirectory(deep);
        for (var i = 0; i < 30; i++) File.WriteAllText(Path.Combine(deep, $"f{i}"), "");
        var small = new WorktreeUse { ScanLimit = 20 };
        await Assert.ThrowsAsync<WorktreeCheckException>(() => WorktreeSafety.Inspect(wt.Path, small));
        Assert.Equal(RemovalOutcome.CheckFailed, (await WorktreeRemoval.Remove(seen, true, small)).Outcome);
        Assert.Null((await Look(wt.Path)).Block);
        if (OperatingSystem.IsWindows() || Environment.UserName == "root") return;
        var mode = File.GetUnixFileMode(deep);
        File.SetUnixFileMode(deep, UnixFileMode.None);
        try
        {
            await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt.Path));
            Assert.Equal(RemovalOutcome.CheckFailed, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        }
        finally
        {
            File.SetUnixFileMode(deep, mode);
        }
        Assert.True(File.Exists(Path.Combine(deep, "f0")));
    }

    private static PullRequestDetail Pull(string branch, string? source) => new()
    {
        Number = 7, Title = "T", Url = "u", HeadRefName = branch, BaseRefName = "main", HeadRefOid = "abc",
        HeadRepository = source is null ? null : new RepoName { NameWithOwner = source }
    };

    private IEnumerable<string> Prompts(PullRequestDetail pr)
    {
        var options = new FixOptions { Push = true };
        var wt = new PRWorktree("/r/.claude/worktrees/pr-7", "pullyard/pr-7", "origin", "abc", false, false);
        var plain = new[]
        {
            FixPrompt.Build(pr, repo, Array.Empty<ReviewThread>(), Array.Empty<GeneralFeedback>(), options),
            FixPromptExtractor.Wrap(new FoundFixPrompt("Do it", "a", null, null), pr, repo, options),
            CiFixPrompt.Build(pr, repo, Array.Empty<CiFailure>(), options)
        };
        return plain.Concat(plain.Select(p => PRWorktrees.Adapt(p, wt, pr, repo)));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("someone/r")]
    public void ForkOrMissingSourceAsksBeforePushing(string? source)
    {
        foreach (var prompt in Prompts(Pull("feature", source)))
        {
            Assert.Contains("ask me before pushing", prompt);
            Assert.DoesNotContain("git push", prompt);
        }
    }

    [Theory]
    [InlineData("feature/a_1.2-b", true)]
    [InlineData("-f", false)]
    [InlineData("--delete", false)]
    [InlineData("x`id`", false)]
    [InlineData("x$(id)", false)]
    [InlineData("x;id", false)]
    [InlineData("+main", false)]
    [InlineData("a:b", false)]
    [InlineData("x\n", false)]
    [InlineData("ветка", false)]
    [InlineData("", false)]
    public void OnlyPlainBranchNamesReachACommand(string branch, bool plain)
    {
        Assert.Equal(plain, PushRule.IsPlain(branch));
        var adapted = Prompts(Pull(branch, "O/R")).Skip(3).ToList();
        Assert.All(adapted, p => Assert.Equal(plain, p.Contains($"`git push origin HEAD:{branch}`")));
        Assert.All(adapted, p => Assert.Equal(!plain, p.Contains("ask me before pushing")));
        if (!plain) Assert.All(adapted, p => Assert.DoesNotContain("git push", p));
        var fix = FixPrompt.Build(Pull(branch, "o/r"), repo, Array.Empty<ReviewThread>(), Array.Empty<GeneralFeedback>(), new FixOptions());
        Assert.Equal(plain, fix.Contains($"Branch: {branch} → main"));
        var review = ReviewDrafts.Build(Pull(branch, "o/r"), repo, Array.Empty<DiffFile>(), "n");
        Assert.Equal(plain, review.Text.Contains($"({branch} → main)"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PullRequestWorktreesRunNoHooks(bool fromThePullRequest)
    {
        await Setup();
        var marker = Path.Combine(Root, "ran");
        var body = $"echo x >> '{Slashes(marker)}'";
        var names = new[] { "post-checkout", "post-index-change", "reference-transaction" };
        if (fromThePullRequest)
        {
            await Git(Origin, "checkout", "--quiet", "feature");
            foreach (var name in names) Script(Path.Combine(Origin, ".hooks", name), body);
            await Git(Origin, "add", ".hooks");
            await Git(Origin, "commit", "--quiet", "-m", "hooks");
            await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
            await Git(Origin, "checkout", "--quiet", "main");
            await Git(Clone, "config", "core.hooksPath", ".hooks");
        }
        else
        {
            foreach (var name in names) Script(Path.Combine(Clone, ".git", "hooks", name), body);
        }
        var wt = await Prepare();
        await Git(Origin, "checkout", "--quiet", "feature");
        await Commit(Origin, "c.txt", "c", "more");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        await Git(Origin, "checkout", "--quiet", "main");
        Assert.NotEqual(wt.HeadOid, (await Prepare()).HeadOid);
        Assert.True(File.Exists(Path.Combine(wt.Path, "c.txt")));
        Assert.True((await WorktreeRemoval.Remove(await Look(wt.Path), false, Free)).Removed);
        Assert.False(File.Exists(marker));
        if (fromThePullRequest) return;
        await SessionWorktrees.Create(Clone, "own code");
        Assert.True(File.Exists(marker));
    }

    [Fact]
    public async Task ReopeningAtTheSameHeadChecksNothingOut()
    {
        await Setup();
        var wt = await Prepare();
        var commands = new List<string>();
        var recorder = new GitRunner { Hook = (_, a) => { commands.Add(GitRunner.Command(a)); return null; } };
        Assert.Equal((wt.HeadOid, true), ((await Prepare(recorder)).HeadOid, true));
        Assert.DoesNotContain("checkout", commands);
        await Git(wt.Path, "checkout", "--quiet", "--detach");
        await Prepare();
        Assert.Equal("pullyard/pr-7", await Git(wt.Path, "branch", "--show-current"));
    }

    [Fact]
    public void HookFolderMustBeEmpty()
    {
        var folder = Path.Combine(Root, "hooks");
        Assert.Equal(folder, GitRunner.EmptyFolder(folder));
        File.WriteAllText(Path.Combine(folder, "post-checkout"), "x");
        Assert.Throws<GitException>(() => GitRunner.EmptyFolder(folder));
    }

    [Fact]
    public async Task ModulesInTheGitFolderBlockRemoval()
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var modules = Path.Combine(await Git(wt.Path, "rev-parse", "--absolute-git-dir"), "modules");
        Directory.CreateDirectory(modules);
        Assert.Null((await Look(wt.Path)).Block);
        Directory.CreateDirectory(Path.Combine(modules, "lib"));
        Assert.Equal(WorktreeBlock.Submodules, (await Look(wt.Path)).Block);
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        Assert.True(Directory.Exists(Path.Combine(modules, "lib")));
    }

    [Theory]
    [InlineData("ignored", false)]
    [InlineData("ignored", true)]
    [InlineData("edit", false)]
    [InlineData("commit", false)]
    [InlineData("branch", false)]
    [InlineData("repository", false)]
    public async Task WorkDoneAfterTheFirstCheckStopsTheRemoval(string kind, bool probe)
    {
        var wt = await Make();
        File.WriteAllText(Path.Combine(wt.Path, "a.txt"), "first");
        var seen = await Look(wt.Path);
        var file = Path.Combine(wt.Path, kind == "ignored" ? ".env" : "a.txt");
        async Task Work()
        {
            if (kind == "commit") await Git(wt.Path, "commit", "--quiet", "--allow-empty", "-m", "late");
            else if (kind == "branch") await Git(wt.Path, "checkout", "--quiet", "-b", "late");
            else if (kind == "repository") await Git(wt.Path, "init", "--quiet", Path.Combine(wt.Path, "node_modules", "late"));
            else File.WriteAllText(file, "late work");
        }
        var use = probe
            ? new WorktreeUse
            {
                Move = (from, to) =>
                {
                    var moved = WorktreeRemoval.Move(from, to);
                    if (from.EndsWith(".removing")) Work().Wait();
                    return moved;
                }
            }
            : new WorktreeUse { Release = _ => Work() };
        var result = await WorktreeRemoval.Remove(seen, true, use, probe: probe);
        Assert.Equal(kind == "repository" ? RemovalOutcome.Blocked : RemovalOutcome.Changed, result.Outcome);
        Assert.True(Directory.Exists(wt.Path));
        if (kind is "ignored" or "edit") Assert.Equal("late work", File.ReadAllText(file));
    }

    [Fact]
    public async Task OutsideLinksGoOnlyAfterTheProbeAndDoNotStopTheRemoval()
    {
        if (OperatingSystem.IsWindows()) return;
        var wt = await Make();
        var outside = Path.Combine(Root, "outside");
        Directory.CreateDirectory(outside);
        File.WriteAllText(Path.Combine(outside, "keep.txt"), "keep");
        var links = new[] { Path.Combine(wt.Path, "data", "only", "out"), Path.Combine(wt.Path, "node_modules", "out") };
        foreach (var link in links)
        {
            Directory.CreateDirectory(Path.GetDirectoryName(link)!);
            Directory.CreateSymbolicLink(link, outside);
        }
        var report = await Look(wt.Path);
        var busy = new WorktreeUse { Move = (_, _) => false, ReparseTag = _ => WorktreeRemoval.MountPoint };
        Assert.Equal(RemovalOutcome.InUse, (await WorktreeRemoval.Remove(report, false, busy, probe: true)).Outcome);
        Assert.All(links, l => Assert.True(Directory.Exists(l)));
        var junctions = new WorktreeUse { ReparseTag = _ => WorktreeRemoval.MountPoint };
        var result = await WorktreeRemoval.Remove(report, false, junctions, probe: true);
        Assert.True(result.Removed, $"{result.Outcome} {result.Detail}");
        Assert.Equal("keep", File.ReadAllText(Path.Combine(outside, "keep.txt")));
    }

    [Fact]
    public async Task CommitsOnlyInTheHistoryAreSaved()
    {
        var wt = await Make();
        await Commit(wt.Path, "one.txt", "1", "one");
        await Commit(wt.Path, "two.txt", "2", "two");
        var two = await Git(wt.Path, "rev-parse", "HEAD");
        await Git(wt.Path, "reset", "--quiet", "--hard", "HEAD~2");
        await Commit(wt.Path, "three.txt", "3", "three");
        var three = await Git(wt.Path, "rev-parse", "HEAD");
        await Git(wt.Path, "tag", "kept");
        await Git(wt.Path, "reset", "--quiet", "--hard", "HEAD~1");
        var report = await Look(wt.Path);
        Assert.Equal((2, two, $"pullyard/saved-{two[..7]}"), (report.LostCommits.Count, Assert.Single(report.LostTips), Assert.Single(report.SavedLostBranches)));
        Assert.DoesNotContain(three, report.LostCommits);
        Assert.False(report.HasChanges);
        var failing = new GitRunner { Hook = (_, a) => a[0] == "branch" ? GitResult.TimedOut : null };
        Assert.Equal(RemovalOutcome.SaveFailed, (await WorktreeRemoval.Remove(report, false, Free, failing)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
        var result = await WorktreeRemoval.Remove(report, false, Free);
        Assert.True(result.Removed, $"{result.Outcome} {result.Detail}");
        Assert.Equal(report.SavedLostBranches, result.SavedLostBranches);
        Assert.Equal(two, await Git(Clone, "rev-parse", report.SavedLostBranches[0]));
    }

    [Fact]
    public async Task HistoryThatGrewAfterTheCheckStopsTheRemoval()
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        var use = new WorktreeUse
        {
            Release = async _ =>
            {
                await Commit(wt.Path, "one.txt", "1", "one");
                await Git(wt.Path, "reset", "--quiet", "--hard", "HEAD~1");
            }
        };
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(seen, false, use)).Outcome);
        Assert.Equal(RemovalOutcome.Changed, (await WorktreeRemoval.Remove(seen, false, Free)).Outcome);
        Assert.Single((await Look(wt.Path)).LostCommits);
    }

    [Fact]
    public async Task AnotherFetchDoesNotChangeThePullRequestHead()
    {
        await Setup();
        var git = new GitRunner
        {
            Hook = (dir, a) =>
            {
                if (a[0] != "fetch") return null;
                var own = GitRunner.Shared.Run(dir, a.ToArray()).Result;
                Assert.True(GitRunner.Shared.Run(dir, "fetch", "--quiet", "origin", "main").Result.Ok);
                return own;
            }
        };
        var wt = await Prepare(git);
        Assert.Equal(await Git(Origin, "rev-parse", "feature"), wt.HeadOid);
        Assert.Equal(wt.HeadOid, await Git(wt.Path, "rev-parse", "HEAD"));
        Assert.Equal(wt.HeadOid, await Git(Clone, "rev-parse", PRWorktrees.FetchRef(7)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LinkInPlaceOfAPullRequestWorktreeIsRefused(bool dangling)
    {
        if (OperatingSystem.IsWindows()) return;
        var wt = await Make();
        var head = await Git(wt.Path, "rev-parse", "HEAD");
        var link = PRWorktrees.NewPath(Clone, 7);
        Directory.CreateSymbolicLink(link, dangling ? Path.Combine(Root, "nowhere") : wt.Path);
        Assert.False((await PRWorktrees.Target(Clone, 7)).Exists);
        Assert.Contains("is a link", (await Assert.ThrowsAsync<GitException>(() => Prepare())).Message);
        Assert.Equal((wt.Branch, head), (await Git(wt.Path, "branch", "--show-current"), await Git(wt.Path, "rev-parse", "HEAD")));
        Assert.False(Directory.Exists(Path.Combine(Root, "nowhere")));
    }

    [Fact]
    public async Task FailingPostCheckoutHookIsOnlyAWarning()
    {
        await Setup();
        Script(Path.Combine(Clone, ".git", "hooks", "post-checkout"), "echo 'npm is missing' >&2\nexit 1");
        var wt = await SessionWorktrees.Create(Clone, "x");
        Assert.Contains("npm is missing", wt.Warning);
        Assert.Equal(wt.Branch, await Git(wt.Path, "branch", "--show-current"));
        Assert.Equal("", await Git(wt.Path, "status", "--porcelain"));
        Assert.Null((await Prepare()).Warning);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task FailedPullRequestAddContinuesOnlyAtTheRightCommit(bool right)
    {
        await Setup();
        var git = new GitRunner
        {
            Hook = (dir, a) =>
            {
                if (a[0] != "worktree" || a[1] != "add") return null;
                Assert.True(GitRunner.Shared.Run(dir, a.Take(a.Count - 1).Append(right ? a[^1] : "HEAD").ToArray()).Result.Ok);
                return GitResult.Exited(1, "hook failed");
            }
        };
        if (right) Assert.Equal("hook failed", (await Prepare(git)).Warning);
        else await Assert.ThrowsAsync<GitException>(() => Prepare(git));
        Assert.True(Directory.Exists(PRWorktrees.NewPath(Clone, 7)));
    }

    [Fact]
    public async Task AnyFailedCallBeforeTheRemovalDeletesNothing()
    {
        var wt = await Make();
        await Commit(wt.Path, "lost.txt", "1", "lost");
        await Git(wt.Path, "reset", "--quiet", "--hard", "HEAD~1");
        await Git(wt.Path, "checkout", "--quiet", "--detach");
        await Commit(wt.Path, "own.txt", "1", "own");
        File.WriteAllText(Path.Combine(wt.Path, "new.txt"), "new");
        File.WriteAllText(Path.Combine(wt.Path, ".env"), "SECRET=1");
        var failures = new[] { GitResult.Exited(128, "fatal: broken"), GitResult.TimedOut, GitResult.NotStarted("no git") };
        var checks = 0;
        var seen = await WorktreeSafety.Inspect(wt.Path, Free, new GitRunner { Hook = (_, _) => { checks++; return null; } });
        Assert.NotNull(seen.SavedBranch);
        Assert.Single(seen.SavedLostBranches);
        for (var target = checks; ; target++)
        {
            var calls = 0;
            var failed = "";
            var git = new GitRunner
            {
                Hook = (_, a) =>
                {
                    if (calls++ != target) return null;
                    failed = string.Join(' ', a);
                    return failures[target % failures.Length];
                }
            };
            var result = await WorktreeRemoval.Remove(seen, true, Free, git, probe: true);
            Assert.False(result.Removed, failed);
            Assert.Equal("new", File.ReadAllText(Path.Combine(wt.Path, "new.txt")));
            Assert.Equal("SECRET=1", File.ReadAllText(Path.Combine(wt.Path, ".env")));
            Assert.True(await HasBranch(Clone, wt.Branch), failed);
            Assert.Equal(seen.Head, await Git(wt.Path, "rev-parse", "HEAD"));
            foreach (var saved in new[] { seen.SavedBranch, seen.SavedLostBranches[0] })
                if (await HasBranch(Clone, saved!)) await Git(Clone, "branch", "-D", saved!);
            if (!failed.Contains("worktree remove")) continue;
            Assert.True(target > checks * 2, target.ToString());
            break;
        }
        var done = await WorktreeRemoval.Remove(seen, true, Free);
        Assert.True(done.Removed);
        Assert.Equal(seen.Head, await Git(Clone, "rev-parse", seen.SavedBranch!));
        Assert.Equal(seen.LostTips[0], await Git(Clone, "rev-parse", seen.SavedLostBranches[0]));
    }
}
