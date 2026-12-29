using PullYard.Core.Api;
using PullYard.Core.Claude;
using PullYard.Core.Git;
using Xunit;

namespace PullYard.Core.Tests;

public sealed class WorktreeSecondReviewTests : WorktreeSandbox
{
    private static readonly WorktreeUse Free = new();
    private readonly RepoRef repo = new("o", "r");

    private static Task<WorktreeReport> Look(string path, GitRunner? git = null) => WorktreeSafety.Inspect(path, Free, git);

    private Task<PRWorktree> Prepare(GitRunner? git = null, string? expected = null) => PRWorktrees.Prepare(Clone, repo, 7, runner: git, expectedHead: expected);

    private async Task<SessionWorktree> Make()
    {
        await Setup();
        return await SessionWorktrees.Create(Clone, "Fix login");
    }

    private static string Slashes(string path) => path.Replace('\\', '/');

    private static PullRequestDetail Pr() => new() { Id = "PR_7", Number = 7, Title = "t", Url = "u", HeadRefName = "feature", BaseRefName = "main", HeadRefOid = "h", HeadRepository = new() { NameWithOwner = "o/r" } };

    [Theory]
    [InlineData("origin\tC:\\work\\o\\r.git (fetch)")]
    [InlineData("origin\tgit@github.com:o/r.git (fetch)")]
    [InlineData("origin\thttps://github.com/O/R (fetch)")]
    public void RemoteAddressesOfEveryFormAreRecognised(string remotes) => Assert.Equal("origin", PRWorktrees.Remote(new RepoRef("o", "r"), remotes));

    [Fact]
    public async Task HelperRunsStartInAnEmptyPrivateFolderWithUserSettingsOnly()
    {
        foreach (var args in new[] { SessionTitler.Arguments(), ReviewDrafts.Arguments() })
        {
            var at = args.ToList().IndexOf("--setting-sources");
            Assert.True(at > 0);
            Assert.Equal("user", args[at + 1]);
        }
        var folder = ClaudeLauncher.HelperFolder();
        Assert.True(WorktreePaths.Inside(AppInfo.DataDirectory, folder));
        Assert.False(WorktreePaths.Inside(Path.GetTempPath(), folder));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder));
        if (OperatingSystem.IsWindows()) return;
        Directory.CreateDirectory(Root);
        var record = Path.Combine(Root, "ran.txt");
        var script = Path.Combine(Root, "agent.sh");
        File.WriteAllText(script, $"cat >/dev/null\npwd -P >> '{record}'\necho '{{\"type\":\"result\",\"is_error\":false,\"result\":\"done\"}}'\n");
        var command = new ClaudeCommand("/bin/sh", new[] { script });
        Assert.NotNull(await SessionTitler.Ask(command, "Fix login", ClaudeLauncher.ProcessEnvironment(null)));
        Assert.Equal("done", await new ReviewDraftRun().Run(command, "prompt", ClaudeLauncher.ProcessEnvironment(null)));
        var places = File.ReadAllLines(record);
        Assert.Equal(2, places.Length);
        Assert.All(places, p => Assert.True(WorktreePaths.Same(folder, p), p));
    }

    [Theory]
    [InlineData("", true)]
    [InlineData("git-lfs clean -- %f", true)]
    [InlineData("git-lfs filter-process", true)]
    [InlineData("git lfs smudge --skip %f", true)]
    [InlineData("\"git-crypt\" clean", true)]
    [InlineData("nbstripout", true)]
    [InlineData("/opt/tools/strip-secrets --level=2", true)]
    [InlineData("'/opt/my tools/git-crypt' smudge", true)]
    [InlineData("~/bin/strip", true)]
    [InlineData("tool --config=/etc/tool.conf", true)]
    [InlineData("./clean.sh", false)]
    [InlineData("tools/clean", false)]
    [InlineData("sh clean.sh", false)]
    [InlineData("sh", false)]
    [InlineData("/bin/sh filter", false)]
    [InlineData("python3 -m strip", false)]
    [InlineData("python3.11 clean", false)]
    [InlineData("env ./clean", false)]
    [InlineData("tool clean.cfg", false)]
    [InlineData("tool --config=sub/s", false)]
    [InlineData("tool -fsub/s", false)]
    [InlineData("tool ../x", false)]
    [InlineData("tool sub", false)]
    [InlineData("tool $PWD", false)]
    [InlineData("tool; ./x", false)]
    [InlineData("tool \"$(./x)\"", false)]
    [InlineData("A=1 tool", false)]
    [InlineData("%f", false)]
    [InlineData("tool 'open", false)]
    [InlineData("git -c alias.x=!y x", false)]
    [InlineData("git-lfs clean -- hooks/x", false)]
    [InlineData("REPO/clean", false)]
    [InlineData("REPO/../r/clean", false)]
    [InlineData("tool REPO/clean", false)]
    [InlineData("tool --config=REPO/clean", false)]
    public void FilterCommands(string command, bool safe)
    {
        Directory.CreateDirectory(Path.Combine(Clone, "sub"));
        Assert.Equal(safe, GitFilters.IsSafe(command.Replace("REPO", Slashes(Clone)), new[] { Clone }));
    }

    [Theory]
    [InlineData("clean")]
    [InlineData("smudge")]
    [InlineData("process")]
    public async Task FilterThatRunsARepositoryScriptStopsThePullRequestWorktree(string kind)
    {
        await Setup();
        var ran = Path.Combine(Root, "ran.txt");
        await Git(Origin, "checkout", "--quiet", "feature");
        await Commit(Origin, ".gitattributes", "*.txt filter=strip\n", "attributes");
        await Commit(Origin, "clean.sh", $"echo ran >> '{Slashes(ran)}'\ncat\n", "script");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        await Git(Origin, "checkout", "--quiet", "main");
        await Git(Clone, "config", "filter.strip." + kind, "sh ./clean.sh");
        var refused = await Assert.ThrowsAsync<GitException>(() => Prepare());
        Assert.Contains("filter.strip." + kind, refused.Message);
        Assert.False(Directory.Exists(PRWorktrees.NewPath(Clone, 7)));
        Assert.False(File.Exists(ran));

        await Git(Clone, "config", "--unset", "filter.strip." + kind);
        var wt = await Prepare();
        var seen = await Look(wt.Path);
        await Git(Clone, "config", "filter.strip." + kind, "sh ./clean.sh");
        File.SetLastWriteTimeUtc(Path.Combine(wt.Path, "a.txt"), DateTime.UtcNow.AddMinutes(-5));
        await Assert.ThrowsAsync<GitException>(() => Prepare());
        var check = await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt.Path));
        Assert.Contains("filter.strip." + kind, check.Message);
        Assert.Equal(RemovalOutcome.CheckFailed, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        Assert.Null(await SessionWorktrees.HasChanges(wt.Path));
        using var copy = new GitWorkingCopy(wt.Path);
        await copy.Refresh();
        Assert.Contains("filter.strip." + kind, copy.Problem);
        Assert.True(File.Exists(Path.Combine(wt.Path, "a.txt")));
        Assert.False(File.Exists(ran));

        await Git(Clone, "config", "filter.strip." + kind, "");
        Assert.True((await Prepare()).Reused);
        Assert.True((await WorktreeRemoval.Remove(await Look(wt.Path), false, Free)).Removed);
    }

    [Fact]
    public async Task FailedFilterCheckStops()
    {
        await Setup();
        var wt = await Prepare();
        foreach (var failure in new[] { GitResult.Exited(3, "bad config"), GitResult.TimedOut, GitResult.NotStarted("no git") })
        {
            var git = new GitRunner { Hook = (_, a) => a[0] == "config" ? failure : null };
            await Assert.ThrowsAsync<GitException>(() => Prepare(git));
            await Assert.ThrowsAsync<WorktreeCheckException>(() => Look(wt.Path, git));
        }
        Assert.True(Directory.Exists(wt.Path));
    }

    [Fact]
    public async Task FailedRemoteLookupStops()
    {
        await Setup();
        foreach (var failure in new[] { GitResult.Exited(128, "broken"), GitResult.TimedOut, GitResult.NotStarted("no git") })
        {
            var fetched = false;
            var git = new GitRunner
            {
                Hook = (_, a) =>
                {
                    fetched |= a[0] == "fetch";
                    return a[0] == "remote" ? failure : null;
                }
            };
            await Assert.ThrowsAsync<GitException>(() => Prepare(git, "x"));
            Assert.False(fetched);
        }
        Assert.False(Directory.Exists(PRWorktrees.NewPath(Clone, 7)));
    }

    [Fact]
    public async Task OriginOfAnotherRepositoryNeedsThePullRequestCommitAndIsNeverPushedTo()
    {
        await Setup();
        var other = Path.Combine(Root, "x", "other");
        Directory.CreateDirectory(Path.GetDirectoryName(other)!);
        await Git(Root, "clone", "--quiet", "--mirror", Origin, other);
        await Git(Clone, "remote", "set-url", "origin", other);
        var head = await Git(Origin, "rev-parse", "feature");
        Assert.Contains("o/r", (await Assert.ThrowsAsync<GitException>(() => Prepare())).Message);
        var wrong = await Git(Origin, "rev-parse", "main");
        await Assert.ThrowsAsync<GitException>(() => Prepare(expected: wrong));
        Assert.False(Directory.Exists(PRWorktrees.NewPath(Clone, 7)));
        foreach (var reused in new[] { false, true })
        {
            var wt = await Prepare(expected: head);
            Assert.Equal((head, reused, false), (wt.HeadOid, wt.Reused, wt.CanPush));
            var prompt = PRWorktrees.Adapt("Push the branch (`git push`).", wt, Pr(), repo);
            Assert.DoesNotContain("git push", prompt);
            Assert.Contains("ask me before pushing", prompt);
        }
    }

    [Fact]
    public async Task RemoteThatPushesElsewhereIsNeverPushedTo()
    {
        await Setup();
        var plain = await Prepare();
        Assert.True(plain.CanPush);
        Assert.Contains("`git push origin HEAD:feature`", PRWorktrees.Adapt("(`git push`)", plain, Pr(), repo));
        await Git(Clone, "remote", "set-url", "--push", "origin", Path.Combine(Root, "x", "fork"));
        var wt = await Prepare();
        Assert.False(wt.CanPush);
        Assert.DoesNotContain("git push", PRWorktrees.Adapt("(`git push`)", wt, Pr(), repo));
        Assert.Null(PRWorktrees.Remote(repo, "fork\thttps://github.com/me/r (fetch)\nfork\thttps://github.com/o/r (push)\n"));
    }

    [Fact]
    public async Task FailedCheckIsNotTheSameAsNoRepository()
    {
        await Setup();
        var plain = Path.Combine(Root, "plain");
        Directory.CreateDirectory(plain);
        Assert.False(await SessionWorktrees.CanCreate(plain));
        Assert.False(await SessionWorktrees.CanCreate(plain, new GitRunner { Program = Path.Combine(Root, "no-such-git") }));
        await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.CanCreate(Path.Combine(Clone, "sub"), new GitRunner { Program = Path.Combine(Root, "no-such-git") }));
        foreach (var failure in new[] { GitResult.Exited(128, "fatal: detected dubious ownership"), GitResult.TimedOut, GitResult.NotStarted("no git") })
        {
            for (var target = 0; target < 3; target++)
            {
                var call = 0;
                var git = new GitRunner { Hook = (_, _) => call++ == target ? failure : null };
                await Assert.ThrowsAsync<GitException>(() => SessionWorktrees.CanCreate(Clone, git));
            }
            Assert.Null(await SessionWorktrees.HasChanges(Clone, new GitRunner { Hook = (_, _) => failure }));
        }
        Assert.False(await SessionWorktrees.HasChanges(Clone));
    }

    private static async Task<string> Loose(string dir, string start, string file)
    {
        await Git(dir, "reset", "--quiet", "--hard", start);
        await Commit(dir, file, file, file);
        return await Git(dir, "rev-parse", "HEAD");
    }

    [Fact]
    public async Task EveryIndependentLostCommitIsSaved()
    {
        var wt = await Make();
        var start = await Git(wt.Path, "rev-parse", "HEAD");
        await Loose(wt.Path, start, "one.txt");
        await Commit(wt.Path, "two.txt", "2", "two");
        var first = await Git(wt.Path, "rev-parse", "HEAD");
        await Git(wt.Path, "reset", "--quiet", "--hard", "HEAD~1");
        var second = await Loose(wt.Path, start, "three.txt");
        await Git(wt.Path, "reset", "--quiet", "--hard", start);
        var report = await Look(wt.Path);
        Assert.Equal(new[] { second, first }, report.LostTips);
        Assert.Equal(3, report.LostCommits.Count);
        var independent = await Git(wt.Path, new[] { "merge-base", "--independent" }.Concat(report.LostCommits).ToArray());
        Assert.Equal(independent.Replace("\r", "").Split('\n').Order(), report.LostTips.Order());

        var saves = 0;
        var failing = new GitRunner { Hook = (_, a) => a[0] == "branch" && ++saves == 2 ? GitResult.TimedOut : null };
        var stopped = await WorktreeRemoval.Remove(report, false, Free, failing);
        Assert.Equal(RemovalOutcome.SaveFailed, stopped.Outcome);
        Assert.Equal($"pullyard/saved-{second[..7]}", Assert.Single(stopped.SavedLostBranches));
        Assert.True(Directory.Exists(wt.Path));

        report = await Look(wt.Path);
        Assert.Equal(new[] { first }, report.LostTips);
        await Git(Clone, "branch", "-D", $"pullyard/saved-{second[..7]}");
        var result = await WorktreeRemoval.Remove(await Look(wt.Path), false, Free);
        Assert.True(result.Removed);
        Assert.Equal(2, result.SavedLostBranches.Count);
        foreach (var sha in new[] { first, second }) Assert.Equal(sha, await Git(Clone, "rev-parse", $"pullyard/saved-{sha[..7]}"));
    }

    [Fact]
    public async Task TooManyLostCommitsBlockRemoval()
    {
        var wt = await Make();
        var start = await Git(wt.Path, "rev-parse", "HEAD");
        for (var i = 0; i < WorktreeSafety.LostLimit; i++) await Loose(wt.Path, start, $"l{i}.txt");
        await Git(wt.Path, "reset", "--quiet", "--hard", start);
        var most = await Look(wt.Path);
        Assert.Equal((null, 20), (most.Block, most.LostTips.Count));
        await Loose(wt.Path, start, "last.txt");
        await Git(wt.Path, "reset", "--quiet", "--hard", start);
        var report = await Look(wt.Path);
        Assert.Equal((WorktreeBlock.TooManyCommits, "21"), (report.Block, report.BlockDetail));
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(most, true, Free)).Outcome);
        Assert.True(Directory.Exists(wt.Path));
        Assert.Empty(await Git(Clone, "branch", "--list", "pullyard/*"));
    }

    [Theory]
    [InlineData("store")]
    [InlineData("node_modules/deep/store")]
    [InlineData("data/store.git")]
    public async Task BareRepositoryInsideBlocksRemoval(string place)
    {
        var wt = await Make();
        var seen = await Look(wt.Path);
        Assert.Null(seen.Block);
        var bare = Path.Combine(wt.Path, place.Replace('/', Path.DirectorySeparatorChar));
        await Git(Root, "clone", "--quiet", "--bare", Origin, bare);
        await Git(bare, "update-ref", "refs/heads/only-here", "HEAD");
        var report = await Look(wt.Path);
        Assert.Equal(WorktreeBlock.NestedRepository, report.Block);
        Assert.True(WorktreePaths.Same(bare, report.BlockDetail), report.BlockDetail);
        Assert.Equal(RemovalOutcome.Blocked, (await WorktreeRemoval.Remove(seen, true, Free)).Outcome);
        Assert.True(await HasBranch(bare, "only-here"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ReopeningNeverTouchesASubmodule(bool changed)
    {
        await Setup();
        var library = Path.Combine(Root, "lib");
        Directory.CreateDirectory(library);
        await Git(library, "init", "--quiet", "-b", "main");
        await Commit(library, "l.txt", "1", "one");
        await Git(Origin, "checkout", "--quiet", "feature");
        await Git(Origin, "submodule", "--quiet", "add", library, "lib");
        await Git(Origin, "commit", "--quiet", "-m", "module");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        var wt = await Prepare();
        await Git(wt.Path, "submodule", "--quiet", "update", "--init");
        var module = Path.Combine(wt.Path, "lib");
        var before = await Git(module, "rev-parse", "HEAD");
        await Git(Clone, "config", "submodule.recurse", "true");
        await Git(Clone, "config", "submodule.lib.ignore", "all");
        if (changed) File.WriteAllText(Path.Combine(module, "l.txt"), "mine");

        await Commit(library, "l.txt", "2", "two");
        await Git(Path.Combine(Origin, "lib"), "pull", "--quiet", "origin", "main");
        await Git(Origin, "add", "lib");
        await Commit(Origin, "c.txt", "c", "newer");
        await Git(Origin, "update-ref", "refs/pull/7/head", "feature");
        var head = await Git(Origin, "rev-parse", "feature");

        var again = await Prepare();
        Assert.Equal(changed, again.Dirty);
        Assert.Equal(changed ? wt.HeadOid : head, again.HeadOid);
        Assert.Equal(before, await Git(module, "rev-parse", "HEAD"));
        Assert.Equal(changed ? "mine" : "1", File.ReadAllText(Path.Combine(module, "l.txt")));
    }
}
